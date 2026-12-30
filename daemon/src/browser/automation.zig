//! Session-scoped, native CDP automation. No page scripts or DOM markers.
//! Only the ids of refs actually returned to a caller survive a tool call.
const std = @import("std");
const BrowserManager = @import("browser.zig").BrowserManager;
const snap = @import("snapshot.zig");
const input = @import("input.zig");
const text_data = @import("text_data.zig");
const Allocator = std.mem.Allocator;
const S = []const u8;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn now() i64 {
    return std.Io.Clock.awake.now(io()).toMilliseconds();
}

pub const Refs = struct {
    document: u64 = 0,
    issued: std.AutoHashMapUnmanaged(u64, u32) = .empty,

    pub fn clear(self: *Refs, a: Allocator) void {
        self.issued.deinit(a);
        self.* = .{};
    }

    fn publish(self: *Refs, a: Allocator, document: u64, ids: []const u32) !void {
        // Keep refs from other pages of a paginated result. Bound retained
        // state on long-running single-page apps that constantly replace nodes.
        if (self.document != document or self.issued.count() + ids.len > 65_536) self.clear(a);
        self.document = document;
        for (ids) |id| try self.issued.put(a, refKey(document, id), id);
    }

    fn lookup(self: *const Refs, ref: S) !Target {
        if (ref.len < 2 or ref[0] != 'e') return error.StaleRef;
        const key = std.fmt.parseInt(u64, ref[1..], 16) catch return error.StaleRef;
        return .{ .id = self.issued.get(key) orelse return error.StaleRef, .document = self.document };
    }
};

fn refKey(document: u64, id: u32) u64 {
    return std.hash.Wyhash.hash(document, std.mem.asBytes(&id));
}

const Target = struct { id: u32, document: u64 };
pub const Point = struct { x: f64, y: f64 };
pub const Expect = struct { name: S, role: ?S = null };
pub const Condition = struct { ref: S = "", name: S = "", role: S = "", selector: S = "", url_contains: S = "", state: S = "visible" };
pub const Event = enum { dialog, file_picker, popup, download, download_complete };
pub const FrameInfo = struct { id: S, name: S = "", url: S };
const Tree = struct { frame: FrameInfo, childFrames: []const Tree = &.{} };
const Empty = struct {};
const empty: Empty = .{};
const Frame = struct {
    loaderId: S,
    id: S,
    url: S = "",
    urlFragment: S = "",
    name: S = "",

    fn marker(frame: Frame, tab_id: u64) u64 {
        // Chromium separates the fragment from the main URL. An anchor
        // navigation does not have to replace the document or the loader.
        const document_id = std.hash.Wyhash.hash(tab_id, frame.loaderId);
        return std.hash.Wyhash.hash(std.hash.Wyhash.hash(document_id, frame.url), frame.urlFragment);
    }
};
const FrameTree = struct { frameTree: struct { frame: Frame } };
const Hit = struct { backendNodeId: u32 };
const Descendant = struct {
    backendNodeId: u32,
    children: []const Descendant = &.{},
    shadowRoots: []const Descendant = &.{},
    pseudoElements: []const Descendant = &.{},

    fn contains(self: Descendant, id: u32) bool {
        if (self.backendNodeId == id) return true;
        for (self.children) |child| if (child.contains(id)) return true;
        for (self.shadowRoots) |root| if (root.contains(id)) return true;
        // A generated ::before or ::after icon can cover the whole control.
        // Accept only pseudo-elements owned by this target or its children.
        for (self.pseudoElements) |pseudo| if (pseudo.contains(id)) return true;
        return false;
    }
};

const Viewport = struct { pageX: f64, pageY: f64, clientWidth: f64, clientHeight: f64 };
const Layout = struct {
    cssVisualViewport: Viewport,
    visualViewport: ?Viewport = null,

    fn scale(self: Layout) f64 {
        const physical = self.visualViewport orelse return 1;
        const css = self.cssVisualViewport;
        if (physical.clientHeight <= 0 or css.clientHeight <= 0) return 1;
        return physical.clientHeight / css.clientHeight;
    }

    fn rect(self: Layout) snap.Rect {
        const v = self.cssVisualViewport;
        return .{ .x = v.pageX, .y = v.pageY, .width = v.clientWidth, .height = v.clientHeight };
    }
};
const Box = struct { model: struct { border: [8]f64 } };

fn visibleCenter(border: [8]f64, view: Viewport) !Point {
    const left = @max(0, @min(border[0], border[2], border[4], border[6]));
    const right = @min(view.clientWidth, @max(border[0], border[2], border[4], border[6]));
    const top = @max(0, @min(border[1], border[3], border[5], border[7]));
    const bottom = @min(view.clientHeight, @max(border[1], border[3], border[5], border[7]));
    if (!(left < right and top < bottom)) return error.NotVisible;
    return .{ .x = @floor((left + right) / 2), .y = @floor((top + bottom) / 2) };
}

fn eq(a: S, b: S) bool {
    return std.mem.eql(u8, a, b);
}

fn resolveWebLink(a: Allocator, base: S, attribute: S) !S {
    const raw = std.mem.trim(u8, attribute, " \t\r\n");
    if (raw.len == 0 or raw.len > 8192 or std.mem.indexOfAny(u8, raw, "\\\x00\t\r\n") != null) return error.LinkRequired;
    const uri = std.Uri.parse(base) catch return error.LinkRequired;
    var storage = try a.alloc(u8, raw.len + 16384);
    @memcpy(storage[0..raw.len], raw);
    const resolved = uri.resolveInPlace(raw.len, &storage) catch return error.LinkRequired;
    if (resolved.user != null or resolved.password != null or resolved.host == null or
        (!std.ascii.eqlIgnoreCase(resolved.scheme, "https") and !std.ascii.eqlIgnoreCase(resolved.scheme, "http")))
        return error.LinkRequired;
    const url = try std.fmt.allocPrint(a, "{f}", .{resolved});
    if (@import("shared").origin.httpOrigin(url).len == 0) return error.LinkRequired;
    return url;
}

const Description = struct {
    nodeName: S,
    backendNodeId: u32 = 0,
    nodeValue: S = "",
    attributes: []const S = &.{},
    children: []const Description = &.{},

    fn attribute(self: Description, key: S) ?S {
        var i: usize = 0;
        while (i + 1 < self.attributes.len) : (i += 2) {
            if (eq(self.attributes[i], key)) return self.attributes[i + 1];
        }
        return null;
    }

    fn private(self: Description, label: S) bool {
        return snap.sensitive(self.attribute("type") orelse "", self.attribute("autocomplete") orelse "", self.attribute("name") orelse "") or
            snap.sensitive("", "", self.attribute("id") orelse "") or snap.sensitive("", "", label);
    }

    fn optionId(self: Description, skip: *usize) ?u32 {
        if (eq(self.nodeName, "OPTION")) {
            if (skip.* == 0) return self.backendNodeId;
            skip.* -= 1;
        } else for (self.children) |child| {
            if (child.optionId(skip)) |id| return id;
        }
        return null;
    }
};

pub const Choice = struct { index: usize, label: S, value: S, disabled: bool, selected: ?bool = null };
const SelectionResult = struct { choice: Choice, dispatched: bool };

// Blink's native select type-ahead matches a label prefix. Only use it when
// one enabled option has that prefix. Space can open a dropdown, repeated
// leading characters can cycle through items, and neither is a safe shortcut.
fn uniquePrefix(options: []const Choice, index: usize) ?S {
    const label = std.mem.trimStart(u8, options[index].label, " \t\r\n");
    for (label[0..@min(32, label.len)], 0..) |c, i| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '.') return null;
        if (i == 1 and std.ascii.toLower(c) == std.ascii.toLower(label[0])) return null;
        const prefix = label[0 .. i + 1];
        for (options) |other| {
            if (other.index == index or other.disabled) continue;
            if (std.ascii.startsWithIgnoreCase(std.mem.trimStart(u8, other.label, " \t\r\n"), prefix)) break;
        } else return prefix;
    }
    return null;
}

// On macOS the arrow keys open a native popup and Home/End do not change a
// collapsed select. Blink type-ahead also supports duplicate labels by
// cycling through enabled matches from the current option in document order.
fn macSelectKeys(options: []const Choice, current: ?usize, index: usize, buf: []u8) ?S {
    if (uniquePrefix(options, index)) |prefix| return prefix;
    const label = std.mem.trimStart(u8, options[index].label, " \t\r\n");
    if (label.len == 0 or !std.ascii.isAlphanumeric(label[0])) return null;
    var n: usize = 0;
    var i = if (current) |cur| (cur + 1) % options.len else 0;
    while (true) : (i = (i + 1) % options.len) {
        const opt = options[i];
        if (!opt.disabled and std.ascii.startsWithIgnoreCase(std.mem.trimStart(u8, opt.label, " \t\r\n"), label[0..1])) {
            if (n == buf.len) return null;
            buf[n] = label[0];
            n += 1;
        }
        if (i == index) return if (n != 0) buf[0..n] else null;
    }
}

test "mac select type-ahead cycles repeated names from the current option" {
    const t = std.testing;
    const options = [_]Choice{
        .{ .index = 0, .label = "Choose", .value = "", .disabled = false },
        .{ .index = 1, .label = "Beta", .value = "a", .disabled = false },
        .{ .index = 2, .label = "Beta", .value = "b", .disabled = true },
        .{ .index = 3, .label = "Beta", .value = "c", .disabled = false },
    };
    var buf: [8]u8 = undefined;
    try t.expectEqualStrings("BB", macSelectKeys(&options, 0, 3, &buf).?);
    try t.expectEqualStrings("B", macSelectKeys(&options, 3, 1, &buf).?);
    try t.expectEqualStrings("C", macSelectKeys(&options, 1, 0, &buf).?);
    try t.expect(macSelectKeys(&options, 0, 3, buf[0..1]) == null);
}

pub const Details = struct {
    role: S,
    label: S,
    tag: S,
    type: S,
    disabled: bool,
    readonly: bool,
    focused: bool,
    checked: ?S,
    pressed: ?S,
    selected: ?bool,
    expanded: ?bool,
    value: ?S = null,
    redacted: ?bool = null,
    href: ?S = null,
    bounds: ?snap.Rect = null,
    options: ?[]const Choice = null,
    total_options: ?usize = null,
    multiple: ?bool = null,
    selected_count: ?usize = null,
    selected_index: ?usize = null,
    selected_value: ?S = null,
    next_offset: ?usize = null,
};

fn choiceText(node: Description, a: Allocator, text: *std.ArrayList(u8)) !void {
    if (eq(node.nodeName, "#text")) try text.appendSlice(a, node.nodeValue);
    for (node.children) |child| try choiceText(child, a, text);
}

