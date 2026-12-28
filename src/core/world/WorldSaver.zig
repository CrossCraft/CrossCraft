// Saves copy live block storage in short read-locked bands. Mutations may occur
// between bands, so this is a race-free progressive capture, not one instant.

const std = @import("std");
const assert = std.debug.assert;
const Host = @import("../host.zig");

const WorldProvider = @import("WorldProvider.zig").WorldProvider;
const fmt_mod = @import("SaveFormat.zig");
const SaveFormat = fmt_mod.SaveFormat;
const SaveContext = fmt_mod.SaveContext;
const compress_worker = @import("../compress_worker.zig");
const Math = @import("math");

const log = std.log.scoped(.world);

const BlockSize = 32768;
const DumpFileNameMax = 256;
const DumpWorldNameMax = 64;

const WorldSaver = @This();

io: std.Io,
save_dir: std.Io.Dir,
save_file_name: []const u8,

format: SaveFormat,
format_for_worker: SaveFormat,

/// Prevents automatic saves of multiplayer worlds.
owned_locally: bool,
/// Pinned storage for an explicit multiplayer world dump.
save_override_active: bool,
save_override_file_name: [DumpFileNameMax]u8,
save_override_file_name_len: u16,
save_override_world_name: [DumpWorldNameMax]u8,
save_override_world_name_len: u8,

/// Requests a rewrite when the loaded and configured formats differ.
needs_format_upgrade: bool,

data_for_worker: *WorldProvider,

// The job state is also the single-flight gate.
cw_job: compress_worker.Job,

pub fn init(io: std.Io, save_dir: std.Io.Dir, save_file_name: []const u8, format: SaveFormat) WorldSaver {
    return .{
        .io = io,
        .save_dir = save_dir,
        .save_file_name = save_file_name,
        .format = format,
        .format_for_worker = format,
        .owned_locally = false,
        .save_override_active = false,
        .save_override_file_name = undefined,
        .save_override_file_name_len = 0,
        .save_override_world_name = undefined,
        .save_override_world_name_len = 0,
        .needs_format_upgrade = false,
        .data_for_worker = undefined,
        .cw_job = .{ .state = .init(.done), .run = cw_save_run },
    };
}

pub fn deinit(self: *WorldSaver) void {
    assert(self.cw_job.is_done());
    self.* = undefined;
}

/// Dispatch an asynchronous, single-flight save.
pub fn save(self: *WorldSaver, data: *WorldProvider) void {
    if (!self.owned_locally) return;
    self.dispatch_save(data, self.format, null) catch |err| switch (err) {
        error.SaveInFlight => log.warn("save already in flight; skipping", .{}),
    };
}

/// Save an explicit snapshot even when the world is not locally owned.
pub fn dump(
    self: *WorldSaver,
    data: *WorldProvider,
    save_file_name: []const u8,
    world_name: []const u8,
    format: SaveFormat,
) !void {
    if (save_file_name.len == 0 or save_file_name.len > self.save_override_file_name.len) {
        return error.InvalidSaveFileName;
    }
    if (world_name.len == 0 or world_name.len > self.save_override_world_name.len) {
        return error.InvalidWorldName;
    }
    try self.dispatch_save(data, format, .{
        .file_name = save_file_name,
        .world_name = world_name,
    });
}

const SaveOverride = struct {
    file_name: []const u8,
    world_name: []const u8,
};

fn dispatch_save(self: *WorldSaver, data: *WorldProvider, format: SaveFormat, override: ?SaveOverride) error{SaveInFlight}!void {
    if (!self.cw_job.try_begin()) return error.SaveInFlight;

    self.cw_job.err = null;
    self.data_for_worker = data;
    self.format_for_worker = format;
    self.save_override_active = override != null;
    if (override) |value| {
        @memcpy(self.save_override_file_name[0..value.file_name.len], value.file_name);
        self.save_override_file_name_len = @intCast(value.file_name.len);
        @memcpy(self.save_override_world_name[0..value.world_name.len], value.world_name);
        self.save_override_world_name_len = @intCast(value.world_name.len);
    }

    compress_worker.submit(&self.cw_job);
}

pub fn save_in_progress(self: *const WorldSaver) bool {
    return !self.cw_job.is_done();
}

/// Wait unconditionally before freeing world storage read by the worker.
pub fn wait_for_save(self: *WorldSaver) void {
    self.cw_job.wait(self.io);
}

/// Cancel a queued save while unwinding initialization before the worker starts.
pub fn cancel_pending_before_compressor(self: *WorldSaver) void {
    if (self.cw_job.is_done()) return;
    _ = compress_worker.cancel_pending_before_worker(&self.cw_job);
}

fn cw_save_run(base: *compress_worker.Job) anyerror!void {
    const self: *WorldSaver = @fieldParentPtr("cw_job", base);
    save_worker(self);
}

