const std = @import("std");
const Allocator = std.mem.Allocator;
const js = @import("../js/js.zig");
const Heap = js.Heap;
const Page = @import("../Page.zig");
const b = @import("bind.zig");
const Vm = b.Vm;
const Value = b.Value;
const Object = b.Object;
const Call = b.Call;
const Error = b.Error;
const Node = b.Node;
const HostClass = js.object.HostClass;
const helpers = js.helpers;
const activation = @import("activation.zig");

pub const Listener = struct {
    id: u32,
    type: Value,
    callback: Value,
    capture: bool = false,
    once: bool = false,
    passive: bool = false,
    is_handler: bool = false,
    source: ?[]const u8 = null,
    signal: Value = .undefined,
};

pub const Listeners = struct {
    items: std.ArrayList(Listener) = .empty,
    next_id: u32 = 1,

    pub fn trace(l: *Listeners, h: *Heap) void {
        for (l.items.items) |i| {
            h.mark(i.type);
            h.mark(i.callback);
            h.mark(i.signal);
        }
    }

    pub fn add(l: *Listeners, gpa: Allocator, listener: Listener) Allocator.Error!void {
        for (l.items.items) |*i| if (i.type == listener.type and i.is_handler == listener.is_handler) {
            if (listener.is_handler) {
                i.callback = listener.callback;
                i.source = listener.source;
                return;
            }
            if (i.callback == listener.callback and i.capture == listener.capture) return;
        };
        var new = listener;
        new.id = l.next_id;
        l.next_id += 1;
        try l.items.append(gpa, new);
    }

    fn indexOf(l: *Listeners, id: u32) ?usize {
        for (l.items.items, 0..) |i, n| if (i.id == id) return n;
        return null;
    }

    pub fn handler(l: *Listeners, kind: Value) ?*Listener {
        for (l.items.items) |*i| if (i.is_handler and i.type == kind) return i;
        return null;
    }
};

const Default = union(enum) { null, undefined, zero, false, empty };
const Field = struct { []const u8, Default };

pub const Kind = struct {
    name: []const u8,
    parent: ?*const Kind,
    fields: []const Field,

    fn count(k: *const Kind) usize {
        return k.fields.len + if (k.parent) |p| p.count() else 0;
    }

    fn initialize(k: *const Kind, vm: *Vm, init: Value, out: []Value) Error!void {
        const base = if (k.parent) |p| p.count() else 0;
        if (k.parent) |p| try p.initialize(vm, init, out[0..base]);
        for (k.fields, out[base..]) |f, *slot| {
            const given = if (init.isObject()) try b.member(vm, init, f[0]) else .undefined;
            slot.* = if (given == .undefined) switch (f[1]) {
                .null => .null,
                .undefined => .undefined,
                .zero => .int(0),
                .false => .false,
                .empty => vm.name(.empty),
            } else switch (f[1]) {
                .zero => if (given.isNumber()) given else .number(try vm.toNumber(given)),
                .false => .boolean(given.truthy()),
                .empty => .string(try vm.toString(given)),
                else => given,
            };
        }
    }

    fn index(k: *const Kind, name: []const u8) ?usize {
        const base = if (k.parent) |p| p.count() else 0;
        for (k.fields, base..) |f, i| if (std.mem.eql(u8, f[0], name)) return i;
        return if (k.parent) |p| p.index(name) else null;
    }

    fn isA(k: *const Kind, other: *const Kind) bool {
        var it: ?*const Kind = k;
        while (it) |x| : (it = x.parent) if (x == other) return true;
        return false;
    }
};

const plain: Kind = .{ .name = "Event", .parent = null, .fields = &.{} };
const ui: Kind = .{ .name = "UIEvent", .parent = &plain, .fields = &.{ .{ "view", .null }, .{ "detail", .zero }, .{ "which", .zero } } };
const mouse: Kind = .{ .name = "MouseEvent", .parent = &ui, .fields = &.{
    .{ "screenX", .zero },  .{ "screenY", .zero },   .{ "clientX", .zero },   .{ "clientY", .zero },
    .{ "ctrlKey", .false }, .{ "shiftKey", .false }, .{ "altKey", .false },   .{ "metaKey", .false },
    .{ "button", .zero },   .{ "buttons", .zero },   .{ "movementX", .zero }, .{ "movementY", .zero },
} };
const keyboard: Kind = .{ .name = "KeyboardEvent", .parent = &ui, .fields = &.{
    .{ "key", .empty },         .{ "code", .empty },    .{ "location", .zero },  .{ "repeat", .false },
    .{ "isComposing", .false }, .{ "ctrlKey", .false }, .{ "shiftKey", .false }, .{ "altKey", .false },
    .{ "metaKey", .false },     .{ "charCode", .zero }, .{ "keyCode", .zero },
} };

