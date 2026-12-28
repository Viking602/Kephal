const std = @import("std");
const builtin = @import("builtin");
const ui = @import("ui");
const w = ui.widgets;
const m = @import("mod.zig");
const l = @import("controls.zig");
const general = @import("tabs_general.zig");
const rect = w.rect;
const alpha = ui.theme.withAlpha;
const white = ui.theme.hex(0xffffff);

const Kind = enum { palette, picker };
const max_dir_scan_entries: usize = 2500;
const max_visible_dir_rows: usize = 48;

const Entry = struct {
    key: u64,
    label: m.Str,
    detail: m.Str,
    icon: w.IconId,
    action: m.SettingsAction,
    score: usize,
    order: usize,
};

const builtins = [_]m.Command{
    .{ .id = "new_session", .label = "New session", .zh = "新建会话", .shortcut = "Ctrl+N" },
    .{ .id = "open_project", .label = "Open project", .zh = "打开项目" },
    .{ .id = "toggle_sidebar", .label = "Toggle sidebar", .zh = "切换侧边栏", .shortcut = "Ctrl+B" },
    .{ .id = "open_settings", .label = "Settings", .zh = "设置", .shortcut = "Ctrl+," },
};

// ============================================================================
// Shared Go-Parity Frosted Glass Row Highlight, Keycaps, Header & Submit Btn
// ============================================================================

fn glassHoverFill(pal: ui.theme.Palette) w.Color {
    if (pal.glass_level <= 0.005) return pal.surface_hover;
    return alpha(white, if (pal.dark) 0.085 else 0.60);
}

fn glassActivePillFill(pal: ui.theme.Palette) w.Color {
    if (pal.dark) {
        if (pal.preset == .graphite) return ui.theme.rgba(255, 255, 255, 0.13);
        return pal.accent_surface;
    }
    if (pal.glass_level <= 0.005) return pal.surface_raised;
    return alpha(white, ui.theme.glassTint(0.76, pal.glass_level));
}

/// Exact Go `paintGlassRowHighlight(..., selectedMix=1)`: crisp elevated frosted glass pill
/// with `accent.Alpha(0.32)` border and subtle light shadow (never flat opaque beige).
fn paintGlassRowHighlight(c: *w.UiContext, r: w.Rect, radius: f32, opacity: f32) !void {
    const op = std.math.clamp(opacity, 0, 1);
    if (r.w <= 0.5 or r.h <= 0.5 or op <= 0.01) return;
    const pal = c.palette;
    const rad = @min(radius, @min(r.w, r.h) * 0.5);
    const bg = glassActivePillFill(pal);
    const bd = alpha(pal.accent, 0.32);
    if (pal.glass_level > 0.005 and !pal.dark) {
        var sh = c.pixels(r);
        sh[1] += 1 * c.scale;
        try c.scene.shadow(sh, rad * c.scale, alpha(pal.accent_fill, 0.10 * op), 2.5 * c.scale, c.pixels(r), false);
    }
    try c.border(r, rad, alpha(bg, bg[3] * op), alpha(bd, bd[3] * op), 1 / c.scale);
}

fn paintRowHoverWash(c: *w.UiContext, r: w.Rect, radius: f32, pressed: bool) !void {
    const pal = c.palette;
    const base = glassHoverFill(pal);
    if (pressed) {
        try c.border(r, radius, base, pal.border_subtle, 1 / c.scale);
    } else {
        try c.box(r, radius, alpha(base, base[3] * 0.45));
    }
}

fn textWidth(c: *w.UiContext, label: m.Str, px: f32, weight: w.FontWeight) !f32 {
    const sz = try c.text.measure(label, .{ .px = px * c.scale, .weight = weight }, 0);
    return @ceil(sz.width / c.scale);
}

fn monoWidth(c: *w.UiContext, label: m.Str, px: f32, weight: w.FontWeight) !f32 {
    const sz = try c.text.measure(label, .{ .px = px * c.scale, .weight = weight, .mono = true }, 0);
    return @ceil(sz.width / c.scale);
}

fn paintKeycap(c: *w.UiContext, x: f32, cy: f32, label: m.Str) !f32 {
    const pal = c.palette;
    const kw = @max(20, try textWidth(c, label, 11, .medium) + 10);
    const kr = rect(x, cy - 10, kw, 20);
    const bg = l.glassTint(pal, 0.42, 0.30);
    try c.border(kr, 5, bg, pal.border_subtle, 1 / c.scale);
    try c.labelWeight(kr, label, 11, .medium, pal.text_muted, true);
    return kw;
}

fn paintKeyHintPair(c: *w.UiContext, x_in: f32, cy: f32, keys: []const m.Str, label: m.Str) !f32 {
    var x = x_in;
    for (keys) |k| {
        x += try paintKeycap(c, x, cy, k) + 4;
    }
    const lw = try textWidth(c, label, 11.5, .regular);
    try c.label(rect(x + 1, cy - 10, lw + 2, 20), label, 11.5, c.palette.text_subtle, false);
    return x + lw + 14;
}

fn paintBackButton(c: *w.UiContext, key: u64, r: w.Rect) !bool {
    const pal = c.palette;
    const hit = try c.control(key, r, true);
    const bg = if (hit.hovered or hit.pressed) l.glassTint(pal, 0.84, 0.64) else l.glassTint(pal, 0.64, 0.48);
    const edge = if (hit.focused and c.focus_visible) pal.focus else if (hit.hovered) pal.border_strong else pal.border_subtle;
    try c.border(r, 8, bg, edge, 1 / c.scale);
    try c.icon(.arrow_left, l.centered(r, 15, 15), if (hit.hovered) pal.text else pal.text_muted);
    return hit.clicked;
}

/// Exact Go `pickerHeaderInput`: outlined frosted glass input with inline leading icon.
fn paintHeaderInput(
    c: *w.UiContext,
    key: u64,
    r: w.Rect,
    ed: *m.Editor,
    placeholder: m.Str,
    icon: w.IconId,
    mono: bool,
) !w.EditorResult {
    const res = try w.textInput(c, key, r, ed, .{
        .placeholder = placeholder,
        .font = .{ .px = 13.5, .mono = mono },
        .leading_inset = 22,
    });
    const focused = c.layout.focused == key;
    try c.icon(icon, rect(r.x + 10, r.y + (r.h - 14.5) / 2, 14.5, 14.5), if (focused) c.palette.accent else c.palette.icon_muted);
    return res;
}

/// Exact Go `pickerSubmitKeyBtn`: theme gradient CTA with embedded shortcut keycap badge.
fn submitKeyButtonWidth(c: *w.UiContext, label: m.Str, shortcut: m.Str) !f32 {
    const lw = try textWidth(c, label, 12.5, w.numericWeight(580));
    const sw = try monoWidth(c, shortcut, 10.5, w.numericWeight(540)) + 10;
    return 11 + lw + 6 + sw + 7;
}

fn paintSubmitKeyButton(c: *w.UiContext, key: u64, r: w.Rect, label: m.Str, shortcut: m.Str, enabled: bool) !bool {
    const pal = c.palette;
    const hit = if (enabled) try c.control(key, r, true) else w.Interaction{};
    const press = try w.ButtonPress.begin(c, key, hit);
    defer press.apply(c, r);
    if (enabled) press.trackPointer(c, r);
    const sw = try monoWidth(c, shortcut, 10.5, w.numericWeight(540)) + 10;
    const badge_r = rect(r.right() - 7 - sw, r.y + (r.h - 20) / 2, sw, 20);
    const label_r = rect(r.x + 12, r.y, @max(0, badge_r.x - r.x - 16), r.h);
    const rad = w.ControlMetrics.radius(r.h);

    try ui.glass.paintLiquidButtonEx(
        c,
        r,
        rad,
        .accent,
        enabled and hit.hovered,
        enabled and hit.pressed,
        hit.focused,
        !enabled,
        press.hover,
        press.lean(c, r),
        std.math.clamp(press.amount, 0, 1),
        press.light,
    );
    const ink = if (enabled) white else alpha(white, 0.48);
    try c.labelWeight(label_r, label, 12.5, w.numericWeight(600), ink, false);
    try c.border(badge_r, badge_r.h * 0.5, if (enabled) alpha(white, 0.16) else l.glassTint(pal, 0.32, 0.24), if (enabled) alpha(white, 0.28) else pal.border_subtle, 1 / c.scale);
    try c.labelStyled(badge_r, shortcut, .{ .px = 10.5, .mono = true, .weight = w.numericWeight(540), .align_x = .center, .color = if (enabled) white else pal.text_subtle });
    return enabled and hit.clicked;
}

// ============================================================================
// Fuzzy Matching & Command Palette Entries
// ============================================================================

fn fold(cp: u21) u21 {
    return if (cp < 128) std.ascii.toLower(@intCast(cp)) else cp;
}

/// Match whole codepoints. Prefer word starts, contiguous runs and earlier hits.
fn score(text: m.Str, query: m.Str) ?usize {
    if (query.len == 0) return 0;
    const hay = std.unicode.Utf8View.init(text) catch return null;
    const needle = std.unicode.Utf8View.init(query) catch return null;
    var src = hay.iterator();
    var pat = needle.iterator();
    var wanted = pat.nextCodepoint() orelse return 0;
    var cost: usize = 0;
    var gap: usize = 0;
    var boundary = true;
    while (src.nextCodepoint()) |cp| {
        if (fold(cp) == fold(wanted)) {
            cost += gap + @as(usize, if (gap > 0 and !boundary) 12 else 0);
            gap = 0;
            wanted = pat.nextCodepoint() orelse return cost;
        } else gap += 1;
        boundary = cp == ' ' or cp == '/' or cp == '_' or cp == '-';
    }
    return null;
}

fn append(f: *m.Frame, rows: *std.ArrayList(Entry), key: u64, label: m.Str, aliases: m.Str, detail: m.Str, icon: w.IconId, query: m.Str, action: m.SettingsAction) !void {
    const rank = score(label, query) orelse if (score(aliases, query)) |v| v + 32 else return;
    try rows.append(f.c.temp(), .{ .key = key, .label = label, .detail = detail, .icon = icon, .action = action, .score = rank, .order = rows.items.len });
}

fn before(_: void, a: Entry, b: Entry) bool {
    return if (a.score == b.score) a.order < b.order else a.score < b.score;
}

fn commands(f: *m.Frame, rows: *std.ArrayList(Entry), query: m.Str) !void {
    const s = f.s;
    for ([_][]const m.Command{ &builtins, s.data.commands }, 0..) |list, which| for (list) |cmd| {
        if (which == 0) {
            var replaced = false;
            for (s.data.commands) |custom| if (m.equal(custom.id, cmd.id)) {
                replaced = true;
                break;
            };
            if (replaced) continue;
        }
        try append(f, rows, m.keyed(m.id("command"), cmd.id), s.local(cmd.label, m.fallback(cmd.zh, cmd.label)), cmd.label, m.fallback(cmd.shortcut, s.local("Command", "命令")), .command, query, .{ .palette_execute = .{ .command = cmd.id } });
    };
    for (s.data.threads) |thread| {
        if (!thread.inSessionList()) continue;
        try append(f, rows, m.keyed(m.id("thread"), thread.ID), m.fallback(thread.Title, thread.ID), thread.ID, s.tr(.sessions), .message_square, query, .{ .palette_execute = .{ .thread = thread.ID } });
    }
    for (0..@typeInfo(m.SettingsTab).@"enum".field_names.len) |i| {
        const tab: m.SettingsTab = @fromBackingInt(@intCast(i));
        try append(f, rows, w.childId(m.id("command.tab"), i), tab.label(s.language()), try f.fmt("{s} {s}", .{ tab.label(.en), @tagName(tab) }), s.tr(.settings), tab.icon(), query, .{ .palette_execute = .{ .tab = tab } });
    }
    for (general.presets, 0..) |theme, i| try append(f, rows, w.childId(m.id("command.theme"), i), theme.label(), general.theme_names[i], s.tr(.theme), .palette, query, .{ .palette_execute = .{ .theme = theme } });
    if (query.len != 0) std.mem.sort(Entry, rows.items, {}, before);
}

// ============================================================================
// Go-Parity Fast Directory Browser Engine (parseDirQuery, Quick Roots, Tab)
// ============================================================================

