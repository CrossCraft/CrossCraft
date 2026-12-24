const client = @import("client.zig");
const tcp_server = @import("tcp_server.zig");
const WorldSimulation = @import("world/WorldSimulation.zig");

comptime {
    _ = client;
    _ = tcp_server;
    _ = WorldSimulation;
}
