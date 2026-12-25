//! Bounded-buffer plain HTTP/1.1 GET client over std.Io.net.Stream.
//! Avoids std.http.Client heap overhead and TLS bundles on PSP and 3DS.
const std = @import("std");
const ae = @import("aether");
const core = @import("core");
const capabilities = @import("capabilities");
const Math = @import("math");

const assert = std.debug.assert;
const caps = capabilities.ClientType(ae);

pub const max_header_bytes: usize = 4096;
const max_request_bytes: usize = 1024;
const max_lookup_candidates: usize = 8;
const dns_cache_ttl_ms: i64 = 60_000;
const poll_slice_ms: i64 = 250;
const connect_cancel_poll_ms: i64 = 50;

const DnsCache = struct {
    mutex: std.Io.Mutex = .init,
    host_buf: [std.Io.net.HostName.max_len]u8 = undefined,
    host_len: usize = 0,
    port: u16 = 0,
    addrs: [max_lookup_candidates]std.Io.net.IpAddress = undefined,
    addr_count: usize = 0,
    expires_ms: i64 = 0,
};

var dns_cache: DnsCache = .{};

pub const CancelToken = struct {
    canceled: std.atomic.Value(bool) = .init(false),
    mutex: std.Io.Mutex = .init,
    stream: ?std.Io.net.Stream = null,

    pub fn is_canceled(self: *const CancelToken) bool {
        return self.canceled.load(.acquire);
    }

    pub fn cancel(self: *CancelToken, io: std.Io) void {
        self.canceled.store(true, .release);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        if (self.stream) |s| s.shutdown(io, .both) catch {};
    }
};

pub const Request = struct {
    host: []const u8,
    port: u16 = 80,
    path: []const u8,
    connect_timeout_ms: u32 = 5_000,
    read_timeout_ms: u32 = 10_000,
    cancel: ?*CancelToken = null,
};

pub const Response = struct {
    status: u16,
    body: []const u8,
};

pub const Error = error{
    InvalidRequest,
    InvalidResponse,
    HeaderTooLarge,
    ResponseTooLarge,
    UnsupportedEncoding,
    UnexpectedEof,
    ReadFailed,
    Timeout,
};

pub fn normalize_ip(addr: std.Io.net.IpAddress) std.Io.net.IpAddress {
    return switch (addr) {
        .ip4 => addr,
        .ip6 => |ip6| std.Io.net.IpAddress.fromIp6(ip6),
    };
}

