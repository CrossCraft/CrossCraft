const ae = @import("aether");
const capabilities = @import("capabilities");
const Ui = @import("../Ui.zig");
const Prompts = @import("../Prompts.zig");
const core = @import("core");
const widget_id = @import("../widget_id.zig");

const caps = capabilities.ClientType(ae);

pub const Widget = enum(u16) {
    back = 1,
    options = 2,
    lan = 3,
    save = 4,
    dump_world = 5,
    quit = 6,
    _,
};

pub const Action = enum { none, back, options, toggle_lan, save, dump_world, quit };

pub const DimLayer: u8 = 1;
pub const LayerBase: u8 = 2;

pub fn wid(w: Widget) widget_id.WidgetId {
    return widget_id.from(Widget, w);
}

pub fn run(ui: *Ui, is_singleplayer: bool, lan_open: bool, game_mode: core.GameMode) Action {
    var col = ui.stack(.{ .axis = .vertical, .anchor = .middle_center, .cross_align = .center, .gap = 4 });
    var action: Action = .none;

    ui.label("Game menu");
    if (ui.button(wid(.back), "Back to game", .{})) action = .back;
    if (ui.button(wid(.options), "Options...", .{}) and action == .none) action = .options;
    if (is_singleplayer) {
        if (comptime caps.networking.multiplayer) {
            if (game_mode != .survival_test) {
                const lan_label = if (lan_open) "Close LAN" else "Open to LAN";
                if (ui.button(wid(.lan), lan_label, .{}) and action == .none) action = .toggle_lan;
            }
        }
        const save_label = if (comptime caps.saves.download) "Download .cw" else "Save level...";
        if (ui.button(wid(.save), save_label, .{}) and action == .none) action = .save;
    } else {
        if (ui.button(wid(.dump_world), "Dump World", .{}) and action == .none) action = .dump_world;
    }
    if (ui.button(wid(.quit), if (is_singleplayer) "Save and quit to menu" else "Disconnect", .{}) and action == .none) action = .quit;
    col.end();

    ui.prompts(&.{ Prompts.select(), Prompts.back() });
    if (action == .none and ui.cancel_pressed()) action = .back;
    return action;
}
