//! Browser chrome borrows daemon tab/library snapshots. The UI owner consumes
//! each sidecar publication before acknowledging its slot. GPU textures live
//! until a tab is removed or the workspace is deinitialized (before its renderer).
const std = @import("std");
const ui = @import("ui");
const core = @import("core");
const rich = @import("rich");
const ws = @import("mod.zig");
const tr = ws.tr;
const Sink = ws.ActionSink;
const w = ui.widgets;
const C = w.UiContext;
const Rect = w.Rect;
const rect = w.rect;
const R = ui.gpu.Renderer;
const Editor = core.editor_core.EditorCore;
const shm = rich.browser_shm;
const Handoff = @import("browser_handoff.zig");
pub const library_ui = @import("browser_library.zig");
const protocol = @import("app").protocol;
const Record = shm.BrowserTabRecord;
const A = std.mem.Allocator;
const num = ui.scene.number;
const PixelFormat = enum(u32) { rgba8 = 2 };

pub const Navigate = struct { tab_id: u64, url: []const u8 };
pub const Resize = struct { tab_id: u64, width: f32, height: f32, scale: f32 };
pub const Zoom = struct { tab_id: u64, factor: f64 };
pub const Find = struct { tab_id: u64, query: []const u8, forward: bool = true, find_next: bool = false };
pub const Pointer = struct {
    tab_id: u64,
    kind: enum { move, down, up, leave },
    x: f32 = 0,
    y: f32 = 0,
    button: ui.platform.Button = .left,
    clicks: u32 = 1,
    mods: w.Mods = .{},
};
pub const Wheel = struct { tab_id: u64, x: f32, y: f32, dx: f32 = 0, dy: f32, precise: bool = false, mods: w.Mods = .{} };
pub const KeyEvent = struct {
    tab_id: u64,
    kind: enum { down, up, text, preedit, commit, cancel_ime, blur },
    code: u32 = 0,
    mods: w.Mods = .{},
    scan: u8 = 0,
    extended: bool = false,
    repeated: bool = false,
    text: []const u8 = "",
    caret: usize = 0,
};
pub const Drawer = enum { bookmarks, history, downloads };
fn id(comptime name: []const u8) u64 {
    return std.hash.Wyhash.hash(0, "workspace.browser." ++ name);
}
pub const address_id = id("address");
pub const find_id = id("find text");
pub const find_button_id = id("find");
pub const page_id = id("page");
pub const new_tab_id = id("new tab");
pub const site_info_id = id("site info");
pub const site_popover_id = id("site popover");
pub const more_menu_id = id("more menu");
pub const more_popover_id = id("more popover");
pub const downloads_btn_id = id("downloads btn");
pub const downloads_popover_id = id("downloads popover");
pub const bookmark_btn_id = id("bookmark");
pub const bookmark_popover_id = id("bookmark popover");
pub const engine_action_id = id("engine action");
pub const newtab_search_id = id("newtab search");
pub const dialog_input_id = id("dialog input");
pub const dialog_ok_id = id("dialog ok");
pub const dialog_cancel_id = id("dialog cancel");
pub const perm_allow_id = id("perm allow");
pub const perm_remember_id = id("perm remember");
pub const perm_deny_id = id("perm deny");
pub const ctx_menu_id = id("ctx menu");
pub const clear_cache_id = id("clear cache");
pub const clear_cookies_id = id("clear cookies");
pub const clear_all_data_id = id("clear all data");
pub fn tabId(tab_id: u64) u64 {
    return std.hash.Wyhash.hash(id("tab"), std.mem.asBytes(&tab_id));
}
pub fn closeId(tab_id: u64) u64 {
    return std.hash.Wyhash.hash(id("close"), std.mem.asBytes(&tab_id));
}
pub fn isNewTabUrl(url: []const u8) bool {
    const trimmed = std.mem.trim(u8, url, " \t\r\n");
    return trimmed.len == 0 or std.ascii.eqlIgnoreCase(trimmed, "about:blank") or std.ascii.eqlIgnoreCase(trimmed, "kephal://newtab");
}
fn displayUrl(url: []const u8) []const u8 {
    return if (isNewTabUrl(url)) "" else url;
}

fn drivePath(path: []const u8) bool {
    return path.len >= 3 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and (path[2] == '/' or path[2] == '\\');
}

/// Both chat links and the address bar pass decoded absolute paths here.
/// Existing file URLs in the address bar are already escaped.
pub fn fileUrlFromPath(a: A, path: []const u8) ![]const u8 {
    const drive = drivePath(path);
    const normalized = try a.dupe(u8, path);
    defer a.free(normalized);
    if (drive) std.mem.replaceScalar(u8, normalized, '\\', '/');
    const escaped = std.fmt.alt(std.Uri.Component{ .raw = normalized }, .formatPath);
    return std.fmt.allocPrint(a, "file://{s}{f}", .{ if (drive) "/" else "", escaped });
}

// Only interpret text typed into the two address fields. Links and RPCs keep
// their original scheme and still pass through the browser's navigation policy.
fn addressTarget(a: A, input: []const u8) ![]const u8 {
    const raw = std.mem.trim(u8, input, " \t\r\n");
    if (raw.len == 0) return "";
    if (isNewTabUrl(raw)) return "about:blank";
    if ((raw[0] == '/' and !std.mem.startsWith(u8, raw, "//")) or drivePath(raw)) return fileUrlFromPath(a, raw);
    for ([_][]const u8{ "https://", "http://", "kephal-preview://", "file://" }) |prefix| {
        if (std.ascii.startsWithIgnoreCase(raw, prefix))
            return std.fmt.allocPrint(a, "{s}{s}", .{ prefix, raw[prefix.len..] });
    }
    const host_port = raw[0 .. std.mem.indexOfAny(u8, raw, "/?#") orelse raw.len];
    if (host_port.len == 0 or std.mem.indexOfAny(u8, host_port, "@\\") != null) return raw;
    const host = host_port[0 .. std.mem.indexOfScalar(u8, host_port, ':') orelse host_port.len];
    const local = std.ascii.eqlIgnoreCase(host, "localhost") or std.mem.startsWith(u8, host, "127.") or
        std.mem.startsWith(u8, host_port, "[::1]");
    const ipv6 = host_port[0] == '[' and std.mem.indexOfScalar(u8, host_port, ']') != null;
    const domain = std.mem.indexOfScalar(u8, host, '.') != null;
    if (!ipv6 and host.len < host_port.len) {
        // Leave other explicit schemes alone for the navigation policy.
        if (!local and !domain) return raw;
        _ = std.fmt.parseInt(u16, host_port[host.len + 1 ..], 10) catch return raw;
    }
    if ((local or domain or ipv6) and std.mem.indexOfAny(u8, host_port, " \t\r\n") == null)
        return std.fmt.allocPrint(a, "{s}://{s}", .{ if (local) "http" else "https", raw });
    const query = std.Uri.Component{ .raw = raw };
    return std.fmt.allocPrint(a, "https://www.google.com/search?q={f}", .{std.fmt.alt(query, .formatEscaped)});
}

test "browser address bar and new tab resolve hostnames, local servers and queries without rewriting blocked schemes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{ " www.google.com ", "https://www.google.com" },
        .{ "example.com:8443/path?q=1", "https://example.com:8443/path?q=1" },
        .{ "HTTP://Example.com/A", "http://Example.com/A" },
        .{ "localhost:5173/a", "http://localhost:5173/a" },
        .{ "127.0.0.1:8080", "http://127.0.0.1:8080" },
        .{ "[::1]:3000", "http://[::1]:3000" },
        .{ "a & b", "https://www.google.com/search?q=a%20%26%20b" },
        .{ "about:blank", "about:blank" },
        .{ "javascript:alert(1)", "javascript:alert(1)" },
        .{ "file:///tmp/test", "file:///tmp/test" },
        .{ "FILE:///tmp/report%20%231.html#section", "file:///tmp/report%20%231.html#section" },
        .{ "/tmp/100% #1.html", "file:///tmp/100%25%20%231.html" },
        .{ "C:\\reports\\index 1.html", "file:///C:/reports/index%201.html" },
        .{ "D:/notes.txt", "file:///D:/notes.txt" },
        .{ "//server/share", "//server/share" },
        .{ "data:text/html,abc", "data:text/html,abc" },
    }) |pair| try std.testing.expectEqualStrings(pair[1], try addressTarget(a, pair[0]));
}

const PromptGuard = struct {
    key: ?struct { tab: u64, document: u64, request: u64 } = null,
    deadline: f64 = 0,
    ready: bool = false,
    frame: u64 = 0,

    fn observe(self: *PromptGuard, c: *C, tab: Record, request: u64) bool {
        const changed = self.key == null or self.key.?.tab != tab.snapshot.tab_id or
            self.key.?.document != tab.snapshot.document or self.key.?.request != request or c.serial > self.frame +| 1;
        if (changed) {
            self.key = .{ .tab = tab.snapshot.tab_id, .document = tab.snapshot.document, .request = request };
            self.deadline = c.now + 0.5;
        }
        self.frame = c.serial;
        self.ready = c.now >= self.deadline;
        if (!self.ready) c.scheduleWake(self.deadline - c.now);
        return changed;
    }
};

const Texture = struct {
    handle: u64 = 0,
    width: u32 = 0,
    height: u32 = 0,

    fn update(self: *Texture, r: *R, width: u32, height: u32, pixels: []const u8) !void {
        if (r.cb == null) try r.begin();
        const reuse = self.width == width and self.height == height;
        const fresh = try r.uploadImage(if (reuse) self.handle else 0, width, height, @backingInt(PixelFormat.rgba8), .{ .x = 0, .y = 0, .w = width, .h = height }, pixels, @as(usize, width) * 4);
        errdefer if (!reuse) r.resources.drop(fresh) catch {};
        if (!reuse and self.handle != 0) try r.resources.drop(self.handle);
        self.* = .{ .handle = fresh, .width = width, .height = height };
    }

    fn drop(self: *Texture, renderer: ?*R) void {
        if (renderer) |r| if (self.handle != 0) r.resources.drop(self.handle) catch {};
        self.* = .{};
    }
};

const TabCache = struct {
    tab_id: u64,
    // CEF allocates dialog and menu IDs independently in each tab.
    handled_ctx_menu_id: u64 = 0,
    texture: Texture = .{},
    uploaded_seq: ?u64 = null,
    pool: ?u64 = null,
    pending: ?struct { seq: u64, width: u32, height: u32 } = null,
    pixels: std.ArrayList(u8) = .empty,
    favicon: Texture = .{},
    favicon_hash: ?u64 = null,
    last_pixels_seq: ?u64 = null,
    last_width: u32 = 0,
    last_height: u32 = 0,
    live_cursor: core.layout.CursorKind = .default,
    has_live_cursor: bool = false,

    fn deinit(self: *TabCache, a: A, renderer: ?*R) void {
        self.pixels.deinit(a);
        self.texture.drop(renderer);
        self.favicon.drop(renderer);
    }
};

