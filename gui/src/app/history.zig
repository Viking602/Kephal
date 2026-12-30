//! Publish the selected conversation as a complete chronological prefix
//! followed by the live tail. A folded tool's original output has its own
//! short-lived allocation, independent of history and scroll position.
const std = @import("std");
const karc = @import("shared").karc;
const timeline_json = @import("shared").timeline_json;
const p = @import("protocol.zig");
const rpc = @import("ipc_client.zig");
const Allocator = std.mem.Allocator;
const Index = std.json.Parsed([]const karc.FrameIndexEntry);

pub const Selection = struct {
    latest: ?*const std.atomic.Value(u64) = null,
    ticket: u64 = 0,

    pub fn check(self: Selection) !void {
        if (self.latest) |latest| if (latest.load(.acquire) != self.ticket) return error.Superseded;
    }
};

/// Only open inspections in the painted list keep a detail. The snapshot
/// and history prefix never own a decoded copy of the full output.
pub const Details = struct {
    pub const Key = struct {
        seq: i64,
        id: []const u8,

        fn matches(key: Key, row: p.Entry) bool {
            return key.seq == row.Seq and std.mem.eql(u8, key.id, row.ID);
        }
        fn equal(key: Key, other: Key) bool {
            return key.seq == other.seq and std.mem.eql(u8, key.id, other.id);
        }
    };
    const Detail = struct {
        key: Key,
        ticket: u64,
        result: ?*Cache = null,
        failed: bool = false,
    };
    pub const View = union(enum) { loading, failed, ready: *Cache };

    items: std.ArrayList(Detail) = .empty,
    pending: ?u64 = null,

    pub fn get(self: *const Details, row: p.Entry) View {
        for (self.items.items) |d| {
            if (!d.key.matches(row)) continue;
            if (d.result) |page| return .{ .ready = page };
            if (d.failed) return .failed;
        }
        return .loading;
    }

    fn remove(self: *Details, a: Allocator, index: usize) void {
        const d = self.items.swapRemove(index);
        if (d.ticket == self.pending) self.pending = null;
        if (d.result) |cache| cache.release();
        a.free(d.key.id);
    }

    pub fn clear(self: *Details, a: Allocator) void {
        while (self.items.items.len > 0) self.remove(a, self.items.items.len - 1);
        self.items.clearAndFree(a);
    }

    pub fn invalidate(self: *Details, a: Allocator, rows: []const p.Entry, delta: bool) bool {
        const prev = self.items.items.len;
        if (prev == 0) return false;
        for (rows) |row| {
            if (!delta and row.DetailDeferred == true) continue;
            for (self.items.items, 0..) |d, i| {
                if (d.key.seq != row.Seq) continue;
                self.remove(a, i);
                break;
            }
        }
        return self.items.items.len != prev;
    }

    /// Keep a single outstanding read so opening a group cannot flood IPC.
    /// A completion wakes the UI and the next visible request can start.
    pub fn sync(self: *Details, a: Allocator, queue: anytype, thread: []const u8, wanted: []const Key) !void {
        const pending = self.pending;
        var i: usize = 0;
        while (i < self.items.items.len) {
            const d = self.items.items[i];
            const keep = for (wanted) |key| {
                if (key.equal(d.key)) break true;
            } else false;
            if (keep) i += 1 else self.remove(a, i);
        }
        if (pending != self.pending) queue.cancelDetail();
        if (self.pending != null or thread.len == 0) return;
        next: for (wanted) |key| {
            if (key.seq <= 0 or key.id.len == 0) continue;
            for (self.items.items) |d| if (d.key.equal(key)) continue :next;
            try self.items.ensureUnusedCapacity(a, 1);
            const id = try a.dupe(u8, key.id);
            errdefer a.free(id);
            const ticket = try queue.loadDetail(thread, key.seq);
            self.items.appendAssumeCapacity(.{ .key = .{ .seq = key.seq, .id = id }, .ticket = ticket });
            self.pending = ticket;
            return;
        }
    }

    pub fn finish(self: *Details, ticket: u64, result: anyerror!*Cache) void {
        if (ticket != self.pending) return;
        self.pending = null;
        for (self.items.items) |*d| {
            if (d.ticket != ticket) continue;
            d.failed = true;
            const cache = result catch return;
            if (cache.count != 1) return;
            const row = cache.rows.items[0];
            if (!d.key.matches(row) or row.DetailDeferred == true or !std.mem.eql(u8, row.Kind, "tool")) return;
            d.result = cache.retain();
            d.failed = false;
            return;
        }
    }
};

