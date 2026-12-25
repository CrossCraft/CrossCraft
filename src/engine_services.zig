//! Aether adapters installed by executable hosts, never imported by Core.
const std = @import("std");
const ae = @import("aether");
const capabilities = @import("capabilities");
const core = @import("core");
const zitrus = if (capabilities.network.n3ds_soc_sockets) @import("zitrus") else void;
const Worker = core.CompressWorker;
const caps = capabilities.ClientType(ae);

pub fn install() void {
    Worker.scheduler = .{ .init = create, .deinit = destroy, .start = start, .submit = submit, .cancel = cancel };
    core.Host.replace_file = replace_file;
    core.Host.thread_spawner = .{ .spawn = spawn_host_thread, .join = join_host_thread };
    if (comptime capabilities.network.n3ds_soc_sockets) {
        core.Host.receive_poll = n3ds_receive_poll;
        core.Host.configure_accepted_stream = n3ds_configure_accepted_stream;
    }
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

fn n3ds_configure_accepted_stream(io: std.Io, stream: std.Io.net.Stream) void {
    const storage = &zitrus.horizon.Io.global.storage;
    const sock = blk: {
        storage.lock.lockSharedUncancelable(io);
        defer storage.lock.unlockShared(io);

        const idx = switch (stream.socket.handle) {
            .invalid, .cwd => return,
            _ => |fd| fd_blk: {
                const fd_idx = @backingInt(fd);
                if (fd_idx >= storage.fds.items.len) return;
                break :fd_blk storage.fds.items[fd_idx];
            },
        };
        if (idx == .invalid) return;
        const desc = &storage.descriptions.list.items[@backingInt(idx)].value;
        if (desc.flags.kind != .socket) return;
        break :blk desc.stored.socket;
    };
    // zitrus's netAccept leaves accepted sockets blocking, which can stall the single shared soc:u session.
    const soc = storage.net.soc;
    const SocErrno = zitrus.horizon.services.SocketUser.E;
    const maybe_flags = soc.sendFcntl(sock, .get_flags, .{ .none = {} }) catch return;
    if (maybe_flags.errno() != @field(SocErrno, "SUCCESS")) return;
    const flags: zitrus.horizon.services.SocketUser.Descriptor.Flags = @bitCast(@as(u32, @bitCast(@backingInt(maybe_flags))));
    _ = soc.sendFcntl(sock, .set_flags, .{ .flags = .{
        ._unknown0 = flags._unknown0,
        .non_block = true,
        ._unknown1 = flags._unknown1,
    } }) catch {};
}

fn n3ds_receive_poll(io: std.Io, stream: *const std.Io.net.Stream, dst: []u8, poll_ms: i64) core.Host.ReceivePollResult {
    const storage = &zitrus.horizon.Io.global.storage;
    const sock = blk: {
        storage.lock.lockSharedUncancelable(io);
        defer storage.lock.unlockShared(io);

        const idx = switch (stream.socket.handle) {
            .invalid, .cwd => return .failed,
            _ => |fd| fd_blk: {
                const fd_idx = @backingInt(fd);
                if (fd_idx >= storage.fds.items.len) return .failed;
                break :fd_blk storage.fds.items[fd_idx];
            },
        };
        if (idx == .invalid) return .failed;
        const desc = &storage.descriptions.list.items[@backingInt(idx)].value;
        if (desc.flags.kind != .socket) return .failed;
        break :blk desc.stored.socket;
    };
    const soc = storage.net.soc;
    const SocErrno = zitrus.horizon.services.SocketUser.E;
    const deadline_ns = zitrus.horizon.time.getSystemNanoseconds() +
        @as(u96, @intCast(poll_ms)) * std.time.ns_per_ms;

    while (true) {
        io.checkCancel() catch return .canceled;

        // Bypass zitrus's receiveTimeout: its Poll struct layout is wrong and
        // netReceiveOne passes &src_address on TCP sockets then hits unreachable.
        const maybe_recvd = soc.sendReceiveFromMapped(sock, .{ .dont_wait = true }, dst, null) catch return .failed;
        switch (maybe_recvd.errno()) {
            @field(SocErrno, "SUCCESS") => {
                const n: usize = @intCast(@backingInt(maybe_recvd));
                return if (n == 0) .closed else .{ .bytes = n };
            },
            @field(SocErrno, "AGAIN"), @field(SocErrno, "INTR") => {
                if (zitrus.horizon.time.getSystemNanoseconds() >= deadline_ns) return .timeout;
                zitrus.horizon.sleepThread(1_000_000);
            },
            @field(SocErrno, "CONNRESET") => return .closed,
            else => return .failed,
        }
    }
}