fn collectChoices(node: Description, a: Allocator, list: *std.ArrayList(Choice), disabled: bool) !void {
    const inactive = disabled or node.attribute("disabled") != null;
    if (eq(node.nodeName, "OPTION")) {
        var text: std.ArrayList(u8) = .empty;
        try choiceText(node, a, &text);
        const raw = std.mem.trim(u8, text.items, " \r\n\t");
        const label = node.attribute("label") orelse raw;
        try list.append(a, .{ .index = list.items.len, .label = label, .value = node.attribute("value") orelse raw, .disabled = inactive });
    } else {
        for (node.children) |child| try collectChoices(child, a, list, inactive);
    }
}

pub const SelectMode = enum { replace, add, remove };
pub const Selection = struct {
    label: ?S = null,
    value: ?S = null,
    index: ?usize = null,
    mode: SelectMode = .replace,

    fn find(self: Selection, options: []const Choice) !usize {
        if (self.index) |idx| {
            if (idx >= options.len) return error.OptionNotFound;
            return idx;
        }
        var found: ?usize = null;
        for (options) |option| {
            if (if (self.label) |label| eq(label, option.label) else if (self.value) |value| eq(value, option.value) else false) {
                if (found) |prev| {
                    const other = options[prev];
                    if (option.disabled and !other.disabled) continue;
                    if (option.disabled == other.disabled) {
                        if (eq(option.label, other.label) and eq(option.value, other.value)) continue;
                        return error.AmbiguousOption;
                    }
                }
                found = option.index;
            }
        }
        return found orelse error.OptionNotFound;
    }
};

pub const Edit = struct {
    value: ?S = null,
    redacted: ?bool = null,
    matched: ?bool = null,
};

