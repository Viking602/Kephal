//! Tests of ext/pi.zig against a loopback fake of the npm registry and a fake Pi CLI.
const std = @import("std");
const builtin = @import("builtin");
const pi = @import("pi.zig");
const ext = @import("ext.zig");
const http = @import("../net/http.zig");

const demo_packument =
    \\{"name":"demo-ext","version":"1.0.0","description":"Adds review tools","keywords":["pi-package"],
    \\"license":"MIT","author":{"name":"Dev"},"repository":{"url":"git+https://github.com/dev/demo-ext.git"},
    \\"os":["darwin","linux"],"scripts":{"postinstall":"node setup.js"},"dependencies":{"sharp":"^0.33.0"},
    \\"pi":{"extensions":["extensions"],"skills":["skills"]},"dist":{"unpackedSize":4096}}
;
const bridge_packument =
    \\{"name":"claude-bridge","version":"2.0.0","description":"Use Claude Pro/Max OAuth in Pi","keywords":["pi-package"],"pi":{"extensions":["x"]}}
;
const win_packument =
    \\{"name":"win-only","version":"1.0.0","os":["win32"],"keywords":["pi-package"],"pi":{"extensions":["x"]}}
;
const search_body =
    \\{"total":3,"objects":[
    \\{"package":{"name":"demo-ext","version":"1.0.0","description":"Adds review tools","keywords":["pi-package","tools"],
    \\"publisher":{"username":"dev"},"links":{"npm":"https://www.npmjs.com/package/demo-ext","repository":"git+https://github.com/dev/demo-ext.git"}},
    \\"downloads":{"monthly":100,"weekly":20},"updated":"2026-01-01T00:00:00Z"},
    \\{"package":{"name":"claude-bridge","version":"2.0.0","description":"Use Claude Pro/Max OAuth","keywords":["pi-package"]},
    \\"downloads":{"monthly":500,"weekly":90}}]}
;

/// Loopback stand-in for registry.npmjs.org. Records the last request target.
pub const FakeRegistry = struct {
    srv: *http.LoopbackServer,
    url: []u8,

    var mu: std.Io.Mutex = .init;
    var last_target_buf: [1024]u8 = undefined;
    var last_target_len: usize = 0;
    var request_count: usize = 0;

    fn route(target: []const u8) ?[]const u8 {
        if (std.mem.startsWith(u8, target, "/-/v1/search?")) return search_body;
        if (std.mem.eql(u8, target, "/demo-ext/latest")) return demo_packument;
        if (std.mem.eql(u8, target, "/claude-bridge/latest")) return bridge_packument;
        if (std.mem.eql(u8, target, "/win-only/latest")) return win_packument;
        return null;
    }

    fn handle(_: *anyopaque, req: http.HttpRequest, cfd: std.Io.net.Socket.Handle) void {
        {
            const io = std.Io.Threaded.global_single_threaded.io();
            mu.lockUncancelable(io);
            defer mu.unlock(io);
            last_target_len = @min(req.target.len, last_target_buf.len);
            @memcpy(last_target_buf[0..last_target_len], req.target[0..last_target_len]);
            request_count += 1;
        }
        const body = route(req.target) orelse {
            http.LoopbackServer.writeResponse(std.heap.page_allocator, cfd, 404, "application/json", "{\"error\":\"Not found\"}");
            return;
        };
        http.LoopbackServer.writeResponse(std.heap.page_allocator, cfd, 200, "application/json", body);
    }

    /// Starts the fake and points ext/pi.zig at it.
    pub fn start(a: std.mem.Allocator) !FakeRegistry {
        var dummy: u8 = 0;
        const srv = try http.LoopbackServer.start(a, &dummy, handle);
        errdefer srv.stop();
        const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{srv.port});
        pi.endpoints = .{ .npm_registry = url, .github_raw = url };
        pi.clearCache();
        request_count = 0;
        return .{ .srv = srv, .url = url };
    }

    pub fn stop(self: FakeRegistry, a: std.mem.Allocator) void {
        pi.endpoints = .{};
        pi.clearCache();
        self.srv.stop();
        a.free(self.url);
    }

    pub fn lastTarget() []const u8 {
        return last_target_buf[0..last_target_len];
    }

    pub fn requests() usize {
        return request_count;
    }
};

/// A fake `pi` CLI: `install` writes package version 1.2.0, `update` writes 1.3.0.
pub const fake_pi_script =
    \\#!/bin/sh
    \\store="$2"; cmd="$3"; src="$4"
    \\name=$(printf '%s' "$src" | sed 's/^npm://')
    \\ver=1.2.0
    \\[ "$cmd" = update ] && ver=1.3.0
    \\[ "$PI_CODING_AGENT_DIR" = "$store" ] || { echo "bad agent dir" >&2; exit 9; }
    \\[ "$cmd" = remove ] && { echo "$cmd $src" >> "$store/calls.log"; exit 0; }
    \\dir="$store/npm/node_modules/$name"
    \\mkdir -p "$dir/extensions"
    \\printf '{"name":"%s","version":"%s","description":"Fake package","keywords":["pi-package"],"pi":{"extensions":["extensions"]}}' "$name" "$ver" > "$dir/package.json"
    \\echo 'export default function (pi) { pi.registerTool({ name: "x" }); }' > "$dir/extensions/index.ts"
    \\echo "$cmd $src" >> "$store/calls.log"
    \\
