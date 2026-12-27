const std = @import("std");
const Canvas = @import("../Canvas.zig");
const Harness = @import("test.zig").Harness;
const Painter = @import("../paint.zig").Painter;

const gpa = std.testing.allocator;

const head =
    \\<!doctype html><style>body{margin:0;font:16px/20px sans-serif}.m{width:340px;column-gap:20px}.m div,.m p{margin:0}i{display:block;height:30px}</style>
    \\<script>const R=e=>[...e.getClientRects()].map(r=>[r.x,r.y,r.width,r.height].map(Math.round).join()).join(' ');const all=()=>[...document.querySelectorAll('.m i')].map(e=>[e.getBoundingClientRect().x,e.getBoundingClientRect().y].map(Math.round).join()).join(' ');const at=(x,y)=>document.elementFromPoint(x,y).id</script>
;

const Case = struct { []const u8, []const u8, []const u8 };

fn check(cases: []const Case) !void {
    const h = try Harness.init();
    defer h.deinit();
    for (cases) |c| {
        const html = try std.mem.concat(gpa, u8, &.{ head, c[0] });
        defer gpa.free(html);
        _ = try h.open(html, 1000, 600);
        errdefer std.debug.print("on {s}\n", .{c[0]});
        try h.expect(c[1], c[2]);
    }
}

fn repeated(comptime text: []const u8, comptime n: usize) *const [n * text.len]u8 {
    const copies: [n][text.len]u8 = @splat(text[0..text.len].*);
    const flat: [n * text.len]u8 = @bitCast(copies);
    return &flat;
}

test "column count and width decide how many columns there are" {
    try check(&.{
        .{ "<div class=m id=m style='column-count:3'><i></i><i></i><i></i><i></i><i></i><i></i></div>", "all()+' '+m.offsetHeight+' '+m.children[0].offsetWidth", "0,0 0,30 120,0 120,30 240,0 240,30 60 100" },
        .{ "<div class=m id=m style='column-width:150px'><i></i><i></i></div>", "all()+' '+m.children[0].offsetWidth", "0,0 180,0 160" },
        .{ "<div class=m id=m style='columns:100px 2'><i></i><i></i></div>", "all()+' '+m.children[0].offsetWidth", "0,0 180,0 160" },
        .{ "<div class=m id=m style='columns:2;column-gap:normal'><i></i><i></i></div>", "all()+' '+m.children[0].offsetWidth", "0,0 178,0 162" },
        .{ "<div class=m id=m style='columns:3;direction:rtl'><i></i><i></i><i></i></div>", "all()", "240,0 120,0 0,0" },
    });
}

test "columns are balanced unless they are filled one after another" {
    try check(&.{
        .{ "<div class=m id=m style='columns:3;height:90px'><i></i><i></i><i></i></div>", "all()+' '+m.offsetHeight", "0,0 120,0 240,0 90" },
        .{ "<div class=m id=m style='columns:3;height:90px;column-fill:auto'><i></i><i></i><i></i><i></i></div>", "all()", "0,0 0,30 0,60 120,0" },
        .{ "<div class=m id=m style='columns:3;max-height:30px'><i></i><i></i><i></i><i></i></div>", "all()+' '+m.offsetHeight+' '+m.scrollWidth", "0,0 120,0 240,0 360,0 30 460" },
        .{ "<div class=m id=m style='columns:2'><i></i><i></i><i></i></div>", "all()+' '+m.offsetHeight", "0,0 0,0 180,15 45" },
    });
}

test "a spanning element divides the columns" {
    try check(&.{
        .{ "<div class=m id=m style='columns:2'><i></i><i></i><h3 id=s style='column-span:all;margin:0;height:25px'></h3><i></i><i></i><i></i><i></i></div>", "all()+' | '+R(s)+' | '+m.offsetHeight", "0,0 180,0 0,55 0,85 180,55 180,85 | 0,30,340,25 | 115" },
        .{ "<div class=m id=m style='columns:2'><div><i></i><i></i><h3 id=s style='column-span:all;margin:10px 0;height:20px'></h3><i></i></div></div>", "all()+' | '+R(s)+' | '+m.offsetHeight", "0,0 180,0 0,70 | 0,40,340,20 | 85" },
    });
}

