//! raylib backend build hook (manifest-v2, epic labelle-assembler#461, Phase A
//! cutover) — the DEDICATED hook file the v2 manifest points at via
//! `.build_hook = "backend.hook.zig"`. It is NOT raylib's own `build.zig`: that
//! file re-exports `pub const emsdk = @import("raylib-zig").emsdk;` at top level,
//! and `"raylib-zig"` is a name resolvable only inside the labelle_raylib package
//! build context — absent from the generated ROOT package the assembler imports
//! the hook into. So the hook makes NO package-local import assumptions: it may
//! `@import("std")` (and `@import("builtin")`) and take everything else through the
//! hook context.
//!
//! ## Scope — raylib is DESKTOP + WASM; only WASM is hook-bearing
//!
//! DESKTOP has no residual: it is fully declarative (the raylib artifact + the
//! per-OS OpenGL system-lib/framework switch are emitted by the assembler from the
//! manifest) and `.target = .native` resolves without a hook, so the assembler
//! never invokes this hook on a desktop build. raylib ships NO android/ios
//! templates, so this hook has NO `resolve_target` (no `.resolved` platform).
//!
//! WASM is the emcc residual. Its target is the STATIC `.triple`
//! "wasm32-emscripten" (resolved directly in the generated build.zig), so there is
//! no `resolve_target`. Its `post_wire` .wasm arm supplies the Emscripten `emcc`
//! link step (the v1 enum `.link_raylib_wasm`) plus the `wasm_footer` install/run
//! wiring. The enum path reaches emcc via `@import("labelle_raylib").emsdk.emccStep`
//! — but the hook is std-only and CANNOT import the provider package, so the link
//! step is reconstructed here (`emLinkStep` below) from ONLY `std.Build` + the
//! emsdk dependency, which the hook resolves via `b.dependency("emsdk", .{})`. That
//! call is why the manifest declares `.platforms.wasm.root_build_deps = emsdk` and
//! the assembler emits emsdk into the generated `build.zig.zon` (RootBuildDep).
//! Because `post_wire` returns `void` it also owns the install/run wiring (the enum
//! `emcc_step` local cannot escape a void hook back to the build fn), so the v2
//! wasm path does NOT emit the `.wasm_footer`/packager `.web` block.
//!
//! The generated v2 build.zig `@import`s this file (as a sibling
//! `backend_build_hook.zig`) and calls `post_wire`; that import is how the
//! assembler imports the hook into the generated root package.

const std = @import("std");
const builtin = @import("builtin");

/// Versioned with `manifest_v2.HOOK_ABI_VERSION`; the assembler asserts
/// compatibility before calling. Bumps only on a breaking ctx/ABI change.
pub const HOOK_ABI_VERSION: u8 = 2;

/// The platform the hook is invoked for. raylib supports only desktop + wasm; the
/// mobile arms exist for `HookContext` shape-compatibility with `manifest_v2` and
/// are never reached (raylib declares no android/ios platform entry).
pub const Platform = enum { desktop, ios, android, wasm };

// ── post_wire — runs AFTER generic wiring ──────────────────────────────────

/// `post_wire` context. Every field is valid because `post_wire` runs strictly
/// AFTER `b.dependency` and after the root exe/lib is created. Kept structurally
/// in sync with `manifest_v2.HookContext`.
pub const HookContext = struct {
    manifest_version: u8,
    backend_dep: *std.Build.Dependency,
    root_module: *std.Build.Module,
    root_artifact: *std.Build.Step.Compile,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    platform: Platform,
    ios_sdk_path: ?[]const u8,
    android_target_sdk: ?u32,
};

// ── wasm emcc residual — the emLinkStep reconstruction ──────────────────────
//
// The enum path links wasm via `@import("labelle_raylib").emsdk.emccStep`, which
// re-exports raylib-zig's emsdk helpers. The hook is std-only and cannot import
// the provider package, so the step is reconstructed here from ONLY `std.Build` +
// the emsdk dependency. Like sokol-zig's `emLinkStep` (which is itself pure
// `std.Build` — it locates `emcc` through `emsdk.path(...)` and shells out) this
// locates emcc under the resolved emsdk and shells out with the raylib web
// settings the enum path sets.

