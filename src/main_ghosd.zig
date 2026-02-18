//! ghosd - The Ghostty daemon. A headless server that manages terminal
//! sessions with multiple panes (tmux-like) and accepts connections from
//! ghostty clients.
//!
//! Usage:
//!   ghosd [options]                    - Run daemon (hosts all shells)
//!   ghosd start [options]              - Same as above (explicit)
//!   ghosd new <name>                  - Create named session and attach (mandatory name)
//!   ghosd attach <name>               - Attach to existing named session (mandatory name)
//!   ghosd ssh <remote>                - Emit OSC 555 to switch pane to remote (Ghostty manages SSH)
//!
//! Ghostty clients can connect with: ghostty --connect=host:port

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const mem = std.mem;
const posix = std.posix;

const build_options = @import("build_options");
const ptypkg = @import("pty.zig");
const Pty = ptypkg.Pty;
const internal_os = @import("os/main.zig");
const Command = @import("Command.zig");
const ghosd_protocol = @import("ghosd.zig").protocol;

/// Route all log output to ~/.ghosd.log at debug level.
pub const std_options: std.Options = .{
    .log_level = .debug,
    .logFn = ghosdLogFn,
};

/// Custom log function that appends to ~/.ghosd.log with timestamps.
fn ghosdLogFn(
    comptime level: std.log.Level,
    comptime scope: @TypeOf(.enum_literal),
    comptime format: []const u8,
    args: anytype,
) void {
    const level_str = comptime level.asText();
    const scope_str = comptime if (@tagName(scope).len > 0 and
        !std.mem.eql(u8, @tagName(scope), "default"))
        "(" ++ @tagName(scope) ++ ") "
    else
        "";

    const home = posix.getenv("HOME") orelse return;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const home_slice = std.mem.sliceTo(home, 0);
    const path = std.fmt.bufPrint(&path_buf, "{s}/.ghosd.log", .{home_slice}) catch return;

    const f = blk: {
        break :blk std.fs.cwd().openFile(path, .{ .mode = .read_write }) catch |err| {
            if (err != error.FileNotFound) return;
            _ = std.fs.cwd().createFile(path, .{ .read = true }) catch return;
            break :blk std.fs.cwd().openFile(path, .{ .mode = .read_write }) catch return;
        };
    };
    defer f.close();
    f.seekFromEnd(0) catch return;

    // Timestamp + PID + role
    const pid = std.c.getpid();
    const epoch_ms = std.time.milliTimestamp();
    const sec = @divFloor(epoch_ms, 1000);
    const ms: u64 = @intCast(@mod(epoch_ms, 1000));
    var ts_buf: [96]u8 = undefined;
    const ts = std.fmt.bufPrint(&ts_buf, "{d}.{d:0>3} [{d}/{c}]", .{ sec, ms, pid, process_role }) catch "?";
    _ = f.write(ts) catch return;
    _ = f.write(" ") catch return;

    // Level + scope prefix
    _ = f.write(level_str) catch return;
    _ = f.write(": ") catch return;
    _ = f.write(scope_str) catch return;

    // Message
    var msg_buf: [4096]u8 = undefined;
    const msg = std.fmt.bufPrint(&msg_buf, format, args) catch |err| switch (err) {
        error.NoSpaceLeft => &msg_buf,
    };
    _ = f.write(msg) catch return;
    _ = f.write("\n") catch return;
}

const log = std.log.scoped(.ghosd);

/// Process role for log prefixing: 's' = server/daemon, 'c' = client, '?' = unknown.
var process_role: u8 = '?';

/// Mode determined by parsing command-line arguments
const Args = union(enum) {
    daemon: struct {
        port: u16,
        bind_address: []const u8,
    },
    start: struct {
        port: u16,
        bind_address: []const u8,
    },
    new: struct {
        name: []const u8,
        detached: bool = false,
    },
    attach: struct {
        name: []const u8,
    },
    send_keys: struct {
        name: []const u8,
        keys: []const u8,
        /// When set, main must free this (used when keys came from joining multiple args)
        keys_owned: ?[]const u8 = null,
    },
    capture_pane: struct {
        name: []const u8,
    },
    ssh: struct {
        remote: []const u8,
    },
};

/// Buffer size for protocol messages (header + max reasonable payload)
const PROTOCOL_BUFFER_SIZE = ghosd_protocol.HEADER_SIZE + 65536;

/// Default port for ghosd to listen on
const DEFAULT_PORT: u16 = 12345;

/// Default bind address (0.0.0.0 = all interfaces)
const DEFAULT_BIND: []const u8 = "0.0.0.0";

/// Default terminal size for new panes
const DEFAULT_ROWS: u16 = 24;
const DEFAULT_COLS: u16 = 80;

/// Max bytes of PTY output kept per pane for capture-pane
const CAPTURE_BUFFER_SIZE: usize = 65536;

/// Return the default Unix socket path for the local daemon.
/// Uses XDG_RUNTIME_DIR/ghosd/socket if set, else /tmp/ghosd-<uid>/socket.
fn getDefaultSocketPath(alloc: Allocator) ![]const u8 {
    if (posix.getenv("XDG_RUNTIME_DIR")) |dir| {
        const path = try std.fs.path.join(alloc, &.{ std.mem.sliceTo(dir, 0), "ghosd", "socket" });
        return path;
    }
    return std.fmt.allocPrint(alloc, "/tmp/ghosd-{d}/socket", .{posix.getuid()});
}

/// Create parent directory of socket_path so the Unix socket can be created.
fn ensureSocketDir(alloc: Allocator, socket_path: []const u8) !void {
    _ = alloc;
    const dir = std.fs.path.dirname(socket_path) orelse return;
    if (dir.len <= 1) return;
    // Create path from root: open "/" and makePath(dir[1..]) to create tmp/ghosd-uid
    var dir_file = std.fs.openDirAbsolute("/", .{}) catch return;
    defer dir_file.close();
    dir_file.makePath(dir[1..]) catch |e| {
        if (e != error.PathAlreadyExists) return e;
    };
}

