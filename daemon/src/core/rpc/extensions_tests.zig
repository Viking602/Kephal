//! Tests of the extensions.* RPC methods in extensions.zig through the real dispatch path.
//! The npm registry is a loopback fake; the Pi CLI and the MCP server are /bin/sh scripts.
const std = @import("std");
const builtin = @import("builtin");
const actor = @import("../actor.zig");
const Daemon = actor.Daemon;
const Subsystems = @import("../router.zig").Subsystems;
const pi_tests = @import("../../ext/pi_tests.zig");
const Allocator = std.mem.Allocator;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

const Env = struct {
    a: Allocator,
    d: *Daemon,
    subs: *Subsystems,

    fn create(a: Allocator, data_dir: []const u8) !Env {
        std.Io.Dir.cwd().deleteTree(io(), data_dir) catch {};
        try std.Io.Dir.cwd().createDirPath(io(), data_dir);
        const d = try Daemon.init(a, data_dir, "0.2.0-zig", "release:1:1", "/tmp/kephal-zig");
        errdefer d.deinit();
        const subs = try Subsystems.init(a, "0.2.0-zig", ":memory:", "", &d.store);
        subs.attach(d);
        return .{ .a = a, .d = d, .subs = subs };
    }

    fn destroy(env: *Env) void {
        const dir = env.a.dupe(u8, env.d.data_dir) catch null;
        env.subs.deinit();
        env.d.deinit();
        if (dir) |p| {
            std.Io.Dir.cwd().deleteTree(io(), p) catch {};
            env.a.free(p);
        }
    }

    fn call(env: *Env, method: []const u8, params: []const u8) !std.json.Parsed(std.json.Value) {
        const res = try env.d.dispatchRpc(method, "", params, false);
        defer res.deinit(env.a);
        return std.json.parseFromSlice(std.json.Value, env.a, res.body, .{});
    }

    fn setSettings(env: *Env, json: []const u8) !void {
        env.d.actor_mu.lockUncancelable(io());
        defer env.d.actor_mu.unlock(io());
        const next = try env.a.dupe(u8, json);
        env.a.free(env.d.settings_json);
        env.d.settings_json = next;
    }
};

fn str(v: std.json.Value, key: []const u8) []const u8 {
    const x = v.object.get(key) orelse return "";
    return if (x == .string) x.string else "";
}

fn boolean(v: std.json.Value, key: []const u8) bool {
    const x = v.object.get(key) orelse return false;
    return x == .bool and x.bool;
}

test "extensions.pi_market.search and check_compat answer from the registry" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const fake = try pi_tests.FakeRegistry.start(a);
    defer fake.stop(a);
    var env = try Env.create(a, "/tmp/kephal-ext-market");
    defer env.destroy();

    const s = try env.call("extensions.pi_market.search", "{\"query\":\"demo\",\"sort\":\"updated\"}");
    defer s.deinit();
    try std.testing.expectEqualStrings("updated", str(s.value, "sort"));
    const pkgs = s.value.object.get("packages").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), pkgs.len);
    try std.testing.expectEqualStrings("demo-ext", str(pkgs[0], "name"));
    try std.testing.expectEqualStrings("incompatible", str(pkgs[1].object.get("compat").?, "level"));

    // The GUI sends the source as "spec".
    const c = try env.call("extensions.pi_market.check_compat", "{\"spec\":\"npm:claude-bridge\"}");
    defer c.deinit();
    try std.testing.expectEqualStrings("incompatible", str(c.value, "level"));
    try std.testing.expect(boolean(c.value, "hard_blocked"));
    try std.testing.expectEqualStrings("claude-bridge", str(c.value, "name"));

    try std.testing.expectError(error.InvalidParams, env.d.dispatchRpc("extensions.pi_market.check_compat", "", "{}", false));
}

