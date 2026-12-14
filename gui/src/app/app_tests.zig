const std = @import("std");
const builtin = @import("builtin");
const ipc = @import("ipc_client.zig");
const p = @import("protocol.zig");
const prefs = @import("prefs.zig");
const i18n = @import("i18n.zig");
const store = @import("store.zig");
const t = std.testing;
const a = t.allocator;
const io = t.io;

test "Go endpoint digest vectors include case and slash semantics" {
    const sid = "S-1-5-21-123-456-789-1001";
    const path = try ipc.pipePathForSid(a, sid, "C:\\Users\\Sam\\Dev");
    defer a.free(path);
    try t.expectEqualStrings("\\\\.\\pipe\\kephal-f1f972a55f0da0e3cbcfbac988fc", path);
    const wide = try ipc.pipePathForSid(a, sid, "C:\\工作\\İΣ");
    defer a.free(wide);
    try t.expectEqualStrings("\\\\.\\pipe\\kephal-369e21407ba09576b34ddb4a73d6", wide);
    const socket = try ipc.socketPath(a, 501, "/home/Sam/Dev");
    defer a.free(socket);
    try t.expectEqualStrings("/tmp/kephal-501/6fb05134a09e47cd0486c628fe67.sock", socket);
}

test "framing preserves raw UTF-8 JSON and validates correlation" {
    const f = ipc.framing;
    const req: f.Request = .{ .request_id = "id", .command_id = "stable-id", .method = "history", .params = .{ .bytes = "{\"Text\":\"行\\n\\\"\",\"large\":18446744073709551615}" }, .timeout_ms = 2500 };
    const encoded = try std.json.Stringify.valueAlloc(a, req, .{});
    defer a.free(encoded);
    const framed = try f.frame(a, encoded);
    defer a.free(framed);
    try t.expectEqual(encoded.len, try f.payloadSize(framed[0..4]));
    try t.expectEqual(@as(u8, 0), framed[0]);
    try t.expectEqual(@as(u8, @intCast(encoded.len)), framed[3]);
    const decoded = try p.parse(f.Request, a, framed[4..]);
    defer decoded.deinit();
    try t.expectEqualStrings(req.params.bytes, decoded.value.params.bytes);
    try t.expectError(error.InvalidFrameSize, f.payloadSize(&.{ 0, 0, 0, 0 }));
    try t.expectError(error.InvalidFrameSize, f.payloadSize(&.{ 16, 0, 0, 1 }));
    try t.expectError(error.ProtocolVersion, f.decodeResponse(a, "{\"request_id\":\"id\",\"version\":2}", "id"));
    try t.expectError(error.RequestIdMismatch, f.decodeResponse(a, "{\"version\":1,\"request_id\":\"other\"}", "id"));
    const failure = try f.decodeResponse(a, "{\"request_id\":\"id\",\"version\":1,\"error\":{\"code\":\"conflict\",\"message\":\"busy\"}}", "id");
    defer failure.deinit();
    try t.expectEqualStrings("conflict", failure.response.value.@"error".?.code);
    try t.expectError(error.RemoteError, failure.decode(bool, a));
}

test "typed protocol ignores additions at every level and accepts Go nil slices" {
    const snap = try p.parse(p.Snapshot, a,
        \\{"Future":[1,2],"Projects":[{"ID":"p","Icon":{"color":"blue","custom":true},"future":9}],"Threads":null,"Timeline":[{"Seq":7,"Text":"消息","new":{}}]}
    );
    defer snap.deinit();
    try t.expectEqualStrings("blue", snap.value.Projects.?[0].Icon.?.color);
    try t.expect(snap.value.Threads == null);
    try t.expectEqualStrings("消息", snap.value.Timeline.?[0].Text);
    const state = try p.parse(p.SettingsState, a,
        \\{"settings":{"runtimes":{"r":{"future":null}},"model_providers":[{"id":"p","extra":{}}]},"new":false}
    );
    defer state.deinit();
    try t.expect(state.value.settings.runtimes.?.map.contains("r"));
    try t.expectEqualStrings("p", state.value.settings.model_providers.?[0].id);
}

