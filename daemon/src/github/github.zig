//! GitHub PR & Issue Panel (`github.pr.list`, `github.issue.list`, `github.pr.detail`, comments/reviews)
//! backed by `gh` CLI JSON queries and unified outbound HTTP client.
//! Emits exact PascalCase shapes matching `gui/src/desktop/data.zig` & `gui/src/app/protocol.zig`.
const std = @import("std");
const shared = @import("shared");
const workspace = @import("../workspace/workspace.zig");
const Allocator = std.mem.Allocator;

fn strField(obj: std.json.ObjectMap, key: []const u8) []const u8 {
    const v = obj.get(key) orelse return "";
    return if (v == .string) v.string else "";
}

fn intField(obj: std.json.ObjectMap, key: []const u8) i64 {
    const v = obj.get(key) orelse return 0;
    return if (v == .integer) v.integer else 0;
}

fn boolField(obj: std.json.ObjectMap, key: []const u8) bool {
    const v = obj.get(key) orelse return false;
    return if (v == .bool) v.bool else false;
}

fn authorLogin(obj: std.json.ObjectMap) []const u8 {
    const v = obj.get("author") orelse return "";
    return switch (v) {
        .string => |s| s,
        .object => |o| strField(o, "login"),
        else => "",
    };
}

fn formatListWrapperAlloc(a: Allocator, raw_stdout: []const u8, wrapper_key: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, raw_stdout, " \t\r\n");
    if (trimmed.len == 0) return std.fmt.allocPrint(a, "{{\"{s}\":[]}}", .{wrapper_key});
    const parsed = std.json.parseFromSlice(std.json.Value, a, trimmed, .{}) catch {
        return std.fmt.allocPrint(a, "{{\"{s}\":[]}}", .{wrapper_key});
    };
    defer parsed.deinit();
    if (parsed.value != .array) return std.fmt.allocPrint(a, "{{\"{s}\":[]}}", .{wrapper_key});

    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    try rb.beginObject(a);
    var rf = true;
    try rb.fieldKey(a, &rf, wrapper_key);
    try rb.beginArray(a);
    var af = true;
    for (parsed.value.array.items) |item| {
        if (item != .object) continue;
        const o = item.object;
        if (!af) try rb.appendByte(a, ',') else af = false;
        var f = true;
        try rb.beginObject(a);
        try rb.fieldInt(a, &f, "Number", intField(o, "number"));
        try rb.fieldString(a, &f, "Title", strField(o, "title"));
        try rb.fieldString(a, &f, "State", strField(o, "state"));
        try rb.fieldString(a, &f, "Author", authorLogin(o));
        try rb.fieldString(a, &f, "UpdatedAt", strField(o, "updatedAt"));
        try rb.fieldBool(a, &f, "IsDraft", boolField(o, "isDraft"));
        try rb.fieldString(a, &f, "HeadRef", strField(o, "headRefName"));
        try rb.fieldString(a, &f, "BaseRef", strField(o, "baseRefName"));
        try rb.fieldString(a, &f, "URL", strField(o, "url"));
        try rb.endObject(a);
    }
    try rb.endArray(a);
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

pub fn listPullRequestsJsonAlloc(a: Allocator, cwd: []const u8, state: []const u8, limit: usize) ![]u8 {
    if (cwd.len == 0) return a.dupe(u8, "{\"PRs\":[]}");
    var lim_buf: [16]u8 = undefined;
    const lim = std.fmt.bufPrint(&lim_buf, "{d}", .{@max(1, @min(if (limit == 0) @as(usize, 30) else limit, 100))}) catch "30";
    const st = if (state.len > 0) state else "open";
    const out = workspace.runCommand(a, cwd, &.{
        "gh", "pr", "list", "--state", st, "--limit", lim,
        "--json", "number,title,state,author,headRefName,baseRefName,url,updatedAt,isDraft",
    }) catch return a.dupe(u8, "{\"PRs\":[]}");
    defer out.deinit(a);
    if (out.exit_code != 0) return a.dupe(u8, "{\"PRs\":[]}");
    return formatListWrapperAlloc(a, out.stdout, "PRs");
}

pub fn listIssuesJsonAlloc(a: Allocator, cwd: []const u8, state: []const u8, limit: usize) ![]u8 {
    if (cwd.len == 0) return a.dupe(u8, "{\"Issues\":[]}");
    var lim_buf: [16]u8 = undefined;
    const lim = std.fmt.bufPrint(&lim_buf, "{d}", .{@max(1, @min(if (limit == 0) @as(usize, 30) else limit, 100))}) catch "30";
    const st = if (state.len > 0) state else "open";
    const out = workspace.runCommand(a, cwd, &.{
        "gh", "issue", "list", "--state", st, "--limit", lim,
        "--json", "number,title,state,author,url,updatedAt,labels",
    }) catch return a.dupe(u8, "{\"Issues\":[]}");
    defer out.deinit(a);
    if (out.exit_code != 0) return a.dupe(u8, "{\"Issues\":[]}");
    return formatListWrapperAlloc(a, out.stdout, "Issues");
}

pub fn prDetailJsonAlloc(a: Allocator, cwd: []const u8, number: u32) ![]u8 {
    if (cwd.len == 0) return a.dupe(u8, "{\"Number\":0}");
    var nb: [16]u8 = undefined;
    const ns = std.fmt.bufPrint(&nb, "{d}", .{number}) catch "0";
    const out = try workspace.runCommand(a, cwd, &.{
        "gh", "pr", "view", ns,
        "--json", "number,title,body,state,author,reviews,comments,files,statusCheckRollup,url",
    });
    defer out.deinit(a);
    if (out.exit_code != 0) return error.GhFailed;
    return a.dupe(u8, std.mem.trim(u8, out.stdout, " \t\r\n"));
}
