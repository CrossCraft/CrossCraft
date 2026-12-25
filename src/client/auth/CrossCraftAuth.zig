//! Client protocol helpers for crosscraft.io online authentication,
//! device linking, and public server discovery over plain HTTP.
const std = @import("std");
const core = @import("core");
const Math = @import("math");
const AuthStore = @import("AuthStore.zig");
const HttpClient = @import("HttpClient.zig");

const assert = std.debug.assert;
const Ed25519 = AuthStore.Ed25519;

pub const default_host = "crosscraft.io";
pub const default_port: u16 = 80;

pub const Endpoint = struct {
    host: []const u8 = default_host,
    port: u16 = default_port,
};

pub var default_endpoint: Endpoint = .{};

pub const CancelToken = HttpClient.CancelToken;

pub const auth_response_max_bytes: usize = 4 * 1024;
pub const list_response_max_bytes: usize = 64 * 1024;
pub const max_server_addr_len: usize = 64;
pub const signature_hex_len: usize = Ed25519.Signature.encoded_length * 2;
pub const nonce_max_len: usize = 64;
pub const link_code_max_len: usize = 16;
pub const mppass_max_len: usize = 64;

pub fn BoundedStringType(comptime cap: usize) type {
    return struct {
        buf: [cap]u8 = @splat(0),
        len: u8 = 0,

        pub fn slice(self: *const @This()) []const u8 {
            assert(self.len <= self.buf.len);
            return self.buf[0..self.len];
        }
    };
}

pub const Nonce = BoundedStringType(nonce_max_len);
pub const LinkCode = BoundedStringType(link_code_max_len);
pub const Username = BoundedStringType(AuthStore.username_max);

pub const JoinCredentials = struct {
    username_buf: [AuthStore.username_max]u8 = @splat(0),
    username_len: u8 = 0,
    mppass_buf: [mppass_max_len]u8 = @splat(0),
    mppass_len: u8 = 0,

    pub fn username(self: *const JoinCredentials) []const u8 {
        assert(self.username_len <= self.username_buf.len);
        return self.username_buf[0..self.username_len];
    }

    pub fn mppass(self: *const JoinCredentials) []const u8 {
        assert(self.mppass_len <= self.mppass_buf.len);
        return self.mppass_buf[0..self.mppass_len];
    }

    pub fn clear(self: *JoinCredentials) void {
        std.crypto.secureZero(u8, &self.mppass_buf);
        self.mppass_len = 0;
    }
};

pub const JoinOutcome = union(enum) {
    ok: JoinCredentials,
    unknown_server,
    revoked,
    rate_limited,
};

pub const LinkStartOutcome = union(enum) {
    code: LinkCode,
    already_linked,
    rate_limited,
    busy,
};

pub const LinkPollOutcome = union(enum) {
    pending,
    linked: Username,
    expired,
    rate_limited,
};

pub const ServerSource = enum(u8) {
    crosscraft,
    classicube,
};

pub const ServerEntry = struct {
    name_buf: [64]u8 = @splat(0),
    name_len: u8 = 0,
    /// Canonical `host:port` or `[ipv6]:port`, always matching `port`.
    address_buf: [max_server_addr_len]u8 = @splat(0),
    address_len: u8 = 0,
    port: u16 = 0,
    users: u16 = 0,
    max_players: u16 = 0,
    source: ServerSource = .crosscraft,

    pub fn name(self: *const ServerEntry) []const u8 {
        assert(self.name_len <= self.name_buf.len);
        return self.name_buf[0..self.name_len];
    }

    pub fn address(self: *const ServerEntry) []const u8 {
        assert(self.address_len <= self.address_buf.len);
        return self.address_buf[0..self.address_len];
    }
};

pub fn format_server_address(addr: std.Io.net.IpAddress, buf: *[max_server_addr_len]u8) ![]const u8 {
    var normalized = HttpClient.normalize_ip(addr);
    if (normalized.getPort() == 0) return error.InvalidServerAddress;
    // Strip any local interface zone (e.g., 3DS sets index=1 on IPv6) before sending to crosscraft.io.
    switch (normalized) {
        .ip4 => {},
        .ip6 => |*ip6| ip6.interface = .{ .index = 0 },
    }
    return try std.fmt.bufPrint(buf, "{f}", .{normalized});
}

