//! WorldProvider abstraction decoupling block/chunk queries, meshing, physics,
//! and persistence from underlying storage (fixed Classic, streaming LRU Classic,
//! and future infinite worlds).
const std = @import("std");
const wd = @import("../world_dims.zig");
const b = @import("../blocks.zig");
pub const ChunkPool = @import("ChunkPool.zig");
pub const ClassicWorldProvider = @import("ClassicWorldProvider.zig");

const Block = b.Block;
const WorldDims = wd.WorldDims;

pub const VerticalBounds = ClassicWorldProvider.VerticalBounds;
pub const WorldMeta = ClassicWorldProvider.WorldMeta;

pub const WorldProvider = union(enum) {
    classic: ClassicWorldProvider,

    pub fn init_fixed_in_place(
        self: *WorldProvider,
        alloc: std.mem.Allocator,
        geometry: WorldDims,
        new_seed: u64,
    ) !void {
        self.* = .{ .classic = undefined };
        try self.classic.init_fixed_in_place(alloc, geometry, new_seed);
    }

    pub fn init_streaming_in_place(
        self: *WorldProvider,
        alloc: std.mem.Allocator,
        io: std.Io,
        swap_dir: std.Io.Dir,
        swap_name: []const u8,
        geometry: WorldDims,
        new_seed: u64,
        max_pool_pages: usize,
    ) !void {
        self.* = .{ .classic = undefined };
        try self.classic.init_streaming_in_place(
            alloc,
            io,
            swap_dir,
            swap_name,
            geometry,
            new_seed,
            max_pool_pages,
        );
    }

    pub fn deinit(self: *WorldProvider) void {
        switch (self.*) {
            inline else => |*arm| arm.deinit(),
        }
        self.* = undefined;
    }

    pub fn allocator(self: *const WorldProvider) std.mem.Allocator {
        return switch (self.*) {
            inline else => |*arm| arm.backing_allocator,
        };
    }

    pub fn dims(self: *const WorldProvider) WorldDims {
        return switch (self.*) {
            inline else => |*arm| arm.dims,
        };
    }

    pub fn meta(self: *WorldProvider) *WorldMeta {
        return switch (self.*) {
            inline else => |*arm| &arm.meta,
        };
    }

    pub fn meta_const(self: *const WorldProvider) *const WorldMeta {
        return switch (self.*) {
            inline else => |*arm| &arm.meta,
        };
    }

    pub fn memory_usage_bytes(self: *const WorldProvider) usize {
        return switch (self.*) {
            inline else => |*arm| arm.memory_usage_bytes(),
        };
    }

    pub fn lock(self: *WorldProvider, io: std.Io) void {
        switch (self.*) {
            inline else => |*arm| arm.lock(io),
        }
    }

    pub fn unlock(self: *WorldProvider, io: std.Io) void {
        switch (self.*) {
            inline else => |*arm| arm.unlock(io),
        }
    }

    pub fn lock_shared(self: *WorldProvider, io: std.Io) void {
        switch (self.*) {
            inline else => |*arm| arm.lock_shared(io),
        }
    }

    pub fn unlock_shared(self: *WorldProvider, io: std.Io) void {
        switch (self.*) {
            inline else => |*arm| arm.unlock_shared(io),
        }
    }

    pub fn in_playable_bounds(self: *const WorldProvider, x: i32, y: i32, z: i32) bool {
        return switch (self.*) {
            inline else => |*arm| arm.in_playable_bounds(x, y, z),
        };
    }

    pub fn vertical_chunk_bounds(self: *const WorldProvider) VerticalBounds {
        return switch (self.*) {
            inline else => |*arm| arm.vertical_chunk_bounds(),
        };
    }

    pub fn get_block(self: *WorldProvider, x: i32, y: i32, z: i32) Block {
        return switch (self.*) {
            inline else => |*arm| arm.get_block(x, y, z),
        };
    }

    pub fn apply_block(self: *WorldProvider, x: i32, y: i32, z: i32, block: Block) void {
        switch (self.*) {
            inline else => |*arm| arm.apply_block(x, y, z, block),
        }
    }

    pub fn is_chunk_all_air(self: *WorldProvider, cx: i32, cy: i32, cz: i32) bool {
        return switch (self.*) {
            inline else => |*arm| arm.is_chunk_all_air(cx, cy, cz),
        };
    }

    pub fn is_chunk_all_opaque(self: *WorldProvider, cx: i32, cy: i32, cz: i32) bool {
        return switch (self.*) {
            inline else => |*arm| arm.is_chunk_all_opaque(cx, cy, cz),
        };
    }

    pub fn light_height(self: *const WorldProvider, x: i32, z: i32) u8 {
        return switch (self.*) {
            inline else => |*arm| arm.light_height(x, z),
        };
    }

    pub fn is_sunlit(self: *const WorldProvider, x: i32, y: i32, z: i32) bool {
        return switch (self.*) {
            inline else => |*arm| arm.is_sunlit(x, y, z),
        };
    }

    pub fn gather_section_snapshot(
        self: *WorldProvider,
        cx: i32,
        cy: i32,
        cz: i32,
        blocks_out: *[18][18][18]Block,
        light_out: *[18][18]u8,
    ) bool {
        return switch (self.*) {
            inline else => |*arm| arm.gather_section_snapshot(cx, cy, cz, blocks_out, light_out),
        };
    }

    pub fn import_yzx(self: *WorldProvider, scratch: std.mem.Allocator, reader: *std.Io.Reader) !void {
        switch (self.*) {
            inline else => |*arm| try arm.import_yzx(scratch, reader),
        }
    }

    pub fn import_yzx_slice(self: *WorldProvider, scratch: std.mem.Allocator, blocks_yzx: []u8) !void {
        switch (self.*) {
            inline else => |*arm| try arm.import_yzx_slice(scratch, blocks_yzx),
        }
    }

    pub fn release_fixed_blocks(self: *WorldProvider) void {
        switch (self.*) {
            inline else => |*arm| arm.release_fixed_blocks(),
        }
    }

    pub fn adopt_fixed_yzx(self: *WorldProvider, scratch: std.mem.Allocator, blocks_yzx: []u8) !void {
        switch (self.*) {
            inline else => |*arm| try arm.adopt_fixed_yzx(scratch, blocks_yzx),
        }
    }

    pub fn write_blocks_yzx(self: *WorldProvider, io: std.Io, writer: *std.Io.Writer) !void {
        switch (self.*) {
            inline else => |*arm| try arm.write_blocks_yzx(io, writer),
        }
    }

    pub fn find_spawn(self: *WorldProvider, io: std.Io) [3]u16 {
        return switch (self.*) {
            inline else => |*arm| arm.find_spawn(io),
        };
    }

    pub fn save_spawn(self: *WorldProvider, io: std.Io) [3]u16 {
        return switch (self.*) {
            inline else => |*arm| arm.save_spawn(io),
        };
    }

    pub fn stamp_creation_metadata(self: *WorldProvider, io: std.Io) void {
        switch (self.*) {
            inline else => |*arm| arm.stamp_creation_metadata(io),
        }
    }
};
