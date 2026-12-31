//! Markdown for a virtualized chat timeline. Offsets survive buffer growth.
//! Read the public slices after each feed. A StaticIndex stores only the parsed
//! offsets and generated text, and binds the original bytes for one read.
const std = @import("std");
const unicode = @import("unicode");
const Allocator = std.mem.Allocator;
const List = std.ArrayList;
const source_seed = 0x0b10c451;

const Slice = struct {
    start: usize = 0,
    end: usize = 0,

    pub fn len(r: Slice) usize {
        return r.end - r.start;
    }
    pub fn slice(r: Slice, items: anytype) @TypeOf(items) {
        return items[r.start..r.end];
    }
};

// Store source and array offsets compactly in the retained document. Parser
// arithmetic on transient slices stays usize. Array sizes need their own
// checks: tables may generate cells even for missing columns.
// A single source (IPC frames are limited to 256 MiB) or generated buffer
// that cannot be represented must fail before any offset can wrap.
pub const Range = struct {
    start: u32 = 0,
    end: u32 = 0,

    fn init(start: usize, end: usize) Range {
        return .{ .start = @intCast(start), .end = @intCast(end) };
    }
    fn index(value: usize) Allocator.Error!u32 {
        return std.math.cast(u32, value) orelse error.OutOfMemory;
    }
    fn checked(start: usize, end: usize) Allocator.Error!Range {
        return .{ .start = try index(start), .end = try index(end) };
    }
    pub fn len(r: Range) usize {
        return r.end - r.start;
    }
    pub fn slice(r: Range, items: anytype) @TypeOf(items) {
        return items[r.start..r.end];
    }
};
pub const Text = struct {
    range: Range = .{},
    buffer: enum { source, joined, rendered } = .source,

    fn sub(t: Text, a: usize, z: usize) Text {
        return .{ .range = Range.init(t.range.start + a, t.range.start + z), .buffer = t.buffer };
    }
};
pub const BlockKind = enum { heading, paragraph, code_block, blockquote, alert, list_item, table, thematic_break, frontmatter };
pub const InlineKind = enum { text, strong, emphasis, strikethrough, code, link, image, soft_break, hard_break };
pub const Alert = enum { note, tip, important, warning, caution };
pub const Alignment = enum { unspecified, left, center, right };
pub const Task = enum { none, unchecked, checked };
pub const Style = struct { strong: bool = false, emphasis: bool = false, strikethrough: bool = false };
pub const InlineSpan = struct {
    kind: InlineKind,
    text: Text,
    url: ?Text = null,
    style: Style = .{},
};
pub const TableCell = struct { row: u32, column: u32, header: bool, text: Text, spans: Range };
pub const Field = struct { key: Text, value: Text };
pub const Block = struct {
    kind: BlockKind,
    source: Range,
    spans: Range = .{},
    level: u8 = 0,
    language: Text = .{},
    raw_code: Text = .{},
    closed: bool = true,
    is_mermaid: bool = false,
    alert: ?Alert = null,
    ordered: bool = false,
    number: u32 = 0,
    task: Task = .none,
    indent_depth: u32 = 0,
    indent_columns: u32 = 0,
    parent_item: ?u32 = null,
    cells: Range = .{},
    alignments: Range = .{},
    row_count: u32 = 0,
    fields: Range = .{},
};

