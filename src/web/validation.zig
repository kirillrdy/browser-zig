const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Page = @import("../Page.zig");
const js = @import("../js/js.zig");
const Pattern = @import("../js/Pattern.zig");
const b = @import("bind.zig");
const events = @import("events.zig");
const forms = @import("forms.zig");
const url_parser = @import("url.zig");
const Vm = b.Vm;
const Value = b.Value;
const Call = b.Call;
const Error = b.Error;
const Node = b.Node;

pub const Flags = packed struct(u16) {
    value_missing: bool = false,
    type_mismatch: bool = false,
    pattern_mismatch: bool = false,
    too_long: bool = false,
    too_short: bool = false,
    range_underflow: bool = false,
    range_overflow: bool = false,
    step_mismatch: bool = false,
    bad_input: bool = false,
    custom_error: bool = false,
    _: u6 = 0,

    pub fn any(f: Flags) bool {
        return f != Flags{};
    }
};

pub fn isCandidate(n: *const Node) bool {
    const barred_by_readonly = switch (n.tag() orelse return false) {
        .select => false,
        .textarea => true,
        .button => return !n.isDisabled() and !hasDatalist(n) and isSubmitButton(n),
        .input => switch (forms.inputType(n)) {
            .hidden, .reset, .button, .image => return false,
            .range, .color, .checkbox, .radio, .file, .submit => false,
            else => true,
        },
        else => if (n.isCustomControl()) true else return false,
    };
    if (barred_by_readonly and n.attr("readonly") != null) return false;
    return !n.isDisabled() and !hasDatalist(n);
}

fn isSubmitButton(n: *const Node) bool {
    const kind = n.attr("type") orelse return true;
    return !std.ascii.eqlIgnoreCase(kind, "button") and !std.ascii.eqlIgnoreCase(kind, "reset");
}

fn hasDatalist(n: *const Node) bool {
    var it = n.parent;
    while (it) |p| : (it = p.parent) if (p.element()) |e| if (std.mem.eql(u8, e.name, "datalist")) return true;
    return false;
}

fn hasGroup(n: *const Node) bool {
    return switch (n.tag() orelse return false) {
        .form, .fieldset => true,
        else => false,
    };
}

pub fn validityOf(node: *const Node) dom.Validity {
    const n: *Node = @constCast(node);
    if (hasGroup(n)) return if (groupIsValid(n) catch true) .valid else .invalid;
    if (!isCandidate(n)) return if (n.isCustomControl()) .valid else .none;
    const flags = flagsOf(n) catch return .valid;
    return if (flags.any()) .invalid else .valid;
}

fn groupIsValid(group: *Node) Allocator.Error!bool {
    const top = if (group.isTag(.form)) group.topmost() else group;
    var it: ?*Node = top.following(top);
    while (it) |n| : (it = n.following(top)) {
        if (!isCandidate(n)) continue;
        if (group.isTag(.form) and forms.formOf(n) != group) continue;
        if ((try flagsOf(n)).any()) return false;
    }
    return true;
}

pub fn flagsOf(n: *Node) Allocator.Error!Flags {
    var f: Flags = .{};
    if (n.isCustomControl()) return if (n.state) |s| @bitCast(s.validity) else f;
    if (n.state) |s| f.custom_error = s.validation_message.len > 0;
    const a = b.pageOfNode(n).engine.scratch.allocator();
    switch (n.tag() orelse return f) {
        .select => f.value_missing = n.attr("required") != null and try hasNoChoice(a, n),
        .textarea => {
            const value = try forms.valueOf(a, n);
            f.value_missing = value.len == 0 and isRequired(n);
            checkLength(n, value, &f);
        },
        .input => try checkInput(a, n, &f),
        else => {},
    }
    return f;
}

fn isRequired(n: *const Node) bool {
    return n.attr("required") != null and n.attr("readonly") == null and !n.isDisabled();
}

fn hasNoChoice(a: Allocator, select: *Node) Allocator.Error!bool {
    const chosen = forms.selectedOption(select) orelse return true;
    if (select.attr("multiple") != null or chosen.parent != select) return false;
    if (select.attr("size")) |s| if ((std.fmt.parseInt(u32, s, 10) catch 1) > 1) return false;
    var it = chosen.prevElement();
    while (it) |x| : (it = x.prevElement()) if (x.isTag(.option)) return false;
    return (try forms.valueOf(a, chosen)).len == 0;
}