const kernel32 = if (builtin.os.tag == .windows) struct {
    extern "kernel32" fn GetLogicalDrives() callconv(.winapi) u32;
} else struct {};

fn logicalDriveRoots(a: std.mem.Allocator) ![]const m.Str {
    if (builtin.os.tag != .windows) return &.{"/"};
    const mask = kernel32.GetLogicalDrives();
    if (mask == 0) return &.{"C:/"};
    var list: std.ArrayList(m.Str) = .empty;
    for (0..26) |i| {
        if ((mask & (@as(u32, 1) << @intCast(i))) != 0) {
            const drive = try a.alloc(u8, 3);
            drive[0] = 'A' + @as(u8, @intCast(i));
            drive[1] = ':';
            drive[2] = '/';
            try list.append(a, drive);
        }
    }
    if (list.items.len == 0) return &.{"C:/"};
    return list.items;
}

fn toSlashPath(a: std.mem.Allocator, raw: m.Str) !m.Str {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return "";
    var out: std.ArrayList(u8) = .empty;
    var prev_slash = false;
    for (trimmed) |ch_raw| {
        const ch: u8 = if (ch_raw == '\\') '/' else ch_raw;
        if (ch == '/' and prev_slash) continue;
        try out.append(a, ch);
        prev_slash = (ch == '/');
    }
    return out.items;
}

fn toOsPath(a: std.mem.Allocator, slash: m.Str) !m.Str {
    if (builtin.os.tag != .windows) return slash;
    const out = try a.dupe(u8, slash);
    for (out) |*ch| if (ch.* == '/') {
        ch.* = '\\';
    };
    return out;
}

fn userHomeSlash(a: std.mem.Allocator) !m.Str {
    const env_name = if (builtin.os.tag == .windows) "USERPROFILE" else "HOME";
    const raw = std.c.getenv(env_name) orelse return "";
    return toSlashPath(a, std.mem.span(raw));
}

fn defaultProjectParentDir(a: std.mem.Allocator, s: *const m.SettingsState) !m.Str {
    if (s.data.projects.len > 0) {
        const p = std.mem.trim(u8, s.data.projects[0].Path, " \t\r\n");
        if (p.len > 0) {
            if (std.fs.path.dirname(p)) |parent| {
                if (parent.len > 0 and !m.equal(parent, ".")) return toSlashPath(a, parent);
            }
        }
    }
    const home = try userHomeSlash(a);
    if (home.len > 0) return std.fmt.allocPrint(a, "{s}/Projects", .{std.mem.trimEnd(u8, home, "/")});
    const drives = try logicalDriveRoots(a);
    return if (drives.len > 0) drives[0] else "/";
}

fn defaultLocalBrowsePath(a: std.mem.Allocator, s: *const m.SettingsState) !m.Str {
    if (s.data.projects.len > 0) {
        const p = std.mem.trim(u8, s.data.projects[0].Path, " \t\r\n");
        if (p.len > 0) {
            if (std.fs.path.dirname(p)) |parent| {
                if (parent.len > 0 and !m.equal(parent, ".")) {
                    const sl = try toSlashPath(a, parent);
                    if (std.mem.endsWith(u8, sl, "/")) return sl;
                    return std.fmt.allocPrint(a, "{s}/", .{sl});
                }
            }
        }
    }
    const home = try userHomeSlash(a);
    if (home.len > 0) return std.fmt.allocPrint(a, "{s}/", .{std.mem.trimEnd(u8, home, "/")});
    const drives = try logicalDriveRoots(a);
    return if (drives.len > 0) drives[0] else "/";
}

fn formatBrowsedDirPath(a: std.mem.Allocator, full_path: m.Str) !m.Str {
    const norm = try toSlashPath(a, full_path);
    if (norm.len == 0) return "";
    if (m.equal(norm, "/") or (norm.len == 3 and norm[1] == ':' and norm[2] == '/')) return norm;
    return std.fmt.allocPrint(a, "{s}/", .{std.mem.trimEnd(u8, norm, "/")});
}

fn looksLikePath(raw: m.Str) bool {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return false;
    if (s[0] == '/' or s[0] == '\\') return true;
    if (s[0] == '~' and (s.len == 1 or s[1] == '/' or s[1] == '\\')) return true;
    if (s.len >= 2 and std.ascii.isAlphabetic(s[0]) and s[1] == ':') return true;
    return false;
}

const ParsedDirQuery = struct {
    is_root_list: bool = false,
    parent_dir: m.Str = "",
    parent_slash: m.Str = "",
    prefix: m.Str = "",
    exact_path: m.Str = "",
};

fn parseDirQuery(a: std.mem.Allocator, raw: m.Str, home_slash: m.Str) !ParsedDirQuery {
    var s = try toSlashPath(a, raw);
    if (s.len == 0) return .{ .is_root_list = true };
    if (home_slash.len > 0) {
        const clean_home = std.mem.trimEnd(u8, home_slash, "/");
        if (m.equal(s, "~")) {
            s = try std.fmt.allocPrint(a, "{s}/", .{clean_home});
        } else if (std.mem.startsWith(u8, s, "~/")) {
            s = try std.fmt.allocPrint(a, "{s}{s}", .{ clean_home, s[1..] });
        }
    }

    // Windows drive-only input like "D:" or "d:"
    if (s.len == 2 and s[1] == ':' and std.ascii.isAlphabetic(s[0])) {
        const drive = try std.fmt.allocPrint(a, "{c}:/", .{std.ascii.toUpper(s[0])});
        return .{
            .parent_dir = try toOsPath(a, drive),
            .parent_slash = drive,
            .exact_path = drive,
        };
    }

    // Drive root "D:/" or Unix root "/"
    if (m.equal(s, "/") or (s.len == 3 and s[1] == ':' and s[2] == '/' and std.ascii.isAlphabetic(s[0]))) {
        const root = if (s.len == 3) try std.fmt.allocPrint(a, "{c}:/", .{std.ascii.toUpper(s[0])}) else s;
        return .{
            .parent_dir = try toOsPath(a, root),
            .parent_slash = root,
            .exact_path = root,
        };
    }

    // Trailing slash: list children inside this directory
    if (std.mem.endsWith(u8, s, "/")) {
        const trimmed = std.mem.trimEnd(u8, s, "/");
        if (trimmed.len == 2 and trimmed[1] == ':' and std.ascii.isAlphabetic(trimmed[0])) {
            const root = try std.fmt.allocPrint(a, "{c}:/", .{std.ascii.toUpper(trimmed[0])});
            return .{
                .parent_dir = try toOsPath(a, root),
                .parent_slash = root,
                .exact_path = root,
            };
        }
        if (trimmed.len == 0) {
            return .{
                .parent_dir = if (builtin.os.tag == .windows) "\\" else "/",
                .parent_slash = "/",
                .exact_path = "/",
            };
        }
        return .{
            .parent_dir = try toOsPath(a, trimmed),
            .parent_slash = try std.fmt.allocPrint(a, "{s}/", .{trimmed}),
            .exact_path = trimmed,
        };
    }

    // No trailing slash (e.g. "D:/code" or "/Users/dev/pro"): split into parent + prefix
    const idx = std.mem.lastIndexOfScalar(u8, s, '/') orelse {
        return .{
            .is_root_list = true,
            .prefix = s,
        };
    };

    var parent_part = s[0 .. idx + 1];
    const prefix = s[idx + 1 ..];
    if (parent_part.len == 3 and parent_part[1] == ':' and parent_part[2] == '/' and std.ascii.isAlphabetic(parent_part[0])) {
        parent_part = try std.fmt.allocPrint(a, "{c}:/", .{std.ascii.toUpper(parent_part[0])});
    }
    const parent_for_os = if (parent_part.len > 1 and !(parent_part.len == 3 and parent_part[1] == ':'))
        std.mem.trimEnd(u8, parent_part, "/")
    else
        parent_part;
    return .{
        .parent_dir = try toOsPath(a, parent_for_os),
        .parent_slash = parent_part,
        .prefix = prefix,
        .exact_path = try std.fmt.allocPrint(a, "{s}{s}", .{ parent_part, prefix }),
    };
}

const DirRow = struct {
    name: m.Str,
    full_path: m.Str,
    hint: m.Str = "",
    is_root: bool = false,
    is_up: bool = false,
};

fn dirCacheKeyMatches(s: *const m.SettingsState, os_dir: m.Str) bool {
    const cached = s.picker_dir_cache_path[0..s.picker_dir_cache_len];
    if (cached.len != os_dir.len) return false;
    return if (builtin.os.tag == .windows)
        std.ascii.eqlIgnoreCase(cached, os_dir)
    else
        std.mem.eql(u8, cached, os_dir);
}

fn ensureDirScanned(s: *m.SettingsState, os_dir: m.Str) void {
    if (os_dir.len == 0 or os_dir.len > s.picker_dir_cache_path.len) {
        s.picker_dir_cache_valid = false;
        return;
    }
    if (s.picker_dir_cache_len > 0 and dirCacheKeyMatches(s, os_dir)) return;

    for (s.picker_dir_entries.items) |entry| s.allocator.free(entry.name);
    s.picker_dir_entries.clearRetainingCapacity();
    s.picker_dir_truncated = false;
    s.picker_dir_cache_valid = false;

    @memcpy(s.picker_dir_cache_path[0..os_dir.len], os_dir);
    s.picker_dir_cache_len = os_dir.len;

    if (!std.fs.path.isAbsolute(os_dir)) return;
    const io = std.Io.Threaded.global_single_threaded.io();
    var dir = std.Io.Dir.openDirAbsolute(io, os_dir, .{ .iterate = true }) catch return;
    defer dir.close(io);
    s.picker_dir_cache_valid = true;

    var it = dir.iterate();
    var scanned: usize = 0;
    while (it.next(io) catch null) |entry| {
        if (scanned >= max_dir_scan_entries) {
            s.picker_dir_truncated = true;
            break;
        }
        scanned += 1;
        if (entry.kind != .directory) continue;
        if (entry.name.len == 0 or m.equal(entry.name, ".") or m.equal(entry.name, "..")) continue;
        const hidden = entry.name[0] == '.' or entry.name[0] == '$';
        const copy = s.allocator.dupe(u8, entry.name) catch break;
        s.picker_dir_entries.append(s.allocator, .{ .name = copy, .hidden = hidden }) catch {
            s.allocator.free(copy);
            break;
        };
    }
    std.mem.sort(m.PickerDirEntry, s.picker_dir_entries.items, {}, struct {
        fn less(_: void, a: m.PickerDirEntry, b: m.PickerDirEntry) bool {
            if (a.hidden != b.hidden) return !a.hidden;
            return std.ascii.lessThanIgnoreCase(a.name, b.name);
        }
    }.less);
}

fn dirExistsAbsolute(os_path: m.Str) bool {
    if (os_path.len == 0 or !std.fs.path.isAbsolute(os_path)) return false;
    const io = std.Io.Threaded.global_single_threaded.io();
    var d = std.Io.Dir.openDirAbsolute(io, os_path, .{}) catch return false;
    d.close(io);
    return true;
}

fn parentBrowsePath(q: ParsedDirQuery, has_drive_roots: bool) ?m.Str {
    if (q.is_root_list or q.parent_slash.len == 0) return null;
    const trimmed = std.mem.trimEnd(u8, q.parent_slash, "/");
    if (trimmed.len == 0) return null;
    const idx = std.mem.lastIndexOfScalar(u8, trimmed, '/') orelse {
        return if (has_drive_roots) "" else null;
    };
    return trimmed[0 .. idx + 1];
}

const DirView = struct {
    query: ParsedDirQuery,
    rows: []const DirRow,
    total_matches: usize,
    exact_valid: bool,
    truncated: bool,

    fn allMatchesVisible(v: DirView) bool {
        var count = v.rows.len;
        if (count > 0 and v.rows[0].is_up) count -= 1;
        return !v.truncated and v.total_matches == count;
    }
};

