const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Tag = enum {
    unknown,
    a,
    address,
    applet,
    area,
    article,
    aside,
    audio,
    b,
    base,
    basefont,
    bdi,
    bdo,
    bgsound,
    big,
    blockquote,
    body,
    br,
    button,
    canvas,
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
    image,
    img,
    input,
    label,
    legend,
    li,
    link,
    listing,
    main,
    marquee,
    map,
    menu,
    meta,
    meter,
    nav,
    nobr,
    noembed,
    noframes,
    noscript,
    object,
    ol,
    optgroup,
    option,
    output,
    p,
    param,
    picture,
    plaintext,
    pre,
    progress,
    s,
    script,
    search,
    section,
    select,
    slot,
    small,
    source,
    span,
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
    video,
    wbr,
    xmp,

    pub fn fromName(name: []const u8) Tag {
        if (name.len == 0 or name.len > longest) return .unknown;
        var i = hash(name);
        while (by_name[i] != .unknown) : (i = (i + 1) % by_name.len) {
            if (same(@tagName(by_name[i]), name)) return by_name[i];
        }
        return .unknown;
    }

    const longest = 16;

    fn hash(name: []const u8) usize {
        const n = name.len;
        return (name[0] *% 31 + @as(usize, name[n - 1]) * 7 + @as(usize, name[n / 2]) * 131 + n * 37) % 512;
    }

    const by_name = blk: {
        @setEvalBranchQuota(20000);
        var t: [512]Tag = @splat(.unknown);
        for (std.enums.values(Tag)) |tag| {
            if (tag == .unknown) continue;
            const name = @tagName(tag);
            std.debug.assert(name.len <= longest);
            var i = hash(name);
            while (t[i] != .unknown) i = (i + 1) % t.len;
            t[i] = tag;
        }
        break :blk t;
    };

    test "every tag is found by its name" {
        for (std.enums.values(Tag)) |tag| try std.testing.expectEqual(tag, fromName(@tagName(tag)));
        try std.testing.expectEqual(.unknown, fromName("divs"));
        try std.testing.expectEqual(.unknown, fromName(""));
    }

    pub fn isVoid(tag: Tag) bool {
        return switch (tag) {
            .area, .base, .basefont, .bgsound, .br, .col, .embed, .hr, .img, .input, .link, .meta, .param, .source, .track, .wbr, .frame => true,
            else => false,
        };
    }
};

/// Compares short names without a call.
pub inline fn same(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    if (a.ptr == b.ptr or a.len == 0) return true;
    if (a.len > 16) return std.mem.eql(u8, a, b);
    if (a.len >= 8) return part(u64, a, 0) == part(u64, b, 0) and part(u64, a, a.len - 8) == part(u64, b, b.len - 8);
    if (a.len >= 4) return part(u32, a, 0) == part(u32, b, 0) and part(u32, a, a.len - 4) == part(u32, b, b.len - 4);
    return a[0] == b[0] and a[a.len / 2] == b[b.len / 2] and a[a.len - 1] == b[b.len - 1];
}

inline fn part(T: type, text: []const u8, at: usize) T {
    return @as(*align(1) const T, @ptrCast(text[at..].ptr)).*;
}

test "short names are compared whole" {
    var a: [20]u8 = undefined;
    for (&a, 0..) |*c, i| c.* = @intCast(i);
    for (0..a.len + 1) |n| {
        var b = a;
        try std.testing.expect(same(a[0..n], b[0..n]));
        for (0..n) |i| {
            b[i] ^= 0x40;
            try std.testing.expect(!same(a[0..n], b[0..n]));
            b[i] ^= 0x40;
        }
        if (n > 0) try std.testing.expect(!same(a[0..n], b[0 .. n - 1]));
    }
}

pub const Attribute = struct {
    name: []const u8,
    value: []const u8,
};

pub const Namespace = enum { html, svg, mathml, none };

