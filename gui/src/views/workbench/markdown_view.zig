//! Layout and paint share the same glyph advances so row heights stay valid
//! when a stream adds a fence, table row, or a word that wraps.
const std = @import("std");
const b = @import("mod.zig");
const inline_flow = @import("inline_flow.zig");
const Flow = inline_flow.Flow;
const Style = inline_flow.Style;
const md = b.rich.markdown;
const html = b.rich.html;
const syntax = b.rich.syntax;
const mermaid = b.mermaid_view;
const alpha = b.ui.theme.withAlpha;

const DocScanMeta = struct {
    src_len: usize = 0,
    head_hash: u64 = 0,
    source_sig: u64 = 0,
    has_details: bool = false,
    has_pictures: bool = false,
    has_directives: bool = false,
};

const DocBlockLayoutConfig = struct {
    references: u64,
    width_q: i32,
    base_q: i32,
    line_h_q: i32,
    scale_q: u16,
    font_sig: u32,
    trim_trailing_gap: bool,
    windowed: bool,
};

const DocBlockLayout = struct {
    cfg: DocBlockLayoutConfig,
    dark: bool,
    code_header_h: f32,
    doc_sig: u64 = 0,
    settled_blocks: usize = 0,
    settled_src_end: usize = 0,
    settled_prefix_sig: u64 = 0,
    settled_last_kind: md.BlockKind = .paragraph,
    offsets: std.ArrayList(f32) = .empty,
    // Only large replies allocate this. A true bit marks a provisional
    // height in the middle of the document, never a cached glyph layout.
    estimated: std.ArrayList(bool) = .empty,
    has_dynamic: bool = false,
    touched: u64 = 0,

    fn deinit(self: *DocBlockLayout, a: std.mem.Allocator) void {
        self.offsets.deinit(a);
        self.estimated.deinit(a);
    }

    fn retainedBytes(self: *const DocBlockLayout) usize {
        return self.offsets.capacity * @sizeOf(f32) + self.estimated.capacity * @sizeOf(bool);
    }

    // Only call after validating the settled block range. The offset index
    // stores no ink. Visible flows still use themeSignature to refresh colors.
    fn reuseGeometry(self: *DocBlockLayout, c: *const b.C, doc: *const md.Document) bool {
        // Dark mode can select a different picture or Mermaid bitmap.
        if (self.has_dynamic and self.dark != c.palette.dark) return false;
        self.dark = c.palette.dark;
        const header_h = codeHeaderHeight(lightSpring(c));
        if (self.code_header_h != header_h) {
            // Only ordinary fences change their header height in light FireFly.
            // Adjust downstream offsets once, without shaping intervening prose.
            var shift: f32 = 0;
            for (doc.blocks[0..self.settled_blocks], 1..) |block, i| {
                if (block.kind == .code_block and !block.is_mermaid) shift += header_h - self.code_header_h;
                if (shift != 0) self.offsets.items[i] += shift;
            }
            self.code_header_h = header_h;
        }
        return true;
    }

    // The windowed index already holds provisional heights. A thumbnail
    // becoming ready is handled by paintKnownBlocks near the viewport, just
    // like a resolved wrap. Rebuilding here would discard prior corrections
    // and remeasure the entire reply every time its live tail grows.
    fn reusableForMeasure(self: *const DocBlockLayout) bool {
        return !self.has_dynamic or self.estimated.items.len != 0;
    }

    fn matchesPrefix(self: *const DocBlockLayout, cfg: DocBlockLayoutConfig, doc: *const md.Document, max_settled: usize) bool {
        if (!std.meta.eql(self.cfg, cfg)) return false;
        if (self.settled_blocks == 0 or self.settled_blocks > max_settled) return false;
        if (self.offsets.items.len < self.settled_blocks + 1) return false;
        const last_block = doc.blocks[self.settled_blocks - 1];
        if (last_block.source.end != self.settled_src_end or last_block.kind != self.settled_last_kind) return false;
        if (self.settled_src_end > doc.source.len) return false;
        return prefixSignature(doc.source[0..self.settled_src_end]) == self.settled_prefix_sig;
    }
};

fn docLayoutSig(doc: *const md.Document) u64 {
    // The document cache is byte-bounded. Scrolling offscreen may evict a
    // long reply while its much smaller block-height index is still useful.
    const lengths = [_]usize{ doc.blocks.len, doc.spans.len };
    return std.hash.Wyhash.hash(doc.sourceSignature(), std.mem.asBytes(&lengths));
}

const CachedCodeLine = struct {
    start: usize,
    end: usize,
    tokens: []const syntax.Token,
};

const StreamingCodeState = struct {
    arena: std.heap.ArenaAllocator,
    lang: syntax.Language = .plain,
    settled_bytes: usize = 0,
    prefix_hash: u64 = 0,
    line_state: syntax.LineState = .{},
    lines: std.ArrayList(CachedCodeLine) = .empty,
    flow: *inline_flow.StreamingFlow,
    layout_line_builds: usize = 0,
    touched: u64 = 0,

    fn create(a: std.mem.Allocator) !*StreamingCodeState {
        const self = try a.create(StreamingCodeState);
        errdefer a.destroy(self);
        const flow = try inline_flow.StreamingFlow.create(a, 19);
        self.* = .{
            .arena = std.heap.ArenaAllocator.init(a),
            .flow = flow,
        };
        return self;
    }
    fn ensureUniqueFlow(self: *StreamingCodeState, a: std.mem.Allocator) !void {
        if (self.flow.refs <= 1) return;
        const fresh = try inline_flow.StreamingFlow.create(a, self.flow.line);
        self.flow.release();
        self.flow = fresh;
    }
    fn reset(self: *StreamingCodeState, a: std.mem.Allocator, lang: syntax.Language) !void {
        _ = self.arena.reset(.retain_capacity);
        self.lines.clearRetainingCapacity();
        self.lang = lang;
        self.settled_bytes = 0;
        self.prefix_hash = 0;
        self.line_state = .{};
        try self.ensureUniqueFlow(a);
        self.flow.resetLayout(null, 19);
    }
    fn destroy(self: *StreamingCodeState, a: std.mem.Allocator) void {
        self.flow.release();
        self.lines.deinit(a);
        self.arena.deinit();
        a.destroy(self);
    }
};

fn prefixSignature(bytes: []const u8) u64 {
    if (bytes.len <= 64) return std.hash.Wyhash.hash(0x51a9c0de, bytes);
    var h = std.hash.Wyhash.init(0x51a9c0de);
    h.update(bytes[0..32]);
    h.update(bytes[bytes.len - 32 ..]);
    h.update(std.mem.asBytes(&bytes.len));
    return h.final();
}

fn scanSliceFlags(slice: []const u8) struct { details: bool, pictures: bool, directives: bool } {
    return .{
        .details = std.ascii.findIgnoreCase(slice, "<details") != null,
        .pictures = std.ascii.findIgnoreCase(slice, "<picture") != null or std.ascii.findIgnoreCase(slice, "<img") != null,
        .directives = std.ascii.findIgnoreCase(slice, ":codex-") != null or std.ascii.findIgnoreCase(slice, ":file-citation") != null,
    };
}

/// Optional lifetime for diagram choices across virtualized rows. A custom host can
/// install a one-shot wake callback (deadline in UiContext.now seconds).
pub const MarkdownState = struct {
    source_blocks: std.AutoHashMapUnmanaged(u64, void) = .empty,
    details_open: std.AutoHashMapUnmanaged(u64, bool) = .empty,
    mermaid_requested: std.AutoHashMapUnmanaged(u64, void) = .empty,
    fragments: std.AutoHashMapUnmanaged(u64, *md.Document) = .empty,
    flow_cache: std.AutoHashMapUnmanaged(u64, *inline_flow.CachedFlow) = .empty,
    flow_order: std.DoublyLinkedList = .{},
    flow_bytes: usize = 0,
    doc_scans: std.AutoHashMapUnmanaged(u64, DocScanMeta) = .empty,
    doc_layouts: std.AutoHashMapUnmanaged(u64, DocBlockLayout) = .empty,
    code_tokens: std.AutoHashMapUnmanaged(u64, *StreamingCodeState) = .empty,
    code_indexes: std.AutoHashMapUnmanaged(u64, CodeIndex) = .empty,
    table_indexes: std.AutoHashMapUnmanaged(u64, TableIndex) = .empty,
    prose_indexes: std.AutoHashMapUnmanaged(u64, *inline_flow.ProseIndex) = .empty,
    prose_bytes: usize = 0,
    prose_streams: std.AutoHashMapUnmanaged(u64, *inline_flow.StreamingProseCache) = .empty,
    streaming_key: ?u64 = null,
    wake_at: ?*const fn (*b.C, f64) void = null,

    const flow_budget = 2 << 20;

    pub fn clearFlowCache(self: *MarkdownState) void {
        var it = self.flow_cache.valueIterator();
        while (it.next()) |cf| cf.*.release();
        self.flow_cache.clearRetainingCapacity();
        self.flow_order = .{};
        self.flow_bytes = 0;
        var indexes = self.prose_indexes.valueIterator();
        while (indexes.next()) |index| index.*.release();
        self.prose_indexes.clearRetainingCapacity();
        self.prose_bytes = 0;
    }
    fn clearDocLayouts(self: *MarkdownState, allocator: std.mem.Allocator) void {
        var it = self.doc_layouts.valueIterator();
        while (it.next()) |dl| dl.deinit(allocator);
        self.doc_layouts.clearRetainingCapacity();
    }
    // Geometry can be reused when a parsed reply is evicted and reloaded.
    // Keep it through a scroll, then bound the independent offset arrays at
    // rest. The current viewport must still resume at exactly the same height.
    pub fn trimColdLayouts(self: *MarkdownState, a: std.mem.Allocator, serial: u64, budget: usize) void {
        var bytes: usize = 0;
        var layouts = self.doc_layouts.valueIterator();
        while (layouts.next()) |layout| bytes += layout.retainedBytes();
        while (bytes > budget) {
            var victim: ?u64 = null;
            var oldest = serial;
            var it = self.doc_layouts.iterator();
            while (it.next()) |entry| {
                if (entry.value_ptr.touched >= oldest) continue;
                oldest = entry.value_ptr.touched;
                victim = entry.key_ptr.*;
            }
            const key = victim orelse break;
            var gone = self.doc_layouts.fetchRemove(key).?;
            bytes -= gone.value.retainedBytes();
            gone.value.deinit(a);
            _ = self.doc_scans.remove(key);
        }
    }
    fn clearCodeTokens(self: *MarkdownState, allocator: std.mem.Allocator) void {
        var it = self.code_tokens.valueIterator();
        while (it.next()) |st| st.*.destroy(allocator);
        self.code_tokens.clearRetainingCapacity();
        self.clearCodeIndexes(allocator);
    }
    fn clearCodeIndexes(self: *MarkdownState, allocator: std.mem.Allocator) void {
        var it = self.code_indexes.valueIterator();
        while (it.next()) |index| index.pages.deinit(allocator);
        self.code_indexes.clearRetainingCapacity();
    }
    fn clearTableIndexes(self: *MarkdownState, allocator: std.mem.Allocator) void {
        var it = self.table_indexes.valueIterator();
        while (it.next()) |index| index.rows.deinit(allocator);
        self.table_indexes.clearRetainingCapacity();
    }
    fn removeProseIndex(self: *MarkdownState, key: u64) void {
        const entry = self.prose_indexes.fetchRemove(key) orelse return;
        self.prose_bytes -= entry.value.retainedBytes();
        entry.value.release();
    }
    fn oldestProseIndex(self: *MarkdownState) ?u64 {
        var it = self.prose_indexes.iterator();
        var oldest = it.next() orelse return null;
        while (it.next()) |entry| {
            if (entry.value_ptr.*.touched < oldest.value_ptr.*.touched) oldest = entry;
        }
        return oldest.key_ptr.*;
    }
    fn clearProseStreams(self: *MarkdownState) void {
        var it = self.prose_streams.valueIterator();
        while (it.next()) |ps| ps.*.destroy();
        self.prose_streams.clearRetainingCapacity();
    }
    fn unlinkFlow(self: *MarkdownState, flow: *inline_flow.CachedFlow) void {
        self.flow_order.remove(&flow.cache_node);
        self.flow_bytes -= flow.cache_bytes;
        flow.release();
    }
    fn oldestFlow(self: *MarkdownState) ?*inline_flow.CachedFlow {
        const node = self.flow_order.first orelse return null;
        return @fieldParentPtr("cache_node", node);
    }
    fn evictFlow(self: *MarkdownState, flow: *inline_flow.CachedFlow) void {
        const removed = self.flow_cache.remove(flow.cache_id);
        std.debug.assert(removed);
        self.unlinkFlow(flow);
    }
    pub fn trimStaleFlows(self: *MarkdownState, current_serial: u64, max_age: u64) void {
        while (self.oldestFlow()) |flow| {
            if (current_serial -| flow.touched <= max_age and self.flow_bytes <= flow_budget) break;
            self.evictFlow(flow);
        }
        while (self.oldestProseIndex()) |key| {
            if (current_serial -| self.prose_indexes.get(key).?.touched <= max_age) break;
            self.removeProseIndex(key);
        }
    }
    pub fn clearFragments(self: *MarkdownState, allocator: std.mem.Allocator) void {
        var it = self.fragments.valueIterator();
        while (it.next()) |ptr| {
            ptr.*.deinit();
            allocator.destroy(ptr.*);
        }
        self.fragments.clearRetainingCapacity();
        self.doc_scans.clearRetainingCapacity();
        self.clearDocLayouts(allocator);
        self.clearTableIndexes(allocator);
        self.clearCodeTokens(allocator);
        self.clearProseStreams();
        self.clearFlowCache();
    }
    pub fn deinit(self: *MarkdownState, allocator: std.mem.Allocator) void {
        self.clearFragments(allocator);
        self.fragments.deinit(allocator);
        self.flow_cache.deinit(allocator);
        self.doc_scans.deinit(allocator);
        self.doc_layouts.deinit(allocator);
        self.code_tokens.deinit(allocator);
        self.code_indexes.deinit(allocator);
        self.table_indexes.deinit(allocator);
        self.prose_indexes.deinit(allocator);
        self.prose_streams.deinit(allocator);
        self.source_blocks.deinit(allocator);
        self.details_open.deinit(allocator);
        self.mermaid_requested.deinit(allocator);
        self.* = .{};
    }

    fn docScan(self: *MarkdownState, allocator: std.mem.Allocator, key: u64, doc: *const md.Document) DocScanMeta {
        const src = doc.source;
        const sig = doc.sourceSignature();
        const head_len = @min(src.len, 32);
        const head_hash = std.hash.Wyhash.hash(0x2d0c5ca4, src[0..head_len]);
        if (self.doc_scans.getPtr(key)) |meta| {
            if (meta.src_len == src.len and meta.source_sig == sig) return meta.*;
            if (src.len > meta.src_len and meta.src_len >= 32 and meta.head_hash == head_hash) {
                const tail_start = meta.src_len -| 16;
                const flags = scanSliceFlags(src[tail_start..]);
                meta.src_len = src.len;
                meta.source_sig = sig;
                meta.has_details = meta.has_details or flags.details;
                meta.has_pictures = meta.has_pictures or flags.pictures;
                meta.has_directives = meta.has_directives or flags.directives;
                return meta.*;
            }
        }
        const flags = scanSliceFlags(src);
        const next = DocScanMeta{
            .src_len = src.len,
            .head_hash = head_hash,
            .source_sig = sig,
            .has_details = flags.details,
            .has_pictures = flags.pictures,
            .has_directives = flags.directives,
        };
        if (self.doc_scans.count() >= 512 and !self.doc_scans.contains(key)) {
            self.doc_scans.clearRetainingCapacity();
        }
        self.doc_scans.put(allocator, key, next) catch {};
        return next;
    }
};

fn selectionActive(c: *const b.C) bool {
    return c.selection.needsOffscreenBlocks();
}

fn themeSignature(c: *const b.C, prose: Ink) u64 {
    var h = std.hash.Wyhash.init(0x517cc1b727220a95);
    h.update(&.{ @intFromBool(c.palette.dark), @backingInt(c.palette.preset) });
    h.update(std.mem.asBytes(&prose));
    h.update(std.mem.asBytes(&c.palette.text));
    h.update(std.mem.asBytes(&c.palette.accent));
    h.update(std.mem.asBytes(&c.palette.accent2));
    h.update(std.mem.asBytes(&c.palette.info));
    h.update(std.mem.asBytes(&c.palette.ok_text));
    h.update(std.mem.asBytes(&c.palette.wait_accent));
    h.update(std.mem.asBytes(&c.palette.fail_accent));
    h.update(std.mem.asBytes(&c.palette.inline_code_fg));
    return h.final();
}

fn makeFlowCacheKey(c: *const b.C, area_w: f32, line: f32, content_hash: u64, prose: Ink) inline_flow.CacheKey {
    const sans, const mono = c.text.fontKeys();
    return .{
        .width_q = @intFromFloat(@round(@max(0, area_w) * 4)),
        .line_q = @intFromFloat(@round(@max(0, line) * 4)),
        .scale_q = @intFromFloat(std.math.clamp(@round(c.scale * 16), 1, 65535)),
        .font_sig = (@as(u32, sans) << 16) | mono,
        .content_hash = content_hash,
        .theme_sig = themeSignature(c, prose),
    };
}

fn lookupCachedFlow(c: *b.C, state: ?*MarkdownState, cache_id: u64, ck: inline_flow.CacheKey, serial: u64) ?*inline_flow.CachedFlow {
    const s = state orelse return null;
    if (s.flow_cache.get(cache_id)) |entry| {
        if (std.meta.eql(entry.key, ck)) {
            entry.touched = serial;
            if (s.flow_order.last != &entry.cache_node) {
                s.flow_order.remove(&entry.cache_node);
                s.flow_order.append(&entry.cache_node);
            }
            if (c.profiler.enabled) c.profiler.current_work.flow_hits +|= 1;
            return entry;
        }
    }
    if (c.profiler.enabled) c.profiler.current_work.flow_misses +|= 1;
    return null;
}

fn insertCachedFlow(state: ?*MarkdownState, allocator: std.mem.Allocator, cache_id: u64, next: *inline_flow.CachedFlow, serial: u64) !?*inline_flow.CachedFlow {
    const s = state orelse {
        next.release();
        return null;
    };
    const slot = s.flow_cache.getOrPut(allocator, cache_id) catch |err| {
        next.release();
        return err;
    };
    if (slot.found_existing) s.unlinkFlow(slot.value_ptr.*);
    slot.value_ptr.* = next;
    next.touched = serial;
    next.cache_id = cache_id;
    next.cache_bytes = next.retainedBytes();
    s.flow_bytes += next.cache_bytes;
    s.flow_order.append(&next.cache_node);
    // A paint retains its own reference for selection. An unpainted result is
    // borrowed until the next cache mutation. Keep even a single oversized
    // block through its paint, then discard it on the next insert or idle trim.
    while (s.flow_cache.count() > 1 and
        (s.flow_bytes > MarkdownState.flow_budget or s.flow_cache.count() > 2048))
    {
        s.evictFlow(s.oldestFlow().?);
    }
    return next;
}

fn storeCachedFlow(state: ?*MarkdownState, allocator: std.mem.Allocator, cache_id: u64, flow: *const Flow, ck: inline_flow.CacheKey, serial: u64) !?*inline_flow.CachedFlow {
    if (state == null) return null;
    const next = try flow.toCached(allocator, ck, serial);
    return insertCachedFlow(state, allocator, cache_id, next, serial);
}
const rect = b.rect;
const Ink = b.w.Color;
pub const ProseOptions = struct {
    anchor: ?*f32 = null,
    // The chat list can compensate when a newly visible block changes size.
    // Other consumers (bubbles, disclosures, previews) require exact bounds.
    windowed: bool = false,
    reveal: ?*const @import("stream_pacer.zig").StreamReveal = null,
    streaming: bool = false,
    context: @import("stream_pacer.zig").Context = .prose,
    offset: usize = 0,
    projection: ?*const inline_flow.Projection = null,
    line_height: f32 = 1.64,
    trim_trailing_gap: bool = false,

    fn bind(opts: ProseOptions, flow: *Flow, start: usize) void {
        flow.projection = opts.projection;
        flow.reveal = if (flow.draw) opts.reveal else null;
        flow.stream_context = opts.context;
        flow.source_cursor = opts.offset + start;
    }

    fn blockSettled(opts: ProseOptions, block_source_end: usize) bool {
        const track = opts.reveal orelse return true;
        const pos = opts.offset + block_source_end;
        const orig_end = if (opts.projection) |proj| proj.original(pos) else pos;
        return orig_end <= track.settledPrefix();
    }

    fn blockCanCache(opts: ProseOptions, block_source_end: usize, is_last: bool) bool {
        // Never insert the actively growing last block into `flow_cache` (even during
        // `measureLiveTail` where `reveal == null`): it changes every frame and would
        // churn the allocator and evict settled blocks.
        if (opts.streaming and is_last) return false;
        return opts.blockSettled(block_source_end);
    }
};

pub fn isLocalWebPreviewPath(path: []const u8) bool {
    const ext = std.fs.path.extension(path);
    for ([_][]const u8{ ".html", ".htm", ".xhtml", ".svg" }) |cand| {
        if (std.ascii.eqlIgnoreCase(ext, cand)) return true;
    }
    return false;
}

pub fn isLocalImagePath(path: []const u8) bool {
    const ext = std.fs.path.extension(path);
    for ([_][]const u8{ ".png", ".jpg", ".jpeg", ".webp", ".gif", ".bmp", ".svg" }) |cand| {
        if (std.ascii.eqlIgnoreCase(ext, cand)) return true;
    }
    return false;
}

pub fn isSafeImageUrl(raw: []const u8) bool {
    const url = std.mem.trim(u8, raw, " \t\r\n");
    if (url.len == 0) return false;
    if (std.ascii.startsWithIgnoreCase(url, "javascript:") or
        std.ascii.startsWithIgnoreCase(url, "vbscript:") or
        std.ascii.startsWithIgnoreCase(url, "data:") or
        std.ascii.startsWithIgnoreCase(url, "http://"))
        return false;
    if (std.ascii.startsWithIgnoreCase(url, "https://")) {
        const rest = url[8..];
        const host_end = std.mem.indexOfAny(u8, rest, "/:?#") orelse rest.len;
        const host = rest[0..host_end];
        if (host.len == 0 or std.mem.indexOfScalar(u8, rest[0..host_end], '@') != null) return false;
        if (std.ascii.eqlIgnoreCase(host, "localhost") or
            std.ascii.endsWithIgnoreCase(host, ".localhost") or
            std.ascii.endsWithIgnoreCase(host, ".local") or
            std.ascii.endsWithIgnoreCase(host, ".internal") or
            std.mem.startsWith(u8, host, "127.") or
            std.mem.startsWith(u8, host, "10.") or
            std.mem.startsWith(u8, host, "192.168.") or
            std.mem.startsWith(u8, host, "169.254.") or
            std.mem.startsWith(u8, host, "[::1]"))
            return false;
        return true;
    }
    const target = fileTarget(url) orelse return false;
    return isLocalImagePath(target);
}

pub const FileLocation = struct {
    path: []const u8,
    first: usize = 0,
    last: usize = 0,
};

fn sourceNumber(raw: []const u8) ?usize {
    if (raw.len == 0) return null;
    for (raw) |ch| if (!std.ascii.isDigit(ch)) return null;
    return std.fmt.parseInt(u32, raw, 10) catch null;
}

/// Split :line[:column] on the raw path so encoded colons stay literal.
/// A bare scheme like javascript:123 must never turn into a local file.
pub fn fileLocation(url: []const u8) ?FileLocation {
    const scheme = std.ascii.startsWithIgnoreCase(url, "file://");
    const end = std.mem.findAny(u8, url, "#?") orelse url.len;
    var path = url[if (scheme) @as(usize, 7) else 0..end];
    if (path.len == 0 or (!scheme and std.mem.startsWith(u8, path, "//"))) return null;
    var first: usize = 0;
    for (0..2) |_| {
        const i = std.mem.lastIndexOfScalar(u8, path, ':') orelse break;
        if (std.mem.findAny(u8, path[0..i], "/\\.") == null) break;
        first = sourceNumber(path[i + 1 ..]) orelse break;
        path = path[0..i];
    }
    if (!scheme) {
        if (std.mem.indexOfScalar(u8, path, ':')) |i| {
            if (!(i == 1 and std.ascii.isAlphabetic(path[0]) and path.len > 2 and (path[2] == '/' or path[2] == '\\'))) return null;
        }
    }
    var last = first;
    if (std.mem.find(u8, url[end..], "#L")) |i| {
        var range = std.mem.splitScalar(u8, url[end + i + 2 ..], '-');
        if (sourceNumber(range.first())) |line| {
            first = line;
            last = if (range.next()) |to| sourceNumber(std.mem.trimStart(u8, to, "L")) orelse first else first;
        }
    }
    return .{ .path = path, .first = first, .last = last };
}

pub fn fileTarget(url: []const u8) ?[]const u8 {
    return (fileLocation(url) orelse return null).path;
}

fn isAbsoluteNormalized(path: []const u8) bool {
    if (path.len == 0) return false;
    if (path[0] == '/') return true;
    return path.len >= 3 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and path[2] == '/';
}

fn hasParentSegment(path: []const u8) bool {
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return true;
    }
    return false;
}

fn decodeLocalFileUrl(a: std.mem.Allocator, url: []const u8) ![]const u8 {
    const raw = fileTarget(url) orelse return error.InvalidFilePath;
    var decoded = std.Uri.percentDecodeInPlace(try a.dupe(u8, raw));
    // Normalize encoded separators before checking containment, including
    // Windows paths pasted into a conversation viewed on a Unix host.
    for (decoded) |*ch| if (ch.* == '\\') {
        ch.* = '/';
    };
    if (std.ascii.startsWithIgnoreCase(url, "file://")) {
        if (std.ascii.startsWithIgnoreCase(decoded, "localhost/")) decoded = decoded["localhost".len..];
        if (decoded.len > 3 and decoded[0] == '/' and std.ascii.isAlphabetic(decoded[1]) and decoded[2] == ':' and decoded[3] == '/') {
            decoded = decoded[1..];
        } else if (decoded.len > 0 and decoded[0] != '/') {
            return error.FileOutsideWorkspace;
        }
    }
    if (std.mem.indexOfAny(u8, decoded, "\x00\r\n") != null or !std.unicode.utf8ValidateSlice(decoded)) return error.InvalidFilePath;
    if (std.mem.startsWith(u8, decoded, "//")) return error.FileOutsideWorkspace;
    if (@import("builtin").os.tag == .windows and std.mem.indexOfScalar(u8, decoded, '"') != null) return error.InvalidFilePath;
    if (std.mem.startsWith(u8, decoded, "~/")) {
        const home = std.c.getenv(if (@import("builtin").os.tag == .windows) "USERPROFILE" else "HOME") orelse return error.InvalidFilePath;
        const resolved = try std.fs.path.resolveAlloc(a, &.{ std.mem.span(home), std.mem.trimStart(u8, decoded[2..], "/") });
        for (resolved) |*ch| if (ch.* == '\\') {
            ch.* = '/';
        };
        return resolved;
    }
    return decoded;
}

