//! Daemon-side Browser Coordinator:
//! - Locates bundled pure-Zig CEF 158 sidecar across macOS (`../Helpers/Kephal Browser Engine.app/...`),
//!   Linux (`Kephal Browser Engine/kephal-browser-engine`), and Windows (`Kephal Browser Engine\kephal-browser-engine.exe`)
//! - Spawns sidecar (`--socket <sock> --profile <dir>/browser-profile`)
//! - Waits for `"listening\n"` and connects AF_UNIX NDJSON Control Plane (`role: "control"`)
//! - Reads live engine events on a background reader thread: tab updates, prompts
//!   (dialogs, permissions), find results, and downloads
//! - Enforces URL policy gate & manages tabs (`open_tab`, `navigate`, `close_tab`, `focus_tab`, `set_visible_tabs`)
//! - Keeps the browser library (bookmarks, history, pinned tabs, remembered media
//!   permissions) in "<data_dir>/browser/state.json", with the file name and keys of the Go app
//! - Calls the notify hook after each engine event (without "mu"), so the daemon can tell
//!   the GUI ("browser.updated")
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("shared");
const app_proxy = @import("../net/proxy.zig");
const workspace = @import("../workspace/workspace.zig");
const Allocator = std.mem.Allocator;

pub const ResidencyPhase = enum { active, hidden, frozen, hibernated };

pub const BrowserTabState = struct {
    tab_id: u64,
    thread_id: []u8,
    url: []u8,
    title: []u8,
    favicon: []u8 = &.{},
    loading: bool = false,
    can_go_back: bool = false,
    can_go_forward: bool = false,
    zoom: f64 = 1.0,
    cursor: []u8 = &.{},
    fullscreen: bool = false,
    muted: bool = false,
    load_error: []u8,
    phase: ResidencyPhase = .active,
    pinned: bool = false,
    /// False for a restored pinned tab until the engine opens it.
    in_engine: bool = true,
    /// A disconnected automation tab has history metadata, but no renderer.
    /// Wait for an explicit navigation before loading its last address again.
    needs_reload: bool = false,
    // The engine uses this flag to keep agent popups and remembered media
    // permissions separate from explicit desktop gestures.
    agent_driven: bool = false,
    opener_tab_id: u64 = 0,
    last_blocked_popup_url: []u8 = &.{},
    find_query: []u8 = &.{},
    find_count: u32 = 0,
    find_active: u32 = 0,
    /// Pending prompts, as the JSON objects that the engine sent. Empty when none.
    dialog_id: u64 = 0,
    dialog_json: []u8 = &.{},
    permission_id: u64 = 0,
    permission_json: []u8 = &.{},
    /// The open page context menu and file chooser, as the JSON objects that the
    /// engine sent. Empty when none.
    context_menu_id: u64 = 0,
    context_menu_json: []u8 = &.{},
    file_picker_id: u64 = 0,
    file_picker_json: []u8 = &.{},
    /// Guarded by BrowserManager.mu. Never interleave focus and input on one tab.
    tool_busy: bool = false,
    /// Read-only capture is allowed while a timed action is waiting. It never
    /// steals the action lock and is limited to one outstanding screenshot.
    capture_busy: bool = false,
    control_epoch: u64 = 0,
    refs: @import("automation.zig").Refs = .{},

    fn deinit(t: *BrowserTabState, a: Allocator) void {
        t.refs.clear(a);
        a.free(t.thread_id);
        a.free(t.url);
        a.free(t.title);
        a.free(t.favicon);
        a.free(t.cursor);
        a.free(t.load_error);
        a.free(t.find_query);
        a.free(t.dialog_json);
        a.free(t.permission_json);
        a.free(t.context_menu_json);
        a.free(t.file_picker_json);
        a.free(t.last_blocked_popup_url);
    }

    fn clearDialog(t: *BrowserTabState, a: Allocator) void {
        a.free(t.dialog_json);
        t.dialog_json = &.{};
        t.dialog_id = 0;
    }

    fn clearPermission(t: *BrowserTabState, a: Allocator) void {
        a.free(t.permission_json);
        t.permission_json = &.{};
        t.permission_id = 0;
    }

    fn clearContextMenu(t: *BrowserTabState, a: Allocator) void {
        a.free(t.context_menu_json);
        t.context_menu_json = &.{};
        t.context_menu_id = 0;
    }

    fn clearFilePicker(t: *BrowserTabState, a: Allocator) void {
        a.free(t.file_picker_json);
        t.file_picker_json = &.{};
        t.file_picker_id = 0;
    }
};

/// A permission prompt as the engine sends it ("permission_request").
pub const PermissionPrompt = struct {
    id: u64 = 0,
    origin: []const u8 = "",
    top_origin: []const u8 = "",
    kinds: []const []const u8 = &.{},
    is_media: bool = false,
};

/// One download. "json" is the engine "file" object, sent to the GUI as is.
pub const Download = struct {
    id: []u8,
    tab_id: u64,
    state: []u8,
    path: []u8,
    json: []u8,

    fn deinit(d: *Download, a: Allocator) void {
        a.free(d.id);
        a.free(d.state);
        a.free(d.path);
        a.free(d.json);
    }

    fn isActive(d: Download) bool {
        return std.mem.eql(u8, d.state, "waiting") or std.mem.eql(u8, d.state, "pending") or std.mem.eql(u8, d.state, "paused");
    }
};

pub const Bookmark = struct { url: []u8, title: []u8 };
pub const HistoryEntry = struct { url: []u8, title: []u8, visited_at: []u8, visits: i64 };

/// Called on the reader thread after an engine event changed the state. "mu" is not held.
pub const NotifyFn = *const fn (ctx: *anyopaque) void;

const max_history = 1000;
const max_downloads = 200;
const pdf_timeout_ms: i64 = 60_000;
const cdp_timeout_ms: i64 = 20_000;

/// Zoom levels of the zoom buttons (the steps of the Go app).
const zoom_steps = [_]f64{
    0.10, 0.15, 0.20, 0.25, 0.33, 0.50, 0.67, 0.75, 0.80, 0.90, 1.00,  1.10,
    1.25, 1.50, 1.75, 2.00, 2.50, 3.00, 4.00, 5.00, 6.00, 7.50, 10.00,
};

pub fn stepZoom(current: f64, dir: i32) f64 {
    if (dir == 0) return 1.0;
    const cur = if (std.math.isFinite(current) and current > 0) current else 1.0;
    if (dir > 0) {
        for (zoom_steps) |s| if (s > cur + 0.005) return s;
        return zoom_steps[zoom_steps.len - 1];
    }
    var i: usize = zoom_steps.len;
    while (i > 0) {
        i -= 1;
        if (zoom_steps[i] < cur - 0.005) return zoom_steps[i];
    }
    return zoom_steps[0];
}

pub fn isUrlAllowed(url: []const u8) bool {
    if (url.len == 0) return false;
    if (std.mem.startsWith(u8, url, "https://") or std.mem.startsWith(u8, url, "http://")) return true;
    if (shared.origin.isLocalFileUrl(url)) return true;
    if (std.mem.startsWith(u8, url, "kephal-preview://")) return true;
    if (std.ascii.eqlIgnoreCase(url, "about:blank")) return true;
    return false;
}

/// "scheme://host[:port]" of an http(s) URL without credentials, else "".
/// The same rule as the engine (browser-engine/src/policy.zig sitePermissionOrigin).
/// A closed tab that browser.reopen_tab can open again (Go savedTab).
const ClosedTab = struct {
    thread_id: []u8,
    url: []u8,
    pinned: bool,

    fn deinit(c: ClosedTab, a: Allocator) void {
        a.free(c.thread_id);
        a.free(c.url);
    }
};

/// Go keeps the 25 newest closed tabs of each session.
const max_closed_tabs_per_thread = 25;

/// The page context menu commands that the engine accepts (Go ContextMenuAction).
const context_menu_commands = [_][]const u8{ "dismiss", "open_link", "open_image", "inspect", "save_link", "save_image", "undo", "redo", "cut", "paste", "selectAll" };

/// The engine language tag for an app language preference ("zh-Hans" gives
/// "zh-CN", "en" gives "en-US"). Empty for an unknown language.
pub fn languageTagFor(pref: []const u8) []const u8 {
    if (std.ascii.startsWithIgnoreCase(pref, "zh")) return "zh-CN";
    if (std.ascii.startsWithIgnoreCase(pref, "en")) return "en-US";
    return "";
}

/// Resolve the main UI language from persisted prefs (`layout.json` / `prefs.json`)
/// so Chromium's Accept-Language and locale match the app language.
fn persistedLanguageTag(a: Allocator, io: std.Io, data_dir: []const u8) []const u8 {
    for ([_][]const u8{ "layout.json", "prefs.json" }) |fname| {
        const p = std.fs.path.join(a, &.{ data_dir, fname }) catch continue;
        defer a.free(p);
        const raw = std.Io.Dir.cwd().readFileAlloc(io, p, a, .limited(256 * 1024)) catch continue;
        defer a.free(raw);
        const parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch continue;
        defer parsed.deinit();
        if (parsed.value != .object) continue;
        const lv = parsed.value.object.get("Language") orelse continue;
        if (lv != .string) continue;
        const tag = languageTagFor(lv.string);
        if (tag.len > 0) return tag;
    }
    return "";
}

pub const siteOrigin = @import("shared").origin.httpOrigin;

fn isHistoryUrl(url: []const u8) bool {
    return siteOrigin(url).len > 0;
}

fn replaceOwned(a: Allocator, slot: *[]u8, value: []const u8) !void {
    if (std.mem.eql(u8, slot.*, value)) return;
    const copy = try a.dupe(u8, value);
    a.free(slot.*);
    slot.* = copy;
}

fn mediaPermissionKeyAlloc(a: Allocator, origin: []const u8, kind: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "media|{s}|{s}", .{ origin, kind });
}

fn canRememberPermission(p: PermissionPrompt) bool {
    return p.is_media and p.kinds.len > 0 and p.origin.len > 0 and std.mem.eql(u8, p.origin, p.top_origin);
}

/// An engine event line. Unknown fields are ignored.
const EngineEvent = struct {
    request_id: u64 = 0,
    ok: bool = false,
    result: shared.protocol.V1Raw = .{ .bytes = "{}" },
    type: []const u8 = "",
    tab_id: u64 = 0,
    background: bool = false,
    url: []const u8 = "",
    id: u64 = 0,
    count: u32 = 0,
    active_match: u32 = 0,
    cursor: []const u8 = "",
    tab: ?struct {
        tab_id: u64 = 0,
        url: []const u8 = "",
        title: []const u8 = "",
        favicon: []const u8 = "",
        loading: bool = false,
        can_go_back: bool = false,
        can_go_forward: bool = false,
        zoom: f64 = 1.0,
        cursor: []const u8 = "",
        fullscreen: bool = false,
        muted: bool = false,
        load_error: []const u8 = "",
    } = null,
    dialog: ?std.json.Value = null,
    request: ?std.json.Value = null,
    file: ?std.json.Value = null,
    context_menu: ?std.json.Value = null,
    file_picker: ?std.json.Value = null,
};

/// The browser library file. The keys match the Go app ("browser/state.json").
const PersistedState = struct {
    history: []const struct { url: []const u8 = "", title: []const u8 = "", visited_at: []const u8 = "", visits: i64 = 0 } = &.{},
    permissions: ?std.json.ArrayHashMap(bool) = null,
    bookmarks: []const struct { url: []const u8 = "", title: []const u8 = "" } = &.{},
    sessions: ?std.json.ArrayHashMap([]const struct {
        url: []const u8 = "",
        title: []const u8 = "",
        pinned: bool = false,
        agent_driven: bool = false,
        user_control: bool = false,
    }) = null,
};

/// RFC 3339 UTC time ("2026-01-02T03:04:05Z") for epoch seconds.
const rfc3339Alloc = @import("shared").time.rfc3339Alloc;

fn defaultDownloadsDirAlloc(a: Allocator) ![]u8 {
    const home_var = if (builtin.os.tag == .windows) "USERPROFILE" else "HOME";
    const home = std.c.getenv(home_var) orelse return a.dupe(u8, "");
    const h = std.mem.span(home);
    if (h.len == 0) return a.dupe(u8, "");
    return std.fs.path.join(a, &.{ h, "Downloads" });
}

/// A free path in "dir" for a file named like "suggested" ("name (2).ext" when taken).
fn uniqueFilePathAlloc(a: Allocator, io: std.Io, dir: []const u8, suggested: []const u8) ![]u8 {
    var name = suggested;
    if (std.mem.lastIndexOfAny(u8, name, "/\\")) |i| name = name[i + 1 ..];
    name = std.mem.trim(u8, name, " .\t\r\n");
    if (name.len == 0) name = "download";
    const ext = std.fs.path.extension(name);
    const stem = name[0 .. name.len - ext.len];
    var n: usize = 1;
    while (n < 1000) : (n += 1) {
        const file = if (n == 1) try a.dupe(u8, name) else try std.fmt.allocPrint(a, "{s} ({d}){s}", .{ stem, n, ext });
        defer a.free(file);
        const p = try std.fs.path.join(a, &.{ dir, file });
        std.Io.Dir.cwd().access(io, p, .{}) catch |err| switch (err) {
            error.FileNotFound => return p,
            else => {
                a.free(p);
                return err;
            },
        };
        a.free(p);
    }
    return error.PathAlreadyExists;
}

/// Opens "target" with the desktop handler (a file, or a folder for "reveal").
fn openWithSystem(a: Allocator, target: []const u8) !void {
    const owned = try a.dupe(u8, target);
    errdefer a.free(owned);
    const th = try std.Thread.spawn(.{}, runOpener, .{ a, owned });
    th.detach();
}

fn browserEngineEnvironment(a: Allocator, inherited: std.process.Environ) !std.process.Environ.Map {
    var env = try inherited.createMap(a);
    errdefer env.deinit();
    for ([_][]const u8{
        "CLAUDECODE",
        "CODEX_THREAD_ID",
        "KEPHAL_WORKSPACE_TOKEN",
        "KEPHAL_THREAD_ID",
        "OSC7577_TOKEN",
    }) |key| {
        _ = env.swapRemove(key);
    }
    // The engine loads GTK, NSS and other libraries of the Kephal package.
    try workspace.putWrapperEnviron(&env);
    return env;
}

