const std = @import("std");
const caps = @import("capabilities");
const ae = @import("aether");
const core = @import("core");
const engine_services = @import("engine_services");
const ServerConfig = @import("Config.zig");
const Heartbeat = @import("Heartbeat.zig");
const Backup = @import("Backup.zig");
const Accounts = @import("Accounts.zig");
const PlayerStore = @import("PlayerStore.zig");
const Authentication = @import("Authentication.zig");
const Commands = @import("Commands.zig");
const plugins = @import("plugins/Plugins.zig");
const Host = @import("plugins/Host.zig");
const Math = @import("math");

const Util = ae.Util;
const Engine = ae.Engine;
const State = ae.Core.State;

const Server = core.Server;
const TcpServer = core.TcpServer;
const CompressWorker = core.CompressWorker;
const outbound_queue = core.OutboundQueue;

const log = std.log.scoped(.server);

const ServerPort: u16 = 25565;
const HeartbeatIntervalMs: i64 = 45_000;
const SaltAlphabet = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";

// C signal handlers cannot carry context.
var global_engine: ?*Engine = null;
var global_tcp: ?*TcpServer = null;

var stdout_buf: [512]u8 = undefined;
var stdout_writer: std.Io.File.Writer = undefined;
var stdout_mutex: std.Io.Mutex = .init;

const ServerState = @This();

inited: bool = false,
tasks: std.Io.Group,
tcp: TcpServer,
server_config: ServerConfig,
directories: [ServerConfig.max_heartbeat_urls]Authentication.Directory,
heartbeat_users: std.atomic.Value(u32),
backup: Backup,
host: Host = .{},
plugin_manager: ?*plugins.Plugins = null,

/// Ordered gameplay slice per tick; queued traffic cannot extend it.
const drain_budget_ms: i64 = 10;

pub fn state(self: *ServerState) State {
    return .{ .ptr = self, .tab = &.{
        .init = init,
        .deinit = deinit,
        .tick = tick,
        .update = update,
        .draw = draw,
    } };
}

