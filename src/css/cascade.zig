const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Node = dom.Node;
const parser = @import("parser.zig");
const selector = @import("selector.zig");
const media = @import("media.zig");
const css = @import("style.zig");
const Style = css.Style;
const Computed = css.Computed;
const Viewport = css.Viewport;
const CustomProperties = css.CustomProperties;

const Cascade = @This();
const directions = @import("directions.zig");

pub const Sheets = struct {
    user_agent: *const parser.Stylesheet,
    author: []const parser.Stylesheet,
};

pub const Provider = struct {
    context: *anyopaque,
    sheets: *const fn (*anyopaque, *Node) Allocator.Error![]const *const parser.Stylesheet,
};

pub fn computeStyles(arena: Allocator, document: *const dom.Document, sheets: Sheets, viewport: Viewport) Allocator.Error!css.StyleMap {
    const c = try arena.create(Cascade);
    c.* = .init(arena);
    try c.setUserAgent(sheets.user_agent, viewport);
    const author = try arena.alloc(*const parser.Stylesheet, sheets.author.len);
    for (author, sheets.author) |*to, *from| to.* = from;
    c.document_rules = try c.compile(author);
    try c.restyle(document.root);
    return .{};
}

const Origin = enum(u2) { user_agent, hint, author, inline_style };

const Candidate = struct {
    selector: *const selector.Selector,
    declarations: []const parser.Declaration,
    origin: Origin,
    order: u32,
    layer: *const u16 = &unlayered,
    container: ?*const parser.Container = null,
    ancestors: Filter,
    trivial_head: bool = false,
};

const unlayered: u16 = std.math.maxInt(u16);

const Filter = @Vector(4, u64);
const everything: Filter = @splat(std.math.maxInt(u64));

fn filterBit(kind: u8, text: []const u8) Filter {
    var h: u64 = 0xcbf29ce484222325;
    h = (h ^ kind) *% 0x100000001b3;
    for (text) |x| h = (h ^ std.ascii.toLower(x)) *% 0x100000001b3;
    h ^= h >> 29;
    var words: [4]u64 = @splat(0);
    words[(h >> 6) & 3] = @as(u64, 1) << @truncate(h);
    return words;
}

fn filterOf(node: *const Node) Filter {
    const e = node.element().?;
    var out = filterBit('t', e.name);
    for (e.attributes.items) |a| {
        if (std.mem.eql(u8, a.name, "id")) out |= filterBit('i', a.value);
        if (std.mem.eql(u8, a.name, "class")) {
            var it = std.mem.tokenizeAny(u8, a.value, " \t\r\n\x0c");
            while (it.next()) |name| out |= filterBit('c', name);
        }
    }
    return out;
}

fn ancestorsOf(s: *const selector.Selector) Filter {
    var out: Filter = @splat(0);
    for (s.compounds[1..], s.compounds[0 .. s.compounds.len - 1]) |compound, inner| switch (inner.combinator) {
        .child, .descendant => for (compound.parts) |part| switch (part) {
            .type => |v| out |= filterBit('t', v),
            .id => |v| out |= filterBit('i', v),
            .class => |v| out |= filterBit('c', v),
            else => {},
        },
        else => {},
    };
    return out;
}

const FastStringContext = struct {
    pub fn hash(_: FastStringContext, s: []const u8) u64 {
        var h: u64 = 0xcbf29ce484222325;
        for (s) |c| h = (h ^ c) *% 0x100000001b3;
        return h ^ (h >> 32);
    }
    pub fn eql(_: FastStringContext, a: []const u8, b: []const u8) bool {
        return a.len == b.len and (a.ptr == b.ptr or std.mem.eql(u8, a, b));
    }
};

const Bucket = std.HashMapUnmanaged([]const u8, std.ArrayList(Candidate), FastStringContext, 80);

const Invalidation = packed struct {
    self: bool = false,
    descendants: bool = false,
    siblings: bool = false,

    fn merge(a: *Invalidation, b: Invalidation) void {
        a.self = a.self or b.self;
        a.descendants = a.descendants or b.descendants;
        a.siblings = a.siblings or b.siblings;
    }
};

pub const RuleSet = struct {
    by_id: Bucket = .empty,
    by_class: Bucket = .empty,
    by_type: Bucket = .empty,
    universal: std.ArrayList(Candidate) = .empty,
    host: std.ArrayList(Candidate) = .empty,
    slotted: std.ArrayList(Candidate) = .empty,
    order: u32 = 0,
    layers: std.StringArrayHashMapUnmanaged(*u16) = .empty,
    classes: std.StringHashMapUnmanaged(Invalidation) = .empty,
    ids: std.StringHashMapUnmanaged(Invalidation) = .empty,
    attributes: std.StringHashMapUnmanaged(Invalidation) = .empty,
    positions: std.ArrayList(PositionRule) = .empty,
    parents: std.ArrayList(PositionRule) = .empty,
    states: std.ArrayList(StateRule) = .empty,
    states_above: std.ArrayList(StateRule) = .empty,
    has_sibling_rules: bool = false,
    has_has: bool = false,
};

const StateRule = struct {
    compound: ?*const selector.Compound,
    reaches_ancestors: bool,
    source: StateSource,
    effect: Invalidation,
};

const PositionRule = struct { compound: ?*const selector.Compound, effect: Invalidation };

pub const StateSource = enum { value, checked, validity, other };

