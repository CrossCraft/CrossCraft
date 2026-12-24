// Producers (tick-thread broadcasts, other clients' read threads, the
// compress worker) serialize packets here instead of touching the socket.
// The client's own connection thread is the only socket writer; it drains
// the queue between inbound reads. A peer that stops reading fills its
// queue and is kicked, never waited on.

const std = @import("std");
const Math = @import("math");
const assert = std.debug.assert;

pub const out_queue_bytes = 256 * 1024;

pub const Error = error{QueueFull};
pub const TryAppendResult = enum { ok, full, kicked };

pub const OutboundQueue = struct {
    mutex: std.Io.Mutex = .init,
    buf: []u8 = &.{},
    len: usize = 0,
    /// During a level transfer, block-change packets grow backwards from the
    /// end of `buf`. This keeps them ordered after LevelFinalize without a
    /// second allocation or allowing the compressor and gameplay threads to
    /// interleave packets on the wire.
    catchup_len: usize = 0,
    kicked: bool = false,

    pub fn append(q: *OutboundQueue, io: std.Io, bytes: []const u8) Error!void {
        q.mutex.lockUncancelable(io);
        defer q.mutex.unlock(io);

        try q.ensure_capacity(bytes.len);
        @memcpy(q.buf[q.len..][0..bytes.len], bytes);
        q.len += bytes.len;
    }

    /// Enqueue without kicking on temporary backpressure so chunked world transfers can pause while the connection thread drains.
    pub fn try_append(q: *OutboundQueue, io: std.Io, bytes: []const u8) TryAppendResult {
        assert(bytes.len <= q.buf.len);
        q.mutex.lockUncancelable(io);
        defer q.mutex.unlock(io);

        assert(q.len <= q.buf.len);
        assert(q.catchup_len <= q.buf.len - q.len);
        assert(q.catchup_len % 8 == 0);
        if (q.kicked) return .kicked;
        if (q.len + q.catchup_len + bytes.len > q.buf.len) return .full;

        @memcpy(q.buf[q.len..][0..bytes.len], bytes);
        q.len += bytes.len;
        return .ok;
    }

    /// Append one already-serialized SetBlockToClient packet to the temporary
    /// join journal. Protocol block-change packets are always eight bytes, so
    /// the reverse-growing records can later be reversed without metadata.
    pub fn append_catchup(q: *OutboundQueue, io: std.Io, packet: *const [8]u8) Error!void {
        q.mutex.lockUncancelable(io);
        defer q.mutex.unlock(io);

        try q.ensure_capacity(packet.len);
        q.catchup_len += packet.len;
        const start = q.buf.len - q.catchup_len;
        @memcpy(q.buf[start..][0..packet.len], packet);
    }

    /// Move the reverse-growing join journal behind normal outbound bytes.
    /// The caller performs the world catch-up state transition while holding
    /// the world lock, so no new catch-up record can race this promotion.
    pub fn promote_catchup(q: *OutboundQueue, io: std.Io) void {
        q.mutex.lockUncancelable(io);
        defer q.mutex.unlock(io);

        assert(q.len <= q.buf.len);
        assert(q.catchup_len <= q.buf.len - q.len);
        assert(q.catchup_len % 8 == 0);

        const start = q.buf.len - q.catchup_len;
        const journal = q.buf[start..];
        std.mem.reverse([8]u8, std.mem.bytesAsSlice([8]u8, journal));
        std.mem.copyForwards(u8, q.buf[q.len..][0..q.catchup_len], journal);
        q.len += q.catchup_len;
        q.catchup_len = 0;
    }

    /// Move up to `dest.len` queued bytes out, compacting the remainder.
    /// The mutex is never held across the caller's socket write.
    pub fn take(q: *OutboundQueue, io: std.Io, dest: []u8) usize {
        q.mutex.lockUncancelable(io);
        defer q.mutex.unlock(io);

        assert(q.len <= q.buf.len);
        assert(q.catchup_len <= q.buf.len - q.len);

        const n = Math.min(q.len, dest.len);
        @memcpy(dest[0..n], q.buf[0..n]);
        const remaining = q.len - n;
        std.mem.copyForwards(u8, q.buf[0..remaining], q.buf[n..q.len]);
        q.len = remaining;
        return n;
    }

    fn ensure_capacity(q: *OutboundQueue, additional: usize) Error!void {
        assert(q.len <= q.buf.len);
        assert(q.catchup_len <= q.buf.len - q.len);
        assert(q.catchup_len % 8 == 0);
        if (q.kicked or q.len + q.catchup_len + additional > q.buf.len) {
            q.kicked = true;
            return error.QueueFull;
        }
    }
};
