//! Vertical scrolling in logical pixels. Heights and document offsets use f64
//! so fractional positioning survives long timelines. Viewport rectangles use
//! local coordinates; subtract scroll_y before converting a row's Y to f32.
const std = @import("std");
const list_geometry = @import("zui_kit").list;
const Rect = @import("geometry.zig").Rect;

/// Half-open row interval [first, last). first_y is a document coordinate.
pub const VisibleWindow = struct { first: usize, last: usize, first_y: f64, total_height: f64 };
pub const Scrollbar = struct { track: Rect, thumb: Rect };
pub const ScrollInput = enum { wheel, trackpad };
/// Scroll just enough to reveal a caret or keyboard-selected row in a DIP viewport.
pub const reveal = @import("zui_kit").controls.caretScrollY;

/// Stateless culling for uniform rows in local DIP coordinates. Unlike the
/// measured timeline this needs neither a height array nor an index tree.
pub const RowRange = struct { first: usize, last: usize };
pub fn fixedRange(count: usize, pitch: f32, from: f32, to: f32, before: usize, after: usize) RowRange {
    if (!(pitch > 0) or count == 0 or !(to > from)) return .{ .first = 0, .last = 0 };
    const bounds = list_geometry.visible(.{ .pitch = pitch, .total = count }, from, to);
    return .{
        .first = @as(usize, @intCast(bounds[0])) -| before,
        .last = @min(count, @as(usize, @intCast(bounds[1])) +| after),
    };
}

test "fixed lists use half-open bounds with independent leading and trailing guard rows" {
    try std.testing.expectEqual(RowRange{ .first = 2, .last = 4 }, fixedRange(8, 10.5, 21, 42, 0, 0));
    try std.testing.expectEqual(RowRange{ .first = 1, .last = 6 }, fixedRange(8, 10.5, 21.25, 42.25, 1, 1));
    try std.testing.expectEqual(RowRange{ .first = 0, .last = 8 }, fixedRange(8, 10, -8, 90, 1, 1));
    try std.testing.expectEqual(RowRange{ .first = 0, .last = 0 }, fixedRange(0, 10, -8, 90, 1, 1));
    try std.testing.expectEqual(RowRange{ .first = 2, .last = 5 }, fixedRange(8, 10, 20, 40, 0, 1));
    try std.testing.expectEqual(RowRange{ .first = 0, .last = 0 }, fixedRange(8, 10, 21, 21, 1, 1));
}

