const std = @import("std");
const ae = @import("aether");
const core = @import("core");
const TextureAtlas = @import("../graphics/TextureAtlas.zig").TextureAtlas;
const Colors = @import("../graphics/Color.zig");
const Camera = @import("../player/Camera.zig");
const collision = @import("../player/collision.zig");
const Options = @import("../Options.zig");
const ChunkMesh = @import("chunk/ChunkMesh.zig");
const Sky = @import("sky/sky.zig");
const ParticleSystem = @import("ParticleSystem.zig");
const Rain = @import("Rain.zig");
const config = @import("../config.zig");
const meshing = @import("meshing");
const capabilities = @import("capabilities");
const Math = @import("math");

const assert = std.debug.assert;
const caps = capabilities.ClientType(ae);
const Rendering = ae.Rendering;

const World = core.World;

const MaxActive: u32 = config.max_sections();

/// Four simultaneous block changes and their six neighboring sections.
const MaxDirtyBuf: u32 = 32;

const WorldRenderer = @This();

/// Camera-centered toroidal ring window sized to the profile's max render distance.
win_dim: u32,
min_sy: i32,
max_sy: i32,
win_sy: u32,

/// Uninitialized columns contain undefined meshes and are initialized lazily per slot.
grid: []ChunkMesh,
col_loaded: []bool,
col_initialized: []bool,
col_cx: []i32,
col_cz: []i32,
col_needed: []bool,
built: []bool,
in_queue: []bool,

/// Section buffers the GPU may still read, reused or freed once their fence passes.
retired: [MaxRetired]Retired,
retired_len: u32,
spares: [MaxSpares]ChunkMesh.BatchMeshData,
spares_len: u32,

/// Overflow falls back to a full queue rescan.
dirty_buf: [MaxDirtyBuf]GridRef,
dirty_buf_len: u32,
dirty_overflow: bool,
/// Preserve dirty_buf order and move those sections ahead of background
/// rebuilds. Used for block changes where edge rebuild order affects flicker.
dirty_preserve_order: bool,
lod_check_x: f32,
lod_check_y: f32,
lod_check_z: f32,
/// Last option values incorporated into loaded meshes.
applied_render_distance: u8,
applied_fancy_leaves: bool,
applied_ao: bool,

build_queue: [MaxActive]GridRef,
build_cursor: u32,
build_end: u32,
/// The one section build in progress; its steps share the frame budget.
job: meshing.mesher.BuildJob,
job_target: ?GridRef,
/// The section changed mid-build; restart from a fresh snapshot.
job_stale: bool,
/// Output buffers, swapped into the section when the job finishes.
job_out: [3]ChunkMesh.BatchMeshData,
job_out_sized: bool,
/// Build time spent on the current job across frames.
job_ns: i64,
/// Chunk build time spent since the last drawn frame.
frame_build_ns: i64,

/// Shared across opaque and fluid passes so overlays can render between them.
frame_visible: [MaxActive]GridRef,
frame_queue: [MaxActive]Visit,

/// One flag per window section, reset by each cave-culling search.
visited: []bool,
frame_visible_count: u32,
frame_clip_count: u32,

terrain: *const Rendering.Texture,
clouds: *const Rendering.Texture,
rain_tex: *const Rendering.Texture,
particles_tex: *const Rendering.Texture,
atlas: TextureAtlas,
sky: Sky,
particles: ParticleSystem,
rain: Rain,
cam_cx: i32,
cam_cz: i32,
cam_sy: i32,

sphere_center: [3]f32,
sphere_radius_sq: f32,
active_chunk_meshes: u32,
engine: *const ae.Engine,
allocator: std.mem.Allocator,
io: std.Io,

const GridRef = struct { cx: i32, cz: i32, sy: i32 };
/// Cave-culling search state: the face a section was entered through
/// (`no_face` for the camera's own section) and the directions taken so far.
const Visit = struct { ref: GridRef, entry: u3, traveled: u6 };
const no_face: u3 = 6;
/// Search directions in connectivity face order: x-, x+, y-, y+, z-, z+.
const face_steps = [6][3]i32{ .{ -1, 0, 0 }, .{ 1, 0, 0 }, .{ 0, -1, 0 }, .{ 0, 1, 0 }, .{ 0, 0, -1 }, .{ 0, 0, 1 } };
const Retired = struct { data: ChunkMesh.BatchMeshData, fence: u32 };
const MaxRetired: u32 = 48;
/// One section's worth of opaque, transparent, and fluid buffers.
const MaxSpares: u32 = 3;

fn slot_of(self: *const WorldRenderer, cx: i32, cz: i32) u32 {
    const dim: i32 = @intCast(self.win_dim);
    const sx: u32 = @intCast(@mod(cx, dim));
    const sz: u32 = @intCast(@mod(cz, dim));
    return sz * self.win_dim + sx;
}

fn find_loaded_slot(self: *const WorldRenderer, cx: i32, cz: i32) ?u32 {
    const slot = self.slot_of(cx, cz);
    if (!self.col_loaded[slot]) return null;
    if (self.col_cx[slot] != cx or self.col_cz[slot] != cz) return null;
    return slot;
}

fn section_index(self: *const WorldRenderer, slot: u32, sy: i32) u32 {
    assert(slot < self.win_dim * self.win_dim);
    assert(sy >= self.min_sy and sy < self.max_sy);
    return slot * self.win_sy + @as(u32, @intCast(sy - self.min_sy));
}

