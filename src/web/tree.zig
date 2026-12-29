const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Page = @import("../Page.zig");
const loading = @import("loading.zig");
const Cascade = @import("../css/cascade.zig");
const js = @import("../js/js.zig");
const Heap = js.Heap;
const b = @import("bind.zig");
const events = @import("events.zig");
const internals = @import("internals.zig");
const validation = @import("validation.zig");
const Vm = b.Vm;
const Value = b.Value;
const Object = b.Object;
const Call = b.Call;
const Error = b.Error;
const Node = b.Node;
const helpers = js.helpers;

pub const Reaction = struct {
    node: *Node,
    kind: enum { connected, disconnected, attribute, upgrade, form_associated, form_disabled, form_reset },
    form: ?*Node = null,
    is_disabled: bool = false,
    name: []const u8 = "",
    old: ?[]const u8 = null,
    new: ?[]const u8 = null,
};

pub const Definition = struct {
    name: []const u8,
    constructor: Value,
    connected: Value,
    disconnected: Value,
    attribute_changed: Value,
    observed: []const []const u8,
    form_associated: Value = .undefined,
    form_disabled: Value = .undefined,
    form_reset: Value = .undefined,
    form_restore: Value = .undefined,
    is_form_associated: bool = false,
    disables_internals: bool = false,
    disables_shadow: bool = false,
    constructing: std.ArrayList(*Node) = .empty,

    pub fn trace(d: *Definition, h: *Heap) void {
        h.markAll(&.{ d.constructor, d.connected, d.disconnected, d.attribute_changed, d.form_associated, d.form_disabled, d.form_reset, d.form_restore });
    }

    fn observes(d: *const Definition, name: []const u8) bool {
        for (d.observed) |o| if (std.mem.eql(u8, o, name)) return true;
        return false;
    }
};

pub const Observer = struct {
    page: *Page,
    callback: Value,
    object: *Object,
    registrations: std.ArrayList(Registration) = .empty,
    records: std.ArrayList(Value) = .empty,

    const Registration = struct {
        node: *Node,
        child_list: bool,
        attributes: bool,
        character_data: bool,
        subtree: bool,
        attribute_old: bool,
        character_old: bool,
        filter: ?[]const []const u8,
    };

    fn trace(o: *Object, h: *Heap) void {
        const x: *Observer = @ptrCast(@alignCast(o.data.host.ptr.?));
        h.mark(x.callback);
        h.markAll(x.records.items);
        if (x.page.window) |w| h.markCell(w);
    }

    fn finalize(o: *Object, gpa: Allocator) void {
        const x: *Observer = @ptrCast(@alignCast(o.data.host.ptr.?));
        for (x.page.observers.items, 0..) |other, i| if (other == x) {
            _ = x.page.observers.swapRemove(i);
            break;
        };
        x.registrations.deinit(gpa);
        x.records.deinit(gpa);
        gpa.destroy(x);
    }
};

const observer_class: js.object.HostClass = .{ .name = "MutationObserver", .trace = Observer.trace, .finalize = Observer.finalize };

pub fn enter(node: *Node) *Page {
    const page = b.pageOfNode(node);
    page.engine.tree_depth += 1;
    return page;
}

pub fn leave(page: *Page) Error!void {
    page.engine.tree_depth -= 1;
    if (page.engine.tree_depth == 0) try flush(page);
}

pub fn flush(page: *Page) Error!void {
    const engine = page.engine;
    if (engine.reactions.items.len == 0) return;
    const queue = try b.scratch(engine.vm).dupe(Reaction, engine.reactions.items);
    engine.reactions.clearRetainingCapacity();
    for (queue) |r| try run(page, r);
}

fn definitionOf(node: *Node) ?*Definition {
    const s = node.state orelse return null;
    if (s.custom_state != .upgraded) return null;
    return @ptrCast(@alignCast(s.custom orelse return null));
}