fn checkInput(a: Allocator, n: *Node, f: *Flags) Allocator.Error!void {
    const kind = forms.inputType(n);
    const value = try forms.valueOf(a, n);
    switch (kind) {
        .checkbox => f.value_missing = n.attr("required") != null and !n.isChecked(),
        .radio => f.value_missing = groupIsRequired(n) and forms.checkedInGroup(n) == null and !n.isChecked(),
        .file => f.value_missing = n.attr("required") != null,
        .hidden, .submit, .image, .reset, .button, .range, .color => {},
        .text, .search, .tel, .url, .email, .password => {
            f.value_missing = value.len == 0 and isRequired(n);
            checkLength(n, value, f);
            if (value.len == 0) return;
            f.type_mismatch = switch (kind) {
                .url => (try url_parser.parse(a, value, null)) == null,
                .email => (try emailProblem(a, n, value)) != null,
                else => false,
            };
            if (n.attr("pattern")) |p| f.pattern_mismatch = !try fitsPattern(a, n, p, value);
        },
        .number => try checkNumber(n, value, f),
        .date, .month, .week, .time, .datetime_local => {
            if (!isMoment(kind, value)) {
                f.bad_input = value.len > 0 and wasEdited(n);
                f.value_missing = !f.bad_input and isRequired(n);
                return;
            }
            if (n.attr("min")) |least| if (isMoment(kind, least)) {
                f.range_underflow = std.mem.order(u8, value, least) == .lt;
            };
            if (n.attr("max")) |most| if (isMoment(kind, most)) {
                f.range_overflow = std.mem.order(u8, value, most) == .gt;
            };
        },
    }
}

fn wasEdited(n: *const Node) bool {
    return if (n.state) |s| s.was_edited else false;
}

fn groupIsRequired(n: *Node) bool {
    const name = n.attr("name") orelse return false;
    if (name.len == 0) return false;
    const form = forms.formOf(n);
    const top = n.topmost();
    var it: ?*Node = top;
    while (it) |x| : (it = x.following(top)) {
        if (!x.isTag(.input) or x.attr("required") == null or forms.inputType(x) != .radio) continue;
        if (std.mem.eql(u8, x.attr("name") orelse continue, name) and forms.formOf(x) == form) return true;
    }
    return false;
}

fn count(n: *const Node, name: []const u8) ?usize {
    return std.fmt.parseInt(u31, std.mem.trim(u8, n.attr(name) orelse return null, " \t\r\n\x0c"), 10) catch null;
}

fn checkLength(n: *const Node, value: []const u8, f: *Flags) void {
    if (!wasEdited(n)) return;
    const len = forms.utf16Length(value);
    if (count(n, "maxlength")) |most| f.too_long = len > most;
    if (count(n, "minlength")) |least| f.too_short = len > 0 and len < least;
}

fn fitsPattern(a: Allocator, n: *Node, pattern: []const u8, value: []const u8) Allocator.Error!bool {
    if (!std.mem.eql(u8, value, "") and n.attr("multiple") != null and forms.inputType(n) == .email) {
        var parts = std.mem.splitScalar(u8, value, ',');
        while (parts.next()) |p| if (!try matchesWhole(a, n, pattern, std.mem.trim(u8, p, " \t"))) return false;
        return true;
    }
    return matchesWhole(a, n, pattern, value);
}

fn wide(a: Allocator, text: []const u8) Allocator.Error![]const u16 {
    var out: std.ArrayList(u16) = .empty;
    var it: @import("../js/string.zig").Decoder = .{ .bytes = text };
    while (it.next()) |c| if (c >= 0x10000) {
        try out.appendSlice(a, &.{ @intCast(0xD800 + ((c - 0x10000) >> 10)), @intCast(0xDC00 + ((c - 0x10000) & 0x3FF)) });
    } else try out.append(a, @intCast(c));
    return out.items;
}

fn matchesWhole(a: Allocator, n: *Node, pattern: []const u8, value: []const u8) Allocator.Error!bool {
    const whole = try std.mem.concat(a, u8, &.{ "^(?:", pattern, ")$" });
    var problem: Pattern.Diagnostics = .{};
    if (!try compiles(a, pattern)) return true;
    const p = Pattern.compile(a, a, .{ .wide = try wide(a, whole) }, .{ .unicode_sets = true }, &problem) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return true,
    };
    const gpa = b.pageOfNode(n).gpa;
    var scratch: Pattern.Scratch = .{};
    defer scratch.deinit(gpa);
    const found = p.exec(gpa, &scratch, .{ .wide = try wide(a, value) }, 0, false) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return true,
    };
    return found != null;
}

