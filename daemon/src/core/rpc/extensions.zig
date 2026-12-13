//! extensions.* RPC methods that do slow work: the Pi marketplace, Pi package installs,
//! the live MCP probe, and the hook dry run. They are `.blocking` so network and
//! subprocess time runs without `actor_mu`. They lock it only to read or replace
//! `Daemon.extensions_settings_json`.
const std = @import("std");
const rpc = @import("registry.zig");
const Daemon = @import("../actor.zig").Daemon;
const ext = @import("../../ext/ext.zig");
const pi = @import("../../ext/pi.zig");
const probe = @import("../../ext/probe.zig");
const Allocator = std.mem.Allocator;

pub const methods = [_]rpc.Method{
    .{ .method = "extensions.pi_market.search", .handle = marketSearch, .blocking = true },
    .{ .method = "extensions.pi_market.check_compat", .handle = checkCompat, .blocking = true },
    .{ .method = "extensions.plugin.install_pi", .handle = installPi, .blocking = true },
    .{ .method = "extensions.plugin.update_pi", .handle = updatePi, .blocking = true },
    .{ .method = "extensions.plugin.delete", .handle = deletePlugin, .blocking = true },
    .{ .method = "extensions.probe_mcp", .handle = probeMcp, .blocking = true },
    .{ .method = "extensions.test_hook", .handle = testHook, .blocking = true },
};

fn getIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn params(ctx: *const rpc.Ctx) []const u8 {
    return if (ctx.params_json.len > 0 and !std.mem.eql(u8, ctx.params_json, "null")) ctx.params_json else "{}";
}

/// A copy of the in-memory extension settings (null: read extensions.json).
fn settingsSnapshot(d: *Daemon, a: Allocator) !?[]u8 {
    const io = getIo();
    d.actor_mu.lockUncancelable(io);
    defer d.actor_mu.unlock(io);
    return if (d.extensions_settings_json) |s| try a.dupe(u8, s) else null;
}

fn installedPlugins(d: *Daemon, a: Allocator) ![]const ext.ManagedPlugin {
    const snap = try settingsSnapshot(d, a);
    return ext.loadManagedPlugins(a, d.data_dir, snap);
}

fn marketSearch(ctx: *const rpc.Ctx) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(ctx.a);
    defer arena.deinit();
    const a = arena.allocator();
    return pi.searchJsonAlloc(ctx.a, a, params(ctx), try installedPlugins(ctx.daemon, a));
}

fn checkCompat(ctx: *const rpc.Ctx) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(ctx.a);
    defer arena.deinit();
    const a = arena.allocator();
    return pi.checkCompatJsonAlloc(ctx.a, a, params(ctx), ext.defaultHomeDirAlloc(a), try installedPlugins(ctx.daemon, a));
}

const InstallParams = struct {
    spec: []const u8 = "",
    source: []const u8 = "",
    id: []const u8 = "",
    key: []const u8 = "",
    worktree: []const u8 = "",
    project_path: []const u8 = "",
};

fn installOptions(d: *Daemon, a: Allocator) !pi.InstallOptions {
    // Local sources need no Pi CLI, so a missing runtime is not an error here.
    const exe = d.resolveRuntimeExeForAuthAlloc("pi") catch "";
    defer if (exe.len > 0) d.allocator.free(exe);
    return .{ .data_dir = d.data_dir, .home = ext.defaultHomeDirAlloc(a), .pi_exe = try a.dupe(u8, exe) };
}

/// Saves `pl` into the managed plugins and returns the new extensions state.
fn saveManaged(d: *Daemon, out: Allocator, pl: ext.ManagedPlugin, p: InstallParams) ![]u8 {
    const io = getIo();
    d.actor_mu.lockUncancelable(io);
    defer d.actor_mu.unlock(io);
    const res = try ext.upsertManagedPluginAlloc(d.allocator, d.data_dir, d.extensions_settings_json, null, pl, p.worktree, p.project_path);
    if (d.extensions_settings_json) |old| d.allocator.free(old);
    d.extensions_settings_json = res.settings_json;
    defer d.allocator.free(res.state_json);
    return out.dupe(u8, res.state_json);
}

