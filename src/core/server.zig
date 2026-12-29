const std = @import("std");
const assert = std.debug.assert;
const blocks = @import("blocks.zig");
const protocol = @import("protocol.zig");
pub const Client = @import("client.zig");
const OutboundQueue = @import("outbound_queue.zig").OutboundQueue;
const world = @import("world.zig");
const world_dims = @import("world_dims.zig");
const compress_worker = @import("compress_worker.zig");
const zb = @import("protocol");
const Math = @import("math");

const log = std.log.scoped(.server);

pub const MaxPlayers = 128;

/// Inputs needed to load or generate a world. The save location is relative
/// to the host's data directory and includes the file name.
pub const WorldConfig = struct {
    seed: u64,
    save_location: []const u8,
    save_format: world.SaveFormat = world.default_format,
    game_mode: world.GameMode = .classic,
    size: world_dims.WorldSize = .normal,
    height: world_dims.WorldHeight = .normal,
    max_load_volume: usize = world_dims.max_volume,
    max_gen_volume: usize = world_dims.max_volume,
    /// Non-null enables LRU swap-file streaming (embedded clients); null uses
    /// fixed in-RAM storage (standalone servers, WASM).
    streaming_pool_pages: ?usize = null,

    pub fn dims(self: WorldConfig) world.WorldDims {
        return world_dims.from_presets(self.size, self.height);
    }
};

pub const default_save_location: []const u8 = "saves/world.cw";
pub const root_default_save_file_name: []const u8 = "world.cw";
pub const legacy_save_file_name: []const u8 = "world.dat";
pub const default_server_name = "CrossCraft Server";
pub const default_server_motd = "Welcome to CrossCraft!";

const BootConfig = struct {
    world: WorldConfig,
};

pub const StandaloneConfig = struct {
    world: WorldConfig,
    server_name: []const u8 = default_server_name,
    server_motd: []const u8 = default_server_motd,
};

pub const GameConfig = union(enum) {
    standalone: StandaloneConfig,
    embedded: BootConfig,
};

pub var io: std.Io = undefined;
pub var save_dir: std.Io.Dir = undefined;
var save_dir_owned: bool = false;

pub var server_name: [64]u8 = protocol.padded_string(default_server_name);
pub var server_motd: [64]u8 = protocol.padded_string(default_server_motd);

/// Optional host callback for mirroring broadcast chat.
pub var on_broadcast_chat: ?*const fn ([]const u8) void = null;
pub var on_client_ready: ?*const fn (*Client) anyerror!void = null;
pub var on_command: ?*const fn (*Client, []const u8) void = null;

/// Gameplay requests forwarded to the ordered host context. When installed,
/// authenticated movement, edits, and the join/leave lifecycle bypass the
/// inline connection-thread path; the host revalidates handles before acting.
pub const GameplayAction = union(enum) {
    position: struct {
        client: *Client,
        x: u16,
        y: u16,
        z: u16,
        yaw: u8,
        pitch: u8,
        teleport_serial: u32,
    },
    set_block: struct {
        client: *Client,
        x: u16,
        y: u16,
        z: u16,
        mode: u8,
        block: u8,
        slot: u8,
    },
    consume_item: struct {
        client: *Client,
        slot: u8,
        block: u8,
    },
    respawn: struct {
        client: *Client,
    },
};

pub var on_gameplay_action: ?*const fn (GameplayAction) void = null;
pub var on_player_join: ?*const fn (PlayerHandle, []const u8) void = null;
pub var on_player_leave: ?*const fn (PlayerHandle, []const u8) void = null;
pub var on_load_survival: ?*const fn ([]const u8) ?world.SurvivalState = null;
pub var on_save_survival: ?*const fn ([]const u8, world.SurvivalState) void = null;