pub const Element = struct {
    tag: Tag,
    name: []const u8,
    attributes: std.ArrayList(Attribute) = .empty,
    namespace: Namespace = .html,
    class_bloom: u64 = 0,
    class_value: ?[]const u8 = null,
    class_ready: bool = false,

    pub inline fn classMask(word: []const u8) u64 {
        var h: u64 = 0xcbf29ce484222325;
        for (word) |c| h = (h ^ c) *% 0x100000001b3;
        h ^= h >> 29;
        return (@as(u64, 1) << @truncate(h)) | (@as(u64, 1) << @truncate(h >> 6));
    }

    pub inline fn ensureClass(e: *Element) void {
        if (!e.class_ready) e.computeClass();
    }

    fn computeClass(e: *Element) void {
        e.class_ready = true;
        e.class_bloom = 0;
        e.class_value = null;
        for (e.attributes.items) |a| {
            if (a.name.len == 5 and std.mem.eql(u8, a.name, "class")) {
                e.class_value = a.value;
                var at: usize = 0;
                while (at < a.value.len) {
                    while (at < a.value.len and (a.value[at] == ' ' or (a.value[at] >= '\t' and a.value[at] <= '\r' and a.value[at] != 0x0b))) at += 1;
                    const start = at;
                    while (at < a.value.len and !(a.value[at] == ' ' or (a.value[at] >= '\t' and a.value[at] <= '\r' and a.value[at] != 0x0b))) at += 1;
                    if (at > start) e.class_bloom |= classMask(a.value[start..at]);
                }
                return;
            }
        }
    }
};

pub const Validity = enum { none, valid, invalid };

pub const State = struct {
    value: ?[]const u8 = null,
    checked: ?bool = null,
    indeterminate: bool = false,
    selection: [2]u32 = .{ 0, 0 },
    selection_set: bool = false,
    selection_backward: bool = false,
    scroll: [2]f32 = .{ 0, 0 },
    frame: ?*anyopaque = null,
    canvas: ?*anyopaque = null,
    media: ?*anyopaque = null,
    sheet: ?*anyopaque = null,
    adopted: ?*anyopaque = null,
    load: ?*anyopaque = null,
    script_done: bool = false,
    custom: ?*anyopaque = null,
    custom_state: enum(u8) { none, upgraded, failed, constructing } = .none,
    closed: bool = false,
    delegates_focus: bool = false,
    is_form_associated: bool = false,
    was_disabled: bool = false,
    was_edited: bool = false,
    form_owner: ?*Node = null,
    internals: ?*anyopaque = null,
    controls: ?*anyopaque = null,
    custom_states: []const []const u8 = &.{},
    validity: u16 = 0,
    validation_message: []const u8 = "",
};