const no_rules: RuleSet = .{};

const Matched = struct { candidate: *const Candidate, inner: bool };

const Applied = struct {
    declaration: *const parser.Declaration,
    key: u128,
};

const Memo = struct { parent: *const Style, pseudo: selector.PseudoElement, own: ?[]const u8, matched: []const Matched, style: *const Style };

arena: Allocator,
rules_arena: Allocator,
viewport: Viewport = .{ .width = 0, .height = 0 },
user_agent: *const RuleSet = &no_rules,
document_rules: *const RuleSet = &no_rules,
compiled: std.AutoHashMapUnmanaged(u64, *RuleSet) = .empty,
provider: ?Provider = null,
root_font_size: f32 = 16,
has_auto_direction: bool = false,
matched: std.EnumArray(selector.PseudoElement, std.ArrayList(Matched)) = .initFill(.empty),
filter: Filter = everything,
applied: std.ArrayList(Applied) = .empty,
memo: std.AutoHashMapUnmanaged(u64, Memo) = .empty,
generation: u32 = 1,
changed: bool = false,
uses_validity: bool = false,
has_containers: bool = false,
computed_count: usize = 0,
initial_style: ?*const Style = null,
initial_generation: u32 = 0,
fallback: Style = .{},

pub fn init(arena: Allocator) Cascade {
    return .{ .arena = arena, .rules_arena = arena };
}

pub fn setUserAgent(c: *Cascade, sheet: *const parser.Stylesheet, viewport: Viewport) Allocator.Error!void {
    c.viewport = viewport;
    const rules = try c.rules_arena.create(RuleSet);
    rules.* = .{};
    try c.addSheet(rules, sheet, .user_agent);
    c.user_agent = rules;
}

pub fn compile(c: *Cascade, sheets: []const *const parser.Stylesheet) Allocator.Error!*const RuleSet {
    const hash = std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(sheets));
    const entry = try c.compiled.getOrPut(c.rules_arena, hash);
    if (entry.found_existing) return entry.value_ptr.*;
    const rules = try c.rules_arena.create(RuleSet);
    rules.* = .{};
    for (sheets) |s| try c.addSheet(rules, s, .author);
    rankLayers(rules);
    entry.value_ptr.* = rules;
    return rules;
}

pub fn forgetRules(c: *Cascade, arena: Allocator) void {
    c.compiled = .empty;
    c.memo = .empty;
    c.user_agent = &no_rules;
    c.document_rules = &no_rules;
    c.rules_arena = arena;
}

pub fn forgetStyles(c: *Cascade) void {
    c.memo = .empty;
    c.matched = .initFill(.empty);
    c.applied = .empty;
    c.computed_count = 0;
    c.generation += 1;
}

fn layerRank(c: *Cascade, rules: *RuleSet, name: []const u8) Allocator.Error!*u16 {
    if (std.mem.findScalarLast(u8, name, '.')) |dot| _ = try c.layerRank(rules, name[0..dot]);
    const entry = try rules.layers.getOrPut(c.rules_arena, name);
    if (!entry.found_existing) {
        entry.value_ptr.* = try c.rules_arena.create(u16);
        entry.value_ptr.*.* = 0;
    }
    return entry.value_ptr.*;
}

fn rankLayers(rules: *RuleSet) void {
    var next: u16 = 0;
    rankInside(rules, "", &next);
}

fn rankInside(rules: *RuleSet, parent: []const u8, next: *u16) void {
    for (rules.layers.keys(), rules.layers.values()) |name, rank| {
        const outer = if (std.mem.findScalarLast(u8, name, '.')) |dot| name[0..dot] else "";
        if (!std.mem.eql(u8, outer, parent)) continue;
        rankInside(rules, name, next);
        rank.* = next.*;
        next.* = @min(next.* + 1, unlayered - 1);
    }
}

fn addSheet(c: *Cascade, rules: *RuleSet, sheet: *const parser.Stylesheet, origin: Origin) Allocator.Error!void {
    const a = c.rules_arena;
    const layers = try a.alloc(*const u16, sheet.layers.len);
    for (sheet.layers, layers) |name, *rank| rank.* = try c.layerRank(rules, name);
    const active = try a.alloc(bool, sheet.media.len);
    for (sheet.media, active) |m, *on| {
        on.* = (if (m.parent) |p| active[p] else true) and media.matches(m.query, c.viewport);
    }
    var known_states = rules.states.items.len;
    for (sheet.rules) |*rule| {
        rules.order += 1;
        if (rule.media) |m| if (!active[m]) continue;
        for (rule.selectors) |*s| {
            switch (s.pseudo_element) {
                .other => continue,
                else => {},
            }
            try recordFeatures(a, rules, s);
            for (rules.states.items[known_states..]) |x| {
                if (x.source == .validity) c.uses_validity = true;
                if (x.reaches_ancestors) try rules.states_above.append(a, x);
            }
            known_states = rules.states.items.len;
            if (readsAttribute(rule.declarations)) for (rule.declarations) |d| {
                if (d.property != .content) continue;
                const at = (std.mem.find(u8, d.value, "attr(") orelse continue) + "attr(".len;
                const name = parser.trim(d.value[at..parser.scanTo(d.value, at, ")")]);
                (try rules.attributes.getOrPutValue(a, name, .{})).value_ptr.merge(.{ .self = true });
            };
            const candidate: Candidate = .{ .selector = s, .declarations = rule.declarations, .origin = origin, .order = rules.order, .layer = if (rule.layer) |l| layers[l] else &unlayered, .container = rule.container, .ancestors = ancestorsOf(s) };
            if (rule.container != null) c.has_containers = true;
            if (s.pseudo_element == .slotted) {
                try rules.slotted.append(a, candidate);
                continue;
            }
            var id: ?[]const u8 = null;
            var class: ?[]const u8 = null;
            var tag: ?[]const u8 = null;
            var is_host = false;
            for (s.compounds[0].parts) |part| switch (part) {
                .id => |v| id = v,
                .class => |v| class = v,
                .type => |v| tag = v,
                .host => is_host = true,
                else => {},
            };
            var placed = candidate;
            const list = if (is_host)
                &rules.host
            else if (id) |k| blk: {
                placed.trivial_head = s.compounds[0].parts.len == 1;
                break :blk (try rules.by_id.getOrPutValue(a, k, .empty)).value_ptr;
            } else if (class) |k| blk: {
                placed.trivial_head = s.compounds[0].parts.len == 1;
                break :blk (try rules.by_class.getOrPutValue(a, k, .empty)).value_ptr;
            } else if (tag) |k| blk: {
                placed.trivial_head = s.compounds[0].parts.len == 1;
                break :blk (try rules.by_type.getOrPutValue(a, k, .empty)).value_ptr;
            } else &rules.universal;
            try list.append(a, placed);
        }
    }
}