pub const kinds = [_]*const Kind{
    &plain,
    &ui,
    &mouse,
    &keyboard,
    &.{ .name = "PointerEvent", .parent = &mouse, .fields = &.{ .{ "pointerId", .zero }, .{ "width", .zero }, .{ "height", .zero }, .{ "pressure", .zero }, .{ "pointerType", .empty }, .{ "isPrimary", .false } } },
    &.{ .name = "WheelEvent", .parent = &mouse, .fields = &.{ .{ "deltaX", .zero }, .{ "deltaY", .zero }, .{ "deltaZ", .zero }, .{ "deltaMode", .zero } } },
    &.{ .name = "DragEvent", .parent = &mouse, .fields = &.{.{ "dataTransfer", .null }} },
    &.{ .name = "FocusEvent", .parent = &ui, .fields = &.{} },
    &.{ .name = "InputEvent", .parent = &ui, .fields = &.{ .{ "data", .null }, .{ "inputType", .empty }, .{ "isComposing", .false }, .{ "dataTransfer", .null } } },
    &.{ .name = "CompositionEvent", .parent = &ui, .fields = &.{.{ "data", .empty }} },
    &.{ .name = "TouchEvent", .parent = &ui, .fields = &.{ .{ "touches", .undefined }, .{ "targetTouches", .undefined }, .{ "changedTouches", .undefined } } },
    &.{ .name = "CustomEvent", .parent = &plain, .fields = &.{.{ "detail", .null }} },
    &.{ .name = "MessageEvent", .parent = &plain, .fields = &.{ .{ "data", .null }, .{ "origin", .empty }, .{ "lastEventId", .empty }, .{ "source", .null }, .{ "ports", .undefined } } },
    &.{ .name = "ErrorEvent", .parent = &plain, .fields = &.{ .{ "message", .empty }, .{ "filename", .empty }, .{ "lineno", .zero }, .{ "colno", .zero }, .{ "error", .undefined } } },
    &.{ .name = "ProgressEvent", .parent = &plain, .fields = &.{ .{ "lengthComputable", .false }, .{ "loaded", .zero }, .{ "total", .zero } } },
    &.{ .name = "PopStateEvent", .parent = &plain, .fields = &.{.{ "state", .null }} },
    &.{ .name = "HashChangeEvent", .parent = &plain, .fields = &.{ .{ "oldURL", .empty }, .{ "newURL", .empty } } },
    &.{ .name = "PageTransitionEvent", .parent = &plain, .fields = &.{.{ "persisted", .false }} },
    &.{ .name = "TransitionEvent", .parent = &plain, .fields = &.{ .{ "propertyName", .empty }, .{ "elapsedTime", .zero }, .{ "pseudoElement", .empty } } },
    &.{ .name = "AnimationEvent", .parent = &plain, .fields = &.{ .{ "animationName", .empty }, .{ "elapsedTime", .zero }, .{ "pseudoElement", .empty } } },
    &.{ .name = "ClipboardEvent", .parent = &plain, .fields = &.{.{ "clipboardData", .null }} },
    &.{ .name = "StorageEvent", .parent = &plain, .fields = &.{ .{ "key", .null }, .{ "oldValue", .null }, .{ "newValue", .null }, .{ "url", .empty }, .{ "storageArea", .null } } },
    &.{ .name = "SubmitEvent", .parent = &plain, .fields = &.{.{ "submitter", .null }} },
    &.{ .name = "FormDataEvent", .parent = &plain, .fields = &.{.{ "formData", .null }} },
    &.{ .name = "PromiseRejectionEvent", .parent = &plain, .fields = &.{ .{ "promise", .undefined }, .{ "reason", .undefined } } },
    &.{ .name = "CloseEvent", .parent = &plain, .fields = &.{ .{ "wasClean", .false }, .{ "code", .zero }, .{ "reason", .empty } } },
    &.{ .name = "ToggleEvent", .parent = &plain, .fields = &.{ .{ "oldState", .empty }, .{ "newState", .empty } } },
    &.{ .name = "BeforeUnloadEvent", .parent = &plain, .fields = &.{.{ "returnValue", .empty }} },
    &.{ .name = "MediaQueryListEvent", .parent = &plain, .fields = &.{ .{ "media", .empty }, .{ "matches", .false } } },
};

fn kindNamed(name: []const u8) ?usize {
    for (kinds, 0..) |k, i| if (std.ascii.eqlIgnoreCase(k.name, name)) return i;
    return null;
}

pub const Step = struct {
    object: Value = .empty,
    node: ?*Node = null,
    page: ?*Page = null,
    listeners: ?*Listeners,
    target: ?*Node = null,
    is_target: bool,
};

