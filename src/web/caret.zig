const Page = @import("../Page.zig");
const b = @import("bind.zig");
const forms = @import("forms.zig");
const geometry = @import("geometry.zig");
const input = @import("input.zig");
const range = @import("range.zig");
const Vm = b.Vm;
const Value = b.Value;
const Call = b.Call;
const Error = b.Error;
const Node = b.Node;

fn beside(n: *Node) ?range.Point {
    return .{ .node = n.parent orelse return null, .offset = range.indexOf(n) };
}

fn visibleFrom(root: *Node, p: range.Point) ?range.Point {
    var at = p;
    while (at.node.topmost() != root) at = beside(at.node.topmost().host orelse return null) orelse return null;
    return at;
}

fn find(page: *Page, root: *Node, x: f32, y: f32, enters_fields: bool) Error!?range.Point {
    const hit = (try geometry.hitTest(page, x, y)) orelse return null;
    if (forms.isTextField(hit)) {
        if (!enters_fields) return visibleFrom(root, beside(hit) orelse return null);
        const value = try forms.valueOf(page.engine.scratch.allocator(), hit);
        return visibleFrom(root, .{ .node = hit, .offset = try input.fieldOffset(page, hit, value, x, y) });
    }
    const p = (try geometry.pointAt(page, x, y)) orelse return null;
    return visibleFrom(root, if (p.node.shadow != null) beside(p.node) orelse return null else p);
}

fn pointFor(vm: *Vm, n: *Node, x: Value, y: Value, enters_fields: bool) Error!?range.Point {
    const page = b.pageOfNode(n);
    if (!n.document.has_view) return null;
    return find(page, n, try b.float(vm, x), try b.float(vm, y), enters_fields);
}

pub fn rangeFromPoint(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisNode(vm, c);
    const p = (try pointFor(vm, n, c.arg(0), c.arg(1), false)) orelse return .null;
    return .object((try range.create(b.pageOfNode(n), p, p)).object.?);
}

fn caretPoint(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.argNode(vm, c, 0);
    const p = (try pointFor(vm, n, c.arg(1), c.arg(2), true)) orelse return .null;
    return .object(try vm.newArray(&.{ try b.wrap(p.node), .int(@intCast(p.offset)) }));
}

pub const functions = [_]@import("window.zig").NativeEntry{
    .{ "caretPoint", .{}, caretPoint },
};
