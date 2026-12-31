// Process-wide state shared by standalone, embedded, and multiplayer worlds.
// Local worlds use `init`; network clients populate `provider` after `init_empty`.
// Both paths finish through `finalize_loaded`.

const std = @import("std");
const assert = std.debug.assert;
const worldgen = @import("worldgen");
const wd = @import("world_dims.zig");
const blocks = @import("blocks.zig");

const provider_mod = @import("world/WorldProvider.zig");
pub const WorldProvider = provider_mod.WorldProvider;
pub const ChunkPool = provider_mod.ChunkPool;
pub const WorldDims = wd.WorldDims;
pub const WorldSimulation = @import("world/WorldSimulation.zig");
pub const WorldSaver = @import("world/WorldSaver.zig");
const SaveName = @import("world/SaveName.zig");
pub const DumpName = SaveName.Dump;
pub const CreateName = SaveName.Create;
const fmt_mod = @import("world/SaveFormat.zig");
const Math = @import("math");
pub const SaveFormat = fmt_mod.SaveFormat;
pub const GameMode = @import("game_mode.zig").GameMode;
pub const SurvivalState = @import("game_mode.zig").SurvivalState;
const BlockChangeSink = WorldSimulation.BlockChangeSink;

const Block = blocks.Block;
const log = std.log.scoped(.world);

pub const StorageMode = union(enum) {
    fixed,
    streaming: struct {
        swap_dir: std.Io.Dir,
        swap_name: []const u8,
        max_pool_pages: usize,
    },
};

pub const LoadStatus = union(enum) {
    loading,
    generating: worldgen.generation_phase,
    downloading: u8,
    complete,
};

const load_status_loading: u16 = 0;
const load_status_complete: u16 = 1;
const load_status_generating_base: u16 = 16;
const load_status_downloading_base: u16 = 128;

pub const default_format: SaveFormat = .{ .classic_cw = .{} };

pub var provider: WorldProvider = undefined;
/// True between init_empty and deinit; guards host spawn recovery reads.
pub var active: bool = false;
var sim: ?WorldSimulation = null;
pub var saver: WorldSaver = undefined;
var load_status_atomic: std.atomic.Value(u16) = .init(load_status_loading);

pub fn lock_world() void {
    provider.lock(saver.io);
}

pub fn unlock_world() void {
    provider.unlock(saver.io);
}

pub fn lock_world_shared() void {
    provider.lock_shared(saver.io);
}

pub fn unlock_world_shared() void {
    provider.unlock_shared(saver.io);
}

pub fn get_load_status() LoadStatus {
    const encoded = load_status_atomic.load(.acquire);
    if (encoded == load_status_complete) return .complete;
    if (encoded >= load_status_downloading_base) {
        return .{ .downloading = @intCast(Math.min(encoded - load_status_downloading_base, 100)) };
    }
    if (encoded >= load_status_generating_base) {
        const max_phase: u16 = @backingInt(worldgen.generation_phase.plants);
        return .{ .generating = @fromBackingInt(@intCast(Math.min(encoded - load_status_generating_base, max_phase))) };
    }
    return .loading;
}

pub fn set_load_status(status: LoadStatus) void {
    const encoded: u16 = switch (status) {
        .loading => load_status_loading,
        .complete => load_status_complete,
        .generating => |phase| load_status_generating_base + @as(u16, @backingInt(phase)),
        .downloading => |pct| load_status_downloading_base + @as(u16, pct),
    };
    load_status_atomic.store(encoded, .release);
}

fn set_generation_phase(phase: worldgen.generation_phase) void {
    set_load_status(.{ .generating = phase });
    // Cooperative schedulers would otherwise never present a phase frame before generation ends.
    saver.io.sleep(.fromMilliseconds(1), .real) catch {};
}