/// A pane represents a single PTY running a shell, similar to tmux.
const Pane = struct {
    id: usize,
    pty: Pty,
    shell_process: ?Command = null,
    /// If we allocated the shell path (from SHELL/passwd), it's stored here
    shell_path_owned: ?[:0]u8 = null,
    /// Pipe used to signal the read thread to exit
    read_thread_pipe: [2]posix.fd_t = undefined,
    read_thread: ?std.Thread = null,
    /// Connected clients that receive output from this pane
    clients: std.ArrayListUnmanaged(*Client) = .{},
    /// Mutex for clients list
    clients_mutex: std.Thread.Mutex = .{},
    /// Ring buffer of recent PTY output for capture-pane
    capture_buffer: [CAPTURE_BUFFER_SIZE]u8 = undefined,
    /// Number of bytes currently stored (max CAPTURE_BUFFER_SIZE)
    capture_len: usize = 0,
    /// Next write position in capture_buffer (oldest byte at (tail - len + size) % size when len==size)
    capture_tail: usize = 0,
    capture_mutex: std.Thread.Mutex = .{},
    alloc: Allocator,
    /// Set to true when the shell process has exited (EOF on PTY master).
    /// A dead pane should not be reused for new sessions.
    dead: bool = false,
    /// Back-reference to the owning daemon so the pane can remove itself
    /// from the sessions map when the shell exits.
    daemon: ?*Daemon = null,

    pub fn init(alloc: Allocator, id: usize) !*Pane {
        const self = try alloc.create(Pane);
        errdefer alloc.destroy(self);

        // Open PTY with default size
        const ws = ptypkg.winsize{
            .ws_row = DEFAULT_ROWS,
            .ws_col = DEFAULT_COLS,
            .ws_xpixel = DEFAULT_COLS * 8,
            .ws_ypixel = DEFAULT_ROWS * 16,
        };
        self.* = .{
            .id = id,
            .pty = try Pty.open(ws),
            .alloc = alloc,
        };
        errdefer self.pty.deinit();

        self.clients = try std.ArrayListUnmanaged(*Client).initCapacity(alloc, 0);

        // Create pipe for read thread control
        const pipe = try internal_os.pipe();
        self.read_thread_pipe = pipe;

        return self;
    }

    pub fn deinit(self: *Pane) void {
        self.stopShell();
        if (self.shell_path_owned) |path| {
            self.alloc.free(path);
            self.shell_path_owned = null;
        }
        if (self.read_thread) |*t| {
            // Signal read thread to exit
            _ = posix.write(self.read_thread_pipe[1], "x") catch {};
            t.join();
            self.read_thread = null;
        }
        posix.close(self.read_thread_pipe[0]);
        posix.close(self.read_thread_pipe[1]);
        self.clients.deinit(self.alloc);
        self.pty.deinit();
        self.alloc.destroy(self);
    }

    pub fn startShell(self: *Pane, resources_dir: ?[]const u8) !void {
        if (self.shell_process != null) return; // Already running

        _ = resources_dir;

        var env = internal_os.getEnvMap(self.alloc) catch std.process.EnvMap.init(self.alloc);
        defer env.deinit();
        env.remove("GHOSTTY_LOG");

        // Determine shell: SHELL env, or passwd entry, or default to /bin/sh
        const default_shell = "/bin/sh";
        const shell_path: [:0]const u8 = shell_path: {
            if (std.process.getEnvVarOwned(self.alloc, "SHELL")) |value| {
                defer self.alloc.free(value);
                const copy = self.alloc.dupeZ(u8, value) catch break :shell_path default_shell;
                self.shell_path_owned = copy;
                break :shell_path copy;
            } else |_| {}
            if (internal_os.passwd.get(self.alloc)) |pw| {
                if (pw.shell) |sh| {
                    const copy = self.alloc.dupeZ(u8, sh) catch break :shell_path default_shell;
                    self.shell_path_owned = copy;
                    break :shell_path copy;
                }
            } else |_| {}
            break :shell_path default_shell;
        };

        log.info("pane {}: starting shell: {s}", .{ self.id, shell_path });

        // Build command args: shell_path as argv[0], "-l" for login shell
        const shell_args = [_][:0]const u8{ shell_path, "-l" };

        // Create command with PTY's slave as stdin/stdout/stderr
        const slave_fd = self.pty.slave;
        const slave_file = std.fs.File{ .handle = slave_fd };

        var cmd: Command = .{
            .path = shell_path,
            .args = &shell_args,
            .env = &env,
            .stdin = slave_file,
            .stdout = slave_file,
            .stderr = slave_file,
            .pre_exec = (struct {
                fn callback(c: *Command) void {
                    const pane = c.getData(Pane) orelse return;
                    pane.pty.childPreExec() catch |err| {
                        log.err("childPreExec failed: {}", .{err});
                    };
                }
            }).callback,
            .data = self,
        };
        cmd.setData(self);

        cmd.start(self.alloc) catch |err| {
            // If we get ExecFailedInChild, we're in the child process - just exit
            if (err == error.ExecFailedInChild) {
                posix.exit(1);
            }
            log.err("failed to start shell: {}", .{err});
            return err;
        };

        // Close slave fd in parent - child has it as stdin/stdout/stderr
        posix.close(slave_fd);

        self.shell_process = cmd;

        // Start read thread to read from PTY and broadcast to clients
        self.read_thread = try std.Thread.spawn(.{}, readThreadMain, .{self});
        self.read_thread.?.setName("ghosd-pane-read") catch {};
    }

    pub fn stopShell(self: *Pane) void {
        if (self.shell_process) |*cmd| {
            if (cmd.pid) |pid| {
                // Send SIGTERM to process group (child called setsid in childPreExec)
                posix.kill(-pid, posix.SIG.TERM) catch |err| {
                    log.warn("failed to kill shell: {}", .{err});
                };
            }
            self.shell_process = null;
        }
    }

    fn readThreadMain(pane: *Pane) void {
        const master_fd = pane.pty.master;
        const quit_fd = pane.read_thread_pipe[0];

        var buffer: [4096]u8 = undefined;

        while (true) {
            // Use poll to wait for either PTY data or quit signal
            var poll_fds = [_]posix.pollfd{
                .{ .fd = master_fd, .events = posix.POLL.IN, .revents = 0 },
                .{ .fd = quit_fd, .events = posix.POLL.IN, .revents = 0 },
            };

            const n = posix.poll(&poll_fds, -1) catch |err| {
                log.warn("poll error: {}", .{err});
                break;
            };

            if (n > 0 and (poll_fds[1].revents & posix.POLL.IN) != 0) {
                // Quit signal received
                break;
            }

            const master_revents = poll_fds[0].revents;
            if (n > 0 and (master_revents & posix.POLL.IN) != 0) {
                const bytes_read = posix.read(master_fd, &buffer) catch |err| {
                    if (err == error.ConnectionResetByPeer) break;
                    // On Linux, reading PTY master after slave closes yields EIO.
                    if (err == error.InputOutput) {
                        log.info("pane {} shell exited (EIO on PTY master)", .{pane.id});
                        pane.handleShellExited();
                        break;
                    }
                    log.warn("read error: {}", .{err});
                    continue;
                };

                if (bytes_read == 0) {
                    log.info("pane {} shell exited (EOF on PTY master)", .{pane.id});
                    pane.handleShellExited();
                    break;
                }

                const data = buffer[0..bytes_read];

                // Append to capture ring buffer for capture-pane
                pane.capture_mutex.lock();
                for (data) |b| {
                    pane.capture_buffer[pane.capture_tail] = b;
                    pane.capture_tail = (pane.capture_tail + 1) % CAPTURE_BUFFER_SIZE;
                    if (pane.capture_len < CAPTURE_BUFFER_SIZE) pane.capture_len += 1;
                }
                pane.capture_mutex.unlock();

                // Frame as output message and broadcast to all connected clients
                pane.clients_mutex.lock();
                defer pane.clients_mutex.unlock();

                var i: usize = 0;
                while (i < pane.clients.items.len) {
                    const client = pane.clients.items[i];
                    client.sendOutput(data) catch |err| {
                        log.debug("failed to send to client: {}", .{err});
                        // Remove dead client
                        _ = pane.clients.orderedRemove(i);
                        continue;
                    };
                    i += 1;
                }
            } else if (n > 0 and (master_revents & (posix.POLL.HUP | posix.POLL.ERR)) != 0) {
                log.info("pane {} shell exited (HUP/ERR on PTY master)", .{pane.id});
                pane.handleShellExited();
                break;
            }
        }

        log.debug("pane {} read thread exiting", .{pane.id});
    }

    pub fn addClient(self: *Pane, client: *Client) void {
        self.clients_mutex.lock();
        defer self.clients_mutex.unlock();
        self.clients.append(self.alloc, client) catch |err| {
            log.warn("failed to add client: {}", .{err});
        };
    }

    pub fn removeClient(self: *Pane, client: *Client) void {
        self.clients_mutex.lock();
        defer self.clients_mutex.unlock();

        if (std.mem.indexOfScalar(*Client, self.clients.items, client)) |i| {
            _ = self.clients.orderedRemove(i);
        }
    }

    fn handleShellExited(pane: *Pane) void {
        pane.dead = true;

        if (pane.daemon) |daemon| {
            daemon.removeDeadPane(pane);
        }

        pane.clients_mutex.lock();
        var j: usize = 0;
        while (j < pane.clients.items.len) {
            const client = pane.clients.items[j];
            client.sendSessionEnded() catch |err| {
                log.debug("failed to send session_ended to client: {}", .{err});
                _ = pane.clients.orderedRemove(j);
                continue;
            };
            j += 1;
        }
        pane.clients_mutex.unlock();
    }

    pub fn write(self: *Pane, data: []const u8) !void {
        if (self.dead or self.shell_process == null) return;
        _ = try posix.write(self.pty.master, data);
    }

    pub fn resize(self: *Pane, rows: u16, cols: u16) !void {
        try self.pty.setSize(.{
            .ws_row = rows,
            .ws_col = cols,
            .ws_xpixel = cols * 8,
            .ws_ypixel = rows * 16,
        });
    }

    /// Return a copy of the pane's captured output (for capture-pane). Caller owns the returned slice.
    pub fn getCapture(self: *Pane, alloc: Allocator) ![]const u8 {
        self.capture_mutex.lock();
        defer self.capture_mutex.unlock();
        if (self.capture_len == 0) return &[0]u8{};
        const out = try alloc.alloc(u8, self.capture_len);
        const start = if (self.capture_len == CAPTURE_BUFFER_SIZE)
            self.capture_tail
        else
            0;
        for (0..self.capture_len) |i| {
            out[i] = self.capture_buffer[(start + i) % CAPTURE_BUFFER_SIZE];
        }
        return out;
    }
};