fn recordFeatures(a: Allocator, rules: *RuleSet, s: *const selector.Selector) Allocator.Error!void {
    var effect: Invalidation = .{ .self = true };
    if (s.pseudo_element == .slotted) effect.descendants = true;
    for (s.compounds, 0..) |*compound, i| {
        if (i > 0) switch (s.compounds[i - 1].combinator) {
            .child, .descendant => effect = .{ .descendants = true, .siblings = effect.siblings },
            .adjacent, .sibling => {
                rules.has_sibling_rules = true;
                try rules.positions.append(a, .{ .compound = &s.compounds[i - 1], .effect = effect });
                effect = .{ .siblings = true, .descendants = effect.descendants };
            },
        };
        for (compound.parts) |*part| try recordPart(a, rules, part, compound, effect);
    }
}

fn recordPart(a: Allocator, rules: *RuleSet, part: *const selector.Simple, compound: ?*const selector.Compound, effect: Invalidation) Allocator.Error!void {
    switch (part.*) {
        .class => |v| (try rules.classes.getOrPutValue(a, v, .{})).value_ptr.merge(effect),
        .id => |v| (try rules.ids.getOrPutValue(a, v, .{})).value_ptr.merge(effect),
        .attribute => |v| (try rules.attributes.getOrPutValue(a, v.name, .{})).value_ptr.merge(effect),
        .not, .is => |list| try recordList(a, rules, list, compound, effect),
        .host => |maybe| if (maybe) |list| try recordList(a, rules, list, compound, .{ .self = true, .descendants = true }),
        .has => |list| {
            rules.has_has = true;
            const all: Invalidation = .{ .self = true, .descendants = true, .siblings = true };
            try rules.positions.append(a, .{ .compound = null, .effect = all });
            try rules.parents.append(a, .{ .compound = null, .effect = .{ .self = true } });
            for (list) |*s| for (s.compounds) |*inner| for (inner.parts) |*p| try recordPart(a, rules, p, null, all);
        },
        .nth => |nth| {
            if (nth.a != 0 or nth.b != 1 or nth.of_type) rules.has_sibling_rules = true;
            try rules.positions.append(a, .{ .compound = compound, .effect = effect });
        },
        .empty => try rules.parents.append(a, .{ .compound = compound, .effect = effect }),
        .state, .custom_state, .checked, .disabled, .enabled => try rules.states.append(a, .{
            .compound = compound,
            .reaches_ancestors = compound == null or (part.* == .state and switch (part.state) {
                .hover, .active, .focus_within, .valid, .invalid => true,
                else => false,
            }),
            .source = switch (part.*) {
                .checked => .checked,
                .state => |state| switch (state) {
                    .placeholder_shown => .value,
                    .valid, .invalid => .validity,
                    else => .other,
                },
                else => .other,
            },
            .effect = effect,
        }),
        else => {},
    }
}

fn recordList(a: Allocator, rules: *RuleSet, list: []const selector.Selector, compound: ?*const selector.Compound, effect: Invalidation) Allocator.Error!void {
    for (list) |*s| {
        const alone = s.compounds.len == 1;
        const reach: Invalidation = if (alone) effect else .{ .self = true, .descendants = true, .siblings = true };
        for (s.compounds[0 .. s.compounds.len - 1]) |*inner| switch (inner.combinator) {
            .adjacent, .sibling => {
                rules.has_sibling_rules = true;
                try rules.positions.append(a, .{ .compound = null, .effect = reach });
            },
            .child, .descendant => {},
        };
        for (s.compounds) |*inner| for (inner.parts) |*p| try recordPart(a, rules, p, if (alone) compound else null, reach);
    }
}

fn positionEffect(rules: []const PositionRule, node: *const Node) Invalidation {
    var effect: Invalidation = .{};
    for (rules) |*rule| {
        if (rule.compound) |compound| if (!selector.mayMatch(compound, node)) continue;
        effect.merge(rule.effect);
    }
    return effect;
}