pub fn init_in_place(
    self: *WorldRenderer,
    engine: *const ae.Engine,
    allocator: std.mem.Allocator,
    io: std.Io,
    terrain: *const Rendering.Texture,
    clouds: *const Rendering.Texture,
    rain_tex: *const Rendering.Texture,
    particles_tex: *const Rendering.Texture,
    atlas: TextureAtlas,
    camera: *const Camera,
) !void {
    // GameState creates the renderer only after world dimensions are final.
    assert(World.get_load_status() == .complete);
    const vb = World.provider.vertical_chunk_bounds();
    assert(vb.max_cy > vb.min_cy);

    self.win_dim = config.current().chunk_radius * 2 + 1;
    self.min_sy = vb.min_cy;
    self.max_sy = vb.max_cy;
    self.win_sy = @intCast(vb.max_cy - vb.min_cy);

    const column_count = self.win_dim * self.win_dim;
    const section_count = column_count * self.win_sy;
    assert(section_count <= MaxActive);

    self.grid = try allocator.alloc(ChunkMesh, section_count);
    errdefer allocator.free(self.grid);

    self.col_loaded = try allocator.alloc(bool, column_count);
    errdefer allocator.free(self.col_loaded);

    self.col_initialized = try allocator.alloc(bool, column_count);
    errdefer allocator.free(self.col_initialized);

    self.col_cx = try allocator.alloc(i32, column_count);
    errdefer allocator.free(self.col_cx);

    self.col_cz = try allocator.alloc(i32, column_count);
    errdefer allocator.free(self.col_cz);

    self.col_needed = try allocator.alloc(bool, column_count);
    errdefer allocator.free(self.col_needed);

    self.built = try allocator.alloc(bool, section_count);
    errdefer allocator.free(self.built);

    self.in_queue = try allocator.alloc(bool, section_count);
    errdefer allocator.free(self.in_queue);

    self.visited = try allocator.alloc(bool, section_count);
    errdefer allocator.free(self.visited);

    @memset(self.col_loaded, false);
    @memset(self.col_initialized, false);
    @memset(self.col_cx, 0);
    @memset(self.col_cz, 0);
    @memset(self.built, false);
    @memset(self.in_queue, false);
    self.retired = undefined;
    self.retired_len = 0;
    self.spares = undefined;
    self.spares_len = 0;

    self.dirty_buf = undefined;
    self.dirty_buf_len = 0;
    self.dirty_overflow = false;
    self.dirty_preserve_order = false;
    self.lod_check_x = camera.x;
    self.lod_check_y = camera.y;
    self.lod_check_z = camera.z;
    self.applied_render_distance = Options.capped_render_distance();
    self.applied_fancy_leaves = Options.current.fancy_leaves;
    self.applied_ao = Options.current.ambient_occlusion;
    self.build_queue = undefined;
    self.build_cursor = 0;
    self.build_end = 0;
    self.job_target = null;
    self.job_stale = false;
    self.job_out = @splat(.{ .vertices = .empty, .indices = .empty });
    self.job_out_sized = false;
    self.job_ns = 0;
    self.frame_build_ns = 0;
    self.frame_visible = undefined;
    self.frame_visible_count = 0;
    self.frame_clip_count = 0;
    self.terrain = terrain;
    self.clouds = clouds;
    self.rain_tex = rain_tex;
    self.particles_tex = particles_tex;
    self.atlas = atlas;
    self.cam_cx = camera_chunk(camera.x);
    self.cam_cz = camera_chunk(camera.z);
    self.cam_sy = camera_chunk(camera.y);
    self.sphere_center = .{ camera.x, camera.y, camera.z };
    self.sphere_radius_sq = 0;
    self.active_chunk_meshes = 0;
    self.engine = engine;
    self.allocator = allocator;
    self.io = io;

    self.sky = try Sky.init(allocator);
    errdefer self.sky.deinit();

    self.particles = try ParticleSystem.init(allocator, atlas);
    errdefer self.particles.deinit();

    self.rain = try Rain.init(allocator);
    errdefer self.rain.deinit();

    self.recollect(camera);

    // Fill the first view synchronously so the world appears complete.
    var warmup_builds: u32 = 0;
    while (warmup_builds < 64) {
        switch (self.build_step(camera)) {
            .idle, .blocked => break,
            .finished => warmup_builds += 1,
            .worked => {},
        }
    }
}

pub fn deinit(self: *WorldRenderer) void {
    self.rain.deinit();
    self.particles.deinit();
    self.sky.deinit();
    const column_count = self.win_dim * self.win_dim;
    for (0..column_count) |slot| {
        if (!self.col_initialized[slot]) continue;
        self.deinit_column_slot(@intCast(slot));
    }
    assert(self.active_chunk_meshes == 0);
    // State transitions drain the GPU, so retired buffers are free to go.
    for (self.retired[0..self.retired_len]) |*r| r.data.deinit(self.allocator);
    for (self.spares[0..self.spares_len]) |*d| d.deinit(self.allocator);
    for (&self.job_out) |*d| d.deinit(self.allocator);
    self.allocator.free(self.grid);
    self.allocator.free(self.col_loaded);
    self.allocator.free(self.col_initialized);
    self.allocator.free(self.col_cx);
    self.allocator.free(self.col_cz);
    self.allocator.free(self.col_needed);
    self.allocator.free(self.built);
    self.allocator.free(self.in_queue);
    self.allocator.free(self.visited);
    self.* = undefined;
}

pub fn update(self: *WorldRenderer, dt: f32, camera: *const Camera) void {
    assert(std.math.isFinite(dt) and dt >= 0.0);
    assert(self.build_cursor <= self.build_end);
    assert(self.build_end <= self.build_queue.len);
    self.sky.update(dt);
    self.particles.update(dt, camera);
    self.rain.update(dt, camera);

    // Animations must advance even when no rebuilds are pending.
    const column_count = self.win_dim * self.win_dim;
    for (0..column_count) |slot| {
        if (!self.col_loaded[slot]) continue;
        const base = slot * self.win_sy;
        for (0..self.win_sy) |sy_off| {
            self.grid[base + sy_off].update_animation(dt);
        }
    }

    self.collect_retired();

    const new_cx = camera_chunk(camera.x);
    const new_cz = camera_chunk(camera.z);
    const new_sy = camera_chunk(camera.y);
    if (new_cx != self.cam_cx or new_cz != self.cam_cz or new_sy != self.cam_sy or Options.capped_render_distance() != self.applied_render_distance) {
        self.recollect(camera);
    }

    if (Options.current.ambient_occlusion != self.applied_ao) {
        self.apply_ao_toggle();
    }

    if (Options.current.fancy_leaves != self.applied_fancy_leaves) {
        self.apply_fancy_leaves_toggle(camera);
    }

    // Limit the full LOD scan to whole-block camera movement.
    const lod_dx = camera.x - self.lod_check_x;
    const lod_dy = camera.y - self.lod_check_y;
    const lod_dz = camera.z - self.lod_check_z;
    if (lod_dx * lod_dx + lod_dy * lod_dy + lod_dz * lod_dz >= 1.0) {
        self.refresh_lod_states(camera);
        self.lod_check_x = camera.x;
        self.lod_check_y = camera.y;
        self.lod_check_z = camera.z;
    }

    // Prioritize block changes over background LOD rebuilds.
    if (self.dirty_overflow) {
        self.queue_unbuilt_sections(camera);
        self.dirty_overflow = false;
        self.dirty_buf_len = 0;
        self.dirty_preserve_order = false;
    } else if (self.dirty_buf_len > 0) {
        self.flush_dirty_sections(camera);
        self.dirty_buf_len = 0;
        self.dirty_preserve_order = false;
    }

    const budget_ns = caps.render.chunk_build_budget_ns;
    var clock = std.Io.Clock.boot;
    while (self.frame_build_ns < budget_ns) {
        const t0 = clock.now(self.io).toNanoseconds();
        const progress = self.build_step(camera);
        const elapsed: i64 = @intCast(clock.now(self.io).toNanoseconds() - t0);
        self.frame_build_ns += elapsed;
        self.job_ns += elapsed;
        switch (progress) {
            .idle, .blocked => return,
            .finished => self.job_ns = 0,
            .worked => {},
        }
    }
}

const BuildProgress = enum {
    idle,
    worked,
    finished,
    blocked,
};

