# browser

A web browser written from scratch in Zig. Zero dependencies, not even libc: the HTML, CSS, layout, text,
JavaScript, WebAssembly, image, video and audio code is all here, on top of Zig's standard library.

https://github.com/user-attachments/assets/757d10eb-ad2d-40d6-bd7e-db2e60be7b12

    zig build run -Doptimize=safe -- https://ziglang.org

Needs Linux, a Wayland compositor and Zig 0.17.1.

## Small and quick to build

| | |
| --- | --- |
| Compile the whole browser | 3.1 s (debug build, clean cache, Core i7-13700K) |
| Binary | 3.5 MB, one static file (`-Doptimize=small`) |
| Memory | 121 MB with a long Wikipedia article open (`-Doptimize=fast`) |

Optimized builds take minutes rather than seconds.

## What it runs

- **[ziglang.org](https://ziglang.org/)**, with 1,712 of 3.9 million pixels different from Chromium
- **[Speedometer 3.1](https://browserbench.org/Speedometer3.1/)**, all 20 default suites, scoring 11.7 without a JIT (`-Doptimize=fast`)
- **WebAssembly**, enough for the documentation that `zig std` serves
- **YouTube**, decoding VP9 and Opus itself, for about the first minute of a video: after that its servers stop sending
- **Signing in** to sites that use forms and cookies, but not to Google, which refuses this browser

## Testing

    zig build test

Pages should look exactly like in Chromium on Linux. To compare, take a screenshot of the whole page, 1000
pixels wide, and check it against one from Chromium:

    zig build run -- --screenshot ours.png https://ziglang.org

## Not there yet

- Tabs, a disk cache, keyboard layouts other than US
- A JavaScript JIT, most of `Intl`, WebAssembly SIMD and threads
- Shared workers, web sockets, multi-column layout
- WebP and AVIF images, moving GIFs, fullscreen video, and video or audio other than 8-bit VP9, progressive 8-bit H.264,
  Opus and AAC-LC in WebM or MP4
- Complex scripts, right-to-left text, ligatures and `CFF` fonts

## Credits

`brotli_dictionary.bin` is the standard dictionary from Google's Brotli (MIT license).
`font/AutoHinter.zig` is a port of FreeType's auto-hinter, and `Rasterizer.zig`, `EdgeClipper.zig` and
`Stroker.zig` are ports of code in Skia. The tables in `media/h264` come from OpenH264, and those in `media/aac` from
VisualOn's AAC encoder. `net/Tls.zig` is the TLS client of Zig's standard library, changed to negotiate HTTP/2. Their
licenses are noted in those files.
