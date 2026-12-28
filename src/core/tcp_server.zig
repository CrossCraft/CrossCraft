//! Shared TCP listener and connection pool for standalone servers and embedded LAN hosts.
const std = @import("std");
const assert = std.debug.assert;
const Server = @import("server.zig");
const Host = @import("host.zig");
const protocol = @import("protocol.zig");
const outbound_queue = @import("outbound_queue.zig");
const Math = @import("math");

const log = std.log.scoped(.server);

const LoginFrameLen: usize = 131;
const TcpServer = @This();

pub const Config = struct {
    port: u16 = 25565,
    max_active: usize = Server.MaxPlayers,
    max_pending: usize = 16,
    max_connections_per_ip: usize = 8,
    login_timeout_ms: u32 = 10_000,
    out_queue_bytes: usize = outbound_queue.out_queue_bytes,
};

pub const LoginPolicy = union(enum) {
    allow: struct {
        is_op: bool = false,
        requires_auth: bool = false,
        auth_source: ?u8 = null,
    },
    reject: []const u8,
};

pub const Hooks = struct {
    ctx: ?*anyopaque = null,
    configure_stream: ?*const fn (std.Io.net.Stream) void = null,
    authorize_login: ?*const fn (?*anyopaque, Server.LoginRequest) LoginPolicy = null,
};

const ConnectionState = enum {
    free,
    accepted,
    pending,
    ready,
    active,
    failed,
};

const ConnectionData = struct {
    stream: std.Io.net.Stream,
    reader: std.Io.net.Stream.Reader,
    writer: std.Io.net.Stream.Writer,
    read_buffer: [4096]u8,
    write_buffer: [4096]u8,
    // Only the connection worker writes to the socket; producers enqueue here.
    out_queue: outbound_queue.OutboundQueue,
    transport: std.atomic.Value(Server.Client.TransportState),
    ip: [Server.Client.ip_str_len:0]u8,
    closed: bool = false,
};

// Stable addresses preserve prefetched bytes when a pending login is admitted.
const ConnectionSlot = struct {
    owner: *TcpServer = undefined,
    data: ConnectionData = undefined,
    state: ConnectionState = .free,
    worker_done: bool = true,
    worker: ?Host.ThreadHandle = null,
    login: Server.LoginRequest = undefined,
    client: ?*Server.Client = null,
    player_handle: ?Server.PlayerHandle = null,
};

const PendingReservation = union(enum) {
    accepted: *ConnectionSlot,
    pending_full,
    ip_limited,
};

allocator: std.mem.Allocator = undefined,
io: std.Io = undefined,
config: Config = .{},
hooks: Hooks = .{},
active: bool = false,
running: std.atomic.Value(bool) = .init(false),
connection_pool: []ConnectionSlot = &.{},
connections_mutex: std.Io.Mutex = .init,
accept_thread: ?Host.ThreadHandle = null,
listener: std.Io.net.Server = undefined,

pub fn start(
    self: *TcpServer,
    allocator: std.mem.Allocator,
    io: std.Io,
    config: Config,
    hooks: Hooks,
) !void {
    assert(!self.active);
    assert(config.max_active > 0 and config.max_active <= Server.MaxPlayers);
    assert(config.max_pending > 0);
    assert(config.max_connections_per_ip > 0);
    assert(config.out_queue_bytes >= 4096);

    self.* = .{
        .allocator = allocator,
        .io = io,
        .config = config,
        .hooks = hooks,
        .active = false,
        .running = .init(false),
        .connection_pool = &.{},
        .connections_mutex = .init,
        .accept_thread = null,
        .listener = undefined,
    };

    self.connection_pool = try allocator.alloc(ConnectionSlot, config.max_active + config.max_pending);
    errdefer {
        allocator.free(self.connection_pool);
        self.connection_pool = &.{};
    }

    for (self.connection_pool) |*slot| slot.* = .{ .owner = self };

    const server_ip = try std.Io.net.IpAddress.parseIp4("0.0.0.0", config.port);
    // Console socket pools (e.g. 3DS soc:u) fail accept with ENOMEM on std's default 128 backlog.
    const backlog: u31 = @intCast(Math.min(config.max_pending, @as(usize, 128)));
    self.listener = try server_ip.listen(io, .{
        .reuse_address = true,
        .kernel_backlog = backlog,
    });
    errdefer self.listener.deinit(io);

    self.running.store(true, .release);
    self.active = true;
    errdefer {
        self.active = false;
        self.running.store(false, .release);
    }

    self.accept_thread = try Host.spawn_thread(allocator, "tcp_accept", accept_loop_entry, self);
    log.info("Listening on port {d}", .{config.port});
}