/// A connected ghostty client
const Client = struct {
    stream: std.net.Stream,
    pane: *Pane,
    /// Mutex for sending data to client
    send_mutex: std.Thread.Mutex = .{},
    alloc: Allocator,
    /// Buffer for encoding outbound messages
    send_buffer: [PROTOCOL_BUFFER_SIZE]u8 = undefined,

    pub fn init(alloc: Allocator, stream: std.net.Stream, pane: *Pane) ?*Client {
        const self = alloc.create(Client) catch return null;
        self.* = .{
            .stream = stream,
            .pane = pane,
            .alloc = alloc,
        };
        return self;
    }

    pub fn deinit(self: *Client) void {
        self.pane.removeClient(self);
        self.stream.close();
        self.alloc.destroy(self);
    }

    /// Send protocol version and initial resize to new client
    pub fn sendWelcome(self: *Client) !void {
        self.send_mutex.lock();
        defer self.send_mutex.unlock();

        // Send protocol version as a single byte (for simplicity, before full framing)
        try self.stream.writeAll(&[1]u8{ghosd_protocol.PROTOCOL_VERSION});

        // Send initial terminal size
        var resize_payload: [4]u8 = undefined;
        const payload = try ghosd_protocol.encodeResizePayload(&resize_payload, DEFAULT_ROWS, DEFAULT_COLS);
        const encoded_len = try ghosd_protocol.encodeMessage(&self.send_buffer, .resize, payload);
        try self.stream.writeAll(self.send_buffer[0..encoded_len]);
    }

    /// Send PTY output to client (framed as output message)
    pub fn sendOutput(self: *Client, data: []const u8) !void {
        self.send_mutex.lock();
        defer self.send_mutex.unlock();

        const encoded_len = try ghosd_protocol.encodeMessage(&self.send_buffer, .output, data);
        try self.stream.writeAll(self.send_buffer[0..encoded_len]);
    }

    /// Notify client that the remote shell has exited. Client should close the pane.
    pub fn sendSessionEnded(self: *Client) !void {
        self.send_mutex.lock();
        defer self.send_mutex.unlock();

        const encoded_len = try ghosd_protocol.encodeMessage(&self.send_buffer, .session_ended, &[0]u8{});
        try self.stream.writeAll(self.send_buffer[0..encoded_len]);
    }

    /// Handle client messages - parse framed protocol and dispatch
    pub fn handleInput(self: *Client) void {
        var read_buffer: [PROTOCOL_BUFFER_SIZE]u8 = undefined;
        var read_len: usize = 0; // Bytes valid in read_buffer

        // Server sends version+resize to client on connect (in sendWelcome).
        // Client (ghostty) sends framed input/resize messages to server.
        // So we just read framed messages here.
        client_loop: while (true) {
            // Read until we have full header (5 bytes)
            while (read_len < ghosd_protocol.HEADER_SIZE) {
                const n = self.stream.read(read_buffer[read_len..ghosd_protocol.HEADER_SIZE]) catch |err| {
                    if (err == error.ConnectionResetByPeer or err == error.BrokenPipe) break :client_loop;
                    log.warn("client read error: {}", .{err});
                    break :client_loop;
                };
                if (n == 0) break :client_loop;
                read_len += n;
            }

            if (read_len < ghosd_protocol.HEADER_SIZE) break;

            const header = ghosd_protocol.decodeHeader(read_buffer[0..ghosd_protocol.HEADER_SIZE]) catch |err| {
                log.warn("invalid message header: {}", .{err});
                break;
            };

            // total_msg_len = header (5) + payload. Note: header.payload_len excludes the type byte
            const total_msg_len = ghosd_protocol.HEADER_SIZE + header.payload_len;
            if (total_msg_len > PROTOCOL_BUFFER_SIZE) {
                log.warn("message too large: {}", .{header.payload_len});
                break;
            }

            // Read payload if needed
            while (read_len < total_msg_len) {
                const n = self.stream.read(read_buffer[read_len..total_msg_len]) catch |err| {
                    if (err == error.ConnectionResetByPeer or err == error.BrokenPipe) break :client_loop;
                    log.warn("client read error: {}", .{err});
                    break :client_loop;
                };
                if (n == 0) break :client_loop;
                read_len += n;
            }

            if (read_len < total_msg_len) break;

            const payload = read_buffer[ghosd_protocol.HEADER_SIZE..total_msg_len];

            // Handle message by type
            switch (header.msg_type) {
                .input => {
                    self.pane.write(payload) catch |err| {
                        log.warn("failed to write to pane: {}", .{err});
                    };
                },
                .resize => {
                    const size = ghosd_protocol.decodeResizePayload(payload) catch |err| {
                        log.warn("invalid resize payload: {}", .{err});
                        read_len = 0;
                        continue :client_loop;
                    };
                    self.pane.resize(size.rows, size.cols) catch |err| {
                        log.warn("failed to resize pane: {}", .{err});
                    };
                },
                .ping => {
                    // Respond with pong
                    self.send_mutex.lock();
                    const encoded_len = ghosd_protocol.encodeMessage(&self.send_buffer, .pong, "") catch {
                        self.send_mutex.unlock();
                        read_len = 0;
                        continue :client_loop;
                    };
                    self.stream.writeAll(self.send_buffer[0..encoded_len]) catch |err| {
                        log.debug("failed to send pong: {}", .{err});
                    };
                    self.send_mutex.unlock();
                },
                .output, .pong, .session_ended => {
                    // These are server->client, ignore if received from client
                    log.debug("unexpected message type from client: {}", .{header.msg_type});
                },
            }

            // Shift remaining data (if any) and continue
            if (read_len > total_msg_len) {
                @memcpy(read_buffer[0..], read_buffer[total_msg_len..read_len]);
                read_len -= total_msg_len;
            } else {
                read_len = 0;
            }
        }
    }
};

