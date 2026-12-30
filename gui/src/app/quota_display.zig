//! Presentation only. Runtime selection and wire indices have separate ordering.
const std = @import("std");
const protocol = @import("protocol.zig");
const Provider = protocol.ProviderQuotaInfo;
const eql = std.ascii.eqlIgnoreCase;

pub const order = [_][]const u8{ "codex", "claude", "agy", "pi", "dim", "opencode" };

pub fn indices(comptime ids: anytype) [order.len]usize {
    var result: [order.len]usize = undefined;
    for (order, 0..) |key, slot| {
        for (ids, 0..) |id, i| {
            if (eql(key, id)) {
                result[slot] = i;
                break;
            }
        } else unreachable;
    }
    return result;
}

pub fn balance(q: Provider) bool {
    return eql(q.kind, "balance");
}

fn identity(q: Provider) []const u8 {
    if (!balance(q)) {
        const runtime = protocol.canonicalRuntimeId(q.provider_id);
        if (runtime.len > 0) return runtime;
    }
    return q.provider_id;
}

pub fn same(a: Provider, b: Provider) bool {
    return a.provider_id.len != 0 and balance(a) == balance(b) and eql(identity(a), identity(b));
}

// This key can outlive a quota snapshot. No borrowed strings or list indices.
pub fn target(q: Provider) u64 {
    var hash = std.hash.Wyhash.init(@intFromBool(balance(q)));
    for (identity(q)) |byte| hash.update(&.{std.ascii.toLower(byte)});
    return hash.final();
}

pub fn configIndex(configs: []const protocol.ProviderConfig, q: Provider) usize {
    for (configs, 0..) |cfg, i| if (eql(cfg.id, q.provider_id)) return i;
    return configs.len;
}

pub const Row = struct {
    provider: Provider,
    config_index: usize,

    pub fn lessThan(_: void, a: Row, b: Row) bool {
        if (balance(a.provider) != balance(b.provider)) return !balance(a.provider);
        if (a.config_index != b.config_index) return a.config_index < b.config_index;
        return std.mem.lessThan(u8, a.provider.provider_id, b.provider.provider_id);
    }
};

test "selecting a quota survives sorting and distinguishes balances" {
    const a: Provider = .{ .provider_id = "Pi" };
    const b: Provider = .{ .provider_id = "pi", .kind = "balance" };
    try std.testing.expect(!same(a, b));
    try std.testing.expect(target(a) != target(b));
    try std.testing.expectEqual(target(a), target(.{ .provider_id = "pi", .plan = "new" }));
}