fn stateEffect(rules: *const RuleSet, node: *const Node, source: ?StateSource, is_ancestor: bool) Invalidation {
    var effect: Invalidation = .{};
    for (if (is_ancestor) rules.states_above.items else rules.states.items) |*rule| {
        if (source) |s| if (rule.source != s and (rule.source != .validity or s == .other)) continue;
        if (rule.compound) |compound| if (!selector.mayMatch(compound, node)) continue;
        effect.merge(rule.effect);
    }
    return effect;
}

pub fn invalidateNode(node: *Node, effect: Invalidation) void {
    if (effect.self) node.dirty.style = true;
    if (effect.descendants) node.dirty.subtree = true;
    if (effect.self or effect.descendants) markAncestors(node);
    if (effect.siblings) {
        var it = node.next;
        while (it) |n| : (it = n.next) if (n.data == .element) {
            n.dirty.style = true;
            n.dirty.subtree = true;
        };
        if (node.next != null) markAncestors(node.next.?);
    }
}

pub fn markAncestors(node: *Node) void {
    var it = parentOf(node);
    while (it) |n| : (it = parentOf(n)) {
        if (n.dirty.child) return;
        n.dirty.child = true;
    }
}

fn parentOf(node: *const Node) ?*Node {
    const p = node.parent orelse return null;
    return if (p.isShadowRoot()) p.host else p;
}

fn rulesAround(c: *Cascade, node: *Node) Allocator.Error!*const RuleSet {
    const top = node.topmost();
    return if (top.isShadowRoot()) c.scopeRules(top) else c.document_rules;
}

fn scopeRules(c: *Cascade, shadow: *Node) Allocator.Error!*const RuleSet {
    const p = c.provider orelse return c.compile(&.{});
    return c.compile(try p.sheets(p.context, shadow));
}

pub fn attributeChanged(c: *Cascade, node: *Node, name: []const u8, old: ?[]const u8, new: ?[]const u8) Allocator.Error!void {
    var effect: Invalidation = .{};
    if (std.mem.eql(u8, name, "style")) {
        effect.self = true;
    } else {
        var sets: [3]?*const RuleSet = .{ c.user_agent, try c.rulesAround(node), if (node.shadow) |s| try c.scopeRules(s) else null };
        for (&sets) |maybe| if (maybe) |rules| {
            if (std.mem.eql(u8, name, "class")) {
                for ([_][2]?[]const u8{ .{ old, new }, .{ new, old } }) |pair| {
                    var it = std.mem.tokenizeAny(u8, pair[0] orelse continue, " \t\r\n\x0c");
                    while (it.next()) |word| {
                        const found = rules.classes.get(word) orelse continue;
                        if (pair[1]) |other| if (selector.hasWord(other, word)) continue;
                        effect.merge(found);
                    }
                }
            } else if (std.mem.eql(u8, name, "id")) {
                for ([_]?[]const u8{ old, new }) |value| if (value) |v| if (rules.ids.get(v)) |found| effect.merge(found);
            }
            if (rules.attributes.get(name)) |found| effect.merge(found);
            if (isStateAttribute(name)) effect.merge(stateEffect(rules, node, null, false));
        };
        if (node.isTag(.fieldset) and std.mem.eql(u8, name, "disabled")) effect.merge(.{ .self = true, .descendants = true });
        if (isPresentational(node, name)) effect.self = true;
        if (std.mem.eql(u8, name, "slot") or (node.isTag(.slot) and std.mem.eql(u8, name, "name"))) {
            if (node.flatParent()) |p| invalidateNode(p, .{ .self = true, .descendants = true });
            effect.descendants = true;
        }
    }
    invalidateNode(node, effect);
}

fn isStateAttribute(name: []const u8) bool {
    for ([_][]const u8{ "disabled", "checked", "selected", "required", "readonly", "contenteditable", "placeholder", "value", "href", "open" }) |n| {
        if (std.mem.eql(u8, n, name)) return true;
    }
    return false;
}

fn isPresentational(node: *const Node, name: []const u8) bool {
    if (node.element().?.namespace == .svg) return css.Property.fromName(name) != null;
    for ([_][]const u8{ "bgcolor", "color", "text", "align", "width", "height", "size", "face", "nowrap", "hidden", "cellpadding", "cellspacing", "border", "valign", "lang", "xml:lang", "dir" }) |n| {
        if (std.mem.eql(u8, n, name)) return true;
    }
    return false;
}

pub fn textChanged(c: *Cascade, node: *Node) bool {
    if (!c.has_auto_direction) return false;
    var it: ?*Node = node;
    while (it) |n| : (it = parentOf(n)) if (n.data == .element and directions.isAuto(n)) {
        invalidateNode(n, .{ .self = true });
        return true;
    };
    return false;
}

pub fn stateChanged(c: *Cascade, node: *Node, source: ?StateSource) Allocator.Error!void {
    _ = c.textChanged(node);
    var it: ?*Node = node;
    while (it) |n| : (it = parentOf(n)) {
        if (n.data != .element) continue;
        const is_ancestor = n != node;
        var effect = stateEffect(c.user_agent, n, source, is_ancestor);
        effect.merge(stateEffect(try c.rulesAround(n), n, source, is_ancestor));
        if (n.shadow) |s| effect.merge(stateEffect(try c.scopeRules(s), n, source, is_ancestor));
        invalidateNode(n, effect);
    }
}