fn run(page: *Page, r: Reaction) Error!void {
    const vm = page.engine.vm;
    if (r.kind == .upgrade) return upgrade(page, r.node);
    const d = definitionOf(r.node) orelse return;
    const this = try b.wrap(r.node);
    switch (r.kind) {
        .upgrade => unreachable,
        .connected => if (Vm.isCallable(d.connected) and r.node.isConnected()) {
            _ = try page.engine.callback(d.connected, this, &.{});
        },
        .disconnected => if (Vm.isCallable(d.disconnected)) {
            _ = try page.engine.callback(d.disconnected, this, &.{});
        },
        .attribute => if (Vm.isCallable(d.attribute_changed)) {
            _ = try page.engine.callback(d.attribute_changed, this, &.{ try b.text(vm, r.name), try b.optionalText(vm, r.old), try b.optionalText(vm, r.new), .null });
        },
        .form_associated => if (Vm.isCallable(d.form_associated)) {
            _ = try page.engine.callback(d.form_associated, this, &.{try b.wrapOptional(r.form)});
        },
        .form_disabled => if (Vm.isCallable(d.form_disabled)) {
            _ = try page.engine.callback(d.form_disabled, this, &.{.boolean(r.is_disabled)});
        },
        .form_reset => if (Vm.isCallable(d.form_reset)) {
            _ = try page.engine.callback(d.form_reset, this, &.{});
        },
    }
}

fn upgrade(page: *Page, node: *Node) Error!void {
    const vm = page.engine.vm;
    const state = try node.ensureState();
    if (state.custom_state != .none) return;
    const d = page.definitions.get(node.element().?.name) orelse return;
    state.custom = d;
    state.custom_state = .failed;
    state.is_form_associated = d.is_form_associated;
    try d.constructing.append(page.arena.allocator(), node);
    const depth = d.constructing.items.len;
    const saved = vm.realm;
    vm.realm = page.realm;
    defer vm.realm = saved;
    const result = vm.construct(d.constructor, &.{}, d.constructor);
    if (d.constructing.items.len >= depth) d.constructing.shrinkRetainingCapacity(depth - 1);
    _ = result catch |err| {
        state.custom_state = .failed;
        if (err != error.JsException) return err;
        return page.engine.report(vm.exception);
    };
    state.custom_state = .upgraded;
    node.dirty.style = true;
    Cascade.markAncestors(node);
    const joined = if (d.is_form_associated) try internals.join(page, node) else null;
    for (node.element().?.attributes.items) |a| if (d.observes(a.name)) try run(page, .{ .node = node, .kind = .attribute, .name = a.name, .new = a.value });
    if (node.isConnected()) try run(page, .{ .node = node, .kind = .connected });
    const j = joined orelse return;
    const own_first = node.attr("disabled") != null;
    if (j.is_disabled and own_first) try run(page, .{ .node = node, .kind = .form_disabled, .is_disabled = true });
    if (j.form) |f| try run(page, .{ .node = node, .kind = .form_associated, .form = f });
    if (j.is_disabled and !own_first) try run(page, .{ .node = node, .kind = .form_disabled, .is_disabled = true });
}

pub fn createElement(page: *Page, doc: *dom.Document, name: []const u8) Error!*Node {
    const vm = page.engine.vm;
    if (doc.has_view and page.definitions.count() > 0 and std.mem.findScalar(u8, name, '-') != null) if (page.definitions.get(name)) |d| {
        const v = vm.construct(d.constructor, &.{}, d.constructor) catch |err| {
            if (err != error.JsException) return err;
            try page.engine.report(vm.exception);
            return doc.createElement(name);
        };
        if (b.nodeFrom(v)) |n| if (n.data == .element) return n;
    };
    return doc.createElement(name);
}

pub fn constructElement(vm: *Vm, c: *const Call) Error!Value {
    const page = b.pageOf(vm);
    if (!c.isConstruct() or c.new_target == Value.object(c.callee)) return vm.throwType("Illegal constructor", .{});
    var it = page.definitions.iterator();
    const d = while (it.next()) |e| {
        if (e.value_ptr.*.constructor == c.new_target) break e.value_ptr.*;
    } else return vm.throwType("Illegal constructor", .{});
    const prototype = try vm.get(c.new_target, vm.name(.prototype));
    if (d.constructing.pop()) |node| {
        node.state.?.custom_state = .constructing;
        const w = try b.wrap(node);
        if (prototype.isObject()) try w.asObject().setPrototypeRaw(&vm.heap, prototype.asObject());
        return w;
    }
    const node = try page.document.createElement(d.name);
    const state = try node.ensureState();
    state.custom = d;
    state.custom_state = .upgraded;
    state.is_form_associated = d.is_form_associated;
    if (d.is_form_associated) page.has_custom_controls = true;
    const w = try b.wrap(node);
    if (prototype.isObject()) try w.asObject().setPrototypeRaw(&vm.heap, prototype.asObject());
    return w;
}

