// Portions adapted from ClassiCube (https://github.com/ClassiCube/ClassiCube) by UnknownShadow200.
// - Dig animation: primarily from wiki algorithm descriptions
//   (https://github.com/ClassiCube/ClassiCube/wiki/Dig-animation-details)
// - First-person arm box, UV layout, and empty-hand swing: adapted from
//   src/HeldBlockRenderer.c and src/Model.c (Model_RenderArm, Model_DrawArmPart, BoxDesc_BuildBox).
// - Physics & view-bob: cross-referenced in part from source code.
// See THIRD_PARTY_NOTICES.md for the full BSD 3-Clause license text.
//
// Ported to Zig for CrossCraft (GPLv2; uses separate Aether-Engine).
// Modifications Copyright (c) 2026 CrossCraft
const std = @import("std");
const ae = @import("aether");
const Block = @import("core").blocks.Block;
const Vertex = @import("aether").Rendering.Vertex;
const capabilities = @import("capabilities");
const TextureAtlas = @import("../graphics/TextureAtlas.zig").TextureAtlas;
const Camera = @import("Camera.zig");
const face_mod = @import("meshing").face;

const assert = std.debug.assert;
const caps = capabilities.ClientType(ae);
const Math = ae.Math;
const Rendering = ae.Rendering;

const Face = face_mod.Face;

// emit_face stores a unit cube in [0, 2048] SNORM16 units.
const WorldUnitScale: f32 = 16.0;
const HeldScale: f32 = 0.4;

// Camera-relative pose in view space.
const Yaw: f32 = std.math.pi / 4.0;
const BaseX: f32 = 0.56;
const BaseY: f32 = -0.52;
const BaseZ: f32 = -0.72;
const HeldYLift: f32 = 0.1;

// Right arm dimensions (4x12x4 skin pixels = 0.25x0.75x0.25 blocks) in SNORM16.
const ArmHalfW: i16 = 256;
const ArmHalfH: i16 = 768;

// Empty-hand YZX rotation and view-space position fitted to reference screenshot.
const ArmRotX: f32 = -26.87 * std.math.pi / 180.0;
const ArmRotY: f32 = -68.25 * std.math.pi / 180.0;
const ArmRotZ: f32 = 127.31 * std.math.pi / 180.0;
const ArmBaseX: f32 = 0.6170;
const ArmBaseY: f32 = -0.6408;
const ArmBaseZ: f32 = -0.8117;

const PlacePeriod: f32 = 0.25;
const DigPeriod: f32 = 0.35;
const SwingAmplitudeY: f32 = -0.4;
const DigAmpX: f32 = -0.4;
const DigAmpY: f32 = 0.2;
const DigAmpZ: f32 = -0.2;
const DigYawRad: f32 = 80.0 * std.math.pi / 180.0;
const DigPitchRad: f32 = -20.0 * std.math.pi / 180.0;

const QuadCapacity: usize = 6;
const VertCapacity: usize = QuadCapacity * 6;
const VertsPerQuad: usize = if (Rendering.mesh.indexing_enabled) 4 else 6;
const Sentinel: Block = @fromBackingInt(@intCast(0xFF));

// Dual directional weights solved from face.zig's axis shades (+Y=1.0, +-Z=0.8, +-X=0.6, -Y=0.5).
const LightAmbient: f32 = 0.5;
const Light0 = [3]f32{ 0.1, 0.25, -0.3 };
const Light1 = [3]f32{ -0.1, 0.25, 0.3 };

const SwingKind = enum { idle, place, dig };

const BlockHand = @This();

const hand_near_plane: f32 = caps.render.hand_near_plane;
const hand_far_plane: f32 = caps.render.hand_far_plane;

atlas: TextureAtlas,
mesh_data: Rendering.MeshDataType(Vertex),
mesh: Rendering.MeshType(Vertex),
cached_block: Block,
pending_block: Block,
cached_shadowed: bool,
swing_kind: SwingKind,
swing_time: f32,
swing_period: f32,
prev_swing_y: f32,
allocator: std.mem.Allocator,

pub fn init(allocator: std.mem.Allocator, atlas: TextureAtlas) !BlockHand {
    var self: BlockHand = .{
        .atlas = atlas,
        .mesh_data = try Rendering.MeshDataType(Vertex).init(allocator),
        .mesh = try Rendering.MeshType(Vertex).init(&.{}),
        .cached_block = Sentinel,
        .pending_block = Sentinel,
        .cached_shadowed = false,
        .swing_kind = .idle,
        .swing_time = 0,
        .swing_period = 0,
        .prev_swing_y = 0,
        .allocator = allocator,
    };
    try self.mesh_data.ensure_quad_capacity(allocator, QuadCapacity);
    return self;
}

