/// Session data shared by the menu, loading, and game states.
const std = @import("std");
const core = @import("core");
const Math = @import("math");
const HttpClient = @import("../auth/HttpClient.zig");

const assert = std.debug.assert;
const wd = core.world_dims;

pub const Mode = enum { singleplayer, multiplayer };

pub const UsernameMax: u8 = 16;
pub const ServerMax: u8 = 64;
pub const DefaultPort: u16 = 25565;
pub const SavePathMax: usize = 256;

pub var mode: Mode = .singleplayer;

pub var username_buf: [UsernameMax]u8 = undefined;
pub var username_len: u8 = 0;

pub var server_buf: [ServerMax]u8 = undefined;
pub var server_len: u8 = 0;

pub var singleplayer_save_buf: [SavePathMax]u8 = undefined;
pub var singleplayer_save_len: u16 = 0;
pub var singleplayer_seed_override: ?u64 = null;
pub var singleplayer_size: ?wd.WorldSize = null;
pub var singleplayer_height: ?wd.WorldHeight = null;
pub var singleplayer_game_mode: ?core.GameMode = null;

// The read-loop owns mp_reader after loading; the game thread owns mp_writer.
pub var mp_stream: ?std.Io.net.Stream = null;
pub var mp_read_buf: [4096]u8 = undefined;
pub var mp_write_buf: [4096]u8 = undefined;
pub var mp_reader: std.Io.net.Stream.Reader = undefined;
pub var mp_writer: std.Io.net.Stream.Writer = undefined;

pub var mp_connected: std.atomic.Value(bool) = .init(false);

/// Human-readable reason for the last disconnect, set before mp_connected is
/// cleared. Its release/acquire ordering publishes this non-atomic buffer.
pub var disconnect_reason_buf: [64]u8 = undefined;
pub var disconnect_reason_len: u8 = 0;

pub fn clear_disconnect_reason() void {
    disconnect_reason_len = 0;
}

pub fn set_disconnect_reason(reason: []const u8) void {
    const len: u8 = @intCast(Math.min(reason.len, disconnect_reason_buf.len));
    @memcpy(disconnect_reason_buf[0..len], reason[0..len]);
    disconnect_reason_len = len;
}

pub fn set_disconnect_reason_if_empty(reason: []const u8) void {
    if (disconnect_reason_len == 0) set_disconnect_reason(reason);
}

pub fn disconnect_reason() []const u8 {
    return disconnect_reason_buf[0..disconnect_reason_len];
}

pub fn set_username(name: []const u8) void {
    const len: u8 = @intCast(Math.min(name.len, UsernameMax));
    @memcpy(username_buf[0..len], name[0..len]);
    username_len = len;
}

pub fn username() []const u8 {
    return username_buf[0..username_len];
}

pub fn set_server(addr: []const u8) void {
    const len: u8 = @intCast(Math.min(addr.len, ServerMax));
    @memcpy(server_buf[0..len], addr[0..len]);
    server_len = len;
}

pub fn server() []const u8 {
    return server_buf[0..server_len];
}

pub fn set_singleplayer_save(path: []const u8) void {
    const len: u16 = @intCast(Math.min(path.len, SavePathMax));
    @memcpy(singleplayer_save_buf[0..len], path[0..len]);
    singleplayer_save_len = len;
}

pub fn singleplayer_save() []const u8 {
    return singleplayer_save_buf[0..singleplayer_save_len];
}

pub fn seed_from_text(input: []const u8) ?u64 {
    const trimmed = std.mem.trim(u8, input, " ");
    if (trimmed.len == 0) return null;
    return std.hash.Fnv1a_64.hash(trimmed);
}

/// Hostnames borrow from server_buf until the next set_server call.
pub const ServerEndpoint = union(enum) {
    ip: std.Io.net.IpAddress,
    host: struct { name: []const u8, port: u16 },
};

pub fn parse_server_endpoint() !ServerEndpoint {
    const input = server();
    if (input.len == 0) return error.EmptyHost;

    // parseLiteral accepts ip4[:port] and [ip6]:port, reporting port 0 when omitted or ":0".
    if (std.Io.net.IpAddress.parseLiteral(input)) |parsed| {
        var addr = parsed;
        if (addr.getPort() == 0) {
            const has_explicit_port = switch (addr) {
                .ip4 => std.mem.indexOfScalar(u8, input, ':') != null,
                .ip6 => std.mem.indexOf(u8, input, "]:") != null,
            };
            if (has_explicit_port) return error.InvalidPort;
            addr.setPort(DefaultPort);
        }
        return .{ .ip = addr };
    } else |_| {}

    // Bare or bracketed IPv6 without a port (e.g. "::1" or "[::1]") is rejected
    // by parseLiteral; handle it here before splitting on the last colon.
    const bare = if (input.len >= 2 and input[0] == '[' and input[input.len - 1] == ']')
        input[1 .. input.len - 1]
    else
        input;
    if (std.Io.net.IpAddress.parse(bare, DefaultPort)) |parsed| {
        return .{ .ip = parsed };
    } else |_| {}

    // IPv6 was handled above, so the last colon unambiguously separates a port.
    var name = input;
    var port: u16 = DefaultPort;
    if (std.mem.lastIndexOfScalar(u8, input, ':')) |i| {
        if (std.fmt.parseInt(u16, input[i + 1 ..], 10)) |p| {
            if (p == 0) return error.InvalidPort;
            name = input[0..i];
            port = p;
        } else |_| {}
    }
    if (name.len == 0) return error.EmptyHost;
    return .{ .host = .{ .name = name, .port = port } };
}

/// Resolves once into a concrete IP so auth queries and the game TCP connect
/// always agree on the exact target address without double DNS lookups.
pub fn resolve_endpoint(ep: ServerEndpoint, io: std.Io) !std.Io.net.IpAddress {
    switch (ep) {
        .ip => |addr| return HttpClient.normalize_ip(addr),
        .host => |h| {
            var candidates: [1]std.Io.net.IpAddress = undefined;
            const count = try HttpClient.resolve_host(io, h.name, h.port, &candidates);
            assert(count == 1);
            return candidates[0];
        },
    }
}
