// Portions adapted from ClassiCube (https://github.com/ClassiCube/ClassiCube) by UnknownShadow200.
// - Dig animation: primarily from wiki algorithm descriptions
//   (https://github.com/ClassiCube/ClassiCube/wiki/Dig-animation-details)
// - Physics & view-bob: cross-referenced in part from source code.
// See THIRD_PARTY_NOTICES.md for the full BSD 3-Clause license text.
//
// Ported to Zig for CrossCraft (GPLv2; uses separate Aether-Engine).
// Modifications Copyright (c) 2026 CrossCraft
const std = @import("std");
const ae = @import("aether");
const core = @import("core");
const capabilities = @import("capabilities");
const Camera = @import("Camera.zig");
const bindings = @import("bindings.zig");
const collision = @import("collision.zig");
const UiDrawList = @import("../ui/UiDrawList.zig");
const Colors = @import("../graphics/Color.zig");
const ParticleSystem = @import("../world/ParticleSystem.zig");
const BlockHand = @import("BlockHand.zig");
const SoundManager = @import("../SoundManager.zig");
const Face = @import("meshing").face.Face;
const Options = @import("../Options.zig");

const assert = std.debug.assert;
const caps = capabilities.ClientType(ae);
const Math = ae.Math;
const Rendering = ae.Rendering;
const input = ae.Core.input;

const World = core.World;
const Block = core.blocks.Block;
const proto = core.protocol;

const Scaling = ae.Ui.Scaling;
const layout = ae.Ui.layout;
const blocks = core.blocks;

const PrevInputs = struct {
    inventory_toggle: input.ButtonState = .released,
    noclip: input.ButtonState = .released,
    jump: input.ButtonState = .released,
    break_: input.ButtonState = .released,
    place: input.ButtonState = .released,
    pick_block: input.ButtonState = .released,
    shoulder_r: input.ButtonState = .released,
    shoulder_l: input.ButtonState = .released,
    playerlist: input.ButtonState = .released,
    hud_toggle: input.ButtonState = .released,
    rain_toggle: input.ButtonState = .released,
    chat_open: input.ButtonState = .released,
    chat_cmd: input.ButtonState = .released,
    hotbar_left: input.ButtonState = .released,
    hotbar_right: input.ButtonState = .released,
    hotbar_slot: [9]input.ButtonState = @splat(.released),
};

fn rising_edge(prev: input.ButtonState, cur: input.ButtonState) bool {
    return prev == .released and cur == .pressed;
}

pub const RaycastHit = struct {
    x: u16,
    y: u16,
    z: u16,
    // Empty voxel immediately before the hit, used for placement.
    place_x: u16,
    place_y: u16,
    place_z: u16,
    has_place: bool,
};

pub const FlyTapEvent = enum {
    double,
    triple,
};

pub const Reach: f32 = 5.0;

pub const HotbarSlots: u8 = 9;

pub const HotbarSlot = struct {
    block: Block = .air,
    count: u8 = 0,
};

const DefaultHotbar: [HotbarSlots]HotbarSlot = .{
    .{ .block = .stone, .count = 1 },
    .{ .block = .cobblestone, .count = 1 },
    .{ .block = .brick, .count = 1 },
    .{ .block = .dirt, .count = 1 },
    .{ .block = .planks, .count = 1 },
    .{ .block = .log, .count = 1 },
    .{ .block = .leaves, .count = 1 },
    .{ .block = .glass, .count = 1 },
    .{ .block = .slab, .count = 1 },
};

const HotbarTexX: i16 = 0;
const HotbarTexY: i16 = 0;
const HotbarW: i16 = 182;
const HotbarH: i16 = 22;
const SelectorTexX: i16 = 0;
const SelectorTexY: i16 = 22;
const SelectorSize: i16 = 24;
const HotbarSlotStride: i16 = 20;
// Keep HUD quads away from the PSP depth edge.
const HotbarBgLayer: u8 = 250;
const SelectorLayer: u8 = 251;
const HeartBgLayer: u8 = 249;
const HeartFlashFillLayer: u8 = 250;
const HeartFillLayer: u8 = 251;
const BubbleLayer: u8 = 251;
const StatusTextLayer: u8 = 252;
const StatusRowX: i16 = -91;
const StatusRowY: i16 = -25;
const AirRowY: i16 = -35;
const StatusIconCount: i16 = 10;
const StatusIconStride: i16 = 8;
const StatusIconSize: i16 = 9;
const HeartBgTexX: i16 = 16;
const HeartBgFlashTexX: i16 = 25;
const HeartFullTexX: i16 = 52;
const HeartHalfTexX: i16 = 61;
const HeartFullFlashTexX: i16 = 70;
const HeartHalfFlashTexX: i16 = 79;
const LowHealthThreshold: u8 = 4;
const InvulnDurationTicks: u8 = 20;
const InvulnBlinkCutoffTicks: u8 = 10;
const BubbleFullTexX: i16 = 16;
const BubblePoppedTexX: i16 = 25;
const BubbleTexY: i16 = 18;
const BubblePopTicks: u8 = 2;

const HotbarScrollDeadband: f32 = 0.5;
const HotbarTouchPadY: f32 = 4.0;

pub fn hotbar_slot_at_canvas_point(
    canvas_x: f32,
    canvas_y: f32,
    surface_w: u32,
    surface_h: u32,
    hud_y_shift: i16,
) ?u8 {
    if (surface_w == 0 or surface_h == 0) return null;
    if (!std.math.isFinite(canvas_x) or !std.math.isFinite(canvas_y)) return null;

    const scale = Scaling.compute(surface_w, surface_h);
    assert(scale >= 1);
    const scale_f: f32 = @floatFromInt(scale);
    const lx = canvas_x / scale_f;
    const ly = canvas_y / scale_f;

    const log_w: i32 = @intCast(layout.logical_width(surface_w, scale));
    const log_h: i32 = @intCast(layout.logical_height(surface_h, scale));
    const ref_x: f32 = @floatFromInt(@divTrunc(log_w, 2));
    const ref_y: f32 = @floatFromInt(log_h);

    const x0 = ref_x - @as(f32, @floatFromInt(@divTrunc(HotbarW, 2)));
    const x1 = x0 + @as(f32, @floatFromInt(HotbarW));
    const y1 = ref_y - 1.0 - @as(f32, @floatFromInt(hud_y_shift));
    const y0 = y1 - @as(f32, @floatFromInt(HotbarH));
    if (lx < x0 or lx >= x1 or ly < y0 - HotbarTouchPadY or ly > Math.min(ref_y, y1 + HotbarTouchPadY)) {
        return null;
    }

    const rel = lx - (x0 + 1.0);
    const slot_f = Math.floor(rel / @as(f32, @floatFromInt(HotbarSlotStride)));
    const slot_i: i32 = @intFromFloat(Math.clamp(slot_f, 0.0, @as(f32, @floatFromInt(HotbarSlots - 1))));
    assert(slot_i >= 0 and slot_i < HotbarSlots);
    return @intCast(slot_i);
}

const LookPixelToRad: f32 = 0.002;

const Player = @This();

// Client-side collision prediction until a placed block round-trips.
const PendingBlock = struct {
    x: u16,
    y: u16,
    z: u16,
    block: Block,
};

// Client-side pass-through prediction while an airborne break round-trips.
const PendingBreak = struct {
    x: u16,
    y: u16,
    z: u16,
    timer: f32,
};

const ActionEdges = struct {
    break_pressed: bool = false,
    place_pressed: bool = false,
    pick_pressed: bool = false,
};

const Tick: f32 = 0.05;
const MaxFrameDt: f32 = 0.25;
const NoclipSpeed: f32 = 20.0;
const FlySpeed: f32 = NoclipSpeed;

const JumpVel: f32 = 0.42;
const Gravity: f32 = 0.08;
const LiquidGravity: f32 = 0.02;
const LiquidSwimUp: f32 = 0.04;

const WaterWallBoost: f32 = 0.13;
const WaterBobBoost: f32 = 0.10;
const LavaWallBoost: f32 = 0.30;
const LavaBobBoost: f32 = 0.20;

const DragX: f32 = 0.91;
const DragY: f32 = 0.98;
const DragZ: f32 = 0.91;

const GroundFrictionX: f32 = 0.6;
const GroundFrictionZ: f32 = 0.6;

const GroundAccel: f32 = 0.1;
const AirAccel: f32 = 0.02;
const LiquidAccel: f32 = 0.02;

const WaterDrag: f32 = 0.8;
const LavaDrag: f32 = 0.5;

const RepeatDelay: f32 = 0.20;
const RepeatInterval: f32 = 0.20;

const FlyTapWindow: f32 = 0.25;

const BobBaseUnit: f32 = 2.5 / 16.0;
const BobHorScale: f32 = 0.3;
const BobVerScale: f32 = 0.6;

const BobTiltDeg: f32 = 0.15;
const BobTiltXGain: f32 = 3.0;

const BobWalkThreshold: f32 = 0.05;
const BobWalkPhaseRate: f32 = 40.0;

const BobSwingRate: f32 = 3.0;
const BobStrengthDecay: f32 = 0.84;
const BobStrengthGain: f32 = 0.1;
const BobStrengthSubsteps: u32 = 3;

const FallTiltGain: f32 = 0.05;
const FallTiltGravityOffset: f32 = 0.08;
const HurtDuration: f32 = 0.5;
const HurtTiltDeg: f32 = 14.0;
const DeathMaxTiltDeg: f32 = 80.0;
const DeathEyeHeight: f32 = 0.15;
const DeathEyeDrop: f32 = collision.EyeHeight - DeathEyeHeight;
const DeathMaxZoom: f32 = 0.20;
const DeathEaseTau: f32 = 0.35;

