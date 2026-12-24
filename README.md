# browser

A web browser written from scratch in Zig, using nothing but the standard library: no libc, no
windowing toolkit, no font or parsing libraries, and its own JavaScript engine. Needs Linux, a Wayland
compositor and Zig 0.17.1.

    zig build run -Doptimize=safe -- https://example.com
    zig build test
    zig build run -- --screenshot page.png testdata/features.html

`--screenshot` renders the whole page, 1000 pixels wide, to a PNG instead of opening a window.

## How a page gets on screen

| Stage | Code |
| --- | --- |
| Load over HTTP(S) or from disk, convert to UTF-8 | `net.zig`, `web/loading.zig` |
| Tokenize HTML and build the document tree | `html/`, `dom.zig` |
| Compile and run JavaScript | `js/` |
| Validate, compile and run WebAssembly | `wasm/` |
| Connect scripts to the page: DOM, events, timers, fetch, canvas | `web/` |
| Parse style sheets, match selectors, cascade | `css/` |
| Build boxes, break lines, assign positions | `layout.zig`, `layout/` |
| Decode PNG, JPEG and SVG images | `Image.zig`, `image/` |
| Read WebM, decode VP9 and Opus, keep picture and sound in time | `media/`, `web/media.zig` |
| Parse fonts, fit glyphs to the pixel grid | `font/` |
| Turn strokes into shapes, and shapes into antialiased masks | `Path.zig`, `Stroker.zig`, `EdgeClipper.zig`, `Rasterizer.zig` |
| Draw backgrounds, borders, images and text | `paint.zig`, `Canvas.zig` |
| Window and input over the Wayland socket | `wayland.zig`, `keys.zig` |
| Sound over the PulseAudio socket, which PipeWire has too | `media/PulseAudio.zig` |
| Mouse and keyboard to DOM events and their default actions | `web/input.zig` |
| Toolbar, history, scrolling | `Browser.zig` |

Requests and the decoding of video and audio run on background tasks; everything else runs on the
main thread, in `Engine.turn`: finished loads, queued tasks, timers, then at most 60 times a second
animation frames, styles and layout. Styles are only recomputed for elements a change can affect,
and boxes whose contents did not change keep their layout.

The JavaScript engine compiles to register bytecode and interprets it; there is no JIT. Values are
NaN-boxed, objects have shapes with inline caches, and the garbage collector is mark and sweep.

WebAssembly is validated and turned into register instructions in one pass, then interpreted. It covers
version 2.0 without SIMD, enough for the documentation that `zig std` serves.

## Speedometer

[Speedometer 3.1](https://browserbench.org/Speedometer3.1/) runs all its 20 default suites. Build with
optimizations for a sensible score:

    zig build run -Doptimize=fast -- https://browserbench.org/Speedometer3.1/

## Matching Chromium

Pages should look exactly like in Chromium on Linux, which `tools/pixels.zig` checks by comparing
screenshots:

    zig build
    zig-out/bin/pixels diff ours.png chromium.png difference.png

To get there, some parts are ports: `font/AutoHinter.zig` of FreeType's auto-hinter, and
`Rasterizer.zig`, `EdgeClipper.zig` and `Stroker.zig` of code in Skia. Their licenses are noted in
those files. Text on an ordinary page depends on the installed fonts.

## Not there yet

- In JavaScript: a JIT, `Intl` beyond basic English formatting, and about 2.6% of the test262 tests that apply
- In WebAssembly: SIMD, threads, 64-bit and multiple memories, exceptions, garbage collection, tail calls
- Multi-column layout
- WebP, GIF and AVIF images; WebGL, workers and web sockets
- Audio and video other than 8-bit VP9 and Opus in WebM, the controls of media elements, `MediaSource` in sequence mode
- YouTube past about the first minute of a video: its servers do not trust this browser and stop sending, and the player gives up
- The system clipboard (copy and paste work inside the browser), tabs, sending cookies, a cache on disk
- OpenType fonts with `CFF` outlines (`CFF2` works), stroke hints in `CFF2`, complex scripts, right-to-left text
- Keyboard layouts other than US