test "extensions.plugin.install_pi and update_pi store the plugin in extension settings" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const fake = try pi_tests.FakeRegistry.start(a);
    defer fake.stop(a);
    var env = try Env.create(a, "/tmp/kephal-ext-install");
    defer env.destroy();

    const pi_exe = "/tmp/kephal-ext-install-pi";
    {
        var f = try std.Io.Dir.cwd().createFile(io(), pi_exe, .{});
        defer f.close(io());
        try f.writeStreamingAll(io(), pi_tests.fake_pi_script);
        try f.setPermissions(io(), .executable_file);
    }
    defer std.Io.Dir.cwd().deleteFile(io(), pi_exe) catch {};
    try env.setSettings("{\"settings\":{\"runtimes\":{\"pi\":{\"executable\":\"" ++ pi_exe ++ "\"}}}}");

    const st = try env.call("extensions.plugin.install_pi", "{\"spec\":\"npm:demo-ext\"}");
    defer st.deinit();
    const managed = st.value.object.get("settings").?.object.get("managed_plugins").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), managed.len);
    try std.testing.expectEqualStrings("demo-ext", str(managed[0], "id"));
    try std.testing.expectEqualStrings("1.2.0", str(managed[0], "version"));
    try std.testing.expectEqualStrings("npm:demo-ext", str(managed[0], "source"));

    // The GUI sends the plugin id as "id".
    const up = try env.call("extensions.plugin.update_pi", "{\"id\":\"demo-ext\"}");
    defer up.deinit();
    const after = up.value.object.get("settings").?.object.get("managed_plugins").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), after.len);
    try std.testing.expectEqualStrings("1.3.0", str(after[0], "version"));

    // The record survives a reload from disk.
    const got = try env.call("extensions.get", "{}");
    defer got.deinit();
    const saved = got.value.object.get("settings").?.object.get("managed_plugins").?.array.items;
    try std.testing.expectEqualStrings("1.3.0", str(saved[0], "version"));

    try std.testing.expectError(error.NotFound, env.d.dispatchRpc("extensions.plugin.update_pi", "", "{\"id\":\"nope\"}", false));
    try std.testing.expectError(error.PiPluginIncompatible, env.d.dispatchRpc("extensions.plugin.install_pi", "", "{\"spec\":\"npm:claude-bridge\"}", false));
}

test "extensions.plugin.delete runs pi remove and deletes the package folder in pi-store" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const fake = try pi_tests.FakeRegistry.start(a);
    defer fake.stop(a);
    var env = try Env.create(a, "/tmp/kephal-ext-delete");
    defer env.destroy();

    const pi_exe = "/tmp/kephal-ext-delete-pi";
    {
        var f = try std.Io.Dir.cwd().createFile(io(), pi_exe, .{});
        defer f.close(io());
        try f.writeStreamingAll(io(), pi_tests.fake_pi_script);
        try f.setPermissions(io(), .executable_file);
    }
    defer std.Io.Dir.cwd().deleteFile(io(), pi_exe) catch {};
    try env.setSettings("{\"settings\":{\"runtimes\":{\"pi\":{\"executable\":\"" ++ pi_exe ++ "\"}}}}");

    const st = try env.call("extensions.plugin.install_pi", "{\"spec\":\"npm:demo-ext\"}");
    defer st.deinit();
    const managed = st.value.object.get("settings").?.object.get("managed_plugins").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), managed.len);
    const pkg_dir = try a.dupe(u8, str(managed[0], "path"));
    defer a.free(pkg_dir);
    try std.testing.expect(std.mem.startsWith(u8, pkg_dir, "/tmp/kephal-ext-delete/extensions/pi-store/"));
    _ = try std.Io.Dir.cwd().statFile(io(), pkg_dir, .{});

    try std.testing.expectError(error.InvalidParams, env.d.dispatchRpc("extensions.plugin.delete", "", "{}", false));

    // The GUI sends the managed key: "managed-plugin:<id>".
    const del = try env.call("extensions.plugin.delete", "{\"key\":\"managed-plugin:demo-ext\"}");
    defer del.deinit();
    try std.testing.expectEqual(@as(usize, 0), managedCount(del.value));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io(), pkg_dir, .{}));

    const log = try std.Io.Dir.cwd().readFileAlloc(io(), "/tmp/kephal-ext-delete/extensions/pi-store/calls.log", a, .limited(4096));
    defer a.free(log);
    try std.testing.expectEqualStrings("install npm:demo-ext\nremove npm:demo-ext\n", log);

    // The removal survives a reload from disk.
    const got = try env.call("extensions.get", "{}");
    defer got.deinit();
    try std.testing.expectEqual(@as(usize, 0), managedCount(got.value));
}

