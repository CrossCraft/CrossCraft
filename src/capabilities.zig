//! CrossCraft target capabilities and policy. Keep target identity checks here.
//! Core and host tools use the std-only declarations. ClientType(ae) adds engine
//! capabilities without making Core depend on Aether. Runtime hardware probes
//! select a memory/input profile before the client allocates its pools.
const std = @import("std");
const builtin = @import("builtin");

pub const process = struct {
    pub const console_control_handler = builtin.os.tag == .windows;
};

pub const network = struct {
    /// std sockets are raw AFD handles whose timed receives are unsupported.
    pub const afd_sockets = builtin.os.tag == .windows;
    /// pspsdk's std.Io panics on batchAwaitConcurrent (used by receiveTimeout).
    pub const psp_select_sockets = builtin.os.tag == .psp;
    /// zitrus's receiveTimeout uses a broken Poll layout and netReceiveOne hits
    /// unreachable on TCP sockets; accepted sockets also stay blocking on soc:u.
    pub const n3ds_soc_sockets = builtin.os.tag == .@"3ds";
    /// Switch's newlib_io inherits Io.failing.batchAwaitConcurrent (unreachable).
    pub const switch_poll_sockets = builtin.os.tag == .@"switch";
};

/// Evaluated for the build host when imported by the resource pack tool.
pub const resource_pack = struct {
    pub const windows_paths = builtin.os.tag == .windows;
};

const MB: u32 = 1024 * 1024;
const KB: u32 = 1024;
const NINTENDO_3DS_TOTAL_MEMORY_MB: u32 = 32;
const WEB_TOTAL_MEMORY_MB: u32 = 192;

pub const LocalIpMethod = enum {
    native,
    psp_apctl,
    n3ds_soc_host_id,
    none,
};

pub const HardwareClass = enum {
    desktop,
    psp_phat,
    psp_slim,
    old_3ds,
    new_3ds,
};

pub const MemoryProfile = struct {
    hardware: HardwareClass,
    total_memory_mb: u32,
    chunk_radius: u32,
    chunk_pool_pages: u32,
    lod_near_radius_blocks: u32,
    max_world_volume: u32,
    lan_max_remote_players: u8,
    lan_max_pending_logins: u8,
    lan_out_queue_bytes: u32,

    init_render: u32,
    init_audio: u32,
    init_user: u32,

    rt_render: u32,
    rt_audio: u32,
    rt_user: u32,
    render_ui_reserve: u32,
};

const desktop_profile: MemoryProfile = .{
    .hardware = .desktop,
    .total_memory_mb = 512,
    .chunk_radius = 16,
    .chunk_pool_pages = 2048,
    .lod_near_radius_blocks = 96,
    .max_world_volume = 32 * MB,
    .lan_max_remote_players = 15,
    .lan_max_pending_logins = 4,
    .lan_out_queue_bytes = 256 * KB,
    .init_render = 8 * MB,
    .init_audio = 2 * MB,
    .init_user = 74 * MB,
    .rt_render = 416 * MB,
    .rt_audio = 512 * KB,
    .rt_user = 5 * MB,
    .render_ui_reserve = 8 * MB,
};

const web_profile: MemoryProfile = .{
    .hardware = .desktop,
    .total_memory_mb = WEB_TOTAL_MEMORY_MB,
    .chunk_radius = 8,
    .chunk_pool_pages = 1024,
    .lod_near_radius_blocks = 96,
    .max_world_volume = 32 * MB,
    .lan_max_remote_players = 0,
    .lan_max_pending_logins = 0,
    .lan_out_queue_bytes = 0,
    .init_audio = desktop_profile.init_audio,
    .init_user = desktop_profile.init_user,
    // Comptime arithmetic rejects pools larger than the total.
    .init_render = WEB_TOTAL_MEMORY_MB * MB - desktop_profile.init_audio - desktop_profile.init_user,
    .rt_audio = desktop_profile.rt_audio,
    .rt_user = desktop_profile.rt_user,
    // Leaves room for a 512x128x512 world's gameplay user budget.
    .rt_render = WEB_TOTAL_MEMORY_MB * MB - desktop_profile.rt_audio - 37 * MB,
    .render_ui_reserve = 2 * MB,
};