fn buildQuickRoots(f: *m.Frame, prefix: m.Str, home_slash: m.Str, drives: []const m.Str) ![]const DirRow {
    const a = f.c.temp();
    const s = f.s;
    var rows: std.ArrayList(DirRow) = .empty;
    const addRoot = struct {
        fn run(al: std.mem.Allocator, list: *std.ArrayList(DirRow), pref: m.Str, name: m.Str, full_path: m.Str, hint: m.Str) !void {
            const norm = std.mem.trimEnd(u8, full_path, "/");
            const cmp_key = if (norm.len == 0) "/" else norm;
            for (list.items) |existing| {
                const ex_norm = std.mem.trimEnd(u8, existing.full_path, "/");
                const ex_key = if (ex_norm.len == 0) "/" else ex_norm;
                if (std.ascii.eqlIgnoreCase(ex_key, cmp_key)) return;
            }
            if (pref.len > 0 and
                std.ascii.findIgnoreCase(name, pref) == null and
                std.ascii.findIgnoreCase(full_path, pref) == null)
            {
                return;
            }
            try list.append(al, .{ .name = name, .full_path = full_path, .hint = hint, .is_root = true });
        }
    }.run;

    if (home_slash.len > 0) {
        const clean_h = std.mem.trimEnd(u8, home_slash, "/");
        const base = std.fs.path.basename(clean_h);
        try addRoot(a, &rows, prefix, m.fallback(base, clean_h), home_slash, s.local("Home", "主目录"));
    }
    for (s.data.projects) |proj| {
        const p = std.mem.trim(u8, proj.Path, " \t\r\n");
        if (p.len == 0) continue;
        if (std.fs.path.dirname(p)) |parent| {
            if (parent.len == 0 or m.equal(parent, ".")) continue;
            const sl = try toSlashPath(a, parent);
            const base = std.fs.path.basename(std.mem.trimEnd(u8, sl, "/"));
            try addRoot(a, &rows, prefix, m.fallback(base, sl), sl, s.local("Recent", "最近"));
        }
    }
    for (drives) |drive| {
        try addRoot(a, &rows, prefix, drive, drive, s.local("Drive", "磁盘"));
    }
    return rows.items;
}

fn buildDirView(f: *m.Frame, raw_input: m.Str) !DirView {
    const a = f.c.temp();
    const s = f.s;
    const home_slash = try userHomeSlash(a);
    const drives = try logicalDriveRoots(a);
    const q = try parseDirQuery(a, raw_input, home_slash);

    if (q.is_root_list) {
        const roots = try buildQuickRoots(f, q.prefix, home_slash, drives);
        return .{
            .query = q,
            .rows = roots,
            .total_matches = roots.len,
            .exact_valid = false,
            .truncated = false,
        };
    }

    ensureDirScanned(s, q.parent_dir);
    if (!s.picker_dir_cache_valid) {
        return .{
            .query = q,
            .rows = &.{},
            .total_matches = 0,
            .exact_valid = false,
            .truncated = false,
        };
    }

    const show_hidden = q.prefix.len > 0 and q.prefix[0] == '.';
    var exact_found = false;
    var total: usize = 0;
    var out: std.ArrayList(DirRow) = .empty;

    // Optional prepended ".." parent directory row
    const want_up = q.prefix.len == 0 or std.mem.startsWith(u8, "..", q.prefix);
    if (want_up) {
        if (parentBrowsePath(q, drives.len > 0)) |parent_path| {
            try out.append(a, .{ .name = "..", .full_path = parent_path, .is_up = true });
        }
    }

    if (q.prefix.len == 0) {
        exact_found = true;
        for (s.picker_dir_entries.items) |entry| {
            if (entry.hidden and !show_hidden) continue;
            total += 1;
            if (out.items.len < max_visible_dir_rows + 1) {
                try out.append(a, .{
                    .name = entry.name,
                    .full_path = try std.fmt.allocPrint(a, "{s}{s}", .{ q.parent_slash, entry.name }),
                });
            }
        }
    } else {
        var exact: std.ArrayList(DirRow) = .empty;
        var pref_hits: std.ArrayList(DirRow) = .empty;
        var cont_hits: std.ArrayList(DirRow) = .empty;
        for (s.picker_dir_entries.items) |entry| {
            if (entry.hidden and !show_hidden) continue;
            if (std.ascii.eqlIgnoreCase(entry.name, q.prefix)) {
                exact_found = true;
                total += 1;
                try exact.append(a, .{
                    .name = entry.name,
                    .full_path = try std.fmt.allocPrint(a, "{s}{s}", .{ q.parent_slash, entry.name }),
                });
            } else if (std.ascii.startsWithIgnoreCase(entry.name, q.prefix)) {
                total += 1;
                if (pref_hits.items.len < max_visible_dir_rows) {
                    try pref_hits.append(a, .{
                        .name = entry.name,
                        .full_path = try std.fmt.allocPrint(a, "{s}{s}", .{ q.parent_slash, entry.name }),
                    });
                }
            } else if (std.ascii.findIgnoreCase(entry.name, q.prefix) != null) {
                total += 1;
                if (cont_hits.items.len < max_visible_dir_rows) {
                    try cont_hits.append(a, .{
                        .name = entry.name,
                        .full_path = try std.fmt.allocPrint(a, "{s}{s}", .{ q.parent_slash, entry.name }),
                    });
                }
            }
        }
        const limit = max_visible_dir_rows + @as(usize, if (out.items.len > 0 and out.items[0].is_up) 1 else 0);
        for ([_][]const DirRow{ exact.items, pref_hits.items, cont_hits.items }) |bucket| {
            for (bucket) |item| {
                if (out.items.len >= limit) break;
                try out.append(a, item);
            }
        }
        if (!exact_found and q.exact_path.len > 0) {
            exact_found = dirExistsAbsolute(try toOsPath(a, q.exact_path));
        }
    }

    return .{
        .query = q,
        .rows = out.items,
        .total_matches = total,
        .exact_valid = exact_found,
        .truncated = s.picker_dir_truncated,
    };
}

const TabCompleteResult = struct {
    name: m.Str = "",
    full_path: m.Str = "",
    complete: bool = false,
};

fn tabCompleteDir(a: std.mem.Allocator, rows: []const DirRow, prefix: m.Str) !TabCompleteResult {
    var matches: std.ArrayList(DirRow) = .empty;
    for (rows) |r| {
        if (r.is_up) continue;
        if (prefix.len == 0 or std.ascii.startsWithIgnoreCase(r.name, prefix)) {
            try matches.append(a, r);
        }
    }
    if (matches.items.len == 0) return .{};
    if (matches.items.len == 1) {
        return .{ .name = matches.items[0].name, .full_path = matches.items[0].full_path, .complete = true };
    }
    // Longest case-insensitive common prefix across matches (UTF-8 safe)
    const first = matches.items[0].name;
    var common_len = first.len;
    for (matches.items[1..]) |other| {
        const max_l = @min(common_len, other.name.len);
        var i: usize = 0;
        while (i < max_l) {
            const len_a = std.unicode.utf8ByteSequenceLength(first[i]) catch 1;
            const len_b = std.unicode.utf8ByteSequenceLength(other.name[i]) catch 1;
            if (i + len_a > max_l or i + len_b > max_l) break;
            if (len_a == 1 and len_b == 1) {
                if (std.ascii.toLower(first[i]) != std.ascii.toLower(other.name[i])) break;
                i += 1;
            } else {
                if (len_a != len_b or !std.mem.eql(u8, first[i .. i + len_a], other.name[i .. i + len_b])) break;
                i += len_a;
            }
        }
        common_len = i;
    }
    if (common_len > prefix.len) {
        return .{ .name = first[0..common_len], .complete = false };
    }
    return .{};
}

fn browseDirectory(s: *m.SettingsState, c: *w.UiContext, path_ed: *m.Editor, full_path: m.Str) !void {
    const formatted = try formatBrowsedDirPath(c.temp(), full_path);
    try path_ed.setText(formatted);
    path_ed.moveDocEnd(false);
    s.picker_dir_index = -1;
    s.picker_dir_scroll.offset = 0;
    c.layer.initial_focus = m.id("picker.import.path");
    c.requestFrame();
}

// ============================================================================
// Public Entry Points & Modal Container
// ============================================================================

pub fn paintCommandPalette(c: *w.UiContext, viewport: w.Rect, s: *m.SettingsState) ![]const m.SettingsAction {
    // Call each frame, including while closed, to route the global shortcut.
    for (c.events.items) |e| if (e.input == .key and e.input.key.mods.ctrl and @backingInt(e.input.key.code) == 'K' and !s.picker.open and !s.palette.open) {
        try s.showPalette();
        break;
    };
    return paint(.palette, c, viewport, s);
}

pub fn paintProjectPicker(c: *w.UiContext, viewport: w.Rect, s: *m.SettingsState) ![]const m.SettingsAction {
    return paint(.picker, c, viewport, s);
}

pub const dialogScrimColor = ui.glass.modalScrim;

const Overlay = struct {
    frame: m.Frame,
    workspace: ?WorkspaceLayout = null,
};

fn paint(comptime kind: Kind, c: *w.UiContext, view: w.Rect, s: *m.SettingsState) ![]const m.SettingsAction {
    const state = if (kind == .palette) &s.palette else &s.picker;
    if (!state.open and c.state.get(w.childId(m.id(if (kind == .palette) "palette.modal" else "picker.modal"), std.math.maxInt(usize) - 2)) == null) return &.{};
    // A palette opened from Settings belongs to its focus scope, even when the
    // caller paints the three entry points consecutively at the workbench root.
    const parent = c.layer;
    const scene = c.scene;
    const colors = c.palette;
    defer {
        c.layer = parent;
        c.scene = scene;
        c.palette = colors;
    }
    if (s.open and parent == c.root) {
        const settings_trap = w.childId(m.id("settings.modal"), std.math.maxInt(usize) - 1);
        for (parent.children.items) |layer| if (layer.trap == settings_trap) {
            c.layer = layer;
            c.scene = &layer.scene;
            c.palette = s.appearancePalette(colors.dark);
            break;
        };
    }
    var overlay = Overlay{ .frame = .{ .s = s, .c = c } };
    const f = &overlay.frame;
    const old = c.user_data;
    c.user_data = &overlay;
    defer c.user_data = old;
    const top: f32 = if (kind == .palette) 110 else 84;
    const width = @min(@max(0, view.w - 40), if (kind == .palette) @as(f32, 600) else 560);
    const q = try s.editor(m.id(if (kind == .picker) "picker.search" else "palette.search"), "", false);
    var content_height: f32 = 0;
    if (kind == .palette) {
        var rows: std.ArrayList(Entry) = .empty;
        try commands(f, &rows, std.mem.trim(u8, q.text(), " \t"));
        const target = 88 + @min(360, @max(54, resultHeight(rows.items)));
        content_height = try c.tweenInteractive(m.id("palette.height"), target, 0.18, .disclosureOpen);
    } else switch (s.picker_tab) {
        0 => {
            const srcs = try sources(f, std.mem.trim(u8, q.text(), " \t"));
            const rows_h: f32 = if (srcs.len == 0) 48 else l.num(srcs.len) * 54 - 2;
            content_height = 52 + 34 + rows_h + 14 + 42;
        },
        1, m.workspace_folder_tab => {
            const path_ed = try ensureLocalPathEditor(f);
            const dv = try buildDirView(f, path_ed.text());
            const list_h: f32 = if (dv.rows.len == 0) 40 else @min(8, l.num(dv.rows.len)) * 34;
            content_height = 52 + 32 + list_h + 14 + 42;
        },
        m.workspace_tab => {
            overlay.workspace = try WorkspaceLayout.measure(f, width, @max(0, view.h - top - 16));
            content_height = overlay.workspace.?.height;
        },
        else => {
            const main_key = switch (s.picker_tab) {
                2 => m.id("picker.create.name"),
                4 => m.id("picker.github.repo"),
                else => m.id("picker.clone.url"),
            };
            const main_ed = try s.editor(main_key, "", false);
            const has_preview = std.mem.trim(u8, main_ed.text(), " \t").len > 0;
            content_height = 52 + (if (has_preview) @as(f32, 86) else 62) + 42;
        },
    }
    const height = @min(content_height, @max(0, view.h - top - 16));
    const r = rect(view.x + (view.w - width) / 2, view.y + top, width, height);
    const result = try w.glassModal(c, view, r, .{
        .id = m.id(if (kind == .palette) "palette.modal" else "picker.modal"),
        .open = &state.open,
        .radius = if (kind == .palette) 16 else 14,
        .scrim_color = dialogScrimColor(c.palette),
        .motion = .dialog,
        .dialog_material = true,
        .shadow_y = if (kind == .palette) 30 else 16,
        .shadow_blur = if (kind == .palette) 80 else 40,
        .content = if (kind == .palette) paletteBody else pickerBody,
    });
    if (result.dismissed and f.actions.items.len == 0) {
        if (kind == .picker and s.picker_tab == m.workspace_folder_tab) {
            s.dismissProjectPicker();
            c.requestFrame();
        } else try f.emit(if (kind == .palette) .close_palette else .close_project_picker);
    }
    return f.actions.items;
}

