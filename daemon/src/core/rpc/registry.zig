//! RPC domain registry. Each file in core/rpc/ owns the daemon RPC methods of one
//! prefix (dag.zig owns dag.*) and exports `pub const methods = [_]Method{ ... }`.
//! `router.Subsystems.route` looks up the exact method name here before its own
//! if-chain, so a method registered here needs no edit in actor.zig or router.zig.
const std = @import("std");
const shared = @import("shared");
const Daemon = @import("../actor.zig").Daemon;
const Subsystems = @import("../router.zig").Subsystems;

/// Everything a handler can reach. Handlers run inside `Daemon.handleCoreLocked`,
/// so `daemon.actor_mu` is held: never lock it again and never call `dispatchRpc`.
pub const Ctx = struct {
    /// Allocator for the reply body. The caller owns and frees the returned slice.
    a: std.mem.Allocator,
    daemon: *Daemon,
    subs: *Subsystems,
    /// Idempotency key from the client, or "". Receipts are handled by the actor.
    command_id: []const u8,
    /// Raw JSON params as sent by the client: may be "", "null" or an object.
    params_json: []const u8,

    /// Parse the params into `P` ("" and "null" parse as "{}"). Caller calls deinit.
    pub fn parse(ctx: *const Ctx, comptime P: type) !std.json.Parsed(P) {
        const raw = if (ctx.params_json.len > 0 and !std.mem.eql(u8, ctx.params_json, "null")) ctx.params_json else "{}";
        return shared.protocol.parse(P, ctx.a, raw);
    }
};

/// Returns the JSON reply body.
pub const Handler = *const fn (ctx: *const Ctx) anyerror![]u8;

pub const Method = struct { method: []const u8, handle: Handler };

/// Add one line per new domain file.
const domains = .{
    @import("dag.zig"),
    @import("board.zig"),
};

pub const methods: []const Method = &collect();

pub fn find(method: []const u8) ?Handler {
    for (methods) |m| if (std.mem.eql(u8, m.method, method)) return m.handle;
    return null;
}

fn count() usize {
    var n: usize = 0;
    inline for (domains) |d| n += d.methods.len;
    return n;
}

fn collect() [count()]Method {
    @setEvalBranchQuota(100_000);
    var out: [count()]Method = undefined;
    var i: usize = 0;
    inline for (domains) |d| for (d.methods) |m| {
        for (out[0..i]) |prev| if (std.mem.eql(u8, prev.method, m.method))
            @compileError("RPC method registered twice: " ++ m.method);
        out[i] = m;
        i += 1;
    };
    return out;
}

test {
    inline for (domains) |d| _ = d;
}