/// The ghosd daemon state
const Daemon = struct {
    alloc: Allocator,
    port: u16,
    bind_address: []const u8,
    /// TCP listener for Ghostty --connect
    listener: ?std.net.Server = null,
    /// Unix socket for local ghosd new/attach
    unix_listener: ?std.net.Server = null,
    socket_path_owned: ?[]const u8 = null,
    /// All panes (owned); sessions maps name -> pane
    panes: std.ArrayListUnmanaged(*Pane) = .{},
    sessions: std.StringHashMap(*Pane) = undefined,
    panes_mutex: std.Thread.Mutex = .{},
    next_pane_id: usize = 0,
    resources_dir: ?[]const u8 = null,

    pub fn init(alloc: Allocator, port: u16, bind_address: []const u8) !*Daemon {
        const self = try alloc.create(Daemon);
        errdefer alloc.destroy(self);

        self.* = .{
            .alloc = alloc,
            .port = port,
            .bind_address = bind_address,
            .panes = try std.ArrayListUnmanaged(*Pane).initCapacity(alloc, 0),
            .sessions = std.StringHashMap(*Pane).init(alloc),
        };

        return self;
    }

    pub fn deinit(self: *Daemon) void {
        if (self.listener) |*listener| {
            listener.deinit();
            self.listener = null;
        }
        if (self.unix_listener) |*ul| {
            ul.deinit();
            self.unix_listener = null;
        }
        if (self.socket_path_owned) |path| {
            self.alloc.free(path);
            self.socket_path_owned = null;
        }

        self.panes_mutex.lock();
        for (self.panes.items) |p| {
            p.deinit();
        }
        self.panes.deinit(self.alloc);
        var kit = self.sessions.keyIterator();
        while (kit.next()) |k| self.alloc.free(k.*);
        self.sessions.deinit();
        self.panes_mutex.unlock();

        if (self.resources_dir) |rd| self.alloc.free(rd);
        self.alloc.destroy(self);
    }

    pub fn run(self: *Daemon) !void {
        log.info("daemon starting port={d}", .{self.port});

        // Create default pane for TCP (Ghostty --connect) backward compat
        {
            const result = try self.getOrCreateSession("default");
            if (result.old_capture) |cap| self.alloc.free(cap);
        }

        // TCP listener for Ghostty --connect
        const address = try std.net.Address.parseIp(self.bind_address, self.port);
        var server = try address.listen(.{});
        self.listener = server;

        log.info("ghosd listening on {s}:{}", .{ self.bind_address, self.port });
        log.info("connect with: ghostty --connect=localhost:{}", .{self.port});

        // Unix socket for local ghosd new/attach
        self.socket_path_owned = getDefaultSocketPath(self.alloc) catch |err| blk: {
            log.warn("failed to get socket path: {}", .{err});
            break :blk null;
        };
        if (self.socket_path_owned) |socket_path| {
            const dir_ok = blk: {
                ensureSocketDir(self.alloc, socket_path) catch |err| {
                    log.warn("failed to create socket dir: {}", .{err});
                    break :blk false;
                };
                break :blk true;
            };
            if (dir_ok) {
                // Remove stale socket file from a previous daemon run
                std.fs.cwd().deleteFile(socket_path) catch {};
                if (std.net.Address.initUnix(socket_path)) |unix_addr| {
                    const listen_ok = blk: {
                        const unix_server = unix_addr.listen(.{}) catch |err| {
                            log.warn("failed to listen on Unix socket: {}", .{err});
                            break :blk false;
                        };
                        self.unix_listener = unix_server;
                        log.info("ghosd Unix socket: {s}", .{socket_path});
                        var unix_thread = std.Thread.spawn(.{}, unixAcceptLoop, .{self}) catch |err| {
                            log.warn("failed to spawn Unix accept thread: {}", .{err});
                            break :blk false;
                        };
                        unix_thread.detach();
                        break :blk true;
                    };
                    _ = listen_ok;
                } else |err| {
                    log.warn("failed to init Unix address: {}", .{err});
                }
            }
        }

        // TCP accept loop
        while (server.accept()) |conn| {
            log.info("client connected from {any}", .{conn.address});

            self.panes_mutex.lock();
            const target_pane = blk: {
                const p = self.sessions.get("default") orelse {
                    self.panes_mutex.unlock();
                    conn.stream.close();
                    continue;
                };
                if (p.dead) {
                    self.panes_mutex.unlock();
                    conn.stream.close();
                    continue;
                }
                break :blk p;
            };
            self.panes_mutex.unlock();

            const client = Client.init(self.alloc, conn.stream, target_pane) orelse {
                conn.stream.close();
                continue;
            };

            target_pane.addClient(client);

            client.sendWelcome() catch |err| {
                log.warn("failed to send welcome to client: {}", .{err});
                client.deinit();
                continue;
            };

            var client_thread = std.Thread.spawn(.{}, clientHandler, .{client}) catch |err| {
                log.warn("failed to spawn client thread: {}", .{err});
                client.deinit();
                continue;
            };
            client_thread.detach();
        } else |err| {
            log.err("server accept error: {}", .{err});
        }
    }

    const SessionResult = struct {
        pane: *Pane,
        /// Captured scrollback from a dead pane that was replaced.
        /// Caller owns this slice and must free it with the daemon allocator.
        old_capture: ?[]const u8 = null,
        /// The previous session's shell had exited (dead pane was replaced).
        was_dead: bool = false,
        /// A brand-new session was created (true for both dead-replacement and first-time).
        is_new: bool = false,
    };

    fn getOrCreateSession(self: *Daemon, name: []const u8) !SessionResult {
        var old_capture: ?[]const u8 = null;
        var was_dead = false;

        self.panes_mutex.lock();
        if (self.sessions.get(name)) |existing| {
            if (!existing.dead) {
                self.panes_mutex.unlock();
                return .{ .pane = existing };
            }
            // Pane is dead; extract its scrollback before replacing it.
            was_dead = true;
            log.info("session \"{s}\" has dead pane, replacing", .{name});
            self.panes_mutex.unlock();

            // Grab scrollback from the dead pane (outside the mutex).
            old_capture = existing.getCapture(self.alloc) catch |err| blk: {
                log.warn("failed to get capture from dead pane: {}", .{err});
                break :blk null;
            };
            // Zero-length captures are not useful.
            if (old_capture != null and old_capture.?.len == 0) {
                old_capture = null;
            }

            // Clean up the dead pane. The sessions map entry will be
            // overwritten below with the new pane via getPtr.
            existing.deinit();
        } else {
            self.panes_mutex.unlock();
        }

        const pane = try Pane.init(self.alloc, self.next_pane_id);
        self.next_pane_id += 1;
        errdefer pane.deinit();
        pane.daemon = self;

        try pane.startShell(self.resources_dir);

        self.panes_mutex.lock();
        defer self.panes_mutex.unlock();
        self.panes.append(self.alloc, pane) catch |err| {
            pane.deinit();
            return err;
        };

        if (was_dead) {
            // The key already exists in the map from the dead session.
            // Just overwrite the value pointer; no new key allocation needed.
            const ptr = self.sessions.getPtr(name).?;
            ptr.* = pane;
        } else {
            const name_owned = try self.alloc.dupe(u8, name);
            self.sessions.put(name_owned, pane) catch |err| {
                _ = self.panes.orderedRemove(self.panes.items.len - 1);
                pane.deinit();
                self.alloc.free(name_owned);
                return err;
            };
        }
        return .{
            .pane = pane,
            .old_capture = old_capture,
            .was_dead = was_dead,
            .is_new = true,
        };
    }

    /// Remove a dead pane from the panes list (but keep it in the sessions
    /// map so its capture buffer remains accessible for scrollback replay).
    /// Called from the pane's read thread when the shell exits.
    fn removeDeadPane(self: *Daemon, pane: *Pane) void {
        self.panes_mutex.lock();
        defer self.panes_mutex.unlock();

        // Remove from panes list only; the sessions map entry is kept
        // so that getOrCreateSession can extract the scrollback later.
        for (self.panes.items, 0..) |p, i| {
            if (p == pane) {
                log.info("pane {} shell exited, keeping dead session for scrollback", .{pane.id});
                _ = self.panes.orderedRemove(i);
                break;
            }
        }
    }

    fn unixAcceptLoop(self: *Daemon) void {
        var unix_server = self.unix_listener orelse return;
        while (unix_server.accept()) |conn| {
            const stream = conn.stream;
            var buf: [4096]u8 = undefined;
            var len: usize = 0;
            while (len < buf.len) {
                const n = stream.read(buf[len..]) catch break;
                if (n == 0) break;
                len += n;
                if (mem.indexOfScalar(u8, buf[0..len], '\n')) |i| {
                    len = i;
                    break;
                }
            }
            const line = std.mem.trim(u8, buf[0..len], &std.ascii.whitespace);
            if (line.len == 0) {
                stream.close();
                continue;
            }

            // One-shot: send-keys, capture-pane
            if (mem.startsWith(u8, line, "send-keys ")) {
                const rest = line["send-keys ".len..];
                const first_space = mem.indexOfScalar(u8, rest, ' ');
                const name = if (first_space) |i| rest[0..i] else rest;
                const keys = if (first_space) |i| std.mem.trim(u8, rest[i + 1 ..], &std.ascii.whitespace) else "";
                if (name.len == 0) {
                    stream.writeAll("error send-keys requires session name\n") catch {};
                    stream.close();
                    continue;
                }
                self.panes_mutex.lock();
                const send_pane = self.sessions.get(name);
                self.panes_mutex.unlock();
                if (send_pane == null or send_pane.?.dead) {
                    log.debug("unix send-keys session not found={s}", .{name});
                    stream.writeAll("error session not found\n") catch {};
                    stream.close();
                    continue;
                }
                send_pane.?.write(keys) catch |err| {
                    log.warn("send-keys write failed: {}", .{err});
                    stream.writeAll("error write failed\n") catch {};
                    stream.close();
                    continue;
                };
                log.debug("unix send-keys session={s} len={d}", .{ name, keys.len });
                stream.writeAll("ok\n") catch {};
                stream.close();
                continue;
            }
            if (mem.startsWith(u8, line, "capture-pane ")) {
                const name = std.mem.trim(u8, line["capture-pane ".len..], &std.ascii.whitespace);
                if (name.len == 0) {
                    stream.writeAll("error capture-pane requires session name\n") catch {};
                    stream.close();
                    continue;
                }
                self.panes_mutex.lock();
                const cap_pane = self.sessions.get(name);
                self.panes_mutex.unlock();
                if (cap_pane == null or cap_pane.?.dead) {
                    log.debug("unix capture-pane session not found={s}", .{name});
                    stream.writeAll("error session not found\n") catch {};
                    stream.close();
                    continue;
                }
                const content = cap_pane.?.getCapture(self.alloc) catch |err| {
                    log.warn("capture-pane getCapture failed: {}", .{err});
                    stream.writeAll("error capture failed\n") catch {};
                    stream.close();
                    continue;
                };
                defer self.alloc.free(content);
                log.debug("unix capture-pane session={s} len={d}", .{ name, content.len });
                stream.writeAll("ok\n") catch {};
                stream.writeAll(content) catch {};
                stream.close();
                continue;
            }

            var session_result: SessionResult = undefined;
            var session_name: []const u8 = "";
            var was_attach = false;

            if (mem.startsWith(u8, line, "new ")) {
                const rest = line["new ".len..];
                const detached = mem.endsWith(u8, rest, " --detached");
                const name = std.mem.trim(u8, if (detached) rest[0 .. rest.len - " --detached".len] else rest, &std.ascii.whitespace);
                if (name.len == 0) {
                    stream.close();
                    continue;
                }
                if (detached) {
                    const result = self.getOrCreateSession(name) catch |err| {
                        log.warn("unix new --detached failed: {}", .{err});
                        stream.close();
                        continue;
                    };
                    if (result.old_capture) |cap| self.alloc.free(cap);
                    log.debug("unix new --detached session={s}", .{name});
                    stream.writeAll("ok\n") catch {};
                    stream.close();
                    continue;
                }
                session_result = self.getOrCreateSession(name) catch |err| {
                    log.warn("unix new session failed: {}", .{err});
                    stream.close();
                    continue;
                };
                session_name = name;
                log.debug("unix new session={s}", .{name});
            } else if (mem.startsWith(u8, line, "attach ")) {
                const name = line["attach ".len..];
                if (name.len == 0) {
                    stream.close();
                    continue;
                }
                // attach uses getOrCreateSession so that dead and
                // non-existent sessions get a fresh shell automatically.
                session_result = self.getOrCreateSession(name) catch |err| {
                    log.warn("unix attach session failed: {}", .{err});
                    stream.close();
                    continue;
                };
                session_name = name;
                was_attach = true;
                log.debug("unix attach session={s}", .{name});
            } else {
                stream.close();
                continue;
            }

            defer if (session_result.old_capture) |cap| self.alloc.free(cap);

            const target_pane = session_result.pane;
            const client = Client.init(self.alloc, stream, target_pane) orelse {
                stream.close();
                continue;
            };
            // Send welcome and replay scrollback BEFORE adding client to
            // the pane's live output list, so replay is not interleaved.
            client.sendWelcome() catch |err| {
                log.warn("failed to send welcome: {}", .{err});
                client.deinit();
                continue;
            };

            // If the previous session's shell had exited, replay its
            // scrollback so the user sees what was on screen before.
            if (session_result.old_capture) |old_cap| {
                log.debug("replaying {d} bytes of dead pane scrollback to client", .{old_cap.len});
                client.sendOutput(old_cap) catch |err| {
                    log.warn("failed to send dead pane scrollback: {}", .{err});
                };
            }

            // Show a status message explaining what happened.
            if (session_result.is_new) {
                var msg_buf: [256]u8 = undefined;
                const msg = if (session_result.was_dead)
                    std.fmt.bufPrint(&msg_buf, "\r\n[ghosd] shell exited, starting new session \"{s}\"\r\n", .{session_name}) catch null
                else if (was_attach)
                    std.fmt.bufPrint(&msg_buf, "\r\n[ghosd] session \"{s}\" not found, creating new session\r\n", .{session_name}) catch null
                else
                    null;
                if (msg) |m| {
                    client.sendOutput(m) catch |err| {
                        log.warn("failed to send status message: {}", .{err});
                    };
                }
            }

            // Replay the new pane's capture buffer (scrollback, prompt).
            if (target_pane.getCapture(self.alloc)) |capture| {
                defer if (capture.len > 0) self.alloc.free(capture);
                if (capture.len > 0) {
                    log.debug("replaying {d} bytes of scrollback to client", .{capture.len});
                    client.sendOutput(capture) catch |err| {
                        log.warn("failed to send capture replay: {}", .{err});
                    };
                }
            } else |err| {
                log.warn("failed to get capture for replay: {}", .{err});
            }
            target_pane.addClient(client);
            var client_thread = std.Thread.spawn(.{}, clientHandler, .{client}) catch |err| {
                log.warn("failed to spawn client thread: {}", .{err});
                client.deinit();
                continue;
            };
            client_thread.detach();
        } else |_| {}
    }

    fn clientHandler(client: *Client) void {
        client.handleInput();
        client.deinit();
    }
};