test "breaks between columns can be forced and avoided" {
    const lines = "a<br>b<br>c<br>d";
    try check(&.{
        .{ "<div class=m style='columns:3'><i></i><i style='break-before:column'></i><i></i></div>", "all()", "0,0 120,0 240,0" },
        .{ "<div class=m style='columns:3'><i style='page-break-after:always'></i><i style='-webkit-column-break-after:always'></i><i></i></div>", "all()", "0,0 120,0 240,0" },
        .{ "<div class=m style='columns:3;height:50px;column-fill:auto'><i></i><div id=k style='break-inside:avoid'><i></i></div></div>", "R(k)", "120,0,100,30" },
        .{ "<div class=m style='columns:3;height:70px;column-fill:auto'><i style='break-inside:avoid'></i><i style='break-inside:avoid;break-after:avoid'></i><i style='break-inside:avoid'></i></div>", "all()", "0,0 120,0 120,30" },
        .{ "<div class=m style='columns:3;height:60px;column-fill:auto'><p id=k>" ++ lines ++ "</p></div>", "R(k)", "0,0,100,60 120,0,100,40" },
        .{ "<div class=m style='columns:3;height:60px;column-fill:auto;widows:2'><i style='height:45px'></i><p id=k>" ++ lines ++ "</p></div>", "R(k)", "120,0,100,60 240,0,100,40" },
        .{ "<div class=m style='columns:3;height:50px;column-fill:auto'><i></i><i style='margin-top:40px'></i></div>", "all()", "0,0 120,0" },
    });
}

test "a box divided between columns has a rectangle in each" {
    const page = "<div class=m style='columns:3;height:50px;column-fill:auto'><i id=a></i><div id=k style='height:80px;background:red'></div><i id=z></i></div>";
    try check(&.{
        .{ page, "R(k)", "0,30,100,20 120,0,100,50 240,0,100,10" },
        .{ page, "const b=k.getBoundingClientRect();[b.x,b.y,b.width,b.height,k.offsetLeft,k.offsetTop,k.offsetWidth,k.offsetHeight].map(Math.round).join()", "0,0,340,50,0,30,340,50" },
        .{ page, "[at(50,10),at(50,40),at(150,10),at(150,45),at(290,5),at(290,20)].join()", "a,k,k,k,k,z" },
        .{ "<div class=m style='columns:3;height:40px;column-fill:auto'><p id=k>a<br>b<br>c<br>d</p></div>", "const r=document.createRange();r.setStart(k.childNodes[4],0);r.setEnd(k.childNodes[4],1);const b=r.getBoundingClientRect();[b.x,b.y<20,document.elementFromPoint(b.x+2,b.y+5).id].join()", "120,true,k" },
        .{ "<div class=m style='columns:2;height:50px;column-fill:auto'><i></i><i style='position:relative'><b id=k style='position:absolute;left:5px;top:7px;width:10px;height:10px'></b></i></div>", "R(k)", "5,37,10,10" },
    });
}

test "column rules and divided backgrounds are painted" {
    const h = try Harness.init();
    defer h.deinit();
    const page = try h.open(head ++ "<div class=m style='columns:3;height:50px;column-fill:auto;column-rule:4px solid lime'><i></i><div style='height:80px;background:red'></div></div>", 400, 100);
    var pixels: [400 * 100]u32 = undefined;
    var canvas: Canvas = .init(&pixels, 400, 100);
    var painter: Painter = .{ .canvas = &canvas, .lib = h.lib, .scale = 1 };
    try painter.document(page.tree);
    const Spot = struct { usize, usize, u24 };
    for ([_]Spot{
        .{ 50, 15, 0xffffff },  .{ 50, 40, 0xff0000 },  .{ 50, 60, 0xffffff },
        .{ 170, 5, 0xff0000 },  .{ 170, 45, 0xff0000 }, .{ 290, 5, 0xff0000 },
        .{ 290, 15, 0xffffff }, .{ 110, 25, 0x00ff00 }, .{ 230, 25, 0x00ff00 },
        .{ 104, 25, 0xffffff }, .{ 110, 60, 0xffffff },
    }) |s| {
        errdefer std.debug.print("at {d},{d}\n", .{ s[0], s[1] });
        try std.testing.expectEqual(s[2], @as(u24, @truncate(pixels[s[1] * 400 + s[0]])));
    }
}

test "hostile columns are laid out in bounded time" {
    const h = try Harness.init();
    defer h.deinit();
    const words = comptime repeated("word ", 3000);
    for ([_][]const u8{
        "<div style='column-count:1000000;height:1px'>" ++ words ++ "</div>",
        "<div style='column-width:0.001px;column-gap:0;column-rule:1px dashed'>" ++ words ++ "</div>",
        comptime repeated("<div style='columns:2'>", 100) ++ "a b c d e f",
        "<div style='columns:2;height:10px'><div style='height:1e30px'>x</div></div>",
        "<div style='columns:3;height:0'><p style='break-inside:avoid;orphans:1000000000;widows:1000000000'>" ++ words ++ "</p></div>",
    }) |html| {
        _ = try h.open(html, 1000, 600);
        try h.expect("document.body.getClientRects().length", "1");
    }
}

test "text that does not wrap moves to the next line as a whole" {
    try check(&.{
        .{ "<div style='width:100px'>aaaa bbbb <span id=k style='white-space:nowrap'>cccc dddd</span></div>", "R(k).split(',').slice(0,2).join()", "0,21" },
    });
}