pub const VirtualList = struct {
    const Row = struct {
        // Negative indicates that this row still uses the shared estimate.
        measured: f64 = -1,
        sum: f64 = 0,
    };
    const Motion = enum { idle, wheel, touch, momentum };
    const hide_delay = 0.55;
    const fade_duration = 0.22;
    const touch_hold_duration = 0.12;
    const wheel_omega = 26.0;
    const wheel_kick = 0.45;

    allocator: std.mem.Allocator,
    rows: std.ArrayList(Row) = .empty,
    estimated_height: f64 = 32,
    // Zero routes variable or non-representable estimates to the f64 index.
    fixed_pitch: f32 = 32,
    total_height: f64 = 0,
    scroll_y: f64 = 0,
    viewport_h: f64 = 0,
    preserve_anchor: bool = true,
    stick_to_bottom: bool = false,
    following_bottom: bool = true,
    bottom_threshold: f64 = 24,
    scrollbar_alpha: f32 = 0,

    target_y: f64 = 0,
    velocity: f64 = 0,
    motion: Motion = .idle,
    touch_hold: f64 = 0,
    fade_remaining: f64 = 0,
    grab_fraction: ?f64 = null,

    pub fn init(allocator: std.mem.Allocator) VirtualList {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *VirtualList) void {
        self.rows.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn itemCount(self: *const VirtualList) usize {
        return self.rows.items.len;
    }

    fn resetPitch(self: *VirtualList) void {
        const pitch: f32 = @floatCast(self.estimated_height);
        self.fixed_pitch = if (pitch == self.estimated_height) pitch else 0;
    }

    /// Reset the scroll state as well as the measurements. A short list can
    /// reuse its storage on the next bind without pinning a long list's tree.
    pub fn clear(self: *VirtualList, max_retained_rows: usize) void {
        if (self.rows.capacity > max_retained_rows)
            self.rows.clearAndFree(self.allocator)
        else
            self.rows.clearRetainingCapacity();
        self.resetPitch();
        self.adjustAfterMutation(0);
    }

    fn lowBit(n: usize) usize {
        return n & (0 -% n);
    }

    /// Sum of the first count rows. count may equal itemCount().
    pub fn rowOffset(self: *const VirtualList, count: usize) f64 {
        var remaining = @min(count, self.itemCount());
        var end: usize = 0;
        var sum: f64 = 0;
        // Use the same left-to-right addition order as prefixBound. Otherwise
        // a rounded decimal height can put rowOffset(i) one ULP inside row i-1.
        while (remaining != 0) {
            const block = std.math.floorPowerOfTwo(usize, remaining);
            end += block;
            sum += self.rows.items[end - 1].sum;
            remaining -= block;
        }
        return sum;
    }

    /// Call only for a valid row, for example while walking a VisibleWindow.
    pub fn rowHeight(self: *const VirtualList, index: usize) f64 {
        const measured = self.rows.items[index].measured;
        return if (measured >= 0) measured else self.estimated_height;
    }

    pub fn totalHeight(self: *const VirtualList) f64 {
        return self.total_height;
    }

    pub fn maxScroll(self: *const VirtualList) f64 {
        return @max(0, self.totalHeight() - self.viewport_h);
    }

    /// Bind an empty list to already known row heights in O(N). The source
    /// provides heightAt(index) in logical pixels. Allocate before reading it
    /// so an allocation failure leaves the list empty.
    pub fn populate(self: *VirtualList, count: usize, source: anytype) !void {
        std.debug.assert(self.itemCount() == 0);
        try self.rows.ensureTotalCapacity(self.allocator, count);
        for (0..count) |i| {
            const h: f64 = source.heightAt(i);
            self.rows.appendAssumeCapacity(.{ .measured = if (std.math.isFinite(h) and h >= 0) h else -1 });
        }
        self.rebuild();
        self.adjustAfterMutation(0);
    }

    /// Grow/shrink the tail. Existing measurements survive, including when a
    /// newly appended Fenwick node covers measured rows from the old prefix.
    pub fn setItemCount(self: *VirtualList, count: usize) !void {
        const old = self.itemCount();
        if (count == old) return;
        const old_total = self.totalHeight();
        try self.rows.resize(self.allocator, count);
        if (count == 0) self.resetPitch();
        if (count > old) {
            for (old..count) |index| {
                const end = index + 1;
                const start = end - lowBit(end);
                const new_rows = end - @max(old, start);
                const old_sum = if (start < old) old_total - self.rowOffset(start) else 0;
                self.rows.items[index] = .{ .sum = old_sum + self.estimated_height * @as(f64, @floatFromInt(new_rows)) };
            }
        }
        self.adjustAfterMutation(0);
    }

    /// Insert unmeasured rows at the start, retaining all previous heights
    /// and the visible row's screen position. Rebuilds the index in O(N).
    pub fn prependItems(self: *VirtualList, count: usize) !void {
        if (count == 0) return;
        const old = self.itemCount();
        const new = std.math.add(usize, old, count) catch return error.OutOfMemory;
        try self.rows.resize(self.allocator, new);
        @memmove(self.rows.items[count..], self.rows.items[0..old]);
        @memset(self.rows.items[0..count], .{});
        self.rebuild();
        const shift = if (old > 0) self.estimated_height * @as(f64, @floatFromInt(count)) else 0;
        self.adjustAfterMutation(shift);
    }

    fn rebuild(self: *VirtualList) void {
        self.resetPitch();
        for (self.rows.items, 0..) |*row, i| {
            row.sum = self.rowHeight(i);
            if (row.sum != self.estimated_height) self.fixed_pitch = 0;
        }
        for (self.rows.items, 1..) |row, i| {
            const parent = i + lowBit(i);
            if (parent <= self.itemCount()) self.rows.items[parent - 1].sum += row.sum;
        }
    }

    /// Updates only unmeasured heights. Invalid/nonpositive estimates are ignored.
    pub fn setEstimatedHeight(self: *VirtualList, height: f64) void {
        if (!std.math.isFinite(height) or height <= 0 or height == self.estimated_height) return;
        const anchor = self.prefixBound(self.scroll_y, true);
        self.estimated_height = height;
        self.rebuild();
        self.adjustAfterMutation(self.rowOffset(anchor.index) - anchor.y);
    }

    /// O(log N). A zero measurement collapses the row. Stale indices and
    /// invalid measurements are ignored. Anchor preservation is configurable.
    pub fn updateItemHeight(self: *VirtualList, index: usize, height: f64) void {
        self.applyRowMeasurement(index, height, 0);
    }

    /// A row can itself span many screens. Its caller knows how much new
    /// content appeared above the reading position inside that row. Apply
    /// this correction to both the visible position and the wheel target.
    pub fn updateHeightAtAnchor(self: *VirtualList, index: usize, height: f64, growth_above: f64) void {
        if (index >= self.itemCount()) return;
        const growth = @max(0, height - self.rowHeight(index));
        self.applyRowMeasurement(index, height, std.math.clamp(growth_above, 0, growth));
    }

    /// A virtualized row can shrink above the viewport and grow below it
    /// in the same pass, even with no net change to its total height.
    /// Apply the caller's signed shift exactly once for that pass.
    pub fn applyRowMeasurement(self: *VirtualList, index: usize, height: f64, shift_above: f64) void {
        if (index >= self.itemCount() or !std.math.isFinite(height) or height < 0) return;
        const difference = height - self.rowHeight(index);
        self.rows.items[index].measured = height;
        if (difference == 0 and shift_above == 0) return;
        if (difference != 0) self.fixed_pitch = 0;
        const above = self.rowOffset(index + 1) <= self.scroll_y;
        var i = index + 1;
        while (i <= self.itemCount()) : (i += lowBit(i)) self.rows.items[i - 1].sum += difference;
        const inside = shift_above != 0 and std.math.isFinite(shift_above) and self.grab_fraction == null and self.rowOffset(index) < self.scroll_y;
        self.adjustAfterMutation(if (above) difference else if (inside) shift_above else 0);
    }

    fn adjustAfterMutation(self: *VirtualList, anchor_shift: f64) void {
        // Use the exact prefix order once per mutation. Scrolling, culling and
        // painting the scrollbar all consume this same total until the next edit.
        self.total_height = self.rowOffset(self.itemCount());
        const limit = self.maxScroll();
        if (self.stick_to_bottom and self.following_bottom) {
            // Remeasurement may move the destination while scrolling to the tail.
            if (self.motion == .wheel) {
                self.scroll_y = std.math.clamp(self.scroll_y + anchor_shift, 0, limit);
                self.target_y = limit;
            } else self.place(limit);
        } else {
            const delta = if (self.preserve_anchor) anchor_shift else 0;
            self.scroll_y = std.math.clamp(self.scroll_y + delta, 0, limit);
            self.target_y = std.math.clamp(self.target_y + delta, 0, limit);
        }
        if (limit == 0) {
            self.place(0);
            self.grab_fraction = null;
            self.fade_remaining = 0;
            self.scrollbar_alpha = 0;
        }
    }

    /// Returns largest count with prefix <= y (inclusive) or < y (exclusive).
    fn prefixBound(self: *const VirtualList, y: f64, inclusive: bool) struct { index: usize, y: f64 } {
        const n = self.itemCount();
        if (n == 0) return .{ .index = 0, .y = 0 };
        var step = std.math.floorPowerOfTwo(usize, n);
        var count: usize = 0;
        var sum: f64 = 0;
        while (step > 0) : (step >>= 1) {
            const next = count + step;
            if (next > n) continue;
            const next_sum = sum + self.rows.items[next - 1].sum;
            if (next_sum < y or (inclusive and next_sum == y)) {
                count = next;
                sum = next_sum;
            }
        }
        return .{ .index = count, .y = sum };
    }

    pub fn setViewportHeight(self: *VirtualList, height: f64) void {
        if (!std.math.isFinite(height)) return;
        const clamped = @max(0, height);
        if (self.viewport_h != clamped) {
            self.viewport_h = clamped;
            self.adjustAfterMutation(0);
        }
    }

    /// Uniform rows use Kit geometry. Measured rows and edges that would
    /// round across a boundary in f32 use the double-precision index.
    pub fn visibleRange(self: *VirtualList, viewport_h: f64, overscan_px: f64) VisibleWindow {
        self.setViewportHeight(viewport_h);
        const total = self.totalHeight();
        const overscan = if (std.math.isFinite(overscan_px)) @max(0, overscan_px) else 0;
        const start = @max(0, self.scroll_y - overscan);
        const end = @min(total, self.scroll_y + self.viewport_h + overscan);
        if (self.fixed_pitch != 0 and self.itemCount() <= 1 << 24 and self.viewport_h > 0 and end > start) {
            const rows = fixedRange(self.itemCount(), self.fixed_pitch, @floatCast(start), @floatCast(end), 0, 0);
            // A product of two 24-bit significands is exact in f64. Check
            // both original edges before accepting the rounded Kit indices.
            const pitch = self.estimated_height;
            const y0 = @as(f64, @floatFromInt(rows.first)) * pitch;
            const y1 = @as(f64, @floatFromInt(rows.last)) * pitch;
            if (y0 <= start and start < y0 + pitch and y1 - pitch < end and end <= y1) {
                return .{ .first = rows.first, .last = rows.last, .first_y = y0, .total_height = total };
            }
        }
        const first = self.prefixBound(start, true);
        const last = if (self.viewport_h > 0 and end > start)
            @min(self.itemCount(), self.prefixBound(end, false).index + 1)
        else
            first.index;
        return .{ .first = first.index, .last = last, .first_y = first.y, .total_height = total };
    }

    /// Enabling follow explicitly jumps to the tail. Upward input disengages
    /// even within bottom_threshold; only subsequent downward input re-arms it.
    pub fn setStickToBottom(self: *VirtualList, enabled: bool) void {
        self.stick_to_bottom = enabled;
        self.following_bottom = enabled;
        if (enabled) self.place(self.maxScroll());
    }

    fn place(self: *VirtualList, y: f64) void {
        self.scroll_y = y;
        self.target_y = y;
        self.velocity = 0;
        self.motion = .idle;
        self.touch_hold = 0;
    }

    fn destination(self: *VirtualList, desired: f64, direction: f64) f64 {
        const limit = self.maxScroll();
        const clamped = std.math.clamp(desired, 0, limit);
        if (self.stick_to_bottom and direction != 0) {
            self.following_bottom = direction > 0 and limit - clamped <= @max(0, self.bottom_threshold);
            if (self.following_bottom) return limit;
        }
        return clamped;
    }

    fn showScrollbar(self: *VirtualList) void {
        if (self.maxScroll() > 0) {
            self.fade_remaining = hide_delay + fade_duration;
            self.scrollbar_alpha = 1;
        }
    }

    /// An immediate user-directed scroll (keyboard, search result, scrollbar).
    pub fn scrollTo(self: *VirtualList, y: f64) void {
        if (!std.math.isFinite(y) or self.maxScroll() == 0) return;
        self.place(self.destination(y, y - self.scroll_y));
        self.showScrollbar();
    }

    /// Positive deltas move toward the end. Wheel deltas are pixels after
    /// platform notch scaling. A trackpad sample is 1:1 until endTrackpad().
    pub fn onScroll(self: *VirtualList, input: ScrollInput, delta_px: f64, sample_dt: f64) void {
        // With no scroll range, direction must not change follow mode or start a gesture.
        if (!std.math.isFinite(delta_px) or delta_px == 0 or self.maxScroll() == 0) return;
        self.grab_fraction = null;
        self.showScrollbar();
        switch (input) {
            .wheel => {
                const was_wheel = self.motion == .wheel;
                const base = if (was_wheel) self.target_y else self.scroll_y;
                self.target_y = self.destination(base + delta_px, delta_px);
                const diff = self.target_y - self.scroll_y;
                if (diff == 0) {
                    self.place(self.target_y);
                } else {
                    // Preserve momentum across rapid same-direction wheel clicks while bounding
                    // velocity to omega * |diff| so the critically damped spring never overshoots.
                    const max_v = wheel_omega * @abs(diff);
                    const min_v = wheel_kick * max_v;
                    const kept = if (was_wheel and diff * self.velocity > 0) @abs(self.velocity) else 0;
                    const mag = std.math.clamp(@max(kept, min_v), 0, max_v);
                    self.velocity = if (diff > 0) mag else -mag;
                    self.motion = .wheel;
                }
            },
            .trackpad => {
                const before = self.scroll_y;
                self.scroll_y = self.destination(before + delta_px, delta_px);
                self.target_y = self.scroll_y;
                self.velocity = if (std.math.isFinite(sample_dt) and sample_dt > 0)
                    (self.scroll_y - before) / @max(0.001, sample_dt)
                else
                    0;
                self.motion = .touch;
                self.touch_hold = touch_hold_duration;
            },
        }
    }

    /// Request generated momentum when the host does not send native momentum
    /// samples. For native momentum, feed those deltas and end with false.
    pub fn endTrackpad(self: *VirtualList, synthesize_momentum: bool) void {
        self.touch_hold = 0;
        if (self.motion != .touch) return;
        if (synthesize_momentum and @abs(self.velocity) >= 2) {
            self.motion = .momentum;
        } else self.place(self.scroll_y);
    }

    pub fn isWheelAnimating(self: *const VirtualList) bool {
        return self.motion == .wheel;
    }

    pub fn isScrolling(self: *const VirtualList) bool {
        return self.motion == .wheel or self.motion == .momentum;
    }

    pub fn isTrackpadActive(self: *const VirtualList) bool {
        return self.motion == .touch and self.touch_hold > 0;
    }

    pub fn isActivelyScrolling(self: *const VirtualList) bool {
        return self.isScrolling() or self.isTrackpadActive();
    }

    pub fn holdRemaining(self: *const VirtualList) f64 {
        if (self.isScrolling() or self.grab_fraction != null) return 0;
        return @max(0, self.fade_remaining - fade_duration);
    }

    pub fn isFadingScrollbar(self: *const VirtualList) bool {
        return !self.isScrolling() and self.grab_fraction == null and self.fade_remaining > 0 and self.fade_remaining <= fade_duration;
    }

    pub fn needsFrame(self: *const VirtualList) bool {
        return self.isScrolling() or (self.grab_fraction == null and self.fade_remaining > 0);
    }

    /// Advance by elapsed seconds. Analytical spring and exponential steps integrate
    /// arbitrary dt cleanly and snap exactly to their resting states without overshoot.
    pub fn tick(self: *VirtualList, dt: f64) bool {
        if (!std.math.isFinite(dt) or dt <= 0) return self.needsFrame();
        switch (self.motion) {
            .wheel => {
                const x = self.scroll_y - self.target_y;
                const v = self.velocity;
                const e = @exp(-wheel_omega * dt);
                const k = v + wheel_omega * x;
                const x_next = (x + k * dt) * e;
                const v_next = (v - wheel_omega * k * dt) * e;
                if ((@abs(x_next) < 0.25 and @abs(v_next) < 2.0) or (x != 0 and x * x_next <= 0)) {
                    self.place(self.target_y);
                } else {
                    self.scroll_y = std.math.clamp(self.target_y + x_next, 0, self.maxScroll());
                    self.velocity = v_next;
                }
                self.showScrollbar();
            },
            .momentum => {
                const factor = @exp(-8 * dt);
                const requested = self.scroll_y + self.velocity * (1 - factor) / 8;
                self.scroll_y = self.destination(requested, self.velocity);
                self.velocity *= factor;
                self.target_y = self.scroll_y;
                if (self.scroll_y != requested or @abs(self.velocity) < 2) self.place(self.scroll_y);
                self.showScrollbar();
            },
            .touch => {
                self.touch_hold = @max(0, self.touch_hold - dt);
                if (self.touch_hold == 0) {
                    self.velocity = 0;
                    self.motion = .idle;
                }
            },
            .idle => {},
        }
        if (self.grab_fraction == null) {
            self.fade_remaining = @max(0, self.fade_remaining - dt);
            self.scrollbar_alpha = @floatCast(@min(1, self.fade_remaining / fade_duration));
        }
        return self.needsFrame();
    }

    /// Insets the track on all sides. Returns null if the document fits or
    /// the usable track is empty. Both rects are in the caller's coordinate space.
    pub fn scrollbarGeometry(self: *const VirtualList, bounds: Rect, padding: f32, min_thumb: f32) ?Scrollbar {
        const pad = @max(0, padding);
        const track = bounds.inset(.all(pad));
        const total = self.totalHeight();
        if (track.isEmpty() or self.viewport_h <= 0 or self.viewport_h >= total) return null;
        const thumb_h: f32 = @floatCast(std.math.clamp(@as(f64, track.h) * self.viewport_h / total, @as(f64, @min(track.h, @max(0, min_thumb))), @as(f64, track.h)));
        const travel = track.h - thumb_h;
        const ratio = self.scroll_y / (total - self.viewport_h);
        return .{ .track = track, .thumb = .{ .x = track.x, .y = track.y + travel * @as(f32, @floatCast(ratio)), .w = track.w, .h = thumb_h } };
    }

    pub fn beginThumbDrag(self: *VirtualList, pointer_y: f32, bar: Scrollbar) bool {
        if (bar.thumb.h <= 0 or pointer_y < bar.thumb.y or pointer_y >= bar.thumb.bottom() or bar.track.h <= bar.thumb.h) return false;
        self.place(self.scroll_y);
        self.grab_fraction = (pointer_y - bar.thumb.y) / bar.thumb.h;
        self.showScrollbar();
        return true;
    }

    fn moveThumb(self: *VirtualList, pointer_y: f32, bar: Scrollbar, grab: f64) void {
        const travel = bar.track.h - bar.thumb.h;
        if (travel <= 0) return;
        const thumb_start = @as(f64, pointer_y) - bar.track.y - grab * bar.thumb.h;
        const ratio = std.math.clamp(thumb_start / travel, 0, 1);
        self.scrollTo(ratio * self.maxScroll());
    }

    pub fn dragThumb(self: *VirtualList, pointer_y: f32, bar: Scrollbar) void {
        self.moveThumb(pointer_y, bar, self.grab_fraction orelse return);
    }

    pub fn endThumbDrag(self: *VirtualList) void {
        if (self.grab_fraction == null) return;
        self.grab_fraction = null;
        self.showScrollbar();
    }

    pub fn jumpTrack(self: *VirtualList, pointer_y: f32, bar: Scrollbar) void {
        self.moveThumb(pointer_y, bar, 0.5);
    }
};

test "window uses half-open boundaries, handles collapsed rows and fractional overscan" {
    const expect = std.testing.expectEqual;
    var list = VirtualList.init(std.testing.allocator);
    defer list.deinit();
    list.setEstimatedHeight(10);
    try expect(VisibleWindow{ .first = 0, .last = 0, .first_y = 0, .total_height = 0 }, list.visibleRange(10, 0));
    try list.setItemCount(6);
    list.updateItemHeight(0, 0);
    list.updateItemHeight(3, 0);
    list.updateItemHeight(5, 0);
    try expect(VisibleWindow{ .first = 1, .last = 2, .first_y = 0, .total_height = 30 }, list.visibleRange(10, 0));
    list.scrollTo(10);
    try expect(VisibleWindow{ .first = 2, .last = 3, .first_y = 10, .total_height = 30 }, list.visibleRange(10, 0));
    try expect(VisibleWindow{ .first = 1, .last = 5, .first_y = 0, .total_height = 30 }, list.visibleRange(10, 0.125));
    list.scrollTo(20);
    try expect(VisibleWindow{ .first = 4, .last = 5, .first_y = 20, .total_height = 30 }, list.visibleRange(10, 0));
    const hidden = list.visibleRange(0, 1000);
    try expect(hidden.first, hidden.last);
}

test "decimal row origins round-trip and subpixel positions survive long timelines" {
    var list = VirtualList.init(std.testing.allocator);
    defer list.deinit();
    list.setEstimatedHeight(0.1);
    try list.setItemCount(1001);
    list.setViewportHeight(0.05);
    for (0..1000) |i| {
        list.scrollTo(list.rowOffset(i));
        try std.testing.expectEqual(i, list.visibleRange(0.05, 0).first);
    }
    list.setEstimatedHeight(64_000);
    list.scrollTo(list.rowOffset(965) + 0.125);
    const window = list.visibleRange(90, 0);
    try std.testing.expectEqual(@as(usize, 965), window.first);
    try std.testing.expectEqual(@as(f64, 0.125), list.scroll_y - window.first_y);
}

test "fixed pitch never rounds over a timeline edge and measurements invalidate it" {
    var list = VirtualList.init(std.testing.allocator);
    defer list.deinit();
    list.setEstimatedHeight(64_000);
    try list.setItemCount(1000);
    list.setViewportHeight(64_000);
    list.scrollTo(64_000 * 964 - 0.125);
    const before = list.visibleRange(64_000, 0);
    try std.testing.expectEqual(963, before.first);
    try std.testing.expectEqual(965, before.last);
    list.scrollTo(64_000 * 964 + 0.125);
    const after = list.visibleRange(64_000, 0);
    try std.testing.expectEqual(964, after.first);
    try std.testing.expectEqual(966, after.last);
    list.updateItemHeight(964, 0);
    try std.testing.expectEqual(965, list.visibleRange(64_000, 0).first);
    list.clear(1000);
    list.setEstimatedHeight(24);
    try list.setItemCount(1000);
    list.setViewportHeight(48);
    list.scrollTo(72);
    try std.testing.expectEqual(3, list.visibleRange(48, 0).first);
}

test "measured heights survive estimate changes, append, truncate and prepend" {
    var list = VirtualList.init(std.testing.allocator);
    defer list.deinit();
    list.setEstimatedHeight(10);
    try list.setItemCount(5);
    list.updateItemHeight(0, 20);
    list.updateItemHeight(2, 10); // Explicitly measured at the estimate.
    try list.setItemCount(17);
    try std.testing.expectEqual(@as(f64, 180), list.totalHeight());
    list.setViewportHeight(20);
    list.scrollTo(55);
    list.setEstimatedHeight(15);
    try std.testing.expectEqual(@as(f64, 65), list.scroll_y);
    try std.testing.expectEqual(@as(f64, 255), list.totalHeight());
    try list.setItemCount(7);
    try list.setItemCount(16);
    try std.testing.expectEqual(@as(f64, 240), list.totalHeight());
    try list.prependItems(4);
    try std.testing.expectEqual(@as(f64, 125), list.scroll_y);
    try std.testing.expectEqual(@as(f64, 300), list.totalHeight());
    try std.testing.expectEqual(@as(f64, 20), list.rowHeight(4));
    try std.testing.expectEqual(@as(f64, 10), list.rowHeight(6));
    try list.setItemCount(0);
    try std.testing.expectEqual(@as(f64, 0), list.scroll_y);
    try std.testing.expect(!list.needsFrame());
}

test "height mutation preserves a partially visible anchor and pending wheel target" {
    var list = VirtualList.init(std.testing.allocator);
    defer list.deinit();
    list.setEstimatedHeight(20);
    try list.setItemCount(100);
    list.setViewportHeight(75);
    list.scrollTo(103.25);
    list.onScroll(.wheel, 100, 0);
    list.updateItemHeight(2, 48.5);
    const window = list.visibleRange(75, 0);
    try std.testing.expectEqual(@as(usize, 5), window.first);
    try std.testing.expectEqual(@as(f64, 3.25), list.scroll_y - window.first_y);
    try std.testing.expectEqual(@as(f64, 231.75), list.target_y);
    list.updateItemHeight(70, 90);
    try std.testing.expectEqual(@as(f64, 131.75), list.scroll_y);
    list.preserve_anchor = false;
    list.updateItemHeight(1, 0);
    try std.testing.expectEqual(@as(f64, 131.75), list.scroll_y);
}

test "growth inside a tall row preserves the reading point and wheel destination once" {
    var list = VirtualList.init(std.testing.allocator);
    defer list.deinit();
    list.setEstimatedHeight(100);
    try list.setItemCount(6);
    list.setViewportHeight(160);
    list.updateItemHeight(1, 800);
    list.scrollTo(432);
    list.onScroll(.wheel, -70, 0);
    const target = list.target_y;
    list.updateHeightAtAnchor(1, 1056, 240);
    try std.testing.expectEqual(672, list.scroll_y);
    try std.testing.expectEqual(target + 240, list.target_y);
    list.updateHeightAtAnchor(1, 1056, 240);
    list.updateHeightAtAnchor(3, 112, 12);
    try std.testing.expectEqual(672, list.scroll_y);
    list.updateHeightAtAnchor(0, 123, 23);
    try std.testing.expectEqual(695, list.scroll_y);
    list.preserve_anchor = false;
    list.updateHeightAtAnchor(1, 1066, 10);
    try std.testing.expectEqual(695, list.scroll_y);
    list.setStickToBottom(true);
    list.updateHeightAtAnchor(1, 1200, 80);
    try std.testing.expectEqual(list.maxScroll(), list.scroll_y);
}

test "opposing block reflows keep the reading point inside a tall row" {
    var list = VirtualList.init(std.testing.allocator);
    defer list.deinit();
    list.setEstimatedHeight(100);
    try list.setItemCount(5);
    list.setViewportHeight(160);
    list.updateItemHeight(1, 800);
    list.scrollTo(450);
    list.onScroll(.wheel, -60, 0);
    const target = list.target_y;
    list.applyRowMeasurement(1, 800, -50);
    try std.testing.expectEqual(400, list.scroll_y);
    try std.testing.expectEqual(target - 50, list.target_y);
    list.applyRowMeasurement(1, 780, 30);
    try std.testing.expectEqual(430, list.scroll_y);
    try std.testing.expectEqual(target - 20, list.target_y);
    list.grab_fraction = 0.5;
    list.applyRowMeasurement(1, 810, 21);
    try std.testing.expectEqual(430, list.scroll_y);
}

test "scroll input cannot change follow mode while a single row fits" {
    var list = VirtualList.init(std.testing.allocator);
    defer list.deinit();
    list.setViewportHeight(100);
    try list.setItemCount(1);
    list.setStickToBottom(true);
    for ([_]f64{ 32, 100 }) |height| {
        list.updateItemHeight(0, height);
        for ([_]ScrollInput{ .wheel, .trackpad }) |input| {
            list.onScroll(input, -40, 0.01);
            try std.testing.expect(list.following_bottom);
            try std.testing.expect(!list.isActivelyScrolling());
            list.onScroll(input, 40, 0.01);
            try std.testing.expect(!list.isActivelyScrolling());
        }
        list.scrollTo(-100);
        try std.testing.expect(list.following_bottom);
        try std.testing.expect(!list.needsFrame());
    }
    list.updateItemHeight(0, 140);
    try std.testing.expectEqual(40, list.scroll_y);
    list.onScroll(.trackpad, -10, 0.01);
    try std.testing.expectEqual(30, list.scroll_y);
    try std.testing.expect(!list.following_bottom);
    list.updateItemHeight(0, 60);
    list.onScroll(.wheel, 40, 0.01);
    try std.testing.expect(!list.following_bottom);
}

test "sticky bottom streams, disengages on one upward pixel, and re-engages near bottom" {
    var list = VirtualList.init(std.testing.allocator);
    defer list.deinit();
    list.setEstimatedHeight(20);
    try list.setItemCount(10);
    list.setViewportHeight(50);
    list.setStickToBottom(true);
    list.updateItemHeight(9, 53);
    try std.testing.expectEqual(@as(f64, 183), list.scroll_y);
    list.onScroll(.trackpad, -1, 0.01);
    list.endTrackpad(false);
    try std.testing.expect(!list.following_bottom);
    list.updateItemHeight(9, 58);
    try std.testing.expectEqual(@as(f64, 182), list.scroll_y);
    list.onScroll(.trackpad, 1, 0.01);
    try std.testing.expect(list.following_bottom);
    try std.testing.expectEqual(@as(f64, 188), list.scroll_y);
    try list.setItemCount(11);
    try std.testing.expectEqual(@as(f64, 208), list.scroll_y);
    list.onScroll(.wheel, -1, 0);
    try std.testing.expect(!list.following_bottom);
    list.updateItemHeight(10, 22);
    try std.testing.expectEqual(@as(f64, 208), list.scroll_y);
    list.onScroll(.wheel, 1, 0);
    try std.testing.expect(list.following_bottom);
    _ = list.tick(1);
    try std.testing.expectEqual(@as(f64, 210), list.scroll_y);
}

test "wheel smoothing, trackpad direct input and frame-independent momentum reach idle" {
    var list = VirtualList.init(std.testing.allocator);
    defer list.deinit();
    try list.setItemCount(1000);
    list.setViewportHeight(200);
    list.onScroll(.wheel, 120, 0);
    list.onScroll(.wheel, 120, 0);
    try std.testing.expectEqual(@as(f64, 0), list.scroll_y);
    try std.testing.expect(list.tick(1.0 / 60.0));
    try std.testing.expect(list.scroll_y > 0 and list.scroll_y < 240);
    for (0..400) |_| _ = list.tick(1.0 / 120.0);
    try std.testing.expectEqual(@as(f64, 240), list.scroll_y);
    try std.testing.expect(!list.needsFrame());
    list.onScroll(.trackpad, 11.25, 0.0125);
    try std.testing.expectEqual(@as(f64, 251.25), list.scroll_y);
    _ = list.tick(0.025);
    try std.testing.expectEqual(@as(f64, 251.25), list.scroll_y);
    list.endTrackpad(true);
    _ = list.tick(0.1);
    const analytical_y = 251.25 + 900 * (1 - @exp(@as(f64, -0.8))) / 8;
    try std.testing.expectApproxEqAbs(analytical_y, list.scroll_y, 1e-8);
    for (0..300) |_| _ = list.tick(1.0 / 90.0);
    try std.testing.expect(!list.needsFrame());
    try std.testing.expectEqual(@as(f32, 0), list.scrollbar_alpha);
}

test "scrollbar respects padding, minimum thumb, grab offset, track jump and fade" {
    var list = VirtualList.init(std.testing.allocator);
    defer list.deinit();
    const track = Rect{ .x = 8, .y = 20, .w = 14, .h = 200 };
    list.setViewportHeight(100);
    try std.testing.expect(list.scrollbarGeometry(track, 2, 30) == null);
    try list.setItemCount(1000);
    var bar = list.scrollbarGeometry(track, 2, 30).?;
    try std.testing.expectEqual(Rect{ .x = 10, .y = 22, .w = 10, .h = 30 }, bar.thumb);
    try std.testing.expect(!list.beginThumbDrag(21, bar));
    try std.testing.expect(list.beginThumbDrag(32, bar));
    try std.testing.expect(!list.needsFrame());
    list.dragThumb(115, bar);
    try std.testing.expectApproxEqAbs(list.maxScroll() / 2, list.scroll_y, 0.001);
    bar = list.scrollbarGeometry(track, 2, 30).?;
    try std.testing.expectEqual(@as(f32, 105), bar.thumb.y);
    list.dragThumb(1000, bar);
    try std.testing.expectEqual(list.maxScroll(), list.scroll_y);
    list.endThumbDrag();
    list.jumpTrack(120, bar);
    try std.testing.expectApproxEqAbs(list.maxScroll() / 2, list.scroll_y, 0.001);
    try std.testing.expect(list.tick(0.65));
    try std.testing.expect(list.scrollbar_alpha > 0 and list.scrollbar_alpha < 1);
    try std.testing.expect(!list.tick(0.15));
}

test "clearing the list releases oversized trees and preserves short-list capacity" {
    var list = VirtualList.init(std.testing.allocator);
    defer list.deinit();
    list.setStickToBottom(true);
    try list.setItemCount(4096);
    try std.testing.expect(list.scroll_y > 0);
    list.clear(128);
    try std.testing.expectEqual(0, list.rows.capacity);
    try std.testing.expectEqual(0, list.scroll_y);
    try list.setItemCount(5);
    const capacity = list.rows.capacity;
    list.clear(128);
    try std.testing.expectEqual(capacity, list.rows.capacity);
    try std.testing.expectEqual(0, list.itemCount());
    try list.setItemCount(1);
    try std.testing.expectEqual(list.estimated_height, list.totalHeight());
}

test "bulk heights match incremental measurements, including collapsed rows and the bottom anchor" {
    const t = std.testing;
    const Source = struct {
        const heights = [_]f64{ 0, 12.125, 30, 0, -1, 104.75, std.math.nan(f64), 55.5, 0, 0, 32, 913.375 };
        pub fn heightAt(_: @This(), i: usize) f64 {
            return heights[i];
        }
    };
    var actual = VirtualList.init(t.allocator);
    defer actual.deinit();
    var expected = VirtualList.init(t.allocator);
    defer expected.deinit();
    for ([_]*VirtualList{ &actual, &expected }) |list| {
        list.setViewportHeight(72);
        list.setStickToBottom(true);
    }
    try actual.populate(Source.heights.len, Source{});
    try expected.setItemCount(Source.heights.len);
    for (Source.heights, 0..) |h, i| expected.updateItemHeight(i, h);
    for ([_]f64{ 32, 25.75 }) |estimate| {
        actual.setEstimatedHeight(estimate);
        expected.setEstimatedHeight(estimate);
        try t.expectEqual(expected.scroll_y, actual.scroll_y);
        try t.expectEqual(expected.target_y, actual.target_y);
        try t.expectEqual(expected.visibleRange(72, 15), actual.visibleRange(72, 15));
        for (0..Source.heights.len) |i| {
            try t.expectEqual(expected.rowOffset(i), actual.rowOffset(i));
            try t.expectEqual(expected.rowHeight(i), actual.rowHeight(i));
        }
    }
    actual.updateItemHeight(3, 20.5);
    expected.updateItemHeight(3, 20.5);
    try t.expectEqual(expected.visibleRange(72, 15), actual.visibleRange(72, 15));
}

test "initial row allocation fails before measuring and can be retried" {
    const t = std.testing;
    const Source = struct {
        calls: usize = 0,
        pub fn heightAt(src: *@This(), _: usize) f64 {
            src.calls += 1;
            return 32;
        }
    };
    var src = Source{};
    var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    var list = VirtualList.init(failing.allocator());
    defer list.deinit();
    try t.expectError(error.OutOfMemory, list.populate(100, &src));
    try t.expectEqual(0, src.calls);
    try t.expectEqual(0, list.itemCount());
    try t.expectEqual(0, list.totalHeight());
    failing.fail_index = std.math.maxInt(usize);
    try list.populate(100, &src);
    try t.expectEqual(100, src.calls);
    try t.expectEqual(3200, list.totalHeight());
    try t.expectEqual(2, list.visibleRange(64, 0).last);
}

test "100k variable-height rows: exact windows against an independent prefix array and timed queries" {
    const count = 100_000;
    const queries = 20_000;
    var list = VirtualList.init(std.testing.allocator);
    defer list.deinit();
    try list.setItemCount(count);
    const prefix = try std.testing.allocator.alloc(f64, count + 1);
    defer std.testing.allocator.free(prefix);
    prefix[0] = 0;
    for (0..count) |i| {
        const h = 8.5 + @as(f64, @floatFromInt((i * 37) % 153)) / 4;
        list.updateItemHeight(i, h);
        prefix[i + 1] = prefix[i] + h;
    }
    const viewport = 540;
    const overscan = 83;
    list.setViewportHeight(viewport);
    try std.testing.expectEqual(prefix[count], list.totalHeight());
    // Generate input positions independently of the Fenwick index. Test both
    // queried boundaries by walking the reference array from each known row.
    const offsets = try std.testing.allocator.alloc(f64, queries);
    defer std.testing.allocator.free(offsets);
    var expected_checksum: usize = 0;
    for (offsets, 0..) |*y, q| {
        const row = (q * 60413) % (count - 100);
        y.* = prefix[row] + 0.25;
        var first = row;
        while (first > 0 and prefix[first] > y.* - overscan) first -= 1;
        var last = row + 1;
        while (last < count and prefix[last] < y.* + viewport + overscan) last += 1;
        list.scrollTo(y.*);
        const w = list.visibleRange(viewport, overscan);
        try std.testing.expectEqual(VisibleWindow{ .first = first, .last = last, .first_y = prefix[first], .total_height = prefix[count] }, w);
        expected_checksum += first + last;
    }
    var checksum: usize = 0;
    const start = std.Io.Clock.awake.now(std.testing.io);
    for (offsets) |y| {
        list.scroll_y = y;
        const w = list.visibleRange(viewport, overscan);
        checksum += w.first + w.last;
    }
    const elapsed = start.durationTo(std.Io.Clock.awake.now(std.testing.io)).toNanoseconds();
    try std.testing.expectEqual(expected_checksum, checksum);
    const mean_us = @as(f64, @floatFromInt(elapsed)) / (queries * 1000);
    std.debug.print("100k rows, {d} visibleRange calls: {d:.3} us/query ({d:.3} ms total)\n", .{ queries, mean_us, mean_us * queries / 1000 });
    // Batch average avoids imposing a worst-case OS scheduling guarantee.
    try std.testing.expect(mean_us < 100);
}

test "consecutive wheel notches preserve momentum without overshoot and settle cleanly" {
    var list = VirtualList.init(std.testing.allocator);
    defer list.deinit();
    list.setEstimatedHeight(20);
    try list.setItemCount(200);
    list.setViewportHeight(200);

    // Rapid consecutive downward notches should build continuous velocity and never overshoot.
    list.onScroll(.wheel, 120, 0);
    _ = list.tick(1.0 / 60.0);
    const v_after_first = list.velocity;
    try std.testing.expect(v_after_first > 0);
    list.onScroll(.wheel, 120, 0);
    try std.testing.expect(list.velocity >= v_after_first);
    list.onScroll(.wheel, 120, 0);

    var prev_y = list.scroll_y;
    for (0..300) |_| {
        _ = list.tick(1.0 / 120.0);
        try std.testing.expect(list.scroll_y >= prev_y);
        try std.testing.expect(list.scroll_y <= 360.0);
        prev_y = list.scroll_y;
    }
    try std.testing.expectEqual(@as(f64, 360.0), list.scroll_y);
    try std.testing.expect(!list.needsFrame());

    // Slamming into maxScroll while moving fast must also never overshoot maxScroll.
    list.scrollTo(list.maxScroll() - 25);
    list.onScroll(.wheel, 500, 0);
    for (0..200) |_| {
        _ = list.tick(1.0 / 120.0);
        try std.testing.expect(list.scroll_y <= list.maxScroll());
    }
    try std.testing.expectEqual(list.maxScroll(), list.scroll_y);
}
