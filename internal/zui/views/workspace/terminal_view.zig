//! The terminal owns one native VT. Output is parsed on the UI thread and
//! snapshots are retained until the next write, resize or viewport scroll.
const std = @import("std");
const builtin = @import("builtin");
const ui = @import("ui");
const vt = @import("rich").terminal_vt;
const ws = @import("mod.zig");
const tr = ws.tr;
const Sink = ws.ActionSink;
const w = ui.widgets;
const number = ui.scene.number;
const Allocator = std.mem.Allocator;

pub const viewport_id: u64 = std.hash.Wyhash.hash(0, "workspace.terminal.viewport");
pub const restart_id: u64 = std.hash.Wyhash.hash(0, "workspace.terminal.restart");

pub const clear_id = w.childId(viewport_id, 1);
pub const settings_id = w.childId(viewport_id, 2);
pub const open_id = w.childId(viewport_id, 3);
pub const empty_settings_id = w.childId(viewport_id, 4);

pub const CursorShapePref = enum { program, block, bar, underline };
pub const Appearance = struct {
    bg_color: ?w.Color = null,
    fg_color: ?w.Color = null,
    cursor_color: ?w.Color = null,
    bg_transparency: u8 = 0,
    bg_transparency_set: bool = false,
    cursor_shape: CursorShapePref = .program,
    cursor_opacity: u8 = 100,
};
pub const CellPos = struct { col: u16, row: u16 };

// These public VT operations complement the snapshot API in rich. Resolve
// them from the *same* loaded library and use its published type manifest.
const Handle = *anyopaque;
const New = *const fn (?*const anyopaque, *Handle) callconv(.c) c_int;
const Free = *const fn (Handle) callconv(.c) void;
const SetInt = *const fn (Handle, c_int) callconv(.c) void;
const SetMods = *const fn (Handle, u16) callconv(.c) void;
const Scroll = extern struct { tag: c_int, value: [2]i64 };
const Mode = extern struct { mode: u16, value: bool = false };
const Rgb = extern struct { r: u8, g: u8, b: u8 };

const Native = struct {
    row_get: *const fn (u64, c_int, *anyopaque) callconv(.c) c_int,
    terminal_scroll_viewport: *const fn (Handle, Scroll) callconv(.c) void,
    key_encoder_new: New,
    key_encoder_free: Free,
    key_event_new: New,
    key_event_free: Free,
    key_encoder_setopt_from_terminal: *const fn (Handle, Handle) callconv(.c) void,
    key_event_set_action: SetInt,
    key_event_set_key: SetInt,
    key_event_set_mods: SetMods,
    key_event_set_consumed_mods: SetMods,
    key_event_set_unshifted_codepoint: *const fn (Handle, u32) callconv(.c) void,
    key_event_set_utf8: *const fn (Handle, ?[*]const u8, usize) callconv(.c) void,
    key_encoder_encode: *const fn (Handle, Handle, [*]u8, usize, *usize) callconv(.c) c_int,
    paste_encode: *const fn ([*]u8, usize, bool, [*]u8, usize, *usize) callconv(.c) c_int,

    extern "kernel32" fn GetProcAddress(Handle, [*:0]const u8) callconv(.winapi) ?*anyopaque;
    extern "c" fn dlsym(Handle, [*:0]const u8) ?*anyopaque;

    fn load(terminal: *vt.TerminalVT) !Native {
        var n: Native = undefined;
        inline for (@typeInfo(Native).@"struct".field_names) |name| {
            const symbol = "ghostty_" ++ name;
            const ptr = if (builtin.os.tag == .windows) GetProcAddress(terminal.lib.handle, symbol) else dlsym(terminal.lib.handle, symbol);
            @field(n, name) = @ptrCast(ptr orelse return error.MissingSymbol);
        }
        return n;
    }
};

fn field(value: std.json.Value, key: []const u8) !std.json.Value {
    if (value != .object) return error.InvalidTerminalAbi;
    return value.object.get(key) orelse error.InvalidTerminalAbi;
}

fn integer(value: std.json.Value, key: []const u8) !c_int {
    const n = try field(value, key);
    if (n != .integer) return error.InvalidTerminalAbi;
    return std.math.cast(c_int, n.integer) orelse error.InvalidTerminalAbi;
}