pub fn define(vm: *Vm, c: *const Call) Error!Value {
    const page = b.pageOf(vm);
    const a = page.arena.allocator();
    const name = try a.dupe(u8, try b.argString(vm, c, 0));
    const constructor = c.arg(1);
    if (!Vm.isConstructor(constructor)) return vm.throwType("parameter 2 is not a constructor", .{});
    if (std.mem.findScalar(u8, name, '-') == null) return b.throwDom(vm, "SyntaxError", "\"{s}\" is not a valid custom element name", .{name});
    if (page.definitions.contains(name)) return b.throwDom(vm, "NotSupportedError", "the name \"{s}\" has already been used with this registry", .{name});
    const prototype = try vm.get(constructor, vm.name(.prototype));
    const d = try a.create(Definition);
    var observed: std.ArrayList([]const u8) = .empty;
    d.* = .{
        .name = name,
        .constructor = constructor,
        .connected = try callbackNamed(vm, prototype, "connectedCallback"),
        .disconnected = try callbackNamed(vm, prototype, "disconnectedCallback"),
        .attribute_changed = undefined,
        .observed = &.{},
    };
    _ = try callbackNamed(vm, prototype, "connectedMoveCallback");
    _ = try callbackNamed(vm, prototype, "adoptedCallback");
    d.attribute_changed = try callbackNamed(vm, prototype, "attributeChangedCallback");
    if (Vm.isCallable(d.attribute_changed)) {
        const list = try vm.getNamed(constructor, "observedAttributes");
        if (list.isObject()) {
            const n = try vm.lengthOf(list.asObject());
            for (0..@min(n, 1000)) |i| try observed.append(a, try a.dupe(u8, try b.string(vm, try vm.get(list, .int(@intCast(i))))));
        }
    }
    d.observed = observed.items;
    try readDisabledFeatures(vm, d, constructor);
    d.is_form_associated = (try vm.getNamed(constructor, "formAssociated")).truthy();
    if (d.is_form_associated) {
        d.form_associated = try callbackNamed(vm, prototype, "formAssociatedCallback");
        d.form_reset = try callbackNamed(vm, prototype, "formResetCallback");
        d.form_disabled = try callbackNamed(vm, prototype, "formDisabledCallback");
        d.form_restore = try callbackNamed(vm, prototype, "formStateRestoreCallback");
    }
    try page.definitions.put(a, name, d);
    var found: std.ArrayList(*Node) = .empty;
    try collectNamed(b.scratch(vm), page.document.root, name, &found);
    for (found.items) |n| try upgrade(page, n);
    if (page.definition_waiters.get(name)) |p| {
        try js.promise.resolve(vm, p, constructor);
        _ = page.definition_waiters.remove(name);
    }
    return .undefined;
}

fn callbackNamed(vm: *Vm, prototype: Value, name: []const u8) Error!Value {
    const v = try vm.getNamed(prototype, name);
    if (v == .undefined or Vm.isCallable(v)) return v;
    return vm.throwType("Failed to execute 'define' on 'CustomElementRegistry': \"{s}\" is not a function", .{name});
}

fn readDisabledFeatures(vm: *Vm, d: *Definition, constructor: Value) Error!void {
    const list = try vm.getNamed(constructor, "disabledFeatures");
    if (!list.isObject()) return;
    const n = try vm.lengthOf(list.asObject());
    for (0..@min(n, 100)) |i| {
        const name = try b.string(vm, try vm.get(list, .int(@intCast(i))));
        if (std.mem.eql(u8, name, "internals")) d.disables_internals = true;
        if (std.mem.eql(u8, name, "shadow")) d.disables_shadow = true;
    }
}

