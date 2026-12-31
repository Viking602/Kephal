//! Runtime C bindings for libghostty-vt. Each TerminalVT and its calls belong
//! to a single thread at a time. Snapshots own all text and survive close().
//! Unix callers link libc (and libdl on systems where it is separate).
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

pub const Library = struct {
    handle: *anyopaque,

    extern "kernel32" fn LoadLibraryW([*:0]const u16) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn GetProcAddress(*anyopaque, [*:0]const u8) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn FreeLibrary(*anyopaque) callconv(.winapi) i32;
    extern "c" fn dlopen([*:0]const u8, c_int) ?*anyopaque;
    extern "c" fn dlsym(*anyopaque, [*:0]const u8) ?*anyopaque;
    extern "c" fn dlclose(*anyopaque) c_int;

    pub fn open(path: []const u8) !Library {
        if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
        const a = std.heap.page_allocator;
        if (builtin.os.tag == .windows) {
            const w = try std.unicode.wtf8ToWtf16LeAllocZ(a, path);
            defer a.free(w);
            return .{ .handle = LoadLibraryW(w.ptr) orelse return error.LibraryNotFound };
        }
        const z = try a.dupeSentinel(u8, path, 0);
        defer a.free(z);
        return .{ .handle = dlopen(z.ptr, 2) orelse return error.LibraryNotFound }; // RTLD_NOW
    }

    pub fn symbol(self: Library, comptime T: type, name: [:0]const u8) !T {
        const address = if (builtin.os.tag == .windows) GetProcAddress(self.handle, name.ptr) else dlsym(self.handle, name.ptr);
        return @ptrCast(@alignCast(address orelse return error.MissingSymbol));
    }

    pub fn close(self: Library) void {
        if (builtin.os.tag == .windows) {
            _ = FreeLibrary(self.handle);
        } else {
            _ = dlclose(self.handle);
        }
    }
};

const Handle = *anyopaque;
const Result = c_int;
const Create = *const fn (?*const anyopaque, *Handle) callconv(.c) Result;
const Destroy = *const fn (Handle) callconv(.c) void;
const Get = *const fn (Handle, c_int, *anyopaque) callconv(.c) Result;

const Api = struct {
    type_json: *const fn () callconv(.c) ?[*:0]const u8,
    terminal_new: *const fn (?*const anyopaque, *Handle, u16, u16) callconv(.c) Result,
    terminal_free: Destroy,
    terminal_resize: *const fn (Handle, u16, u16, u32, u32) callconv(.c) Result,
    terminal_vt_write: *const fn (Handle, [*]const u8, usize) callconv(.c) void,
    terminal_get: Get,
    render_state_new: Create,
    render_state_free: Destroy,
    render_state_update: *const fn (Handle, Handle) callconv(.c) Result,
    render_state_clean: *const fn (Handle) callconv(.c) Result,
    render_state_get: Get,
    render_state_row_iterator_new: Create,
    render_state_row_iterator_free: Destroy,
    render_state_row_iterator_next: *const fn (Handle) callconv(.c) bool,
    render_state_row_get: Get,
    render_state_row_cells_new: Create,
    render_state_row_cells_free: Destroy,
    render_state_row_cells_select: *const fn (Handle, u16) callconv(.c) Result,
    render_state_row_cells_get: Get,
    cell_get_multi: *const fn (u64, usize, [*]const c_int, [*]const *anyopaque, ?*usize) callconv(.c) Result,

    fn load(lib: Library) !Api {
        var api: Api = undefined;
        inline for (@typeInfo(Api).@"struct".field_names, @typeInfo(Api).@"struct".field_types) |name, T| {
            @field(api, name) = try lib.symbol(T, "ghostty_" ++ name);
        }
        try checkManifest(std.mem.span(api.type_json() orelse return error.IncompatibleAbi));
        return api;
    }
};

fn ok(rc: Result) !void {
    return switch (rc) {
        0 => {},
        -1 => error.OutOfMemory,
        -2 => error.InvalidValue,
        -3 => error.OutOfSpace,
        -4 => error.NoValue,
        -5 => error.NativeIoError,
        -6 => error.LimitExceeded,
        -7 => error.Rejected,
        else => error.NativeError,
    };
}