fn init(ctx: *anyopaque, engine: *Engine) anyerror!void {
    engine_services.install();
    var self = Util.ctx_to_self(ServerState, ctx);
    self.inited = false;

    const alloc = engine.allocator(.user);

    self.tasks = .init;
    self.tcp = .{};
    self.heartbeat_users = .init(0);
    stdout_mutex = .init;

    const seed: u64 = @bitCast(@as(i64, @truncate(std.Io.Clock.Timestamp.now(engine.io, .boot).raw.nanoseconds)));
    self.server_config = ServerConfig.load(engine.io, engine.dirs.data, seed) catch |err| {
        log.err("Invalid server configuration: {}", .{err});
        return err;
    };
    const config: Server.GameConfig = .{ .standalone = self.server_config.core_config() };
    Backup.pre_init_validate_and_restore(
        engine.io,
        engine.dirs.data,
        alloc,
        self.server_config.save_location_slice(),
    );
    try Server.init(alloc, alloc, engine.io, engine.dirs.data, config);

    CompressWorker.start("world_compress") catch |err| {
        Server.deinit_after_init_error();
        return err;
    };
    errdefer {
        Server.deinit();
        CompressWorker.deinit();
    }

    // Each directory gets its own salt so the matching salt identifies who vouched.
    for (0..self.server_config.heartbeat.count) |index| {
        const directory = &self.directories[index];
        generate_salt(engine.io, &directory.salt) catch |err| {
            if (self.server_config.auth == .online) return err;
            log.warn("Heartbeat disabled: could not generate a salt: {}", .{err});
            self.server_config.heartbeat.count = 0;
            break;
        };
        const uri = std.Uri.parse(self.server_config.heartbeat.url(index)) catch unreachable;
        var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
        const host = (std.Io.net.HostName.fromUri(uri, &host_buf) catch unreachable).bytes;
        const bare = if (std.ascii.startsWithIgnoreCase(host, "www.")) host["www.".len..] else host;
        var sha = std.crypto.hash.sha2.Sha256.init(.{});
        for (bare) |byte| sha.update(&.{std.ascii.toLower(byte)});
        directory.authority = Math.max(1, std.mem.readInt(u32, sha.finalResult()[0..4], .little));
    }

    try Accounts.init(alloc, engine.io, Server.save_dir, self.server_config.max_accounts);
    errdefer Accounts.deinit();
    if (core.World.game_mode() == .survival_test) {
        try PlayerStore.init(engine.io, Server.save_dir);
        Server.on_load_survival = PlayerStore.load;
        Server.on_save_survival = PlayerStore.save;
    }
    errdefer {
        Server.on_load_survival = null;
        Server.on_save_survival = null;
        PlayerStore.deinit();
    }
    try Authentication.init(
        alloc,
        self.server_config.auth,
        self.server_config.auth_grace_period_seconds,
        self.server_config.whitelist_enabled,
        self.directories[0..self.server_config.heartbeat.count],
    );
    errdefer Authentication.deinit();

    Commands.reset_registry();
    self.host = .{};
    self.host.player_write = player_command_write;
    self.host.console_sink = .{ .ctx = self, .write_fn = stdout_console_write };
    self.plugin_manager = plugins.init(alloc, engine.dirs.data, &self.host) catch |err| blk: {
        log.warn("Plugin host disabled: {}", .{err});
        break :blk null;
    };
    self.host.plugins = self.plugin_manager;
    Host.instance = &self.host;
    Server.on_gameplay_action = route_gameplay;
    Server.on_command = route_player_command;
    Server.on_player_join = route_player_join;
    Server.on_player_leave = route_player_leave;
    errdefer {
        Server.on_gameplay_action = null;
        Server.on_command = null;
        Server.on_player_join = null;
        Server.on_player_leave = null;
        Host.instance = null;
        if (self.plugin_manager) |manager| manager.deinit();
        self.plugin_manager = null;
    }

    self.backup = Backup.init(engine.io, self.server_config.autosave_seconds);

    engine.report();

    global_engine = engine;
    errdefer global_engine = null;
    install_signal_handlers();

    log.info("Starting server on port {d} ({s})", .{ ServerPort, core.World.game_mode().label() });

    try self.tcp.start(alloc, engine.io, .{
        .port = ServerPort,
        .max_active = Server.MaxPlayers,
        .max_pending = @intCast(self.server_config.max_pending_logins),
        .max_connections_per_ip = @intCast(self.server_config.max_connections_per_ip),
        .login_timeout_ms = self.server_config.login_timeout_ms,
        .out_queue_bytes = outbound_queue.out_queue_bytes,
    }, .{
        .ctx = self,
        .authorize_login = authorize_standalone_login,
    });
    errdefer self.tcp.stop(null);

    global_tcp = &self.tcp;
    errdefer global_tcp = null;

    const stdout_file = std.Io.File.stdout();
    stdout_writer = stdout_file.writer(engine.io, &stdout_buf);
    Server.on_broadcast_chat = write_stripped_line;
    Server.on_command = dispatch_player_command;
    Server.on_client_ready = Authentication.begin;
    errdefer {
        Server.on_broadcast_chat = null;
        Server.on_command = null;
        Server.on_client_ready = null;
    }
    errdefer self.tasks.cancel(engine.io);

    try self.tasks.concurrent(engine.io, Backup.loop, .{ &self.backup, engine });
    if (self.server_config.heartbeat.count > 0) {
        self.tasks.concurrent(engine.io, heartbeat_loop, .{ self, engine }) catch |err| {
            log.err("Failed to start heartbeat sender: {}", .{err});
            return err;
        };
    }

    try self.tasks.concurrent(engine.io, console_loop, .{ self, engine });
    self.inited = true;
}

fn authorize_standalone_login(ctx: ?*anyopaque, request: Server.LoginRequest) TcpServer.LoginPolicy {
    const self: *ServerState = @ptrCast(@alignCast(ctx.?));
    const name = Server.Client.login_name(request) catch unreachable;
    const policy = Accounts.lookup(name.value[0..name.len]);
    if (Authentication.denial(&policy)) |reason| return .{ .reject = reason };

    // Verify before admission so forged logins never receive the world.
    const source: ?u8 = if (self.server_config.auth != .online) null else switch (Authentication.vouch(name.value[0..name.len], &request.key, &policy)) {
        .source => |directory| directory,
        .rejected => |reason| {
            log.info("Rejecting unverified login for {s}", .{name.value[0..name.len]});
            return .{ .reject = reason };
        },
    };
    return .{ .allow = .{
        .is_op = policy.op,
        .requires_auth = self.server_config.auth == .local,
        .auth_source = source,
    } };
}

