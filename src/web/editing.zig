const std = @import("std");
const Page = @import("../Page.zig");
const b = @import("bind.zig");
const events = @import("events.zig");
const tree = @import("tree.zig");
const forms = @import("forms.zig");
const graphemes = @import("../font/graphemes.zig");
const nodes = @import("nodes.zig");
const range = @import("range.zig");
const Point = range.Point;
const Value = b.Value;
const Error = b.Error;
const Node = b.Node;

const Input = struct { kind: []const u8, data: ?[]const u8 = null };

fn fire(page: *Page, target: *Node, name: []const u8, input: Input, cancelable: bool) Error!bool {
    const vm = page.engine.vm;
    return events.fire(page, try b.wrap(target), "InputEvent", name, .{ .bubbles = true, .composed = true, .cancelable = cancelable, .fields = &.{
        .{ "inputType", try b.atom(vm, input.kind) },
        .{ "data", try b.optionalText(vm, input.data) },
    } });
}

/// Has the selection and the element that is edited, unless there is none or the page prevents the change.
fn begin(page: *Page, input: Input) Error!?struct { *range.Range, *Node } {
    const r = page.selection orelse return null;
    const host = Page.editingHost(r.start.node) orelse return null;
    return if (try fire(page, host, "beforeinput", input, true)) .{ r, host } else null;
}

pub fn command(page: *Page, name: []const u8, value: []const u8) Error!bool {
    const eql = std.ascii.eqlIgnoreCase;
    if (eql(name, "insertText")) return insertText(page, value);
    if (eql(name, "delete")) return delete(page, false);
    if (eql(name, "forwardDelete")) return delete(page, true);
    if (eql(name, "insertParagraph")) return insertBreak(page, true);
    if (eql(name, "insertLineBreak")) return insertBreak(page, false);
    if (eql(name, "selectAll")) {
        try selectAll(page);
        return true;
    }
    return false;
}

pub fn selectAll(page: *Page) Error!void {
    if (page.document.focused) |n| if (forms.isTextField(n)) {
        const s = try n.ensureState();
        s.selection = .{ 0, @intCast(forms.utf16Length(try forms.valueOf(b.scratch(page.engine.vm), n))) };
        page.needs_paint = true;
        return;
    };
    const host = host: {
        if (page.selection) |r| if (Page.editingHost(r.start.node)) |h| break :host h;
        break :host page.document.find(.body) orelse return;
    };
    try range.select(page, .{ .node = host, .offset = 0 }, .{ .node = host, .offset = range.length(host) });
}

fn field(page: *Page) ?*Node {
    const n = page.document.focused orelse return null;
    if (!forms.isTextField(n) or n.attr("readonly") != null or forms.isDisabled(n)) return null;
    return n;
}

fn allowed(n: *const Node, old: []const u8, start: u32, end: u32, new: []const u8) []const u8 {
    const most = std.fmt.parseInt(u31, n.attr("maxlength") orelse return new, 10) catch return new;
    const kept = forms.utf16Length(old) -| (end - start);
    return new[0..forms.byteOffset(new, @as(usize, most) -| kept)];
}

fn replaceInField(page: *Page, n: *Node, start: u32, end: u32, wanted: []const u8, input: Input) Error!bool {
    if (!try fire(page, n, "beforeinput", input, true)) return false;
    const a = b.scratch(page.engine.vm);
    const old = try forms.valueOf(a, n);
    const new = allowed(n, old, start, end, wanted);
    const joined = try std.mem.concat(a, u8, &.{ old[0..forms.byteOffset(old, start)], new, old[forms.byteOffset(old, end)..] });
    try forms.setValue(n, joined);
    (try n.ensureState()).was_edited = true;
    try @import("validation.zig").changed(n);
    const at = start + @as(u32, @intCast(forms.utf16Length(new)));
    (try n.ensureState()).selection = .{ at, at };
    _ = try fire(page, n, "input", input, false);
    return true;
}

pub fn insertText(page: *Page, text: []const u8) Error!bool {
    const vm = page.engine.vm;
    const input: Input = .{ .kind = "insertText", .data = text };
    if (field(page)) |n| {
        const s = (try n.ensureState()).selection;
        return replaceInField(page, n, s[0], s[1], text, input);
    }
    const r, const host = try begin(page, input) orelse return false;
    try range.deleteContents(vm, r);
    var p = descend(r.start);
    if (p.node.data != .text) {
        const new = try page.document.createText("");
        const reference = range.childAt(p.node, p.offset);
        try tree.insert(vm, p.node, new, reference);
        if (reference) |x| if (x.isTag(.br) and x.next == null) try tree.remove(x);
        p = .{ .node = new, .offset = 0 };
    }
    try nodes.replaceData(vm, p.node, p.offset, 0, text);
    const after: Point = .{ .node = p.node, .offset = p.offset + @as(u32, @intCast(forms.utf16Length(text))) };
    try range.select(page, after, after);
    _ = try fire(page, host, "input", input, false);
    return true;
}