const Rgb = extern struct { r: u8, g: u8, b: u8 };
const RawString = extern struct { ptr: ?[*]const u8, len: usize };
const CellsView = extern struct { ptr: ?[*]const u64, len: usize };
const Scrollbar = extern struct { total: u64, offset: u64, len: u64 };
const RawCursor = extern struct {
    size: usize = @sizeOf(RawCursor),
    viewport_has_value: bool = false,
    viewport_x: u16 = 0,
    viewport_y: u16 = 0,
    wide_tail: bool = false,
    visible: bool = false,
    blinking: bool = false,
    password_input: bool = false,
    visual_style: c_int = 0,
};
const StyleColor = extern struct { tag: c_int, value: u64 };
const RawStyle = extern struct {
    size: usize = @sizeOf(RawStyle),
    fg_color: StyleColor = undefined,
    bg_color: StyleColor = undefined,
    underline_color: StyleColor = undefined,
    bold: bool = false,
    italic: bool = false,
    faint: bool = false,
    blink: bool = false,
    inverse: bool = false,
    invisible: bool = false,
    strikethrough: bool = false,
    overline: bool = false,
    underline: c_int = 0,
};

const RenderKey = enum(c_int) { COLS = 1, ROWS = 2, DIRTY = 3, ROW_ITERATOR = 4, COLOR_BACKGROUND = 5, COLOR_FOREGROUND = 6, CURSOR = 18 };
const RowKey = enum(c_int) { DIRTY = 1, CELLS = 3, CELLS_RAW = 5 };
const RowCellKey = enum(c_int) { STYLE = 2, GRAPHEMES_LEN = 3, GRAPHEMES_BUF = 4, BG_COLOR = 5, FG_COLOR = 6 };
const CellKey = enum(c_int) { CODEPOINT = 1, CONTENT_TAG = 2, WIDE = 3, HAS_STYLING = 5 };
const TermKey = enum(c_int) { SCROLLBAR = 9, TITLE = 12 };
const ContentTag = enum(c_int) { CODEPOINT = 0, CODEPOINT_GRAPHEME = 1, BG_COLOR_PALETTE = 2, BG_COLOR_RGB = 3 };
const Dirty = enum(c_int) { FALSE = 0, PARTIAL = 1, FULL = 2 };

fn property(obj: std.json.Value, key: []const u8) !std.json.Value {
    if (obj != .object) return error.IncompatibleAbi;
    return obj.object.get(key) orelse error.IncompatibleAbi;
}

fn requireInt(obj: std.json.Value, key: []const u8, expected: i64) !void {
    const v = try property(obj, key);
    if (v != .integer or v.integer != expected) return error.IncompatibleAbi;
}

fn layout(types: std.json.Value, name: []const u8, comptime T: type) !void {
    const ty = try property(types, name);
    try requireInt(ty, "size", @sizeOf(T));
    try requireInt(ty, "align", @alignOf(T));
    const fields = try property(ty, "fields");
    inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types) |n, F| {
        const desc = try property(fields, n);
        try requireInt(desc, "offset", @offsetOf(T, n));
        try requireInt(desc, "size", @sizeOf(F));
    }
}

fn enumValues(types: std.json.Value, name: []const u8, comptime T: type) !void {
    const ty = try property(types, name);
    // Width is narrowed only after reading GhosttyCellWide into a C int.
    try requireInt(ty, "size", @sizeOf(if (T == Width) c_int else T));
    const values = try property(ty, "values");
    inline for (@typeInfo(T).@"enum".field_names) |n| {
        try requireInt(values, n, @backingInt(@field(T, n)));
    }
}

// The 0.1 development builds can share a version string across ABI changes.
// Validate the subset this reader actually passes through the C boundary.
fn checkManifest(bytes: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const m = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), bytes, .{});
    try requireInt(m, "schema", 1);
    try requireInt(try property(m, "abi"), "pointer_size", @sizeOf(usize));
    const types = try property(m, "types");
    try layout(types, "GhosttyColorRgb", Rgb);
    try layout(types, "GhosttyString", RawString);
    try layout(types, "GhosttyCellsView", CellsView);
    try layout(types, "GhosttyTerminalScrollbar", Scrollbar);
    try layout(types, "GhosttyRenderStateCursor", RawCursor);
    try layout(types, "GhosttyStyle", RawStyle);
    try layout(types, "GhosttyStyleColor", StyleColor);
    try requireInt(try property(types, "GhosttyCell"), "size", @sizeOf(u64));
    try enumValues(types, "GhosttyRenderStateData", RenderKey);
    try enumValues(types, "GhosttyRenderStateRowData", RowKey);
    try enumValues(types, "GhosttyRenderStateRowCellsData", RowCellKey);
    try enumValues(types, "GhosttyCellData", CellKey);
    try enumValues(types, "GhosttyTerminalData", TermKey);
    try enumValues(types, "GhosttyCellContentTag", ContentTag);
    try enumValues(types, "GhosttyRenderStateDirty", Dirty);
    try enumValues(types, "GhosttyCellWide", Width);
    try enumValues(types, "GhosttyRenderStateCursorVisualStyle", CursorShape);
}