pub fn deinit(self: *BlockHand) void {
    self.mesh.deinit();
    self.mesh_data.deinit(self.allocator);
    self.* = undefined;
}

pub fn trigger_dig(self: *BlockHand) void {
    self.swing_kind = .dig;
    self.swing_period = DigPeriod;
    self.swing_time = 0;
    self.prev_swing_y = 0;
}

pub fn trigger_place(self: *BlockHand) void {
    self.swing_kind = .place;
    self.swing_period = PlacePeriod;
    self.swing_time = 0;
    self.prev_swing_y = 0;
}

pub fn update(self: *BlockHand, dt: f32, current_block: Block, shadowed: bool, camera: *const Camera) void {
    assert(dt >= 0);

    var rebuilt = false;

    if (self.cached_block == Sentinel) {
        self.rebuild(current_block);
        self.cached_block = current_block;
        self.pending_block = current_block;
        self.cached_shadowed = shadowed;
        rebuilt = true;
    } else {
        // Defer tint changes during a dig; its completion catches up.
        if (shadowed != self.cached_shadowed and self.swing_kind != .dig) {
            self.cached_shadowed = shadowed;
        }

        if (current_block != self.pending_block) {
            self.pending_block = current_block;
            if (self.swing_kind == .idle) {
                self.swing_kind = .place;
                self.swing_period = PlacePeriod;
                self.swing_time = 0;
                self.prev_swing_y = 0;
            } else {
                self.swing_kind = .place;
                self.swing_period = PlacePeriod;
                self.swing_time = PlacePeriod * 0.5;
                self.prev_swing_y = SwingAmplitudeY;
            }
        }

        if (self.swing_kind != .idle) {
            self.swing_time += dt;

            if (self.swing_time >= self.swing_period) {
                if (self.cached_block != self.pending_block) {
                    self.rebuild(self.pending_block);
                    self.cached_block = self.pending_block;
                    rebuilt = true;
                }
                self.cached_shadowed = shadowed;
                self.swing_kind = .idle;
                self.swing_time = 0;
                self.prev_swing_y = 0;
            } else if (self.swing_kind == .place) {
                // Swap blocks as the place swing starts rising from its trough.
                const t = self.swing_time / self.swing_period;
                const swing_y = SwingAmplitudeY * Math.sin(t * std.math.pi);
                if (swing_y > self.prev_swing_y and self.cached_block != self.pending_block) {
                    self.rebuild(self.pending_block);
                    self.cached_block = self.pending_block;
                    self.cached_shadowed = shadowed;
                    rebuilt = true;
                }
                self.prev_swing_y = swing_y;
            }
        }
    }

    const is_arm = self.cached_block.is_air();
    const is_cross = !is_arm and self.cached_block.mesh_props().cross;
    const apply_shadow = self.cached_shadowed and (is_arm or !self.cached_block.mesh_props().emits_light);

    const anim = self.compute_anim();
    const base_rot = Math.Mat4.rotation_x(anim.pitch)
        .mul(Math.Mat4.rotation_y(Yaw + anim.yaw))
        .mul(Math.Mat4.rotation_x(-camera.pitch))
        .mul(Math.Mat4.rotation_y(camera.yaw));
    const rot = if (is_arm)
        Math.Mat4.rotation_y(ArmRotY)
            .mul(Math.Mat4.rotation_z(ArmRotZ))
            .mul(Math.Mat4.rotation_x(ArmRotX))
            .mul(base_rot)
    else
        base_rot;

    // Matches rebuild quad order: x_neg, x_pos, y_neg, y_pos, z_neg, z_pos.
    // Cross sprites share the upward normal (+Y, row 1) across all 4 quads.
    const face_axes = [6]struct { row: usize, sign: f32 }{
        .{ .row = 0, .sign = -1.0 },
        .{ .row = 0, .sign = 1.0 },
        .{ .row = 1, .sign = -1.0 },
        .{ .row = 1, .sign = 1.0 },
        .{ .row = 2, .sign = -1.0 },
        .{ .row = 2, .sign = 1.0 },
    };
    const axes = if (is_cross) face_axes[3..4] else face_axes[0..6];
    const verts_per_group: usize = if (is_cross) 4 * VertsPerQuad else VertsPerQuad;
    const verts = self.mesh_data.vertices.items;
    assert(verts.len == axes.len * verts_per_group);

    var dirty = rebuilt;
    for (axes, 0..) |fa, i| {
        const nx = rot.data[fa.row][0] * fa.sign;
        const ny = rot.data[fa.row][1] * fa.sign;
        const nz = rot.data[fa.row][2] * fa.sign;
        const d0 = Math.max(0.0, (nx * Light0[0]) + (ny * Light0[1]) + (nz * Light0[2]));
        const d1 = Math.max(0.0, (nx * Light1[0]) + (ny * Light1[1]) + (nz * Light1[2]));
        const shade_f = Math.min(1.0, LightAmbient + d0 + d1);
        const c: u32 = @intFromFloat(Math.round(shade_f * 255.0));
        const base_col: u32 = 0xFF000000 | (c << 16) | (c << 8) | c;
        const col: u32 = if (apply_shadow) face_mod.apply_shadow(base_col) else base_col;
        const base = i * verts_per_group;
        if (rebuilt or verts[base].color != col) {
            for (verts[base .. base + verts_per_group]) |*v| v.color = col;
            dirty = true;
        }
    }

    if (dirty) self.mesh.update(&self.mesh_data);
}

