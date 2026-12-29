const std = @import("std");
const assert = std.debug.assert;
const zb = @import("protocol");
const core = @import("core");
const zb_st = core.zb_st;
const proto = core.protocol;
const Block = core.blocks.Block;
const GameMode = core.GameMode;

const World = core.World;
const WorldRenderer = @import("../world/world.zig");
const PlayerList = @import("../ui/PlayerList.zig");
const Chat = @import("../ui/Chat.zig");
const Session = @import("../state/Session.zig");
const Pose = core.Server.Client.PlayerPose;

const log = std.log.scoped(.client_conn);

const ClientConn = @This();

const ProtocolDispatcher = union(GameMode) {
    classic: zb.Protocol,
    survival_test: zb_st.Protocol,

    fn handle_packet(self: *ProtocolDispatcher, buffer: []u8, id: u32) anyerror!void {
        switch (self.*) {
            inline else => |*p| try p.handle_packet(buffer, id),
        }
    }
};

reader: *std.Io.Reader,
writer: *std.Io.Writer,
game_mode: GameMode,
protocol: ProtocolDispatcher,

// Network thread publishes snapshots; only the game thread consumes them.
correction: core.AtomicSnapshotType(Pose),
survival_data: core.AtomicSnapshotType(zb_st.PlayerStats),
survival_inventory: core.AtomicSnapshotType(zb_st.Inventory),
damage_events: core.EventRingType(zb_st.PlayerDamage, 16),
quit_requested: bool,
/// False when sharing World.provider with an embedded local server so edits already applied authoritatively are not re-applied out of order.
apply_block_changes: bool,

world_renderer: ?*WorldRenderer,
player_list: ?*PlayerList,
chat: ?*Chat,

buffer: [1028]u8,

pub fn init(self: *ClientConn, reader: *std.Io.Reader, writer: *std.Io.Writer, game_mode: GameMode) void {
    self.reader = reader;
    self.writer = writer;
    self.game_mode = game_mode;
    self.correction = .{};
    self.survival_data = .{};
    self.survival_inventory = .{};
    self.damage_events = .{};
    self.quit_requested = false;
    self.apply_block_changes = true;
    self.world_renderer = null;
    self.player_list = null;
    self.chat = null;

    switch (game_mode) {
        inline else => |mode| {
            const Mod = if (mode == .classic) zb else zb_st;
            var proto_inst = Mod.Protocol.init(.server, .Connected, self);
            proto_inst.handles.onPlayerIDToClient = struct {
                fn call(_: *anyopaque, event: Mod.PlayerIDToClient) !void {
                    on_player_id(event.protocol_version, &event.server_name, &event.server_motd);
                }
            }.call;
            proto_inst.handles.onLevelInitialize = struct {
                fn call(_: *anyopaque, _: Mod.LevelInitialize) !void {
                    log.info("LevelInitialize", .{});
                }
            }.call;
            proto_inst.handles.onLevelDataChunk = struct {
                fn call(_: *anyopaque, event: Mod.LevelDataChunk) !void {
                    log.info("LevelDataChunk: {d} bytes, {d}%", .{ event.length, event.percent });
                }
            }.call;
            proto_inst.handles.onLevelFinalize = struct {
                fn call(_: *anyopaque, event: Mod.LevelFinalize) !void {
                    log.info("LevelFinalize: {d}x{d}x{d}", .{ event.x, event.y, event.z });
                }
            }.call;
            proto_inst.handles.onSpawnPlayer = struct {
                fn call(ctx: *anyopaque, event: Mod.SpawnPlayer) !void {
                    on_spawn(ctx, event.pid, &event.name, event.x, event.y, event.z, event.yaw, event.pitch);
                }
            }.call;
            proto_inst.handles.onSetPositionOrientation = struct {
                fn call(ctx: *anyopaque, event: Mod.SetPositionOrientation) !void {
                    on_position(ctx, event.pid, event.x, event.y, event.z, event.yaw, event.pitch);
                }
            }.call;
            proto_inst.handles.onMessage = struct {
                fn call(ctx: *anyopaque, event: Mod.Message) !void {
                    on_message(ctx, event.pid, &event.message);
                }
            }.call;
            proto_inst.handles.onSetBlockToClient = struct {
                fn call(ctx: *anyopaque, event: Mod.SetBlockToClient) !void {
                    on_block_change(ctx, event.x, event.y, event.z, event.block);
                }
            }.call;
            proto_inst.handles.onDespawnPlayer = struct {
                fn call(ctx: *anyopaque, event: Mod.DespawnPlayer) !void {
                    on_despawn(ctx, event.pid);
                }
            }.call;
            proto_inst.handles.onDisconnectPlayer = struct {
                fn call(ctx: *anyopaque, event: Mod.DisconnectPlayer) !void {
                    on_disconnect(ctx, &event.reason);
                }
            }.call;
            if (mode == .survival_test) {
                proto_inst.handles.onPlayerData = on_player_data;
                proto_inst.handles.onPlayerInventory = on_player_inventory;
                proto_inst.handles.onPlayerDamage = on_player_damage;
            }
            self.protocol = @unionInit(ProtocolDispatcher, @tagName(mode), proto_inst);
        },
    }
}

