//! GUI browser RPCs through the real dispatch entry (Daemon.dispatchRpc), with a fake
//! engine on the control channel (one end of a socketpair; CEF is not needed). The fake
//! records each line that the daemon sends, answers "cdp_call", and sends engine events.
const std = @import("std");
const builtin = @import("builtin");
const actor = @import("../actor.zig");
const Daemon = actor.Daemon;
const Subsystems = @import("../router.zig").Subsystems;
const BrowserManager = @import("../../browser/browser.zig").BrowserManager;
const Allocator = std.mem.Allocator;

extern "c" fn socketpair(domain: c_int, kind: c_int, protocol: c_int, sv: *[2]c_int) c_int;

const wait_ms: u32 = 5000;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn sleepMs(ms: i64) void {
    io().sleep(.fromMilliseconds(ms), .awake) catch {};
}

const FakeEngine = struct {
    a: Allocator,
    fd: c_int,
    mu: std.Io.Mutex = .init,
    lines: std.ArrayList([]u8) = .empty,
    /// The "result" of each CDP reply; null sends a CDP error.
    cdp_result: ?[]const u8 = "{}",
    thread: ?std.Thread = null,

    fn start(a: Allocator, bm: *BrowserManager) !*FakeEngine {
        var sv: [2]c_int = undefined;
        if (socketpair(1, 1, 0, &sv) != 0) return error.SocketpairFailed; // AF_UNIX, SOCK_STREAM
        const fe = try a.create(FakeEngine);
        fe.* = .{ .a = a, .fd = sv[1] };
        fe.thread = try std.Thread.spawn(.{}, loop, .{fe});
        bm.attachEngineFd(sv[0]);
        return fe;
    }

    /// Call after the daemon side closed its end (Subsystems.deinit).
    fn stop(fe: *FakeEngine) void {
        _ = std.c.shutdown(fe.fd, 2);
        if (fe.thread) |th| th.join();
        _ = std.c.close(fe.fd);
        for (fe.lines.items) |l| fe.a.free(l);
        fe.lines.deinit(fe.a);
        fe.a.destroy(fe);
    }

    fn loop(fe: *FakeEngine) void {
        var acc: std.ArrayList(u8) = .empty;
        defer acc.deinit(fe.a);
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = std.c.read(fe.fd, &buf, buf.len);
            if (n <= 0) break;
            acc.appendSlice(fe.a, buf[0..@intCast(n)]) catch break;
            while (std.mem.indexOfScalar(u8, acc.items, '\n')) |nl| {
                const line = fe.a.dupe(u8, acc.items[0..nl]) catch return;
                const rem = acc.items.len - (nl + 1);
                std.mem.copyForwards(u8, acc.items[0..rem], acc.items[nl + 1 ..]);
                acc.shrinkRetainingCapacity(rem);
                if (std.mem.indexOf(u8, line, "\"type\":\"cdp_call\"") != null) fe.answerCdp(line);
                fe.mu.lockUncancelable(io());
                defer fe.mu.unlock(io());
                fe.lines.append(fe.a, line) catch fe.a.free(line);
            }
        }
    }

    fn answerCdp(fe: *FakeEngine, line: []const u8) void {
        const P = struct { tab_id: u64 = 0, request_id: u64 = 0 };
        const p = std.json.parseFromSlice(P, fe.a, line, .{ .ignore_unknown_fields = true }) catch return;
        defer p.deinit();
        const reply = if (fe.cdp_result) |r|
            std.fmt.allocPrint(fe.a, "{{\"type\":\"cdp_response\",\"tab_id\":{d},\"request_id\":{d},\"ok\":true,\"result\":{s}}}", .{ p.value.tab_id, p.value.request_id, r })
        else
            std.fmt.allocPrint(fe.a, "{{\"type\":\"cdp_response\",\"tab_id\":{d},\"request_id\":{d},\"ok\":false,\"result\":{{\"message\":\"denied\"}}}}", .{ p.value.tab_id, p.value.request_id });
        const r = reply catch return;
        defer fe.a.free(r);
        fe.send(r);
    }

    /// Send one engine event line to the daemon.
    fn send(fe: *FakeEngine, line: []const u8) void {
        _ = std.c.write(fe.fd, line.ptr, line.len);
        _ = std.c.write(fe.fd, "\n", 1);
    }

    fn countLines(fe: *FakeEngine, needles: []const []const u8) usize {
        fe.mu.lockUncancelable(io());
        defer fe.mu.unlock(io());
        var n: usize = 0;
        for (fe.lines.items) |l| {
            const all = for (needles) |nd| {
                if (std.mem.indexOf(u8, l, nd) == null) break false;
            } else true;
            if (all) n += 1;
        }
        return n;
    }

    /// Wait until the daemon sent a line that contains every needle.
    fn expectLine(fe: *FakeEngine, needles: []const []const u8) !void {
        var waited: u32 = 0;
        while (waited < wait_ms) : (waited += 5) {
            if (fe.countLines(needles) > 0) return;
            sleepMs(5);
        }
        for (needles) |nd| std.debug.print("fake engine: no line with {s}\n", .{nd});
        return error.TestExpectedLine;
    }
};

const Harness = struct {
    a: Allocator,
    d: *Daemon,
    subs: *Subsystems,

    fn init(a: Allocator, dir: []const u8) !Harness {
        const d = try Daemon.init(a, dir, "0.2.0-zig", "release:1:1", "/tmp/kephal-zig");
        errdefer d.deinit();
        const subs = try Subsystems.init(a, "0.2.0-zig", dir, "", &d.store);
        errdefer subs.deinit();
        subs.attach(d);
        const dl = try std.fs.path.join(a, &.{ dir, "dl" });
        defer a.free(dl);
        try subs.browser.setDownloadsDir(dl);
        return .{ .a = a, .d = d, .subs = subs };
    }

    fn deinit(h: *Harness) void {
        h.subs.deinit();
        h.d.deinit();
    }

    /// One RPC through the real dispatch entry. The caller frees the body.
    fn call(h: *Harness, method: []const u8, params: []const u8) ![]u8 {
        const res = try h.d.dispatchRpc(method, "", params, false);
        defer res.deinit(h.a);
        return h.a.dupe(u8, res.body);
    }

    fn expectCall(h: *Harness, method: []const u8, params: []const u8, needles: []const []const u8) !void {
        const body = try h.call(method, params);
        defer h.a.free(body);
        for (needles) |nd| if (std.mem.indexOf(u8, body, nd) == null) {
            std.debug.print("{s} reply has no {s}: {s}\n", .{ method, nd, body });
            return error.TestUnexpectedReply;
        };
    }

    /// Poll "method" until its reply contains (or, with "absent", lacks) "needle".
    fn waitReply(h: *Harness, method: []const u8, params: []const u8, needle: []const u8, absent: bool) !void {
        var waited: u32 = 0;
        while (waited < wait_ms) : (waited += 5) {
            const body = try h.call(method, params);
            defer h.a.free(body);
            if ((std.mem.indexOf(u8, body, needle) != null) != absent) return;
            sleepMs(5);
        }
        std.debug.print("{s}: wait for {s} (absent={}) timed out\n", .{ method, needle, absent });
        return error.TestWaitTimedOut;
    }
};

/// A fresh data folder under /tmp. The caller frees the path and deletes the tree.
fn tmpDataDir(a: Allocator) ![]u8 {
    var raw: [8]u8 = undefined;
    io().randomSecure(&raw) catch @memset(&raw, 0x5a);
    const hex = std.fmt.bytesToHex(raw, .lower);
    const dir = try std.fmt.allocPrint(a, "/tmp/kephal-browser-test-{s}", .{hex});
    try std.Io.Dir.cwd().createDirPath(io(), dir);
    return dir;
}

fn removeDataDir(a: Allocator, dir: []u8) void {
    std.Io.Dir.cwd().deleteTree(io(), dir) catch {};
    a.free(dir);
}

const status_t1 = "{\"thread_id\":\"t1\"}";

test "desktop file links reach the engine on open and navigate without granting file navigation to tools" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const dir = try tmpDataDir(a);
    defer removeDataDir(a, dir);
    var h = try Harness.init(a, dir);
    var fe: ?*FakeEngine = null;
    defer {
        h.deinit();
        if (fe) |f| f.stop();
    }
    fe = try FakeEngine.start(a, &h.subs.browser);
    const first = "file:///tmp/report%20%231/index.html#settings";
    const second = "file:///C:/reports/output.txt";
    try h.expectCall("browser.open", "{\"thread_id\":\"t1\",\"url\":\"" ++ first ++ "\"}", &.{ "\"tab_id\":1", first });
    try fe.?.expectLine(&.{ "\"type\":\"open_tab\"", first });
    try h.expectCall("browser.navigate", "{\"tab_id\":1,\"url\":\"" ++ second ++ "\"}", &.{second});
    try fe.?.expectLine(&.{ "\"type\":\"navigate\"", second });
    try std.testing.expectError(error.UrlBlockedByPolicy, h.call("browser.navigate", "{\"tab_id\":1,\"url\":\"file://server/share\"}"));
    for ([_][]const u8{ "browser_open", "browser_navigate" }) |name| {
        const params = try std.json.Stringify.valueAlloc(a, .{ .ThreadID = "t1", .name = name, .args = .{ .url = first, .tab_id = 1 } }, .{});
        defer a.free(params);
        try h.expectCall("browser.call_tool", params, &.{ "\"ok\":false", "URL_BLOCKED" });
    }
    try h.expectCall("browser.status", status_t1, &.{second});
}