/// Async-signal-safe stop request for process signal handlers.
pub fn request_stop(self: *TcpServer) void {
    self.running.store(false, .release);
}

pub fn tick(self: *TcpServer) void {
    if (!self.active) return;
    self.start_accepted_logins();
    self.reap_finished_connections();
    self.promote_ready_logins();
}

pub fn stop(self: *TcpServer, disconnect_reason: ?[]const u8) void {
    if (!self.active) return;
    log.info("Stopping TCP server...", .{});
    self.active = false;
    self.running.store(false, .release);

    if (disconnect_reason) |reason| {
        var notified_any = false;
        self.connections_mutex.lockUncancelable(self.io);
        for (self.connection_pool) |*slot| {
            if (slot.state != .active) continue;
            if (slot.player_handle) |handle| {
                if (Server.disconnect_handle(handle, reason)) notified_any = true;
            }
        }
        self.connections_mutex.unlock(self.io);

        // Give active read_loops one poll cycle to flush the disconnect packet.
        if (notified_any) self.io.sleep(.fromMilliseconds(35), .real) catch {};
    }

    self.connections_mutex.lockUncancelable(self.io);
    for (self.connection_pool) |*slot| {
        if (slot.state == .free) continue;
        slot.data.transport.store(.closed, .release);
        if (!slot.data.closed) slot.data.stream.shutdown(self.io, .both) catch {};
    }
    self.connections_mutex.unlock(self.io);

    // Unblock accept() via shutdown
    // Otherwise, make a dummy connection
    (std.Io.net.Stream{ .socket = self.listener.socket }).shutdown(self.io, .both) catch {
        if (std.Io.net.IpAddress.parseIp4("127.0.0.1", self.config.port)) |loopback| {
            if (loopback.connect(self.io, .{ .mode = .stream })) |wake| {
                wake.close(self.io);
            } else |_| {}
        } else |_| {}
    };
    if (self.accept_thread) |handle| {
        Host.join_thread(self.allocator, handle);
        self.accept_thread = null;
    }

    for (self.connection_pool) |*slot| {
        self.connections_mutex.lockUncancelable(self.io);
        const worker = slot.worker;
        slot.worker = null;
        self.connections_mutex.unlock(self.io);

        if (worker) |handle| Host.join_thread(self.allocator, handle);
    }

    self.connections_mutex.lockUncancelable(self.io);
    for (self.connection_pool) |*slot| {
        if (slot.state == .free) continue;
        if (slot.player_handle) |handle| Server.remove_client(handle);
        self.release_slot_locked(slot);
    }
    self.connections_mutex.unlock(self.io);

    self.listener.deinit(self.io);
    self.allocator.free(self.connection_pool);
    self.connection_pool = &.{};
    log.info("TCP server stopped", .{});
}

fn slot_ip(slot: *const ConnectionSlot) []const u8 {
    assert(slot.state != .free);
    return std.mem.sliceTo(slot.data.ip[0..], 0);
}

fn join_finished_worker_locked(self: *TcpServer, slot: *ConnectionSlot) void {
    assert(slot.worker_done);
    if (slot.worker) |handle| {
        slot.worker = null;
        Host.join_thread(self.allocator, handle);
    }
}

