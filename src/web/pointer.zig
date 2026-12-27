const Page = @import("../Page.zig");
const b = @import("bind.zig");
const events = @import("events.zig");
const Vm = b.Vm;
const Value = b.Value;
const Call = b.Call;
const Error = b.Error;
const Node = b.Node;

pub const mouse_id = 1;

pub const Capture = struct {
    node: ?*Node = null,
    pending: ?*Node = null,
    page: ?*Page = null,
    is_down: bool = false,

    pub fn forget(c: *Capture) void {
        c.* = .{ .is_down = c.is_down };
    }
};

pub fn process(capture: *Capture) Error!void {
    if (capture.pending) |n| if (!n.isConnected()) {
        capture.pending = null;
    };
    const old = capture.node;
    const new = capture.pending;
    if (old == new) return;
    capture.node = new;
    if (old) |n| try fire(n, "lostpointercapture");
    if (new) |n| if (capture.pending == n) try fire(n, "gotpointercapture");
}

fn fire(n: *Node, name: []const u8) Error!void {
    const page = b.pageOfNode(n);
    if (page.detached) return;
    _ = try events.fire(page, try b.wrap(n), "PointerEvent", name, .{ .bubbles = true, .composed = true, .fields = &.{
        .{ "pointerId", .int(mouse_id) },
        .{ "pointerType", try b.atom(page.engine.vm, "mouse") },
        .{ "isPrimary", .true },
    } });
}

fn checkId(vm: *Vm, c: *const Call, name: []const u8) Error!void {
    if (try vm.toInt32(c.arg(0)) == mouse_id) return;
    return b.throwDom(vm, "NotFoundError", "Failed to execute '{s}' on 'Element': No active pointer with the given id is found.", .{name});
}

pub fn set(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    try checkId(vm, c, "setPointerCapture");
    if (!n.isConnected()) return b.throwDom(vm, "InvalidStateError", "Failed to execute 'setPointerCapture' on 'Element': InvalidStateError", .{});
    const capture = &b.engineOf(vm).capture;
    if (!capture.is_down) return .undefined;
    capture.pending = n;
    capture.page = b.pageOfNode(n);
    return .undefined;
}

pub fn release(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    try checkId(vm, c, "releasePointerCapture");
    const capture = &b.engineOf(vm).capture;
    if (capture.pending == n) capture.pending = null;
    return .undefined;
}

pub fn has(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    return .boolean(try vm.toInt32(c.arg(0)) == mouse_id and b.engineOf(vm).capture.pending == n);
}