fn dispatch_player_command(client: *Server.Client, line: []const u8) void {
    Commands.dispatch(.{ .ctx = client, .write_fn = player_command_write }, line, .{ .player = client });
}

/// Route player commands: native entries keep their synchronous connection
/// path (password work never touches the gameplay loop); plugin commands are
/// ordered through the host queue.
fn route_player_command(client: *Server.Client, line: []const u8) void {
    const sink: Commands.Sink = .{ .ctx = client, .write_fn = player_command_write };
    var tokens = std.mem.tokenizeAny(u8, line, " \t");
    const name = tokens.next() orelse {
        Commands.dispatch(sink, line, .{ .player = client });
        return;
    };
    if (Commands.is_script(name)) {
        self_host().enqueue_command(
            .{ .id = @intCast(client.id), .generation = client.generation },
            line,
        );
    } else {
        Commands.dispatch(sink, line, .{ .player = client });
    }
}

fn route_console_command(self: *ServerState, line: []const u8) void {
    const sink: Commands.Sink = .{ .ctx = self, .write_fn = stdout_console_write };
    var tokens = std.mem.tokenizeAny(u8, line, " \t");
    const name = tokens.next() orelse return;
    if (Commands.is_script(name)) {
        self.host.enqueue_command(null, line);
    } else {
        Commands.dispatch(sink, line, .console);
    }
}

fn self_host() *Host.Host {
    return Host.instance.?;
}

fn route_gameplay(action: Server.GameplayAction) void {
    const host = Host.instance orelse return;
    switch (action) {
        .position => |p| host.enqueue(.{ .position = .{
            .handle = .{ .id = @intCast(p.client.id), .generation = p.client.generation },
            .x = p.x,
            .y = p.y,
            .z = p.z,
            .yaw = p.yaw,
            .pitch = p.pitch,
            .teleport_serial = p.teleport_serial,
        } }),
        .set_block => |b| host.enqueue(.{ .set_block = .{
            .handle = .{ .id = @intCast(b.client.id), .generation = b.client.generation },
            .x = b.x,
            .y = b.y,
            .z = b.z,
            .mode = b.mode,
            .block = b.block,
            .slot = b.slot,
        } }),
        .consume_item => |c| host.enqueue(.{ .consume_item = .{
            .handle = .{ .id = @intCast(c.client.id), .generation = c.client.generation },
            .slot = c.slot,
            .block = c.block,
        } }),
        .respawn => |r| host.enqueue(.{ .respawn = .{
            .handle = .{ .id = @intCast(r.client.id), .generation = r.client.generation },
        } }),
    }
}

fn route_player_join(handle: Server.PlayerHandle, name: []const u8) void {
    const host = Host.instance orelse return;
    var identity: Host.Identity = .{ .handle = handle };
    const len = Math.min(name.len, identity.name_buf.len);
    @memcpy(identity.name_buf[0..len], name[0..len]);
    identity.name_len = @intCast(len);
    host.enqueue(.{ .join = identity });
}

fn route_player_leave(handle: Server.PlayerHandle, name: []const u8) void {
    const host = Host.instance orelse return;
    var identity: Host.Identity = .{ .handle = handle };
    const len = Math.min(name.len, identity.name_buf.len);
    @memcpy(identity.name_buf[0..len], name[0..len]);
    identity.name_len = @intCast(len);
    host.enqueue(.{ .leave = identity });
}

fn player_command_write(ctx: *anyopaque, line: []const u8) void {
    const client: *Server.Client = @ptrCast(@alignCast(ctx));
    client.send_message(client.id, line) catch {};
}

fn stdout_console_write(_: *anyopaque, line: []const u8) void {
    write_stripped_line(line);
}

