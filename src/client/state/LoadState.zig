const std = @import("std");
const ae = @import("aether");
const core = @import("core");
const capabilities = @import("capabilities");
const Colors = @import("../graphics/Color.zig");
const ResourcePack = @import("../ResourcePack.zig");
const SoundManager = @import("../SoundManager.zig");
const Screen = @import("../ui/Screen.zig");
const GameState = @import("GameState.zig");
const DisconnectState = @import("DisconnectState.zig");
const Session = @import("Session.zig");
const AuthStore = @import("../auth/AuthStore.zig");
const CrossCraftAuth = @import("../auth/CrossCraftAuth.zig");
const StateStorage = @import("StateStorage.zig");
const game_config = @import("../config.zig");
const TextFormat = @import("../ui/TextFormat.zig");
const Math = @import("math");

const assert = std.debug.assert;
const Core = ae.Core;
const Util = ae.Util;
const Engine = ae.Engine;
const Rendering = ae.Rendering;
const State = Core.State;

const SpriteBatcher = ae.Ui.SpriteBatcher;
const FontBatcher = ae.Ui.FontBatcher;
const Server = core.Server;
const World = core.World;
const proto = core.protocol;
const flate = std.compress.flate;

const caps = capabilities.ClientType(ae);

const log = std.log.scoped(.game);

// Extra headroom above raw block volume for gzip framing when buffering the compressed level stream before LevelFinalize reveals its dimensions.
const compressed_level_framing_bytes: usize = 64 * 1024;
const sign_in_retry_reason = "Sign in to CrossCraft or ClassiCube and rejoin";
const revoked_device_reason = "Device unlinked; sign in to CrossCraft again";
const auth_unreachable_reason = "Could not reach CrossCraft Auth service";
const auth_rate_limited_reason = "CrossCraft Auth rate limited; try again";
const auth_inactive: u8 = std.math.maxInt(u8);
const auth_timeout_s: f32 = 12.0;

const MpPhase = enum(u8) { resolving, authenticating, handshaking, retrying };

var server_ready: std.atomic.Value(bool) = .init(false);
var session_error: ?anyerror = null;
var mp_info_mutex: std.Io.Mutex = .init;
var mp_server_name: [64]u8 = @splat(' ');
var mp_server_motd: [64]u8 = @splat(' ');
var mp_phase: std.atomic.Value(MpPhase) = .init(.resolving);

var loading_set: ?ae.Core.input.ActionSetHandle = null;

// Embedded in the static load state: both the job and its inputs stay at a
// stable address until deinit joins the executor, even when server_ready is
// observed before Aether has published the job's own completion.
const LoadTask = struct {
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    io: std.Io,
    seed: u64,
    data_dir: std.Io.Dir,
    save_location: []const u8,
    executor: ?*ae.Jobs.Executor = null,
    job: ae.Jobs.Job = .{ .context = undefined, .run = undefined },
    auth_cancels: [2]CrossCraftAuth.CancelToken = .{ .{}, .{} },
    active_auth_attempt: std.atomic.Value(u8) = .init(auth_inactive),

    fn start(self: *LoadTask, callback: *const fn (*anyopaque) anyerror!void, options: ae.Jobs.Options) !void {
        assert(self.executor == null);
        self.job = .{ .context = self, .run = callback };
        self.executor = try ae.Jobs.Executor.init(self.allocator, self.io, options);
        errdefer self.join();

        try self.executor.?.submit(&self.job);
    }

    fn join(self: *LoadTask) void {
        if (self.executor) |executor| {
            for (&self.auth_cancels) |*cancel| cancel.cancel(self.io);
            executor.deinit();
        }
        self.executor = null;
    }

    fn run_server(context: *anyopaque) !void {
        const self: *LoadTask = @ptrCast(@alignCast(context));
        run_server_task(self.allocator, self.scratch, self.io, self.seed, self.data_dir, self.save_location);
    }

    fn run_connect(context: *anyopaque) !void {
        const self: *LoadTask = @ptrCast(@alignCast(context));
        connect_task(self);
    }
};

