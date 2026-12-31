const ParticleSystem = @import("client/world/ParticleSystem.zig");
const Rain = @import("client/world/Rain.zig");
const WorldRenderer = @import("client/world/world.zig");
const config = @import("client/config.zig");
const LoadState = @import("client/state/LoadState.zig");
const HttpClient = @import("client/auth/HttpClient.zig");
const BundledSave = @import("client/state/BundledSave.zig");
const bindings = @import("client/player/bindings.zig");
const ClientConn = @import("client/connection/ClientConn.zig");
const ServerState = @import("server/ServerState.zig");

comptime {
    _ = ParticleSystem;
    _ = Rain;
    _ = WorldRenderer;
    _ = config;
    _ = LoadState;
    _ = HttpClient;
    _ = BundledSave;
    _ = bindings;
    _ = ClientConn;
    _ = ServerState;
}
