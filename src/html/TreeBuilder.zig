const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Node = dom.Node;
const Tag = dom.Tag;
const Tokenizer = @import("Tokenizer.zig");

const TreeBuilder = @This();

arena: Allocator,
doc: *dom.Document,
tokenizer: Tokenizer,
stack: std.ArrayList(*Node) = .empty,
formatting: std.ArrayList(?*Node) = .empty,
mode: Mode = .initial,
head: ?*Node = null,
skip_newline: bool = false,
is_fragment: bool = false,
floor: usize = 1,
inserted: ?Hook = null,

pub const Hook = struct {
    context: *anyopaque,
    call: *const fn (*anyopaque, *Node) Allocator.Error!void,
};

pub const Step = union(enum) { more, script: *Node, end };

const Mode = enum { initial, before_head, in_head, after_head, in_body };

const max_depth = 400;

pub fn init(doc: *dom.Document, input: []const u8) TreeBuilder {
    const bom = "\xEF\xBB\xBF";
    return .{
        .arena = doc.arena,
        .doc = doc,
        .tokenizer = .{ .arena = doc.arena, .input = std.mem.cutPrefix(u8, input, bom) orelse input },
    };
}

pub fn parse(arena: Allocator, input: []const u8) Allocator.Error!*dom.Document {
    const doc: *dom.Document = try .create(arena);
    var b: TreeBuilder = .init(doc, input);
    while (try b.step() != .end) {}
    return doc;
}

pub fn step(b: *TreeBuilder) Allocator.Error!Step {
    const token = try b.tokenizer.next();
    if (b.skip_newline) {
        b.skip_newline = false;
        if (token == .text and std.mem.startsWith(u8, token.text, "\n")) {
            if (token.text.len > 1) try b.process(.{ .text = token.text[1..] });
            return .more;
        }
    }
    const script: ?*Node = if (token == .end_tag and b.stack.items.len > 0 and b.current().isTag(.script) and std.mem.eql(u8, token.end_tag, "script")) b.current() else null;
    try b.process(token);
    if (token == .eof) return .end;
    return if (script) |s| .{ .script = s } else .more;
}

pub fn insertAhead(b: *TreeBuilder, text: []const u8) Allocator.Error!void {
    b.tokenizer.input = try std.mem.concat(b.arena, u8, &.{ text, b.tokenizer.input[b.tokenizer.pos..] });
    b.tokenizer.pos = 0;
}

pub fn parseFragment(doc: *dom.Document, context: *const Node, input: []const u8) Allocator.Error!*Node {
    var b: TreeBuilder = .init(doc, input);
    b.is_fragment = true;
    b.mode = .in_body;
    const html = try doc.createElement("html");
    try b.stack.append(b.arena, html);
    const chain: []const []const u8 = switch (context.tag() orelse .unknown) {
        .tbody => &.{ "table", "tbody" },
        .thead => &.{ "table", "thead" },
        .tfoot => &.{ "table", "tfoot" },
        .tr => &.{ "table", "tbody", "tr" },
        .colgroup => &.{ "table", "colgroup" },
        .table => &.{"table"},
        .template => &.{"template"},
        .select => &.{"select"},
        else => &.{"div"},
    };
    for (chain) |name| {
        const node = try doc.createElement(name);
        b.current().append(node);
        try b.stack.append(b.arena, node);
    }
    if (context.element()) |e| if (e.namespace != .html and !isIntegrationPoint(e)) {
        const node = try doc.createForeign(e.namespace, e.name);
        b.current().append(node);
        try b.stack.append(b.arena, node);
    };
    const base = b.current();
    b.floor = b.stack.items.len;
    switch (context.tag() orelse .unknown) {
        .script, .style, .xmp, .iframe, .noembed, .noframes => b.tokenizer.raw = .{ .end_tag = "\x00", .decode = false },
        .title, .textarea => b.tokenizer.raw = .{ .end_tag = "\x00", .decode = true },
        else => {},
    }
    while (try b.step() != .end) {}
    const from = base.content orelse base;
    const out = try from.document.createNode(.fragment);
    if (chain[0][0] == 't' and chain[0][1] == 'a') while (html.first_child) |c| {
        if (c == html.last_child and c.isTag(.table)) break;
        out.append(c);
    };
    while (from.first_child) |c| out.append(c);
    while (base.next) |c| out.append(c);
    return out;
}