fn start_server_task(task: *LoadTask) void {
    // Auto runs synchronously on browser targets without background workers.
    task.start(LoadTask.run_server, .{ .capacity = 1, .thread = .{
        .name = "load_server",
        .stack_size = 1024 * 1024,
        .priority = .normal,
    } }) catch |err| {
        log.err("server task unavailable: {}", .{err});
        session_error = err;
        server_ready.store(true, .release);
    };
}

fn start_connect_task(task: *LoadTask) void {
    if (comptime !caps.networking.multiplayer) {
        session_error = error.UnsupportedPlatform;
        server_ready.store(true, .release);
        return;
    }

    task.start(LoadTask.run_connect, .{ .capacity = 1, .thread = .{
        .name = "mp_connect",
        .stack_size = 512 * 1024,
        .priority = .normal,
    } }) catch |err| {
        log.err("connect task unavailable: {}", .{err});
        session_error = err;
        server_ready.store(true, .release);
    };
}

fn ensure_loading_set(engine: *Engine) !ae.Core.input.ActionSetHandle {
    if (loading_set) |h| return h;
    const set = try engine.input.register_action_set("loading");
    try engine.input.install_action_set(set);
    loading_set = set;
    return set;
}

fn run_server_task(
    alloc: std.mem.Allocator,
    scratch: std.mem.Allocator,
    io: std.Io,
    seed: u64,
    data_dir: std.Io.Dir,
    save_location: []const u8,
) void {
    // The embedded server allocates the world and worldgen scratch from the user pool under the profile's init_user budget.
    const profile = game_config.current();
    const selected_save = if (save_location.len > 0) save_location else Server.default_save_location;
    const config: Server.GameConfig = .{
        .embedded = .{
            .world = .{
                .seed = seed,
                .save_location = selected_save,
                .game_mode = Session.singleplayer_game_mode orelse .classic,
                .size = Session.singleplayer_size orelse .normal,
                .height = Session.singleplayer_height orelse .normal,
                .max_load_volume = if (caps.memory.stream_world) core.world_dims.max_volume else profile.max_world_volume,
                .max_gen_volume = profile.max_world_volume,
                .streaming_pool_pages = if (caps.memory.stream_world) profile.chunk_pool_pages else null,
            },
        },
    };
    Server.init(alloc, scratch, io, data_dir, config) catch |err| {
        log.err("server init failed: {}", .{err});
        session_error = err;
        server_ready.store(true, .release);
        return;
    };
    server_ready.store(true, .release);
}

fn connect_task(task: *LoadTask) void {
    connect_inner(task) catch |err| {
        log.err("multiplayer connect failed: {}", .{err});
        session_error = err;
        cleanup_failed_multiplayer_connect(task.io);
    };
    server_ready.store(true, .release);
}

fn cleanup_failed_multiplayer_connect(io: std.Io) void {
    Session.mp_connected.store(false, .release);

    if (Session.mp_stream) |*s| {
        s.close(io);
        Session.mp_stream = null;
    }
}