pub const Page = struct {
    bm: *BrowserManager,
    tab_id: u64,
    a: Allocator,
    deadline: i64,
    wait_ms: i64,
    generation: u64,
    control_epoch: u64 = 0,
    capture_only: bool = false,

    pub fn acquire(bm: *BrowserManager, thread_id: S, tab_id: u64, a: Allocator, wait_ms: i64) !Page {
        return acquireMode(bm, thread_id, tab_id, a, wait_ms, false);
    }

    pub fn acquireMode(bm: *BrowserManager, thread_id: S, tab_id: u64, a: Allocator, wait_ms: i64, capture_only: bool) !Page {
        bm.mu.lockUncancelable(io());
        defer bm.mu.unlock(io());
        const capture_end = now() + @min(wait_ms, 750);
        while (true) {
            try bm.control.checkAgentLocked(thread_id);
            const tab = bm.findTabLocked(tab_id) orelse return error.TabNotFound;
            if (!std.mem.eql(u8, tab.thread_id, thread_id)) return error.TabNotFound;
            const pending = if (capture_only) &tab.capture_busy else &tab.tool_busy;
            if (!pending.*) {
                pending.* = true;
                return .{ .bm = bm, .tab_id = tab_id, .a = a, .deadline = now() + 50_000, .wait_ms = wait_ms, .generation = bm.engine_generation, .control_epoch = tab.control_epoch, .capture_only = capture_only };
            }
            // An independent screenshot can overlap a short verifier capture.
            // Re-resolve the tab after each unlock. Never queue pending input.
            const remaining = capture_end - now();
            if (!capture_only or remaining <= 0) return error.TabBusy;
            bm.cdp_cv.waitTimeout(io(), &bm.mu, .{ .duration = .{ .raw = .fromMilliseconds(remaining), .clock = .awake } }) catch {};
        }
    }

    pub fn release(self: Page) void {
        self.bm.mu.lockUncancelable(io());
        defer self.bm.mu.unlock(io());
        if (self.bm.findTabLocked(self.tab_id)) |tab| {
            if (self.capture_only) {
                tab.capture_busy = false;
                self.bm.cdp_cv.broadcast(io());
            } else tab.tool_busy = false;
        }
    }

    pub fn call(self: Page, comptime T: type, method: S, params: anytype) !T {
        if (self.capture_only and !eq(method, "Page.getLayoutMetrics") and !eq(method, "Page.captureScreenshot"))
            return error.InvalidArgs;
        const q = try std.json.Stringify.valueAlloc(self.a, params, .{ .emit_null_optional_fields = false });
        defer self.a.free(q);
        const left = self.deadline - now();
        if (left <= 0) return error.BrowserCdpTimeout;
        // Long waits poll short commands. A hung renderer must not consume
        // the entire action budget on a single metadata query.
        const reply = try self.bm.cdpToolCallAlloc(self.tab_id, method, q, @min(left, 12_000), self.generation, self.control_epoch);
        defer self.bm.allocator.free(reply.result);
        if (!reply.ok) {
            if (std.mem.indexOf(u8, reply.result, "CDP response too large") != null) return error.SnapshotTooLarge;
            if (std.mem.indexOf(u8, reply.result, "No node found at given location") != null) return error.NotVisible;
            if (std.mem.indexOf(u8, reply.result, "Could not compute box model") != null or
                std.mem.indexOf(u8, reply.result, "does not have a layout object") != null) return error.NotVisible;
            if (std.mem.indexOf(u8, reply.result, "detached") != null or
                std.mem.indexOf(u8, reply.result, "Could not find node") != null or
                std.mem.indexOf(u8, reply.result, "No node") != null) return error.StaleRef;
            return error.CdpError;
        }
        if (T == void) return;
        return std.json.parseFromSliceLeaky(T, self.a, reply.result, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        }) catch return error.InvalidCdpReply;
    }

    fn document(self: Page) !u64 {
        const frame = (try self.call(FrameTree, "Page.getFrameTree", empty)).frameTree.frame;
        if (frame.loaderId.len == 0) return error.PageNotReady;
        return self.documentId(frame.loaderId);
    }

    fn documentId(self: Page, loader_id: S) u64 {
        const key = std.hash.Wyhash.hash(self.generation, std.mem.asBytes(&[2]u64{ self.tab_id, self.control_epoch }));
        return std.hash.Wyhash.hash(key, loader_id);
    }

    fn checkDocument(self: Page, target: Target) !void {
        if (target.document != try self.document()) return error.StaleRef;
    }

    fn resolve(self: Page, ref: S) !Target {
        self.bm.mu.lockUncancelable(io());
        defer self.bm.mu.unlock(io());
        if (self.generation != self.bm.engine_generation) return error.EngineInterrupted;
        const tab = self.bm.findTabLocked(self.tab_id) orelse return error.TabNotFound;
        try self.bm.checkAgentTabLocked(tab, self.control_epoch);
        if (tab.needs_reload) return error.TabNeedsReload;
        return tab.refs.lookup(ref);
    }

    fn publish(self: Page, doc: u64, projection: snap.Projection) !void {
        for (projection.snapshot.refs, projection.ids) |*item, id| {
            item.ref = try std.fmt.allocPrint(self.a, "e{x}", .{refKey(doc, id)});
        }
        try self.publishIds(doc, projection.ids);
    }

    fn publishIds(self: Page, doc: u64, ids: []const u32) !void {
        self.bm.mu.lockUncancelable(io());
        defer self.bm.mu.unlock(io());
        const tab = self.bm.findTabLocked(self.tab_id) orelse return error.TabNotFound;
        try self.bm.checkAgentTabLocked(tab, self.control_epoch);
        if (self.generation != self.bm.engine_generation) return error.EngineInterrupted;
        try tab.refs.publish(self.bm.allocator, doc, ids);
    }

    fn loading(self: Page) bool {
        self.bm.mu.lockUncancelable(io());
        defer self.bm.mu.unlock(io());
        const tab = self.bm.findTabLocked(self.tab_id) orelse return false;
        return tab.loading;
    }

    pub fn navigationMarker(self: Page) !u64 {
        const frame = (try self.call(FrameTree, "Page.getFrameTree", empty)).frameTree.frame;
        if (frame.loaderId.len == 0 or frame.url.len == 0) return error.PageNotReady;
        return frame.marker(self.tab_id);
    }

    // Only observation loops use this short-lived page. Chromium can drop a
    // read when a provisional renderer is replaced during startup/navigation.
    // Keep time available for the next poll. Never replay dispatched input.
    fn observationAttempt(self: Page, a: Allocator, end: i64) Page {
        var attempt = self;
        attempt.a = a;
        const at = now();
        attempt.deadline = @min(self.deadline, at + @min(1800, @max(500, end - at)));
        return attempt;
    }

    pub fn awaitNavigation(self: Page, before: ?u64, allow_blank: bool) !void {
        const end = @min(self.deadline, now() + self.wait_ms);
        while (true) {
            var arena = std.heap.ArenaAllocator.init(self.bm.allocator);
            defer arena.deinit();
            const attempt = self.observationAttempt(arena.allocator(), end);
            if (attempt.call(FrameTree, "Page.getFrameTree", empty)) |result| {
                const f = result.frameTree.frame;
                if (f.loaderId.len != 0 and f.url.len != 0 and (allow_blank or !eq(f.url, "about:blank")) and
                    before != f.marker(self.tab_id)) return;
            } else |err| switch (err) {
                error.CdpError, error.StaleRef, error.BrowserCdpTimeout => {},
                else => return err,
            }
            if (!try self.pauseUntil(end)) return error.WaitTimeout;
        }
    }

    pub fn snapshot(self: Page, options: snap.Options) !snap.Snapshot {
        const deadline = @min(self.deadline, now() + self.wait_ms);
        while (self.loading() and try self.pauseUntil(deadline)) {}
        while (true) {
            const result = self.readSnapshot(options) catch |err| switch (err) {
                error.PageNotReady, error.CdpError, error.StaleRef => {
                    if (!try self.pauseUntil(deadline)) return err;
                    continue;
                },
                else => return err,
            };
            return result;
        }
    }

    pub fn viewport(self: Page) !snap.Rect {
        return (try self.call(Layout, "Page.getLayoutMetrics", empty)).rect();
    }

    pub const Screenshot = struct { viewport: snap.Rect, data: S };

    pub fn screenshot(self: Page) !Screenshot {
        const metrics = try self.call(Layout, "Page.getLayoutMetrics", empty);
        const v = metrics.rect();
        if (v.width <= 0 or v.height <= 0) return error.PageNotReady;
        // Drop browser scrollbars and make a screenshot pixel correspond to a
        // pointer CSS pixel, independent of the host display's backing scale.
        const shot = try self.call(struct { data: S }, "Page.captureScreenshot", .{
            .format = "png",
            .fromSurface = true,
            .captureBeyondViewport = false,
            .clip = .{ .x = v.x, .y = v.y, .width = v.width, .height = v.height, .scale = 1 / metrics.scale() },
        });
        return .{ .viewport = v, .data = shot.data };
    }

    fn cssNode(self: Page, selector: S) !u32 {
        const root = try self.rootId();
        const found = self.call(struct { nodeId: u32 }, "DOM.querySelector", .{ .nodeId = root, .selector = selector }) catch |err| switch (err) {
            error.CdpError => return error.InvalidSelector,
            else => return err,
        };
        if (found.nodeId == 0) return error.SelectorNotFound;
        const desc = try self.call(struct { node: Hit }, "DOM.describeNode", .{ .nodeId = found.nodeId, .depth = 0 });
        return desc.node.backendNodeId;
    }

    fn rowIds(self: Page, dom: snap.DOM, page_ids: []const u32) ![]const u32 {
        const ids = try self.a.alloc(u32, page_ids.len);
        if (page_ids.len <= 12) {
            for (page_ids, ids) |node_id, *id| {
                const node = try self.call(struct { node: Hit }, "DOM.describeNode", .{ .nodeId = node_id, .depth = 0 });
                id.* = node.node.backendNodeId;
            }
            return ids;
        }
        // Use Blink's selector implementation. Map its frontend ids to the
        // rendered snapshot in chunks instead of one round trip per row.
        if (dom.documents.len == 0) return error.PageNotReady;
        const nodes = dom.documents[0].nodes;
        if (nodes.backendNodeId.len != nodes.nodeName.len) return error.InvalidCdpReply;
        var wanted: std.AutoHashMapUnmanaged(u32, usize) = .empty;
        for (page_ids, 0..) |id, i| try wanted.put(self.a, id, i);
        var chunk: [2048]u32 = undefined;
        var pos: usize = 0;
        while (pos < nodes.backendNodeId.len and wanted.count() > 0) {
            var count: usize = 0;
            while (pos < nodes.backendNodeId.len and count < chunk.len) : (pos += 1) {
                const name = dom.str(nodes.nodeName[pos]);
                if (name.len == 0 or name[0] == '#' or nodes.backendNodeId[pos] == 0) continue;
                chunk[count] = nodes.backendNodeId[pos];
                count += 1;
            }
            if (count == 0) break;
            const mapped = try self.call(struct { nodeIds: []const u32 }, "DOM.pushNodesByBackendIdsToFrontend", .{ .backendNodeIds = chunk[0..count] });
            if (mapped.nodeIds.len != count) return error.InvalidCdpReply;
            for (mapped.nodeIds, chunk[0..count]) |id, backend| {
                if (wanted.fetchRemove(id)) |entry| ids[entry.value] = backend;
            }
        }
        if (wanted.count() != 0) return error.StaleRef;
        return ids;
    }

    pub fn extract(self: Page, selector: S, offset: usize, opts: snap.Rows) !snap.Extraction {
        const limit = opts.limit;
        const text_limit = opts.text_limit;
        const query = opts.query;
        if (selector.len == 0 or selector.len > 1024 or limit == 0 or limit > 100 or text_limit < 4 or text_limit > 1500 or query.len > 256) return error.InvalidArgs;
        const deadline = @min(self.deadline, now() + self.wait_ms);
        while (self.loading() and try self.pauseUntil(deadline)) {}
        const doc = try self.document();
        const root = try self.rootId();
        const result = self.call(struct { nodeIds: []const u32 }, "DOM.querySelectorAll", .{ .nodeId = root, .selector = selector }) catch |err| switch (err) {
            error.CdpError => return error.InvalidSelector,
            else => return err,
        };
        const n = result.nodeIds.len;
        const scan_limit = if (query.len == 0) limit else 4096;
        const page_ids = result.nodeIds[@min(offset, n)..@min(offset +| scan_limit, n)];
        const dom = try self.call(snap.DOM, "DOMSnapshot.captureSnapshot", .{ .computedStyles = @as([]const S, &.{"visibility"}) });
        const ids = try self.rowIds(dom, page_ids);
        if (doc != try self.document()) return error.PageNotReady;
        const rows = try snap.extract(self.a, dom, ids, offset, n, opts);
        if (rows.anchors.len > 0) {
            const anchors = try self.a.alloc(u32, rows.anchors.len);
            for (rows.anchors, anchors) |link_info, *id| {
                id.* = link_info.id;
                rows.data.rows[link_info.row].link_ref = try std.fmt.allocPrint(self.a, "e{x}", .{refKey(doc, id.*)});
            }
            try self.publishIds(doc, anchors);
        }
        return rows.data;
    }

    pub fn link(self: Page, ref: S) !S {
        const target = try self.resolve(ref);
        const node = try self.state(target);
        const desc = try self.describe(target, 0);
        const anchor = eq(desc.nodeName, "A") or eq(desc.nodeName, "AREA");
        if (!anchor and !eq(node.role.str(), "link")) return error.LinkRequired;
        const url = blk: {
            if (node.stringProperty("url")) |address| {
                if (@import("shared").origin.httpOrigin(address).len != 0) break :blk address;
            }
            // An anchor can have an ARIA role such as menuitem or tab. In
            // that case Blink may omit the URL from the accessibility node.
            // Find its owning document to resolve the actual base URL.
            if (!anchor) return error.LinkRequired;
            const href = desc.attribute("href") orelse return error.LinkRequired;
            const Metadata = struct {
                strings: []const S,
                documents: []const struct { baseURL: i32, nodes: struct { backendNodeId: []const u32 } },
            };
            const dom = try self.call(Metadata, "DOMSnapshot.captureSnapshot", .{ .computedStyles = @as([]const S, &.{}) });
            for (dom.documents) |doc| {
                if (doc.baseURL < 0 or doc.baseURL >= dom.strings.len) continue;
                if (std.mem.indexOfScalar(u32, doc.nodes.backendNodeId, target.id) == null) continue;
                break :blk try resolveWebLink(self.a, dom.strings[@intCast(doc.baseURL)], href);
            }
            return error.LinkRequired;
        };
        try self.checkDocument(target);
        return url;
    }

    /// Only a link already exposed by this document can be read. Do not send
    /// profile cookies or offer the ability to provide a raw request.
    pub fn readData(self: Page, ref: S, expected_origin: S, query: S, offset: usize, limit: usize) !text_data.Page {
        if (ref.len == 0 or query.len > 256 or limit == 0 or limit > 100) return error.InvalidArgs;
        const target = try self.resolve(ref);
        const url = self.link(ref) catch |err| switch (err) {
            error.LinkRequired => return error.DataLinkRequired,
            else => return err,
        };
        if (!text_data.supportedUrl(url)) return error.DataLinkRequired;
        const main = (try self.call(FrameTree, "Page.getFrameTree", empty)).frameTree.frame;
        if (target.document != self.documentId(main.loaderId)) return error.StaleRef;
        const origin = @import("shared").origin.httpOrigin;
        const current = origin(main.url);
        const destination = origin(url);
        // A cross-origin link must be explicitly confirmed by origin. A
        // changed destination must never gain authority from a stale ref.
        if (current.len == 0 or destination.len == 0 or !eq(destination, if (expected_origin.len != 0) expected_origin else current))
            return error.OriginChanged;
        _ = try self.call(Box, "DOM.getBoxModel", .{ .backendNodeId = target.id });
        var reader = text_data.Reader{ .a = self.a, .query = query, .offset = offset, .limit = limit };
        const left = self.deadline - now();
        if (left <= 0) return error.BrowserCdpTimeout;
        const result = try reader.fetch(url, @intCast(left));
        try self.checkDocument(target);
        return result;
    }

    pub fn upload(self: Page, origin: S, selector: S, managed_path: S, picker_id: ?u64) !void {
        const httpOrigin = @import("shared").origin.httpOrigin;
        if (origin.len == 0 or !eq(origin, httpOrigin(origin)) or selector.len > 1024) return error.InvalidArgs;
        const doc = try self.document();
        const nodes = try self.call(struct { nodeIds: []const u32 }, "DOM.querySelectorAll", .{
            .nodeId = try self.rootId(),
            .selector = if (selector.len > 0) selector else @as(S, "input[type=file]"),
        });
        if (nodes.nodeIds.len != 1) return error.FileInputRequired;
        const id = (try self.call(struct { node: Hit }, "DOM.describeNode", .{ .nodeId = nodes.nodeIds[0], .depth = 0 })).node.backendNodeId;
        const target = Target{ .document = doc, .id = id };
        const input_node = try self.describe(target, 0);
        if (!eq(input_node.nodeName, "INPUT") or !std.ascii.eqlIgnoreCase(input_node.attribute("type") orelse "", "file") or
            input_node.attribute("webkitdirectory") != null) return error.FileInputRequired;
        if (input_node.attribute("disabled") != null) return error.Disabled;
        const current = (try self.call(FrameTree, "Page.getFrameTree", empty)).frameTree.frame;
        if (self.documentId(current.loaderId) != doc) return error.StaleRef;
        if (!eq(httpOrigin(current.url), origin)) return error.OriginChanged;
        if (picker_id) |picker| {
            // A CEF picker does not identify the frame that opened it. Close
            // it without a path, then use only the verified main-frame node.
            if (picker == 0) return error.InvalidArgs;
            try self.bm.answerAgentFilePicker(self.tab_id, picker, &.{}, self.control_epoch);
            try self.waitPromptClosed(picker, true);
            try self.checkDocument(target);
            const again = try self.describe(target, 0);
            if (again.attribute("disabled") != null or again.attribute("webkitdirectory") != null or
                !std.ascii.eqlIgnoreCase(again.attribute("type") orelse "", "file")) return error.FileInputRequired;
        }
        self.call(void, "DOM.setFileInputFiles", .{ .backendNodeId = id, .files = &[_]S{managed_path} }) catch |err| return if (err == error.DialogOpen) error.DialogOpen else error.ActionOutcomeUnknown;
    }

    fn readSnapshot(self: Page, opts: snap.Options) !snap.Snapshot {
        const doc = try self.document();
        var options = opts;
        const metrics = try self.call(Layout, "Page.getLayoutMetrics", empty);
        options.viewport = metrics.rect();
        options.layout_scale = metrics.scale();
        if (opts.frame_id.len != 0 and (opts.bounds or opts.viewport_only)) {
            const main = (try self.call(FrameTree, "Page.getFrameTree", empty)).frameTree.frame;
            if (!eq(main.id, opts.frame_id)) {
                const owner = self.call(Hit, "DOM.getFrameOwner", .{ .frameId = opts.frame_id }) catch return error.FrameNotFound;
                const box = try self.call(struct { model: struct { content: [8]f64 } }, "DOM.getBoxModel", .{ .backendNodeId = owner.backendNodeId });
                const c = box.model.content;
                options.frame_rect = .{ .x = c[0], .y = c[1], .width = c[2] - c[0], .height = c[5] - c[1] };
            }
        }
        if (opts.selector.len != 0) {
            if (opts.scope_ref.len > 0 or opts.frame_id.len > 0 or opts.selector.len > 1024) return error.InvalidArgs;
            options.root_id = try self.cssNode(opts.selector);
        } else if (opts.scope_ref.len != 0) {
            const target = try self.resolve(opts.scope_ref);
            if (target.document != doc) return error.StaleRef;
            options.root_id = target.id;
        }
        const dom: ?snap.DOM = self.call(snap.DOM, "DOMSnapshot.captureSnapshot", .{ .computedStyles = @as([]const S, &.{"visibility"}) }) catch |err| switch (err) {
            error.SnapshotTooLarge => null,
            else => return err,
        };
        const frame_id: ?S = if (opts.frame_id.len != 0) opts.frame_id else null;
        // queryAXTree can stall on a busy subtree while its page is still
        // loading. When DOM ancestry is available, scope the regular AX tree
        // locally using the same backend-node ids as unfiltered snapshots.
        const tree = if (dom == null and options.root_id != null)
            self.call(snap.AXTree, "Accessibility.queryAXTree", .{ .backendNodeId = options.root_id.? })
        else
            self.call(snap.AXTree, "Accessibility.getFullAXTree", .{ .frameId = frame_id });
        var ax_timeout = false;
        const ax: ?snap.AXTree = tree catch |err| switch (err) {
            error.SnapshotTooLarge => null,
            error.BrowserCdpTimeout => blk: {
                if (dom == null) return err;
                ax_timeout = true;
                break :blk null;
            },
            else => return err,
        };
        if (doc != try self.document()) return error.PageNotReady;
        var projection = if (dom) |d| try snap.project(self.a, d, ax, options) else try snap.projectAccessible(self.a, ax orelse return error.SnapshotTooLarge, options);
        if (ax_timeout) projection.snapshot.partial = "AX timed out. Using rendered text and approximate labels without field values.";
        if (dom == null and opts.frame_id.len == 0) {
            // A scoped AX subtree omits RootWebArea, including its page metadata.
            self.bm.mu.lockUncancelable(io());
            defer self.bm.mu.unlock(io());
            const tab = self.bm.findTabLocked(self.tab_id) orelse return error.TabNotFound;
            try self.bm.checkAgentTabLocked(tab, self.control_epoch);
            if (projection.snapshot.title.len == 0) projection.snapshot.title = try self.a.dupe(u8, snap.clip(tab.title, 512));
            if (projection.snapshot.url.len == 0) projection.snapshot.url = try self.a.dupe(u8, snap.clip(tab.url, 2048));
        }
        try snap.bound(self.a, &projection);
        try self.publish(doc, projection);
        return projection.snapshot;
    }

    fn readAxNode(self: Page, target: Target) !snap.AXNode {
        try self.checkDocument(target);
        const tree = try self.call(snap.AXTree, "Accessibility.getPartialAXTree", .{
            .backendNodeId = target.id,
            .fetchRelatives = false,
        });
        for (tree.nodes) |node| {
            if (node.backendDOMNodeId == target.id) return node;
        }
        return error.StaleRef;
    }

    fn inspectNode(self: Page, target: Target) !snap.AXNode {
        const node = try self.readAxNode(target);
        if (node.ignored) {
            // Blink keeps detached nodes alive briefly as ignored AX
            // nodes. Scrolling distinguishes a stale backend id from a
            // control that is only temporarily hidden.
            try self.call(void, "DOM.scrollIntoViewIfNeeded", .{ .backendNodeId = target.id });
            return error.NotVisible;
        }
        return node;
    }

    fn state(self: Page, target: Target) !snap.AXNode {
        const node = try self.inspectNode(target);
        if (node.has("disabled")) return error.Disabled;
        return node;
    }

    fn hit(self: Page, target: Target) !Point {
        const box = try self.call(Box, "DOM.getBoxModel", .{ .backendNodeId = target.id });
        const view = (try self.call(Layout, "Page.getLayoutMetrics", empty)).cssVisualViewport;
        const border = box.model.border;
        const center = try visibleCenter(border, view);
        const half_w = @floor(@min(view.clientWidth, @max(border[0], border[2], border[4], border[6])) - center.x) * 0.72;
        const half_h = @floor(@min(view.clientHeight, @max(border[1], border[3], border[5], border[7])) - center.y) * 0.72;
        // A badge, floating header or child overlay can cover just the centre.
        // Every candidate must hit the same node or its descendants.
        var subtree: ?Descendant = null;
        const candidates = [_][2]f64{ .{ 0, 0 }, .{ 0, 1 }, .{ 0, -1 }, .{ -1, 0 }, .{ 1, 0 }, .{ -1, -1 }, .{ 1, 1 }, .{ 1, -1 }, .{ -1, 1 } };
        for (candidates) |offset| {
            const point: Point = .{ .x = center.x + @trunc(offset[0] * half_w), .y = center.y + @trunc(offset[1] * half_h) };
            if (try self.hitsNode(target, point, view, &subtree)) return point;
        }
        return error.Obscured;
    }

    fn hitsNode(self: Page, target: Target, point: Point, view: Viewport, subtree: *?Descendant) !bool {
        // CEF 158 hit testing takes document CSS pixels. Input events use
        // viewport CSS pixels even at non-unit device scale.
        const x = @round(point.x + view.pageX);
        const y = @round(point.y + view.pageY);
        if (x < 0 or y < 0 or x > std.math.maxInt(i32) or y > std.math.maxInt(i32)) return error.NotVisible;
        const node = try self.call(Hit, "DOM.getNodeForLocation", .{ .x = @as(i32, @intFromFloat(x)), .y = @as(i32, @intFromFloat(y)) });
        if (node.backendNodeId != target.id) {
            // A button's label/icon may be the node under the pointer.
            if (subtree.* == null) subtree.* = (try self.call(struct { node: Descendant }, "DOM.describeNode", .{
                .backendNodeId = target.id,
                .depth = 16,
                .pierce = true,
            })).node;
            return subtree.*.?.contains(node.backendNodeId);
        }
        return true;
    }

    fn prepare(self: Page, target: Target, typing: bool) !Point {
        const node = try self.state(target);
        if (typing) {
            if (node.has("readonly")) return error.ReadOnly;
            if (!node.editable()) return error.NotEditable;
        }
        try self.call(void, "DOM.scrollIntoViewIfNeeded", .{ .backendNodeId = target.id });
        const point = try self.hit(target);
        if (typing) return point;
        try input.move(self, point, false);
        // Hover can show a menu, move the control or disable it.
        _ = try self.state(target);
        const after = try self.hit(target);
        if (point.x != after.x or point.y != after.y) return error.Unstable;
        return after;
    }

    fn ready(self: Page, target: Target, typing: bool) !Point {
        const deadline = @min(self.deadline, now() + self.wait_ms);
        var centered = false;
        while (true) {
            var arena = std.heap.ArenaAllocator.init(self.bm.allocator);
            defer arena.deinit();
            var attempt = self;
            attempt.a = arena.allocator();
            return attempt.prepare(target, typing) catch |err| switch (err) {
                error.Disabled, error.NotVisible, error.Obscured, error.Unstable => {
                    // A sticky header can cover an otherwise in-viewport
                    // control. Request extra space once, then recheck the
                    // original hit target from scratch, without clicking.
                    if (err == error.Obscured and !centered and now() < deadline) {
                        centered = true;
                        try attempt.centerForHit(target);
                    }
                    if (!try self.pauseUntil(deadline)) return err;
                    continue;
                },
                else => return err,
            };
        }
    }

    fn centerForHit(self: Page, target: Target) !void {
        try self.checkDocument(target);
        const view = try self.viewport();
        const border = (try self.call(Box, "DOM.getBoxModel", .{ .backendNodeId = target.id })).model.border;
        const h = @abs(border[5] - border[1]);
        if (h <= 0 or h >= view.height * 0.6) return;
        const pad = (view.height * 0.8 - h) / 2;
        try self.call(void, "DOM.scrollIntoViewIfNeeded", .{
            .backendNodeId = target.id,
            .rect = .{ .x = 0, .y = -pad, .width = @max(1, @abs(border[2] - border[0])), .height = h + 2 * pad },
        });
    }

    pub fn pointFor(self: Page, ref: S, xy: ?Point) !Point {
        if (ref.len != 0) {
            if (xy != null) return error.InvalidArgs;
            const target = try self.resolve(ref);
            const hit_point = try self.ready(target, false);
            try self.checkDocument(target);
            return hit_point;
        }
        const p = xy orelse return error.InvalidArgs;
        const v = try self.viewport();
        if (!std.math.isFinite(p.x) or !std.math.isFinite(p.y) or p.x < 0 or p.y < 0 or p.x >= v.width or p.y >= v.height)
            return error.InvalidPoint;
        return p;
    }

    pub fn click(self: Page, ref: S, xy: ?Point, count: u8, button: S) !void {
        if (count < 1 or count > 2 or !(eq(button, "left") or eq(button, "right") or eq(button, "middle"))) return error.InvalidArgs;
        const p = try self.pointFor(ref, xy);
        if (ref.len == 0) try input.move(self, p, false);
        for (1..@as(usize, count) + 1) |i| {
            try input.button(self, p, true, @intCast(i), button);
            try input.button(self, p, false, @intCast(i), button);
        }
    }

    pub fn hover(self: Page, ref: S, xy: ?Point) !void {
        const p = try self.pointFor(ref, xy);
        if (ref.len == 0) try input.move(self, p, false);
    }

    pub fn scroll(self: Page, ref: S, xy: ?Point, dx: f64, dy: f64) !void {
        if (!std.math.isFinite(dx) or !std.math.isFinite(dy) or @abs(dx) > 100_000 or @abs(dy) > 100_000)
            return error.InvalidArgs;
        if (ref.len > 0 and dx == 0 and dy == 0 and xy == null) {
            const t = try self.resolve(ref);
            try self.checkDocument(t);
            try self.call(void, "DOM.scrollIntoViewIfNeeded", .{ .backendNodeId = t.id });
            return;
        }
        if (dx == 0 and dy == 0) return error.InvalidArgs;
        const p = if (ref.len != 0 or xy != null) try self.pointFor(ref, xy) else blk: {
            const v = try self.viewport();
            break :blk Point{ .x = v.width / 2, .y = v.height / 2 };
        };
        try input.wheel(self, p, dx, dy);
    }

    pub fn drag(self: Page, ref: S, xy: ?Point, to_ref: S, to_xy: ?Point, steps: u8) !void {
        if (steps == 0 or steps > 60) return error.InvalidArgs;
        const doc = try self.document();
        const from = try self.pointFor(ref, xy);
        const to = try self.pointFor(to_ref, to_xy);
        // Preparing the second control can move the first one out of view.
        if (ref.len > 0) {
            const after = try self.hit(try self.resolve(ref));
            if (from.x != after.x or from.y != after.y) return error.Unstable;
        }
        if (doc != try self.document()) return error.StaleRef;
        try input.drag(self, from, to, steps);
    }

    fn focus(self: Page, ref: S, typing: bool) !Target {
        const target = try self.resolve(ref);
        _ = try self.ready(target, typing);
        try self.call(void, "DOM.focus", .{ .backendNodeId = target.id });
        if (!(try self.state(target)).has("focused")) return error.FocusLost;
        return target;
    }

    pub fn focusControl(self: Page, ref: S) !void {
        _ = try self.focus(ref, false);
    }

    fn labelForCheck(self: Page, target: Target) !u32 {
        try self.checkDocument(target);
        var arena = std.heap.ArenaAllocator.init(self.bm.allocator);
        defer arena.deinit();
        var probe = self;
        probe.a = arena.allocator();
        const dom = try probe.call(snap.DOM, "DOMSnapshot.captureSnapshot", .{ .computedStyles = @as([]const S, &.{"visibility"}) });
        return try dom.checkLabel(target.id) orelse error.Obscured;
    }

    // Keep normal hit testing for full-size controls and all generic clicks.
    // A clipped input can have a separate visible activation surface. Verify
    // the association again after hover, before sending any button event.
    fn tinyCheckPoint(self: Page, target: Target) !Point {
        const border = (try self.call(Box, "DOM.getBoxModel", .{ .backendNodeId = target.id })).model.border;
        if (@abs(border[2] - border[0]) > 2 or @abs(border[5] - border[1]) > 2) return error.Obscured;
        const label = Target{ .document = target.document, .id = try self.labelForCheck(target) };
        try self.call(void, "DOM.scrollIntoViewIfNeeded", .{ .backendNodeId = label.id });
        const point = try self.hit(label);
        try input.move(self, point, false);
        if (try self.labelForCheck(target) != label.id) return error.Obscured;
        const after = try self.hit(label);
        if (point.x != after.x or point.y != after.y) return error.Unstable;
        return after;
    }

    pub fn check(self: Page, ref: S, desired: bool) !bool {
        const t = try self.resolve(ref);
        const node = try self.inspectNode(t);
        const role = node.role.str();
        const property: S = if (eq(role, "checkbox") or eq(role, "switch") or eq(role, "radio") or
            eq(role, "menuitemcheckbox") or eq(role, "menuitemradio"))
            "checked"
        else if (eq(role, "button") or eq(role, "toggleButton"))
            "pressed"
        else
            return error.NotCheckable;
        if (!desired and (eq(role, "radio") or eq(role, "menuitemradio"))) return error.NotCheckable;
        const state_name: S = if (desired) "true" else "false";
        if (eq(node.stringProperty(property) orelse return error.NotCheckable, state_name)) return false;
        const point = self.pointFor(ref, null) catch |err| switch (err) {
            error.Obscured => try self.tinyCheckPoint(t),
            else => return err,
        };
        // Hover handlers can change the state. Recheck just before input.
        if (eq((try self.state(t)).stringProperty(property) orelse return error.NotCheckable, state_name)) return false;
        try input.button(self, point, true, 1, "left");
        try input.button(self, point, false, 1, "left");
        const deadline = @min(self.deadline, now() + self.wait_ms);
        while (true) {
            var arena = std.heap.ArenaAllocator.init(self.bm.allocator);
            defer arena.deinit();
            var attempt = self;
            attempt.a = arena.allocator();
            const after = attempt.inspectNode(t) catch return error.PostconditionNotMet;
            if (eq(after.stringProperty(property) orelse "", state_name)) return true;
            if (!try self.pauseUntil(deadline)) return error.PostconditionNotMet;
        }
    }

    pub const Keys = struct {
        key: S = "",
        keys: []const S = &.{},
        repeat: u8 = 1,
        interval_ms: u32 = 0,
        stop_when: ?Expect = null,

        pub fn validate(self: Keys, a: Allocator) !void {
            if ((self.key.len == 0) == (self.keys.len == 0)) return error.InvalidKey;
            if (self.repeat == 0 or self.repeat > 32 or self.keys.len > 64 or self.interval_ms > 1000) return error.InvalidArgs;
            if (self.stop_when) |cond| if (cond.name.len == 0) return error.InvalidArgs;
            const n = @max(1, self.keys.len) * self.repeat;
            if (n > 256 or n * self.interval_ms > 40_000) return error.InvalidArgs;
            if (self.key.len > 0) _ = try input.parse(a, self.key);
            for (self.keys) |key| _ = try input.parse(a, key);
        }
    };

    pub const Pressed = struct { count: usize = 0, stopped: bool = false };

    fn pauseUntil(self: Page, deadline: i64) !bool {
        const start = now();
        if (start >= deadline) return false;
        try self.waitUntil(@min(deadline, start + 80));
        return true;
    }

    pub fn delay(self: Page, ms: u32) !void {
        if (ms == 0) return;
        const end = now() + ms;
        if (end >= self.deadline) return error.WaitTimeout;
        try self.waitUntil(end);
    }

    // A browser stop must interrupt a delayed batch or repeated key press
    // without interrupting the thread's runtime or unrelated browser tabs.
    fn waitUntil(self: Page, end: i64) !void {
        self.bm.mu.lockUncancelable(io());
        defer self.bm.mu.unlock(io());
        while (true) {
            const tab = self.bm.findTabLocked(self.tab_id) orelse return error.TabNotFound;
            try self.bm.checkAgentTabLocked(tab, self.control_epoch);
            if (self.generation != self.bm.engine_generation) return error.EngineInterrupted;
            const remaining = end - now();
            if (remaining <= 0) return;
            self.bm.control.changed.waitTimeout(io(), &self.bm.mu, .{ .duration = .{ .raw = .fromMilliseconds(remaining), .clock = .awake } }) catch |err| {
                if (err != error.Timeout) return err;
            };
        }
    }

    pub fn press(self: Page, ref: S, spec: Keys) !Pressed {
        const list = if (spec.keys.len > 0) spec.keys else &[_]S{spec.key};
        const keys = try self.a.alloc(input.Key, list.len);
        for (list, keys) |key, *k| k.* = try input.parse(self.a, key);
        const doc = try self.document();
        const t = if (ref.len != 0) try self.focus(ref, false) else null;
        var outcome: Pressed = .{};
        // Re-evaluate the condition before the first key and after each one.
        // If the page changes or cannot be read, do not send the next key.
        const total = list.len * spec.repeat;
        while (true) {
            var arena = std.heap.ArenaAllocator.init(self.bm.allocator);
            defer arena.deinit();
            var attempt = self;
            attempt.a = arena.allocator();
            if (outcome.count != 0) {
                if (outcome.count < total or spec.stop_when != null) try self.delay(spec.interval_ms);
                if (outcome.count == total and spec.stop_when == null) return outcome;
                if (doc != try attempt.document()) return error.SequenceInterrupted;
                if (t) |target| {
                    if (!(try attempt.state(target)).has("focused")) return error.SequenceInterrupted;
                }
            }
            if (spec.stop_when) |condition| {
                if (attempt.matches(condition) catch return error.SequenceInterrupted) {
                    outcome.stopped = true;
                    return outcome;
                }
            }
            if (outcome.count == total) return outcome;
            try input.press(attempt, keys[outcome.count % keys.len]);
            outcome.count += 1;
        }
    }

    fn checkFocus(self: Page, target: Target) !void {
        const node = try self.state(target);
        if (!node.has("focused") or !node.editable() or node.has("readonly")) return error.FocusLost;
    }

    fn rootId(self: Page) !u32 {
        const doc = try self.call(struct { root: struct { nodeId: u32 } }, "DOM.getDocument", .{ .depth = 0 });
        return doc.root.nodeId;
    }

    fn focusedTarget(self: Page) !Target {
        const doc = try self.document();
        const active = try self.call(struct { nodeId: u32 }, "DOM.querySelector", .{ .nodeId = try self.rootId(), .selector = ":focus" });
        if (active.nodeId != 0) {
            const desc = try self.call(struct { node: struct { backendNodeId: u32, nodeName: S } }, "DOM.describeNode", .{ .nodeId = active.nodeId, .depth = 0 });
            if (!eq(desc.node.nodeName, "IFRAME") and !eq(desc.node.nodeName, "FRAME")) return .{ .document = doc, .id = desc.node.backendNodeId };
        }
        // :focus on the main document does not cross a frame boundary. Blink
        // still marks the focused node in the active frame's AX tree. Require
        // one unambiguous target, then re-check it before sending any text.
        var budget: usize = 16;
        var focused: ?Target = null;
        try self.focusedInFrames(try self.frames(), doc, &budget, &focused);
        return focused orelse error.FocusLost;
    }

    fn focusedInFrames(self: Page, tree: Tree, doc: u64, budget: *usize, focused: *?Target) anyerror!void {
        for (tree.childFrames) |child| {
            if (budget.* == 0) return error.FocusLost;
            budget.* -= 1;
            var arena = std.heap.ArenaAllocator.init(self.bm.allocator);
            defer arena.deinit();
            var probe = self;
            probe.a = arena.allocator();
            const full = probe.call(snap.AXTree, "Accessibility.getFullAXTree", .{ .frameId = child.frame.id }) catch |err| switch (err) {
                error.CdpError, error.SnapshotTooLarge => continue,
                else => return err,
            };
            for (full.nodes) |node| {
                if (node.ignored or !node.has("focused") or eq(node.role.str(), "RootWebArea") or eq(node.role.str(), "Iframe")) continue;
                const id = node.backendDOMNodeId orelse continue;
                if (focused.* != null and focused.*.?.id != id) return error.FocusLost;
                focused.* = .{ .document = doc, .id = id };
            }
            try self.focusedInFrames(child, doc, budget, focused);
        }
    }

    fn describe(self: Page, t: Target, depth: i32) !Description {
        return (try self.call(struct { node: Description }, "DOM.describeNode", .{
            .backendNodeId = t.id,
            .depth = depth,
        })).node;
    }

    // :checked reflects the current selection, while HTML's selected
    // attribute only records the initial state. Indices also disambiguate
    // repeated labels in native selects (for example a Popular optgroup).
    const SelectionState = struct {
        flags: []bool,
        count: usize = 0,
        first: ?usize = null,
    };

    fn selectedOptions(self: Page, target: Target, expected_count: usize) !SelectionState {
        try self.checkDocument(target);
        _ = try self.rootId();
        const Nodes = struct { nodeIds: []const u32 };
        const list = try self.call(Nodes, "DOM.pushNodesByBackendIdsToFrontend", .{ .backendNodeIds = &[_]u32{target.id} });
        if (list.nodeIds.len != 1 or list.nodeIds[0] == 0) return error.StaleRef;
        const native = list.nodeIds[0];
        const selected = try self.call(Nodes, "DOM.querySelectorAll", .{ .nodeId = native, .selector = "option:checked" });
        const options = try self.call(Nodes, "DOM.querySelectorAll", .{ .nodeId = native, .selector = "option" });
        if (options.nodeIds.len != expected_count) return error.StaleRef;
        // Both queries return document order, including optgroups.
        var state_: SelectionState = .{ .flags = try self.a.alloc(bool, expected_count) };
        for (options.nodeIds, 0..) |id, i| {
            const checked = state_.count < selected.nodeIds.len and selected.nodeIds[state_.count] == id;
            state_.flags[i] = checked;
            if (!checked) continue;
            if (state_.first == null) state_.first = i;
            state_.count += 1;
        }
        if (state_.count != selected.nodeIds.len) return error.StaleRef;
        return state_;
    }

    pub fn inspect(self: Page, ref: S, offset: usize, limit: usize, query: S) !Details {
        const target = if (ref.len > 0) try self.resolve(ref) else try self.focusedTarget();
        const ax = try self.inspectNode(target);
        const node = try self.describe(target, 0);
        const label = ax.name.str();
        var details: Details = .{
            .role = ax.role.str(),
            .label = snap.clip(label, 512),
            .tag = try std.ascii.allocLowerString(self.a, node.nodeName),
            .type = node.attribute("type") orelse "",
            .disabled = ax.has("disabled"),
            .readonly = ax.has("readonly"),
            .checked = ax.stringProperty("checked"),
            .pressed = ax.stringProperty("pressed"),
            .selected = ax.flag("selected"),
            .expanded = ax.flag("expanded"),
            .focused = ax.has("focused"),
            .href = snap.safeLink(node.attribute("href")),
        };
        if (node.private(label)) {
            details.redacted = true;
        } else if (snap.isField(details.tag, details.role) or ax.editable()) {
            if (try ax.valueText(self.a)) |v| details.value = snap.clip(v, 2048);
        }
        if (eq(node.nodeName, "SELECT") and details.redacted == null) {
            var choices: std.ArrayList(Choice) = .empty;
            try collectChoices(try self.describe(target, -1), self.a, &choices, false);
            const selection = try self.selectedOptions(target, choices.items.len);
            const multiple = node.attribute("multiple") != null;
            details.multiple = multiple;
            details.selected_count = selection.count;
            if (!multiple) {
                if (selection.first) |index| {
                    details.selected_index = index;
                    details.selected_value = snap.clip(choices.items[index].value, 256);
                }
            }
            const start = @min(offset, choices.items.len);
            var filtered: std.ArrayList(Choice) = .empty;
            var len: usize = 0;
            for (choices.items[start..]) |raw| {
                if (query.len != 0 and std.ascii.findIgnoreCase(raw.label, query) == null and std.ascii.findIgnoreCase(raw.value, query) == null) continue;
                var option = raw;
                if (multiple) option.selected = selection.flags[option.index];
                option.label = snap.clip(option.label, 256);
                option.value = snap.clip(option.value, 256);
                len += (try std.json.Stringify.valueAlloc(self.a, option, .{})).len + 1;
                if (filtered.items.len >= limit or (len > 9000 and filtered.items.len > 0)) {
                    details.next_offset = raw.index;
                    break;
                }
                try filtered.append(self.a, option);
            }
            details.options = filtered.items;
            details.total_options = choices.items.len;
        }
        if (self.call(Box, "DOM.getBoxModel", .{ .backendNodeId = target.id })) |box| {
            const b = box.model.border;
            details.bounds = .{ .x = b[0], .y = b[1], .width = b[2] - b[0], .height = b[5] - b[1] };
        } else |_| {}
        try self.checkDocument(target);
        return details;
    }

    /// Keep validation separate so an invalid step cannot partially run a batch.
    pub fn validateTyping(text: S, interval_ms: u32) !void {
        if (interval_ms == 0) return;
        if (interval_ms > 1000 or text.len > 1024) return error.InvalidArgs;
        const count = std.unicode.utf8CountCodepoints(text) catch return error.InvalidArgs;
        if (count > 256 or count * interval_ms > 40_000) return error.InvalidArgs;
        for (text) |c| if (std.ascii.isControl(c)) return error.InvalidArgs;
    }

    fn insert(self: Page, text: S) !void {
        self.call(void, "Input.insertText", .{ .text = text }) catch |err| return if (err == error.DialogOpen) error.DialogOpen else error.ActionOutcomeUnknown;
    }

    // Autocomplete controls may listen for keyup instead of input. Check the
    // original field after each delay. Never keep typing into a new target.
    fn typeSequence(self: Page, target: Target, text: S, interval_ms: u32) !void {
        const view = try std.unicode.Utf8View.init(text);
        var it = view.iterator();
        var started = false;
        while (it.nextCodepointSlice()) |unit| {
            var arena = std.heap.ArenaAllocator.init(self.bm.allocator);
            defer arena.deinit();
            var part = self;
            part.a = arena.allocator();
            if (started) {
                try self.delay(interval_ms);
                part.checkFocus(target) catch |err| switch (err) {
                    error.BrowserTaskStopped, error.UserInControl, error.EngineInterrupted, error.DialogOpen => return err,
                    else => return error.SequenceInterrupted,
                };
            }
            if (unit.len == 1) {
                try input.press(part, try input.literal(part.a, unit[0]));
            } else {
                try part.insert(unit);
            }
            started = true;
        }
    }

    pub fn typeText(self: Page, ref: S, text: S, submit: bool, replace: bool, interval_ms: u32) !Edit {
        try validateTyping(text, interval_ms);
        const target = if (ref.len != 0) try self.focus(ref, true) else try self.focusedTarget();
        try self.checkFocus(target);
        const node = try self.describe(target, 0);
        if (replace) {
            try input.press(self, try input.parse(self.a, "ControlOrMeta+A"));
            try self.checkFocus(target);
        }
        if (text.len > 0) {
            if (interval_ms == 0) try self.insert(text) else try self.typeSequence(target, text, interval_ms);
        } else if (replace) {
            try input.press(self, try input.parse(self.a, "Backspace"));
        }
        var out = Edit{};
        // Read live accessibility state, never the initial HTML value. An edit
        // may swap or navigate the node, so don't repeat it on read failure.
        if (self.inspectNode(target)) |after| {
            if (node.private(after.name.str())) {
                out.redacted = true;
            } else if (try after.valueText(self.a)) |v| {
                out.value = snap.clip(v, 2048);
                if (replace) out.matched = eq(v, text);
            }
        } else |_| {}
        if (!submit) return out;
        self.checkFocus(target) catch return error.SubmitSkipped;
        if (replace and out.matched == false) return error.SubmitValueChanged;
        try input.press(self, try input.parse(self.a, "Enter"));
        return out;
    }

    fn selectRow(self: Page, target: Target, node: Description, index: usize, toggle: bool) !void {
        var skip = index;
        const id = node.optionId(&skip) orelse return error.StaleRef;
        if (id == 0) return error.StaleRef;
        const option = Target{ .id = id, .document = target.document };
        const p = try self.ready(option, false);
        try self.checkDocument(target);
        const mods: u8 = if (toggle) input.primary else 0;
        try input.buttonWithModifiers(self, p, true, 1, "left", mods);
        try input.buttonWithModifiers(self, p, false, 1, "left", mods);
    }

    fn selectPrefix(self: Page, target: Target, prefix: S) !void {
        for (0..prefix.len) |i| {
            const ax = self.state(target) catch return error.SequenceInterrupted;
            if (!ax.has("focused")) return error.SequenceInterrupted;
            try input.press(self, try input.parse(self.a, prefix[i .. i + 1]));
        }
    }

    const OptionMatch = struct {
        node: Description,
        focused: bool,
        label: S,
        options: []const Choice,
        index: usize,
        multiple: bool,
    };

    fn findOption(self: Page, target: Target, pick: Selection) !OptionMatch {
        const ax = try self.state(target);
        const node = try self.describe(target, -1);
        if (!eq(node.nodeName, "SELECT")) return error.NotSelect;
        const multiple = node.attribute("multiple") != null;
        if (!multiple and pick.mode != .replace) return error.MultiSelectRequired;
        var choices: std.ArrayList(Choice) = .empty;
        try collectChoices(node, self.a, &choices, false);
        const options = choices.items;
        const index = try pick.find(options);
        if (options[index].disabled) return error.Disabled;
        return .{ .node = node, .focused = ax.has("focused"), .label = ax.name.str(), .options = options, .index = index, .multiple = multiple };
    }

    const SelectAnchor = struct { selector: S, frame: Frame };

    fn uniqueSelect(self: Page, selector: S) !?u32 {
        const found = try self.call(struct { nodeIds: []const u32 }, "DOM.querySelectorAll", .{ .nodeId = try self.rootId(), .selector = selector });
        if (found.nodeIds.len != 1) return null;
        const result = try self.call(struct { node: Hit }, "DOM.describeNode", .{ .nodeId = found.nodeIds[0], .depth = 0 });
        return result.node.backendNodeId;
    }

    // Native change handlers can rebuild a whole form, including on a
    // same-URL postback. Only a unique, known main-frame control qualifies
    // for readback. Never resolve an input ref through this selector.
    fn selectAnchor(self: Page, target: Target, node: Description) !?SelectAnchor {
        const id: S = node.attribute("id") orelse "";
        const key: S = if (id.len != 0) "id" else "name";
        const value = node.attribute(key) orelse return null;
        if (value.len == 0 or value.len > 256) return null;
        for (value) |c| {
            if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "_-.$:", c) == null) return null;
        }
        const selector = try std.fmt.allocPrint(self.a, "select[{s}=\"{s}\"]", .{ key, value });
        if (try self.uniqueSelect(selector) != target.id) return null;
        const frame = (try self.call(FrameTree, "Page.getFrameTree", empty)).frameTree.frame;
        if (target.document != self.documentId(frame.loaderId)) return error.StaleRef;
        if (!std.mem.startsWith(u8, frame.url, "https://") and !std.mem.startsWith(u8, frame.url, "http://")) return null;
        return .{ .selector = selector, .frame = frame };
    }

    fn readReplacement(self: Page, original: Target, anchor: SelectAnchor, match: OptionMatch) !bool {
        const frame = (try self.call(FrameTree, "Page.getFrameTree", empty)).frameTree.frame;
        if (frame.loaderId.len == 0 or !eq(frame.id, anchor.frame.id) or !eq(frame.url, anchor.frame.url) or
            !eq(frame.urlFragment, anchor.frame.urlFragment)) return false;
        const target = Target{ .document = self.documentId(frame.loaderId), .id = try self.uniqueSelect(anchor.selector) orelse return false };
        if (target.id == original.id and target.document == original.document) return false;
        const ax = try self.readAxNode(target);
        if (ax.ignored or ax.has("disabled") or !eq(ax.name.str(), match.label)) return false;
        const node = try self.describe(target, -1);
        if (!eq(node.nodeName, "SELECT") or node.attribute("multiple") != null) return false;
        for ([_]S{ "id", "name", "size", "form" }) |key| {
            if (!eq(node.attribute(key) orelse "", match.node.attribute(key) orelse "")) return false;
        }
        var choices: std.ArrayList(Choice) = .empty;
        try collectChoices(node, self.a, &choices, false);
        if (choices.items.len != match.options.len) return false;
        for (choices.items, match.options) |current, previous| {
            if (current.disabled != previous.disabled or !eq(current.label, previous.label) or !eq(current.value, previous.value)) return false;
        }
        const selected = try self.selectedOptions(target, choices.items.len);
        return selected.count == 1 and selected.first == match.index and
            try self.uniqueSelect(anchor.selector) == target.id and try self.navigationMarker() == frame.marker(self.tab_id);
    }

    fn verifySelect(self: Page, target: Target, match: OptionMatch, anchor: ?SelectAnchor) !bool {
        const result = self.selectedOptions(target, match.options.len) catch |err| switch (err) {
            error.StaleRef, error.CdpError => {
                const saved = anchor orelse return false;
                const end = @min(self.deadline, now() + @min(self.wait_ms, 1000));
                while (self.loading() and try self.pauseUntil(end)) {}
                return self.readReplacement(target, saved, match);
            },
            else => return err,
        };
        return result.count == 1 and result.first == match.index;
    }

    pub fn select(self: Page, ref: S, pick: Selection) !SelectionResult {
        const target = try self.resolve(ref);
        // A site may render the list before the server returns its options.
        // Poll only this original ref and only before the first input event.
        const until = @min(self.deadline, now() + self.wait_ms);
        var options_arena = std.heap.ArenaAllocator.init(self.bm.allocator);
        defer options_arena.deinit();
        const match = while (true) {
            var probe = self;
            probe.a = options_arena.allocator();
            break probe.findOption(target, pick) catch |err| switch (err) {
                error.Disabled, error.OptionNotFound, error.NotVisible => {
                    if (!try self.pauseUntil(until)) return err;
                    _ = options_arena.reset(.free_all);
                    continue;
                },
                else => return err,
            };
        };
        const node = match.node;
        const options = match.options;
        const index = match.index;
        const multiple = match.multiple;
        var choice = options[index];
        choice.label = try self.a.dupe(u8, snap.clip(choice.label, 256));
        choice.value = try self.a.dupe(u8, snap.clip(choice.value, 256));
        const initial = try self.selectedOptions(target, options.len);
        const current = initial.first;
        const satisfied = switch (pick.mode) {
            .replace => initial.count == 1 and current == index,
            .add => initial.flags[index],
            .remove => !initial.flags[index],
        };
        if (satisfied) return .{ .choice = choice, .dispatched = false };
        const anchor = if (!multiple) try self.selectAnchor(target, node) else null;
        _ = try self.focus(ref, false);

        if (multiple) {
            // One native click or platform toggle. Verify every option, including
            // pre-existing selections. Never repeat an interrupted toggle.
            const expected = initial.flags;
            if (pick.mode == .replace) @memset(expected, false);
            expected[index] = pick.mode != .remove;
            try self.selectRow(target, node, index, pick.mode != .replace);
            const result = self.selectedOptions(target, options.len) catch |err| return if (err == error.DialogOpen) error.DialogOpen else error.PostconditionNotMet;
            if (!std.mem.eql(bool, expected, result.flags)) return error.PostconditionNotMet;
            return .{ .choice = choice, .dispatched = true };
        }

        // A native select consumes navigation keys even with script execution
        // disabled. Count only enabled rows. Never alter HTML attributes.
        var before: usize = 0;
        var after: usize = 0;
        for (options) |opt| {
            if (opt.disabled) continue;
            if (opt.index < index) before += 1;
            if (opt.index > index) after += 1;
        }
        var first: ?S = if (before <= after) "Home" else "End";
        var step: S = if (before <= after) "ArrowDown" else "ArrowUp";
        var moves = @min(before, after);
        if (current) |cur| {
            var distance: usize = 0;
            const route = if (cur < index) options[cur + 1 .. index + 1] else options[index..cur];
            for (route) |opt| {
                if (!opt.disabled) distance += 1;
            }
            if (distance <= moves + 1) {
                first = null;
                step = if (cur < index) "ArrowDown" else "ArrowUp";
                moves = distance;
            }
        }
        const size = std.fmt.parseInt(usize, node.attribute("size") orelse "1", 10) catch 1;
        const mac = @import("builtin").os.tag == .macos;
        var buf: [32]u8 = undefined;
        const prefix = if (mac) macSelectKeys(options, current, index, &buf) else if (moves > 32) uniquePrefix(options, index) else null;
        if (size > 1) {
            // A rendered listbox has real option rectangles. Click exactly
            // one checked hit target even in lists with thousands of items.
            try self.selectRow(target, node, index, false);
        } else if (prefix) |seq| {
            // Blink retains a one-second text buffer on the focused control.
            // Wait before the first key only, never replay a dispatched action.
            if (mac and match.focused) {
                try self.delay(1050);
                const rechecked = try self.selectedOptions(target, options.len);
                if (rechecked.first != current) return error.SequenceInterrupted;
            }
            try self.selectPrefix(target, seq);
        } else {
            if (moves > 256) return error.OptionTooFar;
            if (first) |key| try input.press(self, try input.parse(self.a, key));
            for (0..moves) |_| {
                var arena = std.heap.ArenaAllocator.init(self.bm.allocator);
                defer arena.deinit();
                var attempt = self;
                attempt.a = arena.allocator();
                const ax = attempt.state(target) catch return error.SequenceInterrupted;
                if (!ax.has("focused")) return error.SequenceInterrupted;
                try input.press(attempt, try input.parse(attempt.a, step));
            }
        }
        const verified = self.verifySelect(target, match, anchor) catch |err| return if (err == error.DialogOpen) error.DialogOpen else error.PostconditionNotMet;
        if (!verified) return error.PostconditionNotMet;
        return .{ .choice = choice, .dispatched = true };
    }

    pub fn frames(self: Page) !Tree {
        return (try self.call(struct { frameTree: Tree }, "Page.getFrameTree", empty)).frameTree;
    }

    /// Sending an answer only queues it. Wait for the corresponding close
    /// event before another tool observes the tab. A new prompt stays pending.
    pub fn waitPromptClosed(self: Page, id: u64, picker: bool) !void {
        const end = @min(self.deadline, now() + 3000);
        self.bm.mu.lockUncancelable(io());
        defer self.bm.mu.unlock(io());
        while (true) {
            if (self.generation != self.bm.engine_generation) return error.ActionOutcomeUnknown;
            const tab = self.bm.findTabLocked(self.tab_id) orelse return error.ActionOutcomeUnknown;
            try self.bm.checkAgentTabLocked(tab, self.control_epoch);
            const pending = if (picker) tab.file_picker_id else tab.dialog_id;
            if (pending != id) return;
            const left = end - now();
            if (left <= 0) return error.ActionOutcomeUnknown;
            self.bm.cdp_cv.waitTimeout(io(), &self.bm.mu, .{ .duration = .{ .raw = .fromMilliseconds(left), .clock = .awake } }) catch {};
        }
    }

    fn hasEvent(self: Page, event: Event) !bool {
        self.bm.mu.lockUncancelable(io());
        defer self.bm.mu.unlock(io());
        if (self.generation != self.bm.engine_generation) return error.EngineInterrupted;
        const tab = self.bm.findTabLocked(self.tab_id) orelse return error.TabNotFound;
        try self.bm.checkAgentTabLocked(tab, self.control_epoch);
        if (tab.needs_reload) return error.TabNeedsReload;
        switch (event) {
            .dialog => return tab.dialog_id != 0,
            .file_picker => return tab.file_picker_id != 0,
            .popup => {
                if (tab.last_blocked_popup_url.len != 0) return true;
                for (self.bm.tabs.items) |other| {
                    if (other.opener_tab_id == self.tab_id and eq(other.thread_id, tab.thread_id)) return true;
                }
            },
            .download, .download_complete => {
                for (self.bm.downloads.items) |d| {
                    if (d.tab_id == self.tab_id and (event == .download or eq(d.state, "completed"))) return true;
                }
            },
        }
        return false;
    }

    // Modal browser chrome can suspend the page renderer. Check coordinator
    // events directly so waiting for a dialog never needs another CDP call.
    pub fn waitEvent(self: Page, event: Event) !void {
        const end = @min(self.deadline, now() + self.wait_ms);
        while (!try self.hasEvent(event)) if (!try self.pauseUntil(end)) return error.WaitTimeout;
    }

    fn satisfies(self: Page, cond: Condition) !bool {
        if (cond.url_contains.len > 0) {
            const frame = (try self.call(FrameTree, "Page.getFrameTree", empty)).frameTree.frame;
            const url = if (frame.urlFragment.len == 0) frame.url else try std.mem.concat(self.a, u8, &.{ frame.url, frame.urlFragment });
            if (std.mem.indexOf(u8, url, cond.url_contains) == null) return false;
        }
        const hidden = eq(cond.state, "hidden");
        const enabled = eq(cond.state, "enabled");
        if (cond.selector.len > 0) {
            const id = self.cssNode(cond.selector) catch |err| switch (err) {
                error.SelectorNotFound => return hidden,
                else => return err,
            };
            // A generic container may be ignored in the AX tree even though
            // its box is visible. Inspect layout without scrolling or focusing.
            const dom = try self.call(snap.DOM, "DOMSnapshot.captureSnapshot", .{ .computedStyles = @as([]const S, &.{"visibility"}) });
            if (!try dom.rendered(id)) return hidden;
            if (hidden) return false;
            if (!enabled) return true;
            const ax = try self.call(snap.AXTree, "Accessibility.getPartialAXTree", .{ .backendNodeId = id, .fetchRelatives = false });
            for (ax.nodes) |node| {
                if (node.backendDOMNodeId == id) return !node.ignored and !node.has("disabled");
            }
            return false;
        }
        if (cond.ref.len > 0) {
            const t = try self.resolve(cond.ref);
            const ax = self.inspectNode(t) catch |err| switch (err) {
                error.StaleRef, error.NotVisible => return hidden,
                else => return err,
            };
            if (hidden or (enabled and ax.has("disabled"))) return false;
            _ = try self.call(Box, "DOM.getBoxModel", .{ .backendNodeId = t.id });
            return true;
        }
        if (cond.name.len == 0 and cond.role.len == 0) return cond.url_contains.len > 0 or !self.loading();
        const tree = try self.call(snap.AXTree, "Accessibility.queryAXTree", .{
            .nodeId = try self.rootId(),
            .accessibleName = if (cond.name.len > 0) cond.name else @as(?S, null),
            .role = if (cond.role.len > 0) cond.role else @as(?S, null),
        });
        for (tree.nodes) |node| {
            if (node.ignored or (enabled and node.has("disabled"))) continue;
            return !hidden;
        }
        return hidden;
    }

    pub fn wait(self: Page, cond: Condition) !void {
        if (!eq(cond.state, "visible") and !eq(cond.state, "enabled") and !eq(cond.state, "hidden")) return error.InvalidArgs;
        if (cond.ref.len > 0) _ = try self.resolve(cond.ref);
        const deadline = @min(self.deadline, now() + self.wait_ms);
        while (true) {
            var arena = std.heap.ArenaAllocator.init(self.bm.allocator);
            defer arena.deinit();
            const attempt = self.observationAttempt(arena.allocator(), deadline);
            const done = attempt.satisfies(cond) catch |err| switch (err) {
                error.NotVisible, error.PageNotReady, error.CdpError, error.StaleRef, error.BrowserCdpTimeout => false,
                else => return err,
            };
            if (done) return;
            if (!try self.pauseUntil(deadline)) return error.WaitTimeout;
        }
    }

    fn matches(self: Page, expect: Expect) !bool {
        const tree = try self.call(snap.AXTree, "Accessibility.queryAXTree", .{
            .nodeId = try self.rootId(),
            .accessibleName = expect.name,
            .role = expect.role,
        });
        for (tree.nodes) |node| if (!node.ignored) return true;
        return false;
    }

    pub fn verify(self: Page, expect: Expect) !void {
        const deadline = @min(self.deadline, now() + self.wait_ms);
        while (true) {
            var arena = std.heap.ArenaAllocator.init(self.bm.allocator);
            defer arena.deinit();
            const attempt = self.observationAttempt(arena.allocator(), deadline);
            // Navigation can invalidate the root between the two read calls.
            if (attempt.matches(expect) catch |err| switch (err) {
                error.DialogOpen => return error.DialogOpen,
                else => false,
            }) return;
            if (!try self.pauseUntil(deadline)) return error.PostconditionNotMet;
        }
    }
};