/// Params: `{"spec":"npm:@scope/pkg"}` (Go name: `source`).
fn installPi(ctx: *const rpc.Ctx) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(ctx.a);
    defer arena.deinit();
    const a = arena.allocator();
    const p = std.json.parseFromSliceLeaky(InstallParams, a, params(ctx), .{ .ignore_unknown_fields = true }) catch return error.InvalidParams;
    const src = if (std.mem.trim(u8, p.spec, " \t\r\n").len > 0) p.spec else p.source;
    const installed = try installedPlugins(ctx.daemon, a);
    const pl = try pi.install(a, try installOptions(ctx.daemon, a), src, installed);
    return saveManaged(ctx.daemon, ctx.a, pl, p);
}

/// Params: `{"id":"…"}` (Go name: `key`). The value can be the plugin key, id, source, or name.
fn updatePi(ctx: *const rpc.Ctx) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(ctx.a);
    defer arena.deinit();
    const a = arena.allocator();
    const p = std.json.parseFromSliceLeaky(InstallParams, a, params(ctx), .{ .ignore_unknown_fields = true }) catch return error.InvalidParams;
    const ref = if (std.mem.trim(u8, p.key, " \t\r\n").len > 0) p.key else p.id;
    if (std.mem.trim(u8, ref, " \t\r\n").len == 0) return error.InvalidParams;
    const installed = try installedPlugins(ctx.daemon, a);
    const target = (try pi.findManaged(a, installed, ref)) orelse return error.NotFound;
    const pl = try pi.update(a, try installOptions(ctx.daemon, a), target);
    return saveManaged(ctx.daemon, ctx.a, pl, p);
}

/// Params: `{"key":"…"}` or `{"id":"…"}` (a `managed-plugin:` prefix is allowed).
/// Go order: remove the package files first, then drop the record. `pi.remove` runs
/// `pi remove` and deletes the folder only when the folder is inside the private
/// pi-store, so a local plugin path outside the store stays on disk.
fn deletePlugin(ctx: *const rpc.Ctx) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(ctx.a);
    defer arena.deinit();
    const a = arena.allocator();
    const d = ctx.daemon;
    const p = std.json.parseFromSliceLeaky(InstallParams, a, params(ctx), .{ .ignore_unknown_fields = true }) catch return error.InvalidParams;
    const raw = if (std.mem.trim(u8, p.key, " \t\r\n").len > 0) p.key else p.id;
    const ref = std.mem.trim(u8, raw, " \t\r\n");
    if (ref.len == 0) return error.InvalidParams;
    const id = if (std.mem.startsWith(u8, ref, "managed-plugin:")) ref["managed-plugin:".len..] else ref;

    const installed = try installedPlugins(d, a);
    for (installed) |pl| {
        if (pl.path.len == 0 or !std.ascii.eqlIgnoreCase(pl.id, id)) continue;
        pi.remove(a, try installOptions(d, a), pl.source, pl.path);
    }

    const io = getIo();
    d.actor_mu.lockUncancelable(io);
    defer d.actor_mu.unlock(io);
    const res = try ext.deletePluginAlloc(d.allocator, d.data_dir, d.extensions_settings_json, null, params(ctx));
    if (d.extensions_settings_json) |old| d.allocator.free(old);
    d.extensions_settings_json = res.settings_json;
    defer d.allocator.free(res.state_json);
    return ctx.a.dupe(u8, res.state_json);
}

fn probeMcp(ctx: *const rpc.Ctx) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(ctx.a);
    defer arena.deinit();
    return probe.probeMcpJsonAlloc(ctx.a, arena.allocator(), params(ctx));
}

fn testHook(ctx: *const rpc.Ctx) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(ctx.a);
    defer arena.deinit();
    return probe.testHookJsonAlloc(ctx.a, arena.allocator(), params(ctx));
}

test {
    _ = @import("extensions_tests.zig");
}
