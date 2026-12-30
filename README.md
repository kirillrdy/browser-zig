# browser

A web browser written from scratch in Zig. Zero dependencies, on Linux not even libc: the HTML, CSS, layout, text,
JavaScript, WebAssembly, image, video and audio code is all here, on top of Zig's standard library.

https://github.com/user-attachments/assets/757d10eb-ad2d-40d6-bd7e-db2e60be7b12

    zig build run -Doptimize=safe -- https://ziglang.org

Needs Zig 0.17.1, and Linux with a Wayland compositor, macOS or Windows. On macOS there is no sound, no JIT and no
colour emoji yet, and the command key works like the control key. On Windows there is no sound yet.

## Small and quick to build

| | |
| --- | --- |
| Compile the whole browser | 3.1 s (debug build, clean cache, Core i7-13700K) |
| Binary | 3.5 MB, one static file (`-Doptimize=small`) |
| Memory | 121 MB with a long Wikipedia article open (`-Doptimize=fast`) |

Optimized builds take minutes rather than seconds.

## What it runs

- **[ziglang.org](https://ziglang.org/)**, with 1,712 of 3.9 million pixels different from Chromium
- **[Speedometer 3.1](https://browserbench.org/Speedometer3.1/)**, all 20 default suites, scoring 25.2 (`-Doptimize=fast`)
- **WebAssembly**, enough for the documentation that `zig std` serves
- **YouTube**, decoding VP9 and Opus itself, for about the first minute of a video: after that its servers stop sending
- **Web workers**, each on its own thread, such as the ones that check code in [Monaco](https://microsoft.github.io/monaco-editor/)
- **Signing in** to sites that use forms and cookies, but not to Google, which refuses this browser
- **Keeping data** across restarts: cookies, local storage, IndexedDB, caches, service workers and an HTTP cache.
  `--profile FOLDER` keeps them elsewhere; `--screenshot` keeps nothing without it
- **Tabs**, with the shortcuts of other browsers. Several addresses on the command line open several tabs. All tabs
  share one thread, so a busy page can hold up the others. `Ctrl+Shift+Delete` clears the data of the current site

## Testing

    zig build test

Pages should look exactly like in Chromium on Linux. To compare, take a screenshot of the whole page, 1000
pixels wide, and check it against one from Chromium:

    zig build run -- --screenshot ours.png https://ziglang.org

## Not there yet

- Keyboard layouts other than US, moving tabs by dragging, writing into a window from `window.open` with `document.write`
- An optimising JavaScript compiler, most of `Intl`, WebAssembly SIMD and threads
- Shared workers, memory shared between workers (`SharedArrayBuffer`, `Atomics`)
- In multi-column layout, some of the finer rules for where a column breaks, and scrolling sideways to a column that overflows
- `::part()`, `round()` in CSS, and `TextDecoder` for Chinese, Japanese and Korean encodings
- Moving or layered AVIF images, colour profiles, HDR, fullscreen video, and video or audio other than 8-bit VP9, progressive 8-bit H.264,
  Opus and AAC-LC in WebM or MP4
- Line breaking inside Thai, Lao, Khmer and Myanmar text, vertical text, justified text

## Credits

`brotli_dictionary.bin` is the standard dictionary from Google's Brotli (MIT license).
The WebP decoder in `image/webp` is a port of libwebp (BSD license), and `font/AutoHinter.zig` of FreeType's auto-hinter.
`Rasterizer.zig` and `Stroker.zig` are ports of code in Skia. The tables in `media/h264` come from
OpenH264, and those in `media/aac` from VisualOn's AAC encoder. Most of `media/av1` is ported from dav1d, and
`image/avif_color.zig` follows libyuv. `net/Tls.zig` is the TLS client of Zig's standard
library, changed to negotiate HTTP/2. Their licenses are noted in those files.
`font/shape` is a port of HarfBuzz's OpenType shaper, and its tables and `layout/bidi.zig` use the Unicode Character
Database (Unicode License V3).