pub fn join(self: *ClientConn, username: []const u8, key: []const u8) !void {
    try proto.send_player_id_to_server(self.writer, self.game_mode, 0, username, key);
    try self.writer.flush();
}

fn process_packet(self: *ClientConn) !void {
    const packet_id = try self.reader.peekByte();
    const len = proto.packet_length_to_client(self.game_mode, packet_id) catch |err| {
        log.err("unknown packet id 0x{x:0>2}: {}", .{ packet_id, err });
        return err;
    };
    const buf = try self.reader.peek(len);
    assert(len > 0 and len <= self.buffer.len);
    @memcpy(self.buffer[0..len], buf);
    self.reader.toss(len);
    self.protocol.handle_packet(self.buffer[1..len], self.buffer[0]) catch |err| {
        log.err("failed to handle packet 0x{x:0>2}: {}", .{ self.buffer[0], err });
        return err;
    };
}

pub fn drain_packets(self: *ClientConn) void {
    while (!self.quit_requested) self.process_packet() catch return;
}

/// Publishes the disconnect reason before the game thread observes closure.
pub fn read_loop(self: *ClientConn, connected: *std.atomic.Value(bool)) void {
    defer connected.store(false, .release);

    while (connected.load(.acquire) and !self.quit_requested) {
        self.process_packet() catch |err| {
            log.info("read_loop: {} - closing", .{err});
            Session.set_disconnect_reason_if_empty("Connection lost");
            return;
        };
    }
}

fn on_player_id(version: u8, server_name: *const [64]u8, server_motd: *const [64]u8) void {
    log.info("PlayerID: version={d}", .{version});
    log.info("  name={s}", .{server_name});
    log.info("  motd={s}", .{server_motd});
}

fn on_spawn(ctx: *anyopaque, pid: i8, name: *const [64]u8, x: u16, y: u16, z: u16, yaw: u8, pitch: u8) void {
    const self: *ClientConn = @ptrCast(@alignCast(ctx));
    log.info("SpawnPlayer: pid={d} pos=({d},{d},{d})", .{ pid, x, y, z });
    if (pid == -1) {
        self.correction.store(.{ .x = x, .y = y, .z = z, .yaw = yaw, .pitch = pitch });
        return;
    }
    if (self.player_list) |pl| pl.spawn(pid, name, x, y, z, yaw, pitch);
}

fn on_position(ctx: *anyopaque, pid: i8, x: u16, y: u16, z: u16, yaw: u8, pitch: u8) void {
    const self: *ClientConn = @ptrCast(@alignCast(ctx));
    if (pid == -1) {
        self.correction.store(.{ .x = x, .y = y, .z = z, .yaw = yaw, .pitch = pitch });
        return;
    }
    if (self.player_list) |pl| pl.update_position(pid, x, y, z, yaw, pitch);
}