fn isIntegrationPoint(e: *const dom.Element) bool {
    if (e.namespace != .svg) return false;
    for ([_][]const u8{ "foreignObject", "desc", "title" }) |n| if (std.mem.eql(u8, e.name, n)) return true;
    return false;
}

fn inForeign(b: *TreeBuilder) bool {
    const e = b.current().element() orelse return false;
    return e.namespace != .html and !isIntegrationPoint(e);
}

const svg_names = std.StaticStringMap([]const u8).initComptime(blk: {
    @setEvalBranchQuota(20000);
    const names = [_][]const u8{
        "altGlyph",            "altGlyphDef",         "altGlyphItem",      "animateColor",
        "animateMotion",       "animateTransform",    "clipPath",          "feBlend",
        "feColorMatrix",       "feComponentTransfer", "feComposite",       "feConvolveMatrix",
        "feDropShadow",        "feFlood",             "feFuncA",           "feFuncB",
        "feFuncG",             "feFuncR",             "feGaussianBlur",    "feImage",
        "feMerge",             "feMergeNode",         "feMorphology",      "feOffset",
        "feTile",              "feTurbulence",        "foreignObject",     "glyphRef",
        "linearGradient",      "radialGradient",      "textPath",          "viewBox",
        "preserveAspectRatio", "gradientUnits",       "gradientTransform", "patternUnits",
        "patternTransform",    "patternContentUnits", "clipPathUnits",     "maskUnits",
        "maskContentUnits",    "markerWidth",         "markerHeight",      "markerUnits",
        "refX",                "refY",                "spreadMethod",      "startOffset",
        "stdDeviation",        "textLength",          "lengthAdjust",      "pathLength",
        "baseFrequency",       "numOctaves",          "tableValues",       "attributeName",
        "repeatCount",         "keyTimes",            "keySplines",
    };
    var pairs: [names.len]struct { []const u8, []const u8 } = undefined;
    for (names, &pairs) |n, *p| {
        var lower: [n.len]u8 = undefined;
        for (n, &lower) |c, *l| l.* = std.ascii.toLower(c);
        const fixed = lower;
        p.* = .{ &fixed, n };
    }
    break :blk pairs;
});

fn foreignStartTag(b: *TreeBuilder, token: Tokenizer.Token.StartTag) Allocator.Error!void {
    const outer = b.current().element().?.namespace;
    const namespace: dom.Namespace = if (std.mem.eql(u8, token.name, "svg")) .svg else if (std.mem.eql(u8, token.name, "math")) .mathml else outer;
    const node = try b.doc.createForeign(namespace, if (namespace == .svg) svg_names.get(token.name) orelse token.name else token.name);
    node.data.element.attributes = token.attributes;
    if (namespace == .svg) for (node.data.element.attributes.items) |*a| {
        a.name = svg_names.get(a.name) orelse a.name;
    };
    b.insertNode(node);
    if (b.inserted) |hook| try hook.call(hook.context, node);
    if (!token.self_closing and b.stack.items.len < max_depth) try b.stack.append(b.arena, node);
}

fn current(b: *TreeBuilder) *Node {
    return b.stack.getLast();
}

fn isBlank(text: []const u8) bool {
    return std.mem.findNone(u8, text, " \t\r\n\x0c") == null;
}

