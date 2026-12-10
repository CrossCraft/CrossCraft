//! Classic finite-world provider supporting fixed in-RAM storage (for servers,
//! tools, and WASM) and LRU chunk-pool streaming backed by an ephemeral swap file.
const std = @import("std");
const assert = std.debug.assert;
const wd = @import("../world_dims.zig");
const b = @import("../blocks.zig");
const ChunkPool = @import("ChunkPool.zig");
const Math = @import("math");

const Block = b.Block;
const WorldDims = wd.WorldDims;
const ChunkCoord = ChunkPool.ChunkCoord;
const Page = ChunkPool.Page;

const log = std.log.scoped(.world);

const ClassicWorldProvider = @This();

const default_name = "world";
const export_buf_max_bytes: usize = 256 * 1024;
const export_io_chunks: usize = 8;

/// Synthetic outer-world pages shared across all out-of-bounds coordinates.
/// Both 64-tall (sea=32, bedrock<=28) and 128-tall (sea=64, bedrock<=60) place
/// water in local Y 13..15 and bedrock in local Y 0..12 of the sea-level chunk.
const border_bedrock_page: Page = @splat(.bedrock);
const border_transition_page: Page = blk: {
    var page: Page = @splat(.bedrock);
    for (13..wd.chunk_size) |ly| {
        const base = ly << (2 * wd.log2_chunk_size);
        @memset(page[base..][0 .. wd.chunk_size * wd.chunk_size], .still_water);
    }
    break :blk page;
};

pub const Storage = union(enum) {
    fixed: []Block,
    streaming: ChunkPool,
};

pub const VerticalBounds = struct {
    min_cy: i32,
    max_cy: i32,
    min_y: i32,
    max_y: i32,
};

pub const WorldMeta = struct {
    seed: u64,
    tick_count: u64,
    /// ClassicWorld metadata; the name is zero-padded after `name_len`.
    name: [64]u8,
    name_len: u8,
    uuid: [16]u8,
    /// Unix milliseconds, or zero for legacy saves without creation metadata.
    time_created: i64,
};

backing_allocator: std.mem.Allocator,
access_lock: std.Io.RwLock,
storage: Storage,
dims: WorldDims,
meta: WorldMeta,
/// Cached spawn block coords packed into a 32-bit atomic (for MIPS32/WASM32
/// compatibility) as `(1 << 30) | bx | (sy << 10) | (bz << 20)` (0 = unset).
cached_spawn: std.atomic.Value(u32),
/// For each (x,z) column, stores Y+1 of the highest light-blocking block.
/// Zero means the column is sunlit; X is the fast axis.
light_map: []u8,
/// Per-chunk non-air and non-opaque block counts, `dims.chunk_count()` long,
/// indexed by `dims.chunk_at`.
chunk_counts: []u16,
chunk_non_opaque: []u16,

pub fn init_fixed_in_place(
    self: *ClassicWorldProvider,
    allocator: std.mem.Allocator,
    geometry: WorldDims,
    new_seed: u64,
) !void {
    assert(geometry.volume() > 0);
    assert(geometry.chunk_count() > 0);
    try self.init_metadata_in_place(allocator, geometry, new_seed);
    errdefer self.free_metadata();

    const blocks = try allocator.alloc(Block, geometry.volume());
    @memset(blocks, .air);
    self.storage = .{ .fixed = blocks };
}

pub fn init_streaming_in_place(
    self: *ClassicWorldProvider,
    allocator: std.mem.Allocator,
    io: std.Io,
    swap_dir: std.Io.Dir,
    swap_name: []const u8,
    geometry: WorldDims,
    new_seed: u64,
    max_pool_pages: usize,
) !void {
    assert(max_pool_pages > 0);
    assert(geometry.chunk_count() > 0);
    try self.init_metadata_in_place(allocator, geometry, new_seed);
    errdefer self.free_metadata();

    const pool_pages = Math.min(max_pool_pages, geometry.chunk_count());
    const pool = try ChunkPool.init(allocator, io, swap_dir, swap_name, geometry, pool_pages);
    self.storage = .{ .streaming = pool };
}

fn init_metadata_in_place(
    self: *ClassicWorldProvider,
    allocator: std.mem.Allocator,
    geometry: WorldDims,
    new_seed: u64,
) !void {
    assert(geometry.length >= wd.min_length);
    assert(geometry.height >= wd.min_height);
    self.* = .{
        .backing_allocator = allocator,
        .access_lock = .init,
        .storage = .{ .fixed = &.{} },
        .dims = geometry,
        .meta = .{
            .seed = new_seed,
            .tick_count = 0,
            .name = @splat(0),
            .name_len = 0,
            .uuid = @splat(0),
            .time_created = 0,
        },
        .cached_spawn = .init(0),
        .light_map = &.{},
        .chunk_counts = &.{},
        .chunk_non_opaque = &.{},
    };

    self.light_map = try allocator.alloc(u8, geometry.length * geometry.depth);
    errdefer allocator.free(self.light_map);

    self.chunk_counts = try allocator.alloc(u16, geometry.chunk_count());
    errdefer allocator.free(self.chunk_counts);

    self.chunk_non_opaque = try allocator.alloc(u16, geometry.chunk_count());
    errdefer allocator.free(self.chunk_non_opaque);

    @memset(self.light_map, 0);
    @memset(self.chunk_counts, 0);
    @memset(self.chunk_non_opaque, @intCast(wd.chunk_volume));

    @memcpy(self.meta.name[0..default_name.len], default_name);
    self.meta.name_len = @intCast(default_name.len);
}

