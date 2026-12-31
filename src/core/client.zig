const std = @import("std");
const caps = @import("capabilities");
const zb = @import("protocol");
const st = @import("survival_protocol");
const blocks = @import("blocks.zig");
const gm = @import("game_mode.zig");
const GameMode = gm.GameMode;
const SurvivalState = gm.SurvivalState;
const world = @import("world.zig");
const proto = @import("protocol.zig");

const Server = @import("server.zig");
const Host = @import("host.zig");
const compress_worker = @import("compress_worker.zig");
const outbound_queue = @import("outbound_queue.zig");
const AtomicSnapshotType = @import("atomic_snapshot.zig").AtomicSnapshotType;
const Math = @import("math");
const OutboundQueue = outbound_queue.OutboundQueue;
const Message = proto.Message;
const assert = std.debug.assert;
const Client = @This();

/// Rounded above the 1028-byte LevelDataChunk packet.
const packet_buf_bytes = 1100;
pub const ip_str_len = 15;
const drain_buf_bytes = 4 * 1024;
const world_send_stall_timeout_ms: i64 = 5_000;
// Larger than any accepted client packet; invalid IDs disconnect immediately.
const in_buf_bytes = 4096;

// Job slots outlive clients so a late completion cannot write to a freed stack.
const WorldSendJob = struct {
    base: compress_worker.Job,
    client: *Client,
};
var jobs: [Server.MaxPlayers]WorldSendJob = undefined;

const ConnectionPhase = enum(u8) {
    awaiting_login,
    handshaking,
    active,
    closing,
};

pub const TransportState = enum(u8) {
    open,
    closing,
    closed,
};

const CatchupMode = enum(u8) {
    none,
    capturing,
    direct,
};

const ProtocolDispatcher = union(GameMode) {
    classic: zb.Protocol,
    survival_test: st.Protocol,

    fn handle_packet(self: *ProtocolDispatcher, buffer: []u8, id: u32) anyerror!void {
        switch (self.*) {
            inline else => |*p| try p.handle_packet(buffer, id),
        }
    }
};

pub const PlayerPose = packed struct(u64) {
    x: u16,
    y: u16,
    z: u16,
    yaw: u8,
    pitch: u8,
};

pub const AtomicPlayerPose = AtomicSnapshotType(PlayerPose);

/// Validated before an unauthenticated socket can acquire a player slot.
pub const LoginRequest = struct {
    protocol_version: u8,
    username: [64]u8,
    key: [64]u8,
    extension: u8 = 0,
};

pub const LoginName = struct {
    value: [16:0]u8,
    len: u8,
};

id: i8 = -1,
generation: u32 = 0,
pose: AtomicPlayerPose = .{},
/// Bumped on every teleport. Queued position reports carry the serial they
/// were captured with; the ordered context drops reports that predate the
/// latest teleport instead of trusting an acknowledgement packet.
teleport_serial: std.atomic.Value(u32) = .init(0),

reader: *std.Io.Reader,
writer: *std.Io.Writer,
connected: *bool = undefined,
/// Remote connections publish transport closure across the socket, tick, and
/// console threads. Local singleplayer continues to use `connected` directly.
transport: ?*std.atomic.Value(TransportState) = null,

out: ?*OutboundQueue = null,
stream: ?*std.Io.net.Stream = null,
local_write_mutex: std.Io.Mutex = .init,

name: [16:0]u8 = @splat(' '),
name_len: u8 = 0,
initialized: bool = false,
phase: std.atomic.Value(ConnectionPhase) = .init(.awaiting_login),
local: bool = false,
is_op: std.atomic.Value(bool) = .init(false),
authenticated: std.atomic.Value(bool) = .init(true),
needs_registration: bool = false,
auth_deadline_ms: i64 = 0,
auth_next_attempt_ms: i64 = 0,
auth_failures: u8 = 0,
/// Heartbeat directory whose mppass admitted this player in online mode.
auth_source: ?u8 = null,
catchup_mode: std.atomic.Value(CatchupMode) = .init(.none),
ip: [ip_str_len:0]u8 = @splat(0),
game_mode: GameMode = .classic,
survival: ?SurvivalState = null,
selected_slot: u8 = 0,
air_ticks: u8 = 0,
drown_ticks: u8 = 0,
lava_ticks: u8 = 0,
hurt_cooldown_ticks: u8 = 0,
falling: bool = false,
fall_peak_y: u16 = 0,
last_pose_y: u16 = 0,
last_teleport_serial: u32 = 0,
protocol: ProtocolDispatcher = undefined,

buffer: [1024]u8 = undefined,

// Queue gzip chunks without blocking the shared compressor on a slow socket.
const ChunkSender = struct {
    interface: std.Io.Writer,
    client: *Client,
    out: *OutboundQueue,
    raw_written: u32,
    total_raw: u32,

    fn init(client: *Client, out: *OutboundQueue, chunk_buffer: *[1024]u8, total_raw: u32) ChunkSender {
        return .{
            .interface = .{
                .vtable = &.{
                    .drain = drain,
                },
                .buffer = chunk_buffer,
            },
            .client = client,
            .out = out,
            .raw_written = 0,
            .total_raw = total_raw,
        };
    }

    fn percent(cs: *const ChunkSender) u8 {
        assert(cs.raw_written <= cs.total_raw);
        if (cs.total_raw == 0) return 100;
        const pct = Math.min((@as(u64, cs.raw_written) * 100) / cs.total_raw, 100);
        return @intCast(pct);
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        _ = splat;
        const cs: *ChunkSender = @alignCast(@fieldParentPtr("interface", w));
        const Chunk: usize = 1024;
        assert(w.end <= Chunk);

        var chunk: [Chunk]u8 = @splat(0);
        var filled: usize = 0;

        if (w.end > 0) {
            @memcpy(chunk[0..w.end], w.buffer[0..w.end]);
            filled = w.end;
        }

        for (data) |bytes| {
            const space = Chunk - filled;
            if (space == 0) break;
            const n = Math.min(bytes.len, space);
            @memcpy(chunk[filled..][0..n], bytes[0..n]);
            filled += n;
        }

        var packet_buf: [1028]u8 = undefined;
        var packet_writer = std.Io.Writer.fixed(&packet_buf);
        proto.send_level_chunk_to_client(&packet_writer, @intCast(filled), &chunk, cs.percent()) catch
            return error.WriteFailed;
        cs.client.append_world_packet(cs.out, packet_writer.buffered()) catch
            return error.WriteFailed;

        return w.consume(filled);
    }
};

const log = std.log.scoped(.client);

fn ctx_to_client(ctx: *anyopaque) *Client {
    return @ptrCast(@alignCast(ctx));
}

pub fn is_connected(self: *const Client) bool {
    if (self.transport) |transport| return transport.load(.acquire) != .closed;
    return self.connected.*;
}

fn accepts_packets(self: *const Client) bool {
    if (self.transport) |transport| return transport.load(.acquire) == .open;
    return self.connected.*;
}

