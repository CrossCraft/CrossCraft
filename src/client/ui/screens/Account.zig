const std = @import("std");
const assert = std.debug.assert;
const Ui = @import("../Ui.zig");
const Prompts = @import("../Prompts.zig");
const widget_id = @import("../widget_id.zig");
const AuthStore = @import("../../auth/AuthStore.zig");

pub const Widget = enum(u16) {
    link = 1,
    unlink = 2,
    back = 3,
    _,
};

pub const Action = enum { none, link, unlink, back };

pub fn wid(w: Widget) widget_id.WidgetId {
    return widget_id.from(Widget, w);
}

pub const View = struct {
    username: ?[]const u8 = null,
    fingerprint: ?[]const u8 = null,
    confirm_unlink: bool = false,
    save_failed: bool = false,
};

pub fn run(ui: *Ui, view: View) Action {
    assert(!view.confirm_unlink or view.username != null);
    var col = ui.stack(.{ .axis = .vertical, .anchor = .middle_center, .cross_align = .center, .gap = 6 });
    var action: Action = .none;

    ui.label("CrossCraft Account");
    if (view.username) |name| {
        assert(name.len > 0 and name.len <= AuthStore.username_max);
        ui.label(ui.fmt("Signed in as: {s}", .{name}));
        if (view.fingerprint) |fp| {
            assert(fp.len == AuthStore.fingerprint_len);
            ui.label(ui.fmt("Fingerprint: {s}", .{fp}));
        }
        if (view.confirm_unlink) ui.label("&ePress again to unlink");
        ui.spacer(0, 6);
        if (ui.button(wid(.back), "Back", .{})) action = .back;
        const unlink_label = if (view.confirm_unlink) "Confirm Unlink" else "Unlink Device";
        if (ui.button(wid(.unlink), unlink_label, .{}) and action == .none) action = .unlink;
    } else {
        ui.label("Not signed in");
        ui.label(if (view.save_failed) "&cCould not update auth.dat" else "Link at crosscraft.io/link");
        ui.spacer(0, 6);
        if (ui.button(wid(.link), "Link Device", .{})) action = .link;
        if (ui.button(wid(.back), "Back", .{}) and action == .none) action = .back;
    }
    col.end();

    ui.prompts(&.{ Prompts.select(), Prompts.back() });
    if (action == .none and ui.cancel_pressed()) action = .back;
    return action;
}
