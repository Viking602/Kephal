const std = @import("std");
const p = @import("protocol.zig");
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

pub const AppearanceMode = enum { system, light, dark };

/// Logical pixels, before applying the display scale.
pub const ChatFont = struct {
    pub const min = 8;
    pub const max = 48;
    pub const default = 14;
};

/// User-selected sizes in logical pixels. Null follows the responsive layout.
pub const GitLogLayout = struct {
    Branches: ?f32 = null,
    Details: ?f32 = null,
    Bottom: ?f32 = null,
};

pub const TerminalStyle = struct {
    font: []const u8 = "",
    size: u8 = 13,
    cursor: []const u8 = "program",
    theme: []const u8 = "system",
};

pub const StreamTextPrefs = struct {
    pub const pace_min: u16 = 40;
    pub const pace_max: u16 = 260;
    pub const pace_default: u16 = 110;
    pub const buffer_min: u16 = 100;
    pub const buffer_max: u16 = 800;
    pub const buffer_default: u16 = 400;
    pub const transition_min: u16 = 120;
    pub const transition_max: u16 = 550;
    pub const transition_default: u16 = 300;

    effect: []const u8 = "blur-in",
    unit: []const u8 = "auto",
    smart_context: bool = true,
    pace_cps: u16 = pace_default,
    buffer_ms: u16 = buffer_default,
    transition_ms: u16 = transition_default,
    wait_figure: bool = true,

    pub fn isDefault(self: StreamTextPrefs) bool {
        return std.mem.eql(u8, self.effect, "blur-in") and
            std.mem.eql(u8, self.unit, "auto") and
            self.smart_context and
            self.pace_cps == pace_default and
            self.buffer_ms == buffer_default and
            self.transition_ms == transition_default and
            self.wait_figure;
    }
};

const stream_effects = [_][]const u8{ "blur-in", "soft-edge", "decode", "pixel-trail", "rise" };
const stream_units = [_][]const u8{ "auto", "letter", "word", "phrase" };

fn validStreamChoice(value: []const u8, choices: []const []const u8, default: []const u8) []const u8 {
    for (choices) |choice| if (std.mem.eql(u8, value, choice)) return choice;
    return default;
}

const cursor_shapes = [_][]const u8{ "program", "block", "bar", "underline" };

fn terminalString(obj: std.json.ObjectMap, key: []const u8, legacy: []const u8, fallback: []const u8) []const u8 {
    const v = obj.get(key) orelse obj.get(legacy) orelse return fallback;
    return if (v == .string) v.string else fallback;
}

/// Workspace panel kinds. `.runs` is deprecated (removed from the UI) and kept
/// solely to preserve JSON/ordinal compatibility when restoring older prefs.
pub const WorkspaceTab = enum { files, changes, git_log, github, terminal, browser, runs, handoffs, subagents };

pub const WorkspacePanel = struct {
    tab: WorkspaceTab = .files,
    issues: bool = false,
    browser_id: u64 = 0,

    // Browser IDs are local to the running engine. The daemon restores pinned
    // pages and can assign different IDs after a restart.
    pub fn jsonStringify(panel: WorkspacePanel, out: *std.json.Stringify) !void {
        try out.write(.{ .tab = panel.tab, .issues = panel.issues });
    }
};

pub const ProjectWorkspace = struct {
    open: bool = false,
    bottom: bool = false,
    fraction: f32 = 0.38,
    expanded: bool = false,
    launcher: bool = false,
    selected: WorkspacePanel = .{},
    panels: []WorkspacePanel = &.{},
};