pub fn mark_closed(self: *Client) void {
    if (self.transport) |transport| {
        transport.store(.closed, .release);
    } else {
        self.connected.* = false;
    }
}

pub fn valid_username(name: []const u8) bool {
    if (name.len == 0 or name.len > 16) return false;
    for (name) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_') return false;
    return true;
}

pub fn login_name(request: LoginRequest) !LoginName {
    const name = std.mem.trimEnd(u8, &request.username, " \x00");
    if (!valid_username(name)) return error.InvalidUsername;
    var result: LoginName = .{ .value = @splat(0), .len = @intCast(name.len) };
    @memcpy(result.value[0..name.len], name);
    return result;
}

pub fn now_ms() i64 {
    return @intCast(std.Io.Clock.Timestamp.now(Server.io, .boot).raw.toMilliseconds());
}

pub fn session_open(self: *const Client) bool {
    return self.phase.load(.acquire) == .active and self.accepts_packets();
}

pub fn check_auth_deadline(self: *Client) bool {
    if (!self.session_open()) return false;
    if (!self.authenticated.load(.acquire) and self.auth_deadline_ms != 0 and now_ms() >= self.auth_deadline_ms) {
        self.send_disconnect("Authentication timed out") catch self.mark_closed();
        return false;
    }
    return true;
}

pub fn start_authentication(self: *Client, registration: bool, grace_seconds: u32) void {
    assert(!self.authenticated.load(.acquire));
    self.needs_registration = registration;
    self.auth_prompt();
    var message: [64]u8 = undefined;
    const text = std.fmt.bufPrint(&message, "&eAuthenticate within {d}s; passwords: 8-26 characters", .{grace_seconds}) catch unreachable;
    self.send_message(self.id, text) catch {};
    _ = self.drain_outbound();
    self.auth_deadline_ms = now_ms() + @as(i64, grace_seconds) * 1000;
}

pub fn auth_prompt(self: *Client) void {
    self.send_message(self.id, if (self.needs_registration)
        "&eRegister with /register <pass> <pass>"
    else
        "&eLog in with /login <pass>") catch {};
}

/// Caller serializes account changes before publishing authenticated access.
pub fn authenticate(self: *Client, is_op: bool) bool {
    Server.lock_roster();
    if (!self.check_auth_deadline()) {
        Server.unlock_roster();
        return false;
    }
    self.is_op.store(is_op, .release);
    self.authenticated.store(true, .release);
    self.send_update_player_type(is_op) catch {};
    Server.unlock_roster();
    self.send_message(self.id, "&aAuthentication successful") catch {};
    self.announce_join() catch {};
    if (Server.on_player_join) |join| {
        join(.{ .id = @intCast(self.id), .generation = self.generation }, self.name[0..self.name_len]);
    }
    return true;
}

fn packet_allowed(phase: ConnectionPhase, mode: GameMode, packet_id: u8) bool {
    return switch (phase) {
        .awaiting_login => packet_id == 0x00,
        .active => switch (packet_id) {
            0x05, 0x08, 0x0D => true,
            0x18, 0x19, 0x1A, 0x1B, 0x1C => mode == .survival_test,
            else => false,
        },
        .handshaking, .closing => false,
    };
}

fn reject_protocol(self: *Client, reason: []const u8) void {
    if (self.phase.swap(.closing, .acq_rel) == .closing) return;
    self.send_disconnect(reason) catch self.mark_closed();
}

fn require_active(self: *Client) bool {
    if (self.phase.load(.acquire) == .active) return true;
    self.reject_protocol("Unexpected packet before login");
    return false;
}

fn process_packet(self: *Client, reader: *std.Io.Reader) !bool {
    if (!self.accepts_packets()) return false;

    const packet_id = try reader.peekByte();
    if (!packet_allowed(self.phase.load(.acquire), self.game_mode, packet_id)) {
        self.reject_protocol("Protocol state violation");
        return false;
    }

    if (!self.check_auth_deadline() and self.phase.load(.acquire) == .closing) return false;
    const len = try proto.packet_length_to_server(self.game_mode, packet_id);
    assert(len > 0 and len <= self.buffer.len);
    @memcpy(self.buffer[0..len], try reader.peek(len));
    reader.toss(len);
    defer if (packet_id == 0x0D) std.crypto.secureZero(u8, self.buffer[0..len]);

    try self.protocol.handle_packet(self.buffer[1..len], packet_id);
    return true;
}

fn send_packet(self: *Client, comptime send_fn: anytype, args: anytype) !void {
    if (self.out) |q| {
        var buf: [packet_buf_bytes]u8 = undefined;
        var fixed = std.Io.Writer.fixed(&buf);
        try @call(.auto, send_fn, .{&fixed} ++ args);
        q.append(Server.io, fixed.buffered()) catch {
            self.kick_slow();
            return error.QueueFull;
        };
    } else {
        if (self.local) self.local_write_mutex.lockUncancelable(Server.io);
        defer if (self.local) self.local_write_mutex.unlock(Server.io);

        try @call(.auto, send_fn, .{self.writer} ++ args);
        try self.writer.flush();
    }
}

fn append_world_packet(self: *Client, out: *OutboundQueue, bytes: []const u8) !void {
    assert(!self.local);
    assert(bytes.len > 0);
    var stall_start_ms: ?i64 = null;
    while (true) {
        if (!self.is_connected()) return error.WriteFailed;
        switch (out.try_append(Server.io, bytes)) {
            .ok => return,
            .kicked => return error.WriteFailed,
            .full => {
                const now = now_ms();
                const start = stall_start_ms orelse blk: {
                    stall_start_ms = now;
                    break :blk now;
                };
                if (now - start >= world_send_stall_timeout_ms) {
                    self.kick_slow();
                    return error.WriteFailed;
                }
                Server.io.sleep(.fromMilliseconds(2), .real) catch return error.WriteFailed;
            },
        }
    }
}

// Closing the stream unblocks the connection thread's pending receive.
pub fn kick_slow(self: *Client) void {
    const was_connected = self.is_connected();
    self.mark_closed();
    if (self.stream) |s| s.shutdown(Server.io, .both) catch {};
    if (was_connected) {
        log.info("Kicking {s} ({s}): outbound queue full (slow client)", .{ self.name[0..self.name_len], self.ip_slice() });
    }
}

// Connection thread only; never hold the queue mutex across a socket write.
fn drain_outbound(self: *Client) bool {
    const q = self.out orelse return false;
    var buf: [drain_buf_bytes]u8 = undefined;
    var wrote_any = false;
    while (true) {
        const n = q.take(Server.io, &buf);
        if (n == 0) break;
        wrote_any = true;
        self.writer.writeAll(buf[0..n]) catch {
            self.mark_closed();
            return wrote_any;
        };
        // Flush any buffered remainder before the next chunk so backends whose
        // net_write sends header and payload in separate calls cannot split a partial header.
        self.writer.flush() catch {
            self.mark_closed();
            return wrote_any;
        };
    }
    return wrote_any;
}