fn process(b: *TreeBuilder, token: Tokenizer.Token) Allocator.Error!void {
    if (token == .comment) {
        const parent = if (b.stack.items.len == 0) b.doc.root else b.current();
        (parent.content orelse parent).append(try b.doc.createComment(token.comment));
        return;
    }
    if (token == .doctype) {
        if (b.mode != .initial) return;
        b.doc.root.append(try b.doc.createNode(.{ .doctype = token.doctype.name }));
        b.doc.quirks = token.doctype.quirks;
        b.mode = .before_head;
        try b.pushHtml(null);
        return;
    }
    if (b.mode == .initial) {
        if (token == .text and isBlank(token.text)) return;
        b.doc.quirks = true;
        b.mode = .before_head;
        try b.pushHtml(null);
    }
    if (token == .start_tag and std.mem.eql(u8, token.start_tag.name, "html")) {
        return b.mergeAttributes(b.stack.items[0], token.start_tag.attributes.items);
    }
    if (b.mode == .before_head) {
        switch (token) {
            .text => |text| if (isBlank(text)) return,
            .start_tag => |tag| if (std.mem.eql(u8, tag.name, "head")) {
                b.head = try b.insertElement(tag);
                b.mode = .in_head;
                return;
            },
            .end_tag => |name| switch (Tag.fromName(name)) {
                .head, .body, .html, .br => {},
                else => return,
            },
            else => {},
        }
        b.head = try b.insertNamed("head");
        b.mode = .in_head;
    }
    if (b.mode == .in_head) {
        if (try b.inHead(token)) return;
        while (b.current() != b.stack.items[0]) _ = b.stack.pop();
        b.mode = .after_head;
    }
    if (b.mode == .after_head) {
        switch (token) {
            .text => |text| if (isBlank(text)) return b.insertText(text),
            .start_tag => |tag| switch (Tag.fromName(tag.name)) {
                .body => {
                    _ = try b.insertElement(tag);
                    b.mode = .in_body;
                    return;
                },
                .head => return,
                .base, .basefont, .bgsound, .link, .meta, .noframes, .script, .style, .template, .title => {
                    try b.stack.append(b.arena, b.head.?);
                    _ = try b.inHead(token);
                    for (b.stack.items, 0..) |n, i| if (n == b.head.?) {
                        _ = b.stack.orderedRemove(i);
                        break;
                    };
                    return;
                },
                else => {},
            },
            .end_tag => |name| switch (Tag.fromName(name)) {
                .body, .html, .br => {},
                else => return,
            },
            else => {},
        }
        if (token == .end_tag or b.stack.items.len == 1) {
            b.stack.shrinkRetainingCapacity(1);
            _ = try b.insertNamed("body");
            b.mode = .in_body;
        }
    }
    try b.inBody(token);
}

fn pushHtml(b: *TreeBuilder, attributes: ?[]const dom.Attribute) Allocator.Error!void {
    const html = try b.doc.createElement("html");
    if (attributes) |a| try b.mergeAttributes(html, a);
    b.doc.root.append(html);
    try b.stack.append(b.arena, html);
}

fn mergeAttributes(b: *TreeBuilder, node: *Node, attributes: []const dom.Attribute) Allocator.Error!void {
    for (attributes) |a| {
        if (std.mem.eql(u8, a.name, "id")) node.document.noteId(a.value);
        if (node.attr(a.name) == null) try node.setAttribute(b.arena, a.name, a.value);
    }
}

fn inHead(b: *TreeBuilder, token: Tokenizer.Token) Allocator.Error!bool {
    switch (token) {
        .text => |text| {
            if (b.current() == b.head.? and !isBlank(text)) return false;
            try b.insertText(text);
        },
        .start_tag => |tag| switch (Tag.fromName(tag.name)) {
            .base, .basefont, .bgsound, .link, .meta => try b.insertVoid(tag),
            .title => try b.insertRaw(tag, true),
            .style, .script, .noframes => try b.insertRaw(tag, false),
            .noscript => if (b.doc.has_view) try b.insertRaw(tag, false) else {
                _ = try b.insertElement(tag);
            },
            .template => _ = try b.insertElement(tag),
            .head => {},
            else => {
                if (!b.stackHas(.template)) return false;
                try b.inBody(token);
            },
        },
        .end_tag => |name| switch (Tag.fromName(name)) {
            .head => return b.closeHead(),
            .body, .html, .br => return false,
            else => |tag| if (tag != .template and (tag == .unknown or !b.current().isTag(tag)) and b.stackHas(.template)) {
                try b.inBody(token);
            } else if (tag != .unknown and b.stackHas(tag)) b.popThrough(tag),
        },
        else => return false,
    }
    return true;
}

fn closeHead(b: *TreeBuilder) bool {
    b.stack.shrinkRetainingCapacity(1);
    b.mode = .after_head;
    return true;
}

fn inBody(b: *TreeBuilder, token: Tokenizer.Token) Allocator.Error!void {
    switch (token) {
        .text => |text| {
            if (!(b.inTableContext() and isBlank(text))) try b.reconstructFormatting();
            try b.insertText(text);
        },
        .start_tag => |tag| try b.bodyStartTag(tag),
        .end_tag => |name| try b.bodyEndTag(name),
        else => {},
    }
}

