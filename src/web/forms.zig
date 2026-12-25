const std = @import("std");
const dom = @import("../dom.zig");
const Page = @import("../Page.zig");
const Cascade = @import("../css/cascade.zig");
const js = @import("../js/js.zig");
const b = @import("bind.zig");
const events = @import("events.zig");
const tree = @import("tree.zig");
const url_parser = @import("url.zig");
const Vm = b.Vm;
const Value = b.Value;
const Error = b.Error;
const Node = b.Node;

pub const InputType = enum { hidden, text, search, tel, url, email, password, date, month, week, time, datetime_local, number, range, color, checkbox, radio, file, submit, image, reset, button };

pub fn inputType(n: *const Node) InputType {
    const kind = n.attr("type") orelse return .text;
    var buffer: [16]u8 = undefined;
    if (kind.len > buffer.len) return .text;
    for (kind, buffer[0..kind.len]) |c, *o| o.* = if (c == '-') '_' else std.ascii.toLower(c);
    return std.meta.stringToEnum(InputType, buffer[0..kind.len]) orelse .text;
}

pub fn isTextField(n: *const Node) bool {
    if (n.isTag(.textarea)) return true;
    if (!n.isTag(.input)) return false;
    return switch (inputType(n)) {
        .text, .search, .tel, .url, .email, .password, .date, .month, .week, .time, .datetime_local, .number => true,
        else => false,
    };
}

pub fn isDisabled(n: *const Node) bool {
    if (n.attr("disabled") != null) return true;
    var it = n.parent;
    while (it) |p| : (it = p.parent) if (p.isTag(.fieldset) and p.attr("disabled") != null) return true;
    return false;
}

fn restyle(n: *Node, source: ?Cascade.StateSource) Error!void {
    const page = b.pageOfNode(n);
    if (!n.isConnected()) return;
    try page.cascade.stateChanged(n, source);
    Cascade.markLayout(n);
    page.needs_style = true;
    page.needs_layout = true;
}

pub fn setChecked(n: *Node, checked: bool) Error!void {
    const state = try n.ensureState();
    if (n.isChecked() == checked and state.checked != null) return;
    if (checked and n.isTag(.input) and inputType(n) == .radio) if (checkedInGroup(n)) |other| if (other != n) {
        (try other.ensureState()).checked = false;
        try restyle(other, .checked);
    };
    state.checked = checked;
    try restyle(n, .checked);
}

pub fn checkedInGroup(n: *Node) ?*Node {
    const name = n.attr("name") orelse return null;
    const form = formOf(n);
    const top = n.topmost();
    var it: ?*Node = top;
    while (it) |x| : (it = x.following(top)) {
        if (!x.isTag(.input) or inputType(x) != .radio or !x.isChecked()) continue;
        if (std.mem.eql(u8, x.attr("name") orelse continue, name) and formOf(x) == form) return x;
    }
    return null;
}

pub fn formOf(n: *Node) ?*Node {
    if (n.attr("form")) |id| if (findById(n.topmost(), id)) |f| return f;
    return n.closest(.form);
}

pub fn findById(top: *Node, id: []const u8) ?*Node {
    var it: ?*Node = top;
    while (it) |n| : (it = n.following(top)) if (n.attr("id")) |v| if (std.mem.eql(u8, v, id)) return n;
    return null;
}

pub fn isLabelable(n: *const Node) bool {
    return switch (n.tag() orelse return false) {
        .button, .meter, .output, .progress, .select, .textarea => true,
        .input => inputType(n) != .hidden,
        else => false,
    };
}

pub fn labelled(label: *Node) ?*Node {
    if (label.attr("for")) |id| return findById(label.topmost(), id);
    var it: ?*Node = label.following(label);
    while (it) |n| : (it = n.following(label)) if (isLabelable(n)) return n;
    return null;
}

pub fn requestSubmit(form: *Node, submitter: ?*Node) Error!void {
    if (!form.isConnected()) return;
    const page = b.pageOfNode(form);
    const go = try events.fire(page, try b.wrap(form), "SubmitEvent", "submit", .{ .bubbles = true, .cancelable = true, .fields = &.{.{ "submitter", try b.wrapOptional(submitter) }} });
    if (go) try submit(form, submitter);
}

