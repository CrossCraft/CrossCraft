//! Fixed-budget LRU cache of 4096-byte chunk pages backed by an ephemeral swap file.
const std = @import("std");
const assert = std.debug.assert;
const wd = @import("../world_dims.zig");
const b = @import("../blocks.zig");
const Math = @import("math");

const Block = b.Block;
const WorldDims = wd.WorldDims;

const ChunkPool = @This();

pub const page_blocks: usize = wd.chunk_volume;
pub const Page = [page_blocks]Block;
pub const max_swap_name_len: usize = 64;

pub const ChunkCoord = struct {
    cx: i32,
    cy: i32,
    cz: i32,

    pub fn eql(a: ChunkCoord, c: ChunkCoord) bool {
        return a.cx == c.cx and a.cy == c.cy and a.cz == c.cz;
    }
};

const sentinel: u32 = std.math.maxInt(u32);

const Slot = struct {
    coord: ChunkCoord,
    prev: u32,
    next: u32,
    hash_next: u32,
    dirty: bool,
    occupied: bool,
};

allocator: std.mem.Allocator,
io: std.Io,
dir: std.Io.Dir,
file: std.Io.File,
swap_name: [max_swap_name_len]u8,
swap_name_len: u8,
dims: WorldDims,

mutex: std.Io.Mutex,
pages: []Page,
slots: []Slot,
buckets: []u32,
bucket_mask: u32,
lru_head: u32,
lru_tail: u32,
free_head: u32,
used: u32,

pub fn init(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    swap_name: []const u8,
    dims: WorldDims,
    page_capacity: usize,
) !ChunkPool {
    assert(page_capacity > 0);
    assert(swap_name.len > 0 and swap_name.len <= max_swap_name_len);

    const file = try dir.createFile(io, swap_name, .{ .read = true, .truncate = true });
    errdefer {
        file.close(io);
        dir.deleteFile(io, swap_name) catch {};
    }

    const pages = try allocator.alloc(Page, page_capacity);
    errdefer allocator.free(pages);

    const slots = try allocator.alloc(Slot, page_capacity);
    errdefer allocator.free(slots);

    const min_buckets = Math.max(page_capacity * 2, 16);
    const bucket_count = std.math.ceilPowerOfTwo(usize, min_buckets) catch unreachable;
    const buckets = try allocator.alloc(u32, bucket_count);
    errdefer allocator.free(buckets);

    var name_buf: [max_swap_name_len]u8 = @splat(0);
    @memcpy(name_buf[0..swap_name.len], swap_name);

    var self: ChunkPool = .{
        .allocator = allocator,
        .io = io,
        .dir = dir,
        .file = file,
        .swap_name = name_buf,
        .swap_name_len = @intCast(swap_name.len),
        .dims = dims,
        .mutex = .init,
        .pages = pages,
        .slots = slots,
        .buckets = buckets,
        .bucket_mask = @intCast(bucket_count - 1),
        .lru_head = sentinel,
        .lru_tail = sentinel,
        .free_head = 0,
        .used = 0,
    };
    self.reset_slots_locked();
    return self;
}

pub fn deinit(self: *ChunkPool) void {
    assert(self.pages.len == self.slots.len);
    assert(self.swap_name_len > 0 and self.swap_name_len <= self.swap_name.len);

    self.file.close(self.io);
    self.dir.deleteFile(self.io, self.swap_name[0..self.swap_name_len]) catch {};
    self.allocator.free(self.buckets);
    self.allocator.free(self.slots);
    self.allocator.free(self.pages);
    self.* = undefined;
}

pub fn lock(self: *ChunkPool) void {
    self.mutex.lockUncancelable(self.io);
}

pub fn unlock(self: *ChunkPool) void {
    self.mutex.unlock(self.io);
}

pub fn memory_usage_bytes(self: *const ChunkPool) usize {
    assert(self.pages.len == self.slots.len);
    return self.pages.len * @sizeOf(Page) +
        self.slots.len * @sizeOf(Slot) +
        self.buckets.len * @sizeOf(u32);
}