fn save_worker(self: *WorldSaver) void {
    assert(!self.cw_job.is_done());
    assert(self.owned_locally or self.save_override_active);
    assert(self.save_override_file_name_len <= self.save_override_file_name.len);
    assert(self.save_override_world_name_len <= self.save_override_world_name.len);
    const save_file_name = if (self.save_override_active)
        self.save_override_file_name[0..self.save_override_file_name_len]
    else
        self.save_file_name;
    const start = std.Io.Clock.Timestamp.now(self.io, .boot);
    const data = self.data_for_worker;
    const real_ns: i64 = @truncate(std.Io.Clock.Timestamp.now(self.io, .real).raw.nanoseconds);
    const last_modified_ms = @divTrunc(real_ns, std.time.ns_per_ms);
    var world_name_buf: [DumpWorldNameMax]u8 = undefined;
    const ctx: SaveContext = blk: {
        data.lock_shared(self.io);
        defer data.unlock_shared(self.io);

        const meta = data.meta_const();
        assert(meta.name_len <= meta.name.len);

        const world_name = if (self.save_override_active)
            self.save_override_world_name[0..self.save_override_world_name_len]
        else
            meta.name[0..meta.name_len];
        @memcpy(world_name_buf[0..world_name.len], world_name);
        break :blk .{
            .dims = data.dims(),
            .seed = meta.seed,
            .tick_count = meta.tick_count,
            .game_mode = meta.game_mode,
            .survival = meta.survival,
            .world = data,
            .io = self.io,
            .name = world_name_buf[0..world_name.len],
            .uuid = meta.uuid,
            .spawn = data.save_spawn(self.io),
            .time_created = meta.time_created,
            .last_modified = last_modified_ms,
        };
    };
    const body: SaveBody = .{ .format = self.format_for_worker, .context = ctx };
    const replacement = Host.write_replace(self.io, self.save_dir, save_file_name, .{
        .context = &body,
        .write_fn = SaveBody.write,
    }) catch |err| {
        self.cw_job.err = err;
        log.err("Failed to save world to '{s}': {}", .{ save_file_name, err });
        return;
    };
    if (replacement.previous_retained) log.warn("Saved '{s}', but previous backup needs cleanup", .{save_file_name});
    const total_bytes = replacement.bytes;
    const end = std.Io.Clock.Timestamp.now(self.io, .boot);

    const elapsed_ns: i64 = @truncate(end.raw.nanoseconds - start.raw.nanoseconds);
    const elapsed_us: i64 = Math.max(1, @divTrunc(elapsed_ns, std.time.ns_per_us));
    const kib_per_s: u64 = (total_bytes * std.time.us_per_s) /
        (@as(u64, @intCast(elapsed_us)) * 1024);
    log.info("Saved world to {s} ({d} bytes in {d}us, {d} KiB/s)", .{
        save_file_name, total_bytes, elapsed_us, kib_per_s,
    });
}

const SaveBody = struct {
    format: SaveFormat,
    context: SaveContext,

    fn write(context: *const anyopaque, writer: *std.Io.Writer) !void {
        const self: *const SaveBody = @ptrCast(@alignCast(context));
        try self.format.save_world(self.context, writer);
    }
};

/// Load a valid save, returning false when the caller should generate a world.
pub fn try_load(self: *WorldSaver, data: *WorldProvider, scratch: std.mem.Allocator) bool {
    const file = self.save_dir.openFile(self.io, self.save_file_name, .{}) catch {
        return false;
    };
    defer file.close(self.io);

    const read_buf = scratch.alloc(u8, BlockSize) catch |err| {
        log.err("Failed to allocate save read buffer: {}", .{err});
        return false;
    };
    defer scratch.free(read_buf);

    var reader = file.reader(self.io, read_buf);

    const prefix = reader.interface.peek(BlockSize) catch reader.interface.buffered();
    const sniff = SaveFormat.detect(prefix) orelse self.format;
    const load_format: SaveFormat = blk: {
        if (std.meta.activeTag(sniff) == .classic_cw and !SaveFormat.verify_classic_cw(prefix, scratch)) {
            log.warn("save file is gzip but not ClassicWorld NBT; ignoring sniff", .{});
            break :blk self.format;
        }
        break :blk sniff;
    };

    const outcome = load_format.load_world(scratch, data, &reader.interface) catch |err| {
        log.err("Failed to load world from {s} as {s}: {}", .{
            self.save_file_name, @tagName(load_format), err,
        });
        return false;
    };

    const meta = data.meta();
    meta.seed = outcome.seed;
    meta.tick_count = outcome.tick_count;
    meta.game_mode = outcome.game_mode;
    meta.survival = outcome.survival;
    if (outcome.name_len > 0) {
        meta.name = outcome.name;
        meta.name_len = outcome.name_len;
    }
    meta.uuid = outcome.uuid;
    meta.time_created = outcome.time_created;
    log.info("Loaded world from {s}", .{self.save_file_name});

    if (std.meta.activeTag(load_format) != std.meta.activeTag(self.format)) {
        self.needs_format_upgrade = true;
        log.info("Save format upgrade scheduled: {s} -> {s}", .{
            @tagName(load_format), @tagName(self.format),
        });
    }
    return true;
}
