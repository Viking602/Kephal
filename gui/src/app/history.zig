//! A selected conversation has one immutable prefix followed by its live tail.
//! Decode every row on the history worker before publishing a single result.
//! Neither scrolling nor navigation has to fetch or parse another page.
const std = @import("std");
const karc = @import("shared").karc;
const p = @import("protocol.zig");
const rpc = @import("ipc_client.zig");
const Allocator = std.mem.Allocator;
const Index = std.json.Parsed([]const karc.FrameIndexEntry);

pub const Selection = struct {
    latest: ?*const std.atomic.Value(u64) = null,
    ticket: u64 = 0,

    fn check(self: Selection) !void {
        if (self.latest) |latest| if (latest.load(.acquire) != self.ticket) return error.Superseded;
    }
};

pub const Cache = struct {
    allocator: Allocator,
    refs: std.atomic.Value(usize) = .init(1),
    before: i64,
    count: usize = 0,
    index: ?Index = null,
    strings: std.heap.ArenaAllocator,
    rows: std.ArrayList(p.Entry) = .empty,

    fn init(a: Allocator, before: i64) !*Cache {
        if (before <= 0) return error.InvalidHistoryRange;
        const self = try a.create(Cache);
        self.* = .{ .allocator = a, .before = before, .strings = .init(a) };
        return self;
    }

    pub fn retain(self: *Cache) *Cache {
        _ = self.refs.fetchAdd(1, .monotonic);
        return self;
    }

    pub fn release(self: *Cache) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        if (self.index) |index| index.deinit();
        self.rows.deinit(self.allocator);
        self.strings.deinit();
        self.allocator.destroy(self);
    }

    // Only the UI thread calls this after publication. Reuse the prefix in
    // place and refresh the borrowed tail, whose arena may have moved even
    // when its contents are unchanged. No per-frame copy of old messages.
    pub fn withLive(self: *Cache, live: []const p.Entry) ![]const p.Entry {
        self.rows.shrinkRetainingCapacity(self.count);
        try self.rows.appendSlice(self.allocator, live);
        return self.rows.items;
    }

    pub fn sameContents(self: *const Cache, other: *const Cache) bool {
        if (self.before != other.before or self.count != other.count) return false;
        const left = self.index orelse return false;
        const right = other.index orelse return false;
        if (left.value.len != right.value.len) return false;
        for (left.value, right.value) |x, y| {
            if (x.min_seq != y.min_seq or x.max_seq != y.max_seq or x.raw_len != y.raw_len or
                x.count != y.count or x.crc32 != y.crc32) return false;
        }
        return true;
    }

    // The compressed reply and per-row parser scratch die before publication.
    // Only owned fields, a small validation index and the Entry array survive.
    pub fn open(a: Allocator, reply: rpc.CallResult, before: i64, selection: Selection) !*Cache {
        defer reply.deinit();
        try selection.check();
        if (reply.response.value.@"error" != null or reply.codec != .raw_bytes) return error.HistoryUnavailable;
        const bytes = reply.response.value.result.bytes;
        if (bytes.len > karc.max_history_bytes) return error.HistoryTooLarge;
        const self = try init(a, before);
        errdefer self.release();
        self.index = try karc.parseIndex(a, bytes);
        const frames = self.index.?.value;
        var raw_bytes: usize = 0;
        var last: i64 = 0;
        for (frames) |f| {
            if (f.min_seq <= last or f.max_seq < f.min_seq or f.max_seq >= before or
                f.count == 0 or f.count > f.raw_len / 9 or f.raw_len > karc.max_history_frame or
                f.count > f.max_seq - f.min_seq + 1) return error.InvalidHistoryOrder;
            raw_bytes += f.raw_len;
            if (raw_bytes > karc.max_history_raw) return error.HistoryTooLarge;
            self.count += f.count;
            last = f.max_seq;
        }
        try self.rows.ensureTotalCapacityPrecise(a, self.count + 240);
        var builder = Builder{ .cache = self };
        defer builder.deinit();
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        var options = p.parse_options;
        options.allocate = .alloc_if_needed;
        last = 0;
        for (frames) |f| {
            try selection.check();
            const start = self.rows.items.len;
            const raw = try karc.readFrame(a, bytes, f, karc.max_history_frame);
            defer a.free(raw);
            var it = std.mem.splitScalar(u8, raw, '\n');
            while (it.next()) |line| {
                if (std.mem.trim(u8, line, " \t\r").len == 0) continue;
                if (self.rows.items.len - start >= f.count) return error.InvalidHistoryCount;
                _ = scratch.reset(.retain_capacity);
                const row = try std.json.parseFromSliceLeaky(p.Entry, scratch.allocator(), line, options);
                if (row.Seq <= last or row.Seq > f.max_seq or
                    (self.rows.items.len == start and row.Seq != f.min_seq)) return error.InvalidHistoryOrder;
                last = row.Seq;
                self.rows.appendAssumeCapacity(try builder.own(row));
            }
            if (self.rows.items.len - start != f.count or last != f.max_seq) return error.InvalidHistoryCount;
        }
        return self;
    }

    // Legacy servers and conversations outside the wire envelope still
    // produce exactly one completion. Walk the exclusive cursor strictly
    // backwards, then reverse once. Never publish a partially filled list.
    pub fn collect(a: Allocator, before: i64, source: anytype, selection: Selection) !*Cache {
        const self = try init(a, before);
        errdefer self.release();
        var builder = Builder{ .cache = self };
        defer builder.deinit();
        var cursor = before;
        while (true) {
            try selection.check();
            const page = try source.read(cursor);
            defer page.deinit();
            if (page.value.Before) |end| if (end != cursor) return error.InvalidHistoryRange;
            const rows = page.value.Entries orelse &.{};
            if (rows.len == 0 and page.value.HasOlder) return error.InvalidHistoryCount;
            var i = rows.len;
            while (i > 0) {
                i -= 1;
                const row = rows[i];
                if (row.Seq <= 0 or row.Seq >= cursor) return error.InvalidHistoryOrder;
                cursor = row.Seq;
                try self.rows.append(a, try builder.own(row));
            }
            if (!page.value.HasOlder) break;
        }
        self.count = self.rows.items.len;
        std.mem.reverse(p.Entry, self.rows.items);
        try self.rows.ensureUnusedCapacity(a, 240);
        return self;
    }
};