fn paletteBody(c: *w.UiContext, r: w.Rect) anyerror!void {
    try body(.palette, c, r);
}

fn pickerBody(c: *w.UiContext, r: w.Rect) anyerror!void {
    try body(.picker, c, r);
}

fn ensureLocalPathEditor(f: *m.Frame) !*m.Editor {
    const s = f.s;
    const path_key = m.id("picker.import.path");
    const ed = try s.editor(path_key, "", false);
    if (!s.picker_dir_initialized) {
        s.picker_dir_initialized = true;
        if (std.mem.trim(u8, ed.text(), " \t").len == 0) {
            const initial = try defaultLocalBrowsePath(f.c.temp(), s);
            try ed.setText(initial);
            ed.moveDocEnd(false);
        }
    }
    return ed;
}

// ============================================================================
// Subview 1: Local Folder Fast Directory Browser (Go `projectPickerLocalView`)
// ============================================================================

fn acceptFolder(f: *m.Frame, path: m.Str) !void {
    const s = f.s;
    if (s.picker_tab == m.workspace_folder_tab) {
        try s.addWorkspaceFolder("", path);
        s.backFromFolderPicker();
        f.c.requestFrame();
    } else {
        try f.emit(.{ .project_import_path = .{ .path = path } });
        s.picker.open = false;
    }
}

fn pickerLocalView(f: *m.Frame, r: w.Rect) !void {
    const c = f.c;
    const s = f.s;
    const pal = c.palette;
    const header = rect(r.x, r.y, r.w, 52);
    const footer = rect(r.x, r.bottom() - 42, r.w, 42);
    const path_key = m.id("picker.import.path");
    const path_ed = try ensureLocalPathEditor(f);
    if (c.layer.trap != null and c.layer.trap != c.layout.focus_trap) c.layer.initial_focus = path_key;
    if (c.layout.focused == path_key) c.completion_editor = path_key;

    // Pre-evaluate directory state for shortcut badge & keyboard logic
    const was_empty = path_ed.text().len == 0;
    var dv = try buildDirView(f, path_ed.text());
    if (dv.rows.len == 0 or s.picker_dir_index >= @as(isize, @intCast(dv.rows.len))) {
        s.picker_dir_index = -1;
    }

    // Top bar: [←] | [📂 Folder path input] | [Add Enter/Ctrl Enter]
    var go_back = try paintBackButton(c, m.id("picker.back"), rect(header.x + 12, header.y + 11, 30, 30));

    const has_hl_dir = s.picker_dir_index >= 0 and s.picker_dir_index < @as(isize, @intCast(dv.rows.len));
    const add_lbl = s.local("Add", "添加");
    const add_sc = if (has_hl_dir or !dv.exact_valid)
        (if (builtin.os.tag == .macos) "⌘ Enter" else "Ctrl Enter")
    else
        "Enter";
    const btn_w = try submitKeyButtonWidth(c, add_lbl, add_sc);
    const inp_x = header.x + 50;
    const inp_w = @max(100, header.right() - 12 - btn_w - 8 - inp_x);
    const ph = if (builtin.os.tag == .windows)
        s.local("Type a folder path (e.g. D:/code)", "输入文件夹路径（如 D:/code）")
    else
        s.local("Type a folder path (e.g. ~/Projects)", "输入文件夹路径（如 ~/Projects）");
    const inp = try paintHeaderInput(c, path_key, rect(inp_x, header.y + 10, inp_w, 32), path_ed, ph, .folder_open, true);

    if (inp.changed) {
        s.picker_dir_index = -1;
        s.picker_dir_scroll.offset = 0;
        dv = try buildDirView(f, path_ed.text());
        c.requestFrame();
    }

    const submit_path = if (dv.query.exact_path.len > 0) try toOsPath(c.temp(), dv.query.exact_path) else "";
    const for_workspace = s.picker_tab == m.workspace_folder_tab;
    const can_add = submit_path.len > 0 and (!for_workspace or dv.exact_valid);
    var submit = try paintSubmitKeyButton(c, m.id("picker.import.submit"), rect(header.right() - 12 - btn_w, header.y + 10, btn_w, 32), add_lbl, add_sc, can_add);

    // Keyboard navigation: Up/Down/Tab/Enter/Ctrl+Enter/Backspace
    var keyboard = false;
    for (c.events.items) |e| {
        if (go_back or submit) break;
        if (c.layer.trap != c.layout.focus_trap or e.input != .key) continue;
        const k = e.input.key;
        switch (k.code) {
            .down => if (dv.rows.len > 0) {
                const max_idx: isize = @intCast(dv.rows.len - 1);
                s.picker_dir_index = @min(s.picker_dir_index + 1, max_idx);
                keyboard = true;
                c.requestFrame();
            },
            .up => {
                s.picker_dir_index = @max(-1, s.picker_dir_index - 1);
                keyboard = true;
                c.requestFrame();
            },
            .tab => if (!k.mods.shift and !k.mods.ctrl and !k.mods.alt and !k.mods.super) {
                if (s.picker_dir_index >= 0 and s.picker_dir_index < @as(isize, @intCast(dv.rows.len))) {
                    try browseDirectory(s, c, path_ed, dv.rows[@intCast(s.picker_dir_index)].full_path);
                    dv = try buildDirView(f, path_ed.text());
                } else if (dv.allMatchesVisible()) {
                    const comp = try tabCompleteDir(c.temp(), dv.rows, dv.query.prefix);
                    if (comp.name.len > 0) {
                        if (comp.complete) {
                            try browseDirectory(s, c, path_ed, comp.full_path);
                            dv = try buildDirView(f, path_ed.text());
                        } else if (!dv.query.is_root_list) {
                            const next = try std.fmt.allocPrint(c.temp(), "{s}{s}", .{ dv.query.parent_slash, comp.name });
                            try path_ed.setText(next);
                            path_ed.moveDocEnd(false);
                            s.picker_dir_index = -1;
                            c.requestFrame();
                            dv = try buildDirView(f, path_ed.text());
                        }
                    }
                }
            },
            .enter => {
                if (k.mods.primary()) {
                    submit = can_add;
                } else if (!k.mods.shift and !k.mods.alt) {
                    if (s.picker_dir_index >= 0 and s.picker_dir_index < @as(isize, @intCast(dv.rows.len))) {
                        try browseDirectory(s, c, path_ed, dv.rows[@intCast(s.picker_dir_index)].full_path);
                        dv = try buildDirView(f, path_ed.text());
                    } else if (dv.exact_valid and submit_path.len > 0) {
                        submit = true;
                    } else if (!dv.truncated and dv.total_matches == 1) {
                        for (dv.rows) |row_it| {
                            if (!row_it.is_up) {
                                try browseDirectory(s, c, path_ed, row_it.full_path);
                                dv = try buildDirView(f, path_ed.text());
                                break;
                            }
                        }
                    }
                }
            },
            .backspace => if (was_empty and path_ed.text().len == 0) {
                go_back = true;
            },
            else => {},
        }
    }

    // Directory list section ("目录")
    const section_top = header.bottom() + 4;
    const sec_head = rect(r.x + 18, section_top, r.w - 36, 26);
    try c.labelWeight(rect(sec_head.x, sec_head.y, sec_head.w * 0.5, sec_head.h), s.local("Directories", "目录"), 12, .medium, pal.text_subtle, false);
    if (!dv.allMatchesVisible()) {
        try c.labelStyled(rect(sec_head.x + sec_head.w * 0.4, sec_head.y, sec_head.w * 0.6, sec_head.h), s.local("Keep typing to narrow results", "继续输入以缩小结果"), .{ .px = 11, .align_x = .right, .color = pal.text_subtle });
    }

    const list_r = rect(r.x + 10, sec_head.bottom() + 2, r.w - 20, @max(34, footer.y - sec_head.bottom() - 8));
    s.picker_dir_scroll.height = @max(1, l.num(dv.rows.len)) * 34 + 8;
    s.picker_dir_scroll.offset = @min(s.picker_dir_scroll.offset, @max(0, s.picker_dir_scroll.height - list_r.h));
    if (keyboard and s.picker_dir_index >= 0) {
        const idx_u: usize = @intCast(s.picker_dir_index);
        const item_top = l.num(idx_u) * 34;
        const item_bot = item_top + 34;
        if (item_top < s.picker_dir_scroll.offset) {
            s.picker_dir_scroll.offset = item_top;
        } else if (item_bot > s.picker_dir_scroll.offset + list_r.h) {
            s.picker_dir_scroll.offset = item_bot - list_r.h;
        }
    }

    const has_scroll = s.picker_dir_scroll.height > list_r.h;
    const gutter: f32 = if (has_scroll) 8 else 0;
    {
        var pane = try l.Pane.begin(f, list_r, list_r.w, m.id("picker.dir.list"), &s.picker_dir_scroll);
        defer pane.restore();

        if (dv.rows.len == 0) {
            try c.label(pane.spacedRow(34, 0).inset(.symmetric(10, 0)), s.local("No matching directories", "没有匹配的目录"), 12.5, pal.text_muted, false);
        } else {
            const rows_first = c.scene.items.items.len;
            var hl_rel: ?w.Rect = null;
            const any_selected = s.picker_dir_index >= 0 and s.picker_dir_index < @as(isize, @intCast(dv.rows.len));
            for (dv.rows, 0..) |entry, i| {
                const rr = pane.spacedRow(34, 0).inset(.{ .right = gutter });
                if (rr.intersect(pane.view).isEmpty()) continue;
                const act = try c.control(w.childId(m.id("picker.dir.row"), i), rr, true);
                const is_sel = s.picker_dir_index == @as(isize, @intCast(i));
                if (is_sel) {
                    hl_rel = rect(rr.x - list_r.x, rr.y - list_r.y, rr.w, rr.h);
                } else if (!any_selected and (act.hovered or act.pressed)) {
                    try paintRowHoverWash(c, rr, 8, act.pressed);
                } else if (act.pressed) {
                    try paintRowHoverWash(c, rr, 8, true);
                }
                const ic_col = if (is_sel) pal.accent else if (act.hovered) pal.text else pal.icon_muted;
                try c.icon(if (entry.is_up) .corner_left_up else .folder, rect(rr.x + 10, rr.y + (rr.h - 15) / 2, 15, 15), ic_col);

                const chev_space: f32 = 22;
                const hint_w: f32 = if (entry.hint.len > 0) try textWidth(c, entry.hint, 11, .regular) + 10 else 0;
                const text_r = rect(rr.x + 34, rr.y, @max(40, rr.w - 34 - hint_w - chev_space - 6), rr.h);
                try c.labelWeight(text_r, entry.name, 13.5, w.numericWeight(480), pal.text, false);
                if (entry.hint.len > 0) {
                    try c.labelStyled(rect(rr.right() - chev_space - hint_w, rr.y, hint_w, rr.h), entry.hint, .{ .px = 11, .align_x = .right, .color = pal.text_subtle });
                }
                if (is_sel or act.hovered) {
                    try c.icon(.chevron_right, rect(rr.right() - 20, rr.y + (rr.h - 13) / 2, 13, 13), ic_col);
                }
                if (act.clicked) {
                    try browseDirectory(s, c, path_ed, entry.full_path);
                    break;
                }
            }
            const dir_hl = try c.slidingHighlight(m.id("picker.dir.hl"), hl_rel, keyboard or c.focus_visible);
            if (dir_hl.alpha > 0.01 and !dir_hl.r.isEmpty()) {
                const before_hl = c.scene.items.items.len;
                const hl_r = rect(list_r.x + dir_hl.r.x, list_r.y + dir_hl.r.y, dir_hl.r.w, dir_hl.r.h);
                try paintGlassRowHighlight(c, hl_r, 8, dir_hl.alpha);
                const slice = c.scene.items.items[rows_first..];
                std.mem.rotate(@TypeOf(slice[0]), slice, before_hl - rows_first);
            }
        }
        try pane.finish();
    }

    // Footer (42px): keycap hints on left + Native File Explorer button on right
    try c.box(rect(r.x, footer.y, r.w, 1 / c.scale), 0, pal.border_subtle);
    const fm_lbl = if (builtin.os.tag == .macos)
        s.local("Open in Finder", "在访达中打开")
    else if (builtin.os.tag == .windows)
        s.local("Open in File Explorer", "在文件资源管理器中打开")
    else
        s.local("Open in File Manager", "在文件管理器中打开");
    const fm_w = try l.buttonWidth(c, fm_lbl, .folder_open);
    const fm_r = rect(footer.right() - 12 - fm_w, footer.y + (footer.h - 28) / 2, fm_w, 28);
    if (try l.glassButton(c, m.id("picker.import.browse"), fm_r, fm_lbl, .folder_open, true)) {
        if (for_workspace) {
            // Only the explicit File Manager shortcut opts into a native dialog.
            if (try ui.platform.selectPath(c.temp(), c.window, .directory)) |picked| try acceptFolder(f, picked);
            return;
        }
        try f.emit(.project_import);
        s.picker.open = false;
        return;
    }
    const fcy = footer.y + footer.h / 2;
    var hx = footer.x + 12;
    hx = try paintKeyHintPair(c, hx, fcy, &.{ "↑", "↓" }, s.local("Move", "移动"));
    if (s.picker_dir_index >= 0 and hx + 90 < fm_r.x) {
        hx = try paintKeyHintPair(c, hx, fcy, &.{"Enter"}, s.local("Enter folder", "进入文件夹"));
    }
    if (hx + 66 < fm_r.x) {
        hx = try paintKeyHintPair(c, hx, fcy, &.{"Tab"}, s.local("Complete", "补全"));
    }
    if (hx + 58 < fm_r.x) {
        _ = try paintKeyHintPair(c, hx, fcy, &.{"Esc"}, if (for_workspace) s.local("Back", "返回") else s.local("Close", "关闭"));
    }
    // Complete this frame before changing pages so the slide never starts
    // from a frame containing just the path field.
    if (go_back) {
        s.backFromFolderPicker();
        c.requestFrame();
    } else if (submit) try acceptFolder(f, submit_path);
}

