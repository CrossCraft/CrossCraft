const std = @import("std");

pub const GameMode = enum {
    classic,
    survival_test,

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