fn bodyStartTag(b: *TreeBuilder, token: Tokenizer.Token.StartTag) Allocator.Error!void {
    if (b.inForeign()) return b.foreignStartTag(token);
    const tag = token.tag;
    switch (tag) {
        .svg => {
            try b.reconstructFormatting();
            const node = try b.doc.createForeign(.svg, "svg");
            node.data.element.attributes = token.attributes;
            for (node.data.element.attributes.items) |*a| a.name = svg_names.get(a.name) orelse a.name;
            b.insertNode(node);
            if (b.inserted) |hook| try hook.call(hook.context, node);
            if (!token.self_closing) try b.stack.append(b.arena, node);
            return;
        },
        .image => {
            var img = token;
            img.name = "img";
            img.tag = .img;
            return b.bodyStartTag(img);
        },
        .head, .frameset, .frame => return,
        .body => {
            if (b.stack.items.len > 1) try b.mergeAttributes(b.stack.items[1], token.attributes.items);
            return;
        },
        .base, .basefont, .bgsound, .link, .meta, .param, .source, .track => return b.insertVoid(token),
        .title, .textarea => {
            try b.insertRaw(token, true);
            b.skip_newline = tag == .textarea;
            return;
        },
        .style, .script, .noframes, .noembed, .iframe, .xmp => {
            if (tag == .xmp) b.closeParagraph();
            return b.insertRaw(token, false);
        },
        .noscript => if (b.doc.has_view) return b.insertRaw(token, false),
        .plaintext => {
            b.closeParagraph();
            _ = try b.insertElement(token);
            b.tokenizer.raw = .{ .end_tag = "\x00", .decode = false };
            return;
        },

        .caption, .colgroup, .col, .tbody, .thead, .tfoot, .tr, .td, .th => return b.tableStartTag(token, tag),

        .address, .article, .aside, .blockquote, .center, .details, .dialog, .dir, .div, .dl, .fieldset, .figcaption, .figure, .footer, .header, .hgroup, .main, .menu, .nav, .ol, .p, .search, .section, .summary, .ul => {
            b.closeParagraph();
        },
        .h1, .h2, .h3, .h4, .h5, .h6 => {
            b.closeParagraph();
            if (isHeading(b.current().tag())) _ = b.stack.pop();
        },
        .pre, .listing => {
            b.closeParagraph();
            b.skip_newline = true;
        },
        .form => {
            if (b.stackHas(.form)) return;
            b.closeParagraph();
        },
        .li => {
            b.closeListItem(&.{.li});
            b.closeParagraph();
        },
        .dd, .dt => {
            b.closeListItem(&.{ .dd, .dt });
            b.closeParagraph();
        },
        .table => {
            if (!b.doc.quirks) b.closeParagraph();
            if (b.inTableContext()) b.popThrough(.table);
        },
        .hr => {
            b.closeParagraph();
            return b.insertVoid(token);
        },
        .button => if (b.inScope(.button, &.{})) b.popThrough(.button),
        .option, .optgroup => {
            if (b.current().isTag(.option)) _ = b.stack.pop();
            if (tag == .optgroup and b.current().isTag(.optgroup)) _ = b.stack.pop();
            try b.reconstructFormatting();
        },
        .a => {
            if (b.findFormatting(.a)) |old| {
                try b.adoptionAgency(.a);
                b.removeFormatting(old);
                b.removeFromStack(old);
            }
            return b.insertFormatting(token);
        },
        .nobr => {
            try b.reconstructFormatting();
            if (b.inScope(.nobr, &.{})) try b.adoptionAgency(.nobr);
            return b.insertFormatting(token);
        },
        .b, .big, .code, .em, .font, .i, .s, .small, .strike, .strong, .tt, .u => return b.insertFormatting(token),
        .applet, .marquee, .object => {
            try b.reconstructFormatting();
            try b.formatting.append(b.arena, null);
        },
        .area, .br, .embed, .img, .input, .wbr => {
            try b.reconstructFormatting();
            return b.insertVoid(token);
        },
        else => try b.reconstructFormatting(),
    }
    _ = try b.insertElement(token);
}