pub fn send_message(self: *Client, id: i8, message: []const u8) !void {
    const pid: i8 = if (id == self.id) -1 else id;
    try self.send_packet(proto.send_message, .{ pid, message });
}

pub fn send_disconnect(self: *Client, reason: []const u8) !void {
    self.phase.store(.closing, .release);
    if (self.out) |q| {
        // Console commands may call this from outside the connection thread.
        var buf: [packet_buf_bytes]u8 = undefined;
        var fixed = std.Io.Writer.fixed(&buf);
        try proto.send_disconnect_to_client(&fixed, reason);
        q.append(Server.io, fixed.buffered()) catch {};
        if (self.transport) |transport| {
            _ = transport.cmpxchgStrong(.open, .closing, .release, .acquire);
        }
        return;
    }
    if (self.local) self.local_write_mutex.lockUncancelable(Server.io);
    defer if (self.local) self.local_write_mutex.unlock(Server.io);

    try proto.send_disconnect_to_client(self.writer, reason);
    self.connected.* = false;
}

pub fn send_ping(self: *Client) !void {
    try self.send_packet(std.Io.Writer.writeByte, .{@as(u8, 0x01)});
}

pub fn send_player_position(self: *Client, id: i8, x: u16, y: u16, z: u16, yaw: u8, pitch: u8) !void {
    try self.send_packet(proto.send_position_to_client, .{ id, x, y, z, yaw, pitch });
}

pub fn send_spawn(self: *Client, packet: *zb.SpawnPlayer) !void {
    try self.send_packet(proto.send_spawn_to_client, .{packet});
}

pub fn send_despawn(self: *Client, id: i8) !void {
    try self.send_packet(proto.send_despawn_to_client, .{id});
}

pub fn send_block_change(self: *Client, x: u16, y: u16, z: u16, block: blocks.Block) !void {
    try self.send_packet(proto.send_block_change_to_client, .{ x, y, z, block });
}

pub fn send_update_player_type(self: *Client, is_op: bool) !void {
    try self.send_packet(proto.send_update_player_type_to_client, .{is_op});
}

pub fn send_player_inventory(self: *Client, inventory: st.Inventory) !void {
    assert(self.game_mode == .survival_test);
    try self.send_packet(proto.send_player_inventory_to_client, .{inventory});
}

pub fn send_player_data(self: *Client, stats: st.PlayerStats) !void {
    assert(self.game_mode == .survival_test);
    try self.send_packet(proto.send_player_data_to_client, .{stats});
}

pub fn send_player_damage(
    self: *Client,
    pid: i8,
    amount: u8,
    health: u8,
    cause: st.DamageCause,
    kb_x: i16,
    kb_y: i16,
    kb_z: i16,
) !void {
    assert(self.game_mode == .survival_test);
    try self.send_packet(proto.send_player_damage_to_client, .{ pid, amount, health, cause, kb_x, kb_y, kb_z });
}

pub fn is_dead(self: *const Client) bool {
    if (self.survival) |s| return s.data.health == 0;
    return false;
}

/// Caller must hold `world.lock_world()` (or exclusive local world access).
pub fn apply_damage(
    self: *Client,
    amount: u8,
    cause: st.DamageCause,
    kb_x: i16,
    kb_y: i16,
    kb_z: i16,
) void {
    assert(self.game_mode == .survival_test);
    assert(amount > 0);
    const survival = &(self.survival orelse return);
    if (survival.data.health == 0) return;

    survival.data.health -|= amount;
    // 10-tick (0.5s) hurt immunity (minecraft.wiki/w/Damage).
    self.hurt_cooldown_ticks = 10;
    if (self.local) world.provider.meta().survival = survival.*;
    if (survival.data.health == 0) {
        if (Server.on_save_survival) |save_fn| {
            save_fn(self.name[0..self.name_len], survival.*);
        }
    }
    self.send_player_damage(-1, amount, survival.data.health, cause, kb_x, kb_y, kb_z) catch {};
}

/// Caller must hold `world.lock_world()`.
pub fn update_fall_state(self: *Client, pose: PlayerPose) void {
    if (self.game_mode != .survival_test) return;
    const survival = &(self.survival orelse return);
    if (survival.data.health == 0) return;

    const tp_serial = self.teleport_serial.load(.acquire);
    if (tp_serial != self.last_teleport_serial) {
        self.last_teleport_serial = tp_serial;
        self.falling = false;
        self.fall_peak_y = pose.y;
        self.last_pose_y = pose.y;
    }

    const dims = world.provider.dims();
    const bx: u16 = pose.x >> 5;
    const eye_by: u16 = pose.y >> 5;
    const bz: u16 = pose.z >> 5;
    const feet_fp: u16 = pose.y -| 51;
    const feet_by: u16 = feet_fp >> 5;
    const body_by: u16 = (pose.y -| 25) >> 5;

    const in_xz = bx < dims.length and bz < dims.depth;
    const eye_block = if (in_xz and eye_by < dims.height) world.provider.get_block(bx, eye_by, bz) else blocks.Block.air;
    const feet_block = if (in_xz and feet_by < dims.height) world.provider.get_block(bx, feet_by, bz) else blocks.Block.air;
    const body_block = if (in_xz and body_by < dims.height) world.provider.get_block(bx, body_by, bz) else blocks.Block.air;

    const in_water = eye_block.is_water() or feet_block.is_water() or body_block.is_water();
    const in_lava = eye_block.is_lava() or feet_block.is_lava() or body_block.is_lava();

    // Ground check across the player's +/-0.3 block horizontal footprint.
    const x_min: u16 = (pose.x -| 10) >> 5;
    const x_max: u16 = (pose.x +| 10) >> 5;
    const z_min: u16 = (pose.z -| 10) >> 5;
    const z_max: u16 = (pose.z +| 10) >> 5;
    const frac_y: u16 = feet_fp & 31;
    var on_ground = feet_by == 0 and frac_y <= 1;
    if (!on_ground) {
        const corners = [4][2]u16{
            .{ x_min, z_min },
            .{ x_max, z_min },
            .{ x_min, z_max },
            .{ x_max, z_max },
        };
        for (corners) |c| {
            if (c[0] >= dims.length or c[1] >= dims.depth) continue;
            if (feet_by > 0 and frac_y <= 1 and feet_by - 1 < dims.height) {
                const below = world.provider.get_block(c[0], feet_by - 1, c[1]);
                if (below.is_solid() and below.bounds().max_y == 16) {
                    on_ground = true;
                    break;
                }
            }
            if (feet_by < dims.height) {
                const b = world.provider.get_block(c[0], feet_by, c[1]);
                if (b == .slab and frac_y >= 15 and frac_y <= 17) {
                    on_ground = true;
                    break;
                }
            }
        }
    }

    if (in_water or in_lava) {
        self.falling = false;
        self.fall_peak_y = pose.y;
    } else if (on_ground) {
        if (self.falling and self.fall_peak_y > pose.y) {
            const drop_fp = self.fall_peak_y - pose.y;
            if (drop_fp >= 128 and survival.data.health > 0) {
                const raw_dmg = (drop_fp - 96) >> 5;
                const dmg: u8 = @intCast(Math.min(raw_dmg, @as(u16, SurvivalState.max_health)));
                self.apply_damage(dmg, .fall, 0, 0, 0);
            }
        }
        self.falling = false;
        self.fall_peak_y = pose.y;
    } else {
        if (!self.falling) {
            if (pose.y < self.last_pose_y) {
                self.falling = true;
                self.fall_peak_y = self.last_pose_y;
            }
        } else if (pose.y > self.fall_peak_y) {
            self.fall_peak_y = pose.y;
        }
    }
    self.last_pose_y = pose.y;
}

