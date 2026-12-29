const std = @import("std");
const Allocator = std.mem.Allocator;
const js = @import("../js/js.zig");
const dom = @import("../dom.zig");
const Page = @import("../Page.zig");
const Engine = @import("Engine.zig");
const events = @import("events.zig");
const links = @import("window_links.zig");
pub const Vm = js.Vm;
pub const Value = js.Value;
pub const Object = js.Object;
pub const Call = Vm.Call;
pub const Error = Vm.Error;
pub const Node = dom.Node;
const HostClass = js.object.HostClass;
const Heap = js.Heap;

pub const node_class: HostClass = .{ .name = "Node", .get = @import("collections.zig").formProperty, .trace = traceNode };
pub const window_class: HostClass = .{ .name = "Window", .trace = traceWindow, .finalize = finalizeWindow };
pub const target_class: HostClass = .{ .name = "EventTarget", .trace = traceTarget, .finalize = finalizeTarget };

fn traceNode(o: *Object, h: *Heap) void {
    const node = hostData(Node, o);
    const page: *Page = @ptrCast(@alignCast(node.document.page orelse return));
    if (page.window) |w| h.markCell(w);
    if (!node.isConnected()) {
        var p = node.parent;
        while (p) |anc| : (p = anc.parent) if (anc.wrapper) |w| {
            h.markCell(w);
            break;
        };
        var it = node.first_child;
        while (it) |child| {
            if (child.wrapper) |w| {
                h.markCell(w);
                it = child.followingSkippingChildren(node);
            } else {
                it = child.following(node);
            }
        }
    }
}

fn traceWindow(o: *Object, h: *Heap) void {
    const page: *Page = @ptrCast(@alignCast(o.data.host.ptr orelse return));
    page.trace(h);
}

fn finalizeWindow(o: *Object, _: Allocator) void {
    const page: *Page = @ptrCast(@alignCast(o.data.host.ptr orelse return));
    page.collected();
}

fn traceTarget(o: *Object, h: *Heap) void {
    const list: *events.Listeners = @ptrCast(@alignCast(o.data.host.ptr orelse return));
    list.trace(h);
}

fn finalizeTarget(o: *Object, gpa: Allocator) void {
    const list: *events.Listeners = @ptrCast(@alignCast(o.data.host.ptr orelse return));
    list.items.deinit(gpa);
    gpa.destroy(list);
}

pub fn pageOf(vm: *Vm) *Page {
    return @ptrCast(@alignCast(vm.realm.host.?));
}

pub fn engineOf(vm: *Vm) *Engine {
    return @ptrCast(@alignCast(vm.host.context.?));
}

pub fn scratch(vm: *Vm) Allocator {
    return engineOf(vm).scratch.allocator();
}

pub fn hostPointer(v: Value, class: *const HostClass) ?*anyopaque {
    if (!v.isObject()) return null;
    const o = v.asObject();
    if (o.class != .platform and o.class != .host) return null;
    if (class == &window_class and o.data.host.class == &links.link_class) return links.reach(o);
    if (o.data.host.class != class) return null;
    return o.data.host.ptr;
}

pub fn hostFrom(T: type, v: Value, class: *const HostClass) ?*T {
    return @ptrCast(@alignCast(hostPointer(v, class) orelse return null));
}

pub fn thisHost(T: type, vm: *Vm, v: Value, class: *const HostClass) Error!*T {
    return hostFrom(T, v, class) orelse vm.throwType("Illegal invocation", .{});
}

pub fn hostData(T: type, o: *const Object) *T {
    return @ptrCast(@alignCast(o.data.host.ptr.?));
}

pub fn newHost(vm: *Vm, prototype: ?*Object, kind: js.object.Class, class: *const HostClass, ptr: *anyopaque) Error!*Object {
    const o = try vm.newObjectWith(prototype, kind);
    o.data = .{ .host = .{ .class = class, .ptr = ptr } };
    return o;
}

/// The value kept on a wrapper under one of the engine's private symbols.
pub fn kept(wrapper: *Object, key: Value) ?Value {
    const e = wrapper.shape.find(key) orelse return null;
    return wrapper.slot(e.slot).*;
}

pub fn nodeFrom(v: Value) ?*Node {
    return hostFrom(Node, v, &node_class);
}

pub fn thisNode(vm: *Vm, c: *const Call) Error!*Node {
    if (nodeFrom(c.this)) |n| return n;
    return vm.throwType("Illegal invocation", .{});
}

pub fn thisElement(vm: *Vm, c: *const Call) Error!*Node {
    const n = try thisNode(vm, c);
    if (n.data == .element) return n;
    return vm.throwType("Illegal invocation", .{});
}

pub fn argNode(vm: *Vm, c: *const Call, i: usize) Error!*Node {
    return nodeFrom(c.arg(i)) orelse vm.throwType("parameter {d} is not of type 'Node'.", .{i + 1});
}

pub fn pageOfNode(node: *const Node) *Page {
    return @ptrCast(@alignCast(node.document.page.?));
}

pub fn wrap(node: *Node) Error!Value {
    if (node.wrapper) |w| return .object(@ptrCast(@alignCast(w)));
    return try pageOfNode(node).wrapNode(node);
}

pub fn wrapOptional(node: ?*Node) Error!Value {
    return try wrap(node orelse return .null);
}

pub fn string(vm: *Vm, v: Value) Error![]const u8 {
    const s = try vm.toString(v);
    return s.toUtf8(&vm.heap, scratch(vm));
}

pub fn wellFormed(vm: *Vm, v: Value) Error![]const u8 {
    const bytes = try string(vm, v);
    return std.unicode.wtf8ToUtf8LossyAlloc(scratch(vm), bytes) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidWtf8 => bytes,
    };
}

pub fn argString(vm: *Vm, c: *const Call, i: usize) Error![]const u8 {
    if (i >= c.args.len) return vm.throwType("{d} argument required, but only {d} present.", .{ i + 1, c.args.len });
    return string(vm, c.args[i]);
}

pub fn text(vm: *Vm, s: []const u8) Error!Value {
    return try vm.newString(s);
}

pub fn atom(vm: *Vm, s: []const u8) Error!Value {
    return .string(try vm.intern(s));
}

pub fn optionalText(vm: *Vm, s: ?[]const u8) Error!Value {
    return text(vm, s orelse return .null);
}

pub fn throwDom(vm: *Vm, name: []const u8, comptime format: []const u8, args: anytype) Error {
    const page = pageOf(vm);
    const message = try std.fmt.allocPrint(scratch(vm), format, args);
    const constructor = try vm.getNamed(.object(page.realm.global), "DOMException");
    if (!constructor.isObject()) return vm.throwType("{s}", .{message});
    return vm.throw(try vm.construct(constructor, &.{ try text(vm, message), try text(vm, name) }, constructor));
}

pub fn member(vm: *Vm, options: Value, name: []const u8) Error!Value {
    if (!options.isObject()) return .undefined;
    return try vm.get(options, .string(try vm.intern(name)));
}

pub fn flag(vm: *Vm, options: Value, name: []const u8) Error!bool {
    return (try member(vm, options, name)).truthy();
}

pub fn float(vm: *Vm, v: Value) Error!f32 {
    const d = try vm.toNumber(v);
    return if (std.math.isFinite(d)) @floatCast(std.math.clamp(d, -1e9, 1e9)) else 0;
}