fn free_metadata(self: *ClassicWorldProvider) void {
    assert(self.light_map.len == self.dims.length * self.dims.depth);
    assert(self.chunk_counts.len == self.dims.chunk_count());
    self.backing_allocator.free(self.light_map);
    self.backing_allocator.free(self.chunk_counts);
    self.backing_allocator.free(self.chunk_non_opaque);
}

pub fn deinit(self: *ClassicWorldProvider) void {
    switch (self.storage) {
        .fixed => |blocks| self.backing_allocator.free(blocks),
        .streaming => |*pool| pool.deinit(),
    }
    self.free_metadata();
    self.* = undefined;
}

pub fn memory_usage_bytes(self: *const ClassicWorldProvider) usize {
    const storage_bytes: usize = switch (self.storage) {
        .fixed => |blocks| blocks.len * @sizeOf(Block),
        .streaming => |*pool| pool.memory_usage_bytes(),
    };
    return storage_bytes +
        self.light_map.len * @sizeOf(u8) +
        self.chunk_counts.len * @sizeOf(u16) +
        self.chunk_non_opaque.len * @sizeOf(u16);
}

pub fn stamp_creation_metadata(self: *ClassicWorldProvider, io: std.Io) void {
    const real_ns: i64 = @truncate(std.Io.Clock.Timestamp.now(io, .real).raw.nanoseconds);
    var rng = std.Random.DefaultPrng.init(@bitCast(real_ns));
    std.mem.writeInt(u64, self.meta.uuid[0..8], rng.next(), .little);
    std.mem.writeInt(u64, self.meta.uuid[8..16], rng.next(), .little);
    self.meta.time_created = @divTrunc(real_ns, std.time.ns_per_ms);
}

pub fn lock(self: *ClassicWorldProvider, io: std.Io) void {
    self.access_lock.lockUncancelable(io);
}

pub fn unlock(self: *ClassicWorldProvider, io: std.Io) void {
    self.access_lock.unlock(io);
}

pub fn lock_shared(self: *ClassicWorldProvider, io: std.Io) void {
    self.access_lock.lockSharedUncancelable(io);
}

pub fn unlock_shared(self: *ClassicWorldProvider, io: std.Io) void {
    self.access_lock.unlockShared(io);
}

pub fn in_playable_bounds(self: *const ClassicWorldProvider, x: i32, y: i32, z: i32) bool {
    return x >= 0 and y >= 0 and z >= 0 and
        x < @as(i32, @intCast(self.dims.length)) and
        y < @as(i32, @intCast(self.dims.height)) and
        z < @as(i32, @intCast(self.dims.depth));
}

pub fn vertical_chunk_bounds(self: *const ClassicWorldProvider) VerticalBounds {
    return .{
        .min_cy = 0,
        .max_cy = @intCast(self.dims.chunks_y),
        .min_y = 0,
        .max_y = @intCast(self.dims.height),
    };
}

fn sea_level(self: *const ClassicWorldProvider) i32 {
    return @intCast(self.dims.height >> 1);
}

fn transition_cy(self: *const ClassicWorldProvider) i32 {
    return @intCast(((self.dims.height >> 1) >> wd.log2_chunk_size) - 1);
}

pub fn get_block(self: *ClassicWorldProvider, x: i32, y: i32, z: i32) Block {
    if (y < 0) return .bedrock;
    if (y >= @as(i32, @intCast(self.dims.height))) return .air;
    if (x < 0 or x >= @as(i32, @intCast(self.dims.length)) or
        z < 0 or z >= @as(i32, @intCast(self.dims.depth)))
    {
        const sea = self.sea_level();
        if (y <= sea - 4) return .bedrock;
        if (y < sea) return .still_water;
        return .air;
    }

    const ux: u32 = @intCast(x);
    const uy: u32 = @intCast(y);
    const uz: u32 = @intCast(z);
    switch (self.storage) {
        .fixed => |blocks| return blocks[self.dims.block_index(ux, uy, uz)],
        .streaming => |*pool| {
            pool.lock();
            defer pool.unlock();

            return self.get_block_streaming_locked(pool, ux, uy, uz);
        },
    }
}

fn get_block_streaming_locked(self: *const ClassicWorldProvider, pool: *ChunkPool, x: u32, y: u32, z: u32) Block {
    const ci = self.dims.chunk_index(x, y, z);
    if (self.chunk_counts[ci] == 0) return .air;
    const coord: ChunkCoord = .{
        .cx = @intCast(x >> wd.log2_chunk_size),
        .cy = @intCast(y >> wd.log2_chunk_size),
        .cz = @intCast(z >> wd.log2_chunk_size),
    };
    const page = pool.fetch_locked(coord) catch |err| {
        log.err("chunk fetch ({d},{d},{d}) failed: {}", .{ coord.cx, coord.cy, coord.cz, err });
        return .air;
    };
    const local = ((y & wd.chunk_mask) << (2 * wd.log2_chunk_size)) |
        ((z & wd.chunk_mask) << wd.log2_chunk_size) | (x & wd.chunk_mask);
    return page[local];
}

pub fn is_chunk_all_air(self: *ClassicWorldProvider, cx: i32, cy: i32, cz: i32) bool {
    if (cy < 0) return false;
    if (cy >= @as(i32, @intCast(self.dims.chunks_y))) return true;
    if (cx < 0 or cx >= @as(i32, @intCast(self.dims.chunks_x)) or
        cz < 0 or cz >= @as(i32, @intCast(self.dims.chunks_z)))
    {
        return cy > self.transition_cy();
    }

    const ci = self.dims.chunk_at(@intCast(cx), @intCast(cy), @intCast(cz));
    switch (self.storage) {
        .fixed => return @atomicLoad(u16, &self.chunk_counts[ci], .monotonic) == 0,
        .streaming => |*pool| {
            pool.lock();
            defer pool.unlock();

            return self.chunk_counts[ci] == 0;
        },
    }
}

