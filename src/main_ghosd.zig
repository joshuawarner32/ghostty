//! ghosd - The Ghostty daemon. A headless server that manages terminal
//! sessions with multiple panes (tmux-like) and accepts connections from
//! ghostty clients.
//!
//! Usage:
//!   ghosd [--port=PORT] [--bind=ADDRESS]     - Run daemon mode
//!   ghosd ssh <host> [ssh_args...]           - SSH mode: run ghosd on remote, forward port, connect pane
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

const log = std.log.scoped(.ghosd);

/// Mode determined by parsing command-line arguments
const Args = union(enum) {
    daemon: struct {
        port: u16,
        bind_address: []const u8,
    },
    ssh: struct {
        host: []const u8,
        ssh_args: []const []const u8,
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
    alloc: Allocator,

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

            if (n > 0 and (poll_fds[0].revents & posix.POLL.IN) != 0) {
                const bytes_read = posix.read(master_fd, &buffer) catch |err| {
                    if (err == error.ConnectionResetByPeer) break;
                    log.warn("read error: {}", .{err});
                    continue;
                };

                if (bytes_read == 0) {
                    // EOF - shell exited. Notify all connected clients so they can close.
                    pane.clients_mutex.lock();
                    var j: usize = 0;
                    while (j < pane.clients.items.len) {
                        const client = pane.clients.items[j];
                        client.sendSessionEnded() catch |err| {
                            log.debug("failed to send session_ended to client: {}", .{err});
                            // Remove dead client, don't increment j
                            _ = pane.clients.orderedRemove(j);
                            continue;
                        };
                        j += 1;
                    }
                    pane.clients_mutex.unlock();
                    break;
                }

                const data = buffer[0..bytes_read];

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

    pub fn write(self: *Pane, data: []const u8) !void {
        if (self.shell_process == null) return;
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

        self.deinit();
    }
};

/// The ghosd daemon state
const Daemon = struct {
    alloc: Allocator,
    port: u16,
    bind_address: []const u8,
    /// Zig 0.15+: StreamServer -> Server (from Address.listen())
    listener: ?std.net.Server = null,
    /// Panes in the default session (tmux-like: session contains panes)
    panes: std.ArrayListUnmanaged(*Pane) = .{},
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
        };

        return self;
    }

    pub fn deinit(self: *Daemon) void {
        if (self.listener) |*listener| {
            listener.deinit();
            self.listener = null;
        }

        self.panes_mutex.lock();
        for (self.panes.items) |p| {
            p.deinit();
        }
        self.panes.deinit(self.alloc);
        self.panes_mutex.unlock();

        if (self.resources_dir) |rd| self.alloc.free(rd);
        self.alloc.destroy(self);
    }

    pub fn run(self: *Daemon) !void {
        // Create initial pane with shell
        const pane = try Pane.init(self.alloc, self.next_pane_id);
        self.next_pane_id += 1;

        self.panes_mutex.lock();
        self.panes.append(self.alloc, pane) catch |err| {
            self.panes_mutex.unlock();
            pane.deinit();
            return err;
        };
        self.panes_mutex.unlock();

        // Start shell in the pane
        try pane.startShell(self.resources_dir);

        // Parse bind address and start TCP listener
        const address = try std.net.Address.parseIp(self.bind_address, self.port);
        var server = try address.listen(.{});
        self.listener = server;

        log.info("ghosd listening on {s}:{}", .{ self.bind_address, self.port });
        log.info("connect with: ghostty --connect=localhost:{}", .{self.port});

        // Accept connections (Zig 0.15+: accept() returns !Connection, |conn| unwraps success)
        while (server.accept()) |conn| {
            log.info("client connected from {any}", .{conn.address});

            // For now, attach to first pane. In future: session/pane selection
            const target_pane = pane;

            const client = Client.init(self.alloc, conn.stream, target_pane) orelse {
                conn.stream.close();
                continue;
            };

            target_pane.addClient(client);

            // Send welcome (protocol version + initial size) to new client
            client.sendWelcome() catch |err| {
                log.warn("failed to send welcome to client: {}", .{err});
                client.deinit();
                continue;
            };

            // Handle client in a separate thread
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

    fn clientHandler(client: *Client) void {
        client.handleInput();
    }
};

fn parseArgs(alloc: Allocator) !Args {
    var port: u16 = DEFAULT_PORT;
    var bind_address: []const u8 = DEFAULT_BIND;

    var iter = try std.process.argsWithAllocator(alloc);
    defer iter.deinit();

    // Skip program name
    _ = iter.next();

    // Check for ssh subcommand as first argument
    const first_arg = iter.next();
    if (first_arg) |arg| {
        if (mem.eql(u8, arg, "ssh")) {
            // ghosd ssh <host> [ssh_args...]
            const host = iter.next() orelse {
                std.log.err("ghosd ssh requires a host argument", .{});
                std.log.err("Usage: ghosd ssh <host> [ssh_args...]", .{});
                return error.MissingHost;
            };
            var ssh_args = std.ArrayList([]const u8).empty;
            while (iter.next()) |ssh_arg| {
                try ssh_args.append(alloc, ssh_arg);
            }
            return .{ .ssh = .{
                .host = host,
                .ssh_args = try ssh_args.toOwnedSlice(alloc),
            } };
        }

        // Not ssh - process first arg and remaining as daemon args
        var args_list = std.ArrayList([]const u8).empty;
        try args_list.append(alloc, arg);
        while (iter.next()) |a| try args_list.append(alloc, a);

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
            }
            // --terminal-id is accepted but unused for now (for remote ghosd invoked by ghosd ssh)
        }
        args_list.deinit(alloc);
        return .{ .daemon = .{ .port = port, .bind_address = bind_address } };
    }

    return .{ .daemon = .{ .port = port, .bind_address = bind_address } };
}