test "browser GUI tab commands reach the engine and the replies reach the caller" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const dir = try tmpDataDir(a);
    defer removeDataDir(a, dir);
    var h = try Harness.init(a, dir);
    var fe: ?*FakeEngine = null;
    defer {
        h.deinit();
        if (fe) |f| f.stop();
    }
    fe = try FakeEngine.start(a, &h.subs.browser);
    const f = fe.?;
    try f.expectLine(&.{ "\"type\":\"hello\"", "\"role\":\"control\"" });

    try h.expectCall("browser.open", "{\"thread_id\":\"t1\",\"url\":\"https://example.com/a\"}", &.{"\"tab_id\":1"});
    try f.expectLine(&.{ "\"type\":\"open_tab\"", "\"tab_id\":1", "https://example.com/a" });

    // Zoom: one step in from 100%.
    try h.expectCall("browser.zoom", "{\"tab_id\":1,\"dir\":1}", &.{"\"zoom\":1.1"});
    try f.expectLine(&.{ "\"type\":\"set_zoom\"", "\"tab_id\":1", "\"factor\":1.1" });

    // Find: the query goes to the engine; the engine count comes back in the state.
    try h.expectCall("browser.find", "{\"tab_id\":1,\"query\":\"needle\",\"forward\":false,\"find_next\":true}", &.{"\"find_query\":\"needle\""});
    try f.expectLine(&.{ "\"type\":\"find\"", "\"query\":\"needle\"", "\"forward\":false", "\"find_next\":true" });
    f.send("{\"type\":\"find_result\",\"tab_id\":1,\"count\":3,\"active_match\":2,\"final_update\":true}");
    try h.waitReply("browser.status", status_t1, "\"find_count\":3,\"find_active\":2", false);
    try h.expectCall("browser.find", "{\"tab_id\":1,\"query\":\"\"}", &.{"\"tab_id\":1"});
    try f.expectLine(&.{ "\"type\":\"stop_find\"", "\"clear_selection\":true" });

    // Dialog: no answer without an open dialog; the answer goes to the engine.
    try std.testing.expectError(error.DialogNotPending, h.call("browser.dialog", "{\"tab_id\":1,\"id\":4,\"accept\":true}"));
    f.send("{\"type\":\"dialog_opened\",\"tab_id\":1,\"dialog\":{\"id\":4,\"kind\":\"prompt\",\"origin\":\"https://example.com\",\"message\":\"Name?\"}}");
    try h.waitReply("browser.status", status_t1, "\"pending_dialog\":{\"id\":4,\"kind\":\"prompt\"", false);
    try h.expectCall("browser.dialog", "{\"tab_id\":1,\"id\":4,\"accept\":true,\"text\":\"Ada\"}", &.{"\"pending_dialog\""});
    try f.expectLine(&.{ "\"type\":\"answer_dialog\"", "\"id\":4", "\"accept\":true", "\"text\":\"Ada\"" });
    f.send("{\"type\":\"dialog_closed\",\"tab_id\":1,\"id\":4}");
    try h.waitReply("browser.status", status_t1, "pending_dialog", true);

    // Page commands.
    try h.expectCall("browser.native_action", "{\"tab_id\":1,\"action\":\"dev_tools\"}", &.{"\"tab_id\":1"});
    try f.expectLine(&.{"{\"type\":\"dev_tools\",\"tab_id\":1,\"active\":false}"});
    try h.expectCall("browser.native_action", "{\"tab_id\":1,\"action\":\"set_muted\",\"muted\":true}", &.{"\"tab_id\":1"});
    try f.expectLine(&.{"{\"type\":\"set_muted\",\"tab_id\":1,\"active\":true}"});
    try h.expectCall("browser.native_action", "{\"tab_id\":1,\"action\":\"print\"}", &.{"\"tab_id\":1"});
    try f.expectLine(&.{"{\"type\":\"print\",\"tab_id\":1,\"active\":false}"});
    try std.testing.expectError(error.FullscreenNotActive, h.call("browser.native_action", "{\"tab_id\":1,\"action\":\"fullscreen\"}"));
    try std.testing.expectError(error.UnknownBrowserCommand, h.call("browser.native_action", "{\"tab_id\":1,\"action\":\"format_disk\"}"));
    try std.testing.expectError(error.TabNotFound, h.call("browser.zoom", "{\"tab_id\":99,\"dir\":1}"));

    // Save as PDF: Page.printToPDF through CDP, the file in the downloads folder.
    f.cdp_result = "{\"data\":\"JVBERi0xLjQKJWtlcGhhbCB0ZXN0Cg==\"}";
    const pdf_reply = try h.call("browser.save_pdf", "{\"tab_id\":1}");
    defer a.free(pdf_reply);
    try f.expectLine(&.{ "\"type\":\"cdp_call\"", "\"method\":\"Page.printToPDF\"" });
    const PdfReply = struct { path: []const u8 };
    const pr = try std.json.parseFromSlice(PdfReply, a, pdf_reply, .{});
    defer pr.deinit();
    try std.testing.expect(std.mem.endsWith(u8, pr.value.path, ".pdf"));
    const pdf = try std.Io.Dir.cwd().readFileAlloc(io(), pr.value.path, a, .limited(1 << 20));
    defer a.free(pdf);
    try std.testing.expectEqualStrings("%PDF-1.4\n%kephal test\n", pdf);
    try h.expectCall("browser.downloads", "{}", &.{ "\"state\":\"completed\"", "\"mime\":\"application/pdf\"" });
    f.cdp_result = "{\"data\":\"PGh0bWw+\"}";
    try std.testing.expectError(error.PrintToPdfFailed, h.call("browser.save_pdf", "{\"tab_id\":1}"));

    // Clear site data: Storage.clearDataForOrigin for the page origin only.
    f.cdp_result = "{}";
    try h.expectCall("browser.clear_site_data", "{\"tab_id\":1,\"origin\":\"https://example.com/a\",\"kind\":\"cookies\",\"cookies\":true,\"cache\":false}", &.{"\"ok\":true"});
    try f.expectLine(&.{ "\"method\":\"Storage.clearDataForOrigin\"", "\"origin\":\"https://example.com\"", "\"storageTypes\":\"cookies,local_storage,indexeddb,file_systems,websql\"" });
    try h.expectCall("browser.clear_site_data", "{\"tab_id\":1,\"origin\":\"https://example.com\",\"kind\":\"all\"}", &.{"\"ok\":true"});
    try f.expectLine(&.{ "\"method\":\"Storage.clearDataForOrigin\"", "websql,cache_storage\"" });
    try std.testing.expectError(error.SiteChanged, h.call("browser.clear_site_data", "{\"tab_id\":1,\"origin\":\"https://other.example\",\"cookies\":true}"));
    f.cdp_result = null;
    try std.testing.expectError(error.ClearSiteDataFailed, h.call("browser.clear_site_data", "{\"tab_id\":1,\"origin\":\"https://example.com\",\"cache\":true}"));

    // No engine in this build: "install" reports it. Unknown methods are not answered.
    try std.testing.expectError(error.BrowserEngineNotBundled, h.call("browser.install", "{}"));
    try std.testing.expectError(error.MethodNotFound, h.call("browser.no_such_thing", "{}"));
}

test "browser library: bookmarks and history through dispatch" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const dir = try tmpDataDir(a);
    defer removeDataDir(a, dir);
    var h = try Harness.init(a, dir);
    var fe: ?*FakeEngine = null;
    defer {
        h.deinit();
        if (fe) |f| f.stop();
    }
    fe = try FakeEngine.start(a, &h.subs.browser);
    const f = fe.?;

    try h.expectCall("browser.bookmarks", "{}", &.{"[]"});
    try h.expectCall("browser.set_bookmark", "{\"url\":\"https://example.com/a\",\"title\":\"A\",\"saved\":true}", &.{"[{\"url\":\"https://example.com/a\",\"title\":\"A\"}]"});
    try h.expectCall("browser.set_bookmark", "{\"url\":\"https://example.com/b\",\"title\":\"B\",\"saved\":true}", &.{});
    try h.expectCall("browser.bookmarks", "{}", &.{"[{\"url\":\"https://example.com/b\",\"title\":\"B\"},{\"url\":\"https://example.com/a\",\"title\":\"A\"}]"});
    try h.expectCall("browser.set_bookmark", "{\"url\":\"https://example.com/a\",\"saved\":false}", &.{"[{\"url\":\"https://example.com/b\",\"title\":\"B\"}]"});
    try std.testing.expectError(error.InvalidBookmarkUrl, h.call("browser.set_bookmark", "{\"url\":\"file:///etc/passwd\",\"saved\":true}"));

    // Page loads in the engine become history rows.
    try h.expectCall("browser.open", "{\"thread_id\":\"t1\",\"url\":\"about:blank\"}", &.{"\"tab_id\":1"});
    f.send("{\"type\":\"tab_update\",\"tab\":{\"tab_id\":1,\"url\":\"https://example.com/one\",\"title\":\"One\"}}");
    try h.waitReply("browser.history", "{}", "\"url\":\"https://example.com/one\",\"title\":\"One\"", false);
    f.send("{\"type\":\"tab_update\",\"tab\":{\"tab_id\":1,\"url\":\"https://example.com/two\",\"title\":\"Two\"}}");
    try h.waitReply("browser.history", "{}", "\"url\":\"https://example.com/two\",\"title\":\"Two\"", false);
    f.send("{\"type\":\"tab_update\",\"tab\":{\"tab_id\":1,\"url\":\"https://example.com/one\",\"title\":\"One\"}}");
    try h.waitReply("browser.history", "{}", "\"visits\":2", false);

    // remove_history removes exactly the named rows.
    const left = try h.call("browser.remove_history", "{\"url\":\"https://example.com/one\"}");
    defer a.free(left);
    try std.testing.expect(std.mem.indexOf(u8, left, "https://example.com/one") == null);
    try std.testing.expect(std.mem.indexOf(u8, left, "\"url\":\"https://example.com/two\"") != null);
    try std.testing.expectError(error.InvalidParams, h.call("browser.remove_history", "{}"));
    try h.expectCall("browser.remove_history", "{\"all\":true}", &.{"[]"});
    try h.expectCall("browser.history", "{}", &.{"[]"});
}

test "pinned tabs and remembered permissions survive a new daemon on the same data dir" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const dir = try tmpDataDir(a);
    defer removeDataDir(a, dir);
    const prompt_camera =
        \\{"type":"permission_request","tab_id":1,"request":{"id":ID,"origin":"https://meet.example","top_origin":"https://meet.example","kinds":["camera","microphone"],"is_media":true}}
    ;
    {
        var h = try Harness.init(a, dir);
        var fe: ?*FakeEngine = null;
        defer {
            h.deinit();
            if (fe) |f| f.stop();
        }
        fe = try FakeEngine.start(a, &h.subs.browser);
        const f = fe.?;
        try h.expectCall("browser.open", "{\"thread_id\":\"t1\",\"url\":\"https://meet.example/room\"}", &.{"\"tab_id\":1"});
        try h.expectCall("browser.pin_tab", "{\"tab_id\":1,\"pinned\":true}", &.{"\"pinned\":true"});
        try h.expectCall("browser.open", "{\"thread_id\":\"t1\",\"url\":\"https://example.com/unpinned\"}", &.{"\"tab_id\":2"});

        const p5 = try std.mem.replaceOwned(u8, a, prompt_camera, "ID", "5");
        defer a.free(p5);
        f.send(p5);
        try h.waitReply("browser.status", status_t1, "\"pending_permission\":{\"id\":5", false);
        try std.testing.expectError(error.PermissionNotPending, h.call("browser.permission", "{\"tab_id\":1,\"id\":6,\"allow\":true}"));
        try h.expectCall("browser.permission", "{\"tab_id\":1,\"id\":5,\"allow\":true,\"persist\":true}", &.{"\"tab_id\":1"});
        try f.expectLine(&.{ "\"type\":\"answer_permission\"", "\"id\":5", "\"allow\":true", "\"dismiss\":false" });
        f.send("{\"type\":\"permission_dismissed\",\"tab_id\":1,\"id\":5}");
        try h.waitReply("browser.status", status_t1, "pending_permission", true);
    }
    {
        var h = try Harness.init(a, dir);
        var fe: ?*FakeEngine = null;
        defer {
            h.deinit();
            if (fe) |f| f.stop();
        }
        // The pinned tab is back (not yet in an engine); the other tab is not.
        try h.expectCall("browser.status", status_t1, &.{ "\"url\":\"https://meet.example/room\"", "\"phase\":\"hibernated\"", "\"pinned\":true" });
        const st = try h.call("browser.status", status_t1);
        defer a.free(st);
        try std.testing.expect(std.mem.indexOf(u8, st, "unpinned") == null);

        // A new engine opens the restored tab.
        fe = try FakeEngine.start(a, &h.subs.browser);
        const f = fe.?;
        try f.expectLine(&.{ "\"type\":\"open_tab\"", "\"tab_id\":1", "https://meet.example/room" });
        try h.expectCall("browser.status", status_t1, &.{"\"phase\":\"active\""});

        // The remembered decision answers the same prompt without the GUI.
        const p9 = try std.mem.replaceOwned(u8, a, prompt_camera, "ID", "9");
        defer a.free(p9);
        f.send(p9);
        try f.expectLine(&.{ "\"type\":\"answer_permission\"", "\"id\":9", "\"allow\":true" });
        const st2 = try h.call("browser.status", status_t1);
        defer a.free(st2);
        try std.testing.expect(std.mem.indexOf(u8, st2, "pending_permission") == null);

        // Another origin still asks the person; "remember" needs a media prompt.
        f.send("{\"type\":\"permission_request\",\"tab_id\":1,\"request\":{\"id\":10,\"origin\":\"https://other.example\",\"top_origin\":\"https://other.example\",\"kinds\":[\"notifications\"],\"is_media\":false}}");
        try h.waitReply("browser.status", status_t1, "\"pending_permission\":{\"id\":10", false);
        try std.testing.expectError(error.PermissionCannotBeRemembered, h.call("browser.permission", "{\"tab_id\":1,\"id\":10,\"allow\":true,\"persist\":true}"));
        try std.testing.expectEqual(@as(usize, 0), f.countLines(&.{"\"id\":10"}));

        // Unpin removes the tab from the saved session.
        try h.expectCall("browser.pin_tab", "{\"tab_id\":1,\"pinned\":false}", &.{"\"tab_id\":1"});
    }
    {
        var h = try Harness.init(a, dir);
        defer h.deinit();
        try h.expectCall("browser.status", status_t1, &.{"\"tabs\":[]"});
    }
}