pub const State = struct {
    language: ws.Language = .en,
    a: A,
    engine: @FieldType(shm.BrowserState, "engine") = .{},
    surface_unavailable: bool = false,
    tabs: []const Record = &.{},
    bookmarks: []const shm.BrowserBookmark = &.{},
    history: []const shm.BrowserHistoryEntry = &.{},
    downloads: []const shm.BrowserDownload = &.{},
    active_tab: u64 = 0,
    /// Optional selected reader borrowed from the sidecar connection. Alternatively
    /// pass individual notices to publish() without storing a reader here.
    reader: ?*shm.Reader = null,
    viewport: Rect = .{},
    viewport_visible: bool = true,
    texture: u64 = 0,
    uploaded_seq: ?u64 = null,
    address: Editor,
    find: Editor,
    newtab_search: Editor,
    dialog_input: Editor,
    library_search: Editor,
    bookmark_title: Editor,
    dialog_guard: PromptGuard = .{},
    handoff: Handoff.State = .{},
    permission_guard: PromptGuard = .{},
    /// Persistent media grants need a host that can forward the remember flag.
    remember_media: ?*const fn (?*anyopaque, ws.BrowserPermissionReply) void = null,
    now_unix: i64 = 0,
    find_open: bool = false,
    drawer: ?Drawer = null,
    history_range: library_ui.HistoryRange = .all,
    download_filter: library_ui.DownloadFilter = .all,
    bookmark_host_filter: u64 = 0,
    clear_history_confirm: bool = false,
    site_info_open: bool = false,
    more_menu_open: bool = false,
    downloads_popover_open: bool = false,
    bookmark_popover_open: bool = false,
    bookmark_newly_added: bool = false,
    copied_key: u64 = 0,
    copied_until: f64 = 0,
    ctx_menu_open: bool = false,
    ctx_menu_anchor: Rect = .{},
    /// The engine page menu that the GUI shows and has not answered, or 0.
    ctx_menu_engine_id: u64 = 0,
    ctx_menu_tab: u64 = 0,
    /// The file chooser that the GUI answered; its bar stays hidden.
    answered_picker_id: u64 = 0,
    /// The tab sent in the last browser.visible (0: none). Go starts at 0 too:
    /// the first report goes out when the GUI first shows a tab.
    sent_visible_tab: u64 = 0,
    /// browser.site_data reply for the site popover (Go SiteData).
    site_data: ?shm.BrowserSiteData = null,
    site_data_tab: u64 = 0,
    site_data_loading: bool = false,
    dismissed_downloads_strip: bool = false,
    caches: std.ArrayList(TabCache) = .empty,
    renderer: ?*R = null,
    synced_tab: ?u64 = null,
    synced_url: u64 = 0,
    presented_tab: u64 = 0,
    revealing_tab: u64 = 0,
    last_size: ?Resize = null,
    focus_find: bool = false,
    focus_address: bool = false,
    pointer_inside: bool = false,
    captured_buttons: u8 = 0,
    composing: bool = false,
    last_click: ?core.geometry.Vec2 = null,
    last_click_at: f64 = -10,
    last_click_button: ui.platform.Button = .left,
    last_click_count: u32 = 0,
    first_tab: usize = 0,
    library_offset: f32 = 0,
    zoom_open: bool = false,

    pub fn init(a: A) !State {
        var address = try Editor.init(a, .{ .multiline = false });
        errdefer address.deinit();
        var find = try Editor.init(a, .{ .multiline = false });
        errdefer find.deinit();
        var newtab_search = try Editor.init(a, .{ .multiline = false });
        errdefer newtab_search.deinit();
        var dialog_input = try Editor.init(a, .{ .multiline = false });
        errdefer dialog_input.deinit();
        var library_search = try Editor.init(a, .{ .multiline = false });
        errdefer library_search.deinit();
        return .{
            .a = a,
            .address = address,
            .find = find,
            .newtab_search = newtab_search,
            .dialog_input = dialog_input,
            .library_search = library_search,
            .bookmark_title = try Editor.init(a, .{ .multiline = false }),
        };
    }

    pub fn deinit(self: *State) void {
        for (self.caches.items) |*entry| entry.deinit(self.a, self.renderer);
        self.caches.deinit(self.a);
        self.address.deinit();
        self.find.deinit();
        self.newtab_search.deinit();
        self.dialog_input.deinit();
        self.library_search.deinit();
        self.bookmark_title.deinit();
        self.* = undefined;
    }

    // After submission, prefer one complete representation per inactive tab.
    // A pending publication owns its pixels until upload. Otherwise the GPU
    // has the latest frame and the CPU copy only helps compare live updates.
    pub fn trimFrames(self: *State, idle: bool) void {
        for (self.caches.items) |*entry| {
            if (entry.texture.handle == 0) continue;
            const showing = self.active_tab == entry.tab_id and self.viewport_visible;
            if (entry.pending == null) {
                if (!showing or idle) entry.pixels.clearAndFree(self.a);
            } else if (!showing and self.texture != entry.texture.handle) {
                entry.texture.drop(self.renderer);
                entry.uploaded_seq = null;
            }
        }
    }

    /// A new engine can reuse the old pool and sequence numbers. Discard
    /// their comparison baselines and in-progress gestures on detach.
    pub fn detachSurface(self: *State) void {
        self.reader = null;
        self.last_size = null;
        self.captured_buttons = 0;
        self.composing = false;
        self.pointer_inside = false;
        self.last_click = null;
        self.last_click_count = 0;
        for (self.caches.items) |*entry| {
            entry.pool = null;
            entry.last_pixels_seq = null;
            entry.pending = null;
            entry.has_live_cursor = false;
        }
    }

    /// Drop page input, popovers and frame textures on a project boundary.
    /// Library data and the engine connection belong to the application.
    pub fn leaveProject(self: *State, c: *C, sink: Sink) !void {
        var fresh = try State.init(self.a);
        fresh.engine = self.engine;
        fresh.handoff.masks = self.handoff.masks;
        fresh.language = self.language;
        fresh.now_unix = self.now_unix;
        fresh.bookmarks = self.bookmarks;
        fresh.history = self.history;
        fresh.downloads = self.downloads;
        fresh.remember_media = self.remember_media;
        fresh.sent_visible_tab = self.sent_visible_tab;
        finishPageMenu(self, sink, "dismiss");
        if (c.layout.focused == page_id or c.layout.focused == address_id or c.layout.focused == find_id or
            c.layout.focused == newtab_search_id or c.layout.focused == dialog_input_id or
            c.layout.focused == library_ui.search_id or c.layout.focused == library_ui.bookmark_title_id) c.layout.focused = null;
        self.deinit();
        self.* = fresh;
    }

    pub fn record(self: *const State, tab_id: u64) ?Record {
        for (self.tabs) |tab| if (tab.snapshot.tab_id == tab_id) return tab;
        return null;
    }

    fn cache(self: *State, tab_id: u64) !*TabCache {
        for (self.caches.items) |*entry| if (entry.tab_id == tab_id) return entry;
        const entry = try self.caches.addOne(self.a);
        entry.* = .{ .tab_id = tab_id };
        return entry;
    }

    fn prune(self: *State) void {
        var i: usize = 0;
        while (i < self.caches.items.len) {
            if (self.record(self.caches.items[i].tab_id) != null) {
                i += 1;
            } else {
                var removed = self.caches.swapRemove(i);
                removed.deinit(self.a, self.renderer);
            }
        }
    }

    fn consume(self: *State, reader: *shm.Reader, sink: Sink) !bool {
        const selected = reader.selected orelse return false;
        defer {
            reader.selected = null;
            sink.emit(.{ .browser_frame_read = .{ .tab_id = reader.tab_id, .pool = reader.pool, .frame_id = selected.seq } });
        }
        if (self.record(reader.tab_id) == null) return false;
        const entry = try self.cache(reader.tab_id);
        const latest = entry.last_pixels_seq;
        if (entry.pool == reader.pool) {
            if (latest) |seq| if (selected.seq <= seq) return false;
        }
        var same_pixels = false;
        const frame = (try reader.tryReadFrameComparing(self.a, &entry.pixels, &same_pixels)) orelse return false;
        const unchanged = same_pixels and entry.last_pixels_seq != null and frame.width == entry.last_width and frame.height == entry.last_height;
        entry.last_pixels_seq = frame.seq;
        entry.last_width = frame.width;
        entry.last_height = frame.height;
        entry.pool = reader.pool;
        if (unchanged) return false;
        entry.pending = .{ .seq = frame.seq, .width = frame.width, .height = frame.height };
        return true;
    }

    /// Call on the UI owner for each publication, before the producer reuses the
    /// slot. Pending pixels are independent of the reader until GPU upload.
    pub fn publish(self: *State, c: *C, reader: *shm.Reader, notice: shm.EngineMsg, sink: Sink) !void {
        reader.selectFrame(notice) catch |err| {
            if (std.mem.eql(u8, notice.type, "shm_frame")) sink.emit(.{ .browser_frame_read = notice.frameRead() });
            return err;
        };
        if (try self.consume(reader, sink)) {
            if (self.active_tab == reader.tab_id and self.viewport_visible and self.drawer == null and !engineNeedsBanner(self)) c.requestFrame();
        }
    }

    pub fn setCursor(self: *State, c: *C, tab_id: u64, name: []const u8) !void {
        if (tab_id == 0) return;
        const kind = parseCursorKind(name);
        const entry = try self.cache(tab_id);
        const changed = !entry.has_live_cursor or entry.live_cursor != kind;
        entry.live_cursor = kind;
        entry.has_live_cursor = true;
        if (changed and self.active_tab == tab_id and self.viewport_visible and self.drawer == null and !engineNeedsBanner(self)) {
            c.requestFrame();
        }
    }

    fn nextClickCount(self: *State, now: f64, btn: ui.platform.Button, p: core.geometry.Vec2) u32 {
        var count: u32 = 1;
        if (self.last_click) |prev| {
            if (self.last_click_button == btn and now - self.last_click_at <= 0.40 and @abs(p.x - prev.x) <= 6.0 and @abs(p.y - prev.y) <= 6.0) {
                count = @min(self.last_click_count + 1, 3);
            }
        }
        self.last_click = p;
        self.last_click_at = now;
        self.last_click_button = btn;
        self.last_click_count = count;
        return count;
    }

    pub fn active(self: *State) Record {
        if (self.record(self.active_tab)) |tab| return tab;
        if (self.tabs.len > 0) {
            const tab = self.tabs[0];
            self.active_tab = tab.snapshot.tab_id;
            return tab;
        }
        self.active_tab = 0;
        return .{};
    }

    pub fn select(self: *State, c: *C, tab_id: u64, sink: Sink) void {
        if (self.active_tab == tab_id) return;
        // Keep keyboard navigation inside the browser after changing tabs.
        // A late open response must not take focus back from the composer.
        if (self.ownsKeyboard(c)) {
            if (self.record(tab_id)) |next| {
                if (isNewTabUrl(next.snapshot.url)) {
                    self.focus_address = true;
                } else if (c.layout.focused != page_id) {
                    _ = c.layout.setFocus(tabId(tab_id)) or c.layout.setFocus(page_id);
                }
            }
        }
        self.active_tab = tab_id;
        self.drawer = null;
        self.zoom_open = false;
        self.find_open = false;
        self.focus_find = false;
        self.pointer_inside = false;
        self.captured_buttons = 0;
        self.composing = false;
        self.last_click = null;
        self.last_click_count = 0;
        c.requestFrame();
        sink.emit(.{ .browser_select_tab = tab_id });
    }

    fn shortcutTarget(self: *const State, target: ?u64) bool {
        const focus = target orelse return false;
        return focus == page_id or focus == address_id or focus == find_id or focus == newtab_search_id or
            focus == id("back") or focus == id("forward") or focus == id("refresh") or focus == find_button_id or
            (self.active_tab != 0 and focus == tabId(self.active_tab));
    }

    pub fn ownsKeyboard(self: *const State, c: *const C) bool {
        return c.layout.focus_trap == null and !self.composing and self.shortcutTarget(c.layout.focused);
    }

    /// Offer native input before UiContext.platformEvent(), on the visible pane
    /// only. A true return means the event was consumed. The normal widget route
    /// continues to own focus, chrome clicks, text, IME and ordinary page input.
    pub fn forwardNative(self: *State, c: *C, ev: ui.platform.Event, sink: Sink) bool {
        if ((ev == .key_down or ev == .key_up) and self.ownsKeyboard(c)) {
            const key = if (ev == .key_down) ev.key_down else ev.key_up;
            const mods = w.Mods{ .ctrl = key.ctrl, .shift = key.shift, .alt = key.alt, .super = key.super };
            if (key.ctrl and !key.super and !key.alt and key.code == 9) {
                // Handle Ctrl+Tab before the widget system advances keyboard focus.
                if (ev == .key_down and self.tabs.len > 1) {
                    for (self.tabs, 0..) |record_, i| {
                        if (record_.snapshot.tab_id != self.active_tab) continue;
                        const n = self.tabs.len;
                        const next = if (key.shift) (i + n - 1) % n else (i + 1) % n;
                        self.select(c, self.tabs[next].snapshot.tab_id, sink);
                        break;
                    }
                }
                return true;
            }
            // Queue a single widget key event. Chromium must not also see the
            // raw key pair, especially on reload, new tab and close tab.
            if (isShortcut(key.code, mods)) return ev == .key_up or key.repeated;
        }
        if (self.presented_tab == 0 or self.active_tab != self.presented_tab) return false;
        const tab = self.presented_tab;
        // CEF may open the menu on right-down. Finish the already captured
        // gesture even if that menu now owns focus. Otherwise platformEvent
        // translates the release into a second context click under the menu.
        const menu_release = ev == .pointer_up and ev.pointer_up.button == .right and
            self.ctx_menu_engine_id != 0 and self.ctx_menu_tab == tab and
            self.captured_buttons & (@as(u8, 1) << @backingInt(ui.platform.Button.right)) != 0;
        if (c.layout.focus_trap != null and !menu_release) return false;
        switch (ev) {
            .key_down, .key_up => |key| {
                c.shift_down = key.shift;
                c.mods = .{ .ctrl = key.ctrl, .shift = key.shift, .alt = key.alt, .super = key.super };
                if (c.layout.focused != page_id or self.composing) return false;
                sink.emit(.{ .browser_key = .{ .tab_id = tab, .kind = if (ev == .key_down) .down else .up, .code = key.code, .mods = c.mods, .scan = key.scan, .extended = key.extended, .repeated = key.repeated } });
            },
            .pointer_down, .pointer_up => |p| {
                if (p.button == .left) return false;
                if (p.button == .right and !self.engine.cef and !menu_release) return false;
                const x = num(p.at.x) / c.scale;
                const y = num(p.at.y) / c.scale;
                const bit = @as(u8, 1) << @intCast(@backingInt(p.button));
                const captured = self.captured_buttons & bit != 0;
                if (c.hitIdAt(x, y) != page_id and !(ev == .pointer_up and captured)) return false;
                const clicks: u32 = if (ev == .pointer_down) blk: {
                    self.captured_buttons |= bit;
                    _ = c.layout.setFocus(page_id);
                    break :blk self.nextClickCount(c.now, p.button, .{ .x = x, .y = y });
                } else blk: {
                    self.captured_buttons &= ~bit;
                    break :blk if (self.last_click_button == p.button and self.last_click_count > 0) self.last_click_count else 1;
                };
                sink.emit(.{ .browser_pointer = .{ .tab_id = tab, .kind = if (ev == .pointer_down) .down else .up, .button = p.button, .x = x - self.viewport.x, .y = y - self.viewport.y, .clicks = clicks, .mods = c.mods } });
            },
            .scroll => |v| {
                const x = num(v.at.x) / c.scale;
                const y = num(v.at.y) / c.scale;
                if (c.hitIdAt(x, y) != page_id) return false;
                const px_per_unit: f32 = if (v.precise) 40 else 120;
                sink.emit(.{ .browser_wheel = .{ .tab_id = tab, .x = x - self.viewport.x, .y = y - self.viewport.y, .dx = v.dx * px_per_unit, .dy = v.dy * px_per_unit, .precise = v.precise, .mods = c.mods } });
            },
            else => return false,
        }
        return true;
    }
};

fn isShortcut(code: u32, mods: w.Mods) bool {
    if (mods.alt) return !mods.primary() and !mods.shift and (code == 37 or code == 39);
    if (code == 116) return true; // F5, Ctrl+F5 and Shift+F5
    if (!mods.primary()) return false;
    return switch (code) {
        'R', 'T', 187, 189, 107, 109 => true,
        'O' => mods.shift,
        'D', 'F', 'H', 'J', 'L', 'W', 'P', '0', 0xdb, 0xdd => !mods.shift,
        else => false,
    };
}

fn scaleOf(tab: shm.BrowserTab) f64 {
    return if (std.math.isFinite(tab.zoom) and tab.zoom > 0) std.math.clamp(tab.zoom, 0.25, 5.0) else 1;
}
fn setFind(c: *C, s: *State, open: bool, sink: Sink) !void {
    if (s.active_tab == 0) return;
    s.find_open = open;
    s.focus_find = open;
    s.zoom_open = false;
    s.drawer = null;
    if (!open) {
        try s.find.setText("");
        sink.emit(.{ .browser_find = .{ .tab_id = s.active_tab, .query = "" } });
        _ = c.layout.setFocus(page_id);
    }
    c.requestFrame();
}

fn shortcut(c: *C, s: *State, tab: Record, key: w.Key, mods: w.Mods, sink: Sink) !bool {
    const code: u32 = @backingInt(key);
    if (!isShortcut(code, mods)) return false;
    const tab_id = tab.snapshot.tab_id;
    switch (code) {
        'R', 116 => if (tab_id != 0) {
            if (mods.shift or (code == 116 and mods.ctrl))
                sink.emit(.{ .browser_reload_ignore_cache = tab_id })
            else
                sink.emit(.{ .browser_reload = tab_id });
        },
        37, 0xdb => if (tab.snapshot.can_go_back) sink.emit(.{ .browser_back = tab_id }),
        39, 0xdd => if (tab.snapshot.can_go_forward) sink.emit(.{ .browser_forward = tab_id }),
        'P' => if (tab_id != 0 and s.engine.cef) sink.emit(.{ .browser_command = .{ .tab_id = tab_id, .command = .print } }),
        'F' => try setFind(c, s, true, sink),
        'H' => {
            s.drawer = if (s.drawer == .history) null else .history;
            s.library_offset = 0;
            s.clear_history_confirm = false;
            s.downloads_popover_open = false;
            s.bookmark_popover_open = false;
            c.requestFrame();
        },
        'J' => {
            s.drawer = if (s.drawer == .downloads) null else .downloads;
            s.library_offset = 0;
            s.downloads_popover_open = false;
            s.bookmark_popover_open = false;
            c.requestFrame();
        },
        'O' => {
            s.drawer = if (s.drawer == .bookmarks) null else .bookmarks;
            s.library_offset = 0;
            s.downloads_popover_open = false;
            s.bookmark_popover_open = false;
            c.requestFrame();
        },
        'D' => if (tab_id != 0 and !isNewTabUrl(tab.snapshot.url)) {
            var existing_title: ?[]const u8 = null;
            for (s.bookmarks) |bm| if (std.mem.eql(u8, bm.url, tab.snapshot.url)) {
                existing_title = bm.title;
                break;
            };
            const init_title = if (existing_title) |et| (if (et.len > 0) et else tab.snapshot.title) else tab.snapshot.title;
            try s.bookmark_title.setText(if (init_title.len > 0) init_title else library_ui.extractHost(tab.snapshot.url));
            s.bookmark_newly_added = existing_title == null;
            if (existing_title == null) sink.emit(.{ .browser_bookmark = tab_id });
            s.bookmark_popover_open = true;
            s.downloads_popover_open = false;
            s.site_info_open = false;
            s.more_menu_open = false;
            c.requestFrame();
        },
        'L' => {
            _ = c.layout.setFocus(address_id);
            s.address.selectAll();
        },
        // Go browser_menu.go: Ctrl+Shift+T reopens the last closed tab.
        'T' => if (mods.shift) sink.emit(.{ .browser_command = .{ .tab_id = tab_id, .command = .reopen_tab } }) else sink.emit(.browser_new_tab),
        'W' => if (tab_id != 0) sink.emit(.{ .browser_close_tab = tab_id }),
        else => if (tab_id != 0) {
            const current = scaleOf(tab.snapshot);
            const factor: f64 = switch (code) {
                '0' => 1,
                187, 107 => current * 1.2,
                else => current / 1.2,
            };
            sink.emit(.{ .browser_zoom = .{ .tab_id = tab_id, .factor = std.math.clamp(factor, 0.25, 5.0) } });
        },
    }
    return true;
}