fn printHelp() void {
    const help_text =
        \\ghosd - The Ghostty daemon
        \\
        \\Usage:
        \\  ghosd [options]                    Run daemon (headless terminal server)
        \\  ghosd ssh <host> [ssh_args...]    Connect to remote via SSH, run ghosd there
        \\
        \\Daemon options:
        \\  --port=PORT, -p PORT    Port to listen on (default: 12345)
        \\  --bind=ADDR, -b ADDR   Address to bind to (default: 0.0.0.0)
        \\  --help, -h              Show this help
        \\
        \\ghosd ssh:
        \\  Connects to <host> via SSH, starts ghosd on the remote (ghosd must be
        \\  installed on remote), sets up port forwarding, and emits OSC 555 to
        \\  switch the current Ghostty pane to connect to the remote ghosd.
        \\  Supports auto-reconnect on disconnect. Clean remote exit (e.g. Ctrl+D
        \\  in the remote shell) will disconnect and return to local shell.
        \\
        \\  Additional arguments are passed to ssh (e.g. -i keyfile, -p port).
        \\
        \\Connect to daemon: ghostty --connect=HOST:PORT
        \\
    ;
    var buffer: [1024]u8 = undefined;
    var stdout_writer = std.fs.File.stdout().writer(&buffer);
    const stdout = &stdout_writer.interface;
    stdout.writeAll(help_text) catch {};
    stdout.flush() catch {};
}

/// Pick a random port in the dynamic/private range (49152-65535)
fn pickRandomPort() !u16 {
    var prng = std.Random.DefaultPrng.init(blk: {
        var seed: u64 = undefined;
        std.posix.getrandom(std.mem.asBytes(&seed)) catch {
            seed = @intCast(std.time.milliTimestamp());
        };
        break :blk seed;
    });
    const port = prng.random().intRangeAtMost(u16, 49152, 65535);
    return port;
}

/// Emit OSC 555 sequence to connect pane to ghosd at host:port
/// Format: ESC ] 555 ; host:port BEL
fn emitOsc555Connect(host: []const u8, port: u16) !void {
    var buffer: [256]u8 = undefined;
    var stdout_writer = std.fs.File.stdout().writer(&buffer);
    const stdout = &stdout_writer.interface;
    try stdout.print("\x1b]555;{s}:{d}\x07", .{ host, port });
    try stdout.flush();
}