fn connect_inner(task: *LoadTask) !void {
    const alloc = task.allocator;
    const seed = task.seed;
    const io = task.io;
    const data_dir = task.data_dir;
    mp_info_mutex.lockUncancelable(io);
    mp_server_name = @splat(' ');
    mp_server_motd = @splat(' ');
    mp_info_mutex.unlock(io);
    mp_phase.store(.resolving, .release);

    const ep = try Session.parse_server_endpoint();
    switch (ep) {
        .ip => |a| log.info("connecting to {f}", .{a}),
        .host => |h| log.info("resolving {s}:{d}", .{ h.name, h.port }),
    }
    const resolved_addr = try Session.resolve_endpoint(ep, io);
    var server_addr_buf: [CrossCraftAuth.max_server_addr_len]u8 = undefined;
    const server_addr = try CrossCraftAuth.format_server_address(resolved_addr, &server_addr_buf);
    log.info("resolved server endpoint to {s}", .{server_addr});

    // Public crosscraft.io can never register LAN/loopback addresses; skip the
    // query so offline LAN joins stay instant and private IPs are not leaked.
    const skip_public_auth = std.ascii.eqlIgnoreCase(
        CrossCraftAuth.default_endpoint.host,
        CrossCraftAuth.default_host,
    ) and switch (resolved_addr) {
        .ip4 => |ip4| ip4.bytes[0] == 10 or
            ip4.bytes[0] == 127 or
            (ip4.bytes[0] == 172 and (ip4.bytes[1] & 0xf0) == 16) or
            (ip4.bytes[0] == 192 and ip4.bytes[1] == 168) or
            (ip4.bytes[0] == 169 and ip4.bytes[1] == 254),
        .ip6 => |ip6| (std.mem.allEqual(u8, ip6.bytes[0..15], 0) and ip6.bytes[15] == 1) or
            (ip6.bytes[0] & 0xfe) == 0xfc or
            (ip6.bytes[0] == 0xfe and (ip6.bytes[1] & 0xc0) == 0x80),
    };

    var compressed: std.ArrayList(u8) = .empty;
    defer compressed.deinit(alloc);

    const profile = game_config.current();
    const max_world_volume: usize = if (caps.memory.stream_world) core.world_dims.max_volume else profile.max_world_volume;
    const max_compressed_bytes: usize = max_world_volume + compressed_level_framing_bytes;
    var announced: ?World.WorldDims = null;
    var negotiated_mode: core.GameMode = .classic;
    var verified_username_buf: [AuthStore.username_max]u8 = @splat(0);
    var verified_username_len: u8 = 0;

    var attempt: u8 = 0;
    connect_loop: while (true) : (attempt += 1) {
        assert(attempt <= 1);
        mp_info_mutex.lockUncancelable(io);
        mp_server_name = @splat(' ');
        mp_server_motd = @splat(' ');
        mp_info_mutex.unlock(io);
        compressed.clearRetainingCapacity();
        Session.clear_disconnect_reason();
        verified_username_len = 0;

        var creds: CrossCraftAuth.JoinCredentials = .{};
        defer creds.clear();

        var join_username: []const u8 = Session.username();
        var join_key: []const u8 = "";
        var used_crosscraft_mppass = false;
        var auth_fallback_reason: ?[]const u8 = null;

        if (AuthStore.current.has_crosscraft_account() and !skip_public_auth) {
            mp_phase.store(if (attempt == 0) .authenticating else .retrying, .release);
            var kp = (try AuthStore.current.keypair()) orelse return error.MissingDeviceKey;
            defer std.crypto.secureZero(u8, &kp.secret_key.bytes);

            const auth_cancel = &task.auth_cancels[attempt];
            task.active_auth_attempt.store(attempt, .release);
            defer task.active_auth_attempt.store(auth_inactive, .release);

            const outcome = CrossCraftAuth.request_join(io, CrossCraftAuth.default_endpoint, &kp, server_addr, auth_cancel) catch |err| blk: {
                log.warn("CrossCraft auth join failed ({}); continuing with blank key", .{err});
                auth_fallback_reason = auth_unreachable_reason;
                break :blk null;
            };
            if (outcome) |result| switch (result) {
                .ok => |ok_creds| {
                    creds = ok_creds;
                    join_username = creds.username();
                    join_key = creds.mppass();
                    used_crosscraft_mppass = true;
                    Session.set_username(join_username);
                    @memcpy(verified_username_buf[0..join_username.len], join_username);
                    verified_username_len = @intCast(join_username.len);
                },
                .unknown_server => {
                    log.info("server {s} is not listed on crosscraft.io; joining with blank key", .{server_addr});
                },
                .revoked => {
                    log.warn("device key was revoked on crosscraft.io; clearing local link", .{});
                    AuthStore.current.clear_crosscraft_link(io, data_dir) catch |err| {
                        log.warn("failed to persist cleared auth state: {}", .{err});
                    };
                    Session.set_disconnect_reason(revoked_device_reason);
                    return error.DeviceRevoked;
                },
                .rate_limited => {
                    log.warn("crosscraft.io rate limited join request; continuing with blank key", .{});
                    auth_fallback_reason = auth_rate_limited_reason;
                },
            };
        }

        mp_phase.store(.handshaking, .release);
        const stream = try resolved_addr.connect(io, .{ .mode = .stream });
        Session.mp_stream = stream;
        Session.mp_reader = std.Io.net.Stream.Reader.init(stream, io, &Session.mp_read_buf);
        Session.mp_writer = std.Io.net.Stream.Writer.init(stream, io, &Session.mp_write_buf);
        const reader = &Session.mp_reader.interface;

        // PSP: disable Nagle so per-tick packets hit the wire immediately.
        caps.networking.configure_stream(stream);

        // negotiate by sending 0x7 with a custom extension code to negotiate survival test
        negotiated_mode = .classic;
        var handshake_disconnected = false;
        proto.send_player_id_to_server(
            &Session.mp_writer.interface,
            .classic,
            @backingInt(core.GameMode.survival_test),
            join_username,
            join_key,
        ) catch |err| {
            capture_disconnect_after_write_failed(reader);
            if (Session.disconnect_reason().len == 0) return err;
            handshake_disconnected = true;
        };
        if (!handshake_disconnected) {
            Session.mp_writer.interface.flush() catch |err| {
                capture_disconnect_after_write_failed(reader);
                if (Session.disconnect_reason().len == 0) return err;
                handshake_disconnected = true;
            };
        }

        if (!handshake_disconnected) {
            while (true) {
                const packet_id = try reader.peekByte();
                const len = proto.packet_length_to_client(negotiated_mode, packet_id) catch |err| {
                    log.err("handshake got unknown packet 0x{x:0>2}: {}", .{ packet_id, err });
                    return err;
                };
                const buf = try reader.peek(len);
                switch (packet_id) {
                    0x00 => {
                        negotiated_mode = std.enums.fromInt(core.GameMode, buf[1]) orelse {
                            Session.set_disconnect_reason("Unsupported protocol version!");
                            return error.UnsupportedProtocolVersion;
                        };
                        mp_info_mutex.lockUncancelable(io);
                        @memcpy(&mp_server_name, buf[2..66]);
                        @memcpy(&mp_server_motd, buf[66..130]);
                        mp_info_mutex.unlock(io);
                    },
                    0x02 => {},
                    0x03 => {
                        // LevelDataChunk: [id][u16 length BE][1024 bytes data][u8 percent]
                        const length = std.mem.readInt(u16, buf[1..3], .big);
                        if (length > 1024) return error.InvalidChunkLength;
                        if (compressed.items.len + length > max_compressed_bytes) return error.LevelDataOverflow;
                        try compressed.appendSlice(alloc, buf[3 .. 3 + @as(usize, length)]);
                        const percent = buf[1027];
                        World.set_load_status(.{ .downloading = percent });
                    },
                    0x04 => {
                        // LevelFinalize: [id][x][y][z], each u16 big-endian.
                        announced = World.WorldDims.from_array(.{
                            std.mem.readInt(u16, buf[1..3], .big),
                            std.mem.readInt(u16, buf[3..5], .big),
                            std.mem.readInt(u16, buf[5..7], .big),
                        }) orelse {
                            log.err("server offers a world size this build cannot represent", .{});
                            return error.UnsupportedServerWorldSize;
                        };
                        reader.toss(len);
                        break :connect_loop;
                    },
                    0x0E => {
                        capture_disconnect_reason(buf);
                        handshake_disconnected = true;
                        break;
                    },
                    else => log.warn("unexpected packet 0x{x:0>2} during handshake", .{packet_id}),
                }
                reader.toss(len);
            }
        }

        assert(handshake_disconnected);
        const reason = Session.disconnect_reason();
        const is_sign_in_rejection = std.mem.eql(u8, reason, sign_in_retry_reason);
        // Retry once after 1s if a CrossCraft mppass went stale across a server restart.
        if (is_sign_in_rejection and used_crosscraft_mppass and attempt == 0) {
            log.info("server rejected mppass during handshake; retrying once in 1s", .{});
            cleanup_failed_multiplayer_connect(io);
            World.set_load_status(.loading);
            mp_phase.store(.retrying, .release);
            try std.Io.sleep(io, .fromMilliseconds(1_000), .boot);
            continue;
        }
        if (is_sign_in_rejection) {
            if (auth_fallback_reason) |fallback| Session.set_disconnect_reason(fallback);
        }
        return error.ServerDisconnected;
    }

    // Persist an updated canonical username only after the game server accepted the mppass.
    if (verified_username_len > 0) {
        const verified_name = verified_username_buf[0..verified_username_len];
        if (!std.mem.eql(u8, AuthStore.current.username(), verified_name)) {
            AuthStore.current.mark_crosscraft_linked(io, data_dir, verified_name) catch |err| {
                log.warn("failed to persist updated username: {}", .{err});
            };
        }
    }

    const dims = announced orelse return error.MissingLevelFinalize;
    if (dims.volume() > max_world_volume) {
        log.err("server world {d}x{d}x{d} ({d} blocks) exceeds limit of {d} blocks", .{
            dims.length, dims.height, dims.depth, dims.volume(), max_world_volume,
        });
        return error.UnsupportedServerWorldSize;
    }

    // The server sends gzip-compressed, Java Classic-compatible YZX data.
    var src = std.Io.Reader.fixed(compressed.items);
    const window_buf = try alloc.alloc(u8, flate.max_window_len);
    defer alloc.free(window_buf);

    var decompress = flate.Decompress.init(&src, .gzip, window_buf);

    // The stream opens with the raw level size. Trusting it only as a check:
    // the announced geometry is what the world is sized from, and a mismatch
    // means the level would not fit.
    var wire_header: [4]u8 = undefined;
    decompress.reader.readSliceAll(&wire_header) catch |err| {
        log.err("level decompress header failed: {}", .{err});
        return err;
    };
    const raw_volume: usize = std.mem.readInt(u32, &wire_header, .big);
    if (raw_volume != dims.volume()) {
        log.err("server level is {d} blocks, which is not {}x{}x{}", .{
            raw_volume, dims.length, dims.height, dims.depth,
        });
        return error.UnsupportedServerWorldSize;
    }

    // Multiplayer never persists (owned_locally stays false), so the
    // save filename is unused; pass the convention for symmetry.
    const storage_mode: World.StorageMode = if (caps.memory.stream_world)
        .{ .streaming = .{
            .swap_dir = data_dir,
            .swap_name = ".mp.swap",
            .max_pool_pages = profile.chunk_pool_pages,
        } }
    else
        .fixed;
    try World.init_empty(alloc, io, data_dir, "world.dat", dims, seed, World.default_format, storage_mode);
    var world_owned_by_load = true;
    errdefer if (world_owned_by_load) World.deinit();

    World.provider.meta().game_mode = negotiated_mode;
    World.provider.meta().survival = if (negotiated_mode == .survival_test) .{} else null;

    World.provider.import_yzx(alloc, &decompress.reader) catch |err| {
        log.err("level decompress failed: {}", .{err});
        return err;
    };

    World.finalize_loaded();
    world_owned_by_load = false;
}

