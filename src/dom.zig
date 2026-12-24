//! The document tree. Deliberately mutable and pointer-linked so that a script
//! engine can later hold references to nodes and edit the tree in place.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Elements the engine treats specially. Everything else is `.unknown`, and is
/// identified only by `Element.name`.
pub const Tag = enum {
    unknown,
    a,
    address,
    applet,
    area,
    article,
    aside,
    b,
    base,
    basefont,
    bgsound,
    big,
    blockquote,
    body,
    br,
    button,
    caption,
    center,
    code,
    col,
    colgroup,
    dd,
    details,
    dialog,
    dir,
    div,
    dl,
    dt,
    em,
    embed,
    fieldset,
    figcaption,
    figure,
    font,
    footer,
    form,
    frame,
    frameset,
    h1,
    h2,
    h3,
    h4,
    h5,
    h6,
    head,
    header,
    hgroup,
    hr,
    html,
    i,
    iframe,
    img,
    input,
    li,
    link,
    listing,
    main,
    marquee,
    menu,
    meta,
    nav,
    nobr,
    noembed,
    noframes,
    noscript,
    object,
    ol,
    optgroup,
    option,
    p,
    param,
    plaintext,
    pre,
    s,
    script,
    search,
    section,
    select,
    small,
    source,
    strike,
    strong,
    style,
    sub,
    summary,
    sup,
    svg,
    table,
    tbody,
    td,
    template,
    textarea,
    tfoot,
    th,
    thead,
    title,
    tr,
    track,
    tt,
    u,
    ul,
    wbr,
    xmp,

    pub fn fromName(name: []const u8) Tag {
        return std.meta.stringToEnum(Tag, name) orelse .unknown;
    }

    pub fn isVoid(tag: Tag) bool {
        return switch (tag) {
            .area, .base, .basefont, .bgsound, .br, .col, .embed, .hr, .img, .input, .link, .meta, .param, .source, .track, .wbr, .frame => true,
            else => false,
        };
    }
};

pub const Attribute = struct {
    name: []const u8,
    value: []const u8,
};

pub const Element = struct {
    tag: Tag,
    /// Lowercase tag name.
    name: []const u8,
    attributes: std.ArrayList(Attribute) = .empty,
};

pub const Node = struct {
    parent: ?*Node = null,
    first_child: ?*Node = null,
    last_child: ?*Node = null,
    prev: ?*Node = null,
    next: ?*Node = null,
    data: Data,

    pub const Data = union(enum) {
        document,
        doctype: []const u8,
        element: Element,
        text: std.ArrayList(u8),
        comment: []const u8,
    };

    pub fn element(node: *const Node) ?*const Element {
        return switch (node.data) {
            .element => |*e| e,
            else => null,
        };
    }

    /// The node's tag, or null when it is not an element.
    pub fn tag(node: *const Node) ?Tag {
        return switch (node.data) {
            .element => |*e| e.tag,
            else => null,
        };
    }

    pub fn isTag(node: *const Node, t: Tag) bool {
        return node.tag() == t;
    }

    pub fn attr(node: *const Node, name: []const u8) ?[]const u8 {
        const e = node.element() orelse return null;
        for (e.attributes.items) |a| {
            if (std.mem.eql(u8, a.name, name)) return a.value;
        }
        return null;
    }

    pub fn setAttribute(node: *Node, gpa: Allocator, name: []const u8, value: []const u8) Allocator.Error!void {
        const list = &node.data.element.attributes;
        for (list.items) |*a| if (std.mem.eql(u8, a.name, name)) {
            a.value = value;
            return;
        };
        try list.append(gpa, .{ .name = name, .value = value });
    }

    pub fn removeAttribute(node: *Node, name: []const u8) void {
        const list = &node.data.element.attributes;
        for (list.items, 0..) |a, i| if (std.mem.eql(u8, a.name, name)) {
            _ = list.orderedRemove(i);
            return;
        };
    }

    pub fn append(parent: *Node, child: *Node) void {
        parent.insertBefore(child, null);
    }

    /// Inserts `child` before `reference`, or last when `reference` is null.
    pub fn insertBefore(parent: *Node, child: *Node, reference: ?*Node) void {
        child.remove();
        child.parent = parent;
        child.next = reference;
        child.prev = if (reference) |r| r.prev else parent.last_child;
        if (child.prev) |p| p.next = child else parent.first_child = child;
        if (reference) |r| r.prev = child else parent.last_child = child;
    }

    /// Detaches the node from its parent, if it has one.
    pub fn remove(node: *Node) void {
        const parent = node.parent orelse return;
        if (node.prev) |p| p.next = node.next else parent.first_child = node.next;
        if (node.next) |n| n.prev = node.prev else parent.last_child = node.prev;
        node.parent = null;
        node.prev = null;
        node.next = null;
    }

    pub fn nextElement(node: *const Node) ?*Node {
        var it = node.next;
        while (it) |n| : (it = n.next) if (n.data == .element) return n;
        return null;
    }

    pub fn prevElement(node: *const Node) ?*Node {
        var it = node.prev;
        while (it) |n| : (it = n.prev) if (n.data == .element) return n;
        return null;
    }

    /// Next node in document order, staying inside `root`.
    pub fn following(node: *Node, root: *const Node) ?*Node {
        return node.first_child orelse node.followingSkippingChildren(root);
    }

    pub fn followingSkippingChildren(node: *Node, root: *const Node) ?*Node {
        var it = node;
        while (it != root) {
            if (it.next) |n| return n;
            it = it.parent orelse return null;
        }
        return null;
    }

    /// Nearest inclusive ancestor with the given tag.
    pub fn closest(node: *Node, t: Tag) ?*Node {
        var it: ?*Node = node;
        while (it) |n| : (it = n.parent) if (n.isTag(t)) return n;
        return null;
    }

    pub fn appendTextContent(node: *Node, gpa: Allocator, out: *std.ArrayList(u8)) Allocator.Error!void {
        var it: ?*Node = node;
        while (it) |n| : (it = n.following(node)) {
            if (n.data == .text) try out.appendSlice(gpa, n.data.text.items);
        }
    }
};

