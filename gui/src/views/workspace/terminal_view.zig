//! The terminal owns one native VT. Output is parsed on the UI thread and
//! snapshots are retained until the next write, resize or viewport scroll.
const std = @import("std");
const builtin = @import("builtin");
const ui = @import("ui");
const core = @import("core");
const vt = @import("rich").terminal_vt;
const ws = @import("mod.zig");
const tr = ws.tr;
const Sink = ws.ActionSink;
const w = ui.widgets;
const Editor = core.editor_core.EditorCore;
const number = ui.scene.number;
const Allocator = std.mem.Allocator;
/// "Maximize pane" view state of split panes.
pub const zoom = @import("terminal_zoom.zig");

pub const viewport_id: u64 = std.hash.Wyhash.hash(0, "workspace.terminal.viewport");
pub const restart_id: u64 = std.hash.Wyhash.hash(0, "workspace.terminal.restart");

pub const clear_id = w.childId(viewport_id, 1);
pub const settings_id = w.childId(viewport_id, 2);
pub const open_id = w.childId(viewport_id, 3);
pub const empty_settings_id = w.childId(viewport_id, 4);
pub const split_h_id = w.childId(viewport_id, 5);
pub const split_v_id = w.childId(viewport_id, 6);
pub const close_pane_id = w.childId(viewport_id, 7);
pub const zoom_out_id = w.childId(viewport_id, 8);
pub const zoom_in_id = w.childId(viewport_id, 9);
pub const find_toggle_id = w.childId(viewport_id, 10);
pub const find_input_id = w.childId(viewport_id, 11);
pub const find_prev_id = w.childId(viewport_id, 12);
pub const find_next_id = w.childId(viewport_id, 13);
pub const find_close_id = w.childId(viewport_id, 14);
/// Header toggle "Maximize pane" / "Restore panes" of the active pane.
pub const pane_zoom_id = w.childId(viewport_id, 15);
pub const pane_tab_base_id = w.childId(viewport_id, 100);

pub const PaneInfo = struct {
    id: []const u8,
    title: []const u8 = "",
    active: bool = false,
};

pub const FindMatch = struct {
    row: u16,
    col_start: u16,
    col_end: u16,
};

pub const CursorShapePref = enum { program, block, bar, underline };
pub const Appearance = struct {
    font_family: []const u8 = "",
    bg_color: ?w.Color = null,
    fg_color: ?w.Color = null,
    cursor_color: ?w.Color = null,
    ansi: [16]?w.Color = @splat(null),
    bg_transparency: u8 = 0,
    bg_transparency_set: bool = false,
    cursor_shape: CursorShapePref = .program,
    cursor_opacity: u8 = 100,
    cursor_opacity_set: bool = false,
};
pub const CellPos = struct { col: u16, row: u16 };

/// One node of the split-pane layout tree (docs/terminal-panes.md, Go `Layout`).
/// A leaf has `split == 0` and a pane ID. A split node has two children `a` and `b`
/// (indexes into the node list). `ratio` is the share of `a` (left or top).
pub const LayoutNode = struct {
    pane: i32 = 0,
    split: i32 = 0,
    vertical: bool = false,
    ratio: f32 = 0.5,
    a: u16 = 0,
    b: u16 = 0,
};

/// Pane metadata from the layout state. The strings are owned by the terminal state.
pub const PaneMeta = struct {
    id: i32,
    title: []u8 = &.{},
    cwd: []u8 = &.{},
    location: []u8 = &.{},
    ended: bool = false,
    exit_code: i32 = 0,

    fn deinit(m: *PaneMeta, a: Allocator) void {
        a.free(m.title);
        a.free(m.cwd);
        a.free(m.location);
    }
};

/// A split pane that the root terminal state does not render itself.
pub const PaneView = struct { id: i32, view: *State };

/// Result of applying a layout state.
pub const LayoutResult = enum { stale, applied, empty };

/// One pane rectangle of the split tree, in logical coordinates.
pub const Tile = struct { pane: i32, rect: w.Rect };

/// One divider between the `a` and `b` children of a split node.
pub const Divider = struct { split: i32, vertical: bool, ratio: f32, rect: w.Rect, span: f32 };

const DividerDrag = struct {
    split: i32,
    start: f32,
    ratio: f32,
    span: f32,
    sent_at: f64 = -1,
    sent_ratio: f32,
};

/// Width of a divider between two panes (Go: 5).
pub const divider_px: f32 = 5;
/// Height of the label strip on top of each pane when the terminal has 2 or more panes.
pub const pane_strip_h: f32 = 22;
/// Minimum time between two `ratio` requests while the user drags a divider.
const ratio_interval_s: f64 = 0.05;
/// The daemon rejects larger sizes (docs/terminal-panes.md, Amendment 1).
const max_cols: u16 = 500;
const max_rows: u16 = 200;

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
/// GhosttyMouseEncoderSize. The padding is top, bottom, right, left.
const MouseSize = extern struct { size: usize = @sizeOf(MouseSize), screen_width: u32, screen_height: u32, cell_width: u32, cell_height: u32, padding: [4]u32 = @splat(0) };
const MousePosition = extern struct { x: f32, y: f32 };