fn bodyEndTag(b: *TreeBuilder, name: []const u8) Allocator.Error!void {
    if (b.inForeign() or b.current().element().?.namespace != .html) {
        var i = b.stack.items.len;
        while (i > b.floor) {
            i -= 1;
            const e = b.stack.items[i].element().?;
            if (std.ascii.eqlIgnoreCase(e.name, name)) return b.stack.shrinkRetainingCapacity(i);
            if (e.namespace == .html) break;
        }
    }
    const tag: Tag = .fromName(name);
    switch (tag) {
        .body, .html, .head => {},
        .template => if (b.stackHas(.template)) b.popThrough(.template),
        .br => {
            try b.reconstructFormatting();
            try b.insertVoid(.{ .name = "br", .attributes = .empty, .self_closing = false });
        },
        .p => {
            if (!b.inScope(.p, &.{.button})) _ = try b.insertNamed("p");
            b.closeParagraph();
        },
        .li => if (b.inScope(.li, &.{ .ul, .ol })) b.popThrough(.li),
        .h1, .h2, .h3, .h4, .h5, .h6 => {
            for ([_]Tag{ .h1, .h2, .h3, .h4, .h5, .h6 }) |h| {
                if (b.inScope(h, &.{})) return b.popThrough(h);
            }
        },
        .a, .b, .big, .code, .em, .font, .i, .nobr, .s, .small, .strike, .strong, .tt, .u => try b.adoptionAgency(tag),
        .table, .tbody, .thead, .tfoot, .tr => if (b.inTableScope(tag)) b.popThrough(tag),
        .td, .th, .caption => if (b.inTableScope(tag)) {
            b.popThrough(tag);
            b.clearFormattingToMarker();
        },
        .applet, .marquee, .object => if (b.inScope(tag, &.{})) {
            b.popThrough(tag);
            b.clearFormattingToMarker();
        },
        .address, .article, .aside, .blockquote, .button, .center, .dd, .details, .dialog, .dir, .div, .dl, .dt, .fieldset, .figcaption, .figure, .footer, .form, .header, .hgroup, .listing, .main, .menu, .nav, .ol, .pre, .search, .section, .summary, .ul => {
            if (b.inScope(tag, &.{})) b.popThrough(tag);
        },
        else => b.closeOrdinary(name),
    }
}

fn closeOrdinary(b: *TreeBuilder, name: []const u8) void {
    var i = b.stack.items.len;
    while (i > b.floor) {
        i -= 1;
        const e = b.stack.items[i].element().?;
        if (std.mem.eql(u8, e.name, name)) return b.stack.shrinkRetainingCapacity(i);
        if (isSpecial(e.tag)) return;
    }
}

fn isTableStructure(tag: ?Tag) bool {
    return switch (tag orelse return false) {
        .table, .tbody, .thead, .tfoot, .tr, .colgroup => true,
        else => false,
    };
}

fn inTableContext(b: *TreeBuilder) bool {
    return isTableStructure(b.current().tag());
}

fn inTableScope(b: *TreeBuilder, tag: Tag) bool {
    var i = b.stack.items.len;
    while (i > 0) {
        i -= 1;
        const t = b.stack.items[i].tag();
        if (t == tag) return true;
        if (t == .table or t == .template) return false;
    }
    return false;
}

fn tableStartTag(b: *TreeBuilder, token: Tokenizer.Token.StartTag, tag: Tag) Allocator.Error!void {
    const in_template = !b.inTableScope(.table);
    if (in_template and !b.stackHas(.template)) return;
    const allowed: []const Tag = switch (tag) {
        .td, .th => &.{ .tr, .tbody, .thead, .tfoot, .table },
        .tr => &.{ .tbody, .thead, .tfoot, .table },
        .col => &.{ .colgroup, .table },
        else => &.{.table},
    };
    while (std.mem.findScalar(Tag, allowed, b.current().tag().?) == null and !b.current().isTag(.template) and b.stack.items.len > b.floor) {
        const popped = b.stack.pop().?;
        switch (popped.tag().?) {
            .td, .th, .caption => b.clearFormattingToMarker(),
            else => {},
        }
    }
    switch (tag) {
        .td, .th => {
            if (b.current().isTag(.table)) _ = try b.insertNamed("tbody");
            if (!b.current().isTag(.tr)) _ = try b.insertNamed("tr");
        },
        .tr => if (b.current().isTag(.table)) {
            _ = try b.insertNamed("tbody");
        },
        .col => {
            if (b.current().isTag(.table)) _ = try b.insertNamed("colgroup");
            return b.insertVoid(token);
        },
        else => {},
    }
    _ = try b.insertElement(token);
    if (tag == .td or tag == .th or tag == .caption) try b.formatting.append(b.arena, null);
}

const Place = struct { parent: *Node, before: ?*Node = null };

fn placeFor(b: *TreeBuilder, target: *Node, tag: ?Tag) Place {
    if (!isTableStructure(target.tag())) return .{ .parent = target };
    switch (tag orelse .unknown) {
        .caption, .colgroup, .col, .tbody, .thead, .tfoot, .tr, .td, .th, .script, .style, .template, .form => return .{ .parent = target },
        else => {},
    }
    var i = b.stack.items.len;
    while (i > 1) {
        i -= 1;
        const table = b.stack.items[i];
        if (!table.isTag(.table)) continue;
        if (table.parent) |parent| return .{ .parent = parent, .before = table };
        return .{ .parent = b.stack.items[i - 1] };
    }
    return .{ .parent = target };
}

