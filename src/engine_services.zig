//! Aether adapters installed by executable hosts, never imported by Core.
const std = @import("std");
const ae = @import("aether");
const capabilities = @import("capabilities");
const core = @import("core");
const Worker = core.CompressWorker;
const caps = capabilities.ClientType(ae);

pub fn install() void {
    Worker.scheduler = .{ .init = create, .deinit = destroy, .start = start, .submit = submit, .cancel = cancel };
    core.Host.replace_file = replace_file;
    core.Host.thread_spawner = .{ .spawn = spawn_host_thread, .join = join_host_thread };
}

const slot_count = core.Server.MaxPlayers + 2;
const Slot = struct {
    job: ae.Jobs.Job = .{ .context = undefined, .run = run },
    request: *Worker.Job = undefined,

    fn run(context: *anyopaque) !void {
        const self: *Slot = @ptrCast(@alignCast(context));
        // Completion is the final access to the game's borrowed request. The
        // slot remains alive until the engine publishes its own completion.
        const request = self.request;
        request.run(request) catch |err| {
            request.err = err;
        };
        request.mark_done();
    }
};

const Scheduler = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    executor: *ae.Jobs.Executor,
    slots: [slot_count]Slot = @splat(.{}),
    mutex: std.Io.Mutex = .init,
};

fn create(allocator: std.mem.Allocator, io: std.Io) !*anyopaque {
    const self = try allocator.create(Scheduler);
    errdefer allocator.destroy(self);
    self.* = .{ .allocator = allocator, .io = io, .executor = try ae.Jobs.Executor.init(allocator, io, .{
        .capacity = slot_count,
        .mode = if (ae.System.info().background_workers) .manual else .inline_execution,
    }) };
    for (&self.slots) |*slot| slot.job.context = slot;
    return self;
}

fn destroy(context: *anyopaque) void {
    const self: *Scheduler = @ptrCast(@alignCast(context));
    self.executor.deinit();
    self.allocator.destroy(self);
}

fn start(context: *anyopaque, name: [:0]const u8) !void {
    const self: *Scheduler = @ptrCast(@alignCast(context));
    if (self.executor.mode == .inline_execution) return;
    // Match the app thread's priority so single-core strict-priority consoles
    // (PSP, 3DS) neither starve compression nor invert locks shared with network workers.
    try self.executor.start_thread(.{
        .name = name,
        .stack_size = 512 * 1024,
        .priority = ae.Util.Thread.current_priority(),
    });
}

fn submit(context: *anyopaque, request: *Worker.Job) !void {
    const self: *Scheduler = @ptrCast(@alignCast(context));
    // Inline mode has a single app-thread producer. Release the adapter lock
    // before invoking callbacks so nested game submissions remain serial.
    var locked = true;
    self.mutex.lockUncancelable(self.io);
    defer if (locked) self.mutex.unlock(self.io);

    for (&self.slots) |*slot| {
        if (slot.job.state.load(.acquire) != .idle and !slot.job.is_done()) continue;
        slot.request = request;
        if (self.executor.mode == .inline_execution) {
            self.mutex.unlock(self.io);
            locked = false;
        }
        try self.executor.submit(&slot.job);
        return;
    }
    return error.QueueFull;
}

fn cancel(context: *anyopaque, request: *Worker.Job) bool {
    const self: *Scheduler = @ptrCast(@alignCast(context));
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);

    for (&self.slots) |*slot| {
        if (slot.job.state.load(.acquire) == .idle or slot.job.is_done()) continue;
        if (slot.request == request and self.executor.cancel(&slot.job)) {
            request.err = error.Canceled;
            request.mark_done();
            return true;
        }
    }
    return false;
}

fn replace_file(io: std.Io, dir: std.Io.Dir, path: []const u8, body: core.Host.WriteBody) !core.Host.ReplaceResult {
    const result = try ae.Storage.write_replace(io, dir, path, body, .{});
    return .{ .bytes = result.bytes, .previous_retained = result.previous_retained };
}

const SpawnedThread = struct {
    thread: ae.Util.Thread,
};

fn run_host_thread(entry: *const fn (*anyopaque) void, context: *anyopaque) void {
    entry(context);
}

fn spawn_host_thread(
    allocator: std.mem.Allocator,
    name: [:0]const u8,
    entry: *const fn (*anyopaque) void,
    context: *anyopaque,
) !core.Host.ThreadHandle {
    const slot = try allocator.create(SpawnedThread);
    errdefer allocator.destroy(slot);

    const default_stack = (ae.Util.ThreadConfig{}).stack_size;
    const stack_size: usize = if (default_stack > 64 * 1024) default_stack else 64 * 1024;
    slot.thread = try ae.Util.Thread.spawn(.{
        .name = name,
        .stack_size = stack_size,
        .priority = ae.Util.Thread.current_priority(),
        .allocator = if (caps.networking.thread_uses_pool_allocator) allocator else null,
    }, run_host_thread, .{ entry, context });
    return slot;
}

fn join_host_thread(allocator: std.mem.Allocator, handle: core.Host.ThreadHandle) void {
    const slot: *SpawnedThread = @ptrCast(@alignCast(handle));
    slot.thread.join();
    allocator.destroy(slot);
}