/// A user click authorizes viewing this one local path. Inline image loading
/// still uses externalFile and requires a registered project.
pub fn clickedFile(a: std.mem.Allocator, root: []const u8, url: []const u8) ![]const u8 {
    const path = try decodeLocalFileUrl(a, url);
    if (std.fs.path.isAbsolute(path)) return std.fs.path.resolveAlloc(a, &.{path});
    if (isAbsoluteNormalized(path) or std.mem.indexOfScalar(u8, path, ':') != null) return error.InvalidFilePath;
    if (!std.fs.path.isAbsolute(root)) return error.NoActiveProject;
    return std.fs.path.resolveAlloc(a, &.{ root, path });
}

fn relativeInsideRoot(a: std.mem.Allocator, root: []const u8, decoded: []const u8) !?[]const u8 {
    if (root.len == 0) return null;
    const path = try std.fs.path.relativeAlloc(a, root, null, root, decoded);
    for (path) |*ch| if (ch.* == '\\') {
        ch.* = '/';
    };
    if (path.len != 0 and !std.fs.path.isAbsolute(path) and !b.same(path, "..") and !std.mem.startsWith(u8, path, "../")) {
        return path;
    }
    // On case-insensitive filesystems (macOS APFS / Windows NTFS), a link may
    // differ only in letter case from the saved workspace root.
    const case_insensitive = @import("builtin").os.tag == .macos or @import("builtin").os.tag == .windows;
    if (case_insensitive and isAbsoluteNormalized(decoded) and !hasParentSegment(decoded)) {
        const norm_root_buf = try a.dupe(u8, root);
        for (norm_root_buf) |*ch| if (ch.* == '\\') {
            ch.* = '/';
        };
        const norm_root = std.mem.trimEnd(u8, norm_root_buf, "/");
        if (norm_root.len > 0 and isAbsoluteNormalized(norm_root) and decoded.len > norm_root.len and
            std.ascii.eqlIgnoreCase(decoded[0..norm_root.len], norm_root) and decoded[norm_root.len] == '/')
        {
            const sub = std.mem.trimStart(u8, decoded[norm_root.len + 1 ..], "/");
            if (sub.len > 0 and !hasParentSegment(sub)) return try a.dupe(u8, sub);
        }
    }
    return null;
}

/// Chat file links are URLs. Resolve them once in the same worktree for the
/// preview, editor, system viewer and file manager. The result is relative
/// to root and uses the forward slashes expected by workspace RPCs.
pub fn workspaceFile(a: std.mem.Allocator, root: []const u8, url: []const u8) ![]const u8 {
    return workspaceFileWithFolders(a, root, &.{}, url);
}

/// Resolve a chat file link relative to `root`, or map an explicit absolute
/// path inside any bound multi-folder Workspace directory to `<Alias>/<rel>`.
pub fn workspaceFileWithFolders(a: std.mem.Allocator, root: []const u8, folders: []const b.p.WorkspaceFolder, url: []const u8) ![]const u8 {
    const decoded = try decodeLocalFileUrl(a, url);
    if (root.len == 0) return error.NoActiveProject;
    if (try relativeInsideRoot(a, root, decoded)) |rel| return rel;
    if (isAbsoluteNormalized(decoded) and !hasParentSegment(decoded)) {
        for (folders) |folder| {
            if (folder.Path.len == 0 or folder.Alias.len == 0) continue;
            if (try relativeInsideRoot(a, folder.Path, decoded)) |sub| {
                return try std.fmt.allocPrint(a, "{s}/{s}", .{ folder.Alias, sub });
            }
        }
    }
    return error.FileOutsideWorkspace;
}

pub const ExternalFile = struct {
    path: []const u8,
    project_root_len: usize = 0,

    // Check symlinks at open time, off the render thread for image previews.
    pub fn checkedPath(file: ExternalFile, a: std.mem.Allocator, io: std.Io) ![]const u8 {
        if (file.project_root_len == 0) return file.path;
        const cwd = std.Io.Dir.cwd();
        const root = try cwd.realPathFileAlloc(io, file.path[0..file.project_root_len], a);
        const target = try cwd.realPathFileAlloc(io, file.path, a);
        const sub = try std.fs.path.relativeAlloc(a, root, null, root, target);
        if (sub.len == 0 or std.fs.path.isAbsolute(sub) or b.same(sub, "..") or
            std.mem.startsWith(u8, sub, ".." ++ std.fs.path.sep_str)) return error.FileOutsideWorkspace;
        return target;
    }
};

fn underProject(a: std.mem.Allocator, root: []const u8, path: []const u8) !?ExternalFile {
    if (!std.fs.path.isAbsolute(root)) return null;
    const sub = try relativeInsideRoot(a, root, path) orelse return null;
    const base = try std.fs.path.resolveAlloc(a, &.{root});
    return .{ .path = try std.fs.path.resolveAlloc(a, &.{ base, sub }), .project_root_len = base.len };
}

/// Resolve relative links from the active worktree only. Outside it, only
/// registered destinations can be reached without an explicit absolute path.
pub fn externalFile(a: std.mem.Allocator, root: []const u8, projects: []const b.p.Project, url: []const u8) !ExternalFile {
    const decoded = try decodeLocalFileUrl(a, url);
    const absolute = isAbsoluteNormalized(decoded);
    const path = if (absolute) blk: {
        if (!std.fs.path.isAbsolute(decoded) or hasParentSegment(decoded)) return error.FileOutsideWorkspace;
        break :blk decoded;
    } else blk: {
        if (!std.fs.path.isAbsolute(root) or std.mem.indexOfScalar(u8, decoded, ':') != null) return error.FileOutsideWorkspace;
        break :blk try std.fs.path.resolveAlloc(a, &.{ root, decoded });
    };
    for (projects) |proj| {
        if (try underProject(a, proj.Path, path)) |file| return file;
        for (proj.Folders orelse &.{}) |folder| {
            if (try underProject(a, folder.Path, path)) |file| return file;
        }
    }
    if (!absolute) return error.FileOutsideWorkspace;
    return .{ .path = try std.fs.path.resolveAlloc(a, &.{path}) };
}

fn fileLabel(c: *b.C, path: []const u8, label: []const u8) ![]const u8 {
    const encoded = if (std.mem.findLastAny(u8, path, "/\\")) |i| path[i + 1 ..] else path;
    const filename = if (std.mem.indexOfScalar(u8, encoded, '%') != null) blk: {
        const decoded = std.Uri.percentDecodeInPlace(try c.temp().dupe(u8, encoded));
        break :blk if (std.unicode.utf8ValidateSlice(decoded)) decoded else encoded;
    } else encoded;
    return if (std.mem.startsWith(u8, label, filename) and filename.len > 0) label else b.fallback(filename, label);
}

fn spans(flow: *Flow, doc: *const md.Document, range: md.Range, size: f32, weight: b.w.FontWeight, prose: Ink, opts: ProseOptions) !void {
    const c = flow.f.c;
    var prev_file: ?md.Text = null;
    for (range.slice(doc.spans), range.start..) |span, index| {
        const url = if (span.url) |ref| doc.text(ref) else null;
        const control = b.w.childId(flow.key, index);
        if (flow.reveal != null) {
            if (span.text.buffer == .source) {
                flow.source_cursor = opts.offset + span.text.range.start;
            } else {
                // Joined quote/list lines omit their Markdown prefixes.
                const from = @min(doc.source.len, flow.source_cursor - opts.offset);
                if (std.mem.indexOfPos(u8, doc.source, from, doc.text(span.text))) |at| flow.source_cursor = opts.offset + at;
            }
        }
        if (span.url) |ref| {
            if (fileTarget(url.?)) |path| {
                if (prev_file == null or !std.meta.eql(prev_file.?, ref)) {
                    const preview_web = isLocalWebPreviewPath(path);
                    try flow.run(try fileLabel(c, path, doc.text(span.text)), .{ .size = size * 0.90, .weight = .medium, .file = path, .url = url, .preview_web = preview_web, .control = control }, c.palette.text);
                }
                prev_file = ref;
                continue;
            }
        }
        prev_file = null;
        const code = span.kind == .code;
        const style = Style{
            .size = if (code) size * 0.875 else size,
            .weight = if (span.style.strong or span.kind == .strong) .semibold else weight,
            .italic = span.style.emphasis or span.kind == .emphasis,
            .strike = span.style.strikethrough or span.kind == .strikethrough,
            .mono = code,
            .tnum = code,
            .code = code,
            .underline = url != null,
            .url = url,
            .control = control,
        };
        const bytes = switch (span.kind) {
            .soft_break => " ",
            .hard_break => "\n",
            else => doc.text(span.text),
        };
        try flow.run(bytes, style, if (code) c.palette.inline_code_fg else if (url != null) c.palette.info else prose);
    }
}
pub fn tokenInk(c: *b.C, kind: syntax.TokenKind) Ink {
    return c.palette.codeInk(kind);
}
fn mermaidLine(flow: *Flow, line: []const u8) !void {
    var i: usize = 0;
    while (i < line.len) {
        const start = i;
        const ch = line[i];
        i += 1;
        const kind: syntax.TokenKind = if (std.mem.startsWith(u8, line[start..], "%%")) k: {
            i = line.len;
            break :k .comment;
        } else if (ch == '"' or ch == '|') k: {
            while (i < line.len) {
                const end = line[i] == ch and line[i - 1] != '\\';
                i += 1;
                if (end) break;
            }
            break :k .string;
        } else if (std.mem.indexOfScalar(u8, "-=.><", ch) != null) k: {
            while (i < line.len and std.mem.indexOfScalar(u8, "-=.><", line[i]) != null) i += 1;
            break :k .keyword;
        } else if (std.ascii.isAlphanumeric(ch) or ch >= 128 or ch == '_') k: {
            while (i < line.len and (std.ascii.isAlphanumeric(line[i]) or line[i] >= 128 or line[i] == '_')) i += 1;
            const word = line[start..i];
            for ([_][]const u8{ "flowchart", "graph", "sequenceDiagram", "subgraph", "end", "participant", "actor", "as", "LR", "RL", "TD", "BT", "TB" }) |kw| if (b.same(word, kw)) break :k .keyword;
            break :k .type_name;
        } else .plain;
        try flow.run(line[start..i], .{ .mono = true, .tnum = true, .size = 12.5 }, tokenInk(flow.f.c, kind));
    }
}
const PreparedCode = union(enum) {
    cached: *inline_flow.CachedFlow,
    window: struct {
        selection: inline_flow.SelectionWindow,
        area: b.R,
        cached: ?*inline_flow.CachedFlow = null,
        live: ?Flow = null,
    },
    streaming: struct {
        flow: *inline_flow.StreamingFlow,
        tail: ?Flow = null,
        tail_byte_offset: usize = 0,
        src: []const u8,
        source_base: usize = 0,
        reveal: ?*const @import("stream_pacer.zig").StreamReveal = null,
        projection: ?*const inline_flow.Projection = null,
        height: f32 = 0,
    },
    live: Flow,
};

fn emitCoalescedTokens(flow: *Flow, c: *b.C, line: []const u8, tokens: []const syntax.Token, style: Style) !void {
    if (tokens.len == 0) return;
    var seg_start: usize = tokens[0].start;
    var seg_end: usize = tokens[0].start + tokens[0].len;
    var seg_ink = tokenInk(c, tokens[0].kind);
    for (tokens[1..]) |tok| {
        const ink = tokenInk(c, tok.kind);
        if (tok.start == seg_end and std.meta.eql(ink, seg_ink)) {
            seg_end = tok.start + tok.len;
        } else {
            try flow.run(line[seg_start..seg_end], style, seg_ink);
            seg_start = tok.start;
            seg_end = tok.start + tok.len;
            seg_ink = ink;
        }
    }
    try flow.run(line[seg_start..seg_end], style, seg_ink);
}

// Some fixed-pitch faces turn "fi" into a single cell. Keep the same
// one-column-per-character contract for measurement, streaming and drawing.
const fence_style = Style{ .mono = true, .tnum = true, .size = 12.5, .liga = false };

fn populateCodeFlow(
    flow: *Flow,
    f: *b.Frame,
    src: []const u8,
    lang: []const u8,
) !void {
    const c = f.c;
    const style = fence_style;
    if (std.ascii.eqlIgnoreCase(lang, "mermaid")) {
        var lines = std.mem.splitScalar(u8, src, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            try mermaidLine(flow, line);
            try flow.run(raw[line.len..], style, c.palette.text);
            if (lines.index != null) try flow.run("\n", style, c.palette.text);
        }
        return;
    }
    var ls: syntax.LineState = .{};
    try populateCodeLines(flow, src, syntax.normalizeLanguage(lang), &ls);
}

fn populateCodeLines(flow: *Flow, src: []const u8, lang_id: syntax.Language, ls: *syntax.LineState) !void {
    const c = flow.f.c;
    const style = fence_style;
    const a = flow.scratch orelse c.temp();
    var lines = std.mem.splitScalar(u8, src, '\n');
    var scratch_toks: std.ArrayList(syntax.Token) = .empty;
    defer scratch_toks.deinit(a);
    while (lines.next()) |raw| {
        if (raw.len == 0 and lines.index == null) break;
        const line = std.mem.trimEnd(u8, raw, "\r");
        scratch_toks.clearRetainingCapacity();
        try syntax.tokenizeLineInto(a, lang_id, line, ls, &scratch_toks);
        try emitCoalescedTokens(flow, c, line, scratch_toks.items, style);
        try flow.run(raw[line.len..], style, c.palette.text);
        if (lines.index != null) try flow.run("\n", style, c.palette.text);
    }
}

fn makeStreamingLayoutKey(c: *const b.C, area_w: f32, line: f32, prose: Ink) inline_flow.StreamingLayoutKey {
    const sans, const mono = c.text.fontKeys();
    return .{
        .width_q = @intFromFloat(@round(@max(0, area_w) * 4)),
        .line_q = @intFromFloat(@round(@max(0, line) * 4)),
        .scale_q = @intFromFloat(std.math.clamp(@round(c.scale * 16), 1, 65535)),
        .font_sig = (@as(u32, sans) << 16) | mono,
        .theme_sig = themeSignature(c, prose),
    };
}

fn prepareStreamingCode(
    f: *b.Frame,
    key: u64,
    area: b.R,
    src: []const u8,
    lang: []const u8,
    draw: bool,
    ms: *MarkdownState,
    opts: ProseOptions,
    start: usize,
) !?PreparedCode {
    if (std.ascii.eqlIgnoreCase(lang, "mermaid")) return null;
    const last_nl = std.mem.lastIndexOfScalar(u8, src, '\n') orelse return null;
    const c = f.c;
    const style = fence_style;
    const lang_id = syntax.normalizeLanguage(lang);
    const settled_end = last_nl + 1;
    const cache_id = b.keyId(key, "code.stream");
    const entry = ms.code_tokens.get(cache_id) orelse blk: {
        if (ms.code_tokens.count() >= 16) ms.clearCodeTokens(f.s.allocator);
        const created = try StreamingCodeState.create(f.s.allocator);
        errdefer created.destroy(f.s.allocator);
        try ms.code_tokens.put(f.s.allocator, cache_id, created);
        break :blk created;
    };
    entry.touched = c.serial;
    // Release prior frame's FrameShapes refs before mutating `entry.flow` in place.
    f.s.timeline.shapes.begin(c.serial);
    const prefix_matches = entry.lang == lang_id and
        entry.settled_bytes <= settled_end and
        (entry.settled_bytes == 0 or entry.prefix_hash == prefixSignature(src[0..entry.settled_bytes]));
    if (!prefix_matches) try entry.reset(f.s.allocator, lang_id);
    if (entry.settled_bytes < settled_end) {
        var scratch_toks: std.ArrayList(syntax.Token) = .empty;
        defer scratch_toks.deinit(c.temp());
        const arena_a = entry.arena.allocator();
        var pos = entry.settled_bytes;
        while (pos < settled_end) {
            const nl = std.mem.indexOfScalarPos(u8, src, pos, '\n') orelse settled_end;
            const raw = src[pos..nl];
            const line = std.mem.trimEnd(u8, raw, "\r");
            scratch_toks.clearRetainingCapacity();
            try syntax.tokenizeLineInto(c.temp(), lang_id, line, &entry.line_state, &scratch_toks);
            const duped = try arena_a.dupe(syntax.Token, scratch_toks.items);
            try entry.lines.append(f.s.allocator, .{ .start = pos, .end = nl, .tokens = duped });
            pos = nl + 1;
        }
        entry.settled_bytes = settled_end;
        entry.prefix_hash = prefixSignature(src[0..settled_end]);
    }

    const lk = makeStreamingLayoutKey(c, area.w, 19, c.palette.text);
    const layout_matches = if (entry.flow.layout_key) |prev_lk| std.meta.eql(prev_lk, lk) else false;
    if (!layout_matches) {
        try entry.ensureUniqueFlow(f.s.allocator);
        entry.flow.resetLayout(lk, 19);
    }
    if (entry.flow.laid_lines < entry.lines.items.len) {
        try entry.ensureUniqueFlow(f.s.allocator);
        if (entry.flow.layout_key == null) entry.flow.layout_key = lk;
        for (entry.lines.items[entry.flow.laid_lines..]) |cl| {
            const raw = src[cl.start..cl.end];
            const line = std.mem.trimEnd(u8, raw, "\r");
            var line_flow = Flow.init(f, key, rect(0, 0, area.w, 0), 19, false);
            line_flow.capture = true;
            line_flow.source_cursor = 0;
            try emitCoalescedTokens(&line_flow, c, line, cl.tokens, style);
            try line_flow.layout(false);
            try entry.flow.appendLineFlow(&line_flow, cl.start);
            entry.layout_line_builds += 1;
        }
    }

    const raw_tail = src[settled_end..];
    var tail_opt: ?Flow = null;
    var tail_h: f32 = 0;
    if (raw_tail.len > 0) {
        var tail_ls = entry.line_state;
        const tail_line = std.mem.trimEnd(u8, raw_tail, "\r");
        const tail_tokens = try syntax.tokenizeLine(c.temp(), lang_id, tail_line, &tail_ls);
        var tail_flow = Flow.init(f, key, rect(0, entry.flow.height, area.w, 0), 19, draw);
        tail_flow.capture = draw;
        tail_flow.source_cursor = 0;
        try emitCoalescedTokens(&tail_flow, c, tail_line, tail_tokens, style);
        try tail_flow.layout(false);
        tail_h = tail_flow.height;
        tail_opt = tail_flow;
    }

    return .{ .streaming = .{
        .flow = entry.flow,
        .tail = tail_opt,
        .tail_byte_offset = settled_end,
        .src = src,
        .source_base = opts.offset + start,
        .reveal = if (draw) opts.reveal else null,
        .projection = opts.projection,
        .height = entry.flow.height + tail_h,
    } };
}

fn promoteStreamingCodeToCached(
    f: *b.Frame,
    key: u64,
    area: b.R,
    src: []const u8,
    lang: []const u8,
    ms: *MarkdownState,
    ck: inline_flow.CacheKey,
    cache_id: u64,
) !?*inline_flow.CachedFlow {
    if (std.ascii.eqlIgnoreCase(lang, "mermaid")) return null;
    const last_nl = std.mem.lastIndexOfScalar(u8, src, '\n') orelse return null;
    const stream_id = b.keyId(key, "code.stream");
    const entry = ms.code_tokens.get(stream_id) orelse return null;
    const c = f.c;
    const lang_id = syntax.normalizeLanguage(lang);
    const settled_end = last_nl + 1;
    const lk = makeStreamingLayoutKey(c, area.w, 19, c.palette.text);
    const layout_matches = if (entry.flow.layout_key) |prev_lk| std.meta.eql(prev_lk, lk) else false;
    if (!layout_matches or entry.lang != lang_id or entry.flow.laid_lines == 0 or
        entry.settled_bytes == 0 or entry.settled_bytes > settled_end or
        entry.prefix_hash != prefixSignature(src[0..entry.settled_bytes]))
        return null;

    const style = fence_style;
    f.s.timeline.shapes.begin(c.serial);
    if (entry.settled_bytes < settled_end) {
        var scratch_toks: std.ArrayList(syntax.Token) = .empty;
        defer scratch_toks.deinit(c.temp());
        const arena_a = entry.arena.allocator();
        var pos = entry.settled_bytes;
        while (pos < settled_end) {
            const nl = std.mem.indexOfScalarPos(u8, src, pos, '\n') orelse settled_end;
            const raw = src[pos..nl];
            const line = std.mem.trimEnd(u8, raw, "\r");
            scratch_toks.clearRetainingCapacity();
            try syntax.tokenizeLineInto(c.temp(), lang_id, line, &entry.line_state, &scratch_toks);
            const duped = try arena_a.dupe(syntax.Token, scratch_toks.items);
            try entry.lines.append(f.s.allocator, .{ .start = pos, .end = nl, .tokens = duped });
            pos = nl + 1;
        }
        entry.settled_bytes = settled_end;
        entry.prefix_hash = prefixSignature(src[0..settled_end]);
    }
    if (entry.flow.laid_lines < entry.lines.items.len) {
        try entry.ensureUniqueFlow(f.s.allocator);
        for (entry.lines.items[entry.flow.laid_lines..]) |cl| {
            const raw = src[cl.start..cl.end];
            const line = std.mem.trimEnd(u8, raw, "\r");
            var line_flow = Flow.init(f, key, rect(0, 0, area.w, 0), 19, false);
            line_flow.capture = true;
            line_flow.source_cursor = 0;
            try emitCoalescedTokens(&line_flow, c, line, cl.tokens, style);
            try line_flow.layout(false);
            try entry.flow.appendLineFlow(&line_flow, cl.start);
            entry.layout_line_builds += 1;
        }
    }

    const raw_tail = src[settled_end..];
    var tail_opt: ?Flow = null;
    if (raw_tail.len > 0) {
        var tail_ls = entry.line_state;
        const tail_line = std.mem.trimEnd(u8, raw_tail, "\r");
        const tail_tokens = try syntax.tokenizeLine(c.temp(), lang_id, tail_line, &tail_ls);
        var tail_flow = Flow.init(f, key, rect(0, 0, area.w, 0), 19, false);
        tail_flow.capture = true;
        tail_flow.source_cursor = 0;
        try emitCoalescedTokens(&tail_flow, c, tail_line, tail_tokens, style);
        try tail_flow.layout(false);
        tail_opt = tail_flow;
    }

    const promoted = try entry.flow.toCached(
        f.s.allocator,
        src,
        if (tail_opt) |*tf| tf else null,
        settled_end,
        ck,
        c.serial,
    );
    const stored = try insertCachedFlow(ms, f.s.allocator, cache_id, promoted, c.serial);
    if (ms.code_tokens.fetchRemove(stream_id)) |gone| {
        gone.value.destroy(f.s.allocator);
    }
    return stored;
}

// A page always starts on a logical line. Saving the tokenizer at each
// boundary preserves multi-line comments, embedded languages and strings.
// Pages hold no borrowed bytes or glyphs.
const CodeIndex = struct {
    const Page = struct {
        start: usize = 0,
        y: f32 = 0,
        lexer: syntax.LineState = .{},
    };
    pages: std.ArrayList(Page) = .empty,
    layout: ?inline_flow.StreamingLayoutKey = null,
    lang: syntax.Language = .plain,
    digest: u64 = 0,
    len: usize = 0,
    height: f32 = 0,

    fn pageEnd(src: []const u8, start: usize) usize {
        var end = start;
        for (0..16) |_| {
            end = (std.mem.indexOfScalarPos(u8, src, end, '\n') orelse return src.len) + 1;
            if (end - start >= 1024 or end == src.len) break;
        }
        return end;
    }

    fn pageAt(index: *const CodeIndex, y: f32) usize {
        var lo: usize = 0;
        var hi = index.pages.items.len;
        while (lo + 1 < hi) {
            const mid = lo + (hi - lo) / 2;
            if (index.pages.items[mid].y > y) hi = mid else lo = mid;
        }
        return lo;
    }

    const Columns = struct { fit: usize = 0, wrap: usize = 0 };

    fn asciiColumns(c: *b.C, width: f32) !Columns {
        const advance = try c.text.asciiCellAdvance(fence_style.spec(c.scale)) orelse return .{};
        const cells = @max(0, width * c.scale / advance);
        const full: usize = @intFromFloat(cells);
        // At a fractional display scale, summing per-run advances can move
        // a boundary by a fraction of a device pixel. Defer close calls.
        return .{ .fit = full -| 2, .wrap = if (@abs(cells - @round(cells)) > 0.002) full else 0 };
    }

    fn asciiHeight(bytes: []const u8, lang: syntax.Language, lexer: *syntax.LineState, columns: Columns) ?f32 {
        if (columns.fit == 0 and columns.wrap == 0) return null;
        var state = lexer.*;
        var height: f32 = 0;
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |raw| {
            if (raw.len == 0 and lines.index == null) break;
            const line = if (lines.index != null and std.mem.endsWith(u8, raw, "\r")) raw[0 .. raw.len - 1] else raw;
            var cells = line.len;
            for (line) |byte| switch (byte) {
                '\t' => cells += 3,
                32...126 => {},
                else => return null,
            };
            if (cells <= columns.fit) {
                height += 19;
            } else {
                if (columns.wrap == 0 or cells != line.len) return null;
                height += 19 * b.num(inline_flow.asciiCodeRows(line, columns.wrap));
            }
            syntax.advanceLineState(lang, line, &state);
        }
        // If a later line required full layout, the fallback must restart
        // with the original lexer, including any open comment or string.
        lexer.* = state;
        return height;
    }

    fn update(index: *CodeIndex, f: *b.Frame, key: u64, width: f32, src: []const u8, lang: syntax.Language) !void {
        var layout = makeStreamingLayoutKey(f.c, width, 19, f.c.palette.text);
        // Page offsets and lexer state are independent of syntax colors.
        layout.theme_sig = 0;
        const hash = std.hash.Wyhash.hash;
        const append = index.layout != null and std.meta.eql(index.layout.?, layout) and
            index.lang == lang and src.len >= index.len and hash(0, src[0..index.len]) == index.digest;
        if (append and src.len == index.len) return;
        const columns = try asciiColumns(f.c, width);
        // New bytes may extend the last line or complete a CRLF. Replay that
        // page only, even on unclosed fences with a continuously growing tail.
        var page = if (append and index.pages.items.len != 0) index.pages.pop().? else Page{};
        if (!append) index.pages.clearRetainingCapacity();
        errdefer index.layout = null;
        while (page.start < src.len) {
            try index.pages.append(f.s.allocator, page);
            const end = pageEnd(src, page.start);
            if (asciiHeight(src[page.start..end], lang, &page.lexer, columns)) |height| {
                page.y += height;
                page.start = end;
                continue;
            }
            var flow = Flow.init(f, key, rect(0, 0, width, 0), 19, false);
            const mark = flow.beginCapture();
            defer flow.endCapture(mark);
            flow.capture = false;
            try populateCodeLines(&flow, src[page.start..end], lang, &page.lexer);
            try flow.layout(true);
            page.y += flow.height;
            page.start = end;
        }
        index.height = page.y;
        index.layout = layout;
        index.lang = lang;
        index.len = src.len;
        index.digest = hash(0, src);
    }
};