test "preferences round trip using atomic replacement and both client filenames" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    const parsed = try p.parse(prefs.Prefs, a,
        \\{"Theme":"mono","GlassTransparency":0,"WallpaperBlur":null,"Language":"zh_CN","PinnedAgents":["r"],"FavoriteModels":{"r/m":true},"ShowWorkspace":true,"CLIMode":true,"TerminalAppearance":{"CursorShape":2}}
    );
    defer parsed.deinit();
    try prefs.saveFile(a, io, tmp.dir, .prefs, parsed.value);
    var updated = parsed.value;
    updated.Theme = "dark";
    try prefs.save(a, io, path, updated);
    const loaded = try prefs.load(a, io, path);
    defer loaded.deinit();
    try t.expectEqualStrings("dark", loaded.value.Theme);
    try t.expectEqual(@as(?i32, 0), loaded.value.GlassTransparency);
    try t.expect(loaded.value.WallpaperBlur == null);
    try t.expect(loaded.value.FavoriteModels.?.map.get("r/m").?);
    try t.expectEqualStrings("r", loaded.value.PinnedAgents.?[0]);
    try t.expect(loaded.value.CLIMode and loaded.value.ShowWorkspace);
    try t.expectEqual(@as(i64, 2), loaded.value.TerminalAppearance.?.object.get("CursorShape").?.integer);
    try prefs.saveFile(a, io, tmp.dir, .go_layout, parsed.value);
    const go_layout = try prefs.load(a, io, path);
    defer go_layout.deinit();
    try t.expectEqualStrings("mono", go_layout.value.Theme);
}

test "window bounds and DPI persist across cold-start layout.json reloads" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);

    var initial = prefs.Prefs{
        .WindowWidth = 3546,
        .WindowHeight = 2298,
        .WindowX = -3718,
        .WindowY = 186,
        .WindowDPI = 192,
        .WindowMaximized = true,
        .WindowCustomSize = true,
    };
    try prefs.save(a, io, path, initial);
    const loaded = try prefs.load(a, io, path);
    defer loaded.deinit();
    try t.expectEqual(@as(i32, 3546), loaded.value.WindowWidth);
    try t.expectEqual(@as(i32, 2298), loaded.value.WindowHeight);
    try t.expectEqual(@as(?i32, -3718), loaded.value.WindowX);
    try t.expectEqual(@as(?i32, 186), loaded.value.WindowY);
    try t.expectEqual(@as(?i32, 192), loaded.value.WindowDPI);
    try t.expect(loaded.value.WindowMaximized);
    try t.expect(loaded.value.WindowCustomSize);

    // Legacy layout without WindowDPI still loads cleanly with WindowDPI == null.
    initial.WindowDPI = null;
    try tmp.dir.writeFile(io, .{ .sub_path = "layout.json", .data = "{\"WindowWidth\":2400,\"WindowHeight\":1600,\"WindowX\":0,\"WindowY\":120,\"WindowCustomSize\":true}" });
    const legacy = try prefs.load(a, io, path);
    defer legacy.deinit();
    try t.expectEqual(@as(i32, 2400), legacy.value.WindowWidth);
    try t.expectEqual(@as(i32, 1600), legacy.value.WindowHeight);
    try t.expectEqual(@as(?i32, 0), legacy.value.WindowX);
    try t.expectEqual(@as(?i32, 120), legacy.value.WindowY);
    try t.expectEqual(@as(?i32, null), legacy.value.WindowDPI);
}

test "every localization key has both translations" {
    for (std.enums.values(i18n.Key)) |key| {
        const en = i18n.tr(.en, key);
        const zh = i18n.tr(.zh_CN, key);
        try t.expect(en.len > 0 and zh.len > 0 and !std.mem.eql(u8, en, zh));
        try t.expect(std.unicode.utf8ValidateSlice(zh));
    }
}

test "canonical runtime IDs accept wire IDs, display names and aliases" {
    inline for (.{ .{ "agy", "AGY", "Antigravity", "Gemini" }, .{ "claude", "Claude Code", "CLAUDE" }, .{ "codex", "Codex", "OpenAI" }, .{ "dim", "DIMAGENT", " Dim " }, .{ "pi", "Pi", "Pi Coding Agent" } }) |names| {
        inline for (names) |name| try t.expectEqualStrings(names[0], p.canonicalRuntimeId(name));
    }
    try t.expectEqualStrings("", p.canonicalRuntimeId("my-provider"));
}