fn capture_disconnect_after_write_failed(reader: *std.Io.Reader) void {
    const err = Session.mp_writer.err orelse return;
    switch (err) {
        error.ConnectionResetByPeer, error.SocketUnconnected => capture_disconnect_packet(reader) catch {},
        else => {},
    }
}

fn capture_disconnect_packet(reader: *std.Io.Reader) !void {
    const packet_id = try reader.peekByte();
    if (packet_id != 0x0E) return error.NotDisconnectPacket;
    const len = try proto.packet_length_to_client(.classic, packet_id);
    const buf = try reader.peek(len);
    capture_disconnect_reason(buf);
    reader.toss(len);
}

fn capture_disconnect_reason(packet: []const u8) void {
    const reason = std.mem.trimEnd(u8, packet[1..65], " ");
    log.info("server disconnected during handshake: {s}", .{reason});
    Session.set_disconnect_reason(reason);
}

batcher: SpriteBatcher,
font_batcher: FontBatcher,
time: f32,
auth_elapsed: f32,
tracked_auth_attempt: u8,
server_task: LoadTask,
server_notified: bool,
render_alloc: std.mem.Allocator,
inited: bool,

pub fn transition_here(engine: *Engine) void {
    const next = StateStorage.as(@This()).state();
    engine.transition(&next);
}