fn rebuild(self: *BlockHand, block: Block) void {
    self.mesh_data.clear_retaining_capacity();
    if (block.is_air()) {
        // Classic 64x32 right-arm box centered at origin, facing -Z (front = -Z, outer = +X).
        const tu40: i16 = @intCast(40 * 32767 / 64);
        const tu44: i16 = @intCast(44 * 32767 / 64);
        const tu48: i16 = @intCast(48 * 32767 / 64);
        const tu52: i16 = @intCast(52 * 32767 / 64);
        const tu56: i16 = @intCast(56 * 32767 / 64);
        const tv16: i16 = @intCast(16 * 32767 / 32);
        const tv20: i16 = @intCast(20 * 32767 / 32);
        const tv32: i16 = 32767;

        const px: i16 = -ArmHalfW;
        const px1: i16 = ArmHalfW;
        const py: i16 = -ArmHalfH;
        const py1: i16 = ArmHalfH;
        const pz: i16 = -ArmHalfW;
        const pz1: i16 = ArmHalfW;

        // Emitted in Face order (x_neg, x_pos, y_neg, y_pos, z_neg, z_pos) to share update()'s shading loop.
        const ArmFace = struct { pos: [4][3]i16, uv: [4][2]i16 };
        const arm_faces = [_]ArmFace{
            .{
                .pos = .{ .{ px, py, pz1 }, .{ px, py, pz }, .{ px, py1, pz }, .{ px, py1, pz1 } },
                .uv = .{ .{ tu52, tv32 }, .{ tu48, tv32 }, .{ tu48, tv20 }, .{ tu52, tv20 } },
            },
            .{
                .pos = .{ .{ px1, py, pz }, .{ px1, py, pz1 }, .{ px1, py1, pz1 }, .{ px1, py1, pz } },
                .uv = .{ .{ tu44, tv32 }, .{ tu40, tv32 }, .{ tu40, tv20 }, .{ tu44, tv20 } },
            },
            .{
                .pos = .{ .{ px, py, pz1 }, .{ px1, py, pz1 }, .{ px1, py, pz }, .{ px, py, pz } },
                .uv = .{ .{ tu52, tv16 }, .{ tu48, tv16 }, .{ tu48, tv20 }, .{ tu52, tv20 } },
            },
            .{
                .pos = .{ .{ px, py1, pz }, .{ px1, py1, pz }, .{ px1, py1, pz1 }, .{ px, py1, pz1 } },
                .uv = .{ .{ tu48, tv20 }, .{ tu44, tv20 }, .{ tu44, tv16 }, .{ tu48, tv16 } },
            },
            .{
                .pos = .{ .{ px, py, pz }, .{ px1, py, pz }, .{ px1, py1, pz }, .{ px, py1, pz } },
                .uv = .{ .{ tu48, tv32 }, .{ tu44, tv32 }, .{ tu44, tv20 }, .{ tu48, tv20 } },
            },
            .{
                .pos = .{ .{ px1, py, pz1 }, .{ px, py, pz1 }, .{ px, py1, pz1 }, .{ px1, py1, pz1 } },
                .uv = .{ .{ tu56, tv32 }, .{ tu52, tv32 }, .{ tu52, tv20 }, .{ tu56, tv20 } },
            },
        };

        for (arm_faces) |af| {
            self.mesh_data.add_quad_assume_capacity(
                .{ .pos = af.pos[0], .uv = af.uv[0], .color = 0 },
                .{ .pos = af.pos[3], .uv = af.uv[3], .color = 0 },
                .{ .pos = af.pos[2], .uv = af.uv[2], .color = 0 },
                .{ .pos = af.pos[1], .uv = af.uv[1], .color = 0 },
            );
        }

        assert(self.mesh_data.vertices.items.len <= VertCapacity);
        return;
    }

    const p = block.mesh_props();
    if (p.cross) {
        const tile = block.face_tile(.y_pos);
        face_mod.emit_cross(&self.mesh_data, 0, 0, 0, tile, &self.atlas, false);
    } else {
        const is_slab = p.slab;
        const faces = [_]Face{ .x_neg, .x_pos, .y_neg, .y_pos, .z_neg, .z_pos };
        for (faces) |face| {
            const tile = block.face_tile(face);
            if (is_slab) {
                face_mod.emit_slab_face(&self.mesh_data, face, 0, 0, 0, tile, &self.atlas, false);
            } else {
                face_mod.emit_face(&self.mesh_data, face, 0, 0, 0, tile, &self.atlas, false);
            }
        }
    }

    assert(self.mesh_data.vertices.items.len <= VertCapacity);
}

