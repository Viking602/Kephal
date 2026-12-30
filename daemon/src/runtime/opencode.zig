//! OpenCode 2 native serve API and runtime profile.
const std = @import("std");
const shared = @import("shared");
const core = @import("core.zig");
const Allocator = std.mem.Allocator;

pub const runtime_id = "opencode";

pub const steer_prefix = "msg_kephal_";

/// An HTTP success alone doesn't establish which session or delivery mode
/// accepted the message. Never consume a queued run on an ambiguous response.
pub fn acceptedSteer(a: Allocator, body: []const u8, session_id: []const u8, id: []const u8, text: []const u8) !bool {
    const Ack = struct {
        data: struct {
            id: []const u8,
            sessionID: []const u8,
            type: []const u8,
            delivery: []const u8,
            payload: struct { text: []const u8 },
        },
    };
    const ack = try std.json.parseFromSlice(Ack, a, body, .{ .ignore_unknown_fields = true });
    defer ack.deinit();
    const item = ack.value.data;
    return std.mem.eql(u8, item.id, id) and std.mem.eql(u8, item.sessionID, session_id) and
        std.mem.eql(u8, item.type, "user") and std.mem.eql(u8, item.delivery, "steer") and
        std.mem.eql(u8, item.payload.text, text);
}

test "OpenCode steer requires a matching live inbox acknowledgement" {
    const a = std.testing.allocator;
    const reply =
        \\{"data":{"id":"msg_7","sessionID":"ses_2","time":{"created":100},"type":"user","delivery":"steer","payload":{"text":"next"}}}
    ;
    try std.testing.expect(try acceptedSteer(a, reply, "ses_2", "msg_7", "next"));
    try std.testing.expect(!try acceptedSteer(a, reply, "ses_1", "msg_7", "next"));
    try std.testing.expect(!try acceptedSteer(a, reply, "ses_2", "msg_8", "next"));
    try std.testing.expect(!try acceptedSteer(a, reply, "ses_2", "msg_7", "edited"));
    const queued =
        \\{"data":{"id":"msg_7","sessionID":"ses_2","type":"user","delivery":"queue","payload":{"text":"next"}}}
    ;
    try std.testing.expect(!try acceptedSteer(a, queued, "ses_2", "msg_7", "next"));
}

/// Pending permission requests of live OpenCode turns. A turn runs on its own thread
/// with its own adapter, so `approval.decide` reaches the turn through this one gate.
pub var approvals: core.ApprovalGate = .{};
/// The gate keys outlive any one turn allocator, so they use a thread-safe allocator.
pub const approvals_allocator = std.heap.page_allocator;

/// Points the XDG base directories of the child at `<data_dir>/runtime-profiles/opencode`,
/// so OpenCode reads and writes its config, sessions, cache, and logs there and not in the
/// user's home. OAuth credentials live in the same profile database.
/// An in-memory daemon (tests) has no profile directory and keeps the parent environment.
pub fn applyProfileEnv(a: Allocator, io: std.Io, data_dir: []const u8, env: *std.process.Environ.Map) !void {
    if (data_dir.len == 0 or std.mem.eql(u8, data_dir, ":memory:")) return;
    const root = try std.fs.path.join(a, &.{ data_dir, "runtime-profiles", runtime_id });
    defer a.free(root);

    const vars = [_][2][]const u8{
        .{ "XDG_CONFIG_HOME", "config" },
        .{ "XDG_DATA_HOME", "data" },
        .{ "XDG_CACHE_HOME", "cache" },
        .{ "XDG_STATE_HOME", "state" },
    };
    for (vars) |v| {
        const dir = try std.fs.path.join(a, &.{ root, v[1] });
        defer a.free(dir);
        try std.Io.Dir.cwd().createDirPath(io, dir);
        try env.put(v[0], dir);
    }
}

/// Standalone discovery may inspect the directory it starts in, including
/// mounted volumes under the macOS home directory. Keep background commands
/// out of the user's workspace while sharing the real profile's XDG stores.
/// The returned working directory is owned by the child's environment.
pub fn applyProbeEnv(a: Allocator, io: std.Io, data_dir: []const u8, env: *std.process.Environ.Map) !?[]const u8 {
    if (@import("builtin").os.tag != .macos or data_dir.len == 0 or std.mem.eql(u8, data_dir, ":memory:")) {
        try applyProfileEnv(a, io, data_dir, env);
        return null;
    }
    const cwd = if (std.fs.path.isAbsolute(data_dir)) null else try std.process.currentPathAlloc(io, a);
    defer if (cwd) |p| a.free(p);
    const absolute = if (cwd) |p| try std.fs.path.join(a, &.{ p, data_dir }) else null;
    defer if (absolute) |p| a.free(p);
    const base = absolute orelse data_dir;
    try applyProfileEnv(a, io, base, env);
    const home = try std.fs.path.join(a, &.{ base, "runtime-profiles", runtime_id, "probe" });
    defer a.free(home);
    try std.Io.Dir.cwd().createDirPath(io, home);
    try env.put("HOME", home);
    try env.put("PWD", home);
    _ = env.swapRemove("OLDPWD");
    return env.get("HOME");
}

/// The answer that the Kephal permission mode gives without a card, or null to ask the user.
pub fn autoDecision(permission_mode: []const u8, kind: []const u8) ?core.ApprovalDecision {
    if (std.ascii.eqlIgnoreCase(permission_mode, "full-access")) return .allow_once;
    const is_edit = eqlAny(kind, &.{ "edit", "delete", "move" });
    const is_read = eqlAny(kind, &.{ "read", "search", "think" });
    if (std.ascii.eqlIgnoreCase(permission_mode, "auto-accept-edits") and is_edit) return .allow_once;
    if (std.ascii.eqlIgnoreCase(permission_mode, "auto") and (is_edit or is_read)) return .allow_once;
    return null;
}