const InputDriver = struct {
    api: Native,
    encoder: Handle,
    event: Handle,
    keys: [256]c_int = @splat(0),
    delta_tag: c_int,
    bottom_tag: c_int,
    mode_key: c_int,
    render_background_key: c_int,
    render_foreground_key: c_int,
    rows_key: c_int,
    raw_row_key: c_int,
    wrap_key: c_int,
    cursor_key: c_int,

    fn init(a: Allocator, term: *vt.TerminalVT) !InputDriver {
        const n = try Native.load(term);
        const bytes = std.mem.span(term.api.type_json() orelse return error.InvalidTerminalAbi);
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const manifest = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), bytes, .{});
        const types = try field(manifest, "types");
        const scroll_ty = try field(types, "GhosttyTerminalScrollViewport");
        const scroll_fields = try field(scroll_ty, "fields");
        const mode_ty = try field(types, "GhosttyTerminalModeConfig");
        if (try integer(scroll_ty, "size") != @sizeOf(Scroll) or
            try integer(try field(scroll_fields, "value"), "offset") != @offsetOf(Scroll, "value") or
            try integer(mode_ty, "size") != @sizeOf(Mode) or
            try integer(try field(try field(mode_ty, "fields"), "value"), "offset") != @offsetOf(Mode, "value")) return error.InvalidTerminalAbi;
        const scroll_tags = try field(try field(types, "GhosttyTerminalScrollViewportTag"), "values");
        const data = try field(try field(types, "GhosttyTerminalData"), "values");
        const render = try field(try field(types, "GhosttyRenderStateData"), "values");
        const row_data = try field(try field(types, "GhosttyRenderStateRowData"), "values");
        const row = try field(try field(types, "GhosttyRowData"), "values");
        if (try integer(try field(types, "GhosttyRow"), "size") != @sizeOf(u64)) return error.InvalidTerminalAbi;
        const keys = try field(try field(types, "GhosttyKey"), "values");
        const action = try field(try field(types, "GhosttyKeyAction"), "values");
        var encoder: Handle = undefined;
        var event: Handle = undefined;
        if (n.key_encoder_new(null, &encoder) != 0) return error.KeyEncoderInit;
        errdefer n.key_encoder_free(encoder);
        if (n.key_event_new(null, &event) != 0) return error.KeyEventInit;
        errdefer n.key_event_free(event);
        n.key_event_set_action(event, try integer(action, "PRESS"));
        var d = InputDriver{
            .api = n,
            .encoder = encoder,
            .event = event,
            .delta_tag = try integer(scroll_tags, "DELTA"),
            .bottom_tag = try integer(scroll_tags, "BOTTOM"),
            .mode_key = try integer(data, "MODE"),
            .render_foreground_key = try integer(render, "COLOR_FOREGROUND"),
            .render_background_key = try integer(render, "COLOR_BACKGROUND"),
            .cursor_key = try integer(data, "COLOR_CURSOR"),
            .rows_key = try integer(render, "ROW_ITERATOR"),
            .raw_row_key = try integer(row_data, "RAW"),
            .wrap_key = try integer(row, "WRAP"),
        };
        for ('A'..'Z' + 1) |v| d.keys[v] = try integer(keys, &.{@intCast(v)});
        var buf: [12]u8 = undefined;
        for (0..10) |i| d.keys['0' + i] = try integer(keys, try std.fmt.bufPrint(&buf, "DIGIT_{d}", .{i}));
        for (0..24) |i| d.keys[0x70 + i] = try integer(keys, try std.fmt.bufPrint(&buf, "F{d}", .{i + 1}));
        const Named = struct { code: u8, name: []const u8 };
        const names = [_]Named{
            .{ .code = 8, .name = "BACKSPACE" },       .{ .code = 9, .name = "TAB" },
            .{ .code = 13, .name = "ENTER" },          .{ .code = 27, .name = "ESCAPE" },
            .{ .code = 32, .name = "SPACE" },          .{ .code = 33, .name = "PAGE_UP" },
            .{ .code = 34, .name = "PAGE_DOWN" },      .{ .code = 35, .name = "END" },
            .{ .code = 36, .name = "HOME" },           .{ .code = 37, .name = "ARROW_LEFT" },
            .{ .code = 38, .name = "ARROW_UP" },       .{ .code = 39, .name = "ARROW_RIGHT" },
            .{ .code = 40, .name = "ARROW_DOWN" },     .{ .code = 45, .name = "INSERT" },
            .{ .code = 46, .name = "DELETE" },         .{ .code = 186, .name = "SEMICOLON" },
            .{ .code = 187, .name = "EQUAL" },         .{ .code = 188, .name = "COMMA" },
            .{ .code = 189, .name = "MINUS" },         .{ .code = 190, .name = "PERIOD" },
            .{ .code = 191, .name = "SLASH" },         .{ .code = 192, .name = "BACKQUOTE" },
            .{ .code = 219, .name = "BRACKET_LEFT" },  .{ .code = 220, .name = "BACKSLASH" },
            .{ .code = 221, .name = "BRACKET_RIGHT" }, .{ .code = 222, .name = "QUOTE" },
        };
        for (names) |named| d.keys[named.code] = try integer(keys, named.name);
        return d;
    }

    fn deinit(d: *InputDriver) void {
        d.api.key_event_free(d.event);
        d.api.key_encoder_free(d.encoder);
    }

    fn key(d: *InputDriver, t: *vt.TerminalVT, code: u32, mods: w.Mods, sink: Sink) !void {
        if (code >= d.keys.len or d.keys[code] == 0) return;
        const ch = printable(code, mods.shift);
        // Layout-dependent and IME text arrives separately. On Windows
        // Ctrl+Alt is AltGr and must also go through text composition.
        if (ch != 0 and ((!mods.ctrl and !mods.alt) or (mods.ctrl and mods.alt))) return;
        const mask: u16 = @as(u16, @intFromBool(mods.shift)) | (@as(u16, @intFromBool(mods.ctrl)) << 1) | (@as(u16, @intFromBool(mods.alt)) << 2);
        d.api.key_encoder_setopt_from_terminal(d.encoder, t.term);
        d.api.key_event_set_key(d.event, d.keys[code]);
        d.api.key_event_set_mods(d.event, mask);
        d.api.key_event_set_consumed_mods(d.event, @intFromBool(ch != 0 and mods.shift));
        d.api.key_event_set_unshifted_codepoint(d.event, printable(code, false));
        d.api.key_event_set_utf8(d.event, if (ch != 0) @ptrCast(&ch) else null, @intFromBool(ch != 0));
        defer d.api.key_event_set_utf8(d.event, null, 0);
        var bytes: [128]u8 = undefined;
        var len: usize = 0;
        if (d.api.key_encoder_encode(d.encoder, d.event, &bytes, bytes.len, &len) != 0 or len > bytes.len) return error.KeyEncoding;
        if (len > 0) sink.emit(.{ .terminal_input = bytes[0..len] });
    }

    fn paste(d: InputDriver, t: *vt.TerminalVT, c: *w.UiContext, sink: Sink) !void {
        const a = c.temp();
        const input = if (c.clipboard) |clipboard| try clipboard.read(clipboard.context, a) else if (c.window) |win| try win.clipboardRead(a) else return;
        defer a.free(input);
        if (input.len == 0) return;
        var mode = Mode{ .mode = 2004 };
        if (t.api.terminal_get(t.term, d.mode_key, &mode) != 0) return error.TerminalMode;
        const out = try a.alloc(u8, try std.math.add(usize, input.len, 16));
        var len: usize = 0;
        if (d.api.paste_encode(input.ptr, input.len, mode.value, out.ptr, out.len, &len) != 0 or len > out.len) return error.PasteEncoding;
        if (len != 0) sink.emit(.{ .terminal_input = out[0..len] });
    }
};