camera: Camera,
pos_x: f32,
pos_y: f32,
pos_z: f32,
prev_x: f32,
prev_y: f32,
prev_z: f32,
vel_x: f32,
vel_y: f32,
vel_z: f32,
vel_y_prev: f32,
on_ground: bool,
hit_horizontal: bool,
can_liquid_jump: bool,
noclip: bool,
fly: bool,
tick_remainder: f32,

move_dir: [2]f32,
look_delta: [2]f32,
look_rate: [2]f32,
jumping: bool,
sneaking: bool,
mouse_captured: bool,
stick_look_speed: f32,

selected: ?RaycastHit,

hotbar: [HotbarSlots]HotbarSlot,
selected_slot: u8,
sent_selected_slot: u8,

inventory_toggle_pending: bool,

shoulder_l_held: bool,
shoulder_r_held: bool,
pending_shoulder_break: bool,
pending_shoulder_place: bool,

break_held: bool,
place_held: bool,
break_repeat_timer: f32,
place_repeat_timer: f32,
// A button held while gameplay regains focus must be released before it repeats.
break_suppressed: bool,
place_suppressed: bool,

playerlist_held: bool,
playerlist_edge: bool,
playerlist_edge_controller: bool,

hud_toggle_pending: bool,

rain_toggle_pending: bool,

chat_open_pending: bool,
chat_cmd_pending: bool,
fly_tap_event: ?FlyTapEvent,
jump_tap_count: u8,
jump_tap_elapsed: f32,

prev_inputs: PrevInputs,
// Suppresses held bindings when gameplay becomes the active context again.
gameplay_was_active: bool,

pending_block: ?PendingBlock,
pending_break: ?PendingBreak,

writer: *std.Io.Writer,

particle_sink: ?*ParticleSystem,

held_renderer: ?*BlockHand,

walk_phase: f32,
walk_phase_prev: f32,
walk_swing: f32,
walk_swing_prev: f32,
bob_amount: f32,
bob_amount_prev: f32,

survival: ?World.SurvivalState,
hurt_timer: f32,
hurt_tilt_sign: f32,
death_time: f32,
hud_tick_accum: f32,
hud_tick: u32,
invuln_ticks: u8,
last_health: u8,
bubble_pop_ticks: u8,
bubble_pop_slot: u8,

pub fn init(
    self: *Player,
    x: f32,
    y: f32,
    z: f32,
    writer: *std.Io.Writer,
    game_mode: World.GameMode,
) !void {
    const feet_y = y - collision.EyeHeight;
    const state: ?World.SurvivalState = if (game_mode == .survival_test) .{} else null;
    var initial_hotbar: [HotbarSlots]HotbarSlot = DefaultHotbar;
    if (state) |s| {
        for (s.inventory.slots, 0..) |slot, i| {
            initial_hotbar[i] = .{ .block = @fromBackingInt(slot.block), .count = slot.count };
        }
    }
    self.* = .{
        .camera = Camera.init(x, y, z),
        .pos_x = x,
        .pos_y = feet_y,
        .pos_z = z,
        .prev_x = x,
        .prev_y = feet_y,
        .prev_z = z,
        .vel_x = 0,
        .vel_y = 0,
        .vel_z = 0,
        .vel_y_prev = 0,
        .on_ground = false,
        .hit_horizontal = false,
        .can_liquid_jump = false,
        .noclip = false,
        .fly = false,
        .tick_remainder = 0,
        .move_dir = .{ 0, 0 },
        .look_delta = .{ 0, 0 },
        .look_rate = .{ 0, 0 },
        .jumping = false,
        .sneaking = false,
        .mouse_captured = true,
        .stick_look_speed = 3.0,
        .selected = null,
        .hotbar = initial_hotbar,
        .selected_slot = 0,
        .sent_selected_slot = 0,
        .inventory_toggle_pending = false,
        .shoulder_l_held = false,
        .shoulder_r_held = false,
        .pending_shoulder_break = false,
        .pending_shoulder_place = false,
        .break_held = false,
        .place_held = false,
        .break_repeat_timer = 0,
        .place_repeat_timer = 0,
        .break_suppressed = false,
        .place_suppressed = false,
        .playerlist_held = false,
        .playerlist_edge = false,
        .playerlist_edge_controller = false,
        .hud_toggle_pending = false,
        .rain_toggle_pending = false,
        .chat_open_pending = false,
        .chat_cmd_pending = false,
        .fly_tap_event = null,
        .jump_tap_count = 0,
        .jump_tap_elapsed = 0,
        .prev_inputs = .{},
        .gameplay_was_active = false,
        .pending_block = null,
        .pending_break = null,
        .writer = writer,
        .particle_sink = null,
        .held_renderer = null,
        .walk_phase = 0,
        .walk_phase_prev = 0,
        .walk_swing = 0,
        .walk_swing_prev = 0,
        .bob_amount = 0,
        .bob_amount_prev = 0,
        .survival = state,
        .hurt_timer = 0,
        .hurt_tilt_sign = 1.0,
        .death_time = 0,
        .hud_tick_accum = 0,
        .hud_tick = 0,
        .invuln_ticks = 0,
        .last_health = if (state) |s| s.data.health else 0,
        .bubble_pop_ticks = 0,
        .bubble_pop_slot = 0,
    };
}

pub fn is_dead(self: *const Player) bool {
    if (self.survival) |s| return s.data.health == 0;
    return false;
}

pub fn hurt_flash_alpha(self: *const Player) u8 {
    if (self.hurt_timer <= 0.0) return 0;
    const frac_left = Math.clamp(self.hurt_timer / HurtDuration, 0.0, 1.0);
    return @intFromFloat(frac_left * 96.0);
}

pub fn apply_damage(self: *Player, event: core.zb_st.PlayerDamage) void {
    const survival = &(self.survival orelse return);
    if (survival.data.health == 0) return;
    const prev_hp = survival.data.health;
    const new_hp = Math.min(event.health, World.SurvivalState.max_health);
    survival.data.health = new_hp;
    self.last_health = if (prev_hp > new_hp)
        prev_hp
    else
        Math.min(new_hp +| event.amount, World.SurvivalState.max_health);
    self.invuln_ticks = InvulnDurationTicks;
    self.hurt_timer = HurtDuration;
    // Directional hurt tilt along incoming knockback (minecraft.wiki/w/Damage).
    if (event.kb_x != 0 or event.kb_z != 0) {
        const kb_x = @as(f32, @floatFromInt(event.kb_x)) / 1024.0;
        const kb_z = @as(f32, @floatFromInt(event.kb_z)) / 1024.0;
        const side = kb_x * Math.cos(self.camera.yaw) - kb_z * Math.sin(self.camera.yaw);
        self.hurt_tilt_sign = if (side >= 0.0) 1.0 else -1.0;
    } else {
        self.hurt_tilt_sign = -self.hurt_tilt_sign;
    }
    if (event.kb_x != 0 or event.kb_y != 0 or event.kb_z != 0) {
        self.vel_x += @as(f32, @floatFromInt(event.kb_x)) / 1024.0;
        const kb_y = @as(f32, @floatFromInt(event.kb_y)) / 1024.0;
        if (kb_y > 0.0) {
            self.vel_y = Math.max(self.vel_y, kb_y);
        } else {
            self.vel_y += kb_y;
        }
        self.vel_z += @as(f32, @floatFromInt(event.kb_z)) / 1024.0;
        if (kb_y > 0.0) self.on_ground = false;
    }
    SoundManager.play_hurt();
}

pub fn apply_survival_data(self: *Player, stats: core.zb_st.PlayerStats) void {
    const survival = &(self.survival orelse return);
    const was_dead = survival.data.health == 0;
    const prev_air = survival.data.air;
    survival.data = stats;
    survival.sanitize();
    if (was_dead and survival.data.health > 0) {
        self.hurt_timer = 0;
        self.death_time = 0;
        self.invuln_ticks = 0;
        self.last_health = survival.data.health;
        self.bubble_pop_ticks = 0;
        self.selected_slot = 0;
        self.sent_selected_slot = 0;
    } else {
        if (survival.data.health > self.last_health or self.invuln_ticks == 0) {
            self.last_health = survival.data.health;
        }
        if (self.hud_tick > 0 and survival.data.air < prev_air) {
            self.bubble_pop_slot = survival.data.air;
            self.bubble_pop_ticks = BubblePopTicks;
        } else if (survival.data.air > prev_air) {
            self.bubble_pop_ticks = 0;
        }
    }
}

pub fn apply_survival_inventory(self: *Player, inventory: core.zb_st.Inventory) void {
    const survival = &(self.survival orelse return);
    survival.inventory = inventory;
    survival.sanitize();
    for (survival.inventory.slots, 0..) |slot, i| {
        self.hotbar[i] = .{ .block = @fromBackingInt(slot.block), .count = slot.count };
    }
}

pub fn is_underwater(self: *const Player) bool {
    return collision.liquid_at_point(self.pos_x, self.pos_y + collision.EyeHeight, self.pos_z) == .water;
}