/// Allocate empty world state. Multiplayer callers leave saving disabled.
pub fn init_empty(
    allocator: std.mem.Allocator,
    io: std.Io,
    save_dir: std.Io.Dir,
    save_file_name: []const u8,
    geometry: WorldDims,
    seed: u64,
    format: SaveFormat,
    storage_mode: StorageMode,
) !void {
    assert(sim == null);
    switch (storage_mode) {
        .fixed => try provider.init_fixed_in_place(allocator, geometry, seed),
        .streaming => |s| try provider.init_streaming_in_place(
            allocator,
            io,
            s.swap_dir,
            s.swap_name,
            geometry,
            seed,
            s.max_pool_pages,
        ),
    }
    saver = WorldSaver.init(io, save_dir, save_file_name, format);
    set_load_status(.loading);
    active = true;
}

/// Install the simulation that owns authoritative edits and gravity. Local
/// worlds do this during `init`; tests of ordered gameplay edits use it
/// directly, while client-side empty worlds stay simulation-free.
pub fn install_local_simulation(allocator: std.mem.Allocator, seed: u64) !void {
    assert(sim == null);
    sim = try WorldSimulation.init(allocator, seed);
    saver.owned_locally = true;
}

/// Load a local world or generate and save it when no valid save exists.
pub fn init(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    io: std.Io,
    save_dir: std.Io.Dir,
    save_file_name: []const u8,
    geometry: WorldDims,
    max_load_volume: usize,
    max_gen_volume: usize,
    seed: u64,
    format: SaveFormat,
    initial_game_mode: GameMode,
    storage_mode: StorageMode,
) !void {
    assert(max_load_volume >= wd.from_presets(.tiny, .normal).volume());
    assert(max_gen_volume >= wd.from_presets(.tiny, .normal).volume());
    // Saved geometry wins; configuration shapes only new worlds.
    const sniffed = SaveFormat.sniff_dims(io, save_dir, save_file_name, scratch);
    const load_geometry = sniffed orelse geometry;
    if (sniffed) |s| {
        if (s.length != geometry.length or s.height != geometry.height or s.depth != geometry.depth) {
            log.info("Save is {d}x{d}x{d}; configured {d}x{d}x{d} applies to new worlds only", .{
                s.length,        s.height,        s.depth,
                geometry.length, geometry.height, geometry.depth,
            });
        }
    }
    if (load_geometry.volume() > max_load_volume) {
        log.err("World {d}x{d}x{d} ({d} blocks) exceeds load limit of {d} blocks", .{
            load_geometry.length,   load_geometry.height, load_geometry.depth,
            load_geometry.volume(), max_load_volume,
        });
        return error.UnsupportedWorldSize;
    }

    try init_empty(allocator, io, save_dir, save_file_name, load_geometry, seed, format, storage_mode);
    errdefer deinit_components();
    provider.meta().game_mode = initial_game_mode;
    provider.meta().survival = if (initial_game_mode == .survival_test) .{} else null;

    try install_local_simulation(allocator, seed);

    try io.sleep(.fromMilliseconds(250), .real);

    if (!saver.try_load(&provider, scratch)) {
        const dims = provider.dims();
        if (dims.volume() > max_gen_volume) {
            log.err("World {d}x{d}x{d} ({d} blocks) exceeds generation limit of {d} blocks", .{
                dims.length,   dims.height,    dims.depth,
                dims.volume(), max_gen_volume,
            });
            return error.UnsupportedWorldSize;
        }
        provider.meta().seed = seed;
        set_load_status(.{ .generating = .raising });
        const start = std.Io.Clock.Timestamp.now(io, .boot);

        switch (storage_mode) {
            .fixed => {
                provider.release_fixed_blocks();
                const generated = try worldgen.generate(
                    provider.allocator(),
                    scratch,
                    @bitCast(provider.meta().seed),
                    .{ .width = dims.length, .height = dims.height, .depth = dims.depth },
                    set_generation_phase,
                );
                errdefer provider.allocator().free(generated.blocks);

                try provider.adopt_fixed_yzx(scratch, generated.blocks);
            },
            .streaming => {
                const generated = try worldgen.generate(
                    scratch,
                    scratch,
                    @bitCast(provider.meta().seed),
                    .{ .width = dims.length, .height = dims.height, .depth = dims.depth },
                    set_generation_phase,
                );
                defer scratch.free(generated.blocks);

                try provider.import_yzx_slice(scratch, generated.blocks);
            },
        }

        const end = std.Io.Clock.Timestamp.now(io, .boot);
        const elapsed_ms = elapsed_ms_between(start, end);
        log.info("World generation took {d}ms", .{elapsed_ms});
        provider.stamp_creation_metadata(io);
        saver.save(&provider);
    } else if (saver.needs_format_upgrade) {
        // Queue the format rewrite. The host starts the compression worker
        // shortly after Server.init returns, so waiting here would deadlock.
        saver.save(&provider);
    }
    finalize_loaded();
}