test "browser anchor fallback resolves base URLs, relative paths and fragments only for web destinations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = "https://example.org/nested/list/";
    try std.testing.expectEqualStrings("https://example.org/nested/data.csv?q=1#bar", try resolveWebLink(a, base, "../data.csv?q=1#bar"));
    try std.testing.expectEqualStrings("https://example.org/quote/demo", try resolveWebLink(a, base, "/quote/demo"));
    for ([_]S{ "javascript:alert(1)", "file:///local.csv", "data:text/plain,abc", "https://name@other.example/a", "\\other", "" }) |bad|
        try std.testing.expectError(error.LinkRequired, resolveWebLink(a, base, bad));
}

test "browser refs survive pagination, stay scoped to one tab and expire on navigation" {
    const a = std.testing.allocator;
    var bm = try BrowserManager.init(a, ":memory:", "");
    defer bm.deinit();
    const one = try bm.openTab("a", "about:blank");
    const two = try bm.openTab("b", "about:blank");
    const page = try Page.acquire(&bm, "a", one, a, 0);
    defer page.release();
    const capture = try Page.acquireMode(&bm, "a", one, a, 0, true);
    try std.testing.expectError(error.TabBusy, Page.acquireMode(&bm, "a", one, a, 0, true));
    try std.testing.expectError(error.TabNotFound, Page.acquireMode(&bm, "b", one, a, 0, true));
    try std.testing.expectError(error.InvalidArgs, capture.call(void, "Input.insertText", .{ .text = "x" }));
    capture.release();
    try std.testing.expectError(error.TabBusy, Page.acquire(&bm, "a", one, a, 0));
    try std.testing.expectError(error.TabNotFound, Page.acquire(&bm, "b", one, a, 0));
    const other = try Page.acquire(&bm, "b", two, a, 0);
    defer other.release();
    const refs = &bm.tabs.items[0].refs;
    try refs.publish(a, 49, &.{21});
    try refs.publish(a, 49, &.{22});
    var buf: [32]u8 = undefined;
    const ref = try std.fmt.bufPrint(&buf, "e{x}", .{refKey(49, 21)});
    try std.testing.expectEqual(@as(u32, 21), (try page.resolve(ref)).id);
    try std.testing.expectError(error.StaleRef, other.resolve(ref));
    try refs.publish(a, 50, &.{21});
    try std.testing.expectError(error.StaleRef, page.resolve(ref));
    try bm.navigateTab(one, "https://example.com");
    try std.testing.expectEqual(@as(u32, 0), refs.issued.count());
}

