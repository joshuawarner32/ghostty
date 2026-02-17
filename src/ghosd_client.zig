//! ghosd_client - Ghostty's client for connecting to remote ghosd via SSH.
//!
//! When the user runs `ghosd ssh <remote>`, ghosd emits OSC 555;<remote>.
//! Ghostty receives that and calls connectToRemote to:
//! 1. Ensure ghosd is on the remote (check version; if missing/out-of-date, scp our binary)
//! 2. Spawn: ssh -o ExitOnForwardFailure=yes -L local:127.0.0.1:remote [ssh_args] host -- ghosd --port=remote
//! 3. Wait for the forwarded port to be ready (ghosd protocol handshake)
//! 4. TCP connect to 127.0.0.1:local_port and return {stream, child}
//!
//! The caller (Exec.connectGhosd) performs the ghosd protocol handshake (version byte, resize)
//! and owns the child; it must kill the child on disconnect.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const build_config = @import("build_config.zig");
const ghosd_protocol = @import("ghosd.zig").protocol;

const log = std.log.scoped(.ghosd_client);

/// Result of connectToRemote. Caller must:
/// - Perform ghosd protocol handshake (version byte, initial resize) on stream
/// - Kill child on disconnect
pub const ConnectResult = struct {
    stream: std.net.Stream,
    child: std.process.Child,
};

/// SSH output limit for detection/setup commands (uname, ghosd --version, mkdir, scp, chmod).
const SSH_DETECTION_MAX_OUTPUT_BYTES: usize = 256 * 1024;

const STREAM_TOO_LONG_MSG: []const u8 =
    "remote produced too much output (login banners, shell init scripts like .bashrc may print to stdout/stderr). We use ssh -T to reduce this; if the problem persists, try simplifying the remote's shell config or use: ghosd ssh -o LogLevel=QUIET host";

/// Connect to a remote ghosd by SSH. Uses host as the SSH target; ssh_args can be empty.
/// Resolves the Ghostty executable's directory to find ghosd binaries for scp (ghosd-x86_64-linux, etc.).
/// Returns a TCP stream to the local end of the SSH -L forward and the ssh Child. Caller performs
/// the ghosd handshake and must kill child on disconnect.
pub fn connectToRemote(alloc: Allocator, host: []const u8, ssh_args: []const []const u8) !ConnectResult {
    var self_buf: [std.fs.max_path_bytes]u8 = undefined;
    const self_path = std.fs.selfExePath(&self_buf) catch |err| {
        log.err("ghosd_client: could not get path to ghostty executable: {}", .{err});
        return err;
    };
    const exe_dir = std.fs.path.dirname(self_path) orelse {
        log.err("ghosd_client: could not get directory of ghostty executable", .{});
        return error.InvalidExePath;
    };

    const remote_ghosd_path = try ensureRemoteGhosd(alloc, host, ssh_args, exe_dir);
    defer alloc.free(remote_ghosd_path);

    const local_port = try pickRandomPort();
    const remote_port = try pickRandomPort();

    var ssh_argv = try std.ArrayList([]const u8).initCapacity(alloc, 16);
    defer ssh_argv.deinit(alloc);
    try ssh_argv.append(alloc, "ssh");
    try ssh_argv.append(alloc, "-o");
    try ssh_argv.append(alloc, "ExitOnForwardFailure=yes");
    try ssh_argv.appendSlice(alloc, ssh_args);
    var l_buf: [64]u8 = undefined;
    const l_str = std.fmt.bufPrint(&l_buf, "-L{d}:127.0.0.1:{d}", .{ local_port, remote_port }) catch return error.SshArgTooLong;
    try ssh_argv.append(alloc, l_str);
    try ssh_argv.append(alloc, host);
    try ssh_argv.append(alloc, "--");
    var port_buf: [32]u8 = undefined;
    const port_str = std.fmt.bufPrint(&port_buf, "--port={d}", .{remote_port}) catch return error.GhosdArgTooLong;
    try ssh_argv.append(alloc, remote_ghosd_path);
    try ssh_argv.append(alloc, port_str);

    var child = std.process.Child.init(ssh_argv.items, alloc);
    child.stdin_behavior = .Ignore;
    child.stdout_behavior = .Ignore;
    child.stderr_behavior = .Ignore;

    log.info("ghosd_client: connecting to {s}, local port {d} -> remote ghosd port {d}", .{ host, local_port, remote_port });

    child.spawn() catch |err| {
        log.err("ghosd_client: failed to spawn ssh: {}", .{err});
        log.err("  Ensure 'ssh' is available and {s} is reachable.", .{host});
        return err;
    };

    waitForPortReady(alloc, "127.0.0.1", local_port) catch |err| {
        if (child.kill()) |_| {} else |_| _ = child.wait() catch {};
        log.err("ghosd_client: port not ready: {}", .{err});
        return err;
    };

    const stream = std.net.tcpConnectToHost(alloc, "127.0.0.1", local_port) catch |err| {
        if (child.kill()) |_| {} else |_| _ = child.wait() catch {};
        log.err("ghosd_client: failed to connect to 127.0.0.1:{}: {}", .{ local_port, err });
        return err;
    };

    return .{ .stream = stream, .child = child };
}

