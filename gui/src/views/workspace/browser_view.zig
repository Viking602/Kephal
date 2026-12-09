//! Browser chrome borrows daemon tab/library snapshots. The UI owner consumes
//! each sidecar publication before acknowledging its slot. Vulkan textures live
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
const R = ui.vk_renderer.Renderer;
const Editor = core.editor_core.EditorCore;
const shm = rich.browser_shm;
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
};
pub const Wheel = struct { tab_id: u64, x: f32, y: f32, dx: f32 = 0, dy: f32, precise: bool = false };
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
pub const engine_action_id = id("engine action");
pub const newtab_search_id = id("newtab search");
pub const dialog_input_id = id("dialog input");
pub const dialog_ok_id = id("dialog ok");
pub const dialog_cancel_id = id("dialog cancel");
pub const perm_allow_id = id("perm allow");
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
    texture: Texture = .{},
    uploaded_seq: ?u64 = null,
    pool: ?u64 = null,
    pending: ?struct { seq: u64, width: u32, height: u32 } = null,
    pixels: std.ArrayList(u8) = .empty,
    favicon: Texture = .{},
    favicon_hash: ?u64 = null,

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
    tabs: []const Record = &.{},
    bookmarks: []const shm.BrowserBookmark = &.{},
    history: []const shm.BrowserHistoryEntry = &.{},
    downloads: []const shm.BrowserDownload = &.{},
    active_tab: u64 = 0,
    /// Optional selected reader borrowed from the sidecar connection. Alternatively
    /// pass individual notices to publish() without storing a reader here.
    reader: ?*shm.Reader = null,
    viewport: Rect = .{},
    texture: u64 = 0,
    uploaded_seq: ?u64 = null,
    address: Editor,
    find: Editor,
    newtab_search: Editor,
    dialog_input: Editor,
    synced_dialog_id: u64 = 0,
    find_open: bool = false,
    drawer: ?Drawer = null,
    site_info_open: bool = false,
    more_menu_open: bool = false,
    ctx_menu_open: bool = false,
    ctx_menu_anchor: Rect = .{},
    ctx_menu_link: []const u8 = "",
    handled_ctx_menu_id: u64 = 0,
    dismissed_downloads_strip: bool = false,
    caches: std.ArrayList(TabCache) = .empty,
    scratch: std.ArrayList(u8) = .empty,
    renderer: ?*R = null,
    synced_tab: ?u64 = null,
    synced_url: u64 = 0,
    presented_tab: u64 = 0,
    last_size: ?Resize = null,
    focus_find: bool = false,
    pointer_inside: bool = false,
    captured_buttons: u8 = 0,
    composing: bool = false,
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
        return .{
            .a = a,
            .address = address,
            .find = find,
            .newtab_search = newtab_search,
            .dialog_input = try Editor.init(a, .{ .multiline = false }),
        };
    }

    pub fn deinit(self: *State) void {
        for (self.caches.items) |*entry| entry.deinit(self.a, self.renderer);
        self.caches.deinit(self.a);
        self.scratch.deinit(self.a);
        self.address.deinit();
        self.find.deinit();
        self.newtab_search.deinit();
        self.dialog_input.deinit();
        self.* = undefined;
    }

    fn record(self: *const State, tab_id: u64) ?Record {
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
        const latest = if (entry.pending) |p| p.seq else entry.uploaded_seq;
        if (entry.pool == reader.pool) {
            if (latest) |seq| if (selected.seq <= seq) return false;
        }
        const frame = (try reader.tryReadFrame(self.a, &self.scratch)) orelse return false;
        std.mem.swap(std.ArrayList(u8), &entry.pixels, &self.scratch);
        entry.pool = reader.pool;
        entry.pending = .{ .seq = frame.seq, .width = frame.width, .height = frame.height };
        return true;
    }

    /// Call on the UI owner for each publication, before the producer reuses the
    /// slot. The retained RGBA copy and GPU texture outlive the reader.
    pub fn publish(self: *State, c: *C, reader: *shm.Reader, notice: shm.EngineMsg, sink: Sink) !void {
        reader.selectFrame(notice) catch |err| {
            if (std.mem.eql(u8, notice.type, "shm_frame")) sink.emit(.{ .browser_frame_read = notice.frameRead() });
            return err;
        };
        if (try self.consume(reader, sink)) {
            if (self.active_tab == reader.tab_id) c.requestFrame();
        }
    }

    fn active(self: *State) Record {
        if (self.record(self.active_tab)) |tab| return tab;
        if (self.tabs.len > 0) {
            const tab = self.tabs[0];
            self.active_tab = tab.snapshot.tab_id;
            return tab;
        }
        self.active_tab = 0;
        return .{};
    }

    fn select(self: *State, c: *C, tab_id: u64, sink: Sink) void {
        if (self.active_tab == tab_id) return;
        self.active_tab = tab_id;
        self.drawer = null;
        self.zoom_open = false;
        self.find_open = false;
        self.focus_find = false;
        self.pointer_inside = false;
        self.captured_buttons = 0;
        self.composing = false;
        c.requestFrame();
        sink.emit(.{ .browser_select_tab = tab_id });
    }

    /// Offer native input before UiContext.platformEvent(), on the visible pane
    /// only. A true return means the event was consumed. The normal widget route
    /// continues to own focus, chrome clicks, text, IME and ordinary page input.
    pub fn forwardNative(self: *State, c: *C, ev: ui.platform.Event, sink: Sink) bool {
        if (self.presented_tab == 0 or self.active_tab != self.presented_tab or c.layout.focus_trap != null) return false;
        const tab = self.presented_tab;
        switch (ev) {
            .key_down, .key_up => |key| {
                if (c.layout.focused != page_id or isShortcut(key.code, key.primary())) return false;
                sink.emit(.{ .browser_key = .{ .tab_id = tab, .kind = if (ev == .key_down) .down else .up, .code = key.code, .mods = .{ .ctrl = key.ctrl, .shift = key.shift, .alt = key.alt, .super = key.super }, .scan = key.scan, .extended = key.extended, .repeated = key.repeated } });
            },
            .pointer_down, .pointer_up => |p| {
                if (p.button == .left) return false;
                const x = num(p.at.x) / c.scale;
                const y = num(p.at.y) / c.scale;
                const bit = @as(u8, 1) << @intCast(@backingInt(p.button));
                const captured = self.captured_buttons & bit != 0;
                if (c.hitIdAt(x, y) != page_id and !(ev == .pointer_up and captured)) return false;
                if (ev == .pointer_down) {
                    self.captured_buttons |= bit;
                    _ = c.layout.setFocus(page_id);
                } else self.captured_buttons &= ~bit;
                sink.emit(.{ .browser_pointer = .{ .tab_id = tab, .kind = if (ev == .pointer_down) .down else .up, .button = p.button, .x = x - self.viewport.x, .y = y - self.viewport.y } });
            },
            .scroll => |v| {
                const x = num(v.at.x) / c.scale;
                const y = num(v.at.y) / c.scale;
                if (c.hitIdAt(x, y) != page_id) return false;
                sink.emit(.{ .browser_wheel = .{ .tab_id = tab, .x = x - self.viewport.x, .y = y - self.viewport.y, .dx = v.dx * 40, .dy = v.dy * 40 } });
            },
            else => return false,
        }
        return true;
    }
};