fn routeEvents(c: *C, s: *State, sink: Sink) !void {
    const tab = s.record(s.presented_tab) orelse Record{};
    const tab_id = tab.snapshot.tab_id;
    for (c.events.items) |e| {
        if (e.input == .key and c.layout.focus_trap == null and !s.composing and s.shortcutTarget(e.target)) {
            const target = s.record(s.active_tab) orelse Record{};
            if (try shortcut(c, s, target, e.input.key.code, e.input.key.mods, sink)) continue;
        }
        if (tab_id == 0) continue;
        if (s.pointer_inside and (e.input == .leave or (e.input == .move and e.target != page_id))) {
            s.pointer_inside = false;
            sink.emit(.{ .browser_pointer = .{ .tab_id = tab_id, .kind = .leave } });
        }
        if ((e.target == find_id or (e.target == page_id and s.find_open)) and e.input == .key and e.input.key.code == .escape) {
            try setFind(c, s, false, sink);
            continue;
        }
        if (e.target == address_id and e.input == .key and e.input.key.code == .escape) {
            try s.address.setText(displayUrl(tab.snapshot.url));
            _ = c.layout.setFocus(page_id);
            continue;
        }
        if (e.target != page_id) continue;
        switch (e.input) {
            .move, .down, .up, .context => |p| {
                const btn: ui.platform.Button = if (e.input == .context) .right else .left;
                s.pointer_inside = s.viewport.contains(p);
                const clicks: u32 = switch (e.input) {
                    .down => if (s.pointer_inside) s.nextClickCount(c.now, btn, p) else 1,
                    .up => if (s.last_click_button == btn and s.last_click_count > 0) s.last_click_count else 1,
                    .context => 1,
                    else => 0,
                };
                const at = Pointer{
                    .tab_id = tab_id,
                    .kind = switch (e.input) {
                        .down, .context => .down,
                        .up => .up,
                        else => .move,
                    },
                    .button = btn,
                    .x = p.x - s.viewport.x,
                    .y = p.y - s.viewport.y,
                    .clicks = clicks,
                    .mods = c.mods,
                };
                sink.emit(.{ .browser_pointer = at });
                if (e.input == .context) {
                    var release = at;
                    release.kind = .up;
                    sink.emit(.{ .browser_pointer = release });
                    // A CEF page can supply a link, image, edit menu or handle
                    // the click itself. Never pre-open a second, generic menu.
                    if (!s.engine.cef) {
                        s.ctx_menu_tab = tab_id;
                        s.ctx_menu_anchor = rect(p.x, p.y, 1, 1);
                        s.ctx_menu_open = true;
                        c.requestFrame();
                    }
                }
            },
            .scroll => |v| sink.emit(.{ .browser_wheel = .{ .tab_id = tab_id, .x = v.at.x - s.viewport.x, .y = v.at.y - s.viewport.y, .dy = -v.dy, .precise = v.source == .trackpad, .mods = c.mods } }),
            .key => |k| if (!s.composing) sink.emit(.{ .browser_key = .{ .tab_id = tab_id, .kind = .down, .code = @backingInt(k.code), .mods = k.mods } }),
            .text => |value| sink.emit(.{ .browser_key = .{ .tab_id = tab_id, .kind = .text, .text = value } }),
            .preedit => |v| {
                s.composing = true;
                sink.emit(.{ .browser_key = .{ .tab_id = tab_id, .kind = .preedit, .text = v.bytes, .caret = v.caret } });
            },
            .commit => |value| {
                s.composing = false;
                sink.emit(.{ .browser_key = .{ .tab_id = tab_id, .kind = .commit, .text = value } });
            },
            .cancel_ime => {
                if (s.composing) {
                    s.composing = false;
                    sink.emit(.{ .browser_key = .{ .tab_id = tab_id, .kind = .cancel_ime } });
                }
                if (c.layout.focused != page_id) sink.emit(.{ .browser_key = .{ .tab_id = tab_id, .kind = .blur } });
            },
            .blur => {
                s.composing = false;
                s.captured_buttons = 0;
                sink.emit(.{ .browser_key = .{ .tab_id = tab_id, .kind = .blur } });
            },
            else => {},
        }
    }
}
fn iconButton(c: *C, key: u64, r: Rect, icon: w.IconId, tooltip: []const u8, enabled: bool, active: bool) !bool {
    if (r.isEmpty()) return false;
    return (try w.iconButton(c, key, r, icon, .{ .active = active, .disabled = !enabled, .tooltip = tooltip })).clicked;
}

fn decodeFavicon(a: A, src: []const u8) !?rich.image_decode.DecodedImage {
    const split = std.mem.indexOfScalar(u8, src, ',') orelse return null;
    const header = src[0..split];
    if (!std.mem.startsWith(u8, header, "data:image/") or !std.mem.endsWith(u8, header, ";base64")) return null;
    const decoder = std.base64.standard.Decoder;
    const encoded = src[split + 1 ..];
    const len = decoder.calcSizeForSlice(encoded) catch return null;
    if (len > 1024 * 1024) return null;
    const bytes = try a.alloc(u8, len);
    defer a.free(bytes);
    decoder.decode(bytes, encoded) catch return null;
    return rich.image_decode.decodeToFit(a, bytes, 64, 64, null) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
}

pub fn paintFavicon(c: *C, s: *State, tab: Record, r: Rect) !void {
    const src = tab.snapshot.favicon;
    const entry = try s.cache(tab.snapshot.tab_id);
    const hash = std.hash.Wyhash.hash(0, src);
    if (c.renderer) |gpu| {
        if (entry.favicon_hash != hash) {
            if (try decodeFavicon(s.a, src)) |decoded| {
                var img = decoded;
                defer img.deinit(s.a);
                try entry.favicon.update(gpu, img.width, img.height, img.pixels);
            } else entry.favicon.drop(gpu);
            entry.favicon_hash = hash;
        }
        if (entry.favicon.handle != 0) {
            try c.scene.image(c.pixels(r), 0, entry.favicon.handle, .{ 0, 0, 1, 1 }, hash);
            return;
        }
    }
    const is_priv = std.mem.eql(u8, tab.snapshot.context.kind, "private");
    try c.icon(if (is_priv) .shield_check else .globe, r, if (is_priv) c.palette.accent else c.palette.icon_muted);
}

const PopoverEnv = struct { state: *State, tab: Record, sink: Sink };

fn siteSecurityKind(url: []const u8) enum { secure, local, insecure, internal } {
    if (isNewTabUrl(url) or std.ascii.startsWithIgnoreCase(url, "about:") or std.ascii.startsWithIgnoreCase(url, "kephal:")) return .internal;
    if (std.ascii.startsWithIgnoreCase(url, "https://")) return .secure;
    if (std.ascii.startsWithIgnoreCase(url, "http://localhost") or std.ascii.startsWithIgnoreCase(url, "http://127.0.0.1") or std.ascii.startsWithIgnoreCase(url, "http://[::1]")) return .local;
    return .insecure;
}

pub const reset_site_permissions_id = id("reset site permissions");

/// "Site permission: camera · Allowed / ..." (Go permissionNote), or a note
/// that the site has no saved choice.
pub fn sitePermissionNote(a: A, lang: ws.Language, data: ?shm.BrowserSiteData) ![]const u8 {
    const sd = data orelse return "";
    const m = sd.permissions orelse return tr(lang, "No saved permission choices for this site.", "此站点没有已保存的权限选择。");
    if (m.map.count() == 0) return tr(lang, "No saved permission choices for this site.", "此站点没有已保存的权限选择。");
    var out: std.ArrayList(u8) = .empty;
    var it = m.map.iterator();
    var i: usize = 0;
    while (it.next()) |kv| : (i += 1) {
        if (i > 0) try out.appendSlice(a, "  /  ");
        try out.print(a, "{s}: {s} · {s}", .{ tr(lang, "Site permission", "站点权限"), kv.key_ptr.*, if (kv.value_ptr.*) tr(lang, "Allowed", "已允许") else tr(lang, "Permission blocked", "已阻止") });
    }
    return out.toOwnedSlice(a);
}

fn paintSiteInfoPopover(c: *C, r: Rect) !void {
    const env: *PopoverEnv = @ptrCast(@alignCast(c.user_data.?));
    const s = env.state;
    const t = env.tab.snapshot;
    const lang = s.language;
    const p = c.palette;
    const inner = r.inset(.all(10));
    const sec = siteSecurityKind(t.url);
    const sec_icon: w.IconId = switch (sec) {
        .secure => .lock,
        .local => .shield_check,
        .insecure => .shield_alert,
        .internal => .globe,
    };
    const sec_col = switch (sec) {
        .secure => p.success,
        .local => p.info,
        .insecure => p.warning,
        .internal => p.text_muted,
    };
    const sec_title = switch (sec) {
        .secure => tr(lang, "Connection is secure (HTTPS)", "连接安全 (HTTPS)"),
        .local => tr(lang, "Local development server", "本地开发服务器"),
        .insecure => tr(lang, "Not secure (HTTP)", "连接不安全 (HTTP)"),
        .internal => tr(lang, "Internal page", "内部页面"),
    };
    try c.icon(sec_icon, rect(inner.x, inner.y + 3, 16, 16), sec_col);
    try c.labelWeight(rect(inner.x + 22, inner.y, inner.w - 22, 22), sec_title, 13, .semibold, p.text, false);
    try c.labelStyled(rect(inner.x, inner.y + 24, inner.w, 18), if (t.url.len > 0) t.url else "about:blank", .{ .px = 11, .mono = true, .color = p.text_muted });
    try w.divider(c, rect(inner.x, inner.y + 48, inner.w, 1), false);
    try c.labelWeight(rect(inner.x, inner.y + 54, inner.w, 20), tr(lang, "Site Data & Privacy", "站点数据与隐私"), 12, .medium, p.text_muted, false);
    // Go browser_site.go: cookie count and saved permission choices.
    const loaded: ?shm.BrowserSiteData = if (s.site_data_tab == t.tab_id) s.site_data else null;
    const data_line = if (s.site_data_loading and loaded == null)
        tr(lang, "Loading site data…", "正在加载站点数据…")
    else if (loaded) |sd|
        try std.fmt.allocPrint(c.temp(), "{s}: {d}", .{ tr(lang, "Cookies", "Cookie"), sd.cookie_count })
    else
        tr(lang, "Site data is unavailable.", "站点数据不可用。");
    try c.labelStyled(rect(inner.x, inner.y + 76, inner.w, 18), data_line, .{ .px = 11.5, .color = p.text_muted, .ellipsis = true });
    try c.labelStyled(rect(inner.x, inner.y + 94, inner.w, 18), try sitePermissionNote(c.temp(), lang, loaded), .{ .px = 11.5, .color = p.text_muted, .ellipsis = true });
    const has_perms = if (loaded) |sd| (if (sd.permissions) |m| m.map.count() > 0 else false) else false;
    if ((try w.button(c, reset_site_permissions_id, rect(inner.x, inner.y + 116, inner.w, 28), .{ .variant = .secondary, .leading = .shield_check, .label = tr(lang, "Reset permissions", "重置权限"), .disabled = !has_perms or !s.engine.cef or s.site_data_loading })).clicked and has_perms and s.engine.cef) {
        s.site_data_loading = true;
        env.sink.emit(.{ .browser_site_data = .{ .tab_id = t.tab_id, .reset_permissions = true } });
        c.requestFrame();
    }
    if ((try w.button(c, clear_cache_id, rect(inner.x, inner.y + 154, inner.w, 28), .{ .variant = .secondary, .leading = .trash_2, .label = tr(lang, "Clear Cache", "清除缓存") })).clicked) {
        env.sink.emit(.{ .browser_clear_data = .{ .tab_id = t.tab_id, .cache = true, .cookies = false } });
        s.site_info_open = false;
        c.requestFrame();
    }
    if ((try w.button(c, clear_cookies_id, rect(inner.x, inner.y + 186, inner.w, 28), .{ .variant = .secondary, .leading = .shield_off, .label = tr(lang, "Clear Cookies", "清除 Cookie") })).clicked) {
        env.sink.emit(.{ .browser_clear_data = .{ .tab_id = t.tab_id, .cache = false, .cookies = true } });
        s.site_info_open = false;
        c.requestFrame();
    }
    if ((try w.button(c, clear_all_data_id, rect(inner.x, inner.y + 218, inner.w, 28), .{ .variant = .danger, .leading = .trash, .label = tr(lang, "Clear Cache & Cookies", "清除缓存与 Cookie") })).clicked) {
        env.sink.emit(.{ .browser_clear_data = .{ .tab_id = t.tab_id, .cache = true, .cookies = true } });
        s.site_info_open = false;
        c.requestFrame();
    }
}

fn paintMoreMenuPopover(c: *C, r: Rect) !void {
    const env: *PopoverEnv = @ptrCast(@alignCast(c.user_data.?));
    const s = env.state;
    const tab = env.tab;
    const t = tab.snapshot;
    const lang = s.language;
    const p = c.palette;
    const pad: f32 = 6;
    const row_h: f32 = 34;
    const row_gap: f32 = 2;
    const sep_h: f32 = 11;
    const row_rad: f32 = 16;
    const row_px: f32 = 13;
    const inner = r.inset(.all(pad));
    const MenuItem = struct {
        icon: w.IconId,
        label: []const u8,
        cmd: ?ws.BrowserCommandKind = null,
        drawer: ?Drawer = null,
        sep: bool = false,
    };
    const is_ntp = isNewTabUrl(t.url);
    const items = [_]MenuItem{
        .{ .icon = .shield, .label = tr(lang, "New Private Tab", "新建无痕标签页"), .cmd = .incognito },
        .{ .icon = .pin, .label = if (tab.pinned) tr(lang, "Unpin Tab", "取消固定标签页") else tr(lang, "Pin Tab", "固定标签页"), .cmd = if (tab.pinned) .unpin else .pin },
        .{ .icon = .audio_waveform, .label = if (t.muted) tr(lang, "Unmute Tab", "取消静音") else tr(lang, "Mute Tab", "静音标签页"), .cmd = if (t.muted) .unmute else .mute },
        .{ .icon = .maximize, .label = tr(lang, "Toggle Fullscreen", "切换全屏"), .cmd = .fullscreen },
        .{ .icon = .star, .label = tr(lang, "Bookmarks Manager", "书签管理"), .drawer = .bookmarks, .sep = true },
        .{ .icon = .history, .label = tr(lang, "Browsing History", "历史记录"), .drawer = .history },
        .{ .icon = .download, .label = tr(lang, "Downloads Manager", "下载管理"), .drawer = .downloads },
        .{ .icon = .printer, .label = tr(lang, "Print Page", "打印页面"), .cmd = .print, .sep = true },
        .{ .icon = .save, .label = tr(lang, "Save as PDF", "另存为 PDF"), .cmd = .save_pdf },
        .{ .icon = .code, .label = tr(lang, "Inspect / DevTools", "开发者工具"), .cmd = .devtools, .sep = true },
        .{ .icon = .external_link, .label = tr(lang, "Open Externally", "在系统浏览器打开"), .cmd = .open_external },
        .{ .icon = .rotate_ccw, .label = tr(lang, "Reopen Closed Tab", "重新打开关闭的标签页"), .cmd = .reopen_tab },
    };
    var active_tile: ?Rect = null;
    var y = inner.y;
    for (items, 0..) |it, i| {
        if (i > 0) y += if (it.sep) sep_h else row_gap;
        const page_only = if (it.cmd) |cmd| (cmd == .print or cmd == .save_pdf or cmd == .open_external or cmd == .mute or cmd == .unmute) else false;
        const enabled = !page_only or !is_ntp;
        const row_id = w.childId(more_popover_id, i);
        const row = rect(inner.x, y, inner.w, row_h);
        const hit = try c.control(row_id, row, enabled);
        if (enabled and (hit.hovered or (c.focus_visible and hit.focused))) {
            active_tile = rect(pad, y - r.y, inner.w, row_h);
        }
        if (hit.clicked and enabled) {
            if (it.drawer) |dr| {
                s.drawer = dr;
                s.library_offset = 0;
                s.clear_history_confirm = false;
            } else if (it.cmd) |cmd| {
                env.sink.emit(.{ .browser_command = .{ .tab_id = t.tab_id, .command = cmd, .url = t.url } });
            }
            s.more_menu_open = false;
            c.requestFrame();
        }
        y += row_h;
    }
    const hl = try c.slidingHighlight(w.childId(more_popover_id, 0x41), active_tile, c.focus_visible);
    if (hl.alpha > 0.01 and !hl.r.isEmpty()) {
        const hl_r = rect(r.x + hl.r.x, r.y + hl.r.y, hl.r.w, hl.r.h);
        try ui.glass.paintLiquidMenuHighlight(c, hl_r, row_rad, 0, hl.alpha);
        if (c.focus_visible) {
            try c.border(hl_r, row_rad, @splat(0), ui.theme.withAlpha(p.focus, 0.75 * hl.alpha), 1 / c.scale);
        }
    }
    const sep_inset = pad + row_px;
    y = inner.y;
    for (items, 0..) |it, i| {
        if (i > 0) {
            if (it.sep) {
                try c.divider(rect(r.x + sep_inset, y + 5, @max(0, r.w - sep_inset * 2), 1));
                y += sep_h;
            } else {
                y += row_gap;
            }
        }
        const page_only = if (it.cmd) |cmd| (cmd == .print or cmd == .save_pdf or cmd == .open_external or cmd == .mute or cmd == .unmute) else false;
        const enabled = !page_only or !is_ntp;
        const row = rect(inner.x, y, inner.w, row_h);
        const ink = if (enabled) p.text else ui.theme.withAlpha(p.text, p.text[3] * 0.40);
        try c.icon(it.icon, rect(row.x + row_px, row.y + (row_h - 15) / 2, 15, 15), ink);
        try c.labelWeight(rect(row.x + row_px + 25, row.y, @max(0, row.w - row_px * 2 - 25), row.h), it.label, 13, .medium, ink, false);
        y += row_h;
    }
}

fn paintDownloadsPopoverWrap(c: *C, r: Rect) !void {
    const env: *PopoverEnv = @ptrCast(@alignCast(c.user_data.?));
    try library_ui.paintDownloadsPopover(c, r, env.state, env.tab, env.sink);
}

fn paintBookmarkPopoverWrap(c: *C, r: Rect) !void {
    const env: *PopoverEnv = @ptrCast(@alignCast(c.user_data.?));
    try library_ui.paintBookmarkPopover(c, r, env.state, env.tab, env.sink);
}

