const std = @import("std");
const assert = std.debug.assert;
const blocks = @import("blocks.zig");
const st = @import("survival_protocol");

const Block = blocks.Block;
const EntityKind = st.EntityKind;

pub const ItemDrop = struct {
    block: Block,
    min_count: u8 = 1,
    max_count: u8 = 1,
    /// Drops with probability 1 / chance_denom (1 = guaranteed).
    chance_denom: u8 = 1,
};

pub const BlockDrop = union(enum) {
    unbreakable,
    /// Left-clicking TNT ignites it instead of dropping an item.
    ignite_tnt,
    item: ItemDrop,
};

pub const block_drops: [blocks.BlockCapacity]BlockDrop = blk: {
    var table: [blocks.BlockCapacity]BlockDrop = @splat(.unbreakable);
    for (@typeInfo(Block).@"enum".field_values) |raw_id| {
        const block: Block = @fromBackingInt(raw_id);
        const drop: BlockDrop = switch (block) {
            .air,
            .bedrock,
            .flowing_water,
            .still_water,
            .flowing_lava,
            .still_lava,
            => .unbreakable,
            .tnt => .ignite_tnt,
            .stone => .{ .item = .{ .block = .cobblestone } },
            .grass => .{ .item = .{ .block = .dirt } },
            .log => .{ .item = .{ .block = .planks, .min_count = 3, .max_count = 5 } },
            // 1/10 sapling drop rate from Classic 0.24_SURVIVAL_TEST.
            .leaves => .{ .item = .{ .block = .sapling, .chance_denom = 10 } },
            .coal_ore => .{ .item = .{ .block = .slab } },
            .iron_ore => .{ .item = .{ .block = .iron } },
            .gold_ore => .{ .item = .{ .block = .gold } },
            else => .{ .item = .{ .block = block } },
        };
        if (drop == .item) {
            assert(drop.item.min_count > 0);
            assert(drop.item.min_count <= drop.item.max_count);
            assert(drop.item.chance_denom > 0);
        }
        table[raw_id] = drop;
    }
    break :blk table;
};

/// Half-heart health deltas for edible blocks; null means inedible.
pub const food_health: [blocks.BlockCapacity]?i8 = blk: {
    var table: [blocks.BlockCapacity]?i8 = @splat(null);
    table[@backingInt(Block.mushroom_1)] = 5;
    table[@backingInt(Block.mushroom_2)] = -3;
    break :blk table;
};

const entity_kind_values = @typeInfo(EntityKind).@"enum".field_values;

pub const mob_kill_scores: [entity_kind_values.len]u32 = blk: {
    var table: [entity_kind_values.len]u32 = @splat(0);
    for (entity_kind_values, 0..) |raw_id, idx| {
        assert(raw_id == idx);
        const kind: EntityKind = @fromBackingInt(raw_id);
        table[idx] = switch (kind) {
            .pig => 10,
            .sheep => 10,
            .zombie => 80,
            .spider => 105,
            .skeleton => 120,
            .creeper => 200,
            .fallen_item, .primed_tnt, .arrow => 0,
        };
    }
    break :blk table;
};

comptime {
    _ = block_drops;
    _ = food_health;
    _ = mob_kill_scores;
}