fn parseArgs(alloc: Allocator) !Args {
    var port: u16 = DEFAULT_PORT;
    var bind_address: []const u8 = DEFAULT_BIND;

    var iter = try std.process.argsWithAllocator(alloc);
    defer iter.deinit();

    // Skip program name
    _ = iter.next();

    // Check for subcommands as first argument
    const first_arg = iter.next();
    if (first_arg) |arg| {
        if (mem.eql(u8, arg, "new")) {
            const name = iter.next() orelse {
                std.log.err("ghosd new requires a name argument", .{});
                std.log.err("Usage: ghosd new <name> [--detached]", .{});
                return error.MissingName;
            };
            const detached = if (iter.next()) |a| mem.eql(u8, a, "--detached") else false;
            return .{ .new = .{ .name = name, .detached = detached } };
        }
        if (mem.eql(u8, arg, "send-keys")) {
            const name = iter.next() orelse {
                std.log.err("ghosd send-keys requires session name and keys", .{});
                std.log.err("Usage: ghosd send-keys <name> <keys>...", .{});
                return error.MissingSendKeysArgs;
            };
            var keys_parts = try std.ArrayList([]const u8).initCapacity(alloc, 8);
            defer keys_parts.deinit(alloc);
            while (iter.next()) |k| try keys_parts.append(alloc, k);
            const keys = if (keys_parts.items.len == 0) "" else if (keys_parts.items.len == 1) keys_parts.items[0] else std.mem.join(alloc, " ", keys_parts.items) catch "";
            return .{ .send_keys = .{ .name = name, .keys = keys, .keys_owned = if (keys_parts.items.len > 1) keys else null } };
        }
        if (mem.eql(u8, arg, "capture-pane")) {
            const name = iter.next() orelse {
                std.log.err("ghosd capture-pane requires a name argument", .{});
                std.log.err("Usage: ghosd capture-pane <name>", .{});
                return error.MissingName;
            };
            return .{ .capture_pane = .{ .name = name } };
        }
        if (mem.eql(u8, arg, "attach")) {
            const name = iter.next() orelse {
                std.log.err("ghosd attach requires a name argument", .{});
                std.log.err("Usage: ghosd attach <name>", .{});
                return error.MissingName;
            };
            return .{ .attach = .{ .name = name } };
        }
        if (mem.eql(u8, arg, "ssh")) {
            const remote = iter.next() orelse {
                std.log.err("ghosd ssh requires a remote argument", .{});
                std.log.err("Usage: ghosd ssh <remote>", .{});
                return error.MissingRemote;
            };
            return .{ .ssh = .{ .remote = remote } };
        }

        // Only "start" and flag-style args are valid here; reject unknown subcommands.
        if (!mem.eql(u8, arg, "start") and !mem.startsWith(u8, arg, "-")) {
            std.log.err("unknown command: {s}", .{arg});
            std.log.err("Run 'ghosd --help' for usage.", .{});
            return error.UnknownCommand;
        }

        // start or daemon args: process first arg and remaining
        var args_list = std.ArrayList([]const u8).empty;
        try args_list.append(alloc, arg);
        while (iter.next()) |a| try args_list.append(alloc, a);

        const is_start = mem.eql(u8, arg, "start");

        var i: usize = 0;
        while (i < args_list.items.len) : (i += 1) {
            const daemon_arg = args_list.items[i];
            if (mem.startsWith(u8, daemon_arg, "--port=")) {
                const port_str = daemon_arg["--port=".len..];
                port = std.fmt.parseInt(u16, port_str, 10) catch |err| {
                    std.log.err("invalid port: {s}", .{port_str});
                    args_list.deinit(alloc);
                    return err;
                };
            } else if (mem.startsWith(u8, daemon_arg, "--bind=")) {
                bind_address = try alloc.dupe(u8, daemon_arg["--bind=".len..]);
            } else if (mem.eql(u8, daemon_arg, "--port") or mem.eql(u8, daemon_arg, "-p")) {
                i += 1;
                const port_str = if (i < args_list.items.len) args_list.items[i] else {
                    std.log.err("--port requires an argument", .{});
                    args_list.deinit(alloc);
                    return error.MissingPort;
                };
                port = std.fmt.parseInt(u16, port_str, 10) catch |err| {
                    std.log.err("invalid port: {s}", .{port_str});
                    args_list.deinit(alloc);
                    return err;
                };
            } else if (mem.eql(u8, daemon_arg, "--bind") or mem.eql(u8, daemon_arg, "-b")) {
                i += 1;
                bind_address = if (i < args_list.items.len) try alloc.dupe(u8, args_list.items[i]) else {
                    std.log.err("--bind requires an argument", .{});
                    args_list.deinit(alloc);
                    return error.MissingBind;
                };
            } else if (mem.eql(u8, daemon_arg, "--help") or mem.eql(u8, daemon_arg, "-h")) {
                printHelp();
                args_list.deinit(alloc);
                posix.exit(0);
            } else if (mem.eql(u8, daemon_arg, "--version") or mem.eql(u8, daemon_arg, "-v")) {
                const version_text = build_options.app_version_string;
                var buffer: [256]u8 = undefined;
                var stdout_writer = std.fs.File.stdout().writer(&buffer);
                const stdout = &stdout_writer.interface;
                stdout.print("ghosd {s}\n", .{version_text}) catch {};
                stdout.flush() catch {};
                args_list.deinit(alloc);
                posix.exit(0);
            }
            // --terminal-id is accepted but unused for now (for remote ghosd invoked by ghosd ssh)
        }
        args_list.deinit(alloc);
        if (is_start) {
            return .{ .start = .{ .port = port, .bind_address = bind_address } };
        }
        return .{ .daemon = .{ .port = port, .bind_address = bind_address } };
    }

    return .{ .daemon = .{ .port = port, .bind_address = bind_address } };
}

