//! Fires the events of CSS transitions. The styles themselves change at once: nothing is drawn in between.

const std = @import("std");
const Allocator = std.mem.Allocator;
const css = @import("../css/style.zig");
const rules = @import("../css/transitions.zig");
const js = @import("../js/js.zig");
const Node = @import("../dom.zig").Node;
const Page = @import("../Page.zig");
const Engine = @import("Engine.zig");
const b = @import("bind.zig");
const events = @import("events.zig");
const Error = js.Vm.Error;

pub const Running = struct {
    node: *Node,
    property: css.Property,
    timing: rules.Timing,
    began: f64,
    phase: enum { created, delayed, active } = .created,
    is_cancelled: bool = false,

    fn startsAt(r: *const Running) f64 {
        return r.began + @max(0, r.timing.delay);
    }

    fn endsAt(r: *const Running) f64 {
        return r.began + r.timing.delay + r.timing.duration;
    }
};

/// Starts and cancels transitions for the styles that have just changed.
pub fn stylesChanged(page: *Page) Allocator.Error!void {
    const c = &page.cascade;
    defer {
        c.changes = .empty;
        c.follows_changes = page.transitions.items.len > 0;
    }
    for (c.changes.items) |change| for (rules.animatable) |property| {
        if (!rules.differs(change.old, change.new, property)) continue;
        for (page.transitions.items) |*r| if (r.node == change.node and r.property == property) {
            r.is_cancelled = true;
        };
        const timing = rules.timingOf(change.new, property) orelse continue;
        if (!rules.canInterpolate(change.old, change.new, property)) continue;
        try page.transitions.append(page.gpa, .{ .node = change.node, .property = property, .timing = timing, .began = page.engine.now() });
    };
}

/// When there is next something to do, in the time of `Engine.now`.
pub fn next(e: *const Engine) ?f64 {
    var at: ?f64 = null;
    for (e.pages.items) |p| for (p.transitions.items) |*r| {
        const t = if (r.is_cancelled) 0 else switch (r.phase) {
            .created => 0,
            .delayed => r.startsAt(),
            .active => r.endsAt(),
        };
        at = @min(at orelse t, t);
    };
    return at;
}

pub fn update(e: *Engine) Error!void {
    const at = next(e) orelse return;
    if (at > e.now()) return;
    const list = try e.gpa.dupe(*Page, e.pages.items);
    defer e.gpa.free(list);
    for (list) |p| if (!p.detached and p.transitions.items.len > 0) {
        e.enter(p);
        try updatePage(p);
    };
}

/// Listeners may start and cancel transitions, but only this removes them, so that indices stay valid.
fn updatePage(page: *Page) Error!void {
    var i: usize = 0;
    var left = page.transitions.items.len;
    while (left > 0) : (left -= 1) {
        while (true) {
            const r = page.transitions.items[i];
            const now = page.engine.now();
            if (r.is_cancelled or !isRendered(page, r.node)) {
                _ = page.transitions.orderedRemove(i);
                if (r.phase != .created) try fire(page, &r, "transitioncancel", std.math.clamp(now - r.startsAt(), 0, r.timing.duration));
                break;
            }
            const early = std.math.clamp(-r.timing.delay, 0, r.timing.duration);
            switch (r.phase) {
                .created => {
                    page.transitions.items[i].phase = .delayed;
                    try fire(page, &r, "transitionrun", early);
                },
                .delayed => {
                    if (now < r.startsAt()) {
                        i += 1;
                        break;
                    }
                    page.transitions.items[i].phase = .active;
                    try fire(page, &r, "transitionstart", early);
                },
                .active => {
                    if (now < r.endsAt()) {
                        i += 1;
                        break;
                    }
                    _ = page.transitions.orderedRemove(i);
                    try fire(page, &r, "transitionend", r.timing.duration);
                    break;
                },
            }
            if (page.detached) return;
        }
        if (page.detached) return;
    }
}

fn isRendered(page: *const Page, node: *Node) bool {
    if (!node.isConnected()) return false;
    var it: ?*const Node = node;
    while (it) |n| : (it = n.flatParent()) if (n.data == .element) {
        const computed = page.cascade.previousStyle(n) orelse continue;
        if (computed.style.display == .none) return false;
    };
    return true;
}

fn fire(page: *Page, r: *const Running, name: []const u8, elapsed: f64) Error!void {
    const vm = page.engine.vm;
    const property = try rules.nameText(page.engine.scratch.allocator(), r.property);
    _ = try events.fire(page, try b.wrap(r.node), "TransitionEvent", name, .{ .bubbles = true, .cancelable = std.mem.eql(u8, name, "transitionend"), .fields = &.{
        .{ "propertyName", try b.text(vm, property) },
        .{ "elapsedTime", .number(elapsed / 1000) },
    } });
    try page.engine.checkpoint();
}