/// Switch shares desktop memory; a smaller fancy-leaf radius keeps it at 60 fps
const nintendo_switch_profile: MemoryProfile = blk: {
    var profile = desktop_profile;
    profile.lod_near_radius_blocks = 40;
    break :blk profile;
};

const psp_phat_profile: MemoryProfile = .{
    .hardware = .psp_phat,
    .total_memory_mb = 18,
    .chunk_radius = 4,
    .chunk_pool_pages = 256,
    .lod_near_radius_blocks = 0, // Always opaque leaves
    .max_world_volume = 8 * MB,
    .lan_max_remote_players = 3,
    .lan_max_pending_logins = 2,
    .lan_out_queue_bytes = 64 * KB,
    .init_render = 2 * MB,
    .init_audio = 1 * MB,
    .init_user = 15 * MB,
    .rt_render = 16 * MB,
    .rt_audio = 0,
    .rt_user = 2 * MB,
    .render_ui_reserve = 1 * MB,
};

const psp_slim_profile: MemoryProfile = .{
    .hardware = .psp_slim,
    .total_memory_mb = 36,
    .chunk_radius = 6,
    .chunk_pool_pages = 384,
    .lod_near_radius_blocks = 28,
    .max_world_volume = 16 * MB,
    .lan_max_remote_players = 7,
    .lan_max_pending_logins = 2,
    .lan_out_queue_bytes = 64 * KB,
    .init_render = 4 * MB,
    .init_audio = 2 * MB,
    .init_user = 30 * MB,
    .rt_render = 33 * MB + 512 * KB,
    .rt_audio = 0 * KB,
    .rt_user = 2 * MB + 512 * KB,
    .render_ui_reserve = 2 * MB,
};

const old_3ds_profile: MemoryProfile = .{
    .hardware = .old_3ds,
    .total_memory_mb = NINTENDO_3DS_TOTAL_MEMORY_MB,
    .chunk_radius = 4,
    .chunk_pool_pages = 256,
    .lod_near_radius_blocks = 28,
    .max_world_volume = 16 * MB,
    .lan_max_remote_players = 7,
    .lan_max_pending_logins = 2,
    .lan_out_queue_bytes = 64 * KB,
    .init_render = 4 * MB,
    .init_audio = 2 * MB,
    .init_user = 26 * MB,
    .rt_render = 29 * MB + 512 * KB,
    .rt_audio = 512 * KB,
    .rt_user = 2 * MB,
    .render_ui_reserve = 2 * MB,
};

const new_3ds_profile: MemoryProfile = blk: {
    var profile = old_3ds_profile;
    profile.hardware = .new_3ds;
    break :blk profile;
};

comptime {
    for ([_]MemoryProfile{
        desktop_profile,
        web_profile,
        nintendo_switch_profile,
        psp_phat_profile,
        psp_slim_profile,
        old_3ds_profile,
        new_3ds_profile,
    }) |profile| {
        if (@as(u64, profile.init_render) + profile.init_audio + profile.init_user > @as(u64, profile.total_memory_mb) * MB)
            @compileError("init pools exceed total_memory_mb");
        if (profile.max_world_volume > 32 * MB)
            @compileError("max_world_volume exceeds representable world limit");
        if (profile.lan_max_remote_players > 0 and profile.lan_out_queue_bytes < 4 * KB)
            @compileError("lan_out_queue_bytes too small for world chunks");
        if (profile.render_ui_reserve == 0 or profile.render_ui_reserve >= profile.rt_render)
            @compileError("render_ui_reserve must fit within rt_render");
    }
}

