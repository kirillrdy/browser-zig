const std = @import("std");
const dom = @import("../dom.zig");
const Page = @import("../Page.zig");
const js = @import("../js/js.zig");
const b = @import("bind.zig");
const events = @import("events.zig");
const tree = @import("tree.zig");
const nodes = @import("nodes.zig");
const elements = @import("elements.zig");
const collections = @import("collections.zig");
const declarations = @import("declarations.zig");
const range = @import("range.zig");
const window = @import("window.zig");
const canvas = @import("canvas.zig");
const Vm = b.Vm;
const Value = b.Value;
const Object = b.Object;
const Error = b.Error;
const Node = b.Node;
const helpers = js.helpers;

pub const Interface = enum {
    // zig fmt: off
    EventTarget, Node, Window, Document, HTMLDocument, DocumentFragment, ShadowRoot, CharacterData, Text, CDATASection, ProcessingInstruction, Comment, DocumentType, Element,
    HTMLElement, SVGElement, SVGGraphicsElement, SVGGeometryElement, SVGSVGElement, SVGGElement, SVGPathElement, SVGRectElement, SVGCircleElement, SVGLineElement, SVGTextContentElement, SVGTextElement, MathMLElement,
    HTMLUnknownElement, HTMLHtmlElement, HTMLHeadElement, HTMLBodyElement, HTMLTitleElement, HTMLBaseElement, HTMLLinkElement, HTMLMetaElement, HTMLStyleElement,
    HTMLHeadingElement, HTMLParagraphElement, HTMLHRElement, HTMLPreElement, HTMLQuoteElement, HTMLOListElement, HTMLUListElement, HTMLMenuElement, HTMLLIElement, HTMLDListElement, HTMLDivElement,
    HTMLAnchorElement, HTMLAreaElement, HTMLMapElement, HTMLSpanElement, HTMLBRElement, HTMLModElement, HTMLPictureElement, HTMLSourceElement, HTMLImageElement, HTMLIFrameElement, HTMLEmbedElement, HTMLObjectElement, HTMLParamElement,
    HTMLMediaElement, HTMLVideoElement, HTMLAudioElement, HTMLTrackElement, HTMLTableElement, HTMLTableCaptionElement, HTMLTableColElement, HTMLTableSectionElement, HTMLTableRowElement, HTMLTableCellElement,
    HTMLFormElement, HTMLLabelElement, HTMLInputElement, HTMLButtonElement, HTMLSelectElement, HTMLDataListElement, HTMLOptGroupElement, HTMLOptionElement, HTMLTextAreaElement, HTMLOutputElement, HTMLProgressElement, HTMLMeterElement, HTMLFieldSetElement, HTMLLegendElement,
    HTMLDetailsElement, HTMLDialogElement, HTMLScriptElement, HTMLTemplateElement, HTMLSlotElement, HTMLCanvasElement, HTMLDirectoryElement, HTMLFontElement, HTMLFrameElement, HTMLFrameSetElement, HTMLMarqueeElement,
    NodeList, HTMLCollection, HTMLOptionsCollection, DOMTokenList, NamedNodeMap, Attr, DOMStringMap, CSSStyleDeclaration, StyleSheetList, CSSStyleSheet, CSSRuleList, CSSRule, CSSStyleRule,
    Range, Selection, TreeWalker, NodeIterator, MutationObserver, MutationRecord, CustomElementRegistry, DOMImplementation, DOMRect, CanvasRenderingContext2D, CanvasGradient, CanvasPattern, TextMetrics, ImageData, Path2D,
    // zig fmt: on
};

pub const count = @typeInfo(Interface).@"enum".field_names.len;