fn collectNamed(a: Allocator, root: *Node, name: []const u8, out: *std.ArrayList(*Node)) Allocator.Error!void {
    var it: ?*Node = root;
    while (it) |n| : (it = n.following(root)) {
        if (n.element()) |e| if (std.mem.eql(u8, e.name, name)) try out.append(a, n);
        if (n.shadow) |s| try collectNamed(a, s, name, out);
    }
}

pub fn whenDefined(vm: *Vm, c: *const Call) Error!Value {
    const page = b.pageOf(vm);
    const name = try b.argString(vm, c, 0);
    const p = page.definition_waiters.get(name) orelse try js.promise.new(vm);
    if (page.definitions.get(name)) |d| {
        try js.promise.resolve(vm, p, d.constructor);
    } else try page.definition_waiters.put(page.arena.allocator(), try page.arena.allocator().dupe(u8, name), p);
    return .object(p);
}

pub fn getDefinition(vm: *Vm, c: *const Call) Error!Value {
    const d = b.pageOf(vm).definitions.get(try b.argString(vm, c, 0)) orelse return .undefined;
    return d.constructor;
}

pub fn upgradeTree(vm: *Vm, c: *const Call) Error!Value {
    const node = try b.argNode(vm, c, 0);
    const page = enter(node);
    try queueUpgrades(page, node);
    try leave(page);
    return .undefined;
}

fn queueUpgrades(page: *Page, root: *Node) Allocator.Error!void {
    if (page.definitions.count() == 0 or !root.document.has_view) return;
    var it: ?*Node = root;
    while (it) |n| : (it = n.following(root)) {
        if (n.element()) |e| if (std.mem.findScalar(u8, e.name, '-') != null and page.definitions.contains(e.name) and (n.state == null or n.state.?.custom_state == .none)) {
            try page.engine.reactions.append(page.engine.gpa, .{ .node = n, .kind = .upgrade });
        };
        if (n.shadow) |s| try queueUpgrades(page, s);
    }
}

pub fn insert(vm: *Vm, parent: *Node, child: *Node, before: ?*Node) Error!void {
    switch (parent.data) {
        .element, .document, .fragment => {},
        else => return b.throwDom(vm, "HierarchyRequestError", "This node type does not support this method.", .{}),
    }
    if (child.contains(parent) or child.data == .document or child.isShadowRoot()) return b.throwDom(vm, "HierarchyRequestError", "The new child element contains the parent.", .{});
    if (before) |r| if (r.parent != parent) return b.throwDom(vm, "NotFoundError", "The node before which the new node is to be inserted is not a child of this node.", .{});
    const page = enter(parent);
    var reference = before;
    if (reference == child) reference = child.next;
    if (child.data == .fragment) {
        const added = try b.scratch(vm).alloc(*Node, countChildren(child));
        var i: usize = 0;
        const previous = if (reference) |r| r.prev else parent.last_child;
        const is_connected = parent.isConnected() and parent.document.has_view;
        while (child.first_child) |n| : (i += 1) {
            added[i] = n;
            n.remove();
            try adopt(n, parent.document);
            parent.insertBefore(n, reference);
        }
        if (added.len > 0) {
            try record(parent, .{ .added = added, .previous = previous, .next = reference });
            try changed(page, parent);
            if (!is_connected) {
                for (added) |n| {
                    n.dirty.style = true;
                    n.dirty.subtree = true;
                    try internals.refreshTree(page, n);
                }
            } else {
                for (added) |n| {
                    n.dirty.style = true;
                    n.dirty.subtree = true;
                    try internals.refreshLinked(page, n);
                    try connectTree(page, n);
                }
                if (page.cascade.uses_validity) try page.cascade.stateChanged(parent, .validity);
            }
        }
    } else {
        if (child.parent != null) try detach(child);
        try adopt(child, parent.document);
        parent.insertBefore(child, reference);
        if (page.ranges.items.len > 0) @import("range.zig").inserted(page, child);
        try record(parent, .{ .added = &.{child}, .previous = child.prev, .next = child.next });
        try changed(page, parent);
        try connected(page, child);
    }
    try leave(page);
}

pub fn insertParsed(vm: *Vm, parent: *Node, fragment: *Node, before: ?*Node) Error!void {
    const page = enter(parent);
    {
        errdefer page.engine.tree_depth -= 1;
        try queueUpgrades(page, fragment);
        try insert(vm, parent, fragment, before);
    }
    try leave(page);
}

