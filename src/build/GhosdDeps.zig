//! Slim dependency set for the ghosd headless daemon.
//!
//! ghosd is a headless server that doesn't need GUI-related dependencies
//! like freetype, harfbuzz, opengl, fonts, etc. This module provides a
//! minimal set of dependencies for building ghosd.
//!
//! Note: We still need to provide the full set of build_options that
//! build_config.zig expects, since main_ghosd.zig imports os/main.zig
//! which transitively imports build_config. We use minimal/default
//! values for options ghosd doesn't use (e.g., app_runtime=none).

const GhosdDeps = @This();

const std = @import("std");
const builtin = @import("builtin");

const Config = @import("Config.zig");
const ApprtRuntime = @import("../apprt/runtime.zig").Runtime;
const FontBackend = @import("../font/backend.zig").Backend;
const RendererBackend = @import("../renderer/backend.zig").Backend;
const WasmTarget = @import("../os/wasm/target.zig").Target;

config: *const Config,

/// Build options for ghosd. We need to provide the full set that
/// build_config.zig and Config.fromOptions() expect, since main_ghosd.zig
/// imports os/main.zig which transitively imports build_config.
options: *std.Build.Step.Options,

/// Initialize ghosd-specific dependencies. This creates build_options
/// with minimal/default values for ghosd (no GUI, no flatpak, etc.)
pub fn init(b: *std.Build, cfg: *const Config) !GhosdDeps {
    const options = b.addOptions();

    // build_config.zig and Config.fromOptions() expect these options.
    // We use minimal defaults for ghosd since it doesn't need GUI features.
    options.addOption(bool, "flatpak", false);
    options.addOption(bool, "snap", false);
    options.addOption(bool, "x11", false);
    options.addOption(bool, "wayland", false);
    options.addOption(bool, "sentry", false);
    options.addOption(bool, "simd", true);
    options.addOption(bool, "i18n", false);
    options.addOption(ApprtRuntime, "app_runtime", .none);
    options.addOption(FontBackend, "font_backend", .freetype); // build_config expects this enum
    options.addOption(RendererBackend, "renderer", .opengl); // build_config expects this enum
    options.addOption(Config.ExeEntrypoint, "exe_entrypoint", .ghosd);
    options.addOption(WasmTarget, "wasm_target", .browser);
    options.addOption(bool, "wasm_shared", true);

    // Version info for ghosd's startup log
    var version_buf: [1024]u8 = undefined;
    options.addOption(std.SemanticVersion, "app_version", cfg.version);
    options.addOption([:0]const u8, "app_version_string", try std.fmt.bufPrintZ(
        &version_buf,
        "{f}",
        .{cfg.version},
    ));
    const release_channel: Config.ReleaseChannel = if (cfg.version.pre) |pre|
        (if (pre.len == 0) .stable else .tip)
    else
        .stable;
    options.addOption(Config.ReleaseChannel, "release_channel", release_channel);

    return .{
        .config = cfg,
        .options = options,
    };
}

/// Add ghosd's slim dependencies to the compile step.
/// This adds the build_options and runtime deps (libc, SDK paths).
/// Unlike SharedDeps.add(), this does NOT add freetype, harfbuzz, fonts,
/// opengl, or other GUI libraries.
pub fn add(self: *const GhosdDeps, step: *std.Build.Step.Compile, skip_options: bool) !void {
    const b = step.step.owner;

    // WARNING: Same hack as SharedDeps - bail if cross-compiling to Darwin
    // since we don't support that properly.
    if (!builtin.target.os.tag.isDarwin() and
        step.rootModuleTarget().os.tag.isDarwin())
    {
        return;
    }

    // Add build_options (needed by build_config which is imported by os/main.zig)
    if (!skip_options) {
        step.root_module.addOptions("build_options", self.options);
    }

    // ghosd needs libc for PTY, process, and network APIs
    step.linkLibC();

    // On Darwin, we need system SDK headers for PTY and other POSIX APIs.
    // We do NOT include: metallib, OpenGL, macos zig package, objc, etc.
    if (step.rootModuleTarget().os.tag.isDarwin()) {
        try @import("apple_sdk").addPaths(b, step);
    }

    // On Linux, add common library path for system libraries
    if (step.rootModuleTarget().os.tag == .linux) {
        const triple = step.rootModuleTarget().linuxTriple(b.allocator) catch return;
        const lib_path = b.fmt("/usr/lib/{s}", .{triple});
        if (std.fs.accessAbsolute(lib_path, .{})) {
            step.addLibraryPath(.{ .cwd_relative = lib_path });
        } else |_| {}
    }
}
