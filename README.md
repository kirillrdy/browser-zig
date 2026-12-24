# browser

A web browser written from scratch in Zig, using nothing but the standard library: no libc, no
windowing toolkit, no font or parsing libraries. Needs Linux, a Wayland compositor and Zig 0.17.1.

    zig build run -Doptimize=safe -- https://example.com
    zig build test
    zig build run -- --screenshot page.png testdata/features.html

`--screenshot` renders the whole page, 1000 pixels wide, to a PNG instead of opening a window.

## How a page gets on screen

| Stage | Code |
| --- | --- |
| Load over HTTP(S) or from disk, convert to UTF-8 | `net.zig`, `Page.zig` |
| Tokenize HTML and build the document tree | `html/`, `dom.zig` |
| Parse style sheets, match selectors, cascade | `css/` |
| Build boxes, break lines, assign positions | `layout.zig` |
| Decode PNG and SVG images | `Image.zig`, `image/` |
| Parse fonts, fit glyphs to the pixel grid | `font/` |
| Turn strokes into shapes, and shapes into antialiased masks | `Path.zig`, `Stroker.zig`, `EdgeClipper.zig`, `Rasterizer.zig` |
| Draw backgrounds, borders, images and text | `paint.zig`, `Canvas.zig` |
| Window and input over the Wayland socket | `wayland.zig`, `keys.zig` |
| Toolbar, history, scrolling, links | `Browser.zig` |

Pages load on a background task; everything else runs on the main thread. Each page owns an arena for
its document and another for styles and layout, which is reset on every relayout.

## Matching Chromium

Pages should look exactly like in Chromium on Linux, which `tools/pixels.zig` checks by comparing
screenshots:

    zig build
    zig-out/bin/pixels diff ours.png chromium.png difference.png

To get there, some parts are ports: `font/AutoHinter.zig` of FreeType's auto-hinter, and
`Rasterizer.zig`, `EdgeClipper.zig` and `Stroker.zig` of code in Skia. Their licenses are noted in
those files. Text on an ordinary page depends on the installed fonts.

## Not there yet

- JavaScript (planned as our own engine)
- JPEG, WebP, GIF and AVIF images; gradients, text and round caps or joins in SVG
- Images that only become visible after resizing the window: reload to fetch them
- Tables, and positioning: laid out as part of the normal flow
- Form input and submission, text selection, clipboard, tabs, cookies, cache
- OpenType fonts with `CFF` outlines (`CFF2` works), stroke hints in `CFF2`, complex scripts, right-to-left text
- Keyboard layouts other than US