pub const Rgba = struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8 = 255,
    fn from(rgb: Rgb) Rgba {
        return .{ .r = rgb.r, .g = rgb.g, .b = rgb.b };
    }
};
pub const Width = enum(u8) { NARROW = 0, WIDE = 1, SPACER_TAIL = 2, SPACER_HEAD = 3 };
pub const CursorShape = enum(c_int) { BAR = 0, BLOCK = 1, UNDERLINE = 2, BLOCK_HOLLOW = 3 };
pub const Cursor = struct {
    x: u16,
    y: u16,
    in_view: bool,
    visible: bool,
    blinking: bool,
    wide_tail: bool,
    shape: CursorShape,
};
pub const Attributes = bitpack struct {
    bold: bool = false,
    italic: bool = false,
    dim: bool = false,
    underline: bool = false,
    strikethrough: bool = false,
    inverse: bool = false,
    invisible: bool = false,
    blink: bool = false,
    overline: bool = false,
};
pub const Cell = struct {
    codepoint: u32 = 0,
    width: Width = .NARROW,
    /// Palette-resolved RGBA before applying inverse video.
    fg: Rgba,
    bg: Rgba,
    attrs: Attributes = .{},
    has_cluster: bool = false,
};

pub const Grid = struct {
    arena: std.heap.ArenaAllocator,
    cols: u16 = 0,
    rows: u16 = 0,
    cells: []const Cell = &.{},
    // The cell array never moves. Pay for a slice only on cells containing
    // multiple codepoints, keeping the common case at 16 bytes per cell.
    clusters: std.AutoHashMapUnmanaged(*const Cell, []const u32) = .empty,
    cursor: Cursor = .{ .x = 0, .y = 0, .in_view = false, .visible = false, .blinking = false, .wide_tail = false, .shape = .BLOCK },
    /// Row y is dirty when bit (y % 64) in word (y / 64) is set.
    dirty_rows: []const u64 = &.{},
    /// Absolute history row of the top of the viewport.
    scrollback_offset: u64 = 0,
    total_rows: u64 = 0,
    title: []const u8 = "",

    pub fn init(a: Allocator) Grid {
        return .{ .arena = std.heap.ArenaAllocator.init(a) };
    }
    pub fn deinit(self: *Grid) void {
        self.clusters.deinit(self.arena.child_allocator);
        self.arena.child_allocator.free(self.cells);
        self.arena.deinit();
        self.* = undefined;
    }
    pub fn at(self: *const Grid, x: usize, y: usize) ?*const Cell {
        if (x >= self.cols or y >= self.rows) return null;
        return &self.cells[y * @as(usize, self.cols) + x];
    }
    /// Pass a cell borrowed from this grid. Includes the base codepoint and
    /// returns an empty slice for blank cells and wide-character spacers.
    pub fn grapheme(self: *const Grid, cell: *const Cell) []const u32 {
        if (cell.has_cluster) return self.clusters.get(cell).?;
        return if (cell.codepoint == 0) &.{} else @as(*const [1]u32, &cell.codepoint);
    }
    pub fn rowDirty(self: *const Grid, y: usize) bool {
        return y < self.rows and (self.dirty_rows[y / 64] & (@as(u64, 1) << @intCast(y % 64))) != 0;
    }
};