pub fn submit(form: *Node, submitter: ?*Node) Error!void {
    const page = b.pageOfNode(form);
    const method = attributeOf(form, submitter, "method", "formmethod") orelse "get";
    if (std.ascii.eqlIgnoreCase(method, "dialog")) return;
    const is_post = std.ascii.eqlIgnoreCase(method, "post");
    const is_multipart = is_post and std.ascii.eqlIgnoreCase(attributeOf(form, submitter, "enctype", "formenctype") orelse "", "multipart/form-data");
    const a = b.scratch(page.engine.vm);
    var random: [16]u8 = undefined;
    page.engine.io.random(&random);
    const boundary = try std.fmt.allocPrint(a, "----form{x}", .{&random});
    var data: std.ArrayList(u8) = .empty;
    var it: ?*Node = form.following(form);
    while (it) |n| : (it = n.following(form)) {
        const name = n.attr("name") orelse continue;
        if (name.len == 0 or isDisabled(n)) continue;
        switch (n.tag() orelse continue) {
            .input => switch (inputType(n)) {
                .checkbox, .radio => if (!n.isChecked()) continue,
                .submit, .image, .button, .reset, .file => if (n != submitter) continue,
                else => {},
            },
            .button => if (n != submitter) continue,
            .select, .textarea => {},
            else => continue,
        }
        const value = try withFullNewlines(a, try valueOf(a, n));
        if (is_multipart) {
            try data.print(a, "--{s}\r\nContent-Disposition: form-data; name=\"", .{boundary});
            for (name) |c| switch (c) {
                '"', '\r', '\n' => try data.print(a, "%{X:0>2}", .{c}),
                else => try data.append(a, c),
            };
            try data.print(a, "\"\r\n\r\n{s}\r\n", .{value});
            continue;
        }
        if (data.items.len > 0) try data.append(a, '&');
        try encode(a, &data, name);
        try data.append(a, '=');
        try encode(a, &data, value);
    }
    if (is_multipart) try data.print(a, "--{s}--\r\n", .{boundary});
    const action = attributeOf(form, submitter, "action", "formaction") orelse "";
    const url = (try url_parser.parse(a, if (action.len == 0) page.url else action, page.base_url)) orelse return;
    const target = page.targetOf(form);
    if (is_post) return target.navigateFrom(page, try url.format(a), .{
        .body = data.items,
        .content_type = if (is_multipart) try std.fmt.allocPrint(a, "multipart/form-data; boundary={s}", .{boundary}) else "application/x-www-form-urlencoded",
    }, false);
    var with_query = url;
    with_query.fragment = "";
    with_query.query = try std.fmt.allocPrint(a, "?{s}", .{data.items});
    try target.navigateFrom(page, try with_query.format(a), null, false);
}

/// An attribute of a form, unless the button that submits it has its own.
fn attributeOf(form: *const Node, submitter: ?*const Node, name: []const u8, own_name: []const u8) ?[]const u8 {
    if (submitter) |s| if (s.attr(own_name)) |v| return v;
    return form.attr(name);
}

fn withFullNewlines(a: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const u8 {
    if (std.mem.findAny(u8, text, "\r\n") == null) return text;
    var out: std.ArrayList(u8) = .empty;
    for (text, 0..) |c, i| switch (c) {
        '\r' => try out.appendSlice(a, "\r\n"),
        '\n' => if (i == 0 or text[i - 1] != '\r') try out.appendSlice(a, "\r\n"),
        else => try out.append(a, c),
    };
    return out.items;
}

fn encode(a: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) std.mem.Allocator.Error!void {
    for (text) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '*', '-', '.', '_' => try out.append(a, c),
        ' ' => try out.append(a, '+'),
        else => try out.print(a, "%{X:0>2}", .{c}),
    };
}

pub fn reset(form: *Node) Error!void {
    const page = b.pageOfNode(form);
    if (!try events.fire(page, try b.wrap(form), "Event", "reset", .{ .bubbles = true, .cancelable = true })) return;
    var it: ?*Node = form;
    while (it) |n| : (it = n.following(form)) if (n.state) |s| {
        s.value = null;
        s.checked = null;
        if (n.data == .element) try restyle(n, null);
    };
}