fn compiles(a: Allocator, pattern: []const u8) Allocator.Error!bool {
    var problem: Pattern.Diagnostics = .{};
    _ = Pattern.compile(a, a, .{ .wide = try wide(a, pattern) }, .{ .unicode_sets = true }, &problem) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return false,
    };
    return true;
}

fn isEmailSymbol(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or std.mem.findScalar(u8, ".!#$%&'*+/=?^_`{|}~-", c) != null;
}

fn emailProblem(a: Allocator, n: *const Node, value: []const u8) Allocator.Error!?[]const u8 {
    if (n.attr("multiple") == null) return addressProblem(a, value);
    var parts = std.mem.splitScalar(u8, value, ',');
    while (parts.next()) |p| if (try addressProblem(a, std.mem.trim(u8, p, " \t"))) |problem| return problem;
    return null;
}

fn symbolAt(text: []const u8, i: usize) []const u8 {
    const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
    return text[i..@min(text.len, i + len)];
}

fn addressProblem(a: Allocator, value: []const u8) Allocator.Error!?[]const u8 {
    if (value.len == 0) return "Please enter an email address.";
    const at = std.mem.findScalar(u8, value, '@') orelse
        return try std.fmt.allocPrint(a, "Please include an '@' in the email address. '{s}' is missing an '@'.", .{value});
    const local = value[0..at];
    const domain = value[at + 1 ..];
    if (local.len == 0) return try std.fmt.allocPrint(a, "Please enter a part followed by '@'. '{s}' is incomplete.", .{value});
    if (domain.len == 0) return try std.fmt.allocPrint(a, "Please enter a part following '@'. '{s}' is incomplete.", .{value});
    for (local, 0..) |c, i| if (!isEmailSymbol(c)) return try std.fmt.allocPrint(a, "A part followed by '@' should not contain the symbol '{s}'.", .{symbolAt(local, i)});
    for (domain, 0..) |c, i| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '.') return try std.fmt.allocPrint(a, "A part following '@' should not contain the symbol '{s}'.", .{symbolAt(domain, i)});
    if (domain[0] == '.' or domain[domain.len - 1] == '.' or std.mem.find(u8, domain, "..") != null) return try std.fmt.allocPrint(a, "'.' is used at a wrong position in '{s}'.", .{domain});
    var labels = std.mem.splitScalar(u8, domain, '.');
    while (labels.next()) |l| if (l.len > 63 or l[0] == '-' or l[l.len - 1] == '-') return "Please enter an email address.";
    return null;
}

fn number(text: []const u8) ?f64 {
    if (text.len == 0 or !(std.ascii.isDigit(text[0]) or text[0] == '-' or text[0] == '.')) return null;
    for (text) |c| switch (c) {
        '0'...'9', '.', 'e', 'E', '+', '-' => {},
        else => return null,
    };
    const v = std.fmt.parseFloat(f64, text) catch return null;
    return if (std.math.isFinite(v)) v else null;
}

const Steps = struct { base: f64, step: f64 };

fn stepsOf(n: *const Node) ?Steps {
    const text = n.attr("step") orelse "1";
    if (std.ascii.eqlIgnoreCase(text, "any")) return null;
    const step = number(text) orelse 1;
    const base = number(n.attr("min") orelse "") orelse number(n.attr("value") orelse "") orelse 0;
    return .{ .base = base, .step = if (step > 0) step else 1 };
}

fn checkNumber(n: *const Node, value: []const u8, f: *Flags) Allocator.Error!void {
    const v = number(value) orelse {
        f.bad_input = value.len > 0 and wasEdited(n);
        f.value_missing = !f.bad_input and isRequired(n);
        return;
    };
    if (number(n.attr("min") orelse "")) |least| f.range_underflow = v < least;
    if (number(n.attr("max") orelse "")) |most| f.range_overflow = v > most;
    const s = stepsOf(n) orelse return;
    const ratio = (v - s.base) / s.step;
    f.step_mismatch = @abs(ratio - @round(ratio)) > 1e-7 * @max(1, @abs(ratio) * 1e-6);
}