/// Resolves a host or literal IP into `out` with IPv4 addresses ordered before IPv6.
pub fn resolve_host(io: std.Io, host: []const u8, port: u16, out: []std.Io.net.IpAddress) !usize {
    assert(out.len > 0);
    const bare_host = if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']')
        host[1 .. host.len - 1]
    else
        host;

    if (std.Io.net.IpAddress.parse(bare_host, port)) |parsed| {
        out[0] = normalize_ip(parsed);
        return 1;
    } else |_| {}

    const hostname = try std.Io.net.HostName.init(host);
    var lookup_buf: [64]std.Io.net.HostName.LookupResult = undefined;
    var lookup_queue: std.Io.Queue(std.Io.net.HostName.LookupResult) = .init(&lookup_buf);

    var count: usize = 0;
    var ip6_candidates: [max_lookup_candidates]std.Io.net.IpAddress = undefined;
    var ip6_count: usize = 0;
    const ip6_cap = Math.min(out.len, ip6_candidates.len);

    if (comptime caps.networking.async_dns_lookup) {
        // Run lookup concurrently on desktop so responses exceeding lookup_buf never deadlock.
        var lookup_future = io.async(std.Io.net.HostName.lookup, .{ hostname, io, &lookup_queue, .{ .port = port } });
        while (lookup_queue.getOneUncancelable(io)) |entry| {
            switch (entry) {
                .address => |addr| {
                    const normalized = normalize_ip(addr);
                    switch (normalized) {
                        .ip4 => if (count < out.len) {
                            out[count] = normalized;
                            count += 1;
                        },
                        .ip6 => if (ip6_count < ip6_cap) {
                            ip6_candidates[ip6_count] = normalized;
                            ip6_count += 1;
                        },
                    }
                },
                .canonical_name => {},
            }
        } else |err| switch (err) {
            error.Closed => {},
        }
        try lookup_future.await(io);
    } else {
        const lookup_res = hostname.lookup(io, &lookup_queue, .{ .port = port });
        while (lookup_queue.getOneUncancelable(io)) |entry| {
            switch (entry) {
                .address => |addr| {
                    const normalized = normalize_ip(addr);
                    switch (normalized) {
                        .ip4 => if (count < out.len) {
                            out[count] = normalized;
                            count += 1;
                        },
                        .ip6 => if (ip6_count < ip6_cap) {
                            ip6_candidates[ip6_count] = normalized;
                            ip6_count += 1;
                        },
                    }
                },
                .canonical_name => {},
            }
        } else |err| switch (err) {
            error.Closed => {},
        }
        try lookup_res;
    }

    var ip6_i: usize = 0;
    while (count < out.len and ip6_i < ip6_count) : (ip6_i += 1) {
        out[count] = ip6_candidates[ip6_i];
        count += 1;
    }
    if (count == 0) return error.UnknownHostName;
    assert(count <= out.len);
    return count;
}

fn wait_connect_deadline(io: std.Io, deadline_ms: i64, cancel: ?*const CancelToken) std.Io.Cancelable!void {
    while (true) {
        if (cancel) |c| if (c.is_canceled()) return;
        const remaining_ms = deadline_ms -
            @as(i64, @intCast(std.Io.Clock.Timestamp.now(io, .boot).raw.toMilliseconds()));
        if (remaining_ms <= 0) return;
        const step_ms = if (cancel != null) Math.min(remaining_ms, connect_cancel_poll_ms) else remaining_ms;
        try std.Io.sleep(io, .fromMilliseconds(step_ms), .boot);
    }
}