test "message font size defaults, bounds and custom values survive layout save and reload" {
    try t.expectEqual(14, (prefs.Prefs{}).chatFontSize());
    try t.expectEqual(14, (prefs.Prefs{ .ChatFontSize = -1 }).chatFontSize());
    try t.expectEqual(8, (prefs.Prefs{ .ChatFontSize = 2 }).chatFontSize());
    try t.expectEqual(48, (prefs.Prefs{ .ChatFontSize = 1000 }).chatFontSize());
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]i32{ 8, 11, 15, 21, 29, 48 }) |size| {
        try prefs.saveFile(a, io, tmp.dir, .go_layout, .{ .ChatFontSize = size });
        var loaded = try prefs.loadFile(a, io, tmp.dir, .go_layout);
        defer loaded.deinit();
        try t.expectEqual(size, loaded.value.chatFontSize());
    }
}

test "terminal edits round trip the Go layout and retain untouched JSON members" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const initial =
        \\{"FutureLayout":{"revision":7},"TerminalAppearance":{"FontFamily":"Mono","FontSize":18,"CursorShape":2,"BackgroundTransparency":{ "Set": true, "Value": 81 },"ANSI":[{"R":17}],"CursorOpacity":{"Set":true,"Value":0},"future":{"mode":2}}}
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "layout.json", .data = initial });
    var loaded = try prefs.loadFile(a, io, tmp.dir, .go_layout);
    defer loaded.deinit();
    var style = loaded.value.terminalStyle();
    try t.expectEqualStrings("Mono", style.font);
    try t.expectEqualStrings("bar", style.cursor);
    try t.expectEqual(18, style.size);
    style.size = 16;
    try loaded.value.setTerminalStyle(loaded.arena.allocator(), style);
    try prefs.saveFile(a, io, tmp.dir, .go_layout, loaded.value);
    const bytes = try tmp.dir.readFileAlloc(io, "layout.json", a, .limited(8192));
    defer a.free(bytes);
    inline for (.{ "\"FontSize\":16", "\"BackgroundTransparency\":{ \"Set\": true, \"Value\": 81 }", "\"ANSI\":[{\"R\":17}]", "\"CursorOpacity\":{\"Set\":true,\"Value\":0}", "\"future\":{\"mode\":2}", "\"CursorShape\":2", "\"FutureLayout\":{\"revision\":7}" }) |piece| {
        try t.expect(std.mem.indexOf(u8, bytes, piece) != null);
    }
    try t.expectEqual(14, loaded.value.chatFontSize());
}

test "worktree path comparisons keep platform case and separator rules" {
    try t.expect(store.sameWorkspacePath("/repo/", "/repo"));
    try t.expect(!store.sameWorkspacePath("", "/"));
    try t.expect(!store.sameWorkspacePath("/repo", "/repo-other"));
    try t.expectEqual(builtin.os.tag == .windows, store.sameWorkspacePath("D:\\Code\\Akivili\\", "d:/code/Akivili"));
    try t.expectEqual(builtin.os.tag == .windows, store.sameWorkspacePath("/Repo", "/repo"));
}

test "store merges delta entries, filters active runs and ignores stale selection" {
    var state = try store.AppStore.init(a, "release:30:200");
    defer state.deinit();
    try state.select("p", "t");
    try state.applySnapshot(try p.parse(p.Snapshot, a,
        \\{"CutoffSeq":3,"Timeline":[{"ID":"a","Seq":1,"Text":"old"},{"ID":"b","Seq":2,"Text":"keep"}],"Runs":[{"ID":"live","State":"running"},{"State":"completed"}]}
    ), "t");
    try t.expectEqual(@as(usize, 1), state.active_runs.len);
    state.applyEvent(.{ .seq = 4, .kind = "TextDelta", .thread_id = "t" });
    const dirty = state.dirty_chat;
    state.applyEvent(.{ .seq = 4, .kind = "TextDelta", .thread_id = "t" });
    try t.expectEqual(dirty, state.dirty_chat);
    try state.applySnapshot(try p.parse(p.Snapshot, a,
        \\{"CutoffSeq":4,"TimelineDelta":true,"Timeline":[{"ID":"a","Seq":1,"Text":"updated"},{"ID":"c","Seq":3,"Text":"new"}]}
    ), "t");
    try t.expectEqual(@as(usize, 3), state.timeline.len);
    try t.expectEqualStrings("updated", state.timeline[0].Text);
    try t.expectEqualStrings("keep", state.timeline[1].Text);
    try t.expectEqualStrings("new", state.timeline[2].Text);
    try state.select("p", "other");
    try state.applySnapshot(try p.parse(p.Snapshot, a, "{\"CutoffSeq\":5,\"Timeline\":[{\"Text\":\"stale\"}]}"), "t");
    try t.expectEqual(@as(usize, 0), state.timeline.len);
    try t.expect(store.isOlderBuild("release:29:100", "release:30:200"));
    try t.expect(!store.isOlderBuild("release:40:300", "release:30:200"));
    try t.expect(!store.isOlderBuild("", "release:unknown"));
}