pub const Document = struct {
    /// Owns every node and string in the tree.
    arena: Allocator,
    root: *Node,
    quirks: bool = false,

    pub fn init(arena: Allocator) Allocator.Error!Document {
        const root = try arena.create(Node);
        root.* = .{ .data = .document };
        return .{ .arena = arena, .root = root };
    }

    pub fn createElement(doc: *Document, name: []const u8) Allocator.Error!*Node {
        const node = try doc.arena.create(Node);
        node.* = .{ .data = .{ .element = .{ .tag = .fromName(name), .name = name } } };
        return node;
    }

    pub fn createText(doc: *Document, text: []const u8) Allocator.Error!*Node {
        const node = try doc.arena.create(Node);
        node.* = .{ .data = .{ .text = .empty } };
        try node.data.text.appendSlice(doc.arena, text);
        return node;
    }

    pub fn createComment(doc: *Document, text: []const u8) Allocator.Error!*Node {
        const node = try doc.arena.create(Node);
        node.* = .{ .data = .{ .comment = text } };
        return node;
    }

    pub fn find(doc: *const Document, t: Tag) ?*Node {
        var it: ?*Node = doc.root;
        while (it) |n| : (it = n.following(doc.root)) if (n.isTag(t)) return n;
        return null;
    }

    /// Resolves a URL fragment: `id` first, then the legacy `<a name>`.
    pub fn findFragment(doc: *const Document, name: []const u8) ?*Node {
        inline for (.{ "id", "name" }) |key| {
            var it: ?*Node = doc.root;
            while (it) |n| : (it = n.following(doc.root)) {
                if (n.attr(key)) |v| if (std.mem.eql(u8, v, name)) return n;
            }
        }
        return null;
    }

    /// Title text with whitespace collapsed, or null when absent or empty.
    pub fn title(doc: *const Document, gpa: Allocator) Allocator.Error!?[]const u8 {
        const node = doc.find(.title) orelse return null;
        var raw: std.ArrayList(u8) = .empty;
        defer raw.deinit(gpa);
        try node.appendTextContent(gpa, &raw);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        var words = std.mem.tokenizeAny(u8, raw.items, " \t\r\n\x0c");
        while (words.next()) |w| {
            if (out.items.len > 0) try out.append(gpa, ' ');
            try out.appendSlice(gpa, w);
        }
        if (out.items.len == 0) return null;
        return try out.toOwnedSlice(gpa);
    }
};

/// Writes the tree in the indented format used by html5lib's tests.
pub fn dump(root: *const Node, w: *std.Io.Writer) std.Io.Writer.Error!void {
    var child = root.first_child;
    while (child) |c| : (child = c.next) try dumpNode(c, w, 0);
}

fn dumpNode(node: *const Node, w: *std.Io.Writer, depth: usize) std.Io.Writer.Error!void {
    try w.writeAll("| ");
    try w.splatByteAll(' ', depth * 2);
    switch (node.data) {
        .document => {},
        .doctype => |name| try w.print("<!DOCTYPE {s}>\n", .{name}),
        .comment => |text| try w.print("<!-- {s} -->\n", .{text}),
        .text => |text| try w.print("\"{s}\"\n", .{text.items}),
        .element => |e| {
            try w.print("<{s}>\n", .{e.name});
            for (e.attributes.items) |a| {
                try w.writeAll("| ");
                try w.splatByteAll(' ', depth * 2 + 2);
                try w.print("{s}=\"{s}\"\n", .{ a.name, a.value });
            }
        },
    }
    var child = node.first_child;
    while (child) |c| : (child = c.next) try dumpNode(c, w, depth + 1);
}

test "insert, move and remove keep links consistent" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var doc: Document = try .init(arena.allocator());
    const a = try doc.createElement("a");
    const b = try doc.createElement("b");
    const c = try doc.createElement("x-custom");
    doc.root.append(a);
    doc.root.append(c);
    doc.root.insertBefore(b, c);
    try std.testing.expect(a.next == b and b.next == c and c.prev == b);
    a.append(b);
    try std.testing.expect(a.next == c and c.prev == a and b.parent == a);
    a.remove();
    try std.testing.expect(doc.root.first_child == c and doc.root.last_child == c);
    try std.testing.expectEqual(Tag.unknown, c.tag().?);
}
