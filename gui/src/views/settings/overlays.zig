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
    const sw = try monoWidth(c, shortcut, 10.5, w.numericWeight(540)) + 10;
    const badge_r = rect(r.right() - 7 - sw, r.y + (r.h - 20) / 2, sw, 20);
    const label_r = rect(r.x + 11, r.y, @max(0, badge_r.x - r.x - 15), r.h);

    if (!enabled) {
        const off_bg = if (pal.dark) ui.theme.rgba(255, 255, 255, 0.08) else ui.theme.rgba(35, 41, 53, 0.08);
        try c.border(r, 8, off_bg, @splat(0), 1 / c.scale);
        try c.labelWeight(label_r, label, 12.5, w.numericWeight(580), pal.text_subtle, false);
        try c.border(badge_r, 5, l.glassTint(pal, 0.36, 0.26), pal.border_subtle, 1 / c.scale);
        try c.labelStyled(badge_r, shortcut, .{ .px = 10.5, .mono = true, .weight = w.numericWeight(540), .align_x = .center, .color = pal.text_subtle });
        return false;
    }

    const q = c.pixels(r);
    var sh = q;
    sh[1] += 3 * c.scale;
    try c.scene.shadow(sh, 8 * c.scale, alpha(pal.accent_fill, 0.34), 6 * c.scale, q, false);
    var c0 = pal.send_grad[0];
    var c1 = pal.send_grad[1];
    if (hit.pressed) {
        c0 = ui.theme.mix(c0, ui.theme.hex(0x000000), 0.14);
        c1 = ui.theme.mix(c1, ui.theme.hex(0x000000), 0.14);
    } else if (hit.hovered) {
        c0 = ui.theme.mix(c0, white, 0.08);
        c1 = ui.theme.mix(c1, white, 0.08);
    }
    try c.scene.gradient(q, 8 * c.scale, false, .{ q[0], q[1], q[0] + q[2], q[1] + q[3] }, &.{
        .{ .at = 0, .color = c0 },
        .{ .at = 1, .color = c1 },
    });
    if (pal.glass_level > 0.005) {
        try ui.glass.paintGlassOpticalSheen(c, r, 8, alpha(white, 0.12), alpha(white, 0.34));
    }
    if (hit.focused and c.focus_visible) {
        try c.border(r, 8, @splat(0), pal.focus, 1.5);
    }
    try c.labelWeight(label_r, label, 12.5, w.numericWeight(580), white, false);
    try c.border(badge_r, 5, alpha(white, 0.16), alpha(white, 0.30), 1 / c.scale);
    try c.labelStyled(badge_r, shortcut, .{ .px = 10.5, .mono = true, .weight = w.numericWeight(540), .align_x = .center, .color = white });
    return hit.clicked;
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
        if (thread.Archived) continue;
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
    if (builtin.os.tag != .windows) return &.{ "/" };
    const mask = kernel32.GetLogicalDrives();
    if (mask == 0) return &.{ "C:/" };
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
    if (list.items.len == 0) return &.{ "C:/" };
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

