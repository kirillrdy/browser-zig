const std = @import("std");
const dom = @import("../dom.zig");
const Node = dom.Node;
const bidi = @import("../layout/bidi.zig");
const eql = std.ascii.eqlIgnoreCase;

const Attribute = enum { ltr, rtl, auto };

fn attributeOf(node: *const Node) ?Attribute {
    const value = node.attr("dir") orelse return null;
    if (eql(value, "ltr")) return .ltr;
    if (eql(value, "rtl")) return .rtl;
    return if (eql(value, "auto")) .auto else null;
}

pub fn isAuto(node: *const Node) bool {
    const attribute = attributeOf(node) orelse return node.isTag(.bdi);
    return attribute == .auto;
}

pub fn of(node: *const Node) ?bool {
    if (attributeOf(node)) |a| switch (a) {
        .ltr => return false,
        .rtl => return true,
        .auto => {},
    } else if (!node.isTag(.bdi)) return null;
    return firstStrong(node) == 1;
}

pub fn isRightToLeft(node: *const Node) bool {
    var it: ?*const Node = node;
    while (it) |n| : (it = n.flatParent()) if (n.data == .element) if (of(n)) |is_rtl| return is_rtl;
    return false;
}

fn firstStrong(node: *const Node) ?u1 {
    if (node.isTag(.input) or node.isTag(.textarea)) {
        if (node.state) |s| if (s.value) |v| return bidi.firstStrong(v);
        if (node.isTag(.input)) return bidi.firstStrong(node.attr("value") orelse "");
    }
    const top: *Node = @constCast(node);
    var it: ?*Node = top.following(top);
    while (it) |n| switch (n.data) {
        .text => |t| {
            if (bidi.firstStrong(t.items)) |found| return found;
            it = n.following(top);
        },
        .element => |e| it = if (attributeOf(n) != null) n.followingSkippingChildren(top) else switch (e.tag) {
            .bdi, .script, .style, .textarea, .input => n.followingSkippingChildren(top),
            else => n.following(top),
        },
        else => it = n.following(top),
    };
    return null;
}