pub fn reset_slots_locked(self: *ChunkPool) void {
    assert(self.slots.len > 0);
    assert(self.buckets.len > 0);
    for (self.slots, 0..) |*slot, i| {
        slot.* = .{
            .coord = .{ .cx = 0, .cy = 0, .cz = 0 },
            .prev = sentinel,
            .next = if (i + 1 < self.slots.len) @intCast(i + 1) else sentinel,
            .hash_next = sentinel,
            .dirty = false,
            .occupied = false,
        };
    }
    @memset(self.buckets, sentinel);
    self.lru_head = sentinel;
    self.lru_tail = sentinel;
    self.free_head = 0;
    self.used = 0;
}

pub fn fetch_locked(self: *ChunkPool, coord: ChunkCoord) !*Page {
    assert(self.in_bounds(coord));
    if (self.find_slot_locked(coord)) |idx| {
        self.move_to_head_locked(idx);
        return &self.pages[idx];
    }

    const idx = try self.acquire_slot_locked();
    self.read_page_from_disk_locked(coord, &self.pages[idx]) catch |err| {
        self.return_free_slot_locked(idx);
        return err;
    };
    self.insert_slot_locked(idx, coord, false);
    return &self.pages[idx];
}

pub fn fetch_for_write_locked(self: *ChunkPool, coord: ChunkCoord, was_all_air: bool) !*Page {
    assert(self.in_bounds(coord));
    if (self.find_slot_locked(coord)) |idx| {
        self.slots[idx].dirty = true;
        self.move_to_head_locked(idx);
        return &self.pages[idx];
    }

    const idx = try self.acquire_slot_locked();
    if (was_all_air) {
        @memset(&self.pages[idx], .air);
    } else {
        self.read_page_from_disk_locked(coord, &self.pages[idx]) catch |err| {
            self.return_free_slot_locked(idx);
            return err;
        };
    }
    self.insert_slot_locked(idx, coord, true);
    return &self.pages[idx];
}

/// Lookup a resident page without perturbing LRU order, for background exports.
pub fn peek_locked(self: *const ChunkPool, coord: ChunkCoord) ?*const Page {
    assert(self.in_bounds(coord));
    const idx = self.find_slot_locked(coord) orelse return null;
    return &self.pages[idx];
}

pub fn write_disk_range_locked(self: *ChunkPool, byte_offset: u64, bytes: []const u8) !void {
    assert(byte_offset + bytes.len <= self.dims.volume());
    try self.file.writePositionalAll(self.io, bytes, byte_offset);
}

pub fn read_disk_range_locked(self: *const ChunkPool, byte_offset: u64, dst: []u8) !void {
    assert(byte_offset + dst.len <= self.dims.volume());
    const n = try self.file.readPositionalAll(self.io, dst, byte_offset);
    if (n != dst.len) return error.UnexpectedEof;
}

fn in_bounds(self: *const ChunkPool, coord: ChunkCoord) bool {
    return coord.cx >= 0 and coord.cy >= 0 and coord.cz >= 0 and
        @as(u32, @intCast(coord.cx)) < self.dims.chunks_x and
        @as(u32, @intCast(coord.cy)) < self.dims.chunks_y and
        @as(u32, @intCast(coord.cz)) < self.dims.chunks_z;
}

fn page_offset(self: *const ChunkPool, coord: ChunkCoord) u64 {
    assert(self.in_bounds(coord));
    const ci = self.dims.chunk_at(
        @intCast(coord.cx),
        @intCast(coord.cy),
        @intCast(coord.cz),
    );
    return @as(u64, ci) * @sizeOf(Page);
}

fn bucket_index(self: *const ChunkPool, coord: ChunkCoord) u32 {
    const ux: u32 = @bitCast(coord.cx);
    const uy: u32 = @bitCast(coord.cy);
    const uz: u32 = @bitCast(coord.cz);
    var h: u32 = (ux *% 0x9E3779B1) ^ (uy *% 0x85EBCA77) ^ (uz *% 0xC2B2AE3D);
    h ^= h >> 16;
    return h & self.bucket_mask;
}

fn find_slot_locked(self: *const ChunkPool, coord: ChunkCoord) ?u32 {
    var cur = self.buckets[self.bucket_index(coord)];
    while (cur != sentinel) {
        assert(cur < self.slots.len);
        const slot = &self.slots[cur];
        assert(slot.occupied);
        if (slot.coord.eql(coord)) return cur;
        cur = slot.hash_next;
    }
    return null;
}

