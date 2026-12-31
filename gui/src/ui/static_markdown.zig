//! Read-only Markdown for small desktop panels. Kit parses, resolves links
//! and styles nested content. Keep only the bytes and runs used by the
//! immediate-mode text renderer. No parser trees survive a frame.
const std = @import("std");
const kit = @import("zui_kit");
const md = kit.markdown;
const gfm = @import("rich").markdown;
const Allocator = std.mem.Allocator;
const Str = []const u8;

pub const Run = struct {
    end: usize,
    link: ?u32 = null,
    strong: bool = false,
    italic: bool = false,
    strike: bool = false,
    code: bool = false,
};

pub const Text = struct {
    bytes: Str,
    runs: []const Run = &.{},

    fn copy(a: Allocator, spans: []const kit.rich.Span) !Text {
        var len: usize = 0;
        for (spans) |span| len += span.text.len;
        const bytes = try a.alloc(u8, len);
        const runs = try a.alloc(Run, spans.len);
        var end: usize = 0;
        for (runs, spans) |*run, span| {
            @memcpy(bytes[end..][0..span.text.len], span.text);
            end += span.text.len;
            run.* = .{
                .end = end,
                .link = span.link_id,
                .strong = span.weight >= 600,
                .italic = span.italic,
                .strike = span.strikethrough,
                .code = span.font_families.len != 0,
            };
        }
        return .{ .bytes = bytes, .runs = runs };
    }
};

pub const Row = struct {
    depth: u8,
    quote: enum { none, normal, alert },
    marker: Str = "",
    content: union(enum) {
        text: struct { body: Text, heading: u8 = 0 },
        code: Str,
        cells: struct { items: []const Text, columns: usize, header: bool, last: bool },
        rule,
    },
};

pub const Document = struct {
    storage: std.heap.ArenaAllocator,
    source: Str,
    rows: []const Row,
    links: []const Str,

    pub fn init(a: Allocator, frame: Allocator, source: Str) !Document {
        // Keep temporary tokens local. Large or dense documents spill into
        // the frame arena. Short notes only need one stack page.
        if (source.len <= 128) return @call(.never_inline, parse, .{ a, frame, source, 4096 });
        return @call(.never_inline, parse, .{ a, frame, source, 32 * 1024 });
    }

    fn parse(a: Allocator, frame: Allocator, source: Str, comptime size: usize) !Document {
        var buffer: [size]u8 = undefined;
        var local = std.heap.BufferFirstAllocator.init(&buffer, frame);
        const scratch = local.allocator();
        var storage = std.heap.ArenaAllocator.init(a);
        errdefer storage.deinit();
        // Most notes retain two copies of the prose (source and display)
        // plus a few styles. Batch the tiny allocations in one chunk.
        const arena = storage.allocator();
        const chunk = try arena.alloc(u8, @min(64 * 1024, source.len *| 2 +| 128));
        var retained = std.heap.BufferFirstAllocator.init(chunk, arena);
        const keep = retained.allocator();
        const saved = try keep.dupe(u8, source);
        var builder: Builder = .{ .a = keep, .scratch = scratch, .source = saved };
        if (needsExtensions(source)) {
            var parsed = try gfm.parse(scratch, source);
            defer parsed.deinit();
            try builder.rows.ensureTotalCapacity(scratch, parsed.blocks.len);
            try builder.appendExtended(&parsed);
        } else {
            const parsed = try md.parse(scratch, saved);
            try builder.rows.ensureTotalCapacity(scratch, parsed.blocks.len);
            try builder.append(parsed.blocks, .{ .depth = 0, .quote = .none, .content = undefined });
        }
        const links = try keep.alloc(Str, builder.links.items.len);
        for (links, builder.links.items, 1..) |*url, link, id| {
            std.debug.assert(id == link.id);
            url.* = try builder.retain(link.url);
        }
        // Allocate the final row slice at its exact size.
        const rows = try a.dupe(Row, builder.rows.items);
        return .{ .storage = storage, .source = saved, .rows = rows, .links = links };
    }

    pub fn deinit(doc: *Document) void {
        doc.storage.child_allocator.free(doc.rows);
        doc.storage.deinit();
        doc.* = undefined;
    }

    pub fn linkUrl(doc: *const Document, id: u32) Str {
        return doc.links[id - 1];
    }
};