fn send_world(self: *Client) !void {
    assert(self.id >= 0);
    assert(self.local or self.out != null);
    try self.send_packet(std.Io.Writer.writeByte, .{@as(u8, 0x02)});
    _ = self.drain_outbound();

    if (self.local) {
        const size = world.provider.dims().to_array();
        try self.send_packet(proto.send_level_finalize_to_client, .{ size[0], size[1], size[2] });
        return;
    }

    const job = &jobs[@intCast(self.id)];
    job.* = .{
        .base = .{ .run = world_send_run },
        .client = self,
    };
    compress_worker.submit(&job.base);
    // The worker streams chunks into the outbound queue; keep draining so a
    // slow peer stalls only this thread, never the compressor.
    var canceled = false;
    while (!job.base.is_done()) {
        const drained = self.drain_outbound();
        if (canceled) {
            std.atomic.spinLoopHint();
        } else if (!drained) {
            Server.io.sleep(.fromMilliseconds(5), .real) catch |err| switch (err) {
                error.Canceled => {
                    // Keep the Client, connection slot, and outbound storage
                    // alive until the raw compressor thread has dropped every
                    // reference. Deinit may cancel the IO task first.
                    canceled = true;
                    self.mark_closed();
                },
            };
        }
    }
    _ = self.drain_outbound();
    if (canceled) return error.Canceled;
    if (job.base.err) |e| return e;
}

fn world_send_run(base: *compress_worker.Job) anyerror!void {
    const job: *WorldSendJob = @fieldParentPtr("base", base);
    try send_world_impl(job.client);
}

fn send_world_impl(self: *Client) !void {
    assert(!self.local);
    var chunk_buf: [1024]u8 = @splat(0);

    const out = self.out orelse return error.WriteFailed;
    const dims = world.provider.dims();
    const volume = dims.volume();
    var sender = ChunkSender.init(self, out, &chunk_buf, @intCast(volume + 4));
    try compress_worker.reset(&sender.interface);

    // Begin journaling under the exclusive world lock so no mutation can fall
    // between capture activation and the first snapshot copy.
    var size_header: [4]u8 = undefined;
    std.mem.writeInt(u32, &size_header, @intCast(volume), .big);
    world.lock_world();
    Server.lock_roster_shared();
    assert(self.catchup_mode.load(.acquire) == .none);
    self.catchup_mode.store(.capturing, .release);
    Server.unlock_roster_shared();
    world.unlock_world();

    try compress_worker.compressor.writer.writeAll(&size_header);
    sender.raw_written = 4;

    try world.provider.write_blocks_yzx(Server.io, &compress_worker.compressor.writer);
    sender.raw_written = @intCast(volume + 4);
    try compress_worker.compressor.finish();

    if (sender.interface.end > 0) {
        var final_chunk: [1024]u8 = @splat(0);
        @memcpy(final_chunk[0..sender.interface.end], sender.interface.buffer[0..sender.interface.end]);
        var packet_buf: [1028]u8 = undefined;
        var packet_writer = std.Io.Writer.fixed(&packet_buf);
        try proto.send_level_chunk_to_client(&packet_writer, @intCast(sender.interface.end), &final_chunk, sender.percent());
        try self.append_world_packet(out, packet_writer.buffered());
    }

    const size = dims.to_array();
    var finalize_buf: [16]u8 = undefined;
    var finalize_writer = std.Io.Writer.fixed(&finalize_buf);
    try proto.send_level_finalize_to_client(&finalize_writer, size[0], size[1], size[2]);
    try self.append_world_packet(out, finalize_writer.buffered());

    // LevelFinalize is now in the normal queue. Close the capture gap while
    // mutations are excluded, promote journaled packets behind it, then let
    // future edits append directly even if the peer is still downloading.
    world.lock_world();
    Server.lock_roster_shared();
    assert(self.catchup_mode.load(.acquire) == .capturing);
    out.promote_catchup(Server.io);
    self.catchup_mode.store(.direct, .release);
    Server.unlock_roster_shared();
    world.unlock_world();
}

pub fn ip_slice(self: *const Client) []const u8 {
    return std.mem.sliceTo(self.ip[0..], 0);
}

pub fn handshake(self: *Client) !void {
    try self.send_packet(proto.send_player_id_to_client, .{ self.game_mode, &Server.server_name, &Server.server_motd, self.is_op.load(.acquire) });

    try self.send_world();

    world.lock_world_shared();
    const spawn = world.find_spawn();
    world.unlock_world_shared();
    var initial_spawn = zb.SpawnPlayer{
        .pid = -1,
        .name = proto.padded_string(self.name[0..self.name_len]),
        .x = spawn[0],
        .y = spawn[1],
        .z = spawn[2],
        .yaw = 0,
        .pitch = 0,
    };
    self.pose.store(.{ .x = initial_spawn.x, .y = initial_spawn.y, .z = initial_spawn.z, .yaw = 0, .pitch = 0 });
    try self.send_packet(proto.send_spawn_to_client, .{&initial_spawn});
    _ = self.drain_outbound();

    // Send existing players to the new joiner before broadcasting the new joiner to others.
    {
        Server.lock_roster_shared();
        defer Server.unlock_roster_shared();

        for (0..Server.players.items.len) |i| {
            const player = &(Server.players.items[i] orelse continue);
            if (player.id == self.id or !player.initialized or !player.authenticated.load(.acquire)) continue;

            const pose = player.pose.load();
            var player_spawn = zb.SpawnPlayer{
                .pid = player.id,
                .name = proto.padded_string(player.name[0..player.name_len]),
                .x = pose.x,
                .y = pose.y,
                .z = pose.z,
                .yaw = pose.yaw,
                .pitch = pose.pitch,
            };
            try self.send_packet(proto.send_spawn_to_client, .{&player_spawn});
            _ = self.drain_outbound();
        }
    }

    const own_pose = self.pose.load();
    try self.send_packet(proto.send_position_to_client, .{ -1, own_pose.x, own_pose.y, own_pose.z, 0, 0 });
    _ = self.drain_outbound();

    if (self.game_mode == .survival_test) {
        var state: SurvivalState = if (Server.on_load_survival) |load_fn|
            load_fn(self.name[0..self.name_len]) orelse .{}
        else if (self.local) blk: {
            world.lock_world_shared();
            defer world.unlock_world_shared();

            break :blk world.provider.meta_const().survival orelse .{};
        } else .{};
        state.sanitize();
        self.survival = state;
        self.selected_slot = 0;
        self.air_ticks = 0;
        self.drown_ticks = 0;
        self.lava_ticks = 0;
        self.hurt_cooldown_ticks = 0;
        self.falling = false;
        self.fall_peak_y = own_pose.y;
        self.last_pose_y = own_pose.y;
        self.last_teleport_serial = self.teleport_serial.load(.acquire);
        try self.send_player_inventory(state.inventory);
        try self.send_player_data(state.data);
        _ = self.drain_outbound();
    }
}