/// Advance section building by one short step: start the next queued build, run one job stage, or install a finished job's meshes.
fn build_step(self: *WorldRenderer, camera: *const Camera) BuildProgress {
    const target = self.job_target orelse return self.start_job();
    const slot = self.find_loaded_slot(target.cx, target.cz) orelse {
        self.job_target = null;
        return .worked;
    };
    const idx = self.section_index(slot, target.sy);
    const sec = &self.grid[idx];
    if (sec.cx != target.cx or sec.cz != target.cz or sec.sy != target.sy) {
        self.job_target = null;
        return .worked;
    }
    if (self.job_stale) {
        self.begin_job(target, sec);
        return .worked;
    }
    const job = &self.job;
    switch (job.stage) {
        .pack => job.step_pack(),
        .count => job.step_count(),
        .connect => job.step_connect(),
        .emit_rows, .emit_opaque => {
            if (!self.job_out_sized) {
                const counts = job.counts;
                assert(counts.opaque_verts % 6 == 0 and counts.transparent_verts % 6 == 0 and counts.fluid_verts % 6 == 0);
                const quads = [3]u32{ counts.opaque_verts / 6, counts.transparent_verts / 6, counts.fluid_verts / 6 };
                const verts_per_quad: usize = if (Rendering.mesh.indexing_enabled) 4 else 6;
                const pool_block: usize = 64;
                var need_bytes: usize = 0;
                for (&self.job_out, quads) |*out, n| {
                    if (n == 0) continue;
                    const want_verts = @as(usize, n) * verts_per_quad;
                    // Release oversized scratch buffers so dense chunks do not ratchet up small ones.
                    if (out.vertices.capacity > want_verts * 2) {
                        out.clear_and_free(self.allocator);
                    }
                    if (want_verts > out.vertices.capacity) {
                        need_bytes += std.mem.alignForward(usize, want_verts * @sizeOf(Rendering.Vertex), pool_block);
                    }
                    if (Rendering.mesh.indexing_enabled) {
                        const want_idx = @as(usize, n) * 6;
                        if (want_idx > out.indices.capacity) {
                            need_bytes += std.mem.alignForward(usize, want_idx * @sizeOf(Rendering.mesh.Index), pool_block);
                        }
                    }
                }
                var need_meshes: u32 = 0;
                inline for (.{ sec.@"opaque", sec.trans, sec.fluid }, quads) |mesh, n| {
                    if (n > 0 and mesh == null) need_meshes += 1;
                }

                const ui_reserve: usize = config.current().render_ui_reserve;
                const avail_bytes = Math.min(
                    self.engine.pool_remaining(.render),
                    self.engine.pool.capacity() -| self.engine.pool.used,
                );
                const mesh_short = need_meshes > 0 and self.active_chunk_meshes + need_meshes > caps.render.max_chunk_meshes;
                var alloc_failed = (need_bytes > 0 and avail_bytes < ui_reserve + need_bytes) or mesh_short;
                if (!alloc_failed) {
                    for (&self.job_out, quads) |*out, n| {
                        if (n == 0) continue;
                        out.ensure_quad_capacity(self.allocator, n) catch {
                            alloc_failed = true;
                            break;
                        };
                    }
                }
                if (alloc_failed) {
                    var reclaimed = false;
                    if (!mesh_short) {
                        for (&self.job_out, quads) |*out, n| {
                            if (n == 0 and (out.vertices.capacity > 0 or out.indices.capacity > 0)) {
                                out.clear_and_free(self.allocator);
                                reclaimed = true;
                            }
                        }
                        while (self.spares_len > 0) {
                            self.spares_len -= 1;
                            self.spares[self.spares_len].deinit(self.allocator);
                            reclaimed = true;
                        }
                    }
                    if (!reclaimed) reclaimed = self.try_free_one_dormant_slot();
                    if (!reclaimed) reclaimed = self.try_evict_farthest(camera, grid_ref_dist_sq(target, camera));
                    if (!reclaimed) {
                        for (&self.job_out) |*out| out.clear_and_free(self.allocator);
                        self.job_target = null;
                        self.in_queue[idx] = false;
                    }
                    return .blocked;
                }
                self.job_out_sized = true;
                return .worked;
            }
            job.step_emit(.{
                .@"opaque" = &self.job_out[0],
                .transparent = &self.job_out[1],
                .fluid = &self.job_out[2],
            }, &self.atlas);
        },
        .done => {
            self.finish_job(sec, idx);
            return .finished;
        },
    }
    return .worked;
}

/// Take the next unbuilt section from the queue. Empty ones finish at once.
fn start_job(self: *WorldRenderer) BuildProgress {
    while (self.build_cursor < self.build_end) {
        const ref = self.build_queue[self.build_cursor];
        self.build_cursor += 1;
        const slot = self.find_loaded_slot(ref.cx, ref.cz) orelse continue;
        const idx = self.section_index(slot, ref.sy);
        if (self.built[idx]) continue;
        const sec = &self.grid[idx];
        if (World.provider.is_chunk_all_air(ref.cx, ref.sy, ref.cz)) {
            sec.connectivity = meshing.mesher.all_faces_connected;
            self.retire_drawn_buffers(sec);
            const released = sec.clear();
            assert(self.active_chunk_meshes >= released);
            self.active_chunk_meshes -= released;
            mark_first_built(sec);
            self.built[idx] = true;
            self.in_queue[idx] = false;
            continue;
        }
        self.job_ns = 0;
        self.begin_job(ref, sec);
        return .worked;
    }
    return .idle;
}

fn begin_job(self: *WorldRenderer, ref: GridRef, sec: *const ChunkMesh) void {
    assert(sec.cx == ref.cx and sec.cz == ref.cz and sec.sy == ref.sy);
    assert(!World.provider.is_chunk_all_air(ref.cx, ref.sy, ref.cz));
    {
        // The snapshot is the build's only read of the world.
        World.lock_world_shared();
        defer World.unlock_world_shared();

        self.job.begin(ref.cx, ref.sy, ref.cz, sec.near_lod, sec.ao_enabled);
    }
    self.job_target = ref;
    self.job_stale = false;
    self.job_out_sized = false;
    for (&self.job_out) |*out| ChunkMesh.truncate(out);
}

/// Swap the job's meshes into the section. Its old buffers go back to the job unless an in-flight frame may still draw them.
fn finish_job(self: *WorldRenderer, sec: *ChunkMesh, idx: u32) void {
    const job = &self.job;
    assert(job.stage == .done and self.job_out_sized);
    assert(!self.built[idx]);
    const verts_per_quad: usize = if (Rendering.mesh.indexing_enabled) 4 else 6;
    assert(self.job_out[0].vertices.items.len == job.counts.opaque_verts / 6 * verts_per_quad);
    assert(self.job_out[1].vertices.items.len == job.counts.transparent_verts / 6 * verts_per_quad);
    assert(self.job_out[2].vertices.items.len == job.counts.fluid_verts / 6 * verts_per_quad);

    const fence_passed = Rendering.gfx.api.gpu_fence_passed(sec.drawn_fence);
    // Free handles for empty layers before allocating any new ones.
    inline for (.{ &sec.opaque_data, &sec.trans_data, &sec.fluid_data }, .{ &sec.@"opaque", &sec.trans, &sec.fluid }, 0..) |data, mesh, k| {
        if (self.job_out[k].vertices.items.len == 0) {
            if (mesh.*) |*m| {
                m.deinit();
                mesh.* = null;
                assert(self.active_chunk_meshes > 0);
                self.active_chunk_meshes -= 1;
            }
            if (!fence_passed and (data.vertices.capacity > 0 or data.indices.capacity > 0)) {
                self.retire(data.*, sec.drawn_fence);
                data.* = .{ .vertices = .empty, .indices = .empty };
            } else {
                data.clear_and_free(self.allocator);
            }
        }
    }
    inline for (.{ &sec.opaque_data, &sec.trans_data, &sec.fluid_data }, .{ &sec.@"opaque", &sec.trans, &sec.fluid }, 0..) |data, mesh, k| {
        if (self.job_out[k].vertices.items.len != 0) {
            var have_mesh = mesh.* != null;
            if (!have_mesh) {
                if (ChunkMesh.BatchMesh.init(&ChunkMesh.fenced_desc)) |created| {
                    mesh.* = created;
                    self.active_chunk_meshes += 1;
                    have_mesh = true;
                } else |_| {
                    if (!fence_passed and (data.vertices.capacity > 0 or data.indices.capacity > 0)) {
                        self.retire(data.*, sec.drawn_fence);
                        data.* = .{ .vertices = .empty, .indices = .empty };
                    } else {
                        data.clear_and_free(self.allocator);
                    }
                }
            }
            if (have_mesh) {
                const old = data.*;
                data.* = self.job_out[k];
                self.job_out[k] = old;
                if (!fence_passed and (old.vertices.capacity > 0 or old.indices.capacity > 0)) {
                    self.retire(old, sec.drawn_fence);
                    self.job_out[k] = if (self.spares_len > 0) blk: {
                        self.spares_len -= 1;
                        break :blk self.spares[self.spares_len];
                    } else .{ .vertices = .empty, .indices = .empty };
                }
                mesh.*.?.update(data);
            }
        }
    }
    sec.connectivity = job.connectivity;
    sec.opaque_dir_start = job.opaque_dir_start;
    mark_first_built(sec);
    self.built[idx] = true;
    self.in_queue[idx] = false;
    self.job_target = null;
}