pub fn is_chunk_all_opaque(self: *ClassicWorldProvider, cx: i32, cy: i32, cz: i32) bool {
    if (cy < 0) return true;
    if (cy >= @as(i32, @intCast(self.dims.chunks_y))) return false;
    if (cx < 0 or cx >= @as(i32, @intCast(self.dims.chunks_x)) or
        cz < 0 or cz >= @as(i32, @intCast(self.dims.chunks_z)))
    {
        return cy < self.transition_cy();
    }

    const ci = self.dims.chunk_at(@intCast(cx), @intCast(cy), @intCast(cz));
    switch (self.storage) {
        .fixed => return @atomicLoad(u16, &self.chunk_non_opaque[ci], .monotonic) == 0,
        .streaming => |*pool| {
            pool.lock();
            defer pool.unlock();

            return self.chunk_non_opaque[ci] == 0;
        },
    }
}

/// Update block storage, chunk counts, and lighting without scheduling physics.
pub fn apply_block(self: *ClassicWorldProvider, x: i32, y: i32, z: i32, block: Block) void {
    assert(self.in_playable_bounds(x, y, z));
    const ux: u32 = @intCast(x);
    const uy: u32 = @intCast(y);
    const uz: u32 = @intCast(z);
    const ci = self.dims.chunk_index(ux, uy, uz);

    switch (self.storage) {
        .fixed => |blocks| {
            const idx = self.dims.block_index(ux, uy, uz);
            const old = blocks[idx];
            blocks[idx] = block;
            self.update_chunk_counts(ci, old, block);
            if (old.light_passes() != block.light_passes()) {
                const col_idx = self.column_index(uz, ux);
                const cur = self.light_map[col_idx];
                assert(cur <= self.dims.height);
                if (!block.light_passes()) {
                    const new_h: u8 = @intCast(uy + 1);
                    if (new_h > cur) @atomicStore(u8, &self.light_map[col_idx], new_h, .monotonic);
                } else if (uy + 1 == cur) {
                    var scan_y: u32 = uy;
                    var found: u8 = 0;
                    while (scan_y > 0) {
                        scan_y -= 1;
                        if (!blocks[self.dims.block_index(ux, scan_y, uz)].light_passes()) {
                            found = @intCast(scan_y + 1);
                            break;
                        }
                    }
                    @atomicStore(u8, &self.light_map[col_idx], found, .monotonic);
                }
            }
        },
        .streaming => |*pool| {
            pool.lock();
            defer pool.unlock();

            const was_all_air = self.chunk_counts[ci] == 0;
            if (was_all_air and block.is_air()) return;
            const coord: ChunkCoord = .{
                .cx = @intCast(ux >> wd.log2_chunk_size),
                .cy = @intCast(uy >> wd.log2_chunk_size),
                .cz = @intCast(uz >> wd.log2_chunk_size),
            };
            const page = pool.fetch_for_write_locked(coord, was_all_air) catch |err| {
                log.err("chunk write fetch ({d},{d},{d}) failed: {}", .{ coord.cx, coord.cy, coord.cz, err });
                return;
            };
            const local = ((uy & wd.chunk_mask) << (2 * wd.log2_chunk_size)) |
                ((uz & wd.chunk_mask) << wd.log2_chunk_size) | (ux & wd.chunk_mask);
            const old = page[local];
            page[local] = block;
            self.update_chunk_counts(ci, old, block);
            if (old.light_passes() != block.light_passes()) {
                const col_idx = self.column_index(uz, ux);
                const cur = self.light_map[col_idx];
                assert(cur <= self.dims.height);
                if (!block.light_passes()) {
                    const new_h: u8 = @intCast(uy + 1);
                    if (new_h > cur) @atomicStore(u8, &self.light_map[col_idx], new_h, .monotonic);
                } else if (uy + 1 == cur) {
                    var scan_y: u32 = uy;
                    var found: u8 = 0;
                    while (scan_y > 0) {
                        scan_y -= 1;
                        const blk = self.get_block_streaming_locked(pool, ux, scan_y, uz);
                        if (!blk.light_passes()) {
                            found = @intCast(scan_y + 1);
                            break;
                        }
                    }
                    @atomicStore(u8, &self.light_map[col_idx], found, .monotonic);
                }
            }
        },
    }
}

fn update_chunk_counts(self: *ClassicWorldProvider, ci: u32, old: Block, block: Block) void {
    if (old.is_air() and !block.is_air()) {
        const cur = self.chunk_counts[ci];
        assert(cur < wd.chunk_volume);
        @atomicStore(u16, &self.chunk_counts[ci], cur + 1, .monotonic);
    } else if (!old.is_air() and block.is_air()) {
        const cur = self.chunk_counts[ci];
        assert(cur > 0);
        @atomicStore(u16, &self.chunk_counts[ci], cur - 1, .monotonic);
    }
    const old_opq = old.is_opaque();
    const new_opq = block.is_opaque();
    if (old_opq and !new_opq) {
        const cur = self.chunk_non_opaque[ci];
        assert(cur < wd.chunk_volume);
        @atomicStore(u16, &self.chunk_non_opaque[ci], cur + 1, .monotonic);
    } else if (!old_opq and new_opq) {
        const cur = self.chunk_non_opaque[ci];
        assert(cur > 0);
        @atomicStore(u16, &self.chunk_non_opaque[ci], cur - 1, .monotonic);
    }
}