fn pickRandomPort() !u16 {
    var prng = std.Random.DefaultPrng.init(blk: {
        var seed: u64 = undefined;
        std.posix.getrandom(std.mem.asBytes(&seed)) catch {
            seed = @intCast(std.time.milliTimestamp());
        };
        break :blk seed;
    });
    return prng.random().intRangeAtMost(u16, 49152, 65535);
}

fn waitForPortReady(alloc: Allocator, host: []const u8, port: u16) !void {
    const max_wait_ns = 10 * std.time.ns_per_s;
    const retry_interval_ns = 100 * std.time.ns_per_ms;
    var elapsed: i64 = 0;

    while (elapsed < max_wait_ns) {
        var stream = std.net.tcpConnectToHost(alloc, host, port) catch {
            std.Thread.sleep(retry_interval_ns);
            elapsed += retry_interval_ns;
            continue;
        };
        defer stream.close();

        var version_buf: [1]u8 = undefined;
        const version_n = stream.read(&version_buf) catch continue;
        if (version_n == 0) continue;

        var header_buf: [ghosd_protocol.HEADER_SIZE]u8 = undefined;
        const header_n = stream.read(&header_buf) catch continue;
        if (header_n < ghosd_protocol.HEADER_SIZE) continue;

        const header = ghosd_protocol.decodeHeader(&header_buf) catch continue;
        const payload_len: usize = @min(header.payload_len, 256);
        var payload_buf: [256]u8 = undefined;
        var to_read: usize = payload_len;
        while (to_read > 0) {
            const n = stream.read(payload_buf[payload_len - to_read .. payload_len]) catch break;
            if (n == 0) break;
            to_read -= n;
        }
        if (to_read > 0) continue;

        if (elapsed > 0) {
            log.info("ghosd_client: ghosd at {s}:{d} ready after {d}ms", .{ host, port, @divTrunc(elapsed, std.time.ns_per_ms) });
        }
        return;
    }

    log.err("ghosd_client: timeout waiting for ghosd at {s}:{d} to become ready (is ghosd installed on remote?)", .{ host, port });
    return error.PortNotReady;
}

fn sshDetectionArgv(alloc: Allocator, ssh_args: []const []const u8, host: []const u8, remote_cmd: []const []const u8) ![]const []const u8 {
    var argv = try std.ArrayList([]const u8).initCapacity(alloc, 16);
    try argv.append(alloc, "ssh");
    try argv.appendSlice(alloc, ssh_args);
    try argv.append(alloc, "-T");
    try argv.append(alloc, "-o");
    try argv.append(alloc, "LogLevel=ERROR");
    try argv.append(alloc, host);
    try argv.append(alloc, "--");
    try argv.appendSlice(alloc, remote_cmd);
    return try argv.toOwnedSlice(alloc);
}

fn extractLineFromRemoteOutput(output: []const u8, known_valid: ?[]const []const u8) ?[]const u8 {
    var last_any: ?[]const u8 = null;
    var last_matching: ?[]const u8 = null;
    var iter = std.mem.splitScalar(u8, output, '\n');
    while (iter.next()) |line| {
        const trimmed = std.mem.trim(u8, line, &std.ascii.whitespace);
        if (trimmed.len > 0) {
            last_any = trimmed;
            if (known_valid) |valid| {
                for (valid) |v| {
                    if (std.mem.eql(u8, trimmed, v)) {
                        last_matching = trimmed;
                        break;
                    }
                }
            }
        }
    }
    return last_matching orelse last_any;
}