fn printable(code: u32, shift: bool) u8 {
    return switch (code) {
        'A'...'Z' => @intCast(if (shift) code else code + 32),
        '0'...'9' => if (shift) ")!@#$%^&*("[code - '0'] else @intCast(code),
        32 => ' ',
        186...192 => if (shift) ":+<_>?~"[code - 186] else ";=,-./`"[code - 186],
        219...222 => if (shift) "{|}\""[code - 219] else "[\\]'"[code - 219],
        else => 0,
    };
}

pub const State = struct {
    allocator: Allocator,
    terminal: ?vt.TerminalVT = null,
    driver: ?InputDriver = null,
    grid: ?vt.Grid = null,
    dirty: bool = true,
    appearance: Appearance = .{},
    language: ws.Language = .en,
    hide_header: bool = false,
    cwd_hint: []const u8 = "",
    host_label: []const u8 = "",
    connecting: bool = false,
    exited: bool = false,
    status_note: []const u8 = "",
    sel_anchor: ?CellPos = null,
    sel_head: ?CellPos = null,
    sel_active: bool = false,
    /// Padded cell area, in logical coordinates.
    viewport: w.Rect = .{},
    cols: u16 = 0,
    rows: u16 = 0,
    cell_width: f32 = 0,
    cell_height: f32 = 0,
    font_size: f32 = 15,
    wheel_remainder: f32 = 0,

    pub fn init(a: Allocator) !State {
        return .{ .allocator = a };
    }

    /// Replace the active terminal only after the DLL and input encoder load.
    pub fn open(s: *State, path: []const u8) !void {
        var terminal = try vt.TerminalVT.open(path, if (s.cols == 0) 80 else s.cols, if (s.rows == 0) 24 else s.rows);
        errdefer terminal.close();
        const driver = try InputDriver.init(s.allocator, &terminal);
        s.close();
        s.terminal = terminal;
        s.driver = driver;
        s.connecting = false;
        s.exited = false;
    }

    pub fn close(s: *State) void {
        if (s.grid) |*grid| grid.deinit();
        if (s.driver) |*driver| driver.deinit();
        if (s.terminal) |*terminal| terminal.close();
        s.grid = null;
        s.driver = null;
        s.terminal = null;
        s.cols = 0;
        s.rows = 0;
        s.dirty = true;
        s.wheel_remainder = 0;
        s.clearSelection();
    }

    pub fn deinit(s: *State) void {
        s.close();
    }

    /// Call from the UI thread, then request a frame from the host.
    pub fn feed(s: *State, bytes: []const u8) !void {
        const term = if (s.terminal) |*t| t else return error.TerminalClosed;
        if (bytes.len == 0) return;
        term.feed(bytes);
        s.dirty = true;
    }

    fn clearSelection(s: *State) void {
        s.sel_anchor = null;
        s.sel_head = null;
        s.sel_active = false;
    }

    fn scroll(s: *State, tag: c_int, amount: i64) void {
        s.clearSelection();
        s.driver.?.api.terminal_scroll_viewport(s.terminal.?.term, .{ .tag = tag, .value = .{ amount, 0 } });
        s.dirty = true;
    }

    fn followOutput(s: *State) void {
        if (s.grid) |grid| if (grid.scrollback_offset < grid.total_rows -| grid.rows) {
            s.scroll(s.driver.?.bottom_tag, 0);
        };
    }
};