fn column_index(self: *const ClassicWorldProvider, z: u32, x: u32) u32 {
    assert(x < self.dims.length);
    assert(z < self.dims.depth);
    return (z << self.dims.log2_length) | x;
}

pub fn light_height(self: *const ClassicWorldProvider, x: i32, z: i32) u8 {
    if (x < 0 or x >= @as(i32, @intCast(self.dims.length)) or
        z < 0 or z >= @as(i32, @intCast(self.dims.depth)))
    {
        return @intCast(self.sea_level());
    }
    return @atomicLoad(u8, &self.light_map[self.column_index(@intCast(z), @intCast(x))], .monotonic);
}

pub fn is_sunlit(self: *const ClassicWorldProvider, x: i32, y: i32, z: i32) bool {
    if (y < 0) return false;
    return y + 1 >= @as(i32, self.light_height(x, z));
}

/// Fill a mesher snapshot (18x18x18 padded blocks and 18x18 light heights)
/// from the 3x3x3 neighborhood of chunk pages. Returns whether the target
/// section is completely opaque.
pub fn gather_section_snapshot(
    self: *ClassicWorldProvider,
    cx: i32,
    cy: i32,
    cz: i32,
    blocks_out: *[18][18][18]Block,
    light_out: *[18][18]u8,
) bool {
    const sea_u8: u8 = @intCast(self.sea_level());
    const x0: i32 = cx * @as(i32, wd.chunk_size) - 1;
    const z0: i32 = cz * @as(i32, wd.chunk_size) - 1;

    switch (self.storage) {
        .streaming => |*pool| {
            pool.lock();
            defer pool.unlock();

            return self.gather_section_locked(pool, cx, cy, cz, x0, z0, sea_u8, blocks_out, light_out);
        },
        .fixed => {
            return self.gather_section_locked(null, cx, cy, cz, x0, z0, sea_u8, blocks_out, light_out);
        },
    }
}

fn gather_section_locked(
    self: *ClassicWorldProvider,
    pool: ?*ChunkPool,
    cx: i32,
    cy: i32,
    cz: i32,
    x0: i32,
    z0: i32,
    sea_u8: u8,
    blocks_out: *[18][18][18]Block,
    light_out: *[18][18]u8,
) bool {
    const trans_cy = self.transition_cy();
    const chunks_x: i32 = @intCast(self.dims.chunks_x);
    const chunks_y: i32 = @intCast(self.dims.chunks_y);
    const chunks_z: i32 = @intCast(self.dims.chunks_z);

    var dy: i32 = -1;
    while (dy <= 1) : (dy += 1) {
        const ncy = cy + dy;
        const dst_y0: usize = if (dy == -1) 0 else if (dy == 0) 1 else 17;
        const src_y0: usize = if (dy == -1) 15 else 0;
        const ny_len: usize = if (dy == 0) 16 else 1;

        var dz: i32 = -1;
        while (dz <= 1) : (dz += 1) {
            const ncz = cz + dz;
            const dst_z0: usize = if (dz == -1) 0 else if (dz == 0) 1 else 17;
            const src_z0: usize = if (dz == -1) 15 else 0;
            const nz_len: usize = if (dz == 0) 16 else 1;

            var dx: i32 = -1;
            while (dx <= 1) : (dx += 1) {
                const ncx = cx + dx;
                const dst_x0: usize = if (dx == -1) 0 else if (dx == 0) 1 else 17;
                const src_x0: usize = if (dx == -1) 15 else 0;
                const nx_len: usize = if (dx == 0) 16 else 1;

                const page: ?*const Page = blk: {
                    if (ncy < 0 or ncy >= chunks_y) break :blk null;
                    if (ncx < 0 or ncx >= chunks_x or ncz < 0 or ncz >= chunks_z) {
                        if (ncy < trans_cy) break :blk &border_bedrock_page;
                        if (ncy == trans_cy) break :blk &border_transition_page;
                        break :blk null;
                    }
                    const ci = self.dims.chunk_at(@intCast(ncx), @intCast(ncy), @intCast(ncz));
                    if (self.chunk_counts[ci] == 0) break :blk null;
                    if (pool) |p| {
                        break :blk p.fetch_locked(.{ .cx = ncx, .cy = ncy, .cz = ncz }) catch |err| {
                            log.err("snapshot fetch ({d},{d},{d}) failed: {}", .{ ncx, ncy, ncz, err });
                            break :blk null;
                        };
                    } else {
                        const base = @as(usize, ci) * wd.chunk_volume;
                        break :blk @ptrCast(self.storage.fixed[base..][0..wd.chunk_volume]);
                    }
                };

                for (0..ny_len) |iy| {
                    for (0..nz_len) |iz| {
                        const dst_slice = blocks_out[dst_y0 + iy][dst_z0 + iz][dst_x0..][0..nx_len];
                        if (page) |p| {
                            const src_off = ((src_y0 + iy) << (2 * wd.log2_chunk_size)) |
                                ((src_z0 + iz) << wd.log2_chunk_size) | src_x0;
                            @memcpy(dst_slice, p[src_off..][0..nx_len]);
                        } else {
                            @memset(dst_slice, .air);
                        }
                    }
                }
            }
        }
    }

    for (0..18) |bz| {
        const z = z0 + @as(i32, @intCast(bz));
        const z_in = z >= 0 and z < @as(i32, @intCast(self.dims.depth));
        for (0..18) |bx| {
            const x = x0 + @as(i32, @intCast(bx));
            if (z_in and x >= 0 and x < @as(i32, @intCast(self.dims.length))) {
                light_out[bz][bx] = self.light_map[self.column_index(@intCast(z), @intCast(x))];
            } else {
                light_out[bz][bx] = sea_u8;
            }
        }
    }

    if (cy < 0) return true;
    if (cy >= chunks_y) return false;
    if (cx < 0 or cx >= chunks_x or cz < 0 or cz >= chunks_z) {
        return cy < trans_cy;
    }
    return self.chunk_non_opaque[self.dims.chunk_at(@intCast(cx), @intCast(cy), @intCast(cz))] == 0;
}