pub const TerminalVT = struct {
    lib: Library,
    api: Api,
    term: Handle,
    render: Handle,
    rows_iter: Handle,
    cells_iter: Handle,

    pub fn open(dll_path: []const u8, cols: u16, rows: u16) !TerminalVT {
        if (cols == 0 or rows == 0) return error.InvalidSize;
        const lib = try Library.open(dll_path);
        errdefer lib.close();
        const api = try Api.load(lib);
        var term: Handle = undefined;
        try ok(api.terminal_new(null, &term, cols, rows));
        errdefer api.terminal_free(term);
        var render: Handle = undefined;
        try ok(api.render_state_new(null, &render));
        errdefer api.render_state_free(render);
        var iter: Handle = undefined;
        try ok(api.render_state_row_iterator_new(null, &iter));
        errdefer api.render_state_row_iterator_free(iter);
        var cells: Handle = undefined;
        try ok(api.render_state_row_cells_new(null, &cells));
        return .{ .lib = lib, .api = api, .term = term, .render = render, .rows_iter = iter, .cells_iter = cells };
    }

    pub fn close(self: *TerminalVT) void {
        self.api.render_state_row_cells_free(self.cells_iter);
        self.api.render_state_row_iterator_free(self.rows_iter);
        self.api.render_state_free(self.render);
        self.api.terminal_free(self.term);
        self.lib.close();
        self.* = undefined;
    }

    pub fn resize(self: *TerminalVT, cols: u16, rows: u16) !void {
        if (cols == 0 or rows == 0) return error.InvalidSize;
        try ok(self.api.terminal_resize(self.term, cols, rows, 1, 1));
    }

    pub fn feed(self: *TerminalVT, bytes: []const u8) void {
        if (bytes.len > 0) self.api.terminal_vt_write(self.term, bytes.ptr, bytes.len);
    }

    /// Caller owns the returned grid. Dirty bits are relative to the most
    /// recent successful snapshot on this TerminalVT.
    pub fn snapshotGrid(self: *TerminalVT, allocator: Allocator) !Grid {
        var grid = Grid.init(allocator);
        errdefer grid.deinit();
        try ok(self.api.render_state_update(self.render, self.term));
        try self.copyFrame(&grid);
        try ok(self.api.render_state_clean(self.render));
        return grid;
    }

    /// Atomically replace a grid previously made by Grid.init or snapshotGrid.
    pub fn snapshot(self: *TerminalVT, out: *Grid) !void {
        const next = try self.snapshotGrid(out.arena.child_allocator);
        out.deinit();
        out.* = next;
    }

    fn get(self: *TerminalVT, key: RenderKey, out: *anyopaque) !void {
        try ok(self.api.render_state_get(self.render, @backingInt(key), out));
    }
    fn row(self: *TerminalVT, key: RowKey, out: *anyopaque) !void {
        try ok(self.api.render_state_row_get(self.rows_iter, @backingInt(key), out));
    }
    fn getCell(self: *TerminalVT, key: RowCellKey, out: *anyopaque) !void {
        try ok(self.api.render_state_row_cells_get(self.cells_iter, @backingInt(key), out));
    }
    fn color(self: *TerminalVT, key: RowCellKey, fallback: Rgba) !Rgba {
        var rgb: Rgb = undefined;
        const rc = self.api.render_state_row_cells_get(self.cells_iter, @backingInt(key), &rgb);
        if (rc == -2) return fallback; // No explicit color on this cell.
        try ok(rc);
        return Rgba.from(rgb);
    }

    fn copyFrame(self: *TerminalVT, grid: *Grid) !void {
        const a = grid.arena.allocator();
        try self.get(.COLS, &grid.cols);
        try self.get(.ROWS, &grid.rows);
        var cur: RawCursor = .{};
        try self.get(.CURSOR, &cur);
        grid.cursor = .{ .x = cur.viewport_x, .y = cur.viewport_y, .visible = cur.visible, .in_view = cur.viewport_has_value, .wide_tail = cur.wide_tail, .blinking = cur.blinking, .shape = std.enums.fromInt(CursorShape, cur.visual_style) orelse .BLOCK };
        var sb: Scrollbar = undefined;
        try ok(self.api.terminal_get(self.term, @backingInt(TermKey.SCROLLBAR), &sb));
        grid.scrollback_offset = sb.offset;
        grid.total_rows = sb.total;
        var title: RawString = undefined;
        try ok(self.api.terminal_get(self.term, @backingInt(TermKey.TITLE), &title));
        if (title.len > 0) grid.title = try a.dupe(u8, (title.ptr orelse return error.InvalidFrame)[0..title.len]);

        var fg: Rgb = undefined;
        var bg: Rgb = undefined;
        var dirty: Dirty = undefined;
        try self.get(.COLOR_FOREGROUND, &fg);
        try self.get(.COLOR_BACKGROUND, &bg);
        try self.get(.DIRTY, &dirty);
        const base: Cell = .{ .fg = Rgba.from(fg), .bg = Rgba.from(bg) };
        // This is the dominant fixed-size allocation. Keeping it outside the
        // growing arena avoids paying its growth margin for every pane.
        const cells = try grid.arena.child_allocator.alloc(Cell, @as(usize, grid.cols) * grid.rows);
        errdefer grid.arena.child_allocator.free(cells);
        const bits = try a.alloc(u64, (@as(usize, grid.rows) + 63) / 64);
        @memset(cells, base);
        @memset(bits, 0);
        try self.get(.ROW_ITERATOR, @ptrCast(&self.rows_iter));
        var y: usize = 0;
        while (self.api.render_state_row_iterator_next(self.rows_iter)) : (y += 1) {
            if (y >= grid.rows) return error.InvalidFrame;
            var row_dirty: bool = false;
            try self.row(.DIRTY, &row_dirty);
            if (dirty == .FULL or row_dirty) bits[y / 64] |= @as(u64, 1) << @intCast(y % 64);
            var view: CellsView = undefined;
            try self.row(.CELLS_RAW, &view);
            if (view.len > grid.cols) return error.InvalidFrame;
            if (view.len == 0) continue;
            try self.row(.CELLS, @ptrCast(&self.cells_iter));
            const raw_cells = (view.ptr orelse return error.InvalidFrame)[0..view.len];
            for (raw_cells, cells[y * grid.cols ..][0..view.len], 0..) |raw, *dst, x| {
                try self.copyCell(grid, raw, @intCast(x), dst);
            }
        }
        if (y != grid.rows) return error.InvalidFrame;
        grid.cells = cells;
        grid.dirty_rows = bits;
    }

    fn copyCell(self: *TerminalVT, grid: *Grid, raw: u64, x: u16, dst: *Cell) !void {
        const keys = [_]c_int{ @backingInt(CellKey.CODEPOINT), @backingInt(CellKey.CONTENT_TAG), @backingInt(CellKey.WIDE), @backingInt(CellKey.HAS_STYLING) };
        var tag: ContentTag = undefined;
        var styled: bool = undefined;
        var raw_width: c_int = undefined;
        const outputs = [_]*anyopaque{ &dst.codepoint, &tag, &raw_width, &styled };
        try ok(self.api.cell_get_multi(raw, keys.len, &keys, &outputs, null));
        dst.width = std.enums.fromInt(Width, raw_width) orelse return error.InvalidFrame;
        if (tag == .CODEPOINT and !styled) return;
        try ok(self.api.render_state_row_cells_select(self.cells_iter, x));
        if (tag == .CODEPOINT_GRAPHEME) {
            var n: u32 = 0;
            try self.getCell(.GRAPHEMES_LEN, &n);
            if (n > 0) {
                const buf = try grid.arena.allocator().alloc(u32, n);
                try self.getCell(.GRAPHEMES_BUF, @ptrCast(buf.ptr));
                try grid.clusters.put(grid.arena.child_allocator, dst, buf);
                dst.has_cluster = true;
            }
        }
        if (styled or tag == .BG_COLOR_PALETTE or tag == .BG_COLOR_RGB) dst.bg = try self.color(.BG_COLOR, dst.bg);
        if (styled) {
            dst.fg = try self.color(.FG_COLOR, dst.fg);
            var attr: RawStyle = .{};
            try self.getCell(.STYLE, &attr);
            dst.attrs = .{ .bold = attr.bold, .italic = attr.italic, .dim = attr.faint, .underline = attr.underline != 0, .strikethrough = attr.strikethrough, .inverse = attr.inverse, .blink = attr.blink, .invisible = attr.invisible, .overline = attr.overline };
        }
    }
};