// The decoder borrows unescaped strings from a block. Copy the actual
// fields once and share repeated metadata and identical tool output.
// The deduplication table is temporary and never used by the UI thread.
const Builder = struct {
    cache: *Cache,
    strings: std.StringHashMapUnmanaged(void) = .empty,

    fn deinit(self: *Builder) void {
        self.strings.deinit(self.cache.allocator);
    }

    fn own(self: *Builder, row: p.Entry) !p.Entry {
        const a = self.cache.strings.allocator();
        var dst: p.Entry = undefined;
        inline for (@typeInfo(p.Entry).@"struct".field_names) |name| {
            const value = @field(row, name);
            if (comptime @TypeOf(value) == []const u8) {
                @field(dst, name) = if (value.len == 0) "" else if (std.mem.eql(u8, name, "ID") or
                    (value.len < 256 and (std.mem.eql(u8, name, "Text") or std.mem.eql(u8, name, "Title"))))
                    try a.dupe(u8, value)
                else
                    try self.intern(value);
            } else {
                @field(dst, name) = try @import("store.zig").copyRow(a, value);
            }
        }
        return dst;
    }

    fn intern(self: *Builder, bytes: []const u8) ![]const u8 {
        const key = try self.strings.getOrPut(self.cache.allocator, bytes);
        if (!key.found_existing) key.key_ptr.* = try self.cache.strings.allocator().dupe(u8, bytes);
        return key.key_ptr.*;
    }
};