const Native = struct {
    row_get: *const fn (u64, c_int, *anyopaque) callconv(.c) c_int,
    terminal_set: *const fn (Handle, c_int, ?*const anyopaque) callconv(.c) c_int,
    color_palette_default: *const fn (*[256]Rgb) callconv(.c) void,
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
    mouse_encoder_new: New,
    mouse_encoder_free: Free,
    mouse_encoder_setopt: *const fn (Handle, c_int, ?*const anyopaque) callconv(.c) void,
    mouse_encoder_setopt_from_terminal: *const fn (Handle, Handle) callconv(.c) void,
    mouse_encoder_encode: *const fn (Handle, Handle, [*]u8, usize, *usize) callconv(.c) c_int,
    mouse_event_new: New,
    mouse_event_free: Free,
    mouse_event_set_action: SetInt,
    mouse_event_set_button: SetInt,
    mouse_event_set_position: *const fn (Handle, MousePosition) callconv(.c) void,

    fn load(terminal: *vt.TerminalVT) !Native {
        var n: Native = undefined;
        inline for (@typeInfo(Native).@"struct".field_names) |name| {
            @field(n, name) = try terminal.lib.symbol(@FieldType(Native, name), "ghostty_" ++ name);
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
    mouse_encoder: Handle,
    mouse_event: Handle,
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
    opt_color_scheme: c_int,
    opt_color_fg: c_int,
    opt_color_bg: c_int,
    opt_color_cursor: c_int,
    opt_color_palette: c_int,
    scheme_light: c_int,
    scheme_dark: c_int,
    mouse_tracking_key: c_int,
    screen_key: c_int,
    alternate_screen: c_int,
    mouse_size_opt: c_int,
    wheel_up: c_int,
    wheel_down: c_int,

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
            try integer(try field(try field(mode_ty, "fields"), "value"), "offset") != @offsetOf(Mode, "value") or
            try integer(try field(types, "GhosttyMouseEncoderSize"), "size") != @sizeOf(MouseSize)) return error.InvalidTerminalAbi;
        const scroll_tags = try field(try field(types, "GhosttyTerminalScrollViewportTag"), "values");
        const data = try field(try field(types, "GhosttyTerminalData"), "values");
        const term_opts = try field(try field(types, "GhosttyTerminalOption"), "values");
        const schemes = try field(try field(types, "GhosttyColorScheme"), "values");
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
        const buttons = try field(try field(types, "GhosttyMouseButton"), "values");
        var mouse_encoder: Handle = undefined;
        var mouse_event: Handle = undefined;
        if (n.mouse_encoder_new(null, &mouse_encoder) != 0) return error.MouseEncoderInit;
        errdefer n.mouse_encoder_free(mouse_encoder);
        if (n.mouse_event_new(null, &mouse_event) != 0) return error.MouseEventInit;
        errdefer n.mouse_event_free(mouse_event);
        n.mouse_event_set_action(mouse_event, try integer(try field(try field(types, "GhosttyMouseAction"), "values"), "PRESS"));
        var d = InputDriver{
            .api = n,
            .encoder = encoder,
            .event = event,
            .mouse_encoder = mouse_encoder,
            .mouse_event = mouse_event,
            .delta_tag = try integer(scroll_tags, "DELTA"),
            .bottom_tag = try integer(scroll_tags, "BOTTOM"),
            .mode_key = try integer(data, "MODE"),
            .render_foreground_key = try integer(render, "COLOR_FOREGROUND"),
            .render_background_key = try integer(render, "COLOR_BACKGROUND"),
            .cursor_key = try integer(data, "COLOR_CURSOR"),
            .opt_color_scheme = try integer(term_opts, "COLOR_SCHEME"),
            .opt_color_fg = try integer(term_opts, "COLOR_FOREGROUND"),
            .opt_color_bg = try integer(term_opts, "COLOR_BACKGROUND"),
            .opt_color_cursor = try integer(term_opts, "COLOR_CURSOR"),
            .opt_color_palette = try integer(term_opts, "COLOR_PALETTE"),
            .scheme_light = try integer(schemes, "LIGHT"),
            .scheme_dark = try integer(schemes, "DARK"),
            .rows_key = try integer(render, "ROW_ITERATOR"),
            .raw_row_key = try integer(row_data, "RAW"),
            .wrap_key = try integer(row, "WRAP"),
            .mouse_tracking_key = try integer(data, "MOUSE_TRACKING"),
            .screen_key = try integer(data, "ACTIVE_SCREEN"),
            .alternate_screen = try integer(try field(try field(types, "GhosttyTerminalScreen"), "values"), "ALTERNATE"),
            .mouse_size_opt = try integer(try field(try field(types, "GhosttyMouseEncoderOption"), "values"), "SIZE"),
            .wheel_up = try integer(buttons, "FOUR"),
            .wheel_down = try integer(buttons, "FIVE"),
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
        d.api.mouse_event_free(d.mouse_event);
        d.api.mouse_encoder_free(d.mouse_encoder);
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
        const has_newline = std.mem.indexOfAny(u8, input, "\r\n") != null;
        const use_bracketed = mode.value or has_newline;
        const out = try a.alloc(u8, try std.math.add(usize, input.len, 32));
        var len: usize = 0;
        if (d.api.paste_encode(input.ptr, input.len, use_bracketed, out.ptr, out.len, &len) != 0 or len > out.len) {
            if (use_bracketed) {
                var wrapped: std.ArrayList(u8) = .empty;
                try wrapped.appendSlice(a, "\x1b[200~");
                try wrapped.appendSlice(a, input);
                try wrapped.appendSlice(a, "\x1b[201~");
                sink.emit(.{ .terminal_input = wrapped.items });
                return;
            }
            return error.PasteEncoding;
        }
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
    synced_theme_hash: u64 = 0,
    preedit: std.ArrayList(u8) = .empty,
    blink_origin: ?f64 = null,
    appearance: Appearance = .{},
    language: ws.Language = .en,
    hide_header: bool = false,
    cwd_hint: []const u8 = "",
    host_label: []const u8 = "",
    remote_target: []const u8 = "",
    pane_id: []const u8 = "",
    panes: []const PaneInfo = &.{},
    connecting: bool = false,
    exited: bool = false,
    exit_code: ?i32 = null,
    status_note: []const u8 = "",
    sel_anchor: ?CellPos = null,
    sel_head: ?CellPos = null,
    sel_active: bool = false,
    /// Padded cell area, in logical coordinates.
    viewport: w.Rect = .{},
    cols: u16 = 0,
    rows: u16 = 0,
    vt_cols: u16 = 0,
    vt_rows: u16 = 0,
    last_cols: u16 = 0,
    last_rows: u16 = 0,
    cell_width: f32 = 0,
    cell_height: f32 = 0,
    font_size: f32 = 13,
    pref_font_size: f32 = 13,
    wheel_remainder: f32 = 0,
    find_open: bool = false,
    focus_find: bool = false,
    /// Set while the user works in this terminal. A paint gives focus back
    /// after a blur, a click on chrome, a tab switch or a pane change.
    focus_claim: bool = false,
    focus_trap_seen: bool = false,
    focus_painted: u64 = 0,
    find_editor: Editor,
    find_active: usize = 0,
    find_matches: std.ArrayList(FindMatch) = .empty,
    /// Library path of the open VT. Split pane views open the same library.
    lib_path: []u8 = &.{},
    /// False for a split pane that is not the active pane. Such a pane draws no cursor.
    pane_focused: bool = true,
    /// True when the pane process of this view ended but the pane stays in the layout.
    pane_ended: bool = false,
    /// Split-pane layout tree (docs/terminal-panes.md). Index 0 is the root node.
    /// Empty when the terminal has one pane that this state renders itself.
    layout: std.ArrayList(LayoutNode) = .empty,
    layout_rev: i64 = 0,
    /// Active pane ID of the terminal (0 = not known).
    active_pane: i32 = 0,
    /// Pane ID that this root state renders and streams (0 = not known yet).
    root_pane: i32 = 0,
    /// The root pane left the layout (closePane). This state's VT stays idle.
    root_done: bool = false,
    pane_meta: std.ArrayList(PaneMeta) = .empty,
    pane_views: std.ArrayList(PaneView) = .empty,
    /// Pane that received the last pointer press, so a drag stays in its pane.
    pointer_pane: i32 = 0,
    drag: ?DividerDrag = null,
    /// Pane that fills the terminal area ("Maximize pane"), 0 = every pane shows.
    /// GUI-only view state (Go nativeTerminalView.zoom). Read it with zoom.zoomed.
    zoom_pane: i32 = 0,

    pub fn init(a: Allocator) !State {
        return .{ .allocator = a, .find_editor = try Editor.init(a, .{ .multiline = false }) };
    }

    pub fn adjustFontSize(s: *State, delta: f32) void {
        s.font_size = std.math.clamp(s.font_size + delta, 9, 32);
    }

    pub fn resetFontSize(s: *State) void {
        s.font_size = s.pref_font_size;
    }

    /// Replace the active terminal only after the DLL and input encoder load.
    pub fn open(s: *State, path: []const u8) !void {
        const init_cols: u16 = if (s.cols > 0) s.cols else if (s.last_cols > 0) s.last_cols else 80;
        const init_rows: u16 = if (s.rows > 0) s.rows else if (s.last_rows > 0) s.last_rows else 24;
        var terminal = try vt.TerminalVT.open(path, init_cols, init_rows);
        errdefer terminal.close();
        var driver = try InputDriver.init(s.allocator, &terminal);
        errdefer driver.deinit();
        if (!std.mem.eql(u8, s.lib_path, path)) {
            const owned = try s.allocator.dupe(u8, path);
            s.allocator.free(s.lib_path);
            s.lib_path = owned;
        }
        s.close();
        s.terminal = terminal;
        s.driver = driver;
        s.vt_cols = init_cols;
        s.vt_rows = init_rows;
        s.connecting = false;
        s.exited = false;
    }

    /// Resize only the local VT grid before feeding a historical replay segment
    /// emitted at `(cols, rows)` so wide prompts (e.g. zsh PROMPT_SP) do not wrap.
    pub fn resizeVtForReplay(s: *State, cols: u16, rows: u16) !void {
        if (cols == 0 or rows == 0) return;
        const term = if (s.terminal) |*t| t else return;
        if (s.vt_cols == cols and s.vt_rows == rows) return;
        try term.resize(cols, rows);
        s.vt_cols = cols;
        s.vt_rows = rows;
        s.dirty = true;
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
        s.vt_cols = 0;
        s.vt_rows = 0;
        s.dirty = true;
        s.synced_theme_hash = 0;
        s.wheel_remainder = 0;
        s.preedit.clearRetainingCapacity();
        s.blink_origin = null;
        s.pane_ended = false;
        s.clearSelection();
        s.clearLayout();
    }

    pub fn deinit(s: *State) void {
        s.close();
        s.allocator.free(s.lib_path);
        s.lib_path = &.{};
        s.preedit.deinit(s.allocator);
        s.find_matches.deinit(s.allocator);
        s.find_editor.deinit();
    }

    /// True when the terminal draws a split tree instead of one VT.
    pub fn hasLayout(s: *const State) bool {
        return s.layout.items.len > 0;
    }

    /// Number of panes in the layout (1 without a split tree).
    pub fn paneCount(s: *const State) usize {
        if (s.layout.items.len == 0) return 1;
        var n: usize = 0;
        for (s.layout.items) |node| {
            if (node.split == 0) n += 1;
        }
        return n;
    }

    /// True when the layout lists the pane.
    pub fn hasPane(s: *const State, id: i32) bool {
        if (id == 0) return false;
        if (s.layout.items.len == 0) return id == s.root_pane;
        for (s.layout.items) |node| {
            if (node.split == 0 and node.pane == id) return true;
        }
        return false;
    }

    /// The state that renders the pane, or null when no view exists for it yet.
    pub fn paneView(s: *State, id: i32) ?*State {
        if (id != 0 and id == s.root_pane and !s.root_done) return s;
        for (s.pane_views.items) |pv| {
            if (pv.id == id) return pv.view;
        }
        return null;
    }

    /// The state that receives keyboard input: the active pane's view.
    pub fn activeView(s: *State) *State {
        if (s.layout.items.len == 0) return s;
        return s.paneView(s.active_pane) orelse s;
    }

    pub fn paneMeta(s: *State, id: i32) ?*PaneMeta {
        for (s.pane_meta.items) |*m| {
            if (m.id == id) return m;
        }
        return null;
    }

    /// Create the VT view of a split pane. The view opens the same library as this state.
    pub fn ensurePaneView(s: *State, id: i32) !*State {
        if (s.paneView(id)) |v| return v;
        if (s.lib_path.len == 0) return error.TerminalClosed;
        const v = try s.allocator.create(State);
        errdefer s.allocator.destroy(v);
        v.* = try State.init(s.allocator);
        errdefer v.deinit();
        v.appearance = s.appearance;
        v.font_size = s.font_size;
        v.pref_font_size = s.pref_font_size;
        v.language = s.language;
        v.hide_header = true;
        v.last_cols = s.last_cols;
        v.last_rows = s.last_rows;
        try v.open(s.lib_path);
        try s.pane_views.append(s.allocator, .{ .id = id, .view = v });
        return v;
    }

    /// Mark a pane as ended. The pane stays visible with its last screen (Amendment 1).
    pub fn markPaneEnded(s: *State, id: i32) !void {
        if (s.paneView(id)) |v| {
            v.pane_ended = true;
            if (v != s) v.exited = true;
        }
        if (s.paneMeta(id)) |m| {
            m.ended = true;
            return;
        }
        try s.pane_meta.append(s.allocator, .{ .id = id, .ended = true });
    }

    /// True when every pane of the layout has ended.
    pub fn allPanesEnded(s: *State) bool {
        if (s.layout.items.len == 0) return false;
        for (s.layout.items) |node| {
            if (node.split != 0) continue;
            const m = s.paneMeta(node.pane) orelse return false;
            if (!m.ended) return false;
        }
        return true;
    }

    /// Replace the title and location of a pane from a stream update.
    pub fn notePaneTitle(s: *State, id: i32, title: []const u8, location: []const u8) !bool {
        const m = s.paneMeta(id) orelse blk: {
            try s.pane_meta.append(s.allocator, .{ .id = id });
            break :blk &s.pane_meta.items[s.pane_meta.items.len - 1];
        };
        var changed = false;
        if (title.len > 0 and !std.mem.eql(u8, m.title, title)) {
            const owned = try s.allocator.dupe(u8, title);
            s.allocator.free(m.title);
            m.title = owned;
            changed = true;
        }
        if (location.len > 0 and !std.mem.eql(u8, m.location, location)) {
            const owned = try s.allocator.dupe(u8, location);
            s.allocator.free(m.location);
            m.location = owned;
            changed = true;
        }
        return changed;
    }

    /// Set the ratio of a split node locally (divider drag before the daemon replies).
    pub fn setRatio(s: *State, split: i32, ratio: f32) void {
        for (s.layout.items) |*node| {
            if (node.split == split) node.ratio = std.math.clamp(ratio, 0.15, 0.85);
        }
    }

    /// Apply a layout state reply (docs/terminal-panes.md).
    /// `stale`: the state is older than the applied one, or it is malformed.
    /// `empty`: the state lists no pane, so the terminal ended.
    pub fn setLayout(s: *State, value: std.json.Value) !LayoutResult {
        if (value != .object) return .stale;
        const obj = value.object;
        if (obj.get("layout") == null and obj.get("panes") == null) return .stale;
        const rev = jsonInt(i64, obj.get("layout_rev")) orelse 0;
        if (rev < s.layout_rev) return .stale;
        const a = s.allocator;
        var nodes: std.ArrayList(LayoutNode) = .empty;
        defer nodes.deinit(a);
        if (obj.get("layout")) |root| {
            if (root == .object) _ = parseLayoutNode(a, &nodes, root, 0) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return .stale,
            };
        }
        var meta: std.ArrayList(PaneMeta) = .empty;
        defer {
            for (meta.items) |*m| m.deinit(a);
            meta.deinit(a);
        }
        if (obj.get("panes")) |list| {
            const items = if (list == .array) list.array.items else &.{};
            for (items) |item| {
                if (item != .object) continue;
                const id = jsonInt(i32, item.object.get("id")) orelse continue;
                try meta.append(a, .{ .id = id });
                const m = &meta.items[meta.items.len - 1];
                m.title = try a.dupe(u8, jsonStr(item.object.get("title")));
                m.cwd = try a.dupe(u8, jsonStr(item.object.get("cwd")));
                m.location = try a.dupe(u8, jsonStr(item.object.get("location")));
                m.ended = if (item.object.get("ended")) |e| e == .bool and e.bool else false;
                m.exit_code = jsonInt(i32, item.object.get("exit_code")) orelse 0;
            }
        }
        // Keep the local ratio of the divider that the user drags now.
        if (s.drag) |drag| {
            for (s.layout.items) |old| {
                if (old.split != drag.split) continue;
                for (nodes.items) |*node| {
                    if (node.split == drag.split) node.ratio = old.ratio;
                }
            }
        }
        std.mem.swap(std.ArrayList(LayoutNode), &s.layout, &nodes);
        std.mem.swap(std.ArrayList(PaneMeta), &s.pane_meta, &meta);
        s.layout_rev = rev;
        if (jsonInt(i32, obj.get("active"))) |active| {
            if (active > 0) s.active_pane = active;
        }
        zoom.prune(s);
        if (s.layout.items.len == 0) return .empty;
        if (s.root_pane != 0 and !s.hasPane(s.root_pane)) s.root_done = true;
        // One pane that this state streams: draw it without a split tree.
        if (s.layout.items.len == 1 and !s.root_done and (s.root_pane == 0 or s.layout.items[0].pane == s.root_pane)) {
            if (s.root_pane == 0) s.root_pane = s.layout.items[0].pane;
            s.layout.clearRetainingCapacity();
        }
        var i = s.pane_views.items.len;
        while (i > 0) {
            i -= 1;
            const pv = s.pane_views.items[i];
            if (s.hasPane(pv.id)) continue;
            pv.view.deinit();
            a.destroy(pv.view);
            _ = s.pane_views.orderedRemove(i);
        }
        for (s.pane_meta.items) |m| {
            if (!m.ended) continue;
            if (s.paneView(m.id)) |v| {
                v.pane_ended = true;
                if (v != s) v.exited = true;
            }
        }
        if (s.pointer_pane != 0 and !s.hasPane(s.pointer_pane)) s.pointer_pane = 0;
        if (s.drag) |drag| {
            var found = false;
            for (s.layout.items) |node| found = found or node.split == drag.split;
            if (!found) s.drag = null;
        }
        return .applied;
    }

    /// Drop the split tree and every pane view. A new start has one pane.
    pub fn clearLayout(s: *State) void {
        const a = s.allocator;
        s.zoom_pane = 0;
        for (s.pane_views.items) |pv| {
            pv.view.deinit();
            a.destroy(pv.view);
        }
        s.pane_views.deinit(a);
        s.pane_views = .empty;
        for (s.pane_meta.items) |*m| m.deinit(a);
        s.pane_meta.deinit(a);
        s.pane_meta = .empty;
        s.layout.deinit(a);
        s.layout = .empty;
        s.layout_rev = 0;
        s.active_pane = 0;
        s.root_pane = 0;
        s.root_done = false;
        s.pointer_pane = 0;
        s.drag = null;
    }

    /// Buffer a byte stream for the next scheduled render.
    pub fn feed(s: *State, bytes: []const u8) !void {
        const term = if (s.terminal) |*t| t else return error.TerminalClosed;
        if (bytes.len == 0) return;
        term.feed(bytes);
        s.dirty = true;
    }

    /// For daemon frame ticks. Consume VT mode changes even when the painted grid is identical.
    pub fn feedChanged(s: *State, bytes: []const u8) !bool {
        if (bytes.len == 0) return false;
        const term = if (s.terminal) |*t| t else return error.TerminalClosed;
        term.feed(bytes);
        const was_dirty = s.dirty;
        s.dirty = true;
        var next = try term.snapshotGrid(s.allocator);
        if (s.grid) |*prev| {
            if (!was_dirty and sameGrid(prev, &next)) {
                next.deinit();
                s.dirty = false;
                return false;
            }
            if (prev.scrollback_offset != next.scrollback_offset) s.clearSelection();
            prev.deinit();
        }
        s.grid = next;
        s.dirty = false;
        return true;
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

    /// Route whole wheel lines like ghostty: a mouse-tracking app gets wheel
    /// buttons 4/5 at `cell`, the alternate screen gets cursor keys while
    /// alternate scroll (DECSET 1007) is on, and other output scrolls the viewport.
    fn wheel(s: *State, lines: i64, cell: CellPos, sink: Sink) !void {
        const d = &s.driver.?;
        const t = &s.terminal.?;
        // Terminal input goes to the active pane, so an inactive split pane scrolls its own viewport.
        if (!s.pane_focused) return s.scroll(d.delta_tag, lines);
        var tracking = false;
        if (t.api.terminal_get(t.term, d.mouse_tracking_key, &tracking) != 0) return error.TerminalMode;
        if (tracking) {
            // Whole-pixel cells keep the encoder on the same cell as `cellAt`.
            const cw: u32 = @intFromFloat(@max(1, @round(s.cell_width)));
            const ch: u32 = @intFromFloat(@max(1, @round(s.cell_height)));
            const size = MouseSize{ .screen_width = cw * s.cols, .screen_height = ch * s.rows, .cell_width = cw, .cell_height = ch };
            d.api.mouse_encoder_setopt_from_terminal(d.mouse_encoder, t.term);
            d.api.mouse_encoder_setopt(d.mouse_encoder, d.mouse_size_opt, &size);
            d.api.mouse_event_set_button(d.mouse_event, if (lines < 0) d.wheel_up else d.wheel_down);
            d.api.mouse_event_set_position(d.mouse_event, .{ .x = (number(cell.col) + 0.5) * number(cw), .y = (number(cell.row) + 0.5) * number(ch) });
            var bytes: [64]u8 = undefined;
            var len: usize = 0;
            if (d.api.mouse_encoder_encode(d.mouse_encoder, d.mouse_event, &bytes, bytes.len, &len) != 0 or len > bytes.len) return error.MouseEncoding;
            if (len > 0) for (0..@abs(lines)) |_| sink.emit(.{ .terminal_input = bytes[0..len] });
            return;
        }
        var screen: c_int = 0;
        var alt_scroll = Mode{ .mode = 1007 };
        if (t.api.terminal_get(t.term, d.screen_key, &screen) != 0 or
            t.api.terminal_get(t.term, d.mode_key, &alt_scroll) != 0) return error.TerminalMode;
        if (screen == d.alternate_screen and alt_scroll.value) {
            for (0..@abs(lines)) |_| try d.key(t, if (lines < 0) 38 else 40, .{}, sink);
            return;
        }
        s.scroll(d.delta_tag, lines);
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
fn jsonInt(comptime T: type, value: ?std.json.Value) ?T {
    const v = value orelse return null;
    return switch (v) {
        .integer => |n| std.math.cast(T, n),
        else => null,
    };
}

fn jsonStr(value: ?std.json.Value) []const u8 {
    const v = value orelse return "";
    return if (v == .string) v.string else "";
}

/// Parse one layout node (Go JSON tags) and its children. Returns the node index.
fn parseLayoutNode(a: Allocator, nodes: *std.ArrayList(LayoutNode), value: std.json.Value, depth: u8) !u16 {
    if (value != .object or depth > 16 or nodes.items.len >= 64) return error.InvalidLayout;
    const obj = value.object;
    const index: u16 = @intCast(nodes.items.len);
    try nodes.append(a, .{});
    const split = jsonInt(i32, obj.get("split")) orelse 0;
    if (split == 0) {
        const pane = jsonInt(i32, obj.get("pane")) orelse 0;
        if (pane <= 0) return error.InvalidLayout;
        nodes.items[index].pane = pane;
        return index;
    }
    const first = try parseLayoutNode(a, nodes, obj.get("a") orelse return error.InvalidLayout, depth + 1);
    const second = try parseLayoutNode(a, nodes, obj.get("b") orelse return error.InvalidLayout, depth + 1);
    const raw_ratio: f64 = if (obj.get("ratio")) |r| switch (r) {
        .float => |f| f,
        .integer => |n| @floatFromInt(n),
        else => 0.5,
    } else 0.5;
    const ratio: f32 = if (std.math.isFinite(raw_ratio)) @floatCast(std.math.clamp(raw_ratio, 0.15, 0.85)) else 0.5;
    nodes.items[index] = .{
        .split = split,
        .vertical = if (obj.get("vertical")) |v| v == .bool and v.bool else false,
        .ratio = ratio,
        .a = first,
        .b = second,
    };
    return index;
}

/// Lay out the split tree inside `r`: one tile for each leaf (left/top first) and one
/// divider for each split node (Go nativeTerminalLayout).
pub fn tileLayout(a: Allocator, nodes: []const LayoutNode, index: usize, r: w.Rect, tiles: *std.ArrayList(Tile), dividers: *std.ArrayList(Divider)) !void {
    const node = nodes[index];
    if (node.split == 0) return tiles.append(a, .{ .pane = node.pane, .rect = r });
    const span = if (node.vertical) r.h else r.w;
    const first = @max(0, (span - divider_px) * node.ratio);
    const second = @max(0, span - divider_px - first);
    var ra: w.Rect = undefined;
    var rd: w.Rect = undefined;
    var rb: w.Rect = undefined;
    if (node.vertical) {
        ra = w.rect(r.x, r.y, r.w, first);
        rd = w.rect(r.x, r.y + first, r.w, @min(divider_px, span));
        rb = w.rect(r.x, r.y + first + divider_px, r.w, second);
    } else {
        ra = w.rect(r.x, r.y, first, r.h);
        rd = w.rect(r.x + first, r.y, @min(divider_px, span), r.h);
        rb = w.rect(r.x + first + divider_px, r.y, second, r.h);
    }
    try dividers.append(a, .{ .split = node.split, .vertical = node.vertical, .ratio = node.ratio, .rect = rd, .span = span });
    try tileLayout(a, nodes, node.a, ra, tiles, dividers);
    try tileLayout(a, nodes, node.b, rb, tiles, dividers);
}

/// Widget ID of the divider of a split node.
pub fn dividerId(split: i32) u64 {
    return w.childId(viewport_id, 0x5000 + @as(usize, @intCast(@max(0, split))));
}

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
            const grapheme = grid.grapheme(cell);
            if (grapheme.len == 0) try out.append(a, ' ');
            for (grapheme) |cp| {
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
    var scroll_moved = false;
    var scroll_trackpad = false;
    var scroll_ended = false;
    for (c.events.items) |event| {
        if (event.target != viewport_id) continue;
        switch (event.input) {
            .scroll => |wheel| {
                if (wheel.dy != 0) scroll_moved = true;
                if (wheel.source == .trackpad) scroll_trackpad = true;
            },
            .end_trackpad => scroll_ended = true,
            else => {},
        }
        try handleEvent(c, s, sink, event);
    }
    try c.holdScrollCadence(viewport_id, scroll_moved, scroll_trackpad, scroll_ended);
}

/// Apply one input event to one pane view.
fn handleEvent(c: *w.UiContext, s: *State, sink: Sink, event: anytype) !void {
    const driver = &s.driver.?;
    const term = &s.terminal.?;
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
        .blur, .cancel_ime => {
            s.sel_active = false;
            s.preedit.clearRetainingCapacity();
            s.blink_origin = null;
        },
        .preedit => |composition| {
            try s.preedit.replaceRange(s.allocator, 0, s.preedit.items.len, composition.bytes);
            s.blink_origin = null;
        },
        .scroll => |wheel| {
            s.wheel_remainder += wheel.dy / s.cell_height;
            const lines = @trunc(s.wheel_remainder);
            if (lines != 0) {
                try s.wheel(@intFromFloat(lines), cellAt(s, wheel.at), sink);
                s.wheel_remainder -= lines;
            }
        },
        .text, .commit => |bytes| {
            s.preedit.clearRetainingCapacity();
            s.blink_origin = null;
            s.clearSelection();
            s.followOutput();
            if (bytes.len > 0) sink.emit(.{ .terminal_input = bytes });
        },
        .key => |k| {
            const code = @backingInt(k.code);
            const is_mac = builtin.os.tag == .macos;
            const copy_cmd = (is_mac and k.mods.super and !k.mods.ctrl and !k.mods.alt) or
                (k.mods.ctrl and k.mods.shift and !k.mods.alt) or
                (k.mods.ctrl and !k.mods.alt and CellRange.selected(s) != null);
            if (k.code == .c and copy_cmd) {
                if (CellRange.selected(s)) |range| try copySelection(c, s, range);
                return;
            }
            if (k.mods.shift and !k.mods.ctrl and !k.mods.super and (k.code == .page_up or k.code == .page_down)) {
                const delta: i64 = s.rows;
                s.scroll(driver.delta_tag, if (k.code == .page_up) -delta else delta);
                return;
            }
            const paste_cmd = (is_mac and k.mods.super and !k.mods.ctrl and !k.mods.alt) or
                (k.mods.shift and k.mods.ctrl and !k.mods.alt);
            if ((k.code == .v and paste_cmd) or (code == 45 and k.mods.shift)) {
                s.clearSelection();
                s.followOutput();
                try driver.paste(term, c, sink);
                return;
            }
            const find_cmd = (is_mac and k.mods.super and !k.mods.ctrl and !k.mods.alt) or
                (k.mods.ctrl and k.mods.shift and !k.mods.alt);
            if (code == 'F' and find_cmd) {
                s.find_open = true;
                s.focus_find = true;
                c.requestFrame();
                return;
            }
            if (k.mods.primary() and !k.mods.alt) {
                if (code == 187 or code == 107 or code == '=') {
                    s.adjustFontSize(1);
                    c.requestFrame();
                    return;
                }
                if (code == 189 or code == 109 or code == '-') {
                    s.adjustFontSize(-1);
                    c.requestFrame();
                    return;
                }
                if (code == '0') {
                    s.resetFontSize();
                    c.requestFrame();
                    return;
                }
            }
            if (k.mods.super) return;
            s.clearSelection();
            s.followOutput();
            try driver.key(term, code, k.mods, sink);
        },
        .context => |point| {
            const mem = try c.memory(viewport_id);
            mem.ctx_menu_open = true;
            mem.ctx_menu_x = point.x;
            mem.ctx_menu_y = point.y;
            mem.ctx_menu_opened_serial = c.serial;
            c.requestFrame();
        },
        else => {},
    }
}

/// Route input of a split terminal: pointer input goes to the pane under the pointer
/// (a press there makes that pane active), keyboard input goes to the active pane.
fn handleSplitInput(c: *w.UiContext, s: *State, tiles: []const Tile, sink: Sink) !void {
    var scroll_moved = false;
    var scroll_trackpad = false;
    var scroll_ended = false;
    for (c.events.items) |event| {
        if (event.target != viewport_id) continue;
        switch (event.input) {
            .scroll => |wheel| {
                if (wheel.dy != 0) scroll_moved = true;
                if (wheel.source == .trackpad) scroll_trackpad = true;
            },
            .end_trackpad => scroll_ended = true,
            else => {},
        }
        const pane: i32 = switch (event.input) {
            .down, .context => |point| blk: {
                const id = tileAt(tiles, point.x, point.y) orelse break :blk s.active_pane;
                s.pointer_pane = id;
                if (id != s.active_pane) try focusPane(c, s, id, sink);
                break :blk id;
            },
            .move, .up => |point| if (s.pointer_pane != 0) s.pointer_pane else tileAt(tiles, point.x, point.y) orelse s.active_pane,
            .scroll => |wheel| tileAt(tiles, wheel.at.x, wheel.at.y) orelse s.active_pane,
            else => s.active_pane,
        };
        if (event.input == .up) s.pointer_pane = 0;
        const v = s.paneView(pane) orelse continue;
        if (v.terminal == null or v.driver == null) continue;
        try handleEvent(c, v, sink, event);
    }
    try c.holdScrollCadence(viewport_id, scroll_moved, scroll_trackpad, scroll_ended);
}

fn tileAt(tiles: []const Tile, x: f32, y: f32) ?i32 {
    for (tiles) |tile| {
        if (tile.rect.contains(.{ .x = x, .y = y })) return tile.pane;
    }
    return null;
}

/// Make a pane active locally and ask the daemon to focus it (Go: click on a pane).
fn focusPane(c: *w.UiContext, s: *State, id: i32, sink: Sink) !void {
    s.active_pane = id;
    sink.emit(.{ .terminal_focus_pane = try std.fmt.allocPrint(c.temp(), "{d}", .{id}) });
    c.requestFrame();
}

/// Drag a divider: update the ratio locally, send `ratio` at most every 50 ms
/// and once more on release (Go nativeTerminalLayout divider).
fn handleDividers(c: *w.UiContext, s: *State, dividers: []const Divider, sink: Sink) !void {
    for (c.events.items) |event| {
        const target = event.target orelse continue;
        for (dividers) |dv| {
            if (target != dividerId(dv.split)) continue;
            switch (event.input) {
                .down => |point| s.drag = .{
                    .split = dv.split,
                    .start = if (dv.vertical) point.y else point.x,
                    .ratio = dv.ratio,
                    .span = dv.span,
                    .sent_ratio = dv.ratio,
                },
                .move => |point| if (s.drag) |*drag| {
                    if (drag.split != dv.split or !event.dragging) continue;
                    const next = dragRatio(drag.*, if (dv.vertical) point.y else point.x);
                    s.setRatio(dv.split, next);
                    if (next != drag.sent_ratio and (drag.sent_at < 0 or c.now - drag.sent_at >= ratio_interval_s)) {
                        drag.sent_at = c.now;
                        drag.sent_ratio = next;
                        sink.emit(.{ .terminal_split_ratio = .{ .split = dv.split, .ratio = next } });
                    }
                },
                .up => |point| if (s.drag) |drag| {
                    if (drag.split != dv.split) continue;
                    const next = dragRatio(drag, if (dv.vertical) point.y else point.x);
                    s.setRatio(dv.split, next);
                    s.drag = null;
                    if (next != drag.sent_ratio) sink.emit(.{ .terminal_split_ratio = .{ .split = dv.split, .ratio = next } });
                },
                .blur => if (s.drag != null) {
                    s.drag = null;
                },
                else => {},
            }
            c.requestFrame();
        }
    }
}

fn dragRatio(drag: DividerDrag, pos: f32) f32 {
    if (drag.span <= divider_px) return drag.ratio;
    return std.math.clamp(drag.ratio + (pos - drag.start) / (drag.span - divider_px), 0.15, 0.85);
}

/// Fit a pane VT to its viewport. A changed cell size is reported for this pane
/// (`pane` 0 = the active pane of a terminal without a split tree).
fn fitPane(s: *State, term: *vt.TerminalVT, pane: i32, sink: Sink) !void {
    const cols = @min(countCells(s.viewport.w, s.cell_width), max_cols);
    const rows = @min(countCells(s.viewport.h, s.cell_height), max_rows);
    s.last_cols = cols;
    s.last_rows = rows;
    if (s.vt_cols != cols or s.vt_rows != rows) {
        try term.resize(cols, rows);
        s.vt_cols = cols;
        s.vt_rows = rows;
        s.clearSelection();
        s.dirty = true;
    }
    if (s.cols != cols or s.rows != rows) {
        s.cols = cols;
        s.rows = rows;
        sink.emit(.{ .terminal_resize = .{ .cols = cols, .rows = rows, .pane = pane } });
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
    if (!on_glass and backdrop[3] < 0.99 and c.palette.glass_level > 0.005 and !ui.theme.system_high_contrast) {
        const q = c.pixels(r);
        var lens = ui.theme.regularGlass(c.palette, @min(q[2], q[3]), c.scale, backdrop, 0.50, @splat(0));
        const raw_blur = ui.theme.glassBlur(6, c.palette.glass_level) * c.scale;
        lens.blur = if (raw_blur <= 0.35 * c.scale) 0 else if (c.palette.glass_level <= 0.75) @max(@as(f32, 8.0), raw_blur) else raw_blur;
        lens.lens[0] = @min(lens.lens[0], 12 * c.scale);
        lens.lens[1] = lens.lens[0] * 1.45;
        lens.lens[2] = 0;
        const clear_u = ui.theme.glassClearMix(c.palette.glass_level);
        const base_tone: [4]f32 = if (c.palette.dark) .{ 0.02, 0.98, 1.0, 1.12 } else .{ 0.0, 1.0, 1.0, 1.10 };
        lens.tone = .{
            std.math.lerp(base_tone[0], 0.0, clear_u),
            std.math.lerp(base_tone[1], 1.0, clear_u),
            1.0,
            std.math.lerp(base_tone[3], 1.0, clear_u),
        };
        try c.scene.backdropGlassLens(q, 0, lens);
        return;
    }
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

const AsciiGlyphCache = struct {
    table: [4][128]?ui.text.Glyph = @splat(@splat(null)),

    fn lookup(self: *AsciiGlyphCache, c: *w.UiContext, cp: u21, spec: ui.text.FontSpec, bold: bool, italic: bool) !ui.text.Glyph {
        if (cp < 128) {
            const style_idx: usize = (@as(usize, @intFromBool(bold)) << 1) | @as(usize, @intFromBool(italic));
            const slot = &self.table[style_idx][cp];
            if (slot.*) |g| return g;
            const g = try c.text.glyph(cp, spec);
            slot.* = g;
            return g;
        }
        return c.text.glyph(cp, spec);
    }
};

fn foregroundGlyphs(c: *w.UiContext, cell: *const vt.Cell, grapheme: []const u32, r: w.Rect, font: ui.text.FontSpec, ascent: f32, ink: w.Color, ascii: ?*AsciiGlyphCache) !void {
    if (cell.attrs.invisible or cell.width == .SPACER_HEAD or cell.width == .SPACER_TAIL) return;
    var spec = font;
    if (cell.attrs.bold) spec.weight = .bold;
    spec.italic = cell.attrs.italic;
    const box = c.pixels(r);
    var advance: f32 = 0;
    for (grapheme) |cp| {
        if (cp == 0x200d or cp == 0xfe0f or cp == 0xfe0e) continue;
        const scalar_cp = std.math.cast(u21, cp) orelse 0xfffd;
        const g = if (ascii) |cache|
            try cache.lookup(c, scalar_cp, spec, cell.attrs.bold, cell.attrs.italic)
        else
            try c.text.glyph(scalar_cp, spec);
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
}

fn foregroundDecorations(c: *w.UiContext, cell: *const vt.Cell, r: w.Rect, ink: w.Color) !void {
    if (cell.attrs.invisible or cell.width == .SPACER_HEAD or cell.width == .SPACER_TAIL) return;
    const box = c.pixels(r);
    const thickness = @max(1, @round(c.scale));
    if (cell.attrs.underline) try c.scene.box(.{ box[0], box[1] + box[3] - thickness * 2, box[2], thickness }, 0, ink);
    if (cell.attrs.strikethrough) try c.scene.box(.{ box[0], box[1] + @floor(box[3] * 0.5), box[2], thickness }, 0, ink);
    if (cell.attrs.overline) try c.scene.box(.{ box[0], box[1], box[2], thickness }, 0, ink);
}

/// `find` owns the find bar state whose matches this grid shows (null: no matches).
fn drawGrid(c: *w.UiContext, s: *State, font: ui.text.FontSpec, ascent: f32, find: ?*const State) !void {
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
    // Pass 1: emit all cell backgrounds, selection spans, and find highlights together
    // so they batch into a single solid-rect GPU draw call instead of switching per row.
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
            if (range.span(y, row)) |span| try c.box(cellRect(s, span.start, y, span.end - span.start), 0, ui.theme.withAlpha(c.palette.accent, 0.24));
        }
        if (find) |f| if (f.find_open and f.find_matches.items.len > 0) {
            for (f.find_matches.items, 0..) |m, mi| {
                if (m.row != y or m.col_end <= m.col_start) continue;
                const active = mi == f.find_active;
                const tint = ui.theme.withAlpha(if (active) c.palette.warning else c.palette.accent, if (active) 0.42 else 0.22);
                try c.box(cellRect(s, m.col_start, y, m.col_end - m.col_start), 2, tint);
            }
        };
    }
    // Pass 2: emit all glyphs across the grid in one contiguous glyph batch.
    var ascii_cache: AsciiGlyphCache = .{};
    var has_decorations = false;
    for (0..grid.rows) |y| {
        const row = grid.cells[y * grid.cols ..][0..grid.cols];
        for (row, 0..) |*cell, col| {
            if (cell.attrs.underline or cell.attrs.strikethrough or cell.attrs.overline) has_decorations = true;
            const grapheme = grid.grapheme(cell);
            if (grapheme.len == 0) continue;
            var ink = colors.foregroundInk(cell.*);
            if (cell.attrs.dim) ink = ui.theme.mix(colors.background(cell.*) orelse colors.bg, ink, 0.58);
            try foregroundGlyphs(c, cell, grapheme, cellRect(s, col, y, if (cell.width == .WIDE) 2 else 1), font, ascent, ink, &ascii_cache);
        }
    }
    // Pass 3: emit underline / strikethrough / overline rules only if present.
    if (has_decorations) {
        for (0..grid.rows) |y| {
            const row = grid.cells[y * grid.cols ..][0..grid.cols];
            for (row, 0..) |*cell, col| {
                if (!cell.attrs.underline and !cell.attrs.strikethrough and !cell.attrs.overline) continue;
                var ink = colors.foregroundInk(cell.*);
                if (cell.attrs.dim) ink = ui.theme.mix(colors.background(cell.*) orelse colors.bg, ink, 0.58);
                try foregroundDecorations(c, cell, cellRect(s, col, y, if (cell.width == .WIDE) 2 else 1), ink);
            }
        }
    }
    const cur = grid.cursor;
    if (s.exited or s.pane_ended or !s.pane_focused or c.layout.focused != viewport_id) {
        s.blink_origin = null;
        return;
    }
    // Keep the input method enabled while the terminal has focus. Agent TUIs
    // hide the VT cursor and draw their own, and scrollback moves the cursor
    // out of view. The shell still reads typed and composed text in both cases.
    const live = cur.in_view and grid.scrollback_offset >= grid.total_rows -| grid.rows;
    const col: usize = if (live) cur.x -| @as(u16, @intFromBool(cur.wide_tail)) else 0;
    const row: usize = if (live) cur.y else grid.rows -| 1;
    const cell = grid.at(col, row) orelse return;
    const r = cellRect(s, col, row, if (cell.width == .WIDE) 2 else 1);
    c.setImeCaret(viewport_id, c.pixels(r), .{});
    if (live and cur.visible and c.scheduler.window_focused) {
        try drawCursor(c, s, cur, cell, r, font, ascent, colors);
    } else s.blink_origin = null;
    if (s.preedit.items.len != 0) {
        const extent = (try c.text.measure(s.preedit.items, font, 0)).width / c.scale;
        const pre = w.rect(r.x, r.y, @min(extent, s.viewport.right() - r.x), r.h);
        try c.box(pre, 0, colors.bg);
        try c.labelStyled(pre, s.preedit.items, .{ .mono = true, .px = s.font_size, .color = colors.fg });
        try c.box(w.rect(pre.x, pre.bottom() - 2, pre.w, 1), 0, colors.fg);
    }
}

fn drawCursor(c: *w.UiContext, s: *State, cur: vt.Cursor, cell: *const vt.Cell, r: w.Rect, font: ui.text.FontSpec, ascent: f32, colors: GridColors) !void {
    const term = &s.terminal.?;
    if (!c.scheduler.reduce_motion and s.preedit.items.len == 0) {
        if (s.blink_origin == null) s.blink_origin = c.now;
        const phase = @mod(@max(0, c.now - s.blink_origin.?), 1.060);
        const lit = phase < 0.530;
        c.scheduleWake(if (lit) 0.530 - phase else 1.060 - phase);
        if (!lit) return;
    } else s.blink_origin = null;
    var rgb: Rgb = undefined;
    const color = s.appearance.cursor_color orelse blk: {
        if (term.api.terminal_get(term.term, s.driver.?.cursor_key, &rgb) == 0) {
            break :blk ui.theme.ensureCursorContrast(ui.theme.rgb(rgb.r, rgb.g, rgb.b), colors.bg, colors.fg);
        }
        break :blk ui.theme.ensureCursorContrast(c.palette.terminal_cursor, colors.bg, colors.fg);
    };
    const stroke = @max(2, @round(2.0 * c.scale)) / c.scale;
    const cursor_shape: vt.CursorShape = switch (s.appearance.cursor_shape) {
        .program => cur.shape,
        .bar => .BAR,
        .underline => .UNDERLINE,
        .block => .BLOCK,
    };
    const eff_opacity: u8 = if (s.appearance.cursor_opacity_set or s.appearance.cursor_opacity != 100)
        s.appearance.cursor_opacity
    else if (cursor_shape == .BLOCK)
        40
    else
        100;
    const opacity = number(@min(eff_opacity, 100)) / 100;
    const ink = ui.theme.withAlpha(color, opacity);
    switch (cursor_shape) {
        .BAR => try c.box(w.rect(r.x, r.y, @min(stroke, r.w), r.h), 0, ink),
        .UNDERLINE => try c.box(w.rect(r.x, r.bottom() - @min(stroke, r.h), r.w, @min(stroke, r.h)), 0, ink),
        .BLOCK_HOLLOW => try c.border(r, 0, .{ 0, 0, 0, 0 }, ink, stroke),
        .BLOCK => {
            try c.box(r, 0, ink);
            if (opacity > 0) {
                const glyph_ink = ui.theme.withAlpha(if (ui.theme.relativeLuminance(color) < 0.179) ui.theme.rgb(255, 255, 255) else ui.theme.rgb(0, 0, 0), opacity);
                try foregroundGlyphs(c, cell, s.grid.?.grapheme(cell), r, font, ascent, glyph_ink, null);
                try foregroundDecorations(c, cell, r, glyph_ink);
            }
        },
    }
}

fn countCells(extent: f32, advance: f32) u16 {
    return @intFromFloat(std.math.clamp(@floor(extent / advance), 1, 65535));
}

/// Find the query of `s` in the grid of `src` (the active pane view).
fn updateFindMatches(s: *State, src: *const State, a: Allocator) !void {
    s.find_matches.clearRetainingCapacity();
    if (!s.find_open) return;
    const query = s.find_editor.text();
    if (query.len == 0) {
        s.find_active = 0;
        return;
    }
    const grid = &(src.grid orelse return);
    var line_buf: std.ArrayList(u8) = .empty;
    var byte_to_col: std.ArrayList(u16) = .empty;
    for (0..grid.rows) |y| {
        line_buf.clearRetainingCapacity();
        byte_to_col.clearRetainingCapacity();
        const row = grid.cells[y * grid.cols ..][0..grid.cols];
        for (row, 0..) |*cell, col| {
            if (cell.width == .SPACER_TAIL or cell.width == .SPACER_HEAD) continue;
            const g = grid.grapheme(cell);
            if (g.len == 0) {
                try line_buf.append(a, ' ');
                try byte_to_col.append(a, @intCast(col));
            } else {
                for (g) |cp| {
                    var tmp: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(std.math.cast(u21, cp) orelse 0xfffd, &tmp) catch continue;
                    for (tmp[0..n]) |b| {
                        try line_buf.append(a, b);
                        try byte_to_col.append(a, @intCast(col));
                    }
                }
            }
        }
        var search_from: usize = 0;
        while (search_from < line_buf.items.len) {
            const rel = std.ascii.findIgnoreCase(line_buf.items[search_from..], query) orelse break;
            const start_b = search_from + rel;
            const end_b = start_b + query.len;
            if (start_b < byte_to_col.items.len and end_b > 0 and end_b - 1 < byte_to_col.items.len) {
                const c0 = byte_to_col.items[start_b];
                const c1 = @min(grid.cols, byte_to_col.items[end_b - 1] + 1);
                try s.find_matches.append(s.allocator, .{ .row = @intCast(y), .col_start = c0, .col_end = c1 });
            }
            search_from = start_b + @max(@as(usize, 1), query.len);
        }
    }
    if (s.find_matches.items.len == 0) {
        s.find_active = 0;
    } else if (s.find_active >= s.find_matches.items.len) {
        s.find_active = 0;
    }
}

fn findBar(c: *w.UiContext, bar: w.Rect, s: *State) !void {
    const p = c.palette;
    try c.box(bar, 0, ui.theme.withAlpha(p.toolbar, ui.theme.glassTint(0.44, p.glass_level)));
    try c.box(w.rect(bar.x, bar.bottom() - 1, bar.w, 1), 0, ui.theme.withAlpha(ui.glass.liquidGlassBorder(p), 0.6));
    const row = bar.inset(.symmetric(6, 3));
    const bw: f32 = 26;
    const count_w: f32 = 60;
    const field_w = @max(60, row.w - bw * 3 - count_w - 6);
    if (s.focus_find and c.layout.focus_trap == null) {
        c.layout.focused = find_input_id;
        s.focus_find = false;
        s.find_editor.selectAll();
    }
    for (c.events.items) |ev| {
        if (ev.target == find_input_id and ev.input == .key and ev.input.key.code == .escape) {
            s.find_open = false;
            _ = c.layout.setFocus(viewport_id);
            c.requestFrame();
            return;
        }
    }
    const res = try w.textInput(c, find_input_id, w.rect(row.x, row.y, field_w, row.h), &s.find_editor, .{
        .placeholder = tr(s.language, "Find in terminal…", "在终端中查找…"),
        .font = .{ .px = 12 },
        .leading_inset = 20,
    });
    try c.icon(.search, w.rect(row.x + 8, row.y + (row.h - 13) / 2, 13, 13), p.icon_muted);
    if (res.changed) s.find_active = 0;
    if (res.submitted and s.find_matches.items.len > 0) {
        s.find_active = (s.find_active + 1) % s.find_matches.items.len;
    }
    var cnt_buf: [32]u8 = undefined;
    const total = s.find_matches.items.len;
    const active = if (total == 0) 0 else s.find_active + 1;
    const cnt = try std.fmt.bufPrint(&cnt_buf, "{d}/{d}", .{ active, total });
    try c.label(w.rect(row.x + field_w + 4, row.y, count_w, row.h), cnt, 11, p.text_muted, true);
    const bx = row.x + field_w + count_w + 6;
    if ((try w.iconButton(c, find_prev_id, w.rect(bx, row.y, bw, row.h), .chevron_up, .{ .tooltip = tr(s.language, "Previous match", "上一个"), .disabled = total == 0 })).clicked and total > 0) {
        s.find_active = (s.find_active + total - 1) % total;
        c.requestFrame();
    }
    if ((try w.iconButton(c, find_next_id, w.rect(bx + bw, row.y, bw, row.h), .chevron_down, .{ .tooltip = tr(s.language, "Next match", "下一个"), .disabled = total == 0 })).clicked and total > 0) {
        s.find_active = (s.find_active + 1) % total;
        c.requestFrame();
    }
    if ((try w.iconButton(c, find_close_id, w.rect(bx + bw * 2, row.y, bw, row.h), .x, .{ .tooltip = tr(s.language, "Close find", "关闭查找") })).clicked) {
        s.find_open = false;
        _ = c.layout.setFocus(viewport_id);
        c.requestFrame();
    }
}

fn header(c: *w.UiContext, bar: w.Rect, s: *State, sink: Sink) !void {
    const p = c.palette;
    try c.box(bar, 0, ui.theme.withAlpha(p.toolbar, ui.theme.glassTint(0.44, p.glass_level)));
    try ui.glass.paintLiquidGlassBevel(c, bar, 0, false);
    try c.box(w.rect(bar.x, bar.bottom() - 1, bar.w, 1), 0, ui.theme.withAlpha(ui.glass.liquidGlassBorder(p), 0.6));

    const has_multi = s.panes.len > 1 or s.paneCount() > 1;
    const show_extras = bar.w >= 420;
    const show_zoom = bar.w >= 520;
    const bw: f32 = @min(26, bar.w / 10);
    const btn_y = bar.y + (bar.h - 26) / 2;
    const btn_count: usize = 3 + (if (show_extras) @as(usize, 3) else 0) + (if (show_extras and has_multi) @as(usize, 1) else 0) + (if (show_extras and s.paneCount() > 1) @as(usize, 1) else 0) + (if (show_zoom) @as(usize, 2) else 0);
    const controls = bar.right() - 6 - bw * number(btn_count);

    // Program status pill on the left
    const pill_w = @max(0, controls - bar.x - 10);
    if (pill_w > 48) {
        const pill_r = w.rect(bar.x + 6, bar.y + 4, pill_w, bar.h - 8);
        try c.border(pill_r, 8, ui.glass.glassCardFill(p), ui.glass.glassCardBorder(p), 1);
        try c.icon(.terminal, w.rect(pill_r.x + 7, pill_r.y + (pill_r.h - 15) / 2, 15, 15), p.icon_muted);
        const dot = if (s.connecting) p.warning else if (s.exited or s.terminal == null) p.text_subtle else p.success;
        try c.box(w.rect(pill_r.x + 26, pill_r.y + (pill_r.h - 6) / 2, 6, 6), 3, dot);
        const osc_title = if (s.activeView().grid) |grid| grid.title else "";
        const title = if (osc_title.len > 0) osc_title else tr(s.language, "Terminal", "终端");
        const location = if (s.remote_target.len > 0) s.remote_target else if (s.cwd_hint.len > 0) s.cwd_hint else s.host_label;
        var exit_w: f32 = 0;
        if (s.exited) {
            var ebuf: [24]u8 = undefined;
            const elbl = if (s.exit_code) |code|
                try std.fmt.bufPrint(&ebuf, "{s} {d}", .{ tr(s.language, "Exit", "退出"), code })
            else
                tr(s.language, "Exited", "已退出");
            exit_w = @min(66, number(elbl.len) * 6.5 + 12);
            const tone: w.Tone = if (s.exit_code) |code| (if (code == 0) .neutral else .danger) else .neutral;
            try w.badge(c, w.rect(pill_r.right() - exit_w - 4, pill_r.y + 4, exit_w, pill_r.h - 8), elbl, tone);
        }
        // Pane count badge of a split terminal: "N panes" or "Zoomed · N" (Go cli-hdr-pane-badge).
        var panes_w: f32 = 0;
        if (s.paneCount() > 1) {
            const plbl = try zoom.badgeLabel(c.temp(), s);
            panes_w = @min(120, 14 + (try c.text.measure(plbl, .{ .px = 11 * c.scale }, 0)).width / c.scale);
            try w.badge(c, w.rect(pill_r.right() - exit_w - panes_w - 8, pill_r.y + 4, panes_w, pill_r.h - 8), plbl, .neutral);
            panes_w += 4;
        }
        const tx = pill_r.x + 37;
        const avail = @max(0, pill_r.right() - tx - exit_w - panes_w - 8);
        const title_w = if (location.len == 0) avail else @min(avail * 0.45, 4 + (try c.text.measure(title, .{ .px = 12.5 * c.scale, .weight = .medium }, 0)).width / c.scale);
        try c.labelStyled(w.rect(tx, pill_r.y, title_w, pill_r.h), title, .{ .px = 12.5, .weight = .medium, .ellipsis = true });
        if (location.len > 0 and avail > title_w + 16) {
            try c.labelStyled(w.rect(tx + title_w + 6, pill_r.y, avail - title_w - 6, pill_r.h), location, .{ .px = 11.5, .mono = true, .color = p.text_muted, .ellipsis = true });
        }
    }

    var cx = controls;
    if (show_extras) {
        if ((try w.iconButton(c, split_h_id, w.rect(cx, btn_y, bw, 26), .panel_right, .{ .tooltip = tr(s.language, "Split right", "向右分屏") })).clicked) {
            zoom.set(s, 0);
            sink.emit(.terminal_split_h);
        }
        cx += bw;
        if ((try w.iconButton(c, split_v_id, w.rect(cx, btn_y, bw, 26), .panel_bottom, .{ .tooltip = tr(s.language, "Split below", "向下分屏") })).clicked) {
            zoom.set(s, 0);
            sink.emit(.terminal_split_v);
        }
        cx += bw;
        if (has_multi) {
            if ((try w.iconButton(c, close_pane_id, w.rect(cx, btn_y, bw, 26), .x, .{ .tooltip = tr(s.language, "Close pane", "关闭分屏") })).clicked) sink.emit(.{ .terminal_close_pane = if (s.hasLayout()) try std.fmt.allocPrint(c.temp(), "{d}", .{s.active_pane}) else s.pane_id });
            cx += bw;
        }
        if (s.paneCount() > 1) {
            if ((try w.iconButton(c, pane_zoom_id, w.rect(cx, btn_y, bw, 26), zoom.icon(s, s.active_pane), .{ .active = zoom.zoomed(s) != 0, .tooltip = zoom.tooltip(s, s.active_pane) })).clicked) {
                _ = zoom.toggleActive(s);
                c.requestFrame();
            }
            cx += bw;
        }
        if (show_zoom) {
            if ((try w.iconButton(c, zoom_out_id, w.rect(cx, btn_y, bw, 26), .zoom_out, .{ .tooltip = tr(s.language, "Decrease font size", "缩小字号") })).clicked) {
                s.adjustFontSize(-1);
                c.requestFrame();
            }
            cx += bw;
            if ((try w.iconButton(c, zoom_in_id, w.rect(cx, btn_y, bw, 26), .zoom_in, .{ .tooltip = tr(s.language, "Increase font size", "放大字号") })).clicked) {
                s.adjustFontSize(1);
                c.requestFrame();
            }
            cx += bw;
        }
        if ((try w.iconButton(c, find_toggle_id, w.rect(cx, btn_y, bw, 26), .search, .{ .active = s.find_open, .tooltip = tr(s.language, "Find in terminal", "在终端中查找"), .disabled = s.terminal == null })).clicked) {
            s.find_open = !s.find_open;
            s.focus_find = s.find_open;
            c.requestFrame();
        }
        cx += bw;
    }

    const actions = [_]struct { id: u64, icon: w.IconId, tip: []const u8, action: ws.WorkspaceAction, disabled: bool }{
        .{ .id = clear_id, .icon = .trash_2, .tip = tr(s.language, "Clear", "清屏"), .action = .terminal_clear, .disabled = s.terminal == null },
        .{ .id = restart_id, .icon = .rotate_ccw, .tip = tr(s.language, "Reopen", "重新打开"), .action = .terminal_restart, .disabled = s.connecting },
        .{ .id = settings_id, .icon = .sliders_horizontal, .tip = tr(s.language, "Terminal settings", "终端设置"), .action = .terminal_open_settings, .disabled = false },
    };
    for (actions, 0..) |action, i| {
        const tile = w.rect(cx + bw * number(i), btn_y, bw, 26);
        if ((try w.iconButton(c, action.id, tile, action.icon, .{ .tooltip = action.tip, .disabled = action.disabled })).clicked) sink.emit(action.action);
    }
}

fn paneBar(c: *w.UiContext, bar: w.Rect, s: *State, sink: Sink) !void {
    const p = c.palette;
    try c.box(bar, 0, ui.theme.withAlpha(p.toolbar, ui.theme.glassTint(0.36, p.glass_level)));
    try c.box(w.rect(bar.x, bar.bottom() - 1, bar.w, 1), 0, ui.theme.withAlpha(ui.glass.liquidGlassBorder(p), 0.6));
    const tab_w = @min(140, (bar.w - 8) / number(s.panes.len));
    if (tab_w <= 4 or s.panes.len == 0) return;
    const tiles = try c.temp().alloc(w.Rect, s.panes.len);
    const hits = try c.temp().alloc(w.Interaction, s.panes.len);
    var current: usize = 0;
    for (s.panes, tiles, 0..) |pane, *tile, i| {
        tile.* = w.rect(bar.x + 4 + number(i) * tab_w, bar.y + 3, tab_w - 4, bar.h - 6);
        if (pane.active) current = i;
    }
    const choice = try ui.liquid.choose(c, pane_tab_base_id, tiles, current, .{ .hits = hits, .bar = true });
    var lens = choice.lens;
    lens.track_bounds = null;
    try lens.paintRest(c, lens.bounds, 7, 1);
    const hov_bg = ui.theme.withAlpha(p.text, if (p.dark) 0.06 else 0.045);
    for (s.panes, tiles, hits, 0..) |pane, tr_r, hit, i| {
        const active = choice.index == i;
        if (!active and hit.hovered and c.pressed == null) try c.box(tr_r, 7, hov_bg);
        if (hit.focused and c.focus_visible) try c.border(tr_r, 7, @splat(0), p.focus, 1 / c.scale);
        try c.labelWeight(tr_r.inset(.symmetric(6, 0)), if (pane.title.len > 0) pane.title else pane.id, 11.5, if (active) .semibold else .medium, if (active or hit.hovered) p.text else p.text_muted, true);
        if (active and choice.activated and !pane.active) sink.emit(.{ .terminal_focus_pane = pane.id });
    }
    try lens.paintTravelOverlay(c, lens.bounds, 7, 1);
}

fn emptyState(c: *w.UiContext, canvas: w.Rect, s: *State, sink: Sink) !void {
    const p = c.palette;
    const width = @min(390, @max(0, canvas.w - 16));
    const stacked = width < 254;
    const actions_height: f32 = if (stacked) 64 else 30;
    const preferred_height = 136 + actions_height + @as(f32, if (s.status_note.len > 0) 20 else 0);
    const height = @min(preferred_height, canvas.h);
    const card = w.rect(canvas.x + (canvas.w - width) / 2, canvas.y + (canvas.h - height) / 2, width, height);
    try c.border(card, 14, ui.glass.glassCardFill(p), ui.glass.glassCardBorder(p), 1);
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
    if ((try w.button(c, open_id, open, .{ .variant = .primary, .leading = .terminal, .disabled = s.connecting, .label = if (s.exited) tr(s.language, "Reopen", "重新打开") else tr(s.language, "Open terminal", "打开终端") })).clicked) sink.emit(.terminal_restart);
    if ((try w.button(c, empty_settings_id, settings, .{ .variant = .ghost, .label = tr(s.language, "Terminal settings", "终端设置") })).clicked) sink.emit(.terminal_open_settings);
}

fn sameGrid(a: *const vt.Grid, b: *const vt.Grid) bool {
    if (a.cols != b.cols or a.rows != b.rows or a.scrollback_offset != b.scrollback_offset or a.total_rows != b.total_rows or
        !std.meta.eql(a.cursor, b.cursor) or !std.mem.eql(u8, a.title, b.title)) return false;
    for (a.cells, b.cells) |*left, *right| {
        if (left.codepoint != right.codepoint or left.width != right.width or !std.meta.eql(left.fg, right.fg) or
            !std.meta.eql(left.bg, right.bg) or !std.meta.eql(left.attrs, right.attrs) or
            ((left.has_cluster or right.has_cluster) and !std.mem.eql(u32, a.grapheme(left), b.grapheme(right)))) return false;
    }
    return true;
}

fn colorToRgb(col: w.Color) Rgb {
    return .{
        .r = @intFromFloat(@round(std.math.clamp(col[0], 0, 1) * 255)),
        .g = @intFromFloat(@round(std.math.clamp(col[1], 0, 1) * 255)),
        .b = @intFromFloat(@round(std.math.clamp(col[2], 0, 1) * 255)),
    };
}

/// Sync effective Light/Dark color scheme, default fg/bg/cursor, and 16-color ANSI palette into
/// libghostty-vt whenever theme or terminal appearance changes (zero work on steady frames).
fn syncThemeColors(c: *w.UiContext, s: *State) void {
    const term = &(s.terminal orelse return);
    const driver = &(s.driver orelse return);
    const bg = ui.theme.withAlpha(s.appearance.bg_color orelse c.palette.terminal_bg, 1);
    const fg = ui.theme.withAlpha(s.appearance.fg_color orelse c.palette.terminal_fg, 1);
    const is_light_bg = ui.theme.relativeLuminance(bg) > 0.35;
    const cur = s.appearance.cursor_color orelse ui.theme.ensureCursorContrast(c.palette.terminal_cursor, bg, fg);
    const bg_rgb = colorToRgb(bg);
    const fg_rgb = colorToRgb(fg);
    const cur_rgb = colorToRgb(cur);
    const defaults = ui.theme.terminalAnsiDefaults(is_light_bg);

    var h = std.hash.Wyhash.init(0x5445524d);
    h.update(&.{ @intFromBool(is_light_bg), bg_rgb.r, bg_rgb.g, bg_rgb.b, fg_rgb.r, fg_rgb.g, fg_rgb.b, cur_rgb.r, cur_rgb.g, cur_rgb.b });
    var ansi16: [16]Rgb = undefined;
    for (0..16) |i| {
        ansi16[i] = if (s.appearance.ansi[i]) |custom| colorToRgb(custom) else .{ .r = defaults[i][0], .g = defaults[i][1], .b = defaults[i][2] };
        h.update(&.{ ansi16[i].r, ansi16[i].g, ansi16[i].b });
    }
    const sig = h.final();
    if (sig == s.synced_theme_hash) return;
    s.synced_theme_hash = sig;

    const scheme: c_int = if (is_light_bg) driver.scheme_light else driver.scheme_dark;
    _ = driver.api.terminal_set(term.term, driver.opt_color_scheme, &scheme);
    _ = driver.api.terminal_set(term.term, driver.opt_color_bg, &bg_rgb);
    _ = driver.api.terminal_set(term.term, driver.opt_color_fg, &fg_rgb);
    _ = driver.api.terminal_set(term.term, driver.opt_color_cursor, &cur_rgb);
    var pal256: [256]Rgb = undefined;
    driver.api.color_palette_default(&pal256);
    for (0..16) |i| pal256[i] = ansi16[i];
    _ = driver.api.terminal_set(term.term, driver.opt_color_palette, &pal256);
    s.dirty = true;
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

/// Keeps keyboard focus in the terminal across layout changes (Go
/// terminal_focus_escape). Focusing the terminal starts a claim. While the
/// claim holds, the paint focuses the terminal again when focus was dropped
/// (window blur), when an overlay closed, when the terminal comes back after a
/// tab switch, or when focus sits on the terminal's own chrome (header, pane
/// tabs, split buttons). Focus on a text control or on a control outside the
/// terminal ends the claim. Open overlays keep their focus trap, and an
/// unfocused window waits.
pub fn keepFocus(c: *w.UiContext, s: *State, pane: w.Rect) void {
    const reappeared = s.focus_painted +% 1 != c.serial;
    s.focus_painted = c.serial;
    if (c.layout.focus_trap != null) {
        s.focus_trap_seen = true;
        return;
    }
    const trap_closed = s.focus_trap_seen;
    s.focus_trap_seen = false;
    const focused = c.layout.focused orelse {
        if (s.focus_claim and c.scheduler.window_focused) c.layout.focused = viewport_id;
        return;
    };
    if (focused == viewport_id) {
        s.focus_claim = true;
        return;
    }
    if (focused == find_input_id or !s.focus_claim) return;
    var region: ?core.layout.HitRegion = null;
    for (c.layout.regions.items) |r| if (r.id == focused) {
        region = r;
        break;
    };
    if (region) |r| if (r.cursor == .text) {
        s.focus_claim = false;
        return;
    };
    const on_chrome = if (region) |r| pane.contains(.{ .x = r.rect.x + r.rect.w / 2, .y = r.rect.y + r.rect.h / 2 }) else false;
    if (!(trap_closed or reappeared or on_chrome)) {
        s.focus_claim = false;
        return;
    }
    if (c.scheduler.window_focused) c.layout.focused = viewport_id;
}

fn paintTerminal(c: *w.UiContext, r: w.Rect, s: *State, sink: Sink, on_glass: bool) !void {
    if (r.isEmpty()) return;
    const bar = w.rect(r.x, r.y, r.w, if (s.hide_header) 0 else @min(36, r.h));
    var top = bar.bottom();
    const panes_r = if (!s.hide_header and s.panes.len > 1) blk: {
        const pr = w.rect(r.x, top, r.w, @min(28, @max(0, r.bottom() - top)));
        top = pr.bottom();
        break :blk pr;
    } else w.Rect{};
    const find_r = if (s.find_open and s.terminal != null) blk: {
        const fr = w.rect(r.x, top, r.w, @min(32, @max(0, r.bottom() - top)));
        top = fr.bottom();
        break :blk fr;
    } else w.Rect{};
    const canvas = w.rect(r.x, top, r.w, @max(0, r.bottom() - top));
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
            keepFocus(c, s, r);
            const prev_mono = c.text.preferred_mono;
            if (s.appearance.font_family.len > 0) {
                if (c.text.familyIndex(s.appearance.font_family)) |idx| c.text.preferred_mono = idx;
            }
            defer c.text.preferred_mono = prev_mono;
            const font = ui.text.FontSpec{ .px = s.font_size * c.scale, .mono = true };
            const metrics = try c.text.measure("M", font, 0);
            const cell_w: f32 = @max(1, @round(metrics.width)) / c.scale;
            const cell_h: f32 = @max(1, @ceil(metrics.height)) / c.scale;
            if (s.hasLayout()) {
                try paintSplit(c, canvas, s, sink, font, metrics.ascent, cell_w, cell_h);
            } else {
                // One pane is always the focused pane. A split that collapsed to
                // this pane can leave the flag false from paintSplit.
                s.pane_focused = true;
                s.cell_width = cell_w;
                s.cell_height = cell_h;
                try fitPane(s, term, 0, sink);
                syncThemeColors(c, s);
                try refreshGrid(s);
                try handleInput(c, s, sink);
                try refreshGrid(s);
                try updateFindMatches(s, s, c.temp());
                if (!s.viewport.isEmpty()) try drawGrid(c, s, font, metrics.ascent, s);
                try scrollbar(c, canvas, &s.grid.?);
            }
            try contextMenu(c, s.activeView(), sink);
        } else try emptyState(c, canvas, s, sink);
    }
    if (!find_r.isEmpty()) try findBar(c, find_r, s);
    if (!panes_r.isEmpty()) try paneBar(c, panes_r, s, sink);
    if (!bar.isEmpty()) try header(c, bar, s, sink);
}

/// Draw every pane of the split tree with its own VT, a label strip, a focus
/// border on the active pane and the dividers (Go nativeTerminalLayout).
fn paintSplit(c: *w.UiContext, canvas: w.Rect, s: *State, sink: Sink, font: ui.text.FontSpec, ascent: f32, cell_w: f32, cell_h: f32) !void {
    const a = c.temp();
    var tiles: std.ArrayList(Tile) = .empty;
    var dividers: std.ArrayList(Divider) = .empty;
    const zoomed_pane = zoom.zoomed(s);
    if (zoomed_pane != 0)
        try tiles.append(a, .{ .pane = zoomed_pane, .rect = canvas.inset(.all(4)) })
    else
        try tileLayout(a, s.layout.items, 0, canvas.inset(.all(4)), &tiles, &dividers);
    if (tiles.items.len == 0) return;
    const multi = tiles.items.len > 1 or zoomed_pane != 0;
    if (!s.hasPane(s.active_pane)) s.active_pane = tiles.items[0].pane;
    for (tiles.items) |tile| {
        const v = s.paneView(tile.pane) orelse continue;
        if (v != s) {
            v.appearance = s.appearance;
            v.font_size = s.font_size;
            v.language = s.language;
        }
        v.pane_focused = tile.pane == s.active_pane;
        v.cell_width = cell_w;
        v.cell_height = cell_h;
        v.viewport = paneBody(tile.rect, multi).inset(.all(4));
        const term = if (v.terminal) |*t| t else continue;
        try fitPane(v, term, tile.pane, sink);
        syncThemeColors(c, v);
        try refreshGrid(v);
    }
    try handleSplitInput(c, s, tiles.items, sink);
    try handleDividers(c, s, dividers.items, sink);
    const active_view = s.activeView();
    try updateFindMatches(s, active_view, c.temp());
    const p = c.palette;
    for (tiles.items) |tile| {
        const active = tile.pane == s.active_pane;
        if (multi) try paneStrip(c, tile, s, active, sink);
        const v = s.paneView(tile.pane) orelse continue;
        if (v.terminal == null) continue;
        try refreshGrid(v);
        if (!v.viewport.isEmpty()) try drawGrid(c, v, font, ascent, if (v == active_view) s else null);
        if (v.grid) |*grid| try scrollbar(c, paneBody(tile.rect, multi), grid);
        if (multi and active) try c.border(tile.rect, 6, .{ 0, 0, 0, 0 }, ui.theme.withAlpha(p.accent, 0.72), 1.5);
    }
    for (dividers.items) |dv| {
        const id = dividerId(dv.split);
        const hot = c.hovered == id or (if (s.drag) |drag| drag.split == dv.split else false);
        const thick: f32 = if (hot) 2 else 1;
        const color = if (hot) ui.theme.withAlpha(p.accent, 0.72) else p.border_subtle;
        const line = if (dv.vertical)
            w.rect(dv.rect.x, dv.rect.y + (dv.rect.h - thick) / 2, dv.rect.w, thick)
        else
            w.rect(dv.rect.x + (dv.rect.w - thick) / 2, dv.rect.y, thick, dv.rect.h);
        try c.box(line, thick / 2, color);
        try c.region(id, dv.rect, false, if (dv.vertical) .resize_vertical else .resize_horizontal);
    }
}

fn paneBody(tile: w.Rect, multi: bool) w.Rect {
    if (!multi) return tile;
    const strip = @min(pane_strip_h, tile.h);
    return w.rect(tile.x, tile.y + strip, tile.w, @max(0, tile.h - strip));
}

/// Label of a pane (Go formatTerminalPaneTitle): title, location, cwd, or "Pane N",
/// with an "exited (code)" mark when the pane process ended.
pub fn paneLabel(a: Allocator, s: *State, id: i32) ![]const u8 {
    const meta = s.paneMeta(id);
    var name: []const u8 = "";
    if (meta) |m| {
        name = if (m.title.len > 0) m.title else if (m.location.len > 0) m.location else std.fs.path.basename(m.cwd);
    }
    if (name.len == 0) {
        if (s.paneView(id)) |v| {
            if (v.grid) |grid| name = grid.title;
        }
    }
    const base = if (name.len > 0) try a.dupe(u8, name) else try std.fmt.allocPrint(a, "{s} {d}", .{ tr(s.language, "Pane", "窗格"), id });
    const ended = if (meta) |m| m.ended else if (s.paneView(id)) |v| v.pane_ended else false;
    if (!ended) return base;
    defer a.free(base);
    const code = if (meta) |m| m.exit_code else 0;
    return std.fmt.allocPrint(a, "{s} · {s} ({d})", .{ base, tr(s.language, "exited", "已退出"), code });
}

fn paneStrip(c: *w.UiContext, tile: Tile, s: *State, active: bool, sink: Sink) !void {
    const p = c.palette;
    const strip = w.rect(tile.rect.x, tile.rect.y, tile.rect.w, @min(pane_strip_h, tile.rect.h));
    if (strip.isEmpty()) return;
    try c.box(strip, 0, ui.theme.withAlpha(p.toolbar, ui.theme.glassTint(0.36, p.glass_level)));
    try c.box(w.rect(strip.x, strip.bottom() - 1, strip.w, 1), 0, ui.theme.withAlpha(ui.glass.liquidGlassBorder(p), 0.6));
    // Per-pane "Maximize pane" / "Restore panes" toggle (Go "pane-zoom").
    var text_r = strip.inset(.symmetric(8, 0));
    if (strip.w >= 80 and strip.h >= 18) {
        const btn = w.rect(strip.right() - 21, strip.y + (strip.h - 18) / 2, 18, 18);
        text_r.w = @max(0, btn.x - 4 - text_r.x);
        const is_zoomed = zoom.zoomed(s) == tile.pane;
        if ((try w.iconButton(c, zoom.paneButtonId(tile.pane), btn, zoom.icon(s, tile.pane), .{ .active = is_zoomed, .icon_size = 12, .tooltip = zoom.tooltip(s, tile.pane) })).clicked) {
            if (is_zoomed) zoom.set(s, 0) else {
                if (tile.pane != s.active_pane) try focusPane(c, s, tile.pane, sink);
                zoom.set(s, tile.pane);
            }
            c.requestFrame();
        }
    }
    const label = try paneLabel(c.temp(), s, tile.pane);
    try c.label(text_r, label, 11, if (active) p.accent else p.text_muted, true);
}

/// Right-click menu of the terminal. It acts on the active pane.
fn contextMenu(c: *w.UiContext, s: *State, sink: Sink) !void {
    const term = if (s.terminal) |*t| t else return;
    {
        const term_mem = try c.memory(viewport_id);
        var ctx_open = term_mem.ctx_menu_open;
        const ctx_x = term_mem.ctx_menu_x;
        const ctx_y = term_mem.ctx_menu_y;
        const opened_now = term_mem.ctx_menu_opened_serial == c.serial;
        const menu_id = w.childId(viewport_id, 0xCE71);
        if (ctx_open or w.popoverMounted(c, menu_id)) {
            const is_mac = builtin.os.tag == .macos;
            const has_sel = CellRange.selected(s) != null;
            const items = [_]w.RichMenuItem{
                .{ .label = tr(s.language, "Copy", "复制"), .icon = .copy, .shortcut = if (is_mac) "⌘C" else "Ctrl+C", .enabled = has_sel },
                .{ .label = tr(s.language, "Paste", "粘贴"), .icon = .clipboard, .shortcut = if (is_mac) "⌘V" else "Ctrl+Shift+V" },
                .{ .label = tr(s.language, "Clear", "清屏"), .icon = .trash_2, .danger = true, .separator_before = true },
            };
            const pick = try w.richContextMenu(c, menu_id, w.rect(ctx_x, ctx_y, 1, 1), &items, &ctx_open, .{
                .min_width = 184,
                .opened_this_frame = opened_now,
            });
            if (pick.changed) switch (pick.index) {
                0 => if (CellRange.selected(s)) |range| try copySelection(c, s, range),
                1 => if (s.driver) |driver| {
                    s.clearSelection();
                    s.followOutput();
                    try driver.paste(term, c, sink);
                },
                2 => {
                    s.clearSelection();
                    sink.emit(.terminal_clear);
                },
                else => {},
            };
            (try c.memory(viewport_id)).ctx_menu_open = ctx_open;
        }
    }
}
