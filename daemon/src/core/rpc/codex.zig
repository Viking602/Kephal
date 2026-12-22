//! codex.* RPC methods. codex.quota.reset redeems one Codex rate-limit reset credit
//! (Go internal/app/quota_reset.go) and stores the new usage in the probe cache.
const std = @import("std");
const rpc = @import("registry.zig");
const actor = @import("../actor.zig");
const Daemon = actor.Daemon;
const auth = @import("../../runtime/auth.zig");
const discover = @import("../../runtime/discover.zig");
const reset = @import("../../runtime/codex_quota_reset.zig");
const Allocator = std.mem.Allocator;

pub const methods = [_]rpc.Method{
    // Blocking: the app server can take about 34 s, so the reset runs without actor_mu.
    .{ .method = "codex.quota.reset", .handle = quotaReset, .blocking = true },
};

/// One reset at a time. A second request while one runs gets error.Conflict (as in Go).
var reset_busy: std.atomic.Value(bool) = .init(false);

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// Params: email, workspace, credit_id (optional), idempotency_key.
/// Result: {"outcome":"reset|alreadyRedeemed|nothingToReset|noCredit|unsupported|accountChanged","quota":{...}}.
fn quotaReset(ctx: *const rpc.Ctx) ![]u8 {
    const a = ctx.a;
    const d = ctx.daemon;
    const parsed = try ctx.parse(reset.Params);
    defer parsed.deinit();
    var p = parsed.value;
    p.email = std.mem.trim(u8, p.email, " \t\r\n");
    if (!reset.validParams(p)) return error.InvalidParams;
    if (reset_busy.swap(true, .acq_rel)) return error.Conflict;
    defer reset_busy.store(false, .release);

    const exe = try d.resolveRuntimeExeForAuthAlloc("codex");
    defer d.allocator.free(exe);
    const settings_before = try d.snapshotSettingsJsonAlloc();
    defer d.allocator.free(settings_before);

    var base_env = try discover.childEnvAlloc(a);
    defer base_env.deinit();
    var settings = std.json.parseFromSlice(std.json.Value, a, if (settings_before.len > 0) settings_before else "{}", .{}) catch null;
    defer if (settings) |*s| s.deinit();
    var env = try auth.buildRuntimeEnvAlloc(a, &base_env, if (settings) |s| s.value else null, "codex", &.{});
    defer env.deinit();
    const codex_profile = @import("../../runtime/codex_profile.zig");
    codex_profile.reconcileHostFromProfiles(a, io(), d.data_dir, &env);
    defer codex_profile.syncBack(a, io(), d.data_dir, .probe, &env);

    // Probes that started before the reset finish first, so their older usage cannot
    // replace the new balance. New probes wait for the reset. Lock order: probe_mu, actor_mu.
    d.probe_mu.lockUncancelable(io());
    defer d.probe_mu.unlock(io());

    var result = try reset.resetAlloc(a, exe, &env, p, .{});
    defer result.deinit(a);

    // The runtime settings changed during the reset: the usage may be of another account.
    const settings_after = try d.snapshotSettingsJsonAlloc();
    defer d.allocator.free(settings_after);
    if (!std.mem.eql(u8, settings_before, settings_after)) {
        result.deinit(a);
        return result.toJsonAlloc(a);
    }

    // No reset card left: record the known zero balance even when the usage read failed.
    if (p.credit_id.len == 0 and result.outcome == .noCredit and (result.quota == null or !result.quota.?.reset_credits_known)) {
        if (result.quota == null) result.quota = .{ .updated_at = std.Io.Clock.real.now(io()).toSeconds() };
        const q = &result.quota.?;
        for (q.reset_cards) |*rc| rc.deinit(a);
        if (q.reset_cards.len > 0) a.free(q.reset_cards);
        q.reset_cards = &.{};
        q.reset_credits = 0;
        q.reset_credits_known = true;
    }

    const q = if (result.quota) |*qi| qi else return result.toJsonAlloc(a);
    const q_json = try q.toJsonAlloc(a);
    defer a.free(q_json);
    const merged = try cacheQuotaAlloc(d, a, p, q_json) orelse return result.toJsonAlloc(a);
    defer a.free(merged);
    return std.fmt.allocPrint(a, "{{\"outcome\":\"{s}\",\"quota\":{s}}}", .{ @tagName(result.outcome), merged });
}

/// Merges the new usage into the cached "codex" probe entry and saves the probe cache.
/// Returns the merged quota JSON, or null when the cache has no entry for this account.
fn cacheQuotaAlloc(d: *Daemon, a: Allocator, p: reset.Params, quota_json: []const u8) !?[]u8 {
    d.actor_mu.lockUncancelable(io());
    defer d.actor_mu.unlock(io());

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const t = arena.allocator();
    var map = std.json.parseFromSliceLeaky(std.json.Value, t, if (d.probe_json.len > 0) d.probe_json else "{}", .{}) catch return null;
    if (map != .object) return null;
    const entry_ptr = map.object.getPtr("codex") orelse return null;
    if (entry_ptr.* != .object) return null;
    const entry = &entry_ptr.object;
    if (entry.get("Account")) |acc| if (acc != .null and !reset.matchesAccountJson(p, acc)) return null;

    const incoming = try std.json.parseFromSliceLeaky(std.json.Value, t, quota_json, .{});
    const existing: ?std.json.Value = if (entry.get("Quota")) |v| (if (v == .object) v else null) else null;
    const merged = try reset.mergeQuotaJsonAlloc(a, existing, incoming, std.Io.Clock.real.now(io()).toSeconds()) orelse return null;
    errdefer a.free(merged);

    try entry.put(t, "Quota", try std.json.parseFromSliceLeaky(std.json.Value, t, merged, .{}));
    const has_account = if (entry.get("Account")) |acc| acc != .null else false;
    if (!has_account) {
        var acc = std.json.ObjectMap.empty;
        try acc.put(t, "logged_in", .{ .bool = true });
        try acc.put(t, "auth_method", .{ .string = "chatgpt" });
        try acc.put(t, "email", .{ .string = p.email });
        if (p.workspace.len > 0) try acc.put(t, "workspace", .{ .string = p.workspace });
        try entry.put(t, "Account", .{ .object = acc });
    }
    const next = try std.json.Stringify.valueAlloc(d.allocator, map, .{});
    d.allocator.free(d.probe_json);
    d.probe_json = next;
    Daemon.saveProbeMapJson(d.allocator, d.data_dir, d.probe_json);
    return merged;
}

test {
    _ = reset;
    _ = @import("codex_tests.zig");
}