;

pub fn writeExecutable(dir: std.Io.Dir, name: []const u8, data: []const u8) !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    try dir.writeFile(io, .{ .sub_path = name, .data = data, .flags = .{ .permissions = .executable_file } });
}

test "pi.search reads the registry, rates each card, marks installed packages, and caches" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const fake = try FakeRegistry.start(a);
    defer fake.stop(a);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    const installed = [_]ext.ManagedPlugin{.{ .id = "demo-ext", .name = "demo-ext", .version = "0.9.0", .source = "npm:demo-ext", .format = "pi" }};
    const res = try pi.search(aa, .{ .query = "demo" }, &installed);
    try std.testing.expect(std.mem.indexOf(u8, FakeRegistry.lastTarget(), "text=keywords%3Api-package+demo") != null);
    try std.testing.expect(std.mem.indexOf(u8, FakeRegistry.lastTarget(), "popularity=0.85") != null);
    try std.testing.expectEqual(@as(usize, 2), res.packages.len);
    try std.testing.expect(res.has_more);
    try std.testing.expect(!res.from_cache);

    const demo = res.packages[0];
    try std.testing.expectEqualStrings("demo-ext", demo.name);
    try std.testing.expectEqualStrings("npm:demo-ext", demo.source);
    try std.testing.expectEqualStrings("https://github.com/dev/demo-ext", demo.repository_url);
    try std.testing.expect(demo.installed);
    try std.testing.expect(demo.update_available);
    try std.testing.expectEqualStrings("managed-plugin:demo-ext", demo.installed_key);
    try std.testing.expectEqualStrings("compatible", demo.compat.level);
    try std.testing.expectEqual(@as(usize, 1), demo.keywords.len);

    const bridge = res.packages[1];
    try std.testing.expect(!bridge.installed);
    try std.testing.expectEqualStrings("incompatible", bridge.compat.level);
    try std.testing.expect(bridge.compat.hard_blocked);

    const again = try pi.search(aa, .{ .query = "demo" }, &.{});
    try std.testing.expect(again.from_cache);
    try std.testing.expectEqual(@as(usize, 1), FakeRegistry.requests());
}

test "pi.checkCompat rates npm packages from the packument" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const fake = try FakeRegistry.start(a);
    defer fake.stop(a);
    pi.host_os_override = "linux";
    pi.host_cpu_override = "x64";
    defer {
        pi.host_os_override = "";
        pi.host_cpu_override = "";
    }
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    // A bare npm name becomes npm:<name>.
    const demo = try pi.checkCompat(aa, "demo-ext", "", &.{});
    try std.testing.expectEqualStrings("npm:demo-ext", demo.source);
    try std.testing.expectEqualStrings("1.0.0", demo.version);
    try std.testing.expectEqualStrings("Dev", demo.author);
    try std.testing.expectEqual(@as(i64, 4096), demo.unpacked_bytes);
    try std.testing.expectEqualStrings("partial", demo.compat.level);
    try std.testing.expect(demo.compat.inspected);
    try std.testing.expect(demo.compat.has_postinstall);
    try std.testing.expectEqual(@as(usize, 2), demo.compat.capabilities.len);
    var codes: [8][]const u8 = undefined;
    for (demo.compat.issues, 0..) |is, i| codes[i] = is.code;
    try std.testing.expectEqualSlices([]const u8, &.{ "postinstall_script", "native_addon", "cross_agent_skills" }, codes[0..demo.compat.issues.len]);
    try std.testing.expectEqualStrings("Native binary dependency (sharp)", demo.compat.issues[1].title);

    const win = try pi.checkCompat(aa, "npm:win-only@1.0.0", "", &.{});
    try std.testing.expectEqualStrings("incompatible", win.compat.level);
    try std.testing.expect(win.compat.hard_blocked);
    try std.testing.expectEqualStrings("os_mismatch", win.compat.issues[0].code);
    try std.testing.expectEqualStrings("Package declares os=[win32], which excludes your current platform (linux).", win.compat.issues[0].detail);

    const bridge = try pi.checkCompat(aa, "npm:claude-bridge", "", &.{});
    try std.testing.expect(bridge.compat.hard_blocked);
    try std.testing.expectEqualStrings("anthropic_disallowed", bridge.compat.issues[0].code);

    try std.testing.expectError(error.NotFound, pi.checkCompat(aa, "npm:missing-pkg", "", &.{}));
    try std.testing.expectError(error.InvalidParams, pi.checkCompat(aa, "--evil", "", &.{}));
}