pub fn fetch_challenge(io: std.Io, endpoint: Endpoint, cancel: ?*CancelToken) !Nonce {
    var body_buf: [auth_response_max_bytes]u8 = undefined;
    const response = try HttpClient.get(io, .{
        .host = endpoint.host,
        .port = endpoint.port,
        .path = "/api/v1/challenge",
        .connect_timeout_ms = 3_000,
        .read_timeout_ms = 5_000,
        .cancel = cancel,
    }, &body_buf);
    if (response.status == 429) return error.RateLimited;
    if (response.status != 200) return error.UnexpectedHttpStatus;

    const trimmed = std.mem.trim(u8, response.body, " \r\n");
    const dot = std.mem.indexOfScalar(u8, trimmed, '.') orelse return error.InvalidResponse;
    const issued = trimmed[0..dot];
    const mac = trimmed[dot + 1 ..];
    if (issued.len == 0 or issued.len > 15 or mac.len != 32) return error.InvalidResponse;
    for (issued) |c| {
        if (!std.ascii.isDigit(c)) return error.InvalidResponse;
    }
    for (mac) |c| {
        if (!std.ascii.isHex(c)) return error.InvalidResponse;
    }
    if (trimmed.len > nonce_max_len) return error.InvalidResponse;

    var out: Nonce = .{ .len = @intCast(trimmed.len) };
    @memcpy(out.buf[0..trimmed.len], trimmed);
    assert(out.len == trimmed.len);
    return out;
}

pub fn sign_join(kp: *const Ed25519.KeyPair, nonce: []const u8, server_addr: []const u8) ![signature_hex_len]u8 {
    assert(nonce.len > 0 and nonce.len <= nonce_max_len);
    assert(server_addr.len > 0 and server_addr.len <= max_server_addr_len);

    var msg_buf: [11 + nonce_max_len + 1 + max_server_addr_len]u8 = undefined;
    const msg = try std.fmt.bufPrint(&msg_buf, "xc-join-v1\n{s}\n{s}", .{ nonce, server_addr });
    const sig = try kp.sign(msg, null);
    return std.fmt.bytesToHex(sig.toBytes(), .lower);
}