/// Called by the game thread, never the network reader.
pub fn apply_server_position(self: *Player, pose: core.Server.Client.PlayerPose) void {
    self.pos_x = @as(f32, @floatFromInt(pose.x)) / 32.0;
    self.pos_y = @as(f32, @floatFromInt(pose.y)) / 32.0 - collision.EyeHeight;
    self.pos_z = @as(f32, @floatFromInt(pose.z)) / 32.0;
    self.prev_x = self.pos_x;
    self.prev_y = self.pos_y;
    self.prev_z = self.pos_z;
    self.vel_x = 0;
    self.vel_y = 0;
    self.vel_z = 0;
    self.vel_y_prev = 0;
    self.tick_remainder = 0;
    self.camera.x = self.pos_x;
    self.camera.y = self.pos_y + collision.EyeHeight;
    self.camera.z = self.pos_z;
    const turn = 2.0 * std.math.pi / 256.0;
    self.camera.yaw = -@as(f32, @floatFromInt(pose.yaw)) * turn;
    self.camera.pitch = @as(f32, @floatFromInt(@as(i8, @bitCast(pose.pitch)))) * turn;
    self.hit_horizontal = false;
    self.can_liquid_jump = false;
    self.pending_break = null;
    self.on_ground = collision.on_ground(self.pos_x, self.pos_y, self.pos_z);
}

pub fn send_position(self: *Player, skip_if_buffered: bool) void {
    if (skip_if_buffered and self.writer.end > 0) {
        self.writer.flush() catch {};
        return;
    }
    const eye_y = self.pos_y + collision.EyeHeight;
    const x_fp: u16 = fp_coord(self.pos_x);
    const y_fp: u16 = fp_coord(eye_y);
    const z_fp: u16 = fp_coord(self.pos_z);

    // Camera yaw is CCW; Classic yaw is CW with the same zero point.
    const yaw_u8 = angle_to_classic_u8(-self.camera.yaw);
    const pitch_u8 = angle_to_classic_u8(self.camera.pitch);

    proto.send_position_to_server(self.writer, -1, x_fp, y_fp, z_fp, yaw_u8, pitch_u8) catch return;
    self.writer.flush() catch {};
}

fn fp_coord(v: f32) u16 {
    const scaled = v * 32.0;
    if (scaled < 0.0) return 0;
    if (scaled > 65535.0) return 65535;
    return @intFromFloat(scaled);
}

fn angle_to_classic_u8(angle: f32) u8 {
    const tau: f32 = std.math.tau;
    var normalized = angle;
    while (normalized < 0.0) normalized += tau;
    while (normalized >= tau) normalized -= tau;
    const scaled = normalized * (256.0 / tau);
    if (scaled <= 0.0) return 0;
    if (scaled >= 255.0) return 255;
    return @intFromFloat(scaled);
}

pub fn consume_fly_tap_event(self: *Player) ?FlyTapEvent {
    const event = self.fly_tap_event;
    self.fly_tap_event = null;
    return event;
}

pub fn clear_fly_tap_state(self: *Player) void {
    self.fly_tap_event = null;
    self.reset_jump_taps();
}

pub fn toggle_fly(self: *Player) void {
    self.set_fly(!self.fly);
}

pub fn set_fly(self: *Player, enabled: bool) void {
    if (self.fly == enabled) return;

    self.fly = enabled;
    self.vel_x = 0;
    self.vel_y = 0;
    self.vel_z = 0;
    self.vel_y_prev = 0;
    self.tick_remainder = 0;
    self.hit_horizontal = false;
    self.can_liquid_jump = false;

    if (!enabled) {
        self.on_ground = collision.on_ground(self.pos_x, self.pos_y, self.pos_z);
    }
}

pub fn update(self: *Player, sys: *input.InputSystem, dt: f32) void {
    assert(dt >= 0);

    if (self.hurt_timer > 0.0) {
        self.hurt_timer = Math.max(0.0, self.hurt_timer - dt);
    }
    self.hud_tick_accum += Math.min(dt, MaxFrameDt);
    while (self.hud_tick_accum >= Tick) {
        self.hud_tick_accum -= Tick;
        self.hud_tick +%= 1;
        if (self.invuln_ticks > 0) self.invuln_ticks -= 1;
        if (self.bubble_pop_ticks > 0) self.bubble_pop_ticks -= 1;
    }

    if (self.pending_break) |*pb| {
        const block = World.provider.get_block(pb.x, pb.y, pb.z);
        if (block.is_air()) {
            self.pending_break = null;
        } else {
            pb.timer -= dt;
            if (pb.timer <= 0.0) {
                const bh = block.collision_height();
                if (bh > 0.0) {
                    const bx0: f32 = @floatFromInt(pb.x);
                    const by0: f32 = @floatFromInt(pb.y);
                    const bz0: f32 = @floatFromInt(pb.z);
                    const block_top = by0 + bh;
                    const overlaps =
                        self.pos_x + collision.HalfW > bx0 and
                        self.pos_x - collision.HalfW < bx0 + 1.0 and
                        self.pos_y + collision.Height > by0 and
                        self.pos_y < block_top and
                        self.pos_z + collision.HalfW > bz0 and
                        self.pos_z - collision.HalfW < bz0 + 1.0;
                    if (overlaps) {
                        self.pos_y = block_top + core.physics.Epsilon;
                        self.prev_y = self.pos_y;
                        if (self.vel_y < 0.0) self.vel_y = 0.0;
                        self.on_ground = true;
                    }
                }
                self.pending_break = null;
            }
        }
    }

    if (self.is_dead()) {
        self.death_time += dt;
        self.mouse_captured = false;
        self.look_delta = .{ 0, 0 };
        self.move_dir = .{ 0, 0 };
        self.jumping = false;
        self.sneaking = false;
        self.break_held = false;
        self.place_held = false;
        self.selected = null;
        self.pending_break = null;
        // Let gravity and residual knockback settle instead of freezing mid-air.
        self.run_ticks(dt);
        self.sync_camera();
        return;
    }

    self.mouse_captured = sys.effective_cursor_mode() == .captured;

    const actions = self.poll_inputs(sys, dt);

    self.apply_look(dt);

    if (self.noclip) {
        self.update_noclip(dt);
    } else if (self.fly) {
        self.update_fly(dt);
    } else {
        self.run_ticks(dt);
    }

    self.sync_camera();

    self.selected = self.raycast_block(Reach);

    if (self.survival != null and self.selected_slot != self.sent_selected_slot) {
        self.sent_selected_slot = self.selected_slot;
        proto.send_select_slot_to_server(self.writer, self.selected_slot) catch {};
        self.writer.flush() catch {};
    }

    if (actions.break_pressed) {
        self.break_repeat_timer = 0;
        self.do_break();
    }
    if (actions.place_pressed) {
        self.place_repeat_timer = 0;
        self.do_place();
    }
    if (actions.pick_pressed) {
        self.do_pick_block();
    }

    // Delay shoulder actions one frame so an L+R chord can cancel them.
    if (self.pending_shoulder_break) {
        self.pending_shoulder_break = false;
        if (!self.shoulder_l_held) {
            self.break_repeat_timer = 0;
            self.do_break();
        }
    }
    if (self.pending_shoulder_place) {
        self.pending_shoulder_place = false;
        if (!self.shoulder_r_held) {
            self.place_repeat_timer = 0;
            self.do_place();
        }
    }

    // Rising edges fire the first action; held inputs drive repeat timers.
    const break_any_held = self.break_held or (self.shoulder_r_held and !self.shoulder_l_held);
    const place_any_held = self.place_held or (self.shoulder_l_held and !self.shoulder_r_held);
    if (!break_any_held) self.break_suppressed = false;
    if (!place_any_held) self.place_suppressed = false;
    if (break_any_held and !self.break_suppressed) {
        self.break_repeat_timer += dt;
        if (self.break_repeat_timer >= RepeatDelay) {
            self.break_repeat_timer -= RepeatInterval;
            self.do_break();
        }
    } else {
        self.break_repeat_timer = 0;
    }
    if (place_any_held and !self.place_suppressed) {
        self.place_repeat_timer += dt;
        if (self.place_repeat_timer >= RepeatDelay) {
            self.place_repeat_timer -= RepeatInterval;
            self.do_place();
        }
    } else {
        self.place_repeat_timer = 0;
    }
}

fn apply_look(self: *Player, dt: f32) void {
    if (self.mouse_captured) {
        self.camera.yaw -= self.look_delta[0];
        self.camera.pitch += self.look_delta[1];
    }
    self.look_delta = .{ 0, 0 };

    if (self.mouse_captured) {
        const look_rate = if (comptime caps.controls.linear_look)
            self.look_rate
        else
            apply_stick_curve(self.look_rate);
        self.camera.yaw -= look_rate[0] * self.stick_look_speed * dt;
        self.camera.pitch += look_rate[1] * self.stick_look_speed * dt;
    }

    const max_pitch = std.math.pi / 2.0 - 0.01;
    self.camera.pitch = Math.max(-max_pitch, Math.min(max_pitch, self.camera.pitch));
}

fn apply_stick_curve(raw: [2]f32) [2]f32 {
    const exponent: f32 = 2.2;
    const mag_sq = raw[0] * raw[0] + raw[1] * raw[1];
    if (mag_sq < 1e-10) return .{ 0, 0 };
    const mag = @sqrt(mag_sq);
    const scale = std.math.pow(f32, Math.min(mag, 1.0), exponent) / mag;
    return .{ raw[0] * scale, raw[1] * scale };
}

fn update_noclip(self: *Player, dt: f32) void {
    const sin_yaw = Math.sin(self.camera.yaw);
    const cos_yaw = Math.cos(self.camera.yaw);
    const strafe = self.move_dir[0];
    const forward = self.move_dir[1];

    self.pos_x += (strafe * cos_yaw - forward * sin_yaw) * NoclipSpeed * dt;
    self.pos_z += (-strafe * sin_yaw - forward * cos_yaw) * NoclipSpeed * dt;

    var dy: f32 = 0;
    if (self.jumping) dy += NoclipSpeed * dt;
    if (self.sneaking) dy -= NoclipSpeed * dt;
    self.pos_y += dy;

    self.prev_x = self.pos_x;
    self.prev_y = self.pos_y;
    self.prev_z = self.pos_z;
}