pub const PlayerInfo = struct {
    handle: PlayerHandle,
    name_buf: [16]u8 = @splat(0),
    name_len: u8 = 0,
    x: u16 = 0,
    y: u16 = 0,
    z: u16 = 0,
    yaw: u8 = 0,
    pitch: u8 = 0,
    op: bool = false,
    authenticated: bool = false,

    pub fn name(self: *const PlayerInfo) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

/// Snapshot connected players without exposing roster pointers. Callers must
/// not hold the world lock: pose reads take the roster lock briefly.
pub fn snapshot_players(out: *[MaxPlayers]PlayerInfo) usize {
    lock_roster_shared();
    defer unlock_roster_shared();

    var count: usize = 0;
    for (0..MaxPlayers) |i| {
        const client = &(players.items[i] orelse continue);
        if (!client.initialized) continue;
        const pose = client.pose.load();
        out[count] = .{
            .handle = .{ .id = @intCast(i), .generation = client.generation },
            .name_len = client.name_len,
            .x = pose.x,
            .y = pose.y,
            .z = pose.z,
            .yaw = pose.yaw,
            .pitch = pose.pitch,
            .op = client.is_op.load(.acquire),
            .authenticated = client.authenticated.load(.acquire),
        };
        @memcpy(out[count].name_buf[0..client.name_len], client.name[0..client.name_len]);
        count += 1;
    }
    return count;
}

/// Resolve a player snapshot by case-insensitive name.
pub fn snapshot_player_by_name(name: []const u8, out: *PlayerInfo) bool {
    lock_roster_shared();
    defer unlock_roster_shared();

    for (0..MaxPlayers) |i| {
        const client = &(players.items[i] orelse continue);
        if (!client.initialized) continue;
        if (!std.ascii.eqlIgnoreCase(client.name[0..client.name_len], name)) continue;
        const pose = client.pose.load();
        out.* = .{
            .handle = .{ .id = @intCast(i), .generation = client.generation },
            .name_len = client.name_len,
            .x = pose.x,
            .y = pose.y,
            .z = pose.z,
            .yaw = pose.yaw,
            .pitch = pose.pitch,
            .op = client.is_op.load(.acquire),
            .authenticated = client.authenticated.load(.acquire),
        };
        @memcpy(out.name_buf[0..client.name_len], client.name[0..client.name_len]);
        return true;
    }
    return false;
}

pub const TeleportError = error{ UnknownPlayer, Unauthenticated, UnsafeDestination };

/// Feet position in block units of a valid teleport destination, checked
/// against world bounds and non-solid feet/head cells.
pub fn safe_destination(x: u16, y: u16, z: u16) bool {
    const dims = world.provider.dims();
    if (x >= dims.length or y + 1 >= dims.height or z >= dims.depth) return false;
    if (world.provider.get_block(x, y, z).is_solid()) return false;
    if (world.provider.get_block(x, y + 1, z).is_solid()) return false;
    return true;
}

/// Teleport a player by generation-checked handle. Protocol pose scaling and
/// the feet offset are applied here; callers pass block-unit feet positions.
/// The pose write happens on the caller's thread; teleports are only issued
/// from the ordered gameplay context, which is the single authenticated pose
/// writer.
pub fn teleport_handle_block(handle: PlayerHandle, x: u16, y: u16, z: u16, yaw: u8, pitch: u8) TeleportError!void {
    lock_roster();
    defer unlock_roster();

    const client = client_from_handle_locked(handle) orelse return error.UnknownPlayer;
    if (!client.initialized or !client.authenticated.load(.acquire)) return error.Unauthenticated;

    world.lock_world_shared();
    defer world.unlock_world_shared();

    if (!safe_destination(x, y, z)) return error.UnsafeDestination;

    const proto_x: u16 = @intCast(@as(u32, x) * 32 + 16);
    const proto_y: u16 = @intCast(@as(u32, y) * 32 + 51);
    const proto_z: u16 = @intCast(@as(u32, z) * 32 + 16);
    client.pose.store(.{ .x = proto_x, .y = proto_y, .z = proto_z, .yaw = yaw, .pitch = pitch });
    _ = client.teleport_serial.fetchAdd(1, .release);

    for (0..MaxPlayers) |i| {
        const recipient = &(players.items[i] orelse continue);
        if (!recipient.initialized) continue;
        const pid: i8 = if (recipient.id == client.id) -1 else client.id;
        recipient.send_player_position(pid, proto_x, proto_y, proto_z, yaw, pitch) catch continue;
    }
}

pub var players: PlayerSlots = .{};
var player_generations: [MaxPlayers]u32 = @splat(0);

/// Roster synchronization is separate from the Core-owned world lock.
var roster_lock: std.Io.RwLock = .init;

pub const PlayerHandle = struct {
    id: u8,
    generation: u32,
};

pub fn lock_roster() void {
    roster_lock.lockUncancelable(io);
}

pub fn unlock_roster() void {
    roster_lock.unlock(io);
}

pub fn lock_roster_shared() void {
    roster_lock.lockSharedUncancelable(io);
}

pub fn unlock_roster_shared() void {
    roster_lock.unlockShared(io);
}

pub const block_change_sink: world.WorldSimulation.BlockChangeSink = .{ .emit_fn = emit_block_change };

fn emit_block_change(_: ?*anyopaque, change: world.WorldSimulation.BlockChange) void {
    broadcast_block_change(change.x, change.y, change.z, change.block);
}

var save_file_name_buf: [256]u8 = undefined;

pub fn init(
    alloc: std.mem.Allocator,
    scratch_alloc: std.mem.Allocator,
    _io: std.Io,
    data_dir: std.Io.Dir,
    config: GameConfig,
) !void {
    io = _io;
    roster_lock = .init;
    player_generations = @splat(0);

    server_name = protocol.padded_string(default_server_name);
    server_motd = protocol.padded_string(default_server_motd);

    var wcfg: WorldConfig = undefined;
    switch (config) {
        .standalone => |standalone| {
            wcfg = standalone.world;
            server_name = protocol.padded_string(standalone.server_name);
            server_motd = protocol.padded_string(standalone.server_motd);
        },
        .embedded => |embedded| {
            wcfg = embedded.world;
        },
    }
    if (wcfg.save_location.len == 0) {
        log.err("WorldConfig.save_location must not be empty", .{});
        return error.InvalidSaveLocation;
    }
    if (std.mem.eql(u8, wcfg.save_location, root_default_save_file_name)) {
        wcfg.save_location = default_save_location;
    }

    // Promote old root saves into the default location before the saver opens
    // it. Format sniffing handles classic_dat content copied from world.dat;
    // the post-load upgrade save (world.zig) rewrites it as classic_cw.
    migrate_legacy_save(data_dir, wcfg);

    const split = split_save_location(wcfg.save_location);
    save_dir = if (split.parent.len == 0) data_dir else try data_dir.createDirPathOpen(io, split.parent, .{});
    save_dir_owned = split.parent.len > 0;
    errdefer if (save_dir_owned) {
        save_dir.close(io);
        save_dir_owned = false;
        save_dir = undefined;
    };
    const save_file_name = copy_save_file_name(split.file_name) catch |err| {
        log.err("WorldConfig.save_location file name is invalid: {}", .{err});
        return err;
    };
    log.info("Using save location '{s}'", .{wcfg.save_location});

    var scratch = std.heap.ArenaAllocator.init(scratch_alloc);
    defer scratch.deinit();

    // World generation queues an initial save; compression must be ready first.
    // Its allocator must survive until the host joins the worker thread.
    try compress_worker.init(alloc, io);
    errdefer compress_worker.deinit();

    const storage_mode: world.StorageMode = if (wcfg.streaming_pool_pages) |pages|
        .{ .streaming = .{
            .swap_dir = save_dir,
            .swap_name = ".world.swap",
            .max_pool_pages = pages,
        } }
    else
        .fixed;

    // Existing saves restore their seed and dimensions. World storage must use
    // the raw allocator because it allocates and frees during initialization.
    try world.init(
        alloc,
        scratch.allocator(),
        io,
        save_dir,
        save_file_name,
        wcfg.dims(),
        wcfg.max_load_volume,
        wcfg.max_gen_volume,
        wcfg.seed,
        wcfg.save_format,
        wcfg.game_mode,
        storage_mode,
    );
    log.info("World geometry: {}x{}x{}", .{ wcfg.dims().length, wcfg.dims().height, wcfg.dims().depth });
}

const SplitPath = struct {
    parent: []const u8,
    file_name: []const u8,
};

// Save paths use forward slashes on every platform.
fn split_save_location(path: []const u8) SplitPath {
    if (std.mem.lastIndexOfScalar(u8, path, '/')) |sep| {
        return .{ .parent = path[0..sep], .file_name = path[sep + 1 ..] };
    }
    return .{ .parent = "", .file_name = path };
}

fn copy_save_file_name(file_name: []const u8) ![]const u8 {
    if (file_name.len == 0 or file_name.len > save_file_name_buf.len) return error.InvalidSaveLocation;
    @memcpy(save_file_name_buf[0..file_name.len], file_name);
    return save_file_name_buf[0..file_name.len];
}

/// Move old root saves into the default `saves/` layout without touching a
/// custom save location or replacing an existing destination.
fn migrate_legacy_save(data_dir: std.Io.Dir, wcfg: WorldConfig) void {
    if (!std.mem.eql(u8, wcfg.save_location, default_save_location)) return;

    if (file_exists(data_dir, wcfg.save_location)) return;

    const split = split_save_location(wcfg.save_location);
    if (split.parent.len > 0) {
        var new_dir = data_dir.createDirPathOpen(io, split.parent, .{}) catch |err| {
            log.warn("legacy save migration: failed to create '{s}': {}", .{ split.parent, err });
            return;
        };
        new_dir.close(io);
    }

    if (file_exists(data_dir, root_default_save_file_name)) {
        data_dir.rename(root_default_save_file_name, data_dir, wcfg.save_location, io) catch |err| {
            log.warn("default save migration failed: {}", .{err});
            return;
        };
        log.info("Migrated default save '{s}' -> '{s}'", .{
            root_default_save_file_name, wcfg.save_location,
        });
        return;
    }

    if (!file_exists(data_dir, legacy_save_file_name)) return;

    var backup_name_buf: [32]u8 = undefined;
    const backup_name = choose_legacy_backup_name(data_dir, &backup_name_buf) orelse {
        log.warn("legacy save migration: no available world.bak name", .{});
        return;
    };

    copy_legacy_save(data_dir, legacy_save_file_name, wcfg.save_location) catch |err| {
        log.warn("legacy save migration failed: {}", .{err});
        return;
    };

    data_dir.rename(legacy_save_file_name, data_dir, backup_name, io) catch |err| {
        log.warn("legacy save migration: failed to rename {s} to {s}: {}", .{
            legacy_save_file_name, backup_name, err,
        });
        return;
    };
    log.info("Migrated legacy save '{s}' -> '{s}'; backup '{s}'", .{
        legacy_save_file_name, wcfg.save_location, backup_name,
    });
}

fn choose_legacy_backup_name(data_dir: std.Io.Dir, out: *[32]u8) ?[]const u8 {
    if (!file_exists(data_dir, "world.bak")) return "world.bak";

    var i: u16 = 2;
    while (i < 1000) : (i += 1) {
        const name = std.fmt.bufPrint(out, "world.{d}.bak", .{i}) catch return null;
        if (!file_exists(data_dir, name)) return name;
    }
    return null;
}

fn file_exists(dir: std.Io.Dir, path: []const u8) bool {
    const file = dir.openFile(io, path, .{}) catch return false;
    file.close(io);
    return true;
}

// Console filesystems may not support copyFile's atomic no-replace rename.
fn copy_legacy_save(dir: std.Io.Dir, source_path: []const u8, destination_path: []const u8) !void {
    const source = try dir.openFile(io, source_path, .{});
    defer source.close(io);

    const destination = try dir.createFile(io, destination_path, .{ .exclusive = true });
    errdefer dir.deleteFile(io, destination_path) catch {};
    defer destination.close(io);

    var buffer: [8192]u8 = undefined;
    var offset: u64 = 0;
    while (true) {
        const n = try source.readPositionalAll(io, &buffer, offset);
        if (n == 0) break;
        try destination.writeStreamingAll(io, buffer[0..n]);
        offset += n;
    }
}

pub fn deinit() void {
    // world.deinit submits and waits for the final .cw save; the host-owned
    // compressor thread/storage must remain alive until this returns.
    world.deinit();
    close_save_dir();
    players = .{};
}

/// Unwind a successful init when the host could not start compression.
pub fn deinit_after_init_error() void {
    world.deinit_after_init_error();
    compress_worker.deinit();
    close_save_dir();
    players = .{};
}

fn close_save_dir() void {
    if (save_dir_owned) {
        save_dir.close(io);
        save_dir_owned = false;
    }
    save_dir = undefined;
}

pub const LoginRequest = Client.LoginRequest;

pub const LoginAdmission = union(enum) {
    accepted: *Client,
    rejected: []const u8,
};

/// Parse and validate the one fixed-size frame that must arrive before a
/// remote peer is allowed to consume a game-player slot.
pub fn parse_login_frame(frame: []const u8) !LoginRequest {
    const mode = world.game_mode();
    if (frame.len == 0 or frame[0] != 0x00) return error.InvalidLoginPacket;
    const expected = protocol.packet_length_to_server(mode, frame[0]) catch return error.InvalidLoginPacket;
    if (frame.len != expected) return error.InvalidLoginPacket;

    var reader = std.Io.Reader.fixed(frame[1..]);
    const packet = try zb.PlayerIDToServer.read(&reader);
    if (!mode.accepts_login(packet.protocol_version, packet.extension)) return error.UnsupportedProtocolVersion;

    const request: LoginRequest = .{
        .protocol_version = packet.protocol_version,
        .username = packet.username,
        .key = packet.key,
        .extension = packet.extension,
    };
    _ = try Client.login_name(request);
    return request;
}

/// Reserve a real player only after `parse_login_frame` has completed. This
/// keeps pre-auth TCP sockets out of `players` and reserves names while their
/// world transfer is still in progress.
pub fn admit_login(
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    transport: *std.atomic.Value(Client.TransportState),
    out: *OutboundQueue,
    stream: *std.Io.net.Stream,
    ip: []const u8,
    is_op: bool,
    requires_auth: bool,
    request: LoginRequest,
) LoginAdmission {
    const mode = world.game_mode();
    if (!mode.accepts_login(request.protocol_version, request.extension)) return .{ .rejected = "Unsupported protocol version!" };

    lock_roster();
    defer unlock_roster();

    const name = Client.login_name(request) catch return .{ .rejected = "Invalid username" };
    for (0..MaxPlayers) |i| {
        const existing = &(players.items[i] orelse continue);
        // `name_len` is zero only before a local client sends its own login.
        // Remote admissions install the name before releasing this lock.
        if (std.ascii.eqlIgnoreCase(existing.name[0..existing.name_len], name.value[0..name.len])) {
            return .{ .rejected = "A player with that name is already connected!" };
        }
    }

    var client: Client = .{
        .reader = reader,
        .writer = writer,
        .transport = transport,
        .out = out,
        .stream = stream,
        .phase = .init(.handshaking),
        .is_op = .init(if (requires_auth) false else is_op),
        .authenticated = .init(!requires_auth),
        .name = name.value,
        .name_len = name.len,
        .game_mode = mode,
    };
    const ip_n = Math.min(ip.len, client.ip.len);
    @memcpy(client.ip[0..ip_n], ip[0..ip_n]);
    return .{ .accepted = players.add(client) orelse return .{ .rejected = "Server is full!" } };
}

/// Join the embedded singleplayer server.
pub fn local_join(reader: *std.Io.Reader, writer: *std.Io.Writer, connected: *bool) ?*Client {
    var client: Client = .{
        .reader = reader,
        .writer = writer,
        .connected = connected,
        .local = true,
        .is_op = .init(true),
        .game_mode = world.game_mode(),
    };

    lock_roster();
    defer unlock_roster();

    return players.add(client) orelse {
        defer connected.* = false;

        client.send_disconnect("Server is full!") catch {};
        return null;
    };
}

pub const ClientSnapshot = struct {
    handle: PlayerHandle,
};

/// Resolve a command target without returning a pointer whose roster slot can
/// be reused after the lock is released.
pub fn find_client_by_name(name: []const u8) ?ClientSnapshot {
    lock_roster_shared();
    defer unlock_roster_shared();

    for (0..MaxPlayers) |i| {
        const client = &(players.items[i] orelse continue);
        if (std.ascii.eqlIgnoreCase(client.name[0..client.name_len], name)) return .{
            .handle = .{ .id = @intCast(i), .generation = client.generation },
        };
    }
    return null;
}

fn client_from_handle_locked(handle: PlayerHandle) ?*Client {
    assert(handle.id < MaxPlayers);
    const client = &(players.items[handle.id] orelse return null);
    assert(client.id == handle.id);
    if (client.generation != handle.generation) return null;
    return client;
}

pub fn disconnect_handle(handle: PlayerHandle, reason: []const u8) bool {
    lock_roster();
    defer unlock_roster();

    const client = client_from_handle_locked(handle) orelse return false;
    client.send_disconnect(reason) catch {};
    return true;
}

pub fn set_op_handle(handle: PlayerHandle, enabled: bool) bool {
    lock_roster();
    defer unlock_roster();

    const client = client_from_handle_locked(handle) orelse return false;
    if (!client.authenticated.load(.acquire)) return false;
    client.is_op.store(enabled, .release);
    if (client.initialized) client.send_update_player_type(enabled) catch {};
    return true;
}

/// Detach a finished transport from the inline player table. The generation
/// check prevents a late worker completion from removing a newer occupant of
/// the same player id.
pub fn remove_client(handle: PlayerHandle) void {
    var console_line: ?protocol.Message = null;

    lock_roster();
    const client = client_from_handle_locked(handle) orelse {
        unlock_roster();
        return;
    };
    const id = client.id;
    const initialized = client.initialized and client.authenticated.load(.acquire);
    const name = client.name;
    const name_len = client.name_len;
    const survival_to_save: ?world.SurvivalState = if (initialized) client.survival else null;
    players.items[handle.id] = null;

    if (initialized) {
        if (on_player_leave) |hook| hook(handle, name[0..name_len]);
        for (0..MaxPlayers) |i| {
            const recipient = &(players.items[i] orelse continue);
            if (!recipient.initialized) continue;
            recipient.send_despawn(id) catch {};
        }

        var msg: protocol.Message = @splat(' ');
        _ = std.fmt.bufPrint(&msg, "&e{s} left the game", .{name[0..name_len]}) catch unreachable;
        for (0..MaxPlayers) |i| {
            const recipient = &(players.items[i] orelse continue);
            if (!recipient.initialized) continue;
            recipient.send_message(id, &msg) catch {};
        }
        console_line = msg;
    }
    unlock_roster();

    if (survival_to_save) |state| {
        if (on_save_survival) |save_fn| save_fn(name[0..name_len], state);
    }
    if (console_line) |*line| {
        if (on_broadcast_chat) |hook| hook(std.mem.trimEnd(u8, line, " \x00"));
    }
}

pub fn save_connected_survival() void {
    const save_fn = on_save_survival orelse return;
    const Entry = struct { name: [16]u8, len: u8, state: world.SurvivalState };
    var entries: [MaxPlayers]Entry = undefined;
    var count: usize = 0;

    lock_roster_shared();
    for (0..MaxPlayers) |i| {
        const client = &(players.items[i] orelse continue);
        if (!client.initialized or !client.authenticated.load(.acquire)) continue;
        const state = client.survival orelse continue;
        entries[count] = .{ .name = client.name[0..16].*, .len = client.name_len, .state = state };
        count += 1;
    }
    unlock_roster_shared();

    assert(count <= MaxPlayers);
    for (entries[0..count]) |*entry| {
        assert(entry.len <= entry.name.len);
        save_fn(entry.name[0..entry.len], entry.state);
    }
}

pub fn broadcast_spawn_player(sender_id: i8, packet: *zb.SpawnPlayer) void {
    assert(sender_id >= 0);
    assert(packet.pid == sender_id);
    lock_roster_shared();
    defer unlock_roster_shared();

    for (0..MaxPlayers) |i| {
        const client = &(players.items[i] orelse continue);
        if (!client.initialized or client.id == sender_id) continue;
        client.send_spawn(packet) catch continue;
    }
}

pub fn broadcast_chat_message(id: i8, message: []const u8) void {
    lock_roster_shared();
    for (0..MaxPlayers) |i| {
        const client = &(players.items[i] orelse continue);
        if (!client.initialized) continue;
        client.send_message(id, message) catch continue;
    }
    unlock_roster_shared();
    if (on_broadcast_chat) |hook| hook(std.mem.trimEnd(u8, message, " \x00"));
}

pub fn broadcast_block_change(x: u16, y: u16, z: u16, block: blocks.Block) void {
    var catchup_packet: [8]u8 = undefined;
    var fixed = std.Io.Writer.fixed(&catchup_packet);
    protocol.send_block_change_to_client(&fixed, x, y, z, block) catch unreachable;
    assert(fixed.buffered().len == catchup_packet.len);

    lock_roster_shared();
    defer unlock_roster_shared();

    for (0..MaxPlayers) |i| {
        const client = &(players.items[i] orelse continue);
        if (client.initialized or client.catchup_mode.load(.acquire) == .direct) {
            client.send_block_change(x, y, z, block) catch continue;
        } else if (client.catchup_mode.load(.acquire) == .capturing) {
            const out = client.out orelse continue;
            out.append_catchup(io, &catchup_packet) catch client.kick_slow();
        }
    }
}

pub fn broadcast_player_positions() void {
    lock_roster_shared();
    defer unlock_roster_shared();

    for (0..MaxPlayers) |i| {
        const recipient = &(players.items[i] orelse continue);
        if (!recipient.initialized) continue;

        for (0..MaxPlayers) |j| {
            if (i == j) continue;
            const player = &(players.items[j] orelse continue);
            if (!player.initialized or !player.authenticated.load(.acquire)) continue;
            const pose = player.pose.load();
            recipient.send_player_position(player.id, pose.x, pose.y, pose.z, pose.yaw, pose.pitch) catch continue;
        }
    }
}

/// Process all pending packets from local (singleplayer) clients.
/// Called each tick instead of running a blocking read_loop thread.
pub fn drain_local_packets() void {
    var local_clients: [MaxPlayers]*Client = undefined;
    var count: usize = 0;

    lock_roster_shared();
    for (0..MaxPlayers) |i| {
        const client = &(players.items[i] orelse continue);
        if (client.local) {
            local_clients[count] = client;
            count += 1;
        }
    }
    unlock_roster_shared();

    for (local_clients[0..count]) |client| {
        client.drain_packets();
    }
}

var tick_counter: u32 = 0;

pub fn tick() void {
    world.lock_world();
    _ = world.tick(block_change_sink);
    if (world.game_mode() == .survival_test) {
        const dims = world.provider.dims();
        lock_roster_shared();
        defer unlock_roster_shared();

        for (0..MaxPlayers) |i| {
            const client = &(players.items[i] orelse continue);
            if (!client.initialized or !client.authenticated.load(.acquire)) continue;
            const survival = &(client.survival orelse continue);
            if (survival.data.health == 0) continue;

            if (client.hurt_cooldown_ticks > 0) client.hurt_cooldown_ticks -= 1;

            const pose = client.pose.load();
            const tp_serial = client.teleport_serial.load(.acquire);
            if (tp_serial != client.last_teleport_serial) {
                client.last_teleport_serial = tp_serial;
                client.falling = false;
                client.fall_peak_y = pose.y;
                client.last_pose_y = pose.y;
            }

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

            const underwater = eye_block.is_water();
            const in_water = underwater or feet_block.is_water() or body_block.is_water();
            const in_lava = eye_block.is_lava() or feet_block.is_lava() or body_block.is_lava();

            var air_changed = false;
            // Survival Test oxygen: 10 bubbles x 1.5s (30 ticks/bubble = 15s),
            // instant refill on surface, 2 drowning dmg/sec at 0 air
            // (minecraft.wiki/w/Java_Edition_Classic_0.24_SURVIVAL_TEST).
            if (underwater) {
                if (survival.data.air > 0) {
                    client.air_ticks += 1;
                    if (client.air_ticks >= 30) {
                        client.air_ticks = 0;
                        survival.data.air -= 1;
                        air_changed = true;
                    }
                } else {
                    client.air_ticks = 0;
                    client.drown_ticks += 1;
                    if (client.drown_ticks >= 20) {
                        client.drown_ticks = 0;
                        client.apply_damage(2, .drown, 0, 0, 0);
                    }
                }
            } else {
                client.air_ticks = 0;
                client.drown_ticks = 0;
                if (survival.data.air < world.SurvivalState.max_air) {
                    survival.data.air = world.SurvivalState.max_air;
                    air_changed = true;
                }
            }
            if (air_changed) {
                if (client.local) world.provider.meta().survival = survival.*;
                client.send_player_data(survival.data) catch {};
            }

            // Survival Test lava: 10 HP (5 hearts) every 0.75s (15 ticks)
            // (minecraft.wiki/w/Java_Edition_Classic_0.24_SURVIVAL_TEST).
            if (in_lava and survival.data.health > 0) {
                if (client.lava_ticks == 0) {
                    if (client.hurt_cooldown_ticks == 0) {
                        client.apply_damage(10, .lava, 0, 200, 0);
                        client.lava_ticks = 15;
                    }
                } else {
                    client.lava_ticks -= 1;
                }
            } else {
                client.lava_ticks = 0;
            }

            // Ground check across the player's +/-0.3 block horizontal footprint.
            const x_min: u16 = (pose.x -| 9) >> 5;
            const x_max: u16 = (pose.x +| 9) >> 5;
            const z_min: u16 = (pose.z -| 9) >> 5;
            const z_max: u16 = (pose.z +| 9) >> 5;
            const frac_y: u16 = feet_fp & 31;
            var on_ground = false;
            const corners = [4][2]u16{
                .{ x_min, z_min },
                .{ x_max, z_min },
                .{ x_min, z_max },
                .{ x_max, z_max },
            };
            for (corners) |c| {
                if (c[0] >= dims.length or c[1] >= dims.depth) continue;
                if (feet_by > 0 and frac_y <= 6 and feet_by - 1 < dims.height) {
                    if (world.provider.get_block(c[0], feet_by - 1, c[1]).is_solid()) {
                        on_ground = true;
                        break;
                    }
                }
                if (feet_by < dims.height) {
                    const b = world.provider.get_block(c[0], feet_by, c[1]);
                    if (b == .slab and frac_y <= 18) {
                        on_ground = true;
                        break;
                    }
                }
            }

            if (in_water or in_lava) {
                client.falling = false;
                client.fall_peak_y = pose.y;
            } else if (on_ground) {
                if (client.falling and client.fall_peak_y > pose.y) {
                    const drop_fp = client.fall_peak_y - pose.y;
                    // Fall damage above 3 blocks (96/32) = ceil(drop - 3) HP (minecraft.wiki/w/Damage).
                    if (drop_fp > 96 and survival.data.health > 0) {
                        const raw_dmg = (drop_fp - 96 + 31) >> 5;
                        const dmg: u8 = @intCast(Math.min(raw_dmg, @as(u16, world.SurvivalState.max_health)));
                        client.apply_damage(dmg, .fall, 0, 0, 0);
                    }
                }
                client.falling = false;
                client.fall_peak_y = pose.y;
            } else {
                if (!client.falling) {
                    if (pose.y < client.last_pose_y) {
                        client.falling = true;
                        client.fall_peak_y = client.last_pose_y;
                    }
                } else if (pose.y > client.fall_peak_y) {
                    client.fall_peak_y = pose.y;
                }
            }
            client.last_pose_y = pose.y;
        }
    }
    world.unlock_world();

    broadcast_player_positions();

    tick_counter += 1;
    if (tick_counter >= 30) {
        tick_counter = 0;
        broadcast_ping();
    }
}

fn broadcast_ping() void {
    lock_roster_shared();
    defer unlock_roster_shared();

    for (0..MaxPlayers) |i| {
        const client = &(players.items[i] orelse continue);
        if (!client.initialized) continue;
        client.send_ping() catch continue;
    }
}

pub const PlayerSlots = struct {
    items: [MaxPlayers]?Client = @splat(null),

    // Protocol dispatch retains the client address, so initialize in its final slot.
    fn add(self: *PlayerSlots, client: Client) ?*Client {
        assert(!client.initialized);
        assert(client.id == -1);
        assert(client.name_len <= client.name.len);
        assert(client.local == (client.transport == null));
        assert(client.local == (client.out == null));
        for (&self.items, 0..) |*slot, i| {
            if (slot.* != null) continue;
            slot.* = client;
            const joined = &slot.*.?;
            joined.id = @intCast(i);
            player_generations[i] +%= 1;
            if (player_generations[i] == 0) player_generations[i] = 1;
            joined.generation = player_generations[i];
            joined.init();
            return joined;
        }
        return null;
    }
};