fn insertNode(b: *TreeBuilder, node: *Node) void {
    const place = b.placeFor(b.current(), node.tag());
    (place.parent.content orelse place.parent).insertBefore(node, place.before);
}

fn insertText(b: *TreeBuilder, text: []const u8) Allocator.Error!void {
    const place: Place = if (isBlank(text)) .{ .parent = b.current() } else b.placeFor(b.current(), null);
    const parent = place.parent.content orelse place.parent;
    const prev = if (place.before) |n| n.prev else parent.last_child;
    if (prev) |p| if (p.data == .text) return p.data.text.appendSlice(b.arena, text);
    parent.insertBefore(try b.doc.createText(text), place.before);
}

fn insertElement(b: *TreeBuilder, token: Tokenizer.Token.StartTag) Allocator.Error!*Node {
    const node = try b.doc.createElementWithTag(token.name, token.tag);
    node.data.element.attributes = token.attributes;
    if (b.stack.items.len >= max_depth) _ = b.stack.pop();
    b.insertNode(node);
    if (b.inserted) |hook| try hook.call(hook.context, node);
    try b.stack.append(b.arena, node);
    return node;
}

fn insertNamed(b: *TreeBuilder, name: []const u8) Allocator.Error!*Node {
    return b.insertElement(.{ .name = name, .tag = .fromName(name), .attributes = .empty, .self_closing = false });
}

fn insertVoid(b: *TreeBuilder, token: Tokenizer.Token.StartTag) Allocator.Error!void {
    _ = try b.insertElement(token);
    _ = b.stack.pop();
}

fn insertRaw(b: *TreeBuilder, token: Tokenizer.Token.StartTag, decode: bool) Allocator.Error!void {
    const node = try b.insertElement(token);
    b.tokenizer.raw = .{ .end_tag = node.data.element.name, .decode = decode };
}

fn stackHas(b: *TreeBuilder, tag: Tag) bool {
    for (b.stack.items) |n| if (n.isTag(tag)) return true;
    return false;
}

fn inScope(b: *TreeBuilder, tag: Tag, extra: []const Tag) bool {
    var i = b.stack.items.len;
    while (i > 0) {
        i -= 1;
        const t = b.stack.items[i].tag().?;
        if (t == tag) return true;
        switch (t) {
            .applet, .caption, .html, .table, .td, .th, .marquee, .object, .template => return false,
            else => if (std.mem.findScalar(Tag, extra, t) != null) return false,
        }
    }
    return false;
}

fn popThrough(b: *TreeBuilder, tag: Tag) void {
    while (b.stack.items.len > b.floor) if (b.stack.pop().?.isTag(tag)) return;
}

fn removeFromStack(b: *TreeBuilder, node: *Node) void {
    if (std.mem.findScalar(*Node, b.stack.items, node)) |i| _ = b.stack.orderedRemove(i);
}

fn closeParagraph(b: *TreeBuilder) void {
    if (b.inScope(.p, &.{.button})) b.popThrough(.p);
}

fn closeListItem(b: *TreeBuilder, tags: []const Tag) void {
    var i = b.stack.items.len;
    while (i > b.floor) {
        i -= 1;
        const t = b.stack.items[i].tag().?;
        if (std.mem.findScalar(Tag, tags, t) != null) return b.stack.shrinkRetainingCapacity(i);
        if (isSpecial(t) and t != .address and t != .div and t != .p) return;
    }
}

fn isHeading(tag: ?Tag) bool {
    return switch (tag orelse return false) {
        .h1, .h2, .h3, .h4, .h5, .h6 => true,
        else => false,
    };
}

fn isSpecial(tag: Tag) bool {
    return switch (tag) {
        .unknown, .a, .b, .big, .code, .dialog, .em, .font, .i, .nobr, .optgroup, .option, .s, .small, .strike, .strong, .sub, .sup, .svg, .tt, .u => false,
        else => true,
    };
}

fn insertFormatting(b: *TreeBuilder, token: Tokenizer.Token.StartTag) Allocator.Error!void {
    try b.reconstructFormatting();
    const node = try b.insertElement(token);
    var identical: usize = 0;
    var i = b.formatting.items.len;
    while (i > 0) {
        i -= 1;
        const entry = b.formatting.items[i] orelse break;
        if (!sameElement(entry, node)) continue;
        identical += 1;
        if (identical == 3) {
            _ = b.formatting.orderedRemove(i);
            break;
        }
    }
    try b.formatting.append(b.arena, node);
}

