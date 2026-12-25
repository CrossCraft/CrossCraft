//! Shared static storage for mutually exclusive client states.
//! Aether's StateMachine always calls the active state's deinit before
//! invoking the next state's init, so only one state is ever live at once.
const std = @import("std");
const assert = std.debug.assert;
const MenuState = @import("MenuState.zig");
const LoadState = @import("LoadState.zig");
const GameState = @import("GameState.zig");
const DisconnectState = @import("DisconnectState.zig");

const StateUnion = union {
    menu: MenuState,
    load: LoadState,
    game: GameState,
    disconnect: DisconnectState,
};

var storage: [@sizeOf(StateUnion)]u8 align(@alignOf(StateUnion)) = undefined;

pub fn as(comptime T: type) *T {
    comptime {
        assert(@sizeOf(T) <= storage.len);
        assert(@alignOf(T) <= @alignOf(StateUnion));
    }
    assert(@intFromPtr(&storage) % @alignOf(T) == 0);
    return @ptrCast(@alignCast(&storage));
}