fn countChildren(node: *const Node) usize {
    var n: usize = 0;
    var it = node.first_child;
    while (it) |c| : (it = c.next) n += 1;
    return n;
}

fn adopt(node: *Node, document: *dom.Document) Allocator.Error!void {
    if (node.document == document) return;
    const from: *Page = b.pageOfNode(node);
    const to: *Page = @ptrCast(@alignCast(document.page.?));
    var it: ?*Node = node;
    while (it) |n| : (it = n.following(node)) {
        n.document = document;
        if (n.data == .element) if (n.attr("id")) |id| document.noteId(id);
        if (from != to) if (n.state) |s| {
            s.controls = null;
        };
        if (from != to) if (n.wrapper) |w| {
            try to.wrappers.append(to.arena.allocator(), @ptrCast(@alignCast(w)));
            try to.retained.append(to.arena.allocator(), from);
        };
        if (n.shadow) |s| try adopt(s, document);
        if (n.content) |s| try adopt(s, try document.templateDocument());
    }
}

pub fn changed(page: *Page, parent: *Node) Allocator.Error!void {
    parent.document.version +%= 1;
    if (!parent.isConnected() or !parent.document.has_view) return;
    try page.cascade.childrenChanged(parent);
    const owner = if (parent.isShadowRoot()) parent.host.? else parent;
    if (owner.shadow != null) owner.dirty.subtree = true;
    Cascade.markLayout(owner);
    page.needs_style = true;
    page.needs_layout = true;
    if (parent.isTag(.style)) try page.styleElementChanged(parent);
    if (parent.isTag(.title)) page.title_changed = true;
}

fn connected(page: *Page, node: *Node) Error!void {
    node.dirty.style = true;
    node.dirty.subtree = true;
    if (!node.isConnected() or !node.document.has_view) return internals.refreshTree(page, node);
    try internals.refreshLinked(page, node);
    try connectTree(page, node);
    if (page.cascade.uses_validity) try page.cascade.stateChanged(node.parent.?, .validity);
}

fn connectTree(page: *Page, root: *Node) Error!void {
    const has_definitions = page.definitions.count() > 0;
    var it: ?*Node = root;
    while (it) |n| : (it = n.following(root)) {
        const e = n.element() orelse continue;
        n.dirty.layout = true;
        if (has_definitions and e.namespace == .html and std.mem.findScalar(u8, e.name, '-') != null) {
            const status = if (n.state) |s| s.custom_state else .none;
            if (status == .upgraded) {
                try page.engine.reactions.append(page.engine.gpa, .{ .node = n, .kind = .connected });
                try internals.refresh(page, n);
            } else if (status == .none and page.definitions.contains(e.name)) {
                try page.engine.reactions.append(page.engine.gpa, .{ .node = n, .kind = .upgrade });
            }
        }
        switch (e.tag) {
            .script, .style, .link, .iframe, .img, .canvas, .video, .audio, .source => try loading.elementConnected(page, n, false),
            else => {},
        }
        if (n.shadow) |s| try connectTree(page, s);
    }
}

fn disconnectTree(page: *Page, root: *Node) Error!void {
    var it: ?*Node = root;
    while (it) |n| : (it = n.following(root)) {
        const e = n.element() orelse continue;
        n.box = null;
        if (n.state) |s| if (s.custom_state == .upgraded) {
            try page.engine.reactions.append(page.engine.gpa, .{ .node = n, .kind = .disconnected });
            try internals.refresh(page, n);
        };
        switch (e.tag) {
            .style, .link, .iframe => try loading.elementDisconnected(page, n, root),
            else => {},
        }
        if (n.shadow) |s| try disconnectTree(page, s);
    }
}