pub fn compute_derived_fixed(self: *ClassicWorldProvider) void {
    const blocks = self.storage.fixed;
    assert(blocks.len == self.dims.volume());
    assert(self.chunk_counts.len == self.dims.chunk_count());
    assert(self.chunk_non_opaque.len == self.chunk_counts.len);
    for (0..self.chunk_counts.len) |ci| {
        const base = ci * wd.chunk_volume;
        var non_air: u16 = 0;
        var non_opq: u16 = 0;
        for (blocks[base..][0..wd.chunk_volume]) |blk| {
            if (!blk.is_air()) non_air += 1;
            if (!blk.is_opaque()) non_opq += 1;
        }
        self.chunk_counts[ci] = non_air;
        self.chunk_non_opaque[ci] = non_opq;
    }
    for (0..self.dims.depth) |z| {
        for (0..self.dims.length) |x| {
            var y: u32 = self.dims.height;
            var h: u8 = 0;
            while (y > 0) {
                y -= 1;
                if (!blocks[self.dims.block_index(@intCast(x), y, @intCast(z))].light_passes()) {
                    h = @intCast(y + 1);
                    break;
                }
            }
            self.light_map[self.column_index(@intCast(z), @intCast(x))] = h;
        }
    }
    self.cached_spawn.store(0, .release);
}

/// Stream YZX wire-order blocks into storage, computing chunk counts and light map.
pub fn import_yzx(self: *ClassicWorldProvider, scratch: std.mem.Allocator, reader: *std.Io.Reader) !void {
    switch (self.storage) {
        .fixed => |blocks| {
            assert(blocks.len == self.dims.volume());
            for (0..self.dims.height) |yi| {
                for (0..self.dims.depth) |zi| {
                    for (0..self.dims.chunks_x) |cxi| {
                        const base = self.dims.block_index(
                            @intCast(cxi * wd.chunk_size),
                            @intCast(yi),
                            @intCast(zi),
                        );
                        const slice: *[wd.chunk_size]u8 = @ptrCast(blocks[base..][0..wd.chunk_size]);
                        try reader.readSliceAll(slice);
                    }
                }
            }
            self.compute_derived_fixed();
        },
        .streaming => |*pool| {
            const chunks_per_slab: usize = @as(usize, self.dims.chunks_x) * self.dims.chunks_z;
            const slab = try scratch.alloc(Page, chunks_per_slab);
            defer scratch.free(slab);

            @memset(self.light_map, 0);
            @memset(self.chunk_counts, 0);
            @memset(self.chunk_non_opaque, @intCast(wd.chunk_volume));
            self.cached_spawn.store(0, .release);

            pool.lock();
            defer pool.unlock();

            pool.reset_slots_locked();

            const slab_bytes = chunks_per_slab * @sizeOf(Page);
            for (0..self.dims.chunks_y) |cy| {
                for (0..wd.chunk_size) |ly| {
                    const y: u32 = @intCast(cy * wd.chunk_size + ly);
                    const light_h: u8 = @intCast(y + 1);
                    for (0..self.dims.depth) |z| {
                        const cz = z >> wd.log2_chunk_size;
                        const lz = z & wd.chunk_mask;
                        const col_row_base = @as(u32, @intCast(z)) << self.dims.log2_length;
                        for (0..self.dims.chunks_x) |cx| {
                            const slab_ci = (cz << self.dims.shift_cz) | cx;
                            const row_off = (ly << (2 * wd.log2_chunk_size)) | (lz << wd.log2_chunk_size);
                            const row_blocks = slab[slab_ci][row_off..][0..wd.chunk_size];
                            const row_bytes: *[wd.chunk_size]u8 = @ptrCast(row_blocks);
                            try reader.readSliceAll(row_bytes);

                            const x_base: u32 = @intCast(cx * wd.chunk_size);
                            for (row_blocks, 0..) |blk, lx| {
                                if (!blk.light_passes()) {
                                    self.light_map[col_row_base | (x_base + @as(u32, @intCast(lx)))] = light_h;
                                }
                            }
                        }
                    }
                }

                for (0..chunks_per_slab) |slab_ci| {
                    const ci = (@as(usize, cy) << self.dims.shift_cy) | slab_ci;
                    var non_air: u16 = 0;
                    var non_opq: u16 = 0;
                    for (slab[slab_ci]) |blk| {
                        if (!blk.is_air()) non_air += 1;
                        if (!blk.is_opaque()) non_opq += 1;
                    }
                    self.chunk_counts[ci] = non_air;
                    self.chunk_non_opaque[ci] = non_opq;
                }

                const raw_slab = std.mem.sliceAsBytes(slab);
                try pool.write_disk_range_locked(@as(u64, cy) * slab_bytes, raw_slab);
            }
        },
    }
}

pub fn release_fixed_blocks(self: *ClassicWorldProvider) void {
    assert(self.storage == .fixed);
    if (self.storage.fixed.len > 0) {
        self.backing_allocator.free(self.storage.fixed);
        self.storage = .{ .fixed = &.{} };
    }
}