pub const Event = struct {
    gpa: Allocator,
    kind: *const Kind,
    type: Value,
    target: Value = .null,
    current: Value = .null,
    related: Value = .null,
    phase: u8 = 0,
    bubbles: bool = false,
    cancelable: bool = false,
    composed: bool = false,
    stopped: bool = false,
    stopped_now: bool = false,
    prevented: bool = false,
    in_passive: bool = false,
    dispatching: bool = false,
    trusted: bool = false,
    time: f64,
    path: []const Step = &.{},
    fields: []Value,

    fn trace(o: *Object, h: *Heap) void {
        const e: *Event = @ptrCast(@alignCast(o.data.host.ptr.?));
        h.mark(e.type);
        h.mark(e.target);
        h.mark(e.current);
        h.mark(e.related);
        h.markAll(e.fields);
        for (e.path) |s| if (s.object != .empty) h.mark(s.object);
    }

    fn finalize(o: *Object, gpa: Allocator) void {
        const e: *Event = @ptrCast(@alignCast(o.data.host.ptr.?));
        gpa.free(e.fields);
        gpa.destroy(e);
    }
};

pub const event_class: HostClass = .{ .name = "Event", .trace = Event.trace, .finalize = Event.finalize };

pub fn eventFrom(v: Value) ?*Event {
    return @ptrCast(@alignCast(b.hostPointer(v, &event_class) orelse return null));
}

fn thisEvent(vm: *Vm, c: *const Call) Error!*Event {
    return eventFrom(c.this) orelse vm.throwType("Illegal invocation", .{});
}

pub const Options = struct {
    bubbles: bool = false,
    cancelable: bool = false,
    composed: bool = false,
    trusted: bool = true,
    fields: []const struct { []const u8, Value } = &.{},
    related: Value = .null,
};

pub fn create(page: *Page, kind_name: []const u8, event_type: []const u8, options: Options) Error!Value {
    const vm = page.engine.vm;
    const index = kindNamed(kind_name).?;
    const v = try make(vm, page, index, page.event_prototypes[index], .string(try vm.intern(event_type)));
    const e = eventFrom(v).?;
    e.bubbles = options.bubbles;
    e.cancelable = options.cancelable;
    e.composed = options.composed;
    e.trusted = options.trusted;
    e.related = options.related;
    try e.kind.initialize(vm, .undefined, e.fields);
    for (options.fields) |f| e.fields[e.kind.index(f[0]).?] = f[1];
    return v;
}

fn make(vm: *Vm, page: *Page, index: usize, prototype: *Object, event_type: Value) Error!Value {
    const kind = kinds[index];
    const e = try vm.gpa.create(Event);
    e.* = .{ .gpa = vm.gpa, .kind = kind, .type = event_type, .time = page.now(), .fields = &.{} };
    e.fields = try vm.gpa.alloc(Value, kind.count());
    @memset(e.fields, .undefined);
    const o = try vm.newObjectWith(prototype, .platform);
    o.data = .{ .host = .{ .class = &event_class, .ptr = e } };
    return .object(o);
}

fn construct(vm: *Vm, c: *const Call) Error!Value {
    if (!c.isConstruct()) return vm.throwType("Please use the 'new' operator, this DOM object constructor cannot be called as a function.", .{});
    if (c.args.len == 0) return vm.throwType("1 argument required, but only 0 present.", .{});
    const page = b.pageOf(vm);
    const event_type: Value = .string(try vm.intern(try b.string(vm, c.arg(0))));
    const prototype = try vm.get(c.new_target, vm.name(.prototype));
    const v = try make(vm, page, c.native().magic, if (prototype.isObject()) prototype.asObject() else page.event_prototypes[c.native().magic], event_type);
    const e = eventFrom(v).?;
    const init = c.arg(1);
    e.bubbles = try b.flag(vm, init, "bubbles");
    e.cancelable = try b.flag(vm, init, "cancelable");
    e.composed = try b.flag(vm, init, "composed");
    if (init.isObject() and e.kind.isA(&ui)) {
        const related = try b.member(vm, init, "relatedTarget");
        if (related.isObject()) e.related = related;
    }
    try e.kind.initialize(vm, init, e.fields);
    if (e.kind == &keyboard and e.fields[ui.index("which").?] == Value.int(0)) {
        const code = e.fields[keyboard.index("keyCode").?];
        e.fields[ui.index("which").?] = if (code == Value.int(0)) e.fields[keyboard.index("charCode").?] else code;
    }
    return v;
}