/// Shared routing moves focus before publishing Tab. Preserve the terminal's
/// Tab and any following keystrokes in that native input batch. A pointer
/// press or window blur starts a new focus destination.
pub fn captureTabs(c: *w.UiContext) void {
    var captured = false;
    for (c.events.items, 0..) |*event, i| {
        switch (event.input) {
            .down, .blur => captured = false,
            .key => |key| {
                if (key.code == .tab) {
                    const from_terminal = i > 0 and c.events.items[i - 1].input == .cancel_ime and c.events.items[i - 1].target == viewport_id;
                    if (from_terminal) captured = true;
                    if (!captured and event.target == viewport_id) event.target = null;
                }
                if (captured) event.target = viewport_id;
            },
            .text, .commit, .preedit => if (captured) {
                event.target = viewport_id;
            },
            else => {},
        }
    }
    if (captured) _ = c.layout.setFocus(viewport_id);
}

fn cellAt(s: *const State, point: @import("core").geometry.Vec2) CellPos {
    return .{
        .col = @intFromFloat(std.math.clamp(@floor((point.x - s.viewport.x) / s.cell_width), 0, number(s.cols - 1))),
        .row = @intFromFloat(std.math.clamp(@floor((point.y - s.viewport.y) / s.cell_height), 0, number(s.rows - 1))),
    };
}

const CellRange = struct {
    start: CellPos,
    end: CellPos,

    fn selected(s: *const State) ?CellRange {
        const a = s.sel_anchor orelse return null;
        const b = s.sel_head orelse return null;
        if (std.meta.eql(a, b)) return null;
        return if (a.row < b.row or (a.row == b.row and a.col < b.col))
            .{ .start = a, .end = b }
        else
            .{ .start = b, .end = a };
    }

    fn span(range: CellRange, row: usize, cells: []const vt.Cell) ?struct { start: usize, end: usize } {
        if (row < range.start.row or row > range.end.row) return null;
        var start: usize = if (row == range.start.row) range.start.col else 0;
        var end: usize = if (row == range.end.row) @as(usize, range.end.col) + 1 else cells.len;
        // Include a whole wide grapheme even if the drag ends on its spacer.
        if (cells[start].width == .SPACER_TAIL) start -|= 1;
        if (cells[end - 1].width == .WIDE) end = @min(end + 1, cells.len);
        return .{ .start = start, .end = end };
    }
};

fn copySelection(c: *w.UiContext, s: *State, range: CellRange) !void {
    const grid = &s.grid.?;
    const term = &s.terminal.?;
    const driver = &s.driver.?;
    // Consult the VT row metadata only on copy. A soft wrap joins text,
    // even when the following visual row happens to start with whitespace.
    if (term.api.render_state_get(term.render, driver.rows_key, @ptrCast(&term.rows_iter)) != 0) return error.TerminalRow;
    for (0..range.start.row) |_| {
        if (!term.api.render_state_row_iterator_next(term.rows_iter)) return error.TerminalRow;
    }
    var out: std.ArrayList(u8) = .empty;
    const a = c.temp();
    for (range.start.row..@as(usize, range.end.row) + 1) |y| {
        const row = grid.cells[y * grid.cols ..][0..grid.cols];
        const span = range.span(y, row).?;
        var cells = row[span.start..span.end];
        if (!term.api.render_state_row_iterator_next(term.rows_iter)) return error.TerminalRow;
        var raw: u64 = undefined;
        var wrapped: bool = false;
        if (term.api.render_state_row_get(term.rows_iter, driver.raw_row_key, &raw) != 0 or
            driver.api.row_get(raw, driver.wrap_key, &wrapped) != 0) return error.TerminalRow;
        const line_start = out.items.len;
        // Preserve blanks inside a soft-wrapped logical line.
        while (!wrapped and cells.len > 0 and cells[cells.len - 1].codepoint == 0 and cells[cells.len - 1].width == .NARROW)
            cells = cells[0 .. cells.len - 1];
        for (cells) |*cell| {
            if (cell.width == .SPACER_TAIL or cell.width == .SPACER_HEAD) continue;
            if (cell.grapheme().len == 0) try out.append(a, ' ');
            for (cell.grapheme()) |cp| {
                var buf: [4]u8 = undefined;
                const len = try std.unicode.utf8Encode(std.math.cast(u21, cp) orelse 0xfffd, &buf);
                try out.appendSlice(a, buf[0..len]);
            }
        }
        if (!wrapped) {
            while (out.items.len > line_start and out.items[out.items.len - 1] == ' ') _ = out.pop();
            if (y != range.end.row) try out.append(a, '\n');
        }
    }
    if (c.clipboard) |cb| try cb.write(cb.context, out.items) else if (c.window) |win| try win.clipboardWrite(out.items);
}