pub fn take_position(self: *ClientConn) ?Pose {
    return self.correction.take();
}

pub fn take_survival_data(self: *ClientConn) ?zb_st.PlayerStats {
    return self.survival_data.take();
}

pub fn take_survival_inventory(self: *ClientConn) ?zb_st.Inventory {
    return self.survival_inventory.take();
}

pub fn pop_damage_event(self: *ClientConn) ?zb_st.PlayerDamage {
    return self.damage_events.pop();
}

fn on_player_data(ctx: *anyopaque, event: zb_st.PlayerData) !void {
    const self: *ClientConn = @ptrCast(@alignCast(ctx));
    self.survival_data.store(event.stats);
}

fn on_player_inventory(ctx: *anyopaque, event: zb_st.PlayerInventory) !void {
    const self: *ClientConn = @ptrCast(@alignCast(ctx));
    self.survival_inventory.store(event.inventory);
}

fn on_player_damage(ctx: *anyopaque, event: zb_st.PlayerDamage) !void {
    const self: *ClientConn = @ptrCast(@alignCast(ctx));
    _ = self.damage_events.push(event);
}

fn on_message(ctx: *anyopaque, pid: i8, message: *const [64]u8) void {
    const self: *ClientConn = @ptrCast(@alignCast(ctx));
    log.info("Message: pid={d} {s}", .{ pid, message });
    if (self.chat) |ch| ch.receive(message);
}

fn on_block_change(ctx: *anyopaque, x: u16, y: u16, z: u16, raw_block: u8) void {
    const self: *ClientConn = @ptrCast(@alignCast(ctx));
    const wr = self.world_renderer orelse return;
    const block: Block = @fromBackingInt(@intCast(raw_block));
    if (self.apply_block_changes) {
        World.lock_world();
        World.provider.apply_block(x, y, z, block);
        World.unlock_world();
    }

    const cx: i32 = @intCast(x >> 4);
    const cz: i32 = @intCast(z >> 4);
    const sy: i32 = @intCast(y >> 4);
    const lx: u16 = x & 0xF;
    const ly: u16 = y & 0xF;
    const lz: u16 = z & 0xF;
    wr.mark_block_change_dirty(cx, sy, cz, lx, ly, lz, block.is_air());
    // Sunlight changes invalidate the column down to the next opaque block.
    if (y > 0) {
        World.lock_world_shared();
        defer World.unlock_world_shared();

        var walk_y: u16 = y - 1;
        while (true) {
            const walk_sy: i32 = @intCast(walk_y >> 4);
            wr.mark_section_dirty(cx, walk_sy, cz);
            if (lx == 0) wr.mark_section_dirty(cx - 1, walk_sy, cz);
            if (lx == 15) wr.mark_section_dirty(cx + 1, walk_sy, cz);
            if (lz == 0) wr.mark_section_dirty(cx, walk_sy, cz - 1);
            if (lz == 15) wr.mark_section_dirty(cx, walk_sy, cz + 1);
            if (!World.provider.get_block(x, walk_y, z).light_passes()) break;
            if (walk_y == 0) break;
            walk_y -= 1;
        }
    }
}

fn on_despawn(ctx: *anyopaque, pid: i8) void {
    const self: *ClientConn = @ptrCast(@alignCast(ctx));
    log.info("Despawn: pid={d}", .{pid});
    if (self.player_list) |pl| pl.despawn(pid);
}

fn on_disconnect(ctx: *anyopaque, reason: *const [64]u8) void {
    const self: *ClientConn = @ptrCast(@alignCast(ctx));
    log.info("Disconnect: {s}", .{reason});
    const trimmed = std.mem.trimEnd(u8, reason, " ");
    Session.set_disconnect_reason(trimmed);
    self.quit_requested = true;
}