/// Remap a YZX buffer allocated from `backing_allocator` in place to chunk-aware
/// layout and adopt it as fixed storage, avoiding a second full-world allocation.
pub fn adopt_fixed_yzx(self: *ClassicWorldProvider, scratch: std.mem.Allocator, blocks_yzx: []u8) !void {
    assert(self.storage == .fixed);
    assert(self.storage.fixed.len == 0);
    assert(blocks_yzx.len == self.dims.volume());
    assert(blocks_yzx.len % wd.chunk_size == 0);

    const rows = blocks_yzx.len / wd.chunk_size;
    const visited = try scratch.alloc(u8, (rows + 7) / 8);
    defer scratch.free(visited);

    @memset(visited, 0);

    var lookaside: [2 * wd.chunk_size]u8 = undefined;
    const rows_per_slab_shift = self.dims.shift_slab;
    const rows_per_chunk = wd.chunk_size * wd.chunk_size;

    var start: usize = 0;
    while (start < rows) : (start += 1) {
        if (((visited[start / 8] >> @intCast(start % 8)) & 1) != 0) continue;
        @memcpy(lookaside[0..wd.chunk_size], blocks_yzx[start * wd.chunk_size ..][0..wd.chunk_size]);
        var j = start;
        while (true) {
            const k = blk: {
                const y = j >> rows_per_slab_shift;
                const rem = j & ((@as(usize, 1) << rows_per_slab_shift) - 1);
                const z = rem >> self.dims.shift_cz;
                const cx = rem & (self.dims.chunks_x - 1);
                const chunk = self.dims.chunk_index(
                    @intCast(cx * wd.chunk_size),
                    @intCast(y),
                    @intCast(z),
                );
                const within = (y & wd.chunk_mask) * wd.chunk_size + (z & wd.chunk_mask);
                break :blk chunk * rows_per_chunk + within;
            };
            assert(k < rows);
            if (k == start) {
                @memcpy(blocks_yzx[k * wd.chunk_size ..][0..wd.chunk_size], lookaside[0..wd.chunk_size]);
                visited[k / 8] |= @as(u8, 1) << @intCast(k % 8);
                break;
            }
            assert(((visited[k / 8] >> @intCast(k % 8)) & 1) == 0);
            @memcpy(lookaside[wd.chunk_size .. 2 * wd.chunk_size], blocks_yzx[k * wd.chunk_size ..][0..wd.chunk_size]);
            @memcpy(blocks_yzx[k * wd.chunk_size ..][0..wd.chunk_size], lookaside[0..wd.chunk_size]);
            @memcpy(lookaside[0..wd.chunk_size], lookaside[wd.chunk_size .. 2 * wd.chunk_size]);
            visited[k / 8] |= @as(u8, 1) << @intCast(k % 8);
            j = k;
        }
    }

    self.storage = .{ .fixed = @ptrCast(blocks_yzx) };
    self.compute_derived_fixed();
}

/// Adopt or stream a full YZX worldgen buffer into storage. Caller frees `blocks_yzx`
/// unless `adopt_fixed_yzx` is used in fixed mode.
pub fn import_yzx_slice(self: *ClassicWorldProvider, scratch: std.mem.Allocator, blocks_yzx: []u8) !void {
    assert(blocks_yzx.len == self.dims.volume());
    switch (self.storage) {
        .fixed => |dst| {
            assert(dst.len == blocks_yzx.len);
            const y_stride: usize = @as(usize, self.dims.length) * self.dims.depth;
            for (0..self.dims.chunks_y) |cy| {
                for (0..self.dims.chunks_z) |cz| {
                    for (0..self.dims.chunks_x) |cx| {
                        const ci = self.dims.chunk_at(@intCast(cx), @intCast(cy), @intCast(cz));
                        const dst_page = dst[@as(usize, ci) * wd.chunk_volume ..][0..wd.chunk_volume];
                        for (0..wd.chunk_size) |ly| {
                            const y = cy * wd.chunk_size + ly;
                            for (0..wd.chunk_size) |lz| {
                                const z = cz * wd.chunk_size + lz;
                                const src_off = y * y_stride + z * self.dims.length + cx * wd.chunk_size;
                                const dst_off = (ly << (2 * wd.log2_chunk_size)) | (lz << wd.log2_chunk_size);
                                const dst_bytes: *[wd.chunk_size]u8 = @ptrCast(dst_page[dst_off..][0..wd.chunk_size]);
                                @memcpy(dst_bytes, blocks_yzx[src_off..][0..wd.chunk_size]);
                            }
                        }
                    }
                }
            }
            self.compute_derived_fixed();
        },
        .streaming => |*pool| {
            const batch_pages = try scratch.alloc(Page, export_io_chunks);
            defer scratch.free(batch_pages);

            @memset(self.light_map, 0);
            @memset(self.chunk_counts, 0);
            @memset(self.chunk_non_opaque, @intCast(wd.chunk_volume));
            self.cached_spawn.store(0, .release);

            pool.lock();
            defer pool.unlock();

            pool.reset_slots_locked();

            const y_stride: usize = @as(usize, self.dims.length) * self.dims.depth;
            var batch_start_ci: usize = 0;
            var batch_len: usize = 0;

            for (0..self.dims.chunks_y) |cy| {
                for (0..self.dims.chunks_z) |cz| {
                    for (0..self.dims.chunks_x) |cx| {
                        const ci: usize = self.dims.chunk_at(@intCast(cx), @intCast(cy), @intCast(cz));
                        if (batch_len == 0) batch_start_ci = ci;
                        assert(ci == batch_start_ci + batch_len);
                        const page = &batch_pages[batch_len];
                        var non_air: u16 = 0;
                        var non_opq: u16 = 0;

                        for (0..wd.chunk_size) |ly| {
                            const y = cy * wd.chunk_size + ly;
                            const light_h: u8 = @intCast(y + 1);
                            for (0..wd.chunk_size) |lz| {
                                const z = cz * wd.chunk_size + lz;
                                const src_off = y * y_stride + z * self.dims.length + cx * wd.chunk_size;
                                const dst_off = (ly << (2 * wd.log2_chunk_size)) | (lz << wd.log2_chunk_size);
                                const dst_slice = page[dst_off..][0..wd.chunk_size];
                                const dst_bytes: *[wd.chunk_size]u8 = @ptrCast(dst_slice);
                                @memcpy(dst_bytes, blocks_yzx[src_off..][0..wd.chunk_size]);

                                const col_row_base = @as(u32, @intCast(z)) << self.dims.log2_length;
                                const x_base: u32 = @intCast(cx * wd.chunk_size);
                                for (dst_slice, 0..) |blk, lx| {
                                    if (!blk.is_air()) non_air += 1;
                                    if (!blk.is_opaque()) non_opq += 1;
                                    if (!blk.light_passes()) {
                                        self.light_map[col_row_base | (x_base + @as(u32, @intCast(lx)))] = light_h;
                                    }
                                }
                            }
                        }

                        self.chunk_counts[ci] = non_air;
                        self.chunk_non_opaque[ci] = non_opq;
                        batch_len += 1;

                        if (batch_len == export_io_chunks) {
                            try pool.write_disk_range_locked(
                                @as(u64, batch_start_ci) * @sizeOf(Page),
                                std.mem.sliceAsBytes(batch_pages[0..batch_len]),
                            );
                            batch_len = 0;
                        }
                    }
                }
            }
            if (batch_len > 0) {
                try pool.write_disk_range_locked(
                    @as(u64, batch_start_ci) * @sizeOf(Page),
                    std.mem.sliceAsBytes(batch_pages[0..batch_len]),
                );
            }
        },
    }
}

