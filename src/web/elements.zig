const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Page = @import("../Page.zig");
const svg = @import("../image/svg.zig");
const loading = @import("loading.zig");
const geometry = @import("geometry.zig");
const TreeBuilder = @import("../html/TreeBuilder.zig");
const net = @import("../net.zig");
const js = @import("../js/js.zig");
const helpers = js.helpers;
const b = @import("bind.zig");
const url_parser = @import("url.zig");
const activation = @import("activation.zig");
const pointer = @import("pointer.zig");
const events = @import("events.zig");
const links = @import("window_links.zig");
const tree = @import("tree.zig");
const forms = @import("forms.zig");
const nodes = @import("nodes.zig");
const collections = @import("collections.zig");
const declarations = @import("declarations.zig");
const serializer = @import("serializer.zig");
const Interface = @import("interfaces.zig").Interface;
const Vm = b.Vm;
const Value = b.Value;
const Object = b.Object;
const Call = b.Call;
const Error = b.Error;
const Node = b.Node;
const accessor = nodes.accessor;
const method = nodes.method;

fn attributeName(vm: *Vm, node: *Node, v: Value) Error![]const u8 {
    const name = try b.string(vm, v);
    if (node.element().?.namespace != .html) return name;
    for (name) |c| if (std.ascii.isUpper(c)) return std.ascii.allocLowerString(b.scratch(vm), name);
    return name;
}

fn getAttribute(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    return b.optionalText(vm, n.attr(try attributeName(vm, n, c.arg(c.native().magic))));
}

fn setAttribute(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    const at = c.native().magic;
    const name = try attributeName(vm, n, c.arg(at));
    if (name.len == 0 or std.mem.findAny(u8, name, " \t\r\n<>/=\"'") != null) return b.throwDom(vm, "InvalidCharacterError", "'{s}' is not a valid attribute name.", .{name});
    try tree.setAttribute(n, name, try b.string(vm, c.arg(at + 1)));
    return .undefined;
}

fn removeAttribute(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    try tree.setAttribute(n, try attributeName(vm, n, c.arg(c.native().magic)), null);
    return .undefined;
}

fn hasAttribute(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    return .boolean(n.attr(try attributeName(vm, n, c.arg(c.native().magic))) != null);
}

fn toggleAttribute(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    const name = try attributeName(vm, n, c.arg(0));
    const has = n.attr(name) != null;
    const want = if (c.arg(1) == .undefined) !has else c.arg(1).truthy();
    if (want != has) try tree.setAttribute(n, name, if (want) "" else null);
    return .boolean(want);
}

fn hasAttributes(vm: *Vm, c: *const Call) Error!Value {
    return .boolean((try b.thisElement(vm, c)).element().?.attributes.items.len > 0);
}

fn getAttributeNames(vm: *Vm, c: *const Call) Error!Value {
    const list = try vm.newArray(&.{});
    for ((try b.thisElement(vm, c)).element().?.attributes.items) |a| try list.push(&vm.heap, try b.text(vm, a.name));
    return .object(list);
}

fn getAttributeNode(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    return collections.attributeObject(vm, n, try attributeName(vm, n, c.arg(0)));
}

fn setAttributeNode(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    try tree.setAttribute(n, try b.string(vm, try vm.getNamed(c.arg(0), "name")), try b.string(vm, try vm.getNamed(c.arg(0), "value")));
    return .null;
}

fn removeAttributeNode(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    const name = try b.string(vm, try vm.getNamed(c.arg(0), "name"));
    if (n.attr(name) == null) return b.throwDom(vm, "NotFoundError", "The node provided is owned by another element.", .{});
    try tree.setAttribute(n, name, null);
    return c.arg(0);
}

fn getAttributes(vm: *Vm, c: *const Call) Error!Value {
    return collections.attributes(vm, try b.thisElement(vm, c));
}

fn tagName(vm: *Vm, c: *const Call) Error!Value {
    return nodes.nodeName(vm, try b.thisElement(vm, c));
}

fn localName(vm: *Vm, c: *const Call) Error!Value {
    return b.atom(vm, (try b.thisElement(vm, c)).element().?.name);
}

fn namespaceURI(vm: *Vm, c: *const Call) Error!Value {
    const e = (try b.thisElement(vm, c)).element().?;
    for (nodes.namespaces) |n| if (n[0] == e.namespace) return b.atom(vm, n[1]);
    return .null;
}

fn getClassList(vm: *Vm, c: *const Call) Error!Value {
    return collections.tokenList(vm, try b.thisElement(vm, c), @intCast(c.native().magic));
}

fn setClassList(vm: *Vm, c: *const Call) Error!Value {
    const attr: []const u8 = switch (c.native().magic) {
        0 => "class",
        1 => "rel",
        else => "sandbox",
    };
    try tree.setAttribute(try b.thisElement(vm, c), attr, try b.string(vm, c.arg(0)));
    return .undefined;
}

fn getDataset(vm: *Vm, c: *const Call) Error!Value {
    return collections.dataset(vm, try b.thisElement(vm, c));
}

fn getInnerHtml(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisNode(vm, c);
    var out: std.ArrayList(u8) = .empty;
    if (c.native().magic == 1) try serializer.node(b.scratch(vm), &out, n, false) else try serializer.children(b.scratch(vm), &out, n.content orelse n, false);
    return b.text(vm, out.items);
}

fn parseInto(vm: *Vm, context: *Node, html: []const u8) Error!*Node {
    const page = b.pageOfNode(context);
    const fragment = try TreeBuilder.parseFragment(context.document, context, try page.arena.allocator().dupe(u8, html));
    var it: ?*Node = fragment;
    while (it) |n| : (it = n.following(fragment)) {
        if (n.element()) |e| {
            if (e.tag == .script) (try n.ensureState()).script_done = true;
            for (e.attributes.items) |a| {
                if (a.name.len > 2 and a.name[0] == 'o' and a.name[1] == 'n') try events.attributeHandler(vm, n, a.name, a.value);
            }
        }
    }
    return fragment;
}

fn setInnerHtml(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisNode(vm, c);
    const html = if (c.arg(0) == .null) "" else try b.string(vm, c.arg(0));
    const target = n.content orelse n;
    if (html.len > 0 and std.mem.findAny(u8, html, "<&\r\x00") == null and target.data == .element and !target.isTag(.table) and !target.isTag(.select)) {
        try tree.removeAll(target);
        try tree.insert(vm, target, try n.document.createText(html), null);
        return .undefined;
    }
    const fragment = if (html.len > 0) try parseInto(vm, if (n.isShadowRoot()) n.host.? else n, html) else null;
    try tree.removeAll(target);
    if (fragment) |f| try tree.insertParsed(vm, target, f, null);
    return .undefined;
}

fn setOuterHtml(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    const parent = n.parent orelse return .undefined;
    const fragment = try parseInto(vm, if (parent.data == .element) parent else n, try b.string(vm, c.arg(0)));
    const next = n.next;
    try tree.remove(n);
    try tree.insertParsed(vm, parent, fragment, next);
    return .undefined;
}