fn init(ctx: *anyopaque, engine: *Engine) anyerror!void {
    var self = Util.ctx_to_self(@This(), ctx);
    self.inited = false;
    SoundManager.begin_world_load();

    const set = try ensure_loading_set(engine);
    try engine.input.push_context(&.{
        .name = "loading",
        .cursor_mode = .visible,
        .actions = set,
        .consumes_text = false,
    });

    const render_alloc = engine.allocator(.render);
    self.render_alloc = render_alloc;
    try ResourcePack.apply_tex_set(&.{ .dirt, .font });

    self.batcher = try SpriteBatcher.init(render_alloc);
    self.font_batcher = try TextFormat.init_font(render_alloc, ResourcePack.get_tex(.font));
    self.time = 0;
    self.auth_elapsed = 0;
    self.tracked_auth_attempt = auth_inactive;
    self.server_notified = false;

    const io = engine.io;
    const random_seed: u64 = @bitCast(@as(i64, @truncate(std.Io.Clock.Timestamp.now(io, .boot).raw.nanoseconds)));
    const singleplayer_seed = Session.singleplayer_seed_override orelse random_seed;
    server_ready.store(false, .monotonic);
    mp_info_mutex = .init;
    mp_server_name = @splat(' ');
    mp_server_motd = @splat(' ');
    mp_phase.store(.resolving, .monotonic);
    session_error = null;
    Session.clear_disconnect_reason();
    const data_dir = engine.dirs.data;
    const server_scratch = if (comptime caps.memory.separate_worldgen_scratch)
        ae.Web.allocator
    else
        engine.allocator(.user);
    self.server_task = .{
        .allocator = engine.allocator(.user),
        .scratch = server_scratch,
        .io = io,
        .seed = if (Session.mode == .singleplayer) singleplayer_seed else random_seed,
        .data_dir = data_dir,
        .save_location = Session.singleplayer_save(),
    };
    switch (Session.mode) {
        .singleplayer => start_server_task(&self.server_task),
        .multiplayer => start_connect_task(&self.server_task),
    }

    self.inited = true;
    engine.report();
}