/// Stream a race-free progressive capture in YZX order.
pub fn write_blocks_yzx(self: *ClassicWorldProvider, io: std.Io, writer: *std.Io.Writer) !void {
    switch (self.storage) {
        .fixed => |blocks| {
            var band_storage: [wd.max_length * wd.chunk_size]u8 = undefined;
            const band = band_storage[0..self.dims.band_len()];

            for (0..self.dims.height) |y| {
                var z: u32 = 0;
                while (z < self.dims.depth) : (z += wd.chunk_size) {
                    self.lock_shared(io);
                    var offset: usize = 0;
                    for (0..wd.chunk_size) |z_offset| {
                        const row_z: u32 = z + @as(u32, @intCast(z_offset));
                        for (0..self.dims.chunks_x) |chunk_x| {
                            const base = self.dims.block_index(
                                @intCast(chunk_x * wd.chunk_size),
                                @intCast(y),
                                row_z,
                            );
                            const row: *const [wd.chunk_size]u8 = @ptrCast(blocks[base..][0..wd.chunk_size]);
                            @memcpy(band[offset..][0..wd.chunk_size], row);
                            offset += wd.chunk_size;
                        }
                    }
                    self.unlock_shared(io);
                    try writer.writeAll(band);
                }
            }
        },
        .streaming => |*pool| {
            const layer_bytes: usize = @as(usize, self.dims.length) * self.dims.depth;
            assert(layer_bytes > 0 and layer_bytes <= export_buf_max_bytes);
            const want_layers: usize = Math.min(wd.chunk_size, export_buf_max_bytes / layer_bytes);
            assert(want_layers >= 1 and wd.chunk_size % want_layers == 0);

            // Multi-layer exports batch several Y-slices per swap read; 512x512
            // (want_layers == 1) and OOM fallback stream one Z-band at a time
            // from the stack with zero heap allocations.
            const maybe_layer_buf: ?[]u8 = if (want_layers > 1)
                self.backing_allocator.alloc(u8, want_layers * layer_bytes) catch null
            else
                null;

            if (maybe_layer_buf) |layer_buf| {
                defer self.backing_allocator.free(layer_buf);

                const slice_bytes = want_layers * (wd.chunk_size * wd.chunk_size);
                var slice_buf: [wd.chunk_volume]u8 = undefined;

                for (0..self.dims.chunks_y) |cy| {
                    var ly_start: usize = 0;
                    while (ly_start < wd.chunk_size) : (ly_start += want_layers) {
                        @memset(layer_buf, 0);
                        const page_slice_off: usize = ly_start << (2 * wd.log2_chunk_size);

                        for (0..self.dims.chunks_z) |cz| {
                            for (0..self.dims.chunks_x) |cx| {
                                const ci: usize = self.dims.chunk_at(@intCast(cx), @intCast(cy), @intCast(cz));
                                const has_data = blk: {
                                    self.lock_shared(io);
                                    defer self.unlock_shared(io);

                                    pool.lock();
                                    defer pool.unlock();

                                    if (self.chunk_counts[ci] == 0) break :blk false;
                                    if (pool.peek_locked(.{
                                        .cx = @intCast(cx),
                                        .cy = @intCast(cy),
                                        .cz = @intCast(cz),
                                    })) |page| {
                                        @memcpy(
                                            slice_buf[0..slice_bytes],
                                            std.mem.sliceAsBytes(page[page_slice_off..][0..slice_bytes]),
                                        );
                                    } else {
                                        try pool.read_disk_range_locked(
                                            @as(u64, ci) * @sizeOf(Page) + @as(u64, page_slice_off),
                                            slice_buf[0..slice_bytes],
                                        );
                                    }
                                    break :blk true;
                                };

                                if (!has_data) continue;
                                for (0..want_layers) |ly_off| {
                                    for (0..wd.chunk_size) |lz| {
                                        const z = cz * wd.chunk_size + lz;
                                        const dst_off = ly_off * layer_bytes + z * self.dims.length + cx * wd.chunk_size;
                                        const src_off = (ly_off << (2 * wd.log2_chunk_size)) | (lz << wd.log2_chunk_size);
                                        @memcpy(layer_buf[dst_off..][0..wd.chunk_size], slice_buf[src_off..][0..wd.chunk_size]);
                                    }
                                }
                            }
                        }

                        try writer.writeAll(layer_buf);
                    }
                }
            } else {
                var band_storage: [wd.max_length * wd.chunk_size]u8 = undefined;
                const band = band_storage[0..self.dims.band_len()];
                var row_slice: [wd.chunk_size * wd.chunk_size]u8 = undefined;

                for (0..self.dims.chunks_y) |cy| {
                    for (0..wd.chunk_size) |ly| {
                        const page_slice_off: usize = ly << (2 * wd.log2_chunk_size);
                        for (0..self.dims.chunks_z) |cz| {
                            @memset(band, 0);
                            for (0..self.dims.chunks_x) |cx| {
                                const ci: usize = self.dims.chunk_at(@intCast(cx), @intCast(cy), @intCast(cz));
                                const has_data = blk: {
                                    self.lock_shared(io);
                                    defer self.unlock_shared(io);

                                    pool.lock();
                                    defer pool.unlock();

                                    if (self.chunk_counts[ci] == 0) break :blk false;
                                    if (pool.peek_locked(.{
                                        .cx = @intCast(cx),
                                        .cy = @intCast(cy),
                                        .cz = @intCast(cz),
                                    })) |page| {
                                        @memcpy(
                                            &row_slice,
                                            std.mem.sliceAsBytes(page[page_slice_off..][0..row_slice.len]),
                                        );
                                    } else {
                                        try pool.read_disk_range_locked(
                                            @as(u64, ci) * @sizeOf(Page) + @as(u64, page_slice_off),
                                            &row_slice,
                                        );
                                    }
                                    break :blk true;
                                };

                                if (!has_data) continue;
                                for (0..wd.chunk_size) |lz| {
                                    const dst_off = lz * self.dims.length + cx * wd.chunk_size;
                                    const src_off = lz << wd.log2_chunk_size;
                                    @memcpy(band[dst_off..][0..wd.chunk_size], row_slice[src_off..][0..wd.chunk_size]);
                                }
                            }
                            try writer.writeAll(band);
                        }
                    }
                }
            }
        },
    }
}

