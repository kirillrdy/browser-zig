const std = @import("std");
const Allocator = std.mem.Allocator;
const Page = @import("../Page.zig");
const js = @import("../js/js.zig");
const b = @import("bind.zig");
const collections = @import("collections.zig");
const forms = @import("forms.zig");
const tree = @import("tree.zig");
const validation = @import("validation.zig");
const Vm = b.Vm;
const Value = b.Value;
const Call = b.Call;
const Error = b.Error;
const Node = b.Node;

const Internals = @This();

value: Value = .null,
restore: Value = .null,
anchor: ?*Node = null,
states: std.ArrayList([]const u8) = .empty,

pub fn destroy(i: *Internals, gpa: Allocator) void {
    for (i.states.items) |s| gpa.free(s);
    i.states.deinit(gpa);
    gpa.destroy(i);
}

pub fn trace(i: *Internals, h: *js.Heap) void {
    h.markAll(&.{ i.value, i.restore });
}

fn of(n: *const Node) ?*Internals {
    return @ptrCast(@alignCast((n.state orelse return null).internals orelse return null));
}

pub fn anchorOf(n: *const Node) ?*Node {
    return (of(n) orelse return null).anchor;
}

pub fn formValueOf(n: *const Node) Value {
    return (of(n) orelse return .null).value;
}

pub fn refresh(page: *Page, n: *Node) Error!void {
    if (!n.isCustomControl()) return;
    const s = n.state.?;
    const form = forms.formOf(n);
    if (form != s.form_owner) {
        s.form_owner = form;
        try page.engine.reactions.append(page.engine.gpa, .{ .node = n, .kind = .form_associated, .form = form });
    }
    const is_disabled = n.isDisabled();
    if (is_disabled != s.was_disabled) {
        s.was_disabled = is_disabled;
        try page.engine.reactions.append(page.engine.gpa, .{ .node = n, .kind = .form_disabled, .is_disabled = is_disabled });
    }
}

pub fn refreshTree(page: *Page, root: *Node) Error!void {
    if (!page.has_custom_controls) return;
    var it: ?*Node = root;
    while (it) |n| : (it = n.following(root)) {
        try refresh(page, n);
        if (n.shadow) |s| try refreshTree(page, s);
    }
}

pub fn refreshLinked(page: *Page, moved: *Node) Error!void {
    for (page.linked_controls.items) |n| if (!moved.contains(n)) try refresh(page, n);
}

fn link(page: *Page, n: *Node) Allocator.Error!void {
    if (n.attr("form") == null) return;
    for (page.linked_controls.items) |x| if (x == n) return;
    try page.linked_controls.append(page.arena.allocator(), n);
}

pub fn attributeChanged(page: *Page, n: *Node, name: []const u8) Error!void {
    if (!page.has_custom_controls) return;
    if (std.mem.eql(u8, name, "id")) return refreshLinked(page, n);
    if (std.mem.eql(u8, name, "form")) {
        if (!n.isCustomControl()) return;
        try link(page, n);
        return refresh(page, n);
    }
    if (std.mem.eql(u8, name, "disabled")) return if (n.isTag(.fieldset)) refreshTree(page, n) else refresh(page, n);
}

pub const Joined = struct { form: ?*Node, is_disabled: bool };

pub fn join(page: *Page, n: *Node) Error!Joined {
    page.has_custom_controls = true;
    n.document.version +%= 1;
    try link(page, n);
    const s = n.state.?;
    s.form_owner = forms.formOf(n);
    s.was_disabled = n.isDisabled();
    try page.cascade.stateChanged(n, null);
    return .{ .form = s.form_owner, .is_disabled = s.was_disabled };
}

fn failAttach(vm: *Vm, comptime reason: []const u8) Error {
    return b.throwDom(vm, "NotSupportedError", "Failed to execute 'attachInternals' on 'HTMLElement': " ++ reason, .{});
}