fn deinit(ctx: *anyopaque, engine: *Engine) void {
    var self = Util.ctx_to_self(@This(), ctx);
    if (!self.inited) return;
    self.server_task.join();
    if (Session.mode == .multiplayer and session_error != null) caps.networking.release();
    self.font_batcher.deinit();
    self.batcher.deinit();

    _ = engine.input.pop_context() catch {};

    self.inited = false;
}

fn tick(ctx: *anyopaque, engine: *Engine) anyerror!void {
    var self = Util.ctx_to_self(@This(), ctx);
    if (!self.server_notified and server_ready.load(.acquire)) {
        self.server_notified = true;
        if (session_error) |err| {
            log.err("session start failed: {}", .{err});
            var reason_buf: [64]u8 = undefined;
            const reason: []const u8 = switch (Session.mode) {
                .singleplayer => std.fmt.bufPrint(&reason_buf, "Failed to start server: {s}", .{@errorName(err)}) catch "Failed to start server",
                .multiplayer => std.fmt.bufPrint(&reason_buf, "Failed to connect: {s}", .{@errorName(err)}) catch "Failed to connect to server",
            };
            Session.set_disconnect_reason_if_empty(reason);
            DisconnectState.transition_here(engine);
            return;
        }
        const next = StateStorage.as(GameState).state();
        engine.transition(&next);
    }
}