test "pi.checkCompat inspects a local extension directory" {
    const a = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "local-ext/extensions");
    try tmp.dir.writeFile(io, .{ .sub_path = "local-ext/package.json", .data = "{\"name\":\"local-ext\",\"version\":\"0.1.0\",\"keywords\":[\"pi-package\"],\"pi\":{\"extensions\":[\"extensions\"]}}" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "local-ext/extensions/index.ts",
        .data = "export default function (pi) {\n  pi.registerTool({ name: \"t\" });\n  pi.on(\"tool_call\", () => {});\n  ctx.ui.setStatus(\"x\");\n}\n",
    });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    const path = try std.fs.path.join(aa, &.{ root, "local-ext" });

    const installed = [_]ext.ManagedPlugin{.{ .id = "local-ext", .name = "local-ext", .version = "0.1.0", .path = path }};
    const res = try pi.checkCompat(aa, path, "", &installed);
    try std.testing.expectEqualStrings("local-ext", res.name);
    try std.testing.expect(res.already_installed);
    try std.testing.expectEqualStrings("partial", res.compat.level);
    try std.testing.expectEqualSlices([]const u8, &.{ "extensions", "tools", "hooks" }, res.compat.capabilities);
    try std.testing.expectEqualStrings("tui_chrome_ignored", res.compat.issues[0].code);

    // An extension that registers an Anthropic provider is blocked.
    try tmp.dir.writeFile(io, .{ .sub_path = "local-ext/extensions/index.ts", .data = "pi.registerProvider( 'anthropic-max', {});\n" });
    const blocked = (try pi.analyzeLocal(aa, path)).?;
    try std.testing.expect(blocked.hard_blocked);
    try std.testing.expectEqualStrings("incompatible", blocked.level);
}

test "pi source helpers parse npm and git sources" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    try std.testing.expectEqualStrings("@scope/pkg", pi.npmPackageName("npm:@scope/pkg@1.0.0"));
    try std.testing.expectEqualStrings("pkg", pi.npmPackageName("npm:pkg@2"));
    try std.testing.expectEqualStrings("", pi.npmPackageName("git:github.com/a/b"));
    const g = (try pi.gitHostPath(aa, "git@github.com:user/repo.git")).?;
    try std.testing.expectEqualStrings("github.com", g.host);
    try std.testing.expectEqualStrings("user/repo", g.repo);
    try std.testing.expectEqualStrings("git:github.com/user/repo", try pi.sourceKey(aa, "https://GitHub.com/User/Repo@v1"));
    try std.testing.expectEqualStrings("npm:@scope/pkg", try pi.sourceKey(aa, "npm:@Scope/Pkg@1"));
    try std.testing.expectEqualStrings("https://github.com/a/b", try pi.cleanExternalRepoUrl(aa, "git+ssh://git@github.com/a/b.git"));
    try std.testing.expectEqualStrings("https://github.com/a/b", try pi.cleanExternalRepoUrl(aa, "github:a/b"));
    try std.testing.expectEqualStrings("", try pi.cleanExternalRepoUrl(aa, "not a url"));
}

test "pi.install and pi.update run the Pi CLI inside the private store" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const fake = try FakeRegistry.start(a);
    defer fake.stop(a);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeExecutable(tmp.dir, "pi", fake_pi_script);
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    const data_dir = try std.fs.path.join(aa, &.{ root, "data" });
    const opts: pi.InstallOptions = .{ .data_dir = data_dir, .pi_exe = try std.fs.path.join(aa, &.{ root, "pi" }) };

    const pl = try pi.install(aa, opts, "demo-ext", &.{});
    try std.testing.expectEqualStrings("demo-ext", pl.id);
    try std.testing.expectEqualStrings("1.2.0", pl.version);
    try std.testing.expectEqualStrings("npm:demo-ext", pl.source);
    try std.testing.expectEqualStrings("pi", pl.format);
    try std.testing.expectEqualSlices([]const u8, &.{"pi"}, pl.runtimes);
    const store = try pi.storeDir(aa, data_dir);
    try std.testing.expect(std.mem.startsWith(u8, pl.path, store));

    const found = (try pi.findManaged(aa, &.{pl}, "npm:demo-ext")).?;
    const next = try pi.update(aa, opts, found);
    try std.testing.expectEqualStrings("1.3.0", next.version);

    // The compatibility guard stops a blocked package before `pi install` runs.
    try std.testing.expectError(error.PiPluginIncompatible, pi.install(aa, opts, "npm:claude-bridge", &.{}));
    const log = try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(aa, &.{ store, "calls.log" }), aa, .limited(4096));
    try std.testing.expectEqualStrings("install npm:demo-ext\nupdate npm:demo-ext\n", log);

    // Without a Pi CLI only local sources install.
    try std.testing.expectError(error.PiExecutableNotFound, pi.install(aa, .{ .data_dir = data_dir }, "npm:demo-ext", &.{}));
}