fn toolbar(c: *C, r: Rect, s: *State, tab: Record, sink: Sink) !void {
    const t = tab.snapshot;
    const present = t.tab_id != 0;
    const is_private = std.mem.eql(u8, t.context.kind, "private");
    const stacked = r.w < 380;
    const bw = @min(28, @max(0, (r.w - 10) / 10));
    const zoom_scale = scaleOf(t);
    const show_zoom_pill = present and (@abs(zoom_scale - 1.0) > 0.005 or s.zoom_open);
    const bw_zoom: f32 = if (show_zoom_pill) @min(50, bw * 2) else 0;
    const left = r.x + 6;
    const h: f32 = 28;
    const y = if (stacked) r.y + 7 else r.y + (r.h - h) * 0.5;
    const tb_bg = if (is_private) ui.theme.mix(c.palette.toolbar, c.palette.accent, 0.055) else c.palette.toolbar;
    try c.box(r, 0, ui.theme.withAlpha(tb_bg, ui.theme.glassTint(0.46, c.palette.glass_level)));
    try c.divider(rect(r.x, r.bottom() - 1, r.w, 1));
    if (try iconButton(c, id("back"), rect(left, y, bw, h), .arrow_left, tr(s.language, "Back", "后退"), t.can_go_back, false)) sink.emit(.{ .browser_back = t.tab_id });
    if (try iconButton(c, id("forward"), rect(left + bw, y, bw, h), .arrow_right, tr(s.language, "Forward", "前进"), t.can_go_forward, false)) sink.emit(.{ .browser_forward = t.tab_id });
    if (try iconButton(c, id("refresh"), rect(left + 2 * bw, y, bw, h), if (t.loading) .stop else .refresh, if (t.loading) tr(s.language, "Stop", "停止") else tr(s.language, "Reload", "重新加载"), present, false)) {
        if (t.loading) sink.emit(.{ .browser_stop = t.tab_id }) else sink.emit(.{ .browser_reload = t.tab_id });
    }

    const end = r.right() - 4;
    const right_btns: f32 = 5 * bw; // bookmark, find, downloads, library, more
    const zoom_x = end - right_btns - bw_zoom;
    const site_w: f32 = bw;
    const addr_left = if (stacked) left + site_w + 2 else left + 3 * bw + site_w + 5;
    const addr_y = if (stacked) y + 32 else y;
    const addr_w = if (stacked) @max(40, r.w - 10 - site_w) else @max(40, zoom_x - addr_left - 4);
    const site_anchor = rect(addr_left - site_w - 2, addr_y, site_w, h);
    const sec = siteSecurityKind(t.url);
    const sec_icon: w.IconId = switch (sec) {
        .secure => .lock,
        .local => .shield_check,
        .insecure => .shield_alert,
        .internal => .info,
    };
    if (try iconButton(c, site_info_id, site_anchor, sec_icon, tr(s.language, "Site info & clear data", "站点信息与清除数据"), true, s.site_info_open)) {
        s.site_info_open = !s.site_info_open;
        if (s.site_info_open and t.tab_id != 0) {
            s.site_data_loading = true;
            sink.emit(.{ .browser_site_data = .{ .tab_id = t.tab_id } });
        }
        s.more_menu_open = false;
        s.downloads_popover_open = false;
        s.bookmark_popover_open = false;
        c.requestFrame();
    }

    const addr = rect(addr_left, addr_y, addr_w, h);
    const changed_tab = s.synced_tab != t.tab_id;
    const url_hash = std.hash.Wyhash.hash(0, t.url);
    if (changed_tab or (c.layout.focused != address_id and s.synced_url != url_hash)) {
        try s.address.setText(displayUrl(t.url));
        s.synced_url = url_hash;
    }
    if (changed_tab) {
        try s.find.setText(tab.find_query);
        s.synced_tab = t.tab_id;
    }
    const address = try w.textInput(c, address_id, addr, &s.address, .{ .placeholder = tr(s.language, "Search or enter web address", "搜索或输入网址"), .font = .{ .px = 12.5 } });
    if (s.focus_address) {
        s.focus_address = false;
        if (c.layout.focus_trap == null and c.layout.setFocus(address_id)) {
            s.address.selectAll();
            c.requestFrame();
        }
    }
    if (address.submitted) {
        const url = try addressTarget(c.temp(), s.address.text());
        if (url.len > 0) {
            s.drawer = null;
            s.zoom_open = false;
            navigate(sink, t.tab_id, url);
            _ = c.layout.setFocus(page_id);
            c.requestFrame();
        }
    }
    if (show_zoom_pill) {
        const pct: u32 = @intFromFloat(@round(zoom_scale * 100));
        var buf: [12]u8 = undefined;
        if ((try w.button(c, id("zoom"), rect(zoom_x, y + 2, bw_zoom, h - 4), .{ .variant = .accent_pill, .label = try std.fmt.bufPrint(&buf, "{d}%", .{pct}), .disabled = !present })).clicked) {
            s.zoom_open = !s.zoom_open;
            c.requestFrame();
        }
    }
    var saved = false;
    var saved_title: []const u8 = "";
    for (s.bookmarks) |bookmark| if (std.mem.eql(u8, bookmark.url, t.url)) {
        saved = true;
        saved_title = bookmark.title;
        break;
    };
    const can_bookmark = !isNewTabUrl(t.url);
    const bookmark_anchor = rect(end - 5 * bw, y, bw, h);
    if (try iconButton(c, bookmark_btn_id, bookmark_anchor, if (saved) .star_filled else .star, if (saved) tr(s.language, "Edit bookmark (Ctrl+D)", "编辑书签 (Ctrl+D)") else tr(s.language, "Bookmark page (Ctrl+D)", "添加书签 (Ctrl+D)"), can_bookmark, saved or s.bookmark_popover_open)) {
        if (!s.bookmark_popover_open) {
            const init_title = if (saved and saved_title.len > 0) saved_title else if (t.title.len > 0) t.title else library_ui.extractHost(t.url);
            try s.bookmark_title.setText(init_title);
            s.bookmark_newly_added = !saved;
            if (!saved) sink.emit(.{ .browser_bookmark = t.tab_id });
            s.bookmark_popover_open = true;
            s.downloads_popover_open = false;
            s.site_info_open = false;
            s.more_menu_open = false;
        } else {
            s.bookmark_popover_open = false;
        }
        c.requestFrame();
    }
    if (try iconButton(c, find_button_id, rect(end - 4 * bw, y, bw, h), .search, tr(s.language, "Find in page (Ctrl+F)", "在页面中查找 (Ctrl+F)"), present, s.find_open)) try setFind(c, s, !s.find_open, sink);
    const downloads = if (s.downloads.len > 0) s.downloads else tab.downloads orelse &.{};
    const active_dls = library_ui.activeDownloadCount(downloads);
    const downloads_anchor = rect(end - 3 * bw, y, bw, h);
    if (try iconButton(c, downloads_btn_id, downloads_anchor, .download, tr(s.language, "Downloads (Ctrl+J)", "下载 (Ctrl+J)"), true, s.downloads_popover_open or s.drawer == .downloads)) {
        if (s.drawer == .downloads) {
            s.drawer = null;
            s.downloads_popover_open = false;
        } else {
            s.downloads_popover_open = !s.downloads_popover_open;
            s.bookmark_popover_open = false;
            s.site_info_open = false;
            s.more_menu_open = false;
        }
        c.requestFrame();
    }
    if (active_dls > 0 and downloads_anchor.w >= 18) {
        try c.box(rect(downloads_anchor.right() - 7, downloads_anchor.y + 4, 6, 6), 3, c.palette.accent);
    }
    if (try iconButton(c, id("library"), rect(end - 2 * bw, y, bw, h), .book_open, tr(s.language, "Bookmarks & History (Ctrl+H)", "书签与历史记录 (Ctrl+H)"), true, s.drawer != null)) {
        s.drawer = if (s.drawer != null) null else .bookmarks;
        s.library_offset = 0;
        s.clear_history_confirm = false;
        s.downloads_popover_open = false;
        s.bookmark_popover_open = false;
        c.requestFrame();
    }
    const more_anchor = rect(end - bw, y, bw, h);
    if (try iconButton(c, more_menu_id, more_anchor, .ellipsis, tr(s.language, "More actions", "更多操作"), true, s.more_menu_open)) {
        s.more_menu_open = !s.more_menu_open;
        s.site_info_open = false;
        s.downloads_popover_open = false;
        s.bookmark_popover_open = false;
        c.requestFrame();
    }

    var env = PopoverEnv{ .state = s, .tab = tab, .sink = sink };
    const prev_ud = c.user_data;
    c.user_data = &env;
    defer c.user_data = prev_ud;
    if (s.site_info_open or w.popoverMounted(c, site_popover_id)) {
        _ = try w.popover(c, site_popover_id, site_anchor, .{ .w = 306, .h = 272 }, &s.site_info_open, paintSiteInfoPopover);
    }
    if (s.bookmark_popover_open or w.popoverMounted(c, bookmark_popover_id)) {
        _ = try w.popover(c, bookmark_popover_id, bookmark_anchor, .{ .w = 324, .h = 186, .align_end = true, .radius = 16 }, &s.bookmark_popover_open, paintBookmarkPopoverWrap);
    }
    if (s.downloads_popover_open or w.popoverMounted(c, downloads_popover_id)) {
        _ = try w.popover(c, downloads_popover_id, downloads_anchor, .{ .w = 348, .h = library_ui.downloadsPopoverHeight(s, tab), .align_end = true, .radius = 16 }, &s.downloads_popover_open, paintDownloadsPopoverWrap);
    }
    if (s.more_menu_open or w.popoverMounted(c, more_popover_id)) {
        _ = try w.popover(c, more_popover_id, more_anchor, .{ .w = 264, .h = 468, .align_end = true, .radius = 22, .kind = .dropdown }, &s.more_menu_open, paintMoreMenuPopover);
    }
}

fn zoomBar(c: *C, r: Rect, s: *State, tab: Record, sink: Sink) !void {
    try c.box(r, 0, c.palette.toolbar);
    const span = @min(r.w, 230) / 3;
    const start = r.right() - 3 * span;
    for ([_][]const u8{ "−", tr(s.language, "Reset", "重置"), "+" }, 0..) |label, i| {
        if ((try w.button(c, w.childId(id("zoom option"), i), rect(start + span * num(i), r.y + 2, span - 2, r.h - 4), .{ .variant = .subtle, .label = label })).clicked) {
            const current = scaleOf(tab.snapshot);
            const zoom = switch (i) {
                0 => current / 1.2,
                1 => 1,
                else => current * 1.2,
            };
            sink.emit(.{ .browser_zoom = .{ .tab_id = tab.snapshot.tab_id, .factor = std.math.clamp(zoom, 0.25, 5.0) } });
            s.zoom_open = false;
            c.requestFrame();
        }
    }
}

fn findBar(c: *C, r: Rect, s: *State, tab: Record, sink: Sink) !void {
    try ui.glass.paintOverlayGlassMinOpacity(c, r, 14, .popover, 0.84);
    try c.region(id("find surface"), r, false, .default);
    const row = r.inset(.all(8));
    const bw = @min(28, row.w / 6);
    var buf: [40]u8 = undefined;
    const count = try std.fmt.bufPrint(&buf, "{d} / {d}", .{ tab.find_active, tab.find_count });
    const count_w = if (s.find.text().len == 0) 0 else @min(row.w / 5, 8 + (try c.text.measure(count, .{ .px = 11 * c.scale, .mono = true }, 0)).width / c.scale);
    const field = rect(row.x, row.y, row.w - 3 * bw - count_w, row.h);
    if (s.focus_find and c.layout.focus_trap == null) {
        // The find field first enters the hit tree at the end of this frame.
        c.layout.focused = find_id;
        s.focus_find = false;
        s.find.selectAll();
    }
    const input = try w.textInput(c, find_id, field, &s.find, .{ .placeholder = tr(s.language, "Find in page", "在页面中查找"), .font = .{ .px = 12.5 }, .leading_inset = 20 });
    try c.icon(.search, rect(field.x + 8, field.y + (field.h - 13) / 2, 13, 13), c.palette.icon_muted);
    var action: Find = .{ .tab_id = tab.snapshot.tab_id, .query = s.find.text() };
    if (input.changed or input.submitted) {
        action.find_next = input.submitted and !input.changed;
        for (c.events.items) |e| if (e.target == find_id and e.input == .key and e.input.key.code == .enter) {
            action.forward = !e.input.key.mods.shift;
        };
        sink.emit(.{ .browser_find = action });
    }
    if (count_w > 0) try c.labelStyled(rect(field.right(), row.y, count_w, row.h), count, .{ .px = 11, .mono = true, .color = c.palette.text_muted, .align_x = .center });
    const x = field.right() + count_w;
    if (try iconButton(c, id("previous match"), rect(x, row.y, bw, row.h), .chevron_up, tr(s.language, "Previous match", "上一个匹配项"), tab.find_count > 0, false)) {
        action.find_next = true;
        action.forward = false;
        sink.emit(.{ .browser_find = action });
    }
    if (try iconButton(c, id("next match"), rect(x + bw, row.y, bw, row.h), .chevron_down, tr(s.language, "Next match", "下一个匹配项"), tab.find_count > 0, false)) {
        action.find_next = true;
        action.forward = true;
        sink.emit(.{ .browser_find = action });
    }
    if (try iconButton(c, id("close find"), rect(x + 2 * bw, row.y, bw, row.h), .x, tr(s.language, "Close find", "关闭查找"), true, false)) try setFind(c, s, false, sink);
}

pub fn navigateFromLibrary(sink: Sink, tab: u64, url: []const u8) void {
    navigate(sink, tab, url);
}

fn engineNeedsBanner(s: *const State) bool {
    const st = s.engine.status;
    if (s.surface_unavailable or s.engine.hung or s.engine.install.@"error".len > 0) return true;
    if (st.len == 0 or
        std.ascii.eqlIgnoreCase(st, "ready") or
        std.ascii.eqlIgnoreCase(st, "installed") or
        std.ascii.eqlIgnoreCase(st, "stopped") or
        s.engine.install.bundled or
        std.ascii.eqlIgnoreCase(s.engine.install.status, "installed"))
    {
        return false;
    }
    return true;
}

fn engineBanner(c: *C, bar: Rect, s: *State, sink: Sink) !void {
    const p = c.palette;
    const lang = s.language;
    const st = s.engine.status;
    const is_err = s.surface_unavailable or s.engine.hung or s.engine.install.@"error".len > 0 or std.ascii.eqlIgnoreCase(st, "error") or std.ascii.eqlIgnoreCase(st, "unavailable");
    const is_downloading = std.ascii.eqlIgnoreCase(st, "downloading") or std.ascii.eqlIgnoreCase(st, "installing") or std.ascii.eqlIgnoreCase(st, "verifying");
    const width = @max(0, @min(356, bar.w - 32));
    const card = rect(bar.x + (bar.w - width) / 2, bar.y + (bar.h - 174) / 2, width, 174);
    var shadow = c.pixels(card);
    shadow[1] += 10 * c.scale;
    try c.scene.shadow(shadow, 12 * c.scale, p.shadow, 16 * c.scale, c.pixels(card), false);
    try c.border(card, 12, ui.glass.glassCardFill(p), ui.glass.glassCardBorder(p), 1);
    const inner = card.inset(.{ .top = 24, .left = 20, .right = 20, .bottom = 20 });
    const icon: w.IconId = if (is_err) .alert_triangle else if (is_downloading) .download else .globe;
    const icon_tile = rect(inner.x + (inner.w - 46) / 2, inner.y - 4, 46, 46);
    try c.border(icon_tile, 13, if (is_err) p.danger_surface else p.accent_surface, ui.theme.withAlpha(if (is_err) p.danger else p.accent, 0.30), 1);
    try c.icon(icon, icon_tile.inset(.all(11)), if (is_err) p.danger else p.accent);
    const act_w: f32 = if (is_downloading) 0 else 92;
    const text_w = inner.w;
    const msg = if (s.surface_unavailable)
        tr(lang, "Browser disconnected. Retry to reconnect.", "浏览器连接中断，请重试。")
    else if (s.engine.install.@"error".len > 0)
        s.engine.install.@"error"
    else if (s.engine.hung)
        tr(lang, "Browser engine is unresponsive.", "浏览器引擎无响应。")
    else if (is_downloading) blk: {
        if (s.engine.install.total_bytes > 0) {
            const pct: f64 = @as(f64, @floatFromInt(s.engine.install.downloaded_bytes)) * 100.0 / @as(f64, @floatFromInt(s.engine.install.total_bytes));
            break :blk try std.fmt.allocPrint(c.temp(), "{s} ({d:.0}%)", .{ tr(lang, "Installing Chromium engine…", "正在安装浏览器引擎…"), std.math.clamp(pct, 0, 100) });
        }
        break :blk tr(lang, "Downloading Chromium browser engine…", "正在下载 Chromium 浏览器引擎…");
    } else if (std.ascii.eqlIgnoreCase(st, "connecting"))
        tr(lang, "Starting browser engine…", "正在启动浏览器引擎…")
    else
        tr(lang, "Chromium browser engine is not installed.", "尚未安装内置浏览器引擎。");
    try c.labelStyled(rect(inner.x, inner.y + 46, text_w, 36), msg, .{ .px = 12.5, .color = p.text, .align_x = .center, .tnum = true, .ellipsis = true });
    if (is_downloading and s.engine.install.total_bytes > 0) {
        const frac: f32 = @floatCast(std.math.clamp(@as(f64, @floatFromInt(s.engine.install.downloaded_bytes)) / @as(f64, @floatFromInt(s.engine.install.total_bytes)), 0, 1));
        try w.progressBar(c, rect(inner.x, inner.bottom() - 5, text_w, 4), frac, .accent);
    }
    if (act_w > 0) {
        const action: ws.BrowserEngineAction = if (s.engine.hung) .restart else if (is_err) .retry else .install;
        const lbl = switch (action) {
            .install => tr(lang, "Install", "安装"),
            .retry => tr(lang, "Retry", "重试"),
            .restart => tr(lang, "Restart", "重启"),
        };
        if ((try w.button(c, engine_action_id, rect(inner.x + (inner.w - act_w) / 2, inner.bottom() - 30, act_w, 30), .{ .variant = if (is_err) .danger else .primary, .label = lbl })).clicked) {
            sink.emit(.{ .browser_engine_action = action });
        }
    }
}