fn handleInput(c: *w.UiContext, s: *State, sink: Sink) !void {
    const driver = &s.driver.?;
    const term = &s.terminal.?;
    for (c.events.items) |event| {
        if (event.target != viewport_id) continue;
        switch (event.input) {
            .down => |point| {
                try refreshGrid(s);
                s.sel_anchor = cellAt(s, point);
                s.sel_head = s.sel_anchor;
                s.sel_active = true;
            },
            .move, .up => |point| if (s.sel_active) {
                s.sel_head = cellAt(s, point);
                if (event.input == .up) s.sel_active = false;
            },
            .blur => s.sel_active = false,
            .scroll => |wheel| {
                s.wheel_remainder += wheel.dy / s.cell_height;
                const lines = @trunc(s.wheel_remainder);
                if (lines != 0) {
                    s.scroll(driver.delta_tag, @intFromFloat(lines));
                    s.wheel_remainder -= lines;
                }
            },
            .text, .commit => |bytes| {
                s.clearSelection();
                s.followOutput();
                if (bytes.len > 0) sink.emit(.{ .terminal_input = bytes });
            },
            .key => |k| {
                const code = @backingInt(k.code);
                if (k.code == .c and k.mods.ctrl and !k.mods.alt) {
                    if (CellRange.selected(s)) |range| {
                        try copySelection(c, s, range);
                        continue;
                    }
                    if (k.mods.shift) continue;
                }
                if (k.mods.shift and !k.mods.ctrl and (k.code == .page_up or k.code == .page_down)) {
                    const delta: i64 = s.rows;
                    s.scroll(driver.delta_tag, if (k.code == .page_up) -delta else delta);
                    continue;
                }
                s.clearSelection();
                s.followOutput();
                if ((k.code == .v and k.mods.shift and k.mods.ctrl) or (code == 45 and k.mods.shift)) {
                    try driver.paste(term, c, sink);
                } else try driver.key(term, code, k.mods, sink);
            },
            else => {},
        }
    }
}

fn asColor(color: vt.Rgba) w.Color {
    return ui.theme.rgba(color.r, color.g, color.b, number(color.a) / 255);
}

fn paintBackdrop(c: *w.UiContext, r: w.Rect, appearance: Appearance, on_glass: bool) !void {
    var backdrop = appearance.bg_color orelse c.palette.terminal_bg;
    if (appearance.bg_transparency_set or appearance.bg_transparency != 0) {
        backdrop[3] = number(100 - @min(appearance.bg_transparency, 100)) / 100;
    } else if (on_glass and appearance.bg_color == null) {
        backdrop[3] = ui.theme.glassTint(@min(backdrop[3], 0.78), c.palette.glass_level);
    }
    if (!on_glass and backdrop[3] < 0.99 and c.palette.glass_level > 0.005)
        try c.scene.backdropBlur(c.pixels(r), 0, ui.theme.glassBlur(6, c.palette.glass_level) * c.scale);
    try c.box(r, 0, backdrop);
}

const GridColors = struct {
    vt_bg: vt.Rgba,
    vt_fg: vt.Rgba,
    bg: w.Color,
    fg: w.Color,

    fn background(colors: GridColors, cell: vt.Cell) ?w.Color {
        if (cell.attrs.inverse) return if (std.meta.eql(cell.fg, colors.vt_fg)) colors.fg else asColor(cell.fg);
        return if (std.meta.eql(cell.bg, colors.vt_bg)) null else asColor(cell.bg);
    }

    fn foregroundInk(colors: GridColors, cell: vt.Cell) w.Color {
        if (cell.attrs.inverse) return if (std.meta.eql(cell.bg, colors.vt_bg)) colors.bg else asColor(cell.bg);
        return if (std.meta.eql(cell.fg, colors.vt_fg)) colors.fg else asColor(cell.fg);
    }
};

fn defaultColor(term: *vt.TerminalVT, key: c_int) !vt.Rgba {
    var rgb: Rgb = undefined;
    if (term.api.render_state_get(term.render, key, &rgb) != 0) return error.TerminalColor;
    return .{ .r = rgb.r, .g = rgb.g, .b = rgb.b };
}

pub fn cellRect(s: *const State, col: usize, row: usize, span: usize) w.Rect {
    return w.rect(s.viewport.x + number(col) * s.cell_width, s.viewport.y + number(row) * s.cell_height, number(span) * s.cell_width, s.cell_height);
}