fn insertAdjacent(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    const Where = enum { beforebegin, afterbegin, beforeend, afterend };
    const text = try std.ascii.allocLowerString(b.scratch(vm), try b.argString(vm, c, 0));
    const where = std.meta.stringToEnum(Where, text) orelse return b.throwDom(vm, "SyntaxError", "The value provided ('{s}') is not one of 'beforeBegin', 'afterBegin', 'beforeEnd', or 'afterEnd'.", .{text});
    const outside = where == .beforebegin or where == .afterend;
    const parent = if (outside) n.parent orelse return .null else n;
    const new = switch (c.native().magic) {
        0 => try parseInto(vm, if (parent.data == .element) parent else n, try b.argString(vm, c, 1)),
        1 => try b.argNode(vm, c, 1),
        else => try n.document.createText(try b.argString(vm, c, 1)),
    };
    const before = switch (where) {
        .beforebegin => n,
        .afterbegin => n.first_child,
        .beforeend => null,
        .afterend => n.next,
    };
    if (c.native().magic == 0) try tree.insertParsed(vm, parent, new, before) else try tree.insert(vm, parent, new, before);
    return if (c.native().magic == 1) c.arg(1) else .undefined;
}

fn attachShadow(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    if (b.pageOfNode(n).definitions.get(n.element().?.name)) |d| if (d.disables_shadow) return b.throwDom(vm, "NotSupportedError", "Failed to execute 'attachShadow' on 'Element': attachShadow() is disabled by disabledFeatures static field.", .{});
    if (n.shadow != null) return b.throwDom(vm, "NotSupportedError", "Shadow root cannot be created on a host which already hosts a shadow tree.", .{});
    const root = try n.document.createNode(.fragment);
    root.host = n;
    n.shadow = root;
    if (n.scope != .detached) root.setScope(.shadow);
    const mode = try b.string(vm, try b.member(vm, c.arg(0), "mode"));
    if (std.mem.eql(u8, mode, "closed")) (try root.ensureState()).closed = true;
    if (try b.flag(vm, c.arg(0), "delegatesFocus")) (try root.ensureState()).delegates_focus = true;
    const page = b.pageOfNode(n);
    if (n.isConnected()) try tree.changed(page, n);
    n.dirty.subtree = true;
    n.dirty.style = true;
    return b.wrap(root);
}

fn shadowMode(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisNode(vm, c);
    return b.atom(vm, if (n.state != null and n.state.?.closed) "closed" else "open");
}

pub fn rectObject(vm: *Vm, page: *Page, x: f32, y: f32, w: f32, h: f32) Error!Value {
    const o = try vm.newObjectWith(page.prototype(.DOMRect), .object);
    const fields = [_]struct { []const u8, f32 }{ .{ "x", x }, .{ "y", y }, .{ "width", w }, .{ "height", h }, .{ "top", y }, .{ "left", x }, .{ "right", x + w }, .{ "bottom", y + h } };
    for (fields) |f| try vm.putNamed(o, f[0], .number(f[1]));
    return .object(o);
}

fn getBoundingClientRect(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    const page = b.pageOfNode(n);
    const r = (try geometry.rectOf(page, n)) orelse return rectObject(vm, page, 0, 0, 0, 0);
    return rectObject(vm, page, r.x, r.y, r.width, r.height);
}

fn getClientRects(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    const page = b.pageOfNode(n);
    const list = try vm.newArray(&.{});
    for (try geometry.rectsOf(page, b.scratch(vm), n)) |r| try list.push(&vm.heap, try rectObject(vm, page, r.x, r.y, r.width, r.height));
    try vm.define(list, try vm.keyFrom("item"), try vm.getNamed(.object(list), "at"), .method);
    return .object(list);
}

const Geometry = enum(u32) { offsetWidth, offsetHeight, offsetTop, offsetLeft, clientWidth, clientHeight, clientTop, clientLeft, scrollWidth, scrollHeight, scrollTop, scrollLeft };

fn boxMetric(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    const page = b.pageOfNode(n);
    const which: Geometry = @fromBackingInt(c.native().magic);
    try page.ensureLayout();
    if (n.isTag(.html) or (n.isTag(.body) and n.document.quirks)) switch (which) {
        .clientWidth => return .number(page.viewport.width),
        .clientHeight => return .number(page.viewport.height),
        .scrollWidth => return .number(@max(page.viewport.width, page.tree.width)),
        .scrollHeight => return .number(@round(@max(page.viewport.height, page.tree.height))),
        .scrollTop => return .number(page.scroll[1]),
        .scrollLeft => return .number(page.scroll[0]),
        else => {},
    };
    const box = (try geometry.boxOf(page, n)) orelse {
        if (which == .offsetWidth or which == .offsetHeight or which == .offsetTop or which == .offsetLeft) if (try geometry.rectOf(page, n)) |r| {
            const o = try geometry.offsetOrigin(page, n);
            return .number(@round(switch (which) {
                .offsetWidth => r.width,
                .offsetHeight => r.height,
                .offsetTop => r.y - o[1],
                else => r.x - o[0],
            }));
        };
        return .int(0);
    };
    const s = box.style;
    var e: [4]f32 = undefined;
    for (&e, s.border) |*v, border| v.* = border.used();
    return .number(switch (which) {
        .offsetWidth => @round((try geometry.layoutRectOf(page, n)).?.width),
        .offsetHeight => @round((try geometry.layoutRectOf(page, n)).?.height),
        .offsetTop, .offsetLeft => blk: {
            const p = (try geometry.offsetPoint(page, n)).?;
            const o = try geometry.offsetOrigin(page, n);
            break :blk @floor((if (which == .offsetTop) p[1] - o[1] else p[0] - o[0]) + 0.5);
        },
        .clientWidth => @round(box.width - e[1] - e[3]),
        .clientHeight => @round(box.height - e[0] - e[2]),
        .clientTop => e[0],
        .clientLeft => e[3],
        .scrollWidth => @round(@max(box.width - e[1] - e[3], @import("../layout.zig").scrollExtent(box)[0])),
        .scrollHeight => @round(@max(box.height - e[0] - e[2], @import("../layout.zig").scrollExtent(box)[1])),
        .scrollTop => if (n.state) |st| st.scroll[1] else 0,
        .scrollLeft => if (n.state) |st| st.scroll[0] else 0,
    });
}

fn setScroll(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    const v = try b.float(vm, c.arg(0));
    const vertical = c.native().magic == @backingInt(Geometry.scrollTop);
    try b.pageOfNode(n).scrollElement(n, if (vertical) null else v, if (vertical) v else null);
    return .undefined;
}

pub fn scrollArguments(vm: *Vm, c: *const Call) Error![2]?f32 {
    if (c.arg(0).isObject()) {
        const left = try b.member(vm, c.arg(0), "left");
        const top = try b.member(vm, c.arg(0), "top");
        return .{ if (left == .undefined) null else try b.float(vm, left), if (top == .undefined) null else try b.float(vm, top) };
    }
    if (c.args.len < 2) return .{ null, null };
    return .{ try b.float(vm, c.arg(0)), try b.float(vm, c.arg(1)) };
}

fn scrollTo(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    var to = try scrollArguments(vm, c);
    if (c.native().magic == 1) if (n.state) |s| {
        if (to[0]) |*x| x.* += s.scroll[0];
        if (to[1]) |*y| y.* += s.scroll[1];
    };
    try b.pageOfNode(n).scrollElement(n, to[0], to[1]);
    return .undefined;
}

fn scrollIntoView(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    try b.pageOfNode(n).scrollIntoView(n);
    return .undefined;
}

fn offsetParent(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    return b.wrapOptional(try geometry.offsetParent(b.pageOfNode(n), n));
}