fn update(ctx: *anyopaque, engine: *Engine, dt: f32, _: *const Util.BudgetContext) anyerror!void {
    var self = Util.ctx_to_self(@This(), ctx);
    self.time += dt;
    if (Session.mode == .multiplayer) {
        const active_attempt = self.server_task.active_auth_attempt.load(.acquire);
        if (active_attempt != auth_inactive) {
            assert(active_attempt < self.server_task.auth_cancels.len);
            if (self.tracked_auth_attempt != active_attempt) {
                self.tracked_auth_attempt = active_attempt;
                self.auth_elapsed = 0;
            }
            self.auth_elapsed += dt;
            if (self.auth_elapsed >= auth_timeout_s and !self.server_task.auth_cancels[active_attempt].is_canceled()) {
                log.warn("CrossCraft auth timed out after {d:.1}s; canceling", .{self.auth_elapsed});
                self.server_task.auth_cancels[active_attempt].cancel(engine.io);
            }
        } else {
            self.tracked_auth_attempt = auth_inactive;
            self.auth_elapsed = 0;
        }
    }
    try prepare_batches(self, engine.io);
}

fn prepare_batches(self: *@This(), io: std.Io) !void {
    self.batcher.clear();
    Screen.add_dirt_background(&self.batcher, ResourcePack.get_tex(.dirt));

    const bar_width: i16 = 100;
    const bar_height: i16 = 2;
    const bar_y: i16 = 16;
    const load_status = World.get_load_status();
    const progress: f32 = switch (load_status) {
        .loading => Math.min(self.time / 3.0, 1.0),
        .generating => |phase| @as(f32, @floatFromInt(@backingInt(phase))) / @as(f32, @floatFromInt(std.enums.values(@TypeOf(phase)).len)),
        .downloading => |pct| @as(f32, @floatFromInt(pct)) / 100.0,
        .complete => 1.0,
    };
    const default_tex = &Rendering.Texture.Default;

    self.batcher.add_sprite(&.{
        .texture = default_tex,
        .pos_offset = .{ .x = 0, .y = bar_y },
        .pos_extent = .{ .x = bar_width, .y = bar_height },
        .tex_offset = .{ .x = 0, .y = 0 },
        .tex_extent = .{ .x = @intCast(default_tex.width), .y = @intCast(default_tex.height) },
        .color = Colors.progress_bg,
        .layer = 1,
        .reference = .middle_center,
        .origin = .middle_center,
    });

    const progress_w: i16 = @intFromFloat(@as(f32, @floatFromInt(bar_width)) * progress);
    if (progress_w > 0) {
        self.batcher.add_sprite(&.{
            .texture = default_tex,
            .pos_offset = .{ .x = -@divTrunc(bar_width, 2), .y = bar_y },
            .pos_extent = .{ .x = progress_w, .y = bar_height },
            .tex_offset = .{ .x = 0, .y = 0 },
            .tex_extent = .{ .x = @intCast(default_tex.width), .y = @intCast(default_tex.height) },
            .color = Colors.progress_bar,
            .layer = 2,
            .reference = .middle_center,
            .origin = .middle_left,
        });
    }

    try self.batcher.update();

    self.font_batcher.clear();

    var server_name_snapshot: [64]u8 = @splat(' ');
    var server_motd_snapshot: [64]u8 = @splat(' ');
    if (Session.mode == .multiplayer) {
        mp_info_mutex.lockUncancelable(io);
        server_name_snapshot = mp_server_name;
        server_motd_snapshot = mp_server_motd;
        mp_info_mutex.unlock(io);
    }

    const loading: []const u8 = blk: {
        if (Session.mode == .multiplayer) {
            const trimmed = std.mem.trimEnd(u8, &server_name_snapshot, " ");
            if (trimmed.len > 0) break :blk trimmed;
            break :blk "Connecting to server";
        }
        break :blk switch (load_status) {
            .loading => "Loading level",
            .generating, .complete => "Generating level",
            .downloading => "Downloading level",
        };
    };
    self.font_batcher.add_text(&.{
        .str = loading,
        .pos_x = 0,
        .pos_y = -16,
        .color = Colors.white_fg,
        .shadow_color = Colors.menu_gray,
        .spacing = 0,
        .layer = 2,
        .reference = .middle_center,
        .origin = .middle_center,
    });

    const status: []const u8 = blk: {
        if (Session.mode == .multiplayer) {
            const trimmed = std.mem.trimEnd(u8, &server_motd_snapshot, " ");
            if (trimmed.len > 0) break :blk trimmed;
            break :blk switch (mp_phase.load(.acquire)) {
                .resolving => "Resolving server...",
                .authenticating => "Authenticating...",
                .handshaking => "Handshaking...",
                .retrying => "Retrying login...",
            };
        }
        break :blk switch (load_status) {
            .loading => "Loading...",
            .generating => |phase| switch (phase) {
                .raising => "Raising...",
                .strata => "Layering...",
                .caves => "Carving...",
                .ores => "Placing ores...",
                .water => "Flooding water...",
                .lava => "Flooding lava...",
                .surface => "Surfacing...",
                .plants => "Planting...",
            },
            .downloading => "Receiving chunks...",
            .complete => "Done!",
        };
    };
    self.font_batcher.add_text(&.{
        .str = status,
        .pos_x = 0,
        .pos_y = 7,
        .color = Colors.white_fg,
        .shadow_color = Colors.menu_gray,
        .spacing = 0,
        .layer = 2,
        .reference = .middle_center,
        .origin = .middle_center,
    });

    try self.font_batcher.update();
}