fn detach(node: *Node) Error!void {
    const parent = node.parent.?;
    const page = b.pageOfNode(node);
    const was_connected = node.isConnected() and node.document.has_view;
    const previous = node.prev;
    const next = node.next;
    if (page.ranges.items.len > 0) @import("range.zig").removing(page, node);
    const doc = node.document;
    if (doc.focused) |f| if (node.contains(f)) {
        doc.focused = null;
    };
    if (doc.hovered) |f| if (node.contains(f)) {
        doc.hovered = null;
    };
    if (doc.active) |f| if (node.contains(f)) {
        doc.active = null;
    };
    const slotted = if (parent.shadow != null) node.flatParent() else null;
    node.remove();
    if (slotted) |s| s.dirty.subtree = true;
    try record(parent, .{ .removed = node, .previous = previous, .next = next });
    try changed(page, parent);
    if (!was_connected) return internals.refreshTree(page, node);
    try internals.refreshLinked(page, node);
    try disconnectTree(page, node);
    if (page.cascade.uses_validity) try page.cascade.stateChanged(parent, .validity);
}

pub fn remove(node: *Node) Error!void {
    if (node.parent == null) return;
    const page = enter(node);
    try detach(node);
    try leave(page);
}

pub fn removeAll(parent: *Node) Error!void {
    if (parent.first_child == null) return;
    const page = enter(parent);
    if (page.observers.items.len == 0 and page.ranges.items.len == 0 and parent.shadow == null) {
        const doc = parent.document;
        const was_connected = parent.isConnected() and doc.has_view;
        if (doc.focused) |f| if (f != parent and parent.contains(f)) {
            doc.focused = null;
        };
        if (doc.hovered) |f| if (f != parent and parent.contains(f)) {
            doc.hovered = null;
        };
        if (doc.active) |f| if (f != parent and parent.contains(f)) {
            doc.active = null;
        };
        const index_active = parent.scope == .document and doc.index.is_active;
        var it = parent.first_child;
        parent.first_child = null;
        parent.last_child = null;
        while (it) |c| {
            const next = c.next;
            if (index_active) doc.index.treeChangedConnected(doc, c, .remove);
            c.parent = null;
            c.prev = null;
            c.next = null;
            if (c.scope != .detached) c.setScope(.detached);
            if (was_connected) {
                try internals.refreshLinked(page, c);
                try disconnectTree(page, c);
            } else {
                try internals.refreshTree(page, c);
            }
            it = next;
        }
        try changed(page, parent);
        if (was_connected and page.cascade.uses_validity) try page.cascade.stateChanged(parent, .validity);
        try leave(page);
        return;
    }
    while (parent.last_child) |c| try detach(c);
    try leave(page);
}

pub fn setAttribute(node: *Node, name: []const u8, value: ?[]const u8) Error!void {
    const page = enter(node);
    const old = node.attr(name);
    if (value == null and old == null) return leave(page);
    const stored: ?[]const u8 = if (value) |v| try page.keep(v) else null;
    if (stored) |v| {
        try node.setAttribute(page.arena.allocator(), if (old == null) try page.keep(name) else name, v);
    } else node.removeAttribute(name);
    node.document.version +%= 1;
    try record(node, .{ .attribute = name, .old = old });
    const same = if (old) |o| (if (stored) |v| std.mem.eql(u8, o, v) else false) else false;
    if (!same and node.document.has_view) {
        if (node.isConnected()) {
            try page.cascade.attributeChanged(node, name, old, stored);
            try validation.changed(node);
            page.needs_style = true;
        }
        if (affectsLayout(node)) {
            Cascade.markLayout(node);
            page.needs_layout = true;
        }
        try loading.attributeChanged(page, node, name, stored);
    }
    if (std.mem.startsWith(u8, name, "on")) try events.attributeHandler(page.engine.vm, node, name, stored);
    if (definitionOf(node)) |d| if (d.observes(name)) try page.engine.reactions.append(page.engine.gpa, .{ .node = node, .kind = .attribute, .name = try b.scratch(page.engine.vm).dupe(u8, name), .old = old, .new = stored });
    if (!same) try internals.attributeChanged(page, node, name);
    try leave(page);
}

fn affectsLayout(node: *const Node) bool {
    const e = node.element().?;
    if (e.namespace == .svg) return true;
    return switch (e.tag) {
        .img, .input, .canvas, .select, .option, .progress, .meter, .textarea, .iframe, .td, .th, .col, .ol, .li, .video => true,
        else => false,
    };
}