const Mark = struct {
    offset: usize = 0,
    blocks: usize = 0,
    spans: usize = 0,
    cells: usize = 0,
    alignments: usize = 0,
    fields: usize = 0,
    joined: usize = 0,
    rendered: usize = 0,
    definitions: usize = 0,
};
const FenceResume = struct { start: usize, scan: usize };
const TableResume = struct { mark: Mark, block: Block };
pub const Document = struct {
    source: []const u8 = "",
    blocks: []const Block = &.{},
    spans: []const InlineSpan = &.{},
    table_cells: []const TableCell = &.{},
    alignments: []const Alignment = &.{},
    fields: []const Field = &.{},
    /// Layout can depend on definitions outside a block. Preserve this key
    /// when a settled index discards the parser's lookup tables.
    reference_signature: u64 = 0,

    allocator: Allocator,
    bytes: List(u8) = .empty,
    source_hash: std.hash.Wyhash = std.hash.Wyhash.init(source_seed),
    block_list: List(Block) = .empty,
    span_list: List(InlineSpan) = .empty,
    cell_list: List(TableCell) = .empty,
    alignment_list: List(Alignment) = .empty,
    field_list: List(Field) = .empty,
    joined: List(u8) = .empty,
    rendered: List(u8) = .empty,
    definitions: List(Definition) = .empty,
    known: List(Definition) = .empty,
    lookup: std.AutoHashMapUnmanaged(u64, usize) = .empty,
    checkpoint: Mark = .{},
    fence_resume: ?FenceResume = null,
    table_resume: ?TableResume = null,
    scratch: Scratch = .{},

    pub fn init(allocator: Allocator) Document {
        return .{ .allocator = allocator };
    }
    const document_lists = .{ "bytes", "block_list", "span_list", "cell_list", "alignment_list", "field_list", "joined", "rendered", "definitions", "known" };

    /// Owned buffer capacities for cache eviction, including parser scratch.
    /// Hash-table estimates include one metadata byte per slot, excluding
    /// allocator bookkeeping and alignment padding.
    pub fn retainedBytes(d: *const Document) usize {
        var total: usize = 0;
        inline for (document_lists) |name| {
            const list = @field(d, name);
            total += list.capacity * @sizeOf(@TypeOf(list.items[0]));
        }
        inline for (.{ "pieces", "stack", "parens" }) |name| {
            const list = @field(d.scratch, name);
            total += list.capacity * @sizeOf(@TypeOf(list.items[0]));
        }
        total += @as(usize, d.lookup.capacity()) * (@sizeOf(u64) + @sizeOf(usize) + 1);
        total += (@as(usize, d.scratch.pairs.capacity()) + d.scratch.ticks.capacity()) * (2 * @sizeOf(usize) + 1);
        return total;
    }
    pub fn deinit(d: *Document) void {
        inline for (document_lists ++ .{"lookup"}) |name|
            @field(d, name).deinit(d.allocator);
        d.scratch.deinit(d.allocator);
        d.* = undefined;
    }
    /// Release temporary inline-parser scratch buffers once a document is settled.
    pub fn releaseScratch(d: *Document) void {
        d.scratch.deinit(d.allocator);
        d.scratch = .{};
        // A settled response shares a byte budget with the live reply.
        // Return unused pages without copying the document or invalidating
        // any published slices. A later append can still grow the arrays.
        inline for (document_lists) |name| {
            const list = &@field(d, name);
            const spare = list.capacity - list.items.len;
            if (list.items.len > 0 and spare * @sizeOf(@TypeOf(list.items[0])) >= 64 << 10 and
                d.allocator.resize(list.allocatedSlice(), list.items.len)) list.capacity = list.items.len;
        }
    }
    pub fn text(d: *const Document, ref: Text) []const u8 {
        return ref.range.slice(switch (ref.buffer) {
            .source => d.source,
            .joined => @as([]const u8, d.joined.items),
            .rendered => @as([]const u8, d.rendered.items),
        });
    }
    fn mark(d: *const Document, offset: usize) Mark {
        return .{ .offset = offset, .blocks = d.block_list.items.len, .spans = d.span_list.items.len, .cells = d.cell_list.items.len, .alignments = d.alignment_list.items.len, .fields = d.field_list.items.len, .joined = d.joined.items.len, .rendered = d.rendered.items.len, .definitions = d.definitions.items.len };
    }
    fn rewind(d: *Document, m: Mark) void {
        d.block_list.shrinkRetainingCapacity(m.blocks);
        d.span_list.shrinkRetainingCapacity(m.spans);
        d.cell_list.shrinkRetainingCapacity(m.cells);
        d.alignment_list.shrinkRetainingCapacity(m.alignments);
        d.field_list.shrinkRetainingCapacity(m.fields);
        d.joined.shrinkRetainingCapacity(m.joined);
        d.rendered.shrinkRetainingCapacity(m.rendered);
        d.definitions.shrinkRetainingCapacity(m.definitions);
    }
    fn publish(d: *Document) void {
        d.blocks = d.block_list.items;
        d.spans = d.span_list.items;
        d.table_cells = d.cell_list.items;
        d.alignments = d.alignment_list.items;
        d.fields = d.field_list.items;
    }

    /// Stable across reparses and chunk boundaries. The layout cache can
    /// outlive the document without keeping its source or allocation alive.
    pub fn sourceSignature(d: *const Document) u64 {
        var hash = d.source_hash;
        return hash.final();
    }

    /// Append an independently sized chunk, including a partial UTF-8 sequence.
    /// Finished blocks retain their indices. If parsing runs out of memory
    /// after accepting the bytes, the valid prefix is published; feed("") retries.
    pub fn feed(d: *Document, chunk: []const u8) Allocator.Error!void {
        if (d.bytes.items.len > std.math.maxInt(u32) or chunk.len > std.math.maxInt(u32) - d.bytes.items.len) return error.OutOfMemory;
        const previous = d.source.len;
        // Opening a large existing reply is a single bulk load. Avoid
        // reserving another half of it as spare capacity. Subsequent live
        // chunks retain the normal amortized growth of ArrayList.
        if (d.bytes.capacity == 0 and chunk.len >= 64 * 1024)
            try d.bytes.ensureTotalCapacityPrecise(d.allocator, chunk.len);
        try d.bytes.appendSlice(d.allocator, chunk);
        d.source = d.bytes.items;
        try d.update(previous);
    }

    fn update(d: *Document, previous: usize) Allocator.Error!void {
        // parseOwned starts with bytes already present and feeds an empty
        // chunk. OOM retries must not count accepted bytes a second time.
        if (d.source.len > previous) d.source_hash.update(d.source[previous..]);
        defer d.publish();
        try d.updateBlocks();
        if (try d.updateDefinitions()) {
            d.checkpoint = .{};
            d.table_resume = null;
            d.fence_resume = null;
            try d.updateBlocks();
        }
    }

    // Definitions can be written after their first use. Reinterpret the
    // prefix only when the set of destinations actually changes.
    fn updateDefinitions(d: *Document) Allocator.Error!bool {
        const defs = d.definitions.items;
        if (defs.len == d.known.items.len) {
            for (defs, d.known.items) |new, old| {
                if (new.label.start != old.label.start or new.label.end != old.label.end or
                    new.url.start != old.url.start or new.url.end != old.url.end) break;
            } else return false;
        }
        try d.known.ensureTotalCapacity(d.allocator, defs.len);
        try d.lookup.ensureTotalCapacity(d.allocator, @intCast(defs.len));
        d.known.clearRetainingCapacity();
        d.known.appendSliceAssumeCapacity(defs);
        d.lookup.clearRetainingCapacity();
        // Earlier definitions take precedence over later ones.
        var signature: u64 = 0;
        var i = defs.len;
        while (i > 0) {
            i -= 1;
            const def = &d.known.items[i];
            const hash = labelHash(def.label.slice(d.source));
            signature = std.hash.Wyhash.hash(signature ^ hash, def.url.slice(d.source));
            def.next = d.lookup.get(hash);
            d.lookup.putAssumeCapacity(hash, i);
        }
        d.reference_signature = signature;
        return true;
    }
    fn resolve(d: *const Document, label: []const u8) ?Text {
        if (label.len > 3996 or d.known.items.len == 0) return null;
        var id = d.lookup.get(labelHash(label));
        while (id) |i| {
            const def = d.known.items[i];
            if (labelEqual(def.label.slice(d.source), label)) return sourceText(def.url);
            id = def.next;
        }
        return null;
    }

    fn updateBlocks(d: *Document) Allocator.Error!void {
        errdefer {
            d.rewind(d.checkpoint);
            d.table_resume = null;
        }
        var at = d.checkpoint.offset;
        if (d.table_resume) |r| {
            if (r.block.source.start == at) {
                d.rewind(r.mark);
                const table = try d.continueTable(r.block);
                try d.block_list.append(d.allocator, table);
                at = table.source.end;
            } else {
                d.rewind(d.checkpoint);
                d.table_resume = null;
            }
        } else d.rewind(d.checkpoint);
        while (at < d.source.len) {
            const first = lineAt(d.source, at);
            if (first.trimmed(d.source).len() == 0) {
                at = first.next;
                if (first.complete) d.checkpoint = d.mark(at);
                continue;
            }
            if (first.complete) d.checkpoint = d.mark(at);
            if (definitionAt(d.source, first)) |entry| {
                try d.definitions.append(d.allocator, entry.def);
                at = entry.end;
                continue;
            }
            const block = try d.readBlock(first);
            try d.block_list.append(d.allocator, block);
            at = block.source.end;
        }
    }

    fn readBlock(d: *Document, first: Line) Allocator.Error!Block {
        const src = d.source;
        const trim = first.trimmed(src);
        const s = trim.slice(src);
        var block: Block = .{ .kind = .paragraph, .source = Range.init(first.start, first.next) };
        if (first.start == 0 and std.mem.eql(u8, s, "---") and first.next < src.len) {
            const second = lineAt(src, first.next).trimmed(src).slice(src);
            if (second.len != 0 and (second[0] == '#' or isYamlField(second)))
                return d.readFrontmatter(first, block);
        }
        if (fenceAt(first, src)) |f| return d.readFence(first, f, block);
        if (headingLevel(first, src)) |n| {
            block.kind = .heading;
            block.level = n;
            var heading = trimmed(src, range(trim.start + n, trim.end));
            var end = heading.end;
            while (end > heading.start and src[end - 1] == '#') end -= 1;
            if (end < heading.end and (end == heading.start or ws(src[end - 1]))) heading = trimmed(src, range(heading.start, end));
            block.spans = try d.inlines(sourceText(heading), false);
            return block;
        }
        if (thematic(first, src)) {
            block.kind = .thematic_break;
            return block;
        }
        if (quoteBody(first, src)) |body| return d.readQuote(first, body, block);
        if (listMarker(first, src)) |m| {
            if (m.indent < 4 or d.listParent(m.indent) != null)
                return d.readItem(first, m, block);
        }
        if (indentOf(first.body().slice(src)).columns >= 4) return d.readIndented(first, block);
        const second = lineAt(src, first.next);
        if (hasPipe(trim.slice(src)) and d.isTable(trim, second.trimmed(src)))
            return d.readTable(first, second, block);

        var last = first;
        while (last.next < src.len) {
            const ln = lineAt(src, last.next);
            if (setextLevel(ln, src)) |n| {
                block.kind = .heading;
                block.level = n;
                block.source.end = @intCast(ln.next);
                break;
            }
            if (ln.trimmed(src).len() == 0 or interrupts(ln, src)) break;
            last = ln;
            block.source.end = @intCast(ln.next);
        }
        var content = range(trim.start, last.end);
        content = trimEnd(src, content);
        block.spans = try d.inlines(sourceText(content), false);
        return block;
    }

    fn readFence(d: *Document, first: Line, f: Fence, initial: Block) Block {
        var b = initial;
        b.kind = .code_block;
        b.closed = false;
        b.language = sourceText(f.tag);
        b.is_mermaid = std.ascii.eqlIgnoreCase(f.tag.slice(d.source), "mermaid");
        var at = first.next;
        if (d.fence_resume) |r| {
            if (r.start == first.start and first.complete) at = @max(at, r.scan);
        }
        var raw_end = d.source.len;
        var stable = at;
        b.source.end = @intCast(d.source.len);
        while (at < d.source.len) {
            const line = lineAt(d.source, at);
            const body = line.trimmed(d.source).slice(d.source);
            if (indentOf(line.body().slice(d.source)).columns <= 3 and body.len >= f.n and run(body, 0, f.char) == body.len) {
                raw_end = at;
                b.closed = true;
                b.source.end = @intCast(line.next);
                break;
            }
            if (line.complete) stable = line.next;
            at = line.next;
        }
        d.fence_resume = if (!b.closed and first.complete) .{ .start = first.start, .scan = stable } else null;
        b.raw_code = sourceText(range(first.next, raw_end));
        return b;
    }

    fn readFrontmatter(d: *Document, first: Line, initial: Block) Allocator.Error!Block {
        var b = initial;
        b.kind = .frontmatter;
        b.closed = false;
        b.fields.start = try Range.index(d.field_list.items.len);
        var at = first.next;
        var raw_end = d.source.len;
        while (at < d.source.len) {
            const ln = lineAt(d.source, at);
            const row = ln.trimmed(d.source);
            const bytes = row.slice(d.source);
            b.source.end = @intCast(ln.next);
            if (std.mem.eql(u8, bytes, "---") or std.mem.eql(u8, bytes, "...")) {
                b.closed = true;
                raw_end = at;
                break;
            }
            if (row.start == ln.start and bytes.len > 0 and bytes[0] != '#') {
                if (std.mem.findScalar(u8, bytes, ':')) |i| {
                    const key = trimmed(d.source, range(row.start, row.start + i));
                    if (key.len() != 0) try d.field_list.append(d.allocator, .{
                        .key = sourceText(key),
                        .value = sourceText(trimmed(d.source, range(row.start + i + 1, row.end))),
                    });
                }
            }
            at = ln.next;
        }
        b.raw_code = sourceText(range(first.next, raw_end));
        b.fields.end = try Range.index(d.field_list.items.len);
        return b;
    }

    fn readIndented(d: *Document, first: Line, initial: Block) Allocator.Error!Block {
        var b = initial;
        b.kind = .code_block;
        const start = d.joined.items.len;
        var used = start;
        var at = first.start;
        while (at < d.source.len) {
            const ln = lineAt(d.source, at);
            const body = ln.body().slice(d.source);
            const indent = indentOf(body);
            if (indent.bytes < body.len and indent.columns < 4) break;
            const skip = skipColumns(body, 4);
            try d.joined.appendSlice(d.allocator, d.source[ln.start + skip .. ln.next]);
            if (indent.bytes < body.len) {
                b.source.end = @intCast(ln.next);
                used = d.joined.items.len;
            }
            at = ln.next;
        }
        d.joined.shrinkRetainingCapacity(used);
        b.raw_code = .{ .range = try Range.checked(start, used), .buffer = .joined };
        return b;
    }

    fn readQuote(d: *Document, first: Line, first_body: Slice, initial: Block) Allocator.Error!Block {
        var b = initial;
        b.alert = alertName(trimmed(d.source, first_body).slice(d.source));
        b.kind = if (b.alert != null) .alert else .blockquote;
        const start = d.joined.items.len;
        var have_line = false;
        var at = first.start;
        while (at < d.source.len) {
            const ln = lineAt(d.source, at);
            const body = quoteBody(ln, d.source) orelse {
                if (ln.trimmed(d.source).len() == 0 or interrupts(ln, d.source)) break;
                if (have_line) try d.joined.append(d.allocator, '\n');
                try d.joined.appendSlice(d.allocator, ln.body().slice(d.source));
                have_line = true;
                b.source.end = @intCast(ln.next);
                at = ln.next;
                continue;
            };
            if (at != first.start or b.alert == null) {
                if (have_line) try d.joined.append(d.allocator, '\n');
                try d.joined.appendSlice(d.allocator, body.slice(d.source));
                have_line = true;
            }
            b.source.end = @intCast(ln.next);
            at = ln.next;
        }
        b.spans = try d.inlines(.{ .buffer = .joined, .range = try Range.checked(start, d.joined.items.len) }, false);
        return b;
    }

    fn listParent(d: *const Document, indent: usize) ?usize {
        var id = d.block_list.items.len;
        if (id == 0) return null;
        id -= 1;
        while (d.block_list.items[id].kind == .list_item) {
            const b = d.block_list.items[id];
            if (b.indent_columns < indent) return id;
            id = b.parent_item orelse break;
        }
        return null;
    }

    fn readItem(d: *Document, first: Line, m: Marker, initial: Block) Allocator.Error!Block {
        var b = initial;
        b.kind = .list_item;
        b.ordered = m.ordered;
        b.number = m.number;
        b.indent_columns = try Range.index(m.indent);
        if (d.listParent(m.indent)) |parent| b.parent_item = try Range.index(parent);
        if (b.parent_item) |p| b.indent_depth = d.block_list.items[p].indent_depth + 1;
        var body = range(m.body, first.end);
        const bytes = body.slice(d.source);
        if (bytes.len >= 3 and bytes[0] == '[' and bytes[2] == ']' and (bytes.len == 3 or ws(bytes[3]))) {
            b.task = switch (bytes[1]) {
                ' ' => .unchecked,
                'x', 'X' => .checked,
                else => .none,
            };
            if (b.task != .none) body = trimStart(d.source, range(body.start + 3, body.end));
        }
        const start = d.joined.items.len;
        var multi = false;
        while (b.source.end < d.source.len) {
            const ln = lineAt(d.source, b.source.end);
            if (ln.trimmed(d.source).len() == 0 or listMarker(ln, d.source) != null or interrupts(ln, d.source)) break;
            if (!multi) try d.joined.appendSlice(d.allocator, body.slice(d.source));
            multi = true;
            try d.joined.append(d.allocator, '\n');
            try d.joined.appendSlice(d.allocator, trimStart(d.source, ln.body()).slice(d.source));
            b.source.end = @intCast(ln.next);
        }
        b.spans = try d.inlines(if (multi) .{ .buffer = .joined, .range = try Range.checked(start, d.joined.items.len) } else sourceText(body), false);
        return b;
    }

    fn isTable(d: *const Document, header: Slice, divider: Slice) bool {
        if (divider.len() == 0) return false;
        var labels = Cells.init(d.source, header);
        var rules = Cells.init(d.source, divider);
        var count: usize = 0;
        while (rules.next()) |rule| {
            if (labels.next() == null or alignment(rule.slice(d.source)) == null) return false;
            count += 1;
        }
        return count > 0 and labels.next() == null;
    }
    fn readTable(d: *Document, first: Line, second: Line, initial: Block) Allocator.Error!Block {
        var b = initial;
        b.kind = .table;
        b.alignments.start = try Range.index(d.alignment_list.items.len);
        var rules = Cells.init(d.source, second.trimmed(d.source));
        while (rules.next()) |cell| try d.alignment_list.append(d.allocator, alignment(cell.slice(d.source)).?);
        b.alignments.end = try Range.index(d.alignment_list.items.len);
        b.cells.start = try Range.index(d.cell_list.items.len);
        b.spans.start = try Range.index(d.span_list.items.len);
        try d.tableRow(&b, first);
        b.source.end = @intCast(second.next);
        if (second.complete) d.rememberTable(b);
        return d.continueTable(b);
    }
    fn tableRow(d: *Document, b: *Block, row: Line) Allocator.Error!void {
        var cells = Cells.init(d.source, row.trimmed(d.source));
        for (0..b.alignments.len()) |col| {
            const cell = sourceText(cells.next() orelse range(row.end, row.end));
            const spans = try d.inlines(cell, true);
            try d.cell_list.append(d.allocator, .{ .row = b.row_count, .column = @intCast(col), .header = b.row_count == 0, .text = cell, .spans = spans });
        }
        b.row_count += 1;
        b.cells.end = try Range.index(d.cell_list.items.len);
        b.spans.end = try Range.index(d.span_list.items.len);
    }
    fn rememberTable(d: *Document, b: Block) void {
        d.table_resume = .{ .mark = d.mark(b.source.end), .block = b };
    }
    fn continueTable(d: *Document, initial: Block) Allocator.Error!Block {
        var b = initial;
        while (b.source.end < d.source.len) {
            const row = lineAt(d.source, b.source.end);
            if (row.trimmed(d.source).len() == 0 or interrupts(row, d.source)) {
                if (row.complete) d.table_resume = null;
                break;
            }
            try d.tableRow(&b, row);
            b.source.end = @intCast(row.next);
            if (row.complete) d.rememberTable(b);
        }
        return b;
    }

    fn inlines(d: *Document, input: Text, table_cell: bool) Allocator.Error!Range {
        const start = d.span_list.items.len;
        try readInline(d, input, table_cell);
        return Range.checked(start, d.span_list.items.len);
    }
};