fn parentOf(i: Interface) ?Interface {
    return switch (i) {
        .Node, .Window => .EventTarget,
        .Document, .DocumentFragment, .CharacterData, .DocumentType, .Element, .Attr => .Node,
        .HTMLDocument => .Document,
        .ShadowRoot => .DocumentFragment,
        .Text, .Comment, .ProcessingInstruction => .CharacterData,
        .CDATASection => .Text,
        .HTMLElement, .SVGElement, .MathMLElement => .Element,
        .SVGGraphicsElement => .SVGElement,
        .SVGGeometryElement, .SVGSVGElement, .SVGGElement, .SVGTextContentElement => .SVGGraphicsElement,
        .SVGPathElement, .SVGRectElement, .SVGCircleElement, .SVGLineElement => .SVGGeometryElement,
        .SVGTextElement => .SVGTextContentElement,
        .HTMLVideoElement, .HTMLAudioElement => .HTMLMediaElement,
        .HTMLOptionsCollection => .HTMLCollection,
        .CSSStyleRule => .CSSRule,
        else => if (std.mem.startsWith(u8, @tagName(i), "HTML") and std.mem.endsWith(u8, @tagName(i), "Element")) .HTMLElement else null,
    };
}

pub fn forNode(node: *const Node) Interface {
    return switch (node.data) {
        .document => .HTMLDocument,
        .fragment => if (node.isShadowRoot()) .ShadowRoot else .DocumentFragment,
        .doctype => .DocumentType,
        .text => .Text,
        .comment => .Comment,
        .element => |*e| switch (e.namespace) {
            .html => forTag(e.tag, e.name),
            .svg => forSvg(e.name),
            .mathml => .MathMLElement,
            .none => .Element,
        },
    };
}

fn forSvg(name: []const u8) Interface {
    const Name = enum { svg, g, path, rect, circle, line, text, tspan, ellipse, polygon, polyline, use, image, a, defs, foreignObject };
    return switch (std.meta.stringToEnum(Name, name) orelse return .SVGElement) {
        .svg => .SVGSVGElement,
        .g => .SVGGElement,
        .path => .SVGPathElement,
        .rect => .SVGRectElement,
        .circle => .SVGCircleElement,
        .line => .SVGLineElement,
        .text => .SVGTextElement,
        .tspan => .SVGTextContentElement,
        .ellipse, .polygon, .polyline => .SVGGeometryElement,
        .use, .image, .a, .defs, .foreignObject => .SVGGraphicsElement,
    };
}

