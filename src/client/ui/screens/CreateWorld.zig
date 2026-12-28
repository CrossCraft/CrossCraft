const Ui = @import("../Ui.zig");
const widget_id = @import("../widget_id.zig");
const core = @import("core");
const std = @import("std");

const assert = std.debug.assert;
const wd = core.world_dims;

pub const NameMax: u8 = @import("core").World.CreateName.NameMax;
pub const SeedMax: u8 = NameMax;
const OptionW: i16 = 150;

pub const Widget = enum(u16) {
    name = 1,
    seed = 2,
    world_size = 3,
    world_height = 4,
    world_type = 5,
    gamemode = 6,
    create = 7,
    back = 8,
    _,
};

pub const Ctx = struct {
    name: *[NameMax]u8,
    name_len: *u8,
    seed: *[SeedMax]u8,
    seed_len: *u8,
    size: *wd.WorldSize,
    height: *wd.WorldHeight,
    game_mode: *core.GameMode,
    max_world_volume: usize,
    create_enabled: bool,
};

pub const Action = enum { none, create, back };

pub fn wid(w: Widget) widget_id.WidgetId {
    return widget_id.from(Widget, w);
}

pub fn run(ui: *Ui, ctx: *Ctx) Action {
    assert(ctx.max_world_volume >= wd.from_presets(.tiny, .normal).volume());
    assert(wd.from_presets(ctx.size.*, ctx.height.*).volume() <= ctx.max_world_volume);

    var col = ui.stack(.{ .axis = .vertical, .anchor = .middle_center, .cross_align = .center, .gap = 4 });
    var action: Action = .none;

    ui.label("Create world");
    ui.spacer(0, 2);
    ui.label("Name");
    var name_buf: Ui.TextBuf = .{ .bytes = ctx.name, .len = ctx.name_len, .max = NameMax };
    const name_event = ui.text_field(wid(.name), &name_buf, .{ .placeholder = "world", .session_id = "create_world.name" });

    ui.label("Seed");
    var seed_buf: Ui.TextBuf = .{ .bytes = ctx.seed, .len = ctx.seed_len, .max = SeedMax };
    const seed_event = ui.text_field(wid(.seed), &seed_buf, .{ .placeholder = "", .session_id = "create_world.seed" });

    ui.spacer(0, 2);
    {
        var row = ui.stack(.{ .axis = .horizontal, .anchor = .middle_center, .cross_align = .center, .gap = 4 });
        var gamemode_buf: [32]u8 = undefined;
        const gamemode_label = std.fmt.bufPrint(
            &gamemode_buf,
            "Gamemode: {s}",
            .{ctx.game_mode.label()},
        ) catch "Gamemode";
        if (ui.button(wid(.gamemode), gamemode_label, .{ .width = OptionW })) {
            ctx.game_mode.* = switch (ctx.game_mode.*) {
                .classic => .survival_test,
                .survival_test => .classic,
            };
        }
        _ = ui.button(wid(.world_type), "World Type: Normal", .{ .width = OptionW, .enabled = false });
        row.end();
    }
    {
        var row = ui.stack(.{ .axis = .horizontal, .anchor = .middle_center, .cross_align = .center, .gap = 4 });
        var size_buf: [32]u8 = undefined;
        const size_label = std.fmt.bufPrint(&size_buf, "World Size: {s}", .{ctx.size.label()}) catch "World Size";
        if (ui.button(wid(.world_size), size_label, .{ .width = OptionW })) {
            const count = @typeInfo(wd.WorldSize).@"enum".field_names.len;
            var next: usize = (@as(usize, @backingInt(ctx.size.*)) + 1) % count;
            for (0..count) |_| {
                const candidate: wd.WorldSize = @fromBackingInt(@intCast(next));
                if (wd.from_presets(candidate, .normal).volume() <= ctx.max_world_volume) {
                    ctx.size.* = candidate;
                    break;
                }
                next = (next + 1) % count;
            }
            if (wd.from_presets(ctx.size.*, ctx.height.*).volume() > ctx.max_world_volume) {
                ctx.height.* = .normal;
            }
            assert(wd.from_presets(ctx.size.*, ctx.height.*).volume() <= ctx.max_world_volume);
        }
        var height_buf: [32]u8 = undefined;
        const height_label = std.fmt.bufPrint(&height_buf, "World Height: {s}", .{ctx.height.label()}) catch "World Height";
        if (ui.button(wid(.world_height), height_label, .{ .width = OptionW })) {
            const count = @typeInfo(wd.WorldHeight).@"enum".field_names.len;
            var next: usize = (@as(usize, @backingInt(ctx.height.*)) + 1) % count;
            for (0..count) |_| {
                const candidate: wd.WorldHeight = @fromBackingInt(@intCast(next));
                if (wd.from_presets(.tiny, candidate).volume() <= ctx.max_world_volume) {
                    ctx.height.* = candidate;
                    break;
                }
                next = (next + 1) % count;
            }
            if (wd.from_presets(ctx.size.*, ctx.height.*).volume() > ctx.max_world_volume) {
                var raw = @backingInt(ctx.size.*);
                while (raw > 0) {
                    raw -= 1;
                    const smaller: wd.WorldSize = @fromBackingInt(raw);
                    if (wd.from_presets(smaller, ctx.height.*).volume() <= ctx.max_world_volume) {
                        ctx.size.* = smaller;
                        break;
                    }
                }
            }
            assert(wd.from_presets(ctx.size.*, ctx.height.*).volume() <= ctx.max_world_volume);
        }
        row.end();
    }

    ui.spacer(0, 2);
    if (ui.button(wid(.create), "Create", .{ .enabled = ctx.create_enabled }) and action == .none) action = .create;
    if (ui.button(wid(.back), "Back", .{}) and action == .none) action = .back;
    col.end();

    ui.contextual_prompts();
    if (action == .none and (name_event == .submit or seed_event == .submit) and ctx.create_enabled) action = .create;
    if (action == .none and ui.cancel_pressed()) action = .back;
    return action;
}
