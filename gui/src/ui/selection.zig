//! Read-only document order follows block registration order. Coordinates are DIPs.
const std = @import("std");
const kit = @import("kit_selection");
const geo = @import("core").geometry;
const A = std.mem.Allocator;
pub const Callbacks = kit.Callbacks;
pub const Block = kit.Block;
pub const Rect = @FieldType(Block, "rect");

pub const Controller = struct {
    state: kit.Selection = .{},
    indices: std.AutoHashMapUnmanaged(u64, usize) = .empty,
    // A block may paint before the second endpoint registers in the new frame.
    prior_ranges: std.AutoHashMapUnmanaged(u64, [2]usize) = .empty,
    // Snapshot from the previous completed frame so mid-frame queries (context menus,
    // floating selection pills, multi-row ranges) remain valid while blocks re-register.
    prior_text: std.ArrayList(u8) = .empty,
    prior_bounds: ?geo.Rect = null,
    prior_anchor_end: ?geo.Vec2 = null,
    prior_snapshot_valid: bool = false,
    prior_snapshot_rev: u64 = 0,
    prior_blocks_sig: u64 = 0,
    frame_blocks_sig: u64 = 0,
    revision: u64 = 0,
    detached: bool = false,

    pub fn deinit(c: *Controller, a: A) void {
        c.state.deinit(a);
        c.indices.deinit(a);
        c.prior_ranges.deinit(a);
        c.prior_text.deinit(a);
    }
    /// Snapshot any active selection into `a`-owned storage and clear block
    /// pointers before freeing the frame arena (e.g. background reclamation).
    pub fn detachFrame(c: *Controller, a: A) !void {
        if (c.detached) return;
        try c.beginFrame(a);
        c.detached = true;
    }
    pub fn beginFrame(c: *Controller, a: A) !void {
        if (c.detached) {
            c.detached = false;
            return;
        }
        const can_reuse = c.prior_snapshot_valid and c.state.hasSelection() and
            c.prior_snapshot_rev == c.revision and c.prior_blocks_sig == c.frame_blocks_sig;
        if (!can_reuse) {
            c.prior_ranges.clearRetainingCapacity();
            c.prior_text.clearRetainingCapacity();
            c.prior_bounds = null;
            c.prior_anchor_end = null;
            c.prior_snapshot_valid = false;
            if (c.state.hasSelection()) {
                var scratch = std.heap.ArenaAllocator.init(a);
                defer scratch.deinit();
                const sa = scratch.allocator();
                if (try c.state.copy(sa)) |copied| {
                    try c.prior_text.appendSlice(a, copied);
                }
                var union_r: ?geo.Rect = null;
                var end_pt: ?geo.Vec2 = null;
                // Iterate in document (block registration) order so end_pt reflects the visual end.
                for (c.state.blocks.items, 0..) |blk, idx| {
                    if (c.state.blockRange(idx)) |range| {
                        if (blk.id.len == @sizeOf(u64)) {
                            const bid = std.mem.bytesToValue(u64, blk.id[0..@sizeOf(u64)]);
                            try c.prior_ranges.put(a, bid, range);
                        }
                        const rects_list = try c.state.blockRects(sa, idx);
                        for (rects_list) |q| {
                            const r = geo.Rect{ .x = q.x, .y = q.y, .w = q.w, .h = q.h };
                            if (r.isEmpty()) continue;
                            union_r = if (union_r) |u| rectUnion(u, r) else r;
                            end_pt = .{ .x = r.right(), .y = r.y + r.h * 0.5 };
                        }
                    }
                }
                c.prior_bounds = union_r;
                c.prior_anchor_end = end_pt;
                c.prior_snapshot_valid = true;
                c.prior_snapshot_rev = c.revision;
                c.prior_blocks_sig = c.frame_blocks_sig;
            }
        }
        c.frame_blocks_sig = 0;
        c.indices.clearRetainingCapacity();
        c.state.beginFrame();
    }
    /// Text and IDs are copied to the frame arena. Callback context must live
    /// through input routing for this frame (UiContext.temp() is suitable).
    pub fn register(c: *Controller, a: A, frame: A, id: u64, r: geo.Rect, bytes: []const u8, cb: Callbacks) !void {
        return c.registerInner(a, frame, id, r, try frame.dupe(u8, bytes), cb);
    }
    /// Register a block whose `bytes` already live through the next `beginFrame()`
    /// (for example allocated in `UiContext.temp()` or retained in a refcounted `CachedFlow`).
    pub fn registerBorrowed(c: *Controller, a: A, frame: A, id: u64, r: geo.Rect, bytes: []const u8, cb: Callbacks) !void {
        return c.registerInner(a, frame, id, r, bytes, cb);
    }
    fn registerInner(c: *Controller, a: A, frame: A, id: u64, r: geo.Rect, bytes: []const u8, cb: Callbacks) !void {
        if (c.indices.contains(id)) return error.DuplicateSelectable;
        try c.indices.ensureUnusedCapacity(a, 1);
        const idx = c.state.blocks.items.len;
        try c.state.registerBlockWith(a, try frame.dupe(u8, std.mem.asBytes(&id)), .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h }, bytes, cb);
        c.indices.putAssumeCapacity(id, idx);
        const sig_data = extern struct { id: u64, x: f32, y: f32, w: f32, h: f32, ptr: usize, len: usize }{
            .id = id,
            .x = r.x,
            .y = r.y,
            .w = r.w,
            .h = r.h,
            .ptr = @intFromPtr(bytes.ptr),
            .len = bytes.len,
        };
        c.frame_blocks_sig = std.hash.Wyhash.hash(c.frame_blocks_sig, std.mem.asBytes(&sig_data));
        const hash = c.state.blocks.items[idx].id_hash;
        // Streamed Markdown can replace a block between pointer events.
        if (c.state.anchor) |*anchor| if (anchor.block_hash == hash) {
            anchor.offset = boundary(bytes, anchor.offset);
            for (&c.state.anchor_span) |*edge| edge.* = boundary(bytes, edge.*);
        };
        if (c.state.focus) |*focus| if (focus.block_hash == hash) {
            focus.offset = boundary(bytes, focus.offset);
        };
        if (c.prior_ranges.getPtr(id)) |range| for (range) |*edge| {
            edge.* = boundary(bytes, edge.*);
        };
    }
    pub fn clear(c: *Controller) void {
        c.state.clear();
        c.prior_ranges.clearRetainingCapacity();
        c.prior_text.clearRetainingCapacity();
        c.prior_bounds = null;
        c.prior_anchor_end = null;
        c.prior_snapshot_valid = false;
        c.revision +%= 1;
    }
    pub fn press(c: *Controller, target: ?u64, p: geo.Vec2, ms: u64, keep_selection: bool) bool {
        if (keep_selection) return false;
        c.prior_ranges.clearRetainingCapacity();
        c.prior_snapshot_valid = false;
        if (target) |id| if (c.indices.get(id)) |idx| {
            // The presented hit tree has already resolved clipping and z-order.
            const all = c.state.blocks.items;
            c.state.blocks.items = all[idx..][0..1];
            defer c.state.blocks.items = all;
            const ok = c.state.pointerDownTimed(.{ p.x, p.y }, ms);
            if (ok) {
                c.prior_text.clearRetainingCapacity();
                c.prior_bounds = null;
                c.prior_anchor_end = null;
                c.revision +%= 1;
            }
            return ok;
        };
        c.clear();
        c.state.last_click_ms = 0;
        return false;
    }
    pub fn drag(c: *Controller, p: geo.Vec2) bool {
        if (c.state.pointerDrag(.{ p.x, p.y })) {
            c.prior_snapshot_valid = false;
            c.revision +%= 1;
            return true;
        }
        return false;
    }
    pub fn release(c: *Controller, p: geo.Vec2) void {
        if (c.state.dragging) {
            _ = c.state.pointerDrag(.{ p.x, p.y });
            c.state.pointerUp();
            c.prior_snapshot_valid = false;
            c.revision +%= 1;
        }
    }
    pub fn selectBlockRange(c: *Controller, first_id: u64, last_id: u64) bool {
        const first_idx = c.indices.get(first_id) orelse return false;
        const last_idx = c.indices.get(last_id) orelse return false;
        const lo = @min(first_idx, last_idx);
        const hi = @max(first_idx, last_idx);
        const first = &c.state.blocks.items[lo];
        const last = &c.state.blocks.items[hi];
        c.state.anchor = .{ .block_hash = first.id_hash, .offset = 0 };
        c.state.focus = .{ .block_hash = last.id_hash, .offset = last.text.len };
        c.state.mode = .char;
        c.state.dragging = false;
        c.prior_ranges.clearRetainingCapacity();
        c.prior_text.clearRetainingCapacity();
        c.prior_bounds = null;
        c.prior_anchor_end = null;
        c.prior_snapshot_valid = false;
        c.revision +%= 1;
        return true;
    }
    pub fn hasSelection(c: *const Controller) bool {
        if (c.state.hasSelection()) return true;
        return c.state.anchor != null and c.state.focus != null and c.prior_text.items.len > 0;
    }
    pub fn hasBlockInSelection(c: *const Controller, id: u64) bool {
        if (c.indices.get(id)) |idx| {
            if (c.state.blockRange(idx) != null) return true;
        }
        return c.prior_ranges.contains(id);
    }
    pub fn rects(c: *const Controller, a: A, id: u64) ![]const Rect {
        const idx = c.indices.get(id) orelse return &.{};
        if (c.state.hasSelection()) return c.state.blockRects(a, idx);
        const range = c.prior_ranges.get(id) orelse return &.{};
        const blocks = c.state.blocks.items[idx..][0..1];
        const b = blocks[0];
        var single = kit.Selection{
            .blocks = .fromOwnedSlice(blocks),
            .anchor = .{ .block_hash = b.id_hash, .offset = range[0] },
            .focus = .{ .block_hash = b.id_hash, .offset = range[1] },
        };
        return single.blockRects(a, 0);
    }
    pub fn selectedText(c: *const Controller, a: A) !?[]u8 {
        if (try c.state.copy(a)) |bytes| return bytes;
        if (c.state.anchor != null and c.state.focus != null and c.prior_text.items.len > 0) {
            return try a.dupe(u8, c.prior_text.items);
        }
        return null;
    }
    pub fn selectionBounds(c: *const Controller, arena: A) !?geo.Rect {
        if (c.state.hasSelection()) {
            var union_r: ?geo.Rect = null;
            for (0..c.state.blocks.items.len) |idx| {
                if (c.state.blockRange(idx) == null) continue;
                const list = try c.state.blockRects(arena, idx);
                for (list) |q| {
                    const r = geo.Rect{ .x = q.x, .y = q.y, .w = q.w, .h = q.h };
                    if (r.isEmpty()) continue;
                    union_r = if (union_r) |u| rectUnion(u, r) else r;
                }
            }
            if (union_r != null) return union_r;
        }
        if (c.state.anchor != null and c.state.focus != null) return c.prior_bounds;
        return null;
    }
    pub fn selectionAnchorEnd(c: *const Controller, arena: A) !?geo.Vec2 {
        if (c.state.hasSelection()) {
            var end_pt: ?geo.Vec2 = null;
            for (0..c.state.blocks.items.len) |idx| {
                if (c.state.blockRange(idx) == null) continue;
                const list = try c.state.blockRects(arena, idx);
                for (list) |q| {
                    const r = geo.Rect{ .x = q.x, .y = q.y, .w = q.w, .h = q.h };
                    if (r.isEmpty()) continue;
                    end_pt = .{ .x = r.right(), .y = r.y + r.h * 0.5 };
                }
            }
            if (end_pt != null) return end_pt;
        }
        if (c.state.anchor != null and c.state.focus != null) return c.prior_anchor_end;
        return null;
    }
};

fn rectUnion(a: geo.Rect, b: geo.Rect) geo.Rect {
    const x0 = @min(a.x, b.x);
    const y0 = @min(a.y, b.y);
    const x1 = @max(a.right(), b.right());
    const y1 = @max(a.bottom(), b.bottom());
    return .{ .x = x0, .y = y0, .w = @max(0, x1 - x0), .h = @max(0, y1 - y0) };
}

fn boundary(bytes: []const u8, offset: usize) usize {
    if (offset >= bytes.len) return bytes.len;
    if (offset == 0) return 0;
    var it = @import("unicode").graphemes(bytes) catch return 0;
    var end: usize = 0;
    while (it.next()) |g| {
        const start = end;
        end += g.len;
        if (end > offset) return start;
    }
    return end;
}