fn write_stripped_line(line: []const u8) void {
    const w = &stdout_writer.interface;
    const engine = global_engine orelse return;
    stdout_mutex.lockUncancelable(engine.io);
    defer stdout_mutex.unlock(engine.io);

    write_without_color_codes(w, line) catch return;
    w.writeAll("\n") catch return;
    w.flush() catch return;
}

fn write_without_color_codes(writer: *std.Io.Writer, line: []const u8) std.Io.Writer.Error!void {
    var start: usize = 0;
    var i: usize = 0;
    while (i < line.len) {
        if (line[i] == '&' and i + 1 < line.len and
            std.mem.indexOfScalar(u8, "0123456789abcdefklmnor", line[i + 1]) != null)
        {
            try writer.writeAll(line[start..i]);
            i += 2;
            start = i;
        } else {
            i += 1;
        }
    }
    try writer.writeAll(line[start..]);
}

fn tick(ctx: *anyopaque, _: *Engine) anyerror!void {
    var self = Util.ctx_to_self(ServerState, ctx);

    self.host.deadline_ms = Server.Client.now_ms() + drain_budget_ms;
    self.host.drain();
    if (self.plugin_manager) |manager| manager.tick();
    Server.tick();
    self.tcp.tick();

    if (self.server_config.heartbeat.count > 0) {
        self.heartbeat_users.store(count_initialized_users(), .release);
    }
}

fn update(_: *anyopaque, _: *Engine, _: f32, _: *const Util.BudgetContext) anyerror!void {}
fn draw(_: *anyopaque, _: *Engine, _: f32, _: *const Util.BudgetContext) anyerror!void {}

fn generate_salt(io: std.Io, out: *[16]u8) !void {
    var random_bytes: [32]u8 = undefined;
    var written: usize = 0;
    const rejection_limit: u16 = (256 / SaltAlphabet.len) * SaltAlphabet.len;

    while (written < out.len) {
        try io.randomSecure(&random_bytes);
        for (random_bytes) |byte| {
            if (@as(u16, byte) >= rejection_limit) continue;
            out[written] = SaltAlphabet[byte % SaltAlphabet.len];
            written += 1;
            if (written == out.len) break;
        }
    }
}

fn count_initialized_users() u32 {
    var count: u32 = 0;
    Server.lock_roster_shared();
    defer Server.unlock_roster_shared();

    for (&Server.players.items) |*entry| {
        const client = &(entry.* orelse continue);
        if (client.initialized and client.authenticated.load(.acquire) and client.is_connected()) count += 1;
    }
    return count;
}

fn heartbeat_loop(self: *ServerState, engine: *Engine) std.Io.Cancelable!void {
    var client: std.http.Client = .{
        .allocator = engine.allocator(.user),
        .io = engine.io,
    };
    defer client.deinit();

    while (true) {
        const users = self.heartbeat_users.load(.acquire);
        for (0..self.server_config.heartbeat.count) |index| {
            const endpoint = self.server_config.heartbeat.url(index);
            const request = Heartbeat.RequestData{
                .server_name = &Server.server_name,
                .port = ServerPort,
                .users = users,
                .max_players = Server.MaxPlayers,
                .game_mode = core.World.game_mode(),
                .salt = &self.directories[index].salt,
            };
            Heartbeat.send(engine.io, &client, endpoint, request) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => log.warn("Heartbeat endpoint {d} failed after retries: {}", .{ index + 1, err }),
            };
        }
        try engine.io.sleep(.{ .nanoseconds = @as(i96, HeartbeatIntervalMs) * std.time.ns_per_ms }, .real);
    }
}

fn deinit(ctx: *anyopaque, engine: *Engine) void {
    var self = Util.ctx_to_self(ServerState, ctx);
    if (!self.inited) return;
    self.inited = false;

    self.tasks.cancel(engine.io);
    log.info("Shutting down server...", .{});

    global_tcp = null;
    Server.save_connected_survival();
    self.tcp.stop(null);

    if (self.plugin_manager) |manager| manager.deinit();
    self.plugin_manager = null;
    Host.instance = null;
    Server.on_gameplay_action = null;
    Server.on_command = null;
    Server.on_player_join = null;
    Server.on_player_leave = null;
    Server.on_load_survival = null;
    Server.on_save_survival = null;

    Authentication.deinit();
    PlayerStore.deinit();
    Accounts.deinit();
    // The compressor must finish the final world save before it shuts down.
    Server.deinit();

    CompressWorker.deinit();

    Server.on_broadcast_chat = null;
    Server.on_command = null;
    Server.on_client_ready = null;
    global_engine = null;
}