/// Emit OSC 555 sequence to disconnect pane from ghosd
/// Format: ESC ] 555 ; BEL (empty data = disconnect)
fn emitOsc555Disconnect() !void {
    var buffer: [64]u8 = undefined;
    var stdout_writer = std.fs.File.stdout().writer(&buffer);
    const stdout = &stdout_writer.interface;
    try stdout.writeAll("\x1b]555;\x07");
    try stdout.flush();
}

/// Run ghosd in SSH mode: connect to remote, run ghosd there, forward port, connect pane.
/// Handles: auto-reconnect on connection drop, clean exit when remote shell exits.
fn runSsh(alloc: Allocator, host: []const u8, ssh_args: []const []const u8) !void {
    // ghosd ssh is meant to be run from within a Ghostty terminal. It will:
    // 1. Spawn: ssh -o ExitOnForwardFailure=yes -L local_port:127.0.0.1:remote_port [ssh_args] host -- ghosd --port=remote_port
    // 2. Emit OSC 555;127.0.0.1:local_port to switch current pane to ghosd connection
    // 3. Wait for ssh to exit
    // 4. On unexpected exit (network drop, etc): reconnect loop - re-pick ports, re-spawn
    // 5. On clean exit (remote ghosd's shell exited, e.g. user pressed Ctrl+D): emit OSC 555; (disconnect), then exit

    var reconnect_count: u32 = 0;
    const max_reconnect_attempts: u32 = 100; // Limit to avoid infinite loop

    while (true) : (reconnect_count += 1) {
        const local_port = try pickRandomPort();
        const remote_port = try pickRandomPort();

        // Build ssh command.
        // -L local_port:127.0.0.1:remote_port: forward our local_port to remote's 127.0.0.1:remote_port
        // -o ExitOnForwardFailure=yes: fail if we can't set up the forward (e.g., local_port in use)
        // --: separator before remote command
        // ghosd --port=remote_port: run ghosd on remote, binding to remote_port
        var ssh_argv = std.ArrayList([]const u8).empty;
        defer ssh_argv.deinit(alloc);

        try ssh_argv.append(alloc, "ssh");
        try ssh_argv.append(alloc, "-o");
        try ssh_argv.append(alloc, "ExitOnForwardFailure=yes");
        try ssh_argv.appendSlice(alloc, ssh_args);

        // -L must come before host
        var l_arg: [64]u8 = undefined;
        const l_str = std.fmt.bufPrint(&l_arg, "-L{d}:127.0.0.1:{d}", .{ local_port, remote_port }) catch return error.SshArgTooLong;
        try ssh_argv.append(alloc, l_str);

        try ssh_argv.append(alloc, host);
        try ssh_argv.append(alloc, "--");

        var ghosd_port_arg: [32]u8 = undefined;
        const ghosd_port_str = std.fmt.bufPrint(&ghosd_port_arg, "--port={d}", .{remote_port}) catch return error.GhosdArgTooLong;
        try ssh_argv.append(alloc, "ghosd");
        try ssh_argv.append(alloc, ghosd_port_str);

        var child = std.process.Child.init(ssh_argv.items, alloc);
        child.stdin_behavior = .Ignore;
        child.stdout_behavior = .Inherit; // Let user see any ghosd/ssh messages (though ghosd logs to stderr with GHOSTTY_LOG)
        child.stderr_behavior = .Inherit;

        log.info("ghosd ssh: connecting to {s}, local port {d} -> remote ghosd port {d}", .{ host, local_port, remote_port });

        child.spawn() catch |err| {
            std.log.err("ghosd ssh: failed to spawn ssh: {}", .{err});
            std.log.err("  Ensure 'ssh' is available and {s} is reachable.", .{host});
            return err;
        };

        // Emit OSC 555 to connect the current pane to our local port (which forwards to remote ghosd)
        emitOsc555Connect("127.0.0.1", local_port) catch |err| {
            log.warn("ghosd ssh: failed to emit OSC 555 connect: {}", .{err});
        };

        // Wait for SSH to exit
        const term = child.wait() catch |err| {
            log.warn("ghosd ssh: error waiting for ssh: {}", .{err});
            // Emit disconnect before reconnect
            emitOsc555Disconnect() catch {};
            if (reconnect_count >= max_reconnect_attempts) {
                std.log.err("ghosd ssh: max reconnect attempts reached", .{});
                return err;
            }
            // Brief delay before reconnect
            std.Thread.sleep(100 * std.time.ns_per_ms);
            continue;
        };

        // SSH exited - determine why
        switch (term) {
            .Exited => |code| {
                // Exit code 0: remote command (ghosd) exited cleanly - user likely exited the remote shell (Ctrl+D)
                // Exit code != 0: could be SSH connection failure, ghosd not found on remote, etc.
                if (code == 0) {
                    // Clean exit: user exited remote shell. Emit disconnect and we're done.
                    log.info("ghosd ssh: remote session ended cleanly (exit code 0)", .{});
                    emitOsc555Disconnect() catch {};
                    return;
                }
                // Non-zero: possibly connection lost, or ghosd failed to start (e.g., not installed)
                log.warn("ghosd ssh: ssh exited with code {d}", .{code});
                if (code == 255) {
                    // SSH connection/authentication error. Could be: ghosd not found on remote,
                    // connection refused, auth failed. Don't auto-reconnect for 255 - likely config issue.
                    std.log.err("ghosd ssh: ssh exited with 255 - check that ghosd is installed on remote and ssh connectivity", .{});
                    emitOsc555Disconnect() catch {};
                    return error.SshConnectionFailed;
                }
            },
            .Signal => |sig| {
                log.warn("ghosd ssh: ssh killed by signal {}", .{sig});
            },
            .Stopped => |sig| {
                log.warn("ghosd ssh: ssh stopped by signal {}", .{sig});
            },
            .Unknown => |code| {
                log.warn("ghosd ssh: ssh terminated with unknown status {d}", .{code});
            },
        }

        // Emit disconnect before potential reconnect
        emitOsc555Disconnect() catch {};

        // Connection dropped (non-clean) - try to reconnect
        if (reconnect_count >= max_reconnect_attempts) {
            std.log.err("ghosd ssh: max reconnect attempts reached, giving up", .{});
            return;
        }

        log.info("ghosd ssh: connection lost, reconnecting ({d}/{d})...", .{ reconnect_count + 1, max_reconnect_attempts });
        std.Thread.sleep(500 * std.time.ns_per_ms); // Wait before reconnect
    }
}

pub fn main() !void {
    // ghosd doesn't support Windows (requires PTY)
    if (builtin.os.tag == .windows) {
        std.log.err("ghosd does not support Windows. It requires PTY support.", .{});
        posix.exit(1);
    }

    // Initialize minimal state - we don't need full ghostty init
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();

    const args = parseArgs(alloc) catch |err| {
        std.log.err("failed to parse arguments: {}", .{err});
        posix.exit(1);
    };

    switch (args) {
        .ssh => |ssh_args| {
            defer alloc.free(ssh_args.ssh_args);
            runSsh(alloc, ssh_args.host, ssh_args.ssh_args) catch |err| {
                std.log.err("ghosd ssh error: {}", .{err});
                posix.exit(1);
            };
        },
        .daemon => |daemon_args| {
            defer if (daemon_args.bind_address.ptr != DEFAULT_BIND.ptr) alloc.free(daemon_args.bind_address);

            std.log.info("ghosd starting (ghostty version {s})", .{build_options.app_version_string});

            var daemon = try Daemon.init(alloc, daemon_args.port, daemon_args.bind_address);
            defer daemon.deinit();

            // Get resources dir if available (for shell integration etc)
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
        },
    }
}
