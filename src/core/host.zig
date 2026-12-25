//! Host operations injected at the client/server composition point. World and
//! protocol modules remain independent of the engine and native SDKs.
const std = @import("std");

pub const WriteBody = struct {
    context: *const anyopaque,
    write_fn: *const fn (*const anyopaque, *std.Io.Writer) anyerror!void,

    pub fn write(self: WriteBody, writer: *std.Io.Writer) !void {
        try self.write_fn(self.context, writer);
    }
};

pub const ReplaceResult = struct { bytes: u64, previous_retained: bool };
pub var replace_file: ?*const fn (std.Io, std.Io.Dir, []const u8, WriteBody) anyerror!ReplaceResult = null;

pub fn write_replace(io: std.Io, dir: std.Io.Dir, path: []const u8, body: WriteBody) !ReplaceResult {
    const replace = replace_file orelse return error.HostServicesUnavailable;
    return replace(io, dir, path, body);
}

pub const ThreadHandle = *anyopaque;

pub const ThreadSpawner = struct {
    spawn: *const fn (std.mem.Allocator, [:0]const u8, *const fn (*anyopaque) void, *anyopaque) anyerror!ThreadHandle,
    join: *const fn (std.mem.Allocator, ThreadHandle) void,
};

pub var thread_spawner: ?ThreadSpawner = null;

pub fn spawn_thread(
    allocator: std.mem.Allocator,
    name: [:0]const u8,
    entry: *const fn (*anyopaque) void,
    context: *anyopaque,
) !ThreadHandle {
    const spawner = thread_spawner orelse return error.HostServicesUnavailable;
    return spawner.spawn(allocator, name, entry, context);
}

pub fn join_thread(allocator: std.mem.Allocator, handle: ThreadHandle) void {
    const spawner = thread_spawner orelse unreachable;
    spawner.join(allocator, handle);
}

pub const ReceivePollResult = union(enum) {
    bytes: usize,
    timeout,
    canceled,
    closed,
    failed,
};

pub var receive_poll: ?*const fn (std.Io, *const std.Io.net.Stream, []u8, i64) ReceivePollResult = null;
pub var configure_accepted_stream: ?*const fn (std.Io, std.Io.net.Stream) void = null;