test "downloads: a new download is saved to the downloads folder and cancel changes its state" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const dir = try tmpDataDir(a);
    defer removeDataDir(a, dir);
    var h = try Harness.init(a, dir);
    var fe: ?*FakeEngine = null;
    defer {
        h.deinit();
        if (fe) |f| f.stop();
    }
    fe = try FakeEngine.start(a, &h.subs.browser);
    const f = fe.?;
    try h.expectCall("browser.open", "{\"thread_id\":\"t1\",\"url\":\"https://example.com/files\"}", &.{"\"tab_id\":1"});

    f.send("{\"type\":\"download\",\"tab_id\":1,\"file\":{\"id\":\"7\",\"tab_id\":1,\"name\":\"../report.txt\",\"mime\":\"text/plain\",\"bytes\":0,\"total\":10,\"state\":\"waiting\",\"path\":\"\"}}");
    const want_path = try std.fs.path.join(a, &.{ dir, "dl", "report.txt" });
    defer a.free(want_path);
    const want_path_json = try std.fmt.allocPrint(a, "\"path\":\"{s}\"", .{want_path});
    defer a.free(want_path_json);
    try f.expectLine(&.{ "\"type\":\"download_action\"", "\"id\":7", "\"cmd\":\"save\"", want_path_json });

    const pending = try std.fmt.allocPrint(a, "{{\"type\":\"download\",\"tab_id\":1,\"file\":{{\"id\":\"7\",\"tab_id\":1,\"name\":\"report.txt\",\"bytes\":4,\"total\":10,\"state\":\"pending\",\"path\":\"{s}\"}}}}", .{want_path});
    defer a.free(pending);
    f.send(pending);
    try h.waitReply("browser.downloads", "{}", "\"state\":\"pending\"", false);
    try h.expectCall("browser.status", status_t1, &.{"\"downloads\":[{\"id\":\"7\""});

    try std.testing.expectError(error.DownloadNotCompleted, h.call("browser.download_action", "{\"id\":\"7\",\"action\":\"open_download\"}"));
    try h.expectCall("browser.download_action", "{\"id\":\"7\",\"action\":\"cancel_download\"}", &.{"\"id\":\"7\""});
    try f.expectLine(&.{ "\"type\":\"download_action\"", "\"id\":7", "\"cmd\":\"cancel\"" });
    f.send("{\"type\":\"download\",\"tab_id\":1,\"file\":{\"id\":\"7\",\"tab_id\":1,\"name\":\"report.txt\",\"bytes\":4,\"total\":10,\"state\":\"canceled\"}}");
    try h.waitReply("browser.downloads", "{}", "\"state\":\"canceled\"", false);
    try std.testing.expectError(error.DownloadNotActive, h.call("browser.download_action", "{\"id\":\"7\",\"action\":\"cancel_download\"}"));
    try std.testing.expectError(error.DownloadNotFound, h.call("browser.download_action", "{\"id\":\"8\",\"action\":\"cancel_download\"}"));
    try std.testing.expectError(error.UnknownDownloadAction, h.call("browser.download_action", "{\"id\":\"7\",\"action\":\"explode\"}"));
}

test "browser.visible opens a new agent tab before navigation and waits for its actual frame" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    const a = t.allocator;
    const dir = try tmpDataDir(a);
    defer removeDataDir(a, dir);
    var h = try Harness.init(a, dir);
    var fe: ?*FakeEngine = null;
    defer {
        h.deinit();
        if (fe) |f| f.stop();
    }
    fe = try FakeEngine.start(a, &h.subs.browser);
    const f = fe.?;
    const Caller = struct {
        h: *Harness,
        params: []const u8,
        result: ?[]u8 = null,
        fn call(self: *@This()) void {
            self.result = self.h.call("browser.call_tool", self.params) catch null;
        }
    };
    const watch = "{\"tab_ids\":[],\"watch_thread_id\":\"one\"}";
    try h.expectCall("browser.visible", watch, &.{"true"});
    try h.expectCall("browser.call_tool",
        \\{"ThreadID":"two","name":"browser_open","args":{"url":"https://other.example/"}}
    , &.{"\"tab_id\":1"});
    try f.expectLine(&.{ "\"type\":\"open_tab\"", "\"tab_id\":1", "https://other.example/" });
    var first = Caller{ .h = &h, .params =
        \\{"ThreadID":"one","name":"browser_open","args":{"url":"https://one.example/"}}
    };
    defer if (first.result) |body| a.free(body);
    {
        const worker = try std.Thread.spawn(.{}, Caller.call, .{&first});
        defer worker.join();
        try f.expectLine(&.{ "\"type\":\"open_tab\"", "\"tab_id\":2", "\"url\":\"about:blank\"" });
        try h.waitReply("browser.state", "{}", "\"reveal\":{\"id\":1,\"tab_id\":2}", false);
        try h.waitReply("events", "{}", "browser.reveal", false);
        try h.expectCall("browser.visible", "{\"tab_ids\":[1],\"watch_thread_id\":\"one\",\"reveal_id\":1}", &.{"true"});
        try h.expectCall("browser.visible", "{\"tab_ids\":[2],\"watch_thread_id\":\"one\",\"reveal_id\":9}", &.{"true"});
        try h.expectCall("browser.status", "{}", &.{"\"reveal\":{\"id\":1,\"tab_id\":2}"});
        try t.expectEqual(0, f.countLines(&.{"https://one.example/"}));
        try h.expectCall("browser.visible", "{\"tab_ids\":[2],\"watch_thread_id\":\"one\",\"reveal_id\":1}", &.{"true"});
    }
    try t.expect(std.mem.indexOf(u8, first.result.?, "\"tab_id\":2") != null);
    try f.expectLine(&.{ "\"type\":\"navigate\"", "\"tab_id\":2", "https://one.example/" });
    try t.expectEqual(1, f.countLines(&.{"https://one.example/"}));
    try h.waitReply("browser.status", "{}", "\"reveal\"", true);
    try h.expectCall("browser.call_tool",
        \\{"ThreadID":"one","name":"browser_navigate","args":{"tab_id":2,"url":"https://one.example/second"}}
    , &.{"\"ok\":true"});
    try f.expectLine(&.{ "\"type\":\"navigate\"", "\"tab_id\":2", "/second" });
    // A closed page must not dispatch the pending operation on any tab.
    try h.expectCall("browser.visible", watch, &.{"true"});
    var next = Caller{ .h = &h, .params =
        \\{"ThreadID":"one","name":"browser_navigate","args":{"tab_id":2,"url":"https://one.example/cancelled"}}
    };
    defer if (next.result) |body| a.free(body);
    {
        const worker = try std.Thread.spawn(.{}, Caller.call, .{&next});
        defer worker.join();
        try h.waitReply("browser.state", "{}", "\"reveal\":{\"id\":2,\"tab_id\":2}", false);
        try h.expectCall("browser.close", "{\"tab_id\":2}", &.{"\"tab_id\":1"});
    }
    try t.expect(std.mem.indexOf(u8, next.result.?, "TAB_NOT_FOUND") != null);
    try t.expectEqual(0, f.countLines(&.{"/cancelled"}));
}

test "browser.visible sends only the visible tabs to the engine and hides the others (Go SetVisibleTabs)" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const dir = try tmpDataDir(a);
    defer removeDataDir(a, dir);
    var h = try Harness.init(a, dir);
    var fe: ?*FakeEngine = null;
    defer {
        h.deinit();
        if (fe) |f| f.stop();
    }
    fe = try FakeEngine.start(a, &h.subs.browser);
    const f = fe.?;
    try f.expectLine(&.{ "\"type\":\"hello\"", "\"role\":\"control\"" });
    try h.expectCall("browser.open", "{\"thread_id\":\"t1\",\"url\":\"https://example.com/a\"}", &.{"\"tab_id\":1"});
    try h.expectCall("browser.open", "{\"thread_id\":\"t1\",\"url\":\"https://example.com/b\"}", &.{"\"tab_id\":2"});
    // Before the GUI reports, every tab is visible.
    try f.expectLine(&.{"\"type\":\"set_visible_tabs\",\"tab_ids\":[1,2]"});
    try h.expectCall("browser.visible", "{\"tab_ids\":[2]}", &.{"true"});
    try f.expectLine(&.{"\"type\":\"set_visible_tabs\",\"tab_ids\":[2]"});
    try h.waitReply("browser.status", status_t1, "\"tab_id\":1,\"url\":\"https://example.com/a\"", false);
    const st = try h.call("browser.status", status_t1);
    defer a.free(st);
    try std.testing.expect(std.mem.indexOf(u8, st, "\"phase\":\"hidden\"") != null);
    // A new tab keeps the reported set; a tab that becomes visible is active.
    try h.expectCall("browser.visible", "{\"tab_ids\":[1,2]}", &.{"true"});
    try f.expectLine(&.{"\"type\":\"set_visible_tabs\",\"tab_ids\":[1,2]"});
    const st2 = try h.call("browser.status", status_t1);
    defer a.free(st2);
    try std.testing.expect(std.mem.indexOf(u8, st2, "\"phase\":\"hidden\"") == null);
    try h.expectCall("browser.visible", "{}", &.{"true"});
    try f.expectLine(&.{"\"type\":\"set_visible_tabs\",\"tab_ids\":[]"});
}

const http = @import("../../net/http.zig");

const LocalForm = struct {
    html: []const u8,
    options_html: []const u8 = "",
    posts: std.atomic.Value(u32) = .init(0),

    fn handle(ctx: *anyopaque, req: http.HttpRequest, fd: std.Io.net.Socket.Handle) void {
        const form: *LocalForm = @ptrCast(@alignCast(ctx));
        if (std.mem.eql(u8, req.target, "/export.tsv")) {
            http.LoopbackServer.writeResponse(std.heap.c_allocator, fd, 200, "text/tab-separated-values", "id\tamount\n1\t30\n");
            return;
        }
        if (std.mem.eql(u8, req.target, "/rows.csv")) {
            if (req.header("cookie") != null or req.header("authorization") != null) {
                http.LoopbackServer.writeResponse(std.heap.c_allocator, fd, 403, "text/plain", "Unexpected session headers");
                return;
            }
            http.LoopbackServer.writeResponse(std.heap.c_allocator, fd, 200, "text/csv; charset=utf-8", "id,value\n1,First\n2,Second\n3,Third\n");
            return;
        }
        const body = if (std.mem.eql(u8, req.method, "POST")) blk: {
            _ = form.posts.fetchAdd(1, .monotonic);
            if (std.mem.eql(u8, req.target, "/submit") and std.mem.eql(u8, req.body, "app=Kephal"))
                break :blk "<!doctype html><h1>Saved locally</h1>";
            break :blk "Unexpected form data";
        } else if (std.mem.eql(u8, req.target, "/")) form.html else if (std.mem.eql(u8, req.target, "/options")) form.options_html else "";
        http.LoopbackServer.writeResponse(std.heap.c_allocator, fd, 200, "text/html", body);
    }
};