pub const Prefs = struct {
    LayoutVersion: i32 = 4,
    Thread: []const u8 = "",
    Language: []const u8 = "zh-Hans",
    Appearance: []const u8 = "light",
    Theme: []const u8 = "spring-missive",
    UIFont: []const u8 = "",
    CodeFont: []const u8 = "",
    TerminalAppearance: ?std.json.Value = null,
    ChatFontSize: i32 = 0,
    Sidebar: f32 = 264,
    Main: f32 = 62,
    GitLog: GitLogLayout = .{},
    TerminalSplit: f32 = 70,
    SidebarHidden: bool = false,
    WorkspaceBottom: bool = false,
    SidebarRail: bool = false,
    ShowWorkspace: bool = false,
    ShowChecks: bool = false,
    DiffSplit: bool = false,
    BottomTab: i32 = 1,
    Settled: ?p.Map(bool) = null,
    SettledCollapsed: bool = true,
    ProjectsCollapsed: bool = false,
    CollapsedProjects: ?p.Map(bool) = null,
    ReduceMotion: bool = false,
    AutoFoldSteps: bool = true,
    CloseToTray: bool = true,
    ReduceTransparency: bool = false,
    GlassTransparency: ?i32 = null,
    Wallpaper: []const u8 = "",
    WallpaperBlur: ?i32 = null,
    WallpaperTextClarity: ?i32 = null,
    WallpaperFit: []const u8 = "",
    CustomWallpapers: ?[]const []const u8 = null,
    FavoriteModels: ?p.Map(bool) = null,
    FavoriteBotModels: ?[]const p.BotModelRef = null,
    PinnedAgents: ?[]const []const u8 = null,
    HiddenAgents: ?[]const []const u8 = null,
    AgentOrder: ?[]const []const u8 = null,
    LastRuntime: []const u8 = "",
    LastModel: []const u8 = "",
    LastEffort: []const u8 = "",
    WindowWidth: i32 = 0,
    WindowHeight: i32 = 0,
    WindowX: ?i32 = null,
    WindowY: ?i32 = null,
    WindowDPI: ?i32 = null,
    WindowMaximized: bool = false,
    WindowCustomSize: bool = false,
    Project: []const u8 = "",
    AutomationEnabled: ?p.Map(bool) = null,
    LastProvider: []const u8 = "",
    /// "desktop", "tui" or "terminal". "" means: read CLIMode.
    Surface: []const u8 = "",
    /// Read fallback for files without Surface. Written as Surface.usesSessions().
    CLIMode: bool = false,
    ActiveCLIBlockID: []const u8 = "",
    WorkspaceTabs: ?[]const i32 = null,
    WorkspacePage: i32 = 0,
    ProjectWorkspaces: ?p.Map(ProjectWorkspace) = null,
    StreamEffect: []const u8 = "",
    StreamUnit: []const u8 = "",
    StreamSmartContext: ?bool = null,
    StreamPaceCps: ?i32 = null,
    StreamBufferMs: ?i32 = null,
    StreamTransitionMs: ?i32 = null,
    StreamWaitFigure: ?bool = null,

    pub fn chatFontSize(self: Prefs) i32 {
        return if (self.ChatFontSize > 0) std.math.clamp(self.ChatFontSize, ChatFont.min, ChatFont.max) else ChatFont.default;
    }

    pub fn streamText(self: Prefs) StreamTextPrefs {
        return .{
            .effect = validStreamChoice(self.StreamEffect, &stream_effects, "blur-in"),
            .unit = validStreamChoice(self.StreamUnit, &stream_units, "auto"),
            .smart_context = self.StreamSmartContext orelse true,
            .pace_cps = @intCast(std.math.clamp(self.StreamPaceCps orelse StreamTextPrefs.pace_default, StreamTextPrefs.pace_min, StreamTextPrefs.pace_max)),
            .buffer_ms = @intCast(std.math.clamp(self.StreamBufferMs orelse StreamTextPrefs.buffer_default, StreamTextPrefs.buffer_min, StreamTextPrefs.buffer_max)),
            .transition_ms = @intCast(std.math.clamp(self.StreamTransitionMs orelse StreamTextPrefs.transition_default, StreamTextPrefs.transition_min, StreamTextPrefs.transition_max)),
            .wait_figure = self.StreamWaitFigure orelse true,
        };
    }

    pub fn applyStreamText(self: *Prefs, v: StreamTextPrefs) void {
        self.StreamEffect = validStreamChoice(v.effect, &stream_effects, "blur-in");
        self.StreamUnit = validStreamChoice(v.unit, &stream_units, "auto");
        self.StreamSmartContext = v.smart_context;
        self.StreamPaceCps = std.math.clamp(v.pace_cps, StreamTextPrefs.pace_min, StreamTextPrefs.pace_max);
        self.StreamBufferMs = std.math.clamp(v.buffer_ms, StreamTextPrefs.buffer_min, StreamTextPrefs.buffer_max);
        self.StreamTransitionMs = std.math.clamp(v.transition_ms, StreamTextPrefs.transition_min, StreamTextPrefs.transition_max);
        self.StreamWaitFigure = v.wait_figure;
    }

    pub fn terminalStyle(self: Prefs) TerminalStyle {
        var style: TerminalStyle = .{};
        const raw = self.TerminalAppearance orelse return style;
        if (raw != .object) return style;
        const obj = raw.object;
        style.font = terminalString(obj, "FontFamily", "font", style.font);
        style.theme = terminalString(obj, "Theme", "theme", style.theme);
        if (obj.get("FontSize") orelse obj.get("size")) |size| {
            if (size == .integer) style.size = @intCast(std.math.clamp(size.integer, 8, 40));
        }
        for ([_][]const u8{ "CursorShape", "CursorStyle", "cursor" }) |key| {
            const shape = obj.get(key) orelse continue;
            if (shape == .integer and shape.integer >= 0 and shape.integer < cursor_shapes.len) {
                style.cursor = cursor_shapes[@intCast(shape.integer)];
                break;
            }
            if (shape == .string) {
                for (cursor_shapes) |name| {
                    if (std.mem.eql(u8, name, shape.string)) break;
                } else continue;
                style.cursor = shape.string;
                break;
            }
        }
        return style;
    }

    fn terminalMember(self: Prefs, key: []const u8) ?std.json.Value {
        const raw = self.TerminalAppearance orelse return null;
        return if (raw == .object) raw.object.get(key) else null;
    }

    pub fn terminalPercent(self: Prefs, key: []const u8) ?u8 {
        var v = self.terminalMember(key) orelse return null;
        if (v == .object) {
            const flag = v.object.get("Set") orelse return null;
            if (flag != .bool or !flag.bool) return null;
            v = v.object.get("Value") orelse return null;
        }
        return if (v == .integer) @intCast(std.math.clamp(v.integer, 0, 100)) else null;
    }

    pub const ModeColor = struct {
        rgba: [4]u8,
        explicit_mode: bool,
    };

    fn parseTerminalColorValue(v: std.json.Value) ?[4]u8 {
        var rgba = [4]u8{ 0, 0, 0, 255 };
        switch (v) {
            .object => |obj| {
                for ([_][]const u8{ "R", "G", "B", "A" }, &rgba) |name, *channel| {
                    const n = obj.get(name) orelse return null;
                    channel.* = if (n == .integer) std.math.cast(u8, n.integer) orelse return null else return null;
                }
                if (rgba[3] == 0) return null;
            },
            .string => |s| {
                if ((s.len != 7 and s.len != 9) or s[0] != '#') return null;
                _ = std.fmt.hexToBytes(rgba[0 .. s.len / 2], s[1..]) catch return null;
            },
            else => return null,
        }
        return rgba;
    }

    pub fn terminalColor(self: Prefs, key: []const u8) ?[4]u8 {
        const v = self.terminalMember(key) orelse return null;
        return parseTerminalColorValue(v);
    }

    /// Resolve a terminal color override for the active appearance mode (`Light` / `Dark`),
    /// falling back to legacy top-level keys when the mode-specific profile has no override.
    pub fn terminalModeColor(self: Prefs, key: []const u8, dark: bool) ?ModeColor {
        const mode_key = if (dark) "Dark" else "Light";
        if (self.terminalMember(mode_key)) |mode_val| {
            if (mode_val == .object) {
                if (mode_val.object.get(key)) |v| {
                    if (parseTerminalColorValue(v)) |rgba| return .{ .rgba = rgba, .explicit_mode = true };
                }
            }
        }
        if (self.terminalColor(key)) |rgba| return .{ .rgba = rgba, .explicit_mode = false };
        return null;
    }

    /// Resolve per-mode 16-color ANSI overrides (`Light.ANSI` / `Dark.ANSI`), falling back to
    /// legacy top-level `ANSI` only in dark mode so legacy dark palettes don't wash out light themes.
    pub fn terminalModeAnsi(self: Prefs, dark: bool) [16]?[3]u8 {
        var out: [16]?[3]u8 = @splat(null);
        const mode_key = if (dark) "Dark" else "Light";
        if (self.terminalMember(mode_key)) |mode_val| {
            if (mode_val == .object) {
                if (mode_val.object.get("ANSI")) |arr| {
                    if (arr == .array) {
                        for (0..@min(16, arr.array.items.len)) |i| {
                            if (parseTerminalColorValue(arr.array.items[i])) |rgba| out[i] = .{ rgba[0], rgba[1], rgba[2] };
                        }
                    }
                }
            }
        }
        if (dark) {
            if (self.terminalMember("ANSI")) |arr| {
                if (arr == .array) {
                    for (0..@min(16, arr.array.items.len)) |i| {
                        if (out[i] == null) {
                            if (parseTerminalColorValue(arr.array.items[i])) |rgba| out[i] = .{ rgba[0], rgba[1], rgba[2] };
                        }
                    }
                }
            }
        }
        return out;
    }

    /// Edit only the controls that changed. Colors, ANSI, percentages and
    /// unrecognized fields keep their original JSON values and member order.
    pub fn setTerminalStyle(self: *Prefs, a: Allocator, style: TerminalStyle) !void {
        const old = self.terminalStyle();
        if (self.TerminalAppearance == null) self.TerminalAppearance = .{ .object = .empty };
        const raw = &self.TerminalAppearance.?;
        if (raw.* != .object) return error.InvalidTerminalAppearance;
        const obj = &raw.object;
        if (!std.mem.eql(u8, old.font, style.font) or obj.contains("font")) {
            try obj.put(a, "FontFamily", .{ .string = try a.dupe(u8, style.font) });
            _ = obj.orderedRemove("font");
        }
        if (old.size != style.size or obj.contains("size")) {
            try obj.put(a, "FontSize", .{ .integer = style.size });
            _ = obj.orderedRemove("size");
        }
        if (!std.mem.eql(u8, old.cursor, style.cursor) or obj.contains("cursor")) {
            const index = for (cursor_shapes, 0..) |name, i| {
                if (std.mem.eql(u8, name, style.cursor)) break i;
            } else return error.UnknownCursorShape;
            try obj.put(a, "CursorShape", .{ .integer = @intCast(index) });
            if (obj.contains("CursorStyle")) try obj.put(a, "CursorStyle", .{ .string = cursor_shapes[index] });
            _ = obj.orderedRemove("cursor");
        }
        if (!std.mem.eql(u8, old.theme, style.theme) or obj.contains("theme")) {
            try obj.put(a, "Theme", .{ .string = try a.dupe(u8, style.theme) });
            _ = obj.orderedRemove("theme");
        }
    }
};