// Tiny uncompressed wire fixture. The daemon's tests cover compression,
// seekable on-disk archives, and ordering across all three storage tiers.
fn example(a: Allocator, n: usize) !rpc.CallResult {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    try buf.appendNTimes(a, 0, karc.header_size);
    var index: std.ArrayList(karc.FrameIndexEntry) = .empty;
    defer index.deinit(a);
    var i: usize = 0;
    while (i < n) {
        const offset = buf.items.len;
        const first = i;
        for (0..@min(256, n - i)) |_| {
            i += 1;
            try buf.print(a, "{{\"Seq\":{d},\"ID\":\"e{d}\",\"Kind\":\"input\",\"Text\":\"historical\\nmessage\"}}\n", .{ 2 * i, i });
        }
        const raw = buf.items[offset..];
        try index.append(a, .{
            .offset = offset,
            .comp_len = @intCast(raw.len),
            .raw_len = @intCast(raw.len),
            .codec = karc.codec_raw,
            .min_seq = @intCast(2 * first + 2),
            .max_seq = @intCast(i * 2),
            .count = @intCast(i - first),
            .crc32 = karc.archiveCrc(raw),
        });
    }
    const offset = buf.items.len;
    const json = try std.json.Stringify.valueAlloc(a, index.items, .{});
    defer a.free(json);
    try buf.appendSlice(a, json);
    @memcpy(buf.items[0..4], &karc.magic);
    std.mem.writeInt(u16, buf.items[4..6], karc.version, .little);
    std.mem.writeInt(u32, buf.items[8..12], @intCast(index.items.len), .little);
    std.mem.writeInt(u64, buf.items[16..24], offset, .little);
    std.mem.writeInt(u32, buf.items[24..28], @intCast(json.len), .little);
    std.mem.writeInt(u32, buf.items[28..32], karc.archiveCrc(json), .little);
    return rpc.framing.fromV2(a, .raw_bytes, false, buf.items, null);
}

test "whole history decodes a normal conversation eagerly without changing the live snapshot" {
    const t = std.testing;
    const a = t.allocator;
    const Store = @import("store.zig").AppStore;
    var store = try Store.init(a, "");
    defer store.deinit();
    try store.select("p", "t");
    try store.applySnapshot(try p.parse(p.Snapshot, a,
        \\{"CutoffSeq":10,"HasOlder":true,"Timeline":[{"ID":"tail","Seq":2001,"Text":"live"}]}
    ), "t");
    const cache = try Cache.open(a, try example(a, 1000), 2001, .{});
    defer cache.release();
    try t.expectEqual(1000, cache.count);
    store.pending_whole = 8;
    store.history_requested = true;
    const queue = try @import("worker.zig").AsyncWorker.createRpcOnly(a, .{ .io = t.io, .data_dir = "" }, null, null);
    defer queue.destroy();
    store.loading_older = true;
    store.requestHistory(queue);
    store.requestHistory(queue);
    try t.expect(store.loading_older and store.pending_whole == 8);
    var result = @import("worker.zig").Completion{
        .allocator = a,
        .ticket = 7,
        .method = "history",
        .selection_read = true,
        .whole_before = 2001,
        .outcome = .{ .history_loaded = cache },
    };
    try store.consumeCompletion(&result);
    try t.expect(store.history_cache == null and store.pending_whole == 8);
    result.ticket = 8;
    try store.consumeCompletion(&result);
    try t.expect(!store.loading_older and store.pending_whole == null);
    var view: Store = undefined;
    const chat = try store.historyView(&view);
    try t.expect(chat.timeline.len == 1001 and !chat.has_older);
    try t.expectEqualStrings("e1", chat.timeline[0].ID);
    try t.expectEqualStrings("e1000", chat.timeline[999].ID);
    try t.expectEqualStrings("tail", chat.timeline[1000].ID);
    try t.expectEqual(1, store.snapshot.?.value.Timeline.?.len);
    const first = chat.timeline.ptr;
    try store.applySnapshot(try p.parse(p.Snapshot, a,
        \\{"CutoffSeq":11,"TimelineDelta":true,"Timeline":[{"ID":"tail","Seq":2001,"Text":"updated"},{"ID":"next","Seq":2002,"Kind":"tool"}]}
    ), "t");
    const updated = try store.historyView(&view);
    try t.expectEqual(1002, updated.timeline.len);
    try t.expect(updated.timeline.ptr == first);
    try t.expectEqualStrings("updated", updated.timeline[1000].Text);
    try t.expectEqualStrings("next", updated.timeline[1001].ID);
    try t.expectEqual(2, store.snapshot.?.value.Timeline.?.len);
    try t.expectEqual(2, store.timeline_index.count());
    // Restarting the same backend keeps the displayed prefix in place
    // through the offline interval and ignores old tickets on reconnect.
    store.connected = true;
    var disconnect = @import("worker.zig").Completion{
        .allocator = a,
        .method = "connection",
        .outcome = .{ .connection = error.ConnectionResetByPeer },
    };
    try store.consumeCompletion(&disconnect);
    try t.expect(!store.connected and !store.history_requested and store.history_cache == cache);
    try t.expectEqual(1002, (try store.historyView(&view)).timeline.len);
    const reloaded = try Cache.open(a, try example(a, 1000), 2001, .{});
    defer reloaded.release();
    disconnect.outcome = .{ .connection = null };
    try store.consumeCompletion(&disconnect);
    store.history_requested = true;
    store.pending_whole = 9;
    result.outcome = .{ .history_loaded = reloaded };
    try store.consumeCompletion(&result);
    try t.expect(store.pending_whole == 9);
    result.ticket = 9;
    try store.consumeCompletion(&result);
    try t.expect(store.history_cache == cache and store.pending_whole == null);
    const different = try Cache.open(a, try example(a, 999), 2001, .{});
    defer different.release();
    result.outcome = .{ .history_loaded = different };
    result.ticket = 10;
    store.pending_whole = 10;
    try store.consumeCompletion(&result);
    try t.expect(store.history_cache == different);
    try t.expectEqual(1001, (try store.historyView(&view)).timeline.len);
    try store.select("p", "other");
    try store.consumeCompletion(&result);
    try t.expect(store.history_cache == null);
}