/// Immutable parse of a settled message. The cache never holds a pointer to
/// the timeline arena, which can move even on an identical snapshot.
pub const StaticIndex = struct {
    data: Document,
    len: usize,

    pub fn init(allocator: Allocator, source: []const u8) Allocator.Error!StaticIndex {
        if (source.len > std.math.maxInt(u32)) return error.OutOfMemory;
        var d = Document.init(allocator);
        errdefer d.deinit();
        d.source = source;
        try d.update(0);
        return take(&d);
    }

    /// Finish an owned stream without parsing the final reply again.
    pub fn take(d: *Document) StaticIndex {
        const len = d.source.len;
        d.source = "";
        d.bytes.clearAndFree(d.allocator);
        // Links already carry their resolved Text references. Only a mutable
        // parser needs the definition tables for a later chunk.
        d.known.clearAndFree(d.allocator);
        d.definitions.clearAndFree(d.allocator);
        d.lookup.clearAndFree(d.allocator);
        d.releaseScratch();
        const data = d.*;
        d.* = undefined;
        return .{ .data = data, .len = len };
    }

    pub fn matches(index: *const StaticIndex, source: []const u8) bool {
        return index.len == source.len and index.data.sourceSignature() == std.hash.Wyhash.hash(source_seed, source);
    }

    /// Caller verifies the revision or matches() first. The read-only view
    /// expires with the frame arena, the source or the index, whichever is first.
    pub fn view(index: *const StaticIndex, frame: Allocator, source: []const u8) Allocator.Error!*const Document {
        std.debug.assert(source.len == index.len);
        const doc = try frame.create(Document);
        doc.* = index.data;
        doc.source = source;
        return doc;
    }

    pub fn deinit(index: *StaticIndex) void {
        index.data.deinit();
    }
};

pub fn parse(allocator: Allocator, source: []const u8) Allocator.Error!Document {
    var d = Document.init(allocator);
    errdefer d.deinit();
    try d.feed(source);
    d.releaseScratch();
    return d;
}

/// Takes ownership of an exact-size preprocessing result, including on error.
pub fn parseOwned(allocator: Allocator, source: []u8) Allocator.Error!Document {
    var d = Document.init(allocator);
    d.bytes = .fromOwnedSlice(source);
    errdefer d.deinit();
    try d.feed("");
    d.releaseScratch();
    return d;
}

fn range(start: usize, end: usize) Slice {
    return .{ .start = start, .end = end };
}
fn sourceText(r: Slice) Text {
    return .{ .range = Range.init(r.start, r.end) };
}
const Definition = struct { label: Slice, url: Slice, next: ?usize = null };
const DefinitionLine = struct { def: Definition, end: usize };
fn definitionAt(src: []const u8, first: Line) ?DefinitionLine {
    if (indentOf(first.body().slice(src)).columns > 3) return null;
    const line = first.trimmed(src);
    if (line.len() < 4 or src[line.start] != '[') return null;
    var i = line.start + 1;
    while (i < line.end and src[i] != ']') : (i += 1) {
        if (src[i] == '[' or i - line.start > 3996) return null;
        if (src[i] == '\\' and i + 1 < line.end) i += 1;
    }
    if (i + 1 >= line.end or src[i + 1] != ':') return null;
    const label = trimmed(src, range(line.start + 1, i));
    if (label.len() == 0) return null;
    var args = trimStart(src, range(i + 2, line.end));
    var last = first;
    if (args.len() == 0) {
        if (first.next >= src.len) return null;
        last = lineAt(src, first.next);
        args = last.trimmed(src);
        if (args.len() == 0) return null;
    }
    var url: Slice = undefined;
    i = args.start;
    if (src[i] == '<') {
        i += 1;
        const begin = i;
        while (i < args.end and src[i] != '>') : (i += 1) {
            if (src[i] == '<') return null;
            if (src[i] == '\\' and i + 1 < args.end) i += 1;
        }
        if (i == args.end) return null;
        url = range(begin, i);
        i += 1;
    } else {
        var depth: usize = 0;
        while (i < args.end and !ws(src[i])) : (i += 1) {
            switch (src[i]) {
                '(' => depth += 1,
                ')' => {
                    if (depth == 0) return null;
                    depth -= 1;
                },
                '\\' => if (i + 1 < args.end and std.ascii.isPunctuation(src[i + 1])) {
                    i += 1;
                },
                else => {},
            }
        }
        if (depth != 0) return null;
        url = range(args.start, i);
    }
    if (i < args.end and !ws(src[i])) return null;
    const rest = trimStart(src, range(i, args.end));
    if (rest.len() > 0 and !titleText(rest.slice(src))) return null;
    if (rest.len() == 0 and last.next < src.len) {
        const next = lineAt(src, last.next);
        if (titleText(next.trimmed(src).slice(src))) last = next;
    }
    return .{ .def = .{ .label = label, .url = url }, .end = last.next };
}
fn titleText(s: []const u8) bool {
    if (s.len < 2) return false;
    const close: u8 = switch (s[0]) {
        '"', '\'' => s[0],
        '(' => ')',
        else => return false,
    };
    var i: usize = 1;
    while (i < s.len) : (i += 1) {
        if (s[i] == close) return i + 1 == s.len;
        if (s[i] == '\\' and i + 1 < s.len) i += 1;
    }
    return false;
}
const LabelBytes = struct {
    bytes: []const u8,
    at: usize = 0,
    fn init(s: []const u8) LabelBytes {
        return .{ .bytes = std.mem.trim(u8, s, " \n\r\t") };
    }
    fn next(it: *LabelBytes) ?u8 {
        if (it.at == it.bytes.len) return null;
        var c = it.bytes[it.at];
        it.at += 1;
        if (std.ascii.isWhitespace(c)) {
            while (it.at < it.bytes.len and std.ascii.isWhitespace(it.bytes[it.at])) it.at += 1;
            return ' ';
        }
        if (c == '\\' and it.at < it.bytes.len and std.ascii.isPunctuation(it.bytes[it.at])) {
            c = it.bytes[it.at];
            it.at += 1;
        }
        return std.ascii.toLower(c);
    }
};
fn labelHash(s: []const u8) u64 {
    var hash: u64 = 14695981039346656037;
    var it = LabelBytes.init(s);
    while (it.next()) |c| hash = (hash ^ c) *% 1099511628211;
    return hash;
}
fn labelEqual(a: []const u8, b: []const u8) bool {
    var left = LabelBytes.init(a);
    var right = LabelBytes.init(b);
    while (left.next()) |c| if (right.next() != c) return false;
    return right.next() == null;
}
fn ws(c: u8) bool {
    return c == ' ' or c == '\t';
}
fn isYamlField(line: []const u8) bool {
    const colon = std.mem.findScalar(u8, line, ':') orelse return false;
    return colon > 0 and (colon + 1 == line.len or ws(line[colon + 1]));
}
fn trimStart(s: []const u8, r: Slice) Slice {
    var a = r.start;
    while (a < r.end and ws(s[a])) a += 1;
    return range(a, r.end);
}
fn trimEnd(s: []const u8, r: Slice) Slice {
    var z = r.end;
    while (z > r.start and ws(s[z - 1])) z -= 1;
    return range(r.start, z);
}
fn trimmed(s: []const u8, r: Slice) Slice {
    return trimEnd(s, trimStart(s, r));
}
const Line = struct {
    start: usize,
    end: usize,
    next: usize,
    complete: bool,
    fn body(l: Line) Slice {
        return range(l.start, l.end);
    }
    fn trimmed(l: Line, s: []const u8) Slice {
        return trimEnd(s, trimStart(s, l.body()));
    }
};
fn lineAt(src: []const u8, at: usize) Line {
    const end = std.mem.findAnyPos(u8, src, at, "\r\n") orelse src.len;
    var next = end;
    if (next < src.len) next += 1;
    if (next < src.len and src[end] == '\r' and src[next] == '\n') next += 1;
    return .{ .start = at, .end = end, .next = next, .complete = end < src.len and (src[end] != '\r' or end + 1 < src.len) };
}
const Indent = struct { bytes: usize = 0, columns: usize = 0 };
fn indentOf(s: []const u8) Indent {
    var i = Indent{};
    while (i.bytes < s.len and ws(s[i.bytes])) : (i.bytes += 1)
        i.columns += if (s[i.bytes] == '\t') 4 - i.columns % 4 else 1;
    return i;
}
fn skipColumns(s: []const u8, n: usize) usize {
    var i: usize = 0;
    var c: usize = 0;
    while (c < n and i < s.len and ws(s[i])) : (i += 1)
        c += if (s[i] == '\t') 4 - c % 4 else 1;
    return i;
}
fn run(s: []const u8, start: usize, c: u8) usize {
    var i = start;
    while (i < s.len and s[i] == c) i += 1;
    return i - start;
}
const Fence = struct { char: u8, n: usize, tag: Slice };
fn fenceAt(l: Line, src: []const u8) ?Fence {
    const r = l.trimmed(src);
    const s = r.slice(src);
    if (indentOf(l.body().slice(src)).columns > 3 or s.len < 3 or (s[0] != '`' and s[0] != '~')) return null;
    const n = run(s, 0, s[0]);
    if (n < 3 or (s[0] == '`' and std.mem.findScalar(u8, s[n..], '`') != null)) return null;
    const info = trimStart(src, range(r.start + n, r.end));
    const tag_len = std.mem.findAny(u8, info.slice(src), " \t") orelse info.len();
    return .{ .char = s[0], .n = n, .tag = range(info.start, info.start + tag_len) };
}
fn headingLevel(l: Line, src: []const u8) ?u8 {
    const s = l.trimmed(src).slice(src);
    if (indentOf(l.body().slice(src)).columns > 3 or s.len == 0 or s[0] != '#') return null;
    const n = run(s, 0, '#');
    if (n > 6 or (n < s.len and !ws(s[n]))) return null;
    return @intCast(n);
}
fn setextLevel(l: Line, src: []const u8) ?u8 {
    const s = l.trimmed(src).slice(src);
    if (indentOf(l.body().slice(src)).columns > 3 or s.len == 0 or (s[0] != '=' and s[0] != '-') or run(s, 0, s[0]) != s.len) return null;
    return if (s[0] == '=') 1 else 2;
}
fn thematic(l: Line, src: []const u8) bool {
    const s = l.trimmed(src).slice(src);
    if (indentOf(l.body().slice(src)).columns > 3 or s.len < 3 or (s[0] != '*' and s[0] != '-' and s[0] != '_')) return false;
    var count: usize = 0;
    for (s) |c| {
        if (c == s[0]) count += 1 else if (!ws(c)) return false;
    }
    return count >= 3;
}
fn quoteBody(l: Line, src: []const u8) ?Slice {
    const i = indentOf(l.body().slice(src));
    const a = l.start + i.bytes;
    if (i.columns > 3 or a == l.end or src[a] != '>') return null;
    return range(a + 1 + @as(usize, @intFromBool(a + 1 < l.end and ws(src[a + 1]))), l.end);
}
fn alertName(s: []const u8) ?Alert {
    if (s.len < 4 or !std.mem.startsWith(u8, s, "[!") or s[s.len - 1] != ']') return null;
    inline for (@typeInfo(Alert).@"enum".field_names) |field| {
        if (std.ascii.eqlIgnoreCase(field, s[2 .. s.len - 1])) return @field(Alert, field);
    }
    return null;
}
const Marker = struct { indent: usize, body: usize, number: u32, ordered: bool };
fn listMarker(l: Line, src: []const u8) ?Marker {
    const s = l.body().slice(src);
    const indent = indentOf(s);
    var i = indent.bytes;
    if (i == s.len) return null;
    const ordered = std.ascii.isDigit(s[i]);
    var number: u32 = 0;
    if (ordered) {
        const begin = i;
        while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {
            if (i - begin == 9) return null;
            number = number * 10 + s[i] - '0';
        }
        if (i == s.len or (s[i] != '.' and s[i] != ')')) return null;
    } else if (s[i] != '-' and s[i] != '+' and s[i] != '*') return null;
    i += 1;
    if (i < s.len and !ws(s[i])) return null;
    while (i < s.len and ws(s[i])) i += 1;
    return .{ .indent = indent.columns, .body = l.start + i, .number = number, .ordered = ordered };
}
fn interrupts(l: Line, src: []const u8) bool {
    if (headingLevel(l, src) != null or fenceAt(l, src) != null or thematic(l, src) or quoteBody(l, src) != null) return true;
    if (listMarker(l, src)) |m| return m.indent < 4 and m.body < l.end and (!m.ordered or m.number == 1);
    return false;
}
fn hasPipe(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '|') return true;
        if (s[i] == '\\' and i + 1 < s.len) i += 1;
    }
    return false;
}
fn alignment(s: []const u8) ?Alignment {
    if (s.len == 0) return null;
    const left = s[0] == ':';
    const right = s[s.len - 1] == ':';
    const a: usize = @intFromBool(left);
    const z = s.len - @intFromBool(right);
    if (a >= z or run(s, a, '-') != z - a) return null;
    if (left and right) return .center;
    if (left) return .left;
    if (right) return .right;
    return .unspecified;
}
const Cells = struct {
    src: []const u8,
    at: usize,
    end: usize,
    done: bool,
    fn init(src: []const u8, r: Slice) Cells {
        const leading = r.len() > 0 and src[r.start] == '|';
        return .{ .src = src, .at = r.start + @intFromBool(leading), .end = r.end, .done = r.len() == 0 };
    }
    fn next(c: *Cells) ?Slice {
        if (c.done) return null;
        const a = c.at;
        while (c.at < c.end) {
            const ch = c.src[c.at];
            if (ch == '|') break;
            c.at += 1;
            if (ch == '\\' and c.at < c.end) c.at += 1;
        }
        const z = c.at;
        if (c.at < c.end) c.at += 1;
        c.done = c.at == c.end;
        return trimmed(c.src, range(a, z));
    }
};

