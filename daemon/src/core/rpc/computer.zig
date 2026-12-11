//! computer.* RPC methods behind the computer-use MCP bridge (`kephal computer-mcp`).
//! computer.list_tools stays in actor.zig. computer.call_tool runs one driver tool.
//! It is a blocking method (registry.zig): the driver can take seconds, so the call
//! runs without actor_mu and locks it only to read the settings.
const std = @import("std");
const shared = @import("shared");
const rpc = @import("registry.zig");
const cua = @import("../../cua/cua.zig");
const driver_mcp = @import("../../cua/driver_mcp.zig");
const Allocator = std.mem.Allocator;
const RawBuilder = shared.json_raw.RawBuilder;

pub const methods = [_]rpc.Method{
    .{ .method = "computer.call_tool", .handle = callTool, .blocking = true },
};

/// Driver time limit of one tool call. The bridge IPC timeout is 120 s.
const driver_timeout_ms: i64 = 90_000;

/// A tool failure that the agent can read and act on (not an RPC error).
fn failAlloc(a: Allocator, tool: []const u8, code: []const u8, message: []const u8) ![]u8 {
    var rb: RawBuilder = .{};
    errdefer rb.deinit(a);
    var f = true;
    try rb.beginObject(a);
    try rb.fieldBool(a, &f, "ok", false);
    try rb.fieldString(a, &f, "tool", tool);
    try rb.fieldString(a, &f, "errorCode", code);
    try rb.fieldString(a, &f, "message", message);
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

fn okAlloc(a: Allocator, tool: []const u8, key: []const u8, raw: []const u8) ![]u8 {
    var rb: RawBuilder = .{};
    errdefer rb.deinit(a);
    var f = true;
    try rb.beginObject(a);
    try rb.fieldBool(a, &f, "ok", true);
    try rb.fieldString(a, &f, "tool", tool);
    try rb.fieldRaw(a, &f, key, raw);
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

fn isCatalogTool(a: Allocator, name: []const u8) !bool {
    const one = try cua.listToolsJsonAlloc(a, &.{name});
    defer a.free(one);
    return !std.mem.eql(u8, std.mem.trim(u8, one, " \t\r\n"), "[]");
}

/// Run one tool of the computer-use catalog (computer.list_tools). "status" and
/// "check_permissions" are answered by the daemon; the other tools go to the driver.
fn callTool(ctx: *const rpc.Ctx) ![]u8 {
    const a = ctx.a;
    const d = ctx.daemon;
    const P = struct { ThreadID: []const u8 = "", name: []const u8 = "", args: ?std.json.Value = null };
    const p = try ctx.parse(P);
    defer p.deinit();
    const name = std.mem.trim(u8, p.value.name, " \t\r\n");
    if (name.len == 0) return error.InvalidParams;
    if (!try isCatalogTool(a, name)) return failAlloc(a, name, "UNKNOWN_TOOL", "Unknown computer tool. Call list_tools first.");

    const settings = blk: {
        const io = std.Io.Threaded.global_single_threaded.io();
        d.actor_mu.lockUncancelable(io);
        defer d.actor_mu.unlock(io);
        break :blk try a.dupe(u8, d.settings_json);
    };
    defer a.free(settings);
    const ex = try cua.extractConfigAlloc(a, settings);
    defer ex.deinit(a);

    if (std.mem.eql(u8, name, "status") or std.mem.eql(u8, name, "check_permissions")) {
        const st = try cua.stateJsonAlloc(a, ex.cfg);
        defer a.free(st);
        return okAlloc(a, name, "data", st);
    }
    if (!ex.cfg.enabled) return failAlloc(a, name, "DISABLED", "Computer use is turned off in Kephal settings.");
    const bin = (try cua.resolveDriverBinaryAlloc(a, ex.cfg.driver_path)) orelse
        return failAlloc(a, name, "DRIVER_NOT_FOUND", "The computer-use driver is not installed.");
    defer a.free(bin);

    const args_json = if (p.value.args) |v| (if (v == .object) try std.json.Stringify.valueAlloc(a, v, .{}) else null) else null;
    defer if (args_json) |s| a.free(s);
    const result = driver_mcp.callToolAlloc(a, bin, name, args_json orelse "{}", driver_timeout_ms) catch |err|
        return failAlloc(a, name, "DRIVER_FAILED", @errorName(err));
    defer a.free(result);
    return okAlloc(a, name, "result", result);
}
