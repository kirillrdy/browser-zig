const std = @import("std");
const Allocator = std.mem.Allocator;
const js = @import("../js/js.zig");
const b = @import("bind.zig");
const forms = @import("forms.zig");
const internals = @import("internals.zig");
const Vm = b.Vm;
const Value = b.Value;
const Object = b.Object;
const Call = b.Call;
const Error = b.Error;
const Node = b.Node;

pub fn entries(vm: *Vm, c: *const Call) Error!Value {
    const form = try b.argNode(vm, c, 0);
    const submitter = b.nodeFrom(c.arg(1));
    const list = try vm.newArray(&.{});
    const top = form.topmost();
    var it: ?*Node = top;
    while (it) |n| : (it = n.following(top)) {
        if (!canSubmit(n) or n.isDisabled() or forms.formOf(n) != form) continue;
        if (isButton(n) and n != submitter) continue;
        try appendControl(vm, list, n);
    }
    return .object(list);
}

fn canSubmit(n: *const Node) bool {
    return switch (n.tag() orelse return false) {
        .input, .button, .select, .textarea => true,
        else => n.isCustomControl(),
    };
}

fn isButton(n: *const Node) bool {
    if (n.isTag(.button)) return true;
    if (!n.isTag(.input)) return false;
    return switch (forms.inputType(n)) {
        .submit, .image, .reset, .button => true,
        else => false,
    };
}

fn add(vm: *Vm, list: *Object, name: Value, value: Value) Error!void {
    try list.push(&vm.heap, name);
    try list.push(&vm.heap, value);
}

fn appendControl(vm: *Vm, list: *Object, n: *Node) Error!void {
    const name = n.attr("name") orelse "";
    if (n.isCustomControl()) return appendCustom(vm, list, name, internals.formValueOf(n));
    if (name.len == 0) return;
    const key = try b.text(vm, name);
    if (n.isTag(.select)) return appendSelect(vm, list, key, n);
    if (n.isTag(.input)) switch (forms.inputType(n)) {
        .checkbox, .radio => if (!n.isChecked()) return,
        .file => return add(vm, list, key, .null),
        else => {},
    };
    try add(vm, list, key, try b.text(vm, try forms.valueOf(b.scratch(vm), n)));
}

fn appendSelect(vm: *Vm, list: *Object, key: Value, select: *Node) Error!void {
    const is_multiple = select.attr("multiple") != null;
    const chosen = forms.selectedOption(select);
    var it: ?*Node = select.following(select);
    while (it) |o| : (it = o.following(select)) {
        if (!o.isTag(.option) or o.isDisabled()) continue;
        if (if (is_multiple) !o.isChecked() else o != chosen) continue;
        try add(vm, list, key, try b.text(vm, try forms.valueOf(b.scratch(vm), o)));
    }
}

fn appendCustom(vm: *Vm, list: *Object, name: []const u8, value: Value) Error!void {
    if (value == .null) return;
    if (value.isObject() and value.asObject().class == .array) {
        const count = try vm.lengthOf(value.asObject());
        for (0..count) |i| try list.push(&vm.heap, try vm.get(value, .int(@intCast(i))));
        return;
    }
    if (name.len > 0) try add(vm, list, try b.text(vm, name), value);
}

pub const Encoding = enum { url, multipart };

pub fn encode(vm: *Vm, list: Value, encoding: Encoding, boundary: []const u8) Error![]const u8 {
    const a = b.scratch(vm);
    var out: std.ArrayList(u8) = .empty;
    const count = if (list.isObject()) try vm.lengthOf(list.asObject()) else 0;
    var i: usize = 0;
    while (i + 5 <= count) : (i += 5) {
        var parts: [5]Value = undefined;
        for (&parts, i..) |*p, k| p.* = try vm.get(list, .int(@intCast(k)));
        const name = try withFullNewlines(a, try b.string(vm, parts[0]));
        const is_file = parts[2] != .null;
        if (encoding == .url) {
            if (out.items.len > 0) try out.append(a, '&');
            try encodeUrl(a, &out, name);
            try out.append(a, '=');
            try encodeUrl(a, &out, try withFullNewlines(a, try b.string(vm, parts[if (is_file) 2 else 1])));
            continue;
        }
        try out.print(a, "--{s}\r\nContent-Disposition: form-data; name=\"", .{boundary});
        try escapeName(a, &out, name);
        if (is_file) {
            try out.appendSlice(a, "\"; filename=\"");
            try escapeName(a, &out, try b.string(vm, parts[2]));
            const kind = try b.string(vm, parts[3]);
            const is_plain = kind.len > 0 and std.mem.findAny(u8, kind, "\r\n") == null;
            try out.print(a, "\"\r\nContent-Type: {s}", .{if (is_plain) kind else "application/octet-stream"});
        } else try out.append(a, '"');
        try out.appendSlice(a, "\r\n\r\n");
        try out.appendSlice(a, if (is_file) js.typed_array.bytesOf(parts[4]) orelse "" else try withFullNewlines(a, try b.string(vm, parts[1])));
        try out.appendSlice(a, "\r\n");
    }
    if (encoding == .multipart) try out.print(a, "--{s}--\r\n", .{boundary});
    return out.items;
}

fn escapeName(a: Allocator, out: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    for (text) |c| switch (c) {
        '"', '\r', '\n' => try out.print(a, "%{X:0>2}", .{c}),
        else => try out.append(a, c),
    };
}

fn withFullNewlines(a: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (std.mem.findAny(u8, text, "\r\n") == null) return text;
    var out: std.ArrayList(u8) = .empty;
    for (text, 0..) |c, i| switch (c) {
        '\r' => try out.appendSlice(a, "\r\n"),
        '\n' => if (i == 0 or text[i - 1] != '\r') try out.appendSlice(a, "\r\n"),
        else => try out.append(a, c),
    };
    return out.items;
}

fn encodeUrl(a: Allocator, out: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    for (text) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '*', '-', '.', '_' => try out.append(a, c),
        ' ' => try out.append(a, '+'),
        else => try out.print(a, "%{X:0>2}", .{c}),
    };
}