fn update_fly(self: *Player, dt: f32) void {
    const clamped = Math.min(dt, MaxFrameDt);
    const sin_yaw = Math.sin(self.camera.yaw);
    const cos_yaw = Math.cos(self.camera.yaw);
    const strafe = self.move_dir[0];
    const forward = self.move_dir[1];

    const dx = (strafe * cos_yaw - forward * sin_yaw) * FlySpeed * clamped;
    const dz = (-strafe * sin_yaw - forward * cos_yaw) * FlySpeed * clamped;

    var dy: f32 = 0;
    if (self.jumping) dy += FlySpeed * clamped;
    if (self.sneaking) dy -= FlySpeed * clamped;

    const result = collision.move_and_collide(
        self.pos_x,
        self.pos_y,
        self.pos_z,
        dx,
        dy,
        dz,
        false,
        null,
    );

    self.pos_x = result.x;
    self.pos_y = result.y;
    self.pos_z = result.z;
    self.on_ground = result.on_ground;
    self.hit_horizontal = result.hit_x or result.hit_z;

    self.vel_x = 0;
    self.vel_y = 0;
    self.vel_z = 0;
    self.vel_y_prev = 0;

    self.prev_x = self.pos_x;
    self.prev_y = self.pos_y;
    self.prev_z = self.pos_z;
}

fn run_ticks(self: *Player, dt: f32) void {
    const clamped = Math.min(dt, MaxFrameDt);
    self.tick_remainder += clamped;

    while (self.tick_remainder >= Tick) {
        self.tick_remainder -= Tick;
        self.physics_tick();
    }
}

/// One Classic physics tick. Order matches the spec:
/// input -> vertical state -> accel -> collide+integrate -> drag -> gravity -> friction
fn physics_tick(self: *Player) void {
    self.prev_x = self.pos_x;
    self.prev_y = self.pos_y;
    self.prev_z = self.pos_z;
    self.vel_y_prev = self.vel_y;

    const strafe = self.move_dir[0] * 0.98;
    const forward = self.move_dir[1] * 0.98;
    const sin_yaw = Math.sin(self.camera.yaw);
    const cos_yaw = Math.cos(self.camera.yaw);
    const head_x = strafe * cos_yaw - forward * sin_yaw;
    const head_z = -strafe * sin_yaw - forward * cos_yaw;

    const liq_feet = collision.liquid_feet(self.pos_x, self.pos_y, self.pos_z);
    const liq_body = collision.liquid_body(self.pos_x, self.pos_y, self.pos_z);
    const any_liquid: ?collision.Liquid = liq_feet orelse liq_body;

    self.update_vertical_state(liq_feet, liq_body);

    const accel: f32 = if (any_liquid != null) LiquidAccel else if (self.on_ground) GroundAccel else AirAccel;
    var dist = @sqrt(head_x * head_x + head_z * head_z);
    if (dist < 1.0) dist = 1.0;
    self.vel_x += head_x * (accel / dist);
    self.vel_z += head_z * (accel / dist);

    self.collide_and_move(any_liquid);

    if (any_liquid) |liq| {
        const d: f32 = if (liq == .water) WaterDrag else LavaDrag;
        self.vel_x *= d;
        self.vel_y *= d;
        self.vel_z *= d;
    } else {
        self.vel_x *= DragX;
        self.vel_y *= DragY;
        self.vel_z *= DragZ;
    }

    self.vel_y -= if (any_liquid != null) LiquidGravity else Gravity;

    if (self.on_ground and any_liquid == null) {
        self.vel_x *= GroundFrictionX;
        self.vel_z *= GroundFrictionZ;
    }

    self.advance_view_bob();
}

fn advance_view_bob(self: *Player) void {
    self.walk_phase_prev = self.walk_phase;
    self.walk_swing_prev = self.walk_swing;
    self.bob_amount_prev = self.bob_amount;

    const dx = self.pos_x - self.prev_x;
    const dz = self.pos_z - self.prev_z;
    const dist = @sqrt(dx * dx + dz * dz);

    if (dist > BobWalkThreshold) {
        const phase_before = self.walk_phase;
        self.walk_phase += dist * BobWalkPhaseRate * Tick;
        self.walk_swing += BobSwingRate * Tick;

        if (self.on_ground) {
            const prev_idx = @as(u32, @intFromFloat(Math.floor(phase_before / std.math.pi)));
            const curr_idx = @as(u32, @intFromFloat(Math.floor(self.walk_phase / std.math.pi)));
            if (curr_idx != prev_idx) {
                const foot = block_under_feet(self);
                if (!foot.is_air()) SoundManager.play_step(foot);
            }
        }
    } else {
        self.walk_swing -= BobSwingRate * Tick;
    }
    self.walk_swing = Math.clamp(self.walk_swing, 0.0, 1.0);

    var i: u32 = 0;
    while (i < BobStrengthSubsteps) : (i += 1) {
        if (self.on_ground) {
            self.bob_amount += BobStrengthGain;
        } else {
            self.bob_amount *= BobStrengthDecay;
        }
        self.bob_amount = Math.clamp(self.bob_amount, 0.0, 1.0);
    }
}

const ViewBob = struct {
    hor: f32,
    ver: f32,
    tilt: Math.Mat4,
};

fn compute_view_bob(self: *const Player, alpha: f32) ViewBob {
    const phase = self.walk_phase_prev + (self.walk_phase - self.walk_phase_prev) * alpha;
    const swing = self.walk_swing_prev + (self.walk_swing - self.walk_swing_prev) * alpha;
    const amount = self.bob_amount_prev + (self.bob_amount - self.bob_amount_prev) * alpha;

    const cosw = Math.cos(phase);
    const sinw = Math.sin(phase);
    const abs_sin = @abs(sinw);

    const hor_raw = cosw * swing * BobBaseUnit;
    const ver_raw = abs_sin * swing * BobBaseUnit;
    const hor = hor_raw * BobHorScale * amount;
    const ver = ver_raw * BobVerScale * amount;

    const tilt_rad = BobTiltDeg * std.math.pi / 180.0;
    const roll_z = -cosw * swing * tilt_rad * amount;
    const pitch_x = @abs(sinw * swing * tilt_rad) * BobTiltXGain * amount;

    const vy = self.vel_y_prev + (self.vel_y - self.vel_y_prev) * alpha;
    const fall = -(vy + FallTiltGravityOffset) * FallTiltGain;

    const tilt = Math.Mat4.rotation_z(roll_z)
        .mul(Math.Mat4.rotation_x(pitch_x))
        .mul(Math.Mat4.rotation_x(fall));

    return .{ .hor = hor, .ver = ver, .tilt = tilt };
}

fn update_vertical_state(
    self: *Player,
    liq_feet: ?collision.Liquid,
    liq_body: ?collision.Liquid,
) void {
    const any_liquid = liq_feet orelse liq_body;

    if (any_liquid == null) {
        if (self.jumping and self.on_ground) {
            self.vel_y = JumpVel;
            self.on_ground = false;
        }
        return;
    }

    if (!self.jumping) return;

    const past_jump_point = liq_feet != null and liq_body == null and
        frac(self.pos_y) >= 0.4;

    if (!past_jump_point) {
        self.vel_y += LiquidSwimUp;
        self.can_liquid_jump = true;
        return;
    }

    if (!self.can_liquid_jump) return;
    self.can_liquid_jump = false;

    const is_water = (liq_feet.? == .water);
    if (self.hit_horizontal) {
        self.vel_y += if (is_water) WaterWallBoost else LavaWallBoost;
    } else {
        self.vel_y += if (is_water) WaterBobBoost else LavaBobBoost;
    }
}

fn frac(v: f32) f32 {
    return v - Math.floor(v);
}

fn block_under_feet(self: *const Player) Block {
    const by_f = Math.floor(self.pos_y - 0.01);
    const bx_f = Math.floor(self.pos_x);
    const bz_f = Math.floor(self.pos_z);
    const dims = World.provider.dims();
    if (by_f < 0 or by_f >= @as(f32, @floatFromInt(dims.height))) return .air;
    if (bx_f < 0 or bx_f >= @as(f32, @floatFromInt(dims.length))) return .air;
    if (bz_f < 0 or bz_f >= @as(f32, @floatFromInt(dims.depth))) return .air;
    return World.provider.get_block(
        @intFromFloat(bx_f),
        @intFromFloat(by_f),
        @intFromFloat(bz_f),
    );
}