fn mark_first_built(sec: *ChunkMesh) void {
    if (!sec.first_build) return;
    sec.first_build = false;
    if (Options.current.bouncy_chunks) sec.anim_progress = 0.0;
}

/// Populate visibility and draw every world layer preceding fluids. `base` holds the camera matrices and terrain fog.
pub fn draw_world_pass(self: *WorldRenderer, camera: *const Camera, base: *const Rendering.RenderState) void {
    const submerged = collision.liquid_at_point(camera.x, camera.y, camera.z);

    Sky.clear(submerged);
    self.sky.draw_plane(camera, submerged, base);

    self.frame_build_ns = 0;
    self.frame_visible_count = 0;
    const start: GridRef = .{
        .cx = camera_chunk(camera.x),
        .cz = camera_chunk(camera.z),
        .sy = Math.clamp(camera_chunk(camera.y), self.min_sy, self.max_sy - 1),
    };
    if (self.find_loaded_slot(start.cx, start.cz)) |start_slot| {
        @memset(self.visited, false);
        self.visited[self.section_index(start_slot, start.sy)] = true;
        self.frame_queue[0] = .{ .ref = start, .entry = no_face, .traveled = 0 };
        var queue_len: u32 = 1;
        var head: u32 = 0;
        while (head < queue_len) : (head += 1) {
            const visit = self.frame_queue[head];
            const ref = visit.ref;
            if (self.in_sphere(ref) and camera.section_visible(ref.cx, ref.sy, ref.cz)) {
                assert(self.frame_visible_count < self.frame_visible.len);
                self.frame_visible[self.frame_visible_count] = ref;
                self.frame_visible_count += 1;
            }
            const cur_slot = self.find_loaded_slot(ref.cx, ref.cz).?;
            const connectivity = self.grid[self.section_index(cur_slot, ref.sy)].connectivity;
            for (face_steps, 0..) |step, face_usize| {
                const face: u3 = @intCast(face_usize);
                if (visit.traveled & (@as(u6, 1) << (face ^ 1)) != 0) continue;
                if (visit.entry != no_face and !meshing.mesher.faces_connected(connectivity, visit.entry, face)) continue;
                const nx = ref.cx + step[0];
                const ny = ref.sy + step[1];
                const nz = ref.cz + step[2];
                if (ny < self.min_sy or ny >= self.max_sy) continue;
                const next_slot = self.find_loaded_slot(nx, nz) orelse continue;
                const next_idx = self.section_index(next_slot, ny);
                if (self.visited[next_idx]) continue;
                if (!camera.section_visible(nx, ny, nz)) continue;
                self.visited[next_idx] = true;
                assert(queue_len < self.frame_queue.len);
                self.frame_queue[queue_len] = .{
                    .ref = .{ .cx = nx, .cz = nz, .sy = ny },
                    .entry = face ^ 1,
                    .traveled = visit.traveled | (@as(u6, 1) << face),
                };
                queue_len += 1;
            }
        }
    } else {
        const column_count = self.win_dim * self.win_dim;
        for (0..column_count) |slot| {
            if (!self.col_loaded[slot]) continue;
            const cx = self.col_cx[slot];
            const cz = self.col_cz[slot];
            var sy = self.min_sy;
            while (sy < self.max_sy) : (sy += 1) {
                const ref: GridRef = .{ .cx = cx, .cz = cz, .sy = sy };
                if (!self.in_sphere(ref) or !camera.section_visible(ref.cx, ref.sy, ref.cz)) continue;
                assert(self.frame_visible_count < self.frame_visible.len);
                self.frame_visible[self.frame_visible_count] = ref;
                self.frame_visible_count += 1;
            }
        }
    }

    const visible = self.frame_visible[0..self.frame_visible_count];
    std.sort.pdq(GridRef, visible, camera, grid_ref_less_than);

    // Sections close to the player need hardware clip planes to prevent
    // vertices from overflowing the PSP 4096 virtual viewport.
    const ClipSectionCount: u32 = 4;
    self.frame_clip_count = Math.min(ClipSectionCount, self.frame_visible_count);
    const clip_count = self.frame_clip_count;

    // Opaque sections render front-to-back.
    var terrain = base.*;
    terrain.texture = self.terrain.handle;
    terrain.blend = .solid;
    if (clip_count > 0) {
        terrain.clip_planes = true;
        Rendering.set_state(&terrain);
        for (visible[0..clip_count]) |ref| {
            const slot = self.slot_of(ref.cx, ref.cz);
            self.grid[self.section_index(slot, ref.sy)].draw_opaque(.{ camera.x, camera.y, camera.z });
        }
        terrain.clip_planes = false;
    }
    Rendering.set_state(&terrain);
    for (visible[clip_count..]) |ref| {
        const slot = self.slot_of(ref.cx, ref.cz);
        self.grid[self.section_index(slot, ref.sy)].draw_opaque(.{ camera.x, camera.y, camera.z });
    }

    var clouds = base.*;
    clouds.texture = self.clouds.handle;
    self.sky.draw_clouds(camera, submerged, &clouds);

    // Transparent blocks render back-to-front but retain depth writes.
    terrain.blend = .alpha;
    Rendering.set_state(&terrain);
    var ri: u32 = self.frame_visible_count;
    while (ri > clip_count) {
        ri -= 1;
        const slot = self.slot_of(visible[ri].cx, visible[ri].cz);
        self.grid[self.section_index(slot, visible[ri].sy)].draw_transparent();
    }
    if (clip_count > 0) {
        terrain.clip_planes = true;
        Rendering.set_state(&terrain);
        while (ri > 0) {
            ri -= 1;
            const slot = self.slot_of(visible[ri].cx, visible[ri].cz);
            self.grid[self.section_index(slot, visible[ri].sy)].draw_transparent();
        }
        terrain.clip_planes = false;
    }

    self.particles.draw(&terrain);
}

/// Rain renders after terrain and particles but before fluid overlays.
pub fn draw_rain_pass(self: *WorldRenderer, camera: *const Camera, base: *const Rendering.RenderState) void {
    if (!Options.current.rain) return;
    var state = base.*;
    state.texture = self.rain_tex.handle;
    self.rain.draw_streaks(camera, &state);
    state.texture = self.particles_tex.handle;
    self.rain.draw_splashes(&state);
}