pub fn createLegacy(vm: *Vm, name: []const u8) Error!Value {
    const page = b.pageOf(vm);
    const aliases = [_][2][]const u8{ .{ "events", "Event" }, .{ "htmlevents", "Event" }, .{ "mouseevents", "MouseEvent" }, .{ "uievents", "UIEvent" }, .{ "keyevents", "KeyboardEvent" } };
    var wanted = name;
    for (aliases) |a| if (std.ascii.eqlIgnoreCase(a[0], name)) {
        wanted = a[1];
    };
    if (kindNamed(wanted) == null) return b.throwDom(vm, "NotSupportedError", "The provided event type ('{s}') is invalid.", .{name});
    return create(page, wanted, "", .{ .trusted = false });
}

const Getter = enum(u32) { type, target, srcElement, currentTarget, relatedTarget, eventPhase, bubbles, cancelable, composed, defaultPrevented, isTrusted, timeStamp, returnValue, cancelBubble };

fn get(vm: *Vm, c: *const Call) Error!Value {
    const e = try thisEvent(vm, c);
    return switch (@as(Getter, @fromBackingInt(c.native().magic))) {
        .type => e.type,
        .target, .srcElement => e.target,
        .currentTarget => e.current,
        .relatedTarget => e.related,
        .eventPhase => .int(e.phase),
        .bubbles => .boolean(e.bubbles),
        .cancelable => .boolean(e.cancelable),
        .composed => .boolean(e.composed),
        .defaultPrevented => .boolean(e.prevented),
        .isTrusted => .boolean(e.trusted),
        .timeStamp => .number(e.time),
        .returnValue => .boolean(!e.prevented),
        .cancelBubble => .boolean(e.stopped),
    };
}

fn set(vm: *Vm, c: *const Call) Error!Value {
    const e = try thisEvent(vm, c);
    switch (@as(Getter, @fromBackingInt(c.native().magic))) {
        .returnValue => if (!c.arg(0).truthy() and e.cancelable and !e.in_passive) {
            e.prevented = true;
        },
        .cancelBubble => if (c.arg(0).truthy()) {
            e.stopped = true;
        },
        else => {},
    }
    return .undefined;
}

fn field(vm: *Vm, c: *const Call) Error!Value {
    const e = try thisEvent(vm, c);
    const i = c.native().magic;
    return if (i < e.fields.len) e.fields[i] else .undefined;
}

fn mouseAlias(vm: *Vm, c: *const Call) Error!Value {
    const e = try thisEvent(vm, c);
    const page = b.pageOf(vm);
    const x = c.native().magic & 1 == 0;
    const value = e.fields[mouse.index(if (x) "clientX" else "clientY").?].asNumber();
    if (c.native().magic < 2) return .number(value + page.scroll[if (x) 0 else 1]);
    const node = b.nodeFrom(e.target) orelse return .number(value);
    const rect = (try b.pageOfNode(node).rectOf(node)) orelse return .number(value);
    return .number(value - if (x) rect.x else rect.y);
}

fn preventDefault(vm: *Vm, c: *const Call) Error!Value {
    const e = try thisEvent(vm, c);
    if (e.cancelable and !e.in_passive) e.prevented = true;
    return .undefined;
}

fn stopPropagation(vm: *Vm, c: *const Call) Error!Value {
    const e = try thisEvent(vm, c);
    e.stopped = true;
    if (c.native().magic == 1) e.stopped_now = true;
    return .undefined;
}

fn composedPath(vm: *Vm, c: *const Call) Error!Value {
    const e = try thisEvent(vm, c);
    const list = try vm.newArray(&.{});
    if (!e.dispatching) return .object(list);
    for (e.path) |s| try list.push(&vm.heap, try stepObject(&s));
    return .object(list);
}

fn initEvent(vm: *Vm, c: *const Call) Error!Value {
    const e = try thisEvent(vm, c);
    if (e.dispatching) return .undefined;
    e.type = .string(try vm.intern(try b.string(vm, c.arg(0))));
    e.bubbles = c.arg(1).truthy();
    e.cancelable = c.arg(2).truthy();
    e.stopped = false;
    e.prevented = false;
    if (c.native().magic == 1) e.fields[e.kind.index("detail").?] = c.arg(3);
    return .undefined;
}

fn getModifierState(vm: *Vm, c: *const Call) Error!Value {
    const e = try thisEvent(vm, c);
    const name = try b.string(vm, c.arg(0));
    const names = [_][2][]const u8{ .{ "Control", "ctrlKey" }, .{ "Shift", "shiftKey" }, .{ "Alt", "altKey" }, .{ "Meta", "metaKey" } };
    for (names) |n| if (std.mem.eql(u8, n[0], name)) if (e.kind.index(n[1])) |i| return e.fields[i];
    return .false;
}

