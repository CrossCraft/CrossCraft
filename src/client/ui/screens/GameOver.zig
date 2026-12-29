const std = @import("std");
const Ui = @import("../Ui.zig");
const Prompts = @import("../Prompts.zig");
const widget_id = @import("../widget_id.zig");

pub const Widget = enum(u16) {
    respawn = 1,
    quit = 2,
    _,
};

pub const Action = enum { none, respawn, quit };

pub const DimLayer: u8 = 1;
pub const LayerBase: u8 = 2;

pub fn wid(w: Widget) widget_id.WidgetId {
    return widget_id.from(Widget, w);
}

pub fn run(ui: *Ui, score: u32, is_singleplayer: bool) Action {
    var col = ui.stack(.{ .axis = .vertical, .anchor = .middle_center, .cross_align = .center, .gap = 6 });
    var action: Action = .none;

    ui.label_scaled("Game over!", 2);
    var score_buf: [32]u8 = undefined;
    const score_label = std.fmt.bufPrint(&score_buf, "Score: &e{d}", .{score}) catch "Score: &e0";
    ui.label(score_label);
    ui.spacer(0, 6);

    if (ui.button(wid(.respawn), "Respawn", .{})) action = .respawn;
    const quit_label = if (is_singleplayer) "Save and quit to menu" else "Disconnect";
    if (ui.button(wid(.quit), quit_label, .{}) and action == .none) action = .quit;
    col.end();

    ui.prompts(&.{Prompts.select()});
    return action;
}