const Counts = struct {
    strong: usize = 0,
    emphasis: usize = 0,
    strikethrough: usize = 0,
    fn add(c: *Counts, other: Counts) void {
        inline for (@typeInfo(Counts).@"struct".field_names) |f| @field(c, f) += @field(other, f);
    }
    fn subtract(c: *Counts, other: Counts) void {
        inline for (@typeInfo(Counts).@"struct".field_names) |f| @field(c, f) -= @field(other, f);
    }
    fn style(c: Counts) Style {
        return .{ .strong = c.strong > 0, .emphasis = c.emphasis > 0, .strikethrough = c.strikethrough > 0 };
    }
};
const Piece = struct {
    span: InlineSpan,
    opens: Counts = .{},
    closes: Counts = .{},
    marker: u8 = 0,
    original: usize = 0,
    dual: bool = false,
    previous: ?usize = null,
};
const Index = std.AutoHashMapUnmanaged(usize, usize);
const Scratch = struct {
    pieces: List(Piece) = .empty,
    stack: List(usize) = .empty,
    parens: List(usize) = .empty,
    pairs: Index = .empty,
    ticks: Index = .empty,
    heads: [3]?usize = @splat(null),
    fn deinit(sc: *Scratch, a: Allocator) void {
        sc.pieces.deinit(a);
        sc.stack.deinit(a);
        sc.parens.deinit(a);
        sc.pairs.deinit(a);
        sc.ticks.deinit(a);
    }
    fn prepare(sc: *Scratch, a: Allocator, s: []const u8) Allocator.Error!void {
        sc.pieces.clearRetainingCapacity();
        sc.stack.clearRetainingCapacity();
        sc.parens.clearRetainingCapacity();
        sc.pairs.clearRetainingCapacity();
        sc.ticks.clearRetainingCapacity();
        sc.heads = @splat(null);
        // A backslash is literal inside code but may escape the first tick
        // outside code. Index both possible lengths before pairing brackets.
        var i = s.len;
        while (i > 0) {
            const end = i;
            i -= 1;
            if (s[i] != '`') continue;
            while (i > 0 and s[i - 1] == '`') i -= 1;
            const count = end - i;
            if (count > 1 and i > 0 and s[i - 1] == '\\') {
                if (sc.ticks.get(count - 1)) |close| try sc.pairs.put(a, i + 1, close);
            }
            if (sc.ticks.get(count)) |close| try sc.pairs.put(a, i, close);
            try sc.ticks.put(a, count, i);
        }
        i = 0;
        while (i < s.len) : (i += 1) {
            switch (s[i]) {
                '`' => {
                    const count = run(s, i, '`');
                    if (sc.pairs.get(i)) |close| i = close;
                    i += count - 1;
                },
                '\\' => if (i + 1 < s.len and std.ascii.isPunctuation(s[i + 1])) {
                    i += 1;
                },
                '(' => try sc.parens.append(a, i),
                '[' => try sc.stack.append(a, i),
                ')', ']' => {
                    const stack = if (s[i] == ')') &sc.parens else &sc.stack;
                    if (stack.pop()) |idx| try sc.pairs.put(a, idx, i);
                },
                else => {},
            }
        }
        sc.stack.clearRetainingCapacity();
    }
    fn piece(sc: *Scratch, a: Allocator, kind: InlineKind, ref: Text, url: ?Text) Allocator.Error!void {
        try sc.pieces.append(a, .{ .span = .{ .kind = kind, .text = ref, .url = url } });
    }
    fn plain(sc: *Scratch, a: Allocator, input: Text, start: usize, end: usize, url: ?Text) Allocator.Error!void {
        if (start < end) try sc.piece(a, if (url != null) .link else .text, input.sub(start, end), url);
    }
    fn pop(sc: *Scratch) void {
        const id = sc.stack.pop().?;
        const piece_ = sc.pieces.items[id];
        sc.heads[markerSlot(piece_.marker)] = piece_.previous;
    }
    fn delimiter(sc: *Scratch, a: Allocator, input: Text, s: []const u8, i: usize, n: usize, floor: usize, url: ?Text) Allocator.Error!void {
        const marker = s[i];
        const slot = markerSlot(marker);
        const prev = flankClass(scalarBefore(s[0..i]));
        const next = flankClass(if (i + n == s.len) ' ' else unicode.nextScalar(s[i + n ..]).cp);
        const left = next != .whitespace and (next != .punctuation or prev != .other);
        const right = prev != .whitespace and (prev != .punctuation or next != .other);
        const can_open = left and (marker != '_' or !right or prev == .punctuation);
        const can_close = right and (marker != '_' or !left or next == .punctuation);
        var current: Piece = .{ .span = .{ .kind = if (url != null) .link else .text, .text = input.sub(i, i + n), .url = url }, .original = n, .dual = can_open and can_close, .marker = marker };
        var remaining = n;
        while (can_close and remaining > 0) {
            var id = sc.heads[slot];
            while (id) |candidate| {
                if (candidate < floor) {
                    id = null;
                    break;
                }
                const op = sc.pieces.items[candidate];
                const use_three = (op.dual or current.dual) and (op.original + n) % 3 == 0 and (op.original % 3 != 0 or n % 3 != 0);
                if (marker == '~') {
                    if (op.original == n and n <= 2) break;
                } else if (!use_three) break;
                id = op.previous;
            }
            const open_id = id orelse break;
            while (sc.stack.getLast() != open_id) sc.pop();
            const op = &sc.pieces.items[open_id];
            const use: usize = if (marker == '~') n else @min(@as(usize, 2), @min(op.span.text.range.len(), remaining));
            if (marker == '~') {
                op.opens.strikethrough += 1;
                current.closes.strikethrough += 1;
            } else if (use == 2) {
                op.opens.strong += 1;
                current.closes.strong += 1;
            } else {
                op.opens.emphasis += 1;
                current.closes.emphasis += 1;
            }
            op.span.text.range.end -= @intCast(use);
            current.span.text.range.start += @intCast(use);
            remaining -= use;
            if (op.span.text.range.len() == 0) sc.pop();
        }
        if (can_open and remaining != 0 and (marker != '~' or n <= 2)) {
            current.previous = sc.heads[slot];
            sc.heads[slot] = sc.pieces.items.len;
            try sc.stack.append(a, sc.pieces.items.len);
        }
        try sc.pieces.append(a, current);
    }
};
fn markerSlot(c: u8) usize {
    return switch (c) {
        '*' => 0,
        '_' => 1,
        '~' => 2,
        else => unreachable,
    };
}

fn scalarBefore(prefix: []const u8) u21 {
    if (prefix.len == 0) return ' ';
    var start = prefix.len - 1;
    const limit = prefix.len -| 4;
    while (start > limit and prefix[start] & 0xc0 == 0x80) start -= 1;
    const tail = prefix[start..];
    const scalar = unicode.nextScalar(tail);
    // A stray continuation byte can follow an otherwise valid scalar.
    return if (scalar.len == tail.len) scalar.cp else std.unicode.replacement_character;
}

const FlankClass = enum { whitespace, punctuation, other };

fn flankClass(cp: u21) FlankClass {
    if (cp < 0x80) return switch (cp) {
        ' ', '\t', '\n', '\x0c', '\r' => .whitespace,
        else => if (std.ascii.isPunctuation(@intCast(cp))) .punctuation else .other,
    };
    // Among non-ASCII White_Space characters, CommonMark accepts only Zs.
    if (unicode.isWhitespace(cp)) return switch (cp) {
        0x85, 0x2028, 0x2029 => .other,
        else => .whitespace,
    };
    return if (unicode.contains(&punctuation_bounds, cp)) .punctuation else .other;
}

