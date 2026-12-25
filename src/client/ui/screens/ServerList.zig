const std = @import("std");
const assert = std.debug.assert;
const Ui = @import("../Ui.zig");
const Prompts = @import("../Prompts.zig");
const TextFormat = @import("../TextFormat.zig");
const widget_id = @import("../widget_id.zig");
const CrossCraftAuth = @import("../../auth/CrossCraftAuth.zig");
const Math = @import("math");

pub const WidgetId = widget_id.WidgetId;
pub const Entry = CrossCraftAuth.ServerEntry;

pub const Widget = enum(u16) {
    direct_connect = 1,
    refresh = 2,
    back = 3,
    list = 4,
    account = 5,
    _,
};

pub const Status = enum {
    loading,
    ready,
    rate_limited,
    failed,
};

pub const Result = union(enum) {
    none,
    direct_connect,
    account,
    refresh,
    back,
    select: u8,
};

pub fn wid(w: Widget) WidgetId {
    return widget_id.from(Widget, w);
}

// Stays below both UiState's 64-focusable cap and PSP's 192-command DrawList cap.
pub const max_servers: u8 = 48;
pub const visible_rows: u8 = 5;
pub const row_base: u16 = 300;
const list_width: i16 = 200;
const half_button_width: i16 = 98;
const suffix_buf_len: usize = 20;
// +2 for optional "&f" color reset before the player-count suffix.
const max_label_len: usize = @sizeOf(@FieldType(Entry, "name_buf")) + 2 + suffix_buf_len;

pub fn wid_for_row(i: u8) WidgetId {
    assert(i < max_servers);
    return widget_id.raw(row_base + @as(u16, i));
}

pub fn run(ui: *Ui, entries: []const Entry, status: Status, account_name: ?[]const u8) Result {
    assert(entries.len <= max_servers);
    var col = ui.stack(.{ .axis = .vertical, .anchor = .middle_center, .cross_align = .center, .gap = 4 });
    var result: Result = .none;

    ui.label("Multiplayer");
    {
        var list = ui.scroll_list(wid(.list), .{
            .width = list_width,
            .height = visible_rows * 22 - 2,
            .gap = 2,
        });
        defer list.end();

        if (entries.len > 0) {
            const inner_w: i16 = Math.max(list_width - 2 * Ui.ButtonStyle.classic.text_padding_x, 0);
            for (entries, 0..) |*entry, i| {
                const row: u8 = @intCast(i);
                var suffix_buf: [suffix_buf_len]u8 = undefined;
                const suffix = std.fmt.bufPrint(&suffix_buf, " ({d}/{d})", .{ entry.users, entry.max_players }) catch "";
                const suffix_w = ui.fonts.string_width(suffix, 0, 1);
                const fit = ui.fonts.fit_width(entry.name(), Math.max(inner_w - suffix_w - 2, 0), 0, 1);
                const prefix = entry.name()[0..fit];
                var has_color = false;
                var pos: usize = 0;
                while (pos < prefix.len) {
                    if (TextFormat.control_length(prefix[pos..]) != 0) {
                        has_color = true;
                        break;
                    }
                    pos += 1;
                }
                const reset: []const u8 = if (has_color) "&f" else "";
                const display_suffix = if (fit == 0) std.mem.trimStart(u8, suffix, " ") else suffix;
                var label_buf: [max_label_len]u8 = undefined;
                const label = std.fmt.bufPrint(&label_buf, "{s}{s}{s}", .{ prefix, reset, display_suffix }) catch entry.name();
                if (ui.button(wid_for_row(row), label, .{}) and result == .none) result = .{ .select = row };
            }
        } else {
            const msg: []const u8 = switch (status) {
                .loading => "Loading servers...",
                .ready => "No servers online",
                .rate_limited => "Rate limited; try again",
                .failed => "Failed to load servers",
            };
            ui.spacer(0, 44);
            ui.label(msg);
        }
    }

    const account_label = if (account_name) |name|
        ui.fmt("Account: {s}", .{name})
    else
        "Account: Sign In";
    if (ui.button(wid(.account), account_label, .{}) and result == .none) result = .account;
    if (ui.button(wid(.direct_connect), "Direct Connection", .{}) and result == .none) result = .direct_connect;
    {
        var row = ui.stack(.{ .axis = .horizontal, .gap = 4 });
        defer row.end();

        const refresh_label = if (status == .loading) "Refreshing..." else "Refresh";
        if (ui.button(wid(.refresh), refresh_label, .{ .width = half_button_width, .enabled = status != .loading }) and result == .none) result = .refresh;
        if (ui.button(wid(.back), "Back", .{ .width = half_button_width }) and result == .none) result = .back;
    }
    col.end();

    ui.prompts(&.{ Prompts.select(), Prompts.back() });
    if (result == .none and ui.cancel_pressed()) result = .back;
    return result;
}