fn prepareCodeWindow(f: *b.Frame, key: u64, area: b.R, src: []const u8, lang: syntax.Language, draw: bool, ms: *MarkdownState, opts: ProseOptions, start: usize) !PreparedCode {
    const a = f.s.allocator;
    const c = f.c;
    if (ms.code_tokens.fetchRemove(b.keyId(key, "code.stream"))) |old| old.value.destroy(a);
    if (ms.code_indexes.count() >= 32 and !ms.code_indexes.contains(key)) ms.clearCodeIndexes(a);
    const slot = try ms.code_indexes.getOrPut(a, key);
    if (!slot.found_existing) slot.value_ptr.* = .{};
    const index = slot.value_ptr;
    try index.update(f, key, area.w, src, lang);
    const bounds = rect(area.x, area.y, area.w, index.height);
    var prepared = PreparedCode{ .window = .{ .selection = .{ .source = src, .bounds = bounds, .start = 0 }, .area = area } };
    if (!draw or bounds.intersect(c.layer.clip).isEmpty()) return prepared;

    const first = index.pages.items[index.pageAt(c.layer.clip.y - area.y - 19)];
    const next = index.pageAt(c.layer.clip.bottom() - area.y + 19) + 1;
    const end = if (next < index.pages.items.len) index.pages.items[next].start else src.len;
    const bytes = src[first.start..end];
    prepared.window.selection.start = first.start;
    prepared.window.area.y += first.y;
    var lexer = first.lexer;
    if (!opts.blockSettled(start + end)) {
        var flow = Flow.init(f, key, prepared.window.area, 19, true);
        opts.bind(&flow, start + first.start);
        flow.stream_context = .code;
        try populateCodeLines(&flow, bytes, lang, &lexer);
        try flow.layout(true);
        prepared.window.live = flow;
        return prepared;
    }
    var h = std.hash.Wyhash.init(0x15f264bf);
    std.hash.autoHash(&h, lang);
    lexer.hash(&h);
    h.update(bytes);
    const ck = makeFlowCacheKey(c, area.w, 19, h.final(), c.palette.text);
    const cache_id = b.keyId(key, "code.window");
    prepared.window.cached = lookupCachedFlow(c, ms, cache_id, ck, c.serial) orelse blk: {
        var flow = Flow.init(f, key, rect(0, 0, area.w, 0), 19, false);
        const mark = flow.beginCapture();
        defer flow.endCapture(mark);
        try populateCodeLines(&flow, bytes, lang, &lexer);
        try flow.layout(true);
        break :blk (try storeCachedFlow(ms, a, cache_id, &flow, ck, c.serial)).?;
    };
    return prepared;
}

fn prepareCodeBody(f: *b.Frame, key: u64, area: b.R, src: []const u8, lang: []const u8, draw: bool, state: ?*MarkdownState, opts: ProseOptions, start: usize, source_end: usize, block_closed: bool) !PreparedCode {
    const c = f.c;
    if (state) |ms| {
        if (src.len >= 8 * 1024 and !std.ascii.eqlIgnoreCase(lang, "mermaid") and std.mem.indexOfScalar(u8, src, '\n') != null) {
            // A growing fence can reuse all previously shaped lines. Keep that
            // fast path briefly, but never build it for a large cold snapshot.
            const growing = opts.streaming and !block_closed and src.len < 32 * 1024 and
                ms.code_tokens.contains(b.keyId(key, "code.stream"));
            if (!growing) return prepareCodeWindow(f, key, area, src, syntax.normalizeLanguage(lang), draw, ms, opts, start);
        }
    }
    const can_cache = state != null and block_closed and opts.blockSettled(source_end);
    if (can_cache) {
        var h = std.hash.Wyhash.init(0x9e3779b97f4a7c15);
        h.update(lang);
        h.update(&.{0});
        h.update(src);
        const ck = makeFlowCacheKey(c, area.w, 19, h.final(), c.palette.text);
        const cache_id = b.keyId(key, "code.body");
        if (lookupCachedFlow(c, state, cache_id, ck, c.serial)) |cached| {
            return .{ .cached = cached };
        }
        if (state) |ms| {
            if (try promoteStreamingCodeToCached(f, key, area, src, lang, ms, ck, cache_id)) |cached| {
                return .{ .cached = cached };
            }
        }
        var flow = Flow.init(f, key, rect(0, 0, area.w, 0), 19, false);
        const mark = flow.beginCapture();
        defer flow.endCapture(mark);
        try populateCodeFlow(&flow, f, src, lang);
        try flow.layout(true);
        if (try storeCachedFlow(state, f.s.allocator, cache_id, &flow, ck, c.serial)) |cached| {
            if (state) |ms| if (ms.code_tokens.fetchRemove(b.keyId(key, "code.stream"))) |gone| {
                gone.value.destroy(f.s.allocator);
            };
            return .{ .cached = cached };
        }
        unreachable; // can_cache implies state != null
    }
    if (state) |ms| {
        if (try prepareStreamingCode(f, key, area, src, lang, draw, ms, opts, start)) |prepared| {
            return prepared;
        }
    }
    var flow = Flow.init(f, key, area, 19, draw);
    opts.bind(&flow, start);
    flow.stream_context = .code;
    try populateCodeFlow(&flow, f, src, lang);
    try flow.layout(true);
    return .{ .live = flow };
}
fn alertInk(c: *b.C, alert: md.Alert) Ink {
    return switch (alert) {
        .note => c.palette.info,
        .tip => c.palette.ok_text,
        .important => c.palette.accent2,
        .warning => c.palette.wait_accent,
        .caution => c.palette.fail_accent,
    };
}
const table_line = 13 * 1.64;
const TableIndex = struct {
    const Row = struct { y: f32, height: f32 };

    rows: std.ArrayList(Row) = .empty,
    layout: ?inline_flow.CacheKey = null,
    source_len: usize = 0,
    digest: u64 = 0,
    total: f32 = 0,

    fn rowAt(index: *const TableIndex, y: f32) usize {
        var lo: usize = 0;
        var hi = index.rows.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const row = index.rows.items[mid];
            if (row.y + row.height <= y) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    // Retain row measurements, never one shaped flow per offscreen cell.
    // An appended chunk can complete the last row, including a partial cell.
    fn measure(index: *TableIndex, f: *b.Frame, key: u64, doc: *const md.Document, block: md.Block, cell_w: f32, prose: Ink, opts: ProseOptions, references: u64) !void {
        const src = block.source.slice(doc.source);
        var ck = makeFlowCacheKey(f.c, cell_w, table_line, references, prose);
        // Cell geometry has no ink. The visible cells retain their own
        // theme-aware keys, including syntax and link colors.
        ck.theme_sig = 0;
        const hash = std.hash.Wyhash.hash;
        const append = index.layout != null and std.meta.eql(index.layout.?, ck) and
            block.row_count >= index.rows.items.len and src.len >= index.source_len and
            hash(0, src[0..index.source_len]) == index.digest;
        if (append and src.len == index.source_len and block.row_count == index.rows.items.len) return;
        const cells = block.cells.slice(doc.table_cells);
        const aligns = block.alignments.slice(doc.alignments);
        const columns = aligns.len;
        const start = if (append) index.rows.items.len -| 1 else 0;
        try index.rows.resize(f.s.allocator, block.row_count);
        index.layout = null;
        var y: f32 = if (start == 0) 0 else index.rows.items[start].y;
        for (index.rows.items[start..], start..) |*row, i| {
            var height: f32 = 32;
            for (cells[i * columns ..][0..columns]) |cell| {
                var flow = Flow.init(f, key, rect(0, 0, cell_w, 0), table_line, false);
                const mark = flow.beginCapture();
                defer flow.endCapture(mark);
                flow.capture = false;
                flow.alignment = aligns[cell.column];
                try spans(&flow, doc, cell.spans, 13, if (cell.header) .semibold else .regular, prose, opts);
                height = @max(height, try flow.measureCellHeight() + 10);
            }
            row.* = .{ .y = y, .height = height };
            y += height;
        }
        index.total = y;
        index.source_len = src.len;
        index.digest = hash(0, src);
        index.layout = ck;
    }
};

fn table(f: *b.Frame, key: u64, doc: *const md.Document, block: md.Block, r: b.R, draw: bool, state: ?*MarkdownState, prose: Ink, opts: ProseOptions) !f32 {
    const c = f.c;
    const a = f.s.allocator;
    const columns = block.alignments.len();
    if (columns == 0 or block.row_count == 0) return 0;
    const width = r.w / b.num(columns);
    const cells = block.cells.slice(doc.table_cells);
    const cell_w = @max(0, width - 16);
    const aligns = block.alignments.slice(doc.alignments);
    // Link definitions outside the table can change the displayed labels.
    const references = doc.reference_signature;
    var local = TableIndex{};
    defer local.rows.deinit(a);
    const index = if (state) |ms| blk: {
        if (ms.table_indexes.count() >= 16 and !ms.table_indexes.contains(key)) ms.clearTableIndexes(a);
        const slot = try ms.table_indexes.getOrPut(a, key);
        if (!slot.found_existing) slot.value_ptr.* = .{};
        break :blk slot.value_ptr;
    } else &local;
    try index.measure(f, key, doc, block, cell_w, prose, opts, references);
    const total = index.total;
    if (!draw or total == 0) return total;
    const outer = rect(r.x, r.y, r.w, total);
    const selecting = selectionActive(c);
    const clip = c.layer.clip;
    if (outer.intersect(clip).isEmpty() and !selecting) return total;
    try c.scene.pushClip(c.pixels(outer), 8 * c.scale);
    defer c.scene.popClip() catch unreachable;
    const start = if (selecting) 0 else index.rowAt(clip.y - r.y);
    for (index.rows.items[start..], start..) |row, ri| {
        const y = r.y + row.y;
        const h = row.height;
        if (!selecting and y >= clip.bottom()) break;
        const far = y + h < clip.y - 48 or y > clip.bottom() + 48;
        if (!far) {
            const fill = if (ri == 0) c.palette.surface_raised else if (ri % 2 == 0) alpha(c.palette.text, 0.035) else c.palette.surface;
            try c.box(rect(r.x, y, r.w, h), 0, fill);
            if (ri > 0) try c.box(rect(r.x, y, r.w, 0.7), 0, c.palette.border_subtle);
        }
        for (cells[ri * columns ..][0..columns], ri * columns..) |cell, ci| {
            const col = rect(r.x + width * b.num(cell.column), y, width, h);
            const inner = col.inset(.symmetric(8, 5));
            const cell_id = b.w.childId(b.keyId(key, "cell"), ci);
            const weight: b.w.FontWeight = if (cell.header) .semibold else .regular;
            if (far) {
                // Selection across viewports needs the displayed bytes in
                // document order, but no offscreen glyphs or hit geometry.
                var hidden = Flow.init(f, key, inner, table_line, false);
                const mark = hidden.beginCapture();
                defer hidden.endCapture(mark);
                try spans(&hidden, doc, cell.spans, 13, weight, prose, opts);
                if (hidden.bytes.items.len > 0 and inner.w > 0)
                    try c.selection.register(c.a, c.temp(), cell_id, inner, hidden.bytes.items, .{});
                continue;
            }
            if (cell.column > 0) try c.box(rect(col.x, y, 0.7, h), 0, c.palette.border_subtle);
            if (inner.w < 20) try c.scene.pushClip(c.pixels(col), 0);
            defer if (inner.w < 20) c.scene.popClip() catch unreachable;
            if (state != null and opts.blockSettled(cell.text.range.end)) {
                var hash = std.hash.Wyhash.init(0x7a1b1e ^ references);
                hash.update(&.{ @intFromBool(cell.header), @backingInt(aligns[cell.column]) });
                hash.update(doc.text(cell.text));
                const ck = makeFlowCacheKey(c, cell_w, table_line, hash.final(), prose);
                const cf = lookupCachedFlow(c, state, cell_id, ck, c.serial) orelse blk: {
                    var flow = Flow.init(f, key, rect(0, 0, cell_w, 0), table_line, false);
                    const mark = flow.beginCapture();
                    defer flow.endCapture(mark);
                    flow.alignment = aligns[cell.column];
                    try spans(&flow, doc, cell.spans, 13, weight, prose, opts);
                    try flow.layout(false);
                    break :blk (try storeCachedFlow(state, a, cell_id, &flow, ck, c.serial)).?;
                };
                _ = try cf.paint(f, key, cell_id, inner, true);
            } else {
                var flow = Flow.init(f, key, inner, table_line, true);
                flow.alignment = aligns[cell.column];
                opts.bind(&flow, cell.text.range.start);
                flow.selection_id = cell_id;
                try spans(&flow, doc, cell.spans, 13, weight, prose, opts);
                try flow.layout(false);
                try flow.paint();
            }
        }
    }
    try c.border(outer, 8, .{ 0, 0, 0, 0 }, c.palette.border, 1);
    return total;
}

fn languageFile(lang: []const u8) ?[]const u8 {
    return switch (syntax.normalizeLanguage(lang)) {
        .plain => null,
        .zig => "code.zig",
        .go, .gomod => "code.go",
        .javascript => "code.js",
        .typescript => "code.ts",
        .tsx => "code.tsx",
        .jsx => "code.jsx",
        .vue => "code.vue",
        .svelte => "code.svelte",
        .python => "code.py",
        .rust => "code.rs",
        .json => "code.json",
        .c => "code.c",
        .cpp => "code.cpp",
        .objc => "code.m",
        .csharp => "code.cs",
        .fsharp => "code.fs",
        .java => "code.java",
        .kotlin => "code.kt",
        .scala => "code.scala",
        .groovy => "code.groovy",
        .swift => "code.swift",
        .dart => "code.dart",
        .ruby => "code.rb",
        .php => "code.php",
        .lua => "code.lua",
        .perl => "code.pl",
        .r => "code.r",
        .elixir => "code.ex",
        .erlang => "code.erl",
        .haskell => "code.hs",
        .ocaml => "code.ml",
        .clojure => "code.clj",
        .nix => "code.nix",
        .solidity => "code.sol",
        .shader => "code.glsl",
        .assembly => "code.asm",
        .graphql => "code.graphql",
        .prisma => "code.prisma",
        .proto => "code.proto",
        .hcl => "code.tf",
        .cmake => "CMakeLists.txt",
        .makefile => "Makefile",
        .dockerfile => "Dockerfile",
        .sh => "code.sh",
        .powershell => "code.ps1",
        .batch => "code.bat",
        .vim => "code.vim",
        .sql => "code.sql",
        .markdown => "code.md",
        .html => "code.html",
        .css => "code.css",
        .scss => "code.scss",
        .latex => "code.tex",
        .mermaid => "code.mmd",
        .csv => "code.csv",
        .log => "code.log",
        .diff => "code.diff",
        .toml => "code.toml",
        .yaml => "code.yaml",
        .ini => "code.ini",
    };
}

const CopyTimer = struct {
    fn arm(c: *b.C, state: ?*MarkdownState, until: f64) !void {
        // Feedback expiration is a one-shot state change even under reduced motion.
        if (c.scheduler.reduce_motion and c.scheduler.window_visible and !(c.layer.motion_layer == .workbench and c.scheduler.modal_occludes_workbench)) {
            if (c.next_wake_at == 0 or until < c.next_wake_at) c.next_wake_at = until;
        } else c.scheduleWake(until - c.now);
        if (state) |s| if (s.wake_at) |wake| {
            const timer = try c.memory(b.id("markdown.copy.timer"));
            const pending: f64 = @bitCast(timer.first);
            if (pending > c.now and pending <= until) return;
            timer.first = @bitCast(until);
            wake(c, until);
        };
    }
};
pub fn copyFeedback(c: *b.C, state: ?*MarkdownState, key: u64, clicked: bool) !bool {
    const feedback = try c.memory(key);
    if (clicked) feedback.first = @bitCast(c.now + 1.6);
    const until: f64 = @bitCast(feedback.first);
    if (c.now >= until) return false;
    try CopyTimer.arm(c, state, until);
    return true;
}
test "streaming Mermaid keeps a single height until the fence closes" {
    const t = std.testing;
    const c = try b.C.init(t.allocator, null);
    defer c.deinit();
    var work = try b.WorkbenchState.init(t.allocator);
    defer work.deinit();
    var store = try b.Store.init(t.allocator, "test");
    defer store.deinit();
    var f = b.Frame{ .c = c, .s = &work, .store = &store, .snap = .{} };
    const state = &work.timeline.markdown;
    const key = b.id("streaming-graph");
    state.streaming_key = key;
    const area = rect(0, 0, 780, 0);
    var doc = try md.parse(t.allocator, "```mermaid\n");
    defer doc.deinit();
    try c.beginFrame(1600, 1600, 2, 0);
    const pending = try paintWithState(&f, key, &doc, area, true, state);
    for ([_][]const u8{ "graph TD\n", "  A[对话] -->", " B[引擎]\n", "  B --> C\n", "  C --> A\n" }) |chunk| {
        try doc.feed(chunk);
        try t.expectEqual(pending, try paintWithState(&f, key, &doc, area, false, state));
    }
    try t.expectEqual(pending, try paintWithState(&f, key, &doc, area, true, state));
    const block_key = b.w.childId(key, 0);
    try state.source_blocks.put(t.allocator, block_key, {});
    try t.expect((try paintWithState(&f, key, &doc, area, false, state)) != pending);
    _ = state.source_blocks.remove(block_key);

    // A stopped reply may never receive its closing fence.
    state.streaming_key = key + 1;
    const stopped = try paintWithState(&f, key, &doc, area, false, state);
    try t.expect(stopped != pending);
    state.streaming_key = key;
    try doc.feed("``");
    try t.expectEqual(pending, try paintWithState(&f, key, &doc, area, false, state));
    try doc.feed("`\n");
    try t.expectEqual(stopped, try paintWithState(&f, key, &doc, area, true, state));
    state.streaming_key = null;
    try t.expectEqual(stopped, try paintWithState(&f, key, &doc, area, false, state));
}

test "copy feedback coexists with animation and an earlier deadline and expires with reduced motion" {
    const c = try b.C.init(std.testing.allocator, null);
    defer c.deinit();
    try c.beginFrame(160, 80, 1, 1);
    c.animate();
    c.scheduleWake(0.5);
    const earlier = c.next_wake_at;
    try std.testing.expect(try copyFeedback(c, null, 72, true));
    try std.testing.expect(c.needsFrame());
    try std.testing.expectEqual(earlier, c.next_wake_at);
    c.scheduler.reduce_motion = true;
    try c.beginFrame(160, 80, 1, 1.1);
    try std.testing.expect(try copyFeedback(c, null, 72, false));
    try std.testing.expectEqual(@as(f64, 2.6), c.next_wake_at);
    try c.beginFrame(160, 80, 1, 2.6);
    try std.testing.expect(!try copyFeedback(c, null, 72, false));
    try std.testing.expectEqual(@as(f64, 0), c.next_wake_at);
}

fn activated(c: *b.C, id: u64) bool {
    for (c.events.items) |event| if (event.target == id) switch (event.input) {
        .up => if (event.clicked) return true,
        .key => |k| if (k.code == .space or k.code == .enter) return true,
        else => {},
    };
    return false;
}
fn lookupMermaidBitmap(f: *b.Frame, hash: u64, dark: bool) ?[]const u8 {
    if (f.s.mermaid_bitmaps.get(hash)) |path| return path;
    if (f.s.mermaid_bitmap_lookup) |cb| return cb(f.s.mermaid_bitmap_ctx, hash, dark);
    return null;
}

fn lightSpring(c: *const b.C) bool {
    return !c.palette.dark and c.palette.preset == .spring_missive;
}

fn codeHeaderHeight(light_spring: bool) f32 {
    return if (light_spring) 30 else 33;
}

fn codeCard(f: *b.Frame, key: u64, doc: *const md.Document, block: md.Block, area: b.R, draw: bool, state: ?*MarkdownState, opts: ProseOptions) !f32 {
    const c = f.c;
    const lang = doc.text(block.language);
    const src = doc.text(block.raw_code);
    const light_spring = !block.is_mermaid and lightSpring(c);
    const header_h = codeHeaderHeight(light_spring);
    const body = area.inset(.{ .left = 12, .right = 12, .top = header_h + 7 });
    const diagram_id = b.w.childId(key, b.id("diagram"));
    const source_id = b.w.childId(key, b.id("source"));
    const zoom_id = b.w.childId(key, b.id("zoom"));
    var source = false;
    if (block.is_mermaid) {
        const memory = try c.memory(source_id);
        source = if (state) |s| s.source_blocks.contains(key) else memory.index != 0;
        // Both passes project the routed click onto the same layout. Only paint commits it.
        if (activated(c, source_id)) source = true;
        if (activated(c, diagram_id)) source = false;
        if (draw) {
            if (state) |s| {
                if (source) try s.source_blocks.put(f.s.allocator, key, {}) else _ = s.source_blocks.remove(key);
            } else memory.index = @intFromBool(source);
        }
    }
    const render_diagram = block.is_mermaid and !source;
    const mermaid_kind = if (render_diagram) mermaid.detectDiagramKind(src) else mermaid.DiagramKind.unknown;
    const is_hybrid_candidate = !mermaid_kind.isNative() and mermaid_kind != .unknown;
    const live = render_diagram and !is_hybrid_candidate and !block.closed and opts.streaming;
    var layout: mermaid.Layout = undefined;
    const diagram = if (live)
        try layout.prepareLive(c, src)
    else
        render_diagram and !is_hybrid_candidate and try layout.prepareStreaming(c, src, !block.closed);
    const bmp_hash = if (is_hybrid_candidate) b.keyId(b.keyId(b.id("mermaid.bmp"), src), if (c.palette.dark) "dark" else "light") else 0;
    const bmp_path = if (is_hybrid_candidate) lookupMermaidBitmap(f, bmp_hash, c.palette.dark) else null;
    const bmp_tex = if (bmp_path) |bp| if (f.s.images) |*cache| try cache.get(c, bp, .full) else null else null;

    const bmp_h: f32 = if (bmp_tex) |tex| blk: {
        const aspect = b.num(tex.original_height) / @max(1, b.num(tex.original_width));
        break :blk std.math.clamp(body.w * aspect, 80, 420);
    } else 0;
    const hybrid_banner_h: f32 = if (is_hybrid_candidate and bmp_tex == null) 30 else 0;
    const code_area = rect(body.x, body.y + hybrid_banner_h, body.w, body.h);
    var prepared_code: ?PreparedCode = null;
    // A stable viewport keeps new ranks from pulling the conversation back and forth.
    const body_h: f32 = if (live)
        std.math.clamp(body.w * 0.6, 220, 460)
    else if (diagram)
        layout.height(body.w)
    else if (bmp_tex != null)
        bmp_h
    else blk: {
        prepared_code = try prepareCodeBody(f, key, code_area, src, lang, draw, state, opts, block.raw_code.range.start, block.source.end, block.closed);
        break :blk hybrid_banner_h + switch (prepared_code.?) {
            .cached => |cf| cf.height,
            .window => |w| w.selection.bounds.h,
            .streaming => |sf| sf.height,
            .live => |*lf| lf.height,
        };
    };
    const h = header_h + 15 + body_h;
    if (!draw) return h;
    const card = rect(area.x, area.y, area.w, h);
    const card_visible = !card.intersect(c.layer.clip).isEmpty() or selectionActive(c);
    const radius: f32 = if (light_spring) 11 else 10;
    const q = c.pixels(card);
    if (light_spring) {
        const shadow_box = rect(card.x - 16, card.y - 13, card.w + 32, card.h + 32);
        if (!shadow_box.intersect(c.layer.clip).isEmpty()) {
            try c.scene.shadow(.{ q[0], q[1] + 3 * c.scale, q[2], q[3] }, radius * c.scale, b.ui.theme.rgba(36, 42, 53, 0.04), 5 * c.scale, q, false);
        }
    }
    if (!card_visible) return h;
    try c.border(card, radius, c.palette.code_bg, c.palette.code_border, 1);
    try c.scene.pushClip(c.pixels(card), radius * c.scale);
    defer c.scene.popClip() catch unreachable;
    const header = rect(card.x + 1, card.y + 1, card.w - 2, header_h);
    if (light_spring) {
        const qh = c.pixels(header);
        try c.scene.linearOklab(qh, 0, .{ qh[0], qh[1], qh[0] + qh[2], qh[1] }, &.{ .{ .at = 0, .color = b.ui.theme.hex(0xF8F6F0) }, .{ .at = 1, .color = b.ui.theme.hex(0xF1FAF8) } });
    } else try c.box(header, 0, c.palette.surface);
    try c.box(rect(header.x, header.bottom(), header.w, 1), 0, if (light_spring) b.ui.theme.hex(0xECE8DD) else c.palette.code_border);
    const compact = area.w < (if (block.is_mermaid) @as(f32, 310) else 160);
    const copy_w: f32 = if (light_spring) 25 else if (compact) 30 else 82;
    const copy = rect(card.right() - copy_w - @as(f32, if (light_spring) 10 else 6), card.y + 4, copy_w, if (light_spring) 22 else 26);
    var controls_x = copy.x;
    if (block.is_mermaid) {
        const toggle = rect(@max(header.x, copy.x - 112), card.y + 5, @min(106, @max(0, copy.x - header.x - 6)), 24);
        controls_x = toggle.x;
        try c.border(toggle, 12, c.palette.code_bg, c.palette.border_subtle, 1);
        for ([_]u64{ diagram_id, source_id }, [_][]const u8{ f.s.tr("Diagram", "图表"), f.s.tr("Code", "源码") }, 0..) |id, title, i| {
            const w = (toggle.w - 4) / 2;
            const item = rect(toggle.x + 2 + b.num(i) * w, toggle.y + 2, w, 20);
            const v = try c.control(id, item, true);
            const selected = source == (i == 1);
            if (selected or v.hovered) try c.box(item, 10, if (selected) c.palette.surface_raised else c.palette.surface_hover);
            try c.labelWeight(item, title, 11, .medium, if (selected) c.palette.text else c.palette.text_muted, true);
        }
        // Click-to-lightbox zoom button on rendered diagrams
        if ((diagram or bmp_tex != null) and controls_x - header.x > 110) {
            const zoom_r = rect(controls_x - 28, card.y + 5, 24, 24);
            controls_x = zoom_r.x;
            const zh = try b.w.iconButton(c, zoom_id, zoom_r, .maximize_2, .{ .tooltip = f.s.tr("Zoom diagram", "放大查看图表") });
            if (zh.clicked) {
                if (bmp_path) |bp| {
                    f.s.lightbox.openImage(bp, "Mermaid");
                } else {
                    f.s.lightbox.openMermaid(try layout.zoomSource(c.temp()), "Mermaid");
                }
                f.s.lightbox.setOpenInput(c.focus_visible);
                c.requestFrame();
            }
        }
    }
    if (controls_x - header.x > 26) {
        const side: f32 = if (light_spring) 6.5 else 16;
        const icon = rect(card.x + @as(f32, if (light_spring) 12 else 10), header.y + (header.h - side) / 2, side, side);
        if (light_spring) try c.box(icon, side / 2, b.ui.theme.hex(0xB8904C)) else if (languageFile(lang)) |file| try c.fileIcon(file, icon) else try c.icon(if (block.is_mermaid) .workflow_dag else .code, icon, c.palette.icon_muted);
        try c.labelStyled(rect(icon.right() + 7, header.y, controls_x - icon.right() - 12, header.h), if (block.is_mermaid) "Mermaid" else b.fallback(lang, f.s.tr("Code", "代码")), .{ .px = if (light_spring) 11 else 12, .mono = true, .weight = if (light_spring) b.weight(560) else .semibold, .color = c.palette.text_muted });
    }
    const copy_id = b.w.childId(key, b.id("copy"));
    const v = try c.control(copy_id, copy, true);
    if (v.clicked) try f.emit(.{ .copy_text = src });
    const copied = try copyFeedback(c, state, copy_id, v.clicked);
    {
        const press = try b.w.ButtonPress.begin(c, copy_id, v);
        defer press.apply(c, copy);
        press.trackPointer(c, copy);
        try b.ui.glass.paintHoverLiquidButton(
            c,
            copy,
            b.w.ControlMetrics.radius(copy.h),
            .subtle,
            v.hovered,
            v.pressed,
            v.focused,
            false,
            false,
            press.hover,
            press.lean(c, copy),
            std.math.clamp(press.amount, 0, 1),
            press.light,
        );
        const idle_ink = if (light_spring) b.ui.theme.hex(0x60697A) else c.palette.text_muted;
        const ok_ink = if (light_spring) b.ui.theme.hex(0x117A6D) else c.palette.ok_text;
        const ink = if (copied) ok_ink else if (v.hovered or v.pressed) c.palette.text else idle_ink;
        const copy_side: f32 = if (light_spring) 11.5 else 13.5;
        if (compact or light_spring) {
            try b.w.liquid.iconMorph(c, copy_id, rect(copy.x + (copy.w - copy_side) / 2, copy.y + (copy.h - copy_side) / 2, copy_side, copy_side), .copy, .check, copied, idle_ink, ok_ink, 1);
        } else {
            const copy_lbl = if (copied) f.s.tr("Copied", "已复制") else f.s.tr("Copy", "复制");
            const gap: f32 = 5.5;
            const inner = copy.inset(.symmetric(@min(10, copy.w * 0.25), 0));
            const avail_tw = @max(0, inner.w - copy_side - gap);
            const tw = @min(avail_tw, try b.textWidth(c, copy_lbl, 12, .medium));
            const content_w = copy_side + gap + tw;
            const start_x = inner.x + @max(0, (inner.w - content_w) * 0.5);
            try b.w.liquid.iconMorph(c, copy_id, rect(start_x, copy.y + (copy.h - copy_side) / 2, copy_side, copy_side), .copy, .check, copied, idle_ink, ok_ink, 1);
            try c.labelWeight(rect(start_x + copy_side + gap, copy.y, @min(avail_tw, tw + 1), copy.h), copy_lbl, 12, .medium, ink, false);
        }
    }

    if (diagram) {
        try layout.drawCard(c, rect(body.x, body.y, body.w, body_h), key, live);
    } else if (live) {
        const label = f.s.tr("Generating diagram…", "正在生成图表…");
        const width = @min(body.w, 26 + try b.textWidth(c, label, 12.5, .medium));
        const row = rect(body.x + (body.w - width) / 2, body.y + (body_h - 20) / 2, width, 20);
        try b.live_shimmer.paintSpinningLoader(f, rect(row.x, row.y + 2, 16, 16), c.palette.run_accent, !c.scheduler.reduce_motion and b.isAnimatingRun(f, f.run));
        try c.labelWeight(row.inset(.{ .left = 24 }), label, 12.5, .medium, c.palette.text_muted, false);
    } else if (bmp_tex) |tex| {
        const img_r = rect(body.x, body.y, body.w, bmp_h);
        const bmp_id = b.w.childId(key, b.id("mermaid.img"));
        const hit = try c.control(bmp_id, img_r, true);
        const rev = try b.image_lightbox.stepImageReveal(c, bmp_id, tex);
        if (rev.animating or rev.opacity < 0.999) {
            try c.box(img_r, 6, c.palette.surface_raised);
        }
        if (rev.scale > 1.0005) {
            try c.scene.pushClip(c.pixels(img_r), 6 * c.scale);
            defer c.scene.popClip() catch unreachable;
            const img_first = c.scene.items.items.len;
            const img_clip = c.scene.clips.items.len;
            try c.scene.image(c.pixels(img_r), 0, tex.handle, .{ 0, 0, 1, 1 }, tex.handle);
            b.image_lightbox.applyImageReveal(c, img_first, img_clip, img_r, rev, true);
        } else {
            const img_first = c.scene.items.items.len;
            const img_clip = c.scene.clips.items.len;
            try c.scene.image(c.pixels(img_r), 6 * c.scale, tex.handle, .{ 0, 0, 1, 1 }, tex.handle);
            b.image_lightbox.applyImageReveal(c, img_first, img_clip, img_r, rev, false);
        }
        if (hit.clicked) {
            if (bmp_path) |bp| {
                f.s.lightbox.openImageFrom(bp, "Mermaid", img_r, 6, bmp_id, 0);
                f.s.lightbox.setOpenInput(c.focus_visible);
            }
            c.requestFrame();
        }
    } else {
        if (is_hybrid_candidate) {
            // Request desktop sidecar renderer once per hash
            const already = if (state) |s| s.mermaid_requested.contains(bmp_hash) else false;
            if (!already) {
                if (state) |s| try s.mermaid_requested.put(f.s.allocator, bmp_hash, {});
                try f.emit(.{ .request_mermaid_bitmap = .{ .hash = bmp_hash, .source = src, .dark = c.palette.dark } });
            }
            const banner = rect(body.x, body.y, body.w, 24);
            try c.border(banner, 6, alpha(c.palette.info, 0.09), alpha(c.palette.info, 0.25), 1);
            try c.icon(.sparkles, rect(banner.x + 7, banner.y + 5.5, 13, 13), c.palette.info);
            const msg = try std.fmt.allocPrint(c.temp(), "{s} · {s}", .{ mermaid_kind.label(), f.s.tr("Sidecar diagram renderer requested", "已请求侧车渲染器生成图表") });
            try c.label(rect(banner.x + 25, banner.y, @max(0, banner.w - 30), banner.h), msg, 11.5, c.palette.info, false);
        }
        if (prepared_code) |*pc| switch (pc.*) {
            .cached => |cf| _ = try cf.paint(f, key, b.keyId(key, "text"), code_area, true),
            .window => |*w| {
                const sel_id = b.keyId(key, "text");
                if (w.cached) |cf| {
                    _ = try cf.paintWindow(f, sel_id, w.area, w.selection);
                } else if (w.live) |*lf| {
                    try lf.paintWindow(w.selection);
                } else if (selectionActive(c)) {
                    try c.selection.register(c.a, c.temp(), sel_id, w.selection.bounds, w.selection.source, .{});
                }
            },
            .streaming => |*sf| try sf.flow.paintWithTail(
                f,
                b.keyId(key, "text"),
                code_area,
                sf.src,
                if (sf.tail) |*tf| tf else null,
                sf.tail_byte_offset,
                sf.source_base,
                sf.reveal,
                sf.projection,
            ),
            .live => |*lf| try lf.paint(),
        };
    }
    return h;
}
fn callout(f: *b.Frame, key: u64, doc: *const md.Document, block: md.Block, area: b.R, draw: bool, state: ?*MarkdownState, size: f32, prose: Ink, opts: ProseOptions) !f32 {
    const c = f.c;
    const alert = block.alert.?;
    const ink = alertInk(c, alert);
    const title, const icon: b.w.IconId = switch (alert) {
        .note => .{ f.s.tr("Note", "提示"), .info },
        .tip => .{ f.s.tr("Tip", "技巧"), .sparkles },
        .important => .{ f.s.tr("Important", "重要"), .circle_alert },
        .warning => .{ f.s.tr("Warning", "警告"), .alert_triangle },
        .caution => .{ f.s.tr("Caution", "注意"), .shield_alert },
    };
    const body = area.inset(.{ .left = 17, .right = 14, .top = 35 });
    const line_h = size * opts.line_height;
    const can_cache = state != null and opts.blockSettled(block.source.end) and block.spans.len() > 0;
    var cached_cf: ?*inline_flow.CachedFlow = null;
    var live_flow: ?Flow = null;
    var body_h: f32 = 0;
    if (block.spans.len() > 0) {
        if (can_cache) {
            var ch = std.hash.Wyhash.init(0xca11007);
            ch.update(std.mem.asBytes(&size));
            ch.update(doc.source[block.source.start..@min(doc.source.len, block.source.end)]);
            const ck = makeFlowCacheKey(c, body.w, line_h, ch.final(), prose);
            if (lookupCachedFlow(c, state, key, ck, c.serial)) |cf| {
                cached_cf = cf;
                body_h = cf.height;
            } else {
                var flow = Flow.init(f, key, rect(0, 0, body.w, 0), line_h, false);
                const mark = flow.beginCapture();
                defer flow.endCapture(mark);
                try spans(&flow, doc, block.spans, size, .regular, prose, opts);
                try flow.layout(false);
                cached_cf = try storeCachedFlow(state, f.s.allocator, key, &flow, ck, c.serial);
                body_h = flow.height;
            }
        } else {
            var flow = Flow.init(f, key, body, line_h, draw);
            opts.bind(&flow, block.source.start);
            try spans(&flow, doc, block.spans, size, .regular, prose, opts);
            try flow.layout(false);
            body_h = flow.height;
            live_flow = flow;
        }
    }
    const h = if (block.spans.len() == 0) @as(f32, 37) else 35 + body_h + 10;
    if (draw) {
        const card = rect(area.x, area.y, area.w, h);
        if (card.intersect(c.layer.clip).isEmpty() and !selectionActive(c)) return h;
        try c.border(card, 10, alpha(ink, 0.07), alpha(ink, 0.22), 1);
        try c.scene.pushClip(c.pixels(card), 10 * c.scale);
        defer c.scene.popClip() catch unreachable;
        try c.box(rect(area.x, area.y, 3.5, h), 0, ink);
        try c.icon(icon, rect(body.x, area.y + 10, 16, 16), ink);
        try c.labelWeight(rect(body.x + 23, area.y + 6, body.w - 23, 24), title, 14, .bold, ink, false);
        if (cached_cf) |cf| {
            _ = try cf.paint(f, key, b.keyId(key, "text"), body, true);
        } else if (live_flow) |*lf| {
            try lf.paint();
        }
    }
    return h;
}
const Attributes = std.StringHashMapUnmanaged([]const u8);
fn attribute(attrs: Attributes, keys: []const []const u8) []const u8 {
    for (keys) |key| if (attrs.get(key)) |v| if (v.len != 0) return v;
    return "";
}
fn directiveChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_';
}
const Directive = struct { text: []const u8, len: usize };
fn directive(a: std.mem.Allocator, src: []const u8, streaming: bool) !?Directive {
    var i: usize = 0;
    while (i < src.len and src[i] == ':') i += 1;
    const colons = i;
    if (colons > 3) return null;
    while (i < src.len and directiveChar(src[i])) i += 1;
    const tag = src[colons..i];
    const partial = Directive{ .text = "", .len = src.len };
    if (!std.ascii.startsWithIgnoreCase(tag, "codex-") and !std.ascii.eqlIgnoreCase(tag, "file-citation")) {
        if (streaming and i == src.len and (std.ascii.startsWithIgnoreCase("codex-", tag) or std.ascii.startsWithIgnoreCase("file-citation", tag))) return partial;
        return null;
    }
    var label: []const u8 = "";
    if (i < src.len and src[i] == '[') {
        const close = std.mem.indexOfScalarPos(u8, src, i + 1, ']') orelse return if (streaming) partial else null;
        label = src[i + 1 .. close];
        i = close + 1;
    }
    if (i == src.len) return if (streaming) partial else null;
    if (src[i] != '{') return null;
    i += 1;
    var attrs: Attributes = .empty;
    while (i < src.len and i <= 2048) {
        if (src[i] == '}') break;
        if (!directiveChar(src[i])) {
            i += 1;
            continue;
        }
        const start = i;
        while (i < src.len and directiveChar(src[i])) i += 1;
        const key = src[start..i];
        while (i < src.len and std.ascii.isWhitespace(src[i])) i += 1;
        if (i == src.len or src[i] != '=') continue;
        i += 1;
        while (i < src.len and std.ascii.isWhitespace(src[i])) i += 1;
        if (i == src.len) break;
        const quote: u8 = if (src[i] == '\'' or src[i] == '"') src[i] else 0;
        if (quote != 0) i += 1;
        const begin = i;
        while (i < src.len and i <= 2048) : (i += 1) {
            if (quote == 0 and (src[i] == '}' or std.ascii.isWhitespace(src[i]))) break;
            if (quote != 0 and src[i] == quote) break;
            if (quote != 0 and src[i] == '\\' and i + 1 < src.len and (src[i + 1] == quote or src[i + 1] == '\\')) i += 1;
        }
        try attrs.put(a, try std.ascii.allocLowerString(a, key), src[begin..i]);
        if (quote != 0 and i < src.len) i += 1;
    }
    if (i >= src.len or src[i] != '}') return if (streaming and src.len <= 2048) partial else null;
    i += 1;
    if (colons == 3) {
        var lines = std.mem.splitScalar(u8, src[i..], '\n');
        if (std.mem.trim(u8, lines.next().?, " \t\r").len == 0) {
            const begin = lines.index orelse src.len - i;
            while (lines.next()) |line| {
                const end = (lines.index orelse (src.len - i + 1)) - 1;
                if (end - begin > 1024) break;
                if (b.same(std.mem.trim(u8, line, " \r\t"), ":::")) {
                    if (label.len == 0) label = std.mem.trim(u8, src[i + begin .. i + end - line.len], " \t\r\n");
                    i += end;
                    break;
                }
            }
        }
    }
    label = b.fallback(label, attribute(attrs, &.{ "label", "title", "name", "text" }));
    const target = attribute(attrs, &.{ "path", "file", "file_path", "filepath", "url", "href" });
    if (target.len == 0) {
        if (label.len == 0) {
            const cmd = attribute(attrs, &.{ "command", "cmd" });
            if (cmd.len == 0) return null;
            label = try std.fmt.allocPrint(a, "\x60{s}\x60", .{try std.mem.replaceOwned(u8, a, cmd, "\x60", "'")});
        }
        return .{ .text = label, .len = i };
    }
    const uri = std.mem.indexOf(u8, target, "://") != null;
    const path = try std.mem.replaceOwned(u8, a, target, "\\", "/");
    const base = if (std.mem.findLastAny(u8, path, "/")) |j| path[j + 1 ..] else path;
    label = b.fallback(label, base);
    const start = attribute(attrs, &.{ "line", "line_number", "lines", "line_range", "start_line", "line_start" });
    const end = attribute(attrs, &.{ "end_line", "line_end" });
    var frag: []const u8 = "";
    if (start.len > 0) {
        const lo = std.mem.trimStart(u8, start, "Ll");
        const hi = std.mem.trimStart(u8, end, "Ll");
        const range = if (hi.len > 0 and !b.same(lo, hi)) try std.fmt.allocPrint(a, "{s}-{s}", .{ lo, hi }) else lo;
        label = try std.fmt.allocPrint(a, "{s}:{s}", .{ label, range });
        frag = if (hi.len > 0 and !b.same(lo, hi)) try std.fmt.allocPrint(a, "#L{s}-L{s}", .{ lo, hi }) else try std.fmt.allocPrint(a, "#L{s}", .{lo});
    }
    const sheet = attribute(attrs, &.{ "sheet", "sheet_name" });
    const slide = attribute(attrs, &.{ "slide", "slide_number" });
    const page = attribute(attrs, &.{ "page", "page_number" });
    if (sheet.len > 0) label = try std.fmt.allocPrint(a, "{s} · {s}", .{ label, sheet });
    if (slide.len > 0) label = try std.fmt.allocPrint(a, "{s} · Slide {s}", .{ label, slide }) else if (page.len > 0) label = try std.fmt.allocPrint(a, "{s} · p.{s}", .{ label, page });
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try w.writeByte('[');
    for (label) |ch| {
        if (ch == '\\' or ch == '[' or ch == ']') try w.writeByte('\\');
        try w.writeByte(ch);
    }
    try w.writeAll("](");
    if (!uri and std.mem.startsWith(u8, path, "/")) try w.writeAll("file://") else if (!uri and path.len > 2 and path[1] == ':' and path[2] == '/') try w.writeAll("file:///");
    for (path) |ch| {
        if (std.ascii.isAlphanumeric(ch) or std.mem.indexOfScalar(u8, if (uri) "/:-._~%#?=&+" else "/:-._~", ch) != null) try w.writeByte(ch) else try w.print("%{X:0>2}", .{ch});
    }
    if (std.mem.indexOfScalar(u8, path, '#') == null) try w.writeAll(frag);
    try w.writeByte(')');
    return .{ .text = out.written(), .len = i };
}