fn descend(p: Point) Point {
    if (p.node.data == .text) return p;
    if (p.offset > 0) if (range.childAt(p.node, p.offset - 1)) |n| if (n.data == .text) return .{ .node = n, .offset = range.length(n) };
    if (range.childAt(p.node, p.offset)) |n| if (n.data == .text) return .{ .node = n, .offset = 0 };
    return p;
}

pub fn step(page: *Page, from: Point, forward: bool) ?Point {
    const p = descend(from);
    const host = Page.editingHost(p.node) orelse page.document.root;
    if (p.node.data == .text) {
        const text = tree.textOf(p.node);
        const at = forms.byteOffset(text, p.offset);
        if (forward and at < text.len) return .{ .node = p.node, .offset = @intCast(forms.unitOffset(text, graphemes.next(text, at))) };
        if (!forward and at > 0) return .{ .node = p.node, .offset = @intCast(forms.unitOffset(text, graphemes.previous(text, at))) };
    }
    var previous: ?*Node = null;
    var it: ?*Node = host;
    var passed = false;
    while (it) |n| : (it = n.following(host)) {
        if (n == p.node) {
            passed = true;
            if (!forward) break;
            continue;
        }
        if (n.data != .text or n.data.text.items.len == 0) continue;
        if (forward and passed) return .{ .node = n, .offset = 0 };
        previous = n;
    }
    if (forward) return null;
    const n = previous orelse return null;
    return .{ .node = n, .offset = range.length(n) };
}

pub fn delete(page: *Page, forward: bool) Error!bool {
    const vm = page.engine.vm;
    const input: Input = .{ .kind = if (forward) "deleteContentForward" else "deleteContentBackward" };
    if (field(page)) |n| {
        var s = (try n.ensureState()).selection;
        if (s[0] == s[1]) {
            const text = try forms.valueOf(b.scratch(vm), n);
            const at = forms.byteOffset(text, s[0]);
            if (forward) {
                if (at >= text.len) return false;
                s[1] += if (text[at] >= 0xF0) 2 else 1;
            } else {
                if (at == 0) return false;
                var i = at - 1;
                while (i > 0 and text[i] & 0xC0 == 0x80) i -= 1;
                s[0] -= if (text[i] >= 0xF0) 2 else 1;
            }
        }
        return replaceInField(page, n, s[0], s[1], "", input);
    }
    const r, const host = try begin(page, input) orelse return false;
    if (r.isCollapsed()) {
        const other = step(page, r.start, forward) orelse return false;
        const from = blockOf(r.start.node, host);
        const to = blockOf(other.node, host);
        if (from != to) {
            const first = if (forward) from else to;
            const second = if (forward) to else from;
            const at: Point = if (forward) r.start else other;
            while (second.first_child) |c| try tree.insert(vm, first, c, null);
            try tree.remove(second);
            try range.select(page, at, at);
            _ = try fire(page, host, "input", input, false);
            return true;
        }
        if (forward) r.setEnd(other) else r.setStart(other);
    }
    try range.deleteContents(vm, r);
    _ = try fire(page, host, "input", input, false);
    return true;
}

fn blockOf(node: *Node, host: *Node) *Node {
    var it = node;
    while (it != host) : (it = it.parent orelse return host) switch (it.tag() orelse .unknown) {
        .p, .div, .li, .h1, .h2, .h3, .h4, .h5, .h6, .blockquote, .pre => return it,
        else => {},
    };
    return host;
}

pub fn insertBreak(page: *Page, paragraph: bool) Error!bool {
    const vm = page.engine.vm;
    const input: Input = .{ .kind = if (paragraph) "insertParagraph" else "insertLineBreak" };
    if (field(page)) |n| {
        if (!n.isTag(.textarea)) return false;
        const s = (try n.ensureState()).selection;
        return replaceInField(page, n, s[0], s[1], "\n", .{ .kind = "insertLineBreak" });
    }
    const r, const host = try begin(page, input) orelse return false;
    try range.deleteContents(vm, r);
    const block = blockOf(r.start.node, host);
    if (!paragraph or block == host) {
        const br = try page.document.createElement("br");
        try range.insert(vm, r, br);
        const p: Point = .{ .node = br.parent.?, .offset = range.indexOf(br) + 1 };
        try range.select(page, p, p);
    } else {
        const new = try page.document.clone(block, false);
        var at = r.start;
        if (at.node.data == .text) {
            const rest = try nodes.split(vm, at.node, at.offset);
            at = .{ .node = rest.parent.?, .offset = range.indexOf(rest) };
        }
        var moving = range.childAt(at.node, at.offset);
        while (moving) |m| {
            moving = m.next;
            try tree.insert(vm, new, m, null);
        }
        try tree.insert(vm, block.parent.?, new, block.next);
        const p: Point = .{ .node = new, .offset = 0 };
        try range.select(page, p, p);
    }
    _ = try fire(page, host, "input", input, false);
    return true;
}