const BufferedStream = struct {
    io: std.Io,
    stream: std.Io.net.Stream,
    deadline_ms: i64,
    cancel: ?*const CancelToken = null,
    buf: [max_header_bytes]u8 = undefined,
    pos: usize = 0,
    end: usize = 0,

    fn read_chunk(self: *BufferedStream, dst: []u8) !usize {
        assert(dst.len > 0);
        if (self.cancel) |c| if (c.is_canceled()) return error.Canceled;
        var remaining_ms = self.deadline_ms - @as(i64, @intCast(std.Io.Clock.Timestamp.now(self.io, .boot).raw.toMilliseconds()));
        if (remaining_ms <= 0) return error.Timeout;

        if (comptime caps.networking.timed_receive) {
            while (true) {
                if (self.cancel) |c| if (c.is_canceled()) return error.Canceled;
                const poll_ms = Math.min(remaining_ms, poll_slice_ms);
                switch (core.Server.Client.receive_poll(self.io, &self.stream, dst, poll_ms)) {
                    .bytes => |n| return n,
                    .closed => {
                        if (self.cancel) |c| if (c.is_canceled()) return error.Canceled;
                        return 0;
                    },
                    .failed => {
                        if (self.cancel) |c| if (c.is_canceled()) return error.Canceled;
                        return error.ReadFailed;
                    },
                    .canceled => return error.Canceled,
                    .timeout => {
                        if (self.cancel) |c| if (c.is_canceled()) return error.Canceled;
                        remaining_ms = self.deadline_ms - @as(i64, @intCast(std.Io.Clock.Timestamp.now(self.io, .boot).raw.toMilliseconds()));
                        if (remaining_ms <= 0) return error.Timeout;
                    },
                }
            }
        }

        var bufs = [_][]u8{dst};
        // Avoid Stream.read(), which fails to compile under Zitrus's 3DS stdlib fork.
        const res = self.stream.readWithControl(self.io, &bufs, &.{}) catch |err| {
            if (self.cancel) |c| if (c.is_canceled()) return error.Canceled;
            return err;
        };
        if (res.data_len == 0) {
            if (self.cancel) |c| if (c.is_canceled()) return error.Canceled;
        }
        return res.data_len;
    }

    /// Returned slice aliases `self.buf` until the next `read_line` call.
    fn read_line(self: *BufferedStream, max_bytes: usize) ![]const u8 {
        assert(max_bytes > 0 and max_bytes <= self.buf.len);
        while (true) {
            const search_end = Math.min(self.end, self.pos + max_bytes);
            if (std.mem.indexOfScalar(u8, self.buf[self.pos..search_end], '\n')) |rel| {
                const start = self.pos;
                self.pos += rel + 1;
                if (rel == 0 or self.buf[start + rel - 1] != '\r') return error.InvalidResponse;
                assert(rel + 1 <= max_bytes);
                return self.buf[start .. start + rel - 1];
            }
            if (self.end - self.pos >= max_bytes) return error.HeaderTooLarge;

            if (self.pos > 0) {
                const unread = self.end - self.pos;
                std.mem.copyForwards(u8, self.buf[0..unread], self.buf[self.pos..self.end]);
                self.pos = 0;
                self.end = unread;
            }
            assert(self.end < max_bytes);

            const n = try self.read_chunk(self.buf[self.end..max_bytes]);
            if (n == 0) return error.UnexpectedEof;
            self.end += n;
        }
    }

    fn read_exact(self: *BufferedStream, dst: []u8) !void {
        var filled: usize = 0;
        const avail = self.end - self.pos;
        if (avail > 0) {
            const take = Math.min(avail, dst.len);
            @memcpy(dst[0..take], self.buf[self.pos .. self.pos + take]);
            self.pos += take;
            filled = take;
        }
        while (filled < dst.len) {
            const n = try self.read_chunk(dst[filled..]);
            if (n == 0) return error.UnexpectedEof;
            filled += n;
        }
    }
};

