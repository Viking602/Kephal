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

    pub fn deinit(c: *Controller, a: A) void {
        c.state.deinit(a);
        c.indices.deinit(a);
        c.prior_ranges.deinit(a);
    }
    pub fn beginFrame(c: *Controller, a: A) !void {
        c.prior_ranges.clearRetainingCapacity();
        if (c.state.hasSelection()) {
            var it = c.indices.iterator();
            while (it.next()) |entry| {
                if (c.state.blockRange(entry.value_ptr.*)) |range|
                    try c.prior_ranges.put(a, entry.key_ptr.*, range);
            }
        }
        c.indices.clearRetainingCapacity();
        c.state.beginFrame();
    }
    /// Text and IDs are copied to the frame arena. Callback context must live
    /// through input routing for this frame (UiContext.temp() is suitable).
    pub fn register(c: *Controller, a: A, frame: A, id: u64, r: geo.Rect, bytes: []const u8, cb: Callbacks) !void {
        if (c.indices.contains(id)) return error.DuplicateSelectable;
        try c.indices.ensureUnusedCapacity(a, 1);
        const idx = c.state.blocks.items.len;
        try c.state.registerBlockWith(a, try frame.dupe(u8, std.mem.asBytes(&id)), .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h }, try frame.dupe(u8, bytes), cb);
        c.indices.putAssumeCapacity(id, idx);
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
    pub fn press(c: *Controller, target: ?u64, p: geo.Vec2, ms: u64) bool {
        c.prior_ranges.clearRetainingCapacity();
        if (target) |id| if (c.indices.get(id)) |idx| {
            // The presented hit tree has already resolved clipping and z-order.
            const all = c.state.blocks.items;
            c.state.blocks.items = all[idx..][0..1];
            defer c.state.blocks.items = all;
            return c.state.pointerDownTimed(.{ p.x, p.y }, ms);
        };
        c.state.clear();
        c.state.last_click_ms = 0;
        return false;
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
        return c.state.copy(a);
    }
};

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