fn attach(vm: *Vm, c: *const Call) Error!Value {
    const n = b.nodeFrom(c.arg(0)) orelse return vm.throwType("Illegal invocation", .{});
    const e = n.element() orelse return vm.throwType("Illegal invocation", .{});
    if (e.namespace != .html) return vm.throwType("Illegal invocation", .{});
    const page = b.pageOfNode(n);
    if (n.attr("is") != null and std.mem.findScalar(u8, e.name, '-') == null) return failAttach(vm, "Unable to attach ElementInternals to a customized built-in element.");
    const d = page.definitions.get(e.name) orelse return failAttach(vm, "Unable to attach ElementInternals to non-custom elements.");
    if (d.disables_internals) return failAttach(vm, "ElementInternals is disabled by disabledFeature static field.");
    const s = try n.ensureState();
    if (s.internals != null) return failAttach(vm, "ElementInternals for the specified element was already attached.");
    if (s.custom_state != .upgraded and s.custom_state != .constructing) return failAttach(vm, "The attachInternals() function cannot be called prior to the execution of the custom element constructor.");
    const i = try page.gpa.create(Internals);
    errdefer page.gpa.destroy(i);
    i.* = .{};
    try page.internals.append(page.arena.allocator(), i);
    s.internals = i;
    return .undefined;
}

fn isAssociated(vm: *Vm, c: *const Call) Error!Value {
    const s = (try b.argNode(vm, c, 0)).state orelse return .false;
    return .boolean(s.is_form_associated);
}

fn formOwner(vm: *Vm, c: *const Call) Error!Value {
    return b.wrapOptional(forms.formOf(try b.argNode(vm, c, 0)));
}

fn labels(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.argNode(vm, c, 0);
    return if (n.isCustomControl()) collections.live(n, .labels) else .null;
}

fn shadow(vm: *Vm, c: *const Call) Error!Value {
    return b.wrapOptional((try b.argNode(vm, c, 0)).shadow);
}

fn setFormValue(vm: *Vm, c: *const Call) Error!Value {
    const i = of(try b.argNode(vm, c, 0)) orelse return .undefined;
    i.value = c.arg(1);
    i.restore = c.arg(2);
    return .undefined;
}

fn includes(host: *Node, inner: *Node) bool {
    var it: ?*Node = inner;
    while (it) |n| : (it = n.parent orelse n.host) if (n == host) return true;
    return false;
}

fn setValidity(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.argNode(vm, c, 0);
    const i = of(n) orelse return .undefined;
    const anchor = b.nodeFrom(c.arg(3));
    if (anchor) |x| if (!includes(n, x)) return b.throwDom(vm, "NotFoundError", "Failed to execute 'setValidity' on 'ElementInternals': The Element argument should be a shadow-including inclusive descendant of the target element.", .{});
    const flags: u16 = @truncate(try vm.toUint32(c.arg(1)));
    const text = if (flags != 0) try b.string(vm, c.arg(2)) else "";
    const s = n.state.?;
    if (!std.mem.eql(u8, s.validation_message, text)) s.validation_message = try b.pageOfNode(n).keep(text);
    i.anchor = anchor;
    if (s.validity == flags) return .undefined;
    s.validity = flags;
    try validation.changed(n);
    return .undefined;
}

fn setState(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.argNode(vm, c, 0);
    const i = of(n) orelse return .undefined;
    const page = b.pageOfNode(n);
    const name = try b.string(vm, c.arg(1));
    const at = for (i.states.items, 0..) |s, k| {
        if (std.mem.eql(u8, s, name)) break k;
    } else null;
    if (c.arg(2).truthy() == (at != null)) return .undefined;
    if (at) |k| page.gpa.free(i.states.swapRemove(k)) else {
        const copy = try page.gpa.dupe(u8, name);
        errdefer page.gpa.free(copy);
        try i.states.append(page.gpa, copy);
    }
    n.state.?.custom_states = i.states.items;
    try page.stateChanged(n);
    return .undefined;
}

pub const functions = [_]@import("window.zig").NativeEntry{
    .{ "attachInternals", .{}, attach },
    .{ "isFormAssociated", .{}, isAssociated },
    .{ "formOwner", .{}, formOwner },
    .{ "controlLabels", .{}, labels },
    .{ "shadowOf", .{}, shadow },
    .{ "setFormValue", .{}, setFormValue },
    .{ "setValidity", .{}, setValidity },
    .{ "setState", .{}, setState },
};