pub fn get(io: std.Io, req: Request, body_buf: []u8) !Response {
    assert(req.connect_timeout_ms > 0);
    assert(req.read_timeout_ms > 0);

    if (req.host.len == 0 or req.port == 0 or req.path.len == 0 or req.path[0] != '/') {
        return error.InvalidRequest;
    }
    for (req.host) |c| {
        if (c <= 0x20 or c >= 0x7f) return error.InvalidRequest;
    }
    for (req.path) |c| {
        if (c <= 0x20 or c >= 0x7f) return error.InvalidRequest;
    }

    // Strip optional brackets when caller passes an IPv6 literal host.
    const bare_host = if (req.host.len >= 2 and req.host[0] == '[' and req.host[req.host.len - 1] == ']')
        req.host[1 .. req.host.len - 1]
    else
        req.host;

    if (req.cancel) |c| if (c.is_canceled()) return error.Canceled;

    var candidates: [max_lookup_candidates]std.Io.net.IpAddress = undefined;
    var candidate_count: usize = 0;
    var used_dns_cache = false;
    if (std.Io.net.IpAddress.parse(bare_host, req.port)) |parsed| {
        candidates[0] = normalize_ip(parsed);
        candidate_count = 1;
    } else |_| {
        const cache_now_ms: i64 = @intCast(std.Io.Clock.Timestamp.now(io, .boot).raw.toMilliseconds());
        dns_cache.mutex.lockUncancelable(io);
        if (dns_cache.addr_count > 0 and
            dns_cache.port == req.port and
            cache_now_ms < dns_cache.expires_ms and
            std.ascii.eqlIgnoreCase(dns_cache.host_buf[0..dns_cache.host_len], bare_host))
        {
            candidate_count = dns_cache.addr_count;
            @memcpy(candidates[0..candidate_count], dns_cache.addrs[0..candidate_count]);
            used_dns_cache = true;
        }
        dns_cache.mutex.unlock(io);

        if (!used_dns_cache) {
            candidate_count = try resolve_host(io, req.host, req.port, &candidates);
            if (bare_host.len <= dns_cache.host_buf.len) {
                const store_now_ms: i64 = @intCast(std.Io.Clock.Timestamp.now(io, .boot).raw.toMilliseconds());
                dns_cache.mutex.lockUncancelable(io);
                @memcpy(dns_cache.host_buf[0..bare_host.len], bare_host);
                dns_cache.host_len = bare_host.len;
                dns_cache.port = req.port;
                @memcpy(dns_cache.addrs[0..candidate_count], candidates[0..candidate_count]);
                dns_cache.addr_count = candidate_count;
                dns_cache.expires_ms = store_now_ms + dns_cache_ttl_ms;
                dns_cache.mutex.unlock(io);
            }
        }
    }
    assert(candidate_count > 0 and candidate_count <= candidates.len);

    var stream_opt: ?std.Io.net.Stream = null;
    var last_connect_err: ?anyerror = null;
    connect_round: while (true) {
        const connect_deadline_ms: i64 = @as(i64, @intCast(std.Io.Clock.Timestamp.now(io, .boot).raw.toMilliseconds())) +
            @as(i64, req.connect_timeout_ms);
        for (candidates[0..candidate_count]) |addr| {
            if (req.cancel) |c| if (c.is_canceled()) return error.Canceled;
            const res = blk: {
                if (comptime caps.networking.connect_timeout) {
                    const remaining_ms = connect_deadline_ms -
                        @as(i64, @intCast(std.Io.Clock.Timestamp.now(io, .boot).raw.toMilliseconds()));
                    if (remaining_ms <= 0) break :blk error.Timeout;

                    const ConnectEvent = union(enum) {
                        connect: std.Io.net.IpAddress.ConnectError!std.Io.net.Stream,
                        timer: std.Io.Cancelable!void,
                    };
                    var sel_buf: [2]ConnectEvent = undefined;
                    var sel = std.Io.Select(ConnectEvent).init(io, &sel_buf);
                    var started = false;
                    defer if (started) {
                        while (sel.cancel()) |extra| {
                            switch (extra) {
                                .connect => |maybe_stream| if (maybe_stream) |s| s.close(io) else |_| {},
                                .timer => {},
                            }
                        }
                    };

                    if (sel.concurrent(.connect, std.Io.net.IpAddress.connect, .{ &addr, io, .{ .mode = .stream } })) {
                        started = true;
                        if (sel.concurrent(.timer, wait_connect_deadline, .{ io, connect_deadline_ms, req.cancel })) {
                            const first = sel.await() catch |err| break :blk err;
                            break :blk switch (first) {
                                .connect => |conn_res| conn_res,
                                .timer => |timer_res| if (timer_res) blk_timer: {
                                    if (req.cancel) |c| if (c.is_canceled()) break :blk_timer error.Canceled;
                                    break :blk_timer error.Timeout;
                                } else |err| err,
                            };
                        } else |_| {
                            // Timer task unavailable; wait for the connect task directly.
                            const first = sel.await() catch |err| break :blk err;
                            break :blk switch (first) {
                                .connect => |conn_res| conn_res,
                                .timer => unreachable,
                            };
                        }
                    } else |_| {}
                }
                break :blk addr.connect(io, .{ .mode = .stream });
            };
            if (res) |s| {
                stream_opt = s;
                break :connect_round;
            } else |err| {
                last_connect_err = err;
                switch (err) {
                    error.Timeout, error.Canceled => break :connect_round,
                    else => {},
                }
            }
        }
        if (!used_dns_cache) break;
        used_dns_cache = false;
        dns_cache.mutex.lockUncancelable(io);
        if (dns_cache.port == req.port and std.ascii.eqlIgnoreCase(dns_cache.host_buf[0..dns_cache.host_len], bare_host)) {
            dns_cache.addr_count = 0;
        }
        dns_cache.mutex.unlock(io);
        if (req.cancel) |c| if (c.is_canceled()) return error.Canceled;
        candidate_count = try resolve_host(io, req.host, req.port, &candidates);
        if (bare_host.len <= dns_cache.host_buf.len) {
            const store_now_ms: i64 = @intCast(std.Io.Clock.Timestamp.now(io, .boot).raw.toMilliseconds());
            dns_cache.mutex.lockUncancelable(io);
            @memcpy(dns_cache.host_buf[0..bare_host.len], bare_host);
            dns_cache.host_len = bare_host.len;
            dns_cache.port = req.port;
            @memcpy(dns_cache.addrs[0..candidate_count], candidates[0..candidate_count]);
            dns_cache.addr_count = candidate_count;
            dns_cache.expires_ms = store_now_ms + dns_cache_ttl_ms;
            dns_cache.mutex.unlock(io);
        }
    }
    const stream = stream_opt orelse return last_connect_err orelse error.ConnectionRefused;
    defer stream.close(io);

    if (req.cancel) |c| {
        c.mutex.lockUncancelable(io);
        const canceled = c.canceled.load(.acquire);
        if (!canceled) {
            assert(c.stream == null);
            c.stream = stream;
        }
        c.mutex.unlock(io);
        if (canceled) return error.Canceled;
    }
    defer if (req.cancel) |c| {
        c.mutex.lockUncancelable(io);
        c.stream = null;
        c.mutex.unlock(io);
    };

    var req_buf: [max_request_bytes]u8 = undefined;
    var req_writer = std.Io.Writer.fixed(&req_buf);
    const is_bare_ip6 = std.mem.indexOfScalar(u8, bare_host, ':') != null;
    req_writer.print("GET {s} HTTP/1.1\r\nHost: ", .{req.path}) catch return error.InvalidRequest;
    if (is_bare_ip6) {
        req_writer.print("[{s}]", .{bare_host}) catch return error.InvalidRequest;
    } else {
        req_writer.writeAll(bare_host) catch return error.InvalidRequest;
    }
    if (req.port != 80) {
        req_writer.print(":{d}", .{req.port}) catch return error.InvalidRequest;
    }
    req_writer.writeAll(
        "\r\nUser-Agent: CrossCraft-Classic\r\nAccept: */*\r\nAccept-Encoding: identity\r\nConnection: close\r\n\r\n",
    ) catch return error.InvalidRequest;

    // Pass an empty writer buffer: req_buf is already contiguous, avoiding an
    // extra stack copy and Zitrus's net_write op.header omission on 3DS.
    var stream_writer = std.Io.net.Stream.Writer.init(stream, io, &.{});
    stream_writer.interface.writeAll(req_writer.buffered()) catch {
        if (req.cancel) |c| if (c.is_canceled()) return error.Canceled;
        return stream_writer.err orelse error.WriteFailed;
    };
    stream_writer.interface.flush() catch {
        if (req.cancel) |c| if (c.is_canceled()) return error.Canceled;
        return stream_writer.err orelse error.WriteFailed;
    };

    const now_ms: i64 = @intCast(std.Io.Clock.Timestamp.now(io, .boot).raw.toMilliseconds());
    var br: BufferedStream = .{
        .io = io,
        .stream = stream,
        .deadline_ms = now_ms + @as(i64, req.read_timeout_ms),
        .cancel = req.cancel,
    };

    var header_bytes: usize = 0;
    const status_line = try br.read_line(max_header_bytes);
    header_bytes += status_line.len + 2;
    if (status_line.len < 12) return error.InvalidResponse;
    if (!std.mem.eql(u8, status_line[0..9], "HTTP/1.1 ") and !std.mem.eql(u8, status_line[0..9], "HTTP/1.0 ")) {
        return error.InvalidResponse;
    }
    if (status_line.len > 12 and status_line[12] != ' ') return error.InvalidResponse;
    const status = std.fmt.parseInt(u16, status_line[9..12], 10) catch return error.InvalidResponse;
    if (status < 100 or status > 599) return error.InvalidResponse;

    var content_length: ?usize = null;
    var chunked = false;
    while (true) {
        if (header_bytes >= max_header_bytes) return error.HeaderTooLarge;
        const line = try br.read_line(max_header_bytes - header_bytes);
        header_bytes += line.len + 2;
        if (line.len == 0) break;

        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.InvalidResponse;
        const name = line[0..colon];
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            const parsed_len = std.fmt.parseInt(usize, value, 10) catch return error.InvalidResponse;
            if (content_length) |prev| {
                if (prev != parsed_len) return error.InvalidResponse;
            }
            content_length = parsed_len;
        } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
            if (std.ascii.eqlIgnoreCase(value, "chunked")) {
                chunked = true;
            } else {
                return error.UnsupportedEncoding;
            }
        } else if (std.ascii.eqlIgnoreCase(name, "content-encoding")) {
            if (value.len > 0 and !std.ascii.eqlIgnoreCase(value, "identity")) {
                return error.UnsupportedEncoding;
            }
        }
    }

    if (chunked and content_length != null) return error.InvalidResponse;

    if (status == 204 or status == 304 or (status >= 100 and status < 200)) {
        return .{ .status = status, .body = body_buf[0..0] };
    }

    var body_len: usize = 0;
    if (chunked) {
        while (true) {
            const size_line = try br.read_line(max_header_bytes);
            const semi = std.mem.indexOfScalar(u8, size_line, ';') orelse size_line.len;
            const hex = std.mem.trim(u8, size_line[0..semi], " \t");
            if (hex.len == 0) return error.InvalidResponse;
            const chunk_len = std.fmt.parseInt(usize, hex, 16) catch return error.InvalidResponse;
            if (chunk_len == 0) {
                var trailer_bytes: usize = 0;
                while (true) {
                    if (trailer_bytes >= max_header_bytes) return error.HeaderTooLarge;
                    const trailer = try br.read_line(max_header_bytes - trailer_bytes);
                    trailer_bytes += trailer.len + 2;
                    if (trailer.len == 0) break;
                }
                break;
            }
            if (chunk_len > body_buf.len - body_len) return error.ResponseTooLarge;
            try br.read_exact(body_buf[body_len .. body_len + chunk_len]);
            body_len += chunk_len;

            var crlf: [2]u8 = undefined;
            try br.read_exact(&crlf);
            if (crlf[0] != '\r' or crlf[1] != '\n') return error.InvalidResponse;
        }
    } else if (content_length) |expected| {
        if (expected > body_buf.len) return error.ResponseTooLarge;
        if (expected > 0) try br.read_exact(body_buf[0..expected]);
        body_len = expected;
    } else {
        const avail = br.end - br.pos;
        if (avail > body_buf.len) return error.ResponseTooLarge;
        if (avail > 0) {
            @memcpy(body_buf[0..avail], br.buf[br.pos..br.end]);
            br.pos = br.end;
            body_len = avail;
        }
        while (body_len < body_buf.len) {
            const n = try br.read_chunk(body_buf[body_len..]);
            if (n == 0) break;
            body_len += n;
        }
        if (body_len == body_buf.len) {
            var extra: [1]u8 = undefined;
            const n = try br.read_chunk(&extra);
            if (n > 0) return error.ResponseTooLarge;
        }
    }

    assert(body_len <= body_buf.len);
    return .{
        .status = status,
        .body = body_buf[0..body_len],
    };
}