/// Rewrites `<picture>` (selecting dark/light `<source>` for `dark`) and `<img>` tags
/// outside fenced code blocks into standard Markdown `![alt](src)` image syntax.
pub fn normalizePictureHtml(a: std.mem.Allocator, src: []const u8, dark: bool) ![]const u8 {
    return normalizePictures(a, src, dark, null);
}

fn normalizePictures(a: std.mem.Allocator, src: []const u8, dark: bool, mapping: ?*inline_flow.Projection) ![]const u8 {
    if (std.mem.indexOfScalar(u8, src, '<') == null) return src;
    if (std.ascii.findIgnoreCase(src, "<picture") == null and std.ascii.findIgnoreCase(src, "<img") == null) return src;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    var in_fence = false;
    while (i < src.len) {
        // Track fenced code blocks line-by-line
        if (i == 0 or src[i - 1] == '\n') {
            const line_end = std.mem.indexOfScalarPos(u8, src, i, '\n') orelse src.len;
            const trimmed = std.mem.trimStart(u8, src[i..line_end], " \t");
            if (std.mem.startsWith(u8, trimmed, "```") or std.mem.startsWith(u8, trimmed, "~~~")) {
                in_fence = !in_fence;
                try out.appendSlice(a, src[i..@min(src.len, line_end + 1)]);
                i = @min(src.len, line_end + 1);
                continue;
            }
        }
        if (in_fence) {
            try out.append(a, src[i]);
            i += 1;
            continue;
        }
        if (src[i] == '`') {
            var n = i + 1;
            while (n < src.len and src[n] == '`') n += 1;
            if (std.mem.indexOfPos(u8, src, n, src[i..n])) |close| {
                const end = close + (n - i);
                try out.appendSlice(a, src[i..end]);
                i = end;
                continue;
            }
        }
        if (src[i] == '<' and std.ascii.startsWithIgnoreCase(src[i..], "<picture")) {
            if (std.ascii.findIgnoreCase(src[i..], "</picture>")) |rel_end| {
                const block = src[i .. i + rel_end + 10];
                const picked = html.picture(block, dark, .streaming);
                const start = out.items.len;
                if (picked.src.len > 0) try picked.appendMarkdown(a, &out);
                if (mapping) |m| try m.pictures.append(a, .{ .start = start, .end = out.items.len, .original_start = i, .original_end = i + rel_end + 10 });
                i += rel_end + 10;
                continue;
            }
        }
        if (src[i] == '<' and std.ascii.startsWithIgnoreCase(src[i..], "<img")) {
            if (std.mem.indexOfScalarPos(u8, src, i + 4, '>')) |gt| {
                const tag = src[i .. gt + 1];
                const img = html.image(tag, .streaming);
                if (img.src.len > 0) {
                    const start = out.items.len;
                    try img.appendMarkdown(a, &out);
                    if (mapping) |m| try m.pictures.append(a, .{ .start = start, .end = out.items.len, .original_start = i, .original_end = gt + 1 });
                    i = gt + 1;
                    continue;
                }
            }
        }
        try out.append(a, src[i]);
        i += 1;
    }
    return try out.toOwnedSlice(a);
}

pub const DetailsSegment = struct {
    is_details: bool = false,
    default_open: bool = false,
    summary: []const u8 = "",
    body: []const u8 = "",
};

/// Splits top-level `<details [open]><summary>...</summary>body</details>` blocks
/// outside fenced code blocks. Returns null if no `<details>` block is present.
pub fn splitDetailsSegments(a: std.mem.Allocator, src: []const u8) !?[]const DetailsSegment {
    if (std.mem.indexOfScalar(u8, src, '<') == null) return null;
    if (std.ascii.findIgnoreCase(src, "<details") == null) return null;
    var segs: std.ArrayList(DetailsSegment) = .empty;
    errdefer segs.deinit(a);
    var cursor: usize = 0;
    var i: usize = 0;
    var in_fence = false;
    var found = false;

    while (i < src.len) {
        if (i == 0 or src[i - 1] == '\n') {
            const line_end = std.mem.indexOfScalarPos(u8, src, i, '\n') orelse src.len;
            const trimmed = std.mem.trimStart(u8, src[i..line_end], " \t");
            if (std.mem.startsWith(u8, trimmed, "```") or std.mem.startsWith(u8, trimmed, "~~~")) {
                in_fence = !in_fence;
                i = @min(src.len, line_end + 1);
                continue;
            }
        }
        if (in_fence) {
            i += 1;
            continue;
        }
        if (src[i] == '<' and std.ascii.startsWithIgnoreCase(src[i..], "<details")) {
            const open_gt = std.mem.indexOfScalarPos(u8, src, i + 8, '>') orelse {
                i += 1;
                continue;
            };
            const open_tag = src[i .. open_gt + 1];
            const close_rel = std.ascii.findIgnoreCase(src[open_gt + 1 ..], "</details>") orelse {
                i += 1;
                continue;
            };
            const inner_start = open_gt + 1;
            const inner_end = inner_start + close_rel;
            const prose_before = std.mem.trim(u8, src[cursor..i], " \t\r\n");
            if (prose_before.len > 0) try segs.append(a, .{ .is_details = false, .body = prose_before });

            const inner = src[inner_start..inner_end];
            var summary: []const u8 = "Details";
            var body = inner;
            if (std.ascii.findIgnoreCase(inner, "<summary")) |s_start| {
                if (std.mem.indexOfScalarPos(u8, inner, s_start + 8, '>')) |s_gt| {
                    if (std.ascii.findIgnoreCase(inner[s_gt + 1 ..], "</summary>")) |s_end_rel| {
                        summary = std.mem.trim(u8, inner[s_gt + 1 .. s_gt + 1 + s_end_rel], " \t\r\n");
                        const after = s_gt + 1 + s_end_rel + 10;
                        body = std.mem.trim(u8, inner[after..], " \t\r\n");
                    }
                }
            }
            const default_open = std.ascii.findIgnoreCase(open_tag, " open") != null;
            try segs.append(a, .{
                .is_details = true,
                .default_open = default_open,
                .summary = b.fallback(summary, "Details"),
                .body = std.mem.trim(u8, body, " \t\r\n"),
            });
            found = true;
            i = inner_end + 10;
            cursor = i;
            continue;
        }
        i += 1;
    }
    if (!found) {
        segs.deinit(a);
        return null;
    }
    const tail = std.mem.trim(u8, src[cursor..], " \t\r\n");
    if (tail.len > 0) try segs.append(a, .{ .is_details = false, .body = tail });
    return try segs.toOwnedSlice(a);
}

// Projected Markdown and <details> children share the same incremental parser
// as a normal reply. Stable pointers survive nested projections growing the map.
fn fragmentDocument(f: *b.Frame, key: u64, source: []const u8, state: ?*MarkdownState) !*md.Document {
    const a = if (state != null) f.s.allocator else f.c.temp();
    if (state) |s| {
        if (s.fragments.get(key)) |doc| {
            if (std.mem.startsWith(u8, source, doc.source)) {
                if (source.len > doc.source.len) try doc.feed(source[doc.source.len..]);
            } else {
                const next = try md.parse(a, source);
                doc.deinit();
                doc.* = next;
            }
            return doc;
        }
    }
    const doc = try a.create(md.Document);
    errdefer a.destroy(doc);
    doc.* = try md.parse(a, source);
    errdefer doc.deinit();
    if (state) |s| try s.fragments.put(a, key, doc);
    return doc;
}

fn displayDocument(f: *b.Frame, key: u64, doc: *const md.Document, state: ?*MarkdownState, mapping: ?*inline_flow.Projection) !*const md.Document {
    const a = f.c.temp();
    var src = doc.source;
    const scan: DocScanMeta = if (state) |ms|
        ms.docScan(f.s.allocator, key, doc)
    else blk: {
        const fl = scanSliceFlags(src);
        break :blk .{ .src_len = src.len, .has_details = fl.details, .has_pictures = fl.pictures, .has_directives = fl.directives };
    };
    const pic_norm = if (scan.has_pictures) try normalizePictures(a, src, f.c.palette.dark, mapping) else src;
    const rewrote_html = !b.same(pic_norm, src);
    if (rewrote_html) src = pic_norm;

    const entries = f.store.timeline;
    const streaming_key = if (state) |s| s.streaming_key else null;
    const streaming = if (streaming_key) |active| active == key else f.run != null and entries.len > 0 and b.chat.entryKey(f.store.active_thread, entries[entries.len - 1]) == key;
    var limit = src.len;
    // A network chunk can end between the bytes of a scalar.
    if (limit > 0 and src[limit - 1] >= 128) {
        var lead = limit - 1;
        while (lead > 0 and src[lead] & 0xc0 == 0x80) lead -= 1;
        const len = std.unicode.utf8ByteSequenceLength(src[lead]) catch 1;
        if (len > limit - lead) limit = lead;
    }
    const has_directive = scan.has_directives or (rewrote_html and (std.ascii.findIgnoreCase(src, ":codex-") != null or std.ascii.findIgnoreCase(src, ":file-citation") != null));
    if (!rewrote_html and !streaming and !has_directive and limit == src.len) return doc;

    const working_doc = if (rewrote_html)
        try fragmentDocument(f, b.keyId(key, "picture-projection"), src[0..limit], state)
    else
        doc;
    if (!streaming and !has_directive and limit == src.len) return working_doc;

    // Fast path for live streaming without directives: only the trailing block
    // can end in a partial `[label](url` link, so skip scanning settled blocks.
    if (streaming and !has_directive) {
        if (working_doc.blocks.len > 0) {
            const last_block = working_doc.blocks[working_doc.blocks.len - 1];
            if (last_block.kind != .code_block and last_block.kind != .frontmatter) {
                const end = @min(limit, last_block.source.end);
                if (end == limit) {
                    var i: usize = last_block.source.start;
                    while (i < end) {
                        const ch = src[i];
                        if (ch == '\\') {
                            i += 2;
                            continue;
                        }
                        if (ch == '\x60') {
                            var n = i + 1;
                            while (n < end and src[n] == ch) n += 1;
                            if (std.mem.indexOfPos(u8, src[0..end], n, src[i..n])) |j| i = j + n - i else i = n;
                            continue;
                        }
                        if (ch == '[') {
                            const close = std.mem.indexOfScalarPos(u8, src[0..end], i + 1, ']');
                            if (close == null or close.? + 1 == end or
                                (src[close.? + 1] == '(' and std.mem.indexOfScalarPos(u8, src[0..end], close.? + 2, ')') == null))
                            {
                                limit = if (i > 0 and src[i - 1] == '!') i - 1 else i;
                                break;
                            }
                        }
                        i += 1;
                    }
                }
            }
        }
        if (limit == src.len) return working_doc;
        return fragmentDocument(f, b.keyId(key, "directive-projection"), src[0..limit], state);
    }

    var buf: std.ArrayList(u8) = .empty;
    var copied: usize = 0;
    var i: usize = 0;
    for (working_doc.blocks) |block| {
        const end = @min(limit, block.source.end);
        if (block.kind == .code_block or block.kind == .frontmatter) {
            i = @max(i, end);
            continue;
        }
        i = @max(i, block.source.start);
        while (i < end) {
            const ch = src[i];
            if (ch == '\\') {
                i += 2;
                continue;
            }
            if (ch == '\x60') {
                var n = i + 1;
                while (n < end and src[n] == ch) n += 1;
                if (std.mem.indexOfPos(u8, src[0..end], n, src[i..n])) |j| i = j + n - i else i = n;
                continue;
            }
            if (ch == ':' and (i == 0 or (!directiveChar(src[i - 1]) and src[i - 1] != '/' and src[i - 1] != ':'))) {
                if (try directive(a, src[i..limit], streaming)) |d| {
                    try buf.appendSlice(a, src[copied..i]);
                    const start = buf.items.len;
                    try buf.appendSlice(a, d.text);
                    if (mapping) |m| try m.directives.append(a, .{ .start = start, .end = buf.items.len, .original_start = i, .original_end = i + d.len });
                    i += d.len;
                    copied = i;
                    continue;
                }
            }
            // Hold a partial destination / label at the live tail, including inside GFM cells.
            if (streaming and ch == '[' and end == limit) {
                const close = std.mem.indexOfScalarPos(u8, src[0..end], i + 1, ']');
                if (close == null or close.? + 1 == end or
                    (src[close.? + 1] == '(' and std.mem.indexOfScalarPos(u8, src[0..end], close.? + 2, ')') == null))
                {
                    limit = if (i > 0 and src[i - 1] == '!') i - 1 else i;
                    break;
                }
            }
            i += 1;
        }
    }
    if (copied == 0 and limit == src.len) return working_doc;
    const shown = if (copied != 0) blk: {
        try buf.appendSlice(a, src[copied..limit]);
        break :blk buf.items;
    } else src[0..limit];
    return fragmentDocument(f, b.keyId(key, "directive-projection"), shown, state);
}