fn printHelp() void {
    const help_text =
        \\ghosd - The Ghostty daemon (tmux-like local server)
        \\
        \\Usage:
        \\  ghosd [options]                    Run daemon (hosts all shells)
        \\  ghosd start [options]              Same as above (explicit)
        \\  ghosd new <name> [--detached]      Create named session and attach (or create only if --detached)
        \\  ghosd attach <name>               Attach to existing named session (mandatory name)
        \\  ghosd send-keys <name> <keys>...   Send keys to session (one-shot)
        \\  ghosd capture-pane <name>         Print pane output to stdout (one-shot)
        \\  ghosd ssh <remote>                Switch current pane to remote (Ghostty manages SSH)
        \\
        \\Daemon options:
        \\  --port=PORT, -p PORT    Port to listen on (default: 12345)
        \\  --bind=ADDR, -b ADDR   Address to bind to (default: 0.0.0.0)
        \\  --help, -h              Show this help
        \\
        \\ghosd new / attach:
        \\  Connects to the local ghosd daemon (starting it if needed), then creates a
        \\  new named session (new) or attaches to an existing one (attach). Uses a
        \\  Unix socket at $XDG_RUNTIME_DIR/ghosd/socket or /tmp/ghosd-<uid>/socket.
        \\
        \\Keyboard shortcuts (while attached):
        \\  Ctrl+B, d          Detach from session (session keeps running)
        \\  Ctrl+B, r          Refresh screen (clear + replay captured output)
        \\  Ctrl+B, Ctrl+B     Send literal Ctrl+B
        \\
        \\ghosd ssh:
        \\  Emits OSC 555;<remote> to tell Ghostty to switch the current pane to the
        \\  named remote. Ghostty manages the SSH connection, runs ghosd on the remote,
        \\  and handles reconnects. Configure remotes in Ghostty config (remote-host, etc).
        \\  If <remote> is not configured, it is used as the hostname.
        \\
        \\Connect to daemon: ghostty --connect=HOST:PORT
        \\
    ;
    var buffer: [2048]u8 = undefined;
    var stdout_writer = std.fs.File.stdout().writer(&buffer);
    const stdout = &stdout_writer.interface;
    stdout.writeAll(help_text) catch {};
    stdout.flush() catch {};
}

/// Try to connect to the local daemon Unix socket. Returns the stream or error.
fn connectToLocalDaemon(socket_path: []const u8) !std.net.Stream {
    return std.net.connectUnixSocket(socket_path);
}

/// Start the local daemon in the background (if not already running), then connect.
/// Waits up to ~5s for the socket to appear.
fn connectToLocalDaemonOrStart(alloc: Allocator, socket_path: []const u8) !std.net.Stream {
    const timeout_ns = 5 * std.time.ns_per_s;
    const poll_interval_ns = 50 * std.time.ns_per_ms;
    var elapsed: i64 = 0;
    while (elapsed < timeout_ns) {
        if (connectToLocalDaemon(socket_path)) |stream| {
            log.debug("client connected to daemon", .{});
            return stream;
        } else |_| {}
        // Try to start daemon on first failure
        if (elapsed == 0) {
            log.debug("client starting daemon", .{});
            var self_buf: [std.fs.max_path_bytes]u8 = undefined;
            const self_path = std.fs.selfExePath(&self_buf) catch break;
            var child = std.process.Child.init(&.{self_path}, alloc);
            child.stdin_behavior = .Ignore;
            child.stdout_behavior = .Ignore;
            child.stderr_behavior = .Ignore;
            child.spawn() catch break;
            child.stdin = null;
            child.stdout = null;
            child.stderr = null;
        }
        std.Thread.sleep(poll_interval_ns);
        elapsed += poll_interval_ns;
    }
    return connectToLocalDaemon(socket_path);
}

/// Write a formatted message to stderr (for user-visible client status messages).
fn stderrMsg(comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch return;
    _ = posix.write(posix.STDERR_FILENO, msg) catch {};
}

fn stdoutMsg(comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch return;
    _ = posix.write(posix.STDOUT_FILENO, msg) catch {};
}

/// Format a byte slice as a human-readable escaped string for debug logging.
/// Printable ASCII is rendered as-is; common control chars use named escapes
/// (\n, \r, \t, \\); everything else uses \xHH notation.
fn fmtBytesEscaped(data: []const u8, out: []u8) []const u8 {
    var pos: usize = 0;
    for (data) |b| {
        switch (b) {
            '\n' => pos = appendLiteral(out, pos, "\\n"),
            '\r' => pos = appendLiteral(out, pos, "\\r"),
            '\t' => pos = appendLiteral(out, pos, "\\t"),
            '\\' => pos = appendLiteral(out, pos, "\\\\"),
            0x20...0x5b, 0x5d...0x7e => {
                if (pos < out.len) {
                    out[pos] = b;
                    pos += 1;
                }
            },
            else => {
                // \xFF format
                const hex = "0123456789ABCDEF";
                if (pos + 4 <= out.len) {
                    out[pos] = '\\';
                    out[pos + 1] = 'x';
                    out[pos + 2] = hex[b >> 4];
                    out[pos + 3] = hex[b & 0x0F];
                    pos += 4;
                }
            },
        }
    }
    return out[0..pos];
}

fn appendLiteral(out: []u8, pos: usize, literal: []const u8) usize {
    var p = pos;
    for (literal) |c| {
        if (p < out.len) {
            out[p] = c;
            p += 1;
        }
    }
    return p;
}

/// Put stdin in raw mode; returns previous termios. Call restoreStdinTermios to restore.
fn rawStdin() !posix.termios {
    const fd = posix.STDIN_FILENO;
    const term = try posix.tcgetattr(fd);
    var raw = term;
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;
    try posix.tcsetattr(fd, .FLUSH, raw);
    return term;
}

/// Restore stdin termios (e.g. after rawStdin).
fn restoreStdinTermios(term: posix.termios) void {
    posix.tcsetattr(posix.STDIN_FILENO, .NOW, term) catch {};
}

/// Ctrl+B is the prefix key for client shortcuts (like tmux's Ctrl+B).
const PREFIX_KEY: u8 = 0x02; // Ctrl+B (legacy encoding)
/// Kitty keyboard protocol encodes Ctrl+B as CSI 98;5u ("\x1B[98;5u").
const KITTY_PREFIX_SEQ = "\x1b[98;5u";

/// Check if the Kitty keyboard prefix sequence starts at position `pos` in `buf`.
fn isKittyPrefixAt(buf: []const u8, pos: usize) bool {
    if (pos + KITTY_PREFIX_SEQ.len > buf.len) return false;
    return mem.eql(u8, buf[pos..][0..KITTY_PREFIX_SEQ.len], KITTY_PREFIX_SEQ);
}