// Kit 0.1.4 treats GFM autolinks, link definitions and entities as plain
// text. Choose one parser up front so a linked release note stays clickable.
fn needsExtensions(source: Str) bool {
    if (std.mem.startsWith(u8, source, "---\n") or std.mem.startsWith(u8, source, "---\r\n")) return true;
    // Search only for syntax starters. findScalarPos skips ordinary prose
    // and non-ASCII runs in blocks.
    inline for (.{ ']', '&', 'h', 'w' }) |ch| {
        var pos: usize = 0;
        while (std.mem.findScalarPos(u8, source, pos, ch)) |i| {
            pos = i + 1;
            const tail = source[i..];
            switch (ch) {
                ']' => {
                    if (std.mem.startsWith(u8, tail, "]:")) return true;
                    if (std.mem.startsWith(u8, tail, "](")) {
                        const end = std.mem.findScalarPos(u8, source, i + 2, ')') orelse return true;
                        if (std.mem.findAny(u8, source[i + 2 .. end], " \t\n") != null) return true;
                        pos = end + 1;
                    }
                },
                '&' => if (std.mem.findScalar(u8, tail[0..@min(34, tail.len)], ';') != null) return true,
                'h', 'w' => {
                    if (i >= 2 and std.mem.eql(u8, source[i - 2 .. i], "](")) continue;
                    if (ch == 'w' and i > 0 and source[i - 1] == '/') continue;
                    if (std.mem.startsWith(u8, tail, "https://") or std.mem.startsWith(u8, tail, "http://") or std.mem.startsWith(u8, tail, "www.")) return true;
                },
                else => unreachable,
            }
        }
    }
    return false;
}