const NativeTools = struct {
    harness: *Harness,
    arena: Allocator,
    fn run(self: @This(), name: []const u8, args: anytype) ![]const u8 {
        const params = try std.json.Stringify.valueAlloc(self.arena, .{ .ThreadID = "local", .name = name, .args = args }, .{});
        const body = try self.harness.call("browser.call_tool", params);
        defer self.harness.a.free(body);
        return self.arena.dupe(u8, body);
    }
    fn check(self: @This(), name: []const u8, args: anytype, want: []const u8) !void {
        const body = try self.run(name, args);
        if (std.mem.indexOf(u8, body, want) == null) {
            std.debug.print("Expected {s} from {s}, received {s}\n", .{ want, name, body });
            return error.TestUnexpectedReply;
        }
    }
    const Snapshot = struct {
        refs: []const struct { ref: []const u8, label: []const u8, disabled: bool, bounds: ?Rect = null, value: ?[]const u8 = null },
        total_refs: usize,
        next_offset: ?usize = null,
        title: []const u8,
        text: []const u8,
    };
    const Rect = @import("../../browser/snapshot.zig").Rect;
    fn pendingId(self: @This(), tab: u64, key: []const u8) !u64 {
        const body = try self.run("browser_status", struct {}{});
        const result = try std.json.parseFromSliceLeaky(std.json.Value, self.arena, body, .{});
        for (result.object.get("state").?.object.get("tabs").?.array.items) |item| {
            if (item.object.get("snapshot").?.object.get("tab_id").?.integer != tab) continue;
            const prompt = item.object.get(key) orelse return error.NoPrompt;
            return @intCast(prompt.object.get("id").?.integer);
        }
        return error.TabNotFound;
    }
    fn ref(self: @This(), tab: u64, name: []const u8) ![]const u8 {
        const result = try self.snapshot(.{ .tab_id = tab, .name = name });
        if (result.refs.len != 1) return error.UnexpectedResults;
        return result.refs[0].ref;
    }
    fn snapshot(self: @This(), args: anytype) !Snapshot {
        const body = try self.run("browser_snapshot", args);
        const result = try std.json.parseFromSliceLeaky(struct { snapshot: Snapshot }, self.arena, body, .{ .ignore_unknown_fields = true });
        return result.snapshot;
    }
    fn cdp(self: @This(), tab_id: u64, method: []const u8, args: anytype) !std.json.Value {
        const params = try std.json.Stringify.valueAlloc(self.arena, args, .{});
        const reply = try self.harness.subs.browser.cdpCallAlloc(tab_id, method, params, 3000);
        defer self.harness.a.free(reply.result);
        try std.testing.expect(reply.ok);
        return std.json.parseFromSliceLeaky(std.json.Value, self.arena, reply.result, .{ .allocate = .alloc_always });
    }
};

test "browser handoff blocks the RPC until the desktop returns the selected tab" {
    const t = std.testing;
    const a = t.allocator;
    const dir = @import("../../test_tmp.zig").path("browser-handoff");
    try std.Io.Dir.cwd().createDirPath(io(), dir);
    defer std.Io.Dir.cwd().deleteTree(io(), dir) catch {};
    var h = try Harness.init(a, dir);
    defer h.deinit();
    const bm = &h.subs.browser;
    a.free(bm.engine_bin);
    bm.engine_bin = &.{};
    const first = try bm.openTab("local", "https://example.org/sign-in?code=private");
    try t.expectEqual(1, first);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const browser = NativeTools{ .harness = &h, .arena = ar };
    const hidden =
        \\{"thread_id":"local","handoff_only":true}
    ;
    try h.expectCall("browser.status", hidden, &.{"null"});
    try browser.check("browser_wait_for_control", struct {}{}, "NO_HANDOFF");
    try browser.check("browser_return_control", struct {}{}, "UNKNOWN_TOOL");
    const Await = struct {
        h: *Harness,
        done: std.atomic.Value(bool) = .init(false),
        result: ?[]u8 = null,

        fn run(self: *@This()) void {
            defer self.done.store(true, .release);
            self.result = self.h.call("browser.call_tool",
                \\{"ThreadID":"local","name":"browser_handoff","args":{"tab_id":1,"reason":"请在网页上完成验证"}}
            ) catch null;
        }
    };
    var waiting = Await{ .h = &h };
    const worker = try std.Thread.spawn(.{}, Await.run, .{&waiting});
    var joined = false;
    defer {
        if (!joined) {
            h.d.stopping.store(true, .release);
            worker.join();
        }
        if (waiting.result) |body| a.free(body);
    }
    try h.waitReply("browser.status", "{}", "\"handoff\"", false);
    try h.expectCall("browser.status", hidden, &.{"\"handoff\""});
    try h.expectCall("browser.status", "{\"thread_id\":\"other\",\"handoff_only\":true}", &.{"null"});
    const second = try bm.openTab("local", "https://example.org/welcome");
    const status = try h.call("browser.status", "{}");
    defer a.free(status);
    const state = try std.json.parseFromSliceLeaky(struct {
        tabs: []const struct { handoff: @import("shared").protocol.BrowserHandoff },
    }, ar, status, .{ .ignore_unknown_fields = true });
    try t.expectEqual(2, state.tabs.len);
    const id = state.tabs[1].handoff.id;
    try t.expectEqual(32, id.len);
    try t.expectEqualStrings(id, state.tabs[0].handoff.id);
    try t.expectEqualStrings("请在网页上完成验证", state.tabs[0].handoff.reason);
    const redacted = try browser.run("browser_status", struct {}{});
    try t.expect(std.mem.indexOf(u8, redacted, "\"ownership\":\"user\"") != null);
    for ([_][]const u8{ "example.org", "private", "验证", id }) |secret|
        try t.expect(std.mem.indexOf(u8, redacted, secret) == null);
    try browser.check("browser_open", .{ .url = "https://example.org" }, "USER_IN_CONTROL");
    try browser.check("browser_attachments", struct {}{}, "USER_IN_CONTROL");
    try browser.check("browser_snapshot", .{ .tab_id = second }, "USER_IN_CONTROL");
    try browser.check("browser_screenshot", .{ .tab_id = first }, "USER_IN_CONTROL");
    try browser.check("browser_click", .{ .tab_id = first, .ref = "e1" }, "USER_IN_CONTROL");
    try browser.check("browser_close", .{ .tab_id = second }, "USER_IN_CONTROL");
    try t.expect(!waiting.done.load(.acquire));
    try h.expectCall("browser.return_control", try std.json.Stringify.valueAlloc(ar, .{
        .thread_id = "local",
        .handoff_id = id,
        .tab_id = second,
    }, .{}), &.{"welcome"});
    worker.join();
    joined = true;
    const result = waiting.result orelse return error.MissingReply;
    try t.expect(std.mem.indexOf(u8, result, "\"control_returned\":true") != null);
    try t.expect(std.mem.indexOf(u8, result, "\"tab_id\":2") != null);
    try t.expect(std.mem.indexOf(u8, result, "private") == null);
    try browser.check("browser_wait_for_control", struct {}{}, "\"tab_id\":2");
    try browser.check("browser_status", struct {}{}, "\"user_tab_id\":2");
    try h.expectCall("browser.status", hidden, &.{"null"});

    const takeover = try std.json.Stringify.valueAlloc(ar, .{
        .thread_id = "local",
        .handoff_id = id,
        .tab_id = first,
    }, .{});
    try h.expectCall("browser.status", "{}", &.{ "\"agent_control\"", id });
    const agent_status = try browser.run("browser_status", struct {}{});
    try t.expect(std.mem.indexOf(u8, agent_status, id) == null);
    try browser.check("browser_take_control", struct {}{}, "UNKNOWN_TOOL");
    try h.expectCall("browser.take_control", takeover, &.{ "\"handoff\"", "\"taken_over\":true" });
    try browser.check("browser_snapshot", .{ .tab_id = second }, "USER_IN_CONTROL");
    const transfer = @import("../../browser/handoff.zig");
    const fresh_id = try transfer.current(bm, "local");
    try t.expect(!std.mem.eql(u8, &fresh_id, id));
    try t.expectError(error.StaleHandoff, transfer.returnControl(bm, .{ .thread_id = "local", .handoff_id = id, .tab_id = first }));
    try transfer.returnControl(bm, .{ .thread_id = "local", .handoff_id = &fresh_id, .tab_id = first });
    try browser.check("browser_wait_for_control", struct {}{}, "\"tab_id\":1");
    try t.expectError(error.StaleHandoff, transfer.takeControl(bm, .{ .thread_id = "local", .handoff_id = id, .tab_id = first }, ""));

    const bound = try transfer.beginForRun(bm, "local", first, "One more step", "run-a");
    const payload = @import("shared").protocol.BrowserReturnControl{ .thread_id = "local", .handoff_id = &bound, .tab_id = first };
    try transfer.returnControl(bm, payload);
    try t.expectError(error.StaleHandoff, transfer.takeControl(bm, payload, "run-b"));
    try t.expectError(error.StaleHandoff, transfer.takeControl(bm, payload, ""));
    try transfer.takeControl(bm, payload, "run-a");
    try h.expectCall("browser.status", "{}", &.{ "\"taken_over\":true", "\"run_id\":\"run-a\"" });
}

test "browser stop interrupts a pending transfer or in-flight batch and preserves the agent lease" {
    const t = std.testing;
    const a = t.allocator;
    const dir = @import("../../test_tmp.zig").path("browser-stop-task");
    try std.Io.Dir.cwd().createDirPath(io(), dir);
    defer std.Io.Dir.cwd().deleteTree(io(), dir) catch {};
    var h = try Harness.init(a, dir);
    defer h.deinit();
    const bm = &h.subs.browser;
    a.free(bm.engine_bin);
    bm.engine_bin = &.{};
    const first = try bm.openTab("local", "https://example.org/local");
    const other = try bm.openTab("other", "https://example.org/other");
    const transfer = @import("../../browser/handoff.zig");
    const protocol = @import("shared").protocol;
    const run = try a.dupe(u8, "run-a");
    try h.d.thread_leases.put(a, try a.dupe(u8, "local"), .{
        .run_id = run,
        .writer_id = try a.dupe(u8, "writer"),
        .epoch = 1,
        .has_live_worker = true,
    });
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const browser = NativeTools{ .harness = &h, .arena = ar };
    try browser.check("browser_stop_task", struct {}{}, "UNKNOWN_TOOL");
    const Caller = struct {
        h: *Harness,
        params: []const u8,
        result: ?[]u8 = null,
        done: std.atomic.Value(bool) = .init(false),

        fn call(self: *@This()) void {
            defer self.done.store(true, .release);
            self.result = self.h.call("browser.call_tool", self.params) catch null;
        }
    };

    // The same user action can end the original wait, or stop automation
    // after control has returned to the agent. Neither path cancels the run.
    for ([_]bool{ true, false }) |pending| {
        const id = try transfer.beginForRun(bm, "local", first, "Sign in", run);
        const stop = protocol.BrowserStopTask{ .thread_id = "local", .tab_id = first, .handoff_id = &id };
        const payload = try std.json.Stringify.valueAlloc(ar, stop, .{});
        try t.expectError(error.StaleHandoff, transfer.stopTask(bm, stop, "foreign"));
        try t.expectError(error.StaleHandoff, transfer.stopTask(bm, .{ .thread_id = "local", .tab_id = first, .handoff_id = "old" }, run));
        try t.expectError(error.TabNotFound, transfer.stopTask(bm, .{ .thread_id = "local", .tab_id = other, .handoff_id = &id }, run));
        if (!pending) try transfer.returnControl(bm, stop);

        var caller = Caller{ .h = &h, .params = if (pending)
            \\{"ThreadID":"local","name":"browser_wait_for_control","args":{}}
        else
            \\{"ThreadID":"local","name":"browser_batch","args":{"tab_id":1,"steps":[{"action":"wait","delay_ms":10000},{"action":"click","x":7,"y":7}]}}
        };
        const worker = try std.Thread.spawn(.{}, Caller.call, .{&caller});
        defer {
            if (!caller.done.load(.acquire)) {
                h.d.stopping.store(true, .release);
                transfer.stopTask(bm, stop, run) catch {};
            }
            worker.join();
            if (caller.result) |body| a.free(body);
        }
        if (!pending) {
            var tries: usize = 0;
            while (tries < 500) : (tries += 1) {
                bm.mu.lockUncancelable(io());
                const busy = bm.findTabLocked(first).?.tool_busy;
                bm.mu.unlock(io());
                if (busy or caller.done.load(.acquire)) break;
                sleepMs(5);
            } else return error.BrowserToolDidNotStart;
        }
        try t.expect(!caller.done.load(.acquire));
        try h.expectCall("browser.stop_task", payload, &.{"example.org/local"});
        var waited: usize = 0;
        while (!caller.done.load(.acquire) and waited < 500) : (waited += 1) sleepMs(5);
        try t.expect(caller.done.load(.acquire));
        const result = caller.result orelse return error.MissingReply;
        for ([_][]const u8{ "\"ok\":false", "BROWSER_TASK_STOPPED", "\"retryable\":false", "continue_without_browser" }) |part|
            try t.expect(std.mem.indexOf(u8, result, part) != null);
        try t.expect(std.mem.indexOf(u8, result, "control_returned") == null);
        try t.expectError(error.StaleHandoff, transfer.returnControl(bm, stop));
        try t.expectError(error.StaleHandoff, transfer.takeControl(bm, stop, run));
        try t.expectError(error.StaleHandoff, transfer.stopTask(bm, stop, run));
        const status = try h.call("browser.status", "{}");
        defer a.free(status);
        for ([_][]const u8{ "\"agent_control\"", "\"handoff\"", "Sign in", &id }) |part|
            try t.expect(std.mem.indexOf(u8, status, part) == null);
        try browser.check("browser_status", struct {}{}, "BROWSER_TASK_STOPPED");
        try browser.check("browser_wait_for_control", struct {}{}, "BROWSER_TASK_STOPPED");
        try browser.check("browser_open", .{ .url = "https://example.org/retry" }, "BROWSER_TASK_STOPPED");
        try browser.check("browser_handoff", .{ .tab_id = first, .reason = "Retry" }, "BROWSER_TASK_STOPPED");
        try browser.check("browser_close", .{ .tab_id = first }, "BROWSER_TASK_STOPPED");
        try h.expectCall("browser.call_tool",
            \\{"ThreadID":"other","name":"browser_status","args":{}}
        , &.{ "\"ok\":true", "example.org/other" });
        const lease = h.d.thread_leases.get("local").?;
        try t.expect(lease.has_live_worker and !lease.cancelling);
        try t.expect(!h.d.cancelled_runs.contains(run));
        try t.expectEqual(2, bm.tabs.items.len);
        try h.expectCall("ping", "{}", &.{"DataDir"});

        // A later user turn in this same conversation has its own lease.
        run[run.len - 1] += 1;
        try browser.check("browser_status", struct {}{}, "example.org/local");
        try t.expect(!transfer.taskStopped(bm, "local"));
    }
}