test "4096 sparse messages are all available in one list without another allocation on scroll" {
    const t = std.testing;
    const a = t.allocator;
    const cache = try Cache.open(a, try example(a, 4096), 8200, .{});
    defer cache.release();
    try t.expectEqual(4096, cache.count);
    const live = [_]p.Entry{.{ .Seq = 8200, .Text = "tail" }};
    const first = try cache.withLive(&live);
    try t.expectEqual(4097, first.len);
    for (first[0..4096], 1..) |entry, i| {
        try t.expectEqual(@as(i64, @intCast(i * 2)), entry.Seq);
        try t.expectEqualStrings("historical\nmessage", entry.Text);
    }
    try t.expectEqualStrings("tail", first[4096].Text);
    try t.expectEqual(first.ptr, (try cache.withLive(&live)).ptr);
    try t.expectError(error.InvalidHistoryOrder, Cache.open(a, try example(a, 200), 400, .{}));
    try t.expectError(error.HistoryUnavailable, Cache.open(a, try rpc.framing.fromV2(a, .json, false, "{}", null), 100, .{}));
}

test "over-budget compact transport resolves sparse history once, rejects stalled reads and cancels superseded work" {
    const t = std.testing;
    const a = t.allocator;
    const Source = struct {
        reads: usize = 0,
        fail: bool = false,
        pub fn read(self: *@This(), before: i64) !std.json.Parsed(p.History) {
            self.reads += 1;
            if (self.fail) return p.parse(p.History, t.allocator,
                \\{"Entries":[{"Seq":42}],"HasOlder":true}
            );
            return switch (before) {
                1001 => p.parse(p.History, t.allocator,
                    \\{"Entries":[{"Seq":401,"Text":"answer"},{"Seq":1000,"Kind":"tool","OutputTail":"last\nline"}],"HasOlder":true}
                ),
                401 => p.parse(p.History, t.allocator,
                    \\{"Entries":[{"Seq":1,"Text":"start"},{"Seq":20,"Attachments":[{"name":"photo"}]}],"HasOlder":false}
                ),
                else => error.UnexpectedCursor,
            };
        }
    };
    var src = Source{};
    const cache = try Cache.collect(a, 1001, &src, .{});
    defer cache.release();
    const joined = try cache.withLive(&.{.{ .Seq = 1001 }});
    try t.expectEqual(5, joined.len);
    for (joined, [_]i64{ 1, 20, 401, 1000, 1001 }) |e, seq| try t.expectEqual(seq, e.Seq);
    try t.expectEqualStrings("last\nline", joined[3].OutputTail);
    try t.expectEqualStrings("photo", joined[1].Attachments.?[0].name);
    try t.expectEqual(2, src.reads);
    src.fail = true;
    try t.expectError(error.InvalidHistoryOrder, Cache.collect(a, 1001, &src, .{}));
    var ticket: std.atomic.Value(u64) = .init(2);
    const selection = Selection{ .latest = &ticket, .ticket = 1 };
    try t.expectError(error.Superseded, Cache.collect(a, 1001, &src, selection));
    try t.expectError(error.Superseded, Cache.open(a, try example(a, 500), 1001, selection));
}