/// The C-stack bump the raylib wasm build needs. Emscripten defaults to a 64 KB
/// stack, which the engine's scene-load + atlas-decode path overflows into the
/// WASM `.data` segment (labelle-cli#201 / assembler#100); the enum
/// `.link_raylib_wasm` sets `STACK_SIZE=524288`. Kept a named constant so the
/// residual decision is unit-testable without a live `*std.Build`.
pub const wasm_stack_size_arg = "-sSTACK_SIZE=524288";

/// Allow the WASM heap to grow at runtime (enum `.link_raylib_wasm`
/// `emcc_settings.put("ALLOW_MEMORY_GROWTH", "1")`).
pub const wasm_allow_memory_growth_arg = "-sALLOW_MEMORY_GROWTH=1";

/// raylib's web build uses Emscripten's GLFW3 emulation for windowing/input, and
/// asyncify so the emscripten main-loop callback can yield (enum
/// `emccDefaultFlags(.{ .asyncify = true })`).
pub const wasm_use_glfw_arg = "-sUSE_GLFW=3";
pub const wasm_asyncify_arg = "-sASYNCIFY";

/// Options for `emLinkStep` — the subset of raylib-zig's emcc options the wasm
/// residual sets. Uses only `std.Build`/`std.lang` types so the hook stays
/// provider-import-free.
pub const EmLinkOptions = struct {
    optimize: std.lang.Optimize,
    /// The Zig code compiled to a static lib that emcc links into the module.
    lib_main: *std.Build.Step.Compile,
    /// The raylib C archive (`backend_dep.artifact("raylib")`) — passed to emcc
    /// explicitly, mirroring the enum `emsdk.emccStep(b, raylib_artifact, wasm, …)`.
    lib_backend: *std.Build.Step.Compile,
    /// The emsdk dependency, resolved by the caller via `b.dependency("emsdk", .{})`.
    emsdk: *std.Build.Dependency,
};

/// An external managed emsdk tool, when EMSDK points at a complete installation.
/// The dependency remains the fallback so builds without a managed SDK preserve
/// the existing lazy graph behavior.
const EmToolResolution = union(enum) {
    managed: []const u8,
    dep,
};

/// Pure decision behind `emTool`: prefer an external EMSDK only when the
/// requested tool exists in the managed emsdk layout. Unset, empty, and
/// incomplete environments all retain the dependency fallback.
fn emToolPath(
    allocator: std.mem.Allocator,
    env_emsdk: ?[]const u8,
    tool: []const u8,
    fs: anytype,
) EmToolResolution {
    const root = env_emsdk orelse return .dep;
    if (root.len == 0) return .dep;
    const abs = std.fs.path.join(allocator, &.{ root, "upstream", "emscripten", tool }) catch return .dep;
    if (fs.exists(abs)) return .{ .managed = abs };
    allocator.free(abs);
    return .dep;
}

// ── Configure-time host lookups under Zig 0.17 ─────────────────────────────
//
// `zig build` now caches the result of running build(): the configure cache
// key is the `-D` options and the target. The environment is NOT in it, and
// neither is any file build() looks at unless it is declared
// (`b.dependOnFileMetadata` and friends). The declared forms fail the
// configure with `FileSystemFailure` when the path does not exist, so they
// cannot back an "is it there?" probe, and there is no declaration for an
// environment variable at all. Every lookup below therefore poisons the
// configure cache: build() then runs on each `zig build`, as it did on 0.16,
// instead of replaying a graph decided under another environment. (Same
// design as labelle-bgfx's hook.)

/// An environment variable the configure logic branches on.
fn configureEnv(b: *std.Build, key: []const u8) ?[]const u8 {
    b.graph.poisonCache();
    return b.graph.environ_map.get(key);
}

/// Whether a host path exists, asked at configure time.
fn configurePathExists(b: *std.Build, path: []const u8) bool {
    b.graph.poisonCache();
    return if (std.Io.Dir.cwd().access(b.graph.io, path, .{})) |_| true else |_| false;
}