fn eqlAny(s: []const u8, list: []const []const u8) bool {
    for (list) |x| if (std.ascii.eqlIgnoreCase(s, x)) return true;
    return false;
}

test "OpenCode 2 permission policy" {
    try std.testing.expectEqual(core.ApprovalDecision.allow_once, autoDecision("full-access", "execute").?);
    try std.testing.expect(autoDecision("supervised", "execute") == null);
    try std.testing.expect(autoDecision("auto", "bash") == null);
}

/// Extract the listening port from `opencode serve` stdout (`opencode server listening on http://127.0.0.1:65403`).
pub fn parseServePort(line: []const u8) ?u16 {
    const marker = "http://127.0.0.1:";
    const pos = std.mem.indexOf(u8, line, marker) orelse return null;
    const rest = line[pos + marker.len ..];
    var end: usize = 0;
    while (end < rest.len and std.ascii.isDigit(rest[end])) : (end += 1) {}
    if (end == 0) return null;
    return std.fmt.parseUnsigned(u16, rest[0..end], 10) catch null;
}

pub fn permissionResponseStr(decision: core.ApprovalDecision) []const u8 {
    return switch (decision) {
        .allow_once => "once",
        .allow_always => "always",
        else => "reject",
    };
}

/// Build the `PUT /api/experimental/mcp/{server}` JSON body for one Kephal local MCP bridge.
pub fn localMcpPostBodyAlloc(
    a: Allocator,
    self_exe: []const u8,
    subcmd: []const u8,
    data_dir: []const u8,
    thread_id: []const u8,
    grant: []const u8,
    binding: []const u8,
) ![]u8 {
    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    var f = true;
    try rb.beginObject(a);
    try rb.fieldKey(a, &f, "config");
    var cf = true;
    try rb.beginObject(a);
    try rb.fieldString(a, &cf, "type", "local");
    try rb.fieldKey(a, &cf, "command");
    try rb.beginArray(a);
    try rb.appendQuoted(a, self_exe);
    try rb.appendByte(a, ',');
    try rb.appendQuoted(a, subcmd);
    try rb.appendRaw(a, ",\"--data-dir\",");
    try rb.appendQuoted(a, data_dir);
    try rb.appendRaw(a, ",\"--thread-id\",");
    try rb.appendQuoted(a, thread_id);
    try rb.endArray(a);
    try rb.fieldKey(a, &cf, "environment");
    var ef = true;
    try rb.beginObject(a);
    try rb.fieldString(a, &ef, "KEPHAL_WORKSPACE_TOKEN", grant);
    if (binding.len > 0) try rb.fieldString(a, &ef, "KEPHAL_WORKSPACE_BINDING", binding);
    try rb.endObject(a);
    try rb.endObject(a);
    try rb.endObject(a);
    return try rb.buf.toOwnedSlice(a);
}

pub fn modelRefBodyAlloc(a: Allocator, provider_id: []const u8, model_id: []const u8, variant: ?[]const u8) ![]u8 {
    if (provider_id.len == 0 or model_id.len == 0) return error.InvalidModel;
    const clean_variant: ?[]const u8 = if (variant) |v| blk: {
        const t = std.mem.trim(u8, v, " \t\r\n");
        break :blk if (t.len == 0 or std.ascii.eqlIgnoreCase(t, "default")) null else t;
    } else null;
    return std.json.Stringify.valueAlloc(a, .{ .model = .{
        .providerID = provider_id,
        .id = model_id,
        .variant = clean_variant,
    } }, .{ .emit_null_optional_fields = false });
}

pub fn modelBodyAllocWithEffort(a: Allocator, model: []const u8, effort: []const u8) ![]u8 {
    const sep = std.mem.indexOfScalar(u8, model, '/') orelse return error.InvalidModel;
    const end = std.mem.indexOfScalar(u8, model, '#') orelse model.len;
    if (sep == 0 or sep + 1 >= end) return error.InvalidModel;
    const explicit: ?[]const u8 = if (end + 1 < model.len) model[end + 1 ..] else null;
    return modelRefBodyAlloc(a, model[0..sep], model[sep + 1 .. end], explicit orelse (if (effort.len > 0) effort else null));
}

pub fn modelBodyAlloc(a: Allocator, model: []const u8) ![]u8 {
    return modelBodyAllocWithEffort(a, model, "");
}

test "opencode serve port parsing and HTTP request builders" {
    try std.testing.expectEqual(@as(?u16, 65403), parseServePort("opencode server listening on http://127.0.0.1:65403\r\n"));
    try std.testing.expectEqual(@as(?u16, null), parseServePort("random log line"));
    const a = std.testing.allocator;
    const mcp_body = try localMcpPostBodyAlloc(a, "/bin/kephal", "mcp", "/data", "t1", "tok", "");
    defer a.free(mcp_body);
    try std.testing.expect(std.mem.indexOf(u8, mcp_body, "\"type\":\"local\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, mcp_body, "\"KEPHAL_WORKSPACE_TOKEN\":\"tok\"") != null);
    const prompt_body = try modelBodyAlloc(a, "anthropic/claude-sonnet-4-5");
    defer a.free(prompt_body);
    try std.testing.expect(std.mem.indexOf(u8, prompt_body, "\"providerID\":\"anthropic\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt_body, "\"id\":\"claude-sonnet-4-5\"") != null);
}