test "browser handoff gates all tabs and expires refs across same-document returns" {
    const t = std.testing;
    const a = t.allocator;
    const transfer = @import("handoff.zig");
    var bm = try BrowserManager.init(a, ":memory:", "");
    defer bm.deinit();
    const first = try bm.openTab("one", "about:blank");
    const second = try bm.openTab("one", "https://example.org/private");
    const other = try bm.openTab("other", "about:blank");
    const reason = "Complete sign-in";
    try t.expectError(error.InvalidArgs, transfer.begin(&bm, "one", first, "\t "));
    try t.expectError(error.InvalidArgs, transfer.begin(&bm, "one", first, "Line\nbreak"));
    const long: [257][3]u8 = @splat("用".*);
    try t.expectError(error.InvalidArgs, transfer.begin(&bm, "one", first, std.mem.asBytes(&long)));
    try t.expectError(error.TabNotFound, transfer.begin(&bm, "one", other, reason));
    const page = try Page.acquire(&bm, "one", second, a, 0);
    const old = page.documentId("same");
    try bm.findTabLocked(second).?.refs.publish(a, old, &.{91});
    try t.expectError(error.TabBusy, transfer.begin(&bm, "one", first, reason));
    page.release();
    const shot = try Page.acquireMode(&bm, "one", second, a, 0, true);
    try t.expectError(error.TabBusy, transfer.begin(&bm, "one", first, reason));
    shot.release();
    const id = try transfer.begin(&bm, "one", first, reason);
    try t.expectError(error.UserInControl, transfer.begin(&bm, "one", second, reason));
    try t.expectError(error.UserInControl, Page.acquire(&bm, "one", second, a, 0));
    try t.expectError(error.UserInControl, Page.acquireMode(&bm, "one", first, a, 0, true));
    try t.expectError(error.UserInControl, bm.openAgentTab("one", "about:blank"));
    const unaffected = try Page.acquire(&bm, "other", other, a, 0);
    unaffected.release();
    try t.expectError(error.NoHandoff, transfer.returnControl(&bm, .{ .thread_id = "other", .handoff_id = &id, .tab_id = other }));
    try t.expectError(error.TabNotFound, transfer.returnControl(&bm, .{ .thread_id = "one", .handoff_id = &id, .tab_id = other }));
    try t.expectError(error.StaleHandoff, transfer.returnControl(&bm, .{ .thread_id = "one", .handoff_id = "invalid", .tab_id = first }));
    const reply = @import("shared").protocol.BrowserReturnControl{ .thread_id = "one", .handoff_id = &id, .tab_id = second };
    try transfer.returnControl(&bm, reply);
    try t.expectError(error.StaleHandoff, transfer.returnControl(&bm, reply));
    var stopping = std.atomic.Value(bool).init(false);
    try t.expectEqual(second, (try transfer.wait(&bm, "one", id, &stopping, false)).returned);
    const fresh = try Page.acquire(&bm, "one", second, a, 0);
    const next = fresh.documentId("same");
    try t.expect(old != next);
    try bm.findTabLocked(second).?.refs.publish(a, next, &.{91});
    var buf: [32]u8 = undefined;
    try t.expectError(error.StaleRef, fresh.resolve(try std.fmt.bufPrint(&buf, "e{x}", .{refKey(old, 91)})));
    fresh.release();
    const replacement = try transfer.begin(&bm, "one", first, "Second step");
    try t.expectError(error.HandoffEnded, transfer.wait(&bm, "one", id, &stopping, false));
    try t.expectError(error.StaleHandoff, transfer.returnControl(&bm, reply));
    try t.expect(bm.closeTab(first));
    try t.expectEqual(second, bm.control.pendingLocked("one").?.tab_id);
    try t.expect(bm.closeTab(second));
    try t.expectError(error.HandoffEnded, transfer.wait(&bm, "one", replacement, &stopping, false));
    try t.expectError(error.NoHandoff, transfer.current(&bm, "one"));
}