fn dialogScrimColor(pal: ui.theme.Palette) w.Color {
    const level = std.math.clamp(pal.glass_level, 0, 1);
    var a: f32 = if (pal.dark) 0.54 else 0.16;
    if (pal.preset == .nebula) a = if (pal.dark) 0.62 else 0.28;
    if (level > 0.60) {
        const t = (level - 0.60) / 0.40;
        a *= 1.0 - 0.25 * t;
    }
    return if (pal.preset == .nebula)
        (if (pal.dark) ui.theme.rgba(6, 4, 18, a) else ui.theme.rgba(28, 24, 56, a))
    else
        ui.theme.rgba(0, 0, 0, a);
}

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
    var f = m.Frame{ .s = s, .c = c };
    const old = c.user_data;
    c.user_data = &f;
    defer c.user_data = old;
    const top: f32 = if (kind == .palette) 110 else 84;
    const width = @min(@max(0, view.w - 40), if (kind == .palette) @as(f32, 600) else 560);
    const q = try s.editor(m.id(if (kind == .picker) "picker.search" else "palette.search"), "", false);
    var content_height: f32 = 0;
    if (kind == .palette) {
        var rows: std.ArrayList(Entry) = .empty;
        try commands(&f, &rows, std.mem.trim(u8, q.text(), " \t"));
        const target = 88 + @min(360, @max(54, resultHeight(rows.items)));
        content_height = try c.tween(m.id("palette.height"), target, 0.18, .easeOutCubic);
    } else switch (s.picker_tab) {
        0 => {
            const srcs = try sources(&f, std.mem.trim(u8, q.text(), " \t"));
            const rows_h: f32 = if (srcs.len == 0) 48 else l.num(srcs.len) * 54 - 2;
            content_height = 52 + 34 + rows_h + 14 + 42;
        },
        1 => {
            const path_ed = try ensureLocalPathEditor(&f);
            const dv = try buildDirView(&f, path_ed.text());
            const list_h: f32 = if (dv.rows.len == 0) 40 else @min(260, l.num(dv.rows.len) * 34);
            content_height = 52 + 32 + list_h + 14 + 42;
        },
        5 => {
            const bound_h: f32 = if (s.ws_folders.items.len == 0) 40 else @min(170, l.num(s.ws_folders.items.len) * 36);
            var repo_count: usize = 0;
            for (s.data.projects) |pr| if (!pr.isWorkspace() and !pr.Archived) {
                repo_count += 1;
            };
            const quick_h: f32 = if (repo_count > 0) 68 else 0;
            content_height = 52 + 54 + 30 + bound_h + quick_h + 24 + 46;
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
    if (result.dismissed and f.actions.items.len == 0) try f.emit(if (kind == .palette) .close_palette else .close_project_picker);
    return f.actions.items;
}

fn paletteBody(c: *w.UiContext, r: w.Rect) anyerror!void {
    try body(.palette, m.Frame.get(c), r);
}

fn pickerBody(c: *w.UiContext, r: w.Rect) anyerror!void {
    try body(.picker, m.Frame.get(c), r);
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
    if (try paintBackButton(c, m.id("picker.back"), rect(header.x + 12, header.y + 11, 30, 30))) {
        s.picker_tab = 0;
        s.picker_dir_index = -1;
        c.requestFrame();
        return;
    }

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
    const add_clicked = try paintSubmitKeyButton(c, m.id("picker.import.submit"), rect(header.right() - 12 - btn_w, header.y + 10, btn_w, 32), add_lbl, add_sc, submit_path.len > 0);
    if (add_clicked and submit_path.len > 0) {
        try f.emit(.{ .project_import_path = .{ .path = submit_path } });
        s.picker.open = false;
        return;
    }

    // Keyboard navigation: Up/Down/Tab/Enter/Ctrl+Enter/Backspace
    var keyboard = false;
    for (c.events.items) |e| {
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
                    if (submit_path.len > 0) {
                        try f.emit(.{ .project_import_path = .{ .path = submit_path } });
                        s.picker.open = false;
                        return;
                    }
                } else if (!k.mods.shift and !k.mods.alt) {
                    if (s.picker_dir_index >= 0 and s.picker_dir_index < @as(isize, @intCast(dv.rows.len))) {
                        try browseDirectory(s, c, path_ed, dv.rows[@intCast(s.picker_dir_index)].full_path);
                        dv = try buildDirView(f, path_ed.text());
                    } else if (dv.exact_valid and submit_path.len > 0) {
                        try f.emit(.{ .project_import_path = .{ .path = submit_path } });
                        s.picker.open = false;
                        return;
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
                s.picker_tab = 0;
                s.picker_dir_index = -1;
                c.requestFrame();
                return;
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

    const list_r = rect(r.x + 10, sec_head.bottom() + 2, r.w - 20, @max(34, footer.y - sec_head.bottom() - 10));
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

    const has_scroll = l.num(dv.rows.len) * 34 > list_r.h;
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
        _ = try paintKeyHintPair(c, hx, fcy, &.{"Esc"}, s.local("Close", "关闭"));
    }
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
            .page = 5,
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

fn activateSource(f: *m.Frame, src: Source) !void {
    const s = f.s;
    const c = f.c;
    s.picker_tab = src.page;
    s.picker.selected = 0;
    if (src.page == 1) {
        s.picker_dir_index = -1;
        s.picker_dir_scroll = .{};
        if (src.jump_path.len > 0) {
            const path_ed = try s.editor(m.id("picker.import.path"), "", false);
            const norm = try toSlashPath(c.temp(), src.jump_path);
            try path_ed.setText(norm);
            path_ed.moveDocEnd(false);
            s.picker_dir_initialized = true;
        } else {
            s.picker_dir_initialized = false;
            const path_ed = try s.editor(m.id("picker.import.path"), "", false);
            try path_ed.setText("");
        }
    } else if (src.page == 5) {
        s.clearWorkspaceDraft();
        try (try s.editor(m.id("picker.ws.name"), "", false)).setText("");
    }
    c.requestFrame();
}

fn pickerWorkspaceView(f: *m.Frame, r: w.Rect) !void {
    const c = f.c;
    const s = f.s;
    const pal = c.palette;
    const editing = s.ws_edit_id != null;

    // Header
    const header = rect(r.x, r.y, r.w, 50);
    if (!editing) {
        const back_r = rect(r.x + 12, r.y + 11, 28, 28);
        if ((try w.iconButton(c, m.id("picker.ws.back"), back_r, .arrow_left, .{ .tooltip = s.local("Back", "返回") })).clicked) {
            s.picker_tab = 0;
            c.requestFrame();
            return;
        }
    }
    const title_x = if (editing) r.x + 18 else r.x + 46;
    try c.labelWeight(
        rect(title_x, r.y + 12, r.w - (title_x - r.x) - 44, 26),
        if (editing) s.local("Manage workspace", "管理工作空间") else s.local("New workspace", "新建工作空间"),
        14.5,
        .semibold,
        pal.text,
        false,
    );
    if ((try w.iconButton(c, m.id("picker.ws.close"), rect(r.right() - 38, r.y + 11, 26, 26), .x, .{})).clicked) {
        s.picker.open = false;
        try f.emit(.close_project_picker);
        return;
    }
    try c.box(rect(r.x, header.bottom() - 1, r.w, 1), 0, pal.border_subtle);

    // Footer
    const footer = rect(r.x, r.bottom() - 46, r.w, 46);
    try c.box(rect(r.x, footer.y, r.w, 1), 0, pal.border_subtle);

    var y = header.bottom() + 12;
    const pad_x: f32 = 18;
    const inner_w = @max(120, r.w - 2 * pad_x);

    // Workspace name input (display name only, editable anytime)
    const name_ed = try s.editor(m.id("picker.ws.name"), "", false);
    try c.labelWeight(rect(r.x + pad_x, y, inner_w, 18), s.local("Workspace name", "工作空间名称"), 12, .medium, pal.text_subtle, false);
    y += 20;
    const name_res = try w.textInput(c, m.id("picker.ws.name"), rect(r.x + pad_x, y, inner_w, 32), name_ed, .{
        .placeholder = s.local("e.g. Full-stack App or Microservices", "例如：全栈项目、微服务集合"),
    });
    y += 42;

    // Bound folders header + "Add folder..." button
    const add_lbl = s.local("Add folder…", "添加文件夹…");
    const add_w = @min(130, (try textWidth(c, add_lbl, 12, .medium)) + 32);
    try c.labelWeight(
        rect(r.x + pad_x, y, inner_w - add_w - 8, 26),
        try f.fmt("{s} ({d})", .{ s.local("Bound folders", "已绑定目录"), s.ws_folders.items.len }),
        12,
        .medium,
        pal.text_subtle,
        false,
    );
    if ((try w.button(c, m.id("picker.ws.add_folder"), rect(r.x + pad_x + inner_w - add_w, y, add_w, 26), .{ .label = add_lbl, .leading = .folder_plus, .variant = .secondary })).clicked) {
        if (try ui.platform.selectPath(c.temp(), c.window, .directory)) |picked| {
            try s.addWorkspaceFolder("", picked);
            c.requestFrame();
        }
    }
    y += 30;

    // Existing single-folder projects quick-toggle strip (if any)
    var has_quick = false;
    for (s.data.projects) |pr| if (!pr.isWorkspace() and !pr.Archived) {
        has_quick = true;
        break;
    };
    const quick_h: f32 = if (has_quick) 64 else 0;
    const list_h = @max(40, footer.y - y - quick_h - 12);
    const list_r = rect(r.x + pad_x, y, inner_w, list_h);
    try c.border(list_r, 10, pal.surface, pal.border_subtle, 1);
    {
        var pane = try l.Pane.begin(f, list_r.inset(.all(4)), list_r.w - 8, m.id("picker.ws.list"), &s.ws_scroll);
        defer pane.restore();
        if (s.ws_folders.items.len == 0) {
            try c.label(pane.spacedRow(32, 0).inset(.symmetric(10, 0)), s.local("No folders added yet — click 'Add folder…' or pick from existing projects below", "尚未添加目录，请点击右上角“添加文件夹…”或从下方已有项目快速勾选"), 12, pal.text_muted, false);
        } else {
            var remove_idx: ?usize = null;
            for (s.ws_folders.items, 0..) |fl, i| {
                const rr = pane.spacedRow(34, 2);
                if (rr.intersect(pane.view).isEmpty()) continue;
                try c.icon(.folder, rect(rr.x + 8, rr.y + 9.5, 15, 15), pal.accent);
                const alias = if (fl.alias.len > 0) fl.alias else std.fs.path.basename(std.mem.trimEnd(u8, fl.path, "/\\"));
                const aw = @min(130, (try textWidth(c, alias, 12.5, .medium)) + 8);
                try c.labelWeight(rect(rr.x + 28, rr.y, aw, rr.h), alias, 12.5, .medium, pal.text, false);
                try c.label(rect(rr.x + 32 + aw, rr.y, @max(40, rr.w - 64 - aw), rr.h), fl.path, 11.5, pal.text_subtle, false);
                if ((try w.iconButton(c, w.childId(m.id("picker.ws.rm"), i), rect(rr.right() - 26, rr.y + 5, 24, 24), .x, .{})).clicked) {
                    remove_idx = i;
                }
            }
            if (remove_idx) |idx| {
                s.removeWorkspaceFolder(idx);
                c.requestFrame();
            }
        }
        try pane.finish();
    }
    y = list_r.bottom() + 8;

    // Quick-add chips from existing single-folder projects
    if (has_quick) {
        try c.labelWeight(rect(r.x + pad_x, y, inner_w, 18), s.local("Quick-add from existing projects", "从已有项目快速勾选"), 11.5, .medium, pal.text_subtle, false);
        y += 22;
        var cx = r.x + pad_x;
        for (s.data.projects, 0..) |pr, idx| {
            if (pr.isWorkspace() or pr.Archived or pr.Path.len == 0) continue;
            const pname = if (pr.Name.len > 0) pr.Name else std.fs.path.basename(std.mem.trimEnd(u8, pr.Path, "/\\"));
            const pw = @min(150, (try textWidth(c, pname, 11.5, .medium)) + 26);
            if (cx + pw > r.x + pad_x + inner_w) break;
            var bound_idx: ?usize = null;
            for (s.ws_folders.items, 0..) |fl, fi| {
                if (std.ascii.eqlIgnoreCase(fl.path, pr.Path)) {
                    bound_idx = fi;
                    break;
                }
            }
            const chip_r = rect(cx, y, pw, 26);
            const hit = try c.control(w.childId(m.id("picker.ws.quick"), idx), chip_r, true);
            const selected = bound_idx != null;
            const bg = if (selected) pal.accent_surface else if (hit.hovered) pal.surface_hover else pal.surface_raised;
            const bd = if (selected) pal.accent else pal.border_subtle;
            try c.border(chip_r, 8, bg, bd, 1);
            try c.icon(if (selected) .check else .plus, rect(chip_r.x + 7, chip_r.y + 6.5, 13, 13), if (selected) pal.accent else pal.icon_muted);
            try c.labelWeight(rect(chip_r.x + 23, chip_r.y, chip_r.w - 28, chip_r.h), pname, 11.5, .medium, if (selected) pal.accent else pal.text, false);
            if (hit.clicked) {
                if (bound_idx) |fi| s.removeWorkspaceFolder(fi) else try s.addWorkspaceFolder(pname, pr.Path);
                c.requestFrame();
            }
            cx += pw + 6;
        }
    }

    // Footer buttons
    const can_save = std.mem.trim(u8, name_ed.text(), " \t\r\n").len > 0 and s.ws_folders.items.len > 0;
    const save_lbl = if (editing) s.local("Save workspace", "保存工作空间") else s.local("Create workspace", "创建工作空间");
    const save_w = @min(148, (try textWidth(c, save_lbl, 12.5, .medium)) + 28);
    const cancel_lbl = s.local("Cancel", "取消");
    const cancel_w = @min(84, (try textWidth(c, cancel_lbl, 12.5, .medium)) + 24);
    const save_r = rect(footer.right() - pad_x - save_w, footer.y + 8, save_w, 30);
    const cancel_r = rect(save_r.x - 8 - cancel_w, footer.y + 8, cancel_w, 30);
    if ((try w.button(c, m.id("picker.ws.cancel"), cancel_r, .{ .label = cancel_lbl, .variant = .ghost })).clicked) {
        s.picker.open = false;
        try f.emit(.close_project_picker);
        return;
    }
    const submitted = (name_res.submitted and can_save) or
        (try w.button(c, m.id("picker.ws.save"), save_r, .{ .label = save_lbl, .variant = .primary, .disabled = !can_save })).clicked;
    if (submitted and can_save) {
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

fn body(comptime kind: Kind, f: *m.Frame, r: w.Rect) !void {
    const c = f.c;
    const s = f.s;
    const pal = c.palette;
    const picker = kind == .picker;
    const state = if (picker) &s.picker else &s.palette;
    const search_id = m.id(if (picker) "picker.search" else "palette.search");

    if (picker and s.picker_focus_page != s.picker_tab) {
        s.picker_focus_page = s.picker_tab;
        c.layer.initial_focus = switch (s.picker_tab) {
            1 => m.id("picker.import.path"),
            2 => m.id("picker.create.name"),
            3 => m.id("picker.clone.url"),
            4 => m.id("picker.github.repo"),
            5 => m.id("picker.ws.name"),
            else => search_id,
        };
    }

    if (picker and s.picker_tab != 0) {
        const slide = try l.PageSlide.begin(c, m.id("picker.slide"), s.picker_tab, 16, 0.22);
        defer slide.finish(c);
        switch (s.picker_tab) {
            1 => try pickerLocalView(f, r),
            2 => try pickerCreateOrCloneView(f, r, true, false),
            3 => try pickerCreateOrCloneView(f, r, false, false),
            5 => try pickerWorkspaceView(f, r),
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
    if (s.palette_exit_count > 0 and age < 0.065 and !c.paused() and !c.instant_transition) {
        var all: std.ArrayList(Entry) = .empty;
        try commands(f, &all, "");
        for (s.palette_exits[0..s.palette_exit_count]) |old| {
            for (all.items) |entry| if (entry.key == old.key) {
                const r0 = rect(pane.body.x, area.y + old.y, pane.body.w, 34);
                const first = c.scene.items.items.len;
                const clips = c.scene.clips.items.len;
                try commandRow(c, entry, r0, false, false);
                c.scene.applyPoseAndOpacity(first, clips, 0, 0, 1, 1, 0, 0, @floatCast(1 - age / 0.065));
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
            mem.tween = .init(prior, 0, 0.18, .easeOutCubic);
        }
        if (mem.tween) |*tw| {
            if (c.scheduler.reduce_motion or c.instant_transition) tw.snap() else if (!c.paused() and tw.step(c.dt)) c.animate();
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