pub fn paint(f: *b.Frame, key: u64, doc: *const md.Document, r: b.R, draw: bool) !f32 {
    return paintWithState(f, key, doc, r, draw, null);
}
fn listMarker(c: *b.C, block: md.Block, x: f32, baseline: f32, size: f32) !void {
    const mid = baseline - size * 0.32;
    if (block.task != .none) {
        const box = rect(x + 1, mid - 5.5, 11, 11);
        const checked = block.task == .checked;
        try c.border(box, 3, if (checked) c.palette.accent else c.palette.surface, c.palette.accent, 1 / c.scale);
        if (checked) try c.icon(.check, box, c.palette.surface);
    } else if (block.ordered) {
        const number = try std.fmt.allocPrint(c.temp(), "{d}.", .{block.number});
        var line = try c.text.shapeSingleLine(number, .{ .px = size * c.scale, .tnum = true });
        defer line.deinit();
        try line.emit(c.scene, (x + 18) * c.scale - line.width, baseline * c.scale, c.palette.text_muted);
    } else {
        const d: f32 = if (block.indent_depth == 0) 4.5 else 4;
        try c.box(rect(x + 4, mid - d / 2, d, d), d / 2, c.palette.accent);
    }
}

const InlineImage = struct {
    path: []const u8,
    project_root_len: usize = 0,
    url: []const u8,
    alt: []const u8,
    link: []const u8 = "",
    local: bool,
    texture: ?b.image_lightbox.Texture = null,
    known_size: bool = false,
    box: b.R = .{},
    footer: b.R = .{},
    radius: f32 = 10,
    key: u64,
};

const BlockImages = struct {
    gallery: std.ArrayList(InlineImage) = .empty,
    has_text: bool = false,
};

fn inlineImage(f: *b.Frame, key: u64, doc: *const md.Document, span: md.InlineSpan) !?InlineImage {
    const a = f.c.temp();
    var alt = doc.text(span.text);
    var url = doc.text(span.url orelse return null);
    var link: []const u8 = "";
    if (span.kind == .link and std.mem.startsWith(u8, alt, "![") and std.mem.endsWith(u8, alt, ")")) {
        const split = std.mem.indexOf(u8, alt, "](") orelse return null;
        link = url;
        url = alt[split + 2 .. alt.len - 1];
        alt = alt[2..split];
    }
    // Only explicit Markdown images may request network content. Following
    // an ordinary web link, even one ending in .png, remains a user action.
    const remote = std.ascii.startsWithIgnoreCase(url, "https://");
    if (remote and span.kind != .image and link.len == 0) return null;
    if (!isSafeImageUrl(url)) return null;
    var project_root_len: usize = 0;
    const path = if (remote) url else blk: {
        const root = b.fallback(f.thread.Worktree, f.project.Path);
        const folders = f.project.Folders orelse &.{};
        if (workspaceFileWithFolders(a, root, folders, url)) |file| {
            // If resolved via a bound Workspace folder alias, resolve against
            // the folder's real path when available so symlinks aren't required.
            for (folders) |folder| {
                if (folder.Alias.len == 0 or folder.Path.len == 0) continue;
                if (file.len > folder.Alias.len + 1 and
                    std.mem.startsWith(u8, file, folder.Alias) and
                    file[folder.Alias.len] == '/')
                {
                    break :blk try std.fs.path.resolveAlloc(a, &.{ folder.Path, file[folder.Alias.len + 1 ..] });
                }
            }
            break :blk try std.fs.path.resolveAlloc(a, &.{ root, file });
        } else |err| switch (err) {
            error.OutOfMemory => return err,
            error.FileOutsideWorkspace, error.NoActiveProject => {
                const file = externalFile(a, root, f.snap.Projects orelse &.{}, url) catch |perr| switch (perr) {
                    error.OutOfMemory => return perr,
                    else => return null,
                };
                project_root_len = file.project_root_len;
                break :blk file.path;
            },
            else => return null,
        }
    };
    return .{ .path = path, .project_root_len = project_root_len, .url = url, .alt = b.fallback(alt, std.fs.path.basename(path)), .link = link, .local = !remote, .key = key };
}

// A label with emphasis or inline code can have several spans for one URL.
// Keep prose selectable in mixed paragraphs and place their previews below.
fn collectImages(f: *b.Frame, key: u64, doc: *const md.Document, block: md.Block) !BlockImages {
    // Remote paths belong to the host. Never resolve them in the local checkout.
    if (f.s.machines.host != null) return .{};
    var result: BlockImages = .{};
    var previous: ?md.Text = null;
    const items = block.spans.slice(doc.spans);
    for (items, 0..) |span, i| {
        if (span.url) |ref| {
            if (previous != null and std.meta.eql(previous.?, ref)) continue;
            previous = ref;
            if (try inlineImage(f, b.w.childId(key, i), doc, span)) |img| {
                try result.gallery.append(f.c.temp(), img);
                continue;
            }
        } else {
            const between_links = previous != null and i + 1 < items.len and items[i + 1].url != null;
            previous = null;
            if (span.kind == .soft_break or span.kind == .hard_break) continue;
            if (span.kind == .text) {
                const text = std.mem.trim(u8, doc.text(span.text), " \r\n\t");
                if (text.len == 0 or (between_links and b.same(text, "·"))) continue;
            }
        }
        result.has_text = true;
    }
    return result;
}

const ThumbnailSize = struct { w: f32, h: f32, radius: f32 };
fn imageDimensions(w: f32, h: f32, area_w: f32, group: bool) ThumbnailSize {
    const compact = w <= 260 and h <= 44;
    const max_w: f32 = if (compact or group) 260 else 480;
    const max_h: f32 = if (compact) 44 else if (group) 200 else 320;
    const scale = @min(1, @min(area_w, max_w) / @max(1, w), max_h / @max(1, h));
    return .{ .w = w * scale, .h = h * scale, .radius = if (compact) 6 else 10 };
}

fn imageFooter(f: *b.Frame, img: InlineImage) !bool {
    const c = f.c;
    const r = img.footer;
    if (r.isEmpty() or r.intersect(c.layer.clip).isEmpty()) return false;
    const caption = f.s.tr("Show in folder", "打开目录");
    const width = 30 + try b.textWidth(c, caption, 11.5, .medium);
    const compact = r.w < width + 66;
    const action = rect(r.right() - (if (compact) @as(f32, 24) else width), r.y, if (compact) 24 else width, 24);
    const id = b.keyId(img.key, "reveal");
    const hit = try c.control(id, action, true);
    if (hit.clicked) try f.emit(.{ .reveal_link = img.url });
    if (hit.hovered or (hit.focused and c.focus_visible)) try c.box(action, 6, c.palette.surface_hover);
    const ink = if (hit.hovered or hit.focused) c.palette.accent else c.palette.text_muted;
    try c.icon(.folder_open, rect(action.x + 6, action.y + 6, 12, 12), ink);
    if (!compact) try c.labelWeight(rect(action.x + 23, r.y, action.w - 25, 24), caption, 11.5, .medium, ink, false);
    if (compact and hit.hovered) try b.w.tooltip(c, action, caption);
    const label = rect(r.x + 2, r.y, @max(0, action.x - r.x - 6), 24);
    const file_id = b.keyId(img.key, "filename");
    const file = try c.control(file_id, label, true);
    if (c.contextClick(file_id) != null) try f.setContextLink(img.url);
    const active = file.hovered or (file.focused and c.focus_visible);
    try c.label(label, std.fs.path.basename(img.path), 11.5, if (active) c.palette.accent else c.palette.text_subtle, false);
    return file.clicked;
}

// Resolve asynchronous textures after line breaking. A wide gallery
// often wraps to several rows. Do not pin a whole extra row of images
// based on the previous row's y or the maximum standalone image height.
fn nearPreview(img: InlineImage, clip: b.R) bool {
    const bottom = if (img.known_size) @max(img.box.bottom(), if (img.footer.h > 0) img.footer.bottom() else img.box.bottom()) else img.box.y + 320 + 27;
    return img.box.y < clip.bottom() + 64 and bottom > clip.y - 64;
}

fn imageGroup(f: *b.Frame, images: []InlineImage, area: b.R, draw: bool) !f32 {
    const c = f.c;
    var x = area.x;
    var y = area.y + 4;
    var line_h: f32 = 0;
    var gallery: std.ArrayList(b.image_lightbox.GalleryItem) = .empty;
    var clicked: ?usize = null;
    var row_start: usize = 0;
    for (images, 0..) |*img, i| {
        // Measurement visits the entire document. Do not enqueue or pin every
        // full-size screenshot just to calculate off-screen block heights.
        const original = if (f.s.images) |*cache| blk: {
            if (draw and (!cache.compact_local or c.window == null) and y < c.layer.clip.bottom() + 64 and y + 320 + 27 + 64 > c.layer.clip.y) {
                img.texture = try cache.getScoped(c, img.path, if (images.len > 1) .inline_group else .inline_view, img.project_root_len);
            }
            break :blk cache.originalSize(img.path);
        } else null;
        img.known_size = original != null;
        const dims: ThumbnailSize = if (original) |wh| imageDimensions(b.num(wh[0]), b.num(wh[1]), area.w, images.len > 1) else .{ .w = @min(area.w, 38.5 + try b.textWidth(c, img.alt, 12, b.weight(560))), .h = 28, .radius = 8 };
        const footer = img.known_size and img.local and img.link.len == 0 and area.w >= 28;
        const width = if (footer) @min(area.w, @max(dims.w, 180)) else dims.w;
        if (x > area.x and x + width > area.right()) {
            alignImages(images[row_start..i], line_h);
            row_start = i;
            x = area.x;
            y += line_h + 8;
            line_h = 0;
        }
        img.box = rect(x, y, dims.w, dims.h);
        if (footer) img.footer = rect(x, img.box.bottom() + 3, width, 24);
        img.radius = dims.radius;
        x += width + 8;
        line_h = @max(line_h, dims.h + (if (footer) @as(f32, 27) else 0));
    }
    alignImages(images[row_start..], line_h);
    if (draw) for (images) |placed| {
        var img = placed;
        if (f.s.images) |*cache| {
            if (cache.compact_local and c.window != null and nearPreview(img, c.layer.clip)) {
                img.texture = try cache.getScoped(c, img.path, if (images.len > 1) .inline_group else .inline_view, img.project_root_len);
            }
        }
        const gallery_index = gallery.items.len;
        if (img.known_size and img.link.len == 0) {
            try gallery.append(c.temp(), .{ .path = img.path, .title = img.alt, .tile = img.box, .key = img.key, .size = 0, .radius = img.radius });
        }
        if (img.box.intersect(c.layer.clip).isEmpty() and img.footer.intersect(c.layer.clip).isEmpty()) continue;
        const hit = try c.control(img.key, img.box, true);
        const filename_clicked = try imageFooter(f, img);
        if (c.contextClick(img.key) != null) try f.setContextLink(b.fallback(img.link, img.url));
        if (img.texture) |tex| {
            if (f.s.lightbox.open and f.s.lightbox.origin_key == img.key) {
                f.s.lightbox.origin_rect = img.box;
            } else if (f.s.lightbox.closing_active and f.s.lightbox.closing_origin_key == img.key and f.s.lightbox.closing_origin_rect != null) {
                f.s.lightbox.closing_origin_rect = img.box;
            }
            if (img.link.len == 0 and (hit.clicked or filename_clicked)) clicked = gallery_index;
            if (!f.s.lightbox.isOriginHidden(img.key, c.scheduler.reduce_motion)) {
                const press = try c.tween(b.keyId(img.key, "press"), if (hit.pressed and !c.scheduler.reduce_motion) 1 else 0, 0.14, .easeOut);
                const box = img.box.inset(.symmetric(img.box.w * 0.02 * press, img.box.h * 0.02 * press));
                const raw_q = c.pixels(box);
                const is_inline_svg = tex.is_svg and img.radius <= 6;
                const draw_q = if (is_inline_svg)
                    b.ui.scene.Rect{ @round(raw_q[0]), @round(raw_q[1]), @round(raw_q[2]), @round(raw_q[3]) }
                else
                    raw_q;
                const draw_radius = if (is_inline_svg) @as(f32, 0) else img.radius * c.scale;
                const rev = try b.image_lightbox.stepImageReveal(c, img.key, tex);
                if (rev.animating or rev.opacity < 0.999) {
                    try c.box(box, if (is_inline_svg) 0 else img.radius, c.palette.surface_raised);
                }
                if (rev.scale > 1.0005 and !is_inline_svg) {
                    try c.scene.pushClip(draw_q, draw_radius);
                    defer c.scene.popClip() catch unreachable;
                    const img_first = c.scene.items.items.len;
                    const img_clip = c.scene.clips.items.len;
                    try c.scene.image(draw_q, 0, tex.handle, .{ 0, 0, 1, 1 }, tex.handle);
                    b.image_lightbox.applyImageReveal(c, img_first, img_clip, box, rev, true);
                } else {
                    const img_first = c.scene.items.items.len;
                    const img_clip = c.scene.clips.items.len;
                    try c.scene.image(draw_q, draw_radius, tex.handle, .{ 0, 0, 1, 1 }, tex.handle);
                    b.image_lightbox.applyImageReveal(c, img_first, img_clip, box, rev, false);
                }
                if (img.radius > 6) {
                    try c.border(box, img.radius, @splat(0), c.palette.border_subtle, 1);
                    if (img.link.len == 0 and hit.hovered and box.w >= 34 and box.h >= 34) {
                        const zoom = rect(box.right() - 34, box.y + 8, 26, 26);
                        try c.box(zoom, 7, b.ui.theme.rgba(15, 23, 42, 0.72));
                        try c.icon(.maximize_2, zoom.inset(.all(6.5)), b.ui.theme.hex(0xffffff));
                    }
                }
            }
        } else {
            const img_slot: b.image_lightbox.ImageSize = if (images.len > 1) .inline_group else .inline_view;
            const loading = if (f.s.images) |*cache| cache.isInFlight(img.path, img_slot) else false;
            if (loading) try b.image_lightbox.markImageLoading(c, img.key);
            if (img.known_size and img.box.h >= 56) {
                try c.box(img.box, img.radius, c.palette.surface_raised);
                const side = @min(@as(f32, 24), @min(img.box.w, img.box.h) * 0.45);
                const show_caption = img.alt.len > 0 and img.box.h >= side + 36 and img.box.w >= 72;
                const icon_y = img.box.y + (img.box.h - side) * 0.5 - (if (show_caption) @as(f32, 9) else 0);
                try c.icon(if (img.link.len > 0) .external_link else .image, rect(img.box.x + (img.box.w - side) * 0.5, icon_y, side, side), c.palette.icon_muted);
                if (show_caption) {
                    try c.label(rect(img.box.x + 12, icon_y + side + 6, img.box.w - 24, 18), img.alt, 11.5, c.palette.text_muted, true);
                }
                if (loading) try b.image_lightbox.paintLoadingSheen(c, img.box, img.radius, true);
                try c.border(img.box, img.radius, @splat(0), c.palette.border_subtle, 1);
            } else {
                try c.border(img.box, 8, if (hit.hovered) c.palette.surface_hover else c.palette.surface, c.palette.border_subtle, 1);
                if (loading) try b.image_lightbox.paintLoadingSheen(c, img.box, 8, true);
                try c.icon(if (img.link.len > 0) .external_link else .image, rect(img.box.x + 10, img.box.y + 7.75, 12.5, 12.5), c.palette.icon_muted);
                try c.labelWeight(rect(img.box.x + 28.5, img.box.y, @max(0, img.box.w - 38.5), 28), img.alt, 12, b.weight(560), c.palette.text, false);
            }
            if (hit.clicked and img.local and img.link.len == 0) try f.emit(.{ .open_link = img.url });
        }
        if (hit.clicked and img.link.len > 0) try f.emit(.{ .open_link = img.link });
    };
    if (clicked) |idx| try b.image_lightbox.openAttachmentGallery(f, gallery.items, idx);
    const height = y - area.y + line_h + 4;
    return if (b.ui.gpu.tracks_drawables and c.scale > 0) @ceil(height * c.scale) / c.scale else height;
}

fn alignImages(images: []InlineImage, height: f32) void {
    for (images) |*img| {
        const h = if (img.footer.h > 0) img.footer.bottom() - img.box.y else img.box.h;
        const shift = (height - h) / 2;
        img.box.y += shift;
        img.footer.y += shift;
    }
}

test "clicked paths keep extensionless and encoded local targets distinct from network URLs" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const windows = @import("builtin").os.tag == .windows;
    const base = if (windows) "C:/files" else "/files";
    const url = if (windows) "file://localhost/C:/files/" else "file://localhost/files/";
    for ([_][]const u8{ "LICENSE", ".env", "报告.附件", "result.data-v2" }) |name| {
        try t.expectEqualStrings(try std.fs.path.resolveAlloc(a, &.{ base, name }), try clickedFile(a, base, name));
    }
    try t.expectEqualStrings(try std.fs.path.resolveAlloc(a, &.{ base, "a #b%20" }), try clickedFile(a, "", url ++ "a%20%23b%2520#L3"));
    for ([_][]const u8{ "", "#anchor", "https://example.com/readme", "javascript:alert(1)", "//server/share" }) |link| {
        try t.expect(fileTarget(link) == null);
    }
    try t.expectError(error.FileOutsideWorkspace, clickedFile(a, base, "file://server/share"));
    try t.expectError(error.FileOutsideWorkspace, clickedFile(a, base, "%5C%5Cserver/share"));
    try t.expectError(error.NoActiveProject, clickedFile(a, "", "../README"));
}

test "local file links split source positions before decoding paths" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = if (@import("builtin").os.tag == .windows) "C:/repo" else "/repo";
    for ([_][]const u8{
        base ++ "/daemon/src/runtime/executor.zig:1752",
        "daemon/src/runtime/executor.zig:1752:4",
        "daemon/src/runtime/executor.zig#L1752-L1758",
    }) |url| {
        try t.expectEqualStrings("daemon/src/runtime/executor.zig", try workspaceFile(a, base, url));
    }
    try t.expectEqualStrings("executor.zig", fileTarget("executor.zig:1752").?);
    try t.expectEqualStrings("C:\\a\\b.zig", fileTarget("C:\\a\\b.zig:15:2").?);
    try t.expectEqualStrings("/tmp/a b.zig", try decodeLocalFileUrl(a, "file:///tmp/a%20b.zig:7:12"));
    try t.expectEqualStrings("/tmp/a:12", try decodeLocalFileUrl(a, "/tmp/a%3A12"));
    for ([_][]const u8{ "javascript:123", "data:123", "https://host:443", "https://host/a.zig:42", "//host/file:10", "file:123" }) |url|
        try t.expect(fileTarget(url) == null);
}

test "image links can reach registered sibling projects and folders only from the active root" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = if (@import("builtin").os.tag == .windows) "C:/repos" else "/repos";
    const root = base ++ "/api";
    const projects = [_]b.p.Project{
        .{ .Path = base ++ "/web" },
        .{ .Folders = &.{.{ .Alias = "assets", .Path = base ++ "/design" }} },
    };
    const file = try externalFile(a, root, &projects, "../web/a%2520b.png#preview");
    try t.expectEqualStrings(try std.fs.path.resolveAlloc(a, &.{base ++ "/web/a%20b.png"}), file.path);
    try t.expectEqualStrings(try std.fs.path.resolveAlloc(a, &.{base ++ "/web"}), file.path[0..file.project_root_len]);
    const folder = try externalFile(a, root, &projects, "..%5Cdesign%5Cicon.svg?raw");
    try t.expectEqualStrings(try std.fs.path.resolveAlloc(a, &.{base ++ "/design/icon.svg"}), folder.path);
    try t.expectError(error.FileOutsideWorkspace, externalFile(a, "", &projects, "../web/a.png"));
    for ([_][]const u8{
        "../web-backup/image.png", "%2e%2e/web/../private/a.png", base ++ "/api/../web/a.png",
        "file://server/web/a.png", "%5C%5Cserver/web/a.png",
    }) |url| try t.expectError(error.FileOutsideWorkspace, externalFile(a, root, &projects, url));
    try t.expectEqual(0, (try externalFile(a, root, &projects, base ++ "/other/a.png")).project_root_len);
    try t.expectEqualStrings("img/a.png", try workspaceFile(a, root, "./img/a.png#preview"));
}

test "image-only links separated by a middle dot render once, while mixed prose stays selectable" {
    const a = std.testing.allocator;
    const tester = try b.ui.tester.Tester.init(a, 600, 400, true);
    defer tester.deinit();
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    var store = try b.Store.init(a, "test");
    defer store.deinit();
    const root = if (@import("builtin").os.tag == .windows) "C:/repos" else "/repos";
    var f = b.Frame{
        .c = tester.ctx,
        .s = &work,
        .store = &store,
        .thread = .{ .Worktree = root ++ "/api" },
        .snap = .{ .Projects = &.{.{ .Path = root }} },
    };
    var doc = try md.parse(a,
        \\[one](../web/one.png) · [two](../web/two.png)
        \\
        \\See [one](../web/one.png) · [two](../web/two.png)
        \\
        \\[one](../web/one.png) · [other](../../private.png)
    );
    defer doc.deinit();
    const images = try collectImages(&f, 1, &doc, doc.blocks[0]);
    try std.testing.expectEqual(2, images.gallery.items.len);
    try std.testing.expect(!images.has_text);
    try std.testing.expect((try collectImages(&f, 2, &doc, doc.blocks[1])).has_text);
    const mixed = try collectImages(&f, 3, &doc, doc.blocks[2]);
    try std.testing.expect(mixed.has_text and mixed.gallery.items.len == 1);
}

