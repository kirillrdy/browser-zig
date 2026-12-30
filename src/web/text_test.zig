const std = @import("std");
const platform = @import("../platform.zig");
const Library = @import("../font/Library.zig");
const keys = @import("../keys.zig");
const geometry = @import("geometry.zig");
const Harness = @import("test.zig").Harness;

const gpa = std.testing.allocator;
const io = platform.testing_io;

fn openWith(h: *Harness, file: []const u8, html: []const u8) !void {
    const data = try std.Io.Dir.cwd().readFileAlloc(io, file, gpa, .limited(1 << 20));
    defer gpa.free(data);
    const encoder = std.base64.standard.Encoder;
    const packed_data = try gpa.alloc(u8, encoder.calcSize(data.len));
    defer gpa.free(packed_data);
    const whole = try std.mem.concat(gpa, u8, &.{ "<!doctype html><style>@font-face { font-family: T; src: url(data:font/ttf;base64,", encoder.encode(packed_data, data), ") } body { margin: 0; font: 100px/1 T }</style>", html });
    defer gpa.free(whole);
    _ = try h.open(whole, 1000, 800);
    _ = try h.eval("var done = 0; document.body.offsetWidth; document.fonts.ready.then(() => { done = 1; })");
    try h.waitFor("done ? 'done' : ''");
}

fn inkOf(face: *Library.Face, glyph: u16) ![4]f32 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const path = (try Library.outline(arena.allocator(), face, glyph, 100)).?;
    var out: [4]f32 = .{ 1e9, 1e9, -1e9, -1e9 };
    for (path.points.items) |p| out = .{ @min(out[0], p[0]), @min(out[1], p[1]), @max(out[2], p[0]), @max(out[3], p[1]) };
    return out;
}

test "bold and italic are made up when a font lacks them" {
    const h = try Harness.init();
    defer h.deinit();
    try openWith(h, "testdata/fonts/outlines.otf", "<b>A</b><b style='font-synthesis: style'>A</b><i style='font-synthesis-style: none'>A</i>");
    const fonts = &h.engine.pages.items[h.engine.pages.items.len - 1].fonts;
    var request: Library.Request = .{ .families = "T", .weight = 400, .italic = false };
    const plain = (try fonts.select(request)).face;
    try std.testing.expectEqual([4]f32{ 5, -70, 45, 0 }, try inkOf(plain, 2));
    request.weight = 500;
    try std.testing.expectEqual(plain, (try fonts.select(request)).face);
    request.weight = 600;
    const bold = try inkOf((try fonts.select(request)).face, 2);
    try std.testing.expectApproxEqAbs(1.5625, bold[3], 0.01);
    try std.testing.expect(bold[0] < 3 and bold[1] < -71.5 and bold[2] > 47);
    request.allowed.weight = false;
    request.italic = true;
    try std.testing.expectEqual([4]f32{ 5, -70, 45, 0 }, try inkOf(plain, 2));
    try std.testing.expectEqual(40, (try inkOf((try fonts.select(request)).face, 3))[2] - 0.25);
    request.allowed.style = false;
    try std.testing.expectEqual(plain, (try fonts.select(request)).face);
    try h.expect("[...document.querySelectorAll('b, i')].map((e) => { const s = getComputedStyle(e); return s.fontSynthesisWeight + ' ' + s.fontSynthesisStyle; }).join()", "auto auto,none auto,auto none");
}

const shapes = "testdata/fonts/shapes.ttf";