fn runOpener(a: Allocator, target: []u8) void {
    defer a.free(target);
    const prog = switch (builtin.os.tag) {
        .macos => "open",
        .windows => "explorer",
        else => "xdg-open",
    };
    const io = workspace.sharedProcIo();
    var child = std.process.spawn(io, .{
        .argv = &.{ prog, target },
        .create_no_window = true,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return;
    _ = child.wait(io) catch {};
}

pub const BrowserManager = struct {
    allocator: Allocator,
    mu: std.Io.Mutex = .init,
    /// Serializes engine start, so two callers do not spawn two engines.
    start_mu: std.Io.Mutex = .init,
    data_dir: []u8 = &.{},
    self_exe: []u8 = &.{},
    engine_bin: []u8 = &.{},
    socket_path: []u8 = &.{},
    last_error: []u8 = &.{},
    engine_pid: u32 = 0,
    child: ?std.process.Child = null,
    control_conn: ?shared.local_stream.Conn = null,
    engine_generation: u64 = 0,
    reader_stop: std.atomic.Value(bool) = .init(false),
    reader_thread: ?std.Thread = null,
    revision: u64 = 0,
    next_tab_id: u64 = 1,
    tabs: std.ArrayList(BrowserTabState) = .empty,
    control: @import("handoff.zig").Control = .{},
    /// The tabs that the GUI shows (browser.visible), or null before the
    /// first report: then every tab is visible.
    visible_tabs: ?std.AutoArrayHashMapUnmanaged(u64, void) = null,
    /// The desktop has one foreground conversation and one active page.
    /// Only tool workers take reveal_mu, never the actor or engine reader.
    watch_thread_id: []u8 = &.{},
    reveal_mu: std.Io.Mutex = .init,
    next_reveal: u64 = 1,
    reveal: ?shared.protocol.BrowserReveal = null,
    /// CDP replies from the engine ("cdp_response"), guarded by "mu". "cdp_cv" wakes
    /// the "cdpCallAlloc" waiters.
    cdp_cv: std.Io.Condition = .init,
    next_cdp_request: u64 = 1,
    cdp_pending: std.AutoHashMapUnmanaged(u64, ?CdpReply) = .empty,
    /// Newest first. Kept in memory only; a download that ends stays in the list.
    downloads: std.ArrayList(Download) = .empty,
    next_local_download: u64 = 1,
    /// The folder for downloads and saved PDFs. Empty: downloads wait for a path.
    downloads_dir: []u8 = &.{},
    /// Library, newest first. Saved to "<data_dir>/browser/state.json".
    bookmarks: std.ArrayList(Bookmark) = .empty,
    history: std.ArrayList(HistoryEntry) = .empty,
    /// "media|<origin>|<kind>" -> allow. A prompt whose kinds all have a decision
    /// gets that answer without the GUI.
    remembered: std.StringArrayHashMapUnmanaged(bool) = .empty,
    /// Recently closed tabs, oldest first, for browser.reopen_tab. Kept in memory only.
    closed_tabs: std.ArrayList(ClosedTab) = .empty,
    notify_ctx: ?*anyopaque = null,
    notify_fn: ?NotifyFn = null,

    pub const CdpReply = struct {
        request_id: u64,
        ok: bool,
        /// JSON: the CDP result when ok, else the CDP error.
        result: []u8,
    };

    fn isConnected(self: *const BrowserManager) bool {
        return self.control_conn != null;
    }

    fn setLastError(self: *BrowserManager, msg: []const u8) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        replaceOwned(self.allocator, &self.last_error, msg) catch {};
        self.revision += 1;
    }

    pub fn init(a: Allocator, data_dir: []const u8, self_exe: []const u8) !BrowserManager {
        var bm: BrowserManager = .{
            .allocator = a,
            .data_dir = try a.dupe(u8, data_dir),
            .self_exe = try a.dupe(u8, self_exe),
        };
        bm.engine_bin = discoverBundledEngineAlloc(a, self_exe) catch try a.dupe(u8, "");
        bm.downloads_dir = defaultDownloadsDirAlloc(a) catch try a.dupe(u8, "");
        bm.loadPersisted();
        return bm;
    }

    pub fn deinit(self: *BrowserManager) void {
        const a = self.allocator;
        self.disconnectEngine();
        if (self.child) |*ch| {
            ch.kill(std.Io.Threaded.global_single_threaded.io());
            self.child = null;
            app_proxy.noteEngineStopped();
        }
        self.cdp_pending.deinit(a);
        self.control.deinit(a);
        for (self.tabs.items) |*t| t.deinit(a);
        self.tabs.deinit(a);
        for (self.downloads.items) |*d| d.deinit(a);
        self.downloads.deinit(a);
        for (self.bookmarks.items) |b| {
            a.free(b.url);
            a.free(b.title);
        }
        self.bookmarks.deinit(a);
        for (self.history.items) |h| freeHistory(a, h);
        self.history.deinit(a);
        for (self.remembered.keys()) |k| a.free(k);
        self.remembered.deinit(a);
        for (self.closed_tabs.items) |c| c.deinit(a);
        self.closed_tabs.deinit(a);
        if (self.visible_tabs) |*v| v.deinit(a);
        a.free(self.watch_thread_id);
        a.free(self.downloads_dir);
        if (self.data_dir.len > 0) a.free(self.data_dir);
        if (self.self_exe.len > 0) a.free(self.self_exe);
        if (self.engine_bin.len > 0) a.free(self.engine_bin);
        if (self.socket_path.len > 0) a.free(self.socket_path);
        if (self.last_error.len > 0) a.free(self.last_error);
    }

    fn disconnectEngine(self: *BrowserManager) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.reader_stop.store(true, .release);
        {
            self.mu.lockUncancelable(io);
            defer self.mu.unlock(io);
            if (self.control_conn) |*conn| {
                self.sendControlLine("{\"type\":\"shutdown\"}");
                conn.shutdown();
            }
        }
        if (self.reader_thread) |th| {
            th.join();
            self.reader_thread = null;
        }
        // Explicit shutdown suppresses the reader's disconnect notification.
        // Retire this engine's tabs before the replacement sends its hello.
        self.engineGone();
    }

    fn freeHistory(a: Allocator, h: HistoryEntry) void {
        a.free(h.url);
        a.free(h.title);
        a.free(h.visited_at);
    }

    /// Install the hook that runs after each engine event that changed the state.
    pub fn setNotify(self: *BrowserManager, ctx: *anyopaque, f: NotifyFn) void {
        self.notify_ctx = ctx;
        self.notify_fn = f;
    }

    pub fn setDownloadsDir(self: *BrowserManager, dir: []const u8) !void {
        const copy = try self.allocator.dupe(u8, dir);
        self.allocator.free(self.downloads_dir);
        self.downloads_dir = copy;
    }

    // ── Library file ──────────────────────────────────────────────────────────

    fn persistPathAlloc(self: *const BrowserManager, a: Allocator) !?[]u8 {
        if (self.data_dir.len == 0 or std.mem.eql(u8, self.data_dir, ":memory:")) return null;
        return try std.fs.path.join(a, &.{ self.data_dir, "browser", "state.json" });
    }

    fn loadPersisted(self: *BrowserManager) void {
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        const path = (self.persistPathAlloc(a) catch return) orelse return;
        defer a.free(path);
        const raw = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 << 20)) catch return;
        defer a.free(raw);
        const parsed = std.json.parseFromSlice(PersistedState, a, raw, .{ .ignore_unknown_fields = true }) catch return;
        defer parsed.deinit();
        const st = parsed.value;
        for (st.bookmarks) |b| {
            if (!isHistoryUrl(b.url)) continue;
            self.addBookmarkLocked(b.url, b.title, .back) catch return;
        }
        for (st.history) |h| {
            if (self.history.items.len >= max_history) break;
            if (!isHistoryUrl(h.url)) continue;
            const url = a.dupe(u8, h.url) catch return;
            const title = a.dupe(u8, h.title) catch {
                a.free(url);
                return;
            };
            const at = a.dupe(u8, h.visited_at) catch {
                a.free(url);
                a.free(title);
                return;
            };
            const entry: HistoryEntry = .{ .url = url, .title = title, .visited_at = at, .visits = @max(h.visits, 1) };
            self.history.append(a, entry) catch {
                freeHistory(a, entry);
                return;
            };
        }
        if (st.permissions) |m| {
            var it = m.map.iterator();
            while (it.next()) |kv| {
                if (!std.mem.startsWith(u8, kv.key_ptr.*, "media|")) continue;
                self.putRememberedLocked(kv.key_ptr.*, kv.value_ptr.*) catch return;
            }
        }
        if (st.sessions) |m| {
            var it = m.map.iterator();
            while (it.next()) |kv| for (kv.value_ptr.*) |tab| {
                if (!tab.pinned or !isUrlAllowed(tab.url)) continue;
                // Preserve the human lock on restored tabs. Never persist or
                // reuse a return token or the original reason.
                if (tab.user_control and self.control.pendingLocked(kv.key_ptr.*) == null)
                    _ = self.control.startLocked(a, kv.key_ptr.*, self.next_tab_id, "", "", false) catch return;
                _ = self.addTabLocked(kv.key_ptr.*, tab.url, tab.title, .{ .pinned = true, .in_engine = false, .agent_driven = tab.agent_driven }) catch return;
            };
        }
    }

    fn putRememberedLocked(self: *BrowserManager, key: []const u8, allow: bool) !void {
        const a = self.allocator;
        const gop = try self.remembered.getOrPut(a, key);
        if (!gop.found_existing) {
            gop.key_ptr.* = a.dupe(u8, key) catch |err| {
                _ = self.remembered.swapRemove(key);
                return err;
            };
        }
        gop.value_ptr.* = allow;
    }

    /// Write the library file. A failure is logged; the state in memory stays.
    fn savePersistedLocked(self: *BrowserManager) void {
        self.writePersistedLocked() catch |err| std.log.warn("browser: cannot save browser/state.json: {s}", .{@errorName(err)});
    }

    fn writePersistedLocked(self: *BrowserManager) !void {
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        const path = (try self.persistPathAlloc(a)) orelse return;
        defer a.free(path);
        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(a);
        var f = true;
        try rb.beginObject(a);
        try rb.fieldKey(a, &f, "history");
        try self.appendHistoryJsonLocked(&rb, a);
        try rb.fieldKey(a, &f, "permissions");
        try rb.beginObject(a);
        var pf = true;
        for (self.remembered.keys(), self.remembered.values()) |k, v| try rb.fieldBool(a, &pf, k, v);
        try rb.endObject(a);
        try rb.fieldKey(a, &f, "bookmarks");
        try self.appendBookmarksJsonLocked(&rb, a);
        try rb.fieldKey(a, &f, "sessions");
        try rb.beginObject(a);
        var sf = true;
        for (self.tabs.items, 0..) |t, i| {
            if (!t.pinned) continue;
            // One key per thread: write it at the first pinned tab of the thread.
            const seen = for (self.tabs.items[0..i]) |p| {
                if (p.pinned and std.mem.eql(u8, p.thread_id, t.thread_id)) break true;
            } else false;
            if (seen) continue;
            try rb.fieldKey(a, &sf, t.thread_id);
            try rb.beginArray(a);
            var first_tab = true;
            for (self.tabs.items[i..]) |p| {
                if (!p.pinned or !std.mem.eql(u8, p.thread_id, t.thread_id)) continue;
                if (!first_tab) try rb.appendByte(a, ',');
                first_tab = false;
                var tf = true;
                try rb.beginObject(a);
                try rb.fieldString(a, &tf, "url", p.url);
                try rb.fieldString(a, &tf, "title", p.title);
                try rb.fieldBool(a, &tf, "pinned", true);
                if (p.agent_driven) try rb.fieldBool(a, &tf, "agent_driven", true);
                if (self.control.pendingLocked(p.thread_id) != null) try rb.fieldBool(a, &tf, "user_control", true);
                try rb.endObject(a);
            }
            try rb.endArray(a);
        }
        try rb.endObject(a);
        try rb.endObject(a);

        if (std.fs.path.dirname(path)) |dir| try std.Io.Dir.cwd().createDirPath(io, dir);
        const tmp = try std.fmt.allocPrint(a, "{s}.tmp", .{path});
        defer a.free(tmp);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp, .data = rb.bytes() });
        try std.Io.Dir.rename(std.Io.Dir.cwd(), tmp, std.Io.Dir.cwd(), path, io);
    }

    fn appendHistoryJsonLocked(self: *BrowserManager, rb: *shared.json_raw.RawBuilder, a: Allocator) !void {
        try rb.beginArray(a);
        for (self.history.items, 0..) |h, i| {
            if (i > 0) try rb.appendByte(a, ',');
            var f = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &f, "url", h.url);
            try rb.fieldString(a, &f, "title", h.title);
            try rb.fieldString(a, &f, "visited_at", h.visited_at);
            try rb.fieldInt(a, &f, "visits", h.visits);
            try rb.endObject(a);
        }
        try rb.endArray(a);
    }

    fn appendBookmarksJsonLocked(self: *BrowserManager, rb: *shared.json_raw.RawBuilder, a: Allocator) !void {
        try rb.beginArray(a);
        for (self.bookmarks.items, 0..) |b, i| {
            if (i > 0) try rb.appendByte(a, ',');
            var f = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &f, "url", b.url);
            try rb.fieldString(a, &f, "title", b.title);
            try rb.endObject(a);
        }
        try rb.endArray(a);
    }

    fn addBookmarkLocked(self: *BrowserManager, url: []const u8, title: []const u8, where: enum { front, back }) !void {
        const a = self.allocator;
        const u = try a.dupe(u8, url);
        errdefer a.free(u);
        const t = try a.dupe(u8, title);
        errdefer a.free(t);
        switch (where) {
            .front => try self.bookmarks.insert(a, 0, .{ .url = u, .title = t }),
            .back => try self.bookmarks.append(a, .{ .url = u, .title = t }),
        }
    }

    /// Record a page load (new_visit) or a new title of the page (not new_visit).
    fn recordHistoryLocked(self: *BrowserManager, url: []const u8, title: []const u8, new_visit: bool) !void {
        const a = self.allocator;
        const idx = for (self.history.items, 0..) |h, i| {
            if (std.mem.eql(u8, h.url, url)) break i;
        } else null;
        if (!new_visit) {
            const i = idx orelse return;
            if (title.len > 0) try replaceOwned(a, &self.history.items[i].title, title);
            return;
        }
        const now = std.Io.Clock.real.now(std.Io.Threaded.global_single_threaded.io()).toSeconds();
        if (idx) |i| {
            const at = try rfc3339Alloc(a, now);
            var e = self.history.orderedRemove(i);
            a.free(e.visited_at);
            e.visited_at = at;
            e.visits += 1;
            if (title.len > 0) replaceOwned(a, &e.title, title) catch {};
            self.history.insert(a, 0, e) catch |err| {
                freeHistory(a, e);
                return err;
            };
            return;
        }
        const at = try rfc3339Alloc(a, now);
        errdefer a.free(at);
        const u = try a.dupe(u8, url);
        errdefer a.free(u);
        const t = try a.dupe(u8, title);
        errdefer a.free(t);
        try self.history.insert(a, 0, .{ .url = u, .title = t, .visited_at = at, .visits = 1 });
        while (self.history.items.len > max_history) freeHistory(a, self.history.pop().?);
    }

    // ── Engine process and control channel ───────────────────────────────────

    fn discoverBundledEngineAlloc(a: Allocator, self_exe: []const u8) ![]u8 {
        if (self_exe.len == 0) return error.NotFound;
        const io = std.Io.Threaded.global_single_threaded.io();
        if (std.c.getenv("KEPHAL_BROWSER_ENGINE")) |env_p| {
            const trimmed = std.mem.trim(u8, std.mem.span(env_p), " \t\r\n");
            if (trimmed.len > 0) {
                if (std.Io.Dir.cwd().statFile(io, trimmed, .{})) |_| {
                    return a.dupe(u8, trimmed);
                } else |_| {}
            }
        }
        const exe_dir = std.fs.path.dirname(self_exe) orelse ".";
        const candidates = switch (builtin.os.tag) {
            .macos => [_][]const []const u8{
                &.{ exe_dir, "..", "Helpers", "Kephal Browser Engine.app", "Contents", "MacOS", "kephal-browser-engine" },
                &.{ exe_dir, "Kephal Browser Engine.app", "Contents", "MacOS", "kephal-browser-engine" },
                &.{ exe_dir, "kephal-browser-engine" },
            },
            .windows => [_][]const []const u8{
                &.{ exe_dir, "Kephal Browser Engine", "kephal-browser-engine.exe" },
                &.{ exe_dir, "kephal-browser-engine.exe" },
                &.{ exe_dir, "..", "Kephal Browser Engine", "kephal-browser-engine.exe" },
            },
            else => [_][]const []const u8{
                &.{ exe_dir, "Kephal Browser Engine", "kephal-browser-engine" },
                &.{ exe_dir, "kephal-browser-engine" },
                &.{ exe_dir, "..", "Kephal Browser Engine", "kephal-browser-engine" },
                &.{ exe_dir, "..", "libexec", "kephal", "kephal-browser-engine" },
                &.{ exe_dir, "..", "lib", "kephal", "kephal-browser-engine" },
            },
        };
        for (candidates) |parts| {
            const p = try std.fs.path.resolveAlloc(a, parts);
            if (std.Io.Dir.cwd().statFile(io, p, .{})) |_| {
                return p;
            } else |_| {
                a.free(p);
            }
        }
        return error.NotFound;
    }

    fn sendControlLine(self: *BrowserManager, line: []const u8) void {
        self.sendLocked(line) catch {};
    }

    /// Write one NDJSON line to the engine. Callers hold "mu".
    fn sendLocked(self: *BrowserManager, line: []const u8) !void {
        const conn = if (self.control_conn) |*c| c else return error.BrowserEngineNotRunning;
        try conn.writeAll(line);
        try conn.writeAll("\n");
    }

    fn sendBuilderLocked(self: *BrowserManager, rb: *const shared.json_raw.RawBuilder) !void {
        try self.sendLocked(rb.bytes());
    }

    fn controlReadLoop(self: *BrowserManager) void {
        const a = self.allocator;
        const conn = if (self.control_conn) |*c| c else {
            self.engineGone();
            return;
        };
        // A few thousand AX nodes can exceed 4 MiB. Never let one oversized
        // snapshot take down the shared control channel.
        var lr = shared.local_stream.LineReader.init(a, conn, 32 << 20);
        defer lr.deinit();
        while (!self.reader_stop.load(.acquire)) {
            const raw = lr.nextLine() catch |err| {
                if (err != error.StreamTooLong) break;
                // emitCdpResponse writes the request id before the result.
                const prefix = lr.buf.items[0..@min(lr.buf.items.len, 256)];
                if (std.mem.indexOf(u8, prefix, ",\"result\":")) |end| {
                    var header: [257]u8 = undefined;
                    @memcpy(header[0..end], prefix[0..end]);
                    header[end] = '}';
                    if (std.json.parseFromSlice(EngineEvent, a, header[0 .. end + 1], .{ .ignore_unknown_fields = true })) |p| {
                        defer p.deinit();
                        if (std.mem.eql(u8, p.value.type, "cdp_response"))
                            self.storeCdpReply(p.value.request_id, false, "{\"message\":\"CDP response too large\"}");
                    } else |_| {}
                }
                lr.discardLongLine() catch break;
                continue;
            } orelse break;
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len > 0) self.applyControlEvent(line);
        }
        if (!self.reader_stop.load(.acquire)) self.engineGone();
    }

    /// A lost renderer invalidates input targets, prompts and active sequences.
    /// Preserve metadata but avoid refreshing all background automation tabs
    /// when an unrelated caller next opens one page.
    fn engineGone(self: *BrowserManager) void {
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const lost = self.isConnected() and !self.reader_stop.load(.acquire);
        self.engine_generation +%= 1;
        if (self.control_conn) |*conn| {
            conn.close();
            self.control_conn = null;
        }
        for (self.tabs.items) |*t| {
            if (lost and t.agent_driven and !t.pinned and (self.visible_tabs == null or !self.isTabVisibleLocked(t.tab_id)))
                t.needs_reload = true;
            t.in_engine = false;
            t.refs.clear(a);
            t.phase = .hibernated;
            t.loading = false;
            t.clearDialog(a);
            t.clearPermission(a);
            t.clearContextMenu(a);
            t.clearFilePicker(a);
            a.free(t.last_blocked_popup_url);
            t.last_blocked_popup_url = &.{};
        }
        self.revision += 1;
        self.cdp_cv.broadcast(io);
    }

    /// Send one CDP command to a tab and wait for the engine reply. The caller owns
    /// `result` of the returned reply. Fails when the engine is not connected.
    pub fn cdpCallAlloc(self: *BrowserManager, tab_id: u64, method: []const u8, params_json: []const u8, timeout_ms: i64) !CdpReply {
        return self.cdpCallMode(tab_id, method, params_json, timeout_ms, null);
    }

    /// Chromium can hold the input acknowledgement until a synchronous JS
    /// dialog closes. Release the tool so its caller can answer that dialog.
    pub fn cdpToolCallAlloc(self: *BrowserManager, tab_id: u64, method: []const u8, params_json: []const u8, timeout_ms: i64, generation: u64, epoch: u64) !CdpReply {
        return self.cdpCallMode(tab_id, method, params_json, timeout_ms, .{ .generation = generation, .epoch = epoch });
    }

    /// The owner check and command dispatch share the lock with stopTask.
    /// An old page stays invalid after a new run starts on the same tab.
    pub fn checkAgentTabLocked(self: *BrowserManager, tab: *const BrowserTabState, epoch: u64) !void {
        try self.control.checkAgentLocked(tab.thread_id);
        if (tab.control_epoch != epoch) return error.BrowserTaskStopped;
    }

    const ToolOwner = struct { generation: u64, epoch: u64 };

    fn cdpCallMode(self: *BrowserManager, tab_id: u64, method: []const u8, params_json: []const u8, timeout_ms: i64, tool: ?ToolOwner) !CdpReply {
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        if (tool) |owner| {
            if (owner.generation != self.engine_generation) return error.EngineInterrupted;
            const t = self.findTabLocked(tab_id) orelse return error.TabNotFound;
            try self.checkAgentTabLocked(t, owner.epoch);
            if (t.needs_reload) return error.TabNeedsReload;
            if (t.dialog_id != 0 and std.mem.startsWith(u8, method, "Input.")) return error.DialogOpen;
        }
        if (!self.isConnected()) return error.BrowserEngineNotRunning;
        const request_id = self.next_cdp_request;
        self.next_cdp_request += 1;
        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(a);
        var f = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &f, "type", "cdp_call");
        try rb.fieldInt(a, &f, "tab_id", tab_id);
        try rb.fieldInt(a, &f, "request_id", request_id);
        try rb.fieldString(a, &f, "method", method);
        try rb.fieldRaw(a, &f, "params", if (params_json.len > 0) params_json else "{}");
        try rb.endObject(a);
        try self.cdp_pending.put(a, request_id, null);
        defer _ = self.cdp_pending.remove(request_id);
        try self.sendLocked(rb.bytes());

        const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + timeout_ms;
        while (true) {
            if (self.cdp_pending.get(request_id).?) |reply| return reply;
            if (tool) |owner| {
                if (owner.generation != self.engine_generation) return error.EngineInterrupted;
                const t = self.findTabLocked(tab_id) orelse return error.TabNotFound;
                try self.checkAgentTabLocked(t, owner.epoch);
                if (t.dialog_id != 0) return error.DialogOpen;
            }
            const now = std.Io.Clock.awake.now(io).toMilliseconds();
            if (now >= deadline or !self.isConnected()) return error.BrowserCdpTimeout;
            self.cdp_cv.waitTimeout(io, &self.mu, .{ .duration = .{ .raw = .fromMilliseconds(@min(deadline - now, 100)), .clock = .awake } }) catch {};
        }
    }

    /// Copy the raw result without materializing an untyped AX tree. Discard
    /// late responses once the caller has timed out and removed its slot.
    fn storeCdpReply(self: *BrowserManager, request_id: u64, ok: bool, raw: []const u8) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const slot = self.cdp_pending.getPtr(request_id) orelse return;
        if (slot.* != null) return;
        slot.* = .{ .request_id = request_id, .ok = ok, .result = self.allocator.dupe(u8, raw) catch return };
        self.cdp_cv.broadcast(io);
    }

    fn applyControlEvent(self: *BrowserManager, line: []const u8) void {
        const a = self.allocator;
        const parsed = std.json.parseFromSlice(EngineEvent, a, line, .{ .ignore_unknown_fields = true }) catch return;
        defer parsed.deinit();
        if (std.mem.eql(u8, parsed.value.type, "cdp_response")) {
            self.storeCdpReply(parsed.value.request_id, parsed.value.ok, parsed.value.result.bytes);
            return;
        }
        const io = std.Io.Threaded.global_single_threaded.io();
        const changed = blk: {
            self.mu.lockUncancelable(io);
            defer self.mu.unlock(io);
            break :blk self.applyEventLocked(parsed.value) catch |err| {
                std.log.warn("browser: engine event {s} failed: {s}", .{ parsed.value.type, @errorName(err) });
                break :blk false;
            };
        };
        if (changed) if (self.notify_fn) |f| f(self.notify_ctx.?);
    }

    pub fn findTabLocked(self: *BrowserManager, tab_id: u64) ?*BrowserTabState {
        for (self.tabs.items) |*t| if (t.tab_id == tab_id) return t;
        return null;
    }

    fn jsonUint(v: std.json.Value, key: []const u8) ?u64 {
        if (v != .object) return null;
        const field = v.object.get(key) orelse return null;
        if (field != .integer or field.integer < 0) return null;
        return @intCast(field.integer);
    }

    /// Apply one engine event. Returns true when the GUI-visible state changed.
    fn applyEventLocked(self: *BrowserManager, ev: EngineEvent) !bool {
        const a = self.allocator;
        const kind = ev.type;
        if (std.mem.eql(u8, kind, "popup_created")) {
            // CEF allocates popup ids in a separate range. A popup must only
            // be visible to its opener's thread, even if the opener closes.
            const snap = ev.tab orelse return false;
            if (snap.tab_id < (@as(u64, 1) << 52) or self.findTabLocked(snap.tab_id) != null) return false;
            const owner = self.findTabLocked(ev.tab_id) orelse {
                self.sendCloseLocked(snap.tab_id);
                return false;
            };
            const delegated = self.control.pendingLocked(owner.thread_id) != null;
            if ((owner.agent_driven and !delegated) or !isUrlAllowed(snap.url)) {
                self.sendCloseLocked(snap.tab_id);
                return false;
            }
            _ = try self.addTabLocked(owner.thread_id, snap.url, snap.title, .{ .id = snap.tab_id, .agent_driven = owner.agent_driven });
            const popup = self.findTabLocked(snap.tab_id).?;
            popup.opener_tab_id = ev.tab_id;
            popup.loading = snap.loading;
            if (delegated) {
                if (popup.agent_driven) self.sendHumanControlLocked(popup.tab_id, true);
                if (!ev.background) self.control.revealLocked(popup.thread_id, popup.tab_id);
            }
            self.sendVisibleTabsLocked();
            return true;
        }
        if (std.mem.eql(u8, kind, "tab_update")) {
            const snap = ev.tab orelse return false;
            const t = self.findTabLocked(snap.tab_id) orelse return false;
            const url_changed = snap.url.len > 0 and !std.mem.eql(u8, t.url, snap.url);
            const title_changed = snap.title.len > 0 and !std.mem.eql(u8, t.title, snap.title);
            if (snap.url.len > 0) try replaceOwned(a, &t.url, snap.url);
            if (snap.title.len > 0) try replaceOwned(a, &t.title, snap.title);
            try replaceOwned(a, &t.favicon, snap.favicon);
            if (snap.cursor.len > 0) try replaceOwned(a, &t.cursor, snap.cursor);
            try replaceOwned(a, &t.load_error, snap.load_error);
            t.loading = snap.loading;
            t.can_go_back = snap.can_go_back;
            t.can_go_forward = snap.can_go_forward;
            t.fullscreen = snap.fullscreen;
            t.muted = snap.muted;
            if (snap.zoom > 0) t.zoom = snap.zoom;
            if (url_changed) {
                try replaceOwned(a, &t.last_blocked_popup_url, "");
                a.free(t.find_query);
                t.find_query = &.{};
                t.find_count = 0;
                t.find_active = 0;
            }
            var save = t.pinned and (url_changed or title_changed);
            if (isHistoryUrl(t.url) and (url_changed or title_changed)) {
                try self.recordHistoryLocked(t.url, if (title_changed) t.title else "", url_changed);
                save = true;
            }
            if (save) self.savePersistedLocked();
            self.revision += 1;
            return true;
        }
        if (std.mem.eql(u8, kind, "tab_closed")) {
            for (self.tabs.items, 0..) |t, i| {
                if (t.tab_id != ev.tab_id) continue;
                var rem = self.tabs.orderedRemove(i);
                self.control.closedLocked(a, rem, self.tabs.items);
                const pinned = rem.pinned;
                rem.deinit(a);
                self.revision += 1;
                if (pinned) self.savePersistedLocked();
                return true;
            }
            return false;
        }
        if (std.mem.eql(u8, kind, "download")) {
            const v = ev.file orelse return false;
            try self.upsertDownloadLocked(ev.tab_id, v);
            return true;
        }
        const t = self.findTabLocked(ev.tab_id) orelse return false;
        if (std.mem.eql(u8, kind, "popup_blocked")) {
            // Report a web destination as evidence. Never open it automatically.
            if (ev.url.len > 4096 or siteOrigin(ev.url).len == 0) return false;
            try replaceOwned(a, &t.last_blocked_popup_url, ev.url);
        } else if (std.mem.eql(u8, kind, "tab_cursor")) {
            if (ev.cursor.len == 0 or std.mem.eql(u8, t.cursor, ev.cursor)) return false;
            try replaceOwned(a, &t.cursor, ev.cursor);
        } else if (std.mem.eql(u8, kind, "dialog_opened")) {
            const v = ev.dialog orelse return false;
            const id = jsonUint(v, "id") orelse return false;
            const js = try std.json.Stringify.valueAlloc(a, v, .{});
            a.free(t.dialog_json);
            t.dialog_json = js;
            t.dialog_id = id;
            self.cdp_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
        } else if (std.mem.eql(u8, kind, "dialog_closed")) {
            if (t.dialog_id != ev.id) return false;
            t.clearDialog(a);
            self.cdp_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
        } else if (std.mem.eql(u8, kind, "permission_request")) {
            const v = ev.request orelse return false;
            const p = try std.json.parseFromValue(PermissionPrompt, a, v, .{ .ignore_unknown_fields = true });
            defer p.deinit();
            if (if (t.agent_driven) null else try self.rememberedDecisionLocked(p.value)) |allow| {
                // The person chose "remember" for this site before: answer without a prompt.
                try self.sendAnswerPermissionLocked(t.tab_id, p.value.id, allow);
                return false;
            }
            const js = try std.json.Stringify.valueAlloc(a, v, .{});
            a.free(t.permission_json);
            t.permission_json = js;
            t.permission_id = p.value.id;
        } else if (std.mem.eql(u8, kind, "permission_dismissed")) {
            if (t.permission_id != ev.id) return false;
            t.clearPermission(a);
        } else if (std.mem.eql(u8, kind, "context_menu")) {
            const v = ev.context_menu orelse return false;
            const id = jsonUint(v, "id") orelse return false;
            const js = try std.json.Stringify.valueAlloc(a, v, .{});
            a.free(t.context_menu_json);
            t.context_menu_json = js;
            t.context_menu_id = id;
        } else if (std.mem.eql(u8, kind, "file_picker")) {
            const v = ev.file_picker orelse return false;
            const id = jsonUint(v, "id") orelse return false;
            const js = try std.json.Stringify.valueAlloc(a, v, .{});
            a.free(t.file_picker_json);
            t.file_picker_json = js;
            t.file_picker_id = id;
        } else if (std.mem.eql(u8, kind, "file_picker_closed")) {
            if (t.file_picker_id != ev.id) return false;
            t.clearFilePicker(a);
            self.cdp_cv.broadcast(std.Io.Threaded.global_single_threaded.io());
        } else if (std.mem.eql(u8, kind, "find_result")) {
            t.find_count = ev.count;
            t.find_active = ev.active_match;
        } else return false;
        self.revision += 1;
        return true;
    }

    fn rememberedDecisionLocked(self: *BrowserManager, p: PermissionPrompt) !?bool {
        if (!canRememberPermission(p)) return null;
        const a = self.allocator;
        var decision: ?bool = null;
        for (p.kinds) |k| {
            const key = try mediaPermissionKeyAlloc(a, p.origin, k);
            defer a.free(key);
            const v = self.remembered.get(key) orelse return null;
            if (decision) |d| {
                if (d != v) return null;
            } else decision = v;
        }
        return decision;
    }

    fn sendAnswerPermissionLocked(self: *BrowserManager, tab_id: u64, id: u64, allow: bool) !void {
        const a = self.allocator;
        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(a);
        var f = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &f, "type", "answer_permission");
        try rb.fieldInt(a, &f, "tab_id", tab_id);
        try rb.fieldInt(a, &f, "id", id);
        try rb.fieldBool(a, &f, "allow", allow);
        try rb.fieldBool(a, &f, "dismiss", false);
        try rb.endObject(a);
        try self.sendBuilderLocked(&rb);
    }

    fn sendDownloadCommandLocked(self: *BrowserManager, tab_id: u64, id: u64, cmd: []const u8, path: []const u8) !void {
        const a = self.allocator;
        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(a);
        var f = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &f, "type", "download_action");
        try rb.fieldInt(a, &f, "tab_id", tab_id);
        try rb.fieldInt(a, &f, "id", id);
        try rb.fieldString(a, &f, "cmd", cmd);
        if (path.len > 0) try rb.fieldString(a, &f, "path", path);
        try rb.endObject(a);
        try self.sendBuilderLocked(&rb);
    }

    fn insertDownloadLocked(self: *BrowserManager, d: Download) !void {
        try self.downloads.insert(self.allocator, 0, d);
        while (self.downloads.items.len > max_downloads) {
            var old = self.downloads.pop().?;
            old.deinit(self.allocator);
        }
    }

    fn upsertDownloadLocked(self: *BrowserManager, event_tab: u64, v: std.json.Value) !void {
        const a = self.allocator;
        const File = struct { id: []const u8 = "", tab_id: u64 = 0, name: []const u8 = "", state: []const u8 = "", path: []const u8 = "" };
        const p = try std.json.parseFromValue(File, a, v, .{ .ignore_unknown_fields = true });
        defer p.deinit();
        const file = p.value;
        if (file.id.len == 0) return error.InvalidDownload;
        const owner = if (file.tab_id != 0) file.tab_id else event_tab;
        const existing = for (self.downloads.items) |*d| {
            if (std.mem.eql(u8, d.id, file.id)) break d;
        } else null;
        if (existing) |d| {
            try replaceOwned(a, &d.state, file.state);
            try replaceOwned(a, &d.path, file.path);
            const js = try std.json.Stringify.valueAlloc(a, v, .{});
            a.free(d.json);
            d.json = js;
            d.tab_id = owner;
        } else {
            const id = try a.dupe(u8, file.id);
            errdefer a.free(id);
            const state = try a.dupe(u8, file.state);
            errdefer a.free(state);
            const path = try a.dupe(u8, file.path);
            errdefer a.free(path);
            const js = try std.json.Stringify.valueAlloc(a, v, .{});
            errdefer a.free(js);
            try self.insertDownloadLocked(.{ .id = id, .tab_id = owner, .state = state, .path = path, .json = js });
        }
        self.revision += 1;
        // The GUI has no save prompt, so a new download goes to the downloads folder.
        if (std.mem.eql(u8, file.state, "waiting") and file.path.len == 0 and self.downloads_dir.len > 0) {
            self.autoSaveLocked(owner, file.id, file.name) catch |err|
                std.log.warn("browser: download {s} not saved: {s}", .{ file.id, @errorName(err) });
        }
    }

    fn autoSaveLocked(self: *BrowserManager, tab_id: u64, id_str: []const u8, name: []const u8) !void {
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        const id = std.fmt.parseInt(u64, id_str, 10) catch return error.InvalidDownload;
        if (!std.fs.path.isAbsolute(self.downloads_dir)) return error.DownloadsFolderNotAbsolute;
        std.Io.Dir.cwd().createDirPath(io, self.downloads_dir) catch {};
        const path = try uniqueFilePathAlloc(a, io, self.downloads_dir, name);
        defer a.free(path);
        try self.sendDownloadCommandLocked(tab_id, id, "save", path);
    }

    fn sendHumanControlLocked(self: *BrowserManager, tab_id: u64, active: bool) void {
        var buf: [128]u8 = undefined;
        self.sendControlLine(std.fmt.bufPrint(&buf, "{{\"type\":\"set_human_control\",\"tab_id\":{d},\"active\":{}}}", .{ tab_id, active }) catch unreachable);
    }

    /// Keep the engine's automation policy intact. Only gestures delivered
    /// from an actual surface during this transfer can open an agent popup.
    pub fn setHumanControlLocked(self: *BrowserManager, thread_id: []const u8, active: bool) void {
        var pinned = false;
        for (self.tabs.items) |t| {
            if (!std.mem.eql(u8, t.thread_id, thread_id)) continue;
            pinned = pinned or t.pinned;
            if (t.agent_driven and t.in_engine) self.sendHumanControlLocked(t.tab_id, active);
        }
        if (pinned) self.savePersistedLocked();
    }

    /// Tells the engine which tabs send frames. Before the GUI reports the
    /// visible tabs (browser.visible), every tab is visible.
    fn sendVisibleTabsLocked(self: *BrowserManager) void {
        if (!self.isConnected()) return;
        const a = self.allocator;
        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(a);
        rb.appendRaw(a, "{\"type\":\"set_visible_tabs\",\"tab_ids\":[") catch return;
        var first = true;
        for (self.tabs.items) |t| {
            if (!self.isTabVisibleLocked(t.tab_id)) continue;
            if (!first) rb.appendByte(a, ',') catch return;
            first = false;
            var tmp: [24]u8 = undefined;
            const s = std.fmt.bufPrint(&tmp, "{d}", .{t.tab_id}) catch continue;
            rb.appendRaw(a, s) catch return;
        }
        rb.appendRaw(a, "]}") catch return;
        self.sendControlLine(rb.bytes());
    }

    fn isTabVisibleLocked(self: *const BrowserManager, tab_id: u64) bool {
        const set = self.visible_tabs orelse return true;
        return set.contains(tab_id);
    }

    /// Go SetVisibleTabs ("browser.visible"): only these tabs send frames to the
    /// GUI. A visible tab becomes active again; an active tab that is not
    /// visible becomes hidden. Hibernated tabs keep their phase.
    pub fn setVisibleTabs(self: *BrowserManager, report: shared.protocol.BrowserVisibleParams) !void {
        const a = self.allocator;
        var next: std.AutoArrayHashMapUnmanaged(u64, void) = .empty;
        errdefer next.deinit(a);
        for (report.tab_ids orelse &.{}) |id| try next.put(a, id, {});
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        if (report.watch_thread_id) |id| {
            if (!std.mem.eql(u8, self.watch_thread_id, id)) try replaceOwned(a, &self.watch_thread_id, id);
        }
        if (self.reveal) |request| {
            if (report.reveal_id == request.id and next.contains(request.tab_id)) {
                self.reveal = null;
            }
            self.cdp_cv.broadcast(io);
        }
        if (self.visible_tabs) |*old| old.deinit(a);
        self.visible_tabs = next;
        for (self.tabs.items) |*t| {
            if (next.contains(t.tab_id)) {
                if (t.needs_reload and self.isConnected()) self.restoreTabLocked(t, false) catch continue;
                if (t.phase == .hidden or t.phase == .frozen) t.phase = .active;
            } else if (t.phase == .active) {
                t.phase = .hidden;
            }
        }
        self.revision += 1;
        self.sendVisibleTabsLocked();
    }

    /// Force-restart the browser engine sidecar (used by GUI Retry/Restart banner).
    pub fn restartEngine(self: *BrowserManager) !void {
        self.disconnectEngine();
        const io0 = std.Io.Threaded.global_single_threaded.io();
        self.start_mu.lockUncancelable(io0);
        if (self.child) |*old| {
            old.kill(io0);
            self.child = null;
            app_proxy.noteEngineStopped();
        }
        self.start_mu.unlock(io0);
        return self.ensureRunning();
    }

    /// Ensure the bundled pure-Zig CEF 158 sidecar is running and connected over local NDJSON IPC.
    pub fn ensureRunning(self: *BrowserManager) !void {
        return self.ensureRunningWithEnv(workspace.processEnviron());
    }

    fn ensureRunningWithEnv(self: *BrowserManager, inherited: std.process.Environ) !void {
        const io0 = std.Io.Threaded.global_single_threaded.io();
        self.start_mu.lockUncancelable(io0);
        defer self.start_mu.unlock(io0);
        {
            self.mu.lockUncancelable(io0);
            defer self.mu.unlock(io0);
            if (self.isConnected()) return;
        }
        if (self.engine_bin.len == 0) return;
        // An engine that closed its channel can still run; stop it before a new start.
        if (self.child) |*old| {
            old.kill(io0);
            self.child = null;
            app_proxy.noteEngineStopped();
        }

        const a = self.allocator;
        const io = workspace.sharedProcIo();

        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(self.data_dir, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        const sock = if (comptime builtin.os.tag == .windows) blk: {
            const name = try std.fmt.allocPrint(a, "browser-{s}.sock", .{hex[0..16]});
            defer a.free(name);
            break :blk try std.fs.path.join(a, &.{ self.data_dir, name });
        } else blk: {
            const sock_dir = try shared.transport_unix.socketDir(a, shared.transport_unix.currentUid());
            defer a.free(sock_dir);
            std.Io.Dir.cwd().createDirPath(io, sock_dir) catch {};
            break :blk try std.fmt.allocPrint(a, "{s}/browser-{s}.sock", .{ sock_dir, hex[0..16] });
        };
        errdefer a.free(sock);

        const profile = try std.fs.path.join(a, &.{ self.data_dir, "browser-profile" });
        defer a.free(profile);
        std.Io.Dir.cwd().createDirPath(io, profile) catch {};

        // Resolve main UI language from persisted prefs (`layout.json` / `prefs.json`)
        // so Chromium's Accept-Language and locale match the app language.
        const lang_tag = persistedLanguageTag(a, io, self.data_dir);

        // Proxy switches go in as --proxy-switch=<switch>; the engine hands
        // them to CEF before its own defaults.
        const proxy_sw = try app_proxy.engineSwitchesAlloc(a);
        defer app_proxy.freeSwitches(a, proxy_sw);
        var argv: std.ArrayList([]const u8) = .empty;
        var owned_start: usize = 5;
        defer {
            for (argv.items[owned_start..]) |s| a.free(s);
            argv.deinit(a);
        }
        try argv.appendSlice(a, &.{ self.engine_bin, "--socket", sock, "--profile", profile });
        if (lang_tag.len > 0) {
            try argv.appendSlice(a, &.{ "--language", lang_tag });
            owned_start = 7;
        }
        for (proxy_sw) |sw| try argv.append(a, try std.fmt.allocPrint(a, "--proxy-switch={s}", .{sw}));
        var child_env = try browserEngineEnvironment(a, inherited);
        defer child_env.deinit();
        var child = std.process.spawn(io, .{
            .argv = argv.items,
            .environ_map = &child_env,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
            .create_no_window = true,
        }) catch |err| {
            var ebuf: [160]u8 = undefined;
            const emsg = std.fmt.bufPrint(&ebuf, "Failed to launch browser engine: {s}", .{@errorName(err)}) catch "Failed to launch browser engine";
            std.log.warn("browser: {s}", .{emsg});
            self.setLastError(emsg);
            return err;
        };
        errdefer child.kill(io);

        // Wait for sidecar to print "listening\n" on stdout.
        var ready = false;
        if (child.stdout) |*out_f| {
            var line_buf: std.ArrayList(u8) = .empty;
            defer line_buf.deinit(a);
            var b: [256]u8 = undefined;
            var attempts: usize = 0;
            while (attempts < 64) : (attempts += 1) {
                const n = out_f.readStreaming(io, &.{&b}) catch break;
                if (n == 0) break;
                try line_buf.appendSlice(a, b[0..n]);
                if (std.mem.indexOf(u8, line_buf.items, "listening") != null) {
                    ready = true;
                    break;
                }
            }
        }
        if (!ready) {
            var err_snippet: [384]u8 = undefined;
            var err_len: usize = 0;
            if (child.stderr) |*ef| {
                while (err_len < err_snippet.len) {
                    const n = ef.readStreaming(io, &.{err_snippet[err_len..]}) catch break;
                    if (n == 0) break;
                    err_len += n;
                }
            }
            const trimmed = std.mem.trim(u8, err_snippet[0..err_len], " \t\r\n");
            const msg = if (trimmed.len > 0) trimmed else "Browser engine exited before listening";
            std.log.warn("browser: engine startup failed: {s}", .{msg});
            self.setLastError(msg);
            return error.BrowserEngineStartFailed;
        }
        // Close parent's pipe ends so child stdout/stderr never blocks once running.
        if (child.stdout) |out_f| {
            out_f.close(io);
            child.stdout = null;
        }
        if (child.stderr) |err_f| {
            err_f.close(io);
            child.stderr = null;
        }

        const conn = shared.local_stream.Conn.connect(a, sock) catch |err| {
            var ebuf: [160]u8 = undefined;
            const emsg = std.fmt.bufPrint(&ebuf, "Failed to connect to browser engine: {s}", .{@errorName(err)}) catch "Failed to connect to browser engine";
            std.log.warn("browser: {s}", .{emsg});
            self.setLastError(emsg);
            return err;
        };
        if (self.socket_path.len > 0) a.free(self.socket_path);
        self.socket_path = sock;
        self.engine_pid = if (child.id) |pid| (if (comptime builtin.os.tag == .windows) @intCast(@intFromPtr(pid)) else @intCast(pid)) else 0;
        self.child = child;
        self.setLastError("");
        self.attachEngineConn(conn);
    }

    fn attachEngineConn(self: *BrowserManager, conn: shared.local_stream.Conn) void {
        if (self.reader_thread) |th| {
            th.join();
            self.reader_thread = null;
        }
        const io = std.Io.Threaded.global_single_threaded.io();
        {
            self.mu.lockUncancelable(io);
            defer self.mu.unlock(io);
            if (self.control_conn) |*old| old.close();
            self.control_conn = conn;
            self.reader_stop.store(false, .release);
            self.revision += 1;
            self.sendControlLine("{\"type\":\"hello\",\"revision\":1,\"role\":\"control\",\"prompts\":true,\"tab_lifecycle\":true}");
            for (self.tabs.items) |*t| {
                if (t.in_engine) continue;
                if (t.needs_reload and (self.visible_tabs == null or !self.isTabVisibleLocked(t.tab_id))) continue;
                self.restoreTabLocked(t, false) catch continue;
            }
            self.sendVisibleTabsLocked();
        }
        self.reader_thread = std.Thread.spawn(shared.worker_thread, controlReadLoop, .{self}) catch null;
    }

    /// Use "fd" as the engine control channel: say hello, open the tabs that the engine
    /// does not have (restored pinned tabs, tabs of an engine that stopped), and start
    /// the reader thread. Tests pass one end of a socketpair here.
    pub fn attachEngineFd(self: *BrowserManager, fd: if (builtin.os.tag == .windows) i32 else std.c.fd_t) void {
        if (comptime builtin.os.tag == .windows) return;
        self.attachEngineConn(shared.local_stream.Conn.fromPosixFd(fd));
    }

    fn restoreTabLocked(self: *BrowserManager, t: *BrowserTabState, focused: bool) !void {
        try self.sendOpenTabLocked(t.*, focused);
        t.in_engine = true;
        t.needs_reload = false;
        t.phase = .active;
        t.can_go_back = false;
        t.can_go_forward = false;
        t.loading = t.agent_driven and !std.mem.eql(u8, t.url, "about:blank");
    }

    fn sendOpenTabLocked(self: *BrowserManager, t: BrowserTabState, focused: bool) !void {
        const a = self.allocator;
        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(a);
        var f = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &f, "type", "open_tab");
        try rb.fieldInt(a, &f, "tab_id", t.tab_id);
        try rb.fieldString(a, &f, "url", t.url);
        try rb.fieldInt(a, &f, "width_pt", @as(u32, 1280));
        try rb.fieldInt(a, &f, "height_pt", @as(u32, 800));
        try rb.fieldInt(a, &f, "scale", @as(u32, 2));
        try rb.fieldBool(a, &f, "focused", focused);
        if (t.agent_driven) try rb.fieldBool(a, &f, "agent_driven", true);
        try rb.endObject(a);
        try self.sendBuilderLocked(&rb);
        if (t.agent_driven and self.control.pendingLocked(t.thread_id) != null) self.sendHumanControlLocked(t.tab_id, true);
    }

    fn addTabLocked(self: *BrowserManager, thread_id: []const u8, url: []const u8, title: []const u8, opts: struct { pinned: bool = false, in_engine: bool = true, agent_driven: bool = false, id: ?u64 = null }) !u64 {
        const a = self.allocator;
        const thread = try a.dupe(u8, thread_id);
        errdefer a.free(thread);
        const u = try a.dupe(u8, url);
        errdefer a.free(u);
        const t = try a.dupe(u8, title);
        errdefer a.free(t);
        const tid = opts.id orelse self.next_tab_id;
        try self.tabs.append(a, .{
            .tab_id = tid,
            .thread_id = thread,
            .url = u,
            .title = t,
            .load_error = &.{},
            .pinned = opts.pinned,
            .in_engine = opts.in_engine,
            .agent_driven = opts.agent_driven,
            .loading = opts.in_engine and opts.agent_driven and !std.mem.eql(u8, url, "about:blank"),
            .phase = if (opts.in_engine) .active else .hibernated,
        });
        if (opts.id == null) self.next_tab_id += 1;
        self.revision += 1;
        return tid;
    }

    pub fn openTab(self: *BrowserManager, thread_id: []const u8, url: []const u8) !u64 {
        return self.openTabMode(thread_id, url, false);
    }

    pub fn openAgentTab(self: *BrowserManager, thread_id: []const u8, url: []const u8) !u64 {
        return self.openTabMode(thread_id, url, true);
    }

    fn openTabMode(self: *BrowserManager, thread_id: []const u8, url: []const u8, agent: bool) !u64 {
        const target = if (url.len > 0) url else "about:blank";
        if (!isUrlAllowed(target) or (agent and shared.origin.isLocalFileUrl(target))) return error.UrlBlockedByPolicy;
        if (agent) try @import("handoff.zig").checkAgent(self, thread_id);
        self.ensureRunning() catch |err| if (agent) return err;
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const live = self.isConnected();
        if (agent) try self.control.checkAgentLocked(thread_id);
        if (agent and !live and self.engine_bin.len > 0) return error.BrowserEngineNotRunning;
        const tid = try self.addTabLocked(thread_id, target, target, .{ .in_engine = live, .agent_driven = agent });
        if (live) {
            self.sendOpenTabLocked(self.findTabLocked(tid).?.*, true) catch |err| {
                if (agent) {
                    var pending = self.tabs.pop().?;
                    pending.deinit(self.allocator);
                    return err;
                }
            };
            self.sendVisibleTabsLocked();
        }
        return tid;
    }

    pub fn navigateTab(self: *BrowserManager, tab_id: u64, url: []const u8) !void {
        return self.navigateTabMode(tab_id, url, null);
    }

    pub fn navigateAgentTab(self: *BrowserManager, tab_id: u64, url: []const u8, epoch: u64) !void {
        return self.navigateTabMode(tab_id, url, epoch);
    }

    fn navigateTabMode(self: *BrowserManager, tab_id: u64, url: []const u8, agent_epoch: ?u64) !void {
        const agent = agent_epoch != null;
        if (!isUrlAllowed(url) or (agent and shared.origin.isLocalFileUrl(url))) return error.UrlBlockedByPolicy;
        self.ensureRunning() catch |err| if (agent) return err;
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        if (agent and !self.isConnected() and self.engine_bin.len > 0) return error.BrowserEngineNotRunning;
        for (self.tabs.items) |*t| {
            if (t.tab_id == tab_id) {
                if (agent_epoch) |epoch| try self.checkAgentTabLocked(t, epoch);
                if (!std.mem.eql(u8, siteOrigin(t.url), siteOrigin(url))) try replaceOwned(a, &t.favicon, "");
                try replaceOwned(a, &t.url, url);
                t.refs.clear(a);
                try replaceOwned(a, &t.last_blocked_popup_url, "");
                t.agent_driven = t.agent_driven or agent;
                self.revision += 1;
                if (t.needs_reload) {
                    try self.restoreTabLocked(t, true);
                    self.sendVisibleTabsLocked();
                    return;
                }
                break;
            }
        }
        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(a);
        var f = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &f, "type", "navigate");
        try rb.fieldInt(a, &f, "tab_id", tab_id);
        try rb.fieldString(a, &f, "url", url);
        if (agent) try rb.fieldBool(a, &f, "agent_driven", true);
        try rb.endObject(a);
        if (agent and self.isConnected()) return self.sendLocked(rb.bytes());
        self.sendControlLine(rb.bytes());
    }

    pub fn actionAgentTab(self: *BrowserManager, tab_id: u64, action: []const u8, epoch: u64) !void {
        const reload = std.mem.eql(u8, action, "reload");
        if (!reload and !std.mem.eql(u8, action, "back") and !std.mem.eql(u8, action, "forward") and !std.mem.eql(u8, action, "stop")) return error.InvalidArgs;
        if (reload) try self.ensureRunning();
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const tab = self.findTabLocked(tab_id) orelse return error.TabNotFound;
        try self.checkAgentTabLocked(tab, epoch);
        if (tab.needs_reload) {
            if (!reload) return error.TabNeedsReload;
            if (!isUrlAllowed(tab.url) or shared.origin.isLocalFileUrl(tab.url)) return error.UrlBlockedByPolicy;
            try self.restoreTabLocked(tab, true);
            self.sendVisibleTabsLocked();
            return;
        }
        var buf: [160]u8 = undefined;
        const msg = try std.fmt.bufPrint(&buf, "{{\"type\":\"{s}\",\"tab_id\":{d}}}", .{ action, tab_id });
        try self.sendLocked(msg);
    }

    pub fn actionTab(self: *BrowserManager, tab_id: u64, action: []const u8) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        var buf: [160]u8 = undefined;
        const msg = if (std.mem.eql(u8, action, "focus"))
            std.fmt.bufPrint(&buf, "{{\"type\":\"focus_tab\",\"tab_id\":{d},\"focused\":true}}", .{tab_id}) catch return
        else if (std.mem.eql(u8, action, "back") or std.mem.eql(u8, action, "forward") or std.mem.eql(u8, action, "reload") or std.mem.eql(u8, action, "stop"))
            std.fmt.bufPrint(&buf, "{{\"type\":\"{s}\",\"tab_id\":{d}}}", .{ action, tab_id }) catch return
        else
            return;
        self.sendControlLine(msg);
    }

    fn sendCloseLocked(self: *BrowserManager, tab_id: u64) void {
        var buf: [96]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "{{\"type\":\"close_tab\",\"tab_id\":{d}}}", .{tab_id}) catch return;
        self.sendControlLine(msg);
    }

    pub fn closeTab(self: *BrowserManager, tab_id: u64) bool {
        return self.closeTabMode(tab_id, null) catch unreachable;
    }

    pub fn closeAgentTab(self: *BrowserManager, tab_id: u64, epoch: u64) !bool {
        return self.closeTabMode(tab_id, epoch);
    }

    fn closeTabMode(self: *BrowserManager, tab_id: u64, agent_epoch: ?u64) !bool {
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        for (self.tabs.items, 0..) |t, i| {
            if (t.tab_id == tab_id) {
                if (agent_epoch) |epoch| try self.checkAgentTabLocked(&t, epoch);
                var rem = self.tabs.orderedRemove(i);
                self.cdp_cv.broadcast(io);
                self.control.closedLocked(a, rem, self.tabs.items);
                self.rememberClosedTabLocked(rem);
                const pinned = rem.pinned;
                rem.deinit(a);
                self.revision += 1;
                if (pinned) self.savePersistedLocked();
                self.sendCloseLocked(tab_id);
                self.sendVisibleTabsLocked();
                return true;
            }
        }
        return false;
    }

    // ── Tab commands from the GUI ─────────────────────────────────────────────

    /// The tab, open in the running engine. Callers hold "mu".
    fn liveTabLocked(self: *BrowserManager, tab_id: u64) !*BrowserTabState {
        const t = self.findTabLocked(tab_id) orelse return error.TabNotFound;
        if (!self.isConnected() or !t.in_engine) return error.BrowserEngineNotRunning;
        return t;
    }

    pub fn setPinned(self: *BrowserManager, tab_id: u64, pinned: bool) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const t = self.findTabLocked(tab_id) orelse return error.TabNotFound;
        if (t.pinned == pinned) return;
        t.pinned = pinned;
        self.revision += 1;
        self.savePersistedLocked();
    }

    /// One zoom step in (dir > 0) or out (dir < 0), or back to 100% (dir == 0).
    pub fn zoomTab(self: *BrowserManager, tab_id: u64, dir: i32) !f64 {
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const t = try self.liveTabLocked(tab_id);
        const next = stepZoom(t.zoom, dir);
        var num: [32]u8 = undefined;
        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(a);
        var f = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &f, "type", "set_zoom");
        try rb.fieldInt(a, &f, "tab_id", tab_id);
        try rb.fieldRaw(a, &f, "factor", try std.fmt.bufPrint(&num, "{d}", .{next}));
        try rb.endObject(a);
        try self.sendBuilderLocked(&rb);
        t.zoom = next;
        self.revision += 1;
        return next;
    }

    /// Find "query" in the page. An empty query stops the find and clears the selection.
    pub fn findInTab(self: *BrowserManager, tab_id: u64, query: []const u8, forward: bool, find_next: bool) !void {
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const t = try self.liveTabLocked(tab_id);
        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(a);
        var f = true;
        try rb.beginObject(a);
        if (query.len == 0) {
            try rb.fieldString(a, &f, "type", "stop_find");
            try rb.fieldInt(a, &f, "tab_id", tab_id);
            try rb.fieldBool(a, &f, "clear_selection", true);
        } else {
            try rb.fieldString(a, &f, "type", "find");
            try rb.fieldInt(a, &f, "tab_id", tab_id);
            try rb.fieldString(a, &f, "query", query);
            try rb.fieldBool(a, &f, "forward", forward);
            try rb.fieldBool(a, &f, "match_case", false);
            try rb.fieldBool(a, &f, "find_next", find_next);
        }
        try rb.endObject(a);
        try self.sendBuilderLocked(&rb);
        try replaceOwned(a, &t.find_query, query);
        if (query.len == 0 or !find_next) {
            t.find_count = 0;
            t.find_active = 0;
        }
        self.revision += 1;
    }

    /// Answer the open JavaScript dialog. The engine event "dialog_closed" clears it.
    pub fn answerDialog(self: *BrowserManager, tab_id: u64, dialog_id: u64, accept: bool, text: []const u8) !void {
        return self.answerDialogMode(tab_id, dialog_id, accept, text, null);
    }

    pub fn answerAgentDialog(self: *BrowserManager, tab_id: u64, dialog_id: u64, accept: bool, text: []const u8, epoch: u64) !void {
        return self.answerDialogMode(tab_id, dialog_id, accept, text, epoch);
    }

    fn answerDialogMode(self: *BrowserManager, tab_id: u64, dialog_id: u64, accept: bool, text: []const u8, agent_epoch: ?u64) !void {
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const t = self.findTabLocked(tab_id) orelse return error.TabNotFound;
        if (agent_epoch) |epoch| try self.checkAgentTabLocked(t, epoch);
        if (t.dialog_json.len == 0 or t.dialog_id != dialog_id) return error.DialogNotPending;
        _ = try self.liveTabLocked(tab_id);
        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(a);
        var f = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &f, "type", "answer_dialog");
        try rb.fieldInt(a, &f, "tab_id", tab_id);
        try rb.fieldInt(a, &f, "id", dialog_id);
        try rb.fieldBool(a, &f, "accept", accept);
        try rb.fieldString(a, &f, "text", text);
        try rb.endObject(a);
        try self.sendBuilderLocked(&rb);
    }

    /// Answer the open permission prompt. With "persist", the decision is kept for the
    /// origin and kinds of a media prompt, and later prompts get it without the GUI.
    /// The engine event "permission_dismissed" clears the prompt.
    pub fn answerPermission(self: *BrowserManager, tab_id: u64, request_id: u64, allow: bool, persist: bool) !void {
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const t = self.findTabLocked(tab_id) orelse return error.TabNotFound;
        if (t.permission_json.len == 0 or t.permission_id != request_id) return error.PermissionNotPending;
        _ = try self.liveTabLocked(tab_id);
        const p = try std.json.parseFromSlice(PermissionPrompt, a, t.permission_json, .{ .ignore_unknown_fields = true });
        defer p.deinit();
        if (persist and (t.agent_driven or !canRememberPermission(p.value))) return error.PermissionCannotBeRemembered;
        try self.sendAnswerPermissionLocked(tab_id, request_id, allow);
        if (!persist) return;
        for (p.value.kinds) |k| {
            const key = try mediaPermissionKeyAlloc(a, p.value.origin, k);
            defer a.free(key);
            try self.putRememberedLocked(key, allow);
        }
        self.savePersistedLocked();
    }

    /// Page commands of the engine: print, dev_tools, exit_fullscreen, set_muted.
    pub fn nativeAction(self: *BrowserManager, tab_id: u64, action: []const u8, muted: bool) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const t = try self.liveTabLocked(tab_id);
        var active = false;
        const cmd: []const u8 = if (std.mem.eql(u8, action, "print"))
            "print"
        else if (std.mem.eql(u8, action, "dev_tools") or std.mem.eql(u8, action, "devtools"))
            "dev_tools"
        else if (std.mem.eql(u8, action, "exit_fullscreen"))
            "exit_fullscreen"
        else if (std.mem.eql(u8, action, "fullscreen")) blk: {
            // Only a page can enter fullscreen (the Fullscreen API needs a user gesture).
            // The engine can only leave it.
            if (!t.fullscreen) return error.FullscreenNotActive;
            break :blk "exit_fullscreen";
        } else if (std.mem.eql(u8, action, "set_muted")) blk: {
            active = muted;
            break :blk "set_muted";
        } else return error.UnknownBrowserCommand;
        var buf: [128]u8 = undefined;
        const line = try std.fmt.bufPrint(&buf, "{{\"type\":\"{s}\",\"tab_id\":{d},\"active\":{}}}", .{ cmd, tab_id, active });
        try self.sendLocked(line);
    }

    /// "cancel_download" goes to the engine. "open_download" and "reveal_download" open
    /// the finished file, or its folder, with the desktop handler. "id" is the download
    /// id or its path.
    pub fn downloadAction(self: *BrowserManager, id: []const u8, action: []const u8) !void {
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        var target: []u8 = undefined;
        {
            self.mu.lockUncancelable(io);
            defer self.mu.unlock(io);
            const d = for (self.downloads.items) |*d| {
                if (std.mem.eql(u8, d.id, id) or (d.path.len > 0 and std.mem.eql(u8, d.path, id))) break d;
            } else return error.DownloadNotFound;
            if (std.mem.eql(u8, action, "cancel_download")) {
                if (!d.isActive()) return error.DownloadNotActive;
                const engine_id = std.fmt.parseInt(u64, d.id, 10) catch return error.DownloadNotActive;
                try self.sendDownloadCommandLocked(d.tab_id, engine_id, "cancel", "");
                return;
            }
            const reveal = std.mem.eql(u8, action, "reveal_download");
            if (!reveal and !std.mem.eql(u8, action, "open_download")) return error.UnknownDownloadAction;
            if (!std.mem.eql(u8, d.state, "completed") or !std.fs.path.isAbsolute(d.path)) return error.DownloadNotCompleted;
            target = try a.dupe(u8, if (reveal) (std.fs.path.dirname(d.path) orelse d.path) else d.path);
        }
        defer a.free(target);
        try openWithSystem(a, target);
    }

    /// Print the page to a PDF file in the downloads folder. Returns the path (caller frees).
    pub fn savePdf(self: *BrowserManager, tab_id: u64) ![]u8 {
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        var name: []u8 = undefined;
        var dir: []u8 = undefined;
        {
            self.mu.lockUncancelable(io);
            defer self.mu.unlock(io);
            const t = try self.liveTabLocked(tab_id);
            if (!std.fs.path.isAbsolute(self.downloads_dir)) return error.NoDownloadsFolder;
            name = try std.fmt.allocPrint(a, "{s}.pdf", .{if (t.title.len > 0) t.title else "page"});
            errdefer a.free(name);
            dir = try a.dupe(u8, self.downloads_dir);
        }
        defer a.free(name);
        defer a.free(dir);
        std.mem.replaceScalar(u8, name, '/', '-');
        std.mem.replaceScalar(u8, name, '\\', '-');

        const reply = try self.cdpCallAlloc(tab_id, "Page.printToPDF", "{\"printBackground\":true,\"preferCSSPageSize\":true}", pdf_timeout_ms);
        defer a.free(reply.result);
        if (!reply.ok) return error.PrintToPdfFailed;
        const parsed = std.json.parseFromSlice(struct { data: []const u8 = "" }, a, reply.result, .{ .ignore_unknown_fields = true }) catch return error.PrintToPdfFailed;
        defer parsed.deinit();
        const b64 = parsed.value.data;
        // "JVBERi0" is base64 of "%PDF-".
        if (!std.mem.startsWith(u8, b64, "JVBERi0")) return error.PrintToPdfFailed;
        const dec = std.base64.standard.Decoder;
        const size = dec.calcSizeForSlice(b64) catch return error.PrintToPdfFailed;
        const bytes = try a.alloc(u8, size);
        defer a.free(bytes);
        dec.decode(bytes, b64) catch return error.PrintToPdfFailed;

        std.Io.Dir.cwd().createDirPath(io, dir) catch {};
        const path = try uniqueFilePathAlloc(a, io, dir, name);
        errdefer a.free(path);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
        {
            // List the file with the downloads, as a finished download.
            self.mu.lockUncancelable(io);
            defer self.mu.unlock(io);
            self.addFinishedFileLocked(tab_id, path, "application/pdf", bytes.len) catch {};
        }
        return path;
    }

    fn addFinishedFileLocked(self: *BrowserManager, tab_id: u64, path: []const u8, mime: []const u8, size: usize) !void {
        const a = self.allocator;
        const id = try std.fmt.allocPrint(a, "file-{d}", .{self.next_local_download});
        errdefer a.free(id);
        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(a);
        var f = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &f, "id", id);
        try rb.fieldInt(a, &f, "tab_id", tab_id);
        try rb.fieldString(a, &f, "name", std.fs.path.basename(path));
        try rb.fieldString(a, &f, "mime", mime);
        try rb.fieldInt(a, &f, "bytes", size);
        try rb.fieldInt(a, &f, "total", size);
        try rb.fieldString(a, &f, "state", "completed");
        try rb.fieldString(a, &f, "path", path);
        try rb.endObject(a);
        const js = try a.dupe(u8, rb.bytes());
        errdefer a.free(js);
        const state = try a.dupe(u8, "completed");
        errdefer a.free(state);
        const p = try a.dupe(u8, path);
        errdefer a.free(p);
        try self.insertDownloadLocked(.{ .id = id, .tab_id = tab_id, .state = state, .path = p, .json = js });
        self.next_local_download += 1;
        self.revision += 1;
    }

    /// Clear the cookies and site storage ("cookies") and/or the cache storage ("cache")
    /// of the site in the tab. "origin" (a URL or origin from the GUI) must still match
    /// the page, so a navigation between the click and the call clears nothing.
    pub fn clearSiteData(self: *BrowserManager, tab_id: u64, origin_hint: []const u8, cookies: bool, cache: bool) !void {
        if (!cookies and !cache) return error.NothingToClear;
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        var params: []u8 = undefined;
        {
            self.mu.lockUncancelable(io);
            defer self.mu.unlock(io);
            const t = try self.liveTabLocked(tab_id);
            const origin = siteOrigin(t.url);
            if (origin.len == 0) return error.NoSiteOrigin;
            if (origin_hint.len > 0 and !std.mem.eql(u8, siteOrigin(origin_hint), origin)) return error.SiteChanged;
            const types = if (cookies and cache)
                "cookies,local_storage,indexeddb,file_systems,websql,cache_storage"
            else if (cookies)
                "cookies,local_storage,indexeddb,file_systems,websql"
            else
                "cache_storage";
            var rb: shared.json_raw.RawBuilder = .{};
            errdefer rb.deinit(a);
            var f = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &f, "origin", origin);
            try rb.fieldString(a, &f, "storageTypes", types);
            try rb.endObject(a);
            params = try rb.buf.toOwnedSlice(a);
        }
        defer a.free(params);
        const reply = try self.cdpCallAlloc(tab_id, "Storage.clearDataForOrigin", params, cdp_timeout_ms);
        defer a.free(reply.result);
        if (!reply.ok) return error.ClearSiteDataFailed;
    }

    // ── Library ──────────────────────────────────────────────────────────────

    // -- Page menu, file chooser, language, site settings, reopen ----------------

    /// Run a command of the open page context menu (Go ContextMenuAction). The
    /// engine runs the command and closes the menu. "open_link" and "open_image"
    /// open the menu target in a new tab of the same session.
    pub fn contextMenuAction(self: *BrowserManager, tab_id: u64, menu_id: u64, action: []const u8) !void {
        var known = false;
        for (context_menu_commands) |c| {
            if (std.mem.eql(u8, c, action)) known = true;
        }
        if (!known) return error.UnknownMenuCommand;
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        var open_url: []u8 = &.{};
        defer a.free(open_url);
        var thread_id: []u8 = &.{};
        defer a.free(thread_id);
        {
            self.mu.lockUncancelable(io);
            defer self.mu.unlock(io);
            const t = try self.liveTabLocked(tab_id);
            if (t.context_menu_json.len == 0 or t.context_menu_id != menu_id) return error.MenuClosed;
            const open_link = std.mem.eql(u8, action, "open_link");
            if (open_link or std.mem.eql(u8, action, "open_image")) {
                const Menu = struct { link: []const u8 = "", image: []const u8 = "" };
                const p = std.json.parseFromSlice(Menu, a, t.context_menu_json, .{ .ignore_unknown_fields = true }) catch return error.MenuClosed;
                defer p.deinit();
                const target = if (open_link) p.value.link else p.value.image;
                if (target.len == 0) return error.NoMenuTarget;
                open_url = try a.dupe(u8, target);
                thread_id = try a.dupe(u8, t.thread_id);
            }
            var rb: shared.json_raw.RawBuilder = .{};
            defer rb.deinit(a);
            var f = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &f, "type", "context_menu_action");
            try rb.fieldInt(a, &f, "tab_id", tab_id);
            try rb.fieldInt(a, &f, "id", menu_id);
            try rb.fieldString(a, &f, "cmd", action);
            try rb.endObject(a);
            try self.sendBuilderLocked(&rb);
            t.clearContextMenu(a);
            self.revision += 1;
        }
        if (open_url.len > 0) _ = try self.openTab(thread_id, open_url);
    }

    /// Answer the open page file chooser (Go AnswerFilePicker). No paths cancel
    /// the chooser. Every path must be absolute.
    pub fn answerFilePicker(self: *BrowserManager, tab_id: u64, picker_id: u64, paths: []const []const u8) !void {
        return self.answerFilePickerMode(tab_id, picker_id, paths, null);
    }

    pub fn answerAgentFilePicker(self: *BrowserManager, tab_id: u64, picker_id: u64, paths: []const []const u8, epoch: u64) !void {
        return self.answerFilePickerMode(tab_id, picker_id, paths, epoch);
    }

    fn answerFilePickerMode(self: *BrowserManager, tab_id: u64, picker_id: u64, paths: []const []const u8, agent_epoch: ?u64) !void {
        for (paths) |p| {
            if (!std.fs.path.isAbsolute(p)) return error.PathNotAbsolute;
        }
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const t = try self.liveTabLocked(tab_id);
        if (agent_epoch) |epoch| try self.checkAgentTabLocked(t, epoch);
        if (t.file_picker_json.len == 0 or t.file_picker_id != picker_id) return error.FilePickerClosed;
        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(a);
        var f = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &f, "type", "answer_file_picker");
        try rb.fieldInt(a, &f, "tab_id", tab_id);
        try rb.fieldInt(a, &f, "id", picker_id);
        try rb.fieldKey(a, &f, "paths");
        try rb.beginArray(a);
        for (paths, 0..) |p, i| {
            if (i > 0) try rb.appendByte(a, ',');
            try rb.appendQuoted(a, p);
        }
        try rb.endArray(a);
        try rb.endObject(a);
        try self.sendBuilderLocked(&rb);
        t.clearFilePicker(a);
        self.revision += 1;
    }

    /// Send the app language to the running engine (Go SyncLanguage). An empty
    /// `language` reads the persisted prefs. Without a running engine this does
    /// nothing: the next engine start reads the prefs.
    pub fn syncLanguage(self: *BrowserManager, language: []const u8) !void {
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        const tag = if (language.len > 0) languageTagFor(language) else persistedLanguageTag(a, io, self.data_dir);
        if (tag.len == 0) return;
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        if (!self.isConnected()) return;
        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(a);
        var f = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &f, "type", "set_language");
        try rb.fieldString(a, &f, "language", tag);
        try rb.endObject(a);
        try self.sendBuilderLocked(&rb);
    }

    /// The URL of the tab when it still shows `origin` (Go siteDataURL).
    fn siteUrlAlloc(self: *BrowserManager, a: Allocator, tab_id: u64, origin: []const u8) ![]u8 {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const t = self.findTabLocked(tab_id) orelse return error.TabNotFound;
        const actual = siteOrigin(t.url);
        if (origin.len == 0 or !std.mem.eql(u8, actual, origin)) return error.SiteChanged;
        return a.dupe(u8, t.url);
    }

    /// Cookie count and saved permission choices of the site in the tab (Go
    /// ReadSiteData). Cookie names and values stay in the engine. Result:
    /// {"cookie_count":n,"permissions":{"camera":true,...}}.
    pub fn siteDataJsonAlloc(self: *BrowserManager, a: Allocator, tab_id: u64, origin: []const u8) ![]u8 {
        const ma = self.allocator;
        const page_url = try self.siteUrlAlloc(a, tab_id, origin);
        defer a.free(page_url);
        const site_url = try std.fmt.allocPrint(a, "{s}/", .{origin});
        defer a.free(site_url);
        var pb: shared.json_raw.RawBuilder = .{};
        defer pb.deinit(a);
        var pf = true;
        try pb.beginObject(a);
        try pb.fieldKey(a, &pf, "urls");
        try pb.beginArray(a);
        try pb.appendQuoted(a, page_url);
        try pb.appendByte(a, ',');
        try pb.appendQuoted(a, site_url);
        try pb.endArray(a);
        try pb.endObject(a);
        const cookies = try self.cdpCallAlloc(tab_id, "Network.getCookies", pb.bytes(), cdp_timeout_ms);
        defer ma.free(cookies.result);
        if (!cookies.ok) return error.SiteDataFailed;
        const Cookies = struct { cookies: []const std.json.Value = &.{} };
        const cp = std.json.parseFromSlice(Cookies, a, cookies.result, .{ .ignore_unknown_fields = true }) catch return error.SiteDataFailed;
        defer cp.deinit();

        var perms: std.StringArrayHashMapUnmanaged(bool) = .empty;
        defer perms.deinit(a);
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const aa = arena.allocator();
        const op = try std.fmt.allocPrint(a, "{{\"origin\":{f}}}", .{std.json.fmt(origin, .{})});
        defer a.free(op);
        // Engine permission settings are optional, as in Go: a failure leaves them out.
        if (self.cdpCallAlloc(tab_id, "Kephal.sitePermissions", op, cdp_timeout_ms)) |settings| {
            defer ma.free(settings.result);
            if (settings.ok) {
                if (std.json.parseFromSliceLeaky(std.json.Value, aa, settings.result, .{})) |v| {
                    if (v == .object) {
                        var it = v.object.iterator();
                        while (it.next()) |kv| {
                            if (kv.value_ptr.* == .bool) try perms.put(a, kv.key_ptr.*, kv.value_ptr.bool);
                        }
                    }
                } else |_| {}
            }
        } else |_| {}
        {
            const io = std.Io.Threaded.global_single_threaded.io();
            self.mu.lockUncancelable(io);
            defer self.mu.unlock(io);
            const prefix = try std.fmt.allocPrint(aa, "media|{s}|", .{origin});
            for (self.remembered.keys(), self.remembered.values()) |k, allow| {
                if (!std.mem.startsWith(u8, k, prefix)) continue;
                try perms.put(a, try aa.dupe(u8, k[prefix.len..]), allow);
            }
        }

        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(a);
        var f = true;
        try rb.beginObject(a);
        try rb.fieldInt(a, &f, "cookie_count", cp.value.cookies.len);
        if (perms.count() > 0) {
            try rb.fieldKey(a, &f, "permissions");
            try rb.beginObject(a);
            var pf2 = true;
            for (perms.keys(), perms.values()) |k, v| try rb.fieldBool(a, &pf2, k, v);
            try rb.endObject(a);
        }
        try rb.endObject(a);
        return rb.buf.toOwnedSlice(a);
    }

    /// Reset the engine permission settings of the site in the tab and forget
    /// the remembered prompt answers of that origin (Go ResetSitePermissions).
    pub fn resetSitePermissions(self: *BrowserManager, tab_id: u64, origin: []const u8) !void {
        const a = self.allocator;
        const page_url = try self.siteUrlAlloc(a, tab_id, origin);
        a.free(page_url);
        const op = try std.fmt.allocPrint(a, "{{\"origin\":{f},\"reset\":true}}", .{std.json.fmt(origin, .{})});
        defer a.free(op);
        const reply = try self.cdpCallAlloc(tab_id, "Kephal.sitePermissions", op, cdp_timeout_ms);
        defer a.free(reply.result);
        if (!reply.ok) return error.SitePermissionsFailed;

        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const media = try std.fmt.allocPrint(a, "media|{s}|", .{origin});
        defer a.free(media);
        const plain = try std.fmt.allocPrint(a, "{s}|", .{origin});
        defer a.free(plain);
        var removed = false;
        var i: usize = 0;
        while (i < self.remembered.count()) {
            const k = self.remembered.keys()[i];
            if (std.mem.startsWith(u8, k, media) or std.mem.startsWith(u8, k, plain)) {
                self.remembered.orderedRemoveAt(i);
                a.free(k);
                removed = true;
            } else i += 1;
        }
        if (removed) self.savePersistedLocked();
        self.revision += 1;
    }

    /// Remember a tab that the GUI closed (Go rememberClosedTabLocked). Pages
    /// without a web origin are not kept. Caller holds `mu`.
    fn rememberClosedTabLocked(self: *BrowserManager, t: BrowserTabState) void {
        if (!isHistoryUrl(t.url)) return;
        const a = self.allocator;
        var count: usize = 0;
        var oldest: ?usize = null;
        for (self.closed_tabs.items, 0..) |c, i| {
            if (!std.mem.eql(u8, c.thread_id, t.thread_id)) continue;
            count += 1;
            if (oldest == null) oldest = i;
        }
        if (count >= max_closed_tabs_per_thread) {
            if (oldest) |i| self.closed_tabs.orderedRemove(i).deinit(a);
        }
        const thread_id = a.dupe(u8, t.thread_id) catch return;
        const url = a.dupe(u8, t.url) catch {
            a.free(thread_id);
            return;
        };
        self.closed_tabs.append(a, .{ .thread_id = thread_id, .url = url, .pinned = t.pinned }) catch {
            a.free(thread_id);
            a.free(url);
        };
    }

    /// Open the most recently closed tab of a session again (Go ReopenClosedTab).
    /// Returns the new tab ID.
    pub fn reopenClosedTab(self: *BrowserManager, thread_id: []const u8) !u64 {
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        const last: ClosedTab = blk: {
            self.mu.lockUncancelable(io);
            defer self.mu.unlock(io);
            var i = self.closed_tabs.items.len;
            while (i > 0) {
                i -= 1;
                if (std.mem.eql(u8, self.closed_tabs.items[i].thread_id, thread_id)) break :blk self.closed_tabs.orderedRemove(i);
            }
            return error.NoClosedTab;
        };
        const tab_id = self.openTab(last.thread_id, last.url) catch |err| {
            // Keep the entry so a later reopen can try again.
            self.mu.lockUncancelable(io);
            defer self.mu.unlock(io);
            self.closed_tabs.append(a, last) catch last.deinit(a);
            return err;
        };
        defer last.deinit(a);
        if (last.pinned) self.setPinned(tab_id, true) catch {};
        return tab_id;
    }

    /// Save (saved) or remove (not saved) a bookmark. Removing a missing bookmark is a no-op.
    pub fn setBookmark(self: *BrowserManager, url: []const u8, title: []const u8, saved: bool) !void {
        if (siteOrigin(url).len == 0) return error.InvalidBookmarkUrl;
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const idx = for (self.bookmarks.items, 0..) |b, i| {
            if (std.mem.eql(u8, b.url, url)) break i;
        } else null;
        if (saved) {
            if (idx) |i| {
                if (title.len > 0) try replaceOwned(a, &self.bookmarks.items[i].title, title);
            } else try self.addBookmarkLocked(url, title, .front);
        } else if (idx) |i| {
            const b = self.bookmarks.orderedRemove(i);
            a.free(b.url);
            a.free(b.title);
        }
        self.revision += 1;
        self.savePersistedLocked();
    }

    /// Remove the history rows of "url", or all rows. Returns the count removed.
    pub fn removeHistory(self: *BrowserManager, url: []const u8, all: bool) usize {
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        var removed: usize = 0;
        var i: usize = 0;
        while (i < self.history.items.len) {
            if (all or std.mem.eql(u8, self.history.items[i].url, url)) {
                freeHistory(a, self.history.orderedRemove(i));
                removed += 1;
            } else i += 1;
        }
        if (removed > 0) {
            self.revision += 1;
            self.savePersistedLocked();
        }
        return removed;
    }

    pub fn bookmarksJsonAlloc(self: *BrowserManager, a: Allocator) ![]u8 {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(a);
        try self.appendBookmarksJsonLocked(&rb, a);
        return rb.buf.toOwnedSlice(a);
    }

    pub fn historyJsonAlloc(self: *BrowserManager, a: Allocator) ![]u8 {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(a);
        try self.appendHistoryJsonLocked(&rb, a);
        return rb.buf.toOwnedSlice(a);
    }

    pub fn downloadsJsonAlloc(self: *BrowserManager, a: Allocator) ![]u8 {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(a);
        var first = true;
        try rb.beginArray(a);
        for (self.downloads.items) |d| try rb.appendArrayRawItem(a, &first, d.json);
        try rb.endArray(a);
        return rb.buf.toOwnedSlice(a);
    }

    pub fn stateJsonAlloc(self: *BrowserManager) ![]u8 {
        return self.stateJsonForThreadAlloc(null);
    }

    pub fn stateJsonForThreadAlloc(self: *BrowserManager, thread_id: ?[]const u8) ![]u8 {
        const a = self.allocator;
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);

        // A status call may overlap a transition. Decide what it can expose
        // under the same lock that protects tab URLs, titles and prompts.
        if (thread_id) |tid| if (self.control.pendingLocked(tid) != null)
            return a.dupe(u8, "{\"ownership\":\"user\",\"tabs\":[],\"next\":\"browser_wait_for_control\"}");

        const has_err = !self.isConnected() and self.last_error.len > 0;
        const status_str = if (self.isConnected()) "ready" else if (has_err) "error" else if (self.engine_bin.len > 0) "stopped" else "missing";
        var rb: shared.json_raw.RawBuilder = .{};
        errdefer rb.deinit(a);
        try rb.appendRaw(a, "{\"engine\":{");
        var ef = true;
        try rb.fieldString(a, &ef, "status", status_str);
        if (thread_id == null) try rb.fieldString(a, &ef, "socket_path", self.socket_path);
        try rb.fieldInt(a, &ef, "chromium_major", @as(u32, 158));
        if (thread_id == null) try rb.fieldInt(a, &ef, "engine_pid", self.engine_pid);
        try rb.fieldBool(a, &ef, "shm_frames", true);
        try rb.fieldBool(a, &ef, "cef", true);
        try rb.fieldBool(a, &ef, "hung", false);
        try rb.fieldKey(a, &ef, "install");
        var inf = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &inf, "status", if (self.engine_bin.len > 0) "installed" else "idle");
        if (thread_id == null) try rb.fieldString(a, &inf, "binary_path", self.engine_bin);
        try rb.fieldBool(a, &inf, "bundled", self.engine_bin.len > 0);
        if (has_err) try rb.fieldString(a, &inf, "error", self.last_error);
        try rb.endObject(a);
        try rb.appendRaw(a, "}");
        if (thread_id == null) if (self.reveal) |request| {
            const json = try std.json.Stringify.valueAlloc(a, request, .{});
            defer a.free(json);
            var top = false;
            try rb.fieldRaw(a, &top, "reveal", json);
        };
        if (thread_id) |tid| {
            var top = false;
            try rb.fieldString(a, &top, "ownership", "agent");
            if (self.control.userPageLocked(tid)) |id| try rb.fieldInt(a, &top, "user_tab_id", id);
        }
        try rb.appendRaw(a, ",\"tabs\":[");
        var first_tab = true;
        for (self.tabs.items) |t| {
            if (thread_id) |tid| if (!std.mem.eql(u8, t.thread_id, tid)) continue;
            if (!first_tab) try rb.appendByte(a, ',');
            first_tab = false;
            try rb.appendRaw(a, "{\"snapshot\":{");
            var sf = true;
            try rb.fieldInt(a, &sf, "tab_id", t.tab_id);
            try rb.fieldString(a, &sf, "url", t.url);
            if (t.agent_driven) try rb.fieldBool(a, &sf, "agent_driven", true);
            var num: [32]u8 = undefined;
            try rb.fieldRaw(a, &sf, "zoom", try std.fmt.bufPrint(&num, "{d}", .{t.zoom}));
            if (t.cursor.len > 0) try rb.fieldString(a, &sf, "cursor", t.cursor);
            if (t.fullscreen) try rb.fieldBool(a, &sf, "fullscreen", true);
            if (t.muted) try rb.fieldBool(a, &sf, "muted", true);
            try rb.fieldString(a, &sf, "title", t.title);
            if (thread_id == null and t.favicon.len > 0) try rb.fieldString(a, &sf, "favicon", t.favicon);
            try rb.fieldBool(a, &sf, "loading", t.loading);
            try rb.fieldBool(a, &sf, "can_go_back", t.can_go_back);
            try rb.fieldBool(a, &sf, "can_go_forward", t.can_go_forward);
            if (t.load_error.len > 0) try rb.fieldString(a, &sf, "load_error", t.load_error);
            try rb.appendRaw(a, "},\"thread_id\":");
            try rb.appendQuoted(a, t.thread_id);
            try rb.appendRaw(a, ",\"residency\":{\"phase\":");
            try rb.appendQuoted(a, @tagName(t.phase));
            try rb.appendRaw(a, "}");
            var rf = false;
            if (thread_id == null) if (self.control.pendingLocked(t.thread_id)) |request| {
                const json = try std.json.Stringify.valueAlloc(a, request, .{});
                defer a.free(json);
                try rb.fieldRaw(a, &rf, "handoff", json);
            } else if (self.control.agentLocked(t.thread_id)) |active| {
                const json = try std.json.Stringify.valueAlloc(a, active, .{});
                defer a.free(json);
                try rb.fieldRaw(a, &rf, "agent_control", json);
            };
            if (t.pinned) try rb.fieldBool(a, &rf, "pinned", true);
            if (thread_id != null and t.needs_reload) try rb.fieldBool(a, &rf, "needs_reload", true);
            if (thread_id != null and t.opener_tab_id != 0) try rb.fieldInt(a, &rf, "opener_tab_id", t.opener_tab_id);
            if (thread_id != null and t.last_blocked_popup_url.len != 0) try rb.fieldString(a, &rf, "last_blocked_popup_url", t.last_blocked_popup_url);
            if (t.find_query.len > 0) {
                try rb.fieldString(a, &rf, "find_query", t.find_query);
                try rb.fieldInt(a, &rf, "find_count", t.find_count);
                try rb.fieldInt(a, &rf, "find_active", t.find_active);
            }
            if (t.dialog_json.len > 0) try rb.fieldRaw(a, &rf, "pending_dialog", t.dialog_json);
            if (t.permission_json.len > 0) try rb.fieldRaw(a, &rf, "pending_permission", t.permission_json);
            if (thread_id == null and t.context_menu_json.len > 0) try rb.fieldRaw(a, &rf, "context_menu", t.context_menu_json);
            if (t.file_picker_json.len > 0) try rb.fieldRaw(a, &rf, "file_picker", t.file_picker_json);
            try rb.fieldKey(a, &rf, "downloads");
            try rb.beginArray(a);
            var df = true;
            for (self.downloads.items) |d| {
                if (d.tab_id != t.tab_id) continue;
                if (thread_id == null) {
                    try rb.appendArrayRawItem(a, &df, d.json);
                } else {
                    // The desktop needs the destination path. The agent only
                    // needs the filename and transfer state for verification.
                    const Info = struct { id: []const u8, state: []const u8 = "", name: []const u8 = "", bytes: u64 = 0, total: u64 = 0 };
                    const info = std.json.parseFromSlice(Info, a, d.json, .{ .ignore_unknown_fields = true }) catch continue;
                    defer info.deinit();
                    var public = info.value;
                    public.name = std.fs.path.basename(public.name);
                    const json = try std.json.Stringify.valueAlloc(a, public, .{});
                    defer a.free(json);
                    try rb.appendArrayRawItem(a, &df, json);
                }
            }
            try rb.endArray(a);
            try rb.appendRaw(a, "}");
        }
        try rb.appendRaw(a, "]}");
        return rb.buf.toOwnedSlice(a);
    }
};