// ============================================================================
// Subviews 2/3/4: Create Project & Clone Git / GitHub (Go Parity)
// ============================================================================

fn extractRepoName(raw: m.Str) m.Str {
    var trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return "";
    trimmed = std.mem.trimEnd(u8, trimmed, "/");
    if (std.mem.endsWith(u8, trimmed, ".git")) trimmed = trimmed[0 .. trimmed.len - 4];
    if (std.mem.lastIndexOfAny(u8, trimmed, "/:")) |idx| {
        if (idx + 1 < trimmed.len) return trimmed[idx + 1 ..];
    }
    return trimmed;
}

fn pickerCreateOrCloneView(f: *m.Frame, r: w.Rect, create_mode: bool, github: bool) !void {
    const c = f.c;
    const s = f.s;
    const pal = c.palette;
    const header = rect(r.x, r.y, r.w, 52);
    const footer = rect(r.x, r.bottom() - 42, r.w, 42);

    const main_key = if (create_mode) m.id("picker.create.name") else if (github) m.id("picker.github.repo") else m.id("picker.clone.url");
    const parent_key = if (create_mode) m.id("picker.create.parent") else m.id("picker.clone.dir");
    const submit_key = if (create_mode) m.id("picker.create.submit") else m.id("picker.clone.submit");
    const browse_key = if (create_mode) m.id("picker.create.browse") else m.id("picker.clone.browse");

    const default_parent = try defaultProjectParentDir(c.temp(), s);
    const main_ed = try s.editor(main_key, "", false);
    const parent_ed = try s.editor(parent_key, default_parent, false);
    if (c.layer.trap != null and c.layer.trap != c.layout.focus_trap) c.layer.initial_focus = main_key;

    const was_main_empty = main_ed.text().len == 0;

    // Header: [←] | [Main glass input] | [Create/Clone Enter]
    if (try paintBackButton(c, m.id("picker.back"), rect(header.x + 12, header.y + 11, 30, 30))) {
        s.picker_tab = 0;
        c.requestFrame();
        return;
    }

    const submit_lbl = if (create_mode) s.local("Create", "创建") else s.local("Clone", "克隆");
    const btn_w = try submitKeyButtonWidth(c, submit_lbl, "Enter");
    const inp_x = header.x + 50;
    const inp_w = @max(100, header.right() - 12 - btn_w - 8 - inp_x);
    const ph = if (create_mode)
        s.local("Project name (e.g. my-app)", "项目名称（如 my-app）")
    else if (github)
        s.local("owner/repo or GitHub URL", "owner/repo 或 GitHub 地址")
    else
        s.local("Git URL (https:// or git@...)", "Git 地址（https:// 或 git@...）");
    const main_in = try paintHeaderInput(c, main_key, rect(inp_x, header.y + 10, inp_w, 32), main_ed, ph, if (create_mode) .folder_git_2 else .link_2, !create_mode);

    const raw_main = std.mem.trim(u8, main_ed.text(), " \t");
    const submit_clicked = try paintSubmitKeyButton(c, submit_key, rect(header.right() - 12 - btn_w, header.y + 10, btn_w, 32), submit_lbl, "Enter", raw_main.len > 0);

    // Body: Create in / Clone into + parent glass input + [Browse…] + live preview
    try c.box(rect(r.x, header.bottom(), r.w, 1 / c.scale), 0, pal.border_subtle);
    const body_r = rect(r.x + 14, header.bottom() + 12, r.w - 28, footer.y - header.bottom() - 20);
    const dest_lbl = if (create_mode) s.local("Create in", "创建到") else s.local("Clone into", "克隆到");
    const dest_lbl_w = try textWidth(c, dest_lbl, 12, .medium);
    try c.labelWeight(rect(body_r.x, body_r.y, dest_lbl_w + 2, 30), dest_lbl, 12, .medium, pal.text_subtle, false);

    const browse_lbl = s.local("Browse…", "浏览…");
    const browse_w = try l.buttonWidth(c, browse_lbl, .folder_open);
    const par_x = body_r.x + dest_lbl_w + 10;
    const par_w = @max(100, body_r.right() - browse_w - 8 - par_x);
    const par_in = try w.textInput(c, parent_key, rect(par_x, body_r.y, par_w, 30), parent_ed, .{
        .placeholder = default_parent,
        .font = .{ .px = 12, .mono = true },
    });
    if (try l.glassButton(c, browse_key, rect(body_r.right() - browse_w, body_r.y + 1, browse_w, 28), browse_lbl, .folder_open, true)) {
        try f.emit(.{ .project_browse_parent = parent_key });
        return;
    }

    const parent_trim = std.mem.trim(u8, parent_ed.text(), " \t");
    const preview_name = if (create_mode) raw_main else extractRepoName(raw_main);
    if (preview_name.len > 0) {
        const clean_par = std.mem.trimEnd(u8, try toSlashPath(c.temp(), m.fallback(parent_trim, ".")), "/");
        const preview_path = try f.fmt("{s}/{s}", .{ m.fallback(clean_par, "."), preview_name });
        const py = body_r.y + 38;
        try c.icon(.folder_git_2, rect(body_r.x, py + 3, 13, 13), pal.icon_muted);
        try c.labelStyled(rect(body_r.x + 19, py, @max(40, body_r.w - 19), 20), preview_path, .{ .px = 11.5, .mono = true, .color = pal.text_muted });
    }

    // Backspace on empty main field returns to Sources
    for (c.events.items) |e| {
        if (c.layer.trap != c.layout.focus_trap or e.input != .key) continue;
        if (e.input.key.code == .backspace and e.target == main_key and was_main_empty and main_ed.text().len == 0) {
            s.picker_tab = 0;
            c.requestFrame();
            return;
        }
    }

    if ((submit_clicked or main_in.submitted or par_in.submitted) and raw_main.len > 0) {
        if (create_mode) {
            try f.emit(.{ .project_create_named = .{ .parent_dir = m.fallback(parent_trim, "."), .name = raw_main } });
        } else {
            const url_trim = if (github and std.mem.indexOf(u8, raw_main, ":") == null)
                try f.fmt("https://github.com/{s}.git", .{std.mem.trimEnd(u8, raw_main, ".git")})
            else
                raw_main;
            try (try s.editor(m.id("clone.url"), "", false)).setText(url_trim);
            try f.emit(.{ .project_clone_repo = .{ .url = url_trim, .parent_dir = parent_trim } });
        }
        s.picker.open = false;
        return;
    }

    // Footer (42px)
    try c.box(rect(r.x, footer.y, r.w, 1 / c.scale), 0, pal.border_subtle);
    const fcy = footer.y + footer.h / 2;
    var hx = footer.x + 12;
    hx = try paintKeyHintPair(c, hx, fcy, &.{"Enter"}, submit_lbl);
    if (raw_main.len == 0) {
        hx = try paintKeyHintPair(c, hx, fcy, &.{"Backspace"}, s.local("Back", "返回"));
    }
    _ = try paintKeyHintPair(c, hx, fcy, &.{"Esc"}, s.local("Close", "关闭"));
}

// ============================================================================
// Sources Screen & Command Palette Body
// ============================================================================

fn groupName(s: *m.SettingsState, e: Entry) m.Str {
    return switch (e.action.palette_execute) {
        .command => s.local("Commands", "命令"),
        .thread => s.tr(.sessions),
        .tab => s.tr(.settings),
        .theme => s.tr(.theme),
    };
}

fn resultHeight(entries: []const Entry) f32 {
    var height: f32 = 0;
    for (entries, 0..) |entry, i| {
        if (i == 0 or std.meta.activeTag(entry.action.palette_execute) != std.meta.activeTag(entries[i - 1].action.palette_execute)) height += 23;
        height += 34;
    }
    return height;
}

const Source = struct {
    page: u8,
    title: m.Str,
    detail: m.Str,
    keywords: m.Str,
    icon: w.IconId,
    jump_path: m.Str = "",
};

fn sources(f: *m.Frame, q: m.Str) ![]const Source {
    const s = f.s;
    var list: std.ArrayList(Source) = .empty;
    if (looksLikePath(q)) {
        try list.append(f.c.temp(), .{
            .page = 1,
            .title = s.local("Open local folder", "打开本地文件夹"),
            .detail = q,
            .keywords = "",
            .icon = .folder_open,
            .jump_path = q,
        });
        return list.items;
    }
    // Exact Go `origin/main` source order + multi-folder Workspace entry
    const all = [_]Source{
        .{
            .page = 2,
            .title = s.local("New project", "新建项目"),
            .detail = s.local("Create a new Git repository by name", "创建新的 Git 仓库"),
            .keywords = "new create init git 新建项目 仓库",
            .icon = .folder_git_2,
        },
        .{
            .page = 1,
            .title = s.local("Local folder", "本地文件夹"),
            .detail = s.local("Browse folders on disk", "浏览磁盘中的文件夹"),
            .keywords = "local folder dir path browse 本地文件夹 目录 磁盘",
            .icon = .folder_plus,
        },
        .{
            .page = 3,
            .title = s.local("Git URL", "Git URL"),
            .detail = s.local("Clone from a remote URL", "从远程地址克隆"),
            .keywords = "git url remote clone ssh https 远程 克隆",
            .icon = .link_2,
        },
        .{
            .page = 4,
            .title = s.local("GitHub repository", "GitHub 仓库"),
            .detail = s.local("Clone GitHub owner/repo", "克隆 GitHub owner/repo"),
            .keywords = "github repo owner clone 仓库",
            .icon = .git_branch,
        },
        .{
            .page = m.workspace_tab,
            .title = s.local("New workspace", "新建工作空间"),
            .detail = s.local("Combine multiple project folders into one unified workspace", "将多个项目文件夹组合为一个统一工作空间"),
            .keywords = "workspace multi folder group 工作空间 多目录 微服务",
            .icon = .layers,
        },
    };
    if (q.len == 0) {
        for (all) |src| try list.append(f.c.temp(), src);
        return list.items;
    }
    for (all) |src| {
        if (std.ascii.findIgnoreCase(src.title, q) != null or
            std.ascii.findIgnoreCase(src.detail, q) != null or
            std.ascii.findIgnoreCase(src.keywords, q) != null or
            score(src.title, q) != null or
            score(src.detail, q) != null)
        {
            try list.append(f.c.temp(), src);
        }
    }
    return list.items;
}