fn extractLineWithPrefix(output: []const u8, prefix: []const u8) ?[]const u8 {
    var iter = std.mem.splitScalar(u8, output, '\n');
    while (iter.next()) |line| {
        const trimmed = std.mem.trim(u8, line, &std.ascii.whitespace);
        if (std.mem.startsWith(u8, trimmed, prefix)) return trimmed;
    }
    return null;
}

fn ensureRemoteGhosd(alloc: Allocator, host: []const u8, ssh_args: []const []const u8, exe_dir: []const u8) ![]const u8 {
    log.info("ghosd_client: checking if ghosd is installed on {s}...", .{host});
    const check_argv = try sshDetectionArgv(alloc, ssh_args, host, &[_][]const u8{ "ghosd", "--version" });
    defer alloc.free(check_argv);

    const check_result = std.process.Child.run(.{
        .allocator = alloc,
        .argv = check_argv,
        .max_output_bytes = SSH_DETECTION_MAX_OUTPUT_BYTES,
    }) catch |err| {
        if (err == error.StderrStreamTooLong or err == error.StdoutStreamTooLong) {
            log.err("ghosd_client: could not check remote ghosd: {s}", .{STREAM_TOO_LONG_MSG});
        } else {
            log.debug("ghosd_client: could not check remote ghosd: {}", .{err});
        }
        return try ensureRemoteGhosdByCopy(alloc, host, ssh_args, exe_dir);
    };
    defer alloc.free(check_result.stdout);
    defer alloc.free(check_result.stderr);

    if (check_result.term == .Exited and check_result.term.Exited == 0) {
        if (extractLineWithPrefix(check_result.stdout, "ghosd ")) |version_line| {
            const remote_version_str = version_line["ghosd ".len..];
            const looks_like_version = remote_version_str.len > 0 and
                remote_version_str[0] != '-' and
                std.ascii.isDigit(remote_version_str[0]);
            if (looks_like_version) {
                const our_version = build_config.version_string;
                if (std.mem.eql(u8, remote_version_str, our_version) or
                    std.mem.startsWith(u8, our_version, remote_version_str))
                {
                    log.info("ghosd_client: remote ghosd version {s} is current", .{remote_version_str});
                    return alloc.dupe(u8, "ghosd");
                }
                log.info("ghosd_client: remote ghosd version {s} is out of date (we have {s}), will copy", .{ remote_version_str, our_version });
            } else {
                log.info("ghosd_client: remote 'ghosd --version' returned '{s}' (doesn't look like ghosd), will copy", .{remote_version_str});
            }
        }
    }

    return try ensureRemoteGhosdByCopy(alloc, host, ssh_args, exe_dir);
}

fn findLocalGhosdBinary(alloc: Allocator, out_buf: []u8, exe_dir: []const u8, binary_name: []const u8) ?[]const u8 {
    if (std.fmt.bufPrint(out_buf, "{s}/{s}", .{ exe_dir, binary_name })) |path| {
        std.fs.cwd().access(path, .{}) catch return null;
        return path;
    } else |_| {}

    if (std.mem.indexOf(u8, exe_dir, "Contents/MacOS") != null) {
        if (std.fs.path.resolve(alloc, &.{ exe_dir, "..", "..", "..", "bin" })) |bin_dir| {
            defer alloc.free(bin_dir);
            if (std.fmt.bufPrint(out_buf, "{s}/{s}", .{ bin_dir, binary_name })) |path| {
                std.fs.cwd().access(path, .{}) catch return null;
                return path;
            } else |_| {}
        } else |_| {}
    }

    if (std.mem.indexOf(u8, exe_dir, "Contents/MacOS") != null) {
        if (std.fs.path.resolve(alloc, &.{ exe_dir, "..", "Resources", "ghosd" })) |res_dir| {
            defer alloc.free(res_dir);
            if (std.fmt.bufPrint(out_buf, "{s}/{s}", .{ res_dir, binary_name })) |path| {
                std.fs.cwd().access(path, .{}) catch return null;
                return path;
            } else |_| {}
        } else |_| {}
    }

    return null;
}