fn draw(ctx: *anyopaque, engine: *Engine, _: f32, _: *const Util.BudgetContext) anyerror!void {
    var self = Util.ctx_to_self(@This(), ctx);

    const screen: Rendering.RenderState = .{};
    self.batcher.draw(&screen);
    self.font_batcher.draw(&screen);

    // Throttle to ~20 FPS while server generates on background thread;
    // avoids burning CPU on draw calls that show a static progress bar.
    // 3DS already blocks on vblank after draw; sleeping here delays the
    // present itself and can let the worker finish before any phase frame
    // reaches the screen.
    if (!caps.render.present_paces_loading) {
        try std.Io.sleep(engine.io, .fromMilliseconds(50), .real);
    }
}

pub fn state(self: *@This()) State {
    return .{ .ptr = self, .tab = &.{
        .init = init,
        .deinit = deinit,
        .tick = tick,
        .update = update,
        .draw = draw,
    } };
}

test "load job joins after session readiness before releasing task context" {
    if (!ae.System.info().background_workers) return error.SkipZigTest;
    const Probe = struct {
        task: LoadTask,
        gate: std.Io.Mutex = .init,

        fn run(context: *anyopaque) !void {
            const task: *LoadTask = @ptrCast(@alignCast(context));
            const self: *@This() = @fieldParentPtr("task", task);
            session_error = error.ForcedFailure;
            server_ready.store(true, .release);
            // The state can see readiness while Aether still borrows the job.
            self.gate.lockUncancelable(task.io);
            defer self.gate.unlock(task.io);

            task.seed = 42;
        }
    };
    var probe: Probe = .{ .task = .{
        .allocator = std.testing.allocator,
        .scratch = std.testing.allocator,
        .io = std.testing.io,
        .seed = 7,
        .data_dir = .cwd(),
        .save_location = "",
    } };
    server_ready.store(false, .monotonic);
    mp_info_mutex = .init;
    mp_server_name = @splat(' ');
    mp_server_motd = @splat(' ');
    mp_phase.store(.resolving, .monotonic);
    session_error = null;
    defer {
        server_ready.store(false, .monotonic);
        session_error = null;
    }

    probe.gate.lockUncancelable(std.testing.io);
    var gate_locked = true;
    defer {
        if (gate_locked) probe.gate.unlock(std.testing.io);
        probe.task.join();
    }

    try probe.task.start(Probe.run, .{ .capacity = 1, .mode = .threaded });
    while (!server_ready.load(.acquire)) try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .real);
    try std.testing.expectEqual(error.ForcedFailure, session_error.?);
    try std.testing.expect(!probe.task.job.is_done());
    probe.gate.unlock(std.testing.io);
    gate_locked = false;
    probe.task.join();
    try probe.task.job.result();
    try std.testing.expectEqual(@as(u64, 42), probe.task.seed);
}