pub fn request_join(io: std.Io, endpoint: Endpoint, kp: *const Ed25519.KeyPair, server_addr: []const u8, cancel: ?*CancelToken) !JoinOutcome {
    assert(server_addr.len > 0 and server_addr.len <= max_server_addr_len);
    const pk_hex = AuthStore.public_key_hex(kp.public_key);

    var attempt: u8 = 0;
    while (attempt < 2) : (attempt += 1) {
        const nonce = fetch_challenge(io, endpoint, cancel) catch |err| switch (err) {
            error.RateLimited => return .rate_limited,
            else => return err,
        };
        const sig_hex = try sign_join(kp, nonce.slice(), server_addr);

        var path_buf: [512]u8 = undefined;
        var path_writer = std.Io.Writer.fixed(&path_buf);
        try path_writer.print("/api/v1/join?pk={s}&server=", .{pk_hex});
        for (server_addr) |byte| {
            switch (byte) {
                'A'...'Z', 'a'...'z', '0'...'9', '-', '.', '_', '~' => try path_writer.writeByte(byte),
                else => try path_writer.print("%{X:0>2}", .{byte}),
            }
        }
        try path_writer.print("&nonce={s}&sig={s}", .{ nonce.slice(), sig_hex });

        var body_buf: [auth_response_max_bytes]u8 = undefined;
        defer std.crypto.secureZero(u8, &body_buf);

        const response = try HttpClient.get(io, .{
            .host = endpoint.host,
            .port = endpoint.port,
            .path = path_writer.buffered(),
            .connect_timeout_ms = 3_000,
            .read_timeout_ms = 5_000,
            .cancel = cancel,
        }, &body_buf);

        switch (response.status) {
            200 => {
                const body = std.mem.trimEnd(u8, response.body, "\r\n");
                const sep = std.mem.indexOfScalar(u8, body, '\n') orelse return error.InvalidResponse;
                const name = std.mem.trimEnd(u8, body[0..sep], "\r");
                const mppass = std.mem.trim(u8, body[sep + 1 ..], " \r\n");
                if (!core.Server.Client.valid_username(name)) return error.InvalidResponse;
                if (mppass.len == 0 or mppass.len > 32) return error.InvalidResponse;
                for (mppass) |c| {
                    if (!std.ascii.isHex(c)) return error.InvalidResponse;
                }
                var creds: JoinCredentials = .{
                    .username_len = @intCast(name.len),
                    .mppass_len = @intCast(mppass.len),
                };
                @memcpy(creds.username_buf[0..name.len], name);
                @memcpy(creds.mppass_buf[0..mppass.len], mppass);
                assert(creds.username_len > 0 and creds.mppass_len > 0);
                return .{ .ok = creds };
            },
            401 => {
                const msg = std.mem.trim(u8, response.body, " \r\n");
                if (attempt == 0 and std.mem.eql(u8, msg, "expired challenge")) continue;
                return error.AuthRejected;
            },
            403 => {
                // Verify crosscraft.io's exact error text so proxy/captive-portal 403s never wipe auth.dat.
                const msg = std.mem.trim(u8, response.body, " \r\n");
                if (std.mem.eql(u8, msg, "unknown device")) return .revoked;
                return error.UnexpectedHttpStatus;
            },
            404 => {
                const msg = std.mem.trim(u8, response.body, " \r\n");
                if (std.mem.eql(u8, msg, "unknown server")) return .unknown_server;
                return error.UnexpectedHttpStatus;
            },
            429 => return .rate_limited,
            else => return error.UnexpectedHttpStatus,
        }
    }
    return error.AuthRejected;
}

pub fn link_start(io: std.Io, endpoint: Endpoint, pk: Ed25519.PublicKey, cancel: ?*CancelToken) !LinkStartOutcome {
    const pk_hex = AuthStore.public_key_hex(pk);
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/api/v1/link/start?pk={s}", .{pk_hex});

    var body_buf: [auth_response_max_bytes]u8 = undefined;
    const response = try HttpClient.get(io, .{
        .host = endpoint.host,
        .port = endpoint.port,
        .path = path,
        .connect_timeout_ms = 3_000,
        .read_timeout_ms = 5_000,
        .cancel = cancel,
    }, &body_buf);

    switch (response.status) {
        200 => {
            const trimmed = std.mem.trim(u8, response.body, " \r\n");
            if (trimmed.len == 0 or trimmed.len > link_code_max_len) return error.InvalidResponse;
            for (trimmed) |c| {
                if (!std.ascii.isAlphanumeric(c) and c != '-') return error.InvalidResponse;
            }
            var code: LinkCode = .{ .len = @intCast(trimmed.len) };
            @memcpy(code.buf[0..trimmed.len], trimmed);
            assert(code.len == trimmed.len);
            return .{ .code = code };
        },
        409 => {
            const msg = std.mem.trim(u8, response.body, " \r\n");
            if (std.mem.eql(u8, msg, "already linked")) return .already_linked;
            return error.UnexpectedHttpStatus;
        },
        429 => return .rate_limited,
        503 => return .busy,
        else => return error.UnexpectedHttpStatus,
    }
}