fn collide_and_move(self: *Player, liquid: ?collision.Liquid) void {
    const was_on_ground = self.on_ground;
    const ignored: ?[3]u16 = if (self.pending_break) |pb|
        if (!World.provider.get_block(pb.x, pb.y, pb.z).is_air()) .{ pb.x, pb.y, pb.z } else null
    else
        null;

    var result = collision.move_and_collide(
        self.pos_x,
        self.pos_y,
        self.pos_z,
        self.vel_x,
        self.vel_y,
        self.vel_z,
        was_on_ground,
        ignored,
    );

    self.hit_horizontal = result.hit_x or result.hit_z;

    if (self.hit_horizontal and liquid != null) {
        if (collision.try_step_up(self.pos_x, self.pos_y, self.pos_z, self.vel_x, self.vel_z)) |stepped| {
            if (collision.liquid_feet(stepped.x, stepped.y, stepped.z) == null) {
                self.pos_x = stepped.x;
                self.pos_y = stepped.y;
                self.pos_z = stepped.z;
                self.on_ground = true;
                self.vel_y = 0;
                if (!was_on_ground and !self.is_dead()) self.send_position(false);
                return;
            }
        }
    }

    if (self.pending_block) |pb| {
        if (!World.provider.get_block(pb.x, pb.y, pb.z).is_air()) {
            self.pending_block = null;
        } else {
            const bh = pb.block.collision_height();
            const block_top: f32 = @as(f32, @floatFromInt(pb.y)) + bh;
            const bx0: f32 = @floatFromInt(pb.x);
            const bz0: f32 = @floatFromInt(pb.z);
            const xz_over = result.x + collision.HalfW > bx0 and
                result.x - collision.HalfW < bx0 + 1.0 and
                result.z + collision.HalfW > bz0 and
                result.z - collision.HalfW < bz0 + 1.0;
            if (xz_over and self.pos_y >= block_top and result.y < block_top) {
                result.y = block_top;
                result.on_ground = true;
            }
        }
    }

    self.pos_x = result.x;
    self.pos_y = result.y;
    self.pos_z = result.z;

    if (result.hit_x) self.vel_x = 0;
    if (result.hit_z) self.vel_z = 0;
    if (result.on_ground and self.vel_y < 0) self.vel_y = 0;
    if (result.hit_y_above and self.vel_y > 0) self.vel_y = 0;

    self.on_ground = result.on_ground;
    // Report landings immediately so a subsequent break cannot delete the block first.
    if (!was_on_ground and self.on_ground and !self.is_dead()) self.send_position(false);
}

fn sync_camera(self: *Player) void {
    if (self.noclip or self.fly) {
        self.camera.x = self.pos_x;
        self.camera.y = self.pos_y + collision.EyeHeight;
        self.camera.z = self.pos_z;
        self.camera.tilt = Math.Mat4.identity();
        self.camera.bob_hor = 0;
        self.camera.bob_ver = 0;
        return;
    }
    const alpha = self.tick_remainder / Tick;
    self.camera.x = self.prev_x + (self.pos_x - self.prev_x) * alpha;
    self.camera.y = (self.prev_y + (self.pos_y - self.prev_y) * alpha) + collision.EyeHeight;
    self.camera.z = self.prev_z + (self.pos_z - self.prev_z) * alpha;

    const bob = self.compute_view_bob(alpha);
    const sin_yaw = Math.sin(self.camera.yaw);
    const cos_yaw = Math.cos(self.camera.yaw);
    self.camera.x += bob.hor * cos_yaw;
    self.camera.y += bob.ver;
    self.camera.z += bob.hor * sin_yaw;
    self.camera.tilt = bob.tilt;
    const base_fov = Options.current.fov * std.math.pi / 180.0;
    if (self.is_dead()) {
        const death_factor = self.death_time / (self.death_time + DeathEaseTau);
        self.camera.y -= DeathEyeDrop * death_factor;
        const death_rad = (DeathMaxTiltDeg * std.math.pi / 180.0) * death_factor;
        self.camera.tilt = Math.Mat4.rotation_z(death_rad * self.hurt_tilt_sign).mul(self.camera.tilt);
        self.camera.fov = base_fov * (1.0 - DeathMaxZoom * death_factor);
    } else {
        self.camera.fov = base_fov;
        if (self.hurt_timer > 0.0) {
            var f = Math.clamp(self.hurt_timer / HurtDuration, 0.0, 1.0);
            f = f * f;
            f = f * f;
            const hurt_rad = Math.sin(f * std.math.pi) * (HurtTiltDeg * std.math.pi / 180.0) * self.hurt_tilt_sign;
            self.camera.tilt = Math.Mat4.rotation_z(hurt_rad).mul(self.camera.tilt);
        }
    }
    self.camera.bob_hor = bob.hor;
    self.camera.bob_ver = bob.ver;
}

/// Amanatides-Woo voxel traversal using fixed-point distances.
pub fn raycast_block(self: *const Player, range: f32) ?RaycastHit {
    assert(range >= 0.0);
    assert(range <= 64.0);

    const cp = Math.cos(self.camera.pitch);
    const dir_x = to_fp(-Math.sin(self.camera.yaw) * cp);
    const dir_y = to_fp(-Math.sin(self.camera.pitch));
    const dir_z = to_fp(-Math.cos(self.camera.yaw) * cp);

    const fp_ox = to_fp(self.camera.x);
    const fp_oy = to_fp(self.camera.y);
    const fp_oz = to_fp(self.camera.z);

    const fx = Math.floor(self.camera.x);
    const fy = Math.floor(self.camera.y);
    const fz = Math.floor(self.camera.z);
    if (fx < -2147483648.0 or fx > 2147483647.0) return null;
    if (fy < -2147483648.0 or fy > 2147483647.0) return null;
    if (fz < -2147483648.0 or fz > 2147483647.0) return null;
    var bx: i32 = @intFromFloat(fx);
    var by: i32 = @intFromFloat(fy);
    var bz: i32 = @intFromFloat(fz);

    const step_x: i32 = if (dir_x > 0) 1 else if (dir_x < 0) -1 else 0;
    const step_y: i32 = if (dir_y > 0) 1 else if (dir_y < 0) -1 else 0;
    const step_z: i32 = if (dir_z > 0) 1 else if (dir_z < 0) -1 else 0;

    const adx: i32 = @intCast(@abs(dir_x));
    const ady: i32 = @intCast(@abs(dir_y));
    const adz: i32 = @intCast(@abs(dir_z));

    const frac_x = fp_ox - (bx <<| Frac);
    const frac_y = fp_oy - (by <<| Frac);
    const frac_z = fp_oz - (bz <<| Frac);

    var dist_x: i32 = if (step_x > 0) One - frac_x else if (step_x < 0) frac_x else std.math.maxInt(i32);
    var dist_y: i32 = if (step_y > 0) One - frac_y else if (step_y < 0) frac_y else std.math.maxInt(i32);
    var dist_z: i32 = if (step_z > 0) One - frac_z else if (step_z < 0) frac_z else std.math.maxInt(i32);

    const range_fp: i32 = to_fp(range);

    if (in_world(bx, by, bz)) {
        if (is_selectable(@intCast(bx), @intCast(by), @intCast(bz))) {
            const bounds = World.provider.get_block(bx, by, bz).bounds();
            if (point_in_bounds_fp(frac_x, frac_y, frac_z, bounds)) {
                return .{
                    .x = @intCast(bx),
                    .y = @intCast(by),
                    .z = @intCast(bz),
                    .place_x = @intCast(bx),
                    .place_y = @intCast(by),
                    .place_z = @intCast(bz),
                    .has_place = false,
                };
            }
        }
    }

    const max_iters: u32 = 64;
    var i: u32 = 0;
    while (i < max_iters) : (i += 1) {
        if (t_exceeds_range(dist_x, adx, dist_y, ady, dist_z, adz, range_fp)) return null;

        const prev_x = bx;
        const prev_y = by;
        const prev_z = bz;

        // t_max_a <= t_max_b <-> dist_a * abs_b <= dist_b * abs_a (cross multiply).
        if (t_le(dist_x, adx, dist_y, ady) and t_le(dist_x, adx, dist_z, adz)) {
            bx += step_x;
            dist_x += One;
        } else if (t_le(dist_y, ady, dist_z, adz)) {
            by += step_y;
            dist_y += One;
        } else {
            bz += step_z;
            dist_z += One;
        }

        if (!in_world(bx, by, bz)) continue;
        if (!is_selectable(@intCast(bx), @intCast(by), @intCast(bz))) continue;

        const block = World.provider.get_block(bx, by, bz);
        const bounds = block.bounds();

        if (bounds.is_full()) {
            const has_place = in_world(prev_x, prev_y, prev_z);
            return .{
                .x = @intCast(bx),
                .y = @intCast(by),
                .z = @intCast(bz),
                .place_x = if (has_place) @intCast(prev_x) else @intCast(bx),
                .place_y = if (has_place) @intCast(prev_y) else @intCast(by),
                .place_z = if (has_place) @intCast(prev_z) else @intCast(bz),
                .has_place = has_place,
            };
        }

        if (ray_sub_aabb_fp(fp_ox, fp_oy, fp_oz, dir_x, dir_y, dir_z, bx, by, bz, bounds, range_fp)) |face| {
            const off = face_normal(face);
            const px = bx + off[0];
            const py = by + off[1];
            const pz = bz + off[2];
            const has_place = in_world(px, py, pz);
            return .{
                .x = @intCast(bx),
                .y = @intCast(by),
                .z = @intCast(bz),
                .place_x = if (has_place) @intCast(px) else @intCast(bx),
                .place_y = if (has_place) @intCast(py) else @intCast(by),
                .place_z = if (has_place) @intCast(pz) else @intCast(bz),
                .has_place = has_place,
            };
        }
    }
    return null;
}

const Frac: u5 = 8;
const One: i32 = 1 << Frac;

fn to_fp(f: f32) i32 {
    return @intFromFloat(f * @as(f32, @floatFromInt(One)));
}

fn t_le(dist_a: i32, abs_a: i32, dist_b: i32, abs_b: i32) bool {
    if (abs_a == 0) return false;
    if (abs_b == 0) return true;
    return @as(i64, dist_a) * @as(i64, abs_b) <= @as(i64, dist_b) * @as(i64, abs_a);
}