test "BrowserManager scopes real popup ids, blocked links, permission prompts and download metadata" {
    const a = std.testing.allocator;
    var bm = try BrowserManager.init(a, ":memory:", "");
    defer bm.deinit();
    const first = try bm.openTab("one", "https://example.org");
    try std.testing.expectEqual(@as(u64, 1), first);
    bm.applyControlEvent(
        \\{"type":"popup_created","tab_id":1,"tab":{"tab_id":4503599627370497,"title":"Child","url":"https://example.org/window"}}
    );
    const agent = try bm.openAgentTab("two", "https://second.example.org/");
    try std.testing.expectEqual(@as(u64, 2), agent);
    try std.testing.expectError(error.UrlBlockedByPolicy, bm.openAgentTab("two", "file:///local.txt"));
    try std.testing.expectError(error.UrlBlockedByPolicy, bm.navigateAgentTab(agent, "file:///local.txt", 0));
    bm.applyControlEvent(
        \\{"type":"popup_blocked","tab_id":2,"url":"https://second.example.org/blocked"}
    );
    bm.applyControlEvent(
        \\{"type":"download","tab_id":2,"file":{"id":"5","name":"records.csv","path":"/private/folder/records.csv","state":"completed","bytes":500,"total":500}}
    );
    bm.applyControlEvent(
        \\{"type":"popup_created","tab_id":2,"tab":{"tab_id":4503599627370498,"url":"https://invalid.example"}}
    );
    bm.applyControlEvent(
        \\{"type":"popup_created","tab_id":999,"tab":{"tab_id":4503599627370499,"url":"https://invalid.example"}}
    );
    try std.testing.expectEqual(@as(usize, 3), bm.tabs.items.len);
    const own = try bm.stateJsonForThreadAlloc("one");
    defer a.free(own);
    try std.testing.expect(std.mem.indexOf(u8, own, "\"opener_tab_id\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, own, "records.csv") == null);
    const other = try bm.stateJsonForThreadAlloc("two");
    defer a.free(other);
    try std.testing.expect(std.mem.indexOf(u8, other, "Child") == null);
    try std.testing.expect(std.mem.indexOf(u8, other, "/blocked") != null);
    try std.testing.expect(std.mem.indexOf(u8, other, "/private") == null);
    try std.testing.expect(std.mem.indexOf(u8, other, "records.csv") != null);
    try std.testing.expect(std.mem.indexOf(u8, other, "\"bytes\":500") != null);
    const all = try bm.stateJsonAlloc();
    defer a.free(all);
    try std.testing.expect(std.mem.indexOf(u8, all, "/private/folder") != null);
    try bm.navigateAgentTab(agent, "https://second.example.org/new", 0);
    try std.testing.expectEqual(@as(usize, 0), bm.findTabLocked(agent).?.last_blocked_popup_url.len);
}

test "browser handoff keeps foreground login popups in the task and restores agent restrictions" {
    const t = std.testing;
    const transfer = @import("handoff.zig");
    var bm = try BrowserManager.init(t.allocator, ":memory:", "");
    defer bm.deinit();
    const original = try bm.openAgentTab("one", "https://example.org");
    const id = try transfer.begin(&bm, "one", original, "Sign in");
    try t.expectError(error.UserInControl, bm.cdpToolCallAlloc(original, "Page.getFrameTree", "{}", 10, bm.engine_generation, 0));
    try t.expectError(error.UserInControl, bm.navigateAgentTab(original, "https://example.org/other", 0));
    try t.expectError(error.UserInControl, bm.actionAgentTab(original, "back", 0));
    bm.applyControlEvent(
        \\{"type":"popup_created","tab_id":1,"background":true,"tab":{"tab_id":4503599627370497,"url":"https://example.org/terms"}}
    );
    try t.expectEqual(original, bm.control.pendingLocked("one").?.tab_id);
    bm.applyControlEvent(
        \\{"type":"popup_created","tab_id":1,"tab":{"tab_id":4503599627370498,"url":"https://example.org/login"}}
    );
    const login = 4503599627370498;
    try t.expectEqual(login, bm.control.pendingLocked("one").?.tab_id);
    try t.expect(bm.findTabLocked(login).?.agent_driven);
    try t.expectEqualStrings("one", bm.findTabLocked(login).?.thread_id);
    try transfer.returnControl(&bm, .{ .thread_id = "one", .handoff_id = &id, .tab_id = login });
    bm.applyControlEvent(
        \\{"type":"popup_created","tab_id":4503599627370498,"tab":{"tab_id":4503599627370499,"url":"https://example.org/extra"}}
    );
    try t.expect(bm.findTabLocked(4503599627370499) == null);
    bm.applyControlEvent(
        \\{"type":"tab_closed","tab_id":4503599627370498}
    );
    try t.expectError(error.NoHandoff, transfer.current(&bm, "one"));
}

test "browser handoff restores pinned tabs under human control with a new id and no persisted instruction" {
    const t = std.testing;
    const a = t.allocator;
    const transfer = @import("handoff.zig");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(dir);
    const reason = "Private sign-in instruction";
    const first = blk: {
        var bm = try BrowserManager.init(a, dir, "");
        defer bm.deinit();
        _ = try bm.addTabLocked("task", "about:blank", "Regular", .{ .in_engine = false });
        const pinned = try bm.addTabLocked("task", "https://example.org", "Pinned", .{ .pinned = true, .agent_driven = true, .in_engine = false });
        break :blk try transfer.begin(&bm, "task", pinned, reason);
    };
    const raw = try tmp.dir.readFileAlloc(t.io, "browser/state.json", a, .limited(16 * 1024));
    defer a.free(raw);
    try t.expect(std.mem.indexOf(u8, raw, reason) == null);
    try t.expect(std.mem.indexOf(u8, raw, &first) == null);
    {
        var restored = try BrowserManager.init(a, dir, "");
        defer restored.deinit();
        try t.expectEqual(1, restored.tabs.items.len);
        try t.expect(restored.tabs.items[0].agent_driven);
        const new = restored.control.pendingLocked("task").?;
        try t.expectEqual(0, new.reason.len);
        try t.expectEqual(restored.tabs.items[0].tab_id, new.tab_id);
        try t.expect(!std.mem.eql(u8, new.id, &first));
        try t.expectError(error.StaleHandoff, transfer.returnControl(&restored, .{ .thread_id = "task", .handoff_id = &first, .tab_id = new.tab_id }));
        try t.expectError(error.UserInControl, restored.openAgentTab("task", "about:blank"));
        try transfer.returnControl(&restored, .{ .thread_id = "task", .handoff_id = new.id, .tab_id = new.tab_id });
    }
    var again = try BrowserManager.init(a, dir, "");
    defer again.deinit();
    try t.expectEqual(1, again.tabs.items.len);
    try t.expect(!transfer.userInControl(&again, "task"));
}

test "BrowserManager policy gate, tab lifecycle, and state serialization" {
    const a = std.testing.allocator;
    var bm = try BrowserManager.init(a, ":memory:", "");
    defer bm.deinit();

    try std.testing.expectError(error.UrlBlockedByPolicy, bm.openTab("t1", "file://server/share"));
    try std.testing.expectError(error.UrlBlockedByPolicy, bm.openTab("t1", "javascript:alert(1)"));
    const id = try bm.openTab("t1", "https://example.com");
    try std.testing.expectEqual(@as(u64, 1), id);
    const js = try bm.stateJsonAlloc();
    defer a.free(js);
    try std.testing.expect(std.mem.indexOf(u8, js, "https://example.com") != null);
    try std.testing.expect(bm.closeTab(id));
}

test "BrowserManager relays a page favicon and clears it when the same tab navigates away" {
    const a = std.testing.allocator;
    var bm = try BrowserManager.init(a, ":memory:", "");
    defer bm.deinit();
    const id = try bm.openTab("t1", "about:blank");
    try bm.navigateTab(id, "https://www.google.com");
    const icon = "data:image/png;base64,iVBORw0KGgo=";
    try std.testing.expect(try bm.applyEventLocked(.{ .type = "tab_update", .tab = .{ .tab_id = id, .favicon = icon } }));
    const js = try bm.stateJsonAlloc();
    defer a.free(js);
    try std.testing.expect(std.mem.indexOf(u8, js, "\"favicon\":\"" ++ icon ++ "\"") != null);
    try bm.navigateTab(id, "https://example.com");
    try std.testing.expectEqual(1, bm.tabs.items.len);
    try std.testing.expectEqual(0, bm.tabs.items[0].favicon.len);
}

test "BrowserManager explicit disconnect detaches tabs for the next engine" {
    var bm = try BrowserManager.init(std.testing.allocator, ":memory:", "");
    defer bm.deinit();
    _ = try bm.openTab("t1", "https://example.com");
    const tab = &bm.tabs.items[0];
    tab.in_engine = true;
    tab.loading = true;
    bm.disconnectEngine();
    try std.testing.expect(!tab.in_engine and !tab.loading);
    try std.testing.expect(tab.phase == .hibernated);
    try std.testing.expectEqualStrings("https://example.com", tab.url);
}

test "stepZoom, siteOrigin, and rfc3339" {
    try std.testing.expectEqual(@as(f64, 1.10), stepZoom(1.0, 1));
    try std.testing.expectEqual(@as(f64, 0.90), stepZoom(1.0, -1));
    try std.testing.expectEqual(@as(f64, 1.0), stepZoom(2.5, 0));
    try std.testing.expectEqual(@as(f64, 10.0), stepZoom(10.0, 1));
    try std.testing.expectEqualStrings("https://a.example:8443", siteOrigin("https://a.example:8443/p?q#f"));
    try std.testing.expectEqualStrings("", siteOrigin("https://u:p@a.example/"));
    try std.testing.expectEqualStrings("", siteOrigin("file:///etc/passwd"));
    const s = try rfc3339Alloc(std.testing.allocator, 1_700_000_000);
    defer std.testing.allocator.free(s);
    try std.testing.expectEqualStrings("2023-11-14T22:13:20Z", s);
}

test "BrowserManager tracks the page menu and file chooser, and reopens closed tabs" {
    const a = std.testing.allocator;
    var bm = try BrowserManager.init(a, ":memory:", "");
    defer bm.deinit();
    const id = try bm.openTab("t1", "https://example.com/a");

    // The engine reports an open page menu and an open file chooser.
    const lines = [_][]const u8{
        "{{\"type\":\"context_menu\",\"tab_id\":{d},\"context_menu\":{{\"id\":7,\"x\":3,\"y\":4,\"link\":\"https://example.com/b\"}}}}",
        "{{\"type\":\"file_picker\",\"tab_id\":{d},\"file_picker\":{{\"id\":9,\"mode\":\"open\"}}}}",
    };
    inline for (lines) |fmt| {
        const line = try std.fmt.allocPrint(a, fmt, .{id});
        defer a.free(line);
        const ev = try std.json.parseFromSlice(EngineEvent, a, line, .{ .ignore_unknown_fields = true });
        defer ev.deinit();
        try std.testing.expect(try bm.applyEventLocked(ev.value));
    }
    const js = try bm.stateJsonAlloc();
    defer a.free(js);
    try std.testing.expect(std.mem.indexOf(u8, js, "\"context_menu\":{\"id\":7") != null);
    try std.testing.expect(std.mem.indexOf(u8, js, "\"file_picker\":{\"id\":9") != null);

    // Answers check the command and the paths before they need the engine.
    try std.testing.expectError(error.UnknownMenuCommand, bm.contextMenuAction(id, 7, "format_disk"));
    try std.testing.expectError(error.BrowserEngineNotRunning, bm.contextMenuAction(id, 7, "dismiss"));
    try std.testing.expectError(error.PathNotAbsolute, bm.answerFilePicker(id, 9, &.{"rel/file.txt"}));

    // The engine closes the file chooser.
    const closed = try std.fmt.allocPrint(a, "{{\"type\":\"file_picker_closed\",\"tab_id\":{d},\"id\":9}}", .{id});
    defer a.free(closed);
    const cev = try std.json.parseFromSlice(EngineEvent, a, closed, .{ .ignore_unknown_fields = true });
    defer cev.deinit();
    try std.testing.expect(try bm.applyEventLocked(cev.value));
    const js2 = try bm.stateJsonAlloc();
    defer a.free(js2);
    try std.testing.expect(std.mem.indexOf(u8, js2, "\"file_picker\"") == null);

    // A closed web tab opens again in its own session only; a blank tab is not kept.
    const blank = try bm.openTab("t1", "");
    try std.testing.expect(bm.closeTab(id));
    try std.testing.expect(bm.closeTab(blank));
    try std.testing.expectError(error.NoClosedTab, bm.reopenClosedTab("t2"));
    const again = try bm.reopenClosedTab("t1");
    try std.testing.expect(again != id);
    const js3 = try bm.stateJsonAlloc();
    defer a.free(js3);
    try std.testing.expect(std.mem.indexOf(u8, js3, "https://example.com/a") != null);
    try std.testing.expectError(error.NoClosedTab, bm.reopenClosedTab("t1"));
}

test "languageTagFor maps app languages to engine tags" {
    try std.testing.expectEqualStrings("zh-CN", languageTagFor("zh-Hans"));
    try std.testing.expectEqualStrings("en-US", languageTagFor("en"));
    try std.testing.expectEqualStrings("", languageTagFor("fr"));
}

test "BrowserManager passes inherited runtime environment to the browser engine without agent tokens" {
    if (builtin.os.tag == .windows) return;
    const a = std.testing.allocator;
    var env = try browserEngineEnvironment(a, workspace.processEnviron());
    defer env.deinit();
    if (std.c.getenv("PATH")) |path| {
        try std.testing.expectEqualStrings(std.mem.span(path), env.get("PATH") orelse return error.MissingPath);
    }
    try std.testing.expect(env.get("KEPHAL_WORKSPACE_TOKEN") == null);

    // Spawn a mock browser engine and verify it receives CEF_PATH / PATH
    // while internal agent-session tokens are stripped.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(dir_path);
    const engine_path = try std.fs.path.join(a, &.{ dir_path, "kephal-browser-engine" });
    defer a.free(engine_path);
    const dump_path = try std.fs.path.join(a, &.{ dir_path, "env.txt" });
    defer a.free(dump_path);

    const script = try std.fmt.allocPrint(a,
        \\#!/bin/sh
        \\printf 'CEF=%s\nPATH_SET=%s\nTOK=%s\n' "$CEF_PATH" "${{PATH:+yes}}" "$KEPHAL_WORKSPACE_TOKEN" > "{s}"
        \\exit 1
        \\
    , .{dump_path});
    defer a.free(script);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "kephal-browser-engine", .data = script });
    const engine_z = try a.dupeSentinel(u8, engine_path, 0);
    defer a.free(engine_z);
    _ = std.c.chmod(engine_z.ptr, 0o755);

    // Keep the process environment stable for other tests and shared spawn I/O.
    const inherited: std.process.Environ = .{ .block = .{ .slice = &.{
        "PATH=/usr/bin:/bin",
        "CEF_PATH=/nix/store/fake-cef-158",
        "KEPHAL_WORKSPACE_TOKEN=secret-token",
    } } };

    var bm = try BrowserManager.init(a, dir_path, "");
    defer bm.deinit();
    a.free(bm.engine_bin);
    bm.engine_bin = try a.dupe(u8, engine_path);
    try std.testing.expectError(error.BrowserEngineStartFailed, bm.ensureRunningWithEnv(inherited));

    const dumped = try tmp.dir.readFileAlloc(std.testing.io, "env.txt", a, .limited(1024));
    defer a.free(dumped);
    try std.testing.expectEqualStrings("CEF=/nix/store/fake-cef-158\nPATH_SET=yes\nTOK=\n", dumped);
}

test "BrowserManager surfaces startup errors and tab_cursor updates in state JSON" {
    const a = std.testing.allocator;
    var bm = try BrowserManager.init(a, ":memory:", "");
    defer bm.deinit();

    const tid = try bm.openTab("t1", "https://example.com");
    bm.setLastError("CefLibraryNotFound");
    const err_json = try bm.stateJsonAlloc();
    defer a.free(err_json);
    try std.testing.expect(std.mem.indexOf(u8, err_json, "\"status\":\"error\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, err_json, "\"error\":\"CefLibraryNotFound\"") != null);

    var line_buf: [128]u8 = undefined;
    const cursor_line = try std.fmt.bufPrint(&line_buf, "{{\"type\":\"tab_cursor\",\"tab_id\":{d},\"cursor\":\"pointer\"}}", .{tid});
    bm.applyControlEvent(cursor_line);
    const cur_json = try bm.stateJsonAlloc();
    defer a.free(cur_json);
    try std.testing.expect(std.mem.indexOf(u8, cur_json, "\"cursor\":\"pointer\"") != null);
}
