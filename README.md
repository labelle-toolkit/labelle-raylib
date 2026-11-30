# labelle-raylib

The **raylib** rendering backend for the [labelle](https://github.com/labelle-toolkit) 2D engine, as an **out-of-tree pluggable backend** (labelle-assembler#386).

Loop-style. Desktop (raylib-zig) + WASM (emscripten). Desktop gamepad via the shared windowless-SDL source (`labelle-sdl-gamepad`); desktop-Linux routes through labelle-core's udev/evdev source. Audio via raylib's device + the shared `labelle-audio-decode`.

## Use it
```zig
.backend = .raylib,
.backend_package = .{ .name = "raylib", .repo = "github.com/labelle-toolkit/labelle-raylib", .version = "0.4.0" },
```
(With the default-flip, `.backend = .raylib` resolves here automatically.)

Requires **Zig 0.17.1** from v0.4.0 on (raylib-zig 6.2.0, labelle-core 3.x). The Zig 0.16 line (v0.3.x) is kept on the `zig-0.16` branch.

## Layout
- `src/` — the four backend modules (gfx/window/input/audio) + `slot_alloc.zig`
- `backend.manifest.zon` + `build_fragments/` — drive the assembler's manifest-splice codegen (desktop; WASM uses the assembler's enum path)
- `templates/desktop.txt` — the generated run-loop

## Build
```sh
zig build test   # slot-allocator + host tests (Linux; raylib-zig's xcode-frameworks dep doesn't fetch on macOS runners)
```