fn reserve_pending_slot_locked(
    self: *TcpServer,
    conn: std.Io.net.Stream,
    ip: []const u8,
) PendingReservation {
    assert(self.connection_pool.len > 0);
    var ip_count: usize = 0;
    var pending_count: usize = 0;
    for (self.connection_pool) |*slot| {
        if (slot.state == .free) continue;
        if (std.mem.eql(u8, slot_ip(slot), ip)) ip_count += 1;
        if (slot.state != .active) pending_count += 1;
    }
    if (ip_count >= self.config.max_connections_per_ip) return .ip_limited;
    if (pending_count >= self.config.max_pending) return .pending_full;

    const slot = for (self.connection_pool) |*candidate| {
        if (candidate.state == .free) break candidate;
    } else return .pending_full;

    assert(slot.worker_done);
    assert(slot.worker == null);
    assert(slot.player_handle == null);

    slot.* = .{
        .owner = self,
        .data = .{
            .stream = conn,
            .reader = undefined,
            .writer = undefined,
            .read_buffer = undefined,
            .write_buffer = undefined,
            .out_queue = .{},
            .transport = .init(.open),
            .ip = std.mem.zeroes([Server.Client.ip_str_len:0]u8),
        },
        .state = .accepted,
        .worker_done = true,
        .worker = null,
    };
    const ip_len = Math.min(ip.len, Server.Client.ip_str_len);
    @memcpy(slot.data.ip[0..ip_len], ip[0..ip_len]);
    slot.data.reader = std.Io.net.Stream.Reader.init(conn, self.io, &slot.data.read_buffer);
    slot.data.writer = std.Io.net.Stream.Writer.init(conn, self.io, &slot.data.write_buffer);

    return .{ .accepted = slot };
}

fn release_slot_locked(self: *TcpServer, slot: *ConnectionSlot) void {
    assert(slot.state != .free);
    assert(slot.worker_done);
    self.join_finished_worker_locked(slot);
    if (!slot.data.closed) {
        slot.data.stream.close(self.io);
        slot.data.closed = true;
    }
    if (slot.data.out_queue.buf.len > 0) {
        self.allocator.free(slot.data.out_queue.buf);
        slot.data.out_queue = .{};
    }
    slot.data.transport.store(.closed, .release);
    slot.client = null;
    slot.player_handle = null;
    slot.state = .free;
    slot.worker_done = true;
}

fn reject_slot_locked(self: *TcpServer, slot: *ConnectionSlot, reason: []const u8) void {
    // A pending worker must finish before the host writes on its socket.
    assert(slot.worker_done);
    assert(slot.player_handle == null);
    if (slot.data.closed) return;
    protocol.send_disconnect_to_client(&slot.data.writer.interface, reason) catch {};
    slot.data.stream.close(self.io);
    slot.data.closed = true;
    slot.data.transport.store(.closed, .release);
}

fn finish_worker(self: *TcpServer, slot: *ConnectionSlot) void {
    self.connections_mutex.lockUncancelable(self.io);
    defer self.connections_mutex.unlock(self.io);

    if (slot.state == .pending) slot.state = .failed;
    assert(slot.state != .free);
    assert(!slot.worker_done);
    slot.worker_done = true;
}

fn start_accepted_logins(self: *TcpServer) void {
    self.connections_mutex.lockUncancelable(self.io);
    defer self.connections_mutex.unlock(self.io);

    for (self.connection_pool) |*slot| {
        if (slot.state != .accepted) continue;
        assert(slot.worker_done);
        assert(slot.worker == null);
        slot.state = .pending;
        slot.worker_done = false;
        if (Host.spawn_thread(self.allocator, "tcp_login", pending_login_entry, slot)) |handle| {
            slot.worker = handle;
        } else |err| {
            log.err("Failed to spawn pending-login thread: {}", .{err});
            slot.worker_done = true;
            self.release_slot_locked(slot);
        }
    }
}