fn focus(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    const page = b.pageOfNode(n);
    if (c.native().magic == 1) {
        if (n.document.focused == n) try page.setFocus(null);
    } else if (Page.focusTarget(n)) |t| try page.setFocus(t);
    return .undefined;
}

fn click(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    if (n.isDisabled()) return .undefined;
    _ = try activation.click(n, false);
    return .undefined;
}

fn getInnerText(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    const page = b.pageOfNode(n);
    try page.ensureStyle();
    var out: std.ArrayList(u8) = .empty;
    try innerText(page, b.scratch(vm), n, &out);
    return b.text(vm, std.mem.trim(u8, out.items, " \n"));
}

fn innerText(page: *Page, a: Allocator, node: *Node, out: *std.ArrayList(u8)) Error!void {
    var it = node.first_child;
    while (it) |n| : (it = n.next) switch (n.data) {
        .text => |t| {
            const pre = if (try page.computedStyle(node)) |s| !s.style.white_space.collapses() else false;
            if (pre) {
                try out.appendSlice(a, t.items);
                continue;
            }
            for (t.items) |ch| {
                const space = std.ascii.isWhitespace(ch);
                if (space and (out.items.len == 0 or out.getLast() == ' ' or out.getLast() == '\n')) continue;
                try out.append(a, if (space) ' ' else ch);
            }
        },
        .element => |e| {
            if (e.tag == .br) {
                try out.append(a, '\n');
                continue;
            }
            const s = (try page.computedStyle(n)) orelse continue;
            if (s.style.display == .none or e.tag == .script or e.tag == .style) continue;
            const block = switch (s.style.display) {
                .@"inline", .inline_block, .inline_flex, .inline_grid, .contents, .table_cell, .inline_table => false,
                else => true,
            };
            if (block and out.items.len > 0 and out.getLast() != '\n') try out.append(a, '\n');
            try innerText(page, a, n, out);
            if (block and out.items.len > 0 and out.getLast() != '\n') try out.append(a, '\n');
            if (s.style.display == .table_cell) try out.append(a, '\t');
        },
        else => {},
    };
}

fn setInnerText(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    try nodes.replaceText(vm, n, if (c.arg(0) == .null) "" else try b.string(vm, c.arg(0)));
    return .undefined;
}

const Kind = enum { string, boolean, integer, number, url, enabled };
const Reflection = struct { []const u8, []const u8, Kind };

fn reflect(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    const r = &reflections[c.native().magic];
    const value = n.attr(r[1]);
    return switch (r[2]) {
        .string => b.text(vm, value orelse ""),
        .boolean => .boolean(value != null),
        .enabled => .boolean(!std.mem.eql(u8, value orelse "true", "false")),
        .integer => .int(if (value) |v| std.fmt.parseInt(i32, std.mem.trim(u8, v, " "), 10) catch defaultInteger(r[0]) else if (std.mem.eql(u8, r[0], "tabIndex") and Page.isFocusable(n)) 0 else defaultInteger(r[0])),
        .number => .number(if (value) |v| std.fmt.parseFloat(f64, v) catch 0 else 0),
        .url => blk: {
            const v = value orelse break :blk vm.name(.empty);
            break :blk b.text(vm, net.resolve(b.scratch(vm), b.pageOfNode(n).base_url, v) catch v);
        },
    };
}

fn defaultInteger(name: []const u8) i32 {
    for ([_]struct { []const u8, i32 }{ .{ "tabIndex", -1 }, .{ "colSpan", 1 }, .{ "rowSpan", 1 }, .{ "maxLength", -1 }, .{ "minLength", -1 }, .{ "cols", 20 }, .{ "rows", 2 }, .{ "span", 1 }, .{ "size", 0 } }) |d| if (std.mem.eql(u8, d[0], name)) return d[1];
    return 0;
}

fn setReflected(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    const r = &reflections[c.native().magic];
    try tree.setAttribute(n, r[1], switch (r[2]) {
        .boolean => if (c.arg(0).truthy()) "" else null,
        .integer => try std.fmt.allocPrint(b.scratch(vm), "{d}", .{try vm.toInt32(c.arg(0))}),
        else => try b.string(vm, c.arg(0)),
    });
    return .undefined;
}

const reflections = [_]Reflection{
    .{ "id", "id", .string },                         .{ "className", "class", .string },         .{ "slot", "slot", .string },
    .{ "title", "title", .string },                   .{ "lang", "lang", .string },               .{ "dir", "dir", .string },
    .{ "hidden", "hidden", .boolean },                .{ "tabIndex", "tabindex", .integer },      .{ "accessKey", "accesskey", .string },
    .{ "draggable", "draggable", .boolean },          .{ "spellcheck", "spellcheck", .enabled },  .{ "name", "name", .string },
    .{ "type", "type", .string },                     .{ "src", "src", .url },                    .{ "alt", "alt", .string },
    .{ "href", "href", .url },                        .{ "rel", "rel", .string },                 .{ "target", "target", .string },
    .{ "media", "media", .string },                   .{ "disabled", "disabled", .boolean },      .{ "required", "required", .boolean },
    .{ "readOnly", "readonly", .boolean },            .{ "placeholder", "placeholder", .string }, .{ "autofocus", "autofocus", .boolean },
    .{ "defaultChecked", "checked", .boolean },       .{ "defaultValue", "value", .string },      .{ "multiple", "multiple", .boolean },
    .{ "htmlFor", "for", .string },                   .{ "action", "action", .url },              .{ "method", "method", .string },
    .{ "colSpan", "colspan", .integer },              .{ "rowSpan", "rowspan", .integer },        .{ "min", "min", .string },
    .{ "max", "max", .string },                       .{ "step", "step", .string },               .{ "maxLength", "maxlength", .integer },
    .{ "defer", "defer", .boolean },                  .{ "noModule", "nomodule", .boolean },      .{ "crossOrigin", "crossorigin", .string },
    .{ "integrity", "integrity", .string },           .{ "content", "content", .string },         .{ "open", "open", .boolean },
    .{ "srcset", "srcset", .string },                 .{ "sizes", "sizes", .string },             .{ "loading", "loading", .string },
    .{ "autocomplete", "autocomplete", .string },     .{ "download", "download", .string },       .{ "label", "label", .string },
    .{ "defaultSelected", "selected", .boolean },     .{ "size", "size", .integer },              .{ "cols", "cols", .integer },
    .{ "rows", "rows", .integer },                    .{ "start", "start", .integer },            .{ "nonce", "nonce", .string },
    .{ "charset", "charset", .string },               .{ "enctype", "enctype", .string },         .{ "noValidate", "novalidate", .boolean },
    .{ "pattern", "pattern", .string },               .{ "scrolling", "scrolling", .string },     .{ "frameBorder", "frameborder", .string },
    .{ "httpEquiv", "http-equiv", .string },          .{ "align", "align", .string },             .{ "span", "span", .integer },
    .{ "wrap", "wrap", .string },                     .{ "language", "language", .string },       .{ "as", "as", .string },
    .{ "referrerPolicy", "referrerpolicy", .string }, .{ "accept", "accept", .string },           .{ "cite", "cite", .string },
    .{ "minLength", "minlength", .integer },
};

const Wanted = struct { Interface, []const []const u8 };