/// Consume this frame's visibility list after callers insert world overlays.
pub fn draw_fluid_pass(self: *WorldRenderer, base: *const Rendering.RenderState) void {
    const visible = self.frame_visible[0..self.frame_visible_count];
    const clip_count = self.frame_clip_count;

    var fluid = base.*;
    fluid.texture = self.terrain.handle;
    fluid.blend = .alpha;
    fluid.depth_write = false;
    Rendering.set_state(&fluid);
    var ri: u32 = self.frame_visible_count;
    while (ri > clip_count) {
        ri -= 1;
        const slot = self.slot_of(visible[ri].cx, visible[ri].cz);
        self.grid[self.section_index(slot, visible[ri].sy)].draw_fluid();
    }
    if (clip_count > 0) {
        fluid.clip_planes = true;
        Rendering.set_state(&fluid);
        while (ri > 0) {
            ri -= 1;
            const slot = self.slot_of(visible[ri].cx, visible[ri].cz);
            self.grid[self.section_index(slot, visible[ri].sy)].draw_fluid();
        }
    }
}

fn recollect(self: *WorldRenderer, camera: *const Camera) void {
    self.cam_cx = camera_chunk(camera.x);
    self.cam_cz = camera_chunk(camera.z);
    self.cam_sy = camera_chunk(camera.y);
    const radius_changed = Options.capped_render_distance() != self.applied_render_distance;
    self.applied_render_distance = Options.capped_render_distance();

    const rd: u32 = self.applied_render_distance;
    assert(rd * 2 + 1 <= self.win_dim);
    const r: i32 = @intCast(rd);
    const radius_blocks: f32 = @as(f32, @floatFromInt(rd)) * 16.0 + 11.5;
    const radius_blocks_sq = radius_blocks * radius_blocks;
    self.sphere_center = .{ camera.x, camera.y, camera.z };
    self.sphere_radius_sq = radius_blocks_sq;

    @memset(self.col_needed, false);

    // Every needed column maps to a unique toroidal slot because 2*rd + 1 <= win_dim.
    // Leaving columns on the opposite edge wrap straight into entering columns, reusing
    // their mesh allocations in place without parking or pool fragmentation.
    var dz: i32 = -r;
    while (dz <= r) : (dz += 1) {
        var dx: i32 = -r;
        while (dx <= r) : (dx += 1) {
            const cx_i = self.cam_cx + dx;
            const cz_i = self.cam_cz + dz;
            const ccx: f32 = @as(f32, @floatFromInt(cx_i)) * 16.0 + 8.0;
            const ccz: f32 = @as(f32, @floatFromInt(cz_i)) * 16.0 + 8.0;
            const dist_sq = (ccx - camera.x) * (ccx - camera.x) +
                (ccz - camera.z) * (ccz - camera.z);
            if (dist_sq > radius_blocks_sq) continue;

            const slot = self.slot_of(cx_i, cz_i);
            assert(!self.col_needed[slot]);
            self.col_needed[slot] = true;

            if (self.col_loaded[slot] and self.col_cx[slot] == cx_i and self.col_cz[slot] == cz_i) {
                continue;
            }

            if (self.job_target) |target| {
                if (self.slot_of(target.cx, target.cz) == slot) self.job_target = null;
            }

            if (self.col_initialized[slot]) {
                self.retarget_column_slot(slot, cx_i, cz_i, camera);
                self.col_loaded[slot] = true;
            } else {
                self.init_column_slot(slot, cx_i, cz_i, camera);
                self.col_initialized[slot] = true;
                self.col_loaded[slot] = true;
            }
        }
    }

    const column_count = self.win_dim * self.win_dim;
    for (0..column_count) |slot_usize| {
        const slot: u32 = @intCast(slot_usize);
        if (self.col_needed[slot]) continue;
        if (self.col_loaded[slot]) {
            self.col_loaded[slot] = false;
            const base = slot * self.win_sy;
            for (0..self.win_sy) |sy_off| {
                self.built[base + sy_off] = false;
                self.in_queue[base + sy_off] = false;
            }
        }
        if (radius_changed and self.col_initialized[slot]) {
            self.free_dormant_slot(slot);
        }
    }

    self.dirty_buf_len = 0;
    self.dirty_overflow = false;
    self.dirty_preserve_order = false;
    self.queue_unbuilt_sections(camera);
    self.lod_check_x = camera.x;
    self.lod_check_y = camera.y;
    self.lod_check_z = camera.z;
}

fn init_column_slot(self: *WorldRenderer, slot: u32, cx: i32, cz: i32, cam: *const Camera) void {
    assert(!self.col_initialized[slot]);
    var sy = self.min_sy;
    while (sy < self.max_sy) : (sy += 1) {
        const idx = self.section_index(slot, sy);
        self.grid[idx] = ChunkMesh.init(self.allocator, cx, sy, cz);
        self.grid[idx].near_lod = target_near_lod(cx, sy, cz, cam);
        self.grid[idx].ao_enabled = Options.current.ambient_occlusion;
        self.built[idx] = false;
        self.in_queue[idx] = false;
    }
    self.col_cx[slot] = cx;
    self.col_cz[slot] = cz;
}

fn retarget_column_slot(self: *WorldRenderer, slot: u32, cx: i32, cz: i32, cam: *const Camera) void {
    assert(self.col_initialized[slot]);
    var sy = self.min_sy;
    while (sy < self.max_sy) : (sy += 1) {
        const idx = self.section_index(slot, sy);
        const sec = &self.grid[idx];
        // Empty CPU data hides the stale GPU mesh until the rebuild completes.
        ChunkMesh.truncate(&sec.opaque_data);
        ChunkMesh.truncate(&sec.trans_data);
        ChunkMesh.truncate(&sec.fluid_data);
        sec.cx = cx;
        sec.sy = sy;
        sec.cz = cz;
        sec.near_lod = target_near_lod(cx, sy, cz, cam);
        sec.ao_enabled = Options.current.ambient_occlusion;
        sec.anim_progress = 1.0;
        sec.first_build = true;
        sec.connectivity = meshing.mesher.all_faces_connected;
        self.built[idx] = false;
        self.in_queue[idx] = false;
    }
    self.col_cx[slot] = cx;
    self.col_cz[slot] = cz;
}

fn free_dormant_slot(self: *WorldRenderer, slot: u32) void {
    assert(!self.col_loaded[slot]);
    assert(self.col_initialized[slot]);
    const base = slot * self.win_sy;
    for (0..self.win_sy) |sy_off| {
        const sec = &self.grid[base + sy_off];
        self.retire_drawn_buffers(sec);
        const released = sec.deinit();
        assert(self.active_chunk_meshes >= released);
        self.active_chunk_meshes -= released;
    }
    self.col_initialized[slot] = false;
}

fn try_free_one_dormant_slot(self: *WorldRenderer) bool {
    const column_count = self.win_dim * self.win_dim;
    for (0..column_count) |slot_usize| {
        const slot: u32 = @intCast(slot_usize);
        if (self.col_initialized[slot] and !self.col_loaded[slot]) {
            self.free_dormant_slot(slot);
            return true;
        }
    }
    return false;
}

fn deinit_column_slot(self: *WorldRenderer, slot: u32) void {
    assert(self.col_initialized[slot]);
    const base = slot * self.win_sy;
    for (0..self.win_sy) |sy_off| {
        const released = self.grid[base + sy_off].deinit();
        assert(self.active_chunk_meshes >= released);
        self.active_chunk_meshes -= released;
        self.built[base + sy_off] = false;
        self.in_queue[base + sy_off] = false;
    }
    self.col_loaded[slot] = false;
    self.col_initialized[slot] = false;
}