pub fn install(vm: *Vm, page: *Page) Error!void {
    const h = &vm.heap;
    page.event_prototypes = try page.arena.allocator().alloc(*Object, kinds.len);
    for (kinds, page.event_prototypes, 0..) |k, *slot, i| {
        const parent = if (k.parent) |p| blk: {
            for (kinds, 0..) |other, n| if (other == p) break :blk page.event_prototypes[n];
            unreachable;
        } else vm.realm.get(.object_prototype);
        const p = try vm.newObjectWith(parent, .object);
        slot.* = p;
        page.event_count = i + 1;
        const constructor = try helpers.constructorMagic(vm, k.name, construct, 1, p, @intCast(i));
        try helpers.tag(vm, p, k.name);
        if (k.parent) |parent_kind| {
            const outer = try vm.getNamed(.object(vm.realm.global), parent_kind.name);
            try constructor.setPrototypeRaw(h, outer.asObject());
        }
        const base = if (k.parent) |x| x.count() else 0;
        for (k.fields, base..) |f, n| try helpers.accessor(vm, p, f[0], field, null, @intCast(n));
        if (i == 0) {
            for (std.enums.values(Getter)) |g| try helpers.accessor(vm, p, @tagName(g), get, if (g == .returnValue or g == .cancelBubble) set else null, @backingInt(g));
            try helpers.methods(vm, p, &.{ .{ "preventDefault", preventDefault, 0 }, .{ "composedPath", composedPath, 0 }, .{ "initEvent", initEvent, 3 }, .{ "stopPropagation", stopPropagation, 0 } });
            try vm.define(p, try vm.keyFrom("stopImmediatePropagation"), .object(try vm.newNative(try vm.keyFrom("stopImmediatePropagation"), stopPropagation, .{ .magic = 1 })), .method);
            for ([_]*Object{ p, constructor }) |o| for ([_][]const u8{ "NONE", "CAPTURING_PHASE", "AT_TARGET", "BUBBLING_PHASE" }, 0..) |name, v| try helpers.constant(vm, o, name, .int(@intCast(v)));
        }
        if (k == &ui) try helpers.accessor(vm, p, "relatedTarget", get, null, @backingInt(Getter.relatedTarget));
        if (k == &mouse) {
            for ([_][]const u8{ "pageX", "pageY", "offsetX", "offsetY" }, 0..) |name, n| try helpers.accessor(vm, p, name, mouseAlias, null, @intCast(n));
            for ([_][]const u8{ "x", "y" }, [_][]const u8{ "clientX", "clientY" }) |name, of| try helpers.accessor(vm, p, name, field, null, @intCast(mouse.index(of).?));
        }
        if (k == &mouse or k == &keyboard) try helpers.methods(vm, p, &.{.{ "getModifierState", getModifierState, 1 }});
        if (std.mem.eql(u8, k.name, "CustomEvent")) try vm.define(p, try vm.keyFrom("initCustomEvent"), .object(try vm.newNative(try vm.keyFrom("initCustomEvent"), initEvent, .{ .magic = 1 })), .method);
        if (std.mem.eql(u8, k.name, "WheelEvent")) for ([_][]const u8{ "DOM_DELTA_PIXEL", "DOM_DELTA_LINE", "DOM_DELTA_PAGE" }, 0..) |name, v| {
            for ([_]*Object{ p, constructor }) |o| try helpers.constant(vm, o, name, .int(@intCast(v)));
        };
    }
}

pub fn listenersOf(vm: *Vm, this: Value, make_new: bool) Error!?*Listeners {
    const v: Value = if (this.isNullish()) .object(vm.realm.global) else this;
    if (b.nodeFrom(v)) |node| {
        if (node.listeners) |l| return @ptrCast(@alignCast(l));
        if (!make_new) return null;
        const page = b.pageOfNode(node);
        const l = try page.arena.allocator().create(Listeners);
        l.* = .{};
        node.listeners = l;
        try page.listened.append(page.arena.allocator(), l);
        return l;
    }
    if (b.hostPointer(v, &b.window_class)) |p| return &@as(*Page, @ptrCast(@alignCast(p))).listeners;
    if (v.isObject() and v.asObject().class == .platform and v.asObject().data.host.class == &b.target_class) return @ptrCast(@alignCast(v.asObject().data.host.ptr.?));
    return vm.throwType("Illegal invocation", .{});
}

fn constructTarget(vm: *Vm, c: *const Call) Error!Value {
    if (!c.isConstruct()) return vm.throwType("Illegal constructor", .{});
    const prototype = try vm.get(c.new_target, vm.name(.prototype));
    const list = try vm.gpa.create(Listeners);
    list.* = .{};
    const o = try vm.newObjectWith(if (prototype.isObject()) prototype.asObject() else b.pageOf(vm).prototype(.EventTarget), .platform);
    o.data = .{ .host = .{ .class = &b.target_class, .ptr = list } };
    return .object(o);
}