pub const Cache = struct {
    allocator: Allocator,
    refs: std.atomic.Value(usize) = .init(1),
    before: i64,
    count: usize = 0,
    index: ?Index = null,
    strings: @import("store.zig").EntryArena,
    rows: std.ArrayList(p.Entry) = .empty,
    edits: Edits = .{},
    original_open: bool = false,
    output_index: usize = 0,

    // Usage and long-running tools can keep changing after scrolling out
    // of the live tail. Own just the latest edit of each such row, including
    // changes received while the initial history RPC is still in flight.
    pub const Edits = struct {
        const Edit = struct { row: p.Entry, arena: std.heap.ArenaAllocator };
        items: std.AutoHashMapUnmanaged(i64, Edit) = .empty,

        pub fn clear(self: *Edits, a: Allocator) void {
            var it = self.items.valueIterator();
            while (it.next()) |edit| edit.arena.deinit();
            self.items.clearAndFree(a);
        }

        pub fn put(self: *Edits, a: Allocator, row: p.Entry) !p.Entry {
            var arena = std.heap.ArenaAllocator.init(a);
            errdefer arena.deinit();
            const owned = try @import("store.zig").copyRow(arena.allocator(), row);
            const slot = try self.items.getOrPut(a, row.Seq);
            if (slot.found_existing) slot.value_ptr.arena.deinit();
            slot.value_ptr.* = .{ .row = owned, .arena = arena };
            return owned;
        }
    };

    /// The prefix is strictly ordered. Never patch a different row after
    /// a deletion or renumbering, even if the sequence still exists.
    fn matchingRow(self: *Cache, row: p.Entry) ?*p.Entry {
        var lo: usize = 0;
        var hi = self.count;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const old = &self.rows.items[mid];
            if (old.Seq == row.Seq) {
                if (row.ID.len == 0 or !std.mem.eql(u8, old.ID, row.ID)) return null;
                return old;
            }
            if (old.Seq < row.Seq) lo = mid + 1 else hi = mid;
        }
        return null;
    }

    pub fn replace(self: *Cache, row: p.Entry) bool {
        const old = self.matchingRow(row) orelse return false;
        old.* = self.edits.put(self.allocator, row) catch return false;
        return true;
    }

    /// Validate the entire batch before publishing any edit. Transfer its
    /// arenas once, so a pending large tool result needs no second copy.
    pub fn applyPending(self: *Cache, pending: *Edits) bool {
        if (pending.items.count() == 0) return true;
        var it = pending.items.valueIterator();
        while (it.next()) |edit| _ = self.matchingRow(edit.row) orelse return false;
        self.edits.items.ensureUnusedCapacity(self.allocator, pending.items.count()) catch return false;
        it = pending.items.valueIterator();
        while (it.next()) |edit| {
            const row = self.matchingRow(edit.row).?;
            const slot = self.edits.items.getOrPutAssumeCapacity(edit.row.Seq);
            if (slot.found_existing) slot.value_ptr.arena.deinit();
            slot.value_ptr.* = edit.*;
            row.* = edit.row;
        }
        pending.items.clearRetainingCapacity();
        return true;
    }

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
        self.edits.clear(self.allocator);
        self.rows.deinit(self.allocator);
        self.strings.deinit();
        self.allocator.destroy(self);
    }

    /// Count owned allocations before retaining a previously viewed prefix.
    /// Edited rows have independent arenas and need fresh reconciliation.
    pub fn park(self: *Cache, budget: usize) ?usize {
        if (self.edits.items.count() != 0) return null;
        const bytes = @sizeOf(Cache) + self.strings.queryCapacity() +
            self.rows.capacity * @sizeOf(p.Entry) +
            (if (self.index) |idx| idx.arena.queryCapacity() else 0);
        if (bytes > budget) return null;
        // The live tail borrows its own arena, which a later snapshot can replace.
        self.rows.shrinkRetainingCapacity(self.count);
        return bytes;
    }

    // Only the UI thread calls this after publication. Reuse the prefix in
    // place and refresh the borrowed tail, whose arena may have moved even
    // when its contents are unchanged. No per-frame copy of old messages.
    pub fn withLive(self: *Cache, live: []const p.Entry) ![]const p.Entry {
        self.rows.shrinkRetainingCapacity(self.count);
        try self.rows.appendSlice(self.allocator, live);
        return self.rows.items;
    }

    // The original view pages the stored UTF-8 fields directly. Each page
    // is a borrowed slice. No line-offset table or second large copy remains.
    pub const OutputPage = struct {
        field: enum { command, text, head, tail },
        bytes: []const u8,
        count: usize,
    };
    const page_bytes = 1536;

    fn pageStart(bytes: []const u8, index: usize) usize {
        var at = index * page_bytes;
        if (at >= bytes.len) return bytes.len;
        if (at == 0) return 0;
        // Prefer a complete line while keeping both neighbours nonempty.
        if (std.mem.lastIndexOfScalar(u8, bytes[at - 160 .. at], '\n')) |nl| return at - 160 + nl + 1;
        while (at > 0 and bytes[at] & 0xc0 == 0x80) at -= 1;
        return at;
    }

    pub fn outputPage(self: *const Cache) ?OutputPage {
        if (self.count != 1) return null;
        const e = self.rows.items[0];
        const shell = @import("shared").shell_preview.title_prefix;
        const command = if (e.Title.len >= 1024 and std.mem.startsWith(u8, e.Title, shell)) e.Title[shell.len..] else "";
        const fields = [_][]const u8{ command, e.Text, e.OutputHead, e.OutputTail };
        var count: usize = 0;
        var page: ?OutputPage = null;
        for (fields, 0..) |bytes, i| {
            const n = (bytes.len + page_bytes - 1) / page_bytes;
            if (self.output_index >= count and self.output_index < count + n) {
                const index = self.output_index - count;
                page = .{ .field = @fromBackingInt(@intCast(i)), .bytes = bytes[pageStart(bytes, index)..pageStart(bytes, index + 1)], .count = 0 };
            }
            count += n;
        }
        if (page) |*p_out| p_out.count = count;
        return page;
    }

    pub fn fromDetail(a: Allocator, before: i64, bytes: []const u8) !*Cache {
        const self = try init(a, before);
        errdefer self.release();
        const detail = try timeline_json.parseLeaky(p.History, self.strings.small.allocator(), bytes, p.parse_options);
        const entries = detail.Entries orelse &.{};
        if (entries.len != 1) return error.InvalidHistoryCount;
        if ((detail.Before orelse before) != before or entries[0].Seq != before - 1 or
            entries[0].Seq <= 0 or entries[0].DetailDeferred == true) return error.InvalidHistoryRange;
        try self.rows.append(a, entries[0]);
        self.count = 1;
        return self;
    }

    pub fn sameContents(self: *const Cache, other: *const Cache) bool {
        // Frame CRCs describe only the original transfer.
        if (self.edits.items.count() != 0 or other.edits.items.count() != 0) return false;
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

    // The compressed reply and decompression buffers die before publication.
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
        const arena = self.strings.small.allocator();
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
                const row = try timeline_json.parseRecordLeaky(p.Entry, arena, line, p.parse_options, &builder);
                if (row.Seq <= last or row.Seq > f.max_seq or
                    (self.rows.items.len == start and row.Seq != f.min_seq)) return error.InvalidHistoryOrder;
                last = row.Seq;
                self.rows.appendAssumeCapacity(row);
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
            try selection.check();
            if (page.value.Before) |end| if (end != cursor) return error.InvalidHistoryRange;
            const rows = page.value.Entries orelse &.{};
            if (rows.len == 0 and page.value.HasOlder) return error.InvalidHistoryCount;
            var i = rows.len;
            while (i > 0) {
                i -= 1;
                const row = rows[i];
                // A migrated timeline may start at zero. It can only be
                // the oldest entry and can never be a continuation cursor.
                if (row.Seq < 0 or row.Seq >= cursor or (row.Seq == 0 and page.value.HasOlder))
                    return error.InvalidHistoryOrder;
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

// Decode into the final arena and share repeated metadata and tool output.
// The deduplication table is temporary and never used by the UI thread.
const Builder = struct {
    cache: *Cache,
    strings: std.StringHashMapUnmanaged(void) = .empty,

    fn deinit(self: *Builder) void {
        self.strings.deinit(self.cache.allocator);
    }

    fn share(comptime name: []const u8, len: usize) bool {
        return !std.mem.eql(u8, name, "ID") and
            (len >= 256 or (!std.mem.eql(u8, name, "Text") and !std.mem.eql(u8, name, "Title")));
    }

    fn storePlain(self: *Builder, comptime name: []const u8, text: []const u8) ![]const u8 {
        if (text.len == 0) return "";
        if (!share(name, text.len)) return self.cache.strings.dupe(text);
        return self.intern(text);
    }

    /// Unescape once into a final allocation. If interning finds a prior
    /// instance, the new allocation is still the last one in its arena.
    pub fn storeString(self: *Builder, comptime name: []const u8, token: timeline_json.String) Allocator.Error![]const u8 {
        if (token.len == token.bytes.len) return self.storePlain(name, token.bytes);
        const arena = &self.cache.strings;
        const large = token.len >= @import("store.zig").EntryArena.large_threshold;
        const a = if (large) arena.small.child_allocator else arena.small.allocator();
        const decoded = try token.decode(a);
        errdefer a.free(decoded);
        if (share(name, decoded.len)) {
            const slot = try self.strings.getOrPut(self.cache.allocator, decoded);
            if (slot.found_existing) {
                a.free(decoded);
                return slot.key_ptr.*;
            }
        }
        if (large) arena.takeLarge(decoded) catch |err| {
            if (share(name, decoded.len)) _ = self.strings.remove(decoded);
            return err;
        };
        return decoded;
    }

    // Legacy paged replies are owned by the reader until the next read.
    fn own(self: *Builder, row: p.Entry) !p.Entry {
        const a = self.cache.strings.small.allocator();
        var dst: p.Entry = undefined;
        inline for (@typeInfo(p.Entry).@"struct".field_names) |name| {
            const value = @field(row, name);
            if (comptime @TypeOf(value) == []const u8) {
                @field(dst, name) = try self.storePlain(name, value);
            } else {
                @field(dst, name) = try @import("store.zig").copyRow(a, value);
            }
        }
        return dst;
    }

    fn intern(self: *Builder, bytes: []const u8) ![]const u8 {
        const key = try self.strings.getOrPut(self.cache.allocator, bytes);
        if (!key.found_existing) key.key_ptr.* = try self.cache.strings.dupe(bytes);
        return key.key_ptr.*;
    }
};

test "history owns nested fields and interns escaped large outputs across frame lifetimes" {
    const t = std.testing;
    const payload: [64 << 10]u8 = @splat('x');
    const raw = "{\"ID\":\"e\\u0031\",\"Seq\":1,\"Text\":\"" ++ payload ++
        "\\n\",\"Title\":\"\\u4e2d\",\"Attachments\":[{\"name\":\"retained\"}]," ++
        "\"AskReply\":{\"Choices\":[\"one\",\"two\"]}}";
    const Case = struct {
        fn run(a: Allocator) !void {
            const cache = try Cache.init(a, 3);
            defer cache.release();
            var builder: Builder = .{ .cache = cache };
            defer builder.deinit();
            const input = try a.dupe(u8, raw);
            defer a.free(input);
            const arena = cache.strings.small.allocator();
            const row = try timeline_json.parseRecordLeaky(p.Entry, arena, input, p.parse_options, &builder);
            const other = try timeline_json.parseRecordLeaky(p.Entry, arena, input, p.parse_options, &builder);
            @memset(input, '!');
            try t.expectEqualStrings("e1", row.ID);
            try t.expectEqualStrings("中", row.Title);
            try t.expectEqualStrings("retained", row.Attachments.?[0].name);
            try t.expectEqualStrings("two", row.AskReply.?.Choices[1]);
            try t.expectEqualStrings(payload ++ "\n", row.Text);
            try t.expectEqual(row.Text.ptr, other.Text.ptr);
            try t.expectEqual(payload.len + 1, cache.strings.large_bytes);
        }
    };
    try t.checkAllAllocationFailures(t.allocator, Case.run, .{});
}

test "all original output pages concatenate without duplicate or broken Unicode bytes" {
    const t = std.testing;
    const a = t.allocator;
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(a);
    for (0..2400) |i| {
        try payload.appendSlice(a, "文🚀");
        if (i > 920 and i % 17 == 0) try payload.append(a, '\n');
    }
    const raw = try std.json.Stringify.valueAlloc(a, .{ .Entries = .{.{
        .Seq = 1,
        .Text = payload.items,
        .OutputHead = "header\n",
        .OutputTail = "end",
    }} }, .{});
    defer a.free(raw);
    const cache = try Cache.fromDetail(a, 2, raw);
    defer cache.release();
    var actual: std.ArrayList(u8) = .empty;
    defer actual.deinit(a);
    const total = cache.outputPage().?.count;
    while (cache.outputPage()) |page| : (cache.output_index += 1) {
        try t.expect(page.bytes.len != 0 and std.unicode.utf8ValidateSlice(page.bytes));
        try t.expect(page.bytes.len <= Cache.page_bytes + 160 and page.count == total);
        try actual.appendSlice(a, page.bytes);
    }
    try t.expectEqual(total, cache.output_index);
    try payload.appendSlice(a, "header\nend");
    try t.expectEqualStrings(payload.items, actual.items);
}

test "detail arenas live only while open and late replies cannot revive a collapsed or replaced tool" {
    const t = std.testing;
    const a = t.allocator;
    const Queue = struct {
        next: u64 = 1,
        canceled: usize = 0,
        fn loadDetail(q: *@This(), thread: []const u8, seq: i64) !u64 {
            try t.expectEqualStrings("t", thread);
            try t.expectEqual(40, seq);
            defer q.next += 1;
            return q.next;
        }
        fn cancelDetail(q: *@This()) void {
            q.canceled += 1;
        }
    };
    var q = Queue{};
    var details: Details = .{};
    defer details.clear(a);
    const wanted = [_]Details.Key{.{ .seq = 40, .id = "tool" }};
    const row = p.Entry{ .Seq = 40, .ID = "tool", .Kind = "tool", .DetailDeferred = true };
    const page = try Cache.fromDetail(a, 41,
        \\{"Entries":[{"Seq":40,"ID":"tool","Kind":"tool","Text":"full output"}]}
    );
    defer page.release();
    try details.sync(a, &q, "t", &wanted);
    try details.sync(a, &q, "t", &wanted);
    try t.expect(q.next == 2 and details.pending == 1);
    try details.sync(a, &q, "t", &.{});
    try t.expect(q.canceled == 1 and details.pending == null);
    details.finish(1, page);
    try t.expectEqual(1, page.refs.load(.acquire));
    try details.sync(a, &q, "t", &wanted);
    details.finish(1, page);
    try t.expect(details.get(row) == .loading);
    details.finish(2, page);
    try t.expectEqualStrings("full output", details.get(row).ready.rows.items[0].Text);
    try t.expectEqual(2, page.refs.load(.acquire));
    try details.sync(a, &q, "t", &.{});
    try t.expectEqual(1, page.refs.load(.acquire));
    try details.sync(a, &q, "t", &wanted);
    details.finish(3, page);
    try t.expect(details.invalidate(a, &.{row}, true));
    try t.expectEqual(1, page.refs.load(.acquire));
    try details.sync(a, &q, "t", &.{.{ .seq = 40, .id = "replacement" }});
    details.finish(4, page);
    try t.expectEqual(1, page.refs.load(.acquire));
    try t.expect(details.get(.{ .Seq = 40, .ID = "replacement" }) == .failed);
    details.clear(a);
    try t.expect(details.items.capacity == 0 and details.pending == null);
}

test "a detail is always the one requested original row" {
    const t = std.testing;
    try t.expectError(error.InvalidHistoryCount, Cache.fromDetail(t.allocator, 81, "{\"Entries\":[]}"));
    try t.expectError(error.InvalidHistoryCount, Cache.fromDetail(t.allocator, 81, "{\"Entries\":[{\"Seq\":79},{\"Seq\":80}]}"));
    try t.expectError(error.InvalidHistoryRange, Cache.fromDetail(t.allocator, 81, "{\"Entries\":[{\"Seq\":79}]}"));
    try t.expectError(error.InvalidHistoryRange, Cache.fromDetail(t.allocator, 81, "{\"Entries\":[{\"Seq\":80,\"DetailDeferred\":true}]}"));
}

test "selection requests all older turns exactly once without scroll or navigation" {
    const a = std.testing.allocator;
    const Store = @import("store.zig").AppStore;
    var store = try Store.init(a, "");
    defer store.deinit();
    try store.select("p", "t");
    try store.applySnapshot(try p.parse(p.Snapshot, a,
        \\{"CutoffSeq":1,"HasOlder":true,"Timeline":[{"ID":"live","Seq":100}]}
    ), "t");
    store.connected = true;
    store.refresh_snapshot = false;
    store.refresh_nav_markers = false;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(dir);
    const queue = try @import("worker.zig").AsyncWorker.createRpcOnly(a, .{ .io = std.testing.io, .data_dir = dir }, null, null);
    defer queue.destroy();
    const original = queue.next_ticket;
    for (0..32) |_| try store.submitPendingSelections(queue);
    try std.testing.expect(store.loading_older and store.history_requested);
    try std.testing.expectEqual(original, store.pending_history.?);
    try std.testing.expectEqual(original + 1, queue.next_ticket);
    try std.testing.expectEqual(original, queue.history_ticket.load(.acquire));
    try std.testing.expect(queue.history_thread != null and queue.detail_thread == null);
    const detail = try queue.loadDetail("t", 100);
    try std.testing.expect(queue.detail_thread != null);
    try std.testing.expectEqual(detail, queue.detail_ticket.load(.acquire));
    try std.testing.expectEqual(original, queue.history_ticket.load(.acquire));
    queue.cancelHistory();
    try std.testing.expectEqual(0, queue.detail_ticket.load(.acquire));
    try std.testing.expectEqual(0, queue.history_ticket.load(.acquire));
}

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
    store.pending_history = 8;
    store.history_requested = true;
    const queue = try @import("worker.zig").AsyncWorker.createRpcOnly(a, .{ .io = t.io, .data_dir = "" }, null, null);
    defer queue.destroy();
    store.loading_older = true;
    store.requestHistory(queue);
    store.requestHistory(queue);
    try t.expect(store.loading_older and store.pending_history == 8);
    var result = @import("worker.zig").Completion{
        .allocator = a,
        .ticket = 7,
        .method = "history",
        .selection_read = true,
        .history_floor = 2001,
        .outcome = .{ .history_loaded = cache },
    };
    try store.consumeCompletion(&result);
    try t.expect(store.history_cache == null and store.pending_history == 8);
    result.ticket = 8;
    try store.consumeCompletion(&result);
    try t.expect(!store.loading_older and store.pending_history == null);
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
    store.pending_history = 9;
    result.outcome = .{ .history_loaded = reloaded };
    try store.consumeCompletion(&result);
    try t.expect(store.pending_history == 9);
    result.ticket = 9;
    try store.consumeCompletion(&result);
    try t.expect(store.history_cache == cache and store.pending_history == null);
    const different = try Cache.open(a, try example(a, 999), 2001, .{});
    defer different.release();
    result.outcome = .{ .history_loaded = different };
    result.ticket = 10;
    store.pending_history = 10;
    try store.consumeCompletion(&result);
    try t.expect(store.history_cache == different);
    try t.expectEqual(1001, (try store.historyView(&view)).timeline.len);
    try store.select("p", "other");
    try store.consumeCompletion(&result);
    try t.expect(store.history_cache == null);
}

test "pending edits validate the whole prefix before transferring owned results" {
    const t = std.testing;
    const a = t.allocator;
    const cache = try Cache.open(a, try example(a, 3), 7, .{});
    defer cache.release();
    var pending: Cache.Edits = .{};
    defer pending.clear(a);
    const before = try cache.withLive(&.{});
    const original = before[0].Text;
    const large: [65536]u8 = @splat('x');
    const updated = try pending.put(a, .{ .Seq = 2, .ID = "e1", .Text = &large });
    _ = try pending.put(a, .{ .Seq = 4, .ID = "reused", .Text = "wrong" });
    try t.expect(!cache.applyPending(&pending));
    try t.expectEqualStrings(original, (try cache.withLive(&.{}))[0].Text);
    _ = try pending.put(a, .{ .Seq = 4, .ID = "e2", .Text = "correct" });
    try t.expect(cache.applyPending(&pending));
    pending.clear(a);
    const after = try cache.withLive(&.{});
    try t.expect(after[0].Text.ptr == updated.Text.ptr);
    try t.expectEqualStrings(&large, after[0].Text);
    try t.expectEqualStrings("correct", after[1].Text);
}

test "old usage edits during and after a history read do not reload the conversation" {
    const t = std.testing;
    const a = t.allocator;
    const Store = @import("store.zig").AppStore;
    var store = try Store.init(a, "");
    defer store.deinit();
    try store.select("p", "t");
    try store.applySnapshot(try p.parse(p.Snapshot, a,
        \\{"CutoffSeq":1,"HasOlder":true,"Timeline":[{"ID":"tail","Seq":2001}]}
    ), "t");
    store.pending_history = 7;
    store.history_requested = true;
    const cache = try Cache.open(a, try example(a, 1000), 2001, .{});
    defer cache.release();
    const unedited = try Cache.open(a, try example(a, 1000), 2001, .{});
    defer unedited.release();
    try t.expect(cache.sameContents(unedited));
    var result = @import("worker.zig").Completion{
        .allocator = a,
        .ticket = 7,
        .method = "history",
        .history_floor = 2001,
        .outcome = .{ .history_loaded = cache },
    };
    for (2..102) |i| {
        var buf: [256]u8 = undefined;
        const json = try std.fmt.bufPrint(&buf,
            \\[{{"ID":"e500","Seq":1000,"Kind":"usage","Text":"usage-{d}"}}]
        , .{i});
        try store.applySnapshotV2(.{ .timeline_delta = true, .cutoff_seq = @intCast(i), .timeline = try p.parse(?[]const p.Entry, a, json) }, "t");
        if (i <= 50) {
            try t.expect(store.pending_history == 7);
            if (i == 50) {
                try store.consumeCompletion(&result);
                try t.expectEqualStrings("usage-50", cache.rows.items[499].Text);
            }
        } else {
            try t.expect(store.history_cache == cache and store.history_requested and store.pending_history == null);
        }
    }
    try t.expect(!cache.sameContents(unedited));
    var view: Store = undefined;
    const chat = try store.historyView(&view);
    try t.expectEqual(1001, chat.timeline.len);
    try t.expectEqualStrings("usage-101", chat.timeline[499].Text);
    try t.expectEqualStrings("tail", chat.timeline[1000].ID);
    // A reused sequence with a new identity still requires a fresh prefix.
    try store.applySnapshot(try p.parse(p.Snapshot, a,
        \\{"CutoffSeq":102,"TimelineDelta":true,"Timeline":[{"ID":"new","Seq":1000}]}
    ), "t");
    try t.expect(store.history_cache == null and !store.history_requested);
    store.pending_history = 8;
    store.history_requested = true;
    try store.applySnapshot(try p.parse(p.Snapshot, a,
        \\{"CutoffSeq":103,"TimelineDelta":true,"Timeline":[{"ID":"new","Seq":1000}]}
    ), "t");
    try store.select("p", "other");
    result.ticket = 8;
    try store.consumeCompletion(&result);
    try t.expect(store.history_cache == null and store.pending_history == null);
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

test "the original of a deferred shell title includes the complete command and its output" {
    const t = std.testing;
    const a = t.allocator;
    const filler: [4100]u8 = @splat('x');
    const script = "echo " ++ filler ++ "\u{4e2d}\necho done";
    const raw = try std.json.Stringify.valueAlloc(a, .{ .Entries = .{.{
        .Seq = 1,
        .Kind = "tool",
        .Title = "Shell \u{b7} " ++ script,
        .Text = "output",
    }} }, .{});
    defer a.free(raw);
    const detail = try Cache.fromDetail(a, 2, raw);
    defer detail.release();
    var command: std.ArrayList(u8) = .empty;
    defer command.deinit(a);
    while (detail.outputPage()) |page| : (detail.output_index += 1) {
        if (page.field == .text) break;
        try t.expect(page.field == .command);
        try t.expect(std.unicode.utf8ValidateSlice(page.bytes));
        try command.appendSlice(a, page.bytes);
    }
    try t.expectEqualStrings(script, command.items);
    try t.expectEqualStrings("output", detail.outputPage().?.bytes);
}

test "returning to an idle thread reuses its matching prefix and only its own live tail" {
    const t = std.testing;
    const a = t.allocator;
    const Store = @import("store.zig").AppStore;
    var store = try Store.init(a, "");
    defer store.deinit();
    store.connected = true;
    const snap =
        \\{"Threads":[{"ID":"t","ProjectID":"p","LastActiveAt":"1"}],"CutoffSeq":8,"HasOlder":true,"Timeline":[{"ID":"end","Seq":2001}]}
    ;
    try store.select("p", "t");
    try store.applySnapshot(try p.parse(p.Snapshot, a, snap), "t");
    const cache = try Cache.open(a, try example(a, 1000), 2001, .{});
    defer cache.release();
    store.history_cache = cache.retain();
    store.history_requested = true;
    var view: Store = undefined;
    try t.expectEqual(1001, (try store.historyView(&view)).timeline.len);
    try t.expect(cache.park(1) == null);
    const queue = try @import("worker.zig").AsyncWorker.createRpcOnly(a, .{ .io = t.io, .data_dir = "" }, null, null);
    defer queue.destroy();
    const ticket = queue.next_ticket;
    for (0..5) |i| {
        try store.select("p", "other");
        try t.expect(store.history_cache == null and store.timeline.len == 0 and cache.rows.items.len == cache.count);
        try store.select("p", "t");
        try t.expect(store.history_cache == cache and store.history_requested and store.pending_history == null);
        const chat = try store.historyView(&view);
        try t.expectEqualStrings("e1", chat.timeline[0].ID);
        try t.expectEqualStrings("end", chat.timeline[1000].ID);
        if (i == 1) try store.applySnapshot(try p.parse(p.Snapshot, a, snap), "t");
        if (i == 2) try store.applySnapshotV2(.{
            .cutoff_seq = 8,
            .has_older = true,
            .timeline = try p.parse(?[]const p.Entry, a, "[{\"ID\":\"end\",\"Seq\":2001}]"),
        }, "t");
        store.requestHistory(queue);
        try t.expectEqual(ticket, queue.next_ticket);
    }
    store.applyEvent(.{ .seq = 9, .kind = "EntryUpdated", .thread_id = "t" });
    try t.expect(store.history_cache == null and !store.history_requested);
}

test "an invalidated, edited or unconfirmed prefix cannot be restored across threads" {
    const t = std.testing;
    const a = t.allocator;
    for (0..7) |case| {
        const Store = @import("store.zig").AppStore;
        var store = try Store.init(a, "");
        defer store.deinit();
        store.connected = true;
        try store.select("p", "t");
        try store.applySnapshot(try p.parse(p.Snapshot, a,
            \\{"Threads":[{"ID":"t","ProjectID":"p","LastActiveAt":"1"}],"CutoffSeq":8,"HasOlder":true,"Timeline":[{"ID":"end","Seq":7}]}
        ), "t");
        store.event_cursor = 8;
        store.history_requested = true;
        store.history_cache = try Cache.open(a, try example(a, 3), 7, .{});
        if (case == 0) try t.expect(store.history_cache.?.replace(.{ .ID = "e1", .Seq = 2, .Text = "changed" }));
        if (case == 1) store.pending_history = 4;
        try store.select("p", "other");
        if (case == 2) store.applyEvent(.{ .seq = 9, .kind = "EntryUpdated", .thread_id = "t" });
        if (case == 3) store.applyEvent(.{ .seq = 11, .kind = "EntryUpdated", .thread_id = "other" });
        if (case == 4) try store.dropThread("t");
        try store.select("p", "t");
        if (case == 5) try store.applySnapshot(try p.parse(p.Snapshot, a,
            \\{"Threads":[{"ID":"t","ProjectID":"p","LastActiveAt":"2"}],"CutoffSeq":9,"HasOlder":true,"Timeline":[{"ID":"end","Seq":7}]}
        ), "t");
        if (case == 6) try store.applySnapshotV2(.{
            .cutoff_seq = 9,
            .has_older = true,
            .timeline = try p.parse(?[]const p.Entry, a, "[{\"ID\":\"changed\",\"Seq\":7}]"),
        }, "t");
        try t.expect(store.history_cache == null and !store.history_requested);
    }
}