// Opt in with zig build test -Dtest-browser-engine=/path/to/kephal-browser-engine.
// No external site, existing profile, JS execution, image or desktop input.
test "browser native MCP submits a long local form once with scripts disabled" {
    const engine = std.mem.span(std.c.getenv("KEPHAL_TEST_BROWSER_ENGINE") orelse return error.SkipZigTest);
    if (engine.len == 0) return error.SkipZigTest;
    const a = std.testing.allocator;
    const dir = @import("../../test_tmp.zig").path("browser-native");
    try std.Io.Dir.cwd().createDirPath(io(), dir);
    defer std.Io.Dir.cwd().deleteTree(io(), dir) catch {};
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    var html: std.ArrayList(u8) = .empty;
    try html.appendSlice(ar,
        \\<!doctype html><meta http-equiv="Content-Security-Policy" content="script-src 'none'">
        \\<title>Native form</title><form action=/submit method=post>
        \\<input aria-label="App name" required name=app>
        \\<button disabled>Blocked</button>
        \\<span style="position:relative"><button>Covered</button><i style="position:absolute;inset:0"></i></span>
    );
    for (0..4997) |i| {
        try html.appendSlice(ar, "<div><input type=checkbox>");
        if (i == 4501) try html.appendSlice(ar, "<span>Industry 541511</span><span>Amount 34.0</span><span hidden>Private fixture</span>");
        try html.appendSlice(ar, "</div>");
    }
    try html.appendSlice(ar, "<button type=submit><span>Create app</span></button></form>");
    var form: LocalForm = .{ .html = html.items };
    const server = try http.LoopbackServer.start(a, &form, LocalForm.handle);
    defer server.stop();
    var h = try Harness.init(a, dir);
    defer h.deinit();
    const bm = &h.subs.browser;
    const bin = try a.dupe(u8, engine);
    a.free(bm.engine_bin);
    bm.engine_bin = bin;
    try bm.ensureRunning();
    const tab = try bm.openTab("local", "about:blank");
    for (0..20) |_| {
        sleepMs(60);
        const disabled = bm.cdpCallAlloc(tab, "Emulation.setScriptExecutionDisabled", "{\"value\":true}", 500) catch continue;
        defer a.free(disabled.result);
        try std.testing.expect(disabled.ok);
        break;
    } else return error.BrowserNotReady;
    const url = try std.fmt.allocPrint(ar, "http://127.0.0.1:{d}/", .{server.port});
    try bm.navigateTab(tab, url);
    const tools: NativeTools = .{ .harness = &h, .arena = ar };
    const first = try tools.snapshot(.{ .tab_id = tab, .limit = 3 });
    try std.testing.expectEqual(@as(usize, 5001), first.total_refs);
    try std.testing.expectEqual(@as(usize, 3), first.next_offset.?);
    try std.testing.expect(first.refs[1].disabled);
    const last = try tools.snapshot(.{ .tab_id = tab, .offset = 5000 });
    try std.testing.expectEqualStrings("Create app", last.refs[0].label);
    const button = (try tools.snapshot(.{ .tab_id = tab, .role = "button", .name = "Create app" })).refs[0].ref;
    try std.testing.expectEqualStrings(last.refs[0].ref, button);
    try tools.check("browser_extract", .{ .tab_id = tab, .selector = "form > div", .query = "541511" }, "\"next_offset\":4096");
    const row = try tools.run("browser_extract", .{ .tab_id = tab, .selector = "form > div", .query = "541511", .offset = 4096 });
    try std.testing.expect(std.mem.indexOf(u8, row, "\"index\":4501") != null);
    try std.testing.expect(std.mem.indexOf(u8, row, "Industry 541511\\nAmount 34.0") != null);
    try std.testing.expect(std.mem.indexOf(u8, row, "Private fixture") == null);
    try tools.check("browser_click", .{ .tab_id = tab, .ref = first.refs[1].ref, .timeout_ms = 0 }, "ELEMENT_DISABLED");
    try tools.check("browser_click", .{ .tab_id = tab, .ref = first.refs[2].ref, .timeout_ms = 0 }, "ELEMENT_OBSCURED");
    // A different tag forces Chromium to replace the node instead of editing
    // it in place. The old ref must not follow the same role and label.
    const root = (try tools.cdp(tab, "DOM.getDocument", .{ .depth = 0 })).object.get("root").?;
    const old = try tools.cdp(tab, "DOM.querySelector", .{ .nodeId = root.object.get("nodeId").?.integer, .selector = "button[disabled]" });
    _ = try tools.cdp(tab, "DOM.setOuterHTML", .{ .nodeId = old.object.get("nodeId").?.integer, .outerHTML = "<span role=button aria-disabled=true>Blocked</span>" });
    try tools.check("browser_click", .{ .tab_id = tab, .ref = first.refs[1].ref, .timeout_ms = 0 }, "REF_NOT_FOUND");
    // A missed postcondition must not insert the text twice. Continue in the
    // existing focus, then verify the exact value on the receiving server.
    try tools.check("browser_type", .{ .tab_id = tab, .ref = first.refs[0].ref, .text = "Keph", .timeout_ms = 0, .expect = .{ .name = "Not present" } }, "POSTCONDITION_NOT_MET");
    try tools.check("browser_type", .{ .tab_id = tab, .text = "al" }, "\"dispatched\":true");
    try tools.check("browser_click", .{ .tab_id = tab, .ref = button, .expect = .{ .role = "heading", .name = "Saved locally" } }, "\"verified\":true");
    try tools.check("browser_click", .{ .tab_id = tab, .ref = button }, "REF_NOT_FOUND");
    try std.testing.expectEqual(@as(u32, 1), form.posts.load(.monotonic));
}