fn dialogBar(c: *C, bar: Rect, s: *State, tab: Record, dialog: shm.BrowserDialog, sink: Sink) !void {
    const p = c.palette;
    const lang = s.language;
    const is_prompt = std.ascii.eqlIgnoreCase(dialog.kind, "prompt");
    const is_alert = std.ascii.eqlIgnoreCase(dialog.kind, "alert");
    const was_ready = s.dialog_guard.ready;
    if (s.dialog_guard.observe(c, tab, dialog.id)) {
        try s.dialog_input.setText(dialog.default_text);
    }
    const guarded = !s.dialog_guard.ready;
    try c.border(bar.inset(.symmetric(6, 2)), 12, ui.glass.glassCardFill(p), ui.theme.withAlpha(p.accent, 0.42), 1);
    const inner = bar.inset(.symmetric(14, 6));
    const badge_r = rect(inner.x, inner.y + 1, 18, 18);
    try c.box(badge_r, 9, p.accent_surface);
    try c.icon(if (is_alert) .info else .circle_help, badge_r.inset(.all(3.5)), p.accent);
    const head = try std.fmt.allocPrint(c.temp(), "{s}: {s}", .{ if (dialog.origin.len > 0) dialog.origin else tr(lang, "Page says", "页面提示"), dialog.message });
    try c.labelWeight(rect(badge_r.right() + 7, inner.y, @max(0, inner.right() - badge_r.right() - 7), 20), head, 12.5, .medium, p.text, false);
    const row_y = inner.y + 24;
    const btn_h: f32 = w.ControlMetrics.compact;
    const raw_cancel_w: f32 = if (is_alert) 0 else 72;
    const raw_ok_w: f32 = 72;
    const btn_gap: f32 = if (raw_cancel_w > 0) w.ControlMetrics.glass_gap else 0;
    const max_btns_w = if (is_prompt) @max(0, inner.w - 68) else inner.w;
    const btn_scale = if (raw_ok_w + raw_cancel_w + btn_gap > max_btns_w and raw_ok_w + raw_cancel_w > 0)
        @max(0, max_btns_w - btn_gap) / (raw_ok_w + raw_cancel_w)
    else
        1.0;
    const ok_w = raw_ok_w * btn_scale;
    const cancel_w = raw_cancel_w * btn_scale;
    const ok_r = rect(inner.right() - ok_w, row_y, ok_w, btn_h);
    const cancel_r = rect(ok_r.x - cancel_w - btn_gap, row_y, cancel_w, btn_h);
    const buttons_left = if (cancel_w > 0) cancel_r.x else ok_r.x;
    if (is_prompt) {
        const input_w = @max(0, buttons_left - inner.x - 8);
        if (input_w >= 24) {
            const res = try w.textInput(c, dialog_input_id, rect(inner.x, row_y, input_w, btn_h), &s.dialog_input, .{ .placeholder = tr(lang, "Enter value…", "输入内容…"), .font = .{ .px = 12 } });
            if (res.submitted and !guarded and was_ready) {
                sink.emit(.{ .browser_dialog_reply = .{ .tab_id = tab.snapshot.tab_id, .dialog_id = dialog.id, .accept = true, .text = s.dialog_input.text() } });
                return;
            }
        }
    }
    if (!is_alert) {
        if ((try w.button(c, dialog_cancel_id, cancel_r, .{ .variant = .ghost, .label = tr(lang, "Cancel", "取消") })).clicked) {
            sink.emit(.{ .browser_dialog_reply = .{ .tab_id = tab.snapshot.tab_id, .dialog_id = dialog.id, .accept = false } });
        }
    }
    if ((try w.button(c, if (guarded) w.childId(dialog_ok_id, 0) else dialog_ok_id, ok_r, .{ .variant = .primary, .disabled = guarded, .label = tr(lang, "Confirm", "确认") })).clicked) {
        sink.emit(.{ .browser_dialog_reply = .{ .tab_id = tab.snapshot.tab_id, .dialog_id = dialog.id, .accept = true, .text = if (is_prompt) s.dialog_input.text() else "" } });
    }
}

pub const file_pick_choose_id = id("file pick choose");
pub const file_pick_cancel_id = id("file pick cancel");

/// The page asks for files (Go browserFilePickerBar). Choose opens the system
/// dialog; Cancel, or a closed dialog, cancels the page chooser. Each chooser
/// gets one answer, so the page never waits forever.
fn filePickerBar(c: *C, bar: Rect, s: *State, tab: Record, fp: shm.BrowserFilePicker, sink: Sink) !void {
    const p = c.palette;
    const lang = s.language;
    try c.border(bar.inset(.symmetric(6, 2)), 12, ui.glass.glassCardFill(p), ui.glass.glassCardBorder(p), 1);
    const inner = bar.inset(.symmetric(14, 5));
    const stacked = bar.h > 44;
    const msg_h: f32 = if (stacked) 22 else inner.h;
    const folder = std.mem.eql(u8, fp.mode, "folder");
    const save = std.mem.eql(u8, fp.mode, "save");
    const badge_r = rect(inner.x, inner.y + (msg_h - 18) * 0.5, 18, 18);
    try c.box(badge_r, 9, p.accent_surface);
    try c.icon(if (folder) .folder_open else if (save) .download else .paperclip, badge_r.inset(.all(3.5)), p.accent);
    const what = if (folder) tr(lang, "The page asks for a folder", "页面请求选择文件夹") else if (save) tr(lang, "The page asks where to save a file", "页面请求保存文件") else tr(lang, "The page asks for files", "页面请求选择文件");
    const msg = if (fp.name.len > 0) try std.fmt.allocPrint(c.temp(), "{s}: {s}", .{ what, fp.name }) else what;
    const raw_cancel: f32 = 72;
    const raw_choose: f32 = 100;
    const btn_gap: f32 = w.ControlMetrics.glass_gap;
    const btn_h: f32 = w.ControlMetrics.compact;
    const btn_scale = if (raw_cancel + raw_choose + btn_gap > inner.w)
        @max(0, inner.w - btn_gap) / (raw_cancel + raw_choose)
    else
        1.0;
    const cancel_w = raw_cancel * btn_scale;
    const choose_w = raw_choose * btn_scale;
    const btn_y = if (stacked) inner.bottom() - btn_h else inner.y + (inner.h - btn_h) * 0.5;
    const choose_r = rect(inner.right() - choose_w, btn_y, choose_w, btn_h);
    const cancel_r = rect(choose_r.x - cancel_w - btn_gap, btn_y, cancel_w, btn_h);
    const msg_right = if (stacked) inner.right() else cancel_r.x - 8;
    try c.label(rect(badge_r.right() + 7, inner.y, @max(0, msg_right - badge_r.right() - 7), msg_h), msg, 12, p.text, false);
    const choose_label = if (folder) tr(lang, "Choose folder…", "选择文件夹…") else if (save) tr(lang, "Save as…", "另存为…") else tr(lang, "Choose…", "选择…");
    if ((try w.button(c, file_pick_cancel_id, cancel_r, .{ .variant = .ghost, .label = tr(lang, "Cancel", "取消") })).clicked) {
        s.answered_picker_id = fp.id;
        sink.emit(.{ .browser_file_picker = .{ .tab_id = tab.snapshot.tab_id, .picker_id = fp.id, .choose = false } });
        c.requestFrame();
    } else if ((try w.button(c, file_pick_choose_id, choose_r, .{ .variant = .primary, .label = choose_label })).clicked) {
        s.answered_picker_id = fp.id;
        sink.emit(.{ .browser_file_picker = .{ .tab_id = tab.snapshot.tab_id, .picker_id = fp.id, .choose = true } });
        c.requestFrame();
    }
}

fn permissionBar(c: *C, bar: Rect, s: *State, tab: Record, perm: shm.BrowserPermission, sink: Sink) !void {
    const p = c.palette;
    const lang = s.language;
    _ = s.permission_guard.observe(c, tab, perm.id);
    const guarded = !s.permission_guard.ready;
    try c.border(bar.inset(.symmetric(6, 2)), 12, p.warning_surface, ui.theme.withAlpha(p.warning, 0.42), 1);
    const inner = bar.inset(.symmetric(14, 5));
    const stacked = bar.h > 44;
    const msg_h: f32 = if (stacked) 22 else inner.h;
    const badge_r = rect(inner.x, inner.y + (msg_h - 18) * 0.5, 18, 18);
    try c.box(badge_r, 9, ui.theme.withAlpha(p.warning, if (p.dark) 0.22 else 0.16));
    try c.icon(.shield_alert, badge_r.inset(.all(3.5)), p.warning);
    const kinds = perm.kinds orelse &.{};
    var kbuf: std.ArrayList(u8) = .empty;
    for (kinds, 0..) |k, i| {
        if (i > 0) try kbuf.appendSlice(c.temp(), ", ");
        try kbuf.appendSlice(c.temp(), k);
    }
    const kind_str = if (kbuf.items.len > 0) kbuf.items else tr(lang, "device access", "设备权限");
    const msg = try std.fmt.allocPrint(c.temp(), "{s} {s}: {s}", .{
        if (perm.origin.len > 0) perm.origin else tr(lang, "Site", "此站点"),
        tr(lang, "requests permission", "请求权限"),
        kind_str,
    });
    const can_remember = perm.is_media and perm.origin.len > 0 and std.mem.eql(u8, perm.origin, perm.top_origin) and
        !tab.snapshot.agent_driven and !std.mem.eql(u8, tab.snapshot.context.kind, "private") and s.remember_media != null;
    const btn_gap: f32 = w.ControlMetrics.glass_gap;
    const raw_deny: f32 = 68;
    const raw_persist: f32 = if (can_remember) 106 else 0;
    const raw_allow: f32 = if (perm.is_media) 96 else 68;
    const gaps_w: f32 = if (can_remember) btn_gap * 2 else btn_gap;
    const total_raw = raw_deny + raw_persist + raw_allow;
    const btn_scale = if (total_raw + gaps_w > inner.w and total_raw > 0)
        @max(0, inner.w - gaps_w) / total_raw
    else
        1.0;
    const deny_w = raw_deny * btn_scale;
    const persist_w = raw_persist * btn_scale;
    const allow_w = raw_allow * btn_scale;
    const btn_h: f32 = w.ControlMetrics.compact;
    const btn_y = if (stacked) inner.bottom() - btn_h else inner.y + (inner.h - btn_h) * 0.5;
    const allow_r = rect(inner.right() - allow_w, btn_y, allow_w, btn_h);
    const remember_r = rect(allow_r.x - persist_w - (if (can_remember) btn_gap else 0), btn_y, persist_w, btn_h);
    const deny_r = rect((if (can_remember) remember_r.x else allow_r.x) - deny_w - btn_gap, btn_y, deny_w, btn_h);
    const msg_right = if (stacked) inner.right() else deny_r.x - 8;
    try c.label(rect(badge_r.right() + 7, inner.y, @max(0, msg_right - badge_r.right() - 7), msg_h), msg, 12, p.text, false);
    if ((try w.button(c, perm_deny_id, deny_r, .{ .variant = .ghost, .label = tr(lang, "Deny", "拒绝") })).clicked) {
        sink.emit(.{ .browser_permission_reply = .{ .tab_id = tab.snapshot.tab_id, .request_id = perm.id, .allow = false } });
    }
    if (can_remember) {
        const remember = try w.button(c, if (guarded) w.childId(perm_remember_id, 0) else perm_remember_id, remember_r, .{
            .variant = .secondary,
            .disabled = guarded,
            .label = tr(lang, "Always allow", "始终允许"),
        });
        if (remember.clicked) s.remember_media.?(sink.context, .{ .tab_id = tab.snapshot.tab_id, .request_id = perm.id, .allow = true, .persist = true });
    }
    if ((try w.button(c, if (guarded) w.childId(perm_allow_id, 0) else perm_allow_id, allow_r, .{ .variant = .primary, .disabled = guarded, .label = if (perm.is_media) tr(lang, "Allow once", "允许一次") else tr(lang, "Allow", "允许") })).clicked) {
        sink.emit(.{ .browser_permission_reply = .{ .tab_id = tab.snapshot.tab_id, .request_id = perm.id, .allow = true } });
    }
}

fn navigate(sink: Sink, tab: u64, url: []const u8) void {
    if (tab == 0) sink.emit(.{ .browser_command = .{ .tab_id = 0, .command = .open_link_new_tab, .url = url } }) else sink.emit(.{ .browser_navigate = .{ .tab_id = tab, .url = url } });
}

fn paintNewTabPage(c: *C, r: Rect, s: *State, tab: Record, sink: Sink) !void {
    const p = c.palette;
    const lang = s.language;
    const inner = r.inset(.all(16));
    const private = std.mem.eql(u8, tab.snapshot.context.kind, "private");
    const col_w = @min(440, inner.w);
    const cx = inner.x + (inner.w - col_w) / 2;
    const size: f32 = if (private) 56 else 46;
    const title_h: f32 = if (private) 30 else 0;
    var y = inner.y + @max(0, (inner.h - size - title_h - 16 - 40 - 16 - 65) / 2);
    const tile = rect(cx + (col_w - size) / 2, y, size, size);
    try c.border(tile, if (private) 28 else 14, if (private) ui.theme.withAlpha(p.accent, 0.13) else p.surface, if (private) ui.theme.withAlpha(p.accent, 0.32) else p.border_subtle, 1);
    try c.icon(if (private) .shield_check else .globe, tile.inset(.all(if (private) 15 else 12)), p.accent);
    y += size;
    if (private) try c.labelWeight(rect(cx, y + 8, col_w, 22), tr(lang, "Private browsing", "隐私浏览"), 17, w.numericWeight(620), p.text, true);
    y += title_h + 16;
    const search_box = rect(cx, y, col_w, 40);
    const search_rad = search_box.h * 0.5;
    try c.border(search_box, search_rad, p.surface, if (c.layout.focused == newtab_search_id) p.focus else p.border, 1);
    try c.icon(.search, rect(cx + 14, y + 12.5, 15, 15), p.text_subtle);
    const has_query = std.mem.trim(u8, s.newtab_search.text(), " \t\r\n").len != 0;
    const go = rect(search_box.right() - 34, y + 6, 28, 28);
    const input = search_box.inset(.{ .left = 30, .right = if (has_query) @as(f32, 38) else 12 });
    const search_res = try w.textInput(c, newtab_search_id, input, &s.newtab_search, .{
        .placeholder = tr(lang, "Search or enter web address", "搜索或输入网址"),
        .font = .{ .px = 13 },
        .borderless = true,
    });
    const clicked = has_query and try iconButton(c, id("newtab.submit"), go, .arrow_right, tr(lang, "Go", "前往"), true, false);
    if (search_res.submitted or clicked) {
        const url = try addressTarget(c.temp(), s.newtab_search.text());
        if (url.len > 0) {
            navigate(sink, tab.snapshot.tab_id, url);
            try s.newtab_search.setText("");
            c.requestFrame();
        }
    }
    y += 56;
    const shortcuts = [_]struct { label: []const u8, url: []const u8, icon: w.IconId }{
        .{ .label = ":3000", .url = "http://127.0.0.1:3000", .icon = .terminal },
        .{ .label = ":5173", .url = "http://127.0.0.1:5173", .icon = .code },
        .{ .label = ":8080", .url = "http://127.0.0.1:8080", .icon = .globe },
        .{ .label = "Google", .url = "https://www.google.com", .icon = .search },
        .{ .label = "GitHub", .url = "https://github.com", .icon = .git_branch },
    };
    const width = std.math.clamp((col_w - 24) / 5, 38, 66);
    var x = cx + (col_w - width * 5 - 24) / 2;
    for (shortcuts, 0..) |item, i| {
        const row = rect(x, y, width, 65);
        const hit = try c.control(w.childId(id("newtab.shortcut"), i), row, true);
        if (hit.hovered) try c.box(row, 8, ui.glass.glassHoverBg(p));
        const glyph = rect(x + (width - 32) / 2, y + 6, 32, 32);
        try c.border(glyph, 8, ui.glass.glassCardFill(p), ui.glass.glassCardBorder(p), 1);
        try c.icon(item.icon, glyph.inset(.all(8.5)), if (i < 3) p.accent else if (i == 4) p.text else p.icon_muted);
        try c.labelWeight(rect(x, y + 43, width, 16), item.label, 11, w.numericWeight(510), p.text, true);
        if (hit.clicked) navigate(sink, tab.snapshot.tab_id, item.url);
        x += width + 6;
    }
}