fn openFolderPicker(f: *m.Frame, page: u8, initial: m.Str) !void {
    const s = f.s;
    const ed = try s.editor(m.id("picker.import.path"), "", false);
    try ed.setText(try toSlashPath(f.c.temp(), initial));
    ed.moveDocEnd(false);
    s.picker_tab = page;
    s.picker_dir_initialized = initial.len != 0;
    s.picker_dir_index = -1;
    s.picker_dir_scroll = .{};
    s.picker_dir_cache_len = 0;
    f.c.requestFrame();
}

fn activateSource(f: *m.Frame, src: Source) !void {
    const s = f.s;
    s.picker.selected = 0;
    if (src.page == 1) return openFolderPicker(f, src.page, src.jump_path);
    s.picker_tab = src.page;
    if (src.page == m.workspace_tab) {
        s.clearWorkspaceDraft();
        try (try s.editor(m.id("picker.ws.name"), "", false)).setText("");
    }
    f.c.requestFrame();
}

fn folderName(alias: m.Str, path: m.Str) m.Str {
    if (alias.len > 0) return alias;
    return m.fallback(std.fs.path.basename(std.mem.trimEnd(u8, path, "/\\")), path);
}

const WorkspaceLayout = struct {
    const pad = 20;
    const list_top = 158;
    const list_inset = 8;
    const row_h = 48;
    const quick_header = 32;
    const chip_step = 36;
    const footer_h = 60;
    const Chip = struct { project: usize, name: m.Str, x: f32, row: usize, width: f32 };

    chips: []const Chip,
    chip_rows: usize,
    list_h: f32,
    quick_h: f32,
    height: f32,

    // Measure once per frame so wrapping, scrolling and the modal use the
    // same available width. Keep whole rows in each viewport at rest.
    fn measure(f: *m.Frame, width: f32, limit: f32) !WorkspaceLayout {
        var chips: std.ArrayList(Chip) = .empty;
        const inner = @max(1, width - 2 * pad);
        var rows: usize = 0;
        var x: f32 = 0;
        for (f.s.data.projects, 0..) |pr, i| {
            if (pr.isWorkspace() or pr.Archived or pr.Path.len == 0) continue;
            const name = folderName(pr.Name, pr.Path);
            const w_chip = @min(inner, try l.buttonWidth(f.c, name, .plus) + 2);
            if (rows == 0 or x + w_chip > inner) {
                x = 0;
                rows += 1;
            }
            try chips.append(f.c.temp(), .{ .project = i, .name = name, .x = x, .row = rows - 1, .width = w_chip });
            x += w_chip + 8;
        }
        const folders = @max(1, l.num(f.s.ws_folders.items.len));
        const heading: f32 = if (rows == 0) 0 else quick_header;
        const fixed = list_top + list_inset + heading + footer_h;
        const available = @max(0, limit - fixed);
        const max_quick = @max(1, @floor((available - @min(folders, 3) * row_h) / chip_step));
        const quick_h = @min(l.num(rows), 3, max_quick) * chip_step;
        const max_folders = @max(1, @floor((available - quick_h) / row_h));
        const bound_h = @min(folders, 6, max_folders) * row_h;
        return .{
            .chips = chips.items,
            .chip_rows = rows,
            .list_h = list_inset + bound_h,
            .quick_h = quick_h,
            .height = fixed + bound_h + quick_h,
        };
    }
};

fn workspaceHint(c: *w.UiContext, anchor: w.Rect, label: m.Str) !void {
    const elapsed = c.now - c.hover_since;
    if (elapsed < 0.45) return c.scheduleWake(0.45 - elapsed);
    const width = @min(520, @max(1, c.viewport.w - 48));
    if (try textWidth(c, label, 12, .regular) <= width) return w.tooltip(c, anchor, label);

    // A path can be one uninterrupted string wider than the whole window.
    var lines = try c.text.layoutLinesReadOnly(c.temp(), label, .{ .px = 12 * c.scale }, width * c.scale, .character, false);
    defer lines.deinit();
    const tip = w.placePopover(c.viewport, anchor, width + 20, lines.get().metrics.height / c.scale + 16);
    try c.pushOverlay(null, false);
    defer c.popOverlay();
    c.layer.topmost = true;
    c.layer.interactive = false;
    try w.glassCard(c, tip, .{ .radius = 8 });
    try c.scene.pushClip(c.pixels(tip), 0);
    defer c.scene.popClip() catch unreachable;
    try lines.get().emitGlyphs(c.scene, (tip.x + 10) * c.scale, (tip.y + 8) * c.scale, c.palette.text);
}

fn workspaceFolders(f: *m.Frame, card: w.Rect, has_projects: bool) !void {
    const c = f.c;
    const s = f.s;
    const pal = c.palette;
    const folders = s.ws_folders.items;
    const step = WorkspaceLayout.row_h;
    try l.glassCardRadius(c, card, 12);
    const view = card.inset(.{ .top = WorkspaceLayout.list_inset, .left = 4, .right = 4 });
    const scroll = &s.ws_scroll;
    scroll.height = l.num(@max(1, folders.len)) * step;
    if (s.ws_reveal) |idx| {
        const top = l.num(idx) * step;
        scroll.offset = std.math.clamp(scroll.offset, @max(0, top + step - view.h), top);
        s.ws_reveal = null;
    }
    scroll.offset = @min(scroll.offset, @max(0, scroll.height - view.h));
    var pane = try l.Pane.begin(f, view, view.w, m.id("picker.ws.list"), scroll);
    defer pane.restore();
    var remove: ?usize = null;
    if (folders.len == 0) {
        const row = pane.spacedRow(step - 8, 0);
        const hint = if (has_projects)
            s.local("Add a folder or choose a project below", "添加文件夹，或从下方选择已有项目")
        else
            s.local("Add a folder to get started", "添加文件夹以开始创建工作空间");
        try c.label(row, hint, 12.5, pal.text_muted, true);
    }
    for (folders, 0..) |fl, i| {
        // Pane.finish adds the last 8 DIP of breathing room.
        const row = pane.spacedRow(step - 8, if (i + 1 < folders.len) 8 else 0);
        if (row.intersect(view).isEmpty()) continue;
        const alias = folderName(fl.alias, fl.path);
        const text = row.inset(.{ .left = 40, .right = 38 });
        const key = w.childId(m.id("picker.ws.folder"), i);
        try c.region(key, row, false, .default);
        const hovered = c.hovered == key or c.hovered == w.childId(m.id("picker.ws.rm"), i);
        _ = try l.hoverGlassTween(c, key, row.inset(.symmetric(-4, -2)), 8, hovered);
        const badge = rect(row.x, row.y + 5, 30, 30);
        try c.box(badge, 8, pal.accent_surface);
        try c.icon(.folder, l.centered(badge, 16, 16), pal.accent);
        try c.labelStyled(rect(text.x, row.y + 1, text.w, 19), alias, .{ .px = 13, .weight = .medium, .color = pal.text, .ellipsis = true });
        try c.labelStyled(rect(text.x, row.y + 21, text.w, 17), fl.path, .{ .px = 11.5, .color = pal.text_muted, .ellipsis = true });
        if (c.hovered == key) {
            const long_name = try textWidth(c, alias, 13, .medium) > text.w;
            if (long_name or try textWidth(c, fl.path, 11.5, .regular) > text.w)
                try workspaceHint(c, text, if (long_name) try f.fmt("{s} · {s}", .{ alias, fl.path }) else fl.path);
        }
        const rm = rect(row.right() - 30, row.y + 6, 28, 28);
        if ((try w.iconButton(c, w.childId(m.id("picker.ws.rm"), i), rm, .x, .{ .tooltip = s.local("Remove from workspace", "从工作空间移除") })).clicked) remove = i;
    }
    try pane.finish();
    if (remove) |idx| {
        s.removeWorkspaceFolder(idx);
        c.requestFrame();
    }
}

fn workspaceQuickAdd(f: *m.Frame, list: w.Rect, layout: WorkspaceLayout) !void {
    const c = f.c;
    const s = f.s;
    const heading = rect(list.x, list.bottom() + 12, list.w, 18);
    try c.labelWeight(heading, s.local("Add from existing projects", "从已有项目添加"), 12.5, .medium, c.palette.text_muted, false);
    const view = rect(list.x - 8, list.bottom() + WorkspaceLayout.quick_header, list.w + 16, layout.quick_h);
    const scroll = &s.ws_quick_scroll;
    scroll.height = l.num(layout.chip_rows) * WorkspaceLayout.chip_step;
    scroll.offset = @min(scroll.offset, @max(0, scroll.height - view.h));
    var pane = try l.Pane.begin(f, view, view.w, m.id("picker.ws.projects"), scroll);
    defer pane.restore();
    var row: w.Rect = undefined;
    for (layout.chips) |chip| {
        if (chip.x == 0) row = pane.spacedRow(WorkspaceLayout.chip_step - 8, if (chip.row + 1 == layout.chip_rows) 0 else 8);
        const area = rect(row.x + chip.x, row.y + 4, chip.width, 28);
        if (area.intersect(view).isEmpty()) continue;
        const pr = s.data.projects[chip.project];
        const bound = s.workspaceFolderIndex(pr.Path);
        const hit = try w.button(c, w.childId(m.id("picker.ws.quick"), chip.project), area, .{
            .label = chip.name,
            .leading = if (bound != null) .check else .plus,
            .variant = if (bound != null) .accent_pill else .secondary,
        });
        if (hit.hovered) try workspaceHint(c, area, if (chip.width == list.w) try f.fmt("{s} · {s}", .{ chip.name, pr.Path }) else pr.Path);
        if (hit.clicked) {
            if (bound) |idx| s.removeWorkspaceFolder(idx) else try s.addWorkspaceFolder(chip.name, pr.Path);
            c.requestFrame();
        }
    }
    try pane.finish();
}

