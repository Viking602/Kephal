//! Read a linked dataset with the daemon's HTTP transport. Never borrow the
//! browser profile, forward cookies, accept headers, or follow redirects.
//! Keep matching lines only and never materialize the complete response.
const std = @import("std");
const Allocator = std.mem.Allocator;
const S = []const u8;
pub const max_bytes = 80 * 1024 * 1024;
const max_line = 512 * 1024;
const output_budget = 11_500;

pub fn supportedUrl(url: S) bool {
    if (url.len > 2048 or @import("shared").origin.httpOrigin(url).len == 0) return false;
    const path = url[0 .. std.mem.indexOfAny(u8, url, "?#") orelse url.len];
    for ([_]S{ ".txt", ".csv", ".tsv", ".json", ".jsonl", ".ndjson" }) |ext| if (std.ascii.endsWithIgnoreCase(path, ext)) return true;
    return false;
}

pub fn supportedMime(mime: S) bool {
    const kind = std.mem.trim(u8, mime[0 .. std.mem.indexOfScalar(u8, mime, ';') orelse mime.len], " \t");
    for ([_]S{ "text/plain", "text/csv", "text/tab-separated-values", "application/json", "application/x-ndjson", "application/jsonl" }) |expected|
        if (std.ascii.eqlIgnoreCase(kind, expected)) return true;
    return false;
}

pub const Row = struct { line: usize, text: S };
pub const Page = struct {
    url: S,
    header: ?S,
    rows: []const Row,
    next_offset: ?usize,
    scanned_lines: usize,
};
pub const Reader = struct {
    a: Allocator,
    query: S,
    offset: usize,
    limit: usize,
    rows: std.ArrayList(Row) = .empty,
    pending: std.ArrayList(u8) = .empty,
    header: ?S = null,
    line: usize = 0,
    bytes: usize = 0,
    cost: usize = 0,
    next_offset: ?usize = null,
    stopped: ?anyerror = null,

    fn onHead(_: *anyopaque, h: @import("shared").HttpClient.Head) !void {
        if (h.status != .ok) return error.DataUnavailable;
        if (!supportedMime(h.content_type orelse "")) return error.UnsupportedText;
        if (h.content_length) |n| if (n > max_bytes) return error.DataLimit;
    }

    fn onChunk(ctx: *anyopaque, chunk: S) bool {
        const self: *Reader = @ptrCast(@alignCast(ctx));
        self.feed(chunk) catch |err| {
            self.stopped = err;
            return false;
        };
        return self.next_offset == null;
    }

    pub fn fetch(self: *Reader, url: S, timeout_ms: u32) !Page {
        if (!supportedUrl(url)) return error.DataLinkRequired;
        const http = @import("../net/http.zig");
        _ = http.fetchStream(self.a, .{
            .url = url,
            .timeout_ms = timeout_ms,
            .idle_timeout_ms = 12_000,
            .follow_redirects = false,
            .headers = &.{.{ .name = "Accept", .value = "text/plain, text/csv, text/tab-separated-values, application/json, application/x-ndjson" }},
        }, .{ .ctx = self, .on_head = onHead, .on_chunk = onChunk }) catch |err| {
            if (self.stopped) |reason| return reason;
            if (self.next_offset != null) return self.finish(url);
            return switch (err) {
                error.UnsupportedText, error.DataLimit => err,
                else => error.DataUnavailable,
            };
        };
        return self.finish(url);
    }

    pub fn feed(self: *Reader, data: S) !void {
        self.bytes += data.len;
        if (self.bytes > max_bytes) return error.DataLimit;
        var pos: usize = 0;
        while (pos < data.len and self.next_offset == null) {
            const end = std.mem.indexOfScalarPos(u8, data, pos, '\n') orelse data.len;
            const part = data[pos..end];
            if (self.pending.items.len + part.len > max_line) return error.DataLimit;
            if (self.pending.items.len > 0 or end == data.len) {
                try self.pending.appendSlice(self.a, part);
                if (end == data.len) return;
                try self.row(self.pending.items);
                self.pending.clearRetainingCapacity();
            } else try self.row(part);
            pos = end + 1;
        }
    }

    fn row(self: *Reader, raw: S) !void {
        const index = self.line;
        self.line += 1;
        const stripped = std.mem.trimEnd(u8, raw, "\r");
        const data = if (index == 0 and std.mem.startsWith(u8, stripped, "\xef\xbb\xbf")) stripped[3..] else stripped;
        if (index == 0 and data.len > 0 and data.len <= 512 and std.unicode.utf8ValidateSlice(data)) self.header = try self.a.dupe(u8, data);
        if (index < self.offset or data.len == 0) return;
        if (self.query.len > 0 and std.ascii.findIgnoreCase(data, self.query) == null) return;
        if (!std.unicode.utf8ValidateSlice(data) or std.mem.indexOfScalar(u8, data, 0) != null) return error.UnsupportedText;
        if (data.len > output_budget) return error.DataLimit;
        var cost: usize = 36;
        for (data) |c| cost += switch (c) {
            '"', '\\' => @as(usize, 2),
            0...31 => @as(usize, 6),
            else => @as(usize, 1),
        };
        if (cost > output_budget) return error.DataLimit;
        if (self.rows.items.len >= self.limit or self.cost + cost > output_budget) {
            self.next_offset = index;
            return;
        }
        self.cost += cost;
        try self.rows.append(self.a, .{ .line = index + 1, .text = try self.a.dupe(u8, data) });
        // Avoid reading the rest of a large file just to test the next match.
        if (self.rows.items.len == self.limit) self.next_offset = index + 1;
    }

    pub fn finish(self: *Reader, url: S) !Page {
        if (self.next_offset == null and self.pending.items.len != 0) try self.row(self.pending.items);
        return .{ .url = url, .rows = self.rows.items, .header = self.header, .scanned_lines = self.line, .next_offset = self.next_offset };
    }
};

test "browser public data reader keeps row boundaries across split UTF8, skips unrelated rows and pages by line" {
    var mem = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer mem.deinit();
    var reader = Reader{ .a = mem.allocator(), .query = "find", .offset = 0, .limit = 2 };
    try reader.feed("\xef\xbb\xbfkey,value\r\nother,1\nFind,\xe7");
    try reader.feed("\x8c\xab\r\nfind,2\nfind,3");
    const item = try reader.finish("");
    try std.testing.expectEqualStrings("key,value", item.header.?);
    try std.testing.expectEqual(@as(usize, 2), item.rows.len);
    try std.testing.expectEqualStrings("Find,猫", item.rows[0].text);
    try std.testing.expectEqual(@as(usize, 4), item.next_offset.?);
    var next = Reader{ .a = mem.allocator(), .query = "find", .offset = item.next_offset.?, .limit = 2 };
    try next.feed("key,value\nother,1\nFind,猫\nfind,2\nfind,3");
    const final = try next.finish("");
    try std.testing.expectEqualStrings("find,3", final.rows[0].text);
    try std.testing.expect(final.next_offset == null);
    try std.testing.expect(supportedUrl("https://data.example/file.CSV?lang=en"));
    try std.testing.expect(!supportedUrl("file:///local.csv"));
    try std.testing.expect(!supportedUrl("https://user@example.com/data.txt"));
    try std.testing.expect(!supportedMime("text/html"));
    try std.testing.expect(supportedMime("Text/Plain; charset=UTF-8"));
}