test "ligatures, kerning and marks, and the properties that change them" {
    const h = try Harness.init();
    defer h.deinit();
    try openWith(h, shapes,
        \\<span>fi</span><span>ab</span><span>a&#x301;</span>
        \\<span style="font-variant-ligatures: none">fi</span><span style="letter-spacing: 10px">fi</span>
        \\<span style="letter-spacing: 10px; font-variant-ligatures: common-ligatures">fi</span>
        \\<span style="font-feature-settings: 'liga' 0">fi</span><span lang="tr">fi</span>
        \\<span style="font-kerning: none">ab</span><span style="font-variant: small-caps">a</span>
        \\<span style="font: small-caps 100px T">a</span><span style="text-rendering: optimizeSpeed">fi</span>
    );
    try h.expect("[...document.querySelectorAll('span')].map((e) => Math.round(e.getBoundingClientRect().width)).join()", "40,100,50,50,70,50,50,75,110,45,45,50");
    _ = try h.eval("document.querySelectorAll('span')[7].lang = 'en'");
    try h.expect("Math.round(document.querySelectorAll('span')[7].getBoundingClientRect().width)", "40");
    try h.expect("const s = getComputedStyle(document.querySelectorAll('span')[9]); [s.fontVariant, s.fontVariantCaps, s.fontKerning, s.fontFeatureSettings].join()", "small-caps,small-caps,auto,normal");
}

test "carets, ranges and hits inside a ligature" {
    const h = try Harness.init();
    defer h.deinit();
    try openWith(h, shapes, "<span id=t>afia</span>");
    try h.expect(
        \\const node = t.firstChild, r = document.createRange();
        \\const at = (a, b) => { r.setStart(node, a); r.setEnd(node, b); const q = r.getBoundingClientRect(); return Math.round(q.left) + ":" + Math.round(q.width); };
        \\[at(0, 1), at(1, 2), at(2, 3), at(1, 3), at(3, 4), at(2, 2)].join()
    , "0:50,50:20,70:20,50:40,90:50,70:0");
    const page = h.engine.pages.items[h.engine.pages.items.len - 1];
    for ([_]f32{ 20, 30, 55, 65, 75, 95, 120, 400 }, [_]u32{ 0, 1, 1, 2, 2, 3, 4, 4 }) |x, offset| {
        const point = (try geometry.pointAt(page, x, 50)).?;
        try std.testing.expectEqual(offset, point.offset);
    }
}

const lefts =
    \\const at = (e, a, b) => { const r = document.createRange(); r.setStart(e.firstChild, a); r.setEnd(e.firstChild, b); const q = r.getBoundingClientRect(); return Math.round(q.left) + ":" + Math.round(q.width); };
    \\const box = (e) => { const q = e.getBoundingClientRect(); return Math.round(q.left) + ":" + Math.round(q.width); };
;

test "mixed directions are put in visual order" {
    const h = try Harness.init();
    defer h.deinit();
    try openWith(h, shapes,
        \\<div id=a>a&#x5D0;&#x5D1;b</div><div id=b dir=rtl>a&#x5D0;&#x5D1;b</div>
        \\<div id=c>&#x5D0;<span id=s style="padding-left: 7px; padding-right: 3px">&#x5D1;</span></div>
        \\<div id=d dir=auto>&#x5D1;a</div><div>a<bdi id=e>&#x5D1;</bdi>1</div>
        \\<bdo dir=rtl id=f>ab</bdo><div id=g dir=rtl style="text-indent: 20px; width: 300px">&#x5D0;</div>
    );
    _ = try h.eval(lefts);
    try h.expect("[at(a, 0, 1), at(a, 1, 2), at(a, 2, 3), at(a, 3, 4), at(a, 1, 1), at(a, 3, 3)].join()", "0:50,90:70,50:40,160:60,50:0,160:0");
    try h.expect("[at(b, 0, 1), at(b, 1, 2), at(b, 2, 3), at(b, 3, 4)].join()", "950:50,880:70,840:40,780:60");
    try h.expect("[at(c, 0, 1), at(s, 0, 1), box(s)].join()", "50:70,7:40,0:50");
    try h.expect("[at(d, 0, 1), at(d, 1, 2), at(e, 0, 1), at(f, 0, 1), at(f, 1, 2), at(g, 0, 1)].join()", "960:40,910:50,50:40,60:50,0:60,210:70");
    try h.expect("d.firstChild.data = 'a\\u05D1'; [getComputedStyle(d).direction, at(d, 0, 1)].join()", "ltr,0:50");
    try h.expect("b.removeAttribute('dir'); [getComputedStyle(b).direction, at(b, 0, 1)].join()", "ltr,0:50");
}