const Builder = struct {
    a: Allocator,
    scratch: Allocator,
    source: Str,
    rows: std.ArrayList(Row) = .empty,
    links: std.ArrayList(md.LinkTarget) = .empty,

    // Kit borrows the source where possible and allocates transformed text
    // (such as nested list bodies) in the frame. Only the latter needs a copy.
    fn sourceOffset(self: *const Builder, bytes: Str) ?usize {
        const offset = @intFromPtr(bytes.ptr) -% @intFromPtr(self.source.ptr);
        if (offset > self.source.len or bytes.len > self.source.len - offset) return null;
        return offset;
    }

    fn retain(self: *const Builder, bytes: Str) !Str {
        if (self.sourceOffset(bytes) != null) return bytes;
        return self.a.dupe(u8, bytes);
    }

    fn code(self: *const Builder, bytes: Str, closed: bool) !Str {
        // Kit excludes the line ending before a fence. Keep it for the text
        // engine so a block retains its original final line and scroll height.
        if (self.sourceOffset(bytes)) |offset| {
            const end = offset + bytes.len;
            const rest = self.source[end..];
            if (std.mem.startsWith(u8, rest, "\r\n")) return self.source[offset .. end + 2];
            if (std.mem.startsWith(u8, rest, "\n")) return self.source[offset .. end + 1];
            return bytes;
        }
        if (closed and bytes.len > 0) return std.mem.concat(self.a, u8, &.{ bytes, "\n" });
        return self.a.dupe(u8, bytes);
    }

    fn text(self: *Builder, inlines: []const md.Inline) !Text {
        // The host already knows the heading and table header weights.
        // A plain cell needs no intermediate styled text or palette.
        if (inlines.len == 1 and inlines[0] == .text) {
            return .{ .bytes = try self.retain(inlines[0].text) };
        }
        const spans = try md.view.inlinesToSpans(self.scratch, inlines, md.Theme.light, &self.links, 1);
        return Text.copy(self.a, spans);
    }

    fn extendedText(self: *Builder, doc: *const gfm.Document, range: gfm.Range) !Text {
        const src = range.slice(doc.spans);
        if (src.len == 1 and src[0].kind == .text and src[0].url == null and std.meta.eql(src[0].style, gfm.Style{})) {
            return .{ .bytes = try self.a.dupe(u8, doc.text(src[0].text)) };
        }
        const runs = try self.a.alloc(Run, src.len);
        var bytes: std.ArrayList(u8) = .empty;
        for (src, runs) |span, *run| {
            try bytes.appendSlice(self.scratch, switch (span.kind) {
                .hard_break => "\n",
                .soft_break => " ",
                else => doc.text(span.text),
            });
            if (span.url) |url| try self.links.append(self.scratch, .{
                .id = @intCast(self.links.items.len + 1),
                .url = try self.scratch.dupe(u8, doc.text(url)),
            });
            run.* = .{
                .end = bytes.items.len,
                .link = if (span.url != null) @intCast(self.links.items.len) else null,
                .strong = span.style.strong or span.kind == .strong,
                .italic = span.style.emphasis or span.kind == .emphasis,
                .strike = span.style.strikethrough or span.kind == .strikethrough,
                .code = span.kind == .code,
            };
        }
        return .{ .bytes = try self.a.dupe(u8, bytes.items), .runs = runs };
    }

    fn appendExtended(self: *Builder, doc: *const gfm.Document) !void {
        for (doc.blocks) |block| {
            var row = Row{ .depth = 0, .quote = .none, .content = undefined };
            switch (block.kind) {
                .code_block, .frontmatter => {
                    const raw = if (block.kind == .code_block) doc.text(block.raw_code) else block.source.slice(doc.source);
                    row.content = .{ .code = try self.a.dupe(u8, raw) };
                },
                .table => {
                    var cells = block.cells.slice(doc.table_cells);
                    for (0..block.row_count) |i| {
                        var len: usize = 0;
                        while (len < cells.len and cells[len].row == i) len += 1;
                        const items = try self.a.alloc(Text, len);
                        for (items, cells[0..len]) |*item, cell| item.* = try self.extendedText(doc, cell.spans);
                        cells = cells[len..];
                        row.content = .{ .cells = .{
                            .items = items,
                            .columns = block.alignments.len(),
                            .header = i == 0,
                            .last = i + 1 == block.row_count,
                        } };
                        try self.rows.append(self.scratch, row);
                    }
                    continue;
                },
                .thematic_break => row.content = .rule,
                else => {
                    row.content = .{ .text = .{
                        .body = try self.extendedText(doc, block.spans),
                        .heading = if (block.kind == .heading) block.level else 0,
                    } };
                    if (block.kind == .blockquote) row.quote = .normal;
                    if (block.kind == .alert) row.quote = .alert;
                    if (block.kind == .list_item) {
                        row.depth = @intCast(@min(255, 1 +| block.indent_depth));
                        row.marker = switch (block.task) {
                            .checked => "☑",
                            .unchecked => "☐",
                            .none => if (block.ordered) try std.fmt.allocPrint(self.a, "{d}.", .{block.number}) else "•",
                        };
                    }
                },
            }
            try self.rows.append(self.scratch, row);
        }
    }

    fn append(self: *Builder, blocks: []const md.Block, initial: Row) Allocator.Error!void {
        var row = initial;
        for (blocks) |block| {
            switch (block) {
                .heading => |h| row.content = .{ .text = .{ .body = try self.text(h.inlines), .heading = h.level } },
                .paragraph => |inlines| row.content = .{ .text = .{ .body = try self.text(inlines) } },
                .code_block => |cb| row.content = .{ .code = try self.code(cb.code, cb.closed) },
                .rule => row.content = .rule,
                .blockquote => |q| {
                    var child = row;
                    child.quote = if (q.alert == null) .normal else .alert;
                    try self.append(q.blocks, child);
                },
                .list => |list| {
                    for (list.items, list.start..) |item, number| {
                        var child = row;
                        child.depth +|= 1;
                        child.marker = if (item.checked) |done|
                            (if (done) "☑" else "☐")
                        else if (list.ordered)
                            try std.fmt.allocPrint(self.a, "{d}.", .{number})
                        else
                            "•";
                        try self.append(item.blocks, child);
                    }
                },
                .table => |table| {
                    for (0..table.rows.len + 1) |i| {
                        const cells = if (i == 0) table.header else table.rows[i - 1];
                        const items = try self.a.alloc(Text, cells.len);
                        for (items, cells) |*item, cell| item.* = try self.text(cell);
                        row.content = .{ .cells = .{
                            .items = items,
                            .columns = table.header.len,
                            .header = i == 0,
                            .last = i == table.rows.len,
                        } };
                        try self.rows.append(self.scratch, row);
                        row.marker = "";
                    }
                },
            }
            switch (block) {
                .list, .blockquote, .table => {},
                else => try self.rows.append(self.scratch, row),
            }
            row.marker = "";
        }
    }
};