fn reap_finished_connections(self: *TcpServer) void {
    self.connections_mutex.lockUncancelable(self.io);
    defer self.connections_mutex.unlock(self.io);

    for (self.connection_pool, 0..) |*slot, index| {
        if (!slot.worker_done) continue;
        switch (slot.state) {
            .failed => self.release_slot_locked(slot),
            .active => {
                if (slot.data.transport.load(.acquire) != .closed) continue;
                log.info("Connection in slot {d} disconnected", .{index});
                if (slot.player_handle) |handle| Server.remove_client(handle);
                self.release_slot_locked(slot);
            },
            else => {},
        }
    }
}

fn promote_ready_logins(self: *TcpServer) void {
    self.connections_mutex.lockUncancelable(self.io);
    defer self.connections_mutex.unlock(self.io);

    var active_count: usize = 0;
    for (self.connection_pool) |*slot| {
        if (slot.state == .active) active_count += 1;
    }
    for (self.connection_pool, 0..) |*slot, index| {
        if (slot.state != .ready or !slot.worker_done) continue;
        assert(active_count <= self.config.max_active);
        assert(slot.player_handle == null);
        assert(slot.data.out_queue.buf.len == 0);
        assert(!slot.data.closed);
        self.join_finished_worker_locked(slot);

        if (active_count == self.config.max_active) {
            log.info("&4Server full, rejecting completed login", .{});
            self.reject_slot_locked(slot, "Server is full!");
            self.release_slot_locked(slot);
            continue;
        }

        const policy: LoginPolicy = if (self.hooks.authorize_login) |authorize|
            authorize(self.hooks.ctx, slot.login)
        else
            .{ .allow = .{} };
        const allowed = switch (policy) {
            .allow => |a| a,
            .reject => |reason| {
                self.reject_slot_locked(slot, reason);
                self.release_slot_locked(slot);
                continue;
            },
        };

        // Pending sockets do not need an outbound queue until admission.
        slot.data.out_queue.buf = self.allocator.alloc(u8, self.config.out_queue_bytes) catch {
            log.err("Failed to allocate outbound queue, rejecting completed login", .{});
            self.reject_slot_locked(slot, "Server error, try again");
            self.release_slot_locked(slot);
            continue;
        };

        const admission = Server.admit_login(
            &slot.data.reader.interface,
            &slot.data.writer.interface,
            &slot.data.transport,
            &slot.data.out_queue,
            &slot.data.stream,
            slot_ip(slot),
            allowed.is_op,
            allowed.requires_auth,
            slot.login,
        );
        const client = switch (admission) {
            .rejected => |reason| {
                log.info("Rejecting completed login: {s}", .{reason});
                self.reject_slot_locked(slot, reason);
                self.release_slot_locked(slot);
                continue;
            },
            .accepted => |accepted| accepted,
        };
        client.auth_source = allowed.auth_source;

        active_count += 1;
        slot.state = .active;
        slot.worker_done = false;
        slot.client = client;
        slot.player_handle = .{ .id = @intCast(client.id), .generation = client.generation };

        slot.worker = Host.spawn_thread(self.allocator, "tcp_client", client_login_entry, slot) catch {
            log.err("Failed to spawn login thread for slot {d}", .{index});
            client.mark_closed();
            slot.worker_done = true;
            continue;
        };
    }
}