test "typed RPC helpers compile for every method" {
    std.testing.refAllDecls(ipc.Client);
    std.testing.refAllDecls(ipc.AsyncWorker);
    std.testing.refAllDecls(store.AppStore);
    _ = &ipc.ensureDaemon;
    _ = &ipc.resolveDefaultDataDir;
}

test "data directory follows channel, home and explicit override" {
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const cwd = try std.process.currentPathAlloc(io, a);
    defer a.free(cwd);
    const home_var = if (builtin.os.tag == .windows) "USERPROFILE" else "HOME";
    try env.put(home_var, cwd);
    const daemon = @import("daemon.zig");
    const suffix = comptime builtin.target.exeFileExt();
    try t.expect(daemon.devChannel(env, "kephal-gui-dev" ++ suffix));
    try t.expect(!daemon.devChannel(env, "kephal-gui" ++ suffix));
    const resolve = daemon.resolveDataDir;
    const release = try resolve(a, io, env);
    defer a.free(release);
    try t.expectEqualStrings(".kephal", std.fs.path.basename(release));
    try env.put("KEPHAL_DEV", " yes ");
    const dev = try resolve(a, io, env);
    defer a.free(dev);
    try t.expectEqualStrings(".kephal-dev", std.fs.path.basename(dev));
    try env.put("KEPHAL_DATA_DIR", "override");
    const explicit = try resolve(a, io, env);
    defer a.free(explicit);
    try t.expect(std.fs.path.isAbsolute(explicit));
    try t.expectEqualStrings("override", std.fs.path.basename(explicit));
}

const WakeCounter = std.atomic.Value(u32);
fn wake(context: ?*anyopaque) void {
    const count: *WakeCounter = @ptrCast(@alignCast(context.?));
    _ = count.fetchAdd(1, .release);
}

fn resolveTestDaemonExe() ?[]const u8 {
    if (std.c.getenv("KEPHAL_TEST_DAEMON_EXE")) |env| {
        const s = std.mem.span(env);
        if (s.len > 0) return s;
    }
    return null;
}

