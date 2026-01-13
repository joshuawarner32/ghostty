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
        // Clean up on disconnect so we don't leave zombie clients in the pane's client list.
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

/// Wait for the remote ghosd to be reachable via the SSH port forward (with retries).
/// We must verify the remote ghosd accepted the connection, not just that the SSH
/// -L listener accepted (the forward may still be in progress). So we perform the
/// full ghosd protocol handshake: connect, read version byte and initial resize
/// message. The probe connection is closed on return; clientHandler cleans it up.
fn waitForPortReady(alloc: Allocator, host: []const u8, port: u16) !void {
    const max_wait_ns = 10 * std.time.ns_per_s; // 10 seconds total
    const retry_interval_ns = 100 * std.time.ns_per_ms; // 100ms between attempts

    var elapsed: i64 = 0;
    while (elapsed < max_wait_ns) {
        var stream = std.net.tcpConnectToHost(alloc, host, port) catch {
            // TCP connect failed (ConnectionRefused, etc.) - retry
            std.Thread.sleep(retry_interval_ns);
            elapsed += retry_interval_ns;
            continue;
        };
        defer stream.close(); // Always close when leaving this loop iteration (success or retry)

        // Perform ghosd protocol handshake to verify we're talking to remote ghosd,
        // not just the SSH local listener. Remote ghosd sends on connect:
        // 1. Version byte (1 byte)
        // 2. Resize message (HEADER_SIZE + 4 bytes payload)
        var version_buf: [1]u8 = undefined;
        const version_n = stream.read(&version_buf) catch {
            // Read error (e.g. connection reset - SSH forward may have failed)
            continue;
        };
        if (version_n == 0) {
            // EOF - connection was closed (e.g. remote ghosd not listening yet,
            // SSH couldn't complete the forward)
            continue;
        }

        var header_buf: [ghosd_protocol.HEADER_SIZE]u8 = undefined;
        const header_n = stream.read(&header_buf) catch continue;
        if (header_n < ghosd_protocol.HEADER_SIZE) continue;

        const header = ghosd_protocol.decodeHeader(&header_buf) catch continue;

        // Read the resize message payload (4 bytes for resize)
        const payload_len: usize = @min(header.payload_len, 256); // cap to avoid large alloc on malformed
        var payload_buf: [256]u8 = undefined;
        var to_read: usize = payload_len;
        while (to_read > 0) {
            const n = stream.read(payload_buf[payload_len - to_read .. payload_len]) catch break;
            if (n == 0) break; // EOF before full payload
            to_read -= n;
        }
        if (to_read > 0) continue; // Didn't get full payload, retry

        // Handshake complete - remote ghosd is ready. defer stream.close() runs on return.
        if (elapsed > 0) {
            log.info("ghosd ssh: ghosd at {s}:{d} ready after {d}ms", .{ host, port, @divTrunc(elapsed, std.time.ns_per_ms) });
        }
        return;
    }

    log.err("ghosd ssh: timeout waiting for ghosd at {s}:{d} to become ready (is ghosd installed on remote?)", .{ host, port });
    return error.PortNotReady;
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

/// SSH output can be polluted with login banners, "Last login" messages, motd,
/// and shell init script output (.bashrc, /etc/profile, etc.). We use -T (no TTY)
/// to reduce this, and allow large output buffers. This limit (256KB per stream)
/// accommodates verbose remote shell configs while avoiding unbounded memory use.
const SSH_DETECTION_MAX_OUTPUT_BYTES: usize = 256 * 1024;

/// Build argv for ssh when we need to run detection/setup commands on the remote.
/// Appends -T (disable pseudo-terminal, reduces "Last login"/motd) and
/// -o LogLevel=ERROR (reduces SSH's own stderr chatter) after user's ssh_args
/// so our options override user's (e.g. user's -t is overridden by our -T).
/// This minimizes junk output that can cause StderrStreamTooLong/StdoutStreamTooLong
/// when the remote has verbose shell init scripts.
fn sshDetectionArgv(alloc: Allocator, ssh_args: []const []const u8, host: []const u8, remote_cmd: []const []const u8) ![]const []const u8 {
    var argv = std.ArrayList([]const u8).empty;
    try argv.append(alloc, "ssh");
    try argv.appendSlice(alloc, ssh_args);
    try argv.append(alloc, "-T"); // No TTY: avoids "Last login", motd, interactive shell init (overrides user's -t)
    try argv.append(alloc, "-o");
    try argv.append(alloc, "LogLevel=ERROR"); // Suppress SSH's own diagnostic messages on stderr
    try argv.append(alloc, host);
    try argv.append(alloc, "--");
    try argv.appendSlice(alloc, remote_cmd);
    return try argv.toOwnedSlice(alloc);
}

/// Extract a line from output that may be prefixed/suffixed with junk from remote
/// shell init (motd, "Last login", .bashrc echo statements, etc.).
/// Prefers the last line that exactly matches one of the known_valid values
/// (e.g. ["Linux", "Darwin"] for uname -s). If no exact match, returns the last
/// non-empty line as fallback (caller should validate).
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

/// Find a line in output that starts with `prefix` (e.g. "ghosd " for version output).
/// Remote output may have junk lines before/after the actual command output.
fn extractLineWithPrefix(output: []const u8, prefix: []const u8) ?[]const u8 {
    var iter = std.mem.splitScalar(u8, output, '\n');
    while (iter.next()) |line| {
        const trimmed = std.mem.trim(u8, line, &std.ascii.whitespace);
        if (std.mem.startsWith(u8, trimmed, prefix)) {
            return trimmed;
        }
    }
    return null;
}

/// Message for stream-too-long errors to help users troubleshoot remote shell junk output
const STREAM_TOO_LONG_MSG: []const u8 =
    "remote produced too much output (login banners, shell init scripts like .bashrc may print to stdout/stderr). We use ssh -T to reduce this; if the problem persists, try simplifying the remote's shell config or use: ghosd ssh -o LogLevel=QUIET host";

/// Ensure ghosd is available on the remote host: check if ghosd exists and is up-to-date,
/// and if not, scp the appropriate ghosd binary for the remote's architecture.
/// Returns the remote path to use for ghosd: "ghosd" if already present and current,
/// or "~/.local/bin/ghosd" if we copied ours there.
fn ensureRemoteGhosd(alloc: Allocator, host: []const u8, ssh_args: []const []const u8) ![]const u8 {
    // 1. Check if ghosd exists on remote and get its version
    log.info("ghosd ssh: checking if ghosd is installed on {s}...", .{host});
    const check_argv = try sshDetectionArgv(alloc, ssh_args, host, &[_][]const u8{ "ghosd", "--version" });
    defer alloc.free(check_argv);

    const check_result = std.process.Child.run(.{
        .allocator = alloc,
        .argv = check_argv,
        .max_output_bytes = SSH_DETECTION_MAX_OUTPUT_BYTES,
    }) catch |err| {
        if (err == error.StderrStreamTooLong or err == error.StdoutStreamTooLong) {
            log.err("ghosd ssh: could not check remote ghosd: {s}", .{STREAM_TOO_LONG_MSG});
        } else {
            log.debug("ghosd ssh: could not check remote ghosd: {}", .{err});
        }
        // Proceed to copy - remote ghosd likely doesn't exist or we couldn't detect it
        return try ensureRemoteGhosdByCopy(alloc, host, ssh_args);
    };
    defer alloc.free(check_result.stdout);
    defer alloc.free(check_result.stderr);

    // If ghosd --version succeeded (exit code 0), parse version and compare
    // Remote may have printed junk (motd, shell init) before/after the "ghosd X.Y.Z" line.
    // Also: remote may have an alias/script that echoes "ghosd --version" or similar - we must
    // validate that the part after "ghosd " looks like a real version (starts with digit, not `-`).
    if (check_result.term == .Exited and check_result.term.Exited == 0) {
        if (extractLineWithPrefix(check_result.stdout, "ghosd ")) |version_line| {
            const remote_version_str = version_line["ghosd ".len..];
            // Reject if it doesn't look like a version: empty, or starts with `-` (e.g. "--version"
            // echoed back from a wrapper script), or doesn't start with a digit (real versions are X.Y.Z...)
            const looks_like_version = remote_version_str.len > 0 and
                remote_version_str[0] != '-' and
                std.ascii.isDigit(remote_version_str[0]);
            if (looks_like_version) {
                const our_version = build_options.app_version_string;
                if (std.mem.eql(u8, remote_version_str, our_version) or
                    std.mem.startsWith(u8, our_version, remote_version_str))
                {
                    log.info("ghosd ssh: remote ghosd version {s} is current", .{remote_version_str});
                    return alloc.dupe(u8, "ghosd");
                }
                log.info("ghosd ssh: remote ghosd version {s} is out of date (we have {s}), will copy", .{ remote_version_str, our_version });
            } else {
                log.info("ghosd ssh: remote 'ghosd --version' returned '{s}' (doesn't look like ghosd), will copy", .{remote_version_str});
            }
        }
    }

    // Remote ghosd missing or out of date - copy our binary
    return try ensureRemoteGhosdByCopy(alloc, host, ssh_args);
}

/// Search for the cross-compiled ghosd binary (e.g. ghosd-x86_64-linux) in known locations.
/// Returns the path if found, null otherwise. The path is written to out_buf.
/// Uses alloc for path resolution (std.fs.path.resolve when checking app bundle relative paths).
fn findLocalGhosdBinary(alloc: Allocator, out_buf: []u8, exe_dir: []const u8, binary_name: []const u8) ?[]const u8 {
    // 1. Same directory as our executable (works when running from zig-out/bin/ghosd)
    if (std.fmt.bufPrint(out_buf, "{s}/{s}", .{ exe_dir, binary_name })) |path| {
        access_ok: {
            std.fs.cwd().access(path, .{}) catch break :access_ok;
            return path;
        }
    } else |_| {}

    // 2. When in app bundle: zig-out/bin/ (sibling of Ghostty.app in zig-out/Ghostty.app/...)
    // exe_dir = .../zig-out/Ghostty.app/Contents/MacOS; we need .. .. .. to reach zig-out/, then bin/
    if (std.mem.indexOf(u8, exe_dir, "Contents/MacOS") != null) {
        const bin_dir = std.fs.path.resolve(alloc, &.{ exe_dir, "..", "..", "..", "bin" }) catch null;
        if (bin_dir) |bin| {
            defer alloc.free(bin);
            if (std.fmt.bufPrint(out_buf, "{s}/{s}", .{ bin, binary_name })) |path| {
                access_ok: {
                    std.fs.cwd().access(path, .{}) catch break :access_ok;
                    return path;
                }
            } else |_| {}
        }
    }

    // 3. When in app bundle: Contents/Resources/ghosd/ (for bundled Linux binaries)
    if (std.mem.indexOf(u8, exe_dir, "Contents/MacOS") != null) {
        const res_dir = std.fs.path.resolve(alloc, &.{ exe_dir, "..", "Resources", "ghosd" }) catch null;
        if (res_dir) |res| {
            defer alloc.free(res);
            if (std.fmt.bufPrint(out_buf, "{s}/{s}", .{ res, binary_name })) |path| {
                access_ok: {
                    std.fs.cwd().access(path, .{}) catch break :access_ok;
                    return path;
                }
            } else |_| {}
        }
    }

    return null;
}

/// Copy the appropriate ghosd binary to the remote. Detect remote arch via uname.
/// Returns "~/.local/bin/ghosd" on success.
fn ensureRemoteGhosdByCopy(alloc: Allocator, host: []const u8, ssh_args: []const []const u8) ![]const u8 {
    // Detect remote OS and arch: uname -s and uname -m
    // Remote may print junk (motd, "Last login", .bashrc) before/after the actual output;
    // we use -T to reduce it and extract the last non-empty line to find the real result.
    log.info("ghosd ssh: detecting remote OS and architecture...", .{});

    const uname_s_argv = try sshDetectionArgv(alloc, ssh_args, host, &[_][]const u8{ "uname", "-s" });
    defer alloc.free(uname_s_argv);

    const uname_s = std.process.Child.run(.{
        .allocator = alloc,
        .argv = uname_s_argv,
        .max_output_bytes = SSH_DETECTION_MAX_OUTPUT_BYTES,
    }) catch |err| {
        if (err == error.StderrStreamTooLong or err == error.StdoutStreamTooLong) {
            std.log.err("ghosd ssh: could not detect remote OS: {s}", .{STREAM_TOO_LONG_MSG});
        } else {
            std.log.err("ghosd ssh: could not detect remote OS: {}", .{err});
        }
        return error.SshConnectionFailed;
    };
    defer alloc.free(uname_s.stdout);
    defer alloc.free(uname_s.stderr);
    // Known uname -s values we support; prefer these over junk lines from shell init
    const known_os = [_][]const u8{ "Linux", "Darwin" };
    const os_name = extractLineFromRemoteOutput(uname_s.stdout, &known_os) orelse {
        std.log.err("ghosd ssh: uname -s produced no output on remote (stdout: {d} bytes, stderr: {d} bytes)", .{ uname_s.stdout.len, uname_s.stderr.len });
        if (uname_s.stderr.len > 0 and uname_s.stderr.len <= 500) {
            std.log.err("ghosd ssh: remote stderr: {s}", .{uname_s.stderr});
        }
        return error.SshConnectionFailed;
    };
    if (uname_s.term != .Exited or uname_s.term.Exited != 0) {
        std.log.err("ghosd ssh: uname -s failed on remote (exit: {any}, stderr: {d} bytes)", .{ uname_s.term, uname_s.stderr.len });
        if (uname_s.stderr.len > 0 and uname_s.stderr.len <= 500) {
            std.log.err("ghosd ssh: remote stderr: {s}", .{uname_s.stderr});
        }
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
            std.log.err("ghosd ssh: could not detect remote architecture: {s}", .{STREAM_TOO_LONG_MSG});
        } else {
            std.log.err("ghosd ssh: could not detect remote architecture: {}", .{err});
        }
        return error.SshConnectionFailed;
    };
    defer alloc.free(uname_m.stdout);
    defer alloc.free(uname_m.stderr);
    // Known uname -m values we support; prefer these over junk lines from shell init
    const known_arch = [_][]const u8{ "x86_64", "aarch64", "arm64", "i386", "i686", "amd64" };
    const arch = extractLineFromRemoteOutput(uname_m.stdout, &known_arch) orelse {
        std.log.err("ghosd ssh: uname -m produced no output on remote (stdout: {d} bytes, stderr: {d} bytes)", .{ uname_m.stdout.len, uname_m.stderr.len });
        if (uname_m.stderr.len > 0 and uname_m.stderr.len <= 500) {
            std.log.err("ghosd ssh: remote stderr: {s}", .{uname_m.stderr});
        }
        return error.SshConnectionFailed;
    };
    if (uname_m.term != .Exited or uname_m.term.Exited != 0) {
        std.log.err("ghosd ssh: uname -m failed on remote (exit: {any}, stderr: {d} bytes)", .{ uname_m.term, uname_m.stderr.len });
        if (uname_m.stderr.len > 0 and uname_m.stderr.len <= 500) {
            std.log.err("ghosd ssh: remote stderr: {s}", .{uname_m.stderr});
        }
        return error.SshConnectionFailed;
    }

    log.info("ghosd ssh: remote is {s} ({s})", .{ os_name, arch });

    // Map to our binary name: ghosd-{arch}-{os}
    // Note: amd64 (Debian/Ubuntu on x86_64) maps to x86_64-linux
    const local_binary_name: []const u8 = binary_name: {
        if (std.mem.eql(u8, os_name, "Linux")) {
            if (std.mem.eql(u8, arch, "x86_64") or std.mem.eql(u8, arch, "amd64")) break :binary_name "ghosd-x86_64-linux";
            if (std.mem.eql(u8, arch, "aarch64") or std.mem.eql(u8, arch, "arm64")) break :binary_name "ghosd-aarch64-linux";
        } else if (std.mem.eql(u8, os_name, "Darwin")) {
            if (std.mem.eql(u8, arch, "arm64") or std.mem.eql(u8, arch, "aarch64")) break :binary_name "ghosd-aarch64-macos";
        }
        std.log.err("ghosd ssh: unsupported remote platform: {s} {s}. We have binaries for: Linux (x86_64, aarch64), macOS (arm64). Build ghosd for this platform and ensure it's in PATH on the remote.", .{ os_name, arch });
        return error.UnsupportedRemotePlatform;
    };

    // Find our ghosd binary for the remote's platform. Search in multiple locations:
    // 1. Same dir as our executable (works when running from zig-out/bin/ghosd)
    // 2. When in an app bundle (path contains /Contents/MacOS/): zig-out/bin/ is a sibling of
    //    the app bundle in dev builds (zig-out/Ghostty.app/ -> zig-out/bin/)
    // 3. When in an app bundle: Contents/Resources/ghosd/ (if we bundle Linux binaries in the app)
    var self_buf: [std.fs.max_path_bytes]u8 = undefined;
    const self_path = std.fs.selfExePath(&self_buf) catch |err| {
        std.log.err("ghosd ssh: could not get path to ghosd executable: {}", .{err});
        return err;
    };
    const exe_dir = std.fs.path.dirname(self_path) orelse {
        std.log.err("ghosd ssh: could not get directory of ghosd executable", .{});
        return error.InvalidExePath;
    };

    var local_binary_buf: [std.fs.max_path_bytes]u8 = undefined;
    const local_binary_path = findLocalGhosdBinary(alloc, &local_binary_buf, exe_dir, local_binary_name) orelse {
        std.log.err("ghosd ssh: local binary {s} not found. Searched:", .{local_binary_name});
        // Print full path we looked for (dir + binary_name), not just the directory
        if (std.fmt.allocPrint(alloc, "{s}/{s}", .{ exe_dir, local_binary_name })) |full_path| {
            defer alloc.free(full_path);
            std.log.err("  - {s} (same directory as ghosd)", .{full_path});
        } else |_| {}
        if (std.mem.indexOf(u8, exe_dir, "Contents/MacOS") != null) {
            // zig-out/bin/ is .../zig-out/Ghostty.app/Contents/MacOS -> .. .. .. bin
            if (std.fs.path.resolve(alloc, &.{ exe_dir, "..", "..", "..", "bin" })) |bin_path| {
                defer alloc.free(bin_path);
                if (std.fmt.allocPrint(alloc, "{s}/{s}", .{ bin_path, local_binary_name })) |full_path| {
                    defer alloc.free(full_path);
                    std.log.err("  - {s} (zig-out/bin/ when running from app in dev build)", .{full_path});
                } else |_| {}
            } else |_| {}
            if (std.fs.path.resolve(alloc, &.{ exe_dir, "..", "Resources", "ghosd" })) |res_path| {
                defer alloc.free(res_path);
                if (std.fmt.allocPrint(alloc, "{s}/{s}", .{ res_path, local_binary_name })) |full_path| {
                    defer alloc.free(full_path);
                    std.log.err("  - {s} (app bundle Resources/ghosd/)", .{full_path});
                } else |_| {}
            } else |_| {}
        }
        std.log.err("  Run 'zig build ghosd-all' to build ghosd for Linux and macOS. When running from Ghostty.app in a dev build (zig-out/Ghostty.app/), the Linux binaries in zig-out/bin/ will be used.", .{});
        return error.FileNotFound;
    };

    // Ensure ~/.local/bin exists on remote and copy our binary there
    log.info("ghosd ssh: creating ~/.local/bin on remote...", .{});
    const mkdir_argv = try sshDetectionArgv(alloc, ssh_args, host, &[_][]const u8{ "mkdir", "-p", "~/.local/bin" });
    defer alloc.free(mkdir_argv);

    const mkdir_result = std.process.Child.run(.{
        .allocator = alloc,
        .argv = mkdir_argv,
        .max_output_bytes = SSH_DETECTION_MAX_OUTPUT_BYTES,
    }) catch |err| {
        if (err == error.StderrStreamTooLong or err == error.StdoutStreamTooLong) {
            std.log.err("ghosd ssh: could not create ~/.local/bin on remote: {s}", .{STREAM_TOO_LONG_MSG});
        } else {
            std.log.err("ghosd ssh: could not create ~/.local/bin on remote: {}", .{err});
        }
        return error.SshConnectionFailed;
    };
    defer alloc.free(mkdir_result.stdout);
    defer alloc.free(mkdir_result.stderr);
    if (mkdir_result.term != .Exited or mkdir_result.term.Exited != 0) {
        std.log.err("ghosd ssh: mkdir -p ~/.local/bin failed on remote (exit: {any})", .{mkdir_result.term});
        if (mkdir_result.stderr.len > 0 and mkdir_result.stderr.len <= 500) {
            std.log.err("ghosd ssh: remote stderr: {s}", .{mkdir_result.stderr});
        }
        return error.SshConnectionFailed;
    }

    // scp local_binary_path host:~/.local/bin/ghosd
    // Note: scp uses -P for port (ssh uses -p). We pass through ssh_args which might have -p;
    // scp will ignore -p. For -i and other common args, they work with both. This is a limitation.
    log.info("ghosd ssh: copying ghosd to remote (~/.local/bin/ghosd)...", .{});
    var scp_argv = std.ArrayList([]const u8).empty;
    defer scp_argv.deinit(alloc);
    try scp_argv.append(alloc, "scp");
    try scp_argv.appendSlice(alloc, ssh_args);
    try scp_argv.append(alloc, local_binary_path);
    // scp path: user@host:path where path is relative to remote user's home if not absolute
    const remote_dest = try std.fmt.allocPrint(alloc, "{s}:.local/bin/ghosd", .{host});
    defer alloc.free(remote_dest);
    try scp_argv.append(alloc, remote_dest);

    const scp_result = std.process.Child.run(.{
        .allocator = alloc,
        .argv = scp_argv.items,
        .max_output_bytes = SSH_DETECTION_MAX_OUTPUT_BYTES,
    }) catch |err| {
        if (err == error.StderrStreamTooLong or err == error.StdoutStreamTooLong) {
            std.log.err("ghosd ssh: could not scp ghosd to remote: {s}", .{STREAM_TOO_LONG_MSG});
        } else {
            std.log.err("ghosd ssh: could not scp ghosd to remote: {}", .{err});
        }
        return error.SshConnectionFailed;
    };
    defer alloc.free(scp_result.stdout);
    defer alloc.free(scp_result.stderr);
    if (scp_result.term != .Exited or scp_result.term.Exited != 0) {
        std.log.err("ghosd ssh: scp failed (exit: {any})", .{scp_result.term});
        if (scp_result.stderr.len > 0) {
            // scp can produce verbose progress output; show last 500 chars if truncated
            const err_preview = if (scp_result.stderr.len > 500) scp_result.stderr[scp_result.stderr.len - 500 ..] else scp_result.stderr;
            std.log.err("ghosd ssh: scp stderr: {s}", .{err_preview});
        }
        return error.SshConnectionFailed;
    }

    // chmod +x ~/.local/bin/ghosd on remote (best-effort: scp already succeeded)
    const chmod_argv = try sshDetectionArgv(alloc, ssh_args, host, &[_][]const u8{ "chmod", "+x", "~/.local/bin/ghosd" });
    defer alloc.free(chmod_argv);

    if (std.process.Child.run(.{
        .allocator = alloc,
        .argv = chmod_argv,
        .max_output_bytes = SSH_DETECTION_MAX_OUTPUT_BYTES,
    })) |chmod_run| {
        defer alloc.free(chmod_run.stdout);
        defer alloc.free(chmod_run.stderr);
        if (chmod_run.term != .Exited or chmod_run.term.Exited != 0) {
            log.warn("ghosd ssh: chmod +x on remote failed (non-fatal)", .{});
        }
    } else |err| {
        log.warn("ghosd ssh: chmod +x on remote failed (non-fatal): {}", .{err});
    }

    log.info("ghosd ssh: copied ghosd to ~/.local/bin/ghosd on remote", .{});
    // Use ~/.local/bin/ghosd - the remote shell will expand ~ to $HOME
    return alloc.dupe(u8, "~/.local/bin/ghosd");
}