/// Instantiate with the client's engine module; SDK paths remain lazy so
/// std-only consumers and builds for other targets do not need console SDKs.
pub fn ClientType(comptime ae: type) type {
    return struct {
        pub const defaults = struct {
            pub const render_distance: u8 = if (ae.platform == .psp) 4 else 8;
            pub const fancy_leaves = ae.platform != .psp;
            pub const vsync = ae.platform != .psp and ae.platform != .nintendo_3ds;
            // Preserve the historical fallback for JSON files missing vsync.
            pub const loaded_vsync = ae.platform != .psp;
        };

        pub const audio = struct {
            pub const max_voices: u32 = if (ae.platform == .psp) 8 else 17;
        };

        pub const render = struct {
            pub const headless = ae.gfx == .headless;
            pub const rain_splashes_per_second: f32 = if (ae.platform == .psp) 150.0 else 500.0;
            pub const selection_protrusion: i32 = if (ae.platform == .psp) 240 else 80;
            pub const near_plane: f32 = if (ae.platform == .psp) 0.3275 else 0.1;
            pub const far_plane: f32 = if (ae.platform == .psp) 132.0 else 256.0;
            pub const hand_near_plane: f32 = if (ae.platform == .psp) 0.3 else near_plane;
            pub const hand_far_plane: f32 = if (ae.platform == .nintendo_3ds) far_plane else 128.0;
            // Compensate for the fixed-point vertex format's quantization.
            pub const opaque_chunk_scale: f32 = if (ae.platform == .psp) 16.0 * 32768.0 / 32753.0 else 16.0;
            pub const translucent_chunk_scale: f32 = if (ae.platform == .psp) 16.0 * 32768.0 / 32763.0 else 16.0;
            /// Chunk build time per drawn frame. The first build of a frame always runs.
            pub const chunk_build_budget_ns: i64 = switch (ae.platform) {
                .psp, .nintendo_3ds => 4 * 1_000_000,
                .nintendo_switch => 6 * 1_000_000,
                else => 2 * 1_000_000,
            };
            pub const present_paces_loading = ae.platform == .nintendo_3ds or ae.platform == .nintendo_switch;
            // Reserve backend mesh handles for HUD, pause, inventory, and world overlays.
            pub const max_chunk_meshes: u32 = if (ae.gfx == .headless)
                8191 - 256
            else switch (ae.platform) {
                .psp => 2047 - 256,
                .nintendo_3ds => 8191 - 256,
                else => 32767 - 512,
            };
        };

        pub const controls = struct {
            pub const single_stick = ae.platform == .psp;
            pub const shoulder_action_chords = ae.platform == .psp;
            pub const trigger_block_actions = ae.platform != .psp;
            pub const view_toggle_shortcuts = ae.platform != .psp;
            pub const debug_noclip = builtin.mode == .debug and ae.platform != .psp;
            pub const linear_look = ae.platform == .nintendo_3ds;
            pub const look_deadzone: f32 = if (ae.platform == .nintendo_3ds) 0.0 else ae.Core.input.config.default_axis_deadzone;

            pub fn uses_single_stick_fallback(hardware: HardwareClass, fallback: bool) bool {
                return ae.platform == .nintendo_3ds and
                    (hardware == .old_3ds or (hardware == .new_3ds and fallback));
            }

            pub fn supports_rebinding(hardware: HardwareClass) bool {
                return switch (ae.platform) {
                    .nintendo_3ds => hardware == .old_3ds or hardware == .new_3ds,
                    .nintendo_switch => false,
                    else => true,
                };
            }

            pub fn supports_single_stick_fallback(hardware: HardwareClass) bool {
                return ae.platform == .nintendo_3ds and hardware == .new_3ds;
            }
        };

        pub const ui = struct {
            pub const pointer = ae.gfx != .headless and ae.platform != .psp and ae.platform != .nintendo_3ds;
            pub const web_touch_exports = ae.platform == .wasm;
            pub const seed_controller_focus = ae.platform == .nintendo_3ds or ae.platform == .nintendo_switch;
            pub const title_exit_button = switch (ae.platform) {
                .psp, .nintendo_3ds, .nintendo_switch => true,
                else => false,
            };
            pub const system_text_entry = switch (ae.platform) {
                .psp, .nintendo_3ds, .nintendo_switch => true,
                else => false,
            };
            pub const fixed_controller_glyphs = switch (ae.platform) {
                .psp, .nintendo_3ds, .nintendo_switch => true,
                else => false,
            };
            pub const compact_controller_glyphs = ae.platform == .psp;
            pub const nintendo_controller_glyphs = ae.platform == .nintendo_3ds or ae.platform == .nintendo_switch;
            pub const prompt_strip_height: i16 = if (ae.platform == .psp) 32 else 28;
            pub const prompt_y: i16 = 23 - if (ae.platform == .psp) @as(i16, 8) else 16;
            pub const max_draw_commands: u16 = if (ae.platform == .psp) 96 else 192;
            pub const max_visible_players: u8 = if (ae.platform == .psp) 4 else 60;
        };

        pub const resources = struct {
            pub const default_pack_in_data_dir = ae.platform == .nintendo_3ds or ae.platform == .nintendo_switch;
            pub const texture_pack_selection = ae.platform != .wasm;
            pub const glyph_texture = if (ae.platform == .psp)
                "crosscraft/textures/interface/controller_glyphs/psp"
            else
                "crosscraft/textures/interface/controller_glyphs/pc";
            pub const app_name: ?[:0]const u8 = switch (ae.platform) {
                .nintendo_3ds => "CrossCraft-Classic-3DS",
                .nintendo_switch => "CrossCraft-Classic-Switch",
                else => null,
            };
        };

        pub const saves = struct {
            pub const download = ae.platform == .wasm;
            pub const legacy_migration = ae.platform != .wasm;
            pub fn download_file(path: []const u8) bool {
                ae.Web.FileExport.download(path, .{ .filename = std.fs.path.basename(path) }) catch return false;
                return true;
            }
        };

        pub const memory = struct {
            pub const outlives_main = ae.platform == .wasm;
            pub const separate_worldgen_scratch = ae.platform == .wasm;
            /// Browser builds keep virtual FS in RAM, so fixed storage avoids doubling world memory.
            pub const stream_world = ae.platform != .wasm;
            // Capacity must cover every runtime model supported by the binary.
            pub const max_chunk_radius: u32 = switch (ae.platform) {
                .psp => psp_slim_profile.chunk_radius,
                .nintendo_3ds => new_3ds_profile.chunk_radius,
                .wasm => web_profile.chunk_radius,
                else => desktop_profile.chunk_radius,
            };
            pub const initial_profile: MemoryProfile = switch (ae.platform) {
                .psp => psp_phat_profile,
                .nintendo_3ds => old_3ds_profile,
                .nintendo_switch => nintendo_switch_profile,
                .wasm => web_profile,
                else => desktop_profile,
            };

            pub fn detect_profile() MemoryProfile {
                return switch (ae.System.info().hardware) {
                    .psp_phat => psp_phat_profile,
                    .psp_slim => psp_slim_profile,
                    .old_3ds => old_3ds_profile,
                    .new_3ds => new_3ds_profile,
                    else => initial_profile,
                };
            }
        };

        pub const networking = struct {
            pub const multiplayer = ae.platform != .wasm;
            pub const thread_uses_pool_allocator = ae.platform == .psp or ae.platform == .nintendo_switch;
            /// Console Io backends lack cancellable connect (std.Io.Select) and timed net_receive.
            pub const connect_timeout = switch (ae.platform) {
                .linux, .macos, .windows => true,
                else => false,
            };
            pub const timed_receive = switch (ae.platform) {
                .linux, .macos, .windows => true,
                else => false,
            };
            /// Console Io backends spawn heavy or racy threads for io.async; their DNS
            /// lookups fit in a 64-entry queue without a concurrent drainer.
            pub const async_dns_lookup = switch (ae.platform) {
                .linux, .macos, .windows => true,
                else => false,
            };
            pub const local_ip_method: LocalIpMethod = switch (ae.platform) {
                .linux, .macos, .windows, .nintendo_switch => .native,
                .psp => .psp_apctl,
                .nintendo_3ds => .n3ds_soc_host_id,
                else => .none,
            };

            var session: ?ae.Network.Session = null;
            var connect_priority: ?ae.Util.PriorityScope = null;

            pub fn prepare() bool {
                if (session != null) return true;
                session = ae.Network.Session.prepare() catch |err| {
                    std.log.scoped(.game).warn("Network preparation failed: {}", .{err});
                    return false;
                };
                return true;
            }

            pub fn release() void {
                if (session) |*active| active.release();
                session = null;
            }

            pub fn configure_stream(stream: std.Io.net.Stream) void {
                // Retain CrossCraft's PSP low-latency transport policy.
                if (ae.platform != .psp) return;
                if (session) |*active| active.configure_stream(stream, .{ .no_delay = true }) catch |err|
                    std.log.scoped(.game).warn("TCP_NODELAY failed: {}", .{err});
            }

            pub fn begin_connect_setup() !void {
                if (ae.platform == .psp) connect_priority = try ae.Util.PriorityScope.enter_relative(-10);
            }

            pub fn end_connect_setup() void {
                if (connect_priority) |*scope| scope.restore() catch |err| {
                    std.log.scoped(.game).err("Restore connection priority failed: {}", .{err});
                    return;
                };
                connect_priority = null;
            }

            pub fn local_ipv4(io: std.Io) ?[4]u8 {
                switch (ae.platform) {
                    .linux, .macos, .nintendo_switch => {
                        const target: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 1, 1, 1, 1 }, .port = 80 } };
                        const stream = target.connect(io, .{ .mode = .dgram, .protocol = .udp }) catch return null;
                        defer stream.close(io);

                        const bytes = switch (stream.socket.address) {
                            .ip4 => |ip4| ip4.bytes,
                            .ip6 => return null,
                        };
                        return if (bytes[0] != 0 and bytes[0] != 127) bytes else null;
                    },
                    .windows => {
                        // std.Io.Threaded returns the pre-connect 0.0.0.0 bind address on Windows AFD sockets.
                        const ws2_32 = std.os.windows.ws2_32;
                        const api = struct {
                            extern "ws2_32" fn WSAStartup(version: u16, data: *anyopaque) callconv(.winapi) c_int;
                            extern "ws2_32" fn WSACleanup() callconv(.winapi) c_int;
                            extern "ws2_32" fn socket(af: c_int, sock_type: c_int, protocol: c_int) callconv(.winapi) usize;
                            extern "ws2_32" fn connect(s: usize, name: *const ws2_32.sockaddr.in, namelen: c_int) callconv(.winapi) c_int;
                            extern "ws2_32" fn getsockname(s: usize, name: *ws2_32.sockaddr.in, namelen: *c_int) callconv(.winapi) c_int;
                            extern "ws2_32" fn closesocket(s: usize) callconv(.winapi) c_int;
                        };
                        var wsa_data: [512]u8 align(8) = undefined;
                        if (api.WSAStartup(0x0202, &wsa_data) != 0) return null;
                        defer _ = api.WSACleanup();

                        const sock = api.socket(ws2_32.AF.INET, ws2_32.SOCK.DGRAM, ws2_32.IPPROTO.UDP);
                        if (sock == std.math.maxInt(usize)) return null;
                        defer _ = api.closesocket(sock);

                        const target: ws2_32.sockaddr.in = .{
                            .port = std.mem.nativeToBig(u16, 80),
                            .addr = @bitCast([4]u8{ 1, 1, 1, 1 }),
                        };
                        if (api.connect(sock, &target, @sizeOf(ws2_32.sockaddr.in)) != 0) return null;

                        var local: ws2_32.sockaddr.in = undefined;
                        var local_len: c_int = @sizeOf(ws2_32.sockaddr.in);
                        if (api.getsockname(sock, &local, &local_len) != 0) return null;
                        if (local.family != ws2_32.AF.INET) return null;

                        const bytes: [4]u8 = @bitCast(local.addr);
                        return if (bytes[0] != 0 and bytes[0] != 127) bytes else null;
                    },
                    else => return null,
                }
            }
        };
    };
}