pub fn childrenChanged(c: *Cascade, parent: *Node) Allocator.Error!void {
    const owner = if (parent.isShadowRoot()) parent.host.? else parent;
    if (owner.data != .element and owner.data != .document) return;
    _ = c.textChanged(owner);
    if (parent.isShadowRoot()) {
        owner.dirty.subtree = true;
    } else for ([_]*const RuleSet{ c.user_agent, try c.rulesAround(owner) }) |rules| {
        if (owner.data == .element) invalidateNode(owner, positionEffect(rules.parents.items, owner));
        if (rules.positions.items.len == 0 or owner.dirty.positions) continue;
        var child = parent.first_child;
        while (child) |n| : (child = n.next) if (n.data == .element) {
            const effect = positionEffect(rules.positions.items, n);
            if (effect.self) n.dirty.style = true;
            if (effect.descendants) n.dirty.subtree = true;
        };
    }
    owner.dirty.positions = true;
    markAncestors(owner);
    owner.dirty.child = true;
}

pub fn restyle(c: *Cascade, root: *Node) Allocator.Error!void {
    c.changed = false;
    const initial = try c.arena.create(Style);
    initial.* = .{ .fonts = c.fallback.fonts };
    var child = root.first_child;
    while (child) |n| : (child = n.next) if (n.data == .element) {
        _ = try c.element(n, c.rootParent(initial), if (root.dirty.subtree) .all else .none, true, @splat(0), null, null);
    };
    c.filter = everything;
    root.dirty.child = false;
    root.dirty.subtree = false;
    root.dirty.positions = false;
}

fn rootParent(c: *Cascade, initial: *const Style) *const Style {
    if (c.initial_style) |s| if (c.initial_generation == c.generation) return s;
    c.initial_style = initial;
    c.initial_generation = c.generation;
    return initial;
}

pub fn styleOf(c: *Cascade, node: *Node) Allocator.Error!*const Computed {
    if (node.computed) |p| if (node.style_generation == c.generation and !hasPendingStyle(node)) return @ptrCast(@alignCast(p));
    const parent: *const Style = if (node.flatParent()) |p| (if (p.data == .element) (try c.styleOf(p)).style else &c.fallback) else &c.fallback;
    return c.computeAll(node, parent, false);
}

fn hasPendingStyle(node: *const Node) bool {
    if (node.dirty.style) return true;
    var it: ?*const Node = node;
    while (it) |n| : (it = n.flatParent()) if (n.dirty.subtree) return true;
    return false;
}

fn computeAll(c: *Cascade, node: *Node, parent: *const Style, is_root: bool) Allocator.Error!*const Computed {
    const e = node.element().?;
    try c.collect(node);
    const style = (try c.compute(node, .none, parent, is_root)).?;
    if (is_root) c.root_font_size = style.font_size;
    const computed = try c.arena.create(Computed);
    computed.* = .{ .style = style };
    if (!e.tag.isVoid() or (e.tag == .input and style.appearance_none)) {
        inline for (.{ "before", "after" }) |which| {
            if (try c.compute(node, @field(selector.PseudoElement, which), style, false)) |s| {
                if (s.content != null and s.display != .none) @field(computed, which) = s;
            }
        }
    }
    if ((e.tag == .input or e.tag == .textarea) and node.attr("placeholder") != null) {
        computed.placeholder = (try c.compute(node, .placeholder, style, false)) orelse style;
    }
    node.computed = computed;
    node.style_generation = c.generation;
    c.computed_count += 1;
    return computed;
}

fn shareValues(new: *Style, old: *const Style) void {
    inline for (@typeInfo(Style).@"struct".field_names) |field| shareValue(&@field(new, field), @field(old, field));
}

fn shareValue(to: anytype, from: @TypeOf(to.*)) void {
    switch (@TypeOf(from)) {
        ?*const CustomProperties => {
            const a = to.* orelse return;
            const b = from orelse return;
            if (a != b and sameProperties(a, b)) to.* = b;
        },
        ?[]const u8 => {
            const a = to.* orelse return;
            const b = from orelse return;
            if (std.mem.eql(u8, a, b)) to.* = b;
        },
        else => |T| if (@typeInfo(T) == .pointer) {
            if (to.len != from.len) return;
            for (to.*, from) |a, b| if (!std.meta.eql(a, b)) return;
            to.* = from;
        },
    }
}

fn sameProperties(a: *const CustomProperties, b: *const CustomProperties) bool {
    if (a.parent != b.parent or a.map.count() != b.map.count()) return false;
    var it = a.map.iterator();
    while (it.next()) |e| {
        const other = b.map.get(e.key_ptr.*) orelse return false;
        if ((other.ptr == CustomProperties.invalid.ptr) != (e.value_ptr.ptr == CustomProperties.invalid.ptr)) return false;
        if (!std.mem.eql(u8, other, e.value_ptr.*)) return false;
    }
    return true;
}

fn sameStyle(a: *const Style, b: *const Style) bool {
    return a == b or std.meta.eql(a.*, b.*);
}

fn samePseudo(a: ?*const Style, b: ?*const Style) bool {
    if (a == null or b == null) return a == b;
    return sameStyle(a.?, b.?);
}

const Force = enum { none, inherited, all };

