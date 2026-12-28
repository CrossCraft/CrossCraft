const std = @import("std");
const st = @import("survival_protocol");
const Math = @import("math");

pub const SurvivalState = struct {
    pub const max_health: u8 = 20;
    pub const max_air: u8 = 20;
    pub const max_stack: u8 = 99;
    pub const default_arrows: u16 = 20;
    pub const default_score: u32 = 0;

    data: st.PlayerStats = .{
        .health = max_health,
        .air = max_air,
        .score = default_score,
    },
    inventory: st.Inventory = .{
        .slots = @splat(.{ .block = 0, .count = 0 }),
        .arrows = default_arrows,
    },

    pub fn sanitize(self: *SurvivalState) void {
        self.data.health = Math.min(self.data.health, max_health);
        self.data.air = Math.min(self.data.air, max_air);
        for (&self.inventory.slots) |*slot| {
            if (slot.block == 0 or slot.count == 0) {
                slot.* = .{ .block = 0, .count = 0 };
            } else {
                slot.count = Math.min(slot.count, max_stack);
            }
        }
    }
};

pub const GameMode = enum(u8) {
    classic = 0x07,
    survival_test = 0x08,

    pub fn accepts_login(self: GameMode, protocol_version: u8, extension: u8) bool {
        return switch (self) {
            .classic => protocol_version == @backingInt(GameMode.classic),
            .survival_test => protocol_version == @backingInt(GameMode.survival_test) or
                (protocol_version == @backingInt(GameMode.classic) and extension == @backingInt(GameMode.survival_test)),
        };
    }

    pub fn label(self: GameMode) []const u8 {
        return switch (self) {
            .classic => "Classic",
            .survival_test => "Survival Test",
        };
    }

    pub fn parse(text: []const u8) ?GameMode {
        var normalized: [32]u8 = undefined;
        if (text.len > normalized.len) return null;
        var len: usize = 0;
        for (text) |ch| {
            if (ch == ' ' or ch == '_' or ch == '-') continue;
            normalized[len] = std.ascii.toLower(ch);
            len += 1;
        }
        if (std.mem.eql(u8, normalized[0..len], "classic")) return .classic;
        if (std.mem.eql(u8, normalized[0..len], "survivaltest")) return .survival_test;
        return null;
    }
};