fn foreground(c: *w.UiContext, cell: *const vt.Cell, r: w.Rect, font: ui.text.FontSpec, ascent: f32, ink: w.Color) !void {
    if (cell.attrs.invisible or cell.width == .SPACER_HEAD or cell.width == .SPACER_TAIL) return;
    var spec = font;
    if (cell.attrs.bold) spec.weight = .bold;
    spec.italic = cell.attrs.italic;
    const box = c.pixels(r);
    var advance: f32 = 0;
    for (cell.grapheme()) |cp| {
        if (cp == 0x200d or cp == 0xfe0f or cp == 0xfe0e) continue;
        const g = try c.text.glyph(std.math.cast(u21, cp) orelse 0xfffd, spec);
        const src = g.rect;
        if (src[2] != 0 and src[3] != 0) {
            const left = @round(advance + g.bearing[0]);
            const top = @round(ascent - g.bearing[1]);
            // Crop oversized fallback glyphs against their cell in atlas
            // coordinates. A wide CJK cell has both columns available.
            const width = number(src[2]) * g.scale;
            const height = number(src[3]) * g.scale;
            const x0 = @max(left, 0);
            const x1 = @min(left + width, box[2]);
            const y0 = @max(top, 0);
            const y1 = @min(top + height, box[3]);
            if (x1 > x0 and y1 > y0) try c.scene.glyph(
                .{ box[0] + x0, box[1] + y0, x1 - x0, y1 - y0 },
                .{ number(src[0]) + (x0 - left) / g.scale, number(src[1]) + (y0 - top) / g.scale, number(src[0]) + (x1 - left) / g.scale, number(src[1]) + (y1 - top) / g.scale },
                ink,
                g.is_color,
            );
        }
        advance += g.advance;
    }
    const thickness = @max(1, @round(c.scale));
    if (cell.attrs.underline) try c.scene.box(.{ box[0], box[1] + box[3] - thickness * 2, box[2], thickness }, 0, ink);
    if (cell.attrs.strikethrough) try c.scene.box(.{ box[0], box[1] + @floor(box[3] * 0.5), box[2], thickness }, 0, ink);
    if (cell.attrs.overline) try c.scene.box(.{ box[0], box[1], box[2], thickness }, 0, ink);
}

fn drawGrid(c: *w.UiContext, s: *State, font: ui.text.FontSpec, ascent: f32) !void {
    const grid = &s.grid.?;
    const term = &s.terminal.?;
    const colors = GridColors{
        .vt_bg = try defaultColor(term, s.driver.?.render_background_key),
        .vt_fg = try defaultColor(term, s.driver.?.render_foreground_key),
        .bg = ui.theme.withAlpha(s.appearance.bg_color orelse c.palette.terminal_bg, 1),
        .fg = ui.theme.withAlpha(s.appearance.fg_color orelse c.palette.terminal_fg, 1),
    };
    const selection = CellRange.selected(s);
    try c.scene.pushClip(c.pixels(s.viewport), 0);
    defer c.scene.popClip() catch unreachable;
    for (0..grid.rows) |y| {
        const row = grid.cells[y * grid.cols ..][0..grid.cols];
        var x: usize = 0;
        while (x < row.len) {
            const start = x;
            const bg = colors.background(row[x]);
            x += 1;
            while (x < row.len and std.meta.eql(bg, colors.background(row[x]))) x += 1;
            if (bg) |ink| try c.box(cellRect(s, start, y, x - start), 0, ink);
        }
        if (selection) |range| {
            if (range.span(y, row)) |span| try c.box(cellRect(s, span.start, y, span.end - span.start), 0, c.palette.highlight_bg);
        }
        for (row, 0..) |*cell, col| {
            if (cell.grapheme().len == 0 and !cell.attrs.underline and !cell.attrs.strikethrough and !cell.attrs.overline) continue;
            var ink = colors.foregroundInk(cell.*);
            if (cell.attrs.dim) ink = ui.theme.mix(colors.background(cell.*) orelse colors.bg, ink, 0.58);
            try foreground(c, cell, cellRect(s, col, y, if (cell.width == .WIDE) 2 else 1), font, ascent, ink);
        }
    }
    const cur = grid.cursor;
    if (!cur.visible or !cur.in_view) return;
    const col = cur.x -| @as(u16, @intFromBool(cur.wide_tail));
    const cell = grid.at(col, cur.y) orelse return;
    const r = cellRect(s, col, cur.y, if (cell.width == .WIDE) 2 else 1);
    var rgb: Rgb = undefined;
    const color = s.appearance.cursor_color orelse if (term.api.terminal_get(term.term, s.driver.?.cursor_key, &rgb) == 0) ui.theme.rgb(rgb.r, rgb.g, rgb.b) else c.palette.terminal_cursor;
    const stroke = @max(1, @round(1.5 * c.scale)) / c.scale;
    const opacity = number(@min(s.appearance.cursor_opacity, 100)) / 100;
    const ink = ui.theme.withAlpha(color, opacity);
    const cursor_shape: vt.CursorShape = switch (s.appearance.cursor_shape) {
        .program => cur.shape,
        .bar => .BAR,
        .underline => .UNDERLINE,
        .block => .BLOCK,
    };
    switch (cursor_shape) {
        .BAR => try c.box(w.rect(r.x, r.y, stroke, r.h), 0, ink),
        .UNDERLINE => try c.box(w.rect(r.x, r.bottom() - stroke, r.w, stroke), 0, ink),
        .BLOCK_HOLLOW => try c.border(r, 0, .{ 0, 0, 0, 0 }, ink, stroke),
        .BLOCK => {
            try c.box(r, 0, ink);
            if (opacity > 0) try foreground(c, cell, r, font, ascent, ui.theme.withAlpha(colors.background(cell.*) orelse colors.bg, opacity));
        },
    }
    if (c.layout.focused == viewport_id) c.caret_screen_rect = c.pixels(r);
}