/// Run local client: send "new <name>\n" or "attach <name>\n", then pump terminal I/O.
/// Supports Ctrl+B prefix shortcuts:
///   Ctrl+B, d  - detach from session (session keeps running)
///   Ctrl+B, r  - refresh screen (clear + replay captured buffer)
///   Ctrl+B, Ctrl+B - send literal Ctrl+B
fn runLocalClient(alloc: Allocator, stream: std.net.Stream, command: []const u8, session_name: []const u8) !void {
    defer stream.close();
    try stream.writeAll(command);
    try stream.writeAll("\n");
    log.debug("client entering runLocalClient cmd={s}", .{command});

    const saved_term = rawStdin() catch |err| {
        log.err("rawStdin failed: {}", .{err});
        return err;
    };
    log.debug("client raw mode active", .{});
    defer restoreStdinTermios(saved_term);

    var read_buf: [PROTOCOL_BUFFER_SIZE]u8 = undefined;
    var read_len: usize = 0;
    var stdin_buf: [4096]u8 = undefined;
    var prefix_active = false;

    // Server sends welcome (version + resize) then streams output. We parse and forward.
    // Read version byte first. If the server sends a text error (first byte is printable
    // ASCII rather than the binary protocol version), read the full error line and report it.
    var version_byte: [1]u8 = undefined;
    var vn: usize = 0;
    while (vn < 1) {
        const n = stream.read(version_byte[vn..]) catch return error.ConnectionClosed;
        if (n == 0) return error.ConnectionClosed;
        vn += n;
    }
    if (version_byte[0] >= 0x20 and version_byte[0] < 0x7f) {
        // Server sent a text error instead of the protocol version byte.
        var err_buf: [512]u8 = undefined;
        err_buf[0] = version_byte[0];
        var err_len: usize = 1;
        while (err_len < err_buf.len) {
            const n = stream.read(err_buf[err_len..]) catch break;
            if (n == 0) break;
            err_len += n;
            if (mem.indexOfScalar(u8, err_buf[0..err_len], '\n') != null) break;
        }
        const err_msg = mem.trim(u8, err_buf[0..err_len], &std.ascii.whitespace);
        stderrMsg("[ghosd] server: {s}\n", .{err_msg});
        return error.ServerError;
    }
    if (version_byte[0] != ghosd_protocol.PROTOCOL_VERSION) return error.ProtocolVersionMismatch;

    // Read initial resize (server sends it after version)
    while (read_len < ghosd_protocol.HEADER_SIZE) {
        const n = stream.read(read_buf[read_len..ghosd_protocol.HEADER_SIZE]) catch return error.ConnectionClosed;
        if (n == 0) return error.ConnectionClosed;
        read_len += n;
    }
    const header = ghosd_protocol.decodeHeader(read_buf[0..ghosd_protocol.HEADER_SIZE]) catch return error.InvalidMessage;
    const total_msg_len = ghosd_protocol.HEADER_SIZE + header.payload_len;
    while (read_len < total_msg_len) {
        const n = stream.read(read_buf[read_len..total_msg_len]) catch return error.ConnectionClosed;
        if (n == 0) return error.ConnectionClosed;
        read_len += n;
    }
    if (header.msg_type != .resize) {} // ignore non-resize in welcome; we're already in raw mode

    read_len = 0;

    // Notify user on stderr that we've attached
    stderrMsg("[ghosd] attached to session \"{s}\"\n", .{session_name});

    var poll_fds = [_]posix.pollfd{
        .{ .fd = posix.STDIN_FILENO, .events = posix.POLL.IN, .revents = 0 },
        .{ .fd = stream.handle, .events = posix.POLL.IN, .revents = 0 },
    };

    client_loop: while (true) {
        _ = posix.poll(&poll_fds, -1) catch break;

        // Process server messages FIRST so session_ended is handled
        // before we try to forward more input to a dead pane.
        const server_revents = poll_fds[1].revents;
        if (server_revents & posix.POLL.IN != 0) {
            while (read_len < ghosd_protocol.HEADER_SIZE) {
                const n = stream.read(read_buf[read_len..ghosd_protocol.HEADER_SIZE]) catch break :client_loop;
                if (n == 0) break :client_loop;
                read_len += n;
            }
            if (read_len < ghosd_protocol.HEADER_SIZE) break;
            const hdr = ghosd_protocol.decodeHeader(read_buf[0..ghosd_protocol.HEADER_SIZE]) catch break;
            const msg_len = ghosd_protocol.HEADER_SIZE + hdr.payload_len;
            while (read_len < msg_len) {
                const n = stream.read(read_buf[read_len..msg_len]) catch break :client_loop;
                if (n == 0) break :client_loop;
                read_len += n;
            }
            if (read_len < msg_len) break;
            const payload = read_buf[ghosd_protocol.HEADER_SIZE..msg_len];
            switch (hdr.msg_type) {
                .output => _ = posix.write(posix.STDOUT_FILENO, payload) catch {},
                .session_ended => {
                    log.info("client received session_ended, exiting", .{});
                    stdoutMsg("\r\n[ghosd] session \"{s}\" ended\r\n", .{session_name});
                    break :client_loop;
                },
                else => {},
            }
            if (read_len > msg_len) {
                @memcpy(read_buf[0..], read_buf[msg_len..read_len]);
                read_len -= msg_len;
            } else {
                read_len = 0;
            }
        } else if (server_revents & (posix.POLL.HUP | posix.POLL.ERR) != 0) {
            // Server closed the connection without sending session_ended.
            log.info("server connection closed, exiting", .{});
            stdoutMsg("\r\n[ghosd] connection to session \"{s}\" lost\r\n", .{session_name});
            break;
        }

        if (poll_fds[0].revents & posix.POLL.IN != 0) {
            const n = posix.read(posix.STDIN_FILENO, &stdin_buf) catch break;
            if (n == 0) break;

            // Process input byte-by-byte for prefix key handling
            if (n > 0) {
                var esc_buf: [4096 * 4]u8 = undefined;
                const escaped = fmtBytesEscaped(stdin_buf[0..n], &esc_buf);
                log.debug("stdin: {d} bytes: \"{s}\"", .{ n, escaped });
            }
            var i: usize = 0;
            while (i < n) {
                if (prefix_active) {
                    prefix_active = false;
                    switch (stdin_buf[i]) {
                        'd' => {
                            // Detach: close connection, session keeps running
                            log.info("detaching from session", .{});
                            stderrMsg("[ghosd] detached from session \"{s}\"\n", .{session_name});
                            break :client_loop;
                        },
                        'r' => {
                            // Refresh: clear screen and replay capture buffer
                            refreshScreen(alloc, session_name);
                            i += 1;
                            continue;
                        },
                        PREFIX_KEY => {
                            // Send literal Ctrl+B
                            var send_buf: [PROTOCOL_BUFFER_SIZE]u8 = undefined;
                            const encoded_len = ghosd_protocol.encodeMessage(&send_buf, .input, &[1]u8{PREFIX_KEY}) catch break :client_loop;
                            stream.writeAll(send_buf[0..encoded_len]) catch break :client_loop;
                            i += 1;
                            continue;
                        },
                        else => {
                            // Unknown shortcut, ignore
                            i += 1;
                            continue;
                        },
                    }
                }
                if (stdin_buf[i] == PREFIX_KEY) {
                    log.debug("PREFIX_KEY detected (legacy 0x02), activating prefix mode", .{});
                    prefix_active = true;
                    i += 1;
                    continue;
                }
                if (isKittyPrefixAt(stdin_buf[0..n], i)) {
                    log.debug("PREFIX_KEY detected (kitty CSI 98;5u), activating prefix mode", .{});
                    prefix_active = true;
                    i += KITTY_PREFIX_SEQ.len;
                    continue;
                }
                // Find the next prefix key or end of buffer to batch-send
                const start = i;
                while (i < n and stdin_buf[i] != PREFIX_KEY and !isKittyPrefixAt(stdin_buf[0..n], i)) : (i += 1) {}
                var send_buf: [PROTOCOL_BUFFER_SIZE]u8 = undefined;
                const encoded_len = ghosd_protocol.encodeMessage(&send_buf, .input, stdin_buf[start..i]) catch break :client_loop;
                stream.writeAll(send_buf[0..encoded_len]) catch break :client_loop;
            }
        }
    }
}

/// Refresh screen: connect to daemon, request capture-pane, clear terminal, replay buffer.
fn refreshScreen(alloc: Allocator, session_name: []const u8) void {
    const socket_path = getDefaultSocketPath(alloc) catch return;
    defer alloc.free(socket_path);
    const cap_stream = connectToLocalDaemon(socket_path) catch return;
    defer cap_stream.close();

    // Send capture-pane request
    const cmd = std.fmt.allocPrint(alloc, "capture-pane {s}\n", .{session_name}) catch return;
    defer alloc.free(cmd);
    cap_stream.writeAll(cmd) catch return;

    // Read response: first line is "ok\n" or "error ...\n"
    var line_buf: [4096]u8 = undefined;
    var line_len: usize = 0;
    while (line_len < line_buf.len) {
        const r = cap_stream.read(line_buf[line_len..]) catch return;
        if (r == 0) return;
        line_len += r;
        if (mem.indexOfScalar(u8, line_buf[0..line_len], '\n')) |i| {
            const line = std.mem.trim(u8, line_buf[0..i], &std.ascii.whitespace);
            if (!mem.startsWith(u8, line, "ok")) return;

            // Clear screen: reset terminal state, move cursor home, clear display
            _ = posix.write(posix.STDOUT_FILENO, "\x1b[H\x1b[2J") catch {};

            // Write any content already buffered after the "ok\n"
            const content_start = i + 1;
            if (line_len > content_start) {
                _ = posix.write(posix.STDOUT_FILENO, line_buf[content_start..line_len]) catch {};
            }
            break;
        }
    }

    // Stream remaining capture content to stdout
    while (cap_stream.read(line_buf[0..])) |r| {
        if (r == 0) break;
        _ = posix.write(posix.STDOUT_FILENO, line_buf[0..r]) catch {};
    } else |_| {}
}

fn runNew(alloc: Allocator, name: []const u8, detached: bool) !void {
    const socket_path = try getDefaultSocketPath(alloc);
    defer alloc.free(socket_path);
    log.debug("client connect", .{});
    const stream = try connectToLocalDaemonOrStart(alloc, socket_path);
    if (detached) {
        defer stream.close();
        const cmd = try std.fmt.allocPrint(alloc, "new {s} --detached", .{name});
        defer alloc.free(cmd);
        try stream.writeAll(cmd);
        try stream.writeAll("\n");
        var resp: [64]u8 = undefined;
        var n: usize = 0;
        while (n < resp.len) {
            const r = stream.read(resp[n..]) catch return error.ConnectionClosed;
            if (r == 0) return error.ConnectionClosed;
            n += r;
            if (mem.indexOfScalar(u8, resp[0..n], '\n')) |i| {
                if (mem.startsWith(u8, resp[0..i], "ok")) {
                    log.debug("client new --detached session={s}", .{name});
                    return;
                }
                return error.ServerError;
            }
        }
        return error.ServerError;
    }
    const cmd = try std.fmt.allocPrint(alloc, "new {s}", .{name});
    defer alloc.free(cmd);
    log.debug("client new session={s}", .{name});
    try runLocalClient(alloc, stream, cmd, name);
}

