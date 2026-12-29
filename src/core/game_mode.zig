const std = @import("std");
const st = @import("survival_protocol");
const blocks = @import("blocks.zig");
const Math = @import("math");

pub const SurvivalState = struct {
    pub const max_health: u8 = 20;
    pub const max_air: u8 = 20;
    pub const max_stack: u8 = 99;
    pub const default_arrows: u16 = 20;
    pub const default_score: u32 = 0;
    pub const default_mushroom_count: u8 = 5;
    pub const default_tnt_count: u8 = 10;
    pub const default_slots: [9]st.InventorySlot = blk: {
        var slots: [9]st.InventorySlot = @splat(.{ .block = 0, .count = 0 });
        slots[0] = .{ .block = @backingInt(blocks.Block.mushroom_1), .count = default_mushroom_count };
        slots[1] = .{ .block = @backingInt(blocks.Block.mushroom_2), .count = default_mushroom_count };
        slots[8] = .{ .block = @backingInt(blocks.Block.tnt), .count = default_tnt_count };
        break :blk slots;
    };

    data: st.PlayerStats = .{
        .health = max_health,
        .air = max_air,
        .score = default_score,
    },
    inventory: st.Inventory = .{
        .slots = default_slots,
        .arrows = default_arrows,
    },

    pub fn sanitize(self: *SurvivalState) void {
        self.data.health = Math.min(self.data.health, max_health);
        self.data.air = Math.min(self.data.air, max_air);
        for (&self.inventory.slots) |*slot| {
            const block: blocks.Block = @fromBackingInt(slot.block);
            if (slot.block == 0 or slot.count == 0 or block.is_fluid() or !block.is_breakable()) {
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