test "browser stop invalidates active handles even when a later run uses the same tab" {
    const t = std.testing;
    const a = t.allocator;
    const transfer = @import("handoff.zig");
    var bm = try BrowserManager.init(a, ":memory:", "");
    defer bm.deinit();
    const tab = try bm.openTab("one", "about:blank");
    const other = try bm.openTab("one", "about:blank");
    const id = try transfer.beginForRun(&bm, "one", tab, "Please review", "first");
    const request = @import("shared").protocol.BrowserStopTask{ .thread_id = "one", .handoff_id = &id, .tab_id = tab };
    try transfer.returnControl(&bm, request);
    const previous = try Page.acquire(&bm, "one", other, a, 0);
    try transfer.stopTask(&bm, request, "first");
    try t.expectError(error.BrowserTaskStopped, bm.openAgentTab("one", "about:blank"));
    try t.expectError(error.BrowserTaskStopped, Page.acquireMode(&bm, "one", tab, a, 0, true));
    try t.expectError(error.BrowserTaskStopped, transfer.checkNewRun(&bm, "one", "first"));
    try t.expectError(error.BrowserTaskStopped, transfer.checkNewRun(&bm, "one", ""));
    try bm.navigateTab(tab, "https://example.org/manual");
    try t.expect(bm.closeTab(tab));
    try t.expect(transfer.taskStopped(&bm, "one"));
    try transfer.checkNewRun(&bm, "one", "second");
    try t.expectError(error.BrowserTaskStopped, previous.call(void, "Input.insertText", .{ .text = "late" }));
    try t.expectError(error.BrowserTaskStopped, bm.closeAgentTab(other, previous.control_epoch));
    try t.expectError(error.BrowserTaskStopped, bm.navigateAgentTab(other, "https://example.org/late", previous.control_epoch));
    try t.expectError(error.BrowserTaskStopped, bm.answerAgentDialog(other, 5, false, "", previous.control_epoch));
    previous.release();
    const fresh = try Page.acquire(&bm, "one", other, a, 0);
    defer fresh.release();
    try t.expect(previous.control_epoch != fresh.control_epoch);
    try t.expectEqualStrings("about:blank", bm.findTabLocked(other).?.url);
}