fn announce_join(self: *Client) !void {
    assert(self.authenticated.load(.acquire));
    const pose = self.pose.load();
    var spawn: zb.SpawnPlayer = .{
        .pid = self.id,
        .name = proto.padded_string(self.name[0..self.name_len]),
        .x = pose.x,
        .y = pose.y,
        .z = pose.z,
        .yaw = pose.yaw,
        .pitch = pose.pitch,
    };
    Server.broadcast_spawn_player(self.id, &spawn);
    if (!self.local) {
        try self.send_message(self.id, "&eWelcome to the world!");
        var msg: Message = @splat(' ');
        _ = std.fmt.bufPrint(&msg, "&e{s} joined the game", .{self.name[0..self.name_len]}) catch unreachable;
        Server.broadcast_chat_message(self.id, &msg);
    }
}

pub fn prepare_login(self: *Client, request: LoginRequest) bool {
    // The generated protocol dispatcher has one broad Connected state, so
    // preserve the server's actual login state here as a defense in depth.
    Server.lock_roster();
    defer Server.unlock_roster();

    if (self.phase.load(.acquire) != .awaiting_login or self.initialized) {
        self.reject_protocol("Player ID already received");
        return false;
    }

    if (!self.game_mode.accepts_login(request.protocol_version, request.extension)) {
        self.reject_protocol("Unsupported protocol version!");
        return false;
    }

    const name = login_name(request) catch {
        self.reject_protocol("Invalid username");
        return false;
    };
    for (0..Server.players.items.len) |i| {
        const player = &(Server.players.items[i] orelse continue);
        // Handshaking clients reserve their name; awaiting/closing clients do not.
        const phase = player.phase.load(.acquire);
        if (player.id == self.id or phase == .awaiting_login or phase == .closing) continue;
        if (std.ascii.eqlIgnoreCase(player.name[0..player.name_len], name.value[0..name.len])) {
            self.reject_protocol("A player with that name is already connected!");
            return false;
        }
    }

    self.name = name.value;
    self.name_len = name.len;
    self.phase.store(.handshaking, .release);
    return true;
}

/// Complete the expensive, output-producing half of a login after the name
/// and player slot have already been reserved.
pub fn finish_login(self: *Client) !void {
    if (self.phase.load(.acquire) != .handshaking or self.initialized) return error.InvalidLoginState;

    self.handshake() catch |err| {
        self.phase.store(.closing, .release);
        self.mark_closed();
        return err;
    };
    Server.lock_roster();
    self.initialized = true;
    self.phase.store(.active, .release);
    Server.unlock_roster();
    if (Server.on_client_ready) |ready| try ready(self);
    if (self.authenticated.load(.acquire) and self.session_open()) {
        try self.announce_join();
        if (Server.on_player_join) |join| {
            join(.{ .id = @intCast(self.id), .generation = self.generation }, self.name[0..self.name_len]);
        }
    }
    _ = self.drain_outbound();
}

fn handle_player(ctx: *anyopaque, request: LoginRequest) !void {
    const self = ctx_to_client(ctx);
    if (!self.prepare_login(request)) return;
    try self.finish_login();
}

fn handle_position(ctx: *anyopaque, e: zb.PositionAndOrientationToServer) !void {
    const self = ctx_to_client(ctx);
    if (!require_active(self)) return;
    if (self.is_dead()) return;

    if (!self.authenticated.load(.acquire)) {
        self.apply_position_unauthenticated(e);
        return;
    }
    // Authenticated movement is owned by the ordered host context when one is
    // installed; otherwise the connection thread applies it directly.
    if (Server.on_gameplay_action) |hook| {
        hook(.{ .position = .{
            .client = self,
            .x = e.x,
            .y = e.y,
            .z = e.z,
            .yaw = e.yaw,
            .pitch = e.pitch,
            .teleport_serial = self.teleport_serial.load(.acquire),
        } });
        return;
    }
    const next_pose: PlayerPose = .{ .x = e.x, .y = e.y, .z = e.z, .yaw = e.yaw, .pitch = e.pitch };
    if (self.game_mode == .survival_test) {
        world.lock_world();
        defer world.unlock_world();

        if (self.is_dead()) return;
        self.pose.store(next_pose);
        self.update_fall_state(next_pose);
        return;
    }
    self.pose.store(next_pose);
}

/// Unauthenticated clients keep their authoritative pose and only get
/// orientation corrections; the connection thread remains the sole writer.
fn apply_position_unauthenticated(self: *Client, e: zb.PositionAndOrientationToServer) void {
    var pose = self.pose.load();
    pose.yaw = e.yaw;
    pose.pitch = e.pitch;
    self.pose.store(pose);
    self.send_player_position(-1, pose.x, pose.y, pose.z, pose.yaw, pose.pitch) catch {};
}

/// Apply an authenticated position report on the ordered gameplay context.
pub fn apply_position(self: *Client, e: zb.PositionAndOrientationToServer) void {
    if (self.is_dead()) return;
    if (!self.authenticated.load(.acquire)) {
        self.apply_position_unauthenticated(e);
        return;
    }
    const next_pose: PlayerPose = .{ .x = e.x, .y = e.y, .z = e.z, .yaw = e.yaw, .pitch = e.pitch };
    if (self.game_mode == .survival_test) {
        world.lock_world();
        defer world.unlock_world();

        if (self.is_dead()) return;
        self.pose.store(next_pose);
        self.update_fall_state(next_pose);
        return;
    }
    self.pose.store(next_pose);
}

fn handle_message(ctx: *anyopaque, event: zb.Message) !void {
    const self = ctx_to_client(ctx);
    if (!require_active(self)) return;

    const trimmed = std.mem.trim(u8, &event.message, " \x00");
    if (trimmed.len > 0 and trimmed[0] == '/') {
        if (Server.on_command) |dispatch| {
            dispatch(self, trimmed[1..]);
        } else {
            try self.send_message(self.id, "&eCommands are only available on multiplayer servers");
        }
        return;
    }

    if (!self.authenticated.load(.acquire)) {
        self.auth_prompt();
        return;
    }
    var dup_buf: Message = @splat(' ');
    const prefix = std.fmt.bufPrint(&dup_buf, "&f{s}: ", .{self.name[0..self.name_len]}) catch unreachable;
    const len = Math.min(trimmed.len, dup_buf.len - prefix.len);
    @memcpy(dup_buf[prefix.len..][0..len], trimmed[0..len]);

    // Translate Minecraft's alternate '%' color prefix.
    for (0..dup_buf.len - 1) |i| {
        if (dup_buf[i] != '%') continue;
        const next = dup_buf[i + 1];
        const is_color = (next >= '0' and next <= '9') or (next >= 'a' and next <= 'f');
        if (is_color) dup_buf[i] = '&';
    }

    Server.broadcast_chat_message(self.id, &dup_buf);
}