fn runAttach(alloc: Allocator, name: []const u8) !void {
    const socket_path = try getDefaultSocketPath(alloc);
    defer alloc.free(socket_path);
    log.debug("client connect", .{});
    const stream = try connectToLocalDaemonOrStart(alloc, socket_path);
    const cmd = try std.fmt.allocPrint(alloc, "attach {s}", .{name});
    defer alloc.free(cmd);
    log.debug("client attach session={s}", .{name});
    try runLocalClient(alloc, stream, cmd, name);
}

fn runSendKeys(alloc: Allocator, name: []const u8, keys: []const u8) !void {
    const socket_path = try getDefaultSocketPath(alloc);
    defer alloc.free(socket_path);
    log.debug("client connect send-keys", .{});
    const stream = try connectToLocalDaemonOrStart(alloc, socket_path);
    defer stream.close();
    const cmd = try std.fmt.allocPrint(alloc, "send-keys {s} {s}", .{ name, keys });
    defer alloc.free(cmd);
    try stream.writeAll(cmd);
    try stream.writeAll("\n");
    var resp: [128]u8 = undefined;
    var n: usize = 0;
    while (n < resp.len) {
        const r = stream.read(resp[n..]) catch return error.ConnectionClosed;
        if (r == 0) return error.ConnectionClosed;
        n += r;
        if (mem.indexOfScalar(u8, resp[0..n], '\n')) |i| {
            const line = std.mem.trim(u8, resp[0..i], &std.ascii.whitespace);
            if (mem.startsWith(u8, line, "ok")) {
                log.debug("client send-keys session={s} len={d}", .{ name, keys.len });
                return;
            }
            if (mem.startsWith(u8, line, "error ")) {
                log.debug("client send-keys error {s}", .{line});
                return error.ServerError;
            }
            return error.ServerError;
        }
    }
    return error.ServerError;
}

fn runCapturePane(alloc: Allocator, name: []const u8) !void {
    const socket_path = try getDefaultSocketPath(alloc);
    defer alloc.free(socket_path);
    log.debug("client connect capture-pane", .{});
    const stream = try connectToLocalDaemonOrStart(alloc, socket_path);
    defer stream.close();
    const cmd = try std.fmt.allocPrint(alloc, "capture-pane {s}", .{name});
    defer alloc.free(cmd);
    try stream.writeAll(cmd);
    try stream.writeAll("\n");
    var line_buf: [4096]u8 = undefined;
    var line_len: usize = 0;
    const stdout = std.fs.File.stdout();
    while (line_len < line_buf.len) {
        const r = stream.read(line_buf[line_len..]) catch return error.ConnectionClosed;
        if (r == 0) return error.ConnectionClosed;
        line_len += r;
        if (mem.indexOfScalar(u8, line_buf[0..line_len], '\n')) |i| {
            const line = std.mem.trim(u8, line_buf[0..i], &std.ascii.whitespace);
            if (mem.startsWith(u8, line, "error ")) {
                log.debug("client capture-pane error {s}", .{line});
                return error.ServerError;
            }
            if (!mem.startsWith(u8, line, "ok")) return error.ServerError;
            const content_start = i + 1;
            if (line_len > content_start) _ = stdout.write(line_buf[content_start..line_len]) catch {};
            break;
        }
    }
    while (stream.read(line_buf[0..])) |r| {
        if (r == 0) break;
        _ = stdout.write(line_buf[0..r]) catch {};
    } else |_| {}
    log.debug("client capture-pane session={s} done", .{name});
}

/// Emit OSC 555;<remote> to tell Ghostty to switch the current pane to the named remote.
/// Ghostty manages the SSH connection, ghosd on the remote, and reconnects.
/// Format: ESC ] 555 ; remote BEL
fn emitOsc555Remote(remote: []const u8) !void {
    var buffer: [512]u8 = undefined;
    var stdout_writer = std.fs.File.stdout().writer(&buffer);
    const stdout = &stdout_writer.interface;
    try stdout.print("\x1b]555;{s}\x07", .{remote});
    try stdout.flush();
}

/// Run ghosd ssh: emit OSC 555;<remote> and exit. Ghostty receives the OSC,
/// resolves the remote (from config or treats it as hostname), manages SSH,
/// runs ghosd on the remote, connects the pane, and handles reconnects.
/// On remote session exit, Ghostty disconnects and returns the pane to local.
fn runSsh(remote: []const u8) !void {
    log.info("ghosd ssh: switching to remote {s}", .{remote});
    try emitOsc555Remote(remote);
}

fn runDaemonMode(alloc: Allocator, port: u16, bind_address: []const u8) !void {
    // Create a new session so the daemon is not killed when the spawning
    // terminal closes (SIGHUP goes to the controlling terminal's process group).
    const sid = std.c.setsid();
    if (sid < 0) {
        std.log.debug("setsid() failed (already session leader?), continuing", .{});
    }

    std.log.info("ghosd starting (ghostty version {s})", .{build_options.app_version_string});

    var daemon = try Daemon.init(alloc, port, bind_address);
    defer daemon.deinit();

    var env = internal_os.getEnvMap(alloc) catch null;
    if (env) |*env_map| {
        defer env_map.deinit();
        if (env_map.get("GHOSTTY_RESOURCES_DIR")) |resources_dir| {
            daemon.resources_dir = alloc.dupe(u8, resources_dir) catch null;
        }
    }

    daemon.run() catch |err| {
        std.log.err("daemon error: {}", .{err});
        posix.exit(1);
    };
}

// (ensureRemoteGhosd, findLocalGhosdBinary, ensureRemoteGhosdByCopy moved to Ghostty ghosd_client.zig)

pub fn main() !void {
    // ghosd doesn't support Windows (requires PTY)
    if (builtin.os.tag == .windows) {
        std.log.err("ghosd does not support Windows. It requires PTY support.", .{});
        posix.exit(1);
    }

    // Ignore SIGPIPE so writing to a disconnected client returns EPIPE
    // instead of killing the daemon process.
    {
        const sa: posix.Sigaction = .{
            .handler = .{ .handler = posix.SIG.IGN },
            .mask = posix.sigemptyset(),
            .flags = 0,
        };
        posix.sigaction(posix.SIG.PIPE, &sa, null);
    }

    // Initialize minimal state - we don't need full ghostty init
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();

    const args = parseArgs(alloc) catch |err| {
        std.log.err("failed to parse arguments: {}", .{err});
        posix.exit(1);
    };

    // Set process role for log prefixing before dispatching.
    process_role = switch (args) {
        .daemon, .start => 's',
        else => 'c',
    };

    switch (args) {
        .ssh => |ssh_args| {
            runSsh(ssh_args.remote) catch |err| {
                std.log.err("ghosd ssh error: {}", .{err});
                posix.exit(1);
            };
        },
        .new => |new_args| {
            runNew(alloc, new_args.name, new_args.detached) catch |err| {
                std.log.err("ghosd new error: {}", .{err});
                posix.exit(1);
            };
        },
        .attach => |attach_args| {
            runAttach(alloc, attach_args.name) catch |err| {
                std.log.err("ghosd attach error: {}", .{err});
                posix.exit(1);
            };
        },
        .send_keys => |send_args| {
            defer if (send_args.keys_owned) |k| alloc.free(k);
            runSendKeys(alloc, send_args.name, send_args.keys) catch |err| {
                std.log.err("ghosd send-keys error: {}", .{err});
                posix.exit(1);
            };
        },
        .capture_pane => |cap_args| {
            runCapturePane(alloc, cap_args.name) catch |err| {
                std.log.err("ghosd capture-pane error: {}", .{err});
                posix.exit(1);
            };
        },
        .daemon => |daemon_args| {
            defer if (daemon_args.bind_address.ptr != DEFAULT_BIND.ptr) alloc.free(daemon_args.bind_address);
            try runDaemonMode(alloc, daemon_args.port, daemon_args.bind_address);
        },
        .start => |start_args| {
            defer if (start_args.bind_address.ptr != DEFAULT_BIND.ptr) alloc.free(start_args.bind_address);
            try runDaemonMode(alloc, start_args.port, start_args.bind_address);
        },
    }
}
