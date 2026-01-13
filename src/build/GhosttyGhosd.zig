//! Build configuration for the ghosd daemon executable.
//!
//! ghosd is a headless terminal multiplexer daemon. Unlike the main ghostty
//! executable, it uses a minimal set of dependencies (no GUI libs). We use
//! main_ghosd.zig directly as the root source to avoid pulling in build_config
//! and its heavy dependencies (apprt, font, renderer).

const Ghosd = @This();

const std = @import("std");
const Config = @import("Config.zig");
const GhosdDeps = @import("GhosdDeps.zig");

/// The ghosd daemon executable.
exe: *std.Build.Step.Compile,

/// The install step for the executable.
install_step: *std.Build.Step.InstallArtifact,

/// Build ghosd for the config's default target. Installs to zig-out/bin/ghosd.
pub fn init(b: *std.Build, cfg: *const Config) !Ghosd {
    return initForTarget(b, cfg, cfg.target, "ghosd");
}

/// Build ghosd for a specific target. Installs to zig-out/bin/{install_name}.
pub fn initForTarget(
    b: *std.Build,
    cfg: *const Config,
    target: std.Build.ResolvedTarget,
    install_name: []const u8,
) !Ghosd {
    // ghosd uses a slimmer dependency set than ghostty (no GUI libs like
    // freetype, harfbuzz, opengl, fonts, etc.). We use GhosdDeps for minimal deps.
    // We use main_ghosd.zig directly as root (not main.zig) to avoid pulling in
    // build_config and its apprt/font/renderer imports.
    const ghosd_deps = try GhosdDeps.init(b, cfg);

    const exe: *std.Build.Step.Compile = b.addExecutable(.{
        .name = "ghosd",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main_ghosd.zig"),
            .target = target,
            .optimize = cfg.optimize,
            .strip = cfg.strip,
            .omit_frame_pointer = cfg.strip,
            .unwind_tables = if (cfg.strip) .none else .sync,
        }),
        .use_llvm = true,
    });
    const install_step = b.addInstallArtifact(exe, .{
        .dest_sub_path = install_name,
    });

    // Set PIE if requested
    if (cfg.pie) exe.pie = true;

    // Add ghosd's slim dependencies (includes build_options with version info)
    _ = try ghosd_deps.add(exe, false);

    // ghosd only supports Unix-like systems with PTY support (Linux, macOS, BSD)
    // Windows is not supported in the initial implementation
    if (target.result.os.tag == .windows) {
        try exe.step.addError(
            \\ghosd does not support Windows. It requires PTY support which is
            \\available on Linux, macOS, and BSD systems.
        , .{});
    }

    return .{
        .exe = exe,
        .install_step = install_step,
    };
}

/// Add the ghosd exe to the install target.
pub fn install(self: *const Ghosd) void {
    const b = self.install_step.step.owner;
    b.getInstallStep().dependOn(&self.install_step.step);
}

/// Target triples for ghosd cross-compilation (used by Ghostty app and ghosd ssh).
pub const CrossCompileTargets = struct {
    aarch64_macos: std.Build.ResolvedTarget,
    x86_64_linux: std.Build.ResolvedTarget,
    aarch64_linux: std.Build.ResolvedTarget,
};

/// Resolve the standard cross-compilation targets for ghosd.
pub fn resolveCrossCompileTargets(b: *std.Build) !CrossCompileTargets {
    const aarch64_macos = b.resolveTargetQuery(.{
        .cpu_arch = .aarch64,
        .os_tag = .macos,
    });
    const x86_64_linux = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .linux,
    });
    const aarch64_linux = b.resolveTargetQuery(.{
        .cpu_arch = .aarch64,
        .os_tag = .linux,
    });
    return .{
        .aarch64_macos = aarch64_macos,
        .x86_64_linux = x86_64_linux,
        .aarch64_linux = aarch64_linux,
    };
}