fn canShareSibling(c: *const Cascade, node: *const Node, prev: *const Node) bool {
    if (c.provider != null or c.has_auto_direction) return false;
    if (c.document_rules.has_sibling_rules or c.user_agent.has_sibling_rules) return false;
    if (c.document_rules.has_has or c.user_agent.has_has) return false;
    if (node.shadow != null or prev.shadow != null) return false;
    if (node.state != null or prev.state != null) return false;
    if ((node.first_child == null) != (prev.first_child == null)) return false;
    if (node.prevElement() == null or node.nextElement() == null) return false;
    if (prev.prevElement() == null or prev.nextElement() == null) return false;
    const e1 = node.element().?;
    const e2 = prev.element().?;
    if (e1.tag != e2.tag or e1.namespace != e2.namespace) return false;
    if (e1.tag == .unknown and !std.mem.eql(u8, e1.name, e2.name)) return false;
    const a1 = e1.attributes.items;
    const a2 = e2.attributes.items;
    if (a1.len != a2.len or a1.len > 2) return false;
    for (a1, a2) |x, y| {
        if (!std.mem.eql(u8, x.name, y.name)) return false;
        if (x.name.len == 2 and x.name[0] == 'i' and x.name[1] == 'd') return false;
        if (!std.mem.eql(u8, x.value, y.value)) return false;
    }
    const doc = node.document;
    inline for (.{ doc.hovered, doc.active, doc.focused, doc.target }) |special| {
        if (special) |s| if (s == node or s == prev or node.contains(s) or prev.contains(s)) return false;
    }
    return true;
}

fn element(c: *Cascade, node: *Node, parent: *const Style, force: Force, is_root: bool, filter: Filter, sibling: ?*const Node, sibling_computed: ?*const Computed) Allocator.Error!*const Computed {
    const old = c.previousStyle(node);
    var computed = old;
    var all = force == .all or node.dirty.subtree or old == null;
    var descend = false;
    if (all or force == .inherited or node.dirty.style) {
        const previous_root = c.root_font_size;
        const new = if (!is_root and sibling != null and sibling_computed != null and c.canShareSibling(node, sibling.?)) blk: {
            const shared = sibling_computed.?;
            node.computed = shared;
            node.style_generation = c.generation;
            break :blk shared;
        } else blk: {
            c.filter = filter;
            const res = try c.computeAll(node, parent, is_root);
            c.filter = everything;
            break :blk res;
        };
        if (is_root and previous_root != c.root_font_size) all = true;
        if (old) |o| {
            if (sameStyle(o.style, new.style)) {
                if (samePseudo(o.before, new.before) and samePseudo(o.after, new.after) and samePseudo(o.placeholder, new.placeholder)) {
                    node.computed = o;
                    computed = o;
                } else {
                    computed = new;
                    c.changed = true;
                    markLayout(node);
                }
            } else {
                computed = new;
                descend = true;
                c.changed = true;
                markLayout(node);
                if (o.style.display != new.style.display or (o.style.display == .none) != (new.style.display == .none) or o.style.position != new.style.position or o.style.float != new.style.float) {
                    if (node.flatParent()) |p| markLayout(p);
                }
            }
        } else {
            computed = new;
            c.changed = true;
            markLayout(node);
        }
    }
    node.dirty.style = false;
    const style = computed.?.style;
    if (style.display == .none) {
        if (all or descend) node.dirty.subtree = true;
        node.dirty.child = false;
        return computed.?;
    }
    if (all or descend or node.dirty.child) {
        var it = node.flatChildren();
        const inner = filter | filterOf(node);
        const child_force: Force = if (all) .all else if (descend) .inherited else .none;
        var prev_node: ?*const Node = null;
        var prev_computed: ?*const Computed = null;
        while (it.next()) |n| if (n.data == .element) {
            const res = try c.element(n, style, child_force, false, inner, prev_node, prev_computed);
            prev_node = n;
            prev_computed = res;
        };
    }
    node.dirty.child = false;
    node.dirty.subtree = false;
    node.dirty.positions = false;
    return computed.?;
}

pub fn markLayout(node: *Node) void {
    var it: ?*Node = node;
    while (it) |n| : (it = n.flatParent()) {
        if (n.dirty.layout and n != node) return;
        n.dirty.layout = true;
    }
}

const Scope = struct { rules: *const RuleSet, context: selector.Context, inner: bool };

fn collect(c: *Cascade, node: *Node) Allocator.Error!void {
    for (&c.matched.values) |*list| list.clearRetainingCapacity();
    try c.collectScope(.{ .rules = c.user_agent, .context = .{}, .inner = false }, node);
    if (c.provider == null) {
        try c.collectScope(.{ .rules = c.document_rules, .context = .{}, .inner = false }, node);
    } else {
        const top = node.topmost();
        const in_shadow = top.isShadowRoot();
        try c.collectScope(.{
            .rules = if (in_shadow) try c.scopeRules(top) else c.document_rules,
            .context = .{ .scope = if (in_shadow) top else null },
            .inner = false,
        }, node);
        if (node.shadow) |shadow| {
            const rules = try c.scopeRules(shadow);
            for (rules.host.items) |*candidate| try c.consider(candidate, node, .{ .scope = shadow }, true);
        }
        if (node.parent) |p| if (p.shadow) |shadow| {
            const rules = try c.scopeRules(shadow);
            for (rules.slotted.items) |*candidate| {
                if (!selector.matchesAny(candidate.selector.slotted, node, .{})) continue;
                const slot = node.flatParent() orelse continue;
                if (!selector.matchesIn(candidate.selector, slot, .{ .scope = shadow })) continue;
                try c.matched.getPtr(.none).append(c.arena, .{ .candidate = candidate, .inner = true });
            }
        };
    }
}