fn t_exceeds_range(dx: i32, adx: i32, dy: i32, ady: i32, dz: i32, adz: i32, range_fp: i32) bool {
    const xv = adx != 0 and @as(i64, dx) * One <= @as(i64, range_fp) * @as(i64, adx);
    const yv = ady != 0 and @as(i64, dy) * One <= @as(i64, range_fp) * @as(i64, ady);
    const zv = adz != 0 and @as(i64, dz) * One <= @as(i64, range_fp) * @as(i64, adz);
    return !xv and !yv and !zv;
}

fn in_world(x: i32, y: i32, z: i32) bool {
    return World.provider.in_playable_bounds(x, y, z);
}

fn is_selectable(x: u16, y: u16, z: u16) bool {
    return World.provider.get_block(x, y, z).is_selectable();
}

fn point_in_bounds_fp(lx: i32, ly: i32, lz: i32, b: blocks.SubvoxelBounds) bool {
    const Step = One / 16;
    return lx >= @as(i32, b.min_x) * Step and
        lx < @as(i32, b.max_x) * Step and
        ly >= @as(i32, b.min_y) * Step and
        ly < @as(i32, b.max_y) * Step and
        lz >= @as(i32, b.min_z) * Step and
        lz < @as(i32, b.max_z) * Step;
}

fn ray_sub_aabb_fp(
    ox: i32,
    oy: i32,
    oz: i32,
    dx: i32,
    dy: i32,
    dz: i32,
    bx: i32,
    by: i32,
    bz: i32,
    bounds: blocks.SubvoxelBounds,
    max_t_fp: i32,
) ?Face {
    const Step = One / 16;
    const bx_fp = bx <<| Frac;
    const by_fp = by <<| Frac;
    const bz_fp = bz <<| Frac;

    const x0 = bx_fp + @as(i32, bounds.min_x) * Step;
    const y0 = by_fp + @as(i32, bounds.min_y) * Step;
    const z0 = bz_fp + @as(i32, bounds.min_z) * Step;
    const x1 = bx_fp + @as(i32, bounds.max_x) * Step;
    const y1 = by_fp + @as(i32, bounds.max_y) * Step;
    const z1 = bz_fp + @as(i32, bounds.max_z) * Step;

    const Max: i32 = std.math.maxInt(i32);
    const Min: i32 = std.math.minInt(i32);
    var t_near: i32 = Min;
    var t_far: i32 = Max;
    var face: Face = .y_pos;

    if (dx != 0) {
        const t0 = fp_div(x0 - ox, dx);
        const t1 = fp_div(x1 - ox, dx);
        const t_lo = Math.min(t0, t1);
        const t_hi = Math.max(t0, t1);
        if (t_lo > t_near) {
            t_near = t_lo;
            face = if (dx > 0) .x_neg else .x_pos;
        }
        t_far = Math.min(t_far, t_hi);
    } else {
        if (ox < x0 or ox >= x1) return null;
    }

    if (dy != 0) {
        const t0 = fp_div(y0 - oy, dy);
        const t1 = fp_div(y1 - oy, dy);
        const t_lo = Math.min(t0, t1);
        const t_hi = Math.max(t0, t1);
        if (t_lo > t_near) {
            t_near = t_lo;
            face = if (dy > 0) .y_neg else .y_pos;
        }
        t_far = Math.min(t_far, t_hi);
    } else {
        if (oy < y0 or oy >= y1) return null;
    }

    if (dz != 0) {
        const t0 = fp_div(z0 - oz, dz);
        const t1 = fp_div(z1 - oz, dz);
        const t_lo = Math.min(t0, t1);
        const t_hi = Math.max(t0, t1);
        if (t_lo > t_near) {
            t_near = t_lo;
            face = if (dz > 0) .z_neg else .z_pos;
        }
        t_far = Math.min(t_far, t_hi);
    } else {
        if (oz < z0 or oz >= z1) return null;
    }

    if (t_near > t_far) return null;
    if (t_far < 0) return null;
    if (t_near > max_t_fp) return null;

    return face;
}

fn fp_div(num: i32, den: i32) i32 {
    if (den == 0) return if (num >= 0) std.math.maxInt(i32) else std.math.minInt(i32);
    const wide = @divTrunc(@as(i64, num) <<| Frac, @as(i64, den));
    return @intCast(Math.clamp(wide, std.math.minInt(i32), std.math.maxInt(i32)));
}

fn face_normal(face: Face) [3]i32 {
    return switch (face) {
        .x_neg => .{ -1, 0, 0 },
        .x_pos => .{ 1, 0, 0 },
        .y_neg => .{ 0, -1, 0 },
        .y_pos => .{ 0, 1, 0 },
        .z_neg => .{ 0, 0, -1 },
        .z_pos => .{ 0, 0, 1 },
    };
}

pub fn draw_ui_into(
    self: *Player,
    list: *UiDrawList,
    gui: *const Rendering.Texture,
    icons: ?*const Rendering.Texture,
    hide_crosshair: bool,
    hud_y_shift: i16,
) void {
    assert(self.selected_slot < HotbarSlots);

    if (!hide_crosshair) {
        list.add_sprite(&.{
            .texture = gui,
            .pos_offset = .{ .x = 0, .y = 0 },
            .pos_extent = .{ .x = 16, .y = 16 },
            .tex_offset = .{ .x = 240, .y = 0 },
            .tex_extent = .{ .x = 16, .y = 16 },
            .color = Colors.white_fg,
            .layer = 255,
            .reference = .middle_center,
            .origin = .middle_center,
        });
    }

    list.add_sprite(&.{
        .texture = gui,
        .pos_offset = .{ .x = 0, .y = -1 - hud_y_shift },
        .pos_extent = .{ .x = HotbarW, .y = HotbarH },
        .tex_offset = .{ .x = HotbarTexX, .y = HotbarTexY },
        .tex_extent = .{ .x = HotbarW, .y = HotbarH },
        .color = Colors.white_fg,
        .layer = HotbarBgLayer,
        .reference = .bottom_center,
        .origin = .bottom_center,
    });

    const slot_i: i16 = @intCast(self.selected_slot);
    const sel_x: i16 = HotbarSlotStride * slot_i - 80;
    list.add_sprite(&.{
        .texture = gui,
        .pos_offset = .{ .x = sel_x, .y = -hud_y_shift },
        .pos_extent = .{ .x = SelectorSize, .y = SelectorSize },
        .tex_offset = .{ .x = SelectorTexX, .y = SelectorTexY },
        .tex_extent = .{ .x = SelectorSize, .y = SelectorSize },
        .color = Colors.white_fg,
        .layer = SelectorLayer,
        .reference = .bottom_center,
        .origin = .bottom_center,
    });

    if (self.survival) |survival| {
        if (icons) |icon_tex| {
            const hp = survival.data.health;
            // 20-tick invuln blink cadence: (invuln_ticks / 3) % 2 == 1 while >= 10
            // (3 ticks off, 3 on, 3 off, 2 on).
            const blink = self.invuln_ticks >= InvulnBlinkCutoffTicks and ((self.invuln_ticks / 3) & 1) == 1;
            const bg_tex_x: i16 = if (blink) HeartBgFlashTexX else HeartBgTexX;
            // Discrete per-heart 1px vertical jitter at 20 TPS when <= 4 HP (including 0 HP).
            const low_hp = hp <= LowHealthThreshold;

            var i: i16 = 0;
            while (i < StatusIconCount) : (i += 1) {
                const slot_x: i16 = StatusRowX + i * StatusIconStride;
                const jitter_y: i16 = if (low_hp) blk: {
                    const hash = (self.hud_tick *% 2654435761) ^ (@as(u32, @intCast(i)) *% 2246822519);
                    break :blk if ((hash >> 31) != 0) -1 else 0;
                } else 0;
                const heart_y: i16 = StatusRowY - hud_y_shift + jitter_y;
                list.add_sprite(&.{
                    .texture = icon_tex,
                    .pos_offset = .{ .x = slot_x, .y = heart_y },
                    .pos_extent = .{ .x = StatusIconSize, .y = StatusIconSize },
                    .tex_offset = .{ .x = bg_tex_x, .y = 0 },
                    .tex_extent = .{ .x = StatusIconSize, .y = StatusIconSize },
                    .color = Colors.white_fg,
                    .layer = HeartBgLayer,
                    .reference = .bottom_center,
                    .origin = .bottom_left,
                });
                const full_at: u8 = @intCast((i + 1) * 2);
                const half_at: u8 = @intCast(i * 2 + 1);
                if (blink and self.last_health > hp and hp < full_at) {
                    const flash_x: ?i16 = if (self.last_health >= full_at) HeartFullFlashTexX else if (self.last_health == half_at) HeartHalfFlashTexX else null;
                    if (flash_x) |tex_x| {
                        list.add_sprite(&.{
                            .texture = icon_tex,
                            .pos_offset = .{ .x = slot_x, .y = heart_y },
                            .pos_extent = .{ .x = StatusIconSize, .y = StatusIconSize },
                            .tex_offset = .{ .x = tex_x, .y = 0 },
                            .tex_extent = .{ .x = StatusIconSize, .y = StatusIconSize },
                            .color = Colors.white_fg,
                            .layer = HeartFlashFillLayer,
                            .reference = .bottom_center,
                            .origin = .bottom_left,
                        });
                    }
                }
                const fill_x: ?i16 = if (hp >= full_at) HeartFullTexX else if (hp == half_at) HeartHalfTexX else null;
                if (fill_x) |tex_x| {
                    list.add_sprite(&.{
                        .texture = icon_tex,
                        .pos_offset = .{ .x = slot_x, .y = heart_y },
                        .pos_extent = .{ .x = StatusIconSize, .y = StatusIconSize },
                        .tex_offset = .{ .x = tex_x, .y = 0 },
                        .tex_extent = .{ .x = StatusIconSize, .y = StatusIconSize },
                        .color = Colors.white_fg,
                        .layer = HeartFillLayer,
                        .reference = .bottom_center,
                        .origin = .bottom_left,
                    });
                }
            }
            const air = survival.data.air;
            if (self.is_underwater() or air < World.SurvivalState.max_air) {
                var bubble_i: i16 = 0;
                while (bubble_i < StatusIconCount) : (bubble_i += 1) {
                    const idx: u8 = @intCast(bubble_i);
                    const bubble_x: i16 = if (idx < air)
                        BubbleFullTexX
                    else if (self.bubble_pop_ticks > 0 and idx == self.bubble_pop_slot)
                        BubblePoppedTexX
                    else
                        continue;
                    list.add_sprite(&.{
                        .texture = icon_tex,
                        .pos_offset = .{ .x = StatusRowX + bubble_i * StatusIconStride, .y = AirRowY - hud_y_shift },
                        .pos_extent = .{ .x = StatusIconSize, .y = StatusIconSize },
                        .tex_offset = .{ .x = bubble_x, .y = BubbleTexY },
                        .tex_extent = .{ .x = StatusIconSize, .y = StatusIconSize },
                        .color = Colors.white_fg,
                        .layer = BubbleLayer,
                        .reference = .bottom_center,
                        .origin = .bottom_left,
                    });
                }
            }
        }
        var arrows_buf: [32]u8 = undefined;
        const arrows_label = std.fmt.bufPrint(&arrows_buf, "Arrows: {d}", .{survival.inventory.arrows}) catch unreachable;
        list.add_text(&.{
            .str = arrows_label,
            .pos_x = -StatusRowX,
            .pos_y = StatusRowY - hud_y_shift,
            .color = Colors.white_fg,
            .shadow_color = Colors.menu_gray,
            .spacing = 0,
            .layer = StatusTextLayer,
            .reference = .bottom_center,
            .origin = .bottom_right,
        });
        var score_buf: [32]u8 = undefined;
        const score_label = std.fmt.bufPrint(&score_buf, "Score: &e{d}", .{survival.data.score}) catch unreachable;
        list.add_text(&.{
            .str = score_label,
            .pos_x = -2,
            .pos_y = 2,
            .color = Colors.white_fg,
            .shadow_color = Colors.menu_gray,
            .spacing = 0,
            .layer = StatusTextLayer,
            .reference = .top_right,
            .origin = .top_right,
        });
    }

    self.draw_hotbar_blocks(list, hud_y_shift);
}