/// Hand buffers the GPU may still read to the retired list and leave the section empty, so freeing it does not release memory in use.
fn retire_drawn_buffers(self: *WorldRenderer, sec: *ChunkMesh) void {
    if (Rendering.gfx.api.gpu_fence_passed(sec.drawn_fence)) return;
    inline for (.{ &sec.opaque_data, &sec.trans_data, &sec.fluid_data }) |data| {
        if (data.vertices.capacity > 0 or data.indices.capacity > 0) {
            self.retire(data.*, sec.drawn_fence);
            data.* = .{ .vertices = .empty, .indices = .empty };
        }
    }
}

fn retire(self: *WorldRenderer, data: ChunkMesh.BatchMeshData, fence: u32) void {
    if (self.retired_len == MaxRetired) {
        Rendering.gfx.api.drain_gpu();
        self.collect_retired();
    }
    assert(self.retired_len < MaxRetired);
    self.retired[self.retired_len] = .{ .data = data, .fence = fence };
    self.retired_len += 1;
}

fn collect_retired(self: *WorldRenderer) void {
    const ui_reserve: usize = config.current().render_ui_reserve;
    var i: u32 = 0;
    while (i < self.retired_len) {
        const r = &self.retired[i];
        if (!Rendering.gfx.api.gpu_fence_passed(r.fence)) {
            i += 1;
            continue;
        }
        const avail_bytes = Math.min(
            self.engine.pool_remaining(.render),
            self.engine.pool.capacity() -| self.engine.pool.used,
        );
        if (self.spares_len < MaxSpares and avail_bytes >= ui_reserve) {
            ChunkMesh.truncate(&r.data);
            self.spares[self.spares_len] = r.data;
            self.spares_len += 1;
        } else {
            r.data.deinit(self.allocator);
        }
        self.retired_len -= 1;
        self.retired[i] = self.retired[self.retired_len];
    }
}

/// Immediately reclaim terrain memory or mesh handles so UI overlays recover
/// from fragmentation, tight pool budgets, or backend mesh pressure.
pub fn reclaim_for_ui(self: *WorldRenderer, camera: *const Camera) bool {
    const before_used = self.engine.pool.used;
    const before_meshes = self.active_chunk_meshes;

    if (self.retired_len > 0) {
        Rendering.gfx.api.drain_gpu();
        for (self.retired[0..self.retired_len]) |*r| r.data.deinit(self.allocator);
        self.retired_len = 0;
    }
    while (self.spares_len > 0) {
        self.spares_len -= 1;
        self.spares[self.spares_len].deinit(self.allocator);
    }
    for (&self.job_out) |*out| out.clear_and_free(self.allocator);
    self.job_out_sized = false;
    if (self.job_target != null) self.job_stale = true;

    if (self.engine.pool.used < before_used or self.active_chunk_meshes < before_meshes) return true;

    while (self.try_free_one_dormant_slot() or self.try_evict_farthest(camera, -1.0)) {
        if (self.retired_len > 0) {
            Rendering.gfx.api.drain_gpu();
            for (self.retired[0..self.retired_len]) |*r| r.data.deinit(self.allocator);
            self.retired_len = 0;
        }
        if (self.engine.pool.used < before_used or self.active_chunk_meshes < before_meshes) return true;
    }
    return false;
}

fn queue_unbuilt_sections(self: *WorldRenderer, cam: *const Camera) void {
    @memset(self.in_queue, false);
    var build_idx: u32 = 0;
    const column_count = self.win_dim * self.win_dim;
    for (0..column_count) |slot_usize| {
        const slot: u32 = @intCast(slot_usize);
        if (!self.col_loaded[slot]) continue;
        const cx = self.col_cx[slot];
        const cz = self.col_cz[slot];
        var sy = self.min_sy;
        while (sy < self.max_sy) : (sy += 1) {
            const idx = self.section_index(slot, sy);
            const ref: GridRef = .{ .cx = cx, .cz = cz, .sy = sy };
            if (!self.built[idx] and self.in_sphere(ref)) {
                assert(build_idx < MaxActive);
                self.build_queue[build_idx] = ref;
                self.in_queue[idx] = true;
                build_idx += 1;
            }
        }
    }
    if (build_idx > 1) {
        sort_build_queue(self.build_queue[0..build_idx], cam);
    }
    self.build_cursor = 0;
    self.build_end = build_idx;
}

/// Insert dirty sections directly, falling back to a full rescan on overflow.
fn flush_dirty_sections(self: *WorldRenderer, cam: *const Camera) void {
    assert(self.dirty_buf_len <= self.dirty_buf.len);
    if (self.dirty_preserve_order) {
        self.flush_ordered_dirty_sections(cam);
        return;
    }

    var added: u32 = 0;
    for (self.dirty_buf[0..self.dirty_buf_len]) |ref| {
        const slot = self.find_loaded_slot(ref.cx, ref.cz) orelse continue;
        const idx = self.section_index(slot, ref.sy);
        if (self.built[idx] or !self.in_sphere(ref)) continue;
        if (self.in_queue[idx]) continue;
        if (self.build_end >= MaxActive) {
            self.queue_unbuilt_sections(cam);
            return;
        }
        self.build_queue[self.build_end] = ref;
        self.in_queue[idx] = true;
        self.build_end += 1;
        added += 1;
    }
    if (added > 0 and self.build_end - self.build_cursor > 1) {
        sort_build_queue(self.build_queue[self.build_cursor..self.build_end], cam);
    }
}

/// Move dirty sections ahead of background work while preserving their order.
fn flush_ordered_dirty_sections(self: *WorldRenderer, cam: *const Camera) void {
    var front: [MaxDirtyBuf]GridRef = undefined;
    var front_len: u32 = 0;

    for (self.dirty_buf[0..self.dirty_buf_len]) |ref| {
        const slot = self.find_loaded_slot(ref.cx, ref.cz) orelse continue;
        const idx = self.section_index(slot, ref.sy);
        if (self.built[idx] or !self.in_sphere(ref)) continue;
        if (contains_grid_ref(front[0..front_len], ref)) continue;
        front[front_len] = ref;
        front_len += 1;
    }
    if (front_len == 0) return;

    var reordered: [MaxActive]GridRef = undefined;
    var count: u32 = 0;

    for (front[0..front_len]) |ref| {
        if (count >= MaxActive) {
            self.queue_unbuilt_sections(cam);
            return;
        }
        const slot = self.find_loaded_slot(ref.cx, ref.cz).?;
        reordered[count] = ref;
        self.in_queue[self.section_index(slot, ref.sy)] = true;
        count += 1;
    }

    // Block edits rebuild in their own order, so an unrelated build in progress yields and requeues right behind them.
    if (self.job_target) |target| {
        self.job_target = null;
        if (!contains_grid_ref(front[0..front_len], target) and count < MaxActive) {
            reordered[count] = target;
            count += 1;
        }
    }

    for (self.build_queue[self.build_cursor..self.build_end]) |ref| {
        if (contains_grid_ref(front[0..front_len], ref)) continue;
        if (count >= MaxActive) {
            self.queue_unbuilt_sections(cam);
            return;
        }
        reordered[count] = ref;
        count += 1;
    }

    for (reordered[0..count], 0..) |ref, i| {
        self.build_queue[i] = ref;
    }
    self.build_cursor = 0;
    self.build_end = count;
}