const Target = struct { label: Slice, destination: Text, end: usize };
fn linkAt(d: *const Document, s: []const u8, input: Text, bracket: usize) ?Target {
    const close = d.scratch.pairs.get(bracket) orelse return null;
    const label = range(bracket + 1, close);
    if (close + 1 < s.len and s[close + 1] == '(') {
        if (d.scratch.pairs.get(close + 1)) |end| {
            if (inlineDestination(s, close, end)) |dest|
                return .{ .label = label, .destination = input.sub(dest.start, dest.end), .end = end + 1 };
        }
    }
    var key = label;
    var after = close + 1;
    if (after < s.len and s[after] == '[') {
        if (d.scratch.pairs.get(after)) |end| {
            if (end != after + 1) key = range(after + 1, end);
            after = end + 1;
        }
    }
    const destination = d.resolve(key.slice(s)) orelse return null;
    return .{ .label = label, .destination = destination, .end = after };
}
fn inlineDestination(s: []const u8, close: usize, end: usize) ?Slice {
    const args = trimmed(s, range(close + 2, end));
    var dest = args;
    if (args.len() > 0 and s[args.start] == '<') {
        dest.start += 1;
        dest.end = std.mem.findScalarPos(u8, s[0..args.end], dest.start, '>') orelse return null;
    } else {
        dest.end = dest.start;
        while (dest.end < args.end and !std.ascii.isWhitespace(s[dest.end])) dest.end += 1;
    }
    const remainder = if (args.start < args.end and s[args.start] == '<') dest.end + 1 else dest.end;
    const title = trimStart(s, range(remainder, args.end)).slice(s);
    if (title.len != 0 and !titleText(title)) return null;
    return dest;
}
fn renderedCode(d: *Document, input: Text, table_cell: bool) Allocator.Error!Text {
    const s = d.text(input);
    if (std.mem.findAny(u8, s, "\r\n") == null and (!table_cell or std.mem.find(u8, s, "\\|") == null)) {
        if (s.len >= 2 and s[0] == ' ' and s[s.len - 1] == ' ' and run(s, 0, ' ') != s.len) return input.sub(1, s.len - 1);
        return input;
    }
    const begin = d.rendered.items.len;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (table_cell and s[i] == '\\' and i + 1 < s.len and s[i + 1] == '|') i += 1;
        const ch = s[i];
        try d.rendered.append(d.allocator, if (ch == '\r' or ch == '\n') ' ' else ch);
        if (ch == '\r' and i + 1 < s.len and s[i + 1] == '\n') i += 1;
    }
    const out = d.rendered.items[begin..];
    const trim = out.len >= 2 and out[0] == ' ' and out[out.len - 1] == ' ' and run(out, 0, ' ') != out.len;
    const pad: usize = @intFromBool(trim);
    return .{ .buffer = .rendered, .range = try Range.checked(begin + pad, d.rendered.items.len - pad) };
}
fn prefixed(d: *Document, prefix: []const u8, body: []const u8) Allocator.Error!Text {
    const begin = d.rendered.items.len;
    try d.rendered.appendSlice(d.allocator, prefix);
    try d.rendered.appendSlice(d.allocator, body);
    return .{ .buffer = .rendered, .range = try Range.checked(begin, d.rendered.items.len) };
}
const Entity = struct { scalar: u21, len: usize };
fn entityAt(s: []const u8) ?Entity {
    const end = std.mem.findScalar(u8, s[0..@min(s.len, 16)], ';') orelse return null;
    if (end < 2 or s[0] != '&') return null;
    const name = s[1..end];
    const scalar: u21 = if (name[0] == '#') blk: {
        const hex = name.len > 1 and (name[1] == 'x' or name[1] == 'X');
        const digits = name[if (hex) @as(usize, 2) else 1..];
        if (digits.len == 0 or digits.len > (if (hex) @as(usize, 6) else 7)) return null;
        for (digits) |c| if (!(if (hex) std.ascii.isHex(c) else std.ascii.isDigit(c))) return null;
        const cp = std.fmt.parseInt(u32, digits, if (hex) 16 else 10) catch return null;
        break :blk if (cp == 0 or cp > 0x10ffff or (cp >= 0xd800 and cp <= 0xdfff)) 0xfffd else @intCast(cp);
    } else blk: {
        const names = .{ "amp", "lt", "gt", "quot", "apos", "nbsp", "copy", "reg", "hellip", "mdash", "ndash" };
        const values = [_]u21{ '&', '<', '>', '"', '\'', 0xa0, 0xa9, 0xae, 0x2026, 0x2014, 0x2013 };
        inline for (names, values) |tag, value| if (std.mem.eql(u8, name, tag)) break :blk value;
        return null;
    };
    return .{ .scalar = scalar, .len = end + 1 };
}
fn appendScalar(d: *Document, scalar: u21) Allocator.Error!Text {
    var bytes: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(scalar, &bytes) catch unreachable;
    const begin = d.rendered.items.len;
    try d.rendered.appendSlice(d.allocator, bytes[0..len]);
    return .{ .buffer = .rendered, .range = try Range.checked(begin, d.rendered.items.len) };
}
fn unescapeDestination(d: *Document, raw: Text) Allocator.Error!Text {
    const s = d.text(raw);
    if (std.mem.findAny(u8, s, "\\&") == null) return raw;
    const begin = d.rendered.items.len;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '\\' and i + 1 < s.len and std.ascii.isPunctuation(s[i + 1])) {
            i += 1;
        } else if (s[i] == '&') {
            if (entityAt(s[i..])) |e| {
                _ = try appendScalar(d, e.scalar);
                i += e.len;
                continue;
            }
        }
        try d.rendered.append(d.allocator, s[i]);
        i += 1;
    }
    return .{ .buffer = .rendered, .range = try Range.checked(begin, d.rendered.items.len) };
}
fn bareUrl(s: []const u8, i: usize) ?usize {
    if (i > 0 and !std.ascii.isWhitespace(s[i - 1]) and std.mem.findScalar(u8, "([*~_", s[i - 1]) == null) return null;
    const tail = s[i..];
    const prefix_len: usize = if (std.mem.startsWith(u8, tail, "https://")) 8 else if (std.mem.startsWith(u8, tail, "http://")) 7 else if (std.mem.startsWith(u8, tail, "www.")) 4 else return null;
    var end = i + prefix_len;
    const domain = end;
    while (end < s.len and (std.ascii.isAlphanumeric(s[end]) or s[end] == '-' or s[end] == '_' or s[end] == '.')) end += 1;
    if (end == domain or !std.ascii.isAlphanumeric(s[domain])) return null;
    var open: usize = 0;
    var close: usize = 0;
    while (end < s.len and !std.ascii.isWhitespace(s[end]) and s[end] != '<' and s[end] != '>') : (end += 1) {
        if (s[end] == '(') open += 1;
        if (s[end] == ')') close += 1;
    }
    while (end > domain) {
        const last = s[end - 1];
        if (last == ')' and close > open) {
            close -= 1;
            end -= 1;
        } else if (std.mem.findScalar(u8, "?!.,:*_~'\"", last) != null) {
            end -= 1;
        } else break;
    }
    return end;
}
fn emailLocal(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or std.mem.findScalar(u8, ".-_+", c) != null;
}
fn emailEnd(s: []const u8, at: usize) ?usize {
    var end = at + 1;
    while (end < s.len and (std.ascii.isAlphanumeric(s[end]) or s[end] == '-' or s[end] == '.')) end += 1;
    while (end > at + 1 and s[end - 1] == '.') end -= 1;
    const domain = s[at + 1 .. end];
    if (domain.len == 0 or !std.ascii.isAlphanumeric(domain[0]) or !std.ascii.isAlphanumeric(domain[domain.len - 1])) return null;
    if (std.mem.findScalar(u8, domain, '.') == null or std.mem.find(u8, domain, "..") != null) return null;
    return end;
}
fn angleTarget(s: []const u8) enum { uri, email, invalid } {
    if (s.len == 0) return .invalid;
    if (std.ascii.isAlphabetic(s[0])) {
        var i: usize = 1;
        while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or std.mem.findScalar(u8, "+.-", s[i]) != null)) i += 1;
        if (i >= 2 and i <= 32 and i < s.len and s[i] == ':') return .uri;
    }
    const at = std.mem.findScalar(u8, s, '@') orelse return .invalid;
    if (at == 0 or emailEnd(s, at) != s.len) return .invalid;
    for (s[0..at]) |c| if (!emailLocal(c)) return .invalid;
    return .email;
}
fn readInline(d: *Document, input: Text, table_cell: bool) Allocator.Error!void {
    const a = d.allocator;
    const src = d.text(input);
    const sc = &d.scratch;
    try sc.prepare(a, src);
    var i: usize = 0;
    var start: usize = 0;
    var link: ?Target = null;
    var url: ?Text = null;
    var floor: usize = 0;
    while (i < src.len) {
        if (link) |target| {
            if (i == target.label.end) {
                try sc.plain(a, input, start, i, url);
                while (sc.stack.getLastOrNull()) |id| {
                    if (id < floor) break;
                    sc.pop();
                }
                i = target.end;
                start = i;
                link = null;
                url = null;
                floor = 0;
                continue;
            }
        }
        const s = src[0..if (link) |target| target.label.end else src.len];
        const ch = s[i];
        switch (ch) {
            '\\' => {
                if (i + 1 < s.len and std.ascii.isPunctuation(s[i + 1])) {
                    try sc.plain(a, input, start, i, url);
                    try sc.plain(a, input, i + 1, i + 2, url);
                    i += 2;
                    start = i;
                    continue;
                }
                if (i + 1 < s.len and (s[i + 1] == '\r' or s[i + 1] == '\n')) {
                    try sc.plain(a, input, start, i, url);
                    const next = lineAt(s, i + 1).next;
                    try sc.piece(a, .hard_break, input.sub(i, next), url);
                    i = next;
                    while (i < s.len and ws(s[i])) i += 1;
                    start = i;
                    continue;
                }
            },
            '\n', '\r' => {
                var end = i;
                while (end > start and ws(s[end - 1])) end -= 1;
                try sc.plain(a, input, start, end, url);
                const hard = i - end >= 2 and s[i - 2] == ' ' and s[i - 1] == ' ';
                const next = lineAt(s, i).next;
                try sc.piece(a, if (hard) .hard_break else .soft_break, input.sub(i, next), url);
                i = next;
                while (i < s.len and ws(s[i])) i += 1;
                start = i;
                continue;
            },
            '`' => {
                const n = run(s, i, ch);
                if (sc.pairs.get(i)) |end| {
                    if (end + n <= s.len) {
                        try sc.plain(a, input, start, i, url);
                        try sc.piece(a, .code, try renderedCode(d, input.sub(i + n, end), table_cell), url);
                        i = end + n;
                        start = i;
                        continue;
                    }
                }
                i += n;
                continue;
            },
            '*', '_', '~' => {
                const n = run(s, i, ch);
                try sc.plain(a, input, start, i, url);
                try sc.delimiter(a, input, s, i, n, floor, url);
                i += n;
                start = i;
                continue;
            },
            '!', '[' => {
                const image = ch == '!' and i + 1 < s.len and s[i + 1] == '[';
                if ((image or ch == '[') and link == null) {
                    if (linkAt(d, s, input, i + @intFromBool(image))) |target| {
                        try sc.plain(a, input, start, i, url);
                        const dest = try unescapeDestination(d, target.destination);
                        if (image or target.label.len() == 0) {
                            try sc.piece(a, if (image) .image else .link, input.sub(target.label.start, target.label.end), dest);
                            i = target.end;
                        } else {
                            link = target;
                            url = dest;
                            floor = sc.pieces.items.len;
                            i = target.label.start;
                        }
                        start = i;
                        continue;
                    }
                }
            },
            '<' => {
                if (link == null) {
                    if (std.mem.findAnyPos(u8, s, i + 1, "> \t\r\n<")) |end| {
                        const target = angleTarget(s[i + 1 .. end]);
                        if (s[end] == '>' and target != .invalid) {
                            try sc.plain(a, input, start, i, url);
                            const label = input.sub(i + 1, end);
                            const dest = if (target == .email) try prefixed(d, "mailto:", d.text(label)) else label;
                            try sc.piece(a, .link, label, dest);
                            i = end + 1;
                            start = i;
                            continue;
                        }
                    }
                }
            },
            '&' => {
                if (entityAt(s[i..])) |e| {
                    try sc.plain(a, input, start, i, url);
                    try sc.piece(a, if (url != null) .link else .text, try appendScalar(d, e.scalar), url);
                    i += e.len;
                    start = i;
                    continue;
                }
            },
            'h', 'w' => {
                if (link == null) {
                    if (bareUrl(s, i)) |end| {
                        try sc.plain(a, input, start, i, url);
                        const label = input.sub(i, end);
                        const dest = if (ch == 'w') try prefixed(d, "http://", d.text(label)) else label;
                        try sc.piece(a, .link, label, dest);
                        i = end;
                        start = i;
                        continue;
                    }
                }
            },
            '@' => {
                if (link == null and i > start and emailLocal(s[i - 1])) {
                    if (emailEnd(s, i)) |end| {
                        var begin = i - 1;
                        while (begin > start and emailLocal(s[begin - 1])) begin -= 1;
                        try sc.plain(a, input, start, begin, url);
                        const label = input.sub(begin, end);
                        try sc.piece(a, .link, label, try prefixed(d, "mailto:", d.text(label)));
                        i = end;
                        start = end;
                        continue;
                    }
                }
            },
            else => {},
        }
        i += 1;
    }
    try sc.plain(a, input, start, i, url);
    var active: Counts = .{};
    for (sc.pieces.items) |piece| {
        active.subtract(piece.closes);
        var span = piece.span;
        if (span.text.range.len() != 0 or (piece.marker == 0 and (span.kind == .image or span.kind == .link))) {
            span.style = active.style();
            if (span.kind == .text) span.kind = if (span.style.strong) .strong else if (span.style.emphasis) .emphasis else if (span.style.strikethrough) .strikethrough else .text;
            try d.span_list.append(a, span);
        }
        active.add(piece.opens);
    }
}

