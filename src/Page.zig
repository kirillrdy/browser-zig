//! One loaded document: its DOM, style sheets, and current layout.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const dom = @import("dom.zig");
const net = @import("net.zig");
const css = @import("css/style.zig");
const css_parser = @import("css/parser.zig");
const layout = @import("layout.zig");
const Library = @import("font/Library.zig");
const TreeBuilder = @import("html/TreeBuilder.zig");

const Page = @This();

gpa: Allocator,
/// Owns the document and style sheets.
arena: std.heap.ArenaAllocator,
/// Owns computed styles and layout. Reset on every relayout.
layout_arena: std.heap.ArenaAllocator,
/// Without a fragment.
url: []const u8,
/// What relative links resolve against, after any `<base href>`.
base_url: []const u8,
title: []const u8 = "",
document: dom.Document,
user_agent_sheet: css_parser.Stylesheet,
author_sheets: []const css_parser.Stylesheet = &.{},
tree: layout.Tree = .{ .root = null, .height = 0 },

const home_page = @embedFile("home.html");
const ua_css = @embedFile("css/ua.css");
/// Extra defaults for documents without a modern doctype.
const quirks_css = "table { text-align: left; font-weight: normal; font-style: normal; white-space: normal; line-height: normal }";

/// Fetches and parses a page. Failures to load yield a page describing the
/// error; only cancelation and memory exhaustion are reported as errors.
pub fn load(gpa: Allocator, client: *std.http.Client, url: []const u8) error{ OutOfMemory, Canceled }!*Page {
    const page = try gpa.create(Page);
    page.* = .{
        .gpa = gpa,
        .arena = .init(gpa),
        .layout_arena = .init(gpa),
        .url = undefined,
        .base_url = undefined,
        .document = undefined,
        .user_agent_sheet = undefined,
    };
    errdefer page.deinit();
    const arena = page.arena.allocator();
    const requested, _ = net.splitFragment(url);

    var html: []const u8 = undefined;
    page.url = try arena.dupe(u8, requested);
    if (std.mem.startsWith(u8, requested, "about:")) {
        html = home_page;
    } else if (net.fetch(arena, client, page.url)) |response| {
        page.url = response.url;
        const text = try net.decodeText(arena, response.body, response.content_type);
        html = try asHtml(arena, text, response.content_type);
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => html = try std.fmt.allocPrint(arena,
            \\<!doctype html><title>Cannot load page</title><style>body {{ font-family: sans-serif; margin: 3em }}</style>
            \\<h1>Cannot load page</h1><p>{s}<p>{s}<p><small>{s}</small>
        , .{ try escapeHtml(arena, requested), explain(err), @errorName(err) }),
    }

    page.document = try TreeBuilder.parse(arena, html);
    page.title = (try page.document.title(arena)) orelse page.url;
    page.base_url = page.url;
    if (page.document.find(.base)) |base| if (base.attr("href")) |href| {
        page.base_url = net.resolve(arena, page.url, href) catch page.url;
    };
    page.user_agent_sheet = try css_parser.parseStylesheet(arena, if (page.document.quirks) ua_css ++ quirks_css else ua_css);
    try page.loadStylesheets(client);
    return page;
}

fn explain(err: anyerror) []const u8 {
    return switch (err) {
        error.TlsInitializationFailed => "A secure connection could not be set up. The site's certificate may be expired or not trusted.",
        error.UnknownHostName, error.NameServerFailure, error.NoAddressReturned => "The site's address could not be found.",
        error.ConnectionRefused => "The server refused the connection.",
        error.NetworkUnreachable, error.NetworkDown, error.HostUnreachable => "The network is unreachable.",
        error.Timeout, error.ConnectionTimedOut => "The server took too long to respond.",
        error.TooManyHttpRedirects => "The site redirects too many times.",
        error.FileNotFound => "There is no such file.",
        error.IsDir => "This is a folder, not a file.",
        error.UnsupportedScheme, error.InvalidUrl => "This kind of address is not supported.",
        else => "Something went wrong while loading.",
    };
}

pub fn deinit(page: *Page) void {
    const gpa = page.gpa;
    page.layout_arena.deinit();
    page.arena.deinit();
    gpa.destroy(page);
}