fn try_evict_farthest(self: *WorldRenderer, cam: *const Camera, min_dist_sq: f32) bool {
    var best_dist: f32 = min_dist_sq;
    var best_idx: ?u32 = null;

    const column_count = self.win_dim * self.win_dim;
    for (0..column_count) |slot_usize| {
        const slot: u32 = @intCast(slot_usize);
        if (!self.col_loaded[slot]) continue;
        const cx = self.col_cx[slot];
        const cz = self.col_cz[slot];
        var sy = self.min_sy;
        while (sy < self.max_sy) : (sy += 1) {
            if (self.job_target) |jt| {
                if (jt.cx == cx and jt.cz == cz and jt.sy == sy) continue;
            }
            const idx = self.section_index(slot, sy);
            const sec = &self.grid[idx];
            if (sec.opaque_data.vertices.capacity == 0 and
                sec.trans_data.vertices.capacity == 0 and
                sec.fluid_data.vertices.capacity == 0 and
                sec.@"opaque" == null and
                sec.trans == null and
                sec.fluid == null) continue;
            const ref: GridRef = .{ .cx = cx, .cz = cz, .sy = sy };
            const d = grid_ref_dist_sq(ref, cam);
            if (d > best_dist) {
                best_dist = d;
                best_idx = idx;
            }
        }
    }

    const best = best_idx orelse return false;
    self.retire_drawn_buffers(&self.grid[best]);
    const released = self.grid[best].clear();
    assert(self.active_chunk_meshes >= released);
    self.active_chunk_meshes -= released;
    self.built[best] = false;
    return true;
}

pub fn mark_section_dirty(self: *WorldRenderer, cx: i32, sy: i32, cz: i32) void {
    self.mark_section_dirty_impl(cx, sy, cz, false, false);
}

/// Mark the affected sections for a single block mutation in an order that
/// avoids one-frame gaps at section edges. Removals rebuild neighbors before
/// the owner so newly exposed neighbor faces are hidden by the old owner mesh
/// until the owner rebuild commits. Additions do the inverse.
pub fn mark_block_change_dirty(self: *WorldRenderer, cx: i32, sy: i32, cz: i32, lx: u16, ly: u16, lz: u16, removing: bool) void {
    if (removing) {
        self.mark_block_neighbor_sections_dirty(cx, sy, cz, lx, ly, lz);
        self.mark_section_dirty_impl(cx, sy, cz, true, true);
    } else {
        self.mark_section_dirty_impl(cx, sy, cz, true, true);
        self.mark_block_neighbor_sections_dirty(cx, sy, cz, lx, ly, lz);
    }
}

fn mark_block_neighbor_sections_dirty(self: *WorldRenderer, cx: i32, sy: i32, cz: i32, lx: u16, ly: u16, lz: u16) void {
    assert(lx < core.world_dims.chunk_size);
    assert(ly < core.world_dims.chunk_size);
    assert(lz < core.world_dims.chunk_size);
    if (lx == 0) self.mark_section_dirty_impl(cx - 1, sy, cz, true, true);
    if (lx == 15) self.mark_section_dirty_impl(cx + 1, sy, cz, true, true);
    if (lz == 0) self.mark_section_dirty_impl(cx, sy, cz - 1, true, true);
    if (lz == 15) self.mark_section_dirty_impl(cx, sy, cz + 1, true, true);
    if (ly == 0) self.mark_section_dirty_impl(cx, sy - 1, cz, true, true);
    if (ly == 15) self.mark_section_dirty_impl(cx, sy + 1, cz, true, true);
}

fn mark_section_dirty_impl(self: *WorldRenderer, cx: i32, sy: i32, cz: i32, track_queued: bool, preserve_order: bool) void {
    if (sy < self.min_sy or sy >= self.max_sy) return;
    self.rain.mark_dirty();
    const slot = self.find_loaded_slot(cx, cz) orelse return;
    const idx = self.section_index(slot, sy);
    self.built[idx] = false;
    if (self.job_target) |target| {
        if (target.cx == cx and target.cz == cz and target.sy == sy) self.job_stale = true;
    }
    if (self.in_queue[idx] and !track_queued) return;
    self.record_dirty_ref(.{ .cx = cx, .cz = cz, .sy = sy }, preserve_order);
}

fn record_dirty_ref(self: *WorldRenderer, ref: GridRef, preserve_order: bool) void {
    assert(self.dirty_buf_len <= self.dirty_buf.len);
    if (!self.dirty_overflow) {
        if (contains_grid_ref(self.dirty_buf[0..self.dirty_buf_len], ref)) {
            if (preserve_order) self.dirty_preserve_order = true;
            return;
        }
        if (self.dirty_buf_len < MaxDirtyBuf) {
            self.dirty_buf[self.dirty_buf_len] = ref;
            self.dirty_buf_len += 1;
            if (preserve_order) self.dirty_preserve_order = true;
        } else {
            self.dirty_overflow = true;
            if (preserve_order) self.dirty_preserve_order = true;
        }
    }
}

fn contains_grid_ref(haystack: []const GridRef, needle: GridRef) bool {
    for (haystack) |ref| {
        if (ref.cx == needle.cx and ref.cz == needle.cz and ref.sy == needle.sy) return true;
    }
    return false;
}

fn apply_ao_toggle(self: *WorldRenderer) void {
    const target = Options.current.ambient_occlusion;
    const column_count = self.win_dim * self.win_dim;
    for (0..column_count) |slot_usize| {
        const slot: u32 = @intCast(slot_usize);
        if (!self.col_loaded[slot]) continue;
        const cx = self.col_cx[slot];
        const cz = self.col_cz[slot];
        var sy = self.min_sy;
        while (sy < self.max_sy) : (sy += 1) {
            const idx = self.section_index(slot, sy);
            const sec = &self.grid[idx];
            if (sec.ao_enabled != target) {
                sec.ao_enabled = target;
                self.mark_section_dirty(cx, sy, cz);
            }
        }
    }
    self.applied_ao = target;
}

fn apply_fancy_leaves_toggle(self: *WorldRenderer, cam: *const Camera) void {
    self.refresh_lod_states(cam);
    self.applied_fancy_leaves = Options.current.fancy_leaves;
    self.lod_check_x = cam.x;
    self.lod_check_y = cam.y;
    self.lod_check_z = cam.z;
}

fn refresh_lod_states(self: *WorldRenderer, cam: *const Camera) void {
    const column_count = self.win_dim * self.win_dim;
    for (0..column_count) |slot_usize| {
        const slot: u32 = @intCast(slot_usize);
        if (!self.col_loaded[slot]) continue;
        const cx = self.col_cx[slot];
        const cz = self.col_cz[slot];
        var sy = self.min_sy;
        while (sy < self.max_sy) : (sy += 1) {
            const target = target_near_lod(cx, sy, cz, cam);
            const sec = &self.grid[self.section_index(slot, sy)];
            if (sec.near_lod != target) {
                sec.near_lod = target;
                self.mark_section_dirty(cx, sy, cz);
            }
        }
    }
}

fn sort_build_queue(queue: []GridRef, cam: *const Camera) void {
    std.sort.pdq(GridRef, queue, cam, grid_ref_less_than);
}

