const std = @import("std");
const dom = @import("../dom.zig");
const Page = @import("../Page.zig");
const js = @import("../js/js.zig");
const b = @import("bind.zig");
const events = @import("events.zig");
const tree = @import("tree.zig");
const forms = @import("forms.zig");
const Vm = b.Vm;
const Value = b.Value;
const Error = b.Error;
const Node = b.Node;

pub const Behaviour = struct {
    node: *Node,
    was_checked: bool = false,
    previous: ?*Node = null,
};

pub fn before(vm: *Vm, target: *Node, e: *events.Event) Error!?Behaviour {
    if (e.type != Value.string(b.engineOf(vm).names.click)) return null;
    var it: ?*Node = target;
    while (it) |n| : (it = n.parent orelse n.host) {
        if (n != target and !e.bubbles) return null;
        if (!hasBehaviour(n)) continue;
        var x: Behaviour = .{ .node = n };
        if (n.isTag(.input) and !forms.isDisabled(n)) switch (forms.inputType(n)) {
            .checkbox => {
                x.was_checked = n.isChecked();
                try forms.setChecked(n, !x.was_checked);
            },
            .radio => {
                x.was_checked = n.isChecked();
                x.previous = forms.checkedInGroup(n);
                try forms.setChecked(n, true);
            },
            else => {},
        };
        return x;
    }
    return null;
}

fn hasBehaviour(n: *const Node) bool {
    return switch (n.tag() orelse return false) {
        .a, .area => n.attr("href") != null,
        .input, .button, .label, .summary => true,
        else => false,
    };
}

pub fn after(vm: *Vm, target: *Node, e: *events.Event, x: Behaviour) Error!void {
    const n = x.node;
    const page = b.pageOfNode(n);
    if (e.prevented) {
        if (n.isTag(.input) and !forms.isDisabled(n)) switch (forms.inputType(n)) {
            .checkbox => try forms.setChecked(n, x.was_checked),
            .radio => {
                try forms.setChecked(n, x.was_checked);
                if (x.previous) |p| try forms.setChecked(p, true);
            },
            else => {},
        };
        return;
    }
    switch (n.tag().?) {
        .a, .area => try page.followLink(n),
        .label => {
            const control = forms.labelled(n) orelse return;
            if (control.contains(target)) return;
            var it: ?*Node = target;
            while (it) |t| : (it = t.parent) {
                if (t == n) break;
                switch (t.tag() orelse .unknown) {
                    .a, .button, .input, .select, .textarea => return,
                    else => {},
                }
            }
            if (forms.isDisabled(control)) return;
            if (Page.focusTarget(control)) |t| try page.setFocus(t);
            _ = try click(control, e.trusted);
        },
        .summary => {
            const details = n.parent orelse return;
            if (!details.isTag(.details)) return;
            const open = details.attr("open") == null;
            try tree.setAttribute(details, "open", if (open) "" else null);
            _ = try events.fire(page, try b.wrap(details), "ToggleEvent", "toggle", .{});
        },
        .input => switch (forms.inputType(n)) {
            .checkbox, .radio => if (!forms.isDisabled(n) and n.isConnected() and n.isChecked() != x.was_checked) {
                const v = try b.wrap(n);
                _ = try events.fire(page, v, "Event", "input", .{ .bubbles = true, .composed = true });
                _ = try events.fire(page, v, "Event", "change", .{ .bubbles = true });
            },
            .submit, .image => if (!forms.isDisabled(n)) try submit(vm, n),
            .reset => if (forms.formOf(n)) |f| try forms.reset(f),
            else => {},
        },
        .button => {
            if (forms.isDisabled(n)) return;
            const kind = n.attr("type") orelse "submit";
            if (std.ascii.eqlIgnoreCase(kind, "reset")) {
                if (forms.formOf(n)) |f| try forms.reset(f);
            } else if (!std.ascii.eqlIgnoreCase(kind, "button")) try submit(vm, n);
        },
        else => {},
    }
}

fn submit(_: *Vm, button: *Node) Error!void {
    const form = forms.formOf(button) orelse return;
    try forms.requestSubmit(form, button);
}

pub fn click(node: *Node, is_trusted: bool) Error!bool {
    const page = b.pageOfNode(node);
    return events.fire(page, try b.wrap(node), "PointerEvent", "click", .{ .bubbles = true, .cancelable = true, .composed = true, .trusted = is_trusted, .fields = &.{ .{ "view", .object(page.window.?) }, .{ "pointerId", .int(-1) } } });
}