/// Wraps plain text so that the rest of the pipeline sees only HTML.
fn asHtml(arena: Allocator, text: []const u8, content_type: []const u8) Allocator.Error![]const u8 {
    const kind = std.mem.trim(u8, content_type[0 .. std.mem.findScalar(u8, content_type, ';') orelse content_type.len], " ");
    if (kind.len == 0 or std.ascii.findIgnoreCase(kind, "html") != null) return text;
    const readable = std.ascii.startsWithIgnoreCase(kind, "text/") or
        std.ascii.findIgnoreCase(kind, "json") != null or std.ascii.findIgnoreCase(kind, "xml") != null or
        std.ascii.findIgnoreCase(kind, "javascript") != null;
    if (!readable) return std.fmt.allocPrint(arena, "<!doctype html><p>Files of type <code>{s}</code> cannot be displayed yet.", .{try escapeHtml(arena, kind)});
    return std.fmt.allocPrint(arena, "<!doctype html><pre style='white-space:pre-wrap'>\n{s}</pre>", .{try escapeHtml(arena, text)});
}

fn escapeHtml(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = try .initCapacity(arena, text.len);
    for (text) |c| switch (c) {
        '&' => try out.appendSlice(arena, "&amp;"),
        '<' => try out.appendSlice(arena, "&lt;"),
        else => try out.append(arena, c),
    };
    return out.items;
}

const PendingSheet = struct {
    /// Null until loaded, or if loading failed.
    text: ?[]const u8 = null,
    media: []const u8,
};

/// Gathers `<style>` and `<link rel=stylesheet>` in document order, fetching
/// linked sheets concurrently.
fn loadStylesheets(page: *Page, client: *std.http.Client) error{ OutOfMemory, Canceled }!void {
    const io = client.io;
    const arena = page.arena.allocator();
    var pending: std.ArrayList(*PendingSheet) = .empty;
    var group: Io.Group = .init;
    defer group.cancel(io);

    var it: ?*dom.Node = page.document.root;
    while (it) |node| : (it = node.following(page.document.root)) {
        const is_link = node.isTag(.link) and isStylesheetLink(node);
        if (!is_link and !node.isTag(.style)) continue;
        const sheet = try arena.create(PendingSheet);
        sheet.* = .{ .media = node.attr("media") orelse "" };
        if (is_link) {
            const url = net.resolve(arena, page.base_url, node.attr("href") orelse continue) catch continue;
            if (!net.mayAccess(page.url, url)) continue;
            group.async(io, fetchSheet, .{ arena, client, url, sheet });
        } else {
            var text: std.ArrayList(u8) = .empty;
            try node.appendTextContent(arena, &text);
            sheet.text = text.items;
        }
        try pending.append(arena, sheet);
    }
    try group.await(io);

    var sheets: std.ArrayList(css_parser.Stylesheet) = .empty;
    for (pending.items) |sheet| {
        const text = sheet.text orelse continue;
        const wrapped = if (sheet.media.len == 0) text else try std.fmt.allocPrint(arena, "@media {s} {{ {s} }}", .{ sheet.media, text });
        try sheets.append(arena, try css_parser.parseStylesheet(arena, wrapped));
    }
    page.author_sheets = sheets.items;
}

fn fetchSheet(arena: Allocator, client: *std.http.Client, url: []const u8, sheet: *PendingSheet) Io.Cancelable!void {
    const response = net.fetch(arena, client, url) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return, // A page without one of its style sheets is still usable.
    };
    if (response.status >= 400) return;
    sheet.text = response.body;
}

fn isStylesheetLink(node: *const dom.Node) bool {
    var is_sheet = false;
    var words = std.mem.tokenizeAny(u8, node.attr("rel") orelse return false, " \t\r\n");
    while (words.next()) |w| {
        if (std.ascii.eqlIgnoreCase(w, "stylesheet")) is_sheet = true;
        if (std.ascii.eqlIgnoreCase(w, "alternate")) return false;
    }
    return is_sheet;
}

/// Recomputes styles and layout for a viewport size.
pub fn relayout(page: *Page, lib: *Library, viewport: css.Viewport) Allocator.Error!void {
    _ = page.layout_arena.reset(.retain_capacity);
    const arena = page.layout_arena.allocator();
    const styles = try css.computeStyles(arena, &page.document, .{
        .user_agent = &page.user_agent_sheet,
        .author = page.author_sheets,
    }, viewport);
    page.tree = try layout.layoutDocument(arena, lib, &page.document, &styles, viewport.width);
}

/// Absolute URL of the link containing `node`, if there is one.
pub fn linkAt(page: *Page, arena: Allocator, node: *const dom.Node) Allocator.Error!?[]const u8 {
    var it: ?*const dom.Node = node;
    while (it) |n| : (it = n.parent) {
        if (!n.isTag(.a) and !n.isTag(.area)) continue;
        const href = n.attr("href") orelse continue;
        return net.resolve(arena, page.base_url, href) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => null,
        };
    }
    return null;
}