/// The filesystem `emToolPath` probes in a real build (configure time).
const BuildFs = struct {
    b: *std.Build,
    fn exists(self: @This(), path: []const u8) bool {
        return configurePathExists(self.b, path);
    }
};

/// Path to an emscripten tool (e.g. `emcc`). Prefer a complete externally
/// managed emsdk, then fall back to the resolved emsdk dependency.
fn emTool(b: *std.Build, emsdk: *std.Build.Dependency, tool: []const u8) std.Build.LazyPath {
    const actual_tool = if (builtin.target.os.tag == .windows) b.fmt("{s}.bat", .{tool}) else tool;
    switch (emToolPath(b.allocator, configureEnv(b, "EMSDK"), actual_tool, BuildFs{ .b = b })) {
        .managed => |path| return b.graph.cwdRelativePath(path),
        .dep => return emsdk.path(b.fmt("upstream/emscripten/{s}", .{actual_tool})),
    }
}

/// Reconstruction of raylib-zig's emcc link step using only `std.Build` + the
/// emsdk dependency. Builds the `emcc` shell-out that links `lib_main` + the
/// `raylib` C archive into the `.html`/`.wasm`/`.js` module and installs them
/// under `web/`. Returns the install step so the caller can wire it into
/// `b.getInstallStep()` + the run step.
pub fn emLinkStep(b: *std.Build, options: EmLinkOptions) *std.Build.Step.InstallDir {
    // Pass emcc as a LazyPath argument so the emsdk path resolves at
    // step-execution time, not at build-configuration time (Zig 0.17 has no
    // configure-time `LazyPath.getPath` at all). The step name "emcc" also
    // hides the resolved path in the log.
    const emcc = std.Build.Step.Run.create(b, "emcc");
    emcc.addFileArg2(emTool(b, options.emsdk, "emcc"), .{});
    if (options.optimize == .debug) {
        emcc.addArgs(&.{ "-Og", "-sSAFE_HEAP=1", "-sSTACK_OVERFLOW_CHECK=1" });
    } else {
        // Non-Debug: optimize. Emscripten DEFAULTS assertions off (ASSERTIONS=0)
        // in optimized (-O1+) builds, so keeping them for `.safe` (a safety
        // build) requires setting -sASSERTIONS=1 EXPLICITLY — merely omitting
        // -sASSERTIONS=0 would still leave them off. `.fast`/`.small`
        // disable them for the fastest/smallest builds.
        if (options.optimize == .safe) {
            emcc.addArg("-sASSERTIONS=1");
        } else {
            emcc.addArg("-sASSERTIONS=0");
        }
        if (options.optimize == .small) {
            emcc.addArg("-Oz");
        } else {
            emcc.addArg("-O3");
        }
    }
    // raylib web settings (enum `.link_raylib_wasm`): GLFW3 emulation, asyncify,
    // memory growth, and the 512 KB stack bump.
    emcc.addArg(wasm_use_glfw_arg);
    emcc.addArg(wasm_asyncify_arg);
    emcc.addArg(wasm_allow_memory_growth_arg);
    emcc.addArg(wasm_stack_size_arg);

    // The main lib + the raylib C archive, then every remaining static-lib dep.
    emcc.addArtifactArg2(options.lib_main, .{});
    emcc.addArtifactArg2(options.lib_backend, .{});
    emcc.addArg("-o");
    const out_file = emcc.addOutputFileArg2(b.fmt("{s}.html", .{options.lib_main.name}), .{});

    // emcc emits 3 files (.html/.wasm/.js) into out_file's dir → install to web/.
    const install = b.addInstallDirectory(.{
        .source_dir = out_file.dirname(),
        .install_dir = .prefix,
        .install_subdir = "web",
    });
    install.step.dependOn(&emcc.step);
    return install;
}