fn liveFixture(tmp: *t.TmpDir) !void {
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);
    const dst_name = if (builtin.os.tag == .windows) "ipc-fixture.exe" else "ipc-fixture";
    const exe = try std.fs.path.join(a, &.{ base, dst_name });
    defer a.free(exe);
    const prebuilt = resolveTestDaemonExe() orelse if (builtin.os.tag == .windows) "../bin/kephal.exe" else "../bin/kephal";
    std.Io.Dir.cwd().copyFile(prebuilt, tmp.dir, dst_name, io, .{}) catch |err| {
        std.debug.print("\nDaemon fixture {s} is missing ({s}). Run make build-daemon or set KEPHAL_TEST_DAEMON_EXE.\n", .{ prebuilt, @errorName(err) });
        return error.DaemonBinaryNotFound;
    };
    const dir = try std.fs.path.join(a, &.{ base, "daemon data İΣ" });
    defer a.free(dir);
    const home_dir = try std.fs.path.join(a, &.{ base, "home" });
    defer a.free(home_dir);
    try tmp.dir.createDirPath(io, "home");
    try tmp.dir.createDirPath(io, "project");
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    if (builtin.os.tag == .windows) {
        var parent = try t.environ.createMap(a);
        defer parent.deinit();
        for ([_][]const u8{ "SystemRoot", "WINDIR", "ComSpec", "PATHEXT" }) |key|
            if (parent.get(key)) |v| try env.put(key, v);
        const system_dir = try std.fs.path.join(a, &.{ env.get("SystemRoot") orelse return error.NoSystemRoot, "System32" });
        defer a.free(system_dir);
        try env.put("PATH", system_dir);
    } else try env.put("PATH", "/usr/bin:/bin");
    for ([_][]const u8{ "HOME", "USERPROFILE", "LOCALAPPDATA", "APPDATA", "XDG_CONFIG_HOME", "XDG_CACHE_HOME", "XDG_DATA_HOME", "TMP", "TEMP", "TMPDIR" }) |key|
        try env.put(key, home_dir);
    try env.put("KEPHAL_DATA_DIR", dir);
    try env.put("GIT_CEILING_DIRECTORIES", base);
    var child = try @import("daemon.zig").spawn(a, io, exe, dir, &env, .{ .path = base });
    // On an assertion failure only this test-owned process handle is terminated.
    defer child.kill(io);
    const client: ipc.Client = .{ .io = io, .data_dir = dir };
    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 15000;
    while (true) {
        if (client.typed(p.ConnectInfo, a, "ping", "", null, 500)) |pong| {
            defer pong.deinit();
            try t.expectEqualStrings("kephal", pong.value.Backend);
            try t.expect(pong.value.Version.len != 0);
            try t.expect(std.ascii.eqlIgnoreCase(std.fs.path.basename(exe), std.fs.path.basename(pong.value.ExePath)));
            break;
        } else |err| {
            if (std.Io.Clock.awake.now(io).toMilliseconds() >= deadline) {
                const diag = try tmp.dir.readFileAlloc(io, "daemon data İΣ/logs/daemon.log", a, .limited(256 << 10));
                defer a.free(diag);
                std.debug.print("\nfixture ping failed: {t}\n{s}\n", .{ err, diag });
                return err;
            }
            try io.sleep(.fromMilliseconds(50), .awake);
        }
    }
    const pong = try client.ping(a);
    defer pong.deinit();
    try t.expect(pong.value.BuildID.len != 0);
    const snap = try client.snapshot(a, .{});
    defer snap.deinit();
    const settings = try client.settingsGet(a);
    defer settings.deinit();
    try t.expectEqualStrings(dir, settings.value.data_dir);
    // A fresh data dir has no saved runtimes; every GUI reader treats null as
    // the default RuntimeConfig. A saved runtime must round trip.
    try t.expect(settings.value.settings.runtimes == null);
    const saved_settings = try client.typed(p.SettingsState, a, "settings.save", "fixture-settings-save", .{ .runtimes = .{ .codex = .{ .model = "fixture-model" } } }, 10000);
    defer saved_settings.deinit();
    const reread = try client.settingsGet(a);
    defer reread.deinit();
    for ([_]p.SettingsState{ saved_settings.value, reread.value }) |state| {
        const rts = state.settings.runtimes orelse return error.MissingRuntimes;
        const codex = rts.map.get("codex") orelse return error.MissingRuntimes;
        try t.expectEqualStrings("fixture-model", codex.model);
    }
    const storage = try client.storageStats(a);
    defer storage.deinit();
    try t.expect(storage.value.store.db_bytes > 0);
    const idle = try client.events(a, .{ .After = snap.value.CutoffSeq, .WaitMillis = 10 });
    defer idle.deinit();
    try t.expectError(error.Timeout, client.call(a, "events", "", "{\"After\":9007199254740991,\"WaitMillis\":3500}", 50));
    try ipc.ensureDaemon(a, exe, dir);

    {
        var wake_count: WakeCounter = .init(0);
        const w = try ipc.AsyncWorker.create(a, client, snap.value.CutoffSeq, wake, &wake_count);
        defer w.destroy();
        var state = try store.AppStore.init(a, pong.value.BuildID);
        defer state.deinit();
        // project.import runs git subprocesses under actor_mu (10s budget), so give
        // the concurrent storage.stats query the same headroom on slower CI runners.
        _ = try w.submit("storage.stats", "", "null", 10000);
        const project_path = try std.fs.path.join(a, &.{ base, "project" });
        defer a.free(project_path);
        const project = try client.typed(p.Project, a, "project.import", "fixture-project-import", .{ .Path = project_path }, 10000);
        defer project.deinit();
        try t.expect(project.value.ID.len > 0);
        const evs = try client.events(a, .{ .After = snap.value.CutoffSeq, .WaitMillis = 100 });
        defer evs.deinit();
        const events = evs.value orelse return error.MissingEvents;
        try t.expect(events.len > 0);
        const last_seq = events[events.len - 1].seq;
        try t.expect(last_seq > snap.value.CutoffSeq);
        const until = std.Io.Clock.awake.now(io).toMilliseconds() + 10000;
        while (true) {
            _ = try state.drainAsyncResults(w);
            if (state.storage != null and state.settings != null and state.daemon != null and
                state.snapshot != null and state.snapshot.?.value.CutoffSeq >= last_seq and state.event_cursor >= last_seq) break;
            if (std.Io.Clock.awake.now(io).toMilliseconds() >= until) {
                std.debug.print("\nstore refresh timed out: storage={} settings={} daemon={} snapshot={d} cursor={d} target={d} error={any}\n", .{
                    state.storage != null,                             state.settings != null, state.daemon != null,
                    if (state.snapshot) |s| s.value.CutoffSeq else -1, state.event_cursor,     last_seq,
                    state.last_error,
                });
                return error.StoreRefreshTimeout;
            }
            try io.sleep(.fromMilliseconds(10), .awake);
        }
        try t.expect(state.connected and !state.outdated_version);
        try t.expect(wake_count.load(.acquire) > 0);
        const projects = state.snapshot.?.value.Projects orelse return error.MissingProject;
        try t.expectEqualStrings(project.value.ID, projects[0].ID);
        const params: p.CreateParams = .{ .ProjectID = project.value.ID, .Title = "Fixture session" };
        const command = "fixture-thread-create";
        const thread = try client.threadCreate(a, command, params);
        defer thread.deinit();
        const retry = try client.threadCreate(a, command, params);
        defer retry.deinit();
        try t.expectEqualStrings(thread.value.ID, retry.value.ID);
        // The daemon derives this ID with domain.Digest and returns it on the wire.
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash("worktree/" ++ command, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        try t.expectEqualStrings(hex[0..24], thread.value.ID);
        try state.select(project.value.ID, thread.value.ID);
        const select_until = std.Io.Clock.awake.now(io).toMilliseconds() + 8000;
        while (state.timeline_cutoff == 0) {
            _ = try state.drainAsyncResults(w);
            if (std.Io.Clock.awake.now(io).toMilliseconds() >= select_until) return error.SelectionRefreshTimeout;
            try io.sleep(.fromMilliseconds(10), .awake);
        }
        const saved = try client.draftSave(a, "fixture-save-draft", .{ .ThreadID = thread.value.ID, .Text = "draft from IPC" });
        defer saved.deinit();
        try t.expectEqualStrings("draft from IPC", saved.value.Draft);
        const draft_until = std.Io.Clock.awake.now(io).toMilliseconds() + 8000;
        while (true) {
            _ = try state.drainAsyncResults(w);
            const threads = state.snapshot.?.value.Threads orelse &.{};
            if (threads.len == 1 and std.mem.eql(u8, threads[0].Draft, "draft from IPC")) break;
            if (std.Io.Clock.awake.now(io).toMilliseconds() >= draft_until) return error.DraftRefreshTimeout;
            try io.sleep(.fromMilliseconds(10), .awake);
        }
        try t.expect(state.snapshot.?.value.TimelineDelta);
    }
    // A detached reader blocked on an incomplete frame must not keep shutdown
    // alive or outlive the daemon's client table.
    var partial = try @import("shared").transport.Conn.dial(a, dir);
    defer partial.close(a);
    try partial.writeAll("x");
    const shutdown = try client.shutdown(a);
    defer shutdown.deinit();
    try t.expect(shutdown.value);
    const term = try child.wait(io);
    if (!term.success()) std.debug.print("\nfixture daemon ended with {any}\n", .{term});
    try t.expect(term.success());
    if (client.call(a, "ping", "", "null", 100)) |unexpected| {
        unexpected.deinit();
        return error.EndpointStillOnline;
    } else |_| {}
}

test "live Go daemon IPC and background store over the native transport" {
    var tmp = t.tmpDir(.{});
    const root = tmp.dir.realPathFileAlloc(io, ".", a) catch |err| {
        tmp.cleanup();
        return err;
    };
    defer a.free(root);
    {
        defer tmp.cleanup();
        try liveFixture(&tmp);
    }
    try t.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, root, .{}));
}