fn downloadsStrip(c: *C, bar: Rect, s: *State, tab: Record, downloads: []const shm.BrowserDownload, sink: Sink) !void {
    const p = c.palette;
    const lang = s.language;
    try c.box(bar, 0, ui.theme.withAlpha(p.toolbar, ui.theme.glassTint(0.54, p.glass_level)));
    try c.divider(rect(bar.x, bar.y, bar.w, 1 / c.scale));
    const all_w: f32 = if (bar.w >= 340) 76 else 0;
    const dismiss_r = rect(bar.right() - 28, bar.y + 6, 24, bar.h - 12);
    const all_r = rect(dismiss_r.x - all_w - 6, bar.y + 6, all_w, bar.h - 12);
    const avail_w = @max(0, (if (all_w > 0) all_r.x else dismiss_r.x) - bar.x - 10);
    const max_items = @min(downloads.len, 3);
    const chip_w = @min(220, @max(0, (avail_w - num(@max(1, max_items) - 1) * 6) / num(@max(1, max_items))));
    for (downloads[0..max_items], 0..) |dl, i| {
        if (chip_w < 70) break;
        const chip = rect(bar.x + 6 + num(i) * (chip_w + 6), bar.y + 4, chip_w, bar.h - 8);
        const hit = try c.control(w.childId(id("dl.chip"), i), chip, true);
        const active = library_ui.isDownloadActive(dl.state);
        const completed = library_ui.isDownloadCompleted(dl.state);
        try c.border(chip, 8, if (hit.hovered) p.surface_hover else ui.glass.glassCardFill(p), ui.glass.glassCardBorder(p), 1 / c.scale);
        const chip_icon: w.IconId = if (completed) .check_circle else if (active) .download else .ban;
        const chip_tint = if (completed) p.success else if (active) p.accent else p.text_subtle;
        try c.icon(chip_icon, rect(chip.x + 8, chip.y + (chip.h - 14) * 0.5, 14, 14), chip_tint);
        try c.labelWeight(rect(chip.x + 27, chip.y + 2, @max(0, chip.w - 34), 15), if (dl.name.len > 0) dl.name else dl.id, 11.5, .medium, p.text, false);
        var b1: [24]u8 = undefined;
        const sub = if (active and dl.total > 0) blk: {
            const pct: f64 = std.math.clamp(@as(f64, @floatFromInt(dl.bytes)) * 100.0 / @as(f64, @floatFromInt(dl.total)), 0, 100);
            break :blk try std.fmt.allocPrint(c.temp(), "{s} · {d:.0}%", .{ library_ui.formatBytes(&b1, dl.bytes), pct });
        } else if (dl.total > 0 or dl.bytes > 0)
            try std.fmt.allocPrint(c.temp(), "{s} · {s}", .{ library_ui.formatBytes(&b1, if (dl.total > 0) dl.total else dl.bytes), library_ui.downloadStatusLabel(lang, dl.state) })
        else
            library_ui.downloadStatusLabel(lang, dl.state);
        try c.labelStyled(rect(chip.x + 27, chip.y + 16, @max(0, chip.w - 34), 12), sub, .{ .px = 10, .color = p.text_muted, .tnum = true, .ellipsis = true });
        if (active) {
            const frac: f32 = if (dl.total > 0) @floatCast(std.math.clamp(@as(f64, @floatFromInt(dl.bytes)) / @as(f64, @floatFromInt(dl.total)), 0, 1)) else 0.25;
            try w.progressBar(c, rect(chip.x + 8, chip.bottom() - 3, @max(0, chip.w - 16), 2), frac, .accent);
        }
        if (hit.clicked) {
            const cmd: ws.BrowserCommandKind = if (completed) .open_download else .reveal_download;
            sink.emit(.{ .browser_command = .{ .tab_id = tab.snapshot.tab_id, .command = cmd, .extra = dl.id } });
        }
    }
    if (all_w > 0) {
        if ((try w.button(c, id("dl.strip.all"), all_r, .{ .variant = .subtle, .label = tr(lang, "Show all", "全部下载") })).clicked) {
            s.drawer = .downloads;
            s.library_offset = 0;
            c.requestFrame();
        }
    }
    if (try iconButton(c, id("dl.dismiss"), dismiss_r, .x, tr(lang, "Hide downloads bar", "隐藏下载栏"), true, false)) {
        s.dismissed_downloads_strip = true;
        c.requestFrame();
    }
}

fn parseCursorKind(name: []const u8) core.layout.CursorKind {
    if (std.mem.eql(u8, name, "pointer")) return .pointer;
    if (std.mem.eql(u8, name, "text")) return .text;
    if (std.mem.eql(u8, name, "crosshair")) return .crosshair;
    if (std.mem.eql(u8, name, "grab")) return .grab;
    if (std.mem.eql(u8, name, "grabbing")) return .grabbing;
    if (std.mem.eql(u8, name, "resize_column")) return .resize_horizontal;
    if (std.mem.eql(u8, name, "resize_row")) return .resize_vertical;
    if (std.mem.eql(u8, name, "not_allowed")) return .forbidden;
    return .default;
}

fn drawPage(c: *C, r: Rect, s: *State, tab: Record, sink: Sink) !void {
    const t = tab.snapshot;
    s.viewport = r;
    s.presented_tab = t.tab_id;
    s.texture = 0;
    s.uploaded_seq = null;
    if (r.isEmpty() or t.tab_id == 0) {
        if (!r.isEmpty()) try paintNewTabPage(c, r, s, tab, sink);
        s.last_size = null;
        return;
    }
    const size = Resize{ .tab_id = t.tab_id, .width = r.w, .height = r.h, .scale = c.scale };
    if (s.last_size == null or !std.meta.eql(s.last_size.?, size)) {
        s.last_size = size;
        sink.emit(.{ .browser_resize = size });
    }
    const old = c.layer.wheel;
    c.layer.wheel = page_id;
    defer c.layer.wheel = old;
    const entry = try s.cache(t.tab_id);
    const cursor: core.layout.CursorKind = if (entry.has_live_cursor) entry.live_cursor else parseCursorKind(t.cursor);
    try c.region(page_id, r, true, cursor);
    try c.box(r, 0, c.palette.canvas);
    if (s.revealing_tab == t.tab_id and t.agent_driven and isNewTabUrl(t.url)) {
        const center = r.y + r.h * 0.5;
        try c.icon(.globe, rect(r.x + r.w * 0.5 - 13, center - 29, 26, 26), c.palette.text_muted);
        try c.label(rect(r.x, center + 6, r.w, 22), tr(s.language, "Opening page…", "正在打开网页…"), 13, c.palette.text_muted, true);
        return;
    }
    if (isNewTabUrl(t.url)) {
        try paintNewTabPage(c, r, s, tab, sink);
        return;
    }
    if (c.layout.focused == page_id) {
        const cx = if (s.last_click) |pt| std.math.clamp(pt.x, r.x, r.right()) else r.x + @min(@as(f32, 24), r.w * 0.5);
        const cy = if (s.last_click) |pt| std.math.clamp(pt.y, r.y, r.bottom()) else r.y + @min(@as(f32, 24), r.h * 0.5);
        c.setImeCaret(page_id, c.pixels(rect(cx, cy, 2, 18)), .{ .multiline = true });
    }
    var painted_tex = false;
    if (c.renderer) |renderer| {
        if (entry.pending) |frame| {
            try entry.texture.update(renderer, frame.width, frame.height, entry.pixels.items);
            entry.uploaded_seq = frame.seq;
            entry.pending = null;
        }
        if (entry.texture.handle != 0) {
            s.texture = entry.texture.handle;
            s.uploaded_seq = entry.uploaded_seq;
            try c.scene.image(c.pixels(r), 0, s.texture, .{ 0, 0, 1, 1 }, s.uploaded_seq.?);
            painted_tex = true;
        }
    }
    if (t.load_error.len > 0) {
        if (painted_tex) {
            const err_bar = rect(r.x + 10, r.y + 8, @max(0, r.w - 20), 36);
            try c.border(err_bar, 9, c.palette.danger_surface, ui.theme.withAlpha(c.palette.danger, 0.45), 1);
            try c.icon(.alert_triangle, rect(err_bar.x + 10, err_bar.y + 10, 16, 16), c.palette.danger);
            try c.labelStyled(rect(err_bar.x + 32, err_bar.y, @max(0, err_bar.w - 110), err_bar.h), t.load_error, .{ .px = 12, .color = c.palette.text, .ellipsis = true });
            if ((try w.button(c, id("load_error.reload"), rect(err_bar.right() - 72, err_bar.y + 5, 66, 26), .{ .variant = .secondary, .label = tr(s.language, "Reload", "重试") })).clicked) {
                sink.emit(.{ .browser_reload = t.tab_id });
            }
        } else {
            try c.label(r, t.load_error, 14, c.palette.danger, true);
        }
    }
}

/// One row of the page menu (Go browserPageContextMenu menuAction).
pub const MenuRow = struct {
    label: []const u8,
    shortcut: []const u8 = "",
    icon: ?w.IconId = null,
    enabled: bool = true,
    separator_before: bool = false,
    act: union(enum) {
        /// browser.context_menu command (Go cmdItem).
        command: []const u8,
        /// Copy to the clipboard, then dismiss (Go copyItem).
        copy: []const u8,
        back,
        forward,
        reload,
        print,
        save_pdf,
    },
};

/// Bits of cef_context_menu_edit_state_flags_t (Go canUndo .. canSelectAll).
const edit_can_undo: u32 = 1 << 0;
const edit_can_redo: u32 = 1 << 1;
const edit_can_cut: u32 = 1 << 2;
const edit_can_copy: u32 = 1 << 3;
const edit_can_paste: u32 = 1 << 4;
const edit_can_select_all: u32 = 1 << 6;

/// True for a credential-free HTTP(S) URL with a host (Go policy.DestinationOrigin).
pub fn isWebDestination(raw: []const u8) bool {
    const u = std.mem.trim(u8, raw, " \t\r\n");
    const rest = if (std.ascii.startsWithIgnoreCase(u, "https://")) u[8..] else if (std.ascii.startsWithIgnoreCase(u, "http://")) u[7..] else return false;
    const end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    const host = rest[0..end];
    return host.len > 0 and std.mem.indexOfScalar(u8, host, '@') == null and std.mem.indexOfAny(u8, host, " \t\\") == null;
}

/// The page menu rows of an engine menu, in the Go order: link, image, edit
/// or copy, the page group when none of these applies, and Inspect element.
pub fn pageMenuRows(buf: []MenuRow, lang: ws.Language, cm: shm.BrowserContextMenu, t: shm.BrowserTab, cef: bool) []MenuRow {
    var n: usize = 0;
    var group_start = true;
    const Add = struct {
        fn row(b: []MenuRow, i: *usize, start: *bool, r: MenuRow) void {
            if (i.* >= b.len) return;
            var v = r;
            v.separator_before = start.* and i.* > 0;
            start.* = false;
            b[i.*] = v;
            i.* += 1;
        }
    };
    if (isWebDestination(cm.link)) {
        Add.row(buf, &n, &group_start, .{ .label = tr(lang, "Open link in new tab", "在新标签页打开链接"), .icon = .external_link, .act = .{ .command = "open_link" } });
        Add.row(buf, &n, &group_start, .{ .label = tr(lang, "Copy link", "复制链接"), .icon = .copy, .act = .{ .copy = cm.link } });
        Add.row(buf, &n, &group_start, .{ .label = tr(lang, "Save link as…", "链接另存为…"), .icon = .download, .act = .{ .command = "save_link" } });
        group_start = true;
    }
    if (isWebDestination(cm.image)) {
        Add.row(buf, &n, &group_start, .{ .label = tr(lang, "Open image in new tab", "在新标签页打开图片"), .icon = .image, .act = .{ .command = "open_image" } });
        Add.row(buf, &n, &group_start, .{ .label = tr(lang, "Copy image address", "复制图片地址"), .icon = .copy, .act = .{ .copy = cm.image } });
        Add.row(buf, &n, &group_start, .{ .label = tr(lang, "Save image as…", "图片另存为…"), .icon = .download, .act = .{ .command = "save_image" } });
        group_start = true;
    }
    if (cm.edit) {
        const flags = cm.edit_flags;
        const can = struct {
            fn f(fl: ?u32, bit: u32) bool {
                return if (fl) |v| v & bit != 0 else true;
            }
        }.f;
        Add.row(buf, &n, &group_start, .{ .label = tr(lang, "Undo", "撤销"), .icon = .undo_2, .shortcut = "Ctrl+Z", .enabled = can(flags, edit_can_undo), .act = .{ .command = "undo" } });
        Add.row(buf, &n, &group_start, .{ .label = tr(lang, "Redo", "重做"), .icon = .rotate_cw, .shortcut = "Ctrl+Shift+Z", .enabled = can(flags, edit_can_redo), .act = .{ .command = "redo" } });
        Add.row(buf, &n, &group_start, .{ .label = tr(lang, "Cut", "剪切"), .icon = .scissors, .shortcut = "Ctrl+X", .enabled = can(flags, edit_can_cut) and cm.text.len > 0, .act = .{ .command = "cut" } });
        Add.row(buf, &n, &group_start, .{ .label = tr(lang, "Copy", "复制"), .icon = .copy, .shortcut = "Ctrl+C", .enabled = can(flags, edit_can_copy) and cm.text.len > 0, .act = .{ .copy = cm.text } });
        Add.row(buf, &n, &group_start, .{ .label = tr(lang, "Paste", "粘贴"), .icon = .clipboard, .shortcut = "Ctrl+V", .enabled = can(flags, edit_can_paste), .act = .{ .command = "paste" } });
        Add.row(buf, &n, &group_start, .{ .label = tr(lang, "Select all", "全选"), .icon = .list_checks, .shortcut = "Ctrl+A", .enabled = can(flags, edit_can_select_all), .act = .{ .command = "selectAll" } });
        group_start = true;
    } else if (cm.text.len > 0) {
        Add.row(buf, &n, &group_start, .{ .label = tr(lang, "Copy", "复制"), .icon = .copy, .shortcut = "Ctrl+C", .act = .{ .copy = cm.text } });
        group_start = true;
    }
    if (n == 0) {
        Add.row(buf, &n, &group_start, .{ .label = tr(lang, "Back", "后退"), .icon = .arrow_left, .enabled = t.can_go_back, .act = .back });
        Add.row(buf, &n, &group_start, .{ .label = tr(lang, "Forward", "前进"), .icon = .arrow_right, .enabled = t.can_go_forward, .act = .forward });
        Add.row(buf, &n, &group_start, .{ .label = tr(lang, "Reload", "重新加载"), .icon = .refresh_cw, .shortcut = "Ctrl+R", .act = .reload });
        group_start = true;
        Add.row(buf, &n, &group_start, .{ .label = tr(lang, "Print page", "打印页面"), .icon = .printer, .shortcut = "Ctrl+P", .enabled = cef, .act = .print });
        Add.row(buf, &n, &group_start, .{ .label = tr(lang, "Save page as PDF", "将页面另存为 PDF"), .icon = .download, .act = .save_pdf });
        group_start = true;
    }
    Add.row(buf, &n, &group_start, .{ .label = tr(lang, "Inspect element", "检查元素"), .icon = .code, .act = .{ .command = "inspect" } });
    return buf[0..n];
}

fn copyText(c: *C, text: []const u8) void {
    if (c.clipboard) |cb| {
        cb.write(cb.context, text) catch {};
    } else if (c.window) |win| {
        win.clipboardWrite(text) catch {};
    }
}