const wanted = [_]Wanted{
    .{ .Element, &.{ "id", "className", "slot" } },
    .{ .HTMLElement, &.{ "title", "lang", "dir", "hidden", "tabIndex", "accessKey", "draggable", "spellcheck", "nonce", "autofocus" } },
    .{ .SVGElement, &.{"tabIndex"} },
    .{ .HTMLAnchorElement, &.{ "href", "rel", "target", "download", "type", "name" } },
    .{ .HTMLAreaElement, &.{ "href", "rel", "target", "alt" } },
    .{ .HTMLLinkElement, &.{ "href", "rel", "media", "type", "disabled", "crossOrigin", "integrity", "as", "sizes" } },
    .{ .HTMLBaseElement, &.{ "href", "target" } },
    .{ .HTMLScriptElement, &.{ "src", "type", "defer", "noModule", "crossOrigin", "integrity", "charset", "referrerPolicy" } },
    .{ .HTMLStyleElement, &.{ "media", "type" } },
    .{ .HTMLMetaElement, &.{ "name", "content", "httpEquiv" } },
    .{ .HTMLImageElement, &.{ "src", "alt", "srcset", "sizes", "loading", "crossOrigin", "name", "align" } },
    .{ .HTMLIFrameElement, &.{ "src", "name", "scrolling", "frameBorder", "loading" } },
    .{ .HTMLInputElement, &.{ "name", "disabled", "required", "readOnly", "placeholder", "defaultChecked", "defaultValue", "multiple", "min", "max", "step", "maxLength", "minLength", "alt", "src", "autocomplete", "pattern", "size", "accept" } },
    .{ .HTMLButtonElement, &.{ "name", "disabled" } },
    .{ .HTMLSelectElement, &.{ "name", "disabled", "required", "multiple", "size", "autocomplete" } },
    .{ .HTMLTextAreaElement, &.{ "name", "disabled", "required", "readOnly", "placeholder", "maxLength", "minLength", "cols", "rows", "wrap", "autocomplete" } },
    .{ .HTMLOptionElement, &.{ "disabled", "defaultSelected" } },
    .{ .HTMLOptGroupElement, &.{ "disabled", "label" } },
    .{ .HTMLFieldSetElement, &.{ "name", "disabled" } },
    .{ .HTMLLabelElement, &.{"htmlFor"} },
    .{ .HTMLFormElement, &.{ "name", "action", "method", "target", "enctype", "noValidate", "autocomplete" } },
    .{ .HTMLTableCellElement, &.{ "colSpan", "rowSpan", "align" } },
    .{ .HTMLTableColElement, &.{"span"} },
    .{ .HTMLDetailsElement, &.{"open"} },
    .{ .HTMLDialogElement, &.{"open"} },
    .{ .HTMLOListElement, &.{ "start", "type" } },
    .{ .HTMLSourceElement, &.{ "src", "srcset", "media", "type", "sizes" } },
    .{ .HTMLSlotElement, &.{"name"} },
    .{ .HTMLMapElement, &.{"name"} },
    .{ .HTMLOutputElement, &.{ "name", "htmlFor" } },
    .{ .HTMLMediaElement, &.{ "src", "crossOrigin" } },
    .{ .HTMLModElement, &.{"cite"} },
};

fn getContentEditable(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    if (c.native().magic == 1) return .boolean(Page.editingHost(n) != null);
    const v = n.attr("contenteditable") orelse return b.atom(vm, "inherit");
    return b.atom(vm, if (v.len == 0) "true" else v);
}

fn setContentEditable(vm: *Vm, c: *const Call) Error!Value {
    const v = try b.string(vm, c.arg(0));
    try tree.setAttribute(try b.thisElement(vm, c), "contenteditable", if (std.mem.eql(u8, v, "inherit")) null else v);
    return .undefined;
}

fn getValue(vm: *Vm, c: *const Call) Error!Value {
    return b.text(vm, try forms.valueOf(b.scratch(vm), try b.thisElement(vm, c)));
}

fn setValue(vm: *Vm, c: *const Call) Error!Value {
    try forms.setValue(try b.thisElement(vm, c), if (c.arg(0) == .null) "" else try b.string(vm, c.arg(0)));
    return .undefined;
}

fn valueAsNumber(vm: *Vm, c: *const Call) Error!Value {
    const text = try forms.valueOf(b.scratch(vm), try b.thisElement(vm, c));
    return .number(std.fmt.parseFloat(f64, text) catch std.math.nan(f64));
}

fn setValueAsNumber(vm: *Vm, c: *const Call) Error!Value {
    try forms.setValue(try b.thisElement(vm, c), try b.string(vm, c.arg(0)));
    return .undefined;
}

fn getChecked(vm: *Vm, c: *const Call) Error!Value {
    return .boolean((try b.thisElement(vm, c)).isChecked());
}

fn setChecked(vm: *Vm, c: *const Call) Error!Value {
    try forms.setChecked(try b.thisElement(vm, c), c.arg(0).truthy());
    return .undefined;
}

fn getIndeterminate(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    return .boolean(n.state != null and n.state.?.indeterminate);
}

fn setIndeterminate(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    (try n.ensureState()).indeterminate = c.arg(0).truthy();
    if (n.isConnected()) try b.pageOfNode(n).stateChanged(n);
    return .undefined;
}

fn getType(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    return switch (n.tag().?) {
        .input => blk: {
            const name = @tagName(forms.inputType(n));
            break :blk b.atom(vm, if (std.mem.eql(u8, name, "datetime_local")) "datetime-local" else name);
        },
        .button => blk: {
            const kind = n.attr("type") orelse "submit";
            break :blk b.atom(vm, if (std.ascii.eqlIgnoreCase(kind, "button")) "button" else if (std.ascii.eqlIgnoreCase(kind, "reset")) "reset" else "submit");
        },
        .select => b.atom(vm, if (n.attr("multiple") != null) "select-multiple" else "select-one"),
        .textarea => b.atom(vm, "textarea"),
        .fieldset => b.atom(vm, "fieldset"),
        else => b.atom(vm, "output"),
    };
}

fn setType(vm: *Vm, c: *const Call) Error!Value {
    try tree.setAttribute(try b.thisElement(vm, c), "type", try b.string(vm, c.arg(0)));
    return .undefined;
}

fn getForm(vm: *Vm, c: *const Call) Error!Value {
    return b.wrapOptional(forms.formOf(try b.thisElement(vm, c)));
}

const Listed = enum(u32) { labels, options, selected_options, controls, rows, cells, bodies };

fn listed(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    if (c.native().magic == @backingInt(Listed.controls)) return collections.controls(n);
    return collections.live(n, switch (@as(Listed, @fromBackingInt(c.native().magic))) {
        inline else => |t| @unionInit(collections.Filter, @tagName(t), {}),
    });
}

fn controlCount(vm: *Vm, c: *const Call) Error!Value {
    return try vm.getNamed(try collections.controls(try b.thisElement(vm, c)), "length");
}

const Selection = enum(u32) { start, end, direction };

fn getSelection(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    if (!forms.isTextField(n)) return .null;
    const s = if (n.state) |s| s.selection else [2]u32{ 0, 0 };
    return switch (@as(Selection, @fromBackingInt(c.native().magic))) {
        .start => .int(@intCast(s[0])),
        .end => .int(@intCast(s[1])),
        .direction => b.atom(vm, "none"),
    };
}