fn isMoment(kind: forms.InputType, text: []const u8) bool {
    return switch (kind) {
        .date => fits(text, "dddd-dd-dd") and isIn(text[5..7], 1, 12) and isIn(text[8..10], 1, daysIn(text)),
        .month => fits(text, "dddd-dd") and isIn(text[5..7], 1, 12),
        .week => fits(text, "dddd-Wdd") and isIn(text[6..8], 1, 53),
        .time => isTime(text),
        .datetime_local => text.len > 11 and (text[10] == 'T' or text[10] == ' ') and isMoment(.date, text[0..10]) and isTime(text[11..]),
        else => false,
    };
}

fn isTime(text: []const u8) bool {
    if (!fits(text, "dd:dd") and !fits(text, "dd:dd:dd") and !fits(text, "dd:dd:dd.d") and !fits(text, "dd:dd:dd.dd") and !fits(text, "dd:dd:dd.ddd")) return false;
    return isIn(text[0..2], 0, 23) and isIn(text[3..5], 0, 59) and (text.len == 5 or isIn(text[6..8], 0, 59));
}

fn fits(text: []const u8, shape: []const u8) bool {
    if (text.len != shape.len) return false;
    for (text, shape) |c, s| if (if (s == 'd') !std.ascii.isDigit(c) else c != s) return false;
    return true;
}

fn isIn(text: []const u8, least: u32, most: u32) bool {
    const v = std.fmt.parseInt(u32, text, 10) catch return false;
    return v >= least and v <= most;
}

fn daysIn(date: []const u8) u32 {
    const year = std.fmt.parseInt(u32, date[0..4], 10) catch return 0;
    const month = std.fmt.parseInt(u32, date[5..7], 10) catch return 0;
    return switch (month) {
        4, 6, 9, 11 => 30,
        2 => if (std.time.epoch.isLeapYear(@intCast(year))) 29 else 28,
        else => 31,
    };
}

pub fn messageOf(a: Allocator, n: *Node) Allocator.Error![]const u8 {
    if (!isCandidate(n) and !n.isCustomControl()) return "";
    const f = try flagsOf(n);
    if (!f.any()) return "";
    if (f.custom_error or n.isCustomControl()) return n.state.?.validation_message;
    const kind: forms.InputType = if (n.isTag(.input)) forms.inputType(n) else .text;
    if (f.bad_input) return if (kind == .number) "Please enter a number." else "Please enter a valid value. The field is incomplete or has an invalid date.";
    if (f.value_missing) return if (n.isTag(.select)) "Please select an item in the list." else switch (kind) {
        .checkbox => "Please check this box if you want to proceed.",
        .radio => "Please select one of these options.",
        .file => "Please select a file.",
        else => "Please fill out this field.",
    };
    const value = try forms.valueOf(a, n);
    if (f.type_mismatch) return if (kind == .url) "Please enter a URL." else (try emailProblem(a, n, value)) orelse "";
    if (f.pattern_mismatch) return "Please match the requested format.";
    const len = forms.utf16Length(value);
    if (f.too_long) return std.fmt.allocPrint(a, "Please shorten this text to {d} characters or less (you are currently using {d} character{s}).", .{ count(n, "maxlength").?, len, if (len == 1) "" else "s" });
    if (f.too_short) return std.fmt.allocPrint(a, "Please lengthen this text to {d} characters or more (you are currently using {d} character{s}).", .{ count(n, "minlength").?, len, if (len == 1) "" else "s" });
    if (f.range_underflow) return limitMessage(a, kind, n.attr("min").?, true);
    if (f.range_overflow) return limitMessage(a, kind, n.attr("max").?, false);
    return stepMessage(a, n, number(value) orelse 0);
}

const months = [12][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };

fn limitMessage(a: Allocator, kind: forms.InputType, limit: []const u8, is_least: bool) Allocator.Error![]const u8 {
    if (kind == .number) return std.fmt.allocPrint(a, "Value must be {s} than or equal to {s}.", .{ if (is_least) "greater" else "less", limit });
    const shown = switch (kind) {
        .date => try std.fmt.allocPrint(a, "{s}/{s}/{s}", .{ limit[5..7], limit[8..10], limit[0..4] }),
        .month => try std.fmt.allocPrint(a, "{s} {s}", .{ months[(std.fmt.parseInt(usize, limit[5..7], 10) catch 1) - 1], limit[0..4] }),
        else => limit,
    };
    return std.fmt.allocPrint(a, "Value must be {s} or {s}.", .{ shown, if (is_least) "later" else "earlier" });
}