pub const Filename = enum {
    go_layout,
    prefs,
    pub fn basename(self: Filename) []const u8 {
        return switch (self) {
            .go_layout => "layout.json",
            .prefs => "prefs.json",
        };
    }
};

fn preferred(io: std.Io, dir: Dir) !Filename {
    dir.access(io, "layout.json", .{}) catch |err| switch (err) {
        error.FileNotFound => {
            dir.access(io, "prefs.json", .{}) catch |other| switch (other) {
                error.FileNotFound => return .go_layout,
                else => return other,
            };
            return .prefs;
        },
        else => return err,
    };
    return .go_layout;
}

const layout_limit = 16 << 20;

pub fn loadFile(a: Allocator, io: std.Io, dir: Dir, filename: Filename) !std.json.Parsed(Prefs) {
    const bytes = dir.readFileAlloc(io, filename.basename(), a, .limited(layout_limit)) catch |err| switch (err) {
        error.FileNotFound => return p.parse(Prefs, a, "{}"),
        else => return err,
    };
    defer a.free(bytes);
    var loaded = try p.parse(Prefs, a, bytes);
    if (std.mem.eql(u8, loaded.value.Theme, "nebula")) loaded.value.Theme = "nebula-glass";
    return loaded;
}

const RawObject = p.Map(@import("framing.zig").Raw);