fn setSelection(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    const s = try n.ensureState();
    const total: u32 = @intCast(forms.utf16Length(try forms.valueOf(b.scratch(vm), n)));
    switch (c.native().magic) {
        0 => s.selection[0] = @min(total, try vm.toUint32(c.arg(0))),
        1 => s.selection[1] = @min(total, try vm.toUint32(c.arg(0))),
        2 => return .undefined,
        3 => {
            const start = try vm.toUint32(c.arg(0));
            s.selection = .{ @min(total, start), @min(total, try vm.toUint32(c.arg(1))) };
        },
        else => {
            s.selection = .{ 0, total };
            _ = try events.fire(b.pageOfNode(n), c.this, "Event", "select", .{ .bubbles = true });
        },
    }
    if (c.native().magic == 0) s.selection[1] = @max(s.selection[0], s.selection[1]) else s.selection[0] = @min(s.selection[0], s.selection[1]);
    s.selection_set = true;
    b.pageOfNode(n).needs_paint = true;
    return .undefined;
}

fn setRangeText(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    const s = try n.ensureState();
    const text = try forms.valueOf(b.scratch(vm), n);
    const new = try b.string(vm, c.arg(0));
    const start = if (c.args.len > 1) try vm.toUint32(c.arg(1)) else s.selection[0];
    const end = if (c.args.len > 2) try vm.toUint32(c.arg(2)) else s.selection[1];
    try forms.setValue(n, try std.mem.concat(b.scratch(vm), u8, &.{ text[0..forms.byteOffset(text, start)], new, text[forms.byteOffset(text, end)..] }));
    return .undefined;
}

fn formAction(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    switch (c.native().magic) {
        0 => try forms.submit(n, null),
        1 => try forms.reset(n),
        else => try forms.requestSubmit(n, b.nodeFrom(c.arg(0))),
    }
    return .undefined;
}

fn selectedIndex(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    const owner = if (n.isTag(.option)) n.closest(.select) orelse return .int(0) else n;
    const target = if (n.isTag(.option)) n else forms.selectedOption(n) orelse return .int(-1);
    var i: i32 = 0;
    var it: ?*Node = owner.following(owner);
    while (it) |x| : (it = x.following(owner)) if (x.isTag(.option)) {
        if (x == target) return .int(i);
        i += 1;
    };
    return .int(-1);
}

fn setSelectedIndex(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    const wanted_index = try vm.toInt32(c.arg(0));
    var i: i32 = 0;
    var it: ?*Node = n.following(n);
    while (it) |x| : (it = x.following(n)) if (x.isTag(.option)) {
        if (i == wanted_index) {
            try forms.select(n, x);
            return .undefined;
        }
        i += 1;
    };
    try forms.select(n, null);
    return .undefined;
}

fn getSelected(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    const owner = n.closest(.select) orelse return .boolean(n.isChecked());
    return .boolean(if (owner.attr("multiple") != null) n.isChecked() else forms.selectedOption(owner) == n);
}

fn setSelected(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    const owner = n.closest(.select) orelse {
        (try n.ensureState()).checked = c.arg(0).truthy();
        return .undefined;
    };
    if (c.arg(0).truthy()) try forms.select(owner, n) else {
        (try n.ensureState()).checked = false;
        try b.pageOfNode(n).stateChanged(owner);
    }
    return .undefined;
}

fn addOption(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    try tree.insert(vm, n, try b.argNode(vm, c, 0), b.nodeFrom(c.arg(1)));
    return .undefined;
}

fn optionText(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    var out: std.ArrayList(u8) = .empty;
    try n.appendTextContent(b.scratch(vm), &out);
    return b.text(vm, std.mem.trim(u8, out.items, " \t\r\n"));
}

const Gauge = enum(u32) { value, max, min, position };

fn gauge(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    return .number(gaugeValue(n, @fromBackingInt(c.native().magic)));
}

pub fn gaugeValue(n: *const Node, which: Gauge) f64 {
    const max = if (n.attr("max")) |v| std.fmt.parseFloat(f64, v) catch 1 else 1;
    const value = if (n.attr("value")) |v| std.fmt.parseFloat(f64, v) catch 0 else 0;
    return switch (which) {
        .value => std.math.clamp(value, 0, @max(0, max)),
        .max => max,
        .min => if (n.attr("min")) |v| std.fmt.parseFloat(f64, v) catch 0 else 0,
        .position => if (n.attr("value") == null) -1 else std.math.clamp(value / max, 0, 1),
    };
}

fn setGauge(vm: *Vm, c: *const Call) Error!Value {
    const names = [_][]const u8{ "value", "max", "min" };
    const v = try vm.toNumber(c.arg(0));
    if (!std.math.isFinite(v)) return vm.throwType("The provided double value is non-finite.", .{});
    try tree.setAttribute(try b.thisElement(vm, c), names[c.native().magic], try b.string(vm, .number(v)));
    return .undefined;
}

const Part = enum(u32) { protocol, host, hostname, port, pathname, search, hash, origin, href };

fn anchorPart(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    const href = n.attr("href") orelse return vm.name(.empty);
    const u = (try url_parser.parse(b.scratch(vm), href, b.pageOfNode(n).base_url)) orelse return if (c.native().magic == @backingInt(Part.href)) b.text(vm, href) else vm.name(.empty);
    return b.text(vm, switch (@as(Part, @fromBackingInt(c.native().magic))) {
        .protocol => u.scheme,
        .host => try u.hostWithPort(b.scratch(vm)),
        .hostname => u.host,
        .port => u.port,
        .pathname => u.path,
        .search => u.query,
        .hash => u.fragment,
        .origin => try u.origin(b.scratch(vm)),
        .href => try u.format(b.scratch(vm)),
    });
}

fn contentDocument(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    const page: *Page = @ptrCast(@alignCast((n.state orelse return .null).frame orelse return .null));
    const viewer = b.pageOf(vm);
    if (c.native().magic == 1) return links.windowOf(viewer, page);
    return if (try links.mayTouch(viewer, page)) b.wrap(page.document.root) else .null;
}

fn templateContent(vm: *Vm, c: *const Call) Error!Value {
    return b.wrapOptional((try b.thisElement(vm, c)).content);
}

fn assignedNodes(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    const list = try vm.newArray(&.{});
    const top = n.topmost();
    if (!top.isShadowRoot()) return .object(list);
    var it = n.flatChildren();
    while (it.next()) |x| {
        if (x.parent == n) break;
        if (c.native().magic == 0 or x.data == .element) try list.push(&vm.heap, try b.wrap(x));
    }
    return .object(list);
}

fn imageNumber(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    const page = b.pageOfNode(n);
    const magic = c.native().magic;
    if (magic < 2) {
        if (n.isConnected()) if (try geometry.rectOf(page, n)) |r| return .number(@round(if (magic == 0) r.width else r.height));
        if (n.attr(if (magic == 0) "width" else "height")) |v| return .int(std.fmt.parseInt(i32, v, 10) catch 0);
    }
    const image = page.imageOf(n) orelse return .int(0);
    return .number((if (magic & 1 == 0) image.natural.width else image.natural.height) orelse 0);
}

fn setDimension(vm: *Vm, c: *const Call) Error!Value {
    try tree.setAttribute(try b.thisElement(vm, c), if (c.native().magic & 1 == 0) "width" else "height", try b.string(vm, c.arg(0)));
    return .undefined;
}