const HotbarBlockHalfExtent: f32 = 3.5;

fn draw_hotbar_blocks(self: *const Player, list: *UiDrawList, hud_y_shift: i16) void {
    const screen_w = Rendering.gfx.surface.get_width();
    const screen_h = Rendering.gfx.surface.get_height();
    const ui_scale = Scaling.compute(screen_w, screen_h);
    const max_lx: i32 = @intCast(layout.logical_width(screen_w, ui_scale));
    const max_ly: i32 = @intCast(layout.logical_height(screen_h, ui_scale));

    const hotbar_top: f32 = @floatFromInt(max_ly - 1 - @as(i32, hud_y_shift) - @as(i32, HotbarH));
    const slot_cy: f32 = hotbar_top + 11.0;
    const center_x: f32 = @floatFromInt(@divTrunc(max_lx, 2));

    var i: u8 = 0;
    while (i < HotbarSlots) : (i += 1) {
        const slot = self.hotbar[i];
        if (slot.block.is_air() or slot.count == 0) continue;
        const slot_offset_x: f32 = @floatFromInt(@as(i32, HotbarSlotStride) * @as(i32, i) - 80);
        list.add_iso_block(&.{
            .block = slot.block,
            .cx = center_x + slot_offset_x,
            .cy = slot_cy,
            .half_extent_px = HotbarBlockHalfExtent,
        });
        if (slot.count > 1) {
            var count_buf: [4]u8 = undefined;
            const count_label = std.fmt.bufPrint(&count_buf, "{d}", .{slot.count}) catch unreachable;
            list.add_text(&.{
                .str = count_label,
                .pos_x = HotbarSlotStride * @as(i16, @intCast(i)) - 72,
                .pos_y = -3 - hud_y_shift,
                .color = Colors.white_fg,
                .shadow_color = Colors.menu_gray,
                .spacing = 0,
                .layer = StatusTextLayer,
                .reference = .bottom_center,
                .origin = .bottom_right,
            });
        }
    }
}

fn poll_inputs(self: *Player, sys: *input.InputSystem, dt: f32) ActionEdges {
    var edges: ActionEdges = .{};
    const actions = bindings.actions();
    const active_now = is_gameplay_active(sys);
    const fresh_activation = active_now and !self.gameplay_was_active;
    self.gameplay_was_active = active_now;
    self.age_jump_taps(dt);

    self.move_dir = sys.vector2(actions.move).current;

    const look_raw = sys.vector2(actions.look).current;
    const sens = Options.current.sensitivity * LookPixelToRad;
    self.look_delta = .{ look_raw[0] * sens, look_raw[1] * sens };

    self.look_rate = sys.vector2(actions.look_stick).current;
    const jump = sys.button(actions.jump).current;
    self.jumping = jump == .pressed;
    self.sneaking = sys.button(actions.sneak).current == .pressed;

    const br = sys.button(actions.break_).current;
    const pl = sys.button(actions.place).current;
    self.break_held = br == .pressed;
    self.place_held = pl == .pressed;
    if (Options.uses_old_3ds_controls() and self.break_held and self.place_held) {
        self.break_held = false;
        self.place_held = false;
    }
    self.shoulder_r_held = sys.button(actions.shoulder_r).current == .pressed;
    self.shoulder_l_held = sys.button(actions.shoulder_l).current == .pressed;
    self.playerlist_held = sys.button(actions.playerlist).current == .pressed;

    if (fresh_activation) {
        self.prev_inputs.inventory_toggle = sys.button(actions.inventory_toggle).current;
        if (comptime caps.controls.debug_noclip) {
            self.prev_inputs.noclip = sys.button(actions.noclip).current;
        }
        self.prev_inputs.jump = jump;
        self.prev_inputs.break_ = br;
        self.prev_inputs.place = pl;
        self.prev_inputs.pick_block = sys.button(actions.pick_block).current;
        self.prev_inputs.shoulder_r = sys.button(actions.shoulder_r).current;
        self.prev_inputs.shoulder_l = sys.button(actions.shoulder_l).current;
        self.prev_inputs.playerlist = sys.button(actions.playerlist).current;
        if (caps.controls.view_toggle_shortcuts) {
            self.prev_inputs.hud_toggle = sys.button(actions.hud_toggle).current;
            self.prev_inputs.rain_toggle = sys.button(actions.rain_toggle).current;
        }
        self.prev_inputs.chat_open = sys.button(actions.chat_open).current;
        self.prev_inputs.chat_cmd = sys.button(actions.chat_cmd).current;
        self.prev_inputs.hotbar_left = sys.button(actions.hotbar_left).current;
        self.prev_inputs.hotbar_right = sys.button(actions.hotbar_right).current;
        inline for (0..9) |i| {
            self.prev_inputs.hotbar_slot[i] = sys.button(actions.hotbar_slot[i]).current;
        }
        self.reset_jump_taps();
        self.break_suppressed = true;
        self.place_suppressed = true;
        return edges;
    }

    if (rising_edge(self.prev_inputs.jump, jump)) self.record_jump_tap();
    self.prev_inputs.jump = jump;

    const inv = sys.button(actions.inventory_toggle).current;
    if (rising_edge(self.prev_inputs.inventory_toggle, inv)) {
        self.inventory_toggle_pending = true;
    }
    self.prev_inputs.inventory_toggle = inv;

    if (comptime caps.controls.debug_noclip) {
        const nc = sys.button(actions.noclip).current;
        if (rising_edge(self.prev_inputs.noclip, nc)) {
            self.noclip = !self.noclip;
            if (self.noclip) {
                self.vel_x = 0;
                self.vel_y = 0;
                self.vel_z = 0;
            } else {
                self.on_ground = collision.on_ground(self.pos_x, self.pos_y, self.pos_z);
            }
        }
        self.prev_inputs.noclip = nc;
    }

    if (Options.uses_old_3ds_controls()) {
        const both_held = br == .pressed and pl == .pressed;
        const break_pressed = rising_edge(self.prev_inputs.break_, br);
        const place_pressed = rising_edge(self.prev_inputs.place, pl);
        self.break_held = br == .pressed and !both_held;
        self.place_held = pl == .pressed and !both_held;

        if (both_held and (break_pressed or place_pressed)) {
            self.inventory_toggle_pending = true;
            self.break_repeat_timer = 0;
            self.place_repeat_timer = 0;
        } else {
            if (break_pressed) edges.break_pressed = true;
            if (place_pressed) edges.place_pressed = true;
        }
    } else {
        self.break_held = br == .pressed;
        if (rising_edge(self.prev_inputs.break_, br)) {
            edges.break_pressed = true;
        }

        self.place_held = pl == .pressed;
        if (rising_edge(self.prev_inputs.place, pl)) {
            edges.place_pressed = true;
        }
    }
    self.prev_inputs.break_ = br;
    self.prev_inputs.place = pl;

    const pb = sys.button(actions.pick_block).current;
    if (rising_edge(self.prev_inputs.pick_block, pb)) {
        edges.pick_pressed = true;
    }
    self.prev_inputs.pick_block = pb;

    const sr = sys.button(actions.shoulder_r).current;
    self.shoulder_r_held = sr == .pressed;
    if (rising_edge(self.prev_inputs.shoulder_r, sr)) {
        if (self.shoulder_l_held) {
            self.inventory_toggle_pending = true;
            self.pending_shoulder_break = false;
            self.pending_shoulder_place = false;
        } else {
            self.pending_shoulder_break = true;
        }
    }
    self.prev_inputs.shoulder_r = sr;

    const sl = sys.button(actions.shoulder_l).current;
    self.shoulder_l_held = sl == .pressed;
    if (rising_edge(self.prev_inputs.shoulder_l, sl)) {
        if (self.shoulder_r_held) {
            self.inventory_toggle_pending = true;
            self.pending_shoulder_break = false;
            self.pending_shoulder_place = false;
        } else {
            self.pending_shoulder_place = true;
        }
    }
    self.prev_inputs.shoulder_l = sl;

    const pll = sys.button(actions.playerlist).current;
    self.playerlist_held = pll == .pressed;
    if (rising_edge(self.prev_inputs.playerlist, pll)) {
        self.playerlist_edge = true;
        self.playerlist_edge_controller = playerlist_controller_pressed_this_frame(sys);
    }
    self.prev_inputs.playerlist = pll;

    if (caps.controls.view_toggle_shortcuts) {
        const hud = sys.button(actions.hud_toggle).current;
        if (rising_edge(self.prev_inputs.hud_toggle, hud)) self.hud_toggle_pending = true;
        self.prev_inputs.hud_toggle = hud;

        const rain = sys.button(actions.rain_toggle).current;
        if (rising_edge(self.prev_inputs.rain_toggle, rain)) self.rain_toggle_pending = true;
        self.prev_inputs.rain_toggle = rain;
    }

    const co = sys.button(actions.chat_open).current;
    if (rising_edge(self.prev_inputs.chat_open, co)) self.chat_open_pending = true;
    self.prev_inputs.chat_open = co;

    const cc = sys.button(actions.chat_cmd).current;
    if (rising_edge(self.prev_inputs.chat_cmd, cc)) self.chat_cmd_pending = true;
    self.prev_inputs.chat_cmd = cc;

    const hl = sys.button(actions.hotbar_left).current;
    if (rising_edge(self.prev_inputs.hotbar_left, hl)) {
        self.selected_slot = if (self.selected_slot == 0) HotbarSlots - 1 else self.selected_slot - 1;
    }
    self.prev_inputs.hotbar_left = hl;

    const hr = sys.button(actions.hotbar_right).current;
    if (rising_edge(self.prev_inputs.hotbar_right, hr)) {
        self.selected_slot = if (self.selected_slot + 1 >= HotbarSlots) 0 else self.selected_slot + 1;
    }
    self.prev_inputs.hotbar_right = hr;

    inline for (0..9) |i| {
        const cur = sys.button(actions.hotbar_slot[i]).current;
        if (rising_edge(self.prev_inputs.hotbar_slot[i], cur)) {
            self.selected_slot = @intCast(i);
        }
        self.prev_inputs.hotbar_slot[i] = cur;
    }

    const scroll = sys.axis(actions.hotbar_scroll).current;
    if (scroll > HotbarScrollDeadband) {
        self.selected_slot = if (self.selected_slot == 0) HotbarSlots - 1 else self.selected_slot - 1;
    } else if (scroll < -HotbarScrollDeadband) {
        self.selected_slot = if (self.selected_slot + 1 >= HotbarSlots) 0 else self.selected_slot + 1;
    }
    return edges;
}