fn captureOf(vm: *Vm, options: Value) Error!bool {
    return if (options.isObject()) b.flag(vm, options, "capture") else options.truthy();
}

fn addEventListener(vm: *Vm, c: *const Call) Error!Value {
    const callback = c.arg(1);
    if (!callback.isObject()) return .undefined;
    const options = c.arg(2);
    const list = (try listenersOf(vm, c.this, true)).?;
    var listener: Listener = .{
        .id = 0,
        .type = .string(try vm.atoms.intern(&vm.heap, try vm.toString(c.arg(0)))),
        .callback = callback,
        .capture = try captureOf(vm, options),
    };
    if (options.isObject()) {
        listener.once = try b.flag(vm, options, "once");
        listener.passive = try b.flag(vm, options, "passive");
        listener.signal = try b.member(vm, options, "signal");
        if (listener.signal.isObject() and try b.flag(vm, listener.signal, "aborted")) return .undefined;
    }
    try list.add(vm.gpa, listener);
    return .undefined;
}

fn removeEventListener(vm: *Vm, c: *const Call) Error!Value {
    const list = (try listenersOf(vm, c.this, false)) orelse return .undefined;
    const kind: Value = .string(try vm.atoms.intern(&vm.heap, try vm.toString(c.arg(0))));
    const capture = try captureOf(vm, c.arg(2));
    for (list.items.items, 0..) |l, i| {
        if (l.is_handler or l.type != kind or l.callback != c.arg(1) or l.capture != capture) continue;
        _ = list.items.orderedRemove(i);
        break;
    }
    return .undefined;
}

fn dispatchEvent(vm: *Vm, c: *const Call) Error!Value {
    const e = eventFrom(c.arg(0)) orelse return vm.throwType("parameter 1 is not of type 'Event'.", .{});
    if (e.dispatching) return b.throwDom(vm, "InvalidStateError", "The event is already being dispatched.", .{});
    e.trusted = false;
    return .boolean(try dispatch(vm, if (c.this.isNullish()) .object(vm.realm.global) else c.this, c.arg(0)));
}

pub fn installTarget(vm: *Vm, page: *Page) Error!void {
    const p = page.prototype(.EventTarget);
    try helpers.methods(vm, p, &.{ .{ "addEventListener", addEventListener, 2 }, .{ "removeEventListener", removeEventListener, 2 }, .{ "dispatchEvent", dispatchEvent, 1 } });
}

pub const constructEventTarget = constructTarget;

fn stepObject(s: *const Step) Error!Value {
    if (s.object != .empty) return s.object;
    if (s.node) |n| return b.wrap(n);
    return .object(s.page.?.window.?);
}

fn retarget(node: *Node, relative: *Node) *Node {
    var it = node;
    while (true) {
        const top = it.topmost();
        if (!top.isShadowRoot() or includes(top, relative)) return it;
        it = top.host.?;
    }
}

fn includes(shadow: *Node, node: *Node) bool {
    var it: ?*Node = node;
    while (it) |n| {
        const top = n.topmost();
        if (top == shadow) return true;
        it = if (top.isShadowRoot()) top.host else null;
    }
    return false;
}

fn buildPath(a: Allocator, node: *Node, e: *const Event) Error![]Step {
    var path: std.ArrayList(Step) = .empty;
    var it: ?*Node = node;
    var target = node;
    while (it) |n| {
        try path.append(a, .{ .node = n, .listeners = @ptrCast(@alignCast(n.listeners)), .target = target, .is_target = n == target });
        if (n.parent) |p| {
            if (p.shadow != null) if (n.flatParent()) |slot| {
                var s: ?*Node = slot;
                while (s) |x| : (s = x.parent) {
                    try path.append(a, .{ .node = x, .listeners = @ptrCast(@alignCast(x.listeners)), .target = target, .is_target = false });
                }
            };
            it = p;
        } else if (n.isShadowRoot()) {
            if (!e.composed and n == node.topmost()) break;
            if (includes(n, target)) target = n.host.?;
            it = n.host;
        } else {
            if (n.data == .document and n.document.has_view) {
                const page = b.pageOfNode(n);
                const load: Value = .string(try page.engine.vm.intern("load"));
                if (e.type != load) try path.append(a, .{ .page = page, .listeners = &page.listeners, .target = target, .is_target = false });
            }
            it = null;
        }
    }
    return path.items;
}

