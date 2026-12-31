const std = @import("std");
const assert = std.debug.assert;

/// Single-producer, single-consumer lock-free ring buffer using 32-bit atomic
/// indices so consoles without 64-bit atomics (PSP/MIPS) can queue non-coalescable
/// server events from the network reader to the game thread.
pub fn EventRingType(comptime T: type, comptime capacity: usize) type {
    comptime {
        assert(capacity > 0);
        assert(std.math.isPowerOfTwo(capacity));
    }
    const mask: u32 = @intCast(capacity - 1);

    return struct {
        head: std.atomic.Value(u32) = .init(0),
        tail: std.atomic.Value(u32) = .init(0),
        items: [capacity]T = undefined,

        pub fn push(self: *@This(), item: T) bool {
            const t = self.tail.load(.monotonic);
            const h = self.head.load(.acquire);
            const used = t -% h;
            assert(used <= capacity);
            if (used >= capacity) return false;
            const slot = t & mask;
            assert(slot < capacity);
            self.items[slot] = item;
            self.tail.store(t +% 1, .release);
            return true;
        }

        pub fn pop(self: *@This()) ?T {
            const h = self.head.load(.monotonic);
            const t = self.tail.load(.acquire);
            const used = t -% h;
            assert(used <= capacity);
            if (used == 0) return null;
            const slot = h & mask;
            assert(slot < capacity);
            const item = self.items[slot];
            self.head.store(h +% 1, .release);
            return item;
        }
    };
}