/// Run ghosd in SSH mode: connect to remote, run ghosd there, forward port, connect pane.
/// Handles: auto-reconnect on connection drop, clean exit when remote shell exits.
/// If ghosd is missing or out-of-date on remote, automatically scps the appropriate binary.
fn runSsh(alloc: Allocator, host: []const u8, ssh_args: []const []const u8) !void {
    // ghosd ssh is meant to be run from within a Ghostty terminal. It will:
    // 1. Ensure ghosd is on remote (check version; if missing/out-of-date, scp our binary)
    // 2. Spawn: ssh -o ExitOnForwardFailure=yes -L local_port:127.0.0.1:remote_port [ssh_args] host -- <ghosd_path> --port=remote_port
    // 3. Emit OSC 555;127.0.0.1:local_port to switch current pane to ghosd connection
    // 4. Wait for ssh to exit
    // 5. On unexpected exit (network drop, etc): reconnect loop - re-pick ports, re-spawn
    // 6. On clean exit (remote ghosd's shell exited, e.g. user pressed Ctrl+D): emit OSC 555; (disconnect), then exit

    log.info("ghosd ssh: connecting to {s}...", .{host});

    // Resolve remote ghosd path once before the loop (cached on remote at ~/.local/bin/ghosd if we copy)
    const remote_ghosd_path = try ensureRemoteGhosd(alloc, host, ssh_args);
    defer alloc.free(remote_ghosd_path);

    var reconnect_count: u32 = 0;
    const max_reconnect_attempts: u32 = 100; // Limit to avoid infinite loop

    while (true) : (reconnect_count += 1) {
        const local_port = try pickRandomPort();
        const remote_port = try pickRandomPort();

        // Build ssh command.
        // -L local_port:127.0.0.1:remote_port: forward our local_port to remote's 127.0.0.1:remote_port
        // -o ExitOnForwardFailure=yes: fail if we can't set up the forward (e.g., local_port in use)
        // --: separator before remote command
        // <remote_ghosd_path> --port=remote_port: run ghosd on remote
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
        try ssh_argv.append(alloc, remote_ghosd_path);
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

        // Wait for the SSH port forward and remote ghosd to be ready before emitting OSC 555.
        // There's a race: right after spawn(), SSH may still be connecting and the remote
        // ghosd may not be listening yet. If we emit OSC 555 too early, Ghostty gets
        // ConnectionRefused when it tries to connect. We poll the forwarded port until
        // it accepts connections (or timeout).
        waitForPortReady(alloc, "127.0.0.1", local_port) catch |err| {
            std.log.err("ghosd ssh: port not ready: {}", .{err});
            // Clean up: kill the ssh child we spawned (it may still be connecting).
            // child.kill() sends SIGKILL and returns Term (process reaped).
            // If kill fails (e.g. process already exited), try wait to reap.
            if (child.kill()) |_| {
                // Process killed and reaped
            } else |_| {
                _ = child.wait() catch {};
            }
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