fn ensureRemoteGhosdByCopy(alloc: Allocator, host: []const u8, ssh_args: []const []const u8, exe_dir: []const u8) ![]const u8 {
    log.info("ghosd_client: detecting remote OS and architecture...", .{});

    const uname_s_argv = try sshDetectionArgv(alloc, ssh_args, host, &[_][]const u8{ "uname", "-s" });
    defer alloc.free(uname_s_argv);

    const uname_s = std.process.Child.run(.{
        .allocator = alloc,
        .argv = uname_s_argv,
        .max_output_bytes = SSH_DETECTION_MAX_OUTPUT_BYTES,
    }) catch |err| {
        if (err == error.StderrStreamTooLong or err == error.StdoutStreamTooLong) {
            log.err("ghosd_client: could not detect remote OS: {s}", .{STREAM_TOO_LONG_MSG});
        } else {
            log.err("ghosd_client: could not detect remote OS: {}", .{err});
        }
        return error.SshConnectionFailed;
    };
    defer alloc.free(uname_s.stdout);
    defer alloc.free(uname_s.stderr);
    const known_os = [_][]const u8{ "Linux", "Darwin" };
    const os_name = extractLineFromRemoteOutput(uname_s.stdout, &known_os) orelse {
        log.err("ghosd_client: uname -s produced no output on remote (stdout: {d} bytes, stderr: {d} bytes)", .{ uname_s.stdout.len, uname_s.stderr.len });
        return error.SshConnectionFailed;
    };
    if (uname_s.term != .Exited or uname_s.term.Exited != 0) {
        log.err("ghosd_client: uname -s failed on remote (exit: {any})", .{uname_s.term});
        return error.SshConnectionFailed;
    }

    const uname_m_argv = try sshDetectionArgv(alloc, ssh_args, host, &[_][]const u8{ "uname", "-m" });
    defer alloc.free(uname_m_argv);

    const uname_m = std.process.Child.run(.{
        .allocator = alloc,
        .argv = uname_m_argv,
        .max_output_bytes = SSH_DETECTION_MAX_OUTPUT_BYTES,
    }) catch |err| {
        if (err == error.StderrStreamTooLong or err == error.StdoutStreamTooLong) {
            log.err("ghosd_client: could not detect remote architecture: {s}", .{STREAM_TOO_LONG_MSG});
        } else {
            log.err("ghosd_client: could not detect remote architecture: {}", .{err});
        }
        return error.SshConnectionFailed;
    };
    defer alloc.free(uname_m.stdout);
    defer alloc.free(uname_m.stderr);
    const known_arch = [_][]const u8{ "x86_64", "aarch64", "arm64", "i386", "i686", "amd64" };
    const arch = extractLineFromRemoteOutput(uname_m.stdout, &known_arch) orelse {
        log.err("ghosd_client: uname -m produced no output on remote (stdout: {d} bytes, stderr: {d} bytes)", .{ uname_m.stdout.len, uname_m.stderr.len });
        return error.SshConnectionFailed;
    };
    if (uname_m.term != .Exited or uname_m.term.Exited != 0) {
        log.err("ghosd_client: uname -m failed on remote (exit: {any})", .{uname_m.term});
        return error.SshConnectionFailed;
    }

    log.info("ghosd_client: remote is {s} ({s})", .{ os_name, arch });

    const local_binary_name: []const u8 = binary_name: {
        if (std.mem.eql(u8, os_name, "Linux")) {
            if (std.mem.eql(u8, arch, "x86_64") or std.mem.eql(u8, arch, "amd64")) break :binary_name "ghosd-x86_64-linux";
            if (std.mem.eql(u8, arch, "aarch64") or std.mem.eql(u8, arch, "arm64")) break :binary_name "ghosd-aarch64-linux";
        } else if (std.mem.eql(u8, os_name, "Darwin")) {
            if (std.mem.eql(u8, arch, "arm64") or std.mem.eql(u8, arch, "aarch64")) break :binary_name "ghosd-aarch64-macos";
        }
        log.err("ghosd_client: unsupported remote platform: {s} {s}. We have binaries for: Linux (x86_64, aarch64), macOS (arm64). Build ghosd for this platform and ensure it's in PATH on the remote.", .{ os_name, arch });
        return error.UnsupportedRemotePlatform;
    };

    var local_binary_buf: [std.fs.max_path_bytes]u8 = undefined;
    const local_binary_path = findLocalGhosdBinary(alloc, &local_binary_buf, exe_dir, local_binary_name) orelse {
        log.err("ghosd_client: local binary {s} not found. Run 'zig build ghosd-all' to build ghosd for Linux and macOS.", .{local_binary_name});
        return error.FileNotFound;
    };

    log.info("ghosd_client: creating ~/.local/bin on remote...", .{});
    const mkdir_argv = try sshDetectionArgv(alloc, ssh_args, host, &[_][]const u8{ "mkdir", "-p", "~/.local/bin" });
    defer alloc.free(mkdir_argv);
    const mkdir_result = std.process.Child.run(.{
        .allocator = alloc,
        .argv = mkdir_argv,
        .max_output_bytes = SSH_DETECTION_MAX_OUTPUT_BYTES,
    }) catch |err| {
        if (err == error.StderrStreamTooLong or err == error.StdoutStreamTooLong) {
            log.err("ghosd_client: could not create ~/.local/bin on remote: {s}", .{STREAM_TOO_LONG_MSG});
        } else {
            log.err("ghosd_client: could not create ~/.local/bin on remote: {}", .{err});
        }
        return error.SshConnectionFailed;
    };
    defer alloc.free(mkdir_result.stdout);
    defer alloc.free(mkdir_result.stderr);
    if (mkdir_result.term != .Exited or mkdir_result.term.Exited != 0) {
        log.err("ghosd_client: mkdir -p ~/.local/bin failed on remote (exit: {any})", .{mkdir_result.term});
        return error.SshConnectionFailed;
    }

    log.info("ghosd_client: copying ghosd to remote (~/.local/bin/ghosd)...", .{});
    var scp_argv = try std.ArrayList([]const u8).initCapacity(alloc, 8);
    defer scp_argv.deinit(alloc);
    try scp_argv.append(alloc, "scp");
    try scp_argv.appendSlice(alloc, ssh_args);
    try scp_argv.append(alloc, local_binary_path);
    const remote_dest = try std.fmt.allocPrint(alloc, "{s}:.local/bin/ghosd", .{host});
    defer alloc.free(remote_dest);
    try scp_argv.append(alloc, remote_dest);

    const scp_result = std.process.Child.run(.{
        .allocator = alloc,
        .argv = scp_argv.items,
        .max_output_bytes = SSH_DETECTION_MAX_OUTPUT_BYTES,
    }) catch |err| {
        if (err == error.StderrStreamTooLong or err == error.StdoutStreamTooLong) {
            log.err("ghosd_client: could not scp ghosd to remote: {s}", .{STREAM_TOO_LONG_MSG});
        } else {
            log.err("ghosd_client: could not scp ghosd to remote: {}", .{err});
        }
        return error.SshConnectionFailed;
    };
    defer alloc.free(scp_result.stdout);
    defer alloc.free(scp_result.stderr);
    if (scp_result.term != .Exited or scp_result.term.Exited != 0) {
        log.err("ghosd_client: scp failed (exit: {any})", .{scp_result.term});
        if (scp_result.stderr.len > 0 and scp_result.stderr.len <= 500) {
            log.err("ghosd_client: scp stderr: {s}", .{scp_result.stderr});
        }
        return error.SshConnectionFailed;
    }

    const chmod_argv = try sshDetectionArgv(alloc, ssh_args, host, &[_][]const u8{ "chmod", "+x", "~/.local/bin/ghosd" });
    defer alloc.free(chmod_argv);
    if (std.process.Child.run(.{ .allocator = alloc, .argv = chmod_argv, .max_output_bytes = SSH_DETECTION_MAX_OUTPUT_BYTES })) |chmod_run| {
        defer alloc.free(chmod_run.stdout);
        defer alloc.free(chmod_run.stderr);
        if (chmod_run.term != .Exited or chmod_run.term.Exited != 0) {
            log.warn("ghosd_client: chmod +x on remote failed (non-fatal)", .{});
        }
    } else |err| {
        log.warn("ghosd_client: chmod +x on remote failed (non-fatal): {}", .{err});
    }

    log.info("ghosd_client: copied ghosd to ~/.local/bin/ghosd on remote", .{});
    return alloc.dupe(u8, "~/.local/bin/ghosd");
}