pub fn link_poll(io: std.Io, endpoint: Endpoint, pk: Ed25519.PublicKey, cancel: ?*CancelToken) !LinkPollOutcome {
    const pk_hex = AuthStore.public_key_hex(pk);
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/api/v1/link/poll?pk={s}", .{pk_hex});

    var body_buf: [auth_response_max_bytes]u8 = undefined;
    const response = try HttpClient.get(io, .{
        .host = endpoint.host,
        .port = endpoint.port,
        .path = path,
        .connect_timeout_ms = 3_000,
        .read_timeout_ms = 5_000,
        .cancel = cancel,
    }, &body_buf);

    switch (response.status) {
        200 => {
            const trimmed = std.mem.trim(u8, response.body, " \r\n");
            if (std.mem.eql(u8, trimmed, "pending")) return .pending;
            if (!core.Server.Client.valid_username(trimmed)) return error.InvalidResponse;
            var name: Username = .{ .len = @intCast(trimmed.len) };
            @memcpy(name.buf[0..trimmed.len], trimmed);
            assert(name.len == trimmed.len);
            return .{ .linked = name };
        },
        404 => {
            const msg = std.mem.trim(u8, response.body, " \r\n");
            if (std.mem.eql(u8, msg, "unknown device")) return .expired;
            return error.UnexpectedHttpStatus;
        },
        429 => return .rate_limited,
        else => return error.UnexpectedHttpStatus,
    }
}

pub fn fetch_server_list(
    io: std.Io,
    endpoint: Endpoint,
    body_buf: []u8,
    out: []ServerEntry,
    cancel: ?*CancelToken,
) !usize {
    assert(body_buf.len > 0);
    const bounded = body_buf[0..Math.min(body_buf.len, list_response_max_bytes)];
    const response = try HttpClient.get(io, .{
        .host = endpoint.host,
        .port = endpoint.port,
        .path = "/api/v1/list",
        .connect_timeout_ms = 3_000,
        .read_timeout_ms = 5_000,
        .cancel = cancel,
    }, bounded);
    if (response.status == 429) return error.RateLimited;
    if (response.status != 200) return error.UnexpectedHttpStatus;
    return try parse_server_list(response.body, out);
}

fn read_json_uint(scanner: *std.json.Scanner, value_buf: *[1024]u8, comptime T: type) !T {
    var field_fba = std.heap.FixedBufferAllocator.init(value_buf);
    const val = scanner.nextAllocMax(field_fba.allocator(), .alloc_if_needed, 32) catch return error.InvalidResponse;
    const num = switch (val) {
        .number, .allocated_number => |n| n,
        else => return error.InvalidResponse,
    };
    return std.fmt.parseInt(T, num, 10) catch return error.InvalidResponse;
}