test "explicit absolute local images and bullet image links render inline while traversals stay blocked" {
    const a = std.testing.allocator;
    const tester = try b.ui.tester.Tester.init(a, 600, 400, false);
    defer tester.deinit();
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    var store = try b.Store.init(a, "test");
    defer store.deinit();
    const is_win = @import("builtin").os.tag == .windows;
    const root = if (is_win) "D:/code/project" else "/code/project";
    var f = b.Frame{
        .c = tester.ctx,
        .s = &work,
        .store = &store,
        .thread = .{ .Worktree = root },
        .snap = .{ .Projects = &.{.{ .Path = root }} },
    };
    const src = if (is_win)
        \\![probe](file:///C:/Users/tester/.gemini/scratch/probe%201.png)
        \\
        \\- Preview: [probe.png](file:///C:/Users/tester/.gemini/scratch/probe.png)
        \\
        \\![blocked](../../secret.png)
        \\
        \\![unc](file://server/share/shot.png)
    else
        \\![probe](file:///tmp/scratch/probe%201.png)
        \\
        \\- Preview: [probe.png](file:///tmp/scratch/probe.png)
        \\
        \\![blocked](../../secret.png)
        \\
        \\![unc](file://server/share/shot.png)
    ;
    var doc = try md.parse(a, src);
    defer doc.deinit();
    const img_only = try collectImages(&f, 1, &doc, doc.blocks[0]);
    try std.testing.expectEqual(@as(usize, 1), img_only.gallery.items.len);
    try std.testing.expect(!img_only.has_text);
    try std.testing.expectEqual(@as(usize, 0), img_only.gallery.items[0].project_root_len);
    const expected = if (is_win) "C:\\Users\\tester\\.gemini\\scratch\\probe 1.png" else "/tmp/scratch/probe 1.png";
    try std.testing.expectEqualStrings(expected, img_only.gallery.items[0].path);

    const bullet = try collectImages(&f, 2, &doc, doc.blocks[1]);
    try std.testing.expectEqual(@as(usize, 1), bullet.gallery.items.len);
    try std.testing.expect(bullet.has_text);

    const rel_escape = try collectImages(&f, 3, &doc, doc.blocks[2]);
    try std.testing.expectEqual(@as(usize, 0), rel_escape.gallery.items.len);

    const unc = try collectImages(&f, 4, &doc, doc.blocks[3]);
    try std.testing.expectEqual(@as(usize, 0), unc.gallery.items.len);
}

test "Markdown thumbnail bounds preserve aspect and badge radius" {
    const single = imageDimensions(1000, 500, 600, false);
    try std.testing.expectEqual(@as(f32, 480), single.w);
    const group = imageDimensions(500, 1000, 600, true);
    try std.testing.expectEqual(@as(f32, 200), group.h);
    try std.testing.expectEqual(@as(f32, 6), imageDimensions(220, 40, 600, true).radius);
}

pub fn paintWithState(f: *b.Frame, key: u64, raw: *const md.Document, r: b.R, draw: bool, state: ?*MarkdownState) !f32 {
    return paintProse(f, key, raw, r, draw, state, f.s.chat_font_size, f.c.palette.text, .{});
}

pub fn paintProse(f: *b.Frame, key: u64, raw: *const md.Document, r: b.R, draw: bool, state: ?*MarkdownState, base: f32, prose: Ink, options: ProseOptions) !f32 {
    var opts = options;
    opts.streaming = (state != null and state.?.streaming_key == key) or
        if (f.s.timeline.streams.getPtr(key)) |pacer| pacer.revision != null or pacer.pacing else false;
    // Handle collapsible <details>/<summary> GFM blocks cleanly before normal block rendering.
    const may_have_details = if (state) |ms| ms.docScan(f.s.allocator, key, raw).has_details else true;
    if (may_have_details) {
        if (try splitDetailsSegments(f.c.temp(), raw.source)) |segs| {
            const c = f.c;
            const gap = base * 0.55;
            var y: f32 = 0;
            for (segs, 0..) |seg, si| {
                const last_seg = si + 1 == segs.len;
                const skey = b.w.childId(b.keyId(key, "details.seg"), si);
                var sub_opts = opts;
                sub_opts.anchor = null;
                sub_opts.windowed = false;
                sub_opts.trim_trailing_gap = opts.trim_trailing_gap and last_seg;
                if (seg.body.len != 0) sub_opts.offset += @intFromPtr(seg.body.ptr) - @intFromPtr(raw.source.ptr);
                if (!seg.is_details) {
                    const sub = try fragmentDocument(f, skey, seg.body, state);
                    y += try paintBlocks(f, skey, sub, rect(r.x, r.y + y, r.w, 0), draw, state, base, prose, sub_opts);
                } else {
                    const head_id = b.w.childId(skey, b.id("details"));
                    const mem = try c.memory(head_id);
                    var is_open = if (state) |s| s.details_open.get(head_id) orelse seg.default_open else if (mem.index == 0) seg.default_open else mem.index == 2;
                    if (activated(c, head_id)) is_open = !is_open;
                    if (draw) {
                        if (state) |s| {
                            try s.details_open.put(f.s.allocator, head_id, is_open);
                        } else mem.index = if (is_open) 2 else 1;
                    }
                    const header_h: f32 = 34;
                    var body_h: f32 = 0;
                    const sub_doc: ?*md.Document = if (is_open and seg.body.len > 0) blk: {
                        const sd = try fragmentDocument(f, skey, seg.body, state);
                        body_h = try paintBlocks(f, b.keyId(skey, "body"), sd, rect(r.x + 14, r.y + y + header_h + 6, @max(1, r.w - 28), 0), false, state, base, prose, sub_opts);
                        break :blk sd;
                    } else null;
                    const total_h = header_h + (if (is_open and body_h > 0) body_h + 14 else 0);
                    if (draw) {
                        const card = rect(r.x, r.y + y, r.w, total_h);
                        try c.border(card, 10, c.palette.surface, c.palette.border_subtle, 1);
                        const head_r = rect(card.x + 1, card.y + 1, card.w - 2, header_h - 1);
                        const hit = try c.control(head_id, head_r, true);
                        if (hit.hovered or hit.focused) try c.box(head_r, 9, c.palette.surface_hover);
                        try b.live_shimmer.paintChevron(c, rect(head_r.x + 10, head_r.y + 11, 12, 12), if (is_open) 1 else 0);
                        try c.labelWeight(rect(head_r.x + 28, head_r.y, @max(0, head_r.w - 38), head_r.h), seg.summary, 13, .medium, c.palette.text, false);
                        if (is_open) {
                            if (sub_doc) |sd| {
                                try c.box(rect(card.x + 10, card.y + header_h, card.w - 20, 1), 0, c.palette.border_subtle);
                                _ = try paintBlocks(f, b.keyId(skey, "body"), sd, rect(r.x + 14, r.y + y + header_h + 6, @max(1, r.w - 28), 0), true, state, base, prose, sub_opts);
                            }
                        }
                    }
                    y += total_h + if (opts.trim_trailing_gap and last_seg) @as(f32, 0) else gap;
                }
            }
            return y;
        }
    }
    return paintBlocks(f, key, raw, r, draw, state, base, prose, opts);
}

const BlockPaintResult = struct {
    height: f32,
    has_dynamic: bool = false,
};

fn paintIndexedParagraph(
    f: *b.Frame,
    ms: *MarkdownState,
    key: u64,
    ck: inline_flow.CacheKey,
    doc: *const md.Document,
    block: md.Block,
    area: b.R,
    size: f32,
    prose: Ink,
    opts: ProseOptions,
    draw: bool,
) !f32 {
    const c = f.c;
    const a = f.s.allocator;
    const line = size * opts.line_height;
    var geometry = ck;
    geometry.theme_sig = 0;
    const index = blk: {
        if (ms.prose_indexes.get(key)) |cached| {
            if (std.meta.eql(cached.key, geometry)) break :blk cached;
        }
        var flow = Flow.init(f, key, rect(0, 0, area.w, 0), line, false);
        const mark = flow.beginCapture();
        defer flow.endCapture(mark);
        try spans(&flow, doc, block.spans, size, .regular, prose, opts);
        const next = try inline_flow.ProseIndex.build(&flow, geometry);
        errdefer next.release();
        const bytes = next.retainedBytes();
        ms.removeProseIndex(key);
        while (ms.prose_bytes + bytes > 4 << 20 or ms.prose_indexes.count() >= 16) {
            ms.removeProseIndex(ms.oldestProseIndex() orelse break);
        }
        try ms.prose_indexes.put(a, key, next);
        ms.prose_bytes += bytes;
        break :blk next;
    };
    index.touched = c.serial;
    if (!draw or index.bytes.len == 0 or index.lines.items.len == 0 or area.w <= 0) return index.height;
    const bounds = rect(area.x, area.y, area.w, index.height);
    const selection_id = b.keyId(key, "text");
    const clip = c.layer.clip;
    if (bounds.intersect(clip).isEmpty()) {
        if (selectionActive(c)) {
            try index.retainForFrame(f);
            try c.selection.registerBorrowed(c.a, c.temp(), selection_id, bounds, index.bytes, .{});
        }
        return index.height;
    }
    // Quantize the window so small wheel deltas reuse exactly the same page.
    const first, const end = index.pageRange(clip.y - area.y, clip.bottom() - area.y);
    const page_id = b.keyId(key, "prose.window");
    var page_key = ck;
    page_key.content_hash = std.hash.Wyhash.hash(ck.content_hash, std.mem.asBytes(&[2]usize{ first, end }));
    const page = lookupCachedFlow(c, ms, page_id, page_key, c.serial) orelse blk: {
        var flow = Flow.init(f, key, rect(0, 0, area.w, 0), line, false);
        const mark = flow.beginCapture();
        defer flow.endCapture(mark);
        try index.materialize(&flow, first, end, prose);
        break :blk (try storeCachedFlow(ms, a, page_id, &flow, page_key, c.serial)).?;
    };
    const row = index.lines.items[first];
    try index.retainForFrame(f);
    _ = try page.paintWindow(f, selection_id, rect(area.x, area.y + row.y, area.w, page.height), .{
        .bounds = bounds,
        .source = index.bytes,
        .start = row.start,
        .paragraph = index,
    });
    return index.height;
}

fn paintSingleBlock(
    f: *b.Frame,
    key: u64,
    doc: *const md.Document,
    block: md.Block,
    i: usize,
    r: b.R,
    y_start: f32,
    draw: bool,
    state: ?*MarkdownState,
    base: f32,
    prose: Ink,
    opts: ProseOptions,
    known_height: ?f32,
) !BlockPaintResult {
    const c = f.c;
    const gap = base * 0.55;
    const last = i + 1 == doc.blocks.len;
    const trim_last = opts.trim_trailing_gap and last;
    const block_key = b.w.childId(key, i);
    var y = y_start;
    var has_dynamic = false;
    switch (block.kind) {
        .code_block => {
            if (block.is_mermaid) has_dynamic = true;
            y += (try codeCard(f, block_key, doc, block, rect(r.x, r.y + y, r.w, 0), draw, state, opts)) + if (trim_last) @as(f32, 0) else gap;
        },
        .alert => y += (try callout(f, block_key, doc, block, rect(r.x, r.y + y, r.w, 0), draw, state, base, prose, opts)) + if (trim_last) @as(f32, 0) else gap,
        .thematic_break => {
            if (draw) try c.box(rect(r.x, r.y + y + 7, r.w, 1), 0, c.palette.border);
            y += 16;
        },
        .table => {
            y += try table(f, block_key, doc, block, rect(r.x, r.y + y, r.w, 0), draw, state, prose, opts);
            if (!trim_last) y += gap;
        },
        .frontmatter => {
            for (block.fields.slice(doc.fields), 0..) |field, j| {
                var flow = Flow.init(f, b.w.childId(block_key, j), rect(r.x, r.y + y, r.w, 0), 20, draw);
                opts.bind(&flow, field.key.range.start);
                try flow.run(doc.text(field.key), .{ .mono = true, .tnum = true, .size = 12.5 }, c.palette.accent);
                try flow.run("  ", .{}, c.palette.text);
                flow.source_cursor = opts.offset + field.value.range.start;
                try flow.run(doc.text(field.value), .{ .size = 13 }, c.palette.text_muted);
                try flow.layout(false);
                try flow.paint();
                y += flow.height;
            }
        },
        else => {
            const heading = block.kind == .heading;
            const list = block.kind == .list_item;
            const level = std.math.clamp(block.level, 1, 6) - 1;
            const size = if (heading) base * ([_]f32{ 1.35, 1.22, 1.11, 1.05, 1, 1 })[level] else base;
            if (heading and i > 0) y += base * ([_]f32{ 0.95, 0.85, 0.72, 0.62, 0.55, 0.55 })[level];
            const depth = if (list) @min(b.num(block.indent_depth) * 18, r.w * 0.4) else 0;
            const gutter: f32 = if (list) (if (block.ordered and block.task == .none) @as(f32, 22) else 16) else if (block.kind == .blockquote) 15 else 0;
            const indent = depth + gutter;
            const flow_area = rect(r.x + indent, r.y + y, @max(0, r.w - indent), 0);
            const line_h = size * opts.line_height;
            const weight: b.w.FontWeight = if (!heading) .regular else if (level == 0) b.weight(650) else b.weight(620);
            const trail = if (heading) base * ([_]f32{ 0.45, 0.40, 0.34, 0.30, 0.28, 0.28 })[level] else if (list) base * 0.35 else gap;
            const images = if (block.kind == .paragraph or list or block.kind == .blockquote) try collectImages(f, block_key, doc, block) else BlockImages{};
            const show_text = images.gallery.items.len == 0 or images.has_text;
            y += if (show_text) text_block: {
                // Keep off-screen text in document order for cross-viewport copy.
                // Its height is already known. Replaying spans (including Markdown
                // breaks and link labels) avoids retaining every shaped glyph while
                // dragging. Near the pointer we keep the usual exact hit geometry.
                if (known_height) |h| {
                    if (draw and images.gallery.items.len == 0 and selectionActive(c) and
                        (r.y + y_start + h < c.layer.clip.y - 48 or flow_area.y > c.layer.clip.bottom() + 48))
                    {
                        const text_h = @max(0, h - (y - y_start) - (if (trim_last) 0 else trail));
                        var hidden = Flow.init(f, block_key, flow_area, line_h, false);
                        const mark = hidden.beginCapture();
                        defer hidden.endCapture(mark);
                        try spans(&hidden, doc, block.spans, size, weight, prose, opts);
                        if (hidden.bytes.items.len > 0 and text_h > 0 and flow_area.w > 0) {
                            const bounds = rect(flow_area.x, flow_area.y, flow_area.w, text_h);
                            try c.selection.register(c.a, c.temp(), hidden.selection_id, bounds, hidden.bytes.items, .{});
                        }
                        return .{ .height = h };
                    }
                }
                if (state) |ms| if (opts.blockCanCache(block.source.end, last)) {
                    var bh = std.hash.Wyhash.init(0xbf10c4 ^ doc.reference_signature);
                    bh.update(&.{ @backingInt(block.kind), block.level, @backingInt(weight) });
                    bh.update(std.mem.asBytes(&size));
                    const src_end = @min(doc.source.len, block.source.end);
                    const src_start = @min(src_end, block.source.start);
                    if (src_start == 0 and src_end == doc.source.len and src_end >= 32 * 1024) {
                        const sig = doc.sourceSignature();
                        bh.update(std.mem.asBytes(&sig));
                    } else bh.update(doc.source[src_start..src_end]);
                    const ck = makeFlowCacheKey(c, flow_area.w, line_h, bh.final(), prose);
                    // Materialized fragments borrow file paths and URLs from the
                    // stream until storeCachedFlow copies them into its own buffer.
                    const stream = ms.prose_streams.fetchRemove(block_key);
                    defer if (stream) |entry| entry.value.destroy();
                    if (opts.windowed and block.kind == .paragraph and src_end - src_start >= 32 * 1024) {
                        break :text_block try paintIndexedParagraph(f, ms, block_key, ck, doc, block, flow_area, size, prose, opts, draw);
                    }
                    const cached = if (lookupCachedFlow(c, state, block_key, ck, c.serial)) |hit| hit else blk: {
                        var flow = Flow.init(f, block_key, rect(0, 0, flow_area.w, 0), line_h, false);
                        const mark = flow.beginCapture();
                        defer flow.endCapture(mark);
                        // Large settled documents keep per-block offsets. A
                        // height pass only needs line breaks and metrics. Build
                        // selectable geometry when a block enters the viewport.
                        if (known_height == null and stream == null and !opts.streaming and opts.reveal == null and
                            doc.blocks.len >= 16 and doc.source.len > 32 * 1024 and
                            (!draw or (!selectionActive(c) and flow_area.y > c.layer.clip.bottom() + 48)))
                        {
                            flow.capture = false;
                        }
                        try spans(&flow, doc, block.spans, size, weight, prose, opts);
                        if (stream) |entry| {
                            try flow.layoutWithStreamingCache(entry.value, makeStreamingLayoutKey(c, flow_area.w, line_h, prose));
                        } else {
                            try flow.layout(false);
                        }
                        if (!flow.capture) break :text_block flow.height;
                        break :blk try storeCachedFlow(state, f.s.allocator, block_key, &flow, ck, c.serial);
                    };
                    if (cached) |cf| {
                        const block_bounds = rect(r.x, r.y + y, r.w, cf.height);
                        const visible = !block_bounds.intersect(c.layer.clip).isEmpty();
                        if (draw and (visible or selectionActive(c))) {
                            if (visible and list) try listMarker(c, block, r.x + depth, flow_area.y + cf.first_baseline, size);
                            if (visible and block.kind == .blockquote) try c.box(rect(r.x, r.y + y, 3, cf.height), 1.5, c.palette.border_strong);
                            _ = try cf.paint(f, block_key, b.keyId(block_key, "text"), flow_area, true);
                        }
                        break :text_block cf.height;
                    }
                };
                var flow = Flow.init(f, block_key, flow_area, line_h, draw);
                opts.bind(&flow, block.source.start);
                try spans(&flow, doc, block.spans, size, weight, prose, opts);
                if (state) |ms| {
                    const prose_cache = ms.prose_streams.get(block_key) orelse blk: {
                        if (ms.prose_streams.count() >= 8) ms.clearProseStreams();
                        const created = try inline_flow.StreamingProseCache.create(f.s.allocator);
                        errdefer created.destroy();
                        try ms.prose_streams.put(f.s.allocator, block_key, created);
                        break :blk created;
                    };
                    prose_cache.touched = c.serial;
                    const lk = makeStreamingLayoutKey(c, flow_area.w, line_h, prose);
                    try flow.layoutWithStreamingCache(prose_cache, lk);
                } else {
                    try flow.layout(false);
                }
                if (draw and list) try listMarker(c, block, r.x + depth, flow.first_baseline, size);
                if (draw and block.kind == .blockquote) try c.box(rect(r.x, r.y + y, 3, flow.height), 1.5, c.palette.border_strong);
                try flow.paint();
                break :text_block flow.height;
            } else 0;
            if (images.gallery.items.len != 0) {
                has_dynamic = true;
                if (draw and !show_text and list) try listMarker(c, block, r.x + depth, flow_area.y + size, size);
                const image_area = rect(flow_area.x, r.y + y, flow_area.w, 0);
                const ih = try imageGroup(f, images.gallery.items, image_area, draw);
                if (draw and block.kind == .blockquote) try c.box(rect(r.x, image_area.y, 3, ih), 1.5, c.palette.border_strong);
                y += ih;
            }
            if (!trim_last) y += trail;
        },
    }
    return .{ .height = y - y_start, .has_dynamic = has_dynamic };
}

fn makeDocBlockLayoutConfig(c: *const b.C, area_w: f32, base: f32, opts: ProseOptions, references: u64) DocBlockLayoutConfig {
    const sans, const mono = c.text.fontKeys();
    return .{
        .references = references,
        .width_q = @intFromFloat(@round(@max(0, area_w) * 4)),
        .base_q = @intFromFloat(@round(@max(0, base) * 4)),
        .line_h_q = @intFromFloat(@round(@max(0, opts.line_height) * 16)),
        .scale_q = @intFromFloat(std.math.clamp(@round(c.scale * 16), 1, 65535)),
        .font_sig = (@as(u32, sans) << 16) | mono,
        .trim_trailing_gap = opts.trim_trailing_gap,
        .windowed = opts.windowed,
    };
}

fn firstVisibleBlock(offsets: []const f32, clip_top: f32) usize {
    const n = offsets.len - 1;
    var lo: usize = 0;
    var hi: usize = n;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (offsets[mid + 1] <= clip_top) lo = mid + 1 else hi = mid;
    }
    return lo;
}

fn commitSettledPrefixMeta(entry: *DocBlockLayout, doc: *const md.Document, settled_n: usize) void {
    entry.settled_blocks = settled_n;
    if (settled_n > 0) {
        const b_last = doc.blocks[settled_n - 1];
        entry.settled_src_end = @min(doc.source.len, b_last.source.end);
        entry.settled_last_kind = b_last.kind;
        entry.settled_prefix_sig = prefixSignature(doc.source[0..entry.settled_src_end]);
    } else {
        entry.settled_src_end = 0;
        entry.settled_prefix_sig = 0;
    }
}

// A single timeline row can contain tens of thousands of paragraphs. Index
// its middle without creating a text layout per paragraph. This approximation
// chooses a scroll position only. No glyphs or hit boxes use these widths.
fn estimateBlockHeight(doc: *const md.Document, block: md.Block, width: f32, base: f32, line_height: f32, header: f32) ?f32 {
    const gap = base * 0.55;
    switch (block.kind) {
        .paragraph, .list_item, .blockquote => {
            const list = block.kind == .list_item;
            const indent = if (list) @min(b.num(block.indent_depth) * 18, width * 0.4) + 18 else if (block.kind == .blockquote) @as(f32, 15) else 0;
            const available = @max(base, width - indent);
            var lines: f32 = 0;
            var advance: f32 = 0;
            for (block.spans.slice(doc.spans)) |span| {
                if (span.url) |ref| {
                    if (isSafeImageUrl(doc.text(ref))) return null;
                }
                switch (span.kind) {
                    .image => return null,
                    .hard_break => {
                        lines += @max(1, @ceil(advance / available));
                        advance = 0;
                    },
                    .soft_break => advance += base * 0.3,
                    else => {
                        const text = doc.text(span.text);
                        // Approximate half an em for Latin and one for a
                        // three-byte CJK scalar. Include inline code padding.
                        var ascii: usize = 0;
                        for (text) |byte| ascii += @intFromBool(byte < 128);
                        const em = b.num(ascii) * 0.48 + b.num(text.len - ascii) / 3;
                        advance += if (span.kind == .code) em * base * 1.15 + 10 else em * base;
                    },
                }
            }
            lines += @max(1, @ceil(advance / available));
            return lines * (base * line_height) + (if (list) base * 0.35 else gap);
        },
        .table => return b.num(block.row_count) * 32 + gap,
        .code_block => {
            if (block.is_mermaid) return null;
            const src = doc.text(block.raw_code);
            const lines = std.mem.countScalar(u8, src, '\n') + @as(usize, @intFromBool(!std.mem.endsWith(u8, src, "\n")));
            return header + 15 + b.num(@max(1, lines)) * 19 + gap;
        },
        else => return null,
    }
}

// Resolve an overscanned window before drawing its first glyph. Accumulate
// corrections so a jump into a new part of a reply shifts the suffix once,
// even when every paragraph in that window wraps differently than estimated.
fn resolveBlockWindow(
    f: *b.Frame,
    key: u64,
    doc: *const md.Document,
    area: b.R,
    state: ?*MarkdownState,
    base: f32,
    prose: Ink,
    opts: ProseOptions,
    cached: *DocBlockLayout,
    count: usize,
) !f32 {
    const offsets = cached.offsets.items[0 .. count + 1];
    const estimated = cached.estimated.items;
    if (estimated.len == 0) return 0;
    const clip = f.c.layer.clip;
    const top = clip.y - area.y;
    const bottom = clip.bottom() - area.y;
    const margin = 192;
    if (bottom + margin <= 0 or top - margin >= offsets[count]) return 0;
    var index = firstVisibleBlock(offsets, top - margin);
    var delta: f32 = 0;
    var above: f32 = 0;
    defer if (delta != 0) {
        for (offsets[index + 1 ..]) |*off| off.* += delta;
    };
    while (index < @min(estimated.len, count) and offsets[index] - above < bottom + margin) : (index += 1) {
        const old_end = offsets[index + 1];
        if (estimated[index]) {
            const old = old_end + delta - offsets[index];
            const exact = try paintSingleBlock(f, key, doc, doc.blocks[index], index, area, offsets[index], false, state, base, prose, opts, old);
            estimated[index] = false;
            if (exact.has_dynamic) cached.has_dynamic = true;
            const diff = exact.height - old;
            if (@abs(diff) > 0.25) {
                delta += diff;
                if (old_end <= top and opts.anchor != null) above += diff;
            }
        }
        offsets[index + 1] = old_end + delta;
    }
    const shift = @round(above * f.c.scale) / f.c.scale;
    if (opts.anchor) |anchor| anchor.* += shift;
    return shift;
}

// Settled documents and the settled prefix of a live reply use the same
// viewport and selection rules. Only the live tail needs fresh measurement.
fn paintKnownBlocks(
    f: *b.Frame,
    key: u64,
    doc: *const md.Document,
    area: b.R,
    state: ?*MarkdownState,
    base: f32,
    prose: Ink,
    opts: ProseOptions,
    cached: *DocBlockLayout,
    count: usize,
) !void {
    var r = area;
    r.y -= try resolveBlockWindow(f, key, doc, area, state, base, prose, opts, cached, count);
    const top = f.c.layer.clip.y - r.y - 48;
    const bottom = f.c.layer.clip.bottom() + 48;
    const selecting = selectionActive(f.c);
    const offsets = cached.offsets.items[0 .. count + 1];
    if (!selecting and (bottom <= r.y or top >= offsets[count])) return;
    var idx = if (selecting) 0 else firstVisibleBlock(offsets, top);
    // Only remeasure image blocks near the leading edge. A completed
    // decode may have replaced a short placeholder since the previous
    // frame. Move the origin before painting any glyphs in this reply.
    if (cached.has_dynamic and !selecting) if (opts.anchor) |shift| {
        var probe = idx;
        while (probe < count and r.y + offsets[probe] < f.c.layer.clip.y + 48) : (probe += 1) {
            const block = doc.blocks[probe];
            if (block.kind != .paragraph and block.kind != .list_item and block.kind != .blockquote) continue;
            for (block.spans.slice(doc.spans)) |span| {
                if (span.url != null) break;
            } else continue;
            const old = offsets[probe + 1] - offsets[probe];
            const fresh = try paintSingleBlock(f, key, doc, block, probe, r, offsets[probe], false, state, base, prose, opts, old);
            if (!fresh.has_dynamic or fresh.height <= old + 0.25) continue;
            const diff = fresh.height - old;
            for (offsets[probe + 1 ..]) |*off| off.* += diff;
            const delta = @round(diff * f.c.scale) / f.c.scale;
            r.y -= delta;
            shift.* += delta;
        }
    };
    while (idx < count) : (idx += 1) {
        const start_y = offsets[idx];
        if (!selecting and r.y + start_y >= bottom) break;
        const expected_h = offsets[idx + 1] - start_y;
        const res = try paintSingleBlock(f, key, doc, doc.blocks[idx], idx, r, start_y, true, state, base, prose, opts, expected_h);
        if (res.has_dynamic) cached.has_dynamic = true;
        const delta = res.height - expected_h;
        if (@abs(delta) > 0.25) {
            for (offsets[idx + 1 ..]) |*off| off.* += delta;
        }
    }
}

fn paintBlocks(f: *b.Frame, key: u64, raw: *const md.Document, r: b.R, draw: bool, state: ?*MarkdownState, base: f32, prose: Ink, options: ProseOptions) !f32 {
    var opts = options;
    var mapping = inline_flow.Projection{ .base = opts.offset };
    const doc = try displayDocument(f, key, raw, state, if (draw and opts.reveal != null) &mapping else null);
    if (mapping.pictures.items.len + mapping.directives.items.len != 0) opts.projection = &mapping;
    const c = f.c;

    // Cache block Y prefix sums for both settled long documents (>= 16 blocks)
    // and actively streaming replies (>= 8 blocks):
    // - Settled: O(1) measure + O(log B) viewport skip.
    // - Streaming: O(1) settled-prefix jump in measureLiveTail + O(log B) offscreen block skip in paint!
    const settled_threshold: usize = 16;
    const stream_threshold: usize = 8;
    if (state) |ms| {
        const use_settled = !opts.streaming and opts.reveal == null and doc.blocks.len >= settled_threshold;
        const use_streaming = opts.streaming and doc.blocks.len >= stream_threshold;
        if (use_settled or use_streaming) {
            const cfg = makeDocBlockLayoutConfig(c, r.w, base, opts, doc.reference_signature);
            const cur_doc_sig = if (use_settled) docLayoutSig(doc) else 0;
            // While streaming, keep the last 2 blocks unfrozen so growing tails,
            // setext-heading lookahead, and trailing-gap trimming stay 100% live.
            var safe_settled: usize = if (use_settled) doc.blocks.len else doc.blocks.len -| 2;
            if (use_streaming and safe_settled > 0) {
                var k: usize = 0;
                while (k < safe_settled) : (k += 1) {
                    const blk_k = doc.blocks[k];
                    if (blk_k.kind == .code_block and !blk_k.closed) break;
                }
                safe_settled = k;
            }

            if (ms.doc_layouts.getPtr(key)) |cached| {
                // Streaming -> settled incremental promotion: preserve all already-settled
                // prefix offsets and only measure the remaining tail blocks (typically 1..2)
                // instead of re-scanning the entire document from block 0 on turn completion.
                if (use_settled and cached.reusableForMeasure() and
                    cached.settled_blocks < doc.blocks.len and
                    cached.matchesPrefix(cfg, doc, doc.blocks.len) and cached.reuseGeometry(c, doc))
                {
                    cached.touched = c.serial;
                    const valid_settled = cached.settled_blocks;
                    cached.offsets.shrinkRetainingCapacity(valid_settled + 1);
                    try cached.offsets.ensureTotalCapacity(f.s.allocator, doc.blocks.len + 1);
                    var y = cached.offsets.items[valid_settled];
                    var i = valid_settled;
                    while (i < doc.blocks.len) : (i += 1) {
                        const res = try paintSingleBlock(f, key, doc, doc.blocks[i], i, r, y, false, state, base, prose, opts, null);
                        y += res.height;
                        if (res.has_dynamic) cached.has_dynamic = true;
                        cached.offsets.appendAssumeCapacity(y);
                    }
                    cached.doc_sig = cur_doc_sig;
                    commitSettledPrefixMeta(cached, doc, doc.blocks.len);
                }

                // Fast path A: fully settled document exact match.
                if (use_settled and std.meta.eql(cached.cfg, cfg) and
                    cached.settled_blocks == doc.blocks.len and
                    cached.doc_sig == cur_doc_sig and
                    cached.offsets.items.len == doc.blocks.len + 1 and cached.reuseGeometry(c, doc))
                {
                    cached.touched = c.serial;
                    if (!draw and cached.reusableForMeasure()) {
                        return cached.offsets.items[doc.blocks.len];
                    }
                    if (draw) {
                        try paintKnownBlocks(f, key, doc, r, state, base, prose, opts, cached, doc.blocks.len);
                        return cached.offsets.items[doc.blocks.len];
                    }
                }

                // Fast path B: incremental settled-prefix reuse during streaming!
                if (use_streaming and cached.matchesPrefix(cfg, doc, safe_settled) and cached.reuseGeometry(c, doc)) {
                    cached.touched = c.serial;
                    const valid_settled = cached.settled_blocks;
                    if (!draw and cached.reusableForMeasure()) {
                        // O(1) jump over all settled prefix blocks; measure only the 1..2 live tail blocks.
                        cached.offsets.shrinkRetainingCapacity(valid_settled + 1);
                        var y = cached.offsets.items[valid_settled];
                        var i = valid_settled;
                        while (i < doc.blocks.len) : (i += 1) {
                            const res = try paintSingleBlock(f, key, doc, doc.blocks[i], i, r, y, false, state, base, prose, opts, null);
                            y += res.height;
                            if (res.has_dynamic) cached.has_dynamic = true;
                            if (i < safe_settled) {
                                try cached.offsets.append(f.s.allocator, y);
                            }
                        }
                        if (safe_settled > valid_settled) {
                            commitSettledPrefixMeta(cached, doc, safe_settled);
                        }
                        return y;
                    }
                    if (draw) {
                        try paintKnownBlocks(f, key, doc, r, state, base, prose, opts, cached, valid_settled);
                        cached.offsets.shrinkRetainingCapacity(valid_settled + 1);
                        var y = cached.offsets.items[valid_settled];
                        var i = valid_settled;
                        while (i < doc.blocks.len) : (i += 1) {
                            const res = try paintSingleBlock(f, key, doc, doc.blocks[i], i, r, y, true, state, base, prose, opts, null);
                            y += res.height;
                            if (res.has_dynamic) cached.has_dynamic = true;
                            if (i < safe_settled) {
                                try cached.offsets.append(f.s.allocator, y);
                            }
                        }
                        if (safe_settled > valid_settled) {
                            commitSettledPrefixMeta(cached, doc, safe_settled);
                        }
                        return y;
                    }
                }
            }

            // Cold pass: record prefix-sum block offsets for `0 ..< safe_settled`.
            if (ms.doc_layouts.count() >= 64 and !ms.doc_layouts.contains(key)) {
                ms.clearDocLayouts(f.s.allocator);
            }
            const slot = try ms.doc_layouts.getOrPut(f.s.allocator, key);
            const entry = slot.value_ptr;
            entry.* = .{
                .cfg = cfg,
                .dark = c.palette.dark,
                .code_header_h = codeHeaderHeight(lightSpring(c)),
                .offsets = if (slot.found_existing) entry.offsets else .empty,
                .estimated = if (slot.found_existing) entry.estimated else .empty,
                .doc_sig = cur_doc_sig,
                .touched = c.serial,
            };
            entry.offsets.clearRetainingCapacity();
            entry.estimated.clearRetainingCapacity();
            try entry.offsets.ensureTotalCapacity(f.s.allocator, safe_settled + 1);
            entry.offsets.appendAssumeCapacity(0);
            // Keep both ends exact so mounting a reply at the top, following
            // the tail and the first wheel gesture need no size corrections.
            const windowed = opts.windowed and safe_settled >= 512 and doc.source.len > 32 * 1024;
            const edge = if (windowed) @as(usize, @intFromFloat(std.math.clamp(@ceil(c.layer.clip.h / 16) + 8, 32, 160))) else 0;
            if (windowed) {
                try entry.estimated.resize(f.s.allocator, safe_settled);
                @memset(entry.estimated.items, false);
            }
            var y: f32 = 0;
            const indexed = if (windowed) safe_settled else doc.blocks.len;
            for (doc.blocks[0..indexed], 0..) |block, i| {
                if (windowed and i >= edge and i < safe_settled - edge) {
                    if (estimateBlockHeight(doc, block, r.w, base, opts.line_height, entry.code_header_h)) |height| {
                        entry.estimated.items[i] = true;
                        y += height;
                        entry.offsets.appendAssumeCapacity(y);
                        continue;
                    }
                }
                const res = try paintSingleBlock(f, key, doc, block, i, r, y, draw and !windowed, state, base, prose, opts, null);
                y += res.height;
                if (res.has_dynamic) entry.has_dynamic = true;
                if (i < safe_settled) entry.offsets.appendAssumeCapacity(y);
            }
            commitSettledPrefixMeta(entry, doc, safe_settled);
            if (windowed and draw) {
                try paintKnownBlocks(f, key, doc, r, state, base, prose, opts, entry, safe_settled);
                y = entry.offsets.items[safe_settled];
            }
            for (doc.blocks[indexed..], indexed..) |block, i| {
                const res = try paintSingleBlock(f, key, doc, block, i, r, y, draw, state, base, prose, opts, null);
                y += res.height;
            }
            return y;
        }
    }

    var y: f32 = 0;
    for (doc.blocks, 0..) |block, i| {
        const res = try paintSingleBlock(f, key, doc, block, i, r, y, draw, state, base, prose, opts, null);
        y += res.height;
    }
    return y;
}

test "table row index replays an incomplete row and copies formatted cells across viewports" {
    const t = std.testing;
    const a = t.allocator;
    const c = try b.C.init(a, null);
    defer c.deinit();
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    var store = try b.Store.init(a, "test");
    defer store.deinit();
    var ms: MarkdownState = .{};
    defer ms.deinit(a);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(a);
    try text.appendSlice(a, "| Name | State |\n|:---|---:|\n");
    for (0..108) |i| try text.print(a, "| `case_{d}` | **passed** after several checks |\n", .{i});
    try text.appendSlice(a, "| end | test");
    var doc = try md.parse(a, text.items);
    defer doc.deinit();
    var frame = b.Frame{ .c = c, .s = &work, .store = &store, .snap = .{} };
    const key = 500;
    const cell_key = b.keyId(key, "cell");
    var height: f32 = 0;
    for (0..4) |step| {
        if (step == 1) try doc.feed(" with many more words to wrap onto another row |\n| extra | done |\n");
        try c.beginFrame(760, 360, 1, 1 + b.num(step));
        const width: f32 = if (step < 2) 260 else 720;
        if (step == 3) c.selection.state.dragging = true;
        const area = rect(10, if (step == 3) -height * 0.5 else 0, width, 0);
        const next = try table(&frame, key, &doc, doc.blocks[0], area, true, &ms, c.palette.text, .{});
        // Remeasure without the retained index to check prefix and width invalidation.
        const fresh = try table(&frame, key, &doc, doc.blocks[0], area, false, null, c.palette.text, .{});
        try t.expectEqual(fresh, next);
        if (step == 1) try t.expect(next > height + 32);
        if (step == 2) try t.expect(next < height);
        height = next;
        if (step < 3) {
            try t.expect(c.selection.state.blocks.items.len < 30);
        } else {
            const last = doc.table_cells.len - 1;
            try t.expect(c.selection.selectBlockRange(b.w.childId(cell_key, 0), b.w.childId(cell_key, last)));
            const copied = (try c.selectedText(a)).?;
            defer a.free(copied);
            try t.expect(std.mem.startsWith(u8, copied, "Name\nState\ncase_0\npassed after several checks\n"));
            try t.expect(std.mem.endsWith(u8, copied, "\nextra\ndone"));
            try t.expectEqual(doc.table_cells.len - 1, std.mem.countScalar(u8, copied, '\n'));
            c.selection.clear();
        }
        try t.expect(ms.flow_cache.count() < 100);
        _ = try c.finishFrame(false);
    }
}

test "growing code reuses lines past the cold threshold and releases them at 32 KiB" {
    const t = std.testing;
    const a = t.allocator;
    const c = try b.C.init(a, null);
    defer c.deinit();
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    var store = try b.Store.init(a, "test");
    defer store.deinit();
    var ms: MarkdownState = .{};
    defer ms.deinit(a);
    var frame = b.Frame{ .c = c, .s = &work, .store = &store, .snap = .{} };
    var source: [513 * 64]u8 = @splat('x');
    for (0..513) |i| {
        @memcpy(source[i * 64 ..][0..3], "// ");
        source[i * 64 + 63] = '\n';
    }
    const key = 223;
    for ([_]usize{ 127, 128, 129, 512, 513 }, 0..) |lines, i| {
        const src = source[0 .. 64 * lines];
        try c.beginFrame(940, 600, 1, 1 + b.num(i));
        const body = try prepareCodeBody(&frame, key, rect(0, 0, 900, 0), src, "zig", true, &ms, .{ .streaming = true }, 0, src.len, false);
        if (lines < 512) {
            try t.expect(body == .streaming);
            const entry = ms.code_tokens.get(b.keyId(key, "code.stream")).?;
            try t.expectEqual(lines, entry.layout_line_builds);
            try t.expectEqual(19 * b.num(lines), body.streaming.height);
        } else {
            try t.expect(body == .window);
            try t.expectEqual(0, ms.code_tokens.count());
            try t.expectEqual(19 * b.num(lines), body.window.selection.bounds.h);
            try t.expect(body.window.cached.?.bytes.len < 8 * 1024);
        }
        _ = try c.finishFrame(false);
    }
}

test "code page shortcuts preserve CRLF, blank lines, tabs and lexer state through fallback" {
    const t = std.testing;
    const a = t.allocator;
    const c = try b.C.init(a, null);
    defer c.deinit();
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    var store = try b.Store.init(a, "test");
    defer store.deinit();
    var f = b.Frame{ .c = c, .s = &work, .store = &store, .snap = .{} };
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(a);
    try src.appendSlice(a, "/* start\r\n\tfirst\n\n");
    for (0..31) |i| try src.print(a, "line {d}\r\n", .{i});
    for (0..36) |i| try src.print(a, "line {d} with long files, flags, ffi, a.b/c(x), += 5; and a single_token_which_can_be_longer_than_one_full_row_X0123456789\r\n", .{i});
    try src.appendSlice(a, "*/\nint result = add(1, 2);\n// 保留中文换行\n");
    var index = CodeIndex{};
    defer index.pages.deinit(a);
    const lang = syntax.normalizeLanguage("c");
    var state = syntax.LineState{};
    try t.expectEqual(57, CodeIndex.asciiHeight("/*\r\n\tfirst\n\n", lang, &state, .{ .fit = 12 }).?);
    try t.expect(state.carry == .block_comment);
    try t.expect(CodeIndex.asciiHeight("*/\n\t123456789\n", lang, &state, .{ .fit = 12 }) == null);
    try t.expect(state.carry == .block_comment);
    try t.expect(CodeIndex.asciiHeight("*/\n中文", lang, &state, .{ .fit = 30 }) == null);
    try t.expect(state.carry == .block_comment);
    for (0..4) |step| {
        const width: f32 = if (step == 3) 75 else 410;
        if (step == 1) try src.appendSlice(a, "int more = 1;");
        if (step == 2) try src.appendSlice(a, "\r\n");
        try c.beginFrame(900, 640, if (step < 2) 1 else 2, 1 + b.num(step));
        try index.update(&f, 81, width, src.items, lang);
        try t.expect(index.pages.items[1].lexer.carry == .block_comment);
        var exact = Flow.init(&f, 81, rect(0, 0, width, 0), 19, false);
        try populateCodeFlow(&exact, &f, src.items, "c");
        try exact.layout(true);
        try t.expectEqual(exact.height, index.height);
        _ = try c.finishFrame(false);
    }
}

test "table cell shortcut keeps exact heights near wrap boundaries and for styled text" {
    const t = std.testing;
    const a = t.allocator;
    const c = try b.C.init(a, null);
    defer c.deinit();
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    var store = try b.Store.init(a, "test");
    defer store.deinit();
    var f = b.Frame{ .c = c, .s = &work, .store = &store, .snap = .{} };
    try c.beginFrame(900, 640, 2, 1);
    for ([_][]const u8{ "8 ms", "test_case_001", "过长的单元格 321", "12\t34", "abc\ndef", "repeat words to wrap" }) |label| {
        for ([_]f32{ 0, 24, 42, 96, 220 }) |width| {
            for ([_]Style{ .{ .size = 13 }, .{ .size = 13, .weight = .semibold }, .{ .code = true, .mono = true, .size = 12.5 } }) |style| {
                const area = rect(0, 0, width, 0);
                var quick = Flow.init(&f, 56, area, table_line, false);
                var exact = Flow.init(&f, 57, area, table_line, false);
                try quick.run(label, style, c.palette.text);
                try exact.run(label, style, c.palette.text);
                try exact.layout(false);
                try t.expectEqual(exact.height, try quick.measureCellHeight());
            }
        }
    }
    _ = try c.finishFrame(false);
}

test "paged code preserves wrapping, tokenizer state, selection offsets and live append" {
    const t = std.testing;
    const a = t.allocator;
    const c = try b.C.init(a, null);
    defer c.deinit();
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    var store = try b.Store.init(a, "test");
    defer store.deinit();
    var ms: MarkdownState = .{};
    defer ms.deinit(a);
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(a);
    try src.appendSlice(a, "/* start\r\n");
    for (0..150) |i| {
        try src.print(a, "line {d} 这条注释跨页，带换行和制表符\t012345678901234567890123456789\r\n", .{i});
    }
    try src.appendSlice(a, "*/\nint value = 1;");
    var frame = b.Frame{ .c = c, .s = &work, .store = &store, .snap = .{} };
    for (0..4) |step| {
        if (step == 1) try src.appendSlice(a, "\r\nint other = 42;\r\n");
        if (step == 2) src.items[0] = ' '; // same-size edit invalidates the prefix
        const width: f32 = if (step == 3) 450 else 270;
        try c.beginFrame(600, 420, 1, 1 + b.num(step));
        const top = rect(10, 0, width, 0);
        var reference = Flow.init(&frame, 111, top, 19, false);
        try populateCodeFlow(&reference, &frame, src.items, "c");
        try reference.layout(true);
        const area = rect(10, -reference.height * 0.5, width, 0);
        const prepared = try prepareCodeBody(&frame, 111, area, src.items, "c", true, &ms, .{ .streaming = step < 2 }, 0, src.items.len, step >= 2);
        const w = prepared.window;
        try t.expectEqual(reference.height, w.selection.bounds.h);
        try t.expect(w.selection.start > 0);
        const visible = w.cached.?;
        try t.expect(visible.bytes.len < src.items.len / 2);
        if (step < 2) try t.expectEqual(tokenInk(c, .comment), visible.fragments[0].run.ink);
        _ = try visible.paintWindow(&frame, 999, w.area, w.selection);
        const blk = &c.selection.state.blocks.items[c.selection.indices.get(999).?];
        const offset = blk.callbacks.hit.?(blk.callbacks.ctx, blk, .{ 11, 100 });
        try t.expect(offset >= w.selection.start and offset < w.selection.start + visible.bytes.len);
        try t.expect(c.selection.selectBlockRange(999, 999));
        const copy = (try c.selectedText(a)).?;
        defer a.free(copy);
        try t.expectEqualStrings(src.items, copy);
        c.selection.clear();
        _ = try c.finishFrame(false);
    }
}

test "long paragraph reuses visible rows and preserves wrapping, hit offsets and cross-page copy" {
    const t = std.testing;
    const a = t.allocator;
    const c = try b.C.init(a, null);
    defer c.deinit();
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    var store = try b.Store.init(a, "test");
    defer store.deinit();
    var ms: MarkdownState = .{};
    defer ms.deinit(a);
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(a);
    for (0..240) |i| {
        try src.print(a, "Rows {d} use **wide W** and narrow i, `spans` and words across the line. 中文、العربية，试一次跨行选择。 [Ref](https://example.test/ref) [long](./a-very-long-file-name-for-a-wrapped-file-reference.zig)  \n", .{i});
    }
    var frame = b.Frame{ .c = c, .s = &work, .store = &store, .snap = .{} };
    const opts = ProseOptions{ .windowed = true, .trim_trailing_gap = true };
    const block_key = b.w.childId(778, 0);
    const selection_id = b.keyId(block_key, "text");
    for (0..3) |step| {
        if (step == 2) src.items[0] = 'X';
        var doc = try md.parse(a, src.items);
        defer doc.deinit();
        try t.expectEqual(1, doc.blocks.len);
        try c.beginFrame(600, 420, 1, 1 + b.num(step));
        const width: f32 = if (step == 0) 312 else 535;
        var full = Flow.init(&frame, block_key, rect(0, 0, width, 0), 15 * opts.line_height, false);
        try spans(&full, &doc, doc.blocks[0].spans, 15, .regular, c.palette.text, opts);
        try full.layout(false);
        const area = rect(10, -full.height * 0.5, width, 0);
        const measured = try paintProse(&frame, 778, &doc, area, false, &ms, 15, c.palette.text, opts);
        try t.expectEqual(full.height, measured);
        const painted = try paintProse(&frame, 778, &doc, area, true, &ms, 15, c.palette.text, opts);
        try t.expectEqual(measured, painted);
        const index = ms.prose_indexes.get(block_key).?;
        try t.expectEqualStrings(full.bytes.items, index.bytes);
        const page = ms.flow_cache.get(b.keyId(block_key, "prose.window")).?;
        try t.expect(page.rows.len < 70 and page.rows.len < index.lines.items.len / 2);
        var linked = false;
        var file = false;
        for (page.fragments) |frag| {
            if (frag.run.style.file) |path| {
                try t.expectEqualStrings("./a-very-long-file-name-for-a-wrapped-file-reference.zig", path);
                file = true;
            } else if (frag.run.style.url) |url| {
                try t.expectEqualStrings("https://example.test/ref", url);
                linked = true;
            }
        }
        try t.expect(linked and file);
        const blk = &c.selection.state.blocks.items[c.selection.indices.get(selection_id).?];
        try t.expectEqual(index.bytes.ptr, blk.text.ptr);
        if (step == 2) {
            ms.trimStaleFlows(c.serial + 2, 1);
            try t.expectEqual(0, ms.prose_bytes);
            try t.expectEqual(0, ms.prose_indexes.count());
        }
        const hit = blk.callbacks.hit.?(blk.callbacks.ctx, blk, .{ 11, 100 });
        const line = index.lines.items[index.rowAt(100 - area.y)];
        try t.expect(hit >= line.start and hit <= line.end);
        try t.expect(c.selection.selectBlockRange(selection_id, selection_id));
        const copy = (try c.selectedText(a)).?;
        defer a.free(copy);
        try t.expectEqualStrings(full.bytes.items, copy);
        c.selection.clear();
        _ = try c.finishFrame(false);
    }
    ms.clearFragments(a);
    try t.expectEqual(0, ms.prose_bytes);
    try t.expectEqual(0, ms.prose_indexes.count());
}

test "MarkdownState flow_cache hits across vertical scroll and preserves selection and height parity" {
    const a = std.testing.allocator;
    const Test = struct {
        work: b.WorkbenchState,
        store: b.Store,
        doc: md.Document,
        md_state: MarkdownState = .{},
        scroll_y: f32 = 8,
        last_h: f32 = 0,
        fn draw(c: *b.C, _: b.R) !void {
            const self: *@This() = @ptrCast(@alignCast(c.user_data.?));
            var frame = b.Frame{ .c = c, .s = &self.work, .store = &self.store, .snap = .{} };
            const r = rect(12, self.scroll_y, 520, 0);
            self.last_h = try paintWithState(&frame, 901, &self.doc, r, true, &self.md_state);
        }
    };
    var fixture = Test{
        .work = try b.WorkbenchState.init(a),
        .store = try b.Store.init(a, "test"),
        .doc = try md.parse(a, "First paragraph with `code` and **bold**.\n\n```zig\nconst x: usize = 42;\n```\n\n| A | B |\n| - | - |\n| 1 | 2 |\n"),
    };
    defer fixture.md_state.deinit(a);
    defer fixture.work.deinit();
    defer fixture.store.deinit();
    defer fixture.doc.deinit();
    const t = try b.ui.tester.Tester.init(a, 600, 500, true);
    defer t.deinit();
    t.setView(Test.draw, &fixture);
    try t.frame();
    const h1 = fixture.last_h;
    try std.testing.expect(h1 > 80);
    const cached_count = fixture.md_state.flow_cache.count();
    try std.testing.expect(cached_count >= 5); // paragraph + code body + 4 table cells
    const blocks1 = t.ctx.selection.state.blocks.items.len;
    try std.testing.expect(blocks1 >= 5);

    // Scroll vertically: cache entry count stays stable, height & selectable block count match identically.
    fixture.scroll_y = -24;
    t.ctx.requestFrame();
    try t.frame();
    try std.testing.expectEqual(h1, fixture.last_h);
    try std.testing.expectEqual(cached_count, fixture.md_state.flow_cache.count());
    try std.testing.expectEqual(blocks1, t.ctx.selection.state.blocks.items.len);
}

test "streaming code block incrementally caches completed lines and cleans up on settle" {
    const a = std.testing.allocator;
    const Test = struct {
        work: b.WorkbenchState,
        store: b.Store,
        doc: md.Document,
        md_state: MarkdownState = .{},
        reveal: @import("stream_pacer.zig").StreamReveal = .{},
        streaming: bool = true,
        last_h: f32 = 0,
        fn draw(c: *b.C, _: b.R) !void {
            const self: *@This() = @ptrCast(@alignCast(c.user_data.?));
            var frame = b.Frame{ .c = c, .s = &self.work, .store = &self.store, .snap = .{} };
            self.md_state.streaming_key = if (self.streaming) 777 else null;
            self.last_h = try paintProse(&frame, 777, &self.doc, rect(12, 8, 520, 0), true, &self.md_state, 15, c.palette.text, .{
                .reveal = if (self.streaming) &self.reveal else null,
                .streaming = self.streaming,
            });
        }
    };
    var fixture = Test{
        .work = try b.WorkbenchState.init(a),
        .store = try b.Store.init(a, "test"),
        .doc = md.Document.init(a),
    };
    defer fixture.md_state.deinit(a);
    defer fixture.work.deinit();
    defer fixture.store.deinit();
    defer fixture.doc.deinit();
    const t = try b.ui.tester.Tester.init(a, 600, 500, true);
    defer t.deinit();
    t.setView(Test.draw, &fixture);

    try fixture.doc.feed("```zig\nconst a: usize = 1;\nconst b = 2;");
    try t.frame();
    try std.testing.expectEqual(@as(usize, 1), fixture.md_state.code_tokens.count());
    var it = fixture.md_state.code_tokens.valueIterator();
    const st_ptr = it.next().?.*;
    try std.testing.expectEqual(@as(usize, 1), st_ptr.lines.items.len);
    try std.testing.expectEqual(@as(usize, 1), st_ptr.layout_line_builds);

    // Append more lines: prefix is reused and only newly closed lines are tokenized & laid out.
    try fixture.doc.feed("\nconst c = a + b;\nconst d");
    t.ctx.requestFrame();
    try t.frame();
    try std.testing.expectEqual(@as(usize, 3), st_ptr.lines.items.len);
    try std.testing.expectEqual(@as(usize, 3), st_ptr.layout_line_builds);

    // Stream 10 more lines one by one: each line is laid out exactly once (O(1) per frame).
    for (0..10) |li| {
        var line_buf: [64]u8 = undefined;
        const chunk = try std.fmt.bufPrint(&line_buf, " = {d};\nconst v_{d}", .{ li, li });
        try fixture.doc.feed(chunk);
        t.ctx.requestFrame();
        try t.frame();
    }
    try std.testing.expectEqual(@as(usize, 13), st_ptr.lines.items.len);
    try std.testing.expectEqual(@as(usize, 13), st_ptr.layout_line_builds);
    const stream_h_before_close = fixture.last_h;

    // Close fence and settle: cached flow replaces the streaming code token cache with exact height parity.
    try fixture.doc.feed(" = 99;\n```\n");
    fixture.streaming = false;
    t.ctx.requestFrame();
    try t.frame();
    try std.testing.expectEqual(@as(usize, 0), fixture.md_state.code_tokens.count());
    try std.testing.expect(fixture.md_state.flow_cache.count() >= 1);
    try std.testing.expectEqual(stream_h_before_close, fixture.last_h);
}

test "decoding an image above visible prose anchors that prose on the first paint only" {
    const t = std.testing;
    const a = t.allocator;
    const Test = struct {
        work: b.WorkbenchState,
        store: b.Store,
        doc: md.Document,
        state: MarkdownState = .{},
        y: f32 = 0,
        shift: f32 = 0,
        height: f32 = 0,
        fn draw(c: *b.C, _: b.R) !void {
            const self: *@This() = @ptrCast(@alignCast(c.user_data.?));
            var f = b.Frame{ .c = c, .s = &self.work, .store = &self.store, .snap = .{} };
            self.shift = 0;
            self.height = try paintProse(&f, 991, &self.doc, rect(12, self.y, 560, 0), true, &self.state, 15, c.palette.text, .{ .anchor = &self.shift });
        }
    };
    const url = "https://example.org/photo.png";
    const lines = "One.\n\nTwo.\n\nThree.\n\nFour.\n\nFive.\n\nSix.\n\n";
    const text = lines ++ lines ++ "![test](" ++ url ++ ")\n\n" ++ lines ++ lines;
    var x = Test{ .work = try b.WorkbenchState.init(a), .store = try b.Store.init(a, "test"), .doc = try md.parse(a, text) };
    defer x.work.deinit();
    defer x.store.deinit();
    defer x.doc.deinit();
    defer x.state.deinit(a);
    x.work.images = b.image_lightbox.ImageCache.init(a, t.io);
    defer x.work.images.?.entries.deinit(a);
    const tester = try b.ui.tester.Tester.init(a, 620, 320, false);
    defer tester.deinit();
    tester.setView(Test.draw, &x);
    try tester.frame();
    const first = x.height;
    const offsets = x.state.doc_layouts.get(991).?.offsets.items;
    const below = offsets[13];
    x.y = -offsets[12] - 20;
    try x.work.images.?.entries.put(a, url, .{ .original = .{ 960, 480 } });
    try tester.frame();
    try t.expect(x.shift > 200);
    try t.expectApproxEqAbs(below + x.shift, offsets[13], 0.1);
    try t.expectApproxEqAbs(first + x.shift, x.height, 0.1);
    x.y -= x.shift;
    try tester.frame();
    try t.expectEqual(0, x.shift);
}

test "a same-size edit beyond the first line refreshes Markdown image and details detection" {
    const a = std.testing.allocator;
    var ms = MarkdownState{};
    defer ms.deinit(a);
    const first = "The opening paragraph stays exactly as it was.\n\n";
    var old = try md.parse(a, first ++ "ordinary");
    defer old.deinit();
    var new = try md.parse(a, first ++ "<picture");
    defer new.deinit();
    var last = try md.parse(a, first ++ "<details");
    defer last.deinit();
    try std.testing.expect(!ms.docScan(a, 3, &old).has_pictures);
    try std.testing.expect(ms.docScan(a, 3, &new).has_pictures);
    const flags = ms.docScan(a, 3, &last);
    try std.testing.expect(!flags.has_pictures and flags.has_details);
}

test "a long reply opens with exact ends and preserves the reading point while resolving its middle" {
    const t = std.testing;
    const a = t.allocator;
    const c = try b.C.init(a, null);
    defer c.deinit();
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    var store = try b.Store.init(a, "test");
    defer store.deinit();
    var f = b.Frame{ .c = c, .s = &work, .store = &store, .snap = .{} };
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(a);
    for (0..768) |i| try src.print(a, "Record {d} **wraps** in the viewport. 这是长会话第 {d} 段，检查正文换行。\n\n", .{ i, i });
    var doc = try md.parse(a, src.items);
    defer doc.deinit();
    var ms = MarkdownState{};
    defer ms.deinit(a);
    const opts = ProseOptions{ .windowed = true };
    const key = 0x9eec;
    var area = rect(12, 0, 420, 0);
    try c.beginFrame(620, 400, 1, 1);
    const h = try paintProse(&f, key, &doc, area, false, &ms, 15, c.palette.text, opts);
    const entry = ms.doc_layouts.getPtr(key).?;
    const offsets = entry.offsets.items;
    const flags = entry.estimated.items;
    try t.expectEqual(768, flags.len);
    try t.expect(!flags[0] and !flags[flags.len - 1]);
    try t.expect(std.mem.countScalar(bool, flags, true) > 600);
    area.y = 400 - h;
    try t.expectEqual(h, try paintProse(&f, key, &doc, area, true, &ms, 15, c.palette.text, opts));
    try t.expect(c.selection.state.blocks.items.len > 0);
    _ = try c.finishFrame(false);

    // Deliberately overestimate the preceding paragraph. Its replacement
    // must be applied to the origin before registering text or hit regions.
    const pivot = 390;
    for (offsets[pivot..]) |*off| off.* += 120;
    area.y = -offsets[pivot] - 3;
    const prior = offsets[pivot] + area.y;
    var shift: f32 = 0;
    const anchored = ProseOptions{ .windowed = true, .anchor = &shift };
    try c.beginFrame(620, 400, 1, 2);
    const resolved_h = try paintProse(&f, key, &doc, area, true, &ms, 15, c.palette.text, anchored);
    try t.expect(shift < 0);
    area.y -= shift;
    try t.expectApproxEqAbs(prior, offsets[pivot] + area.y, 0.51);
    try t.expect(!flags[pivot - 1] and !flags[pivot] and flags[200] and flags[600]);
    for (offsets[1..], 0..) |end, i| {
        try t.expect(end > offsets[i]);
        if (area.y + end < 0 or area.y + offsets[i] > 400) continue;
        try t.expect(!flags[i]);
        const exact = try paintSingleBlock(&f, key, &doc, doc.blocks[i], i, area, offsets[i], false, null, 15, c.palette.text, .{}, null);
        try t.expectApproxEqAbs(exact.height, end - offsets[i], 0.25);
    }
    _ = try c.finishFrame(false);
    try c.beginFrame(620, 400, 1, 3);
    shift = 0;
    try t.expectEqual(resolved_h, try paintProse(&f, key, &doc, area, true, &ms, 15, c.palette.text, anchored));
    try t.expectEqual(0, shift);
    // A thumbnail elsewhere in the same long reply must not reset the
    // resolved middle and move the viewport during the next measure pass.
    entry.has_dynamic = true;
    try t.expectEqual(resolved_h, try paintProse(&f, key, &doc, area, false, &ms, 15, c.palette.text, opts));
    try t.expect(!flags[pivot]);
    // A width change discards resolved wraps. An exact consumer sharing
    // this key must also reject provisional geometry.
    area.w = 300;
    _ = try paintProse(&f, key, &doc, area, false, &ms, 15, c.palette.text, opts);
    try t.expect(entry.estimated.items[pivot]);
    _ = try paintProse(&f, key, &doc, area, false, &ms, 15, c.palette.text, .{});
    try t.expectEqual(0, entry.estimated.items.len);
    _ = try c.finishFrame(false);
}

test "long Markdown document skips off-screen blocks via O(log B) prefix-sum cache" {
    const a = std.testing.allocator;
    var md_src: std.ArrayList(u8) = .empty;
    defer md_src.deinit(a);
    var line_buf: [128]u8 = undefined;
    for (0..300) |i| {
        const chunk = if (i % 30 == 0)
            try std.fmt.bufPrint(&line_buf, "## Section {d}\n\n", .{i / 30})
        else
            try std.fmt.bufPrint(&line_buf, "- List item number {d} with `inline_code` and prose.\n", .{i});
        try md_src.appendSlice(a, chunk);
    }
    const Test = struct {
        work: b.WorkbenchState,
        store: b.Store,
        doc: md.Document,
        md_state: MarkdownState = .{},
        scroll_y: f32 = 0,
        last_h: f32 = 0,
        fn draw(c: *b.C, _: b.R) !void {
            const self: *@This() = @ptrCast(@alignCast(c.user_data.?));
            var frame = b.Frame{ .c = c, .s = &self.work, .store = &self.store, .snap = .{} };
            self.last_h = try paintWithState(&frame, 888, &self.doc, rect(12, self.scroll_y, 560, 0), true, &self.md_state);
        }
    };
    var fixture = Test{
        .work = try b.WorkbenchState.init(a),
        .store = try b.Store.init(a, "test"),
        .doc = try md.parse(a, md_src.items),
    };
    defer fixture.md_state.deinit(a);
    defer fixture.work.deinit();
    defer fixture.store.deinit();
    defer fixture.doc.deinit();

    const t = try b.ui.tester.Tester.init(a, 620, 500, true);
    defer t.deinit();
    t.ctx.profiler.setEnabled(true);
    t.setView(Test.draw, &fixture);

    // Frame 1 (cold): builds block prefix sums across all 300 blocks.
    try t.frame();
    const full_h = fixture.last_h;
    try std.testing.expect(full_h > 4000);
    try std.testing.expectEqual(@as(usize, 1), fixture.md_state.doc_layouts.count());

    // Frame 2 (warm, scrolled into the middle): skips off-screen blocks, only touching ~20 visible ones.
    fixture.scroll_y = -2000;
    t.ctx.requestFrame();
    try t.frame();
    try std.testing.expectEqual(full_h, fixture.last_h);
    const work = t.ctx.profiler.snapshot(8333).last_work;
    try std.testing.expect(work.flow_hits > 0 and work.flow_hits < 45);
    try std.testing.expectEqual(@as(u32, 0), work.flow_misses);

    // Simulate an evicted reply re-entering the viewport. Keep the old
    // allocation alive until the new one exists so the pointers differ.
    const reloaded = try md.parse(a, md_src.items);
    fixture.doc.deinit();
    fixture.doc = reloaded;
    t.ctx.requestFrame();
    try t.frame();
    try std.testing.expectEqual(full_h, fixture.last_h);
    const again = t.ctx.profiler.snapshot(8333).last_work;
    try std.testing.expect(again.flow_hits > 0 and again.flow_hits < 45);
    try std.testing.expectEqual(@as(u32, 0), again.flow_misses);

    // Measure-only pass returns the exact height in O(1) without touching flow_cache.
    var frame = b.Frame{ .c = t.ctx, .s = &fixture.work, .store = &fixture.store, .snap = .{} };
    const measured_h = try paintWithState(&frame, 888, &fixture.doc, rect(12, 0, 560, 0), false, &fixture.md_state);
    try std.testing.expectEqual(full_h, measured_h);

    fixture.md_state.trimColdLayouts(a, t.ctx.serial, 0);
    try std.testing.expect(fixture.md_state.doc_layouts.contains(888));
    fixture.md_state.trimColdLayouts(a, t.ctx.serial + 1, 0);
    try std.testing.expect(!fixture.md_state.doc_layouts.contains(888));
    t.ctx.requestFrame();
    try t.frame();
    try std.testing.expectEqual(full_h, fixture.last_h);
}

test "theme changes repaint visible Markdown and adjust offscreen code headers without reshaping the whole reply" {
    const t = std.testing;
    const a = t.allocator;
    const c = try b.C.init(a, null);
    defer c.deinit();
    c.profiler.setEnabled(true);
    var work = try b.WorkbenchState.init(a);
    defer work.deinit();
    var store = try b.Store.init(a, "test");
    defer store.deinit();
    var ms = MarkdownState{};
    defer ms.deinit(a);
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(a);
    for (0..2) |_| {
        for (0..48) |_| try source.appendSlice(a, "One paragraph with **bold** and `code`.\n\n");
        try source.appendSlice(a, "```zig\nconst n = 1;\n```\n\n");
    }
    var doc = try md.parse(a, source.items);
    defer doc.deinit();
    var frame = b.Frame{ .c = c, .s = &work, .store = &store, .snap = .{} };
    const key = 1234;
    const area = rect(0, 0, 480, 0);
    var regular_height: f32 = 0;
    for ([_]bool{ true, false, true }, 0..) |dark, step| {
        c.palette = b.ui.theme.palette(.spring_missive, dark);
        try c.beginFrame(500, 180, 1, 1 + b.num(step));
        const height = try paintWithState(&frame, key, &doc, area, false, &ms);
        if (step == 0) regular_height = height;
        try t.expectEqual(if (dark) regular_height else regular_height - 6, height);
        try t.expectEqual(height, try paintWithState(&frame, key, &doc, area, true, &ms));
        const first = ms.flow_cache.get(b.w.childId(key, 0)).?;
        try t.expectEqual(c.palette.text, first.fragments[0].run.ink);
        try t.expectEqual(c.palette.inline_code_fg, first.fragments[first.fragments.len - 2].run.ink);
        _ = try c.finishFrame(false);
        const stats = c.profiler.snapshot(8333).last_work;
        if (step != 0) try t.expect(stats.flow_misses > 0 and stats.flow_misses < 16);
    }
}

test "wrapped file link pill renders as one unified pill with one icon and one control in both live and cached flows" {
    const a = std.testing.allocator;
    const src =
        \\| 路径 |
        \\|---|
        \\| [Kephal-Setup-windows-amd64.exe](file:///D:/code/Akivili/dist/Kephal-Setup-windows-amd64.exe) |
        \\
        \\运行 [Kephal-Setup-windows-amd64.exe](file:///D:/code/Akivili/dist/Kephal-Setup-windows-amd64.exe) 覆盖安装
    ;
    const Test = struct {
        work: b.WorkbenchState,
        store: b.Store,
        doc: md.Document,
        md_state: MarkdownState = .{},
        use_cache: bool = false,
        fn draw(c: *b.C, _: b.R) !void {
            const self: *@This() = @ptrCast(@alignCast(c.user_data.?));
            var frame = b.Frame{ .c = c, .s = &self.work, .store = &self.store, .snap = .{} };
            _ = try paintWithState(&frame, 0xf11e01, &self.doc, rect(12, 12, 160, 0), true, if (self.use_cache) &self.md_state else null);
        }
    };
    var fixture = Test{
        .work = try b.WorkbenchState.init(a),
        .store = try b.Store.init(a, "test"),
        .doc = try md.parse(a, src),
    };
    defer fixture.md_state.deinit(a);
    defer fixture.work.deinit();
    defer fixture.store.deinit();
    defer fixture.doc.deinit();

    const t = try b.ui.tester.Tester.init(a, 220, 400, true);
    defer t.deinit();
    t.setView(Test.draw, &fixture);

    // Verify both live Flow.paint (use_cache = false) and CachedFlow.paint (use_cache = true).
    for ([_]bool{ false, true }) |cached| {
        fixture.use_cache = cached;
        t.ctx.requestFrame();
        try t.frame();

        // Count interactive controls registered for the 2 file links (1 in table + 1 in prose).
        // Before the fix, each wrapped file link registered 2 separate controls, 2 borders, and 2 icons.
        var link_controls: usize = 0;
        var tall_controls: usize = 0;
        for (t.ctx.layout.regions.items) |reg| {
            if (!reg.selectable and reg.focusable) {
                link_controls += 1;
                // A 2-line unified pill spans > 1.5x single-line height (> 32 DIP).
                if (reg.rect.h > 32) tall_controls += 1;
            }
        }
        try std.testing.expectEqual(@as(usize, 2), link_controls);
        try std.testing.expectEqual(@as(usize, 2), tall_controls);

        // Count pill border quads (classes == 4, radii[0] == 5, uv[0] == 0.8) emitted to the scene.
        var pill_borders: usize = 0;
        for (t.ctx.scene.items.items) |item| {
            if (item.classes == 4 and @abs(item.i.radii[0] - 5.0 * t.ctx.scale) < 0.05 and @abs(item.i.uv[0] - 0.8 * t.ctx.scale) < 0.05) {
                pill_borders += 1;
                try std.testing.expect(item.i.rect[3] > 32.0 * t.ctx.scale);
            }
        }
        try std.testing.expectEqual(@as(usize, 2), pill_borders);

        // CJK glyphs can also be 15x15. Only count icon masks, which lack
        // the text coverage flag set by Scene.glyph.
        var icon_items: usize = 0;
        for (t.ctx.scene.items.items) |item| {
            if (item.classes != 16 or item.i.inner[0] != 0) continue;
            if (@abs(item.i.rect[2] - 15.0 * t.ctx.scale) < 0.5 and @abs(item.i.rect[3] - 15.0 * t.ctx.scale) < 0.5) {
                icon_items += 1;
            }
        }
        try std.testing.expectEqual(@as(usize, 2), icon_items);
    }
}

test "clicking links keeps the original destinations while streaming and after the paragraph settles" {
    const a = std.testing.allocator;
    const targets = [_][]const u8{
        "https://github.com/Viking602/Kephal/pull/70",
        "https://github.com/Viking602/Kephal/actions/runs/50739177414?check_suite_focus=true",
        "https://github.com/Viking602/Kephal/pull/70#discussion_r4997438659",
        "/Users/viking/GolandProjects/Kephal/daemon/src/runtime/executor.zig:1752",
    };
    const Test = struct {
        work: b.WorkbenchState,
        store: b.Store,
        doc: md.Document,
        state: MarkdownState = .{ .streaming_key = 712 },
        clicked: ?[]const u8 = null,
        fn draw(c: *b.C, _: b.R) !void {
            const self: *@This() = @ptrCast(@alignCast(c.user_data.?));
            var f = b.Frame{ .c = c, .s = &self.work, .store = &self.store, .snap = .{} };
            const area = rect(12, 12, 480, 0);
            _ = try paintWithState(&f, 712, &self.doc, area, false, &self.state);
            _ = try paintWithState(&f, 712, &self.doc, area, true, &self.state);
            self.clicked = null;
            for (f.actions.items) |action| if (action == .open_link) {
                try std.testing.expect(self.clicked == null);
                self.clicked = action.open_link;
                // A later streaming block can evict this cache before the
                // desktop consumes the click at the end of the frame.
                self.state.clearProseStreams();
            };
        }
    };
    var fixture = Test{
        .work = try b.WorkbenchState.init(a),
        .store = try b.Store.init(a, "links"),
        .doc = try md.parse(a, "推送到 [PR #70](" ++ targets[0] ++ ")，查看 [CI](" ++ targets[1] ++ ")。  \n" ++
            "进度更新  \n下一步  \n" ++
            "[原先的超时问题](" ++ targets[2] ++ ") 和 [executor.zig](<" ++ targets[3] ++ ">)"),
    };
    defer fixture.state.deinit(a);
    defer fixture.work.deinit();
    defer fixture.store.deinit();
    defer fixture.doc.deinit();
    const t = try b.ui.tester.Tester.init(a, 530, 300, true);
    defer t.deinit();
    t.setView(Test.draw, &fixture);
    for ([_]bool{ true, false }) |streaming| {
        fixture.state.streaming_key = if (streaming) 712 else null;
        t.ctx.requestFrame();
        try t.frame();
        try std.testing.expectEqual(@as(usize, @intFromBool(streaming)), fixture.state.prose_streams.count());
        var links: [targets.len]b.R = undefined;
        var count: usize = 0;
        for (t.ctx.layout.regions.items) |reg| {
            if (reg.selectable or !reg.focusable) continue;
            try std.testing.expect(count < links.len);
            links[count] = reg.rect;
            count += 1;
        }
        try std.testing.expectEqual(links.len, count);
        for (links, targets) |box, url| {
            try t.click(box.x + box.w / 2, box.y + box.h / 2);
            try t.frame();
            try std.testing.expectEqualStrings(url, fixture.clicked orelse return error.LinkNotOpened);
        }
        if (streaming) {
            // Rebuild the stream so the next frame exercises the transfer
            // from streamed fragments to the settled cache.
            t.ctx.requestFrame();
            try t.frame();
            try std.testing.expectEqual(1, fixture.state.prose_streams.count());
        }
    }
}

test "streaming Markdown skips settled off-screen blocks, never pollutes flow_cache, and reuses StreamingProseCache" {
    const a = std.testing.allocator;
    const Test = struct {
        work: b.WorkbenchState,
        store: b.Store,
        doc: md.Document,
        md_state: MarkdownState = .{},
        reveal: @import("stream_pacer.zig").StreamReveal = .{},
        streaming: bool = true,
        scroll_y: f32 = 0,
        last_measure_h: f32 = 0,
        last_paint_h: f32 = 0,
        fn draw(c: *b.C, _: b.R) !void {
            const self: *@This() = @ptrCast(@alignCast(c.user_data.?));
            var frame = b.Frame{ .c = c, .s = &self.work, .store = &self.store, .snap = .{} };
            self.md_state.streaming_key = if (self.streaming) 0x57ea99 else null;
            // Measure pass (like measureLiveTail, draw=false, reveal=null)
            self.last_measure_h = try paintProse(&frame, 0x57ea99, &self.doc, rect(12, 0, 560, 0), false, &self.md_state, 15, c.palette.text, .{});
            // Paint pass (like row(), draw=true, reveal=active)
            const sy = -@max(0.0, self.last_measure_h - 420.0);
            self.scroll_y = sy;
            self.last_paint_h = try paintProse(&frame, 0x57ea99, &self.doc, rect(12, sy, 560, 0), true, &self.md_state, 15, c.palette.text, .{
                .reveal = if (self.streaming) &self.reveal else null,
            });
        }
    };
    var fixture = Test{
        .work = try b.WorkbenchState.init(a),
        .store = try b.Store.init(a, "test"),
        .doc = md.Document.init(a),
    };
    defer fixture.md_state.deinit(a);
    defer fixture.work.deinit();
    defer fixture.store.deinit();
    defer fixture.doc.deinit();

    var line_buf: [128]u8 = undefined;
    for (0..36) |i| {
        const s = try std.fmt.bufPrint(&line_buf, "Settled streaming paragraph #{d} with `code_{d}` and **bold** content.\n\n", .{ i, i });
        try fixture.doc.feed(s);
    }
    try fixture.doc.feed("Active trailing paragraph ");

    const t = try b.ui.tester.Tester.init(a, 620, 480, true);
    defer t.deinit();
    t.ctx.profiler.setEnabled(true);
    t.setView(Test.draw, &fixture);

    // Cold frame establishes prefix offsets for blocks 0..<35.
    try t.frame();
    const flows_after_cold = fixture.md_state.flow_cache.count();
    try std.testing.expectEqual(@as(usize, 1), fixture.md_state.doc_layouts.count());
    try std.testing.expectEqual(fixture.last_measure_h, fixture.last_paint_h);

    // Append 12 chunks to the active tail paragraph (turns it into a multi-line paragraph).
    var ps_ptr: ?*inline_flow.StreamingProseCache = null;
    for (0..12) |step| {
        const before_len = fixture.doc.source.len;
        const chunk = try std.fmt.bufPrint(&line_buf, "chunk-{d} streaming prose with **emphasis** and 中文内容 to wrap multiple lines cleanly; ", .{step});
        try fixture.doc.feed(chunk);
        fixture.reveal.append(before_len, fixture.doc.source.len, t.ctx.now + @as(f64, @floatFromInt(step + 1)) * 0.02);
        t.ctx.requestFrame();
        try t.frame();
        if (ps_ptr == null) {
            var it = fixture.md_state.prose_streams.valueIterator();
            if (it.next()) |p| ps_ptr = p.*;
        }
    }

    // 1) Actively growing tail block NEVER polluted flow_cache during measureLiveTail!
    try std.testing.expectEqual(flows_after_cold, fixture.md_state.flow_cache.count());
    // 2) Settled offscreen blocks were skipped during streaming (far fewer than 36 * 2 = 72 hits).
    const last_work = t.ctx.profiler.snapshot(8333).last_work;
    try std.testing.expect(last_work.flow_hits < 18);
    // 3) StreamingProseCache froze prefix rows and avoided quadratic row rebuilds.
    try std.testing.expect(ps_ptr != null and ps_ptr.?.frozen_rows.items.len >= 2);
    // 4) Exact height parity against an uncached full render.
    var verify_frame = b.Frame{ .c = t.ctx, .s = &fixture.work, .store = &fixture.store, .snap = .{} };
    const uncached_h = try paintProse(&verify_frame, 0x999999, &fixture.doc, rect(12, 0, 560, 0), false, null, 15, t.ctx.palette.text, .{});
    try std.testing.expectEqual(uncached_h, fixture.last_measure_h);
    try std.testing.expectEqual(uncached_h, fixture.last_paint_h);

    // 5) Settling destroys StreamingProseCache cleanly, promotes DocBlockLayout incrementally
    //    without touching the 36 off-screen settled blocks, and promotes the final paragraph.
    fixture.streaming = false;
    t.ctx.requestFrame();
    try t.frame();
    const settle_work = t.ctx.profiler.snapshot(8333).last_work;
    try std.testing.expect(settle_work.flow_hits < 18);
    try std.testing.expectEqual(@as(usize, 0), fixture.md_state.prose_streams.count());
    try std.testing.expectEqual(uncached_h, fixture.last_paint_h);
}

test "streaming code block promotes directly to CachedFlow on close without re-laying settled lines" {
    const a = std.testing.allocator;
    const Test = struct {
        work: b.WorkbenchState,
        store: b.Store,
        doc: md.Document,
        md_state: MarkdownState = .{},
        streaming: bool = true,
        last_measure_h: f32 = 0,
        last_paint_h: f32 = 0,
        fn draw(c: *b.C, _: b.R) !void {
            const self: *@This() = @ptrCast(@alignCast(c.user_data.?));
            var frame = b.Frame{ .c = c, .s = &self.work, .store = &self.store, .snap = .{} };
            self.md_state.streaming_key = if (self.streaming) 0x57ea77 else null;
            self.last_measure_h = try paintProse(&frame, 0x57ea77, &self.doc, rect(12, 0, 560, 0), false, &self.md_state, 15, c.palette.text, .{});
            const sy = -@max(0.0, self.last_measure_h - 420.0);
            self.last_paint_h = try paintProse(&frame, 0x57ea77, &self.doc, rect(12, sy, 560, 0), true, &self.md_state, 15, c.palette.text, .{});
        }
    };
    var fixture = Test{
        .work = try b.WorkbenchState.init(a),
        .store = try b.Store.init(a, "test"),
        .doc = md.Document.init(a),
    };
    defer fixture.md_state.deinit(a);
    defer fixture.work.deinit();
    defer fixture.store.deinit();
    defer fixture.doc.deinit();

    var line_buf: [128]u8 = undefined;
    for (0..24) |i| {
        const s = try std.fmt.bufPrint(&line_buf, "Preceding paragraph #{d} before the code block.\n\n", .{i});
        try fixture.doc.feed(s);
    }
    try fixture.doc.feed("```zig\n");
    for (0..120) |i| {
        const s = try std.fmt.bufPrint(&line_buf, "pub fn compute_{d}(x: usize) usize {{ return x + {d}; }}\n", .{ i, i });
        try fixture.doc.feed(s);
    }

    const t = try b.ui.tester.Tester.init(a, 620, 480, true);
    defer t.deinit();
    t.ctx.profiler.setEnabled(true);
    t.setView(Test.draw, &fixture);

    // Stream frame with open 120-line code block populates StreamingCodeState.
    try t.frame();
    try std.testing.expectEqual(@as(usize, 1), fixture.md_state.code_tokens.count());
    const builds_before_close = blk: {
        var it = fixture.md_state.code_tokens.valueIterator();
        break :blk it.next().?.*.layout_line_builds;
    };
    try std.testing.expectEqual(@as(usize, 120), builds_before_close);

    // Close fence + end stream: must promote StreamingFlow directly into CachedFlow
    // without touching the 24 off-screen preceding blocks or re-shaping 120 lines.
    try fixture.doc.feed("```\n");
    fixture.streaming = false;
    t.ctx.requestFrame();
    try t.frame();

    const settle_work = t.ctx.profiler.snapshot(8333).last_work;
    try std.testing.expect(settle_work.flow_hits < 12);
    try std.testing.expectEqual(@as(usize, 0), fixture.md_state.code_tokens.count());
    try std.testing.expectEqual(fixture.last_measure_h, fixture.last_paint_h);

    // Exact height parity against a fresh uncached parse/layout of the closed code block.
    var verify_frame = b.Frame{ .c = t.ctx, .s = &fixture.work, .store = &fixture.store, .snap = .{} };
    const uncached_h = try paintProse(&verify_frame, 0x888888, &fixture.doc, rect(12, 0, 560, 0), false, null, 15, t.ctx.palette.text, .{});
    try std.testing.expectEqual(uncached_h, fixture.last_measure_h);
    try std.testing.expectEqual(uncached_h, fixture.last_paint_h);
}

test "prefetch only nearby aligned gallery rows and keep room for unknown dimensions" {
    const clip = rect(0, 400, 800, 480);
    var img = InlineImage{ .path = "tile.png", .url = "", .alt = "", .local = true, .key = 7, .box = rect(0, 140, 180, 100) };
    try std.testing.expect(nearPreview(img, clip));
    img.known_size = true;
    try std.testing.expect(!nearPreview(img, clip));
    img.box.y = 220;
    img.footer = rect(0, 323, 180, 24);
    try std.testing.expect(nearPreview(img, clip));
    img.box.y = 930;
    try std.testing.expect(nearPreview(img, clip));
    img.box.y = 945;
    try std.testing.expect(!nearPreview(img, clip));
}