fn pending_login_entry(ctx: *anyopaque) void {
    const slot: *ConnectionSlot = @ptrCast(@alignCast(ctx));
    const self = slot.owner;
    defer self.finish_worker(slot);

    const deadline_ms = Server.Client.now_ms() + @as(i64, self.config.login_timeout_ms);
    var total_read: usize = 0;

    while (total_read < LoginFrameLen) {
        if (!self.running.load(.acquire)) return;
        const remaining_ms = deadline_ms - Server.Client.now_ms();
        if (remaining_ms <= 0) {
            log.info("Pending login timed out after {d} ms", .{self.config.login_timeout_ms});
            return;
        }
        const poll_ms = Math.min(remaining_ms, @as(i64, 25));
        switch (Server.Client.receive_poll(self.io, &slot.data.stream, slot.data.read_buffer[total_read..], poll_ms)) {
            .bytes => |n| total_read += n,
            .timeout => continue,
            .canceled => return,
            .closed, .failed => {
                log.info("Pending login read failed: connection closed", .{});
                return;
            },
        }
    }

    assert(total_read >= LoginFrameLen);
    assert(total_read <= slot.data.read_buffer.len);
    const request = Server.parse_login_frame(slot.data.read_buffer[0..LoginFrameLen]) catch |err| {
        log.info("Rejecting malformed login: {}", .{err});
        switch (err) {
            error.UnsupportedProtocolVersion => protocol.send_disconnect_to_client(
                &slot.data.writer.interface,
                "Unsupported protocol version!",
            ) catch {},
            else => {},
        }
        return;
    };
    // Expose bytes prefetched past the login frame for Client.read_loop to salvage.
    slot.data.reader.interface.seek = LoginFrameLen;
    slot.data.reader.interface.end = total_read;

    self.connections_mutex.lockUncancelable(self.io);
    if (slot.state == .pending) {
        slot.login = request;
        slot.state = .ready;
    }
    self.connections_mutex.unlock(self.io);
}

fn client_login_entry(ctx: *anyopaque) void {
    const slot: *ConnectionSlot = @ptrCast(@alignCast(ctx));
    const self = slot.owner;
    const client = slot.client.?;
    defer self.finish_worker(slot);

    client.finish_login() catch |err| {
        client.mark_closed();
        switch (err) {
            error.Canceled => return,
            else => {
                log.info("Login failed: {}", .{err});
                return;
            },
        }
    };
    client.read_loop();
}

fn reject_connection(self: *TcpServer, conn: std.Io.net.Stream, reason: []const u8) void {
    var write_buf: [128]u8 = undefined;
    var writer = std.Io.net.Stream.Writer.init(conn, self.io, &write_buf);
    protocol.send_disconnect_to_client(&writer.interface, reason) catch {};
    conn.close(self.io);
}

fn accept_loop_entry(ctx: *anyopaque) void {
    const self: *TcpServer = @ptrCast(@alignCast(ctx));
    while (self.running.load(.acquire)) {
        var conn = self.listener.accept(self.io) catch |err| switch (err) {
            error.Canceled => return,
            else => {
                if (!self.running.load(.acquire)) return;
                log.err("Error accepting connection: {}", .{err});
                self.io.sleep(.fromMilliseconds(10), .real) catch return;
                continue;
            },
        };
        if (!self.running.load(.acquire)) {
            conn.close(self.io);
            return;
        }
        if (Host.configure_accepted_stream) |configure| configure(self.io, conn);
        if (self.hooks.configure_stream) |configure| configure(conn);
        log.info("Client connected: {}", .{conn.socket.address});

        var ip_buf: [Server.Client.ip_str_len]u8 = undefined;
        const ip: []const u8 = switch (conn.socket.address) {
            .ip4 => |addr| std.fmt.bufPrint(&ip_buf, "{d}.{d}.{d}.{d}", .{
                addr.bytes[0], addr.bytes[1], addr.bytes[2], addr.bytes[3],
            }) catch unreachable,
            .ip6 => "",
        };

        self.connections_mutex.lockUncancelable(self.io);
        const reservation = self.reserve_pending_slot_locked(conn, ip);
        self.connections_mutex.unlock(self.io);

        switch (reservation) {
            .accepted => log.info("Staging pending login from {s}", .{ip}),
            .pending_full => {
                log.info("Pending-login pool full; rejecting {s}", .{ip});
                self.reject_connection(conn, "Server is busy, try again");
            },
            .ip_limited => {
                log.info("Connection limit reached for {s}", .{ip});
                self.reject_connection(conn, "Too many connections from your IP");
            },
        }
    }
}
