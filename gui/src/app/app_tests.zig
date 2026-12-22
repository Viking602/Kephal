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
    std.testing.refAllDecls(@import("v2_conn.zig").PersistentConn);
    std.testing.refAllDecls(store.AppStore);
    _ = &ipc.ensureDaemon;
    _ = &ipc.resolveDefaultDataDir;
}

test "persistent IPC v2 connection reuses pipe across calls, handles RawSegments and V2Error, and reconnects safely" {
    const shared = @import("shared");
    const v2_conn = @import("v2_conn.zig");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);

    var listener = try shared.transport.Listener.bind(a, dir);
    defer listener.close();

    const ServerState = struct {
        listener: *shared.transport.Listener,
        alloc: std.mem.Allocator,
        accepts: std.atomic.Value(u32) = .init(0),
        requests: std.atomic.Value(u32) = .init(0),
        stop: std.atomic.Value(bool) = .init(false),

        fn run(s: *@This()) void {
            while (!s.stop.load(.acquire)) {
                var conn = s.listener.accept() catch break;
                const accept_idx = s.accepts.fetchAdd(1, .acq_rel) + 1;
                defer conn.close(s.alloc);
                const sniff = conn.sniffPrefix() catch continue;
                if (sniff.version != .v2) continue;
                var first_prefix: ?[4]u8 = sniff.first4;
                while (!s.stop.load(.acquire)) {
                    const msg = conn.readV2FrameWithPrefix(s.alloc, first_prefix) catch break;
                    first_prefix = null;
                    if (msg.header.kind != .req) continue;
                    const req = shared.frame.V2Request.decode(msg.body) catch break;
                    _ = s.requests.fetchAdd(1, .acq_rel);
                    if (std.mem.eql(u8, req.method, "ping")) {
                        conn.writeV2Frame(s.alloc, .{
                            .kind = .res_ok,
                            .codec = .json,
                            .stream_id = msg.header.stream_id,
                            .body_len = 0,
                        }, "{\"Backend\":\"kephal\",\"BuildID\":\"test:1:1\"}") catch break;
                    } else if (std.mem.eql(u8, req.method, "snapshot")) {
                        var enc: shared.frame.RawSegmentsEncoder = .{};
                        defer enc.deinit(s.alloc);
                        enc.begin(s.alloc, 42, 3) catch break;
                        enc.addSegment(s.alloc, .{ .domain = .projects, .rev = 9, .bytes = "[{\"ID\":\"p1\"}]" }) catch break;
                        const segs = enc.finish();
                        conn.writeV2Frame(s.alloc, .{
                            .kind = .res_ok,
                            .codec = .raw_segments,
                            .stream_id = msg.header.stream_id,
                            .body_len = 0,
                        }, segs) catch break;
                    } else if (std.mem.eql(u8, req.method, "fail_me")) {
                        const eb = (shared.frame.V2Error{ .code = "bad_req", .message = "Boom", .detail = "extra detail" }).encodeAlloc(s.alloc) catch break;
                        defer s.alloc.free(eb);
                        conn.writeV2Frame(s.alloc, .{
                            .kind = .res_err,
                            .codec = .raw_bytes,
                            .stream_id = msg.header.stream_id,
                            .body_len = 0,
                        }, eb) catch break;
                    } else if (std.mem.eql(u8, req.method, "drop_once")) {
                        // Simulate idle pipe disconnect on first accept; succeed on reconnect.
                        if (accept_idx == 1) break;
                        conn.writeV2Frame(s.alloc, .{
                            .kind = .res_ok,
                            .codec = .json,
                            .stream_id = msg.header.stream_id,
                            .body_len = 0,
                        }, "{\"Backend\":\"kephal\"}") catch break;
                    }
                }
            }
        }
    };

    var srv: ServerState = .{ .listener = &listener, .alloc = a };
    const th = try std.Thread.spawn(.{}, ServerState.run, .{&srv});
    defer {
        srv.stop.store(true, .release);
        // The client may disconnect before the stop flag is set. POSIX
        // close on another thread need not wake a blocking accept.
        if (shared.transport.Conn.dial(a, dir)) |wake| {
            var peer = wake;
            peer.close(a);
        } else |_| {}
        th.join();
    }

    var stop = try ipc.Stop.init();
    defer stop.deinit();
    var conn = v2_conn.PersistentConn.init(a, io, dir, &stop);
    defer conn.deinit();

    // 1) Multiple RPCs share ONE persistent connection (accepts == 1).
    const r1 = try conn.call(a, "ping", "", "null", 5000);
    defer r1.deinit();
    try t.expectEqual(shared.frame.Codec.json, r1.codec);
    const ci = try r1.decode(p.ConnectInfo, a);
    defer ci.deinit();
    try t.expectEqualStrings("kephal", ci.value.Backend);

    const r2 = try conn.call(a, "snapshot", "", "{\"ThreadID\":\"\",\"KnownRevs\":[0,0,0,0,0,0]}", 5000);
    defer r2.deinit();
    try t.expectEqual(shared.frame.Codec.raw_segments, r2.codec);
    const delta = try @import("worker.zig").decodeRawSegments(a, r2.response.value.result.bytes);
    defer delta.deinit();
    try t.expectEqual(@as(i64, 42), delta.cutoff_seq);
    try t.expectEqual(@as(u64, 9), delta.projects_rev.?);
    try t.expectEqualStrings("p1", delta.projects.?.value.?[0].ID);

    const r3 = try conn.call(a, "fail_me", "", "null", 5000);
    defer r3.deinit();
    try t.expectEqualStrings("bad_req", r3.response.value.@"error".?.code);
    try t.expectEqualStrings("Boom", r3.response.value.@"error".?.message);
    try t.expectEqualStrings("extra detail", r3.response.value.@"error".?.detail);
    try t.expectEqual(@as(u32, 1), srv.accepts.load(.acquire));

    // 2) Command-ID-deduplicated RPC auto-reconnects seamlessly if server dropped the idle pipe.
    const r4 = try conn.call(a, "drop_once", "cmd-idempotent-1", "null", 5000);
    defer r4.deinit();
    try t.expectEqual(@as(u32, 2), srv.accepts.load(.acquire));
    try t.expectEqual(@as(u32, 5), srv.requests.load(.acquire));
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
