const Ui = @import("../Ui.zig");
const widget_id = @import("../widget_id.zig");

pub const Widget = enum(u16) {
    ip = 1,
    name = 2,
    join = 3,
    back = 4,
    _,
};

pub const IpMax: u8 = 32;
pub const NameMax: u8 = 16;

pub const Ctx = struct {
    ip: *[IpMax]u8,
    ip_len: *u8,
    name: *[NameMax]u8,
    name_len: *u8,
    name_placeholder: []const u8 = "Player",
};

pub const Action = enum { none, join, back };

pub fn wid(w: Widget) widget_id.WidgetId {
    return widget_id.from(Widget, w);
}

pub fn run(ui: *Ui, ctx: *Ctx) Action {
    var col = ui.stack(.{ .axis = .vertical, .anchor = .middle_center, .cross_align = .center, .gap = 4 });
    var action: Action = .none;

    ui.label("Direct Connect");
    ui.label("Server Address");
    var ip_buf: Ui.TextBuf = .{ .bytes = ctx.ip, .len = ctx.ip_len, .max = IpMax };
    _ = ui.text_field(wid(.ip), &ip_buf, .{ .placeholder = "ip:port", .session_id = "direct_connect.ip" });
    ui.label("Name");
    var name_buf: Ui.TextBuf = .{ .bytes = ctx.name, .len = ctx.name_len, .max = NameMax };
    _ = ui.text_field(wid(.name), &name_buf, .{ .placeholder = ctx.name_placeholder, .session_id = "direct_connect.name" });
    if (ui.button(wid(.join), "Join Server", .{})) action = .join;
    if (ui.button(wid(.back), "Back", .{}) and action == .none) action = .back;
    col.end();

    ui.contextual_prompts();
    if (action == .none and ui.cancel_pressed()) action = .back;
    return action;
}