fn compute(c: *Cascade, node: *Node, pseudo: selector.PseudoElement, parent: *const Style, is_root: bool) Allocator.Error!?*const Style {
    const matched = c.matched.getPtr(pseudo).items;
    if (pseudo != .none and matched.len == 0) return null;
    if (pseudo == .none and !c.has_auto_direction and directions.isAuto(node)) c.has_auto_direction = true;
    const hints = if (pseudo == .none) try css.presentationalHints(c.arena, node) else &.{};
    const own = if (pseudo == .none) node.attr("style") else null;
    const reads_attributes = pseudo != .none and for (matched) |m| {
        if (readsAttribute(m.candidate.declarations)) break true;
    } else false;
    const sharable = hints.len == 0 and !is_root and !reads_attributes;
    var hash: u64 = 0;
    if (sharable) {
        hash = @intFromPtr(parent) +% @backingInt(pseudo);
        for (matched) |m| {
            hash = (hash ^ @intFromPtr(m.candidate)) *% 0x9E37_79B9_7F4A_7C15;
            hash ^= hash >> 32;
        }
        if (own) |text| {
            hash ^= std.hash.Wyhash.hash(0x517cc1b727220a95, text);
            hash ^= hash >> 32;
        }
        if (c.memo.get(hash)) |memo| if (memo.parent == parent and memo.pseudo == pseudo and sameOptionalText(memo.own, own) and sameMatches(memo.matched, matched)) return memo.style;
    }
    c.applied.clearRetainingCapacity();
    for (matched) |m| try c.addDeclarations(m.candidate.declarations, m.candidate.origin, m.inner, m.candidate.layer.*, m.candidate.selector.specificity, m.candidate.order);
    if (hints.len > 0) try c.addDeclarations(hints, .hint, false, unlayered, .{}, 0);
    if (own) |text| try c.addDeclarations(try parser.parseDeclarations(c.arena, text), .inline_style, false, unlayered, .{}, 0);
    if (c.applied.items.len <= 24) {
        const items = c.applied.items;
        var i: usize = 1;
        while (i < items.len) : (i += 1) {
            const key = items[i];
            var j = i;
            while (j > 0 and items[j - 1].key > key.key) : (j -= 1) items[j] = items[j - 1];
            items[j] = key;
        }
    } else std.sort.block(Applied, c.applied.items, {}, struct {
        fn lessThan(_: void, a: Applied, b: Applied) bool {
            return a.key < b.key;
        }
    }.lessThan);
    const style = try c.apply(node, parent, is_root);
    if (pseudo == .none) {
        finish(node, style, is_root);
        if (c.previousStyle(node)) |old| shareValues(style, old.style);
    }
    if (sharable) try c.memo.put(c.arena, hash, .{ .parent = parent, .pseudo = pseudo, .own = if (own) |text| try c.arena.dupe(u8, text) else null, .matched = try c.arena.dupe(Matched, matched), .style = style });
    return style;
}

fn sameOptionalText(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

fn previousStyle(c: *const Cascade, node: *const Node) ?*const Computed {
    if (node.style_generation != c.generation) return null;
    return @ptrCast(@alignCast(node.computed orelse return null));
}

fn finish(node: *const Node, style: *Style, is_root: bool) void {
    if (is_root and style.display != .none) {
        style.display = switch (style.display) {
            .flex, .grid => |d| d,
            else => .block,
        };
    }
    if (node.parent) |p| if (p.isTag(.svg) or (p.element() != null and p.element().?.namespace == .svg)) return;
    if (style.display == .contents and node.isTag(.svg)) style.display = .none;
}

fn sameMatches(a: []const Matched, b: []const Matched) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (x.candidate != y.candidate or x.inner != y.inner) return false;
    return true;
}

fn collectScope(c: *Cascade, scope: Scope, node: *Node) Allocator.Error!void {
    const rules = scope.rules;
    const e = node.element().?;
    const want_id = rules.by_id.count() > 0;
    const want_class = rules.by_class.count() > 0;
    if (want_id or want_class) {
        for (e.attributes.items) |a| {
            if (want_id and a.name.len == 2 and a.name[0] == 'i' and a.name[1] == 'd') {
                if (rules.by_id.get(a.value)) |list| for (list.items) |*x| try c.consider(x, node, scope.context, scope.inner);
            } else if (want_class and a.name.len == 5 and std.mem.eql(u8, a.name, "class")) {
                var it = std.mem.tokenizeAny(u8, a.value, " \t\r\n\x0c");
                while (it.next()) |name| if (rules.by_class.get(name)) |list| {
                    for (list.items) |*x| try c.consider(x, node, scope.context, scope.inner);
                };
            }
        }
    }
    if (rules.by_type.get(e.name)) |list| for (list.items) |*x| try c.consider(x, node, scope.context, scope.inner);
    for (rules.universal.items) |*x| try c.consider(x, node, scope.context, scope.inner);
}