pub fn parse_server_list(json_bytes: []const u8, out: []ServerEntry) !usize {
    var stack_buf: [512]u8 = undefined;
    var stack_fba = std.heap.FixedBufferAllocator.init(&stack_buf);
    var scanner = std.json.Scanner.initCompleteInput(stack_fba.allocator(), json_bytes);
    defer scanner.deinit();

    var value_buf: [1024]u8 = undefined;
    const first = scanner.next() catch return error.InvalidResponse;
    if (first != .array_begin) return error.InvalidResponse;

    var count: usize = 0;
    while (true) {
        const tok = scanner.next() catch return error.InvalidResponse;
        switch (tok) {
            .array_end => break,
            .object_begin => {
                var entry: ServerEntry = .{ .source = .crosscraft };
                var is_public = true;
                var host_buf: [max_server_addr_len]u8 = @splat(0);
                var host_len: usize = 0;
                var url_port: ?u16 = null;
                var json_port: ?u16 = null;

                while (true) {
                    var key_fba = std.heap.FixedBufferAllocator.init(&value_buf);
                    const key_tok = scanner.nextAllocMax(key_fba.allocator(), .alloc_if_needed, 128) catch return error.InvalidResponse;
                    const key: []const u8 = switch (key_tok) {
                        .object_end => break,
                        .string, .allocated_string => |s| s,
                        else => return error.InvalidResponse,
                    };

                    if (std.mem.eql(u8, key, "name")) {
                        var field_fba = std.heap.FixedBufferAllocator.init(&value_buf);
                        const val = scanner.nextAllocMax(field_fba.allocator(), .alloc_if_needed, 512) catch return error.InvalidResponse;
                        const s: []const u8 = switch (val) {
                            .string, .allocated_string => |str| str,
                            else => return error.InvalidResponse,
                        };
                        var copy_len = Math.min(s.len, entry.name_buf.len);
                        if (copy_len < s.len) {
                            while (copy_len > 0 and (s[copy_len] & 0xC0) == 0x80) copy_len -= 1;
                        }
                        @memcpy(entry.name_buf[0..copy_len], s[0..copy_len]);
                        entry.name_len = @intCast(copy_len);
                    } else if (std.mem.eql(u8, key, "url")) {
                        var field_fba = std.heap.FixedBufferAllocator.init(&value_buf);
                        const val = scanner.nextAllocMax(field_fba.allocator(), .alloc_if_needed, 512) catch return error.InvalidResponse;
                        const raw: []const u8 = switch (val) {
                            .string, .allocated_string => |str| str,
                            else => return error.InvalidResponse,
                        };
                        host_len = 0;
                        url_port = null;
                        if (std.Uri.parse(raw)) |uri| {
                            const is_http = std.ascii.eqlIgnoreCase(uri.scheme, "http") or
                                std.ascii.eqlIgnoreCase(uri.scheme, "https");
                            if (is_http and uri.user == null and uri.password == null) {
                                if (uri.host) |host_comp| {
                                    const host_raw = switch (host_comp) {
                                        .raw, .percent_encoded => |h| h,
                                    };
                                    const bare = if (host_raw.len >= 2 and host_raw[0] == '[' and host_raw[host_raw.len - 1] == ']')
                                        host_raw[1 .. host_raw.len - 1]
                                    else
                                        host_raw;
                                    var valid = bare.len > 0 and bare.len <= host_buf.len;
                                    for (bare) |c| {
                                        if (c <= 0x20 or c >= 0x7f or c == '[' or c == ']' or c == '%') {
                                            valid = false;
                                            break;
                                        }
                                    }
                                    if (valid) {
                                        @memcpy(host_buf[0..bare.len], bare);
                                        host_len = bare.len;
                                        url_port = uri.port;
                                    }
                                }
                            }
                        } else |_| {}
                    } else if (std.mem.eql(u8, key, "port")) {
                        json_port = try read_json_uint(&scanner, &value_buf, u16);
                    } else if (std.mem.eql(u8, key, "users")) {
                        entry.users = std.math.lossyCast(u16, try read_json_uint(&scanner, &value_buf, u32));
                    } else if (std.mem.eql(u8, key, "max")) {
                        entry.max_players = std.math.lossyCast(u16, try read_json_uint(&scanner, &value_buf, u32));
                    } else if (std.mem.eql(u8, key, "public")) {
                        const val = scanner.next() catch return error.InvalidResponse;
                        switch (val) {
                            .true => is_public = true,
                            .false => is_public = false,
                            else => return error.InvalidResponse,
                        }
                    } else {
                        scanner.skipValue() catch return error.InvalidResponse;
                    }
                }

                const ports_consistent = url_port == null or json_port == null or url_port.? == json_port.?;
                const port = json_port orelse url_port orelse 0;
                if (is_public and ports_consistent and host_len > 0 and entry.name_len > 0 and port > 0 and count < out.len) {
                    const host = host_buf[0..host_len];
                    const is_ip6 = std.mem.indexOfScalar(u8, host, ':') != null;
                    const formatted = (if (is_ip6)
                        std.fmt.bufPrint(&entry.address_buf, "[{s}]:{d}", .{ host, port })
                    else
                        std.fmt.bufPrint(&entry.address_buf, "{s}:{d}", .{ host, port })) catch null;
                    if (formatted) |addr_slice| {
                        entry.address_len = @intCast(addr_slice.len);
                        entry.port = port;
                        out[count] = entry;
                        count += 1;
                    }
                }
            },
            else => return error.InvalidResponse,
        }
    }

    const end_tok = scanner.next() catch return error.InvalidResponse;
    if (end_tok != .end_of_document) return error.InvalidResponse;
    assert(count <= out.len);
    return count;
}