pub fn find_spawn(self: *ClassicWorldProvider, io: std.Io) [3]u16 {
    const spawn_seed: u64 = @truncate(@as(u96, @bitCast(std.Io.Clock.Timestamp.now(io, .boot).raw.nanoseconds)));
    var spawn_rng = std.Random.DefaultPrng.init(spawn_seed);
    for (0..10) |attempt| {
        const bx: i32 = @intCast(spawn_rng.next() % self.dims.length);
        const bz: i32 = @intCast(spawn_rng.next() % self.dims.depth);
        if (self.find_column_spawn(bx, bz, attempt < 9)) |pos| return pos;
    }
    const cx: i32 = @intCast(self.dims.length / 2);
    const cz: i32 = @intCast(self.dims.depth / 2);
    if (self.find_column_spawn(cx, cz, false)) |pos| return pos;
    return .{
        @intCast(@as(u32, @intCast(cx)) * 32 + 16),
        @as(u16, 32 + 51),
        @intCast(@as(u32, @intCast(cz)) * 32 + 16),
    };
}

pub fn save_spawn(self: *ClassicWorldProvider, io: std.Io) [3]u16 {
    const packed_val = self.cached_spawn.load(.acquire);
    if (packed_val != 0) {
        const bx: u32 = packed_val & 0x3FF;
        const sy: u32 = (packed_val >> 10) & 0x3FF;
        const bz: u32 = (packed_val >> 20) & 0x3FF;
        return .{
            @intCast(bx * 32 + 16),
            @intCast(sy * 32 + 51),
            @intCast(bz * 32 + 16),
        };
    }
    const pos = self.find_spawn(io);
    const bx: u32 = pos[0] >> 5;
    const sy: u32 = (pos[1] - 51) >> 5;
    const bz: u32 = pos[2] >> 5;
    assert(bx < 1024 and sy < 1024 and bz < 1024);
    assert(pos[0] == bx * 32 + 16 and pos[1] == sy * 32 + 51 and pos[2] == bz * 32 + 16);
    const encoded: u32 = (@as(u32, 1) << 30) | bx | (sy << 10) | (bz << 20);
    self.cached_spawn.store(encoded, .release);
    return pos;
}

fn find_column_spawn(self: *ClassicWorldProvider, bx: i32, bz: i32, reject_fluid: bool) ?[3]u16 {
    var by: i32 = @intCast(self.dims.height - 1);
    while (by > 0) : (by -= 1) {
        const blk = self.get_block(bx, by, bz);
        if (!blk.is_air() and !blk.is_fluid()) {
            const above: Block = if (by + 1 < @as(i32, @intCast(self.dims.height)))
                self.get_block(bx, by + 1, bz)
            else
                .air;
            if (reject_fluid and above.is_fluid()) return null;
            return .{
                @intCast(@as(u32, @intCast(bx)) * 32 + 16),
                @intCast(@as(u32, @intCast(by + 1)) * 32 + 51),
                @intCast(@as(u32, @intCast(bz)) * 32 + 16),
            };
        }
    }
    return null;
}