fn pickerWorkspaceView(f: *m.Frame, r: w.Rect, layout: WorkspaceLayout) !void {
    const c = f.c;
    const s = f.s;
    const pal = c.palette;
    const editing = s.ws_edit_id != null;
    const pad = WorkspaceLayout.pad;
    const inner = r.inset(.symmetric(pad, 0));

    if (!editing and try paintBackButton(c, m.id("picker.ws.back"), rect(r.x + 12, r.y + 11, 30, 30))) {
        s.picker_tab = 0;
        c.requestFrame();
        return;
    }
    const title_x = if (editing) inner.x else r.x + 52;
    const title = if (editing) s.local("Manage workspace", "管理工作空间") else s.local("New workspace", "新建工作空间");
    try c.labelWeight(rect(title_x, r.y + 11, r.right() - title_x - 48, 30), title, 15, w.numericWeight(640), pal.text, false);
    if ((try w.iconButton(c, m.id("picker.ws.close"), rect(r.right() - 42, r.y + 11, 30, 30), .x, .{ .tooltip = s.local("Close", "关闭") })).clicked) {
        s.picker.open = false;
        try f.emit(.close_project_picker);
        return;
    }

    const name_id = m.id("picker.ws.name");
    const name_ed = try s.editor(name_id, "", false);
    try c.labelWeight(rect(inner.x, r.y + 56, inner.w, 18), s.local("Workspace name", "工作空间名称"), 12.5, .medium, pal.text_muted, false);
    const name_res = try paintHeaderInput(c, name_id, rect(inner.x, r.y + 80, inner.w, 32), name_ed, s.local("e.g. Full-stack app or microservices", "例如：全栈项目、微服务集合"), .layers, false);

    const list = rect(inner.x, r.y + WorkspaceLayout.list_top, inner.w, layout.list_h);
    const add = s.local("Add folder", "添加文件夹");
    const add_w = try l.buttonWidth(c, add, .folder_plus);
    const add_r = rect(inner.right() - add_w, list.y - 36, add_w, 28);
    const count = try f.fmt("{s} ({d})", .{ s.local("Bound folders", "已绑定目录"), s.ws_folders.items.len });
    try c.labelStyled(rect(inner.x, add_r.y, inner.w - add_w - 8, add_r.h), count, .{ .px = 12.5, .weight = .medium, .color = pal.text_muted, .tnum = true });
    const browse = try l.glassButton(c, m.id("picker.ws.add_folder"), add_r, add, .folder_plus, true);
    try workspaceFolders(f, list, layout.chips.len > 0);
    if (layout.chips.len > 0) try workspaceQuickAdd(f, list, layout);

    const footer = rect(inner.x, r.bottom() - WorkspaceLayout.footer_h, inner.w, WorkspaceLayout.footer_h);
    const can_save = std.mem.trim(u8, name_ed.text(), " \t\r\n").len > 0 and s.ws_folders.items.len > 0;
    const save_lbl = if (editing) s.local("Save workspace", "保存工作空间") else s.local("Create workspace", "创建工作空间");
    const cancel_lbl = s.local("Cancel", "取消");
    const save_w = try l.buttonWidth(c, save_lbl, null) + 6;
    const cancel_w = @max(66, try l.buttonWidth(c, cancel_lbl, null));
    const save_r = rect(footer.right() - save_w, footer.y + 12, save_w, 32);
    const cancel_r = rect(save_r.x - 8 - cancel_w, save_r.y, cancel_w, 32);
    if (try l.glassButton(c, m.id("picker.ws.cancel"), cancel_r, cancel_lbl, null, true)) {
        s.picker.open = false;
        try f.emit(.close_project_picker);
        return;
    }
    const save = try l.accentButton(c, m.id("picker.ws.save"), save_r, save_lbl, null, can_save);
    if (browse) {
        const folders = s.ws_folders.items;
        const parent = if (folders.len > 0) std.fs.path.dirname(folders[folders.len - 1].path) else null;
        const start = if (parent) |dir| try formatBrowsedDirPath(c.temp(), dir) else "";
        return openFolderPicker(f, m.workspace_folder_tab, start);
    }
    if ((name_res.submitted or save) and can_save) {
        const ws_name = try c.temp().dupe(u8, std.mem.trim(u8, name_ed.text(), " \t\r\n"));
        const out_folders = try c.temp().alloc(m.protocol.WorkspaceFolder, s.ws_folders.items.len);
        for (s.ws_folders.items, out_folders) |fl, *dst| {
            dst.* = .{
                .Alias = try c.temp().dupe(u8, fl.alias),
                .Path = try c.temp().dupe(u8, fl.path),
            };
        }
        if (s.ws_edit_id) |eid| {
            try f.emit(.{ .workspace_update = .{ .project_id = try c.temp().dupe(u8, eid), .name = ws_name, .folders = out_folders } });
        } else {
            try f.emit(.{ .workspace_create = .{ .name = ws_name, .folders = out_folders } });
        }
        s.picker.open = false;
        s.clearWorkspaceDraft();
    }
}

fn body(comptime kind: Kind, c: *w.UiContext, r: w.Rect) !void {
    const overlay: *Overlay = @ptrCast(@alignCast(c.user_data.?));
    const f = &overlay.frame;
    const s = f.s;
    const pal = c.palette;
    const picker = kind == .picker;
    const state = if (picker) &s.picker else &s.palette;
    const search_id = m.id(if (picker) "picker.search" else "palette.search");

    if (picker and s.picker_focus_page != s.picker_tab) {
        const returning = s.picker_focus_page == m.workspace_folder_tab;
        s.picker_focus_page = s.picker_tab;
        c.layer.initial_focus = switch (s.picker_tab) {
            1, m.workspace_folder_tab => m.id("picker.import.path"),
            2 => m.id("picker.create.name"),
            3 => m.id("picker.clone.url"),
            4 => m.id("picker.github.repo"),
            m.workspace_tab => if (returning) m.id("picker.ws.add_folder") else m.id("picker.ws.name"),
            else => search_id,
        };
    }

    if (picker and s.picker_tab != 0) {
        const slide = try l.PageSlide.begin(c, m.id("picker.slide"), s.picker_tab, 16, 0.22);
        defer slide.finish(c);
        switch (s.picker_tab) {
            1, m.workspace_folder_tab => try pickerLocalView(f, r),
            2 => try pickerCreateOrCloneView(f, r, true, false),
            3 => try pickerCreateOrCloneView(f, r, false, false),
            m.workspace_tab => try pickerWorkspaceView(f, r, overlay.workspace.?),
            else => try pickerCreateOrCloneView(f, r, false, true),
        }
        return;
    }

    const header = rect(r.x, r.y, r.w, if (picker) 52 else 48);
    const footer = rect(r.x, r.bottom() - (if (picker) @as(f32, 42) else 36), r.w, if (picker) 42 else 36);
    const area = rect(r.x + 10, header.bottom(), r.w - 20, footer.y - header.bottom());

    const query = try s.editor(search_id, "", false);
    if (c.layer.trap != null and c.layer.trap != c.layout.focus_trap) c.layer.initial_focus = search_id;
    const was_query_empty = query.text().len == 0;

    var input: w.EditorResult = .{};
    if (picker) {
        if (try paintBackButton(c, m.id("picker.back"), rect(header.x + 12, header.y + 11, 30, 30))) {
            state.open = false;
            return;
        }
        input = try paintHeaderInput(c, search_id, rect(header.x + 50, header.y + 10, @max(100, header.w - 62), 32), query, s.local("Search…", "搜索…"), .search, false);
    } else {
        try c.box(rect(r.x, header.bottom() - 1, r.w, 1 / c.scale), 0, pal.border_subtle);
        const kbd = rect(header.right() - 46, header.y + (header.h - 22) / 2, 32, 22);
        try w.keycap(c, kbd, "Esc");
        if ((try c.control(w.childId(search_id, 1), kbd, true)).clicked) {
            state.open = false;
            return;
        }
        try c.icon(.search, rect(header.x + 14, header.y + (header.h - 15) / 2, 15, 15), pal.icon_muted);
        input = try w.textInput(c, search_id, header.inset(.{ .left = 31, .right = 52 }), query, .{
            .placeholder = s.local("Jump to session or run a command…", "跳转会话或执行命令…"),
            .borderless = true,
            .font = .{ .px = 14 },
        });
    }

    if (input.changed) {
        c.requestFrame();
        state.selected = 0;
        state.first = 0;
        s.palette_scroll.offset = 0;
    }

    const trimmed = std.mem.trim(u8, query.text(), " \t");
    var rows: std.ArrayList(Entry) = .empty;
    const items = if (picker) try sources(f, trimmed) else &.{};
    if (!picker) try commands(f, &rows, trimmed);
    const count = if (picker) items.len else rows.items.len;
    state.selected = @min(state.selected, count -| 1);

    var execute = false;
    var keyboard = false;
    for (c.events.items) |e| {
        if (c.layer.trap != c.layout.focus_trap or e.input != .key) continue;
        switch (e.input.key.code) {
            .up => if (count > 0) {
                state.selected = if (picker) state.selected -| 1 else (state.selected + count - 1) % count;
                keyboard = true;
                c.requestFrame();
            },
            .down => if (count > 0) {
                state.selected = if (picker) @min(state.selected + 1, count - 1) else (state.selected + 1) % count;
                keyboard = true;
                c.requestFrame();
            },
            .enter => if (count > 0) {
                execute = true;
            },
            .backspace => if (picker and was_query_empty and query.text().len == 0) {
                state.open = false;
                return;
            },
            else => {},
        }
    }

    // Footer with Go-parity keycap hints
    try c.box(rect(r.x, footer.y, r.w, 1 / c.scale), 0, pal.border_subtle);
    {
        const fcy = footer.y + footer.h / 2;
        var hx = footer.x + 12;
        hx = try paintKeyHintPair(c, hx, fcy, &.{ "↑", "↓" }, s.local("Move", "移动"));
        hx = try paintKeyHintPair(c, hx, fcy, &.{"Enter"}, s.local("Select", "选择"));
        _ = try paintKeyHintPair(c, hx, fcy, &.{"Esc"}, s.local("Close", "关闭"));
    }

    if (count == 0) {
        try c.label(area.inset(.symmetric(10, 12)), if (picker) s.local("No matching sources", "没有匹配的来源") else s.local("No matches", "没有匹配结果"), 13, pal.text_muted, !picker);
        if (picker) return;
    }

    if (picker) {
        const slide = try l.PageSlide.begin(c, m.id("picker.slide"), 0, 16, 0.22);
        defer slide.finish(c);
        try c.labelWeight(rect(area.x + 8, area.y + 4, area.w - 16, 26), s.local("Sources", "来源"), 12, .medium, pal.text_subtle, false);
        const src_first = c.scene.items.items.len;
        var src_hl_rel: ?w.Rect = null;
        for (items, 0..) |item, i| {
            const row = rect(area.x, area.y + 32 + l.num(i) * 54, area.w, 52);
            const hit = try c.control(w.childId(m.id("picker.tabs"), item.page), row, true);
            const is_sel = i == state.selected;
            // ONLY keyboard selection owns the sliding glass highlight (matches Go pickerOptionList).
            if (is_sel) {
                src_hl_rel = rect(0, 32 + l.num(i) * 54, area.w, 52);
            } else if (hit.pressed) {
                try paintRowHoverWash(c, row, 8, true);
            }
            const icon_ink = if (is_sel) pal.accent else if (hit.hovered) pal.text else pal.icon_muted;
            const tile = rect(row.x + 10, row.y + 11, 30, 30);
            try c.border(tile, 8, l.glassTint(pal, 0.64, 0.48), pal.border_subtle, 1 / c.scale);
            if (item.page == 4) {
                try c.brandSlug("github", l.centered(tile, 15, 15), icon_ink);
            } else {
                try c.icon(item.icon, l.centered(tile, 15, 15), icon_ink);
            }
            try c.labelWeight(rect(tile.right() + 10, row.y + 6, row.w - 82, 20), item.title, 13.5, w.numericWeight(580), pal.text, false);
            try c.label(rect(tile.right() + 10, row.y + 27, row.w - 82, 18), item.detail, 12, pal.text_muted, false);
            try c.icon(.chevron_right, rect(row.right() - 23, row.y + 19.5, 13, 13), icon_ink);
            if (hit.clicked or (execute and is_sel)) {
                try activateSource(f, item);
                break;
            }
        }
        const src_hl = try c.slidingHighlight(m.id("picker.sources.hl"), src_hl_rel, keyboard or c.focus_visible);
        if (src_hl.alpha > 0.01 and !src_hl.r.isEmpty()) {
            const before_hl = c.scene.items.items.len;
            const hl_r = rect(area.x + src_hl.r.x, area.y + src_hl.r.y, src_hl.r.w, src_hl.r.h);
            try paintGlassRowHighlight(c, hl_r, 8, src_hl.alpha);
            const slice = c.scene.items.items[src_first..];
            std.mem.rotate(@TypeOf(slice[0]), slice, before_hl - src_first);
        }
        return;
    }

    // Command Palette results
    if (keyboard) {
        const bottom = resultHeight(rows.items[0 .. state.selected + 1]);
        s.palette_scroll.offset = @max(0, @min(bottom - 34, @max(s.palette_scroll.offset, bottom - area.h)));
    }
    var pane = try l.Pane.begin(f, area, area.w, m.id("palette.results"), &s.palette_scroll);
    defer pane.restore();
    const filter = m.id(trimmed);
    const changed = s.palette_filter != 0 and s.palette_filter != filter;
    s.palette_filter = filter;
    if (changed) {
        s.palette_filtered_at = c.now;
        s.palette_exit_count = 0;
        for (s.palette_rows[0..s.palette_row_count]) |old| {
            for (rows.items) |entry| {
                if (entry.key == old.key) break;
            } else {
                s.palette_exits[s.palette_exit_count] = old;
                s.palette_exit_count += 1;
            }
        }
    }
    const age = c.now - s.palette_filtered_at;
    if (s.palette_exit_count > 0 and age < 0.11 and !c.paused() and !c.instant_transition and !c.scheduler.reduce_motion) {
        var all: std.ArrayList(Entry) = .empty;
        try commands(f, &all, "");
        const u: f32 = @floatCast(std.math.clamp(age / 0.11, 0, 1));
        const eased = 1 - (1 - u) * (1 - u) * (1 - u);
        for (s.palette_exits[0..s.palette_exit_count]) |old| {
            for (all.items) |entry| if (entry.key == old.key) {
                const r0 = rect(pane.body.x, area.y + old.y, pane.body.w, 34);
                const first = c.scene.items.items.len;
                const clips = c.scene.clips.items.len;
                try commandRow(c, entry, r0, false, false);
                c.scene.applyPoseAndOpacity(first, clips, 0, -4 * eased * c.scale, 1, 1, 0, 0, 1 - eased);
                break;
            };
        }
        c.animate();
    } else s.palette_exit_count = 0;

    const previous = s.palette_rows;
    const prior_count = s.palette_row_count;
    s.palette_row_count = 0;
    const rows_first = c.scene.items.items.len;
    var pal_hl_rel: ?w.Rect = null;
    for (rows.items, 0..) |item, i| {
        if (i == 0 or std.meta.activeTag(item.action.palette_execute) != std.meta.activeTag(rows.items[i - 1].action.palette_execute)) {
            const group = pane.spacedRow(23, 0);
            if (!group.intersect(area).isEmpty()) try c.labelWeight(group.inset(.symmetric(8, 0)), groupName(s, item), 10.5, .medium, pal.text_subtle, false);
        }
        var row = pane.spacedRow(34, 0);
        if (row.intersect(area).isEmpty()) continue;
        const mem = try c.memory(w.childId(item.key, m.id("palette.row.motion")));
        if (changed) {
            const prior = for (previous[0..prior_count]) |old| {
                if (old.key == item.key) break area.y + old.y - row.y;
            } else @as(f32, 6);
            mem.tween = .init(prior, 0, 0.18, .disclosureOpen);
        }
        if (mem.tween) |*tw| {
            const row_dt: f64 = if (changed) @min(c.dt, 1.0 / 60.0) else c.dt;
            if (c.scheduler.reduce_motion or c.instant_transition) tw.snap() else if (!c.paused() and tw.step(row_dt)) c.animate();
            row.y += @floatCast(tw.value);
        }
        if (s.palette_row_count < s.palette_rows.len) {
            s.palette_rows[s.palette_row_count] = .{ .key = item.key, .y = row.y - area.y };
            s.palette_row_count += 1;
        }
        const hit = try c.control(item.key, row, true);
        const is_sel = state.selected == i;
        if (is_sel) {
            pal_hl_rel = rect(row.x - area.x, row.y - area.y, row.w, row.h);
        } else if (hit.pressed) {
            try paintRowHoverWash(c, row, 8, true);
        }
        try commandRow(c, item, row, is_sel, hit.hovered);
        if (hit.clicked) {
            state.selected = i;
            execute = true;
        }
    }
    const pal_hl = try c.slidingHighlight(m.id("palette.rows.hl"), pal_hl_rel, keyboard or c.focus_visible);
    if (pal_hl.alpha > 0.01 and !pal_hl.r.isEmpty()) {
        const before_hl = c.scene.items.items.len;
        const hl_r = rect(area.x + pal_hl.r.x, area.y + pal_hl.r.y, pal_hl.r.w, pal_hl.r.h);
        try paintGlassRowHighlight(c, hl_r, 8, pal_hl.alpha);
        const slice = c.scene.items.items[rows_first..];
        std.mem.rotate(@TypeOf(slice[0]), slice, before_hl - rows_first);
    }
    try pane.finish();
    if (execute and state.selected < rows.items.len) {
        try f.emit(rows.items[state.selected].action);
        state.open = false;
    }
}