fn handle_set_block(ctx: *anyopaque, event: zb.SetBlockToServer) !void {
    const self = ctx_to_client(ctx);
    if (!require_active(self)) return;

    const dims = world.provider.dims();
    if (event.x >= dims.length or event.y >= dims.height or event.z >= dims.depth)
        return;

    if (!self.authenticated.load(.acquire)) {
        world.lock_world();
        defer world.unlock_world();

        try self.send_block_change(event.x, event.y, event.z, world.provider.get_block(event.x, event.y, event.z));
        return;
    }

    if (Server.on_gameplay_action) |hook| {
        hook(.{ .set_block = .{
            .client = self,
            .x = event.x,
            .y = event.y,
            .z = event.z,
            .mode = event.mode,
            .block = event.block,
            .slot = self.selected_slot,
        } });
        return;
    }
    apply_set_block(self, event, self.selected_slot);
}

/// Apply an authenticated block edit under the exclusive world lock. Runs on
/// the connection thread when no host context is installed, and on the
/// ordered gameplay context after host interception otherwise.
pub fn apply_set_block(self: *Client, event: zb.SetBlockToServer, slot_index: u8) void {
    world.lock_world();
    defer world.unlock_world();

    if (!self.session_open()) {
        self.send_block_change(event.x, event.y, event.z, world.provider.get_block(event.x, event.y, event.z)) catch {};
        return;
    }
    const dims = world.provider.dims();
    if (event.x >= dims.length or event.y >= dims.height or event.z >= dims.depth) return;

    // Validate untrusted mode bytes before converting to an enum.
    const mode = std.enums.fromInt(zb.ClickMode, event.mode) orelse return;

    const block: blocks.Block = @fromBackingInt(@intCast(event.block));

    if (mode == .create and block.is_fluid() and self.game_mode == .classic) {
        return;
    }

    const old_block = world.provider.get_block(event.x, event.y, event.z);
    if (self.is_dead()) {
        self.send_block_change(event.x, event.y, event.z, old_block) catch {};
        return;
    }

    var survival_slot: ?usize = null;
    if (mode == .create and self.game_mode == .survival_test) {
        const survival = &(self.survival orelse return);
        const block_id = @backingInt(block);
        if (block.is_air() or block.is_fluid() or
            slot_index >= survival.inventory.slots.len or
            survival.inventory.slots[slot_index].block != block_id or
            survival.inventory.slots[slot_index].count == 0)
        {
            self.send_block_change(event.x, event.y, event.z, old_block) catch {};
            self.send_player_inventory(survival.inventory) catch {};
            return;
        }
        survival_slot = slot_index;
    }

    var emitted: u32 = 0;
    if (mode == .destroy) {
        emitted = world.set_block(Server.block_change_sink, event.x, event.y, event.z, .air);
    } else {
        // Partial blocks can be targeted through their empty subvolume. Only
        // air and fluids are replaceable, except slab + slab promotes in-place.
        if (old_block == .slab and block == .slab) {
            emitted = world.set_block(Server.block_change_sink, event.x, event.y, event.z, .double_slab);
        } else if (!old_block.is_place_replaceable()) {
            Server.broadcast_block_change(event.x, event.y, event.z, old_block);
            return;
        } else if (block == .slab and event.y > 0 and
            world.provider.get_block(event.x, event.y - 1, event.z) == .slab)
        {
            // Reassert this cell to undo optimistic client placement before upgrading the slab below.
            Server.broadcast_block_change(event.x, event.y, event.z, old_block);
            emitted = world.set_block(Server.block_change_sink, event.x, event.y - 1, event.z, .double_slab);
        } else {
            emitted = world.set_block(Server.block_change_sink, event.x, event.y, event.z, block);
        }
    }

    if (mode == .create and block == .sponge and emitted > 0) {
        world.sponge_absorb(Server.block_change_sink, event.x, event.y, event.z);
    }
    if (mode == .destroy and old_block == .sponge) {
        world.sponge_release(event.x, event.y, event.z);
    }

    if (emitted > 0) {
        if (survival_slot) |slot_idx| {
            if (self.survival) |*s| {
                const slot = &s.inventory.slots[slot_idx];
                assert(slot.count > 0);
                slot.count -= 1;
                if (slot.count == 0) slot.block = 0;
                if (self.local) world.provider.meta().survival = s.*;
                self.send_player_inventory(s.inventory) catch {};
            }
        }
    }

    // A host policy guard may have denied the whole logical operation (for
    // example a gravity landing cell inside a protected claim); reassert the
    // settled cell so the client's predicted state cannot drift. Committed
    // operations already corrected clients through the change sink.
    if (emitted == 0) {
        const settled = world.provider.get_block(event.x, event.y, event.z);
        const promoted = mode == .create and old_block == .slab and block == .slab;
        if (promoted or settled != if (mode == .destroy) blocks.Block.air else block) {
            Server.broadcast_block_change(event.x, event.y, event.z, settled);
        }
    }
}

fn handle_select_slot(ctx: *anyopaque, event: st.SelectSlotToServer) !void {
    const self = ctx_to_client(ctx);
    if (!require_active(self)) return;
    if (event.slot >= 9) return;
    self.selected_slot = event.slot;
}

fn handle_consume_item(ctx: *anyopaque, event: st.ConsumeItemToServer) !void {
    const self = ctx_to_client(ctx);
    if (!require_active(self)) return;
    if (!self.authenticated.load(.acquire)) return;

    if (Server.on_gameplay_action) |hook| {
        hook(.{ .consume_item = .{
            .client = self,
            .slot = event.slot,
            .block = event.block,
        } });
        return;
    }
    self.apply_consume_item(event.slot, event.block);
}

pub fn apply_consume_item(self: *Client, slot_index: u8, raw_block: u8) void {
    world.lock_world();
    defer world.unlock_world();

    if (!self.session_open() or self.game_mode != .survival_test) return;
    const survival = &(self.survival orelse return);
    if (survival.data.health == 0) return;
    if (slot_index >= survival.inventory.slots.len) return;

    const slot = &survival.inventory.slots[slot_index];
    if (slot.block != raw_block or slot.count == 0) {
        self.send_player_inventory(survival.inventory) catch {};
        return;
    }

    const block: blocks.Block = @fromBackingInt(raw_block);
    // Survival Test mushrooms: brown +5 HP, red -3 HP
    // (minecraft.wiki/w/Java_Edition_Classic_0.24_SURVIVAL_TEST).
    switch (block) {
        .mushroom_1 => {
            if (survival.data.health >= SurvivalState.max_health) return;
            survival.data.health = Math.min(SurvivalState.max_health, survival.data.health + 5);
            slot.count -= 1;
            if (slot.count == 0) slot.block = 0;
            if (self.local) world.provider.meta().survival = survival.*;
            self.send_player_inventory(survival.inventory) catch {};
            self.send_player_data(survival.data) catch {};
        },
        .mushroom_2 => {
            slot.count -= 1;
            if (slot.count == 0) slot.block = 0;
            if (self.local) world.provider.meta().survival = survival.*;
            self.send_player_inventory(survival.inventory) catch {};
            self.apply_damage(3, .mushroom, 0, 0, 0);
        },
        else => {},
    }
}

