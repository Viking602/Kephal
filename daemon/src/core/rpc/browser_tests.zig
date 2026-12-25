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