pub fn dispatch(vm: *Vm, target: Value, event: Value) Error!bool {
    const e = eventFrom(event).?;
    e.dispatching = true;
    e.stopped = false;
    e.stopped_now = false;
    e.target = target;
    const a = b.scratch(vm);
    const node = b.nodeFrom(target);
    const path: []Step = if (node) |n| try buildPath(a, n, e) else blk: {
        const one = try a.alloc(Step, 1);
        one[0] = .{ .object = target, .listeners = try listenersOf(vm, target, false), .is_target = true };
        break :blk one;
    };
    e.path = path;
    defer e.path = &.{};
    const behaviour = if (node) |n| try activation.before(vm, n, e) else null;

    var i = path.len;
    while (i > 0) {
        i -= 1;
        const s = &path[i];
        if (e.stopped) break;
        if (s.listeners == null) continue;
        e.phase = if (s.is_target) 2 else 1;
        try invoke(vm, s, event, e, true);
    }
    for (path) |*s| {
        if (e.stopped) break;
        if (!s.is_target and !e.bubbles) continue;
        if (s.listeners == null) continue;
        e.phase = if (s.is_target) 2 else 3;
        try invoke(vm, s, event, e, false);
    }
    e.phase = 0;
    e.current = .null;
    e.dispatching = false;
    if (node) |n| {
        const last = path[path.len - 1];
        if (last.target) |t| e.target = try b.wrap(t);
        if (behaviour) |x| try activation.after(vm, n, e, x);
    }
    return !e.prevented;
}

fn invoke(vm: *Vm, s: *Step, event: Value, e: *Event, capturing: bool) Error!void {
    const list = s.listeners.?;
    var any = false;
    for (list.items.items) |l| if (l.type == e.type and l.capture == capturing) {
        any = true;
    };
    if (!any) return;
    const engine = b.engineOf(vm);
    const snapshot = try b.scratch(vm).dupe(Listener, list.items.items);
    const object = try stepObject(s);
    s.object = object;
    if (s.target) |t| e.target = try b.wrap(t);
    e.current = object;
    for (snapshot) |l| {
        if (l.type != e.type or l.capture != capturing) continue;
        const index = list.indexOf(l.id) orelse continue;
        if (l.signal.isObject() and try b.flag(vm, l.signal, "aborted")) {
            _ = list.items.orderedRemove(index);
            continue;
        }
        var callback = list.items.items[index].callback;
        if (l.once) _ = list.items.orderedRemove(index);
        e.in_passive = l.passive;
        defer e.in_passive = false;
        if (l.is_handler) {
            if (callback == .undefined) callback = try compileHandler(vm, s, list, l);
            if (!Vm.isCallable(callback)) continue;
            const is_error = s.page != null and std.mem.eql(u8, e.kind.name, "ErrorEvent");
            const result = if (is_error)
                try engine.callback(callback, object, &.{ e.fields[0], e.fields[1], e.fields[2], e.fields[3], e.fields[4] })
            else
                try engine.callback(callback, object, &.{event});
            if (result) |r| if (r == (if (is_error) Value.true else Value.false) and e.cancelable) {
                e.prevented = true;
            };
        } else if (Vm.isCallable(callback)) {
            _ = try engine.callback(callback, object, &.{event});
        } else {
            const method = vm.getNamed(callback, "handleEvent") catch |err| {
                if (err != error.JsException) return err;
                try engine.report(vm.exception);
                continue;
            };
            if (Vm.isCallable(method)) _ = try engine.callback(method, callback, &.{event});
        }
        if (e.stopped_now) break;
    }
}

fn compileHandler(vm: *Vm, s: *const Step, list: *Listeners, l: Listener) Error!Value {
    const source = l.source orelse return .undefined;
    const page = if (s.node) |n| b.pageOfNode(n) else s.page orelse return .undefined;
    const saved = vm.realm;
    vm.realm = page.realm;
    defer vm.realm = saved;
    const f = vm.createFunction("event", source, false, false) catch |err| {
        if (err != error.JsException) return err;
        try page.engine.report(vm.exception);
        return .undefined;
    };
    if (list.indexOf(l.id)) |i| list.items.items[i].callback = f;
    return f;
}

pub fn fire(page: *Page, target: Value, kind: []const u8, event_type: []const u8, options: Options) Error!bool {
    const vm = page.engine.vm;
    const saved = vm.realm;
    vm.realm = page.realm;
    defer vm.realm = saved;
    const event = try create(page, kind, event_type, options);
    return dispatch(vm, target, event);
}

fn typeOfHandler(vm: *Vm, c: *const Call) Value {
    _ = vm;
    return c.native().captures[0];
}

fn handlerTarget(vm: *Vm, c: *const Call) Value {
    const node = b.nodeFrom(c.this) orelse return c.this;
    if (node.isTag(.body) and c.native().magic == 1) if (b.pageOfNode(node).window) |w| return .object(w);
    _ = vm;
    return c.this;
}