pub fn draw(
    self: *BlockHand,
    terrain: *const Rendering.Texture,
    char_tex: *const Rendering.Texture,
    camera: *const Camera,
    base: *const Rendering.RenderState,
) void {
    if (self.cached_block == Sentinel or self.mesh_data.vertices.items.len == 0) return;

    const is_arm = self.cached_block.is_air();
    Rendering.gfx.api.clear_depth();

    var state = base.*;
    state.texture = if (is_arm) char_tex.handle else terrain.handle;
    const hand_fov: f32 = 70.0 * std.math.pi / 180.0;
    if (camera.fov != hand_fov) state.proj = projection(hand_fov);
    Rendering.set_state(&state);

    const anim = self.compute_anim();
    const rot_x = Math.Mat4.rotation_x(anim.pitch);
    const rot_y = Math.Mat4.rotation_y(Yaw + anim.yaw);
    const view_rx_inv = Math.Mat4.rotation_x(-camera.pitch);
    const view_ry_inv = Math.Mat4.rotation_y(camera.yaw);
    const view_t_inv = Math.Mat4.translation(camera.x, camera.y, camera.z);

    const model = if (is_arm) blk: {
        const sca = Math.Mat4.scaling(WorldUnitScale, WorldUnitScale, WorldUnitScale);
        // ClassiCube Model_DrawArmPart uses YZX local rotation order.
        const arm_rot = Math.Mat4.rotation_y(ArmRotY)
            .mul(Math.Mat4.rotation_z(ArmRotZ))
            .mul(Math.Mat4.rotation_x(ArmRotX));
        const trans = Math.Mat4.translation(
            ArmBaseX + anim.dx - camera.bob_hor,
            ArmBaseY + anim.dy - camera.bob_ver,
            ArmBaseZ + anim.dz - camera.bob_hor,
        );
        break :blk sca
            .mul(arm_rot)
            .mul(rot_x)
            .mul(rot_y)
            .mul(trans)
            .mul(view_rx_inv)
            .mul(view_ry_inv)
            .mul(view_t_inv);
    } else blk: {
        const held_p = self.cached_block.mesh_props();
        const y_lift: f32 = if (held_p.slab or held_p.cross) HeldYLift else 0;
        const scale = WorldUnitScale * HeldScale;
        const half: f32 = HeldScale * 0.5;
        const sca = Math.Mat4.scaling(scale, scale, scale);
        const center = Math.Mat4.translation(-half, -half, -half);
        const trans = Math.Mat4.translation(
            BaseX + anim.dx - camera.bob_hor,
            BaseY + anim.dy + y_lift - camera.bob_ver,
            BaseZ + anim.dz - camera.bob_hor,
        );
        break :blk sca
            .mul(center)
            .mul(rot_x)
            .mul(rot_y)
            .mul(trans)
            .mul(view_rx_inv)
            .mul(view_ry_inv)
            .mul(view_t_inv);
    };
    self.mesh.draw(&model);
}

fn projection(fov: f32) Math.Mat4 {
    const screen_w = Rendering.gfx.surface.get_width();
    const screen_h = Rendering.gfx.surface.get_height();
    const aspect: f32 = @as(f32, @floatFromInt(screen_w)) / @as(f32, @floatFromInt(screen_h));
    return Math.Mat4.perspective_fov_rh(fov, aspect, hand_near_plane, hand_far_plane);
}

const Anim = struct {
    dx: f32,
    dy: f32,
    dz: f32,
    yaw: f32,
    pitch: f32,
};

fn compute_anim(self: *const BlockHand) Anim {
    if (self.swing_kind == .idle) return .{ .dx = 0, .dy = 0, .dz = 0, .yaw = 0, .pitch = 0 };

    const t = self.swing_time / self.swing_period;

    if (self.swing_kind == .place) {
        return .{
            .dx = 0,
            .dy = SwingAmplitudeY * Math.sin(t * std.math.pi),
            .dz = 0,
            .yaw = 0,
            .pitch = 0,
        };
    }

    const s = @sqrt(t) * std.math.pi;
    return .{
        .dx = DigAmpX * Math.sin(s),
        .dy = DigAmpY * Math.sin(2.0 * s),
        .dz = DigAmpZ * Math.sin(t * std.math.pi),
        .yaw = DigYawRad * Math.sin(s),
        .pitch = DigPitchRad * Math.sin(t * t * std.math.pi),
    };
}
