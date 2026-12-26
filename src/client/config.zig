const std = @import("std");
const assert = std.debug.assert;
const ae = @import("aether");
const core = @import("core");
const capabilities = @import("capabilities");
const Math = @import("math");

const Util = ae.Util;
const Engine = ae.Engine;

const log = std.log.scoped(.client);

const caps = capabilities.ClientType(ae);
const Profile = capabilities.MemoryProfile;

const Mb: u32 = 1024 * 1024;

var active_profile: Profile = caps.memory.initial_profile;

/// Select the runtime capability profile. Must run before any client memory
/// allocation so PSP-1000 stays on the conservative pool layout while PSP
/// 2000+ can use the larger profile in the same binary.
pub fn init() void {
    active_profile = caps.memory.detect_profile();
}

pub fn current() Profile {
    return active_profile;
}

pub fn main_memory_bytes() usize {
    const profile = current();
    return @as(usize, profile.total_memory_mb) * Mb;
}

pub fn max_sections() u32 {
    const diameter = caps.memory.max_chunk_radius * 2 + 1;
    // Sections per column in the tallest world the lattice allows
    // (world_dims.max_height / chunk_size = 8). Only loaded columns are ever
    // queued, so this bounds the build queue and visibility list.
    const max_sections_per_column = core.world_dims.max_height / core.world_dims.chunk_size;
    return diameter * diameter * max_sections_per_column;
}

pub fn init_memory() Util.MemoryConfig {
    const profile = current();
    return .{
        .render = profile.init_render,
        .audio = profile.init_audio,
        .frame = 0,
        .user = profile.init_user,
    };
}

const Kb: u32 = 1024;
const gameplay_user_slack: u32 = 1 * Mb + 256 * Kb;

pub fn gameplay_user_budget() u32 {
    const world_bytes: u64 = core.World.provider.memory_usage_bytes();
    return @intCast(world_bytes + gameplay_user_slack);
}

/// The world lives in the user pool, so any pool/metadata growth takes its extra bytes from render.
pub fn apply_runtime_budgets(engine: *Engine, lan_open: bool) void {
    const profile = current();
    const lan_slots: u32 = @as(u32, profile.lan_max_remote_players) + profile.lan_max_pending_logins;
    const lan_extra: u32 = if (lan_open)
        @as(u32, profile.lan_max_remote_players) * profile.lan_out_queue_bytes + lan_slots * (16 * Kb)
    else
        0;
    const want_user = Math.max(profile.rt_user, gameplay_user_budget()) + lan_extra;
    // PoolAlloc stores its own bitmap metadata inside the backing buffer, so
    // budgeting against raw main_memory_bytes would overcommit physical memory.
    const total: u32 = @intCast(engine.pool.capacity());
    assert(want_user + profile.rt_audio < total);

    set_budget_clamped(engine, .audio, profile.rt_audio);
    const audio_budget: u32 = @intCast(engine.pool_budget(.audio));

    if (want_user > engine.pool_budget(.user)) {
        // Shrink render before growing user mid-game so combined budgets never exceed capacity.
        const want_render = Math.min(profile.rt_render, total -| (audio_budget + want_user));
        set_budget_clamped(engine, .render, want_render);
        const render_budget: u32 = @intCast(engine.pool_budget(.render));
        set_budget_clamped(engine, .user, Math.min(want_user, total -| (audio_budget + render_budget)));
    } else {
        set_budget_clamped(engine, .user, want_user);
        const user_budget: u32 = @intCast(engine.pool_budget(.user));
        set_budget_clamped(engine, .render, Math.min(profile.rt_render, total -| (audio_budget + user_budget)));
    }
}

/// Restore the startup pool layout.
pub fn apply_init_budgets(engine: *Engine) void {
    const profile = current();
    set_budget_clamped(engine, .render, profile.init_render);
    set_budget_clamped(engine, .audio, profile.init_audio);
    set_budget_clamped(engine, .user, profile.init_user);
}

fn set_budget_clamped(engine: *Engine, pool: Util.Pool, want: u32) void {
    const target = Math.max(want, engine.pool_used(pool));
    engine.set_budget(pool, target) catch |err|
        log.err("set_budget({s}, {d}) failed after clamp: {}", .{ @tagName(pool), target, err });
}

test "apply_runtime_budgets stays within physical PoolAlloc capacity" {
    if (!caps.render.headless) return error.SkipZigTest;

    const NoopState = struct {
        fn init(_: *anyopaque, _: *Engine) anyerror!void {}
        fn deinit(_: *anyopaque, _: *Engine) void {}
        fn tick(_: *anyopaque, _: *Engine) anyerror!void {}
        fn update(_: *anyopaque, _: *Engine, _: f32, _: *const Util.BudgetContext) anyerror!void {}
    };

    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try temp.dir.realPath(std.testing.io, &path_buf);
    var environ = std.process.Environ.Map.init(std.testing.allocator);
    defer environ.deinit();

    try environ.put("XDG_DATA_HOME", path_buf[0..path_len]);

    const backing = try std.testing.allocator.alignedAlloc(u8, .fromByteUnits(64), 36 * Mb);
    defer std.testing.allocator.free(backing);

    var engine: Engine = undefined;
    var ctx: u8 = 0;
    const state = ae.Core.State{ .ptr = &ctx, .tab = &.{
        .init = NoopState.init,
        .deinit = NoopState.deinit,
        .tick = NoopState.tick,
        .update = NoopState.update,
        .draw = NoopState.update,
    } };
    const engine_cfg = Engine.Config{
        .app_name = "runtime-budget-capacity-test",
        .memory = .{ .render = 4 * Mb, .audio = 1 * Mb, .frame = 0, .user = 30 * Mb },
    };
    try engine.init(std.testing.io, &environ, backing, &engine_cfg, &state);
    defer engine.deinit();

    try core.World.provider.init_fixed_in_place(std.testing.allocator, core.world_dims.WorldDims.init(128, 64, 128), 0);
    defer core.World.provider.deinit();

    apply_runtime_budgets(&engine, false);
    try std.testing.expect(engine.total_budget() <= engine.pool.capacity());

    apply_runtime_budgets(&engine, true);
    try std.testing.expect(engine.total_budget() <= engine.pool.capacity());
}
