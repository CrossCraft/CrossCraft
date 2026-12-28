const std = @import("std");
const assert = std.debug.assert;

/// Single-writer, multi-reader snapshot channel using 32-bit atomic words and
/// a sequence counter so platforms without 64-bit atomics (PSP/MIPS) can still
/// publish tear-free snapshots. Supports ZeeBuffer structs (`write`/`read`) and
/// packed integer-backed structs.
pub fn AtomicSnapshotType(comptime T: type) type {
    const is_wire = @hasDecl(T, "write") and @hasDecl(T, "read");
    const wire_len = comptime blk: {
        if (is_wire) {
            var probe: [64]u8 = undefined;
            var w = std.Io.Writer.fixed(&probe);
            std.mem.zeroes(T).write(&w) catch unreachable;
            const len = w.buffered().len;
            assert(len > 0);
            break :blk len;
        }
        const info = @typeInfo(T);
        assert(info == .@"struct" and info.@"struct".layout == .@"packed");
        const Backing = info.@"struct".backing_integer.?;
        assert(@sizeOf(Backing) > 0);
        break :blk @sizeOf(Backing);
    };
    const word_count = (wire_len + 3) / 4;

    return struct {
        seq: std.atomic.Value(u32) = .init(0),
        words: [word_count]std.atomic.Value(u32) = @splat(.init(0)),
        serial: std.atomic.Value(u32) = .init(0),
        consumed: u32 = 0,

        pub fn store(self: *@This(), value: T) void {
            var bytes: [word_count * 4]u8 = @splat(0);
            if (comptime is_wire) {
                var w = std.Io.Writer.fixed(&bytes);
                value.write(&w) catch unreachable;
                assert(w.buffered().len == wire_len);
            } else {
                const Backing = @typeInfo(T).@"struct".backing_integer.?;
                std.mem.writeInt(Backing, bytes[0..wire_len], @bitCast(value), .little);
            }

            // Only one writer may publish at a time.
            const before = self.seq.fetchAdd(1, .acq_rel);
            assert(before & 1 == 0);
            for (&self.words, 0..) |*word, i| {
                const raw = std.mem.readInt(u32, bytes[i * 4 ..][0..4], .little);
                word.store(raw, .monotonic);
            }
            const closed = self.seq.fetchAdd(1, .release);
            assert(closed == before + 1);
            _ = self.serial.fetchAdd(1, .release);
        }

        pub fn load(self: *const @This()) T {
            var bytes: [word_count * 4]u8 = undefined;
            while (true) {
                const before = self.seq.load(.acquire);
                if (before & 1 != 0) {
                    std.atomic.spinLoopHint();
                    continue;
                }
                for (&self.words, 0..) |*word, i| {
                    std.mem.writeInt(u32, bytes[i * 4 ..][0..4], word.load(.monotonic), .little);
                }
                const after = self.seq.load(.acquire);
                if (before == after) {
                    assert(after & 1 == 0);
                    break;
                }
            }
            if (comptime is_wire) {
                var r = std.Io.Reader.fixed(bytes[0..wire_len]);
                const value = T.read(&r) catch unreachable;
                assert(r.bufferedLen() == 0);
                return value;
            }
            const Backing = @typeInfo(T).@"struct".backing_integer.?;
            assert(wire_len == @sizeOf(Backing));
            return @bitCast(std.mem.readInt(Backing, bytes[0..wire_len], .little));
        }

        pub fn take(self: *@This()) ?T {
            const serial = self.serial.load(.acquire);
            if (serial == self.consumed) return null;
            assert(serial != self.consumed);
            self.consumed = serial;
            assert(self.consumed == serial);
            return self.load();
        }
    };
}