fn console_loop(self: *ServerState, engine: *Engine) std.Io.Cancelable!void {
    const stdin_file = std.Io.File.stdin();
    var reader_scratch: [512]u8 = undefined;
    var file_reader = stdin_file.reader(engine.io, &reader_scratch);
    const r = &file_reader.interface;

    while (engine.running) {
        const raw = r.takeDelimiterExclusive('\n') catch |err| switch (err) {
            error.EndOfStream, error.ReadFailed => return,
            error.StreamTooLong => {
                r.toss(r.bufferedLen());
                continue;
            },
        };
        r.toss(1);

        const line = std.mem.trimEnd(u8, raw, " \t\r");
        if (line.len == 0) continue;

        if (line[0] == '/') {
            self.route_console_command(line[1..]);
            std.crypto.secureZero(u8, @constCast(raw));
        } else {
            var msg_buf: core.protocol.Message = @splat(' ');
            const prefix = "&4[Server]: ";
            @memcpy(msg_buf[0..prefix.len], prefix);
            const n_msg = Math.min(line.len, msg_buf.len - prefix.len);
            @memcpy(msg_buf[prefix.len..][0..n_msg], line[0..n_msg]);
            Server.broadcast_chat_message(-1, &msg_buf);
        }
    }
}

fn install_signal_handlers() void {
    if (comptime caps.process.console_control_handler) {
        const windows = std.os.windows;
        const Dword = @field(windows, "DWORD");
        const Bool = @field(windows, "BOOL");
        const ws2_shutdown = struct {
            extern "ws2_32" fn shutdown(s: *anyopaque, how: c_int) callconv(.winapi) c_int;
        }.shutdown;
        const SetConsoleCtrlHandler = struct {
            extern "kernel32" fn SetConsoleCtrlHandler(
                HandlerRoutine: ?*const fn (Dword) callconv(.winapi) Bool,
                Add: Bool,
            ) callconv(.winapi) Bool;
        }.SetConsoleCtrlHandler;
        const handler = struct {
            fn handler(_: Dword) callconv(.winapi) Bool {
                if (global_engine) |e| e.quit();
                if (global_tcp) |t| {
                    t.request_stop();
                    _ = ws2_shutdown(t.listener.socket.handle, 2);
                }
                return Bool.fromBool(true);
            }
        }.handler;
        _ = SetConsoleCtrlHandler(handler, Bool.fromBool(true));
    } else {
        const Signal = @field(std.posix, "SIG");
        const handler = struct {
            fn handler(_: Signal) callconv(.c) void {
                if (global_engine) |e| e.quit();
                // Shutdown the listener socket to unblock accept().
                if (global_tcp) |t| {
                    t.request_stop();
                    _ = std.posix.system.shutdown(t.listener.socket.handle, 2);
                }
            }
        }.handler;

        const act: std.posix.Sigaction = .{
            .handler = .{ .handler = handler },
            .mask = std.mem.zeroes(std.posix.sigset_t),
            .flags = 0,
        };
        std.posix.sigaction(@field(Signal, "INT"), &act, null);
        std.posix.sigaction(@field(Signal, "TERM"), &act, null);
    }
}

test "console color stripping preserves literal ampersands" {
    const cases = [_]struct {
        input: []const u8,
        expected: []const u8,
    }{
        .{ .input = "plain", .expected = "plain" },
        .{ .input = "&ehello&r", .expected = "hello" },
        .{ .input = "A&B", .expected = "A&B" },
        .{ .input = "trailing&", .expected = "trailing&" },
        .{ .input = "&e&rtext", .expected = "text" },
    };

    for (cases) |case| {
        var output: [64]u8 = undefined;
        var writer = std.Io.Writer.fixed(&output);
        try write_without_color_codes(&writer, case.input);
        try std.testing.expectEqualStrings(case.expected, writer.buffered());
    }
}