fn sameElement(a: *Node, b: *Node) bool {
    const x = a.element().?;
    const y = b.element().?;
    if (x.tag != y.tag or x.attributes.items.len != y.attributes.items.len) return false;
    for (x.attributes.items) |attribute| {
        if (!std.mem.eql(u8, b.attr(attribute.name) orelse return false, attribute.value)) return false;
    }
    return true;
}

fn cloneElement(b: *TreeBuilder, node: *Node) Allocator.Error!*Node {
    const e = node.element().?;
    const copy = try node.document.createElement(e.name);
    try copy.data.element.attributes.appendSlice(b.arena, e.attributes.items);
    return copy;
}

fn reconstructFormatting(b: *TreeBuilder) Allocator.Error!void {
    const list = b.formatting.items;
    var i = list.len;
    while (i > 0) : (i -= 1) {
        const entry = list[i - 1] orelse break;
        if (std.mem.findScalar(*Node, b.stack.items, entry) != null) break;
    }
    while (i < list.len) : (i += 1) {
        const copy = try b.cloneElement(list[i].?);
        if (b.stack.items.len >= max_depth) _ = b.stack.pop();
        b.insertNode(copy);
        try b.stack.append(b.arena, copy);
        list[i] = copy;
    }
}

fn clearFormattingToMarker(b: *TreeBuilder) void {
    while (b.formatting.pop()) |entry| if (entry == null) return;
}

fn findFormatting(b: *TreeBuilder, tag: Tag) ?*Node {
    var i = b.formatting.items.len;
    while (i > 0) {
        i -= 1;
        const entry = b.formatting.items[i] orelse return null;
        if (entry.isTag(tag)) return entry;
    }
    return null;
}

fn formattingIndex(b: *TreeBuilder, node: *Node) ?usize {
    for (b.formatting.items, 0..) |entry, i| if (entry == node) return i;
    return null;
}

fn removeFormatting(b: *TreeBuilder, node: *Node) void {
    if (b.formattingIndex(node)) |i| _ = b.formatting.orderedRemove(i);
}

fn adoptionAgency(b: *TreeBuilder, tag: Tag) Allocator.Error!void {
    for (0..8) |_| {
        const fmt = b.findFormatting(tag) orelse return b.closeOrdinary(@tagName(tag));
        const fmt_index = std.mem.findScalar(*Node, b.stack.items, fmt) orelse return b.removeFormatting(fmt);
        if (!b.inScope(tag, &.{})) return;

        const block_index = for (b.stack.items[fmt_index + 1 ..], fmt_index + 1..) |n, i| {
            if (isSpecial(n.tag().?)) break i;
        } else {
            b.stack.shrinkRetainingCapacity(fmt_index);
            return b.removeFormatting(fmt);
        };
        const block = b.stack.items[block_index];
        const ancestor = b.stack.items[fmt_index - 1];
        var bookmark = b.formattingIndex(fmt).?;

        var last = block;
        var i = block_index;
        var steps: usize = 0;
        while (i - 1 != fmt_index) {
            i -= 1;
            steps += 1;
            const node = b.stack.items[i];
            var list_index = b.formattingIndex(node);
            if (steps > 3) if (list_index) |at| {
                _ = b.formatting.orderedRemove(at);
                if (at < bookmark) bookmark -= 1;
                list_index = null;
            };
            const at = list_index orelse {
                _ = b.stack.orderedRemove(i);
                continue;
            };
            const copy = try b.cloneElement(node);
            b.formatting.items[at] = copy;
            b.stack.items[i] = copy;
            if (last == block) bookmark = at + 1;
            copy.append(last);
            last = copy;
        }
        last.remove();
        const place = b.placeFor(ancestor, last.tag());
        place.parent.insertBefore(last, place.before);

        const copy = try b.cloneElement(fmt);
        while (block.first_child) |c| copy.append(c);
        block.append(copy);
        const old = b.formattingIndex(fmt).?;
        _ = b.formatting.orderedRemove(old);
        if (old < bookmark) bookmark -= 1;
        try b.formatting.insert(b.arena, bookmark, copy);
        b.removeFromStack(fmt);
        const at = std.mem.findScalar(*Node, b.stack.items, block).?;
        try b.stack.insert(b.arena, at + 1, copy);
    }
}

fn expectBody(input: []const u8, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const doc = try parse(arena.allocator(), input);
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    try compact(doc.find(.body).?, &out.writer);
    try std.testing.expectEqualStrings(expected, out.written());
}