fn countCells(extent: f32, advance: f32) u16 {
    return @intFromFloat(std.math.clamp(@floor(extent / advance), 1, 65535));
}

fn header(c: *w.UiContext, bar: w.Rect, s: *State, sink: Sink) !void {
    const p = c.palette;
    try c.box(bar, 0, ui.theme.withAlpha(p.toolbar, ui.theme.glassTint(0.48, p.glass_level)));
    try ui.glass.paintLiquidGlassBevel(c, bar, 0, false);
    try c.box(w.rect(bar.x, bar.bottom() - 1, bar.w, 1), 0, p.border_subtle);
    const button_w = @min(30, bar.w / 4);
    const controls = bar.right() - 4 - button_w * 3;
    const title_x = bar.x + 44;
    if (controls > title_x) {
        try c.icon(.terminal, w.rect(bar.x + 9, bar.y + (bar.h - 18) / 2, 18, 18), p.icon_muted);
        const dot = if (s.connecting) p.warning else if (s.exited or s.terminal == null) p.text_subtle else p.success;
        try c.box(w.rect(bar.x + 32, bar.y + (bar.h - 6) / 2, 6, 6), 3, dot);
        const osc_title = if (s.grid) |grid| grid.title else "";
        const title = if (osc_title.len > 0) osc_title else tr(s.language, "Terminal", "终端");
        const meta = if (s.cwd_hint.len == 0) s.host_label else if (s.host_label.len == 0) s.cwd_hint else try std.fmt.allocPrint(c.temp(), "{s} · {s}", .{ s.host_label, s.cwd_hint });
        const available = controls - title_x - 4;
        const title_width = if (meta.len == 0) available else @min(available * 0.62, 1 + (try c.text.measure(title, .{ .px = 13 * c.scale, .weight = .semibold }, 0)).width / c.scale);
        try c.labelStyled(w.rect(title_x, bar.y, title_width, bar.h), title, .{ .px = 13, .weight = .semibold, .ellipsis = true });
        try c.labelStyled(w.rect(title_x + title_width + 8, bar.y, available - title_width - 8, bar.h), meta, .{ .px = 12, .color = p.text_muted, .ellipsis = true });
    }
    const actions = [_]struct { id: u64, icon: w.IconId, tip: []const u8, action: ws.WorkspaceAction, disabled: bool }{
        .{ .id = clear_id, .icon = .trash_2, .tip = tr(s.language, "Clear", "清屏"), .action = .terminal_clear, .disabled = s.terminal == null },
        .{ .id = restart_id, .icon = .rotate_ccw, .tip = tr(s.language, "Reopen", "重新打开"), .action = .terminal_restart, .disabled = s.connecting },
        .{ .id = settings_id, .icon = .sliders_horizontal, .tip = tr(s.language, "Terminal settings", "终端设置"), .action = .terminal_open_settings, .disabled = false },
    };
    for (actions, 0..) |action, i| {
        const tile = w.rect(controls + button_w * number(i), bar.y + 3, button_w, bar.h - 6);
        if ((try w.iconButton(c, action.id, tile, action.icon, .{ .tooltip = action.tip, .disabled = action.disabled })).clicked) sink.emit(action.action);
    }
}

fn emptyState(c: *w.UiContext, canvas: w.Rect, s: *State, sink: Sink) !void {
    const p = c.palette;
    const width = @min(390, @max(0, canvas.w - 16));
    const stacked = width < 254;
    const actions_height: f32 = if (stacked) 64 else 30;
    const preferred_height = 136 + actions_height + @as(f32, if (s.status_note.len > 0) 20 else 0);
    const height = @min(preferred_height, canvas.h);
    const card = w.rect(canvas.x + (canvas.w - width) / 2, canvas.y + (canvas.h - height) / 2, width, height);
    try c.border(card, 14, ui.theme.withAlpha(p.panel_opaque, 0.9), p.border, 1);
    const mid = card.x + width / 2;
    const bw = @max(0, @min(128, if (stacked) width - 16 else (width - 16) / 2 - 3));
    const action_y = @max(card.y, card.bottom() - actions_height - 12);
    const open = w.rect(if (stacked) mid - bw / 2 else mid - bw - 3, action_y, bw, 30);
    const room = @max(0, open.y - card.y - 8);
    const title_h = @min(26, room);
    const hint_h: f32 = if (room >= title_h + 21) 21 else 0;
    const note_h: f32 = if (s.status_note.len > 0 and room >= title_h + hint_h + 20) 20 else 0;
    const badge_size = @min(40, room - title_h - hint_h - note_h - 4);
    var y = card.y + 4;
    if (badge_size >= 20) {
        const badge = w.rect(mid - badge_size / 2, y + (room - title_h - hint_h - note_h - badge_size - 4) / 2, badge_size, badge_size);
        try c.border(badge, 12, p.accent_surface, p.border_subtle, 1);
        try c.icon(.terminal, badge.inset(.all(badge_size / 4)), p.accent);
        y = badge.bottom() + 4;
    } else y += (room - title_h - hint_h - note_h) / 2;
    const title = if (s.connecting) tr(s.language, "Connecting to session terminal…", "正在连接会话终端…") else if (s.exited) tr(s.language, "Terminal session ended", "终端会话已结束") else tr(s.language, "Session terminal", "会话终端");
    try c.labelWeight(w.rect(card.x + 8, y, width - 16, title_h), title, 16, .semibold, p.text, true);
    const hint = if (s.cwd_hint.len > 0) s.cwd_hint else tr(s.language, "Session terminal runs inside this project directory.", "会话终端运行在当前项目目录中。");
    try c.labelStyled(w.rect(card.x + 10, y + title_h, width - 20, hint_h), hint, .{ .px = 12, .align_x = .center, .color = p.text_muted, .ellipsis = true });
    try c.labelStyled(w.rect(card.x + 10, y + title_h + hint_h, width - 20, note_h), s.status_note, .{ .px = 12, .align_x = .center, .color = p.text_muted, .ellipsis = true });
    const settings = w.rect(if (stacked) open.x else open.right() + 6, if (stacked) open.bottom() + 4 else open.y, bw, 30);
    if ((try w.button(c, open_id, open, .{ .variant = .primary, .disabled = s.connecting, .label = if (s.exited) tr(s.language, "Reopen", "重新打开") else tr(s.language, "Open terminal", "打开终端") })).clicked) sink.emit(.terminal_restart);
    if ((try w.button(c, empty_settings_id, settings, .{ .variant = .ghost, .label = tr(s.language, "Terminal settings", "终端设置") })).clicked) sink.emit(.terminal_open_settings);
}