fn encode(a: Allocator, prefs: Prefs) ![]const u8 {
    var shared = prefs;
    if (std.mem.eql(u8, shared.Theme, "nebula-glass")) shared.Theme = "nebula";
    return std.json.Stringify.valueAlloc(a, shared, .{ .emit_null_optional_fields = false });
}

fn mergeLayout(a: Allocator, io: std.Io, dir: Dir, filename: Filename, encoded: []const u8) ![]const u8 {
    const original = dir.readFileAlloc(io, filename.basename(), a, .limited(layout_limit)) catch |err| switch (err) {
        error.FileNotFound => return encoded,
        else => return err,
    };
    // Startup can fall back to defaults. Validate the typed fields too, so
    // those defaults cannot silently replace a newer or truncated layout.
    var opts = p.parse_options;
    opts.allocate = .alloc_if_needed;
    _ = std.json.parseFromSliceLeaky(Prefs, a, original, opts) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidLayout,
    };
    const old = try std.json.parseFromSliceLeaky(RawObject, a, original, p.parse_options);
    var next = try std.json.parseFromSliceLeaky(RawObject, a, encoded, p.parse_options);
    var fields = old.map.iterator();
    while (fields.next()) |field| {
        if (std.meta.stringToEnum(std.meta.FieldEnum(Prefs), field.key_ptr.*) == null)
            try next.map.put(a, field.key_ptr.*, field.value_ptr.*);
    }
    if (old.map.get("TerminalAppearance")) |previous| {
        if (next.map.getPtr("TerminalAppearance")) |current| {
            if (previous.bytes.len > 0 and previous.bytes[0] == '{' and current.bytes.len > 0 and current.bytes[0] == '{') {
                if (std.json.parseFromSliceLeaky(RawObject, a, previous.bytes, p.parse_options)) |before| {
                    var after = try std.json.parseFromSliceLeaky(RawObject, a, current.bytes, p.parse_options);
                    var members = after.map.iterator();
                    while (members.next()) |member| {
                        const raw = before.map.get(member.key_ptr.*) orelse continue;
                        const value = std.json.parseFromSliceLeaky(std.json.Value, a, raw.bytes, p.parse_options) catch continue;
                        const compact = try std.json.Stringify.valueAlloc(a, value, .{});
                        if (std.mem.eql(u8, compact, member.value_ptr.bytes)) member.value_ptr.* = raw;
                    }
                    current.bytes = try std.json.Stringify.valueAlloc(a, after, .{});
                } else |_| {}
            }
        }
    }
    return std.json.Stringify.valueAlloc(a, next, .{});
}

