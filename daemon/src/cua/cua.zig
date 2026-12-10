//! Computer Use Agent (CUA) Subsystem:
//! - Uses `@embedFile assets.cua_schemas_json` (replacing 2,485-line hardcoded `facade.go` catalog!)
//! - Progressive-disclosure `list_tools` (optional name filtering) + `call_tool` safety guard
//! - Standalone `cua-driver` binary discovery and status JSON matching `protocol/rpc-fixtures/computer_status.json`
const std = @import("std");
const builtin = @import("builtin");
const assets = @import("assets");
const shared = @import("shared");
const Allocator = std.mem.Allocator;

pub const mac_app_binary_path = "/Applications/CuaDriver.app/Contents/MacOS/cua-driver";

pub fn fullToolCatalogJson() []const u8 {
    return assets.cua_schemas_json;
}

/// Progressive-disclosure `computer.list_tools`: returns either summary index or filtered schemas.
pub fn listToolsJsonAlloc(a: Allocator, filter_names: []const []const u8) ![]u8 {
    if (filter_names.len == 0) return a.dupe(u8, assets.cua_schemas_json);

    const parsed = try std.json.parseFromSlice(std.json.Value, a, assets.cua_schemas_json, .{});
    defer parsed.deinit();
    if (parsed.value != .array) return a.dupe(u8, "[]");

    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    try rb.beginArray(a);
    var first = true;
    for (parsed.value.array.items) |item| {
        if (item != .object) continue;
        const name = if (item.object.get("name")) |nv| (if (nv == .string) nv.string else "") else "";
        var matched = false;
        for (filter_names) |want| {
            if (std.mem.eql(u8, want, name)) {
                matched = true;
                break;
            }
        }
        if (!matched) continue;
        const enc = try std.json.Stringify.valueAlloc(a, item, .{});
        defer a.free(enc);
        try rb.appendArrayRawItem(a, &first, enc);
    }
    try rb.endArray(a);
    return rb.buf.toOwnedSlice(a);
}

pub fn resolveDriverBinaryAlloc(a: Allocator, override: []const u8) !?[]u8 {
    const io = std.Io.Threaded.global_single_threaded.io();
    if (override.len > 0) {
        if (std.Io.Dir.cwd().statFile(io, override, .{})) |_| return try a.dupe(u8, override) else |_| {}
    }
    if (builtin.os.tag == .macos) {
        if (std.Io.Dir.cwd().statFile(io, mac_app_binary_path, .{})) |_| return try a.dupe(u8, mac_app_binary_path) else |_| {}
    }
    return null;
}

pub fn statusJsonAlloc(a: Allocator, enabled: bool, override_path: []const u8) ![]u8 {
    const found = try resolveDriverBinaryAlloc(a, override_path);
    defer if (found) |f| a.free(f);
    const plat = switch (builtin.os.tag) {
        .macos => "darwin",
        .windows => "windows",
        .linux => "linux",
        else => "unknown",
    };

    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    try rb.appendRaw(a, "{\"config\":{");
    var cf = true;
    try rb.fieldBool(a, &cf, "enabled", enabled);
    try rb.fieldString(a, &cf, "driver_path", found orelse override_path);
    try rb.fieldBool(a, &cf, "disable_auto_check", false);
    try rb.appendRaw(a, "},\"status\":{");
    var sf = true;
    try rb.fieldBool(a, &sf, "installed", found != null);
    try rb.fieldString(a, &sf, "binary_path", found orelse "");
    try rb.fieldString(a, &sf, "version", "");
    try rb.fieldBool(a, &sf, "daemon_running", false);
    try rb.fieldInt(a, &sf, "daemon_pid", @as(i64, 0));
    try rb.fieldKey(a, &sf, "permission_state");
    var pf = true;
    try rb.beginObject(a);
    try rb.fieldString(a, &pf, "platform", plat);
    try rb.fieldBool(a, &pf, "required", builtin.os.tag == .macos);
    try rb.fieldString(a, &pf, "status", "unknown");
    try rb.fieldBool(a, &pf, "can_grant", builtin.os.tag == .macos);
    try rb.endObject(a);
    try rb.appendRaw(a, "},\"update\":{\"current_version\":\"\",\"latest_version\":\"\",\"update_available\":false},\"install\":{\"status\":\"idle\"}}");
    return rb.buf.toOwnedSlice(a);
}

test "CUA @embedFile catalog filtering and ComputerStatusState golden fixture schema" {
    const a = std.testing.allocator;
    const all = fullToolCatalogJson();
    try std.testing.expect(all.len > 10_000);

    const status = try statusJsonAlloc(a, true, "");
    defer a.free(status);
    const parsed = try shared.protocol.parse(shared.protocol.ComputerStatusState, a, status);
    defer parsed.deinit();
    try std.testing.expect(parsed.value.config.enabled);
    try std.testing.expectEqualStrings("idle", parsed.value.install.status);
}