fn acquire_slot_locked(self: *ChunkPool) !u32 {
    if (self.free_head != sentinel) {
        const idx = self.free_head;
        assert(idx < self.slots.len);
        assert(!self.slots[idx].occupied);
        self.free_head = self.slots[idx].next;
        self.slots[idx].next = sentinel;
        return idx;
    }

    assert(self.lru_tail != sentinel);
    const victim = self.lru_tail;
    assert(victim < self.slots.len);
    const slot = &self.slots[victim];
    assert(slot.occupied);

    if (slot.dirty) {
        try self.write_page_to_disk_locked(slot.coord, &self.pages[victim]);
        slot.dirty = false;
    }

    self.unlink_hash_locked(victim);
    self.unlink_lru_locked(victim);
    slot.occupied = false;
    self.used -= 1;
    return victim;
}

fn return_free_slot_locked(self: *ChunkPool, idx: u32) void {
    assert(idx < self.slots.len);
    assert(!self.slots[idx].occupied);
    self.slots[idx].next = self.free_head;
    self.free_head = idx;
}

fn insert_slot_locked(self: *ChunkPool, idx: u32, coord: ChunkCoord, dirty: bool) void {
    assert(idx < self.slots.len);
    assert(!self.slots[idx].occupied);
    const b_idx = self.bucket_index(coord);
    self.slots[idx] = .{
        .coord = coord,
        .prev = sentinel,
        .next = self.lru_head,
        .hash_next = self.buckets[b_idx],
        .dirty = dirty,
        .occupied = true,
    };
    self.buckets[b_idx] = idx;
    if (self.lru_head != sentinel) {
        self.slots[self.lru_head].prev = idx;
    } else {
        self.lru_tail = idx;
    }
    self.lru_head = idx;
    self.used += 1;
    assert(self.used <= self.slots.len);
}

fn unlink_hash_locked(self: *ChunkPool, idx: u32) void {
    const b_idx = self.bucket_index(self.slots[idx].coord);
    var cur = self.buckets[b_idx];
    var prev: u32 = sentinel;
    while (cur != sentinel) {
        if (cur == idx) {
            if (prev == sentinel) {
                self.buckets[b_idx] = self.slots[idx].hash_next;
            } else {
                self.slots[prev].hash_next = self.slots[idx].hash_next;
            }
            self.slots[idx].hash_next = sentinel;
            return;
        }
        prev = cur;
        cur = self.slots[cur].hash_next;
    }
    unreachable;
}

fn unlink_lru_locked(self: *ChunkPool, idx: u32) void {
    assert(idx < self.slots.len);
    const slot = &self.slots[idx];
    if (slot.prev != sentinel) {
        self.slots[slot.prev].next = slot.next;
    } else {
        self.lru_head = slot.next;
    }
    if (slot.next != sentinel) {
        self.slots[slot.next].prev = slot.prev;
    } else {
        self.lru_tail = slot.prev;
    }
    slot.prev = sentinel;
    slot.next = sentinel;
}

fn move_to_head_locked(self: *ChunkPool, idx: u32) void {
    assert(idx < self.slots.len);
    assert(self.slots[idx].occupied);
    if (self.lru_head == idx) return;
    self.unlink_lru_locked(idx);
    self.slots[idx].next = self.lru_head;
    if (self.lru_head != sentinel) {
        self.slots[self.lru_head].prev = idx;
    } else {
        self.lru_tail = idx;
    }
    self.lru_head = idx;
}

fn read_page_from_disk_locked(self: *const ChunkPool, coord: ChunkCoord, dst: *Page) !void {
    const offset = self.page_offset(coord);
    const bytes: *[page_blocks]u8 = @ptrCast(dst);
    const n = try self.file.readPositionalAll(self.io, bytes, offset);
    if (n != bytes.len) return error.UnexpectedEof;
}

fn write_page_to_disk_locked(self: *ChunkPool, coord: ChunkCoord, src: *const Page) !void {
    const offset = self.page_offset(coord);
    const bytes: *const [page_blocks]u8 = @ptrCast(src);
    try self.file.writePositionalAll(self.io, bytes, offset);
}