pub fn valueOf(a: std.mem.Allocator, n: *Node) std.mem.Allocator.Error![]const u8 {
    if (n.state) |s| if (s.value) |v| return v;
    switch (n.tag() orelse return "") {
        .input => {
            if (n.attr("value")) |v| return v;
            return switch (inputType(n)) {
                .checkbox, .radio => "on",
                .range => "50",
                else => "",
            };
        },
        .textarea => {
            var out: std.ArrayList(u8) = .empty;
            try n.appendTextContent(a, &out);
            return out.items;
        },
        .select => return if (selectedOption(n)) |o| valueOf(a, o) else "",
        .option => {
            if (n.attr("value")) |v| return v;
            var out: std.ArrayList(u8) = .empty;
            try n.appendTextContent(a, &out);
            return std.mem.trim(u8, out.items, " \t\r\n");
        },
        else => return n.attr("value") orelse "",
    }
}

pub fn selectedOption(owner: *Node) ?*Node {
    var first: ?*Node = null;
    var chosen: ?*Node = null;
    var it: ?*Node = owner.following(owner);
    while (it) |n| : (it = n.following(owner)) if (n.isTag(.option)) {
        if (first == null and n.attr("disabled") == null) first = n;
        if (n.isChecked()) chosen = n;
    };
    if (chosen) |c| return c;
    if (owner.state) |s| if (s.value != null and s.value.?.len == 0) return null;
    return if (owner.attr("multiple") != null) null else first;
}

pub fn select(owner: *Node, option: ?*Node) Error!void {
    const multiple = owner.attr("multiple") != null;
    var it: ?*Node = owner.following(owner);
    while (it) |n| : (it = n.following(owner)) if (n.isTag(.option)) {
        if (n == option) (try n.ensureState()).checked = true else if (!multiple) (try n.ensureState()).checked = false;
    };
    (try owner.ensureState()).value = if (option == null) "" else null;
    try restyle(owner, null);
}

pub fn setValue(n: *Node, value: []const u8) Error!void {
    const page = b.pageOfNode(n);
    if (n.isTag(.select)) {
        var it: ?*Node = n.following(n);
        while (it) |o| : (it = o.following(n)) if (o.isTag(.option)) {
            if (std.mem.eql(u8, try valueOf(b.scratch(page.engine.vm), o), value)) return select(n, o);
        };
        return select(n, null);
    }
    if (n.isTag(.input)) switch (inputType(n)) {
        .hidden, .submit, .image, .reset, .button, .checkbox, .radio => return tree.setAttribute(n, "value", value),
        else => {},
    };
    if (n.isTag(.option) or !(n.isTag(.input) or n.isTag(.textarea))) return tree.setAttribute(n, "value", value);
    const s = try n.ensureState();
    const cleaned = if (n.isTag(.input) and std.mem.findAny(u8, value, "\r\n") != null) blk: {
        const copy = try b.scratch(page.engine.vm).dupe(u8, value);
        var len: usize = 0;
        for (value) |c| if (c != '\r' and c != '\n') {
            copy[len] = c;
            len += 1;
        };
        break :blk copy[0..len];
    } else value;
    if (s.value) |old| if (std.mem.eql(u8, old, cleaned)) return;
    s.value = try page.keep(cleaned);
    const end: u32 = @intCast(utf16Length(cleaned));
    s.selection = .{ end, end };
    try restyle(n, .value);
}

pub fn utf16Length(text: []const u8) usize {
    var n: usize = 0;
    for (text) |c| {
        if (c & 0xC0 != 0x80) n += 1;
        if (c >= 0xF0) n += 1;
    }
    return n;
}

pub fn byteOffset(text: []const u8, units: usize) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len and n < units) {
        const len: usize = if (text[i] < 0x80) 1 else if (text[i] < 0xE0) 2 else if (text[i] < 0xF0) 3 else 4;
        n += if (len == 4) 2 else 1;
        i += len;
    }
    return @min(i, text.len);
}

pub fn unitOffset(text: []const u8, bytes: usize) usize {
    return utf16Length(text[0..@min(bytes, text.len)]);
}