fn checkDocument(a: Allocator) !void {
    const t = std.testing;
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const source = "## Notes\n\n[**链接**](https://example.org) and ~~old~~\n\n" ++
        "- [x] shipped\n- [ ] next\n\n| OS | Status |\n| --- | --- |\n| Linux | OK |\n\n" ++
        "~~~zig\nconst n = 1;\n~~~\n\n> quote\n";
    const transient = try scratch.allocator().dupe(u8, source);
    var doc = try Document.init(a, scratch.allocator(), transient);
    defer doc.deinit();
    _ = scratch.reset(.free_all);
    try t.expectEqualStrings(source, doc.source);
    try t.expectEqual(8, doc.rows.len);
    try t.expectEqual(2, doc.rows[0].content.text.heading);
    const text = doc.rows[1].content.text.body;
    try t.expectEqualStrings("链接 and old", text.bytes);
    try t.expect(text.runs[0].strong and text.runs[text.runs.len - 1].strike);
    try t.expectEqualStrings("链接", text.bytes[0..text.runs[0].end]);
    try t.expectEqualStrings("https://example.org", doc.linkUrl(text.runs[0].link.?));
    try t.expectEqualStrings("☑", doc.rows[2].marker);
    try t.expectEqualStrings("☐", doc.rows[3].marker);
    try t.expect(doc.rows[4].content.cells.header);
    try t.expectEqualStrings("Linux", doc.rows[5].content.cells.items[0].bytes);
    try t.expectEqualStrings("const n = 1;\n", doc.rows[6].content.code);
    try t.expect(doc.rows[7].quote == .normal);
}

test "release notes own display text, links, table cells and code after parsing" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkDocument, .{});
}

test "fenced code keeps original line endings including empty and unfinished blocks" {
    const t = std.testing;
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    var doc = try Document.init(t.allocator, scratch.allocator(), "~~~\r\nline\r\n~~~\r\n\n~~~\n~~~\n\n~~~\nlast");
    defer doc.deinit();
    _ = scratch.reset(.free_all);
    try t.expectEqual(3, doc.rows.len);
    try t.expectEqualStrings("line\r\n", doc.rows[0].content.code);
    try t.expectEqualStrings("", doc.rows[1].content.code);
    try t.expectEqualStrings("last", doc.rows[2].content.code);
}

test "large notes retain transformed text and links when the frame arena is released" {
    const t = std.testing;
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const block = "> Read [**more**](https://example.org) here.\n\n";
    const transient = try scratch.allocator().alloc(u8, block.len * 128);
    for (0..128) |i| @memcpy(transient[i * block.len ..][0..block.len], block);
    var doc = try Document.init(t.allocator, scratch.allocator(), transient);
    defer doc.deinit();
    _ = scratch.reset(.free_all);
    try t.expectEqual(128, doc.rows.len);
    for (doc.rows) |row| {
        const body = row.content.text.body;
        try t.expectEqualStrings("Read more here.", body.bytes);
        try t.expectEqualStrings("https://example.org", doc.linkUrl(body.runs[1].link.?));
    }
}

test "extended release notes preserve link references, autolinks, entities and table cells" {
    const t = std.testing;
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const source = "[Docs][d] &amp; https://example.org/path.\n\n" ++
        "| A | B |\n| --- | --- |\n| [Docs][d] | 2 |\n\n[d]: https://example.org/docs\n";
    try t.expect(needsExtensions(source));
    try t.expect(!needsExtensions("[Docs](https://example.org) and \"quoted\" text"));
    try t.expect(!needsExtensions("[Project](https://www.example.org/)"));
    try t.expect(needsExtensions("Visit www.example.org"));
    try t.expect(needsExtensions("<http://example.org>"));
    try t.expect(needsExtensions("[Docs](https://example.org \"Title\")"));
    var doc = try Document.init(t.allocator, scratch.allocator(), source);
    defer doc.deinit();
    _ = scratch.reset(.free_all);
    const body = doc.rows[0].content.text.body;
    try t.expectEqualStrings("Docs & https://example.org/path.", body.bytes);
    try t.expectEqualStrings("https://example.org/docs", doc.linkUrl(body.runs[0].link.?));
    try t.expectEqualStrings("https://example.org/path", doc.linkUrl(2));
    try t.expectEqualStrings("Docs", doc.rows[2].content.cells.items[0].bytes);
}

test "plain headings, ordered list numbering and formatted links survive stack scratch" {
    const t = std.testing;
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    var doc = try Document.init(t.allocator, scratch.allocator(), "## Fixes\n\n3. Run\n4. [*See* docs](https://example.org)\n");
    defer doc.deinit();
    _ = scratch.reset(.free_all);
    try t.expectEqualStrings("Fixes", doc.rows[0].content.text.body.bytes);
    try t.expectEqualStrings("3.", doc.rows[1].marker);
    try t.expectEqualStrings("4.", doc.rows[2].marker);
    const body = doc.rows[2].content.text.body;
    try t.expectEqualStrings("See docs", body.bytes);
    try t.expect(body.runs[0].italic);
    try t.expectEqualStrings("https://example.org", doc.linkUrl(body.runs[0].link.?));
}