fn in_sphere(self: *const WorldRenderer, ref: GridRef) bool {
    const dx = @as(f32, @floatFromInt(ref.cx * 16)) + 8.0 - self.sphere_center[0];
    const dy = @as(f32, @floatFromInt(ref.sy * 16)) + 8.0 - self.sphere_center[1];
    const dz = @as(f32, @floatFromInt(ref.cz * 16)) + 8.0 - self.sphere_center[2];
    return dx * dx + dy * dy + dz * dz <= self.sphere_radius_sq;
}

fn grid_ref_dist_sq(ref: GridRef, cam: *const Camera) f32 {
    const wx: f32 = @as(f32, @floatFromInt(ref.cx * 16)) + 8.0;
    const wy: f32 = @as(f32, @floatFromInt(ref.sy * 16)) + 8.0;
    const wz: f32 = @as(f32, @floatFromInt(ref.cz * 16)) + 8.0;
    return cam.distance_sq(wx, wy, wz);
}

fn target_near_lod(cx: i32, sy: i32, cz: i32, cam: *const Camera) bool {
    if (!Options.current.fancy_leaves) return false;
    const lod_near_radius: f32 = @floatFromInt(config.current().lod_near_radius_blocks);
    const lod_near_radius_sq = lod_near_radius * lod_near_radius;
    return grid_ref_dist_sq(.{ .cx = cx, .sy = sy, .cz = cz }, cam) <= lod_near_radius_sq;
}

fn grid_ref_less_than(cam: *const Camera, a: GridRef, b: GridRef) bool {
    return grid_ref_dist_sq(a, cam) < grid_ref_dist_sq(b, cam);
}

fn camera_chunk(pos: f32) i32 {
    const v = Math.floor(pos / 16.0);
    if (!std.math.isFinite(v) or v < -2147483648.0 or v >= 2147483648.0) return 0;
    return @intFromFloat(v);
}

/// Fog for terrain and the entities drawn among it.
pub fn terrain_fog(camera: *const Camera) Rendering.FogState {
    const submerged = collision.liquid_at_point(camera.x, camera.y, camera.z);
    const c = switch (submerged orelse .water) {
        .water => if (submerged != null) Colors.game_underwater else Colors.game_daytime,
        .lava => Colors.game_underlava,
    };
    const fog_end: f32 = switch (submerged orelse .water) {
        .water => if (submerged != null) 16.0 else blk: {
            const rd: f32 = @floatFromInt(Options.capped_render_distance());
            break :blk Math.max(rd * 16.0 - 16.0, 16.0);
        },
        .lava => 2.0,
    };
    const fog_start: f32 = if (submerged != null) 0.0 else fog_end * 0.4;
    return .{
        .enabled = Options.current.fog or submerged != null,
        .near = Camera.near_plane,
        .far = Camera.far_plane,
        .start = fog_start,
        .end = fog_end,
        .color = .{
            @as(f32, @floatFromInt(c.r)) / 255.0,
            @as(f32, @floatFromInt(c.g)) / 255.0,
            @as(f32, @floatFromInt(c.b)) / 255.0,
        },
    };
}

test "world renderer honors render UI reserve, lazy mesh handles, and UI reclaim" {
    if (!caps.render.headless) return error.SkipZigTest;

    const NoopState = struct {
        fn init(_: *anyopaque, _: *ae.Engine) anyerror!void {}
        fn deinit(_: *anyopaque, _: *ae.Engine) void {}
        fn tick(_: *anyopaque, _: *ae.Engine) anyerror!void {}
        fn update(_: *anyopaque, _: *ae.Engine, _: f32, _: *const ae.Util.BudgetContext) anyerror!void {}
    };

    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try temp.dir.realPath(std.testing.io, &path_buf);
    var environ = std.process.Environ.Map.init(std.testing.allocator);
    defer environ.deinit();

    try environ.put("XDG_DATA_HOME", path_buf[0..path_len]);

    const ui_reserve: usize = config.current().render_ui_reserve;
    // Leave only tight terrain headroom above render_ui_reserve so dense chunks trigger capping.
    const render_budget = ui_reserve + 2 * 1024 * 1024;
    const backing = try std.testing.allocator.alignedAlloc(u8, .fromByteUnits(64), render_budget + 512 * 1024);
    defer std.testing.allocator.free(backing);

    var engine: ae.Engine = undefined;
    var ctx: u8 = 0;
    const state = ae.Core.State{ .ptr = &ctx, .tab = &.{
        .init = NoopState.init,
        .deinit = NoopState.deinit,
        .tick = NoopState.tick,
        .update = NoopState.update,
        .draw = NoopState.update,
    } };
    const engine_cfg = ae.Engine.Config{
        .app_name = "world-ui-reserve-test",
        .memory = .{ .render = render_budget, .audio = 64 * 1024, .frame = 64 * 1024, .user = 64 * 1024 },
    };
    try engine.init(std.testing.io, &environ, backing, &engine_cfg, &state);
    defer engine.deinit();

    World.saver.io = std.testing.io;
    const dims = core.world_dims.WorldDims.init(128, 64, 128);
    try World.provider.init_fixed_in_place(std.testing.allocator, dims, 0);
    defer World.provider.deinit();

    // Populate the lower half with checkerboard stone (opaque-only, dense quads); leave the upper half air.
    for (0..dims.length) |x| {
        for (0..dims.depth) |z| {
            for (0..32) |y| {
                if (((x ^ y ^ z) & 1) == 0) {
                    World.provider.apply_block(@intCast(x), @intCast(y), @intCast(z), .stone);
                }
            }
        }
    }
    World.set_load_status(.complete);
    defer World.set_load_status(.loading);

    const saved_rd = Options.current.render_distance;
    Options.current.render_distance = 4;
    defer Options.current.render_distance = saved_rd;

    var camera = Camera.init(64.0, 40.0, 64.0);
    const renderer = try std.testing.allocator.create(WorldRenderer);
    defer std.testing.allocator.destroy(renderer);

    const dummy_tex = &Rendering.Texture.Default;
    try renderer.init_in_place(
        &engine,
        engine.allocator(.render),
        std.testing.io,
        dummy_tex,
        dummy_tex,
        dummy_tex,
        dummy_tex,
        TextureAtlas.init_grid(16, 16),
        &camera,
    );
    defer renderer.deinit();

    // Drive chunk builds past the reserve wall and verify neither logical nor physical free space breaches it.
    var steps: u32 = 0;
    while (steps < 4000) : (steps += 1) {
        const progress = renderer.build_step(&camera);
        if (progress == .idle) break;
    }

    const avail = Math.min(
        engine.pool_remaining(.render),
        engine.pool.capacity() -| engine.pool.used,
    );
    try std.testing.expect(avail >= ui_reserve);
    try std.testing.expect(renderer.active_chunk_meshes > 0);
    // Upper half is all-air and lower half is opaque-only, so lazy handles stay far below 3 per section.
    var initialized_sections: u32 = 0;
    for (renderer.col_initialized) |is_init| {
        if (is_init) initialized_sections += renderer.win_sy;
    }
    try std.testing.expect(renderer.active_chunk_meshes < initialized_sections);

    const used_before = engine.pool.used;
    const meshes_before = renderer.active_chunk_meshes;
    try std.testing.expect(renderer.reclaim_for_ui(&camera));
    try std.testing.expect(engine.pool.used < used_before or renderer.active_chunk_meshes < meshes_before);
}