/// Wire framing used by daemon subscriptions. The framed payload is one UTF-8
/// JSON request/response envelope. A terminal update in "result" may contain
/// either a frame or a chunk of an image.
pub const TerminalStreamCodec = struct {
    pub const version = 1;
    pub const max_frame: usize = 256 << 20;
    pub const Frame = struct { payload: []const u8, consumed: usize };
    pub const RemoteError = struct { code: []const u8, message: []const u8 };
    pub const Response = struct {
        version: i32,
        request_id: []const u8,
        result: ?std.json.Value = null,
        @"error": ?RemoteError = null,
    };

    fn length(bytes: *const [4]u8) !usize {
        const n = std.mem.readInt(u32, bytes, .big);
        if (n == 0 or n > max_frame) return error.InvalidFrameSize;
        return n;
    }

    fn header(n: usize) ![4]u8 {
        if (n == 0 or n > max_frame) return error.InvalidFrameSize;
        var prefix: [4]u8 = undefined;
        std.mem.writeInt(u32, &prefix, @intCast(n), .big);
        return prefix;
    }

    /// Return null for incomplete input. The caller retains the suffix after
    /// consumed, including bytes of the next frame.
    pub fn decode(bytes: []const u8) !?Frame {
        if (bytes.len < 4) return null;
        const n = try length(bytes[0..4]);
        if (bytes.len - 4 < n) return null;
        return .{ .payload = bytes[4..][0..n], .consumed = 4 + n };
    }

    /// Frame an already serialized JSON envelope. The caller owns the bytes.
    pub fn encode(a: Allocator, payload: []const u8) ![]u8 {
        const prefix = try header(payload.len);
        const buf = try a.alloc(u8, payload.len + 4);
        buf[0..4].* = prefix;
        @memcpy(buf[4..], payload);
        return buf;
    }

    pub fn readFrame(a: Allocator, r: *std.Io.Reader) ![]u8 {
        const n = try length(try r.takeArray(4));
        const payload = try a.alloc(u8, n);
        errdefer a.free(payload);
        try r.readSliceAll(payload);
        return payload;
    }

    pub fn writeFrame(w: *std.Io.Writer, payload: []const u8) !void {
        const prefix = try header(payload.len);
        try w.writeAll(&prefix);
        try w.writeAll(payload);
    }

    pub fn encodeRequest(a: Allocator, request_id: []const u8, method: []const u8, params: anytype) ![]u8 {
        const payload = try std.json.Stringify.valueAlloc(a, .{ .version = version, .request_id = request_id, .method = method, .params = params }, .{});
        defer a.free(payload);
        return encode(a, payload);
    }

    /// Matched response with owned strings and JSON. Call deinit on the result.
    /// A daemon error is preserved in the envelope, with its code and message.
    pub fn parseResponse(a: Allocator, payload: []const u8, expected_id: []const u8) !std.json.Parsed(Response) {
        const message = try std.json.parseFromSlice(Response, a, payload, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
        errdefer message.deinit();
        if (message.value.version != version or !std.mem.eql(u8, expected_id, message.value.request_id)) return error.IncompatibleResponse;
        return message;
    }
};

fn bundledTerminal(cols: u16, rows: u16) !TerminalVT {
    if (std.c.getenv("KEPHAL_GHOSTTY_VT_LIB")) |env| {
        const s = std.mem.span(env);
        if (s.len > 0) return TerminalVT.open(s, cols, rows);
    }
    const candidates: []const []const u8 = switch (builtin.os.tag) {
        .windows => &.{ "bin/ghostty-vt.dll", "../bin/ghostty-vt.dll", "../../bin/ghostty-vt.dll", "../../../bin/ghostty-vt.dll" },
        .macos => &.{ "bin/libghostty-vt.dylib", "../bin/libghostty-vt.dylib", "../../bin/libghostty-vt.dylib", "../../../bin/libghostty-vt.dylib" },
        else => &.{ "bin/libghostty-vt.so", "../bin/libghostty-vt.so", "../../bin/libghostty-vt.so", "../../../bin/libghostty-vt.so" },
    };
    for (candidates) |path| {
        return TerminalVT.open(path, cols, rows) catch |err| switch (err) {
            error.LibraryNotFound => continue,
            else => return err,
        };
    }
    return error.BundledLibraryMissing;
}

test "live Ghostty 80x24 Unicode graphemes, ANSI palette, truecolor, cursor, resize and dirty rows" {
    const expect = std.testing.expect;
    const eq = std.testing.expectEqual;
    var vt = bundledTerminal(80, 24) catch |err| if (builtin.os.tag != .windows and err == error.BundledLibraryMissing) return error.SkipZigTest else return err;
    defer vt.close();
    vt.feed("\x1b]2;运行\x07A");
    // Split a Chinese codepoint across separate PTY writes.
    vt.feed("\xe4\xb8");
    vt.feed("\xad文e\u{301}");
    vt.feed("\x1b[1;2;3;4;7;9;38;5;196;48;2;17;34;51mX");
    vt.feed("\x1b[0;38;2;1;2;3;48;5;46mY\x1b[0m");
    vt.feed("\x1b[4;8H\x1b[6 q");
    var g = try vt.snapshotGrid(std.testing.allocator);
    defer g.deinit();
    try eq(@as(u16, 80), g.cols);
    try eq(@as(u16, 24), g.rows);
    try eq(@as(u32, 'A'), g.at(0, 0).?.codepoint);
    try eq(@as(u32, '中'), g.at(1, 0).?.codepoint);
    try eq(Width.WIDE, g.at(1, 0).?.width);
    try eq(Width.SPACER_TAIL, g.at(2, 0).?.width);
    try eq(@as(u32, '文'), g.at(3, 0).?.codepoint);
    try std.testing.expectEqualSlices(u32, &.{ 'e', 0x301 }, g.grapheme(g.at(5, 0).?));
    const x = g.at(6, 0).?;
    try eq(@as(u32, 'X'), x.codepoint);
    try eq(Rgba{ .r = 255, .g = 0, .b = 0 }, x.fg);
    try eq(Rgba{ .r = 17, .g = 34, .b = 51 }, x.bg);
    try eq(Attributes{ .bold = true, .dim = true, .italic = true, .underline = true, .strikethrough = true, .inverse = true }, x.attrs);
    const y = g.at(7, 0).?;
    try eq(@as(u32, 'Y'), y.codepoint);
    try eq(Rgba{ .r = 1, .g = 2, .b = 3 }, y.fg);
    try eq(Rgba{ .r = 0, .g = 255, .b = 0 }, y.bg);
    try eq(Attributes{}, y.attrs);
    try eq(@as(u16, 7), g.cursor.x);
    try eq(@as(u16, 3), g.cursor.y);
    try eq(CursorShape.BAR, g.cursor.shape);
    try expect(g.cursor.visible and g.cursor.in_view);
    try std.testing.expectEqualStrings("运行", g.title);
    try expect(g.rowDirty(0) and g.rowDirty(23));
    try eq(@as(u64, 0), g.scrollback_offset);

    try vt.snapshot(&g);
    for (g.dirty_rows) |word| try eq(@as(u64, 0), word);
    vt.feed("Z\x1b[?25l");
    try vt.snapshot(&g);
    try expect(g.rowDirty(3) and !g.rowDirty(12));
    try expect(!g.cursor.visible);
    try eq(@as(u32, 'Z'), g.at(7, 3).?.codepoint);
    try vt.resize(96, 30);
    try vt.snapshot(&g);
    try eq(@as(u16, 96), g.cols);
    try eq(@as(u16, 30), g.rows);
    try eq(@as(u16, 8), g.cursor.x);
    try eq(@as(u16, 3), g.cursor.y);
    try eq(@as(u32, '中'), g.at(1, 0).?.codepoint);
    try expect(g.at(96, 0) == null and g.at(0, 30) == null);
}

test "live Ghostty snapshots own title, text, background-only cells and scrollback" {
    var g = Grid.init(std.testing.allocator);
    defer g.deinit();
    {
        var vt = bundledTerminal(12, 3) catch |err| if (builtin.os.tag != .windows and err == error.BundledLibraryMissing) return error.SkipZigTest else return err;
        defer vt.close();
        vt.feed("1\r\n2\r\n3\r\n4\r\n5\r\n");
        vt.feed("\x1b]0;runner\x1b\\\x1b[48;2;1;17;33m\x1b[K");
        try vt.snapshot(&g);
        try std.testing.expectError(error.InvalidSize, vt.resize(0, 10));
    }
    try std.testing.expectEqualStrings("runner", g.title);
    try std.testing.expectEqual(@as(u32, '4'), g.at(0, 0).?.codepoint);
    try std.testing.expectEqual(Rgba{ .r = 1, .g = 17, .b = 33 }, g.at(7, 2).?.bg);
    try std.testing.expectEqual(@as(u64, 3), g.scrollback_offset);
}

test "terminal stream wire prefix, fragmented input, coalesced responses and bounds" {
    const C = TerminalStreamCodec;
    const a = std.testing.allocator;
    const frame = try C.encode(a, "{}");
    defer a.free(frame);
    try std.testing.expectEqualSlices(u8, "\x00\x00\x00\x02{}", frame);
    for (0..frame.len) |n| try std.testing.expect((try C.decode(frame[0..n])) == null);
    const joined = "\x00\x00\x00\x02{}\x00\x00\x00\x02[]";
    const first = (try C.decode(joined)).?;
    try std.testing.expectEqualStrings("{}", first.payload);
    try std.testing.expectEqualStrings("[]", (try C.decode(joined[first.consumed..])).?.payload);
    try std.testing.expectError(error.InvalidFrameSize, C.decode("\x00\x00\x00\x00"));
    try std.testing.expectError(error.InvalidFrameSize, C.decode("\x10\x00\x00\x01"));
    try std.testing.expect((try C.decode("\x10\x00\x00\x00")) == null);
    var w: std.Io.Writer.Allocating = .init(a);
    defer w.deinit();
    try C.writeFrame(&w.writer, "{}");
    try std.testing.expectEqualSlices(u8, frame, w.written());
    var r = std.Io.Reader.fixed(joined);
    const one = try C.readFrame(a, &r);
    defer a.free(one);
    const two = try C.readFrame(a, &r);
    defer a.free(two);
    try std.testing.expectEqualStrings("{}", one);
    try std.testing.expectEqualStrings("[]", two);
    var short = std.Io.Reader.fixed("\x00\x00\x00\x03{}");
    try std.testing.expectError(error.EndOfStream, C.readFrame(a, &short));
}

test "dynamic loader propagates invalid size, embedded NUL and absent library" {
    try std.testing.expectError(error.InvalidSize, TerminalVT.open("", 0, 1));
    try std.testing.expectError(error.InvalidPath, TerminalVT.open("a\x00b", 1, 1));
    try std.testing.expectError(error.LibraryNotFound, TerminalVT.open("./missing-ghostty-library-for-test", 1, 1));
}

test "live Ghostty allocation failure preserves last published grid and dirty row on retry" {
    var vt = bundledTerminal(10, 4) catch |err| if (builtin.os.tag != .windows and err == error.BundledLibraryMissing) return error.SkipZigTest else return err;
    defer vt.close();
    var memory = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var grid = try vt.snapshotGrid(memory.allocator());
    defer grid.deinit();
    vt.feed("\x1b[2;1HZ");
    memory.fail_index = memory.alloc_index;
    try std.testing.expectError(error.OutOfMemory, vt.snapshot(&grid));
    try std.testing.expectEqual(@as(u32, 0), grid.at(0, 1).?.codepoint);
    memory.fail_index = std.math.maxInt(usize);
    try vt.snapshot(&grid);
    try std.testing.expectEqual(@as(u32, 'Z'), grid.at(0, 1).?.codepoint);
    try std.testing.expect(grid.rowDirty(1));
}

test "terminal stream v1 request and matched response envelopes" {
    const C = TerminalStreamCodec;
    const a = std.testing.allocator;
    const req = try C.encodeRequest(a, "id", "events", .{ .pane = 42 });
    defer a.free(req);
    try std.testing.expectEqualStrings("{\"version\":1,\"request_id\":\"id\",\"method\":\"events\",\"params\":{\"pane\":42}}", (try C.decode(req)).?.payload);
    const body = "{\"version\":1,\"request_id\":\"id\",\"result\":{\"frame\":{}}}";
    var res = try C.parseResponse(a, body, "id");
    defer res.deinit();
    try std.testing.expect(res.value.result.?.object.contains("frame"));
    try std.testing.expectError(error.IncompatibleResponse, C.parseResponse(a, body, "wrong"));
    try std.testing.expectError(error.IncompatibleResponse, C.parseResponse(a, "{\"version\":2,\"request_id\":\"id\"}", "id"));
    var failed = try C.parseResponse(a, "{\"version\":1,\"request_id\":\"id\",\"error\":{\"code\":\"busy\",\"message\":\"try again\"}}", "id");
    defer failed.deinit();
    try std.testing.expectEqualStrings("busy", failed.value.@"error".?.code);
}