fn refreshGrid(s: *State) !void {
    if (!s.dirty) return;
    const term = &s.terminal.?;
    if (s.grid) |*grid| {
        const offset = grid.scrollback_offset;
        try term.snapshot(grid);
        if (offset != grid.scrollback_offset) s.clearSelection();
    } else s.grid = try term.snapshotGrid(s.allocator);
    s.dirty = false;
}

fn scrollbar(c: *w.UiContext, canvas: w.Rect, grid: *const vt.Grid) !void {
    if (grid.total_rows <= grid.rows) return;
    const track = canvas.inset(.all(3));
    const height = std.math.clamp(track.h * number(grid.rows) / number(grid.total_rows), @min(16, track.h), track.h);
    const ratio = number(grid.scrollback_offset) / number(grid.total_rows - grid.rows);
    const thumb = w.rect(track.right() - 3, track.y + (track.h - height) * std.math.clamp(ratio, 0, 1), 3, height);
    try c.box(thumb, 1.5, ui.theme.withAlpha(c.palette.terminal_fg, 0.38));
}

pub fn paint(c: *w.UiContext, r: w.Rect, s: *State, sink: Sink) !void {
    return paintTerminal(c, r, s, sink, false);
}

pub fn paintOnGlass(c: *w.UiContext, r: w.Rect, s: *State, sink: Sink) !void {
    return paintTerminal(c, r, s, sink, true);
}

fn paintTerminal(c: *w.UiContext, r: w.Rect, s: *State, sink: Sink, on_glass: bool) !void {
    if (r.isEmpty()) return;
    const bar = w.rect(r.x, r.y, r.w, if (s.hide_header) 0 else @min(36, r.h));
    const canvas = w.rect(r.x, bar.bottom(), r.w, r.h - bar.h);
    s.viewport = canvas.inset(.all(8));
    if (!canvas.isEmpty()) {
        const clip = c.layer.clip;
        c.layer.clip = clip.intersect(canvas);
        defer c.layer.clip = clip;
        try c.scene.pushClip(c.pixels(canvas), 0);
        defer c.scene.popClip() catch unreachable;
        try paintBackdrop(c, canvas, s.appearance, on_glass);
        if (s.terminal) |*term| {
            const old_wheel = c.layer.wheel;
            c.layer.wheel = viewport_id;
            defer c.layer.wheel = old_wheel;
            try c.region(viewport_id, canvas, true, .text);
            const font = ui.text.FontSpec{ .px = s.font_size * c.scale, .mono = true };
            const metrics = try c.text.measure("M", font, 0);
            s.cell_width = @max(1, @round(metrics.width)) / c.scale;
            s.cell_height = @max(1, @ceil(metrics.height)) / c.scale;
            const cols = countCells(s.viewport.w, s.cell_width);
            const rows = countCells(s.viewport.h, s.cell_height);
            if (s.cols != cols or s.rows != rows) {
                try term.resize(cols, rows);
                s.clearSelection();
                s.cols = cols;
                s.rows = rows;
                s.dirty = true;
                sink.emit(.{ .terminal_resize = .{ .cols = cols, .rows = rows } });
            }
            try refreshGrid(s);
            try handleInput(c, s, sink);
            try refreshGrid(s);
            if (!s.viewport.isEmpty()) try drawGrid(c, s, font, metrics.ascent);
            try scrollbar(c, canvas, &s.grid.?);
        } else try emptyState(c, canvas, s, sink);
    }
    if (!bar.isEmpty()) try header(c, bar, s, sink);
}