/// The settings omit an empty managed_plugins list.
fn managedCount(state: std.json.Value) usize {
    const list = state.object.get("settings").?.object.get("managed_plugins") orelse return 0;
    return list.array.items.len;
}

const fake_mcp_server =
    \\#!/bin/sh
    \\while IFS= read -r line; do
    \\  case "$line" in
    \\    *'"id":1'*) echo '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-03-26","capabilities":{},"serverInfo":{"name":"fake-mcp","version":"1.4.0"}}}' ;;
    \\    *'"id":2'*) echo '{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"zeta"},{"name":"alpha"}]}}'; exit 0 ;;
    \\  esac
    \\done
    \\
;

test "extensions.probe_mcp runs initialize and tools/list on a stdio server" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var env = try Env.create(a, "/tmp/kephal-ext-probe");
    defer env.destroy();
    const srv = "/tmp/kephal-ext-probe-server";
    {
        var f = try std.Io.Dir.cwd().createFile(io(), srv, .{});
        defer f.close(io());
        try f.writeStreamingAll(io(), fake_mcp_server);
        try f.setPermissions(io(), .executable_file);
    }
    defer std.Io.Dir.cwd().deleteFile(io(), srv) catch {};

    const ok = try env.call("extensions.probe_mcp", "{\"id\":\"fake\",\"transport\":\"stdio\",\"command\":\"" ++ srv ++ "\"}");
    defer ok.deinit();
    try std.testing.expect(boolean(ok.value, "ok"));
    try std.testing.expectEqualStrings("fake-mcp", str(ok.value, "server_name"));
    try std.testing.expectEqualStrings("1.4.0", str(ok.value, "server_version"));
    try std.testing.expectEqual(@as(i64, 2), ok.value.object.get("tools_count").?.integer);
    const tools = ok.value.object.get("tools").?.array.items;
    try std.testing.expectEqualStrings("alpha", tools[0].string);

    const bad = try env.call("extensions.probe_mcp", "{\"config\":{\"transport\":\"stdio\",\"command\":\"/tmp/kephal-ext-no-such-server\"}}");
    defer bad.deinit();
    try std.testing.expect(!boolean(bad.value, "ok"));
    try std.testing.expect(str(bad.value, "error").len > 0);

    const no_url = try env.call("extensions.probe_mcp", "{\"transport\":\"http\"}");
    defer no_url.deinit();
    try std.testing.expectEqualStrings("HTTP MCP URL is required", str(no_url.value, "error"));
}

test "extensions.test_hook runs the hook command with a synthetic payload" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var env = try Env.create(a, "/tmp/kephal-ext-hook");
    defer env.destroy();

    const allow = try env.call("extensions.test_hook",
        \\{"config":{"id":"h1","event":"PreToolUse","command":"cat; echo \" $KEPHAL_HOOK_EVENT $KEPHAL_TOOL_NAME\""}}
    );
    defer allow.deinit();
    try std.testing.expect(boolean(allow.value, "ok"));
    try std.testing.expectEqual(@as(i64, 0), allow.value.object.get("exit_code").?.integer);
    const out = str(allow.value, "stdout");
    try std.testing.expect(std.mem.indexOf(u8, out, "\"dry_run\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "echo kephal-hook-test") != null);
    try std.testing.expect(std.mem.endsWith(u8, out, " PreToolUse Bash"));

    const block = try env.call("extensions.test_hook", "{\"config\":{\"event\":\"PreToolUse\",\"command\":\"echo no >&2; exit 2\"}}");
    defer block.deinit();
    try std.testing.expect(!boolean(block.value, "ok"));
    try std.testing.expect(boolean(block.value, "blocked"));
    try std.testing.expectEqualStrings("no", str(block.value, "stderr"));

    const empty = try env.call("extensions.test_hook", "{\"config\":{}}");
    defer empty.deinit();
    try std.testing.expectEqualStrings("Hook command is required", str(empty.value, "error"));
}