pub fn deinit() void {
    saver.wait_for_save();
    saver.save(&provider);
    saver.wait_for_save();

    deinit_components();
}

pub fn deinit_after_init_error() void {
    saver.cancel_pending_before_compressor();

    deinit_components();
}

fn deinit_components() void {
    active = false;
    if (sim) |*simulation| simulation.deinit(provider.allocator());
    sim = null;
    saver.deinit();
    provider.deinit();
}

fn elapsed_ms_between(start: std.Io.Clock.Timestamp, end: std.Io.Clock.Timestamp) i64 {
    const elapsed_ns = end.raw.nanoseconds - start.raw.nanoseconds;
    const max_reasonable_ns: i96 = 30 * std.time.ns_per_s;
    if (elapsed_ns < 0 or elapsed_ns > max_reasonable_ns) return 0;
    const elapsed_ns_i64: i64 = @intCast(elapsed_ns);
    return @divTrunc(elapsed_ns_i64, std.time.ns_per_ms);
}

/// Mark world ready after either local loading or network download.
pub fn finalize_loaded() void {
    set_load_status(.complete);
    log.info("World seed: {d}", .{provider.meta_const().seed});
}

pub fn tick(sink: BlockChangeSink) u32 {
    assert(saver.owned_locally);
    assert(get_load_status() == .complete);
    return sim.?.tick(&provider, sink);
}

/// Commit an edit and its gravity changes before returning. Returns the
/// number of committed changes; zero means a host guard denied the whole
/// logical operation.
pub fn set_block(sink: BlockChangeSink, x: u16, y: u16, z: u16, block: Block) u32 {
    assert(saver.owned_locally);
    return sim.?.set_block(&provider, sink, x, y, z, block);
}

pub fn sponge_absorb(sink: BlockChangeSink, cx: u16, cy: u16, cz: u16) void {
    sim.?.sponge_absorb(&provider, sink, cx, cy, cz);
}

pub fn sponge_release(cx: u16, cy: u16, cz: u16) void {
    sim.?.sponge_release(&provider, cx, cy, cz);
}

pub fn game_mode() GameMode {
    return provider.meta_const().game_mode;
}

pub fn save() void {
    saver.save(&provider);
}

pub fn dump_named(save_file_name: []const u8, world_name: []const u8) !void {
    saver.save_dir.createDir(saver.io, "saves", .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    try saver.dump(&provider, save_file_name, world_name, default_format);
}

pub fn wait_for_save() void {
    saver.wait_for_save();
}

pub fn get_block(x: i32, y: i32, z: i32) Block {
    return provider.get_block(x, y, z);
}

pub fn light_height(x: i32, z: i32) u8 {
    return provider.light_height(x, z);
}

pub fn is_sunlit(x: i32, y: i32, z: i32) bool {
    return provider.is_sunlit(x, y, z);
}

pub fn find_spawn() [3]u16 {
    return provider.find_spawn(saver.io);
}
