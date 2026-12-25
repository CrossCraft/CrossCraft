const std = @import("std");
const assert = std.debug.assert;
const Ui = @import("../Ui.zig");
const Prompts = @import("../Prompts.zig");
const widget_id = @import("../widget_id.zig");
const AuthStore = @import("../../auth/AuthStore.zig");
const CrossCraftAuth = @import("../../auth/CrossCraftAuth.zig");

pub const Widget = enum(u16) {
    retry = 1,
    back = 2,
    _,
};

pub const Status = enum {
    starting,
    waiting,
    poll_retrying,
    poll_rate_limited,
    expired,
    rate_limited,
    busy,
    key_failed,
    save_failed,
    failed,
};

pub const View = struct {
    status: Status,
    code: []const u8 = "",
    fingerprint: []const u8 = "",
};

pub const Action = enum { none, retry, back };

pub fn wid(w: Widget) widget_id.WidgetId {
    return widget_id.from(Widget, w);
}

pub fn run(ui: *Ui, view: View) Action {
    assert(view.code.len <= CrossCraftAuth.link_code_max_len);
    assert(view.fingerprint.len == 0 or view.fingerprint.len == AuthStore.fingerprint_len);

    var col = ui.stack(.{ .axis = .vertical, .anchor = .middle_center, .cross_align = .center, .gap = 6 });
    var action: Action = .none;

    ui.label("Link Device");
    switch (view.status) {
        .starting => {
            ui.label("Requesting link code...");
            if (view.fingerprint.len > 0) ui.label(ui.fmt("Fingerprint: {s}", .{view.fingerprint}));
            ui.spacer(0, 6);
            if (ui.button(wid(.back), "Cancel", .{}) and action == .none) action = .back;
        },
        .waiting, .poll_retrying, .poll_rate_limited => {
            assert(view.code.len > 0);
            assert(view.fingerprint.len == AuthStore.fingerprint_len);
            ui.label("Go to: crosscraft.io/link");
            ui.label(ui.fmt("Code: &e{s}", .{view.code}));
            ui.label(ui.fmt("Fingerprint: {s}", .{view.fingerprint}));
            const note: []const u8 = switch (view.status) {
                .waiting => "Waiting for approval...",
                .poll_retrying => "&cConnection lost; retrying...",
                .poll_rate_limited => "&eRate limited; retrying...",
                else => unreachable,
            };
            ui.label(note);
            ui.spacer(0, 6);
            if (ui.button(wid(.back), "Cancel", .{}) and action == .none) action = .back;
        },
        .expired, .rate_limited, .busy, .key_failed, .save_failed, .failed => {
            const msg: []const u8 = switch (view.status) {
                .expired => "&cLink code expired",
                .rate_limited => "&cRate limited; try again",
                .busy => "&cService busy; try again",
                .key_failed => "&cCould not create device key",
                .save_failed => "&cCould not save account",
                .failed => "&cCould not reach crosscraft.io",
                else => unreachable,
            };
            ui.label(msg);
            ui.spacer(0, 6);
            if (ui.button(wid(.retry), "Try Again", .{}) and action == .none) action = .retry;
            if (ui.button(wid(.back), "Back", .{}) and action == .none) action = .back;
        },
    }
    col.end();

    ui.prompts(&.{ Prompts.select(), Prompts.back() });
    if (action == .none and ui.cancel_pressed()) action = .back;
    return action;
}
