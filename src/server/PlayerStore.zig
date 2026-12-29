//! Per-player Survival Test state persistence on standalone servers.
//! Each player is stored atomically in `players/p_<lowercase_name>.dat` using
//! the ZeeBuffer `PlayerStats` and `Inventory` wire encodings directly.
const std = @import("std");
const core = @import("core");
const st = core.zb_st;
const SurvivalState = core.SurvivalState;
const assert = std.debug.assert;
const log = std.log.scoped(.player_store);

const dir_name = "players";
const magic = "CCST";
const format_version: u8 = 1;
const header_len: usize = magic.len + 1;
const file_name_max: usize = 2 + 16 + 4; // "p_" + max 16-char username + ".dat"
const record_buf_len: usize = 128;

var mutex: std.Io.Mutex = .init;
var store_io: std.Io = undefined;
var players_dir: std.Io.Dir = undefined;
var active: bool = false;

pub fn init(io: std.Io, save_dir: std.Io.Dir) !void {
    assert(!active);
    players_dir = try save_dir.createDirPathOpen(io, dir_name, .{});
    store_io = io;
    mutex = .init;
    active = true;
    assert(active);
}

pub fn deinit() void {
    if (!active) return;
    players_dir.close(store_io);
    players_dir = undefined;
    active = false;
    assert(!active);
}

pub fn load(username: []const u8) ?SurvivalState {
    if (!active) return null;
    if (!core.Server.Client.valid_username(username)) return null;
    assert(username.len > 0 and username.len <= 16);
    // Prefix avoids Windows reserved device names (CON, NUL, PRN, AUX, COM1..).
    var name_buf: [file_name_max]u8 = undefined;
    name_buf[0] = 'p';
    name_buf[1] = '_';
    for (username, 0..) |ch, i| name_buf[2 + i] = std.ascii.toLower(ch);
    @memcpy(name_buf[2 + username.len ..][0..4], ".dat");
    const path = name_buf[0 .. 6 + username.len];

    mutex.lockUncancelable(store_io);
    defer mutex.unlock(store_io);

    const file = players_dir.openFile(store_io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => {
            log.warn("Failed to open player state '{s}': {}", .{ path, err });
            return null;
        },
    };
    defer file.close(store_io);

    var buf: [record_buf_len]u8 = undefined;
    const len = file.readPositionalAll(store_io, &buf, 0) catch |err| {
        log.warn("Failed to read player state '{s}': {}", .{ path, err });
        return null;
    };
    if (len < header_len or !std.mem.eql(u8, buf[0..magic.len], magic) or buf[magic.len] != format_version) {
        log.warn("Invalid player state header in '{s}'; starting fresh", .{path});
        return null;
    }

    var r = std.Io.Reader.fixed(buf[header_len..len]);
    const stats = st.PlayerStats.read(&r) catch {
        log.warn("Truncated PlayerStats in '{s}'; starting fresh", .{path});
        return null;
    };
    const inv = st.Inventory.read(&r) catch {
        log.warn("Truncated Inventory in '{s}'; starting fresh", .{path});
        return null;
    };
    if (r.bufferedLen() != 0) {
        log.warn("Trailing bytes ({d}) in '{s}'; starting fresh", .{ r.bufferedLen(), path });
        return null;
    }

    var state: SurvivalState = .{ .data = stats, .inventory = inv };
    state.sanitize();
    assert(state.data.health <= SurvivalState.max_health);
    assert(state.data.air <= SurvivalState.max_air);
    return state;
}

pub fn save(username: []const u8, state_in: SurvivalState) void {
    if (!active) return;
    if (!core.Server.Client.valid_username(username)) return;
    assert(username.len > 0 and username.len <= 16);
    var name_buf: [file_name_max]u8 = undefined;
    name_buf[0] = 'p';
    name_buf[1] = '_';
    for (username, 0..) |ch, i| name_buf[2 + i] = std.ascii.toLower(ch);
    @memcpy(name_buf[2 + username.len ..][0..4], ".dat");
    const path = name_buf[0 .. 6 + username.len];

    var state = state_in;
    state.sanitize();

    var buf: [record_buf_len]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    w.writeAll(magic) catch unreachable;
    w.writeByte(format_version) catch unreachable;
    state.data.write(&w) catch unreachable;
    state.inventory.write(&w) catch unreachable;
    const payload = w.buffered();
    assert(payload.len > header_len);

    mutex.lockUncancelable(store_io);
    defer mutex.unlock(store_io);

    var atomic = players_dir.createFileAtomic(store_io, path, .{ .replace = true }) catch |err| {
        log.warn("Failed to stage player state '{s}': {}", .{ path, err });
        return;
    };
    defer atomic.deinit(store_io);

    atomic.file.writeStreamingAll(store_io, payload) catch |err| {
        log.warn("Failed to write player state '{s}': {}", .{ path, err });
        return;
    };
    atomic.replace(store_io) catch |err| {
        log.warn("Failed to commit player state '{s}': {}", .{ path, err });
    };
}