test "standalone browser stop survives tab changes and clears when the user closes the last tab" {
    const t = std.testing;
    const transfer = @import("handoff.zig");
    var bm = try BrowserManager.init(t.allocator, ":memory:", "");
    defer bm.deinit();
    const one = try bm.openTab("task", "about:blank");
    const two = try bm.openTab("task", "about:blank");
    const id = try transfer.begin(&bm, "task", one, "Review");
    try transfer.stopTask(&bm, .{ .thread_id = "task", .tab_id = two, .handoff_id = &id }, "");
    var stopping = std.atomic.Value(bool).init(false);
    try t.expectError(error.BrowserTaskStopped, transfer.wait(&bm, "task", id, &stopping, true));
    try t.expect(bm.closeTab(one));
    try t.expect(transfer.taskStopped(&bm, "task"));
    try t.expect(bm.closeTab(two));
    try t.expect(!transfer.taskStopped(&bm, "task"));
    _ = try bm.openAgentTab("task", "about:blank");
}

test "browser hit testing uses the visible part of a partially clipped quad" {
    const view: Viewport = .{ .clientWidth = 500, .clientHeight = 600, .pageX = 200, .pageY = 5219 };
    const point = try visibleCenter(.{ -100, 580, 40, 580, 40, 640, -100, 640 }, view);
    try std.testing.expectEqual(Point{ .x = 20, .y = 590 }, point);
    try std.testing.expectError(error.NotVisible, visibleCenter(.{ 0, -40, 40, -40, 40, 0, 0, 0 }, view));
}