// Unicode 17.0.0, matching the unicode module. From extracted/DerivedGeneralCategory.txt
// (https://www.unicode.org/Public/17.0.0/ucd/): merge adjacent non-ASCII P* and S*
// ranges and store each start and exclusive end for unicode.contains.
const punctuation_bounds = [_]u21{
    0x00a1,  0x00aa,  0x00ab,  0x00ad,  0x00ae,  0x00b2,  0x00b4,  0x00b5,  0x00b6,  0x00b9,  0x00bb,  0x00bc,
    0x00bf,  0x00c0,  0x00d7,  0x00d8,  0x00f7,  0x00f8,  0x02c2,  0x02c6,  0x02d2,  0x02e0,  0x02e5,  0x02ec,
    0x02ed,  0x02ee,  0x02ef,  0x0300,  0x0375,  0x0376,  0x037e,  0x037f,  0x0384,  0x0386,  0x0387,  0x0388,
    0x03f6,  0x03f7,  0x0482,  0x0483,  0x055a,  0x0560,  0x0589,  0x058b,  0x058d,  0x0590,  0x05be,  0x05bf,
    0x05c0,  0x05c1,  0x05c3,  0x05c4,  0x05c6,  0x05c7,  0x05f3,  0x05f5,  0x0606,  0x0610,  0x061b,  0x061c,
    0x061d,  0x0620,  0x066a,  0x066e,  0x06d4,  0x06d5,  0x06de,  0x06df,  0x06e9,  0x06ea,  0x06fd,  0x06ff,
    0x0700,  0x070e,  0x07f6,  0x07fa,  0x07fe,  0x0800,  0x0830,  0x083f,  0x085e,  0x085f,  0x0888,  0x0889,
    0x0964,  0x0966,  0x0970,  0x0971,  0x09f2,  0x09f4,  0x09fa,  0x09fc,  0x09fd,  0x09fe,  0x0a76,  0x0a77,
    0x0af0,  0x0af2,  0x0b70,  0x0b71,  0x0bf3,  0x0bfb,  0x0c77,  0x0c78,  0x0c7f,  0x0c80,  0x0c84,  0x0c85,
    0x0d4f,  0x0d50,  0x0d79,  0x0d7a,  0x0df4,  0x0df5,  0x0e3f,  0x0e40,  0x0e4f,  0x0e50,  0x0e5a,  0x0e5c,
    0x0f01,  0x0f18,  0x0f1a,  0x0f20,  0x0f34,  0x0f35,  0x0f36,  0x0f37,  0x0f38,  0x0f39,  0x0f3a,  0x0f3e,
    0x0f85,  0x0f86,  0x0fbe,  0x0fc6,  0x0fc7,  0x0fcd,  0x0fce,  0x0fdb,  0x104a,  0x1050,  0x109e,  0x10a0,
    0x10fb,  0x10fc,  0x1360,  0x1369,  0x1390,  0x139a,  0x1400,  0x1401,  0x166d,  0x166f,  0x169b,  0x169d,
    0x16eb,  0x16ee,  0x1735,  0x1737,  0x17d4,  0x17d7,  0x17d8,  0x17dc,  0x1800,  0x180b,  0x1940,  0x1941,
    0x1944,  0x1946,  0x19de,  0x1a00,  0x1a1e,  0x1a20,  0x1aa0,  0x1aa7,  0x1aa8,  0x1aae,  0x1b4e,  0x1b50,
    0x1b5a,  0x1b6b,  0x1b74,  0x1b80,  0x1bfc,  0x1c00,  0x1c3b,  0x1c40,  0x1c7e,  0x1c80,  0x1cc0,  0x1cc8,
    0x1cd3,  0x1cd4,  0x1fbd,  0x1fbe,  0x1fbf,  0x1fc2,  0x1fcd,  0x1fd0,  0x1fdd,  0x1fe0,  0x1fed,  0x1ff0,
    0x1ffd,  0x1fff,  0x2010,  0x2028,  0x2030,  0x205f,  0x207a,  0x207f,  0x208a,  0x208f,  0x20a0,  0x20c2,
    0x2100,  0x2102,  0x2103,  0x2107,  0x2108,  0x210a,  0x2114,  0x2115,  0x2116,  0x2119,  0x211e,  0x2124,
    0x2125,  0x2126,  0x2127,  0x2128,  0x2129,  0x212a,  0x212e,  0x212f,  0x213a,  0x213c,  0x2140,  0x2145,
    0x214a,  0x214e,  0x214f,  0x2150,  0x218a,  0x218c,  0x2190,  0x242a,  0x2440,  0x244b,  0x249c,  0x24ea,
    0x2500,  0x2776,  0x2794,  0x2b74,  0x2b76,  0x2c00,  0x2ce5,  0x2ceb,  0x2cf9,  0x2cfd,  0x2cfe,  0x2d00,
    0x2d70,  0x2d71,  0x2e00,  0x2e2f,  0x2e30,  0x2e5e,  0x2e80,  0x2e9a,  0x2e9b,  0x2ef4,  0x2f00,  0x2fd6,
    0x2ff0,  0x3000,  0x3001,  0x3005,  0x3008,  0x3021,  0x3030,  0x3031,  0x3036,  0x3038,  0x303d,  0x3040,
    0x309b,  0x309d,  0x30a0,  0x30a1,  0x30fb,  0x30fc,  0x3190,  0x3192,  0x3196,  0x31a0,  0x31c0,  0x31e6,
    0x31ef,  0x31f0,  0x3200,  0x321f,  0x322a,  0x3248,  0x3250,  0x3251,  0x3260,  0x3280,  0x328a,  0x32b1,
    0x32c0,  0x3400,  0x4dc0,  0x4e00,  0xa490,  0xa4c7,  0xa4fe,  0xa500,  0xa60d,  0xa610,  0xa673,  0xa674,
    0xa67e,  0xa67f,  0xa6f2,  0xa6f8,  0xa700,  0xa717,  0xa720,  0xa722,  0xa789,  0xa78b,  0xa828,  0xa82c,
    0xa836,  0xa83a,  0xa874,  0xa878,  0xa8ce,  0xa8d0,  0xa8f8,  0xa8fb,  0xa8fc,  0xa8fd,  0xa92e,  0xa930,
    0xa95f,  0xa960,  0xa9c1,  0xa9ce,  0xa9de,  0xa9e0,  0xaa5c,  0xaa60,  0xaa77,  0xaa7a,  0xaade,  0xaae0,
    0xaaf0,  0xaaf2,  0xab5b,  0xab5c,  0xab6a,  0xab6c,  0xabeb,  0xabec,  0xfb29,  0xfb2a,  0xfbb2,  0xfbd3,
    0xfd3e,  0xfd50,  0xfd90,  0xfd92,  0xfdc8,  0xfdd0,  0xfdfc,  0xfe00,  0xfe10,  0xfe1a,  0xfe30,  0xfe53,
    0xfe54,  0xfe67,  0xfe68,  0xfe6c,  0xff01,  0xff10,  0xff1a,  0xff21,  0xff3b,  0xff41,  0xff5b,  0xff66,
    0xffe0,  0xffe7,  0xffe8,  0xffef,  0xfffc,  0xfffe,  0x10100, 0x10103, 0x10137, 0x10140, 0x10179, 0x1018a,
    0x1018c, 0x1018f, 0x10190, 0x1019d, 0x101a0, 0x101a1, 0x101d0, 0x101fd, 0x1039f, 0x103a0, 0x103d0, 0x103d1,
    0x1056f, 0x10570, 0x10857, 0x10858, 0x10877, 0x10879, 0x1091f, 0x10920, 0x1093f, 0x10940, 0x10a50, 0x10a59,
    0x10a7f, 0x10a80, 0x10ac8, 0x10ac9, 0x10af0, 0x10af7, 0x10b39, 0x10b40, 0x10b99, 0x10b9d, 0x10d6e, 0x10d6f,
    0x10d8e, 0x10d90, 0x10ead, 0x10eae, 0x10ed0, 0x10ed9, 0x10f55, 0x10f5a, 0x10f86, 0x10f8a, 0x11047, 0x1104e,
    0x110bb, 0x110bd, 0x110be, 0x110c2, 0x11140, 0x11144, 0x11174, 0x11176, 0x111c5, 0x111c9, 0x111cd, 0x111ce,
    0x111db, 0x111dc, 0x111dd, 0x111e0, 0x11238, 0x1123e, 0x112a9, 0x112aa, 0x113d4, 0x113d6, 0x113d7, 0x113d9,
    0x1144b, 0x11450, 0x1145a, 0x1145c, 0x1145d, 0x1145e, 0x114c6, 0x114c7, 0x115c1, 0x115d8, 0x11641, 0x11644,
    0x11660, 0x1166d, 0x116b9, 0x116ba, 0x1173c, 0x11740, 0x1183b, 0x1183c, 0x11944, 0x11947, 0x119e2, 0x119e3,
    0x11a3f, 0x11a47, 0x11a9a, 0x11a9d, 0x11a9e, 0x11aa3, 0x11b00, 0x11b0a, 0x11be1, 0x11be2, 0x11c41, 0x11c46,
    0x11c70, 0x11c72, 0x11ef7, 0x11ef9, 0x11f43, 0x11f50, 0x11fd5, 0x11ff2, 0x11fff, 0x12000, 0x12470, 0x12475,
    0x12ff1, 0x12ff3, 0x16a6e, 0x16a70, 0x16af5, 0x16af6, 0x16b37, 0x16b40, 0x16b44, 0x16b46, 0x16d6d, 0x16d70,
    0x16e97, 0x16e9b, 0x16fe2, 0x16fe3, 0x1bc9c, 0x1bc9d, 0x1bc9f, 0x1bca0, 0x1cc00, 0x1ccf0, 0x1ccfa, 0x1ccfd,
    0x1cd00, 0x1ceb4, 0x1ceba, 0x1ced1, 0x1cee0, 0x1cef1, 0x1cf50, 0x1cfc4, 0x1d000, 0x1d0f6, 0x1d100, 0x1d127,
    0x1d129, 0x1d165, 0x1d16a, 0x1d16d, 0x1d183, 0x1d185, 0x1d18c, 0x1d1aa, 0x1d1ae, 0x1d1eb, 0x1d200, 0x1d242,
    0x1d245, 0x1d246, 0x1d300, 0x1d357, 0x1d6c1, 0x1d6c2, 0x1d6db, 0x1d6dc, 0x1d6fb, 0x1d6fc, 0x1d715, 0x1d716,
    0x1d735, 0x1d736, 0x1d74f, 0x1d750, 0x1d76f, 0x1d770, 0x1d789, 0x1d78a, 0x1d7a9, 0x1d7aa, 0x1d7c3, 0x1d7c4,
    0x1d800, 0x1da00, 0x1da37, 0x1da3b, 0x1da6d, 0x1da75, 0x1da76, 0x1da84, 0x1da85, 0x1da8c, 0x1e14f, 0x1e150,
    0x1e2ff, 0x1e300, 0x1e5ff, 0x1e600, 0x1e95e, 0x1e960, 0x1ecac, 0x1ecad, 0x1ecb0, 0x1ecb1, 0x1ed2e, 0x1ed2f,
    0x1eef0, 0x1eef2, 0x1f000, 0x1f02c, 0x1f030, 0x1f094, 0x1f0a0, 0x1f0af, 0x1f0b1, 0x1f0c0, 0x1f0c1, 0x1f0d0,
    0x1f0d1, 0x1f0f6, 0x1f10d, 0x1f1ae, 0x1f1e6, 0x1f203, 0x1f210, 0x1f23c, 0x1f240, 0x1f249, 0x1f250, 0x1f252,
    0x1f260, 0x1f266, 0x1f300, 0x1f6d9, 0x1f6dc, 0x1f6ed, 0x1f6f0, 0x1f6fd, 0x1f700, 0x1f7da, 0x1f7e0, 0x1f7ec,
    0x1f7f0, 0x1f7f1, 0x1f800, 0x1f80c, 0x1f810, 0x1f848, 0x1f850, 0x1f85a, 0x1f860, 0x1f888, 0x1f890, 0x1f8ae,
    0x1f8b0, 0x1f8bc, 0x1f8c0, 0x1f8c2, 0x1f8d0, 0x1f8d9, 0x1f900, 0x1fa58, 0x1fa60, 0x1fa6e, 0x1fa70, 0x1fa7d,
    0x1fa80, 0x1fa8b, 0x1fa8e, 0x1fac7, 0x1fac8, 0x1fac9, 0x1facd, 0x1fadd, 0x1fadf, 0x1faeb, 0x1faef, 0x1faf9,
    0x1fb00, 0x1fb93, 0x1fb94, 0x1fbf0, 0x1fbfa, 0x1fbfb,
};

test "GFM table column alignments, escaped pipes, inline cells and ragged rows" {
    var d = try parse(std.testing.allocator, "| left | middle | right |\r\n|:--|:-:|--:|\r\n|a\\|b|`c`|**d**|\r\nlast |\n\n# After");
    defer d.deinit();
    try std.testing.expectEqual(@as(usize, 2), d.blocks.len);
    const b = d.blocks[0];
    try std.testing.expectEqual(BlockKind.table, b.kind);
    try std.testing.expectEqualSlices(Alignment, &.{ .left, .center, .right }, b.alignments.slice(d.alignments));
    try std.testing.expectEqual(@as(usize, 3), b.row_count);
    try std.testing.expectEqual(@as(usize, 9), b.cells.len());
    for (d.table_cells, 0..) |c, n| {
        try std.testing.expectEqual(n / 3, c.row);
        try std.testing.expectEqual(n % 3, c.column);
        try std.testing.expectEqual(n < 3, c.header);
    }
    try std.testing.expectEqualStrings("|", d.text(d.spans[d.table_cells[3].spans.start + 1].text));
    try std.testing.expectEqual(InlineKind.code, d.spans[d.table_cells[4].spans.start].kind);
    try std.testing.expectEqual(InlineKind.strong, d.spans[d.table_cells[5].spans.start].kind);
    try std.testing.expectEqual(@as(usize, 0), d.table_cells[8].spans.len());
    try std.testing.expectEqual(BlockKind.heading, d.blocks[1].kind);
}