fn compact(node: *const Node, w: *std.Io.Writer) !void {
    var child = node.first_child;
    while (child) |c| : (child = c.next) switch (c.data) {
        .text => |t| try w.writeAll(t.items),
        .element => |e| {
            try w.print("<{s}>", .{e.name});
            if (c.first_child != null) {
                try w.writeByte('(');
                try compact(c, w);
                try w.writeByte(')');
            }
        },
        else => {},
    };
}

test "implied structure and implied end tags" {
    try expectBody("hi", "hi");
    try expectBody("<p>a<p>b<div>c</div>", "<p>(a)<p>(b)<div>(c)");
    try expectBody("<ul><li>a<li>b<ul><li>c</ul></ul>", "<ul>(<li>(a)<li>(b<ul>(<li>(c))))");
    try expectBody("<dl><dt>a<dd>b<dt>c</dl>", "<dl>(<dt>(a)<dd>(b)<dt>(c))");
    try expectBody("<h1>a</h2>b", "<h1>(a)b");
    try expectBody("a</p>b", "a<p>b");
    try expectBody("<!doctype html><title>x</title><pre>\n\nq</pre>", "<pre>(\nq)");
}

test "tables" {
    try expectBody("<table><tr><td>a<td>b<tr><td>c</table>d", "<table>(<tbody>(<tr>(<td>(a)<td>(b))<tr>(<td>(c))))d");
    try expectBody("<table><td>a</td>oops</table>", "oops<table>(<tbody>(<tr>(<td>(a))))");
    try expectBody("<table><tr><td><table><tr><td>x</table>y</table>", "<table>(<tbody>(<tr>(<td>(<table>(<tbody>(<tr>(<td>(x))))y))))");
}

test "misnested formatting" {
    try expectBody("<b>1<i>2</b>3</i>", "<b>(1<i>(2))<i>(3)");
    try expectBody("<b><p>1</b>2</p>", "<b><p>(<b>(1)2)");
    try expectBody("<p><b>1<p>2", "<p>(<b>(1))<p>(<b>(2))");
    try expectBody("<a>1<a>2", "<a>(1)<a>(2)");
    try expectBody("<b>1<i>2<p>3</b>4", "<b>(1<i>(2))<i>(<p>(<b>(3)4))");
}

test "head content" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const doc = try parse(arena.allocator(), "<!doctype html><html lang=en><meta charset=x><title> A\n &amp; B </title></head><style>p{}</style><body class=k>x");
    try std.testing.expect(!doc.quirks);
    try std.testing.expectEqualStrings("A & B", (try doc.title(arena.allocator())).?);
    try std.testing.expect(doc.find(.style).?.parent.?.isTag(.head));
    try std.testing.expectEqualStrings("k", doc.find(.body).?.attr("class").?);
    try std.testing.expectEqualStrings("x", doc.find(.body).?.first_child.?.data.text.items);
}

test "random tag soup keeps the tree sound" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const parts = [_][]const u8{
        "<b>",         "</b>",   "<p>",      "</p>",      "<table>", "</table>", "<tr>",     "<td>",     "</td>",    "<a>",    "</a>",     "<div>",    "</div>",
        "<i>",         "</i>",   "<li>",     "<ul>",      "</ul>",   "x",        " ",        "<title>",  "</title>", "<head>", "</head>",  "<body>",   "<html>",
        "<caption>",   "<col>",  "<object>", "</object>", "<style>", "</style>", "<button>", "<!--c-->", "<h1>",     "</h2>",  "<select>", "<option>", "<template>",
        "</template>", "<form>", "</form>",  "<svg>",     "<path/>", "<nobr>",   "<br>",     "</tr>",
    };
    var prng: std.Random.DefaultPrng = .init(7);
    for (0..3000) |_| {
        defer _ = arena.reset(.retain_capacity);
        var input: std.ArrayList(u8) = .empty;
        for (0..prng.random().uintLessThan(usize, 60)) |_| {
            try input.appendSlice(arena.allocator(), parts[prng.random().uintLessThan(usize, parts.len)]);
        }
        const doc = try parse(arena.allocator(), input.items);
        var count: usize = 0;
        var it: ?*Node = doc.root;
        while (it) |n| : (it = n.following(doc.root)) {
            count += 1;
            try std.testing.expect(count < 100_000);
            var c = n.first_child;
            while (c) |x| : (c = x.next) try std.testing.expect(x.parent == n);
        }
    }
}