/// Tells the engine once that the open page menu closed (Go
/// finishBrowserContextMenu): with the chosen command, or "dismiss".
fn finishPageMenu(s: *State, sink: Sink, action: []const u8) void {
    if (s.ctx_menu_engine_id == 0) return;
    sink.emit(.{ .browser_context_menu = .{ .tab_id = s.ctx_menu_tab, .menu_id = s.ctx_menu_engine_id, .action = action } });
    s.ctx_menu_engine_id = 0;
}

/// Dismisses the page menu, then runs a GUI action (Go navigate and print).
fn pageMenuThen(s: *State, sink: Sink, action: ws.WorkspaceAction) void {
    finishPageMenu(s, sink, "dismiss");
    sink.emit(action);
}

fn paintContextMenu(c: *C, s: *State, tab: Record, sink: Sink) !void {
    const t = tab.snapshot;
    // The menu of another tab, or a menu the engine closed, ends here.
    if (s.ctx_menu_tab != t.tab_id) {
        finishPageMenu(s, sink, "dismiss");
        s.ctx_menu_open = false;
    }
    const engine_menu: ?shm.BrowserContextMenu = if (tab.context_menu) |cm| (if (cm.id != 0) cm else null) else null;
    if (s.ctx_menu_engine_id != 0 and (engine_menu == null or engine_menu.?.id != s.ctx_menu_engine_id)) {
        s.ctx_menu_engine_id = 0;
        s.ctx_menu_open = false;
    }
    var opened_now = false;
    if (engine_menu) |cm| {
        const entry = try s.cache(t.tab_id);
        if (cm.id != entry.handled_ctx_menu_id) {
            finishPageMenu(s, sink, "dismiss");
            entry.handled_ctx_menu_id = cm.id;
            s.ctx_menu_engine_id = cm.id;
            s.ctx_menu_tab = t.tab_id;
            s.ctx_menu_anchor = rect(s.viewport.x + @as(f32, @floatFromInt(cm.x)), s.viewport.y + @as(f32, @floatFromInt(cm.y)), 1, 1);
            s.ctx_menu_open = true;
            opened_now = true;
        }
    }
    if (!s.ctx_menu_open and !w.popoverMounted(c, ctx_menu_id)) {
        finishPageMenu(s, sink, "dismiss");
        return;
    }
    const lang = s.language;
    if (s.ctx_menu_tab != t.tab_id) return;
    // Keep the same rows during dismissal, even after sending the reply.
    if (engine_menu) |cm| {
        var buf: [16]MenuRow = undefined;
        const rows = pageMenuRows(&buf, lang, cm, t, s.engine.cef);
        var items: [16]w.RichMenuItem = undefined;
        for (rows, 0..) |r, i| items[i] = .{ .label = r.label, .icon = r.icon, .shortcut = r.shortcut, .enabled = r.enabled, .separator_before = r.separator_before };
        const pick = try w.richContextMenu(c, ctx_menu_id, s.ctx_menu_anchor, items[0..rows.len], &s.ctx_menu_open, .{ .min_width = 236, .opened_this_frame = opened_now, .stagger_rows = false });
        if (pick.changed and pick.index < rows.len) switch (rows[pick.index].act) {
            .command => |cmd| finishPageMenu(s, sink, cmd),
            .copy => |text| {
                copyText(c, text);
                finishPageMenu(s, sink, "dismiss");
            },
            .back => pageMenuThen(s, sink, .{ .browser_back = t.tab_id }),
            .forward => pageMenuThen(s, sink, .{ .browser_forward = t.tab_id }),
            .reload => pageMenuThen(s, sink, .{ .browser_reload = t.tab_id }),
            .print => pageMenuThen(s, sink, .{ .browser_command = .{ .tab_id = t.tab_id, .command = .print } }),
            .save_pdf => pageMenuThen(s, sink, .{ .browser_command = .{ .tab_id = t.tab_id, .command = .save_pdf } }),
        };
        if (!s.ctx_menu_open) finishPageMenu(s, sink, "dismiss");
        return;
    }
    // Only engines without page menu support use the local menu.
    if (s.engine.cef) return;
    const base_items = [_]w.RichMenuItem{
        .{ .label = tr(lang, "Back", "后退"), .icon = .arrow_left, .enabled = t.can_go_back },
        .{ .label = tr(lang, "Forward", "前进"), .icon = .arrow_right, .enabled = t.can_go_forward },
        .{ .label = tr(lang, "Reload", "重新加载"), .icon = .refresh_cw },
        .{ .label = tr(lang, "Copy URL", "复制网址"), .icon = .copy, .separator_before = true },
        .{ .label = tr(lang, "Open Externally", "外部打开"), .icon = .external_link },
        .{ .label = tr(lang, "Inspect / DevTools", "检查元素 / 开发者工具"), .icon = .code, .separator_before = true },
    };
    const pick = try w.richContextMenu(c, ctx_menu_id, s.ctx_menu_anchor, &base_items, &s.ctx_menu_open, .{ .min_width = 210 });
    if (pick.changed) {
        switch (pick.index) {
            0 => sink.emit(.{ .browser_back = t.tab_id }),
            1 => sink.emit(.{ .browser_forward = t.tab_id }),
            2 => sink.emit(.{ .browser_reload = t.tab_id }),
            3 => copyText(c, t.url),
            4 => sink.emit(.{ .browser_command = .{ .tab_id = t.tab_id, .command = .open_external, .url = t.url } }),
            5 => sink.emit(.{ .browser_command = .{ .tab_id = t.tab_id, .command = .devtools } }),
            else => {},
        }
    }
}

pub fn paint(c: *C, r: Rect, s: *State, sink: Sink) !void {
    return paintDocked(c, r, s, sink, &.{}, &.{});
}

pub fn paintDocked(c: *C, r: Rect, s: *State, sink: Sink, runs: []const protocol.Run, threads: []const protocol.Thread) !void {
    if (r.isEmpty()) return;
    const page = try paintBrowser(c, r, s, sink);
    const tab = s.active();
    if (tab.handoff != null or tab.agent_control != null) {
        // Keep browser effects below workspace tabs and inside the pane's
        // edge. The page content and its hit regions keep their full size.
        const frame = Handoff.innerFrame(r);
        try c.scene.pushClip(c.pixels(frame), 9 * c.scale);
        defer c.scene.popClip() catch unreachable;
        try s.handoff.paint(c, frame, page, s.language, tab, runs, threads, sink);
    } else s.handoff.reset();
    try paintContextMenu(c, s, tab, sink);
}

fn paintBrowser(c: *C, r: Rect, s: *State, sink: Sink) !Rect {
    try routeEvents(c, s, sink);
    s.renderer = c.renderer;
    s.prune();
    _ = s.active();
    if (s.reader) |reader| _ = try s.consume(reader, sink);
    const previous_clip = c.layer.clip;
    c.layer.clip = previous_clip.intersect(r);
    defer c.layer.clip = previous_clip;
    try c.scene.pushClip(c.pixels(r), 0);
    defer c.scene.popClip() catch unreachable;
    try c.box(r, 0, c.palette.canvas);
    const tab = s.active();
    const h: f32 = if (r.w < 380) 74 else 42;
    try toolbar(c, rect(r.x, r.y, r.w, h), s, tab, sink);
    var top = r.y + h;
    if (tab.pending_dialog) |dlg| {
        try dialogBar(c, rect(r.x, top, r.w, 64), s, tab, dlg, sink);
        top += 64;
    } else s.dialog_guard.key = null;
    if (tab.pending_permission) |perm| {
        const permission_h: f32 = if (r.w < 560) 64 else 40;
        try permissionBar(c, rect(r.x, top, r.w, permission_h), s, tab, perm, sink);
        top += permission_h;
    } else s.permission_guard.key = null;
    if (tab.file_picker) |fp| if (fp.id != 0 and fp.id != s.answered_picker_id) {
        const picker_h: f32 = if (r.w < 420) 64 else 40;
        try filePickerBar(c, rect(r.x, top, r.w, picker_h), s, tab, fp, sink);
        top += picker_h;
    };
    if (s.zoom_open) {
        try zoomBar(c, rect(r.x, top, r.w, 32), s, tab, sink);
        top += 32;
    }
    const downloads = if (s.downloads.len > 0) s.downloads else tab.downloads orelse &.{};
    const show_dl_bar = downloads.len > 0 and !s.dismissed_downloads_strip and s.drawer == null;
    const dl_h: f32 = if (show_dl_bar) 40 else 0;
    const page = rect(r.x, top, r.w, @max(0, r.bottom() - top - dl_h));
    if (s.drawer != null or engineNeedsBanner(s)) {
        s.viewport = .{};
        s.presented_tab = 0;
        s.pointer_inside = false;
        if (s.drawer != null) try library_ui.paintLibrary(c, page, s, tab, sink) else try engineBanner(c, page, s, sink);
    } else {
        try drawPage(c, page, s, tab, sink);
        if (s.find_open) {
            const fw = @min(365, @max(0, page.w - 12));
            try findBar(c, rect(page.right() - 8 - fw, page.y, fw, 46), s, tab, sink);
        }
    }
    if (show_dl_bar) try downloadsStrip(c, rect(r.x, r.bottom() - dl_h, r.w, dl_h), s, tab, downloads, sink);
    return page;
}

const MenuTest = struct {
    state: *State,
    runs: []const protocol.Run = &.{},
    returned: ?protocol.BrowserReturnControl = null,
    taken: ?protocol.BrowserTakeControl = null,
    stopped: ?protocol.BrowserStopTask = null,
    cancelled: ?[]const u8 = null,
    down: usize = 0,
    up: usize = 0,
    replies: usize = 0,
    hard_reloads: usize = 0,
    reloads: usize = 0,
    closes: usize = 0,
    new_tabs: usize = 0,
    raw_keys: usize = 0,
    last_tab: u64 = 0,
    reply: ?ws.BrowserContextMenuReply = null,

    fn dispatch(ctx: ?*anyopaque, action: ws.WorkspaceAction) void {
        const self: *MenuTest = @ptrCast(@alignCast(ctx.?));
        switch (action) {
            .browser_return_control => |v| self.returned = v,
            .browser_take_control => |v| self.taken = v,
            .browser_stop_task => |v| self.stopped = v,
            .cancel_run => |v| self.cancelled = v,
            .browser_pointer => |ev| if (ev.button == .right) {
                self.down += @intFromBool(ev.kind == .down);
                self.up += @intFromBool(ev.kind == .up);
            },
            .browser_reload_ignore_cache => |tab| {
                self.hard_reloads += 1;
                self.last_tab = tab;
            },
            .browser_reload => |tab| {
                self.reloads += 1;
                self.last_tab = tab;
            },
            .browser_close_tab => |tab| {
                self.closes += 1;
                self.last_tab = tab;
            },
            .browser_new_tab => self.new_tabs += 1,
            .browser_key => |key| if (key.kind == .down or key.kind == .up) {
                self.raw_keys += 1;
            },
            .browser_context_menu => |reply| {
                self.reply = reply;
                self.replies += 1;
            },
            else => {},
        }
    }

    fn sink(self: *MenuTest) Sink {
        return .{ .context = self, .dispatch = dispatch };
    }

    fn draw(c: *C, r: Rect) !void {
        const self: *MenuTest = @ptrCast(@alignCast(c.user_data.?));
        try paintDocked(c, r, self.state, self.sink(), self.runs, &.{});
    }

    fn send(self: *MenuTest, c: *C, ev: ui.platform.Event) !void {
        if (!self.state.forwardNative(c, ev, self.sink())) try c.platformEvent(ev);
    }
};

test "native handoff guards stale clicks and stops the browser without cancelling the run" {
    const t = std.testing;
    const tester = try ui.tester.Tester.init(t.allocator, 490, 640, false);
    defer tester.deinit();
    tester.ctx.scheduler.reduce_motion = true;
    var state = try State.init(t.allocator);
    defer state.deinit();
    var tabs = [_]Record{.{
        .thread_id = "thread",
        .snapshot = .{ .tab_id = 7, .url = "https://example.org/" },
        .handoff = .{ .id = "first", .tab_id = 7, .run_id = "owner", .reason = "Please choose a file." },
    }};
    state.tabs = &tabs;
    state.engine.cef = true;
    var runs = [_]protocol.Run{
        .{ .ID = "other", .ThreadID = "thread", .State = "running" },
        .{ .ID = "owner", .ThreadID = "thread", .State = "running" },
    };
    var host = MenuTest{ .state = &state, .runs = &runs };
    tester.setView(MenuTest.draw, &host);
    try tester.frame();
    const page = state.viewport;
    try t.expectEqual(page_id, tester.hitIdAt(246, 320).?);
    try t.expectEqual(page_id, tester.hitIdAt(8, 320).?);
    try t.expect(tester.hitIdAt(298, 570).? != page_id);
    try tester.click(298, 570);
    try tester.advance(16);
    try t.expect(host.returned == null);

    // Moving to a new document between pointer-down and pointer-up
    // invalidates the old action even if the dock stayed in place.
    try tester.advance(510);
    try tester.mouseDown(298, 570);
    tabs[0].snapshot.document += 1;
    try tester.advance(16);
    try tester.mouseUp(298, 570);
    try tester.advance(16);
    try t.expect(host.returned == null);
    try tester.advance(510);
    try tester.click(298, 570);
    try tester.advance(16);
    try t.expectEqualStrings("first", host.returned.?.handoff_id);
    try t.expectEqual(7, host.returned.?.tab_id);
    try t.expect(state.handoff.human);
    tabs[0].handoff = null;
    tabs[0].agent_control = .{ .id = "first", .run_id = "owner", .tab_id = 7 };
    try tester.advance(16);
    try t.expect(!state.handoff.human);
    try t.expectEqual(page, state.viewport);
    try tester.click(298, 570);
    try tester.advance(16);
    try t.expect(host.taken == null);
    try tester.advance(510);
    try tester.click(298, 570);
    try tester.advance(16);
    try t.expectEqualStrings("first", host.taken.?.handoff_id);

    tabs[0].agent_control = null;
    tabs[0].handoff = .{ .id = "second", .run_id = "owner", .tab_id = 7, .reason = "", .taken_over = true };
    try tester.advance(16);
    try tester.advance(510);
    try tester.click(395, 570);
    try tester.advance(16);
    try t.expect(host.cancelled == null);
    try t.expectEqualStrings("second", host.stopped.?.handoff_id);
    try t.expectEqualStrings("thread", host.stopped.?.thread_id);
    try t.expectEqual(7, host.stopped.?.tab_id);
    try t.expectEqualStrings("first", host.returned.?.handoff_id);
    tabs[0].handoff = null;
    try tester.advance(16);
    try t.expect(state.handoff.key == null and host.cancelled == null);
    try t.expectEqual(page_id, tester.hitIdAt(395, 570).?);

    // A receipt from an ended task must not re-open its controls.
    runs[1].State = "cancelled";
    tabs[0].agent_control = .{ .id = "second", .run_id = "owner", .tab_id = 7 };
    try tester.advance(16);
    try t.expect(state.handoff.key == null);
    try t.expectEqual(page_id, tester.hitIdAt(298, 570).?);
    try t.expectEqual(page, state.viewport);
}

test "browser right release after the CEF menu opens cannot synthesize a second click" {
    const t = std.testing;
    const tester = try ui.tester.Tester.init(t.allocator, 750, 520, false);
    defer tester.deinit();
    var state = try State.init(t.allocator);
    defer state.deinit();
    var tabs = [_]Record{.{ .snapshot = .{ .tab_id = 1, .url = "https://example.org/" } }};
    state.tabs = &tabs;
    state.engine.cef = true;
    var host = MenuTest{ .state = &state };
    tester.setView(MenuTest.draw, &host);
    try tester.frame();
    const right = ui.platform.Pointer{ .button = .right, .at = .{ .x = 135, .y = 142 } };
    try host.send(tester.ctx, .{ .pointer_down = right });
    try t.expectEqual(1, host.down);
    tabs[0].context_menu = .{ .id = 1, .x = 135, .y = 100 };
    try tester.advance(16);
    try tester.advance(60);
    try t.expect(state.ctx_menu_open and tester.ctx.layout.focus_trap != null);
    try host.send(tester.ctx, .{ .pointer_up = right });
    try tester.advance(16);
    try t.expectEqual(1, host.down);
    try t.expectEqual(1, host.up);
    try t.expectEqual(0, state.captured_buttons);
    try t.expectEqual(0, host.replies);
    try t.expect(state.ctx_menu_open);
}

