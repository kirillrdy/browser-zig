const std = @import("std");
const Allocator = std.mem.Allocator;
const Node = @import("../dom.zig").Node;

pub fn children(a: Allocator, out: *std.ArrayList(u8), parent: *Node, xml: bool) Allocator.Error!void {
    var it = parent.first_child;
    while (it) |n| : (it = n.next) try node(a, out, n, xml);
}

pub fn node(a: Allocator, out: *std.ArrayList(u8), n: *Node, xml: bool) Allocator.Error!void {
    switch (n.data) {
        .document, .fragment => try children(a, out, n, xml),
        .doctype => |d| try out.print(a, "<!DOCTYPE {s}>", .{d}),
        .comment => |c| try out.print(a, "<!--{s}-->", .{c}),
        .text => |t| {
            const raw = if (n.parent) |p| switch (p.tag() orelse .unknown) {
                .script, .style, .xmp, .iframe, .noembed, .noframes, .plaintext => !xml,
                else => false,
            } else false;
            if (raw) try out.appendSlice(a, t.items) else try escape(a, out, t.items, false);
        },
        .element => |*e| {
            try out.print(a, "<{s}", .{e.name});
            if (xml and n.isTag(.svg) and n.attr("xmlns") == null) try out.appendSlice(a, " xmlns=\"http://www.w3.org/2000/svg\"");
            for (e.attributes.items) |attribute| {
                try out.print(a, " {s}=\"", .{attribute.name});
                try escape(a, out, attribute.value, true);
                try out.append(a, '"');
            }
            if (xml and n.first_child == null) return out.appendSlice(a, "/>");
            try out.append(a, '>');
            if (e.namespace == .html and e.tag.isVoid()) return;
            try children(a, out, n.content orelse n, xml);
            try out.print(a, "</{s}>", .{e.name});
        },
    }
}

fn escape(a: Allocator, out: *std.ArrayList(u8), text: []const u8, attribute: bool) Allocator.Error!void {
    var i: usize = 0;
    while (i < text.len) : (i += 1) switch (text[i]) {
        '&' => try out.appendSlice(a, "&amp;"),
        '<' => if (attribute) try out.append(a, '<') else try out.appendSlice(a, "&lt;"),
        '>' => if (attribute) try out.append(a, '>') else try out.appendSlice(a, "&gt;"),
        '"' => if (attribute) try out.appendSlice(a, "&quot;") else try out.append(a, '"'),
        0xC2 => if (i + 1 < text.len and text[i + 1] == 0xA0) {
            try out.appendSlice(a, "&nbsp;");
            i += 1;
        } else try out.append(a, 0xC2),
        else => |c| try out.append(a, c),
    };
}
