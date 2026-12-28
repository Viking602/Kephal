//! Private, per-application tailnet endpoints. No system routing changes.
const std = @import("std");
pub const Discovery = @import("discovery.zig");
pub const Rpc = @import("quic/rpc.zig");
pub const Quic = @import("quic/session.zig");
pub const Node = @import("node.zig");
pub const Engine = @import("engine.zig");
pub const Target = Engine.Target;
pub const Sink = Engine.Sink;
pub const records = @import("control/records.zig");
pub const Channel = @import("control/channel.zig");
pub const Control = @import("control/client.zig");
pub const Identity = @import("identity.zig");
pub const ip = @import("netstack/ip.zig");
pub const Policy = @import("policy/filter.zig");
pub const NetMap = @import("control/netmap.zig");
pub const system = @import("system.zig");
pub const stun = @import("transport/stun.zig");
pub const disco = @import("transport/disco.zig");
pub const WireGuard = @import("transport/wireguard.zig");
pub const Derp = @import("transport/derp.zig");

test {
    std.testing.refAllDecls(@This());
    _ = @import("transport/deadline.zig");
    _ = @import("transport/route.zig");
    _ = @import("interop.zig");
}