fn stepMessage(a: Allocator, n: *const Node, value: f64) Allocator.Error![]const u8 {
    const s = stepsOf(n) orelse return "";
    const below = s.base + @floor((value - s.base) / s.step) * s.step;
    const above = below + s.step;
    const most = number(n.attr("max") orelse "") orelse std.math.inf(f64);
    if (above > most) return std.fmt.allocPrint(a, "Please enter a valid value. The nearest valid value is {d}.", .{tidy(below)});
    return std.fmt.allocPrint(a, "Please enter a valid value. The two nearest valid values are {d} and {d}.", .{ tidy(below), tidy(above) });
}

fn tidy(v: f64) f64 {
    return if (@abs(v) < 1e9) @round(v * 1e6) / 1e6 else v;
}

pub fn changed(n: *Node) Error!void {
    const page = b.pageOfNode(n);
    if (!page.cascade.uses_validity or !n.isConnected() or !n.document.has_view) return;
    try page.cascade.stateChanged(n, .validity);
    if (forms.formOf(n)) |f| if (!f.contains(n)) try page.cascade.stateChanged(f, .validity);
    page.needs_style = true;
}

fn fireInvalid(n: *Node) Error!bool {
    return events.fire(b.pageOfNode(n), try b.wrap(n), "Event", "invalid", .{ .cancelable = true });
}

fn check(n: *Node, reports: bool) Error!bool {
    if (!isCandidate(n) or !(try flagsOf(n)).any()) return true;
    if (try fireInvalid(n) and reports) try show(&.{n}, false);
    return false;
}

pub fn checkForm(form: *Node, reports: bool) Error!bool {
    const a = b.pageOfNode(form).engine.scratch.allocator();
    var controls: std.ArrayList(*Node) = .empty;
    const top = form.topmost();
    var it: ?*Node = top;
    while (it) |n| : (it = n.following(top)) {
        if (isCandidate(n) and forms.formOf(n) == form and (try flagsOf(n)).any()) try controls.append(a, n);
    }
    var unhandled: std.ArrayList(*Node) = .empty;
    for (controls.items) |n| if (try fireInvalid(n)) try unhandled.append(a, n);
    if (reports) try show(unhandled.items, true);
    return controls.items.len == 0;
}

fn show(controls: []const *Node, logs: bool) Error!void {
    var is_shown = false;
    for (controls) |n| {
        const page = b.pageOfNode(n);
        if (!n.isConnected() or page.detached) continue;
        const target = Page.focusTarget(n) orelse {
            if (!logs) continue;
            const name = n.attr("name") orelse "";
            page.engine.print("error", try std.fmt.allocPrint(page.engine.scratch.allocator(), "An invalid form control with name='{s}' is not focusable.", .{name}));
            continue;
        };
        if (is_shown) continue;
        is_shown = true;
        try page.setFocus(target);
        const geometry = @import("geometry.zig");
        if (try geometry.rectOf(page, n)) |r| if (r.y < 0 or r.y + r.height > page.viewport.height) try page.scrollIntoView(n);
        const anchor = @import("internals.zig").anchorOf(n) orelse n;
        page.engine.notice = .{ .page = page, .node = anchor, .text = try page.keep(try messageOf(page.engine.scratch.allocator(), n)) };
        page.needs_paint = true;
    }
}

fn willValidate(vm: *Vm, c: *const Call) Error!Value {
    return .boolean(isCandidate(try b.argNode(vm, c, 0)));
}

fn getFlags(vm: *Vm, c: *const Call) Error!Value {
    return .int(@as(u16, @bitCast(try flagsOf(try b.argNode(vm, c, 0)))));
}

fn getMessage(vm: *Vm, c: *const Call) Error!Value {
    return b.text(vm, try messageOf(b.scratch(vm), try b.argNode(vm, c, 0)));
}

fn checkValidity(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.argNode(vm, c, 0);
    const reports = c.arg(1).truthy();
    return .boolean(if (n.isTag(.form)) try checkForm(n, reports) else try check(n, reports));
}

fn setCustomValidity(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.argNode(vm, c, 0);
    (try n.ensureState()).validation_message = try b.pageOfNode(n).keep(try b.string(vm, c.arg(1)));
    try changed(n);
    return .undefined;
}

pub const functions = [_]@import("window.zig").NativeEntry{
    .{ "willValidate", .{}, willValidate },
    .{ "validityFlags", .{}, getFlags },
    .{ "validationMessage", .{}, getMessage },
    .{ "checkValidity", .{}, checkValidity },
    .{ "setCustomValidity", .{}, setCustomValidity },
};