fn dimensionText(vm: *Vm, c: *const Call) Error!Value {
    return b.text(vm, (try b.thisElement(vm, c)).attr(if (c.native().magic == 0) "width" else "height") orelse "");
}

fn imageComplete(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    return .boolean(!loading.isImageLoading(b.pageOfNode(n), n));
}

fn asyncFlag(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    return .boolean(n.attr("async") != null or ((n.state == null or !n.state.?.indeterminate) and n.parent == null));
}

fn setAsyncFlag(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    try tree.setAttribute(n, "async", if (c.arg(0).truthy()) "" else null);
    (try n.ensureState()).indeterminate = !c.arg(0).truthy();
    return .undefined;
}

fn scriptText(vm: *Vm, c: *const Call) Error!Value {
    var out: std.ArrayList(u8) = .empty;
    try (try b.thisElement(vm, c)).appendTextContent(b.scratch(vm), &out);
    return b.text(vm, out.items);
}

fn setScriptText(vm: *Vm, c: *const Call) Error!Value {
    try nodes.replaceText(vm, try b.thisElement(vm, c), try b.string(vm, c.arg(0)));
    return .undefined;
}

const Section = enum(u32) { thead, tfoot, caption, tbody };

fn tableSection(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    const kind: Section = @fromBackingInt(c.native().magic & 3);
    var it = n.first_child;
    while (it) |x| : (it = x.next) if (x.tag()) |t| if (std.mem.eql(u8, @tagName(t), @tagName(kind)) and kind != .tbody) {
        if (c.native().magic & 8 != 0) {
            try tree.remove(x);
            return .undefined;
        }
        return b.wrap(x);
    };
    if (c.native().magic & 4 == 0) return .null;
    const new = try n.document.createElement(@tagName(kind));
    try tree.insert(vm, n, new, if (kind == .thead or kind == .caption) n.first_child else null);
    return b.wrap(new);
}

fn insertRow(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    const is_cell = n.isTag(.tr);
    const index = if (c.args.len > 0) try vm.toInt32(c.arg(0)) else -1;
    const new = try n.document.createElement(if (is_cell) "td" else "tr");
    var parent = n;
    var reference: ?*Node = null;
    var last: ?*Node = null;
    var i: i32 = 0;
    var it: ?*Node = n.following(n);
    while (it) |x| : (it = x.following(n)) if (if (is_cell) (x.parent == n and x.data == .element) else x.isTag(.tr)) {
        last = x;
        if (i == index) {
            reference = x;
            break;
        }
        i += 1;
    };
    if (reference) |r| parent = r.parent.? else if (last) |l| {
        parent = l.parent.?;
    } else if (n.isTag(.table)) {
        parent = try n.document.createElement("tbody");
        try tree.insert(vm, n, parent, null);
    }
    try tree.insert(vm, parent, new, reference);
    return b.wrap(new);
}

fn deleteRow(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    const is_cell = n.isTag(.tr);
    var index = try vm.toInt32(c.arg(0));
    var last: ?*Node = null;
    var it: ?*Node = n.following(n);
    while (it) |x| : (it = x.following(n)) if (if (is_cell) (x.parent == n and x.data == .element) else x.isTag(.tr)) {
        last = x;
        if (index == 0) break;
        index -= 1;
    };
    if (last) |l| try tree.remove(l);
    return .undefined;
}

fn rowIndex(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    var i: i32 = 0;
    if (c.native().magic == 1) {
        var it = n.prevElement();
        while (it) |x| : (it = x.prevElement()) i += 1;
        return .int(i);
    }
    const table = n.closest(.table) orelse return .int(-1);
    var it: ?*Node = table;
    while (it) |x| : (it = x.following(table)) {
        if (x == n) return .int(i);
        if (x.isTag(.tr)) i += 1;
    }
    return .int(-1);
}

fn ownerSvg(vm: *Vm, c: *const Call) Error!Value {
    var it = (try b.thisElement(vm, c)).parent;
    while (it) |n| : (it = n.parent) if (n.isTag(.svg)) return b.wrap(n);
    return .null;
}

fn getBBox(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    const page = b.pageOfNode(n);
    const r = try page.svgBounds(n);
    return rectObject(vm, page, r[0], r[1], r[2], r[3]);
}

fn getComputedTextLength(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    return .number((try b.pageOfNode(n).svgBounds(n))[2]);
}

fn getTotalLength(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    return .number(try svg.lengthOf(b.pageOfNode(n).gpa, n));
}

fn matrixObject(vm: *Vm, page: *Page, m: [6]f64) Error!Value {
    const constructor = try vm.getNamed(.object(page.realm.global), "DOMMatrix");
    var values: [6]Value = undefined;
    for (&values, m) |*v, x| v.* = .number(x);
    return try vm.construct(constructor, &.{.object(try vm.newArray(&values))}, constructor);
}

fn getScreenMatrix(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    const page = b.pageOfNode(n);
    return matrixObject(vm, page, try geometry.svgMatrix(page, n, c.native().magic == 1));
}

fn createSvgPoint(vm: *Vm, c: *const Call) Error!Value {
    const page = b.pageOfNode(try b.thisElement(vm, c));
    const constructor = try vm.getNamed(.object(page.realm.global), if (c.native().magic == 0) "DOMPoint" else "DOMMatrix");
    return try vm.construct(constructor, &.{}, constructor);
}

fn animatedString(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    const o = try vm.newObject();
    const v = try b.text(vm, n.attr("class") orelse "");
    try vm.putNamed(o, "baseVal", v);
    try vm.putNamed(o, "animVal", v);
    return .object(o);
}

fn dialog(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    try tree.setAttribute(n, "open", if (c.native().magic == 0) "" else null);
    if (c.native().magic == 1) _ = try events.fire(b.pageOfNode(n), c.this, "Event", "close", .{});
    return .undefined;
}

fn animate(vm: *Vm, c: *const Call) Error!Value {
    const page = b.pageOfNode(try b.thisElement(vm, c));
    const helper = try vm.getNamed(page.prelude, "animation");
    return try vm.call(helper, .undefined, c.args);
}

fn getAnimations(vm: *Vm, _: *const Call) Error!Value {
    return .object(try vm.newArray(&.{}));
}

fn checkVisibility(vm: *Vm, c: *const Call) Error!Value {
    const n = try b.thisElement(vm, c);
    return .boolean((try geometry.rectOf(b.pageOfNode(n), n)) != null);
}