fn consider(c: *Cascade, candidate: *const Candidate, node: *const Node, context: selector.Context, inner: bool) Allocator.Error!void {
    if (@reduce(.Or, candidate.ancestors & ~c.filter) != 0) return;
    if (candidate.trivial_head) {
        if (!selector.matchesRest(candidate.selector, node, context)) return;
    } else {
        if (!selector.matchesIn(candidate.selector, node, context)) return;
    }
    if (candidate.container) |q| if (!c.containerMatches(q, if (candidate.selector.pseudo_element == .none) node.flatParent() else node)) return;
    try c.matched.getPtr(candidate.selector.pseudo_element).append(c.arena, .{ .candidate = candidate, .inner = inner });
}

fn containerMatches(c: *const Cascade, query: *const parser.Container, start: ?*const Node) bool {
    if (query.parent) |outer| if (!c.containerMatches(outer, start)) return false;
    var it = start;
    while (it) |n| : (it = n.flatParent()) {
        const computed: *const Computed = @ptrCast(@alignCast(n.computed orelse continue));
        if (!computed.style.is_container) continue;
        if (query.name.len > 0 and !selector.hasWord(computed.style.container_name, query.name)) continue;
        return n.container_width >= 0 and media.matches(query.query, .{ .width = n.container_width, .height = c.viewport.height });
    }
    return false;
}

fn addDeclarations(c: *Cascade, declarations: []const parser.Declaration, origin: Origin, inner: bool, layer: u16, specificity: selector.Specificity, order: u32) Allocator.Error!void {
    for (declarations) |*d| {
        const level: u128 = if (d.important) @as(u8, 7) - @backingInt(origin) else @backingInt(origin);
        const important_inline: u128 = if (d.important and origin == .inline_style) 1 else 0;
        const spec: u32 = @bitCast(specificity);
        const adjusted = if (important_inline == 1) @as(u128, 7) - @backingInt(Origin.author) else level;
        const outer: u128 = if (inner == d.important) 1 else 0;
        const layered: u128 = if (d.important) unlayered - layer else layer;
        try c.applied.append(c.arena, .{
            .declaration = d,
            .key = adjusted << 82 | important_inline << 81 | outer << 80 | layered << 64 | @as(u128, spec) << 32 | order,
        });
    }
}

fn readsAttribute(declarations: []const parser.Declaration) bool {
    for (declarations) |d| if (d.property == .content and std.mem.find(u8, d.value, "attr(") != null) return true;
    return false;
}

fn attributeText(arena: Allocator, value: []const u8, node: *const Node) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var pos: usize = 0;
    while (std.mem.findPos(u8, value, pos, "attr(")) |at| {
        const end = parser.scanTo(value, at + "attr(".len, ")");
        try out.appendSlice(arena, value[pos..at]);
        try out.append(arena, '"');
        for (node.attr(parser.trim(value[at + "attr(".len .. end])) orelse "") |x| {
            if (x == '"' or x == '\\') try out.append(arena, '\\');
            if (x == '\n') try out.appendSlice(arena, "\\a ") else try out.append(arena, x);
        }
        try out.append(arena, '"');
        pos = @min(end + 1, value.len);
    }
    try out.appendSlice(arena, value[pos..]);
    return out.items;
}

fn apply(c: *Cascade, node: *const Node, parent: *const Style, is_root: bool) Allocator.Error!*Style {
    const style = try c.arena.create(Style);
    style.* = .inherit(parent);
    var own: ?*CustomProperties = null;
    for (c.applied.items) |m| {
        if (m.declaration.property != .custom) continue;
        const set = own orelse blk: {
            const new = try c.arena.create(CustomProperties);
            new.* = .{ .parent = style.custom };
            own = new;
            break :blk new;
        };
        try set.map.put(c.arena, m.declaration.custom_name, m.declaration.value);
    }
    if (own) |o| {
        var it = o.map.iterator();
        while (it.next()) |e| if (std.mem.find(u8, e.value_ptr.*, "var(") != null) {
            e.value_ptr.* = (try css.substitute(c.arena, e.value_ptr.*, o, 0)) orelse CustomProperties.invalid;
        };
        style.custom = o;
    }
    var ctx: css.Applier = .{
        .arena = c.arena,
        .style = style,
        .parent = parent,
        .units = .{ .em = parent.font_size, .rem = if (is_root) 16 else c.root_font_size, .viewport = c.viewport },
    };
    for (c.applied.items) |m| if (m.declaration.property == .direction) {
        const value = m.declaration.value;
        const known = if (m.declaration.has_var) (try css.substitute(c.arena, value, style.custom, 0)) orelse "unset" else value;
        try ctx.apply(.direction, parser.trim(known));
    };
    inline for (.{ true, false }) |font_pass| {
        for (c.applied.items) |m| {
            const d = m.declaration;
            if (d.property == .custom) continue;
            const is_font = d.property == .font_size or d.property == .font;
            if (font_pass and !is_font) continue;
            ctx.font_pass = font_pass;
            var value = if (d.has_var)
                (try css.substitute(c.arena, d.value, style.custom, 0)) orelse "unset"
            else
                d.value;
            if (d.property == .content and std.mem.find(u8, value, "attr(") != null) value = try attributeText(c.arena, value, node);
            try ctx.apply(d.property, parser.trim(value));
        }
        ctx.units.em = style.font_size;
    }
    css.blockify(style, parent);
    return style;
}