pub fn saveFile(a: Allocator, io: std.Io, dir: Dir, filename: Filename, prefs: Prefs) !void {
    const encoded = try encode(a, prefs);
    defer a.free(encoded);
    try writeFile(a, io, dir, filename, encoded);
}

fn writeFile(a: Allocator, io: std.Io, dir: Dir, filename: Filename, encoded: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const bytes = try mergeLayout(arena.allocator(), io, dir, filename, encoded);
    if (bytes.len > layout_limit) return error.StreamTooLong;
    var temp = try dir.createFileAtomic(io, filename.basename(), .{ .replace = true, .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600) });
    defer temp.deinit(io);
    try temp.file.writeStreamingAll(io, bytes);
    try temp.file.sync(io);
    try temp.replace(io);
}

pub fn load(a: Allocator, io: std.Io, data_dir: []const u8) !std.json.Parsed(Prefs) {
    var dir = Dir.cwd().openDir(io, data_dir, .{}) catch |err| switch (err) {
        error.FileNotFound => return p.parse(Prefs, a, "{}"),
        else => return err,
    };
    defer dir.close(io);
    return loadFile(a, io, dir, try preferred(io, dir));
}

pub fn save(a: Allocator, io: std.Io, data_dir: []const u8, prefs: Prefs) !void {
    const encoded = try encode(a, prefs);
    defer a.free(encoded);
    try writeLayout(a, io, data_dir, encoded);
}

fn writeLayout(a: Allocator, io: std.Io, data_dir: []const u8, encoded: []const u8) !void {
    var dir = try Dir.cwd().createDirPathOpen(io, data_dir, .{
        .permissions = if (@import("builtin").os.tag == .windows) .default_dir else .fromMode(0o700),
    });
    defer dir.close(io);
    try writeFile(a, io, dir, try preferred(io, dir), encoded);
}

/// The desktop owns the directory and joins this worker before teardown.
/// Prefs contains borrowed slices. Only immutable JSON crosses threads.
pub const Writer = struct {
    thread: ?std.Thread = null,
    mutex: std.Io.Mutex = .init,
    cv: std.Io.Condition = .init,
    pending: ?[]const u8 = null,
    stopping: bool = false,
    failure: ?anyerror = null,

    pub fn submit(w: *Writer, a: Allocator, io: std.Io, dir: []const u8, prefs: Prefs) !void {
        const bytes = try encode(a, prefs);
        errdefer a.free(bytes);
        if (w.thread == null)
            w.thread = try std.Thread.spawn(@import("shared").worker_thread, run, .{ w, a, io, dir });
        w.mutex.lockUncancelable(io);
        const old = w.pending;
        w.pending = bytes;
        w.cv.signal(io);
        w.mutex.unlock(io);
        if (old) |discard| a.free(discard);
    }

    fn run(w: *Writer, a: Allocator, io: std.Io, dir: []const u8) void {
        w.mutex.lockUncancelable(io);
        defer w.mutex.unlock(io);
        while (true) {
            while (w.pending == null and !w.stopping) w.cv.waitUncancelable(io, &w.mutex);
            const bytes = w.pending orelse return;
            w.pending = null;
            w.mutex.unlock(io);
            const result = writeLayout(a, io, dir, bytes);
            a.free(bytes);
            w.mutex.lockUncancelable(io);
            w.failure = if (result) |_| null else |err| err;
        }
    }

    /// Drain the most recent write, including any replacement queued while
    /// another write was in flight. Never wait for disk in an input frame.
    pub fn finish(w: *Writer, io: std.Io) !void {
        const thread = w.thread orelse return;
        w.mutex.lockUncancelable(io);
        w.stopping = true;
        w.cv.signal(io);
        w.mutex.unlock(io);
        thread.join();
        const failure = w.failure;
        w.* = .{};
        if (failure) |err| return err;
    }
};