fn isShortcut(code: u32, ctrl: bool) bool {
    return ctrl and switch (code) {
        'F', 'L', 'T', 'W', '0', 187, 189, 107, 109 => true,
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
    if (!isShortcut(code, mods.primary())) return false;
    const tab_id = tab.snapshot.tab_id;
    switch (code) {
        'F' => try setFind(c, s, true, sink),
        'L' => {
            _ = c.layout.setFocus(address_id);
            s.address.selectAll();
        },
        'T' => sink.emit(.browser_new_tab),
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
    const tab = s.record(s.presented_tab) orelse return;
    const tab_id = tab.snapshot.tab_id;
    for (c.events.items) |e| {
        if (e.target == address_id or e.target == find_id or e.target == page_id) {
            if (e.input == .key and try shortcut(c, s, tab, e.input.key.code, e.input.key.mods, sink)) continue;
        }
        if (s.pointer_inside and (e.input == .leave or (e.input == .move and e.target != page_id))) {
            s.pointer_inside = false;
            sink.emit(.{ .browser_pointer = .{ .tab_id = tab_id, .kind = .leave } });
        }
        if (e.target == find_id and e.input == .key and e.input.key.code == .escape) {
            try setFind(c, s, false, sink);
            continue;
        }
        if (e.target == address_id and e.input == .key and e.input.key.code == .escape) {
            try s.address.setText(tab.snapshot.url);
            _ = c.layout.setFocus(page_id);
            continue;
        }
        if (e.target != page_id) continue;
        switch (e.input) {
            .move, .down, .up, .context => |p| {
                const at = Pointer{
                    .tab_id = tab_id,
                    .kind = switch (e.input) {
                        .down, .context => .down,
                        .up => .up,
                        else => .move,
                    },
                    .button = if (e.input == .context) .right else .left,
                    .x = p.x - s.viewport.x,
                    .y = p.y - s.viewport.y,
                };
                s.pointer_inside = s.viewport.contains(p);
                sink.emit(.{ .browser_pointer = at });
                if (e.input == .context) {
                    var release = at;
                    release.kind = .up;
                    sink.emit(.{ .browser_pointer = release });
                    s.ctx_menu_anchor = rect(p.x, p.y, 1, 1);
                    s.ctx_menu_link = "";
                    s.ctx_menu_open = true;
                    c.requestFrame();
                }
            },
            .scroll => |v| sink.emit(.{ .browser_wheel = .{ .tab_id = tab_id, .x = v.at.x - s.viewport.x, .y = v.at.y - s.viewport.y, .dy = -v.dy, .precise = v.source == .trackpad } }),
            .key => |k| sink.emit(.{ .browser_key = .{ .tab_id = tab_id, .kind = .down, .code = @backingInt(k.code), .mods = k.mods } }),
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
    var image = rich.image_decode.decode(a, bytes) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    errdefer image.deinit(a);
    try rich.image_decode.downscaleToFit(a, &image, 64, 64);
    return image;
}

fn paintFavicon(c: *C, s: *State, tab: Record, r: Rect) !void {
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
    try c.icon(if (std.mem.eql(u8, tab.snapshot.context.kind, "private")) .shield else .globe, r, c.palette.icon_muted);
}

fn tabStrip(c: *C, r: Rect, s: *State, sink: Sink) !void {
    try c.box(r, 0, c.palette.toolbar);
    const row = r.inset(.symmetric(4, 2));
    const add_w = @min(30, row.w);
    const available = @max(0, row.w - add_w - 4);
    const capacity: usize = @max(1, @as(usize, @intFromFloat(@floor(available / 100))));
    const overflow = s.tabs.len > capacity;
    const arrow_w: f32 = if (overflow) @min(24, available / 6) else 0;
    const count = @min(capacity, s.tabs.len);
    const width = if (count == 0) 0 else @min(180, @max(0, available - arrow_w * 2) / num(count));
    s.first_tab = @min(s.first_tab, s.tabs.len - count);
    if (overflow and s.synced_tab != s.active_tab) {
        for (s.tabs, 0..) |tab, i| if (tab.snapshot.tab_id == s.active_tab) {
            s.first_tab = std.math.clamp(s.first_tab, i + 1 -| count, i);
            break;
        };
    }
    if (overflow and try iconButton(c, id("earlier tabs"), rect(row.x, row.y, arrow_w, row.h), .chevron_left, tr(s.language, "Earlier tabs", "前面的标签页"), s.first_tab > 0, false)) {
        s.first_tab -|= 1;
        c.requestFrame();
    }
    const base = row.x + arrow_w;
    for (s.tabs[s.first_tab..][0..count], 0..) |tab, i| {
        const tab_id = tab.snapshot.tab_id;
        const tile = rect(base + num(i) * width, row.y, width - 2, row.h);
        if (tile.isEmpty()) continue;
        const selected = s.active_tab == tab_id;
        const close_w = @min(24, tile.w / 3);
        const v = try c.control(tabId(tab_id), rect(tile.x, tile.y, tile.w - close_w, tile.h), true);
        if (v.clicked) s.select(c, tab_id, sink);
        try c.box(tile, 7, if (selected) c.palette.accent_surface else if (v.hovered) c.palette.surface_hover else c.palette.toolbar);
        try c.scene.pushClip(c.pixels(tile), 0);
        defer c.scene.popClip() catch unreachable;
        try paintFavicon(c, s, tab, rect(tile.x + 6, tile.y + (tile.h - 14) / 2, 14, 14));
        const label = if (tab.snapshot.title.len > 0) tab.snapshot.title else if (tab.snapshot.url.len > 0) tab.snapshot.url else tr(s.language, "New tab", "新标签页");
        const label_end = tile.right() - close_w - if (tab.pinned) @as(f32, 14) else 0;
        try c.label(rect(tile.x + 25, tile.y, label_end - tile.x - 25, tile.h), label, 12, if (selected) c.palette.text else c.palette.text_muted, false);
        if (tab.pinned) try c.icon(.pin, rect(label_end, tile.y + (tile.h - 12) / 2, 12, 12), c.palette.accent);
        if (try iconButton(c, closeId(tab_id), rect(tile.right() - close_w, tile.y, close_w, tile.h), .x, tr(s.language, "Close tab", "关闭标签页"), true, false)) sink.emit(.{ .browser_close_tab = tab_id });
    }
    const end = base + width * num(count);
    if (overflow and try iconButton(c, id("later tabs"), rect(end, row.y, arrow_w, row.h), .chevron_right, tr(s.language, "Later tabs", "后面的标签页"), s.first_tab + count < s.tabs.len, false)) {
        s.first_tab += 1;
        c.requestFrame();
    }
    if (try iconButton(c, new_tab_id, rect(end + arrow_w, row.y, add_w, row.h), .plus, tr(s.language, "New tab", "新标签页"), true, false)) sink.emit(.browser_new_tab);
}

const PopoverEnv = struct { state: *State, tab: Record, sink: Sink };

fn siteSecurityKind(url: []const u8) enum { secure, local, insecure, internal } {
    if (isNewTabUrl(url) or std.ascii.startsWithIgnoreCase(url, "about:") or std.ascii.startsWithIgnoreCase(url, "kephal:")) return .internal;
    if (std.ascii.startsWithIgnoreCase(url, "https://")) return .secure;
    if (std.ascii.startsWithIgnoreCase(url, "http://localhost") or std.ascii.startsWithIgnoreCase(url, "http://127.0.0.1") or std.ascii.startsWithIgnoreCase(url, "http://[::1]")) return .local;
    return .insecure;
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
    try c.labelWeight(rect(inner.x, inner.y + 54, inner.w, 20), tr(lang, "Site Data & Privacy", "站点数据与隐私"), 12, .semibold, p.text_muted, false);
    if ((try w.button(c, clear_cache_id, rect(inner.x, inner.y + 78, inner.w, 28), .{ .variant = .secondary, .leading = .trash_2, .label = tr(lang, "Clear Cache", "清除缓存") })).clicked) {
        env.sink.emit(.{ .browser_clear_data = .{ .tab_id = t.tab_id, .cache = true, .cookies = false } });
        s.site_info_open = false;
        c.requestFrame();
    }
    if ((try w.button(c, clear_cookies_id, rect(inner.x, inner.y + 110, inner.w, 28), .{ .variant = .secondary, .leading = .shield_off, .label = tr(lang, "Clear Cookies", "清除 Cookie") })).clicked) {
        env.sink.emit(.{ .browser_clear_data = .{ .tab_id = t.tab_id, .cache = false, .cookies = true } });
        s.site_info_open = false;
        c.requestFrame();
    }
    if ((try w.button(c, clear_all_data_id, rect(inner.x, inner.y + 142, inner.w, 28), .{ .variant = .danger, .leading = .trash, .label = tr(lang, "Clear Cache & Cookies", "清除缓存与 Cookie") })).clicked) {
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
    const inner = r.inset(.all(6));
    const MenuItem = struct {
        icon: w.IconId,
        label: []const u8,
        cmd: ws.BrowserCommandKind,
    };
    const items = [_]MenuItem{
        .{ .icon = .shield, .label = tr(lang, "New Private Tab", "新建无痕标签页"), .cmd = .incognito },
        .{ .icon = .pin, .label = if (tab.pinned) tr(lang, "Unpin Tab", "取消固定标签页") else tr(lang, "Pin Tab", "固定标签页"), .cmd = if (tab.pinned) .unpin else .pin },
        .{ .icon = .audio_waveform, .label = if (t.muted) tr(lang, "Unmute Tab", "取消静音") else tr(lang, "Mute Tab", "静音标签页"), .cmd = if (t.muted) .unmute else .mute },
        .{ .icon = .maximize, .label = tr(lang, "Toggle Fullscreen", "切换全屏"), .cmd = .fullscreen },
        .{ .icon = .file_text, .label = tr(lang, "Print Page", "打印页面"), .cmd = .print },
        .{ .icon = .download, .label = tr(lang, "Save as PDF", "另存为 PDF"), .cmd = .save_pdf },
        .{ .icon = .code, .label = tr(lang, "Inspect / DevTools", "开发者工具"), .cmd = .devtools },
        .{ .icon = .external_link, .label = tr(lang, "Open Externally", "在系统浏览器打开"), .cmd = .open_external },
    };
    var y = inner.y;
    for (items, 0..) |it, i| {
        const row = rect(inner.x, y, inner.w, 28);
        const hit = try c.control(w.childId(more_popover_id, i), row, true);
        if (hit.hovered) try c.box(row, 6, p.surface_hover);
        try c.icon(it.icon, rect(row.x + 8, row.y + 7, 14, 14), p.icon_muted);
        try c.label(rect(row.x + 28, row.y, row.w - 34, row.h), it.label, 12.5, p.text, false);
        if (hit.clicked) {
            env.sink.emit(.{ .browser_command = .{ .tab_id = t.tab_id, .command = it.cmd, .url = t.url } });
            s.more_menu_open = false;
            c.requestFrame();
        }
        y += 30;
    }
}

fn toolbar(c: *C, r: Rect, s: *State, tab: Record, sink: Sink) !void {
    const t = tab.snapshot;
    const present = t.tab_id != 0;
    const stacked = r.w < 380;
    const bw = @min(26, @max(0, (r.w - 8) / 10));
    const bw_zoom = @min(52, bw * 2);
    const left = r.x + 4;
    const y = r.y + 5;
    const h: f32 = 30;
    try c.box(r, 0, c.palette.toolbar);
    try c.box(rect(r.x, r.bottom() - 1, r.w, 1), 0, c.palette.toolbar_border);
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
    const addr_y = if (stacked) y + 33 else y;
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
        s.more_menu_open = false;
        c.requestFrame();
    }

    const addr = rect(addr_left, addr_y, addr_w, h);
    const changed_tab = s.synced_tab != t.tab_id;
    const url_hash = std.hash.Wyhash.hash(0, t.url);
    if (changed_tab or (c.layout.focused != address_id and s.synced_url != url_hash)) {
        try s.address.setText(t.url);
        s.synced_url = url_hash;
    }
    if (changed_tab) {
        try s.find.setText(tab.find_query);
        s.synced_tab = t.tab_id;
    }
    const address = try w.textInput(c, address_id, addr, &s.address, .{ .placeholder = tr(s.language, "Search or enter web address", "搜索或输入网址"), .font = .{ .px = 13 } });
    if (address.submitted) {
        const url = std.mem.trim(u8, s.address.text(), " \t\r\n");
        if (url.len > 0) {
            s.drawer = null;
            s.zoom_open = false;
            sink.emit(.{ .browser_navigate = .{ .tab_id = t.tab_id, .url = url } });
            c.requestFrame();
        }
    }
    const pct: u32 = @intFromFloat(@round(scaleOf(t) * 100));
    var buf: [12]u8 = undefined;
    if ((try w.button(c, id("zoom"), rect(zoom_x, y + 3, bw_zoom, h - 6), .{ .variant = .accent_pill, .label = try std.fmt.bufPrint(&buf, "{d}%", .{pct}), .disabled = !present })).clicked) {
        s.zoom_open = !s.zoom_open;
        c.requestFrame();
    }
    var saved = false;
    for (s.bookmarks) |bookmark| if (std.mem.eql(u8, bookmark.url, t.url)) {
        saved = true;
        break;
    };
    if (try iconButton(c, id("bookmark"), rect(end - 5 * bw, y, bw, h), .star, if (saved) tr(s.language, "Remove bookmark", "移除书签") else tr(s.language, "Bookmark page", "添加书签"), t.url.len != 0, saved)) sink.emit(.{ .browser_bookmark = t.tab_id });
    if (try iconButton(c, find_button_id, rect(end - 4 * bw, y, bw, h), .search, tr(s.language, "Find in page", "在页面中查找"), present, s.find_open)) try setFind(c, s, !s.find_open, sink);
    if (try iconButton(c, downloads_btn_id, rect(end - 3 * bw, y, bw, h), .download, tr(s.language, "Downloads", "下载"), true, s.drawer == .downloads)) {
        s.drawer = if (s.drawer == .downloads) null else .downloads;
        s.library_offset = 0;
        c.requestFrame();
    }
    if (try iconButton(c, id("library"), rect(end - 2 * bw, y, bw, h), .book_open, tr(s.language, "Browser library", "浏览器资料库"), true, s.drawer == .bookmarks or s.drawer == .history)) {
        s.drawer = if (s.drawer == .bookmarks or s.drawer == .history) null else .bookmarks;
        s.library_offset = 0;
        c.requestFrame();
    }
    const more_anchor = rect(end - bw, y, bw, h);
    if (try iconButton(c, more_menu_id, more_anchor, .ellipsis, tr(s.language, "More actions", "更多操作"), true, s.more_menu_open)) {
        s.more_menu_open = !s.more_menu_open;
        s.site_info_open = false;
        c.requestFrame();
    }

    var env = PopoverEnv{ .state = s, .tab = tab, .sink = sink };
    const prev_ud = c.user_data;
    c.user_data = &env;
    defer c.user_data = prev_ud;
    if (s.site_info_open) {
        _ = try w.popover(c, site_popover_id, site_anchor, .{ .w = 270, .h = 192 }, &s.site_info_open, paintSiteInfoPopover);
    }
    if (s.more_menu_open) {
        _ = try w.popover(c, more_popover_id, more_anchor, .{ .w = 220, .h = 254 }, &s.more_menu_open, paintMoreMenuPopover);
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
    try c.box(r, 0, c.palette.toolbar);
    const row = r.inset(.symmetric(4, 2));
    const bw = @min(27, row.w / 6);
    const count_w = @min(70, row.w / 6);
    const field = rect(row.x, row.y, row.w - 3 * bw - count_w, row.h);
    if (s.focus_find and c.layout.focus_trap == null) {
        // The find field first enters the hit tree at the end of this frame.
        c.layout.focused = find_id;
        s.focus_find = false;
        s.find.selectAll();
    }
    const input = try w.textInput(c, find_id, field, &s.find, .{ .placeholder = tr(s.language, "Find in page", "在页面中查找"), .font = .{ .px = 13 } });
    var action: Find = .{ .tab_id = tab.snapshot.tab_id, .query = s.find.text() };
    if (input.changed or input.submitted) {
        action.find_next = input.submitted and !input.changed;
        for (c.events.items) |e| if (e.target == find_id and e.input == .key and e.input.key.code == .enter) {
            action.forward = !e.input.key.mods.shift;
        };
        sink.emit(.{ .browser_find = action });
    }
    var buf: [40]u8 = undefined;
    try c.label(rect(field.right(), row.y, count_w, row.h), try std.fmt.bufPrint(&buf, "{d} / {d}", .{ tab.find_active, tab.find_count }), 11, c.palette.text_muted, true);
    const x = field.right() + count_w;
    if (try iconButton(c, id("previous match"), rect(x, row.y, bw, row.h), .chevron_up, tr(s.language, "Previous match", "上一个匹配项"), action.query.len > 0, false)) {
        action.find_next = true;
        action.forward = false;
        sink.emit(.{ .browser_find = action });
    }
    if (try iconButton(c, id("next match"), rect(x + bw, row.y, bw, row.h), .chevron_down, tr(s.language, "Next match", "下一个匹配项"), action.query.len > 0, false)) {
        action.find_next = true;
        action.forward = true;
        sink.emit(.{ .browser_find = action });
    }
    if (try iconButton(c, id("close find"), rect(x + 2 * bw, row.y, bw, row.h), .x, tr(s.language, "Close find", "关闭查找"), true, false)) try setFind(c, s, false, sink);
}

fn downloadStatus(language: ws.Language, state: []const u8) []const u8 {
    if (language == .en) return state;
    const names = std.StaticStringMap([]const u8).initComptime(.{
        .{ "pending", "待处理" },
        .{ "waiting", "等待中" },
        .{ "paused", "已暂停" },
        .{ "canceled", "已取消" },
        .{ "completed", "已完成" },
        .{ "failed", "失败" },
    });
    return names.get(state) orelse state;
}

fn library(c: *C, r: Rect, s: *State, tab: Record, sink: Sink) !void {
    const section = s.drawer orelse return;
    const sections = [_]w.Tab{ .{ .label = tr(s.language, "Bookmarks", "书签") }, .{ .label = tr(s.language, "History", "历史记录") }, .{ .label = tr(s.language, "Downloads", "下载") } };
    try c.box(r, 0, c.palette.sidebar);
    const row = rect(r.x + 4, r.y + 4, r.w - 30, 30);
    const selection = try w.tabs(c, id("library tabs"), row, &sections, @backingInt(section), .horizontal);
    if (selection.changed) {
        s.drawer = @as(Drawer, @fromBackingInt(@intCast(selection.index)));
        s.library_offset = 0;
        c.requestFrame();
    }
    if (try iconButton(c, id("close library"), rect(row.right(), row.y, 26, row.h), .x, tr(s.language, "Close library", "关闭资料库"), true, false)) {
        s.drawer = null;
        c.requestFrame();
        return;
    }
    const group = s.drawer.?;
    const downloads = if (s.downloads.len > 0) s.downloads else tab.downloads orelse &.{};
    const count = switch (group) {
        .bookmarks => s.bookmarks.len,
        .history => s.history.len,
        .downloads => downloads.len,
    };
    const body = rect(r.x + 6, row.bottom() + 4, r.w - 12, r.bottom() - row.bottom() - 8);
    if (body.isEmpty()) return;
    if (count == 0) {
        const message = switch (group) {
            .bookmarks => tr(s.language, "No bookmarks yet", "暂无书签"),
            .history => tr(s.language, "No browsing history", "暂无浏览记录"),
            .downloads => tr(s.language, "No downloads yet", "暂无下载记录"),
        };
        try c.label(body, message, 13, c.palette.text_subtle, true);
        return;
    }
    const owner = id("library rows");
    const old_wheel = c.layer.wheel;
    const old_clip = c.layer.clip;
    c.layer.wheel = owner;
    c.layer.clip = old_clip.intersect(body);
    defer {
        c.layer.clip = old_clip;
        c.layer.wheel = old_wheel;
    }
    try c.region(owner, body, false, .default);
    for (c.events.items) |e| if (e.target == owner and e.input == .scroll) {
        s.library_offset += e.input.scroll.dy;
    };
    const height: f32 = 42;
    s.library_offset = std.math.clamp(s.library_offset, 0, @max(0, num(count) * height - body.h));
    const first: usize = @intFromFloat(@floor(s.library_offset / height));
    const last: usize = @min(count, @as(usize, @intFromFloat(@ceil((s.library_offset + body.h) / height))));
    try c.scene.pushClip(c.pixels(body), 0);
    defer c.scene.popClip() catch unreachable;
    for (first..last) |i| {
        const tile = rect(body.x, body.y + num(i) * height - s.library_offset, body.w, height - 2);
        const title, const meta, const url = switch (group) {
            .bookmarks => .{ s.bookmarks[i].title, s.bookmarks[i].url, s.bookmarks[i].url },
            .history => .{ s.history[i].title, s.history[i].url, s.history[i].url },
            .downloads => .{ downloads[i].name, downloadStatus(s.language, downloads[i].state), "" },
        };
        const interaction = try c.control(w.childId(owner, i), tile, url.len > 0);
        if (interaction.hovered) try c.box(tile, 6, c.palette.surface_hover);
        try c.label(rect(tile.x + 6, tile.y + 1, tile.w - 12, 20), if (title.len == 0) meta else title, 13, c.palette.text, false);
        try c.label(rect(tile.x + 6, tile.y + 21, tile.w - 12, 17), meta, 11, c.palette.text_muted, false);
        if (interaction.clicked) {
            sink.emit(.{ .browser_navigate = .{ .tab_id = s.active_tab, .url = url } });
            s.drawer = null;
            c.requestFrame();
        }
    }
}

fn engineNeedsBanner(s: *const State) bool {
    const st = s.engine.status;
    if (s.engine.hung or s.engine.install.@"error".len > 0) return true;
    if (st.len == 0 or std.ascii.eqlIgnoreCase(st, "ready") or std.ascii.eqlIgnoreCase(st, "installed")) return false;
    return true;
}

fn engineBanner(c: *C, bar: Rect, s: *State, sink: Sink) !void {
    const p = c.palette;
    const lang = s.language;
    const st = s.engine.status;
    const is_err = s.engine.hung or s.engine.install.@"error".len > 0 or std.ascii.eqlIgnoreCase(st, "error") or std.ascii.eqlIgnoreCase(st, "unavailable");
    const is_downloading = std.ascii.eqlIgnoreCase(st, "downloading") or std.ascii.eqlIgnoreCase(st, "installing") or std.ascii.eqlIgnoreCase(st, "verifying");
    const bg = if (is_err) p.danger_surface else p.accent_surface;
    const bd = if (is_err) ui.theme.withAlpha(p.danger, 0.35) else ui.theme.withAlpha(p.accent, 0.30);
    try c.border(bar.inset(.symmetric(6, 2)), 8, bg, bd, 1);
    const inner = bar.inset(.symmetric(12, 4));
    const icon: w.IconId = if (is_err) .alert_triangle else if (is_downloading) .download else .globe;
    try c.icon(icon, rect(inner.x, inner.y + (inner.h - 16) / 2, 16, 16), if (is_err) p.danger else p.accent);
    const act_w: f32 = if (is_downloading) 0 else 92;
    const text_w = @max(40, inner.w - 26 - act_w);
    const msg = if (s.engine.install.@"error".len > 0)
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
    try c.label(rect(inner.x + 22, inner.y, text_w, if (is_downloading and s.engine.install.total_bytes > 0) inner.h - 8 else inner.h), msg, 12, p.text, false);
    if (is_downloading and s.engine.install.total_bytes > 0) {
        const frac: f32 = @floatCast(std.math.clamp(@as(f64, @floatFromInt(s.engine.install.downloaded_bytes)) / @as(f64, @floatFromInt(s.engine.install.total_bytes)), 0, 1));
        try w.progressBar(c, rect(inner.x + 22, inner.bottom() - 5, text_w, 4), frac, .accent);
    }
    if (act_w > 0) {
        const action: ws.BrowserEngineAction = if (s.engine.hung) .restart else if (is_err) .retry else .install;
        const lbl = switch (action) {
            .install => tr(lang, "Install", "安装"),
            .retry => tr(lang, "Retry", "重试"),
            .restart => tr(lang, "Restart", "重启"),
        };
        if ((try w.button(c, engine_action_id, rect(inner.right() - act_w, inner.y + 2, act_w, inner.h - 4), .{ .variant = if (is_err) .danger else .primary, .label = lbl })).clicked) {
            sink.emit(.{ .browser_engine_action = action });
        }
    }
}

fn dialogBar(c: *C, bar: Rect, s: *State, tab: Record, dialog: shm.BrowserDialog, sink: Sink) !void {
    const p = c.palette;
    const lang = s.language;
    const is_prompt = std.ascii.eqlIgnoreCase(dialog.kind, "prompt");
    const is_alert = std.ascii.eqlIgnoreCase(dialog.kind, "alert");
    if (s.synced_dialog_id != dialog.id) {
        try s.dialog_input.setText(dialog.default_text);
        s.synced_dialog_id = dialog.id;
    }
    try c.border(bar.inset(.symmetric(6, 2)), 8, p.panel_opaque, ui.theme.withAlpha(p.accent, 0.45), 1);
    const inner = bar.inset(.symmetric(12, 6));
    const head = try std.fmt.allocPrint(c.temp(), "{s}: {s}", .{ if (dialog.origin.len > 0) dialog.origin else tr(lang, "Page says", "页面提示"), dialog.message });
    try c.labelWeight(rect(inner.x, inner.y, inner.w, 20), head, 12.5, .medium, p.text, false);
    const row_y = inner.y + 24;
    const cancel_w: f32 = if (is_alert) 0 else 72;
    const ok_w: f32 = 68;
    if (is_prompt) {
        const input_w = @max(60, inner.w - ok_w - cancel_w - 12);
        const res = try w.textInput(c, dialog_input_id, rect(inner.x, row_y, input_w, 26), &s.dialog_input, .{ .placeholder = tr(lang, "Enter value…", "输入内容…"), .font = .{ .px = 12 } });
        if (res.submitted) {
            sink.emit(.{ .browser_dialog_reply = .{ .tab_id = tab.snapshot.tab_id, .dialog_id = dialog.id, .accept = true, .text = s.dialog_input.text() } });
            return;
        }
    }
    if ((try w.button(c, dialog_ok_id, rect(inner.right() - ok_w - (if (cancel_w > 0) cancel_w + 6 else 0), row_y, ok_w, 26), .{ .variant = .primary, .label = tr(lang, "OK", "确定") })).clicked) {
        sink.emit(.{ .browser_dialog_reply = .{ .tab_id = tab.snapshot.tab_id, .dialog_id = dialog.id, .accept = true, .text = if (is_prompt) s.dialog_input.text() else "" } });
    }
    if (!is_alert) {
        if ((try w.button(c, dialog_cancel_id, rect(inner.right() - cancel_w, row_y, cancel_w, 26), .{ .variant = .ghost, .label = tr(lang, "Cancel", "取消") })).clicked) {
            sink.emit(.{ .browser_dialog_reply = .{ .tab_id = tab.snapshot.tab_id, .dialog_id = dialog.id, .accept = false } });
        }
    }
}

fn permissionBar(c: *C, bar: Rect, s: *State, tab: Record, perm: shm.BrowserPermission, sink: Sink) !void {
    const p = c.palette;
    const lang = s.language;
    try c.border(bar.inset(.symmetric(6, 2)), 8, p.warning_surface, ui.theme.withAlpha(p.warning, 0.42), 1);
    const inner = bar.inset(.symmetric(12, 4));
    try c.icon(.shield_alert, rect(inner.x, inner.y + (inner.h - 16) / 2, 16, 16), p.warning);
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
    const deny_r = rect(inner.right() - 68, inner.y + 3, 68, inner.h - 6);
    const allow_r = rect(deny_r.x - 74, inner.y + 3, 68, inner.h - 6);
    try c.label(rect(inner.x + 22, inner.y, @max(0, allow_r.x - inner.x - 28), inner.h), msg, 12, p.text, false);
    if ((try w.button(c, perm_allow_id, allow_r, .{ .variant = .primary, .label = tr(lang, "Allow", "允许") })).clicked) {
        sink.emit(.{ .browser_permission_reply = .{ .tab_id = tab.snapshot.tab_id, .request_id = perm.id, .allow = true } });
    }
    if ((try w.button(c, perm_deny_id, deny_r, .{ .variant = .ghost, .label = tr(lang, "Deny", "拒绝") })).clicked) {
        sink.emit(.{ .browser_permission_reply = .{ .tab_id = tab.snapshot.tab_id, .request_id = perm.id, .allow = false } });
    }
}

fn paintNewTabPage(c: *C, r: Rect, s: *State, tab: Record, sink: Sink) !void {
    const p = c.palette;
    const lang = s.language;
    const inner = r.inset(.all(20));
    if (inner.w < 120 or inner.h < 120) return;
    const col_w = @min(560, inner.w);
    const cx = inner.x + (inner.w - col_w) / 2;
    var y = inner.y + @min(44, inner.h * 0.08);
    try c.kephalMark(rect(cx + (col_w - 56) / 2, y, 56, 28));
    y += 34;
    try c.labelWeight(rect(cx, y, col_w, 28), tr(lang, "New Tab", "新标签页"), 18, .semibold, p.text, true);
    y += 36;
    const search_res = try w.textInput(c, newtab_search_id, rect(cx, y, col_w, 36), &s.newtab_search, .{
        .placeholder = tr(lang, "Search the web or enter a localhost / HTTPS URL…", "搜索网页或输入本地开发服务 / HTTPS 网址…"),
        .font = .{ .px = 13.5 },
    });
    if (search_res.submitted) {
        const raw = std.mem.trim(u8, s.newtab_search.text(), " \t\r\n");
        if (raw.len > 0) {
            sink.emit(.{ .browser_navigate = .{ .tab_id = tab.snapshot.tab_id, .url = raw } });
            try s.newtab_search.setText("");
            c.requestFrame();
        }
    }
    y += 50;

    // Quick bookmarks grid
    if (s.bookmarks.len > 0 and y + 60 < inner.bottom()) {
        try c.labelWeight(rect(cx, y, col_w, 20), tr(lang, "Bookmarks", "常用书签"), 12.5, .semibold, p.text_muted, false);
        y += 24;
        const cols: usize = if (col_w >= 420) 4 else 2;
        const gap: f32 = 8;
        const tile_w = (col_w - gap * num(cols - 1)) / num(cols);
        const show = @min(s.bookmarks.len, cols * 2);
        for (s.bookmarks[0..show], 0..) |bm, i| {
            const tile = rect(cx + num(i % cols) * (tile_w + gap), y + num(i / cols) * 52, tile_w, 46);
            if (tile.bottom() > inner.bottom()) break;
            const hit = try c.control(w.childId(id("newtab.bm"), i), tile, true);
            try c.border(tile, 9, if (hit.hovered) p.surface_hover else p.panel_opaque, p.border_subtle, 1);
            try c.icon(.star, rect(tile.x + 8, tile.y + 15, 14, 14), p.accent);
            try c.labelWeight(rect(tile.x + 28, tile.y + 6, tile.w - 34, 18), if (bm.title.len > 0) bm.title else bm.url, 12, .medium, p.text, false);
            try c.label(rect(tile.x + 28, tile.y + 24, tile.w - 34, 16), bm.url, 10.5, p.text_muted, false);
            if (hit.clicked) sink.emit(.{ .browser_navigate = .{ .tab_id = tab.snapshot.tab_id, .url = bm.url } });
        }
        y += num((show + cols - 1) / cols) * 52 + 12;
    }

    // Recent history cards
    if (s.history.len > 0 and y + 60 < inner.bottom()) {
        try c.labelWeight(rect(cx, y, col_w, 20), tr(lang, "Recent History", "最近访问"), 12.5, .semibold, p.text_muted, false);
        y += 24;
        const show = @min(s.history.len, 4);
        for (s.history[0..show], 0..) |h, i| {
            const row = rect(cx, y, col_w, 38);
            if (row.bottom() > inner.bottom()) break;
            const hit = try c.control(w.childId(id("newtab.hist"), i), row, true);
            try c.border(row, 8, if (hit.hovered) p.surface_hover else p.surface, p.border_subtle, 1);
            try c.icon(.history, rect(row.x + 10, row.y + 12, 14, 14), p.icon_muted);
            try c.label(rect(row.x + 30, row.y + 3, row.w - 38, 17), if (h.title.len > 0) h.title else h.url, 12, p.text, false);
            try c.label(rect(row.x + 30, row.y + 20, row.w - 38, 15), h.url, 10.5, p.text_muted, false);
            if (hit.clicked) sink.emit(.{ .browser_navigate = .{ .tab_id = tab.snapshot.tab_id, .url = h.url } });
            y += 42;
        }
    }
}

fn downloadsStrip(c: *C, bar: Rect, s: *State, tab: Record, downloads: []const shm.BrowserDownload, sink: Sink) !void {
    const p = c.palette;
    const lang = s.language;
    try c.box(bar, 0, p.toolbar);
    try c.box(rect(bar.x, bar.y, bar.w, 1), 0, p.border);
    const max_items = @min(downloads.len, 3);
    const chip_w = @min(220, (bar.w - 40) / num(@max(1, max_items)));
    for (downloads[0..max_items], 0..) |dl, i| {
        const chip = rect(bar.x + 6 + num(i) * (chip_w + 6), bar.y + 4, chip_w, bar.h - 8);
        const hit = try c.control(w.childId(id("dl.chip"), i), chip, true);
        try c.border(chip, 7, if (hit.hovered) p.surface_hover else p.surface, p.border_subtle, 1);
        try c.icon(.download, rect(chip.x + 7, chip.y + 7, 14, 14), p.accent);
        try c.label(rect(chip.x + 25, chip.y + 1, chip.w - 32, 15), if (dl.name.len > 0) dl.name else dl.id, 11.5, p.text, false);
        try c.label(rect(chip.x + 25, chip.y + 15, chip.w - 32, 12), downloadStatus(lang, dl.state), 10, p.text_muted, false);
        if (hit.clicked) sink.emit(.{ .browser_command = .{ .tab_id = tab.snapshot.tab_id, .command = .reveal_download, .extra = dl.path } });
    }
    if (try iconButton(c, id("dl.dismiss"), rect(bar.right() - 28, bar.y + 4, 24, bar.h - 8), .x, tr(lang, "Hide downloads bar", "隐藏下载栏"), true, false)) {
        s.dismissed_downloads_strip = true;
        c.requestFrame();
    }
}

fn drawPage(c: *C, r: Rect, s: *State, tab: Record, sink: Sink) !void {
    const t = tab.snapshot;
    s.viewport = r;
    s.presented_tab = t.tab_id;
    s.texture = 0;
    s.uploaded_seq = null;
    if (r.isEmpty() or t.tab_id == 0) {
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
    const cursor: core.layout.CursorKind = if (std.mem.eql(u8, t.cursor, "pointer")) .pointer else if (std.mem.eql(u8, t.cursor, "text")) .text else .default;
    try c.region(page_id, r, true, cursor);
    try c.box(r, 0, c.palette.canvas);
    const entry = try s.cache(t.tab_id);
    if (isNewTabUrl(t.url) and entry.texture.handle == 0 and entry.pending == null) {
        try paintNewTabPage(c, r, s, tab, sink);
        return;
    }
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
            return;
        }
    }
    if (t.load_error.len > 0) try c.label(r, t.load_error, 14, c.palette.danger, true);
}

fn paintContextMenu(c: *C, s: *State, tab: Record, sink: Sink) !void {
    if (tab.context_menu) |cm| {
        if (cm.id != 0 and cm.id != s.handled_ctx_menu_id) {
            s.handled_ctx_menu_id = cm.id;
            s.ctx_menu_anchor = rect(s.viewport.x + @as(f32, @floatFromInt(cm.x)), s.viewport.y + @as(f32, @floatFromInt(cm.y)), 1, 1);
            s.ctx_menu_link = cm.link;
            s.ctx_menu_open = true;
        }
    }
    if (!s.ctx_menu_open) return;
    const lang = s.language;
    const t = tab.snapshot;
    const base_labels = [_][]const u8{
        tr(lang, "Back", "后退"),
        tr(lang, "Forward", "前进"),
        tr(lang, "Reload", "重新加载"),
        tr(lang, "Copy URL", "复制网址"),
        tr(lang, "Open Externally", "外部打开"),
        tr(lang, "Inspect / DevTools", "检查元素 / 开发者工具"),
    };
    const pick = try w.contextMenu(c, ctx_menu_id, s.ctx_menu_anchor, &base_labels, base_labels.len, &s.ctx_menu_open);
    if (pick.changed) {
        switch (pick.index) {
            0 => sink.emit(.{ .browser_back = t.tab_id }),
            1 => sink.emit(.{ .browser_forward = t.tab_id }),
            2 => sink.emit(.{ .browser_reload = t.tab_id }),
            3 => {
                if (c.clipboard) |cb| {
                    cb.write(cb.context, t.url) catch {};
                } else if (c.window) |win| {
                    win.clipboardWrite(t.url) catch {};
                }
            },
            4 => sink.emit(.{ .browser_command = .{ .tab_id = t.tab_id, .command = .open_external, .url = t.url } }),
            5 => sink.emit(.{ .browser_command = .{ .tab_id = t.tab_id, .command = .devtools } }),
            else => {},
        }
    }
}

pub fn paint(c: *C, r: Rect, s: *State, sink: Sink) !void {
    if (r.isEmpty()) return;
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
    try tabStrip(c, rect(r.x, r.y, r.w, 34), s, sink);
    const tab = s.active();
    const h: f32 = if (r.w < 380) 74 else 41;
    try toolbar(c, rect(r.x, r.y + 34, r.w, h), s, tab, sink);
    var top = r.y + 34 + h;
    if (engineNeedsBanner(s)) {
        try engineBanner(c, rect(r.x, top, r.w, 40), s, sink);
        top += 40;
    }
    if (tab.pending_dialog) |dlg| {
        try dialogBar(c, rect(r.x, top, r.w, 64), s, tab, dlg, sink);
        top += 64;
    }
    if (tab.pending_permission) |perm| {
        try permissionBar(c, rect(r.x, top, r.w, 38), s, tab, perm, sink);
        top += 38;
    }
    if (s.find_open) {
        try findBar(c, rect(r.x, top, r.w, 34), s, tab, sink);
        top += 34;
    }
    if (s.zoom_open) {
        try zoomBar(c, rect(r.x, top, r.w, 32), s, tab, sink);
        top += 32;
    }
    const downloads = if (s.downloads.len > 0) s.downloads else tab.downloads orelse &.{};
    const show_dl_bar = downloads.len > 0 and !s.dismissed_downloads_strip;
    const dl_h: f32 = if (show_dl_bar) 38 else 0;
    const drawer_w: f32 = if (s.drawer != null) @min(325, if (r.w < 480) r.w else r.w * 0.55) else 0;
    const page_h = @max(0, r.bottom() - top - dl_h);
    try drawPage(c, rect(r.x, top, r.w - drawer_w, page_h), s, tab, sink);
    if (s.drawer != null) try library(c, rect(r.right() - drawer_w, top, drawer_w, page_h), s, tab, sink);
    if (show_dl_bar) try downloadsStrip(c, rect(r.x, r.bottom() - dl_h, r.w, dl_h), s, tab, downloads, sink);
    try paintContextMenu(c, s, tab, sink);
}