fn commandRow(c: *w.UiContext, item: Entry, row: w.Rect, selected: bool, hovered: bool) !void {
    const ic_ink = if (selected) c.palette.accent else if (hovered) c.palette.text else c.palette.icon_muted;
    try c.icon(item.icon, rect(row.x + 8, row.y + 9.5, 15, 15), ic_ink);
    try c.labelWeight(row.inset(.{ .left = 32, .right = row.w * 0.25 }), item.label, 13, w.numericWeight(540), c.palette.text, false);
    try c.labelStyled(row.inset(.{ .left = row.w * 0.75, .right = 8 }), item.detail, .{ .px = 11, .align_x = .right, .color = c.palette.text_muted });
}

const PickerTest = struct {
    s: *m.SettingsState,
    created: usize = 0,
    updated: usize = 0,
    imported: usize = 0,

    fn paint(c: *w.UiContext, r: w.Rect) !void {
        const self: *PickerTest = @ptrCast(@alignCast(c.user_data.?));
        for (try paintProjectPicker(c, r, self.s)) |action| switch (action) {
            .workspace_create => |v| {
                try std.testing.expectEqualStrings("Kit", v.name);
                self.created += v.folders.len;
            },
            .workspace_update => |v| {
                try std.testing.expectEqualStrings("existing", v.project_id);
                self.updated += v.folders.len;
            },
            .project_import_path => self.imported += 1,
            else => return error.UnexpectedPickerAction,
        };
    }

    fn bounds(t: *ui.tester.Tester, key: u64) !w.Rect {
        for (t.ctx.layout.hitRegions()) |hit| if (hit.id == key) {
            const visible = hit.rect.intersect(hit.clip);
            try std.testing.expect(!visible.isEmpty());
            try std.testing.expectApproxEqAbs(hit.rect.h, visible.h, 0.1);
            return visible;
        };
        return error.MissingPickerControl;
    }

    fn click(t: *ui.tester.Tester, key: u64) !void {
        const r = try bounds(t, key);
        const x = r.x + r.w / 2;
        const y = r.y + r.h / 2;
        try std.testing.expectEqual(key, t.hitIdAt(x, y).?);
        try t.click(x, y);
        try t.advance(16);
        try t.advance(250);
    }
};

test "workspace picker uses local browsing and preserves the draft on submit, back and Escape" {
    const check = std.testing;
    const t = try ui.tester.Tester.init(check.allocator, 740, 560, false);
    defer t.deinit();
    t.ctx.scheduler.reduce_motion = true;
    var s = m.SettingsState.init(check.allocator);
    defer s.deinit();
    var host = PickerTest{ .s = &s };
    t.setView(PickerTest.paint, &host);
    var tmp = check.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(check.io, ".", check.allocator);
    defer check.allocator.free(path);
    s.data.projects = &.{.{ .Name = "Kit", .Path = path }};
    try s.showWorkspaceModal(null);
    try t.frame();
    try check.expectEqual(m.id("picker.ws.name"), t.ctx.layout.focused.?);
    try t.textInput("Kit");
    try t.advance(16);
    try PickerTest.click(t, m.id("picker.ws.add_folder"));
    try check.expectEqual(m.workspace_folder_tab, s.picker_tab);
    try check.expectEqual(m.id("picker.import.path"), t.ctx.layout.focused.?);
    const ed = try s.editor(m.id("picker.import.path"), "", false);
    try ed.setText(path);
    try t.advance(16);
    try PickerTest.click(t, m.id("picker.import.submit"));
    try check.expect(s.picker.open and s.picker_tab == m.workspace_tab);
    try check.expectEqual(1, s.ws_folders.items.len);
    try check.expectEqualStrings(path, s.ws_folders.items[0].path);
    try check.expectEqual(m.id("picker.ws.add_folder"), t.ctx.layout.focused.?);
    try PickerTest.click(t, m.id("picker.ws.add_folder"));
    try PickerTest.click(t, m.id("picker.back"));
    try PickerTest.click(t, m.id("picker.ws.add_folder"));
    try t.keyDown(.escape, .{});
    try t.advance(16);
    try t.advance(250);
    try check.expect(s.picker.open and s.picker_tab == m.workspace_tab);
    try check.expectEqualStrings("Kit", (try s.editor(m.id("picker.ws.name"), "", false)).text());
    try check.expectEqual(0, host.imported);
    try PickerTest.click(t, m.id("picker.ws.save"));
    try check.expectEqual(1, host.created);

    try s.showWorkspaceModal(.{ .ID = "existing", .Kind = "workspace", .Name = "Original", .Folders = &.{.{ .Alias = "Original", .Path = path }} });
    try t.advance(250);
    try PickerTest.click(t, m.id("picker.ws.add_folder"));
    try ed.setText(path);
    try t.keyDown(.enter, .{});
    try t.advance(16);
    try t.advance(250);
    try check.expectEqual(1, s.ws_folders.items.len);
    try check.expectEqualStrings("Original", s.ws_folders.items[0].alias);
    try PickerTest.click(t, m.id("picker.ws.save"));
    try check.expectEqual(1, host.updated);
    try check.expectEqual(0, host.imported);

    try s.showProjectPicker();
    s.picker_tab = 1;
    try ed.setText(path);
    try t.advance(250);
    try PickerTest.click(t, m.id("picker.import.submit"));
    try check.expectEqual(1, host.imported);
    try check.expect(!s.picker.open);
}

test "workspace layout fits whole rows and keeps wrapped project buttons reachable at minimum size" {
    const check = std.testing;
    const t = try ui.tester.Tester.init(check.allocator, 740, 560, false);
    defer t.deinit();
    t.ctx.scheduler.reduce_motion = true;
    var s = m.SettingsState.init(check.allocator);
    defer s.deinit();
    var host = PickerTest{ .s = &s };
    t.setView(PickerTest.paint, &host);
    var projects: [14]m.protocol.Project = undefined;
    for (&projects, 0..) |*pr, i| {
        pr.* = .{ .Name = "Long project name 组件库", .Path = if (i == projects.len - 1) "/last" else "/project" };
    }
    projects[0].Archived = true;
    projects[1].Kind = "workspace";
    projects[2].Path = "";
    s.data.projects = &projects;
    try s.showWorkspaceModal(null);
    try s.addWorkspaceFolder("zui", "/code/zui");
    try s.addWorkspaceFolder("zui-kit", "/code/zui-kit");
    try t.frame();
    const view = try PickerTest.bounds(t, m.id("picker.ws.list"));
    try check.expectEqual(s.ws_scroll.height, view.h);
    _ = try PickerTest.bounds(t, w.childId(m.id("picker.ws.rm"), 1));
    const quick = try PickerTest.bounds(t, m.id("picker.ws.projects"));
    try check.expect(s.ws_quick_scroll.height > quick.h);
    try check.expect(quick.bottom() <= (try PickerTest.bounds(t, m.id("picker.ws.cancel"))).y);
    for (0..3) |i| try check.expectError(error.MissingPickerControl, PickerTest.bounds(t, w.childId(m.id("picker.ws.quick"), i)));
    const first = try PickerTest.bounds(t, w.childId(m.id("picker.ws.quick"), 3));
    try check.expect(first.w >= try textWidth(t.ctx, projects[3].Name, 12, w.numericWeight(560)) + 41);
    try t.trackpad(first.x + 4, first.y + 4, 1000);
    try t.advance(16);
    try PickerTest.click(t, w.childId(m.id("picker.ws.quick"), projects.len - 1));
    try check.expectEqualStrings("/last", s.ws_folders.items[2].path);
    try PickerTest.click(t, w.childId(m.id("picker.ws.rm"), 2));
    try check.expectEqual(2, s.ws_folders.items.len);
    try check.expectEqual(0, s.ws_scroll.offset);
    for (0..8) |i| {
        var buf: [32]u8 = undefined;
        try s.addWorkspaceFolder("", try std.fmt.bufPrint(&buf, "/code/folder-{d}", .{i}));
    }
    try t.advance(16);
    try check.expect(s.ws_scroll.offset > 0);
    try PickerTest.click(t, w.childId(m.id("picker.ws.rm"), 9));
    _ = try PickerTest.bounds(t, w.childId(m.id("picker.ws.rm"), 8));
    try check.expectEqual(s.ws_scroll.height - (try PickerTest.bounds(t, m.id("picker.ws.list"))).h, s.ws_scroll.offset);
}