pub const Node = struct {
    parent: ?*Node = null,
    first_child: ?*Node = null,
    last_child: ?*Node = null,
    prev: ?*Node = null,
    next: ?*Node = null,
    data: Data,
    document: *Document,
    wrapper: ?*anyopaque = null,
    listeners: ?*anyopaque = null,
    state: ?*State = null,
    shadow: ?*Node = null,
    host: ?*Node = null,
    content: ?*Node = null,
    computed: ?*const anyopaque = null,
    style_generation: u32 = 0,
    container_width: f32 = -1,
    box: ?*anyopaque = null,
    box_generation: u32 = 0,
    dirty: packed struct(u8) {
        style: bool = true,
        subtree: bool = false,
        child: bool = false,
        layout: bool = true,
        custom: bool = false,
        observed: bool = false,
        lead: bool = false,
        positions: bool = false,
    } = .{},
    scope: Scope = .detached,

    pub const Scope = enum(u8) { detached = 0, document = 1, shadow = 2 };

    pub const Data = union(enum) {
        document,
        fragment,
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
            if (same(a.name, name)) return a.value;
        }
        return null;
    }

    pub fn setAttribute(node: *Node, gpa: Allocator, name: []const u8, value: []const u8) Allocator.Error!void {
        const list = &node.data.element.attributes;
        if (name.len == 5 and std.mem.eql(u8, name, "class")) node.data.element.class_ready = false;
        if (std.mem.eql(u8, name, "id")) node.document.noteId(value);
        for (list.items) |*a| if (std.mem.eql(u8, a.name, name)) {
            const old = a.value;
            a.value = value;
            return node.document.index.attributeChanged(node, name, old, value);
        };
        try list.append(gpa, .{ .name = name, .value = value });
        node.document.index.attributeChanged(node, name, null, value);
    }

    pub fn removeAttribute(node: *Node, name: []const u8) void {
        const list = &node.data.element.attributes;
        if (name.len == 5 and std.mem.eql(u8, name, "class")) node.data.element.class_ready = false;
        for (list.items, 0..) |a, i| if (std.mem.eql(u8, a.name, name)) {
            const old = a.value;
            _ = list.orderedRemove(i);
            node.document.index.attributeChanged(node, name, old, null);
            return;
        };
    }

    pub fn append(parent: *Node, child: *Node) void {
        parent.insertBefore(child, null);
    }

    pub fn setScope(node: *Node, target: Scope) void {
        if (node.scope == target) return;
        const shadow_target: Scope = if (target == .detached) .detached else .shadow;
        var it: ?*Node = node;
        while (it) |n| : (it = n.following(node)) {
            n.scope = target;
            if (n.shadow) |s| s.setScope(shadow_target);
        }
    }

    pub fn insertBefore(parent: *Node, child: *Node, reference: ?*Node) void {
        child.remove();
        child.document = parent.document;
        if (child.data == .element and child.data.element.attributes.items.len > 0) if (child.attr("id")) |id| parent.document.noteId(id);
        child.parent = parent;
        child.next = reference;
        child.prev = if (reference) |r| r.prev else parent.last_child;
        if (child.prev) |p| p.next = child else parent.first_child = child;
        if (reference) |r| r.prev = child else parent.last_child = child;
        if (child.scope != parent.scope) child.setScope(parent.scope);
        if (parent.scope == .document and parent.document.index.is_active) parent.document.index.treeChangedConnected(parent.document, child, .add);
    }

    pub fn remove(node: *Node) void {
        const parent = node.parent orelse return;
        if (node.scope == .document and parent.document.index.is_active) parent.document.index.treeChangedConnected(parent.document, node, .remove);
        if (node.prev) |p| p.next = node.next else parent.first_child = node.next;
        if (node.next) |n| n.prev = node.prev else parent.last_child = node.prev;
        node.parent = null;
        node.prev = null;
        node.next = null;
        if (node.scope != .detached) node.setScope(.detached);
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

    pub fn ensureState(node: *Node) Allocator.Error!*State {
        if (node.state) |s| return s;
        const s = try node.document.arena.create(State);
        s.* = .{};
        node.state = s;
        return s;
    }

    pub fn isChecked(node: *const Node) bool {
        if (node.state) |s| if (s.checked) |c| return c;
        return node.attr(if (node.isTag(.option)) "selected" else "checked") != null;
    }

    pub fn isCustomControl(node: *const Node) bool {
        const s = node.state orelse return false;
        return s.is_form_associated and s.custom_state == .upgraded;
    }

    pub fn canBeDisabled(node: *const Node) bool {
        return switch (node.tag() orelse return false) {
            .input, .button, .select, .textarea, .option, .optgroup, .fieldset => true,
            else => node.isCustomControl(),
        };
    }

    pub fn isDisabled(node: *const Node) bool {
        if (!node.canBeDisabled()) return false;
        if (node.attr("disabled") != null) return true;
        if (node.isTag(.optgroup)) return false;
        if (node.isTag(.option)) if (node.parent) |p| {
            if (p.isTag(.optgroup) and p.attr("disabled") != null) return true;
            const select = if (p.isTag(.optgroup)) p.parent orelse return false else p;
            return select.isTag(.select) and select.isDisabled();
        };
        var child = node;
        while (child.parent) |p| : (child = p) {
            if (p.isTag(.fieldset) and p.attr("disabled") != null and !p.isFirstLegend(child)) return true;
        }
        return false;
    }

    fn isFirstLegend(fieldset: *const Node, child: *const Node) bool {
        if (!child.isTag(.legend)) return false;
        var it = fieldset.first_child;
        while (it) |n| : (it = n.next) if (n.isTag(.legend)) return n == child;
        return false;
    }

    pub fn topmost(node: *Node) *Node {
        var it = node;
        while (it.parent) |p| it = p;
        return it;
    }

    pub fn contains(node: *const Node, other: *const Node) bool {
        var it: ?*const Node = other;
        while (it) |n| : (it = n.parent) if (n == node) return true;
        return false;
    }

    pub fn isShadowRoot(node: *const Node) bool {
        return node.data == .fragment and node.host != null and node.host.?.shadow == node;
    }

    pub inline fn isConnected(node: *const Node) bool {
        return node.scope != .detached;
    }

    pub fn flatParent(node: *const Node) ?*Node {
        const parent = node.parent orelse return null;
        if (parent.isShadowRoot()) return parent.host;
        if (parent.shadow) |shadow| return findSlot(shadow, node.attr("slot") orelse "");
        return parent;
    }

    fn findSlot(shadow: *Node, name: []const u8) ?*Node {
        var it: ?*Node = shadow;
        while (it) |n| : (it = n.following(shadow)) {
            if (n.isTag(.slot) and std.mem.eql(u8, n.attr("name") orelse "", name)) return n;
        }
        return null;
    }

    pub const FlatChildren = struct {
        node: ?*Node,
        slot: ?[]const u8 = null,

        pub fn next(it: *FlatChildren) ?*Node {
            while (it.node) |n| {
                it.node = n.next;
                const name = it.slot orelse return n;
                if (isSlottable(n, name)) return n;
            }
            return null;
        }
    };

    fn isSlottable(n: *const Node, name: []const u8) bool {
        return switch (n.data) {
            .text => name.len == 0,
            .element => std.mem.eql(u8, n.attr("slot") orelse "", name),
            else => false,
        };
    }

    pub fn flatChildren(node: *Node) FlatChildren {
        if (node.shadow) |s| return .{ .node = s.first_child };
        if (node.isTag(.slot)) {
            const top = node.topmost();
            if (top.isShadowRoot()) {
                const name = node.attr("name") orelse "";
                var child = top.host.?.first_child;
                while (child) |c| : (child = c.next) if (isSlottable(c, name)) return .{ .node = c, .slot = name };
            }
        }
        return .{ .node = node.first_child };
    }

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
    arena: Allocator,
    root: *Node,
    quirks: bool = false,
    page: ?*anyopaque = null,
    has_view: bool = false,
    inert: ?*Document = null,
    version: u32 = 0,
    ids: std.StringHashMapUnmanaged(*Node) = .empty,
    known_ids: std.StaticBitSet(4096) = .empty,
    index: @import("Index.zig") = .{},
    focused: ?*Node = null,
    hovered: ?*Node = null,
    active: ?*Node = null,
    target: ?*Node = null,
    validity: ?*const fn (*const Node) Validity = null,

    pub fn create(arena: Allocator) Allocator.Error!*Document {
        const doc = try arena.create(Document);
        doc.* = .{ .arena = arena, .root = undefined };
        doc.root = try doc.createNode(.document);
        doc.root.scope = .document;
        return doc;
    }

    pub fn templateDocument(doc: *Document) Allocator.Error!*Document {
        if (doc.inert) |d| return d;
        const d = try create(doc.arena);
        d.quirks = doc.quirks;
        d.page = doc.page;
        d.inert = d;
        doc.inert = d;
        return d;
    }

    pub fn setPage(doc: *Document, page: *anyopaque) void {
        doc.page = page;
        if (doc.inert) |d| d.page = page;
    }

    pub fn createNode(doc: *Document, data: Node.Data) Allocator.Error!*Node {
        const node = try doc.arena.create(Node);
        node.* = .{ .data = data, .document = doc };
        return node;
    }

    pub fn noteId(doc: *Document, id: []const u8) void {
        doc.known_ids.set(std.hash.Wyhash.hash(0, id) % 4096);
    }

    pub fn mayHaveId(doc: *const Document, id: []const u8) bool {
        return doc.known_ids.isSet(std.hash.Wyhash.hash(0, id) % 4096);
    }

    pub fn createElement(doc: *Document, name: []const u8) Allocator.Error!*Node {
        return doc.createElementWithTag(name, .fromName(name));
    }

    pub fn createElementWithTag(doc: *Document, name: []const u8, tag_kind: Tag) Allocator.Error!*Node {
        const node = try doc.createNode(.{ .element = .{ .tag = tag_kind, .name = name } });
        if (tag_kind == .template) try doc.addTemplateContent(node);
        return node;
    }

    pub fn createForeign(doc: *Document, namespace: Namespace, name: []const u8) Allocator.Error!*Node {
        const is_svg = namespace == .svg;
        const tag: Tag = if (is_svg and std.mem.eql(u8, name, "svg")) .svg else if (is_svg and std.mem.eql(u8, name, "style")) .style else .unknown;
        return doc.createNode(.{ .element = .{ .tag = tag, .name = name, .namespace = namespace } });
    }

    fn addTemplateContent(doc: *Document, node: *Node) Allocator.Error!void {
        const content = try (try doc.templateDocument()).createNode(.fragment);
        content.host = node;
        node.content = content;
    }

    pub fn createText(doc: *Document, text: []const u8) Allocator.Error!*Node {
        const node = try doc.createNode(.{ .text = .empty });
        try node.data.text.appendSlice(doc.arena, text);
        return node;
    }

    pub fn createComment(doc: *Document, text: []const u8) Allocator.Error!*Node {
        return doc.createNode(.{ .comment = text });
    }

    pub fn clone(doc: *Document, node: *const Node, deep: bool) Allocator.Error!*Node {
        const copy = try doc.createNode(switch (node.data) {
            .document => .document,
            .fragment => .fragment,
            .doctype => |d| .{ .doctype = d },
            .comment => |c| .{ .comment = c },
            .text => |t| .{ .text = blk: {
                var list: std.ArrayList(u8) = .empty;
                try list.appendSlice(doc.arena, t.items);
                break :blk list;
            } },
            .element => |e| .{ .element = .{ .tag = e.tag, .name = e.name, .namespace = e.namespace, .attributes = blk: {
                var list: std.ArrayList(Attribute) = .empty;
                try list.appendSlice(doc.arena, e.attributes.items);
                break :blk list;
            } } },
        });
        if (node.content) |content| {
            try doc.addTemplateContent(copy);
            if (deep) try copy.content.?.document.cloneChildren(content, copy.content.?);
        }
        if (deep) try doc.cloneChildren(node, copy);
        return copy;
    }

    fn cloneChildren(doc: *Document, from: *const Node, to: *Node) Allocator.Error!void {
        var child = from.first_child;
        while (child) |c| : (child = c.next) to.append(try doc.clone(c, true));
    }

    pub fn find(doc: *const Document, t: Tag) ?*Node {
        var it: ?*Node = doc.root;
        while (it) |n| : (it = n.following(doc.root)) if (n.isTag(t)) return n;
        return null;
    }

    pub fn findFragment(doc: *const Document, name: []const u8) ?*Node {
        inline for (.{ "id", "name" }) |key| {
            var it: ?*Node = doc.root;
            while (it) |n| : (it = n.following(doc.root)) {
                if (n.attr(key)) |v| if (std.mem.eql(u8, v, name)) return n;
            }
        }
        return null;
    }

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

test "insert, move and remove keep links consistent" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const doc: *Document = try .create(arena.allocator());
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