fn forTag(tag: dom.Tag, name: []const u8) Interface {
    return switch (tag) {
        .unknown => if (std.mem.findScalar(u8, name, '-') != null) .HTMLElement else if (std.mem.eql(u8, name, "datalist")) .HTMLDataListElement else if (std.mem.eql(u8, name, "ins") or std.mem.eql(u8, name, "del")) .HTMLModElement else if (isPlain(name)) .HTMLElement else .HTMLUnknownElement,
        .html => .HTMLHtmlElement,
        .head => .HTMLHeadElement,
        .body => .HTMLBodyElement,
        .title => .HTMLTitleElement,
        .base => .HTMLBaseElement,
        .link => .HTMLLinkElement,
        .meta => .HTMLMetaElement,
        .style => .HTMLStyleElement,
        .h1, .h2, .h3, .h4, .h5, .h6 => .HTMLHeadingElement,
        .p => .HTMLParagraphElement,
        .hr => .HTMLHRElement,
        .pre, .listing, .xmp => .HTMLPreElement,
        .blockquote => .HTMLQuoteElement,
        .ol => .HTMLOListElement,
        .ul => .HTMLUListElement,
        .menu => .HTMLMenuElement,
        .li => .HTMLLIElement,
        .dl => .HTMLDListElement,
        .div => .HTMLDivElement,
        .a => .HTMLAnchorElement,
        .area => .HTMLAreaElement,
        .map => .HTMLMapElement,
        .span => .HTMLSpanElement,
        .br => .HTMLBRElement,
        .picture => .HTMLPictureElement,
        .source => .HTMLSourceElement,
        .img => .HTMLImageElement,
        .iframe => .HTMLIFrameElement,
        .embed => .HTMLEmbedElement,
        .object => .HTMLObjectElement,
        .param => .HTMLParamElement,
        .video => .HTMLVideoElement,
        .audio => .HTMLAudioElement,
        .track => .HTMLTrackElement,
        .table => .HTMLTableElement,
        .caption => .HTMLTableCaptionElement,
        .col, .colgroup => .HTMLTableColElement,
        .tbody, .thead, .tfoot => .HTMLTableSectionElement,
        .tr => .HTMLTableRowElement,
        .td, .th => .HTMLTableCellElement,
        .form => .HTMLFormElement,
        .label => .HTMLLabelElement,
        .input => .HTMLInputElement,
        .button => .HTMLButtonElement,
        .select => .HTMLSelectElement,
        .optgroup => .HTMLOptGroupElement,
        .option => .HTMLOptionElement,
        .textarea => .HTMLTextAreaElement,
        .output => .HTMLOutputElement,
        .progress => .HTMLProgressElement,
        .meter => .HTMLMeterElement,
        .fieldset => .HTMLFieldSetElement,
        .legend => .HTMLLegendElement,
        .details => .HTMLDetailsElement,
        .dialog => .HTMLDialogElement,
        .script => .HTMLScriptElement,
        .template => .HTMLTemplateElement,
        .slot => .HTMLSlotElement,
        .canvas => .HTMLCanvasElement,
        .dir => .HTMLDirectoryElement,
        .font => .HTMLFontElement,
        .frame => .HTMLFrameElement,
        .frameset => .HTMLFrameSetElement,
        .marquee => .HTMLMarqueeElement,
        else => .HTMLElement,
    };
}

fn isPlain(name: []const u8) bool {
    for ([_][]const u8{ "abbr", "acronym", "bdi", "bdo", "cite", "data", "dfn", "kbd", "mark", "q", "rp", "rt", "ruby", "samp", "time", "var" }) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

fn illegal(vm: *Vm, _: *const b.Call) Error!Value {
    return vm.throwType("Illegal constructor", .{});
}

pub fn install(vm: *Vm, page: *Page) Error!void {
    for (std.enums.values(Interface), 0..) |i, n| {
        const parent = if (parentOf(i)) |p| page.prototype(p) else vm.realm.get(.object_prototype);
        const above = if (i == .Window) try window.namedElements(vm, page, parent) else parent;
        const p = try vm.newObjectWith(above, .object);
        page.prototypes[n] = p;
        page.prototype_count = n + 1;
        try helpers.tag(vm, p, @tagName(i));
        const function: @import("../js/function.zig").NativeFn = switch (i) {
            .EventTarget => events.constructEventTarget,
            .Text => nodes.constructText,
            .Comment => nodes.constructText,
            .Document => nodes.constructDocument,
            .DocumentFragment => nodes.constructFragment,
            .Range => range.construct,
            .MutationObserver => continue,
            .CSSStyleSheet => declarations.constructSheet,
            .ImageData => canvas.constructImageData,
            .Path2D => canvas.constructPath,
            .DOMRect => window.constructRect,
            else => if (i == .HTMLElement or parentOf(i) == .HTMLElement) tree.constructElement else illegal,
        };
        const constructor = try helpers.constructorMagic(vm, @tagName(i), function, 0, p, @backingInt(i));
        page.constructors[n] = constructor;
        if (parentOf(i)) |x| if (page.constructors[@backingInt(x)]) |outer| try constructor.setPrototypeRaw(&vm.heap, outer);
    }
    try events.installTarget(vm, page);
    try events.install(vm, page);
    try nodes.install(vm, page);
    try elements.install(vm, page);
    try collections.install(vm, page);
    try declarations.install(vm, page);
    try range.install(vm, page);
    try tree.installObserver(vm, page);
    try canvas.install(vm, page);
    try window.install(vm, page);
}