test "boxes follow the direction of their container" {
    const h = try Harness.init();
    defer h.deinit();
    try openWith(h, shapes,
        \\<style>.w { width: 300px; direction: rtl } .i { width: 50px; height: 10px } td { padding: 0 }</style>
        \\<div class=w><div class=i></div><div class=i style="margin-inline-start: 10px"></div><div class=i style="margin: 0 auto"></div></div>
        \\<div class=w style="display: flex"><div class=i style="margin-left: 5px"></div><div class=i></div></div>
        \\<div class=w style="display: flex; flex-direction: column"><div class=i></div></div>
        \\<div class=w style="display: grid; grid-template-columns: 100px 80px"><div class=i></div><div class=i style="justify-self: end"></div></div>
        \\<table class=w cellspacing=0 style="border-spacing: 0"><tr><td class=i></td><td class=i style="width: 250px"></td></table>
        \\<div class=w style="position: relative"><div class=i style="position: absolute"></div><div class=i style="position: absolute; left: 0; right: 20px"></div></div>
        \\<div class=w><div class=i style="float: inline-start"></div></div><ul class=w><li></ul>
    );
    _ = try h.eval(lefts);
    try h.expect("[...document.querySelectorAll('.i, li')].map(box).join()", "250:50,240:50,125:50,250:50,195:50,250:50,250:50,120:50,250:50,0:250,250:50,230:50,250:50,0:300");
}

test "arrow keys move the way they point" {
    const h = try Harness.init();
    defer h.deinit();
    try openWith(h, shapes, "<input id=i value='a&#x5D0;&#x5D1;b'><div id=e contenteditable>a&#x5D0;&#x5D1;b</div>");
    _ = try h.eval("i.focus(); i.setSelectionRange(0, 0); var seen = [];");
    for (0..5) |_| {
        _ = try h.eval("seen.push(i.selectionStart)");
        try h.key(keys.right);
    }
    try h.expect("seen.join()", "0,1,2,3,4");
    try h.key(keys.left);
    try h.key(keys.left);
    try h.expect("i.selectionStart + ''", "2");
    _ = try h.eval("seen = []; e.focus(); getSelection().collapse(e.firstChild, 0)");
    for (0..5) |_| {
        _ = try h.eval("seen.push(getSelection().focusOffset)");
        try h.key(keys.right);
    }
    try h.expect("seen.join()", "0,1,2,3,4");
}

test "arrow keys turn round in right-to-left blocks" {
    const h = try Harness.init();
    defer h.deinit();
    try openWith(h, shapes, "<input id=i dir=rtl value='a&#x5D0;b'>");
    _ = try h.eval("i.focus(); i.setSelectionRange(1, 1)");
    try h.key(keys.left);
    try h.expect("i.selectionStart + ''", "2");
    try h.key(keys.right);
    try h.key(keys.right);
    try h.expect("i.selectionStart + ''", "0");
}

test "Arabic letters join, also across elements, and Devanagari is reordered" {
    const h = try Harness.init();
    defer h.deinit();
    try openWith(h, shapes,
        \\<span id=a>&#x628;&#x628;&#x628;</span><br><span id=b>&#x628;</span><i id=c style="font-style: normal">&#x628;</i><br>
        \\<span id=d style="letter-spacing: 10px">&#x628;&#x628; &#x628;</span><br><span id=e>&#x915;&#x94D;&#x937;&#x93F;</span>
    );
    _ = try h.eval(lefts);
    try h.expect("[box(a), at(a, 0, 1), at(a, 2, 3), box(b), at(b, 0, 1), box(c), box(d), box(e)].join()", "0:122,92:30,0:61,61:30,61:30,0:61,0:186,0:105");
}