fn age_jump_taps(self: *Player, dt: f32) void {
    if (self.jump_tap_count == 0) return;
    self.jump_tap_elapsed += dt;
    if (self.jump_tap_elapsed > FlyTapWindow) self.reset_jump_taps();
}

fn record_jump_tap(self: *Player) void {
    if (self.jump_tap_count == 0) {
        self.jump_tap_count = 1;
        self.jump_tap_elapsed = 0;
        return;
    }

    self.jump_tap_count += 1;
    self.jump_tap_elapsed = 0;
    if (self.jump_tap_count == 2) {
        self.fly_tap_event = .double;
    } else {
        self.fly_tap_event = .triple;
        self.reset_jump_taps();
    }
}

fn reset_jump_taps(self: *Player) void {
    self.jump_tap_count = 0;
    self.jump_tap_elapsed = 0;
}

fn is_gameplay_active(sys: *input.InputSystem) bool {
    const top = sys.stack_top() orelse return false;
    const set = bindings.handle() orelse return false;
    return @backingInt(top.actions) == @backingInt(set);
}

fn playerlist_controller_button() input.Button {
    if (Options.uses_single_stick_controls()) {
        return switch (Options.current.psp_jump_mode) {
            .up => .Back,
            .select => .DpadUp,
        };
    }
    return .Back;
}

fn playerlist_controller_pressed_this_frame(sys: *input.InputSystem) bool {
    const button = playerlist_controller_button();
    for (sys.frame_events()) |ev| {
        switch (ev.kind) {
            .gamepad_button_down => |b| if (b.button == button) return true,
            else => {},
        }
    }
    return false;
}

fn do_break(self: *Player) void {
    if (!self.mouse_captured) return;
    if (self.held_renderer) |hr| hr.trigger_dig();
    const hit = self.selected orelse return;
    const block_id = World.provider.get_block(hit.x, hit.y, hit.z);
    if (!block_id.is_breakable()) return;
    if (!block_id.is_air()) {
        if (self.particle_sink) |ps| {
            ps.spawn_break(block_id, hit.x, hit.y, hit.z);
        }
        SoundManager.play_dig(block_id, hit.x, hit.y, hit.z);
        if (!self.on_ground) {
            self.pending_break = .{
                .x = hit.x,
                .y = hit.y,
                .z = hit.z,
                .timer = 0.25,
            };
        }
    }
    send_block_change(self.writer, hit.x, hit.y, hit.z, 0, .air);
}

fn do_pick_block(self: *Player) void {
    if (!self.mouse_captured or World.game_mode() == .survival_test) return;
    const hit = self.selected orelse return;
    const block = World.provider.get_block(hit.x, hit.y, hit.z);
    if (!block.in_inventory()) return;

    assert(self.selected_slot < HotbarSlots);
    if (self.hotbar[self.selected_slot].block == block) return;

    var i: u8 = 0;
    while (i < HotbarSlots) : (i += 1) {
        if (self.hotbar[i].block == block) {
            self.selected_slot = i;
            return;
        }
    }

    self.hotbar[self.selected_slot] = .{ .block = block, .count = 1 };
}

fn do_place(self: *Player) void {
    if (!self.mouse_captured) return;
    assert(self.selected_slot < HotbarSlots);
    const slot = &self.hotbar[self.selected_slot];
    const block = slot.block;
    if (block.is_air() or slot.count == 0) return;

    if (self.survival) |survival| {
        if (block == .mushroom_1 or block == .mushroom_2) {
            if (block == .mushroom_1 and survival.data.health >= World.SurvivalState.max_health) return;
            proto.send_consume_item_to_server(self.writer, self.selected_slot, block) catch return;
            self.writer.flush() catch {};
            if (self.held_renderer) |hr| hr.trigger_place();
            return;
        }
    }

    const hit = self.selected orelse return;
    if (!hit.has_place) return;
    const target = World.provider.get_block(hit.place_x, hit.place_y, hit.place_z);
    const target_replaceable = target.is_place_replaceable();
    const promotes_to_double_slab = block == .slab and
        (target == .slab or (target_replaceable and hit.place_y > 0 and
            World.provider.get_block(hit.place_x, hit.place_y - 1, hit.place_z) == .slab));
    if (!target_replaceable and !promotes_to_double_slab) return;
    const bx0: f32 = @floatFromInt(hit.place_x);
    const by0: f32 = @floatFromInt(hit.place_y);
    const bz0: f32 = @floatFromInt(hit.place_z);
    const bh: f32 = if (target == .slab and promotes_to_double_slab) 1.0 else block.collision_height();
    const overlaps = bh > 0 and
        self.pos_x + collision.HalfW > bx0 and
        self.pos_x - collision.HalfW < bx0 + 1.0 and
        self.pos_y + collision.Height > by0 and
        self.pos_y < by0 + bh and
        self.pos_z + collision.HalfW > bz0 and
        self.pos_z - collision.HalfW < bz0 + 1.0;
    if (overlaps) return;
    send_block_change(self.writer, hit.place_x, hit.place_y, hit.place_z, 1, block);
    if (self.held_renderer) |hr| hr.trigger_place();
    // Promoted slabs already have collision and may target a different cell.
    if (block.collision_height() > 0 and !promotes_to_double_slab and !block.has_gravity()) {
        self.pending_block = .{
            .x = hit.place_x,
            .y = hit.place_y,
            .z = hit.place_z,
            .block = block,
        };
    }
}

fn send_block_change(w: *std.Io.Writer, x: u16, y: u16, z: u16, mode: u8, block: Block) void {
    proto.send_set_block_to_server(w, x, y, z, mode, block) catch |err| {
        std.log.scoped(.player).err("send_set_block_to_server: {}", .{err});
        return;
    };
    w.flush() catch |err| {
        std.log.scoped(.player).err("writer.flush: {}", .{err});
    };
}