/// Runs AFTER the generic module/artifact/system-lib/framework wiring. DESKTOP is
/// empty (fully declarative — no residual). WASM does the Emscripten emcc link
/// step + install/run wiring. raylib declares no android/ios platform, so those
/// arms are unreachable.
pub fn post_wire(b: *std.Build, ctx: HookContext) void {
    switch (ctx.platform) {
        .desktop => {}, // fully declarative — no residual
        .wasm => {
            // The Emscripten emcc link step + install/run wiring (enum
            // `.link_raylib_wasm` + `.wasm_footer`). emsdk is resolved via
            // `b.dependency` — declared as a root build dep by the manifest's
            // `.root_build_deps` and emitted into the generated build.zig.zon. The
            // declarative `linkLibrary(raylib)` is emitted by the assembler BEFORE
            // this call, so the raylib archive is reachable here via the backend dep.
            const emsdk = b.dependency("emsdk", .{});
            const raylib_artifact = ctx.backend_dep.artifact("raylib");
            const install = emLinkStep(b, .{
                .optimize = ctx.optimize,
                .lib_main = ctx.root_artifact,
                .lib_backend = raylib_artifact,
                .emsdk = emsdk,
            });
            // `post_wire` is void, so the enum `emcc_step` local cannot escape to
            // the build fn for a packager footer — the hook wires install/run
            // itself (enum `.wasm_footer`).
            b.getInstallStep().dependOn(&install.step);
            const run_step = b.step("run", "Serve WASM build");
            run_step.dependOn(&install.step);
        },
        .ios, .android => @panic("raylib backend has no android/ios platform"),
    }
}

// ============================================================================
// Tests — the PURE residual/decision helpers ("run the hook").
//
// When this file is compiled as a test target (e.g. in the assembler's build.zig)
// the compiler ALSO typechecks `post_wire`/`emLinkStep` against the real
// `std.Build` API — a compile-level gate that a residual API call
// (addFileArg2/addArtifactArg2/addInstallDirectory/…) stays valid. The pure tests
// below assert the residual DECISIONS (the raylib web emcc args) without a live
// `*std.Build`.
// ============================================================================

const testing = std.testing;

test "HOOK_ABI_VERSION is 2 (matches manifest_v2)" {
    try testing.expectEqual(@as(u8, 2), HOOK_ABI_VERSION);
}

test "wasm emcc args reproduce the enum .link_raylib_wasm settings" {
    // The wasm emcc residual must reproduce the enum path's GLFW3 emulation +
    // asyncify + memory-growth + 512 KB stack. The `emLinkStep` reconstruction
    // itself is typechecked against std.Build by compiling this file as a test
    // target; this pins the pure decisions it carries.
    try testing.expectEqualStrings("-sSTACK_SIZE=524288", wasm_stack_size_arg);
    try testing.expectEqualStrings("-sALLOW_MEMORY_GROWTH=1", wasm_allow_memory_growth_arg);
    try testing.expectEqualStrings("-sUSE_GLFW=3", wasm_use_glfw_arg);
    try testing.expectEqualStrings("-sASYNCIFY", wasm_asyncify_arg);
}

const EmToolFixtureFs = struct {
    expected: []const u8,

    fn exists(self: @This(), path: []const u8) bool {
        return std.mem.eql(u8, path, self.expected);
    }
};

test "external EMSDK tool takes precedence when its managed file exists" {
    const allocator = testing.allocator;
    const expected = try std.fs.path.join(allocator, &.{ "/managed/emsdk", "upstream", "emscripten", "emcc" });
    defer allocator.free(expected);

    const result = emToolPath(allocator, "/managed/emsdk", "emcc", EmToolFixtureFs{ .expected = expected });
    switch (result) {
        .managed => |path| {
            defer allocator.free(path);
            try testing.expectEqualStrings(expected, path);
        },
        .dep => return error.ManagedToolWasNotSelected,
    }
}

test "unset, empty, and missing EMSDK tools use the dependency fallback" {
    const allocator = testing.allocator;
    const expected = try std.fs.path.join(allocator, &.{ "/managed/emsdk", "upstream", "emscripten", "emcc" });
    defer allocator.free(expected);
    const fs = EmToolFixtureFs{ .expected = expected };

    try testing.expect(emToolPath(allocator, null, "emcc", fs) == .dep);
    try testing.expect(emToolPath(allocator, "", "emcc", fs) == .dep);
    try testing.expect(emToolPath(allocator, "/other/emsdk", "emcc", fs) == .dep);
}