fn handle_respawn(ctx: *anyopaque, _: st.RespawnToServer) !void {
    const self = ctx_to_client(ctx);
    if (!require_active(self)) return;
    if (!self.authenticated.load(.acquire)) return;

    if (Server.on_gameplay_action) |hook| {
        hook(.{ .respawn = .{ .client = self } });
        return;
    }
    self.apply_respawn();
}

pub fn apply_respawn(self: *Client) void {
    world.lock_world();
    defer world.unlock_world();

    if (!self.session_open() or self.game_mode != .survival_test) return;
    const survival = &(self.survival orelse return);
    if (survival.data.health > 0) return;

    survival.* = .{};
    self.selected_slot = 0;
    self.air_ticks = 0;
    self.drown_ticks = 0;
    self.lava_ticks = 0;
    self.hurt_cooldown_ticks = 0;
    self.falling = false;

    const spawn = world.find_spawn();
    self.pose.store(.{ .x = spawn[0], .y = spawn[1], .z = spawn[2], .yaw = 0, .pitch = 0 });
    _ = self.teleport_serial.fetchAdd(1, .release);
    self.last_teleport_serial = self.teleport_serial.load(.acquire);
    self.fall_peak_y = spawn[1];
    self.last_pose_y = spawn[1];

    if (self.local) world.provider.meta().survival = survival.*;
    if (Server.on_save_survival) |save_fn| {
        save_fn(self.name[0..self.name_len], survival.*);
    }
    self.send_player_position(-1, spawn[0], spawn[1], spawn[2], 0, 0) catch {};
    self.send_player_inventory(survival.inventory) catch {};
    self.send_player_data(survival.data) catch {};
}

pub fn init(self: *Client) void {
    switch (self.game_mode) {
        inline else => |mode| {
            const Mod = if (mode == .classic) zb else st;
            var proto_inst = Mod.Protocol.init(.client, .Connected, self);
            proto_inst.handles.onPlayerIDToServer = struct {
                fn call(ctx: *anyopaque, event: Mod.PlayerIDToServer) !void {
                    try handle_player(ctx, .{
                        .protocol_version = event.protocol_version,
                        .username = event.username,
                        .key = event.key,
                        .extension = event.extension,
                    });
                }
            }.call;
            proto_inst.handles.onPositionAndOrientationToServer = struct {
                fn call(ctx: *anyopaque, e: Mod.PositionAndOrientationToServer) !void {
                    try handle_position(ctx, .{
                        .pid = e.pid,
                        .x = e.x,
                        .y = e.y,
                        .z = e.z,
                        .yaw = e.yaw,
                        .pitch = e.pitch,
                    });
                }
            }.call;
            proto_inst.handles.onMessage = struct {
                fn call(ctx: *anyopaque, event: Mod.Message) !void {
                    try handle_message(ctx, .{
                        .pid = event.pid,
                        .message = event.message,
                    });
                }
            }.call;
            proto_inst.handles.onSetBlockToServer = struct {
                fn call(ctx: *anyopaque, event: Mod.SetBlockToServer) !void {
                    try handle_set_block(ctx, .{
                        .x = event.x,
                        .y = event.y,
                        .z = event.z,
                        .mode = event.mode,
                        .block = event.block,
                    });
                }
            }.call;
            if (mode == .survival_test) {
                proto_inst.handles.onSelectSlotToServer = handle_select_slot;
                proto_inst.handles.onConsumeItemToServer = handle_consume_item;
                proto_inst.handles.onRespawnToServer = handle_respawn;
            }
            self.protocol = @unionInit(ProtocolDispatcher, @tagName(mode), proto_inst);
        },
    }
}

/// Process one buffered singleplayer packet without blocking.
pub fn try_process_packet(self: *Client) bool {
    return self.process_packet(self.reader) catch |err| switch (err) {
        // An empty FakeConn ring is the normal idle case.
        error.ReadFailed => false,
        else => {
            log.err("process packet failed for client id={d}: {}", .{ self.id, err });
            return false;
        },
    };
}

pub fn drain_packets(self: *Client) void {
    while (self.try_process_packet()) {}
}

pub const ReceivePollResult = Host.ReceivePollResult;