test "all GitHub alerts, ordinary quote, and nested ordered/unordered checkboxes" {
    var d = try parse(std.testing.allocator, "> [!NOTE]\n> A\n\n> [!TIP]\ntip text\n\n> [!IMPORTANT]\n> C\n\n> [!WARNING]\n> D\n\n> [!CAUTION]\n> E\n\n> quoted\n\n- [ ] first\n  1. [X] second\n      + [x] third\n  - sibling\n- root");
    defer d.deinit();
    try std.testing.expectEqual(@as(usize, 11), d.blocks.len);
    inline for (@typeInfo(Alert).@"enum".field_names, 0..) |field, i| {
        try std.testing.expectEqual(BlockKind.alert, d.blocks[i].kind);
        try std.testing.expectEqual(@as(Alert, @field(Alert, field)), d.blocks[i].alert.?);
    }
    try std.testing.expectEqualStrings("tip text", d.text(d.spans[d.blocks[1].spans.start].text));
    try std.testing.expectEqual(BlockKind.blockquote, d.blocks[5].kind);
    try std.testing.expectEqual(Task.unchecked, d.blocks[6].task);
    try std.testing.expect(d.blocks[7].ordered);
    try std.testing.expectEqual(@as(u32, 1), d.blocks[7].number);
    try std.testing.expectEqual(Task.checked, d.blocks[8].task);
    const depths = [_]usize{ 0, 1, 2, 1, 0 };
    for (depths, d.blocks[6..]) |depth, b| try std.testing.expectEqual(depth, b.indent_depth);
}

test "frontmatter summary and closing fence rules retain the raw body" {
    var d = try parse(std.testing.allocator, "---\ntitle: Demo\n# comment\nitems:\n  - alpha\n---\n~~~~mermaid extra\ngraph TD;\n~~~\n");
    defer d.deinit();
    const f = d.blocks[0];
    try std.testing.expectEqual(BlockKind.frontmatter, f.kind);
    try std.testing.expect(f.closed);
    try std.testing.expectEqual(@as(usize, 2), f.fields.len());
    try std.testing.expectEqualStrings("title", d.text(d.fields[0].key));
    try std.testing.expectEqualStrings("Demo", d.text(d.fields[0].value));
    var code = d.blocks[1];
    try std.testing.expect(code.is_mermaid and !code.closed);
    try std.testing.expectEqualStrings("mermaid", d.text(code.language));
    try std.testing.expectEqualStrings("graph TD;\n~~~\n", d.text(code.raw_code));
    try d.feed("~~~~   \nmore");
    code = d.blocks[1];
    try std.testing.expect(code.closed);
    try std.testing.expectEqualStrings("graph TD;\n~~~\n", d.text(code.raw_code));
    try std.testing.expectEqual(BlockKind.paragraph, d.blocks[2].kind);
}

test "inline styles, code delimiters, links, image and line breaks" {
    var d = try parse(std.testing.allocator, "***bold italic*** ~~gone~~ [**label**](https://host/a(b) \"title\") ![alt](p.png) `` `x` ``\nnext  \nwrapped\\\nline `multi\ncode`");
    defer d.deinit();
    const kinds = [_]InlineKind{ .strong, .text, .strikethrough, .text, .link, .text, .image, .text, .code, .soft_break, .text, .hard_break, .text, .hard_break, .text, .code };
    try std.testing.expectEqual(kinds.len, d.spans.len);
    for (kinds, d.spans) |kind, span| try std.testing.expectEqual(kind, span.kind);
    try std.testing.expect(d.spans[0].style.emphasis and d.spans[0].style.strong);
    try std.testing.expect(d.spans[4].style.strong);
    try std.testing.expectEqualStrings("label", d.text(d.spans[4].text));
    try std.testing.expectEqualStrings("https://host/a(b)", d.text(d.spans[4].url.?));
    try std.testing.expectEqualStrings("alt", d.text(d.spans[6].text));
    try std.testing.expectEqualStrings("p.png", d.text(d.spans[6].url.?));
    try std.testing.expectEqualStrings("`x`", d.text(d.spans[8].text));
    try std.testing.expectEqualStrings("multi code", d.text(d.spans[15].text));
}

fn expectInlineSpans(source: []const u8, expected: []const struct { InlineKind, []const u8 }) !void {
    var d = try parse(std.testing.allocator, source);
    defer d.deinit();
    try std.testing.expectEqual(expected.len, d.spans.len);
    for (expected, d.spans) |want, span| {
        try std.testing.expectEqual(want[0], span.kind);
        try std.testing.expectEqualStrings(want[1], d.text(span.text));
    }
}

test "CommonMark flank classes distinguish punctuation and symbols from neighboring categories" {
    for ([_]u21{ '\t', '\n', '\x0c', '\r', ' ', 0xa0, 0x1680, 0x2007, 0x202f, 0x3000 }) |cp| {
        try std.testing.expectEqual(FlankClass.whitespace, flankClass(cp));
    }
    for ([_]u21{
        '$',
        '©',
        '×',
        '«',
        '“',
        '’',
        '—',
        '…',
        '€',
        '∑',
        '、',
        '。',
        '「',
        '》',
        '】',
        '（',
        '）',
        '，',
        '：',
        '；',
        '！',
        '？',
        '￦',
        0xfe30,
        0xfe6b,
        0x1f600,
    }) |cp| try std.testing.expectEqual(FlankClass.punctuation, flankClass(cp));
    for ([_]u21{
        'é',
        'β',
        'я',
        'א',
        'ش',
        '中',
        'あ',
        'カ',
        '한',
        '9',
        '３',
        '٩',
        '々',
        '〇',
        0x0301,
        0x20dd,
        0x302a,
        0xff9e,
        0x200d,
        0xfe53,
        0xffe7,
        0x0b,
        0x85,
        0x2028,
        0x2029,
    }) |cp| try std.testing.expectEqual(FlankClass.other, flankClass(cp));
}

test "Unicode flanking renders Chinese emphasis, strong and strikethrough" {
    try expectInlineSpans("正文支持 **粗体 (Semibold)**、*真正斜体 (True Italic)*、", &.{
        .{ .text, "正文支持 " },
        .{ .strong, "粗体 (Semibold)" },
        .{ .text, "、" },
        .{ .emphasis, "真正斜体 (True Italic)" },
        .{ .text, "、" },
    });
    try expectInlineSpans("**关键点（说明）**：内容", &.{
        .{ .strong, "关键点（说明）" },
        .{ .text, "：内容" },
    });
    try expectInlineSpans("测试**加粗**效果", &.{
        .{ .text, "测试" },
        .{ .strong, "加粗" },
        .{ .text, "效果" },
    });
    try expectInlineSpans("~~旧版 (v1)~~、", &.{
        .{ .strikethrough, "旧版 (v1)" },
        .{ .text, "、" },
    });
    try expectInlineSpans("测试\u{a0}**“引用”**\u{3000}效果", &.{
        .{ .text, "测试\u{a0}" },
        .{ .strong, "“引用”" },
        .{ .text, "\u{3000}效果" },
    });
    try expectInlineSpans("（_斜体_）", &.{
        .{ .text, "（" },
        .{ .emphasis, "斜体" },
        .{ .text, "）" },
    });
    try expectInlineSpans("🌕_月_🌑", &.{
        .{ .text, "🌕" },
        .{ .emphasis, "月" },
        .{ .text, "🌑" },
    });
}

test "intraword underscores and punctuation against letters preserve literal delimiters" {
    for ([_][]const u8{
        "foo_bar_baz",
        "中文_斜体_",
        "测试**“引用”**效果",
        "测试**（括号内加粗）**效果",
    }) |source| {
        var d = try parse(std.testing.allocator, source);
        defer d.deinit();
        var rest = source;
        for (d.spans) |span| {
            try std.testing.expectEqual(InlineKind.text, span.kind);
            const bytes = d.text(span.text);
            try std.testing.expect(std.mem.startsWith(u8, rest, bytes));
            rest = rest[bytes.len..];
        }
        try std.testing.expectEqual(0, rest.len);
    }
}

test "malformed UTF-8 flanking asterisks preserves source bytes" {
    try expectInlineSpans("中\x80*(!)*\xf0\x9f", &.{
        .{ .text, "中\x80" },
        .{ .emphasis, "(!)" },
        .{ .text, "\xf0\x9f" },
    });
    try expectInlineSpans("\x80\x80\x80\x80\x80*(!)*\xed\xa0\x80", &.{
        .{ .text, "\x80\x80\x80\x80\x80" }, .{ .emphasis, "(!)" }, .{ .text, "\xed\xa0\x80" },
    });
}

test "incomplete inline markers and a partial delimiter row preserve visible source" {
    var d = Document.init(std.testing.allocator);
    defer d.deinit();
    try d.feed("a | b\n:-- | :");
    try std.testing.expectEqual(BlockKind.paragraph, d.blocks[0].kind);
    try d.feed("-:\n| **pending `code |");
    try std.testing.expectEqual(BlockKind.table, d.blocks[0].kind);
    const cell = d.table_cells[2];
    var visible: List(u8) = .empty;
    defer visible.deinit(std.testing.allocator);
    for (cell.spans.slice(d.spans)) |span| try visible.appendSlice(std.testing.allocator, d.text(span.text));
    try std.testing.expectEqualStrings("**pending `code", visible.items);
    try d.feed(" finish|");
    try std.testing.expectEqualStrings("finish", d.text(d.table_cells[3].text));
}

test "bytewise streaming equals whole input across UTF-8, CRLF and reclassified blocks" {
    const sample = "---\r\ntitle: 样本\r\n---\r\n# header\r\n\r\npara **bold**\r\n===\r\n\r\n| x | y |\r\n|---|:--:|\r\n|中|β|\r\n\r\n> [!NOTE]\r\n> hi\r\n\r\n- [x] a\r\n  - b\r\n\r\n```zig\r\nx\r\n```\r\n\r\n---\n";
    var expected = try parse(std.testing.allocator, sample);
    defer expected.deinit();
    var d = Document.init(std.testing.allocator);
    defer d.deinit();
    for (sample, 0..) |_, i| try d.feed(sample[i..][0..1]);
    try std.testing.expectEqual(expected.sourceSignature(), d.sourceSignature());
    try std.testing.expectEqualSlices(Block, expected.blocks, d.blocks);
    try std.testing.expectEqualSlices(InlineSpan, expected.spans, d.spans);
    try std.testing.expectEqualSlices(TableCell, expected.table_cells, d.table_cells);
    try std.testing.expectEqualSlices(Alignment, expected.alignments, d.alignments);
    try std.testing.expectEqualSlices(Field, expected.fields, d.fields);
    try std.testing.expectEqualStrings(expected.joined.items, d.joined.items);
}

test "a bulk Markdown load has exact source capacity and survives reloading and resuming" {
    const t = std.testing;
    const source = try t.allocator.alloc(u8, 64 * 1024 + 3);
    defer t.allocator.free(source);
    @memset(source, 'a');
    var doc = try parse(t.allocator, source);
    defer doc.deinit();
    try t.expectEqual(source.len, doc.bytes.capacity);
    var owned = try parseOwned(t.allocator, try t.allocator.dupe(u8, source));
    defer owned.deinit();
    try owned.feed("");
    try t.expectEqual(doc.sourceSignature(), owned.sourceSignature());
    source[source.len / 3] = 'b';
    var edited = try parse(t.allocator, source);
    defer edited.deinit();
    try t.expectEqual(edited.blocks.len, doc.blocks.len);
    try t.expect(edited.sourceSignature() != doc.sourceSignature());
    const sig = doc.sourceSignature();
    try doc.feed(" next");
    try owned.feed(" n");
    try owned.feed("ext");
    try t.expect(doc.sourceSignature() != sig);
    try t.expectEqual(owned.sourceSignature(), doc.sourceSignature());
}

