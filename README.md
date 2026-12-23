# browser

A web browser written from scratch in Zig, using nothing but the standard library: no libc, no
windowing toolkit, no font or parsing libraries. Needs Linux, a Wayland compositor and Zig 0.17.1.

    zig build run -Doptimize=safe -- https://example.com
    zig build test
    zig build run -- --screenshot page.png --full testdata/features.html

`--help` lists all options.

## How a page gets on screen

| Stage | Code |
| --- | --- |
| Load over HTTP(S) or from disk, convert to UTF-8 | `net.zig`, `Page.zig` |
| Tokenize HTML and build the document tree | `html/`, `dom.zig` |
| Parse style sheets, match selectors, cascade | `css/` |
| Build boxes, break lines, assign positions | `layout.zig` |
| Parse fonts, rasterize glyphs | `font/` |
| Draw backgrounds, borders and text | `paint.zig`, `Canvas.zig` |
| Window and input over the Wayland socket | `wayland.zig`, `keys.zig` |
| Toolbar, history, scrolling, links | `Browser.zig` |

Pages load on a background task; everything else runs on the main thread. Each page owns an arena for
its document and another for styles and layout, which is reset on every relayout.

## Not there yet

- JavaScript (planned as our own engine)
- Images
- Tables, flexbox, grid, floats and positioning: laid out as plain stacked blocks
- Form input and submission, text selection, clipboard, tabs, cookies, cache
- CFF/OpenType fonts (so no CJK with Noto), complex scripts, right-to-left text
- Keyboard layouts other than US