fn getHandler(vm: *Vm, c: *const Call) Error!Value {
    const list = (try listenersOf(vm, handlerTarget(vm, c), false)) orelse return .null;
    const l = list.handler(typeOfHandler(vm, c)) orelse return .null;
    if (l.callback == .undefined and l.source != null) {
        const node = b.nodeFrom(c.this);
        const s: Step = .{ .node = node, .page = b.pageOf(vm), .listeners = list, .is_target = true };
        return compileHandler(vm, &s, list, l.*);
    }
    return if (l.callback.isObject()) l.callback else .null;
}

fn setHandler(vm: *Vm, c: *const Call) Error!Value {
    const v = c.arg(0);
    const list = (try listenersOf(vm, handlerTarget(vm, c), v.isObject())) orelse return .undefined;
    try list.add(vm.gpa, .{ .id = 0, .type = typeOfHandler(vm, c), .callback = if (v.isObject()) v else .null, .is_handler = true });
    return .undefined;
}

const shared_handlers = [_][]const u8{
    "abort",          "auxclick",       "beforeinput",  "blur",          "cancel",             "canplay",           "change",           "click",        "close",
    "contextmenu",    "copy",           "cut",          "dblclick",      "drag",               "dragend",           "dragenter",        "dragleave",    "dragover",
    "dragstart",      "drop",           "error",        "focus",         "input",              "invalid",           "keydown",          "keypress",     "keyup",
    "load",           "loadstart",      "mousedown",    "mouseenter",    "mouseleave",         "mousemove",         "mouseout",         "mouseover",    "mouseup",
    "paste",          "pointerdown",    "pointerenter", "pointerleave",  "pointermove",        "pointerout",        "pointerover",      "pointerup",    "pointercancel",
    "reset",          "resize",         "scroll",       "select",        "selectstart",        "selectionchange",   "submit",           "toggle",       "touchcancel",
    "touchend",       "touchmove",      "touchstart",   "transitionend", "transitionrun",      "transitionstart",   "transitioncancel", "animationend", "animationiteration",
    "animationstart", "wheel",          "progress",     "slotchange",    "lostpointercapture", "gotpointercapture", "ended",            "pause",        "play",
    "canplaythrough", "durationchange", "emptied",      "loadeddata",    "loadedmetadata",     "playing",           "ratechange",       "seeked",       "seeking",
    "stalled",        "suspend",        "timeupdate",   "volumechange",  "waiting",
};
const window_handlers = [_][]const u8{ "beforeunload", "hashchange", "message", "messageerror", "offline", "online", "pagehide", "pageshow", "popstate", "storage", "unhandledrejection", "rejectionhandled", "unload", "languagechange" };

pub fn installHandlers(vm: *Vm, o: *Object, which: enum { element, document, window }) Error!void {
    for (shared_handlers) |name| try installHandler(vm, o, name, 0);
    if (which == .document) for ([_][]const u8{ "readystatechange", "visibilitychange" }) |name| try installHandler(vm, o, name, 0);
    if (which == .window) for (window_handlers) |name| try installHandler(vm, o, name, 0);
}

pub fn installBodyHandlers(vm: *Vm, o: *Object) Error!void {
    for (window_handlers) |name| try installHandler(vm, o, name, 1);
    for ([_][]const u8{ "blur", "error", "focus", "load", "resize", "scroll" }) |name| try installHandler(vm, o, name, 1);
}

pub fn installHandler(vm: *Vm, o: *Object, name: []const u8, magic: u32) Error!void {
    var buffer: [40]u8 = undefined;
    const property = std.fmt.bufPrint(&buffer, "on{s}", .{name}) catch unreachable;
    const key: Value = .string(try vm.internLatin1(property));
    const options: Vm.NativeOptions = .{ .captures = .{ .string(try vm.internLatin1(name)), .undefined, .undefined }, .magic = magic };
    try vm.defineAccessor(o, key, try vm.newNative(key, getHandler, options), try vm.newNative(key, setHandler, options), .{ .configurable = true, .enumerable = true });
}

pub fn attributeHandler(vm: *Vm, node: *Node, name: []const u8, value: ?[]const u8) Error!void {
    if (name.len < 4 or name[0] != 'o' or name[1] != 'n' or node.element().?.namespace == .none) return;
    const page = b.pageOfNode(node);
    const target: Value = if (node.isTag(.body)) blk: {
        for (window_handlers ++ [_][]const u8{ "blur", "error", "focus", "load", "resize", "scroll" }) |n| {
            if (std.mem.eql(u8, n, name[2..])) if (page.window) |w| break :blk .object(w);
        }
        break :blk try b.wrap(node);
    } else try b.wrap(node);
    const list = (try listenersOf(vm, target, true)).?;
    try list.add(vm.gpa, .{ .id = 0, .type = .string(try vm.intern(name[2..])), .callback = .undefined, .is_handler = true, .source = value });
}