pub fn receive_poll(io: std.Io, stream: *const std.Io.net.Stream, dst: []u8, poll_ms: i64) ReceivePollResult {
    assert(dst.len > 0);
    assert(poll_ms > 0);
    if (Host.receive_poll) |poll| return poll(io, stream, dst, poll_ms);
    if (comptime caps.network.afd_sockets) {
        // Threaded's receiveTimeout always fails with ConcurrencyUnavailable
        // on Windows sockets, so let AFD enforce the poll timeout instead.
        const windows = std.os.windows;
        const NtStatus = @field(windows, "NTSTATUS");
        var poll: extern struct {
            timeout: i64,
            handle_count: u32,
            exclusive: u32,
            handle: std.Io.net.Socket.Handle,
            events: u32,
            status: NtStatus,
        } = .{
            .timeout = -poll_ms * 10_000,
            .handle_count = 1,
            .exclusive = 0,
            .handle = stream.socket.handle,
            .events = 0x01 | 0x08 | 0x10, // AFD_POLL_RECEIVE | DISCONNECT | ABORT
            .status = @field(NtStatus, "SUCCESS"),
        };
        const poll_bytes = std.mem.asBytes(&poll);
        const polled = io.operate(.{ .device_io_control = .{
            .file = .{ .handle = stream.socket.handle, .flags = .{ .nonblocking = true } },
            .code = @field(@field(@field(windows, "IOCTL"), "AFD"), "POLL"),
            .in = poll_bytes,
            .out = poll_bytes,
        } }) catch |err| return switch (err) {
            error.Canceled => .canceled,
        };
        switch (polled.device_io_control.u.Status) {
            @field(NtStatus, "SUCCESS"), @field(NtStatus, "TIMEOUT") => if (poll.handle_count == 0) return .timeout,
            else => return .failed,
        }

        var bufs = [_][]u8{dst};
        const read = io.operate(.{ .net_read = .{
            .socket_handle = stream.socket.handle,
            .data = &bufs,
        } }) catch |err| return switch (err) {
            error.Canceled => .canceled,
        };
        const n = (read.net_read catch return .failed).data_len;
        return if (n == 0) .closed else .{ .bytes = n };
    }

    if (comptime caps.network.psp_select_sockets) {
        // pspsdk's Io.batchAwaitConcurrent panics, so poll with sceNetInetSelect
        // before issuing a single net_read.
        const FdSet = extern struct { fds_bits: [8]u32 };
        const Timeval = extern struct { tv_sec: u32, tv_usec: u32 };
        const psp = struct {
            extern fn sceNetInetSelect(
                n: c_int,
                readfds: ?*FdSet,
                writefds: ?*FdSet,
                exceptfds: ?*FdSet,
                timeout: ?*Timeval,
            ) callconv(.c) c_int;
            extern fn sceNetInetGetErrno() callconv(.c) c_int;
        };

        io.checkCancel() catch return .canceled;

        const fd = stream.socket.handle;
        if (fd < 0 or fd >= 256) return .failed;
        const fd_u: usize = @intCast(fd);
        var readfds: FdSet = .{ .fds_bits = @splat(0) };
        readfds.fds_bits[fd_u >> 5] = @as(u32, 1) << @intCast(fd_u & 31);
        const sec = @divTrunc(poll_ms, 1000);
        const usec = @rem(poll_ms, 1000) * 1000;
        var tv: Timeval = .{
            .tv_sec = @intCast(Math.min(sec, @as(i64, std.math.maxInt(u32)))),
            .tv_usec = @intCast(usec),
        };

        const ready = psp.sceNetInetSelect(fd + 1, &readfds, null, null, &tv);
        if (ready == 0) return .timeout;
        if (ready < 0) {
            const eintr: c_int = 4;
            if (psp.sceNetInetGetErrno() == eintr) return .timeout;
            return .failed;
        }

        var bufs = [_][]u8{dst};
        const read = io.operate(.{ .net_read = .{
            .socket_handle = fd,
            .data = &bufs,
        } }) catch |err| return switch (err) {
            error.Canceled => .canceled,
        };
        const n = (read.net_read catch return .failed).data_len;
        return if (n == 0) .closed else .{ .bytes = n };
    }

    if (comptime caps.network.switch_poll_sockets) {
        // Switch's newlib_io inherits Io.failing.batchAwaitConcurrent, so poll
        // readability via newlib poll() before issuing a single net_read.
        const PollFd = extern struct {
            fd: c_int,
            events: c_short,
            revents: c_short,
        };
        const switch_c = struct {
            extern fn poll(fds: [*]PollFd, nfds: c_ulong, timeout: c_int) callconv(.c) c_int;
            extern fn __errno() callconv(.c) *c_int;
        };

        io.checkCancel() catch return .canceled;

        const poll_in: c_short = 0x0001;
        var pfd = [_]PollFd{.{
            .fd = stream.socket.handle,
            .events = poll_in,
            .revents = 0,
        }};
        const timeout_ms: c_int = @intCast(Math.min(poll_ms, @as(i64, std.math.maxInt(c_int))));
        const ready = switch_c.poll(&pfd, 1, timeout_ms);
        if (ready == 0) return .timeout;
        if (ready < 0) {
            const eintr: c_int = 4;
            if (switch_c.__errno().* == eintr) return .timeout;
            return .failed;
        }

        var bufs = [_][]u8{dst};
        const read = io.operate(.{ .net_read = .{
            .socket_handle = stream.socket.handle,
            .data = &bufs,
        } }) catch |err| return switch (err) {
            error.Canceled => .canceled,
        };
        const n = (read.net_read catch return .failed).data_len;
        return if (n == 0) .closed else .{ .bytes = n };
    }

    const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(poll_ms), .clock = .real } };
    const msg = stream.socket.receiveTimeout(io, dst, timeout) catch |err| switch (err) {
        error.Timeout => return .timeout,
        error.Canceled => return .canceled,
        else => return .failed,
    };
    return if (msg.data.len == 0) .closed else .{ .bytes = msg.data.len };
}

/// Drain outbound packets between reads on this client's connection thread.
pub fn read_loop(self: *Client) void {
    const stream = self.stream orelse {
        self.mark_closed();
        return;
    };

    var inbuf: [in_buf_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &inbuf);

    // Salvage bytes the pending-login phase prefetched past the login frame
    // into the Stream.Reader buffer; that reader is not used afterwards.
    const prefetched = self.reader.buffered();
    const prefetched_len = Math.min(prefetched.len, inbuf.len);
    @memcpy(inbuf[0..prefetched_len], prefetched[0..prefetched_len]);
    std.crypto.secureZero(u8, @constCast(prefetched));
    var in_len: usize = prefetched_len;

    while (self.is_connected()) {
        _ = self.check_auth_deadline();
        _ = self.drain_outbound();
        if (self.transport.?.load(.acquire) == .closing) {
            self.mark_closed();
            stream.shutdown(Server.io, .both) catch {};
            return;
        }

        var fixed = std.Io.Reader.fixed(inbuf[0..in_len]);
        while (self.accepts_packets()) {
            const processed = self.process_packet(&fixed) catch |err| switch (err) {
                // No complete packet buffered yet; wait for more bytes.
                error.EndOfStream => break,
                else => {
                    self.mark_closed();
                    return;
                },
            };
            if (!processed) {
                _ = self.drain_outbound();
                self.mark_closed();
                stream.shutdown(Server.io, .both) catch {};
                return;
            }
        }
        if (!self.is_connected()) return;
        if (!self.accepts_packets()) continue;

        const remaining = fixed.bufferedLen();
        std.mem.copyForwards(u8, inbuf[0..remaining], inbuf[in_len - remaining .. in_len]);
        std.crypto.secureZero(u8, inbuf[remaining..in_len]);
        in_len = remaining;
        assert(in_len < inbuf.len);

        switch (receive_poll(Server.io, stream, inbuf[in_len..], 25)) {
            .bytes => |n| in_len += n,
            .timeout => continue,
            .canceled => return,
            .closed, .failed => {
                self.mark_closed();
                return;
            },
        }
    }
}

test "phase-invalid packets disconnect before dispatch" {
    const cases = [_]struct { phase: ConnectionPhase, packet_id: u8 }{
        .{ .phase = .active, .packet_id = 0x00 },
        .{ .phase = .awaiting_login, .packet_id = 0x05 },
        .{ .phase = .awaiting_login, .packet_id = 0x0D },
        .{ .phase = .handshaking, .packet_id = 0x00 },
    };
    for (cases) |case| {
        const packet = [_]u8{case.packet_id};
        var reader = std.Io.Reader.fixed(&packet);
        var output: [256]u8 = undefined;
        var writer = std.Io.Writer.fixed(&output);
        var connected = true;
        var client: Client = .{
            .reader = &reader,
            .writer = &writer,
            .connected = &connected,
            .phase = .init(case.phase),
        };

        try std.testing.expect(!(try client.process_packet(&reader)));
        try std.testing.expect(!connected);
        try std.testing.expectEqual(@as(usize, 0), reader.seek);
        try std.testing.expectEqual(@as(u8, 0x0E), writer.buffered()[0]);
    }
}