pub fn setData(node: *Node, data: []const u8) Error!void {
    const page = enter(node);
    const a = page.arena.allocator();
    const old = textOf(node);
    if (page.observers.items.len > 0) try record(node, .{ .data = true, .old = try b.scratch(page.engine.vm).dupe(u8, old) });
    switch (node.data) {
        .text => |*t| {
            if (data.len > 0 and @intFromPtr(data.ptr) >= @intFromPtr(t.items.ptr) and @intFromPtr(data.ptr) < @intFromPtr(t.items.ptr) + t.capacity) {
                const copy = try b.scratch(page.engine.vm).dupe(u8, data);
                t.clearRetainingCapacity();
                try t.appendSlice(a, copy);
            } else {
                t.clearRetainingCapacity();
                try t.appendSlice(a, data);
            }
        },
        .comment => |*t| t.* = try page.keep(data),
        else => {},
    }
    if (page.ranges.items.len > 0) @import("range.zig").dataChanged(page, node);
    node.document.version +%= 1;
    if (node.parent) |p| if (node.data == .text) {
        if (p.isTag(.style) and p.isConnected()) try page.styleElementChanged(p);
        if (p.isTag(.title)) page.title_changed = true;
        if (page.cascade.textChanged(p)) page.needs_style = true;
        Cascade.markLayout(p);
        page.needs_layout = true;
    };
    try leave(page);
}

pub fn textOf(node: *const Node) []const u8 {
    return switch (node.data) {
        .text => |t| t.items,
        .comment => |t| t,
        else => "",
    };
}

const Change = struct {
    added: []const *Node = &.{},
    removed: ?*Node = null,
    previous: ?*Node = null,
    next: ?*Node = null,
    attribute: ?[]const u8 = null,
    data: bool = false,
    old: ?[]const u8 = null,
};

fn record(target: *Node, change: Change) Error!void {
    const page = b.pageOfNode(target);
    for (page.observers.items) |o| {
        var wanted = false;
        var with_old = false;
        for (o.registrations.items) |r| {
            if (r.node != target and !(r.subtree and r.node.contains(target))) continue;
            if (change.attribute) |name| {
                if (!r.attributes) continue;
                if (r.filter) |filter| for (filter) |f| {
                    if (std.mem.eql(u8, f, name)) break;
                } else continue;
                with_old = with_old or r.attribute_old;
            } else if (change.data) {
                if (!r.character_data) continue;
                with_old = with_old or r.character_old;
            } else if (!r.child_list) continue;
            wanted = true;
        }
        if (!wanted) continue;
        const vm = page.engine.vm;
        const rec = try vm.newObjectWith(page.prototype(.MutationRecord), .object);
        const added = try vm.newArray(&.{});
        for (change.added) |n| try added.push(&vm.heap, try b.wrap(n));
        const removed = try vm.newArray(&.{});
        if (change.removed) |n| try removed.push(&vm.heap, try b.wrap(n));
        const kind = if (change.attribute != null) "attributes" else if (change.data) "characterData" else "childList";
        const fields = [_]struct { []const u8, Value }{
            .{ "type", try b.atom(vm, kind) },
            .{ "target", try b.wrap(target) },
            .{ "addedNodes", .object(added) },
            .{ "removedNodes", .object(removed) },
            .{ "previousSibling", try b.wrapOptional(change.previous) },
            .{ "nextSibling", try b.wrapOptional(change.next) },
            .{ "attributeName", if (change.attribute) |n| try b.atom(vm, n) else .null },
            .{ "attributeNamespace", .null },
            .{ "oldValue", if (with_old) try b.optionalText(vm, change.old) else .null },
        };
        for (fields) |f| try vm.putNamed(rec, f[0], f[1]);
        try o.records.append(vm.gpa, .object(rec));
        if (!page.engine.observers_scheduled) {
            page.engine.observers_scheduled = true;
            try js.promise.enqueue(vm, .{ .callback = .{ .function = page.notify_observers } });
        }
    }
}

pub fn notifyObservers(vm: *Vm, _: *const Call) Error!Value {
    const engine = b.engineOf(vm);
    engine.observers_scheduled = false;
    const pages = try b.scratch(vm).dupe(*Page, engine.pages.items);
    for (pages) |page| {
        const list = try b.scratch(vm).dupe(*Observer, page.observers.items);
        for (list) |o| {
            if (o.records.items.len == 0) continue;
            const records: Value = .object(try vm.newArray(o.records.items));
            o.records.clearRetainingCapacity();
            _ = try engine.callback(o.callback, .object(o.object), &.{ records, .object(o.object) });
        }
    }
    return .undefined;
}