test "GFM literal autolinks and angle autolinks keep balanced punctuation" {
    try expectInlineSpans("\\、 (https://example.org/文。)", &.{
        .{ .text, "\\、 (" },
        .{ .link, "https://example.org/文。" },
        .{ .text, ")" },
    });
    var d = try parse(std.testing.allocator, "(https://host/a(b)), www.example.org. mail me+1@host.test or <a@b.net> and <git+ssh://host/a>");
    defer d.deinit();
    const labels = [_][]const u8{ "https://host/a(b)", "www.example.org", "me+1@host.test", "a@b.net", "git+ssh://host/a" };
    const urls = [_][]const u8{ "https://host/a(b)", "http://www.example.org", "mailto:me+1@host.test", "mailto:a@b.net", "git+ssh://host/a" };
    var i: usize = 0;
    for (d.spans) |sp| {
        if (sp.kind != .link) continue;
        try std.testing.expect(i < labels.len);
        try std.testing.expectEqualStrings(labels[i], d.text(sp.text));
        try std.testing.expectEqualStrings(urls[i], d.text(sp.url.?));
        i += 1;
    }
    try std.testing.expectEqual(labels.len, i);
}

test "forward, collapsed and shortcut link and image references update previous blocks" {
    var d = Document.init(std.testing.allocator);
    defer d.deinit();
    try d.feed("See [docs][KeY  ID], ![cat][], and [guide].\n\n");
    try std.testing.expectEqual(@as(usize, 1), d.blocks.len);
    for (d.spans) |s| try std.testing.expect(s.url == null);
    const defs = "[key id]: https://host/do\n[cat]:\n  <img/a b.png>\n[guide]: /guide \"Title\"\n[key id]: /ignored\n";
    for (defs, 0..) |_, i| try d.feed(defs[i..][0..1]);
    try std.testing.expectEqual(@as(usize, 1), d.blocks.len);
    const labels = [_][]const u8{ "docs", "cat", "guide" };
    const urls = [_][]const u8{ "https://host/do", "img/a b.png", "/guide" };
    var count: usize = 0;
    for (d.spans) |s| if (s.url) |url| {
        try std.testing.expectEqualStrings(labels[count], d.text(s.text));
        try std.testing.expectEqualStrings(urls[count], d.text(url));
        try std.testing.expectEqual(if (count == 1) InlineKind.image else InlineKind.link, s.kind);
        count += 1;
    };
    try std.testing.expectEqual(labels.len, count);
    try d.feed("\n```md\n[hidden]: /wrong\n```\n\n[hidden]");
    for (d.blocks[d.blocks.len - 1].spans.slice(d.spans)) |span| try std.testing.expect(span.url == null);
}

test "code in link labels can contain unmatched brackets and escaped tick prefixes" {
    var d = try parse(std.testing.allocator, "[see `]` and `[`](url) \\``x` and `y\\`");
    defer d.deinit();
    const expected = [_][]const u8{ "see ", "]", " and ", "[", " ", "`", "x", " and ", "y\\" };
    try std.testing.expectEqual(expected.len, d.spans.len);
    for (d.spans, expected, 0..) |s, txt, i| {
        try std.testing.expectEqualStrings(txt, d.text(s.text));
        if (i < 4) try std.testing.expectEqualStrings("url", d.text(s.url.?));
    }
    try std.testing.expectEqual(InlineKind.code, d.spans[1].kind);
    try std.testing.expectEqual(InlineKind.code, d.spans[3].kind);
    try std.testing.expectEqual(InlineKind.code, d.spans[6].kind);
}

test "explicit destinations decode escapes and numeric character references" {
    var d = try parse(std.testing.allocator, "[&#x4e2d;](https://host/a\\(b\\)?x=1&amp;y=2)");
    defer d.deinit();
    try std.testing.expectEqual(@as(usize, 1), d.spans.len);
    try std.testing.expectEqual(InlineKind.link, d.spans[0].kind);
    try std.testing.expectEqualStrings("中", d.text(d.spans[0].text));
    try std.testing.expectEqualStrings("https://host/a(b)?x=1&y=2", d.text(d.spans[0].url.?));
}

test "setext and ATX headings, horizontal rules and indented code" {
    var d = try parse(std.testing.allocator, "---\n\n###### Six ###\n\nOne\n==\n\nTwo\n--\n\n    block\n    line\n");
    defer d.deinit();
    try std.testing.expectEqual(@as(usize, 5), d.blocks.len);
    try std.testing.expectEqual(BlockKind.thematic_break, d.blocks[0].kind);
    try std.testing.expectEqualStrings("Six", d.text(d.spans[d.blocks[1].spans.start].text));
    try std.testing.expectEqual(@as(u8, 6), d.blocks[1].level);
    try std.testing.expectEqual(@as(u8, 1), d.blocks[2].level);
    try std.testing.expectEqual(@as(u8, 2), d.blocks[3].level);
    try std.testing.expectEqualStrings("block\nline\n", d.text(d.blocks[4].raw_code));
}

test "streamed table retains committed rows and normalizes escaped pipes inside code" {
    var d = Document.init(std.testing.allocator);
    defer d.deinit();
    try d.feed("| a | b |\n|---|---|\n");
    for (0..40) |_| try d.feed("|`a\\|b`|~~xy~~|\n");
    try d.feed("#");
    try d.feed("tag|last");
    const b = d.blocks[0];
    try std.testing.expectEqual(@as(usize, 42), b.row_count);
    try std.testing.expectEqualStrings("a|b", d.text(d.spans[d.table_cells[2].spans.start].text));
    try std.testing.expectEqualStrings("last", d.text(d.table_cells[83].text));
}

fn allocationCase(a: Allocator) !void {
    var d = Document.init(a);
    defer d.deinit();
    for ([_][]const u8{
        "---\nk: v\n---\n# [h][r]\n\n",
        "|a|b|\n|-|-|\n|[`x`](url)|**c**|\n",
        "|`\\|\n",
        "`|<me@host.test>|\n\n",
        "> [!TIP]\n> use this\n\n- [x] www.host.test\n",
        "\n```zig\nraw",
        "\n```\n",
        "[r]: https://host/r?x=1&amp;y=2\n",
    }) |chunk| try d.feed(chunk);
}
fn parseOwnedCase(a: Allocator) !void {
    const source = "# Heading\n\nFirst **paragraph** with a [link](https://example.test).\n\n" ++
        "~~~zig\nconst x = 42;\n~~~\n";
    const bytes = try a.dupe(u8, source);
    var doc = try parseOwned(a, bytes);
    defer doc.deinit();
    try std.testing.expect(doc.source.ptr == bytes.ptr);
    try std.testing.expectEqualStrings(source, doc.source);
    try std.testing.expectEqual(3, doc.blocks.len);
    try std.testing.expect(doc.retainedBytes() >= source.len);
}

test "preprocessed Markdown transfers its source once and unwinds all failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, parseOwnedCase, .{});
}

fn staticIndexCase(a: Allocator) !void {
    const t = std.testing;
    const source = "> 测试 **bold**\n\n[link][ref]\n\n[ref]: https://example.test\n\n|a|b|\n|-|-|\n|1|2|\n";
    const input = try a.dupe(u8, source);
    defer a.free(input);
    var index = try StaticIndex.init(a, input);
    defer index.deinit();
    @memset(input, 'x');
    try t.expect(index.matches(source) and !index.matches(input));
    try t.expect(index.data.source.len == 0 and index.data.bytes.capacity == 0);
    try t.expect(index.data.lookup.capacity() == 0);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const view = try index.view(arena.allocator(), source);
    var owned = try parse(a, source);
    defer owned.deinit();
    try t.expectEqualSlices(Block, owned.blocks, view.blocks);
    try t.expectEqualSlices(TableCell, owned.table_cells, view.table_cells);
    try t.expectEqualSlices(InlineSpan, owned.spans, view.spans);
    for (view.spans) |span| {
        try t.expectEqualStrings(owned.text(span.text), view.text(span.text));
        if (span.url) |url| try t.expectEqualStrings(owned.text(url), view.text(url));
    }
}

test "settled indexes rebind offsets, preserve generated text and unwind allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, staticIndexCase, .{});
}

test "settled table links keep the definition key across promotion and invalidate it on replacement" {
    const t = std.testing;
    const table = "|name|value|\n|---|---|\n|a|[link][ref]|\n\n";
    const first = table ++ "[ref]: https://example.test/a\n\n";
    var doc = try parse(t.allocator, first);
    var index = StaticIndex.take(&doc);
    defer index.deinit();
    const sig = index.data.reference_signature;
    try t.expect(sig != 0 and index.data.definitions.capacity == 0);
    var stream = try parse(t.allocator, table);
    defer stream.deinit();
    try t.expectEqual(0, stream.reference_signature);
    try stream.feed(first[table.len..]);
    try t.expectEqual(sig, stream.reference_signature);
    try stream.feed("Unrelated tail.");
    try t.expectEqual(sig, stream.reference_signature);
    var changed = try StaticIndex.init(t.allocator, table ++ "[ref]: https://example.test/b\n\n");
    defer changed.deinit();
    try t.expect(changed.data.reference_signature != sig);
}

test "Markdown ranges reject unrepresentable offsets without truncating" {
    const t = std.testing;
    try t.expect(@sizeOf(InlineSpan) <= 32);
    try t.expect(@sizeOf(Block) <= 104);
    try t.expect(@sizeOf(TableCell) <= 32);
    const limit = std.math.maxInt(u32);
    const last = try Range.checked(limit - 32, limit);
    try t.expectEqual(32, last.len());
    if (@bitSizeOf(usize) > 32) try t.expectError(error.OutOfMemory, Range.checked(limit, limit + 1));
}

test "a settled document can return spare pages in place and resume streaming" {
    const t = std.testing;
    const text = "## Heading\n\nText **bold** [ref][a]\n\n";
    const tail = "[a]: https://example.test\n\n末尾\n";
    var d = Document.init(std.heap.page_allocator);
    defer d.deinit();
    inline for (.{ "bytes", "block_list", "span_list" }) |name| {
        const list = &@field(d, name);
        try list.ensureTotalCapacityPrecise(d.allocator, (128 << 10) / @sizeOf(@TypeOf(list.items[0])));
    }
    try d.feed(text);
    const source = d.source;
    const blocks = d.blocks;
    const spans = d.spans;
    const before = d.retainedBytes();
    d.releaseScratch();
    try t.expect(d.retainedBytes() + 3 * 64 * 1024 < before);
    try t.expect(source.ptr == d.bytes.items.ptr and blocks.ptr == d.block_list.items.ptr and spans.ptr == d.span_list.items.ptr);
    try t.expectEqualStrings(text, source);
    try d.feed(tail);
    var full = try parse(t.allocator, text ++ tail);
    defer full.deinit();
    try t.expectEqual(full.sourceSignature(), d.sourceSignature());
    try t.expectEqualSlices(Block, full.blocks, d.blocks);
    try t.expectEqualSlices(InlineSpan, full.spans, d.spans);
}

test "all parser allocation failures release partial document and scratch buffers" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationCase, .{});
}

test "malformed delimiter and link runs agree across chunk boundaries" {
    const marks = "*__ ~~` `` \\//`( ) ] [ : | \r\n\n abc # > - ~~ [!TIP]  \n   ";
    var bytes: [241]u8 = undefined;
    var seed: u32 = 378;
    for (0..55) |_| {
        for (&bytes) |*c| {
            seed = seed *% 1664525 +% 1013904223;
            c.* = marks[(seed >> 9) % marks.len];
        }
        var d = Document.init(std.testing.allocator);
        defer d.deinit();
        var off: usize = 0;
        while (off < bytes.len) {
            const end = @min(off + 1 + (bytes[off] % 7), bytes.len);
            try d.feed(bytes[off..end]);
            off = end;
        }
        var whole = try parse(std.testing.allocator, &bytes);
        defer whole.deinit();
        try std.testing.expectEqualSlices(Block, whole.blocks, d.blocks);
        try std.testing.expectEqualSlices(InlineSpan, whole.spans, d.spans);
        try std.testing.expectEqualStrings(whole.joined.items, d.joined.items);
    }
}