/// Build-time packaging and launch policy uses the requested target, never the
/// build runner's builtin target. Source modules inherit their consumer target.
pub const BuildPolicy = struct {
    client_dir: ?[]const u8,
    standalone_server: bool,
    embed_default_pack: bool,
    bundle_resources: bool,
    install_raw_executable: bool,
    install_package: bool,
    launch: enum { direct, app_bundle, network_3ds, network_switch },
    icon_png: ?[]const u8,
    windows_icon: ?[]const u8,
    icon0: ?[]const u8,
    pic1: ?[]const u8,
    nintendo_3ds_icon: ?[]const u8,
    switch_icon: ?[]const u8,
    description: []const u8,
    publisher: []const u8,
    author: []const u8,
    version: []const u8,
};

pub fn build_policy(config: anytype) BuildPolicy {
    const is_psp = config.platform == .psp;
    const is_macos = config.platform == .macos;
    const is_3ds = config.platform == .nintendo_3ds;
    const is_switch = config.platform == .nintendo_switch;
    return .{
        .client_dir = switch (config.platform) {
            .psp => "CrossCraft-Classic-PSP",
            .nintendo_3ds => "CrossCraft-Classic-3DS",
            .nintendo_switch => "CrossCraft-Classic-Switch",
            else => null,
        },
        .standalone_server = switch (config.platform) {
            .windows, .linux, .macos => true,
            else => false,
        },
        .embed_default_pack = config.platform == .windows or config.platform == .linux,
        .bundle_resources = is_macos,
        .install_raw_executable = !is_macos and !is_3ds and !is_switch,
        .install_package = is_psp or is_macos or is_3ds or is_switch,
        .launch = if (is_3ds) .network_3ds else if (is_switch) .network_switch else if (is_macos) .app_bundle else .direct,
        .icon_png = if (is_macos) "assets/icon-osx.png" else null,
        .windows_icon = if (config.platform == .windows) "assets/icon-win32.ico" else null,
        .icon0 = if (is_psp) "assets/icon-psp.png" else null,
        .pic1 = if (is_psp) "assets/banner-psp-pic1.png" else null,
        .nintendo_3ds_icon = if (is_3ds) "assets/icon-3ds.png" else null,
        .switch_icon = if (is_switch) "assets/icon-switch.jpg" else null,
        .description = if (is_3ds) "Clean-room Minecraft Classic" else "",
        .publisher = if (is_3ds) "CrossCraft" else "",
        .author = if (is_switch) "CrossCraft" else "",
        .version = if (is_switch) "0.0.0" else "",
    };
}

const TestPlatform = enum { psp, nintendo_3ds, nintendo_switch, linux, windows, macos, wasm };

fn TestEngineType(comptime target_platform: TestPlatform, comptime headless: bool) type {
    return struct {
        pub const platform = target_platform;
        pub const gfx: enum { headless, rendered } = if (headless) .headless else .rendered;
        pub const System = struct {
            pub fn info() struct { hardware: HardwareClass } {
                return .{ .hardware = switch (target_platform) {
                    .psp => .psp_phat,
                    .nintendo_3ds => if (N3ds.new_hardware) .new_3ds else .old_3ds,
                    else => .desktop,
                } };
            }
        };
        pub const N3ds = struct {
            pub var new_hardware = false;
            pub fn is_new() bool {
                return new_hardware;
            }
        };
    };
}