test "widget context clicks wait for CEF and dismiss once, including equal menu ids on two tabs" {
    const t = std.testing;
    const tester = try ui.tester.Tester.init(t.allocator, 750, 520, false);
    defer tester.deinit();
    var state = try State.init(t.allocator);
    defer state.deinit();
    var tabs = [_]Record{
        .{ .snapshot = .{ .tab_id = 1, .url = "https://example.org/" } },
        .{ .snapshot = .{ .tab_id = 2, .url = "https://example.org/other" } },
    };
    state.tabs = &tabs;
    state.engine.cef = true;
    var host = MenuTest{ .state = &state };
    tester.setView(MenuTest.draw, &host);
    try tester.frame();
    try tester.ctx.feed(.{ .context = .{ .x = 140, .y = 142 } });
    try tester.advance(16);
    try t.expectEqual(1, host.down);
    try t.expectEqual(1, host.up);
    try t.expect(!state.ctx_menu_open and tester.ctx.layout.focus_trap == null);
    tabs[0].context_menu = .{ .id = 5, .x = 140, .y = 100, .link = "https://example.org/target" };
    try tester.advance(60);
    try tester.advance(300);
    try t.expect(state.ctx_menu_open);
    try t.expectEqual(1, tester.ctx.root.children.items.len);
    try tester.keyDown(.escape, .{});
    try tester.advance(16);
    try t.expectEqual(1, host.replies);
    try t.expectEqualStrings("dismiss", host.reply.?.action);
    try tester.advance(150);
    try tester.advance(200);
    try t.expect(!state.ctx_menu_open and tester.ctx.layout.focus_trap == null);
    try t.expectEqual(1, host.replies);
    tabs[1].context_menu = .{ .id = 5, .x = 90, .y = 45 };
    state.active_tab = 2;
    try tester.advance(16);
    try t.expect(state.ctx_menu_open and state.ctx_menu_tab == 2);
    state.active_tab = 1;
    try tester.advance(16);
    try t.expectEqual(2, host.replies);
    try t.expectEqual(2, host.reply.?.tab_id);
    try t.expect(!state.ctx_menu_open);
}

fn testKey(code: u32, mods: w.Mods) ui.platform.Key {
    return .{ .code = code, .scan = 0, .extended = false, .repeated = false, .ctrl = mods.ctrl, .alt = mods.alt, .super = mods.super, .shift = mods.shift };
}

test "browser focus routes reload and tab shortcuts once and leaves unrelated keys alone" {
    const t = std.testing;
    const tester = try ui.tester.Tester.init(t.allocator, 750, 520, false);
    defer tester.deinit();
    var state = try State.init(t.allocator);
    defer state.deinit();
    state.tabs = &.{.{ .snapshot = .{ .tab_id = 7, .url = "https://example.org/" } }};
    var host = MenuTest{ .state = &state };
    tester.setView(MenuTest.draw, &host);
    try tester.frame();
    try tester.click(150, 168);
    try tester.advance(16);
    const c = tester.ctx;
    try t.expectEqual(page_id, c.layout.focused.?);
    const reload = testKey('R', .{ .ctrl = true });
    try host.send(c, .{ .key_down = reload });
    try host.send(c, .{ .key_up = reload });
    try tester.advance(16);
    try t.expectEqual(1, host.reloads);
    try t.expectEqual(7, host.last_tab);
    try t.expectEqual(0, host.raw_keys);
    try host.send(c, .{ .key_down = testKey('R', .{ .ctrl = true, .shift = true }) });
    try tester.advance(16);
    try t.expectEqual(1, host.hard_reloads);
    try host.send(c, .{ .key_down = testKey(116, .{}) });
    try host.send(c, .{ .key_down = testKey('R', .{}) });
    try host.send(c, .{ .key_up = testKey('R', .{}) });
    try tester.advance(16);
    try t.expectEqual(2, host.reloads);
    try t.expectEqual(2, host.raw_keys);
    try host.send(c, .{ .key_down = testKey('L', .{ .ctrl = true }) });
    try tester.advance(16);
    try t.expectEqual(address_id, c.layout.focused.?);
    try t.expect(state.address.hasSelection());
    const primary = w.Mods{ .ctrl = @import("builtin").os.tag != .macos, .super = @import("builtin").os.tag == .macos };
    try host.send(c, .{ .key_down = testKey('R', primary) });
    try host.send(c, .{ .key_down = testKey('F', primary) });
    try tester.advance(16);
    try t.expectEqual(3, host.reloads);
    try t.expectEqual(find_id, c.layout.focused.?);
    try host.send(c, .{ .key_down = reload });
    try host.send(c, .{ .key_down = testKey('W', primary) });
    try tester.advance(16);
    try t.expectEqual(4, host.reloads);
    try t.expectEqual(1, host.closes);
    c.layout.focused = id("unrelated.input");
    try host.send(c, .{ .key_down = reload });
    try host.send(c, .{ .key_down = testKey('T', primary) });
    try tester.advance(16);
    try t.expectEqual(4, host.reloads);
    try t.expectEqual(0, host.new_tabs);
}

test "the new-tab search box supports shortcuts before the engine creates a tab" {
    const t = std.testing;
    const tester = try ui.tester.Tester.init(t.allocator, 750, 520, false);
    defer tester.deinit();
    var state = try State.init(t.allocator);
    defer state.deinit();
    var host = MenuTest{ .state = &state };
    tester.setView(MenuTest.draw, &host);
    try tester.frame();
    const c = tester.ctx;
    try t.expect(c.layout.setFocus(newtab_search_id));
    try host.send(c, .{ .key_down = testKey('L', .{ .ctrl = true }) });
    try tester.advance(16);
    try t.expectEqual(address_id, c.layout.focused.?);
    try host.send(c, .{ .key_down = testKey('T', .{ .ctrl = true }) });
    try tester.advance(16);
    try t.expectEqual(1, host.new_tabs);
}

test "browser reconnect accepts reused frame IDs and forgets held input" {
    const t = std.testing;
    var state = try State.init(t.allocator);
    defer state.deinit();
    const item = try state.cache(7);
    item.pool = 1;
    item.last_pixels_seq = 87;
    item.pending = .{ .seq = 87, .width = 1, .height = 1 };
    state.captured_buttons = 1;
    state.composing = true;
    state.detachSurface();
    try t.expect(item.pool == null and item.last_pixels_seq == null and item.pending == null);
    try t.expect(state.captured_buttons == 0 and !state.composing);
    state.engine.status = "ready";
    state.surface_unavailable = true;
    try t.expect(engineNeedsBanner(&state));
}

test "browser trim keeps pending pixels and the current texture across tab changes" {
    const t = std.testing;
    var state = try State.init(t.allocator);
    defer state.deinit();
    state.active_tab = 1;
    state.viewport_visible = true;
    state.texture = 11;
    for (1..5) |id_value| {
        const item = try state.cache(id_value);
        try item.pixels.appendSlice(state.a, &.{ 1, 2, 3, 255 });
        item.texture.handle = 10 + id_value;
        item.uploaded_seq = 1;
        if (id_value > 2) item.pending = .{ .seq = 2, .width = 1, .height = 1 };
    }
    (try state.cache(4)).texture.handle = 0;
    state.trimFrames(false);
    try t.expectEqual(4, (try state.cache(1)).pixels.items.len);
    try t.expectEqual(0, (try state.cache(2)).pixels.capacity);
    try t.expectEqual(12, (try state.cache(2)).texture.handle);
    try t.expectEqual(0, (try state.cache(3)).texture.handle);
    try t.expectEqual(null, (try state.cache(3)).uploaded_seq);
    state.trimFrames(true);
    try t.expectEqual(0, (try state.cache(1)).pixels.capacity);
    try t.expectEqual(11, (try state.cache(1)).texture.handle);
    for (3..5) |id_value| {
        const item = try state.cache(id_value);
        try t.expectEqual(2, item.pending.?.seq);
        try t.expectEqualSlices(u8, &.{ 1, 2, 3, 255 }, item.pixels.items);
    }
}

test "browser switching and hard reload stay within the visible tab list" {
    const t = std.testing;
    const tester = try ui.tester.Tester.init(t.allocator, 750, 520, false);
    defer tester.deinit();
    var state = try State.init(t.allocator);
    defer state.deinit();
    state.tabs = &.{
        .{ .snapshot = .{ .tab_id = 7, .url = "https://a.example" } },
        .{ .snapshot = .{ .tab_id = 13, .url = "https://b.example" } },
    };
    var host = MenuTest{ .state = &state };
    tester.setView(MenuTest.draw, &host);
    try tester.frame();
    const c = tester.ctx;
    try t.expect(c.layout.setFocus(page_id));
    try host.send(c, .{ .key_down = testKey(9, .{ .ctrl = true }) });
    try host.send(c, .{ .key_down = testKey(116, .{ .ctrl = true }) });
    try tester.advance(16);
    try t.expectEqual(13, state.active_tab);
    try t.expectEqual(13, host.last_tab);
    try t.expectEqual(1, host.hard_reloads);
    try host.send(c, .{ .key_down = testKey(9, .{ .ctrl = true, .shift = true }) });
    try tester.advance(16);
    try t.expectEqual(7, state.active_tab);
    try t.expectEqual(0, host.raw_keys);
}

test "browser library popovers, shortcuts, confirmation, download id actions, and 0 FPS settle" {
    _ = library_ui;
    const t = std.testing;
    const LibHost = struct {
        state: *State,
        last_cmd: ?ws.BrowserCommand = null,
        cmd_count: usize = 0,
        bookmark_toggles: usize = 0,
        fn dispatch(ctx: ?*anyopaque, act: ws.WorkspaceAction) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            switch (act) {
                .browser_command => |cmd| {
                    self.last_cmd = cmd;
                    self.cmd_count += 1;
                },
                .browser_bookmark => self.bookmark_toggles += 1,
                else => {},
            }
        }
        fn sink(self: *@This()) Sink {
            return .{ .context = self, .dispatch = dispatch };
        }
        fn draw(c: *C, r: Rect) !void {
            const self: *@This() = @ptrCast(@alignCast(c.user_data.?));
            try paintDocked(c, r, self.state, self.sink(), &.{}, &.{});
        }
        fn regionOf(c: *C, target: u64) ?Rect {
            for (c.layout.regions.items) |reg| if (reg.id == target) return reg.rect;
            return null;
        }
    };

    const tester = try ui.tester.Tester.init(t.allocator, 960, 680, false);
    defer tester.deinit();
    var state = try State.init(t.allocator);
    defer state.deinit();
    state.language = .zh_CN;
    state.now_unix = 1798362000;
    state.tabs = &.{.{ .snapshot = .{ .tab_id = 11, .url = "https://github.com/akivili", .title = "Akivili Repo" } }};
    state.history = &.{
        .{ .url = "https://github.com/akivili", .title = "Akivili Repo", .visited_at = "2026-12-27T08:40:00Z", .visits = 3 },
        .{ .url = "http://127.0.0.1:49329/", .title = "Kephal Local", .visited_at = "2026-12-26T18:10:00Z", .visits = 1 },
    };
    state.downloads = &.{
        .{ .id = "dl-42", .name = "Kephal-Setup.exe", .bytes = 12 * 1024 * 1024, .total = 48 * 1024 * 1024, .state = "in_progress", .source_url = "https://github.com/releases/Kephal-Setup.exe" },
        .{ .id = "dl-99", .name = "report.pdf", .bytes = 2 * 1024 * 1024, .total = 2 * 1024 * 1024, .state = "completed", .path = "C:/Users/demo/Downloads/report.pdf", .source_url = "https://example.org/report.pdf" },
    };

    var host = LibHost{ .state = &state };
    tester.setView(LibHost.draw, &host);
    try tester.frame();
    for (0..30) |_| try tester.advance(16);
    try t.expectEqual(@as(u32, 0), tester.ctx.animationRate());

    // 1. Clicking Downloads icon opens Downloads popover WITHOUT hiding the webpage viewport.
    const dl_btn = LibHost.regionOf(tester.ctx, downloads_btn_id) orelse return error.MissingDownloadsBtn;
    try tester.click(dl_btn.x + dl_btn.w * 0.5, dl_btn.y + dl_btn.h * 0.5);
    try tester.advance(16);
    for (0..25) |_| try tester.advance(16);
    try t.expect(state.downloads_popover_open);
    try t.expect(state.drawer == null);
    try t.expect(!state.viewport.isEmpty());

    // Clicking "Show all" inside Downloads popover opens full Downloads Manager and closes popover.
    const all_btn = LibHost.regionOf(tester.ctx, library_ui.dl_pop_open_all_id) orelse return error.MissingShowAll;
    try tester.click(all_btn.x + all_btn.w * 0.5, all_btn.y + all_btn.h * 0.5);
    try tester.advance(16);
    for (0..30) |_| try tester.advance(16);
    try t.expect(!state.downloads_popover_open);
    try t.expectEqual(@as(?Drawer, .downloads), state.drawer);

    // 2. Clicking Cancel on active download emits .cancel_download with dl.id ("dl-42").
    const dl0_cancel = LibHost.regionOf(tester.ctx, w.childId(w.childId(std.hash.Wyhash.hash(0, "workspace.browser.lib.dl.card"), 0), 1)) orelse return error.MissingCancelBtn;
    try tester.click(dl0_cancel.x + dl0_cancel.w * 0.5, dl0_cancel.y + dl0_cancel.h * 0.5);
    try tester.advance(16);
    try t.expectEqual(ws.BrowserCommandKind.cancel_download, host.last_cmd.?.command);
    try t.expectEqualStrings("dl-42", host.last_cmd.?.extra);

    // Clicking Open on completed download emits .open_download with dl.id ("dl-99").
    const dl1_open = LibHost.regionOf(tester.ctx, w.childId(w.childId(std.hash.Wyhash.hash(0, "workspace.browser.lib.dl.card"), 1), 3)) orelse return error.MissingOpenBtn;
    try tester.click(dl1_open.x + dl1_open.w * 0.5, dl1_open.y + dl1_open.h * 0.5);
    try tester.advance(16);
    try t.expectEqual(ws.BrowserCommandKind.open_download, host.last_cmd.?.command);
    try t.expectEqualStrings("dl-99", host.last_cmd.?.extra);

    // 3. Switch to History via left rail and verify Clear History requires explicit confirmation.
    const hist_nav = LibHost.regionOf(tester.ctx, w.childId(std.hash.Wyhash.hash(0, "workspace.browser.lib.nav.item"), 1)) orelse return error.MissingHistNav;
    try tester.click(hist_nav.x + hist_nav.w * 0.5, hist_nav.y + hist_nav.h * 0.5);
    try tester.advance(16);
    try t.expectEqual(@as(?Drawer, .history), state.drawer);

    const before_clear_cmds = host.cmd_count;
    const clear_trig = LibHost.regionOf(tester.ctx, library_ui.clear_history_trigger_id) orelse return error.MissingClearTrigger;
    try tester.click(clear_trig.x + clear_trig.w * 0.5, clear_trig.y + clear_trig.h * 0.5);
    try tester.advance(16);
    try t.expect(state.clear_history_confirm);
    try t.expectEqual(before_clear_cmds, host.cmd_count);

    const clear_ok = LibHost.regionOf(tester.ctx, library_ui.clear_history_confirm_id) orelse return error.MissingClearConfirm;
    try tester.click(clear_ok.x + clear_ok.w * 0.5, clear_ok.y + clear_ok.h * 0.5);
    try tester.advance(16);
    try t.expect(!state.clear_history_confirm);
    try t.expectEqual(ws.BrowserCommandKind.clear_history, host.last_cmd.?.command);

    // 4. Esc closes Library back to webpage and settles to 0 FPS.
    try tester.keyDown(.escape, .{});
    try tester.advance(16);
    try t.expect(state.drawer == null);

    // 5. Clicking toolbar star bookmarks current page and opens editable Bookmark popover.
    const star_btn = LibHost.regionOf(tester.ctx, bookmark_btn_id) orelse return error.MissingStarBtn;
    try tester.click(star_btn.x + star_btn.w * 0.5, star_btn.y + star_btn.h * 0.5);
    try tester.advance(16);
    for (0..25) |_| try tester.advance(16);
    try t.expectEqual(@as(usize, 1), host.bookmark_toggles);
    try t.expect(state.bookmark_popover_open);
    try t.expect(state.bookmark_newly_added);
    try t.expectEqualStrings("Akivili Repo", state.bookmark_title.text());

    const rm_btn = LibHost.regionOf(tester.ctx, library_ui.bookmark_remove_id) orelse return error.MissingBmRemove;
    try tester.click(rm_btn.x + rm_btn.w * 0.5, rm_btn.y + rm_btn.h * 0.5);
    try tester.advance(16);
    try t.expectEqual(ws.BrowserCommandKind.delete_bookmark, host.last_cmd.?.command);
    try t.expect(!state.bookmark_popover_open);

    for (0..80) |_| try tester.advance(16);
    try t.expectEqual(@as(u32, 0), tester.ctx.animationRate());
}