fn constructObserver(vm: *Vm, c: *const Call) Error!Value {
    if (!c.isConstruct() or !Vm.isCallable(c.arg(0))) return vm.throwType("Failed to construct 'MutationObserver'", .{});
    const page = b.pageOf(vm);
    const o = try vm.gpa.create(Observer);
    const object = try vm.newObjectWith(page.prototype(.MutationObserver), .platform);
    o.* = .{ .page = page, .callback = c.arg(0), .object = object };
    object.data = .{ .host = .{ .class = &observer_class, .ptr = o } };
    return .object(object);
}

fn thisObserver(vm: *Vm, c: *const Call) Error!*Observer {
    return @ptrCast(@alignCast(b.hostPointer(c.this, &observer_class) orelse return vm.throwType("Illegal invocation", .{})));
}

fn observe(vm: *Vm, c: *const Call) Error!Value {
    const o = try thisObserver(vm, c);
    const node = try b.argNode(vm, c, 0);
    const options = c.arg(1);
    var r: Observer.Registration = .{
        .node = node,
        .child_list = try b.flag(vm, options, "childList"),
        .attributes = try b.flag(vm, options, "attributes"),
        .character_data = try b.flag(vm, options, "characterData"),
        .subtree = try b.flag(vm, options, "subtree"),
        .attribute_old = try b.flag(vm, options, "attributeOldValue"),
        .character_old = try b.flag(vm, options, "characterDataOldValue"),
        .filter = null,
    };
    const filter = try b.member(vm, options, "attributeFilter");
    if (filter.isObject()) {
        const a = o.page.arena.allocator();
        const list = try a.alloc([]const u8, @intCast(try vm.lengthOf(filter.asObject())));
        for (list, 0..) |*s, i| s.* = try a.dupe(u8, try b.string(vm, try vm.get(filter, .int(@intCast(i)))));
        r.filter = list;
    }
    if (r.filter != null or r.attribute_old) r.attributes = true;
    if (r.character_old) r.character_data = true;
    if (!r.child_list and !r.attributes and !r.character_data) return vm.throwType("The options object must set at least one of 'attributes', 'characterData', or 'childList' to true.", .{});
    for (o.registrations.items) |*old| if (old.node == node) {
        old.* = r;
        return .undefined;
    };
    if (o.registrations.items.len == 0) try o.page.observers.append(o.page.arena.allocator(), o);
    try o.registrations.append(vm.gpa, r);
    return .undefined;
}

fn disconnect(vm: *Vm, c: *const Call) Error!Value {
    const o = try thisObserver(vm, c);
    o.registrations.clearRetainingCapacity();
    o.records.clearRetainingCapacity();
    for (o.page.observers.items, 0..) |x, i| if (x == o) {
        _ = o.page.observers.orderedRemove(i);
        break;
    };
    return .undefined;
}

fn takeRecords(vm: *Vm, c: *const Call) Error!Value {
    const o = try thisObserver(vm, c);
    const list = try vm.newArray(o.records.items);
    o.records.clearRetainingCapacity();
    return .object(list);
}

pub fn installObserver(vm: *Vm, page: *Page) Error!void {
    const p = page.prototype(.MutationObserver);
    _ = try helpers.constructor(vm, "MutationObserver", constructObserver, 1, p);
    try helpers.methods(vm, p, &.{ .{ "observe", observe, 1 }, .{ "disconnect", disconnect, 0 }, .{ "takeRecords", takeRecords, 0 } });
    const registry = page.prototype(.CustomElementRegistry);
    try helpers.methods(vm, registry, &.{ .{ "define", define, 2 }, .{ "whenDefined", whenDefined, 1 }, .{ "get", getDefinition, 1 }, .{ "upgrade", upgradeTree, 1 } });
    try vm.define(vm.realm.global, .string(try vm.intern("customElements")), .object(try vm.newObjectWith(registry, .object)), .method);
}