test "browser native MCP replaces fields and drives real controls at CSS scale" {
    const engine = std.mem.span(std.c.getenv("KEPHAL_TEST_BROWSER_ENGINE") orelse return error.SkipZigTest);
    if (engine.len == 0) return error.SkipZigTest;
    const a = std.testing.allocator;
    const dir = @import("../../test_tmp.zig").path("browser-actions");
    try std.Io.Dir.cwd().createDirPath(io(), dir);
    defer std.Io.Dir.cwd().deleteTree(io(), dir) catch {};
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    var form: LocalForm = .{ .html =
        \\<!doctype html><meta charset="utf-8"><title>Actions</title>
        \\<style>body{margin:8px}button{height:48px} #box{width:300px;height:100px;user-select:none;background:blue}</style>
        \\<input aria-label="Name" value="old"><input type=number aria-label="Amount" value="10000">
        \\<input type=password aria-label="Pass" value="PrivateFixture"><input type=checkbox aria-label="Accept">
        \\<select aria-label="Seats"><option value=a>First</option><option disabled>Second</option><option value=c>Third</option><option value=d>Fourth</option></select>
        \\<button onclick="document.title='Clicked'" ondblclick="document.title='Double'">Click</button>
        \\<span style="position:relative"><button style="width:150px" onclick="document.title='Partial'">Badge</button><i style="position:absolute;inset:-4px 40%;background:blue"></i></span>
        \\<div tabindex=0 aria-label="Drag area" id=box></div><div style="height:1560px"></div>
        \\<button onclick="document.title='Bottom'">Bottom</button><div style="height:1000px"></div>
        \\<article><p>Scoped body</p><button>Inside only</button></article>
        \\<output id="keys"></output>
        \\<select aria-label="Duplicate"><option value="">Choose</option><optgroup label="Popular"><option value="a">Alpha</option></optgroup><option value="a">Alpha</option><option value="b">Beta</option><option value="b2">Beta</option></select>
        \\<a href="/rows.csv">Data file</a>
        \\<iframe style="margin-left:75px;width:312px;height:160px;border:7px solid blue" srcdoc="<input aria-label=Nested><div style='height:640px'></div><button>Lower</button>"></iframe>
        \\<input id=localfile type=file hidden onchange="document.title='Attached '+this.files[0].size">
        \\<button onclick="localfile.click()">File picker</button>
        \\<button onclick="setTimeout(()=>document.title=prompt('Rename'),100)">Rename</button>
        \\<button onclick="if(confirm('Continue?'))document.title='Sync confirmed'">Confirm now</button>
        \\<style>#icon{position:relative}#icon::before{content:'';position:absolute;inset:0;background:blue}#veil{visibility:hidden}</style>
        \\<button id=icon onclick="document.title='Icon clicked'">Icon</button>
        \\<select multiple aria-label="Areas"><option selected value="a">Area A</option><optgroup label="More"><option value="b">Area B</option><option disabled value="c">Area C</option><option value="d">Area D</option></optgroup></select>
        \\<span id=veil>Hidden</span><button disabled id=disabled>Disabled</button>
        \\<select aria-label="Deferred" id="deferred" onchange="document.title='Deferred '+(++this.changes)"></select>
        \\<button onclick="deferred.changes=0;deferred.add(new Option('Choose',''));setTimeout(()=>deferred.add(new Option('Ready','loaded')),250)">Load options</button>
        \\<table><tbody id=results><tr><td><a href="/detail"><span>Port</span> Bay</a></td><td></td><td>$98</td></tr>
        \\<tr><td>Other</td><td><span role="img" aria-label="4.5 out of 5 stars">★</span></td><td>$107</td></tr></tbody></table>
        \\<input aria-label="Airport" onkeyup="if(event.key==='+'&&this.value==='SFO+')suggestions.innerHTML='<button role=option>Terminal</button>'">
        \\<div style="display:inline-block;position:relative"><button onclick="document.title='Wrong input'">Under cover</button><b id=cover style="position:absolute;inset:0">Overlay</b></div>
        \\<div role=listbox id=suggestions></div><input aria-label="Interrupt" oninput="if(this.value.length===1)this.nextElementSibling.focus()"><input aria-label="Unrelated">
        \\<a href="/export.tsv" download="export.tsv">Download file</a>
        \\<div id=rebuild><select id="form_range" name="ctl$Range" aria-label="Range"><option>All</option><option>Custom</option></select>
        \\<select id=wrong aria-label="Wrong"><option>All</option><option>Custom</option></select>
        \\<select id=changed aria-label="Changed"><option>All</option><option>Custom</option></select>
        \\<select id=ambiguous aria-label="Ambiguous"><option>All</option><option>Custom</option></select><output id=changes>0</output></div>
        \\<div id=filters><button aria-pressed=false onclick="this.ariaPressed=this.ariaPressed!=='true';toggles.textContent++">Delivery</button>
        \\<button aria-pressed=mixed>Partial</button><button aria-expanded=true>Expanded</button><button>Apply</button>
        \\<label><input type=checkbox checked>Pickup</label><button role=tab aria-selected=true>Newest</button><output id=toggles>0</output></div>
        \\<button onclick="setTimeout(()=>later.disabled=false,280)">Start delay</button>
        \\<button disabled id=later onclick="if(event.isTrusted)hits.textContent++;this.disabled=true">Delayed action</button><output id=hits>0</output>
        \\<style>#styled input{position:absolute;width:1px;height:1px;clip-path:inset(50%);pointer-events:none}#styled label{display:inline-block;padding:6px}</style>
        \\<div id=styled onchange="if(event.isTrusted)ticks.textContent++"><label><input type=checkbox>Wrapped</label>
        \\<input type=checkbox id=linked><label for=linked><span>Linked filter</span></label>
        \\<label><input type=checkbox aria-label="Unsafe"><a href="#wrong">Open terms</a></label>
        \\<label for=shifting onmouseenter="this.htmlFor='linked'">Shifting</label><input id=shifting type=checkbox aria-label=Shifting><output id=ticks>0</output></div>
        \\<script>
        \\rebuild.addEventListener('change',({target:t})=>{
        \\  changes.textContent++;const copy=t.cloneNode(true);copy.selectedIndex=t.id==='wrong'?0:t.selectedIndex;
        \\  if(t.id==='changed') copy.options[1].value='other';
        \\  if(t.id==='ambiguous') t.after(copy.cloneNode(true));
        \\  t.replaceWith(copy);
        \\});
        \\document.cookie="test=local;path=/";
        \\let count=0;document.addEventListener('keydown',e=>{if(e.key==='ArrowRight'&&e.isTrusted)document.title='Moved';if((e.key==='ArrowDown'||e.key==='ArrowUp')&&e.target.tagName!=='SELECT'){e.preventDefault();keys.textContent='Step '+(++count)}});
        \\let start;box.onmousedown=e=>start=e.clientX;box.onmouseup=e=>{if(e.clientX-start===160)document.title='Dragged'};
        \\</script>
    };
    const server = try http.LoopbackServer.start(a, &form, LocalForm.handle);
    defer server.stop();
    var h = try Harness.init(a, dir);
    defer h.deinit();
    const bm = &h.subs.browser;
    const bin = try a.dupe(u8, engine);
    a.free(bm.engine_bin);
    bm.engine_bin = bin;
    try bm.ensureRunning();
    const url = try std.fmt.allocPrint(ar, "http://127.0.0.1:{d}/", .{server.port});
    const tools: NativeTools = .{ .harness = &h, .arena = ar };
    const opened = try tools.run("browser_open", .{ .url = url, .timeout_ms = 5_000, .observe = .{ .selector = "article" } });
    const receipt = try std.json.parseFromSliceLeaky(struct { tab_id: u64, observation: struct { snapshot: NativeTools.Snapshot } }, ar, opened, .{ .ignore_unknown_fields = true });
    const tab = receipt.tab_id;
    try std.testing.expectEqualStrings("Actions", receipt.observation.snapshot.title);
    try std.testing.expectEqualStrings("Scoped body\nInside only", receipt.observation.snapshot.text);
    try tools.check("browser_wait", .{ .tab_id = tab, .name = "Name", .timeout_ms = 5000 }, "\"verified\":true");
    try tools.check("browser_wait", .{ .tab_id = tab, .selector = "article p", .timeout_ms = 0 }, "\"verified\":true");
    try tools.check("browser_wait", .{ .tab_id = tab, .selector = "#icon", .state = "enabled" }, "\"verified\":true");
    try tools.check("browser_wait", .{ .tab_id = tab, .selector = "#disabled", .state = "enabled", .timeout_ms = 0 }, "WAIT_TIMEOUT");
    try tools.check("browser_wait", .{ .tab_id = tab, .selector = "#veil", .timeout_ms = 0 }, "WAIT_TIMEOUT");
    try tools.check("browser_wait", .{ .tab_id = tab, .selector = "#veil", .state = "hidden", .timeout_ms = 0 }, "\"verified\":true");
    try tools.check("browser_wait", .{ .tab_id = tab, .selector = "#missing", .state = "hidden", .timeout_ms = 0 }, "\"verified\":true");
    try tools.check("browser_wait", .{ .tab_id = tab, .selector = "#icon", .name = "Name" }, "INVALID_ARGS");
    try tools.check("browser_wait", .{ .tab_id = tab, .selector = "div >> ?", .timeout_ms = 0 }, "INVALID_SELECTOR");
    const name = try tools.ref(tab, "Name");
    const amount = try tools.ref(tab, "Amount");
    const pass = try tools.ref(tab, "Pass");
    const seats = try tools.ref(tab, "Seats");
    const button = try tools.ref(tab, "Click");
    const badge = try tools.ref(tab, "Badge");
    const bottom = try tools.ref(tab, "Bottom");
    const accept = try tools.ref(tab, "Accept");
    try tools.check("browser_extract", .{ .tab_id = tab, .selector = "article" }, "Scoped body\\nInside only");
    try tools.check("browser_extract", .{ .tab_id = tab, .selector = "button", .limit = 1 }, "\"next_offset\":1");
    const covered = try tools.ref(tab, "Under cover");
    const blocked = try tools.run("browser_click", .{ .tab_id = tab, .ref = covered, .timeout_ms = 0, .observe = .{ .selector = "#cover" } });
    for ([_][]const u8{ "\"ok\":false", "ELEMENT_OBSCURED", "\"text\":\"Overlay\"", "\"title\":\"Actions\"" }) |token| {
        try std.testing.expect(std.mem.indexOf(u8, blocked, token) != null);
    }
    const partial = try tools.run("browser_batch", .{ .tab_id = tab, .steps = .{ .{ .action = "click", .ref = covered, .timeout_ms = 0 }, .{ .action = "click", .ref = button } }, .observe = .{ .selector = "#cover" } });
    for ([_][]const u8{ "\"completed\":0", "\"failed_step\":1", "ELEMENT_OBSCURED", "\"text\":\"Overlay\"", "\"title\":\"Actions\"" }) |token| {
        try std.testing.expect(std.mem.indexOf(u8, partial, token) != null);
    }
    const airport = try tools.ref(tab, "Airport");
    const interrupted = try tools.ref(tab, "Interrupt");
    try tools.check("browser_batch", .{ .tab_id = tab, .steps = .{ .{ .action = "fill", .ref = name, .text = "Unexpected" }, .{ .action = "type", .ref = airport, .text = "a\n", .interval_ms = 25 } } }, "INVALID_ARGS");
    try tools.check("browser_fill", .{ .tab_id = tab, .ref = airport, .text = "SFO+", .interval_ms = 20, .observe = .{ .selector = "#suggestions", .role = "option", .text_limit = 0, .limit = 1 } }, "\"label\":\"Terminal\"");
    try tools.check("browser_fill", .{ .tab_id = tab, .ref = airport, .text = "上海 Café + 北京", .interval_ms = 5 }, "\"matched\":true");
    try tools.check("browser_fill", .{ .tab_id = tab, .ref = interrupted, .text = "ab", .interval_ms = 20 }, "SEQUENCE_INTERRUPTED");
    try tools.check("browser_inspect", .{ .tab_id = tab, .ref = try tools.ref(tab, "Unrelated") }, "\"value\":\"\"");
    try tools.check("browser_extract", .{ .tab_id = tab, .selector = "#results tr", .labels = true, .query = "out of 5" }, "$107");
    const linked = try tools.run("browser_extract", .{ .tab_id = tab, .selector = "#results tr", .links = true, .cells = true, .limit = 1 });
    try std.testing.expect(std.mem.indexOf(u8, linked, "\"cells\":[\"Port Bay\",\"\",\"$98\"]") != null);
    const row_type = struct { link_ref: []const u8 };
    const rows = try std.json.parseFromSliceLeaky(struct { extraction: struct { rows: []const row_type } }, ar, linked, .{ .ignore_unknown_fields = true });
    try tools.check("browser_inspect", .{ .tab_id = tab, .ref = rows.extraction.rows[0].link_ref }, "\"href\":\"/detail\"");
    const scoped = try tools.snapshot(.{ .tab_id = tab, .selector = "article" });
    try std.testing.expectEqual(@as(usize, 1), scoped.total_refs);
    try std.testing.expectEqualStrings("Scoped body\nInside only", scoped.text);
    const inside = try tools.snapshot(.{ .tab_id = tab, .scope_ref = scoped.refs[0].ref });
    try std.testing.expectEqualStrings("Inside only", inside.text);
    try tools.check("browser_snapshot", .{ .tab_id = tab, .selector = ".absent" }, "SELECTOR_NOT_FOUND");
    try tools.check("browser_focus", .{ .tab_id = tab, .ref = name }, "\"verified\":true");
    try tools.check("browser_inspect", .{ .tab_id = tab }, "\"value\":\"old\"");
    try tools.check("browser_check", .{ .tab_id = tab, .ref = accept, .checked = true }, "\"dispatched\":true");
    try tools.check("browser_check", .{ .tab_id = tab, .ref = accept, .checked = true }, "\"dispatched\":false");
    try tools.check("browser_check", .{ .tab_id = tab, .ref = accept, .checked = false }, "\"verified\":true");
    try tools.check("browser_batch", .{ .tab_id = tab, .steps = .{ .{ .action = "fill", .ref = name, .text = "Unexpected" }, .{ .action = "press", .key = "Ctrl+V" } } }, "CLIPBOARD_UNAVAILABLE");
    try tools.check("browser_batch", .{ .tab_id = tab, .steps = .{ .{ .action = "fill", .ref = name, .text = "Unexpected" }, .{ .action = "click", .ref = accept, .text = "stray" } } }, "INVALID_ARGS");
    try tools.check("browser_inspect", .{ .tab_id = tab, .ref = name }, "\"value\":\"old\"");
    try tools.check("browser_press", .{ .tab_id = tab, .keys = .{ "ArrowUp", "ArrowDown" }, .repeat = 4, .interval_ms = 40, .stop_when = .{ .name = "Step 3" } }, "\"pressed\":3");
    try tools.check("browser_press", .{ .tab_id = tab, .key = "ArrowDown", .stop_when = .{ .name = "Step 3" } }, "\"dispatched\":false");
    const data_file = try tools.ref(tab, "Data file");
    try tools.check("browser_read_data", .{ .tab_id = tab, .ref = data_file, .query = "third" }, "3,Third");
    try tools.check("browser_read_data", .{ .tab_id = tab, .ref = data_file, .origin = "https://other.example" }, "ORIGIN_CHANGED");
    try tools.check("browser_read_data", .{ .tab_id = tab, .ref = name }, "DATA_LINK_REQUIRED");
    const range = try tools.ref(tab, "Range");
    try tools.check("browser_select", .{ .tab_id = tab, .ref = range, .label = "Custom" }, "\"verified\":true");
    try tools.check("browser_select", .{ .tab_id = tab, .ref = range, .label = "All" }, "REF_NOT_FOUND");
    try tools.check("browser_inspect", .{ .tab_id = tab, .ref = try tools.ref(tab, "Range") }, "\"selected_index\":1");
    for ([_][]const u8{ "Wrong", "Changed", "Ambiguous" }) |label| {
        try tools.check("browser_select", .{ .tab_id = tab, .ref = try tools.ref(tab, label), .index = 1 }, "POSTCONDITION_NOT_MET");
    }
    try tools.check("browser_extract", .{ .tab_id = tab, .selector = "#changes" }, "\"text\":\"4\"");
    const delivery = try tools.ref(tab, "Delivery");
    const active = try tools.snapshot(.{ .tab_id = tab, .selector = "#filters", .active_only = true, .text_limit = 0 });
    try std.testing.expectEqual(2, active.refs.len);
    try std.testing.expectEqualStrings("Pickup", active.refs[0].label);
    try std.testing.expectEqualStrings("Newest", active.refs[1].label);
    try tools.check("browser_inspect", .{ .tab_id = tab, .ref = delivery }, "\"pressed\":\"false\"");
    try tools.check("browser_check", .{ .tab_id = tab, .ref = delivery, .checked = true, .observe = .{ .active_only = true, .selector = "#filters", .text_limit = 0 } }, "\"total_refs\":3");
    try tools.check("browser_check", .{ .tab_id = tab, .ref = delivery, .checked = true }, "\"dispatched\":false");
    try tools.check("browser_check", .{ .tab_id = tab, .ref = try tools.ref(tab, "Apply"), .checked = true }, "NOT_CHECKABLE");
    try tools.check("browser_check", .{ .tab_id = tab, .ref = delivery, .checked = false }, "\"verified\":true");
    try tools.check("browser_extract", .{ .tab_id = tab, .selector = "#toggles" }, "\"text\":\"2\"");
    const later = try tools.ref(tab, "Delayed action");
    try tools.check("browser_click", .{ .tab_id = tab, .ref = later, .timeout_ms = 0 }, "ELEMENT_DISABLED");
    try tools.check("browser_batch", .{ .tab_id = tab, .steps = .{
        .{ .action = "click", .ref = try tools.ref(tab, "Start delay") },
        .{ .action = "click", .ref = later, .timeout_ms = 3_000 },
    } }, "\"ok\":true");
    try tools.check("browser_extract", .{ .tab_id = tab, .selector = "#hits" }, "\"text\":\"1\"");
    for ([_][]const u8{ "Wrapped", "Linked filter" }) |label| {
        const styled = try tools.ref(tab, label);
        try tools.check("browser_check", .{ .tab_id = tab, .ref = styled, .checked = true, .timeout_ms = 0 }, "\"verified\":true");
        try tools.check("browser_check", .{ .tab_id = tab, .ref = styled, .checked = true, .timeout_ms = 0 }, "\"dispatched\":false");
    }
    for ([_][]const u8{ "Unsafe", "Shifting" }) |label| {
        try tools.check("browser_check", .{ .tab_id = tab, .ref = try tools.ref(tab, label), .checked = true, .timeout_ms = 0 }, "ELEMENT_OBSCURED");
    }
    try tools.check("browser_extract", .{ .tab_id = tab, .selector = "#ticks" }, "\"text\":\"2\"");
    const duplicate = try tools.ref(tab, "Duplicate");
    try tools.check("browser_select", .{ .tab_id = tab, .ref = duplicate, .label = "Alpha" }, "\"verified\":true");
    try tools.check("browser_select", .{ .tab_id = tab, .ref = duplicate, .label = "Beta" }, "AMBIGUOUS_OPTION");
    try tools.check("browser_select", .{ .tab_id = tab, .ref = duplicate, .value = "b2" }, "\"verified\":true");
    try tools.check("browser_inspect", .{ .tab_id = tab, .ref = duplicate }, "\"selected_index\":4");
    try tools.check("browser_select", .{ .tab_id = tab, .ref = duplicate, .index = 2, .mode = "add" }, "MULTI_SELECT_REQUIRED");
    const areas = try tools.ref(tab, "Areas");
    try tools.check("browser_inspect", .{ .tab_id = tab, .ref = areas }, "\"multiple\":true");
    try tools.check("browser_select", .{ .tab_id = tab, .ref = areas, .label = "Area B", .mode = "add" }, "\"verified\":true");
    try tools.check("browser_select", .{ .tab_id = tab, .ref = areas, .index = 1, .mode = "add" }, "\"dispatched\":false");
    try tools.check("browser_inspect", .{ .tab_id = tab, .ref = areas }, "\"selected_count\":2");
    try tools.check("browser_select", .{ .tab_id = tab, .ref = areas, .value = "a", .mode = "remove" }, "\"deselected\":");
    try tools.check("browser_select", .{ .tab_id = tab, .ref = areas, .index = 0, .mode = "remove" }, "\"dispatched\":false");
    try tools.check("browser_inspect", .{ .tab_id = tab, .ref = areas, .query = "Area B" }, "\"selected\":true");
    try tools.check("browser_select", .{ .tab_id = tab, .ref = areas, .label = "Area D", .mode = "add" }, "\"verified\":true");
    try tools.check("browser_select", .{ .tab_id = tab, .ref = areas, .index = 3 }, "\"dispatched\":true");
    try tools.check("browser_inspect", .{ .tab_id = tab, .ref = areas }, "\"selected_count\":1");
    try tools.check("browser_inspect", .{ .tab_id = tab, .ref = areas, .query = "Area B" }, "\"selected\":false");
    const tree = try std.json.parseFromSliceLeaky(std.json.Value, ar, try tools.run("browser_frames", .{ .tab_id = tab }), .{});
    const frame_id = tree.object.get("tree").?.object.get("childFrames").?.array.items[0].object.get("frame").?.object.get("id").?.string;
    const frame = (try tools.snapshot(.{ .tab_id = tab, .frame_id = frame_id, .bounds = true }));
    try std.testing.expect(frame.refs[0].bounds.?.x > 70);
    try tools.check("browser_click", .{ .tab_id = tab, .ref = frame.refs[0].ref }, "\"dispatched\":true");
    try tools.check("browser_type", .{ .tab_id = tab, .text = "Nested edit" }, "\"value\":\"Nested edit\"");
    try tools.check("browser_scroll", .{ .tab_id = tab, .ref = frame.refs[1].ref }, "\"ok\":true");
    const visible = try tools.snapshot(.{ .tab_id = tab, .frame_id = frame_id, .bounds = true, .viewport_only = true });
    try std.testing.expectEqual(@as(usize, 1), visible.refs.len);
    try std.testing.expectEqualStrings("Lower", visible.refs[0].label);
    try tools.check("browser_scroll", .{ .tab_id = tab, .ref = name }, "\"ok\":true");
    const path = try std.fs.path.join(ar, &.{ dir, "attachments" });
    try std.Io.Dir.cwd().createDirPath(io(), path);
    const file = try std.fs.path.join(ar, &.{ path, "example.txt" });
    try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = file, .data = "Fixture" });
    const run_json = try std.json.Stringify.valueAlloc(ar, .{ .ThreadID = "local", .State = "running", .Attachments = .{ .{ .id = "example", .name = "example.txt", .path = file, .sizeBytes = 7 }, .{ .id = "blocked", .name = "blocked", .path = dir } } }, .{});
    try h.d.store.upsertProject("browser-project", dir, "{}");
    try h.d.store.upsertThread("local", "browser-project", dir, 1, "hot", "", "{}", "{}");
    try h.d.store.upsertRun("browser-attachment-run", "local", "running", 1, run_json, "{}");
    const listed = try tools.run("browser_attachments", struct {}{});
    if (std.mem.indexOf(u8, listed, "example.txt") == null) std.debug.print("missing fixture metadata {s}\n", .{listed});
    try std.testing.expect(std.mem.indexOf(u8, listed, "example.txt") != null);
    try std.testing.expect(std.mem.indexOf(u8, listed, "blocked") == null and std.mem.indexOf(u8, listed, "path") == null);
    try h.expectCall("browser.call_tool", "{\"ThreadID\":\"other\",\"name\":\"browser_attachments\",\"args\":{}}", &.{"\"attachments\":[]"});
    const origin = url[0 .. url.len - 1];
    try tools.check("browser_upload", .{ .tab_id = tab, .origin = origin, .attachment_id = "blocked" }, "ATTACHMENT_NOT_AVAILABLE");
    try tools.check("browser_upload", .{ .tab_id = tab, .origin = origin, .attachment_id = "example", .selector = "input" }, "FILE_INPUT_REQUIRED");
    try tools.check("browser_upload", .{ .tab_id = tab, .origin = "https://example.org", .attachment_id = "example" }, "ORIGIN_CHANGED");
    const pick_file = try tools.ref(tab, "File picker");
    try tools.check("browser_wait", .{ .tab_id = tab, .event = "file_picker", .timeout_ms = 0 }, "WAIT_TIMEOUT");
    try tools.check("browser_click", .{ .tab_id = tab, .ref = pick_file }, "\"ok\":true");
    try tools.check("browser_wait", .{ .tab_id = tab, .event = "file_picker" }, "\"verified\":true");
    const picker = try tools.pendingId(tab, "file_picker");
    try tools.check("browser_dialog", .{ .tab_id = tab, .id = picker, .kind = "file_picker", .accept = true }, "INVALID_ARGS");
    try tools.check("browser_dialog", .{ .tab_id = tab, .id = picker, .kind = "file_picker", .accept = false }, "\"ok\":true");
    try tools.check("browser_click", .{ .tab_id = tab, .ref = pick_file }, "\"ok\":true");
    try tools.check("browser_wait", .{ .tab_id = tab, .event = "file_picker" }, "\"verified\":true");
    const picker2 = try tools.pendingId(tab, "file_picker");
    try tools.check("browser_upload", .{ .tab_id = tab, .origin = origin, .attachment_id = "example", .picker_id = picker }, "FILE_PICKER_CLOSED");
    try tools.check("browser_upload", .{ .tab_id = tab, .origin = origin, .attachment_id = "example", .picker_id = picker2 }, "\"dispatched\":true");
    try tools.check("browser_snapshot", .{ .tab_id = tab }, "\"title\":\"Attached 7\"");
    try tools.check("browser_upload", .{ .tab_id = tab, .origin = origin, .attachment_id = "example" }, "\"dispatched\":true");
    const rename = try tools.ref(tab, "Rename");
    try tools.check("browser_batch", .{ .tab_id = tab, .steps = .{ .{ .action = "click", .ref = rename }, .{ .action = "wait", .event = "dialog" } } }, "\"completed\":2");
    const dialog_id = try tools.pendingId(tab, "pending_dialog");
    try tools.check("browser_dialog", .{ .tab_id = tab, .id = dialog_id, .accept = true, .text = "Dialog result" }, "\"ok\":true");
    try tools.check("browser_snapshot", .{ .tab_id = tab }, "\"title\":\"Dialog result\"");
    const sync = try tools.run("browser_click", .{ .tab_id = tab, .ref = try tools.ref(tab, "Confirm now") });
    try std.testing.expect(std.mem.indexOf(u8, sync, "DIALOG_OPEN") != null or std.mem.indexOf(u8, sync, "\"ok\":true") != null);
    try tools.check("browser_wait", .{ .tab_id = tab, .event = "dialog" }, "\"verified\":true");
    const confirmation = try tools.pendingId(tab, "pending_dialog");
    try tools.check("browser_press", .{ .tab_id = tab, .key = "Enter" }, "DIALOG_OPEN");
    try tools.check("browser_dialog", .{ .tab_id = tab, .id = confirmation, .accept = true }, "\"ok\":true");
    try tools.check("browser_snapshot", .{ .tab_id = tab }, "\"title\":\"Sync confirmed\"");
    try tools.check("browser_wait", .{ .tab_id = tab, .event = "dialog", .timeout_ms = 0 }, "WAIT_TIMEOUT");
    try tools.check("browser_dialog", .{ .tab_id = tab, .id = confirmation, .accept = true }, "DIALOG_NOT_PENDING");
    try tools.check("browser_click", .{ .tab_id = tab, .ref = try tools.ref(tab, "Icon"), .observe = struct {}{} }, "\"title\":\"Icon clicked\"");
    const deferred = try tools.ref(tab, "Deferred");
    try tools.check("browser_select", .{ .tab_id = tab, .ref = deferred, .index = 0, .timeout_ms = 0 }, "OPTION_NOT_FOUND");
    try tools.check("browser_batch", .{ .tab_id = tab, .steps = .{ .{ .action = "click", .ref = try tools.ref(tab, "Load options") }, .{ .action = "select", .ref = deferred, .value = "loaded" } } }, "\"completed\":2");
    try tools.check("browser_inspect", .{ .tab_id = tab, .ref = deferred }, "\"selected_value\":\"loaded\"");
    try tools.check("browser_snapshot", .{ .tab_id = tab }, "\"title\":\"Deferred 1\"");
    try tools.check("browser_click", .{ .tab_id = tab, .ref = try tools.ref(tab, "Download file") }, "\"ok\":true");
    try tools.check("browser_wait", .{ .tab_id = tab, .event = "download_complete", .timeout_ms = 5000 }, "\"verified\":true");
    try tools.check("browser_status", struct {}{}, "export.tsv");
    try tools.check("browser_press", .{ .tab_id = tab, .ref = name, .keys = .{ "=", "(", "1", "+", "1", ")" }, .observe = .{ .values = true } }, "\"observation\":");
    try tools.check("browser_fill", .{ .tab_id = tab, .ref = name, .text = "Cleared", .observe = .{ .selector = ".missing" } }, "\"observation\":{\"errorCode\":\"SELECTOR_NOT_FOUND\"}");
    try tools.check("browser_batch", .{ .tab_id = tab, .steps = .{ .{ .action = "press", .key = "ArrowDown", .stop_when = .{ .name = "Step 3" } }, .{ .action = "click", .ref = bottom } }, .observe = .{ .screenshot = true } }, "\"completed\":1");
    const box = (try tools.snapshot(.{ .tab_id = tab, .name = "Drag area", .bounds = true })).refs[0].bounds.?;
    if (box.width != 300) {
        const metrics = try tools.cdp(tab, "Page.getLayoutMetrics", .{});
        std.debug.print("Bounds {}. CDP {s}\n", .{ box, try std.json.Stringify.valueAlloc(ar, metrics, .{}) });
    }
    try std.testing.expectEqual(@as(f64, 300), box.width);
    try tools.check("browser_fill", .{ .tab_id = tab, .ref = name, .text = "Kephal 名字" }, "\"matched\":true");
    try tools.check("browser_fill", .{ .tab_id = tab, .ref = name, .text = "" }, "\"matched\":true");
    try tools.check("browser_fill", .{ .tab_id = tab, .ref = amount, .text = "25000" }, "\"value\":\"25000\"");
    try tools.check("browser_fill", .{ .tab_id = tab, .ref = pass, .text = "PrivateFixture" }, "\"redacted\":true");
    const safe = try tools.run("browser_snapshot", .{ .tab_id = tab, .values = true });
    try std.testing.expect(std.mem.indexOf(u8, safe, "PrivateFixture") == null);
    try tools.check("browser_select", .{ .tab_id = tab, .ref = seats, .label = "Second" }, "ELEMENT_DISABLED");
    try tools.check("browser_select", .{ .tab_id = tab, .ref = seats, .value = "c" }, "\"verified\":true");
    try tools.check("browser_inspect", .{ .tab_id = tab, .ref = seats }, "\"value\":\"Third\"");
    try tools.check("browser_click", .{ .tab_id = tab, .ref = button, .count = 2 }, "\"ok\":true");
    try tools.check("browser_snapshot", .{ .tab_id = tab }, "\"title\":\"Double\"");
    try tools.check("browser_click", .{ .tab_id = tab, .ref = badge }, "\"ok\":true");
    try tools.check("browser_snapshot", .{ .tab_id = tab }, "\"title\":\"Partial\"");
    try tools.check("browser_press", .{ .tab_id = tab, .key = "ArrowRight" }, "\"ok\":true");
    try tools.check("browser_snapshot", .{ .tab_id = tab }, "\"title\":\"Moved\"");
    try tools.check("browser_drag", .{ .tab_id = tab, .x = box.x + 20, .y = box.y + 20, .to_x = box.x + 180, .to_y = box.y + 60 }, "\"ok\":true");
    try tools.check("browser_snapshot", .{ .tab_id = tab }, "\"title\":\"Dragged\"");
    try tools.check("browser_scroll", .{ .tab_id = tab, .ref = bottom }, "\"ok\":true");
    try tools.check("browser_snapshot", .{ .tab_id = tab, .viewport_only = true, .bounds = true }, "\"label\":\"Bottom\"");
    try tools.check("browser_batch", .{ .tab_id = tab, .steps = .{ .{ .action = "fill", .ref = name, .text = "After" }, .{ .action = "select", .ref = seats, .index = 3 }, .{ .action = "click", .ref = bottom }, .{ .action = "wait", .name = "Not present", .timeout_ms = 0 }, .{ .action = "fill", .ref = name, .text = "Wrong" } } }, "\"failed_step\":4");
    try tools.check("browser_inspect", .{ .tab_id = tab, .ref = name }, "\"value\":\"After\"");
    try tools.check("browser_snapshot", .{ .tab_id = tab }, "\"title\":\"Bottom\"");
}