test "layout writer snapshots borrowed strings, preserves unknown fields and drains the newest selection" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "prefs.json", .data =
        \\{"Project":"old","FutureField":{"count":7}}
    });
    var writer: Writer = .{};
    defer writer.finish(t.io) catch {};
    var buf: [32]u8 = undefined;
    for (0..64) |i| {
        const thread = try std.fmt.bufPrint(&buf, "thread-{d}", .{i});
        try writer.submit(t.allocator, t.io, dir, .{ .Project = "p", .Thread = thread, .Theme = "nebula-glass" });
        @memset(&buf, 'x');
    }
    try writer.finish(t.io);
    const loaded = try load(t.allocator, t.io, dir);
    defer loaded.deinit();
    try t.expectEqualStrings("p", loaded.value.Project);
    try t.expectEqualStrings("thread-63", loaded.value.Thread);
    try t.expectEqualStrings("nebula-glass", loaded.value.Theme);
    const data = try tmp.dir.readFileAlloc(t.io, "prefs.json", t.allocator, .limited(1 << 20));
    defer t.allocator.free(data);
    try t.expect(std.mem.indexOf(u8, data, "\"FutureField\":{\"count\":7}") != null);
}

test "automatic layout saves leave unreadable and incompatible settings intact" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(dir);
    for ([_][]const u8{ "{\"FutureField\":", "[]", "{\"Theme\":42,\"Project\":\"keep\"}" }) |original| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = "layout.json", .data = original });
        var writer: Writer = .{};
        try writer.submit(t.allocator, t.io, dir, .{ .Thread = "new" });
        try t.expectError(error.InvalidLayout, writer.finish(t.io));
        const saved = try tmp.dir.readFileAlloc(t.io, "layout.json", t.allocator, .limited(8192));
        defer t.allocator.free(saved);
        try t.expectEqualStrings(original, saved);
    }
}

test "shared MyGo nebula spelling round trips through Zig appearance preferences" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    try dir.dir.writeFile(io, .{ .sub_path = "layout.json", .data = "{\"Theme\":\"nebula\"}" });
    const prefs = try loadFile(a, io, dir.dir, .go_layout);
    defer prefs.deinit();
    try std.testing.expectEqualStrings("nebula-glass", prefs.value.Theme);
    try saveFile(a, io, dir.dir, .go_layout, prefs.value);
    const bytes = try dir.dir.readFileAlloc(io, "layout.json", a, .limited(1 << 20));
    defer a.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"Theme\":\"nebula\"") != null);
}

test "streaming text preferences default cleanly and round trip through layout.json" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const empty = try loadFile(a, io, dir.dir, .go_layout);
    defer empty.deinit();
    try std.testing.expect(empty.value.streamText().isDefault());

    var p_val = empty.value;
    p_val.applyStreamText(.{
        .effect = "pixel-trail",
        .unit = "phrase",
        .smart_context = false,
        .pace_cps = 150,
        .buffer_ms = 520,
        .transition_ms = 340,
        .wait_figure = false,
    });
    try saveFile(a, io, dir.dir, .go_layout, p_val);
    const loaded = try loadFile(a, io, dir.dir, .go_layout);
    defer loaded.deinit();
    const st = loaded.value.streamText();
    try std.testing.expectEqualStrings("pixel-trail", st.effect);
    try std.testing.expectEqualStrings("phrase", st.unit);
    try std.testing.expect(!st.smart_context);
    try std.testing.expectEqual(@as(u16, 150), st.pace_cps);
    try std.testing.expectEqual(@as(u16, 520), st.buffer_ms);
    try std.testing.expectEqual(@as(u16, 340), st.transition_ms);
    try std.testing.expect(!st.wait_figure);
}