pub fn install(vm: *Vm, page: *Page) Error!void {
    for ([_][]const u8{ "", "NS" }, 0..) |suffix, at| {
        const shift: u32 = @intCast(at);
        var buffer: [32]u8 = undefined;
        try method(vm, page, .Element, std.fmt.bufPrint(&buffer, "getAttribute{s}", .{suffix}) catch unreachable, getAttribute, 1 + shift, shift);
        try method(vm, page, .Element, std.fmt.bufPrint(&buffer, "setAttribute{s}", .{suffix}) catch unreachable, setAttribute, 2 + shift, shift);
        try method(vm, page, .Element, std.fmt.bufPrint(&buffer, "removeAttribute{s}", .{suffix}) catch unreachable, removeAttribute, 1 + shift, shift);
        try method(vm, page, .Element, std.fmt.bufPrint(&buffer, "hasAttribute{s}", .{suffix}) catch unreachable, hasAttribute, 1 + shift, shift);
    }
    try method(vm, page, .Element, "toggleAttribute", toggleAttribute, 1, 0);
    try method(vm, page, .Element, "hasAttributes", hasAttributes, 0, 0);
    try method(vm, page, .Element, "getAttributeNames", getAttributeNames, 0, 0);
    try method(vm, page, .Element, "getAttributeNode", getAttributeNode, 1, 0);
    try method(vm, page, .Element, "setAttributeNode", setAttributeNode, 1, 0);
    try method(vm, page, .Element, "removeAttributeNode", removeAttributeNode, 1, 0);
    try accessor(vm, page, .Element, "attributes", getAttributes, null, 0);
    try accessor(vm, page, .Element, "tagName", tagName, null, 0);
    try accessor(vm, page, .Element, "localName", localName, null, 0);
    try accessor(vm, page, .Element, "namespaceURI", namespaceURI, null, 0);
    try accessor(vm, page, .Element, "prefix", helpers.returnNull, null, 0);
    try accessor(vm, page, .Element, "classList", getClassList, setClassList, 0);
    for ([_]Interface{ .HTMLAnchorElement, .HTMLLinkElement, .HTMLAreaElement }) |i| try accessor(vm, page, i, "relList", getClassList, setClassList, 1);
    for ([_]Interface{ .Element, .ShadowRoot }) |i| try accessor(vm, page, i, "innerHTML", getInnerHtml, setInnerHtml, 0);
    try accessor(vm, page, .Element, "outerHTML", getInnerHtml, setOuterHtml, 1);
    try method(vm, page, .Element, "insertAdjacentHTML", insertAdjacent, 2, 0);
    try method(vm, page, .Element, "insertAdjacentElement", insertAdjacent, 2, 1);
    try method(vm, page, .Element, "insertAdjacentText", insertAdjacent, 2, 2);
    try method(vm, page, .Element, "attachShadow", attachShadow, 1, 0);
    try accessor(vm, page, .ShadowRoot, "mode", shadowMode, null, 0);
    try method(vm, page, .Element, "getBoundingClientRect", getBoundingClientRect, 0, 0);
    try method(vm, page, .Element, "getClientRects", getClientRects, 0, 0);
    try method(vm, page, .Element, "checkVisibility", checkVisibility, 0, 0);
    for (std.enums.values(Geometry)) |g| {
        const is_offset = std.mem.startsWith(u8, @tagName(g), "offset");
        try accessor(vm, page, if (is_offset) .HTMLElement else .Element, @tagName(g), boxMetric, if (g == .scrollTop or g == .scrollLeft) setScroll else null, @backingInt(g));
    }
    try accessor(vm, page, .HTMLElement, "offsetParent", offsetParent, null, 0);
    try method(vm, page, .Element, "scrollTo", scrollTo, 0, 0);
    try method(vm, page, .Element, "scroll", scrollTo, 0, 0);
    try method(vm, page, .Element, "scrollBy", scrollTo, 0, 1);
    try method(vm, page, .Element, "scrollIntoView", scrollIntoView, 0, 0);
    try method(vm, page, .Element, "setPointerCapture", pointer.set, 1, 0);
    try method(vm, page, .Element, "releasePointerCapture", pointer.release, 1, 0);
    try method(vm, page, .Element, "hasPointerCapture", pointer.has, 1, 0);
    try method(vm, page, .Element, "animate", animate, 1, 0);
    try method(vm, page, .Element, "getAnimations", getAnimations, 0, 0);
    for ([_]Interface{ .HTMLElement, .SVGElement }) |i| {
        try method(vm, page, i, "focus", focus, 0, 0);
        try method(vm, page, i, "blur", focus, 0, 1);
        try accessor(vm, page, i, "style", declarations.getStyle, declarations.setStyle, 0);
        try accessor(vm, page, i, "dataset", getDataset, null, 0);
        try events.installHandlers(vm, page.prototype(i), .element);
    }
    try accessor(vm, page, .MathMLElement, "style", declarations.getStyle, declarations.setStyle, 0);
    try events.installBodyHandlers(vm, page.prototype(.HTMLBodyElement));
    try method(vm, page, .HTMLElement, "click", click, 0, 0);
    try accessor(vm, page, .HTMLElement, "innerText", getInnerText, setInnerText, 0);
    try accessor(vm, page, .HTMLElement, "outerText", getInnerText, null, 0);
    try accessor(vm, page, .HTMLElement, "contentEditable", getContentEditable, setContentEditable, 0);
    try accessor(vm, page, .HTMLElement, "isContentEditable", getContentEditable, null, 1);
    for (wanted) |w| for (w[1]) |name| {
        const index = for (reflections, 0..) |r, i| {
            if (std.mem.eql(u8, r[0], name)) break i;
        } else unreachable;
        try accessor(vm, page, w[0], name, reflect, setReflected, @intCast(index));
    };
    for ([_]Interface{ .HTMLInputElement, .HTMLButtonElement, .HTMLSelectElement, .HTMLTextAreaElement, .HTMLFieldSetElement, .HTMLOutputElement }) |i| {
        try accessor(vm, page, i, "type", getType, setType, 0);
        try accessor(vm, page, i, "form", getForm, null, 0);
        if (i != .HTMLFieldSetElement) try accessor(vm, page, i, "value", getValue, setValue, 0);
        try accessor(vm, page, i, "labels", listed, null, @backingInt(Listed.labels));
    }
    for ([_]Interface{ .HTMLOptionElement, .HTMLLIElement, .HTMLParamElement }) |i| try accessor(vm, page, i, "value", getValue, setValue, 0);
    try accessor(vm, page, .HTMLOptionElement, "form", getForm, null, 0);
    try accessor(vm, page, .HTMLLabelElement, "form", getForm, null, 0);
    try accessor(vm, page, .HTMLLabelElement, "control", labelControl, null, 0);
    try accessor(vm, page, .HTMLInputElement, "checked", getChecked, setChecked, 0);
    try accessor(vm, page, .HTMLInputElement, "indeterminate", getIndeterminate, setIndeterminate, 0);
    try accessor(vm, page, .HTMLInputElement, "valueAsNumber", valueAsNumber, setValueAsNumber, 0);
    try accessor(vm, page, .HTMLTextAreaElement, "defaultValue", scriptText, setScriptText, 0);
    for ([_]Interface{ .HTMLInputElement, .HTMLTextAreaElement }) |i| {
        for ([_][]const u8{ "selectionStart", "selectionEnd", "selectionDirection" }, 0..) |name, n| try accessor(vm, page, i, name, getSelection, setSelection, @intCast(n));
        try method(vm, page, i, "setSelectionRange", setSelection, 2, 3);
        try method(vm, page, i, "select", setSelection, 0, 4);
        try method(vm, page, i, "setRangeText", setRangeText, 1, 0);
    }
    try method(vm, page, .HTMLFormElement, "submit", formAction, 0, 0);
    try method(vm, page, .HTMLFormElement, "reset", formAction, 0, 1);
    try method(vm, page, .HTMLFormElement, "requestSubmit", formAction, 0, 2);
    for ([_]Interface{ .HTMLFormElement, .HTMLFieldSetElement }) |i| try accessor(vm, page, i, "elements", listed, null, @backingInt(Listed.controls));
    try accessor(vm, page, .HTMLFormElement, "length", controlCount, null, 0);
    try vm.define(page.prototype(.HTMLFormElement), vm.wellKnown(.iterator), .object(vm.realm.get(.array_values)), .method);
    try accessor(vm, page, .HTMLSelectElement, "options", listed, null, @backingInt(Listed.options));
    try accessor(vm, page, .HTMLSelectElement, "selectedOptions", listed, null, @backingInt(Listed.selected_options));
    try accessor(vm, page, .HTMLSelectElement, "selectedIndex", selectedIndex, setSelectedIndex, 0);
    try method(vm, page, .HTMLSelectElement, "add", addOption, 1, 0);
    try accessor(vm, page, .HTMLOptionElement, "index", selectedIndex, null, 0);
    try accessor(vm, page, .HTMLOptionElement, "selected", getSelected, setSelected, 0);
    try accessor(vm, page, .HTMLOptionElement, "text", optionText, setInnerText, 0);
    try accessor(vm, page, .HTMLOptionElement, "label", optionText, null, 0);
    for ([_]Interface{ .HTMLProgressElement, .HTMLMeterElement }) |i| {
        for ([_]Gauge{ .value, .max }) |g| try accessor(vm, page, i, @tagName(g), gauge, setGauge, @backingInt(g));
    }
    try accessor(vm, page, .HTMLMeterElement, "min", gauge, setGauge, @backingInt(Gauge.min));
    try accessor(vm, page, .HTMLProgressElement, "position", gauge, null, @backingInt(Gauge.position));
    for ([_]Interface{ .HTMLAnchorElement, .HTMLAreaElement }) |i| {
        for (std.enums.values(Part)) |p| if (p != .href) try accessor(vm, page, i, @tagName(p), anchorPart, null, @backingInt(p));
        try method(vm, page, i, "toString", anchorPart, 0, @backingInt(Part.href));
    }
    try accessor(vm, page, .HTMLAnchorElement, "text", scriptText, setScriptText, 0);
    try accessor(vm, page, .HTMLIFrameElement, "contentDocument", contentDocument, null, 0);
    try accessor(vm, page, .HTMLIFrameElement, "contentWindow", contentDocument, null, 1);
    try accessor(vm, page, .HTMLIFrameElement, "sandbox", getClassList, setClassList, 2);
    try accessor(vm, page, .HTMLTemplateElement, "content", templateContent, null, 0);
    try method(vm, page, .HTMLSlotElement, "assignedNodes", assignedNodes, 0, 0);
    try method(vm, page, .HTMLSlotElement, "assignedElements", assignedNodes, 0, 1);
    for ([_][]const u8{ "width", "height", "naturalWidth", "naturalHeight" }, 0..) |name, i| try accessor(vm, page, .HTMLImageElement, name, imageNumber, if (i < 2) setDimension else null, @intCast(i));
    try accessor(vm, page, .HTMLImageElement, "complete", imageComplete, null, 0);
    for ([_]Interface{ .HTMLIFrameElement, .HTMLTableElement, .HTMLTableCellElement, .HTMLVideoElement, .HTMLEmbedElement, .HTMLObjectElement }) |i| {
        for ([_][]const u8{ "width", "height" }, 0..) |name, n| try accessor(vm, page, i, name, dimensionText, setDimension, @intCast(n));
    }
    try accessor(vm, page, .HTMLScriptElement, "async", asyncFlag, setAsyncFlag, 0);
    try accessor(vm, page, .HTMLScriptElement, "text", scriptText, setScriptText, 0);
    try accessor(vm, page, .HTMLTitleElement, "text", scriptText, setScriptText, 0);
    for ([_]Interface{ .HTMLStyleElement, .HTMLLinkElement }) |i| try accessor(vm, page, i, "sheet", declarations.elementSheet, null, 0);
    for ([_][]const u8{ "tHead", "tFoot", "caption" }, 0..) |name, i| try accessor(vm, page, .HTMLTableElement, name, tableSection, null, @intCast(i));
    for ([_][]const u8{ "THead", "TFoot", "Caption", "TBody" }, 0..) |name, i| {
        var buffer: [32]u8 = undefined;
        try method(vm, page, .HTMLTableElement, std.fmt.bufPrint(&buffer, "create{s}", .{name}) catch unreachable, tableSection, 0, @intCast(i | 4));
        if (i < 3) try method(vm, page, .HTMLTableElement, std.fmt.bufPrint(&buffer, "delete{s}", .{name}) catch unreachable, tableSection, 0, @intCast(i | 8));
    }
    for ([_]Interface{ .HTMLTableElement, .HTMLTableSectionElement }) |i| {
        try accessor(vm, page, i, "rows", listed, null, @backingInt(Listed.rows));
        try method(vm, page, i, "insertRow", insertRow, 0, 0);
        try method(vm, page, i, "deleteRow", deleteRow, 1, 0);
    }
    try accessor(vm, page, .HTMLTableElement, "tBodies", listed, null, @backingInt(Listed.bodies));
    try accessor(vm, page, .HTMLTableRowElement, "cells", listed, null, @backingInt(Listed.cells));
    try accessor(vm, page, .HTMLTableRowElement, "rowIndex", rowIndex, null, 0);
    try accessor(vm, page, .HTMLTableRowElement, "sectionRowIndex", rowIndex, null, 1);
    try accessor(vm, page, .HTMLTableCellElement, "cellIndex", rowIndex, null, 1);
    try method(vm, page, .HTMLTableRowElement, "insertCell", insertRow, 0, 0);
    try method(vm, page, .HTMLTableRowElement, "deleteCell", deleteRow, 1, 0);
    for ([_][]const u8{ "ownerSVGElement", "viewportElement" }) |name| try accessor(vm, page, .SVGElement, name, ownerSvg, null, 0);
    try accessor(vm, page, .SVGElement, "className", animatedString, null, 0);
    try method(vm, page, .SVGGraphicsElement, "getBBox", getBBox, 0, 0);
    try method(vm, page, .SVGGraphicsElement, "getScreenCTM", getScreenMatrix, 0, 0);
    try method(vm, page, .SVGGraphicsElement, "getCTM", getScreenMatrix, 0, 1);
    try method(vm, page, .SVGTextContentElement, "getComputedTextLength", getComputedTextLength, 0, 0);
    try method(vm, page, .SVGGeometryElement, "getTotalLength", getTotalLength, 0, 0);
    try method(vm, page, .SVGSVGElement, "createSVGPoint", createSvgPoint, 0, 0);
    try method(vm, page, .SVGSVGElement, "createSVGMatrix", createSvgPoint, 0, 1);
    for ([_][]const u8{ "show", "showModal" }) |name| try method(vm, page, .HTMLDialogElement, name, dialog, 0, 0);
    try method(vm, page, .HTMLDialogElement, "close", dialog, 0, 1);
}

fn labelControl(vm: *Vm, c: *const Call) Error!Value {
    return b.wrapOptional(forms.labelled(try b.thisElement(vm, c)));
}

pub fn gaugeShare(n: *const Node) f64 {
    if (n.isTag(.input)) {
        const min = gaugeValue(n, .min);
        const max = if (n.attr("max")) |v| std.fmt.parseFloat(f64, v) catch 100 else 100;
        const text = (if (n.state) |s| s.value else null) orelse n.attr("value") orelse "";
        const value = std.fmt.parseFloat(f64, text) catch (min + max) / 2;
        return if (max > min) std.math.clamp((value - min) / (max - min), 0, 1) else 0;
    }
    return @max(0, gaugeValue(n, .position));
}