test "browser native MCP observes navigation and selects distant items in listboxes and dropdowns" {
    const engine = std.mem.span(std.c.getenv("KEPHAL_TEST_BROWSER_ENGINE") orelse return error.SkipZigTest);
    if (engine.len == 0) return error.SkipZigTest;
    const a = std.testing.allocator;
    const dir = @import("../../test_tmp.zig").path("browser-options");
    try std.Io.Dir.cwd().createDirPath(io(), dir);
    defer std.Io.Dir.cwd().deleteTree(io(), dir) catch {};
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    var rows: std.ArrayList(u8) = .empty;
    for (0..1000) |i| {
        const option = try std.fmt.allocPrint(ar, "<option value=v{d}>{d} Example</option>", .{ i, 1000 + i });
        try rows.appendSlice(ar, option);
    }
    var form: LocalForm = .{
        .html =
        \\<!doctype html><title>Index</title><h1>Start</h1>
        \\<base href="/nested/"><a role="menuitem" href="../options" target="_blank">New window</a>
        \\<div style="height:612px"></div><input type=checkbox aria-label="Behind footer">
        \\<div style="height:1280px" id="detail"></div>
        \\<div style="position:fixed;inset:auto 0 0;height:148px;background:black"></div>
        ,
        .options_html = try std.fmt.allocPrint(ar,
            \\<!doctype html><meta http-equiv="Content-Security-Policy" content="script-src 'none'"><title>Catalog</title>
            \\<select aria-label="Dropdown">{s}</select>
            \\<div style="height:1760px"></div><select size=6 aria-label="List"><optgroup label="Codes">{s}</optgroup></select>
        , .{ rows.items, rows.items }),
    };
    const server = try http.LoopbackServer.start(a, &form, LocalForm.handle);
    defer server.stop();
    var h = try Harness.init(a, dir);
    defer h.deinit();
    const bm = &h.subs.browser;
    const bin = try a.dupe(u8, engine);
    a.free(bm.engine_bin);
    bm.engine_bin = bin;
    const url = try std.fmt.allocPrint(ar, "http://127.0.0.1:{d}/", .{server.port});
    const options_url = try std.mem.concat(ar, u8, &.{ url, "options" });
    const tools: NativeTools = .{ .harness = &h, .arena = ar };
    const opened = try tools.run("browser_open", .{ .url = url, .timeout_ms = 5000, .observe = struct {}{} });
    if (std.mem.indexOf(u8, opened, "\"tab_id\":") == null) std.debug.print("Open failed {s}\n", .{opened});
    const tab = (try std.json.parseFromSliceLeaky(struct { tab_id: u64 }, ar, opened, .{ .ignore_unknown_fields = true })).tab_id;
    try std.testing.expect(std.mem.indexOf(u8, opened, "\"title\":\"Index\"") != null);
    const hidden = try tools.ref(tab, "Behind footer");
    try tools.check("browser_check", .{ .tab_id = tab, .ref = hidden, .checked = true, .timeout_ms = 0 }, "ELEMENT_OBSCURED");
    try tools.check("browser_check", .{ .tab_id = tab, .ref = hidden, .checked = true }, "\"verified\":true");
    const link = try tools.ref(tab, "New window");
    try tools.check("browser_open", .{ .tab_id = tab, .ref = hidden }, "LINK_REQUIRED");
    try tools.check("browser_open", .{ .tab_id = tab, .ref = link, .url = url }, "INVALID_ARGS");
    try tools.check("browser_click", .{ .tab_id = tab, .ref = link }, "\"dispatched\":true");
    try tools.check("browser_wait", .{ .tab_id = tab, .event = "popup" }, "\"verified\":true");
    try tools.check("browser_status", struct {}{}, "\"last_blocked_popup_url\"");
    try tools.check("browser_open", .{ .tab_id = tab, .ref = link, .observe = struct {}{}, .timeout_ms = 5000 }, "\"title\":\"Catalog\"");
    try tools.check("browser_close", .{ .tab_id = tab + 1 }, "\"ok\":true");
    try tools.check("browser_navigate", .{ .tab_id = tab, .url = try std.mem.concat(ar, u8, &.{ url, "#detail" }), .timeout_ms = 2000, .observe = struct {}{} }, "\"title\":\"Index\"");
    try tools.check("browser_wait", .{ .tab_id = tab, .url_contains = "/#detail", .timeout_ms = 0 }, "\"verified\":true");
    try tools.check("browser_navigate", .{ .tab_id = tab, .url = options_url, .timeout_ms = 5000, .observe = struct {}{} }, "\"title\":\"Catalog\"");
    const list = try tools.ref(tab, "List");
    const dropdown = try tools.ref(tab, "Dropdown");
    try tools.check("browser_inspect", .{ .tab_id = tab, .ref = list, .query = "V46", .limit = 2 }, "\"next_offset\":461");
    try tools.check("browser_inspect", .{ .tab_id = tab, .ref = list, .query = "1462" }, "\"index\":462");
    for ([_][]const u8{ list, dropdown }) |control| {
        try tools.check("browser_select", .{ .tab_id = tab, .ref = control, .value = "v462" }, "\"verified\":true");
        try tools.check("browser_inspect", .{ .tab_id = tab, .ref = control, .limit = 1 }, "\"selected_index\":462");
        try tools.check("browser_select", .{ .tab_id = tab, .ref = control, .index = 462 }, "\"dispatched\":false");
    }
    try tools.check("browser_navigate", .{ .tab_id = tab, .action = "back", .timeout_ms = 5000, .observe = struct {}{} }, "\"title\":\"Index\"");
    try tools.check("browser_select", .{ .tab_id = tab, .ref = list, .index = 462 }, "REF_NOT_FOUND");

    // Terminate only this fixture's isolated CEF sidecar. An old in-flight
    // sequence must never deliver a key to a replacement renderer.
    const stale = try tools.ref(tab, "New window");
    const old_generation = blk: {
        bm.mu.lockUncancelable(io());
        defer bm.mu.unlock(io());
        const conn = if (bm.control_conn) |*c| c else return error.NoEngine;
        try conn.writeAll("{\"type\":\"shutdown\"}\n");
        break :blk bm.engine_generation;
    };
    for (0..500) |_| {
        bm.mu.lockUncancelable(io());
        const stopped = bm.engine_generation != old_generation;
        bm.mu.unlock(io());
        if (stopped) break;
        sleepMs(10);
    } else return error.EngineDidNotStop;
    try tools.check("browser_snapshot", .{ .tab_id = tab }, "TAB_NEEDS_RELOAD");
    try tools.check("browser_status", struct {}{}, "\"needs_reload\":true");
    try tools.check("browser_navigate", .{ .tab_id = tab, .action = "back" }, "TAB_NEEDS_RELOAD");
    try tools.check("browser_open", .{ .url = options_url, .observe = struct {}{}, .timeout_ms = 5000 }, "\"title\":\"Catalog\"");
    try tools.check("browser_click", .{ .tab_id = tab, .ref = stale }, "TAB_NEEDS_RELOAD");
    try tools.check("browser_navigate", .{ .tab_id = tab, .action = "reload", .observe = struct {}{}, .timeout_ms = 5000 }, "\"title\":\"Index\"");
    try tools.check("browser_click", .{ .tab_id = tab, .ref = stale }, "REF_NOT_FOUND");
    try std.testing.expectError(error.EngineInterrupted, bm.cdpToolCallAlloc(tab, "Input.insertText", "{\"text\":\"wrong renderer\"}", 300, old_generation, 0));
    try tools.check("browser_wait", .{ .tab_id = tab, .name = "New window" }, "\"verified\":true");
}
