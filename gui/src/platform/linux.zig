//! Linux desktop backend (Wayland surface + XDG shell + wl_seat/pointer/keyboard
//! + text-input-v3 + libxkbcommon + Fontconfig + POSIX clocks + XDG helpers).
//! Dynamically resolves libwayland-client, libxkbcommon, and libfontconfig at
//! runtime so builds stay portable across Wayland distributions (Arch/Omarchy,
//! Ubuntu, Fedora, NixOS) with zero mandatory compile-time header dependencies.
const std = @import("std");
const builtin = @import("builtin");
const ui = @import("mod.zig");
const linux_notify = @import("linux_notify.zig");
const linux_tray = @import("linux_tray.zig");
const WaylandIme = @import("wayland_ime.zig").State;
const appearance = @import("kit_appearance");
const Rect = @import("core").geometry.Rect;

pub fn now() i64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &ts) != 0) return 0;
    return @as(i64, ts.sec) * std.time.ns_per_s + ts.nsec;
}

pub fn tickMs() u64 {
    return @intCast(@max(0, @divTrunc(now(), 1_000_000)));
}

pub fn threadCpuNs() !u64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.THREAD_CPUTIME_ID, &ts) != 0) return error.ThreadTimesUnavailable;
    return @intCast(@as(i64, ts.sec) * std.time.ns_per_s + ts.nsec);
}

pub fn sleepMs(ms: u32) void {
    var req = std.c.timespec{
        .sec = @intCast(ms / 1000),
        .nsec = @intCast(@as(u64, ms % 1000) * std.time.ns_per_ms),
    };
    _ = std.c.nanosleep(&req, null);
}

pub fn currentPid() u32 {
    return @intCast(std.c.getpid());
}

var malloc_trim_state: std.atomic.Value(u8) = .init(0);
var malloc_trim_fn: ?*const fn (usize) callconv(.c) c_int = null;

/// Return unused glibc heap pages to the OS when idle or backgrounded.
/// Resolved lazily via libc.so.6 so musl and static builds stay portable.
pub fn reclaimAllocatorMemory() void {
    if (malloc_trim_state.load(.acquire) == 0) {
        if (std.DynLib.open("libc.so.6")) |lib| {
            var libc = lib;
            malloc_trim_fn = libc.lookup(*const fn (usize) callconv(.c) c_int, "malloc_trim");
        } else |_| {}
        malloc_trim_state.store(1, .release);
    }
    if (malloc_trim_fn) |trim| _ = trim(0);
}

pub fn systemPrefersDark() bool {
    return appearance.detect().dark;
}

pub fn processEnviron() std.process.Environ {
    return .{ .block = .{ .slice = std.mem.span(std.c.environ) } };
}

// Threaded.init defaults to an empty environment. Clipboard clients need
// PATH (critical on NixOS where helpers live outside /usr/bin), the desktop
// socket, and locale, without unrelated credentials from the parent process.
fn clipboardEnvironment(a: std.mem.Allocator) !std.process.Environ.Map {
    var env = std.process.Environ.Map.init(a);
    errdefer env.deinit();
    for ([_][:0]const u8{
        "PATH",
        "XDG_RUNTIME_DIR",
        "WAYLAND_DISPLAY",
        "DISPLAY",
        "XAUTHORITY",
        "LANG",
        "LC_CTYPE",
        "LC_ALL",
        "LC_MESSAGES",
        "LOCALE_ARCHIVE",
    }) |key| {
        if (std.c.getenv(key)) |value| try env.put(key, std.mem.span(value));
    }
    return env;
}

/// Curated desktop-session environment for Linux desktop helpers (`xdg-open`,
/// `zenity`, `kdialog`, `notify-send`, `gdbus`). Preserves executable PATH and
/// Wayland/X11/D-Bus/XDG/GTK/Qt/Fontconfig/NixOS vars while omitting credentials.
pub fn desktopHelperEnvironment(a: std.mem.Allocator) !std.process.Environ.Map {
    var env = std.process.Environ.Map.init(a);
    errdefer env.deinit();
    for ([_][:0]const u8{
        "PATH",
        "HOME",
        "TMPDIR",
        "XDG_RUNTIME_DIR",
        "WAYLAND_DISPLAY",
        "DISPLAY",
        "XAUTHORITY",
        "DBUS_SESSION_BUS_ADDRESS",
        "XDG_CURRENT_DESKTOP",
        "XDG_SESSION_DESKTOP",
        "XDG_SESSION_TYPE",
        "DESKTOP_SESSION",
        "NIRI_SOCKET",
        "SWAYSOCK",
        "HYPRLAND_INSTANCE_SIGNATURE",
        "XDG_DATA_DIRS",
        "XDG_DATA_HOME",
        "XDG_CONFIG_DIRS",
        "XDG_CONFIG_HOME",
        "XDG_CACHE_HOME",
        "XDG_STATE_HOME",
        "BROWSER",
        "GIO_EXTRA_MODULES",
        "GSETTINGS_SCHEMA_DIR",
        "GTK_THEME",
        "GTK_USE_PORTAL",
        "GDK_BACKEND",
        "GDK_PIXBUF_MODULE_FILE",
        "QT_QPA_PLATFORM",
        "QT_PLUGIN_PATH",
        "FONTCONFIG_FILE",
        "FONTCONFIG_PATH",
        "LOCALE_ARCHIVE",
        "LANG",
        "LC_ALL",
        "LC_CTYPE",
        "LC_MESSAGES",
    }) |key| {
        if (std.c.getenv(key)) |value| try env.put(key, std.mem.span(value));
    }
    return env;
}

fn spawnAndCapture(a: std.mem.Allocator, argv: []const []const u8) ![]u8 {
    var env = try desktopHelperEnvironment(a);
    defer env.deinit();
    return captureOutput(a, argv, &env);
}

fn captureOutput(a: std.mem.Allocator, argv: []const []const u8, env: ?*const std.process.Environ.Map) ![]u8 {
    return captureOutputWithEnviron(a, argv, env, processEnviron());
}

fn captureOutputWithEnviron(
    a: std.mem.Allocator,
    argv: []const []const u8,
    env: ?*const std.process.Environ.Map,
    search_environ: std.process.Environ,
) ![]u8 {
    // Threaded.init(.{ .environ = search_environ }) supplies the PATH used by
    // std.process.spawn/run to locate bare helper binaries on non-FHS systems like NixOS.
    var threaded = std.Io.Threaded.init(a, .{ .environ = search_environ });
    defer threaded.deinit();
    const res = try std.process.run(a, threaded.io(), .{ .argv = argv, .environ_map = env });
    defer a.free(res.stderr);
    if (!res.term.eql(.success)) {
        a.free(res.stdout);
        return error.CommandFailed;
    }
    return res.stdout;
}

fn writeClipboardBytes(argv: []const []const u8, payload: []const u8, env: *const std.process.Environ.Map) !void {
    return writeClipboardBytesWithEnviron(argv, payload, env, processEnviron());
}

fn writeClipboardBytesWithEnviron(
    argv: []const []const u8,
    payload: []const u8,
    env: *const std.process.Environ.Map,
    search_environ: std.process.Environ,
) !void {
    var threaded = std.Io.Threaded.init(std.heap.c_allocator, .{ .environ = search_environ });
    defer threaded.deinit();
    var child = std.process.spawn(threaded.io(), .{
        .argv = argv,
        .environ_map = env,
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return error.CommandFailed;
    if (child.stdin) |*stdin| {
        var buf: [1024]u8 = undefined;
        var writer = stdin.writer(threaded.io(), &buf);
        writer.interface.writeAll(payload) catch {};
        writer.interface.flush() catch {};
        stdin.close(threaded.io());
        child.stdin = null;
    }
    const term = child.wait(threaded.io()) catch return error.CommandFailed;
    if (!term.eql(.success)) return error.CommandFailed;
}

pub fn openUrl(a: std.mem.Allocator, url: []const u8) !void {
    const out = spawnAndCapture(a, &.{ "xdg-open", url }) catch return error.OpenLinkFailed;
    a.free(out);
}

pub fn openPath(a: std.mem.Allocator, path: []const u8) !void {
    const out = spawnAndCapture(a, &.{ "xdg-open", path }) catch return error.OpenLinkFailed;
    a.free(out);
}

pub fn revealPath(a: std.mem.Allocator, path: []const u8) !void {
    const dir = std.fs.path.dirname(path) orelse path;
    const out = spawnAndCapture(a, &.{ "xdg-open", dir }) catch return error.OpenLinkFailed;
    a.free(out);
}

pub fn selectFiles(a: std.mem.Allocator, _: ?*Window) ![][]u8 {
    if (spawnAndCapture(a, &.{ "zenity", "--file-selection", "--multiple", "--separator=\n" })) |raw| {
        defer a.free(raw);
        var out: std.ArrayList([]u8) = .empty;
        errdefer {
            for (out.items) |p| a.free(p);
            out.deinit(a);
        }
        var it = std.mem.splitScalar(u8, raw, '\n');
        while (it.next()) |line| {
            const trimmed = std.mem.trim(u8, line, "\r\n");
            if (trimmed.len == 0) continue;
            try out.append(a, try a.dupe(u8, trimmed));
        }
        return try out.toOwnedSlice(a);
    } else |_| {}
    return &.{};
}

const WaylandSelection = struct {
    /// Non-null when Wayland currently has an active clipboard selection
    /// (`wl-paste --list-types` succeeded with at least one non-empty MIME type).
    /// When active, clipboard readers must stay on Wayland and never fall back
    /// to stale XWayland/X11 selection contents.
    types: ?[]u8 = null,

    fn deinit(self: *WaylandSelection, a: std.mem.Allocator) void {
        if (self.types) |raw| a.free(raw);
        self.types = null;
    }

    fn hasSelection(self: WaylandSelection) bool {
        return self.types != null;
    }

    fn mimeEqualsNormalized(a_mime: []const u8, b_mime: []const u8) bool {
        var i: usize = 0;
        var j: usize = 0;
        while (true) {
            while (i < a_mime.len and std.ascii.isWhitespace(a_mime[i])) : (i += 1) {}
            while (j < b_mime.len and std.ascii.isWhitespace(b_mime[j])) : (j += 1) {}
            if (i == a_mime.len or j == b_mime.len) return i == a_mime.len and j == b_mime.len;
            if (std.ascii.toLower(a_mime[i]) != std.ascii.toLower(b_mime[j])) return false;
            i += 1;
            j += 1;
        }
    }

    fn findMime(self: WaylandSelection, wanted: []const u8) ?[]const u8 {
        const raw = self.types orelse return null;
        var it = std.mem.splitScalar(u8, raw, '\n');
        while (it.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r\n");
            if (trimmed.len == 0) continue;
            if (mimeEqualsNormalized(trimmed, wanted)) return trimmed;
        }
        return null;
    }
};

fn probeWaylandSelectionWithEnviron(
    a: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    search_environ: std.process.Environ,
) WaylandSelection {
    const wayland_display = env.get("WAYLAND_DISPLAY") orelse return .{};
    if (wayland_display.len == 0) return .{};
    const raw = captureOutputWithEnviron(a, &.{ "wl-paste", "--list-types" }, env, search_environ) catch return .{};
    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |line| {
        if (std.mem.trim(u8, line, " \t\r\n").len > 0) return .{ .types = raw };
    }
    a.free(raw);
    return .{};
}

fn clipboardReadFilesWithEnviron(
    a: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    search_environ: std.process.Environ,
) ![][]u8 {
    const file_mimes = [_][]const u8{ "text/uri-list", "x-special/gnome-copied-files" };
    var wl = probeWaylandSelectionWithEnviron(a, env, search_environ);
    defer wl.deinit(a);
    if (wl.hasSelection()) {
        for (file_mimes) |mime| {
            const offered = wl.findMime(mime) orelse continue;
            if (captureOutputWithEnviron(a, &.{ "wl-paste", "--no-newline", "--type", offered }, env, search_environ)) |raw| {
                defer a.free(raw);
                const files = try ui.parseUriListFilesAlloc(a, raw);
                if (files.len > 0) return files;
                ui.freeStringList(a, files);
            } else |_| {}
        }
        return &.{};
    }
    for (file_mimes) |mime| {
        if (captureOutputWithEnviron(a, &.{ "xclip", "-selection", "clipboard", "-t", mime, "-o" }, env, search_environ)) |raw| {
            defer a.free(raw);
            const files = try ui.parseUriListFilesAlloc(a, raw);
            if (files.len > 0) return files;
            ui.freeStringList(a, files);
        } else |_| {}
    }
    return &.{};
}

fn clipboardReadImagePngWithEnviron(
    a: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    search_environ: std.process.Environ,
) !?[]u8 {
    var wl = probeWaylandSelectionWithEnviron(a, env, search_environ);
    defer wl.deinit(a);
    if (wl.hasSelection()) {
        if (wl.findMime("image/png")) |offered| {
            if (captureOutputWithEnviron(a, &.{ "wl-paste", "--no-newline", "--type", offered }, env, search_environ)) |raw| {
                if (raw.len >= 8 and std.mem.eql(u8, raw[0..4], "\x89PNG")) return raw;
                a.free(raw);
            } else |_| {}
        }
        return null;
    }
    if (captureOutputWithEnviron(a, &.{ "xclip", "-selection", "clipboard", "-t", "image/png", "-o" }, env, search_environ)) |raw| {
        if (raw.len >= 8 and std.mem.eql(u8, raw[0..4], "\x89PNG")) return raw;
        a.free(raw);
    } else |_| {}
    return null;
}

fn clipboardReadTextWithEnviron(
    a: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    search_environ: std.process.Environ,
) ![]u8 {
    const text_mimes = [_][]const u8{
        "text/plain;charset=utf-8",
        "text/plain",
        "UTF8_STRING",
    };
    var wl = probeWaylandSelectionWithEnviron(a, env, search_environ);
    defer wl.deinit(a);
    if (wl.hasSelection()) {
        for (text_mimes) |mime| {
            const offered = wl.findMime(mime) orelse continue;
            if (captureOutputWithEnviron(a, &.{ "wl-paste", "--no-newline", "--type", offered }, env, search_environ)) |raw| {
                return raw;
            } else |_| {}
        }
        return try a.dupe(u8, "");
    }
    for (text_mimes) |mime| {
        if (captureOutputWithEnviron(a, &.{ "xclip", "-o", "-selection", "clipboard", "-t", mime }, env, search_environ)) |raw| {
            return raw;
        } else |_| {}
    }
    if (captureOutputWithEnviron(a, &.{ "xclip", "-o", "-selection", "clipboard" }, env, search_environ)) |raw| {
        return raw;
    } else |_| {}
    return try a.dupe(u8, "");
}

pub fn clipboardReadFiles(a: std.mem.Allocator, _: ?*Window) ![][]u8 {
    var env = try clipboardEnvironment(a);
    defer env.deinit();
    return clipboardReadFilesWithEnviron(a, &env, processEnviron());
}

pub fn clipboardReadImagePng(a: std.mem.Allocator, _: ?*Window) !?[]u8 {
    var env = try clipboardEnvironment(a);
    defer env.deinit();
    return clipboardReadImagePngWithEnviron(a, &env, processEnviron());
}

pub const LinuxSpinLock = struct {
    locked: std.atomic.Value(bool) = .init(false),
    pub fn lock(self: *LinuxSpinLock) void {
        while (self.locked.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }
    pub fn unlock(self: *LinuxSpinLock) void {
        self.locked.store(false, .release);
    }
};

pub const setNotificationHandlers = linux_notify.setNotificationHandlers;
pub const notifyAsync = linux_notify.notifyAsync;

pub fn selectPath(a: std.mem.Allocator, _: ?*Window, kind: ui.PathKind) !?[]u8 {
    const zenity_argv: []const []const u8 = switch (kind) {
        .file => &.{ "zenity", "--file-selection" },
        .directory => &.{ "zenity", "--file-selection", "--directory" },
        .new_directory => &.{ "zenity", "--file-selection", "--save", "--title=New project folder" },
    };
    if (spawnAndCapture(a, zenity_argv)) |raw| {
        defer a.free(raw);
        const trimmed = std.mem.trimEnd(u8, raw, "\r\n");
        if (trimmed.len == 0) return null;
        return try a.dupe(u8, trimmed);
    } else |_| {}

    const kdialog_argv: []const []const u8 = switch (kind) {
        .file => &.{ "kdialog", "--getopenfilename" },
        .directory => &.{ "kdialog", "--getexistingdirectory" },
        .new_directory => &.{ "kdialog", "--getsavefilename" },
    };
    if (spawnAndCapture(a, kdialog_argv)) |raw| {
        defer a.free(raw);
        const trimmed = std.mem.trimEnd(u8, raw, "\r\n");
        if (trimmed.len == 0) return null;
        return try a.dupe(u8, trimmed);
    } else |_| {}
    return null;
}

// ── Dynamic Fontconfig wrapper ──────────────────────────────────────────────

const FcPattern = opaque {};
const FcCharSet = opaque {};
const FcObjectSet = opaque {};
const FcFontSet = extern struct {
    nfont: c_int,
    sfont: c_int,
    fonts: [*]?*FcPattern,
};

const FcApi = struct {
    lib: std.DynLib,
    pattern_create: *const fn () callconv(.c) ?*FcPattern,
    pattern_destroy: *const fn (*FcPattern) callconv(.c) void,
    pattern_add_string: *const fn (*FcPattern, [*:0]const u8, [*:0]const u8) callconv(.c) c_int,
    pattern_add_integer: *const fn (*FcPattern, [*:0]const u8, c_int) callconv(.c) c_int,
    pattern_add_charset: *const fn (*FcPattern, [*:0]const u8, *FcCharSet) callconv(.c) c_int,
    pattern_get_string: *const fn (*FcPattern, [*:0]const u8, c_int, *[*:0]const u8) callconv(.c) c_int,
    pattern_get_integer: *const fn (*FcPattern, [*:0]const u8, c_int, *c_int) callconv(.c) c_int,
    config_substitute: *const fn (?*anyopaque, *FcPattern, c_int) callconv(.c) c_int,
    default_substitute: *const fn (*FcPattern) callconv(.c) void,
    font_match: *const fn (?*anyopaque, *FcPattern, *c_int) callconv(.c) ?*FcPattern,
    charset_create: *const fn () callconv(.c) ?*FcCharSet,
    charset_destroy: *const fn (*FcCharSet) callconv(.c) void,
    charset_add_char: *const fn (*FcCharSet, u32) callconv(.c) c_int,
    object_set_create: *const fn () callconv(.c) ?*FcObjectSet,
    object_set_add: *const fn (*FcObjectSet, [*:0]const u8) callconv(.c) c_int,
    object_set_destroy: *const fn (*FcObjectSet) callconv(.c) void,
    font_list: *const fn (?*anyopaque, *FcPattern, *FcObjectSet) callconv(.c) ?*FcFontSet,
    font_set_destroy: *const fn (*FcFontSet) callconv(.c) void,

    fn open() ?FcApi {
        var lib = std.DynLib.open("libfontconfig.so.1") catch return null;
        errdefer lib.close();
        return .{
            .lib = lib,
            .pattern_create = lib.lookup(*const fn () callconv(.c) ?*FcPattern, "FcPatternCreate") orelse return null,
            .pattern_destroy = lib.lookup(*const fn (*FcPattern) callconv(.c) void, "FcPatternDestroy") orelse return null,
            .pattern_add_string = lib.lookup(*const fn (*FcPattern, [*:0]const u8, [*:0]const u8) callconv(.c) c_int, "FcPatternAddString") orelse return null,
            .pattern_add_integer = lib.lookup(*const fn (*FcPattern, [*:0]const u8, c_int) callconv(.c) c_int, "FcPatternAddInteger") orelse return null,
            .pattern_add_charset = lib.lookup(*const fn (*FcPattern, [*:0]const u8, *FcCharSet) callconv(.c) c_int, "FcPatternAddCharSet") orelse return null,
            .pattern_get_string = lib.lookup(*const fn (*FcPattern, [*:0]const u8, c_int, *[*:0]const u8) callconv(.c) c_int, "FcPatternGetString") orelse return null,
            .pattern_get_integer = lib.lookup(*const fn (*FcPattern, [*:0]const u8, c_int, *c_int) callconv(.c) c_int, "FcPatternGetInteger") orelse return null,
            .config_substitute = lib.lookup(*const fn (?*anyopaque, *FcPattern, c_int) callconv(.c) c_int, "FcConfigSubstitute") orelse return null,
            .default_substitute = lib.lookup(*const fn (*FcPattern) callconv(.c) void, "FcDefaultSubstitute") orelse return null,
            .font_match = lib.lookup(*const fn (?*anyopaque, *FcPattern, *c_int) callconv(.c) ?*FcPattern, "FcFontMatch") orelse return null,
            .charset_create = lib.lookup(*const fn () callconv(.c) ?*FcCharSet, "FcCharSetCreate") orelse return null,
            .charset_destroy = lib.lookup(*const fn (*FcCharSet) callconv(.c) void, "FcCharSetDestroy") orelse return null,
            .charset_add_char = lib.lookup(*const fn (*FcCharSet, u32) callconv(.c) c_int, "FcCharSetAddChar") orelse return null,
            .object_set_create = lib.lookup(*const fn () callconv(.c) ?*FcObjectSet, "FcObjectSetCreate") orelse return null,
            .object_set_add = lib.lookup(*const fn (*FcObjectSet, [*:0]const u8) callconv(.c) c_int, "FcObjectSetAdd") orelse return null,
            .object_set_destroy = lib.lookup(*const fn (*FcObjectSet) callconv(.c) void, "FcObjectSetDestroy") orelse return null,
            .font_list = lib.lookup(*const fn (?*anyopaque, *FcPattern, *FcObjectSet) callconv(.c) ?*FcFontSet, "FcFontList") orelse return null,
            .font_set_destroy = lib.lookup(*const fn (*FcFontSet) callconv(.c) void, "FcFontSetDestroy") orelse return null,
        };
    }

    fn close(self: *FcApi) void {
        self.lib.close();
    }
};

fn fcWeight(weight: u16) c_int {
    if (weight <= 350) return 50; // FC_WEIGHT_LIGHT
    if (weight <= 450) return 80; // FC_WEIGHT_REGULAR
    if (weight <= 550) return 100; // FC_WEIGHT_MEDIUM
    if (weight <= 650) return 180; // FC_WEIGHT_DEMIBOLD
    return 200; // FC_WEIGHT_BOLD
}

fn fcExtract(fc: *const FcApi, a: std.mem.Allocator, matched: *FcPattern) ?ui.FontLookup {
    var file: [*:0]const u8 = undefined;
    if (fc.pattern_get_string(matched, "file", 0, &file) != 0) return null;
    var index: c_int = 0;
    _ = fc.pattern_get_integer(matched, "index", 0, &index);
    const path = a.dupeSentinel(u8, std.mem.span(file), 0) catch return null;
    return .{ .path = path, .index = index, .ps_name = &.{} };
}

pub fn matchFont(a: std.mem.Allocator, family: []const u8, weight: u16, italic: bool) ?ui.FontLookup {
    if (family.len == 0) return null;
    var fc = FcApi.open() orelse return null;
    defer fc.close();
    const pat = fc.pattern_create() orelse return null;
    defer fc.pattern_destroy(pat);
    const fam_z = a.dupeSentinel(u8, family, 0) catch return null;
    defer a.free(fam_z);
    _ = fc.pattern_add_string(pat, "family", fam_z.ptr);
    _ = fc.pattern_add_integer(pat, "weight", fcWeight(weight));
    _ = fc.pattern_add_integer(pat, "slant", if (italic) 100 else 0);
    _ = fc.config_substitute(null, pat, 0);
    fc.default_substitute(pat);
    var res: c_int = 0;
    const matched = fc.font_match(null, pat, &res) orelse return null;
    defer fc.pattern_destroy(matched);
    return fcExtract(&fc, a, matched);
}

pub fn fallbackFont(a: std.mem.Allocator, cp: u21, weight: u16, italic: bool, family: []const u8) ?ui.FontLookup {
    var fc = FcApi.open() orelse return null;
    defer fc.close();
    const pat = fc.pattern_create() orelse return null;
    defer fc.pattern_destroy(pat);
    const cs = fc.charset_create() orelse return null;
    defer fc.charset_destroy(cs);
    _ = fc.charset_add_char(cs, cp);
    _ = fc.pattern_add_charset(pat, "charset", cs);
    if (family.len > 0) {
        if (a.dupeSentinel(u8, family, 0)) |fam_z| {
            defer a.free(fam_z);
            _ = fc.pattern_add_string(pat, "family", fam_z.ptr);
        } else |_| {}
    }
    _ = fc.pattern_add_integer(pat, "weight", fcWeight(weight));
    _ = fc.pattern_add_integer(pat, "slant", if (italic) 100 else 0);
    _ = fc.config_substitute(null, pat, 0);
    fc.default_substitute(pat);
    var res: c_int = 0;
    const matched = fc.font_match(null, pat, &res) orelse return null;
    defer fc.pattern_destroy(matched);
    return fcExtract(&fc, a, matched);
}

pub fn enumerateFontFamilies(a: std.mem.Allocator) ![]const []const u8 {
    var fc = FcApi.open() orelse return &.{};
    defer fc.close();
    const pat = fc.pattern_create() orelse return &.{};
    defer fc.pattern_destroy(pat);
    const os = fc.object_set_create() orelse return &.{};
    defer fc.object_set_destroy(os);
    _ = fc.object_set_add(os, "family");
    const set = fc.font_list(null, pat, os) orelse return &.{};
    defer fc.font_set_destroy(set);

    var seen = std.StringHashMapUnmanaged(void).empty;
    defer seen.deinit(a);
    var list: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (list.items) |item| a.free(item);
        list.deinit(a);
    }
    const count: usize = @intCast(@max(0, set.nfont));
    for (0..count) |i| {
        const entry = set.fonts[i] orelse continue;
        var name: [*:0]const u8 = undefined;
        if (fc.pattern_get_string(entry, "family", 0, &name) != 0) continue;
        const slice = std.mem.span(name);
        if (slice.len == 0 or seen.contains(slice)) continue;
        const duped = try a.dupe(u8, slice);
        try seen.put(a, duped, {});
        try list.append(a, duped);
    }
    return try list.toOwnedSlice(a);
}

// ── Dynamic libxkbcommon wrapper ────────────────────────────────────────────

const XkbContext = opaque {};
const XkbKeymap = opaque {};
const XkbState = opaque {};

const xkb_keymap_format_text_v1: u32 = 1;
const xkb_state_mods_effective: u32 = 1 << 3;

const XkbApi = struct {
    lib: std.DynLib,
    context_new: *const fn (u32) callconv(.c) ?*XkbContext,
    context_unref: *const fn (*XkbContext) callconv(.c) void,
    keymap_new_from_string: *const fn (*XkbContext, [*:0]const u8, u32, u32) callconv(.c) ?*XkbKeymap,
    keymap_unref: *const fn (*XkbKeymap) callconv(.c) void,
    keymap_key_repeats: ?*const fn (*XkbKeymap, u32) callconv(.c) c_int,
    state_new: *const fn (*XkbKeymap) callconv(.c) ?*XkbState,
    state_unref: *const fn (*XkbState) callconv(.c) void,
    state_update_mask: *const fn (*XkbState, u32, u32, u32, u32, u32, u32) callconv(.c) u32,
    state_key_get_one_sym: *const fn (*XkbState, u32) callconv(.c) u32,
    state_key_get_utf8: *const fn (*XkbState, u32, [*]u8, usize) callconv(.c) c_int,
    state_mod_name_is_active: *const fn (*XkbState, [*:0]const u8, u32) callconv(.c) c_int,

    fn open() ?XkbApi {
        var lib = std.DynLib.open("libxkbcommon.so.0") catch
            std.DynLib.open("libxkbcommon.so") catch
            return null;
        errdefer lib.close();
        return .{
            .lib = lib,
            .context_new = lib.lookup(*const fn (u32) callconv(.c) ?*XkbContext, "xkb_context_new") orelse return null,
            .context_unref = lib.lookup(*const fn (*XkbContext) callconv(.c) void, "xkb_context_unref") orelse return null,
            .keymap_new_from_string = lib.lookup(*const fn (*XkbContext, [*:0]const u8, u32, u32) callconv(.c) ?*XkbKeymap, "xkb_keymap_new_from_string") orelse return null,
            .keymap_unref = lib.lookup(*const fn (*XkbKeymap) callconv(.c) void, "xkb_keymap_unref") orelse return null,
            .keymap_key_repeats = lib.lookup(*const fn (*XkbKeymap, u32) callconv(.c) c_int, "xkb_keymap_key_repeats"),
            .state_new = lib.lookup(*const fn (*XkbKeymap) callconv(.c) ?*XkbState, "xkb_state_new") orelse return null,
            .state_unref = lib.lookup(*const fn (*XkbState) callconv(.c) void, "xkb_state_unref") orelse return null,
            .state_update_mask = lib.lookup(*const fn (*XkbState, u32, u32, u32, u32, u32, u32) callconv(.c) u32, "xkb_state_update_mask") orelse return null,
            .state_key_get_one_sym = lib.lookup(*const fn (*XkbState, u32) callconv(.c) u32, "xkb_state_key_get_one_sym") orelse return null,
            .state_key_get_utf8 = lib.lookup(*const fn (*XkbState, u32, [*]u8, usize) callconv(.c) c_int, "xkb_state_key_get_utf8") orelse return null,
            .state_mod_name_is_active = lib.lookup(*const fn (*XkbState, [*:0]const u8, u32) callconv(.c) c_int, "xkb_state_mod_name_is_active") orelse return null,
        };
    }

    fn close(self: *XkbApi) void {
        self.lib.close();
    }
};

// ── Wayland Client ABI & Stable XDG-Shell Wire Protocol ─────────────────────

const WlDisplay = opaque {};
const WlProxy = opaque {};

const WlArray = extern struct {
    size: usize,
    alloc: usize,
    data: ?*anyopaque,
};

const WlMessage = extern struct {
    name: [*:0]const u8,
    signature: [*:0]const u8,
    types: [*]const ?*const WlInterface,
};

const WlInterface = extern struct {
    name: [*:0]const u8,
    version: c_int,
    method_count: c_int,
    methods: ?[*]const WlMessage,
    event_count: c_int,
    events: ?[*]const WlMessage,
};

const WlArgument = extern union {
    i: i32,
    u: u32,
    f: i32,
    s: ?[*:0]const u8,
    o: ?*WlProxy,
    n: u32,
    a: ?*WlArray,
    h: i32,
};

const wl_marshal_flag_destroy: u32 = 1 << 0;

// Linux input-event-codes.h pointer buttons
const btn_left: u32 = 0x110;
const btn_right: u32 = 0x111;
const btn_middle: u32 = 0x112;
const btn_side: u32 = 0x113;
const btn_extra: u32 = 0x114;

// wl_seat capabilities
const wl_seat_cap_pointer: u32 = 1;
const wl_seat_cap_keyboard: u32 = 2;

// wl_pointer axis / source constants
const wl_pointer_axis_vertical: u32 = 0;
const wl_pointer_axis_horizontal: u32 = 1;
const wl_pointer_axis_source_wheel: u32 = 0;
const wl_pointer_axis_source_finger: u32 = 1;
const wl_pointer_axis_source_continuous: u32 = 2;

// wl_keyboard constants
const wl_keyboard_keymap_format_xkb_v1: u32 = 1;
const wl_keyboard_key_state_released: u32 = 0;
const wl_keyboard_key_state_pressed: u32 = 1;

// wl_output mode flags
const wl_output_mode_current: u32 = 0x1;

// xdg_toplevel states
const xdg_toplevel_state_maximized: u32 = 1;
const xdg_toplevel_state_fullscreen: u32 = 2;
const xdg_toplevel_state_activated: u32 = 4;

// xdg_toplevel resize edges
const xdg_toplevel_resize_edge_top: u32 = 1;
const xdg_toplevel_resize_edge_bottom: u32 = 2;
const xdg_toplevel_resize_edge_left: u32 = 4;
const xdg_toplevel_resize_edge_top_left: u32 = 5;
const xdg_toplevel_resize_edge_bottom_left: u32 = 6;
const xdg_toplevel_resize_edge_right: u32 = 8;
const xdg_toplevel_resize_edge_top_right: u32 = 9;
const xdg_toplevel_resize_edge_bottom_right: u32 = 10;

// Stable xdg-shell (v1/v2) interface descriptors matching xdg-shell.xml.
const null_types = [_]?*const WlInterface{ null, null, null, null };
const xdg_wm_base_get_xdg_surface_types = [_]?*const WlInterface{ &xdg_surface_interface, null };
const xdg_surface_get_toplevel_types = [_]?*const WlInterface{&xdg_toplevel_interface};

const xdg_wm_base_requests = [_]WlMessage{
    .{ .name = "destroy", .signature = "", .types = &null_types },
    .{ .name = "create_positioner", .signature = "n", .types = &null_types },
    .{ .name = "get_xdg_surface", .signature = "no", .types = &xdg_wm_base_get_xdg_surface_types },
    .{ .name = "pong", .signature = "u", .types = &null_types },
};

const xdg_wm_base_events = [_]WlMessage{
    .{ .name = "ping", .signature = "u", .types = &null_types },
};

const xdg_wm_base_interface = WlInterface{
    .name = "xdg_wm_base",
    .version = 2,
    .method_count = xdg_wm_base_requests.len,
    .methods = &xdg_wm_base_requests,
    .event_count = xdg_wm_base_events.len,
    .events = &xdg_wm_base_events,
};

const xdg_surface_requests = [_]WlMessage{
    .{ .name = "destroy", .signature = "", .types = &null_types },
    .{ .name = "get_toplevel", .signature = "n", .types = &xdg_surface_get_toplevel_types },
    .{ .name = "get_popup", .signature = "n?oo", .types = &null_types },
    .{ .name = "set_window_geometry", .signature = "iiii", .types = &null_types },
    .{ .name = "ack_configure", .signature = "u", .types = &null_types },
};

const xdg_surface_events = [_]WlMessage{
    .{ .name = "configure", .signature = "u", .types = &null_types },
};

const xdg_surface_interface = WlInterface{
    .name = "xdg_surface",
    .version = 2,
    .method_count = xdg_surface_requests.len,
    .methods = &xdg_surface_requests,
    .event_count = xdg_surface_events.len,
    .events = &xdg_surface_events,
};

const xdg_toplevel_requests = [_]WlMessage{
    .{ .name = "destroy", .signature = "", .types = &null_types },
    .{ .name = "set_parent", .signature = "?o", .types = &null_types },
    .{ .name = "set_title", .signature = "s", .types = &null_types },
    .{ .name = "set_app_id", .signature = "s", .types = &null_types },
    .{ .name = "show_window_menu", .signature = "ouii", .types = &null_types },
    .{ .name = "move", .signature = "ou", .types = &null_types },
    .{ .name = "resize", .signature = "ouu", .types = &null_types },
    .{ .name = "set_max_size", .signature = "ii", .types = &null_types },
    .{ .name = "set_min_size", .signature = "ii", .types = &null_types },
    .{ .name = "set_maximized", .signature = "", .types = &null_types },
    .{ .name = "unset_maximized", .signature = "", .types = &null_types },
    .{ .name = "set_fullscreen", .signature = "?o", .types = &null_types },
    .{ .name = "unset_fullscreen", .signature = "", .types = &null_types },
    .{ .name = "set_minimized", .signature = "", .types = &null_types },
};

const xdg_toplevel_events = [_]WlMessage{
    .{ .name = "configure", .signature = "iia", .types = &null_types },
    .{ .name = "close", .signature = "", .types = &null_types },
};

const xdg_toplevel_interface = WlInterface{
    .name = "xdg_toplevel",
    .version = 2,
    .method_count = xdg_toplevel_requests.len,
    .methods = &xdg_toplevel_requests,
    .event_count = xdg_toplevel_events.len,
    .events = &xdg_toplevel_events,
};

// text-input-unstable-v3.xml, interface version 1. The wire signatures
// must include unused requests too, since their positions define the opcodes.
const text_input_requests = [_]WlMessage{
    .{ .name = "destroy", .signature = "", .types = &null_types },
    .{ .name = "enable", .signature = "", .types = &null_types },
    .{ .name = "disable", .signature = "", .types = &null_types },
    .{ .name = "set_surrounding_text", .signature = "sii", .types = &null_types },
    .{ .name = "set_text_change_cause", .signature = "u", .types = &null_types },
    .{ .name = "set_content_type", .signature = "uu", .types = &null_types },
    .{ .name = "set_cursor_rectangle", .signature = "iiii", .types = &null_types },
    .{ .name = "commit", .signature = "", .types = &null_types },
};
const text_input_events = [_]WlMessage{
    .{ .name = "enter", .signature = "o", .types = &null_types },
    .{ .name = "leave", .signature = "o", .types = &null_types },
    .{ .name = "preedit_string", .signature = "?sii", .types = &null_types },
    .{ .name = "commit_string", .signature = "?s", .types = &null_types },
    .{ .name = "delete_surrounding_text", .signature = "uu", .types = &null_types },
    .{ .name = "done", .signature = "u", .types = &null_types },
};
const text_input_interface = WlInterface{
    .name = "zwp_text_input_v3",
    .version = 1,
    .method_count = text_input_requests.len,
    .methods = &text_input_requests,
    .event_count = text_input_events.len,
    .events = &text_input_events,
};
const get_text_input_types = [_]?*const WlInterface{ &text_input_interface, null };
const text_manager_requests = [_]WlMessage{
    .{ .name = "destroy", .signature = "", .types = &null_types },
    .{ .name = "get_text_input", .signature = "no", .types = &get_text_input_types },
};
const text_manager_interface = WlInterface{
    .name = "zwp_text_input_manager_v3",
    .version = 1,
    .method_count = text_manager_requests.len,
    .methods = &text_manager_requests,
    .event_count = 0,
    .events = null,
};

// cursor-shape-v1.xml, interface version 1. Without this global the compositor
// keeps showing the cursor image of the previous client over the window.
const cursor_shape_device_requests = [_]WlMessage{
    .{ .name = "destroy", .signature = "", .types = &null_types },
    .{ .name = "set_shape", .signature = "uu", .types = &null_types },
};
const cursor_shape_device_interface = WlInterface{
    .name = "wp_cursor_shape_device_v1",
    .version = 1,
    .method_count = cursor_shape_device_requests.len,
    .methods = &cursor_shape_device_requests,
    .event_count = 0,
    .events = null,
};
const get_cursor_shape_device_types = [_]?*const WlInterface{ &cursor_shape_device_interface, null };
const cursor_shape_manager_requests = [_]WlMessage{
    .{ .name = "destroy", .signature = "", .types = &null_types },
    .{ .name = "get_pointer", .signature = "no", .types = &get_cursor_shape_device_types },
    .{ .name = "get_tablet_tool_v2", .signature = "no", .types = &get_cursor_shape_device_types },
};
const cursor_shape_manager_interface = WlInterface{
    .name = "wp_cursor_shape_manager_v1",
    .version = 1,
    .method_count = cursor_shape_manager_requests.len,
    .methods = &cursor_shape_manager_requests,
    .event_count = 0,
    .events = null,
};

fn cursorShape(cursor: ui.Cursor) u32 {
    return switch (cursor) {
        .arrow => 1, // default
        .hand => 4, // pointer
        .ibeam => 9, // text
        .resize_ns => 27,
        .resize_ew => 26,
        .resize_nwse => 29,
        .resize_nesw => 28,
    };
}

const TextInputListener = extern struct {
    enter: *const fn (?*anyopaque, *WlProxy, ?*WlProxy) callconv(.c) void,
    leave: *const fn (?*anyopaque, *WlProxy, ?*WlProxy) callconv(.c) void,
    preedit_string: *const fn (?*anyopaque, *WlProxy, ?[*:0]const u8, i32, i32) callconv(.c) void,
    commit_string: *const fn (?*anyopaque, *WlProxy, ?[*:0]const u8) callconv(.c) void,
    delete_surrounding_text: *const fn (?*anyopaque, *WlProxy, u32, u32) callconv(.c) void,
    done: *const fn (?*anyopaque, *WlProxy, u32) callconv(.c) void,
};

// xdg-activation-v1.xml, interface version 1 (Niri, GNOME, KDE, Sway, Hyprland, etc.).
const xdg_activation_token_requests = [_]WlMessage{
    .{ .name = "set_serial", .signature = "uo", .types = &null_types },
    .{ .name = "set_app_id", .signature = "s", .types = &null_types },
    .{ .name = "set_surface", .signature = "o", .types = &null_types },
    .{ .name = "commit", .signature = "", .types = &null_types },
    .{ .name = "destroy", .signature = "", .types = &null_types },
};
const xdg_activation_token_events = [_]WlMessage{
    .{ .name = "done", .signature = "s", .types = &null_types },
};
const xdg_activation_token_v1_interface = WlInterface{
    .name = "xdg_activation_token_v1",
    .version = 1,
    .method_count = xdg_activation_token_requests.len,
    .methods = &xdg_activation_token_requests,
    .event_count = xdg_activation_token_events.len,
    .events = &xdg_activation_token_events,
};
const xdg_activation_get_token_types = [_]?*const WlInterface{&xdg_activation_token_v1_interface};
const xdg_activation_requests = [_]WlMessage{
    .{ .name = "destroy", .signature = "", .types = &null_types },
    .{ .name = "get_activation_token", .signature = "n", .types = &xdg_activation_get_token_types },
    .{ .name = "activate", .signature = "so", .types = &null_types },
};
const xdg_activation_v1_interface = WlInterface{
    .name = "xdg_activation_v1",
    .version = 1,
    .method_count = xdg_activation_requests.len,
    .methods = &xdg_activation_requests,
    .event_count = 0,
    .events = null,
};

const XdgActivationTokenListener = extern struct {
    done: *const fn (?*anyopaque, *WlProxy, [*:0]const u8) callconv(.c) void,
};

// Wayland listener vtables (must remain static for the lifetime of proxies).
const WlRegistryListener = extern struct {
    global: *const fn (?*anyopaque, *WlProxy, u32, [*:0]const u8, u32) callconv(.c) void,
    global_remove: *const fn (?*anyopaque, *WlProxy, u32) callconv(.c) void,
};

const WlSurfaceListener = extern struct {
    enter: *const fn (?*anyopaque, *WlProxy, *WlProxy) callconv(.c) void,
    leave: *const fn (?*anyopaque, *WlProxy, *WlProxy) callconv(.c) void,
    preferred_buffer_scale: *const fn (?*anyopaque, *WlProxy, i32) callconv(.c) void,
    preferred_buffer_transform: *const fn (?*anyopaque, *WlProxy, u32) callconv(.c) void,
};

const WlOutputListener = extern struct {
    geometry: *const fn (?*anyopaque, *WlProxy, i32, i32, i32, i32, i32, [*:0]const u8, [*:0]const u8, i32) callconv(.c) void,
    mode: *const fn (?*anyopaque, *WlProxy, u32, i32, i32, i32) callconv(.c) void,
    done: *const fn (?*anyopaque, *WlProxy) callconv(.c) void,
    scale: *const fn (?*anyopaque, *WlProxy, i32) callconv(.c) void,
    name: *const fn (?*anyopaque, *WlProxy, [*:0]const u8) callconv(.c) void,
    description: *const fn (?*anyopaque, *WlProxy, [*:0]const u8) callconv(.c) void,
};

const WlSeatListener = extern struct {
    capabilities: *const fn (?*anyopaque, *WlProxy, u32) callconv(.c) void,
    name: *const fn (?*anyopaque, *WlProxy, [*:0]const u8) callconv(.c) void,
};

const WlPointerListener = extern struct {
    enter: *const fn (?*anyopaque, *WlProxy, u32, ?*WlProxy, i32, i32) callconv(.c) void,
    leave: *const fn (?*anyopaque, *WlProxy, u32, ?*WlProxy) callconv(.c) void,
    motion: *const fn (?*anyopaque, *WlProxy, u32, i32, i32) callconv(.c) void,
    button: *const fn (?*anyopaque, *WlProxy, u32, u32, u32, u32) callconv(.c) void,
    axis: *const fn (?*anyopaque, *WlProxy, u32, u32, i32) callconv(.c) void,
    frame: *const fn (?*anyopaque, *WlProxy) callconv(.c) void,
    axis_source: *const fn (?*anyopaque, *WlProxy, u32) callconv(.c) void,
    axis_stop: *const fn (?*anyopaque, *WlProxy, u32, u32) callconv(.c) void,
    axis_discrete: *const fn (?*anyopaque, *WlProxy, u32, i32) callconv(.c) void,
};

const WlKeyboardListener = extern struct {
    keymap: *const fn (?*anyopaque, *WlProxy, u32, i32, u32) callconv(.c) void,
    enter: *const fn (?*anyopaque, *WlProxy, u32, ?*WlProxy, *WlArray) callconv(.c) void,
    leave: *const fn (?*anyopaque, *WlProxy, u32, ?*WlProxy) callconv(.c) void,
    key: *const fn (?*anyopaque, *WlProxy, u32, u32, u32, u32) callconv(.c) void,
    modifiers: *const fn (?*anyopaque, *WlProxy, u32, u32, u32, u32, u32) callconv(.c) void,
    repeat_info: *const fn (?*anyopaque, *WlProxy, i32, i32) callconv(.c) void,
};

const XdgWmBaseListener = extern struct {
    ping: *const fn (?*anyopaque, *WlProxy, u32) callconv(.c) void,
};

const XdgSurfaceListener = extern struct {
    configure: *const fn (?*anyopaque, *WlProxy, u32) callconv(.c) void,
};

const XdgToplevelListener = extern struct {
    configure: *const fn (?*anyopaque, *WlProxy, i32, i32, *WlArray) callconv(.c) void,
    close: *const fn (?*anyopaque, *WlProxy) callconv(.c) void,
};

const WlApi = struct {
    lib: std.DynLib,
    display_connect: *const fn (?[*:0]const u8) callconv(.c) ?*WlDisplay,
    display_disconnect: *const fn (*WlDisplay) callconv(.c) void,
    display_dispatch_pending: *const fn (*WlDisplay) callconv(.c) c_int,
    display_flush: *const fn (*WlDisplay) callconv(.c) c_int,
    display_prepare_read: *const fn (*WlDisplay) callconv(.c) c_int,
    display_read_events: *const fn (*WlDisplay) callconv(.c) c_int,
    display_cancel_read: *const fn (*WlDisplay) callconv(.c) void,
    display_get_fd: *const fn (*WlDisplay) callconv(.c) c_int,
    display_roundtrip: *const fn (*WlDisplay) callconv(.c) c_int,
    proxy_marshal_array_flags: ?*const fn (*WlProxy, u32, ?*const WlInterface, u32, u32, ?[*]WlArgument) callconv(.c) ?*WlProxy,
    proxy_marshal_array: *const fn (*WlProxy, u32, ?[*]WlArgument) callconv(.c) void,
    proxy_marshal_array_constructor: *const fn (*WlProxy, u32, ?[*]WlArgument, *const WlInterface) callconv(.c) ?*WlProxy,
    proxy_marshal_array_constructor_versioned: *const fn (*WlProxy, u32, ?[*]WlArgument, *const WlInterface, u32) callconv(.c) ?*WlProxy,
    proxy_add_listener: *const fn (*WlProxy, *const anyopaque, ?*anyopaque) callconv(.c) c_int,
    proxy_destroy: *const fn (*WlProxy) callconv(.c) void,
    proxy_get_version: *const fn (*WlProxy) callconv(.c) u32,
    iface_registry: *const WlInterface,
    iface_compositor: *const WlInterface,
    iface_surface: *const WlInterface,
    iface_region: ?*const WlInterface = null,
    iface_seat: *const WlInterface,
    iface_pointer: *const WlInterface,
    iface_keyboard: *const WlInterface,
    iface_output: *const WlInterface,

    fn open() !WlApi {
        var lib = std.DynLib.open("libwayland-client.so.0") catch
            std.DynLib.open("libwayland-client.so") catch
            return error.WaylandUnavailable;
        errdefer lib.close();
        return .{
            .lib = lib,
            .display_connect = lib.lookup(*const fn (?[*:0]const u8) callconv(.c) ?*WlDisplay, "wl_display_connect") orelse return error.WaylandUnavailable,
            .display_disconnect = lib.lookup(*const fn (*WlDisplay) callconv(.c) void, "wl_display_disconnect") orelse return error.WaylandUnavailable,
            .display_dispatch_pending = lib.lookup(*const fn (*WlDisplay) callconv(.c) c_int, "wl_display_dispatch_pending") orelse return error.WaylandUnavailable,
            .display_flush = lib.lookup(*const fn (*WlDisplay) callconv(.c) c_int, "wl_display_flush") orelse return error.WaylandUnavailable,
            .display_prepare_read = lib.lookup(*const fn (*WlDisplay) callconv(.c) c_int, "wl_display_prepare_read") orelse return error.WaylandUnavailable,
            .display_read_events = lib.lookup(*const fn (*WlDisplay) callconv(.c) c_int, "wl_display_read_events") orelse return error.WaylandUnavailable,
            .display_cancel_read = lib.lookup(*const fn (*WlDisplay) callconv(.c) void, "wl_display_cancel_read") orelse return error.WaylandUnavailable,
            .display_get_fd = lib.lookup(*const fn (*WlDisplay) callconv(.c) c_int, "wl_display_get_fd") orelse return error.WaylandUnavailable,
            .display_roundtrip = lib.lookup(*const fn (*WlDisplay) callconv(.c) c_int, "wl_display_roundtrip") orelse return error.WaylandUnavailable,
            .proxy_marshal_array_flags = lib.lookup(*const fn (*WlProxy, u32, ?*const WlInterface, u32, u32, ?[*]WlArgument) callconv(.c) ?*WlProxy, "wl_proxy_marshal_array_flags"),
            .proxy_marshal_array = lib.lookup(*const fn (*WlProxy, u32, ?[*]WlArgument) callconv(.c) void, "wl_proxy_marshal_array") orelse return error.WaylandUnavailable,
            .proxy_marshal_array_constructor = lib.lookup(*const fn (*WlProxy, u32, ?[*]WlArgument, *const WlInterface) callconv(.c) ?*WlProxy, "wl_proxy_marshal_array_constructor") orelse return error.WaylandUnavailable,
            .proxy_marshal_array_constructor_versioned = lib.lookup(*const fn (*WlProxy, u32, ?[*]WlArgument, *const WlInterface, u32) callconv(.c) ?*WlProxy, "wl_proxy_marshal_array_constructor_versioned") orelse return error.WaylandUnavailable,
            .proxy_add_listener = lib.lookup(*const fn (*WlProxy, *const anyopaque, ?*anyopaque) callconv(.c) c_int, "wl_proxy_add_listener") orelse return error.WaylandUnavailable,
            .proxy_destroy = lib.lookup(*const fn (*WlProxy) callconv(.c) void, "wl_proxy_destroy") orelse return error.WaylandUnavailable,
            .proxy_get_version = lib.lookup(*const fn (*WlProxy) callconv(.c) u32, "wl_proxy_get_version") orelse return error.WaylandUnavailable,
            .iface_registry = lib.lookup(*const WlInterface, "wl_registry_interface") orelse return error.WaylandUnavailable,
            .iface_compositor = lib.lookup(*const WlInterface, "wl_compositor_interface") orelse return error.WaylandUnavailable,
            .iface_surface = lib.lookup(*const WlInterface, "wl_surface_interface") orelse return error.WaylandUnavailable,
            .iface_region = lib.lookup(*const WlInterface, "wl_region_interface"),
            .iface_seat = lib.lookup(*const WlInterface, "wl_seat_interface") orelse return error.WaylandUnavailable,
            .iface_pointer = lib.lookup(*const WlInterface, "wl_pointer_interface") orelse return error.WaylandUnavailable,
            .iface_keyboard = lib.lookup(*const WlInterface, "wl_keyboard_interface") orelse return error.WaylandUnavailable,
            .iface_output = lib.lookup(*const WlInterface, "wl_output_interface") orelse return error.WaylandUnavailable,
        };
    }

    fn close(self: *WlApi) void {
        self.lib.close();
    }

    fn marshal(self: *const WlApi, proxy: *WlProxy, opcode: u32, args: ?[*]WlArgument) void {
        if (self.proxy_marshal_array_flags) |f| {
            _ = f(proxy, opcode, null, self.proxy_get_version(proxy), 0, args);
        } else {
            self.proxy_marshal_array(proxy, opcode, args);
        }
    }

    fn marshalDestroy(self: *const WlApi, proxy: *WlProxy, opcode: u32) void {
        if (self.proxy_marshal_array_flags) |f| {
            _ = f(proxy, opcode, null, self.proxy_get_version(proxy), wl_marshal_flag_destroy, null);
        } else {
            self.proxy_marshal_array(proxy, opcode, null);
            self.proxy_destroy(proxy);
        }
    }

    fn marshalConstructor(
        self: *const WlApi,
        proxy: *WlProxy,
        opcode: u32,
        iface: *const WlInterface,
        args: ?[*]WlArgument,
    ) ?*WlProxy {
        if (self.proxy_marshal_array_flags) |f| {
            return f(proxy, opcode, iface, self.proxy_get_version(proxy), 0, args);
        }
        return self.proxy_marshal_array_constructor(proxy, opcode, args, iface);
    }

    fn marshalConstructorVersioned(
        self: *const WlApi,
        proxy: *WlProxy,
        opcode: u32,
        iface: *const WlInterface,
        version: u32,
        args: ?[*]WlArgument,
    ) ?*WlProxy {
        if (self.proxy_marshal_array_flags) |f| {
            return f(proxy, opcode, iface, version, 0, args);
        }
        return self.proxy_marshal_array_constructor_versioned(proxy, opcode, args, iface, version);
    }

    fn registryBind(self: *const WlApi, registry: *WlProxy, name: u32, iface: *const WlInterface, version: u32) ?*WlProxy {
        var args = [_]WlArgument{
            .{ .u = name },
            .{ .s = iface.name },
            .{ .u = version },
            .{ .o = null },
        };
        return self.marshalConstructorVersioned(registry, 0, iface, version, &args);
    }

    fn clampVersion(advertised: u32, iface: *const WlInterface, max_supported: u32) u32 {
        const iface_ver: u32 = @intCast(@max(1, iface.version));
        return @max(1, @min(advertised, @min(iface_ver, max_supported)));
    }
};

// ── Wayland Coordinate, Button, Scroll & Key Mapping Helpers ────────────────

fn wlFixedToF32(fixed: i32) f32 {
    return @as(f32, @floatFromInt(fixed)) / 256.0;
}

fn mapLinuxButton(button: u32) ?ui.Button {
    return switch (button) {
        btn_left => .left,
        btn_right => .right,
        btn_middle => .middle,
        btn_side => .x1,
        btn_extra => .x2,
        else => null,
    };
}

fn isPreciseAxisSource(source: u32) bool {
    return source == wl_pointer_axis_source_finger or source == wl_pointer_axis_source_continuous;
}

fn scrollDeltaFromWayland(axis_px: f32, source: u32, horizontal: bool) f32 {
    // Win32 / macOS emit positive dy for scrolling UP (towards top of document)
    // and negative dy for scrolling DOWN, scaled so 1 wheel notch = 1.0 (40 DIPs
    // in UiContext.platformEvent). Wayland wl_pointer.axis emits positive values
    // for scrolling DOWN/RIGHT in surface-local pixels (~15px per mouse detent).
    const divisor: f32 = switch (source) {
        wl_pointer_axis_source_finger, wl_pointer_axis_source_continuous => 40.0,
        else => 15.0,
    };
    const scaled = axis_px / divisor;
    return if (horizontal) scaled else -scaled;
}

const MappedKey = struct {
    code: u32,
    extended: bool = false,
};

fn keysymToVk(sym: u32) MappedKey {
    return switch (sym) {
        0xff08 => .{ .code = 8 }, // BackSpace
        0xff09, 0xfe20 => .{ .code = 9 }, // Tab / ISO_Left_Tab
        0xff0d => .{ .code = 13 }, // Return
        0xff8d => .{ .code = 13, .extended = true }, // KP_Enter
        0xff1b => .{ .code = 27 }, // Escape
        0x0020 => .{ .code = 32 }, // space
        0xff55, 0xff9a => .{ .code = 33, .extended = true }, // Page_Up
        0xff56, 0xff9b => .{ .code = 34, .extended = true }, // Page_Down
        0xff57, 0xff9c => .{ .code = 35, .extended = true }, // End
        0xff50, 0xff95 => .{ .code = 36, .extended = true }, // Home
        0xff51, 0xff96 => .{ .code = 37, .extended = true }, // Left
        0xff52, 0xff97 => .{ .code = 38, .extended = true }, // Up
        0xff53, 0xff98 => .{ .code = 39, .extended = true }, // Right
        0xff54, 0xff99 => .{ .code = 40, .extended = true }, // Down
        0xff63, 0xff9e => .{ .code = 45, .extended = true }, // Insert
        0xffff, 0xff9f => .{ .code = 46, .extended = true }, // Delete
        0xffbe...0xffc9 => .{ .code = 112 + (sym - 0xffbe) }, // F1..F12
        'a'...'z' => .{ .code = sym - ('a' - 'A') },
        'A'...'Z' => .{ .code = sym },
        '0'...'9' => .{ .code = sym },
        ';', ':' => .{ .code = 0xBA },
        '=', '+' => .{ .code = 0xBB },
        ',', '<' => .{ .code = 0xBC },
        '-', '_' => .{ .code = 0xBD },
        '.', '>' => .{ .code = 0xBE },
        '/', '?' => .{ .code = 0xBF },
        '`', '~' => .{ .code = 0xC0 },
        '[', '{' => .{ .code = 0xDB },
        '\\', '|' => .{ .code = 0xDC },
        ']', '}' => .{ .code = 0xDD },
        '\'', '"' => .{ .code = 0xDE },
        else => .{ .code = 0 },
    };
}

fn evdevToVk(key: u32) MappedKey {
    return switch (key) {
        1 => .{ .code = 27 }, // KEY_ESC
        2...10 => .{ .code = '1' + (key - 2) },
        11 => .{ .code = '0' },
        12 => .{ .code = 0xBD }, // KEY_MINUS
        13 => .{ .code = 0xBB }, // KEY_EQUAL
        14 => .{ .code = 8 }, // KEY_BACKSPACE
        15 => .{ .code = 9 }, // KEY_TAB
        16 => .{ .code = 'Q' },
        17 => .{ .code = 'W' },
        18 => .{ .code = 'E' },
        19 => .{ .code = 'R' },
        20 => .{ .code = 'T' },
        21 => .{ .code = 'Y' },
        22 => .{ .code = 'U' },
        23 => .{ .code = 'I' },
        24 => .{ .code = 'O' },
        25 => .{ .code = 'P' },
        26 => .{ .code = 0xDB }, // KEY_LEFTBRACE
        27 => .{ .code = 0xDD }, // KEY_RIGHTBRACE
        28 => .{ .code = 13 }, // KEY_ENTER
        30 => .{ .code = 'A' },
        31 => .{ .code = 'S' },
        32 => .{ .code = 'D' },
        33 => .{ .code = 'F' },
        34 => .{ .code = 'G' },
        35 => .{ .code = 'H' },
        36 => .{ .code = 'J' },
        37 => .{ .code = 'K' },
        38 => .{ .code = 'L' },
        39 => .{ .code = 0xBA }, // KEY_SEMICOLON
        40 => .{ .code = 0xDE }, // KEY_APOSTROPHE
        41 => .{ .code = 0xC0 }, // KEY_GRAVE
        43 => .{ .code = 0xDC }, // KEY_BACKSLASH
        44 => .{ .code = 'Z' },
        45 => .{ .code = 'X' },
        46 => .{ .code = 'C' },
        47 => .{ .code = 'V' },
        48 => .{ .code = 'B' },
        49 => .{ .code = 'N' },
        50 => .{ .code = 'M' },
        51 => .{ .code = 0xBC }, // KEY_COMMA
        52 => .{ .code = 0xBE }, // KEY_DOT
        53 => .{ .code = 0xBF }, // KEY_SLASH
        57 => .{ .code = 32 }, // KEY_SPACE
        59...68 => .{ .code = 112 + (key - 59) }, // KEY_F1..KEY_F10
        87 => .{ .code = 122 }, // KEY_F11
        88 => .{ .code = 123 }, // KEY_F12
        96 => .{ .code = 13, .extended = true }, // KEY_KPENTER
        102 => .{ .code = 36, .extended = true }, // KEY_HOME
        103 => .{ .code = 38, .extended = true }, // KEY_UP
        104 => .{ .code = 33, .extended = true }, // KEY_PAGEUP
        105 => .{ .code = 37, .extended = true }, // KEY_LEFT
        106 => .{ .code = 39, .extended = true }, // KEY_RIGHT
        107 => .{ .code = 35, .extended = true }, // KEY_END
        108 => .{ .code = 40, .extended = true }, // KEY_DOWN
        109 => .{ .code = 34, .extended = true }, // KEY_PAGEDOWN
        110 => .{ .code = 45, .extended = true }, // KEY_INSERT
        111 => .{ .code = 46, .extended = true }, // KEY_DELETE
        else => .{ .code = 0 },
    };
}

fn mapWaylandKey(evdev_key: u32, keysym: u32) MappedKey {
    const from_sym = keysymToVk(keysym);
    if (from_sym.code != 0) return from_sym;
    return evdevToVk(evdev_key);
}

fn hitToXdgResizeEdge(hit: ui.Hit) ?u32 {
    return switch (hit) {
        .top => xdg_toplevel_resize_edge_top,
        .bottom => xdg_toplevel_resize_edge_bottom,
        .left => xdg_toplevel_resize_edge_left,
        .top_left => xdg_toplevel_resize_edge_top_left,
        .bottom_left => xdg_toplevel_resize_edge_bottom_left,
        .right => xdg_toplevel_resize_edge_right,
        .top_right => xdg_toplevel_resize_edge_top_right,
        .bottom_right => xdg_toplevel_resize_edge_bottom_right,
        .client, .caption => null,
    };
}

// ── Non-blocking Wakeup Channel (eventfd with pipe fallback) ────────────────

pub const WakeChannel = struct {
    read_fd: std.c.fd_t = -1,
    write_fd: std.c.fd_t = -1,
    is_eventfd: bool = false,

    pub fn open() !WakeChannel {
        if (builtin.os.tag == .linux) {
            const efd = std.c.eventfd(0, std.os.linux.EFD.NONBLOCK | std.os.linux.EFD.CLOEXEC);
            if (efd >= 0) {
                return .{ .read_fd = efd, .write_fd = efd, .is_eventfd = true };
            }
        }
        var fds: [2]std.c.fd_t = .{ -1, -1 };
        if (builtin.os.tag == .linux) {
            const rc = std.os.linux.pipe2(&fds, .{ .NONBLOCK = true, .CLOEXEC = true });
            if (std.os.linux.errno(rc) == .SUCCESS) {
                return .{ .read_fd = fds[0], .write_fd = fds[1], .is_eventfd = false };
            }
        }
        if (std.c.pipe(&fds) != 0) return error.WakePipeFailed;
        setNonBlocking(fds[0]);
        setNonBlocking(fds[1]);
        return .{ .read_fd = fds[0], .write_fd = fds[1], .is_eventfd = false };
    }

    fn setNonBlocking(fd: std.c.fd_t) void {
        const flags = std.c.fcntl(fd, std.c.F.GETFL, @as(c_int, 0));
        if (flags >= 0) {
            const nonblock: c_int = @bitCast(std.c.O{ .NONBLOCK = true });
            _ = std.c.fcntl(fd, std.c.F.SETFL, flags | nonblock);
        }
        _ = std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
    }

    pub fn close(self: *WakeChannel) void {
        if (self.is_eventfd) {
            if (self.read_fd >= 0) _ = std.c.close(self.read_fd);
        } else {
            if (self.read_fd >= 0) _ = std.c.close(self.read_fd);
            if (self.write_fd >= 0) _ = std.c.close(self.write_fd);
        }
        self.* = .{};
    }

    pub fn signal(self: *const WakeChannel) void {
        if (self.write_fd < 0) return;
        if (self.is_eventfd) {
            const one: u64 = 1;
            _ = std.c.write(self.write_fd, std.mem.asBytes(&one), @sizeOf(u64));
        } else {
            const byte = [1]u8{1};
            _ = std.c.write(self.write_fd, &byte, 1);
        }
    }

    pub fn drain(self: *const WakeChannel) bool {
        if (self.read_fd < 0) return false;
        if (self.is_eventfd) {
            var count: u64 = 0;
            return std.c.read(self.read_fd, std.mem.asBytes(&count), @sizeOf(u64)) == @sizeOf(u64);
        }
        var drained = false;
        var buf: [64]u8 = undefined;
        while (true) {
            const n = std.c.read(self.read_fd, &buf, buf.len);
            if (n > 0) {
                drained = true;
                continue;
            }
            break;
        }
        return drained;
    }
};

// ── Niri IPC Focus Helper (fallback when no compositor ActivationToken was sent) ──

fn sendUnixJsonLine(a: std.mem.Allocator, socket_path: []const u8, payload: []const u8) ![]u8 {
    if (socket_path.len == 0 or socket_path.len >= @typeInfo(@FieldType(std.c.sockaddr.un, "path")).array.len) {
        return error.InvalidSocketPath;
    }
    const fd = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM | std.c.SOCK.CLOEXEC, 0);
    if (fd < 0) return error.SocketFailed;
    defer _ = std.c.close(fd);

    const tv = std.c.timeval{ .sec = 0, .usec = 200_000 };
    _ = std.c.setsockopt(fd, std.c.SOL.SOCKET, std.c.SO.RCVTIMEO, std.mem.asBytes(&tv), @sizeOf(std.c.timeval));
    _ = std.c.setsockopt(fd, std.c.SOL.SOCKET, std.c.SO.SNDTIMEO, std.mem.asBytes(&tv), @sizeOf(std.c.timeval));

    var addr = std.mem.zeroes(std.c.sockaddr.un);
    addr.family = std.c.AF.UNIX;
    @memcpy(addr.path[0..socket_path.len], socket_path);
    const addr_len: std.c.socklen_t = @intCast(@offsetOf(std.c.sockaddr.un, "path") + socket_path.len + 1);
    if (std.c.connect(fd, @ptrCast(&addr), addr_len) != 0) return error.ConnectFailed;

    var written: usize = 0;
    while (written < payload.len) {
        const n = std.c.send(fd, payload.ptr + written, payload.len - written, std.c.MSG.NOSIGNAL);
        if (n < 0) {
            if (std.c._errno().* == @backingInt(std.c.E.INTR)) continue;
            return error.WriteFailed;
        }
        if (n == 0) return error.WriteFailed;
        written += @intCast(n);
    }

    var reply: std.ArrayList(u8) = .empty;
    errdefer reply.deinit(a);
    var buf: [4096]u8 = undefined;
    while (reply.items.len < 256 * 1024) {
        const n = std.c.read(fd, &buf, buf.len);
        if (n < 0) {
            if (std.c._errno().* == @backingInt(std.c.E.INTR)) continue;
            break;
        }
        if (n == 0) break;
        const slice = buf[0..@intCast(n)];
        if (std.mem.indexOfScalar(u8, slice, '\n')) |nl| {
            try reply.appendSlice(a, slice[0..nl]);
            break;
        }
        try reply.appendSlice(a, slice);
    }
    return try reply.toOwnedSlice(a);
}

fn focusNiriWindow(socket_path: []const u8, pid: u32, app_id: []const u8) bool {
    const a = std.heap.c_allocator;
    const raw = sendUnixJsonLine(a, socket_path, "\"Windows\"\n") catch return false;
    defer a.free(raw);

    const NiriWindow = struct {
        id: u64,
        pid: ?i64 = null,
        app_id: ?[]const u8 = null,
        is_focused: bool = false,
    };
    const NiriReply = struct {
        Ok: ?struct {
            Windows: []const NiriWindow = &.{},
        } = null,
    };
    const parsed = std.json.parseFromSlice(NiriReply, a, raw, .{ .ignore_unknown_fields = true }) catch return false;
    defer parsed.deinit();
    const ok = parsed.value.Ok orelse return false;

    var chosen: ?NiriWindow = null;
    for (ok.Windows) |w| {
        if (w.pid) |wpid| {
            if (wpid == @as(i64, pid)) {
                if (chosen == null or (w.app_id != null and std.mem.eql(u8, w.app_id.?, app_id))) {
                    chosen = w;
                }
            }
        }
    }
    if (chosen == null and app_id.len > 0) {
        for (ok.Windows) |w| {
            if (w.app_id) |aid| {
                if (std.mem.eql(u8, aid, app_id)) {
                    chosen = w;
                    break;
                }
            }
        }
    }
    const target = chosen orelse return false;
    if (target.is_focused) return true;

    var cmd_buf: [128]u8 = undefined;
    const cmd = std.fmt.bufPrint(&cmd_buf, "{{\"Action\":{{\"FocusWindow\":{{\"id\":{d}}}}}}}\n", .{target.id}) catch return false;
    const ack = sendUnixJsonLine(a, socket_path, cmd) catch return false;
    a.free(ack);
    return true;
}

fn spawnNiriFocus(socket_path: []const u8, pid: u32, app_id: []const u8) void {
    const a = std.heap.c_allocator;
    const Job = struct {
        path: []u8,
        pid: u32,
        app_id: []const u8,
        fn run(job: *@This()) void {
            defer {
                std.heap.c_allocator.free(job.path);
                std.heap.c_allocator.destroy(job);
            }
            _ = focusNiriWindow(job.path, job.pid, job.app_id);
        }
    };
    const job = a.create(Job) catch return;
    job.path = a.dupe(u8, socket_path) catch {
        a.destroy(job);
        return;
    };
    job.pid = pid;
    job.app_id = app_id;
    const th = std.Thread.spawn(.{}, Job.run, .{job}) catch {
        a.free(job.path);
        a.destroy(job);
        return;
    };
    th.detach();
}

// ── Wayland Window Backend (ZUI VK_KHR_wayland_surface contract) ─────

pub const Window = struct {
    wl: ?WlApi = null,
    display: ?*WlDisplay = null,
    registry: ?*WlProxy = null,
    compositor: ?*WlProxy = null,
    wl_surface: ?*WlProxy = null,
    xdg_wm_base: ?*WlProxy = null,
    xdg_surface: ?*WlProxy = null,
    xdg_toplevel: ?*WlProxy = null,
    xdg_activation: ?*WlProxy = null,
    xdg_activation_name: ?u32 = null,
    activation_token_proxy: ?*WlProxy = null,
    pending_activation_mu: LinuxSpinLock = .{},
    pending_activation_token: ?[]u8 = null,
    pending_bring_to_front: bool = false,
    last_input_serial: u32 = 0,
    seat: ?*WlProxy = null,
    pointer: ?*WlProxy = null,
    keyboard: ?*WlProxy = null,
    seat_name: ?u32 = null,
    text_manager: ?*WlProxy = null,
    text_manager_name: ?u32 = null,
    text_input: ?*WlProxy = null,
    ime: WaylandIme = .{},
    cursor_shape_manager: ?*WlProxy = null,
    cursor_shape_manager_name: ?u32 = null,
    cursor_shape_device: ?*WlProxy = null,
    outputs: std.ArrayList(Output) = .empty,
    seen_surface_enter: bool = false,
    preferred_scale: ?i32 = null,
    mapped: bool = false,

    xkb: ?XkbApi = null,
    xkb_ctx: ?*XkbContext = null,
    xkb_keymap: ?*XkbKeymap = null,
    xkb_state: ?*XkbState = null,

    wake: WakeChannel = .{},
    dpi: u32 = 96,
    scale_factor: i32 = 1,
    frequency: i64 = 1_000_000_000,
    refresh_hz: u32 = 60,
    logical_width: u32 = 1600,
    logical_height: u32 = 1020,
    width: u32 = 1600,
    height: u32 = 1020,
    normal_width: u32 = 1600,
    normal_height: u32 = 1020,
    pending_width: i32 = 0,
    pending_height: i32 = 0,
    pending_maximized: bool = false,
    pending_fullscreen: bool = false,
    pending_activated: bool = false,
    configured: bool = false,
    initialized: bool = false,
    maximized: bool = false,
    fullscreen: bool = false,
    minimized: bool = false,
    hidden_to_tray: bool = false,
    display_disconnected: bool = false,
    surface_invalidated: bool = false,
    has_focus: bool = false,
    appearance_changed: bool = false,
    tray: ?*linux_tray.Tray = null,
    pending_tray_show: std.atomic.Value(bool) = .init(false),
    pending_tray_host_lost: std.atomic.Value(bool) = .init(false),
    pending_tray_quit: std.atomic.Value(bool) = .init(false),

    context: *anyopaque = undefined,
    handler: ui.Handler = undefined,
    title_height: i32 = 50,
    caption_buttons_width: i32 = 138,
    caption_exclusions: []const Rect = &.{},
    modal: bool = false,
    cursor: ui.Cursor = .arrow,
    timer_deadline_ns: ?i64 = null,
    frame_start: i64 = 0,
    timer_fired: bool = false,

    // Pointer state
    pointer_x: i32 = 0,
    pointer_y: i32 = 0,
    pointer_enter_serial: u32 = 0,
    pointer_inside: bool = false,
    last_caption_click_ms: u64 = 0,
    axis_raw_dx: f32 = 0,
    axis_raw_dy: f32 = 0,
    axis_source: u32 = wl_pointer_axis_source_wheel,
    axis_pending: bool = false,
    axis_stopped: bool = false,
    axis_precise_active: bool = false,

    // Keyboard modifier & repeat state
    mod_shift: bool = false,
    mod_ctrl: bool = false,
    mod_alt: bool = false,
    mod_super: bool = false,
    repeat_rate: i32 = 25,
    repeat_delay: i32 = 400,
    repeat_evdev: ?u32 = null,
    repeat_deadline_ms: ?u64 = null,

    const Output = struct {
        name: u32,
        proxy: *WlProxy,
        entered: bool = false,
        hz: u32 = 60,
        scale: i32 = 1,
    };

    const registry_listener = WlRegistryListener{
        .global = onRegistryGlobal,
        .global_remove = onRegistryGlobalRemove,
    };
    const surface_listener = WlSurfaceListener{
        .enter = onSurfaceEnter,
        .leave = onSurfaceLeave,
        .preferred_buffer_scale = onSurfacePreferredBufferScale,
        .preferred_buffer_transform = onSurfacePreferredBufferTransform,
    };
    const output_listener = WlOutputListener{
        .geometry = onOutputGeometry,
        .mode = onOutputMode,
        .done = onOutputDone,
        .scale = onOutputScale,
        .name = onOutputName,
        .description = onOutputDescription,
    };
    const seat_listener = WlSeatListener{
        .capabilities = onSeatCapabilities,
        .name = onSeatName,
    };
    const pointer_listener = WlPointerListener{
        .enter = onPointerEnter,
        .leave = onPointerLeave,
        .motion = onPointerMotion,
        .button = onPointerButton,
        .axis = onPointerAxis,
        .frame = onPointerFrame,
        .axis_source = onPointerAxisSource,
        .axis_stop = onPointerAxisStop,
        .axis_discrete = onPointerAxisDiscrete,
    };
    const keyboard_listener = WlKeyboardListener{
        .keymap = onKeyboardKeymap,
        .enter = onKeyboardEnter,
        .leave = onKeyboardLeave,
        .key = onKeyboardKey,
        .modifiers = onKeyboardModifiers,
        .repeat_info = onKeyboardRepeatInfo,
    };
    const text_input_listener = TextInputListener{
        .enter = onTextEnter,
        .leave = onTextLeave,
        .preedit_string = onPreedit,
        .commit_string = onCommitString,
        .delete_surrounding_text = onDeleteSurrounding,
        .done = onTextDone,
    };
    const xdg_wm_base_listener = XdgWmBaseListener{
        .ping = onXdgWmBasePing,
    };
    const xdg_surface_listener = XdgSurfaceListener{
        .configure = onXdgSurfaceConfigure,
    };
    const xdg_toplevel_listener = XdgToplevelListener{
        .configure = onXdgToplevelConfigure,
        .close = onXdgToplevelClose,
    };
    const xdg_activation_token_listener = XdgActivationTokenListener{
        .done = onActivationTokenDone,
    };

    fn createXdgToplevel(self: *Window, start_maximized: bool, smoke: bool) !void {
        const api = self.wl orelse return error.WaylandUnavailable;
        const wl_surface = self.wl_surface orelse return error.WaylandSurfaceFailed;
        const wm_base = self.xdg_wm_base orelse return error.XdgShellUnavailable;

        const xdg_surface = if (self.xdg_surface) |existing| existing else blk: {
            var xdg_surf_args = [_]WlArgument{ .{ .o = null }, .{ .o = wl_surface } };
            const xs = api.marshalConstructor(wm_base, 2, &xdg_surface_interface, &xdg_surf_args) orelse
                return error.XdgSurfaceFailed;
            self.xdg_surface = xs;
            _ = api.proxy_add_listener(xs, &xdg_surface_listener, self);
            break :blk xs;
        };

        var top_args = [_]WlArgument{.{ .o = null }};
        const xdg_toplevel = api.marshalConstructor(xdg_surface, 1, &xdg_toplevel_interface, &top_args) orelse
            return error.XdgToplevelFailed;
        self.xdg_toplevel = xdg_toplevel;
        _ = api.proxy_add_listener(xdg_toplevel, &xdg_toplevel_listener, self);

        // Configure title, app_id (matching StartupWMClass=kephal), and minimum window size.
        var title_args = [_]WlArgument{.{ .s = "Kephal" }};
        api.marshal(xdg_toplevel, 2, &title_args); // xdg_toplevel.set_title
        var app_id_args = [_]WlArgument{.{ .s = "kephal" }};
        api.marshal(xdg_toplevel, 3, &app_id_args); // xdg_toplevel.set_app_id
        var min_args = [_]WlArgument{ .{ .i = 740 }, .{ .i = 560 } };
        api.marshal(xdg_toplevel, 8, &min_args); // xdg_toplevel.set_min_size
        if (start_maximized and !smoke) {
            self.maximized = true;
            api.marshal(xdg_toplevel, 9, null); // xdg_toplevel.set_maximized
        }

        // Initial empty commit triggers compositor's first xdg_surface.configure.
        self.configured = false;
        self.seen_surface_enter = false;
        self.updateOpaqueRegion();
        api.marshal(wl_surface, 6, null); // wl_surface.commit
    }

    pub fn open(self: *Window, ctx: *anyopaque, cb: ui.Handler, smoke: bool) !void {
        return self.openConfigured(ctx, cb, smoke, .{});
    }

    pub fn openConfigured(self: *Window, ctx: *anyopaque, cb: ui.Handler, smoke: bool, initial: ui.InitialWindow) !void {
        const saved_scale: u32 = if (initial.dpi) |d| @max(1, (d + 48) / 96) else 1;
        const init_w: u32 = if (initial.width) |w_px| @max(if (smoke) @as(u32, 1) else 740, (w_px + saved_scale - 1) / saved_scale) else if (smoke) 800 else 1600;
        const init_h: u32 = if (initial.height) |h_px| @max(if (smoke) @as(u32, 1) else 560, (h_px + saved_scale - 1) / saved_scale) else if (smoke) 570 else 1020;
        self.* = .{
            .context = ctx,
            .handler = cb,
            .logical_width = init_w,
            .logical_height = init_h,
            .width = init_w,
            .height = init_h,
            .normal_width = initial.width orelse init_w,
            .normal_height = initial.height orelse init_h,
        };
        errdefer self.close();

        self.wake = try WakeChannel.open();

        if (XkbApi.open()) |xkb_api| {
            self.xkb = xkb_api;
            self.xkb_ctx = xkb_api.context_new(0);
        }

        const api = try WlApi.open();
        self.wl = api;

        const display = api.display_connect(null) orelse return error.WaylandDisplayUnavailable;
        self.display = display;

        // 1. Obtain wl_registry and discover compositor, xdg_wm_base, wl_seat, wl_output.
        var reg_args = [_]WlArgument{.{ .o = null }};
        const registry = api.marshalConstructor(@ptrCast(display), 1, api.iface_registry, &reg_args) orelse
            return error.WaylandRegistryFailed;
        self.registry = registry;
        _ = api.proxy_add_listener(registry, &registry_listener, self);
        if (api.display_roundtrip(display) < 0) return error.WaylandRoundtripFailed;

        const compositor = self.compositor orelse return error.WaylandCompositorUnavailable;
        if (self.xdg_wm_base == null) return error.XdgShellUnavailable;

        // 2. Create wl_surface -> xdg_surface -> xdg_toplevel.
        var surf_args = [_]WlArgument{.{ .o = null }};
        const wl_surface = api.marshalConstructor(compositor, 0, api.iface_surface, &surf_args) orelse
            return error.WaylandSurfaceFailed;
        self.wl_surface = wl_surface;
        _ = api.proxy_add_listener(wl_surface, &surface_listener, self);

        try self.createXdgToplevel(initial.maximized, smoke);
        _ = api.display_flush(display);

        // Roundtrip to receive initial configure, seat capabilities, output mode/scale, and keymap.
        var roundtrips: usize = 0;
        while (roundtrips < 4) : (roundtrips += 1) {
            if (api.display_roundtrip(display) < 0) break;
            if (self.configured and (self.keyboard == null or self.xkb_state != null or self.xkb_ctx == null)) break;
        }
        self.applyScaleFactor(self.scale_factor, false);
        if (!smoke) {
            self.tray = linux_tray.Tray.create(.{
                .ctx = self,
                .on_show = onTrayShow,
                .on_quit = onTrayQuit,
                .on_host_lost = onTrayHostLost,
            });
        }
        self.initialized = true;
    }

    pub fn close(self: *Window) void {
        self.initialized = false;
        self.mapped = false;
        self.hidden_to_tray = false;
        self.surface_invalidated = false;
        if (self.tray) |tr| {
            tr.destroy();
            self.tray = null;
        }
        self.repeat_evdev = null;
        self.repeat_deadline_ms = null;
        if (self.takePendingActivationToken()) |tok| std.heap.c_allocator.free(tok);
        _ = self.takePendingBringToFront();

        if (self.xkb) |*xkb| {
            if (self.xkb_state) |s| xkb.state_unref(s);
            if (self.xkb_keymap) |km| xkb.keymap_unref(km);
            if (self.xkb_ctx) |c| xkb.context_unref(c);
            xkb.close();
        }
        self.xkb_state = null;
        self.xkb_keymap = null;
        self.xkb_ctx = null;
        self.xkb = null;

        if (self.wl) |*api| {
            self.releaseActivation(api);
            self.releaseSeat(api);
            self.releaseTextManager(api);
            self.releaseCursorShapeManager(api);
            self.ime.deinit();
            for (self.outputs.items) |output| releaseOutput(api, output.proxy);
            self.outputs.deinit(std.heap.c_allocator);
            self.outputs = .empty;
            if (self.xdg_toplevel) |top| {
                api.marshalDestroy(top, 0); // xdg_toplevel.destroy
                self.xdg_toplevel = null;
            }
            if (self.xdg_surface) |xs| {
                api.marshalDestroy(xs, 0); // xdg_surface.destroy
                self.xdg_surface = null;
            }
            if (self.wl_surface) |surf| {
                api.marshalDestroy(surf, 0); // wl_surface.destroy
                self.wl_surface = null;
            }
            if (self.xdg_wm_base) |wm| {
                api.marshalDestroy(wm, 0); // xdg_wm_base.destroy
                self.xdg_wm_base = null;
            }
            if (self.compositor) |comp| {
                api.proxy_destroy(comp);
                self.compositor = null;
            }
            if (self.registry) |reg| {
                api.proxy_destroy(reg);
                self.registry = null;
            }
            if (self.display) |d| {
                _ = api.display_flush(d);
                api.display_disconnect(d);
            }
            api.close();
        }
        self.display = null;
        self.wl = null;
        self.wake.close();
    }

    pub fn size(self: *const Window) ui.Size {
        return .{ .w = self.width, .h = self.height };
    }

    pub fn surface(self: *Window) @import("zui").Surface {
        return .{
            .display = if (self.display) |d| @ptrCast(d) else @ptrFromInt(1),
            .window = if (self.wl_surface) |s| @ptrCast(s) else @ptrFromInt(1),
        };
    }

    pub fn resize(self: *Window, width: u32, height: u32) void {
        const s: u32 = @intCast(@max(1, self.scale_factor));
        self.width = width;
        self.height = height;
        self.logical_width = @max(1, (width + s - 1) / s);
        self.logical_height = @max(1, (height + s - 1) / s);
        if (self.wl) |api| {
            if (self.xdg_surface) |xs| {
                var geom = [_]WlArgument{
                    .{ .i = 0 },
                    .{ .i = 0 },
                    .{ .i = @intCast(self.logical_width) },
                    .{ .i = @intCast(self.logical_height) },
                };
                api.marshal(xs, 3, &geom); // xdg_surface.set_window_geometry
            }
            if (self.display) |d| _ = api.display_flush(d);
        }
        if (self.initialized) self.send(.{ .resize = .{ .w = width, .h = height } });
    }

    pub fn caption(self: *Window, action: ui.CaptionAction) void {
        switch (action) {
            .close => self.send(.close_requested),
            .minimize => {
                self.minimized = true;
                if (self.wl) |api| {
                    if (self.xdg_toplevel) |top| api.marshal(top, 13, null); // set_minimized
                    if (self.display) |d| _ = api.display_flush(d);
                }
            },
            .maximize => {
                const want_max = !self.maximized;
                self.maximized = want_max;
                if (self.wl) |api| {
                    if (self.xdg_toplevel) |top| {
                        // 9 = set_maximized, 10 = unset_maximized
                        api.marshal(top, if (want_max) 9 else 10, null);
                    }
                    if (self.display) |d| _ = api.display_flush(d);
                }
            },
        }
    }

    pub fn queueNotificationActivation(self: *Window, activation_token: ?[]const u8, request_bring_to_front: bool) void {
        self.pending_activation_mu.lock();
        defer self.pending_activation_mu.unlock();
        if (activation_token) |tok| {
            if (tok.len > 0) {
                if (self.pending_activation_token) |old| std.heap.c_allocator.free(old);
                self.pending_activation_token = std.heap.c_allocator.dupe(u8, tok) catch null;
            }
        }
        if (request_bring_to_front) self.pending_bring_to_front = true;
    }

    pub fn takePendingActivationToken(self: *Window) ?[]u8 {
        self.pending_activation_mu.lock();
        defer self.pending_activation_mu.unlock();
        const tok = self.pending_activation_token;
        self.pending_activation_token = null;
        return tok;
    }

    fn takePendingBringToFront(self: *Window) bool {
        self.pending_activation_mu.lock();
        defer self.pending_activation_mu.unlock();
        const pending = self.pending_bring_to_front;
        self.pending_bring_to_front = false;
        return pending;
    }

    fn cancelPendingActivationToken(self: *Window, api: *const WlApi) void {
        if (self.activation_token_proxy) |tok| {
            api.marshalDestroy(tok, 4); // xdg_activation_token_v1.destroy
            self.activation_token_proxy = null;
        }
    }

    fn releaseActivation(self: *Window, api: *const WlApi) void {
        self.cancelPendingActivationToken(api);
        if (self.xdg_activation) |act| {
            api.marshalDestroy(act, 0); // xdg_activation_v1.destroy
            self.xdg_activation = null;
            self.xdg_activation_name = null;
        }
    }

    fn marshalActivate(api: *const WlApi, act: *WlProxy, surf: *WlProxy, token: []const u8) void {
        const token_z = std.heap.c_allocator.dupeSentinel(u8, token, 0) catch return;
        defer std.heap.c_allocator.free(token_z);
        var args = [_]WlArgument{ .{ .s = token_z.ptr }, .{ .o = surf } };
        api.marshal(act, 2, &args); // xdg_activation_v1.activate
    }

    fn requestSelfActivation(self: *Window, api: *const WlApi, act: *WlProxy, surf: *WlProxy) void {
        self.cancelPendingActivationToken(api);
        var args = [_]WlArgument{.{ .o = null }};
        const tok = api.marshalConstructor(act, 1, &xdg_activation_token_v1_interface, &args) orelse return;
        if (api.proxy_add_listener(tok, &xdg_activation_token_listener, self) != 0) {
            api.marshalDestroy(tok, 4);
            return;
        }
        if (self.has_focus and self.last_input_serial != 0) {
            if (self.seat) |seat| {
                var serial_args = [_]WlArgument{ .{ .u = self.last_input_serial }, .{ .o = seat } };
                api.marshal(tok, 0, &serial_args); // xdg_activation_token_v1.set_serial
            }
        }
        var app_args = [_]WlArgument{.{ .s = "kephal" }};
        api.marshal(tok, 1, &app_args); // xdg_activation_token_v1.set_app_id
        var surf_args = [_]WlArgument{.{ .o = surf }};
        api.marshal(tok, 2, &surf_args); // xdg_activation_token_v1.set_surface
        api.marshal(tok, 3, null); // xdg_activation_token_v1.commit
        self.activation_token_proxy = tok;
    }

    fn onTrayShow(ctx: ?*anyopaque) void {
        const self: *Window = @ptrCast(@alignCast(ctx orelse return));
        self.pending_tray_show.store(true, .release);
        self.postWake();
    }

    fn onTrayQuit(ctx: ?*anyopaque) void {
        const self: *Window = @ptrCast(@alignCast(ctx orelse return));
        self.pending_tray_quit.store(true, .release);
        self.postWake();
    }

    fn onTrayHostLost(ctx: ?*anyopaque) void {
        const self: *Window = @ptrCast(@alignCast(ctx orelse return));
        // Only restore on host loss if the window is actually hidden to tray;
        // never raise or steal focus for an already visible/background window.
        self.pending_tray_host_lost.store(true, .release);
        self.postWake();
    }

    pub fn trayAvailable(self: *const Window) bool {
        if (self.display_disconnected) return false;
        return if (self.tray) |tr| tr.isAvailable() else false;
    }

    pub fn setTrayLanguage(self: *Window, zh: bool) void {
        if (self.tray) |tr| tr.setLanguage(zh);
    }

    fn unmapForTray(self: *Window) void {
        self.hidden_to_tray = true;
        self.mapped = false;
        self.configured = false;
        self.seen_surface_enter = false;
        self.setFocused(false);
        if (self.wl) |api| {
            if (self.xdg_toplevel) |top| {
                api.marshalDestroy(top, 0); // xdg_toplevel.destroy
                self.xdg_toplevel = null;
            }
            if (self.xdg_surface) |xs| {
                api.marshalDestroy(xs, 0); // xdg_surface.destroy
                self.xdg_surface = null;
            }
            if (self.wl_surface) |surf| {
                var attach_args = [_]WlArgument{ .{ .o = null }, .{ .i = 0 }, .{ .i = 0 } };
                api.marshal(surf, 1, &attach_args); // wl_surface.attach(NULL, 0, 0)
                api.marshal(surf, 6, null); // wl_surface.commit
            }
            if (self.display) |d| _ = api.display_flush(d);
        }
    }

    pub fn hideToTray(self: *Window) bool {
        if (!self.trayAvailable()) return false;
        if (self.hidden_to_tray) return true;
        self.unmapForTray();
        return true;
    }

    pub fn restoreFromTray(self: *Window) void {
        const was_hidden = self.hidden_to_tray;
        self.hidden_to_tray = false;
        self.minimized = false;
        if (was_hidden or self.xdg_toplevel == null) {
            self.surface_invalidated = true;
            if (self.xdg_toplevel == null and self.wl_surface != null and self.xdg_wm_base != null) {
                self.createXdgToplevel(self.maximized, false) catch {};
            }
            if (self.wl) |api| if (self.display) |d| {
                _ = api.display_flush(d);
                var roundtrips: usize = 0;
                while (roundtrips < 2 and !self.configured) : (roundtrips += 1) {
                    if (api.display_roundtrip(d) < 0) break;
                }
            };
            self.mapped = true;
            if (self.initialized) {
                self.send(.{ .resize = .{ .w = self.width, .h = self.height } });
                self.send(.wake);
            }
        }
        self.bringToFront();
    }

    pub fn bringToFront(self: *Window) void {
        if (self.hidden_to_tray) {
            self.restoreFromTray();
            return;
        }
        _ = self.takePendingBringToFront();
        const ext_token = self.takePendingActivationToken();
        defer if (ext_token) |tok| std.heap.c_allocator.free(tok);

        // 1. Restore minimized / unmapped window state before requesting focus.
        const was_minimized = self.minimized;
        self.minimized = false;
        if (self.xdg_toplevel == null and self.wl_surface != null and self.xdg_wm_base != null) {
            self.createXdgToplevel(self.maximized, false) catch {};
        }

        // 2. Request compositor unminimize / workspace switch / focus via xdg_activation_v1.
        var activated_via_wayland = false;
        if (self.wl) |api| if (self.xdg_activation) |act| if (self.wl_surface) |surf| {
            if (ext_token) |tok| {
                if (tok.len > 0) {
                    self.cancelPendingActivationToken(&api);
                    marshalActivate(&api, act, surf, tok);
                    activated_via_wayland = true;
                }
            }
            if (!activated_via_wayland) {
                self.requestSelfActivation(&api, act, surf);
                activated_via_wayland = true;
            }
        };

        // 3. Flush surface/activation requests (and commit if restoring without xdg_activation_v1).
        if (self.wl) |api| {
            if (was_minimized and !activated_via_wayland) {
                if (self.wl_surface) |surf| {
                    self.updateOpaqueRegion();
                    api.marshal(surf, 6, null); // wl_surface.commit
                }
            }
            if (self.display) |d| _ = api.display_flush(d);
        }

        // 4. Niri IPC backstop: when running on Niri (NIRI_SOCKET), also focus our window
        //    so click-to-focus works even when the notification daemon did not provide a
        //    Wayland ActivationToken (e.g. notify-send fallback or older daemons).
        if (!self.has_focus and self.display != null) {
            if (std.c.getenv("NIRI_SOCKET")) |sock_z| {
                const sock_path = std.mem.span(sock_z);
                if (sock_path.len > 0) spawnNiriFocus(sock_path, currentPid(), "kephal");
            }
        }
    }

    pub fn titlebarInsets(_: *const Window) ui.TitlebarInsets {
        return .{ .left = 0, .right = 0, .native_window_controls = false };
    }

    pub fn refreshRate(self: *const Window) u32 {
        return self.refresh_hz;
    }

    pub fn needsInitialPresent(self: *const Window) bool {
        return !self.hidden_to_tray and self.configured and !self.minimized and !self.seen_surface_enter;
    }
    pub fn drawable(self: *const Window) bool {
        return !self.hidden_to_tray and (self.mapped or self.has_focus) and !self.minimized;
    }

    pub fn focused(self: *const Window) bool {
        return self.has_focus;
    }

    fn setFocused(self: *Window, value: bool) void {
        if (self.has_focus == value) return;
        self.has_focus = value;
        if (value) self.appearance_changed = true;
        self.send(.{ .focus_change = value });
    }

    pub fn takeAppearanceChanged(self: *Window) bool {
        const changed = self.appearance_changed;
        self.appearance_changed = false;
        return changed;
    }
    pub fn hasSurfaceInvalidated(self: *const Window) bool {
        return self.surface_invalidated;
    }
    pub fn takeSurfaceInvalidated(self: *Window) bool {
        const inv = self.surface_invalidated;
        self.surface_invalidated = false;
        return inv;
    }

    pub fn beginFrame(self: *Window, ts: i64) void {
        self.frame_start = ts;
    }

    pub fn isMinimized(self: *const Window) bool {
        return self.minimized;
    }

    pub fn isMaximized(self: *const Window) bool {
        return self.maximized;
    }

    pub fn bounds(self: *const Window) ?ui.Bounds {
        if (self.maximized or self.fullscreen) {
            return .{ .x = 0, .y = 0, .w = @intCast(self.normal_width), .h = @intCast(self.normal_height) };
        }
        return .{ .x = 0, .y = 0, .w = @intCast(self.width), .h = @intCast(self.height) };
    }

    pub fn setPosition(_: *Window, _: i32, _: i32) void {}
    pub fn inLiveResize(_: *const Window) bool {
        return false;
    }
    pub fn setBackgroundDark(_: *Window, _: bool) void {}
    pub fn setAppIcon(self: *Window, rgba: []const u8, width: u32, height: u32) void {
        if (self.tray) |tr| tr.setIconRgba(rgba, width, height);
    }

    fn scheduleWakeAt(self: *Window, at: i64) void {
        self.timer_deadline_ns = @min(self.timer_deadline_ns orelse at, at);
    }

    pub fn scheduleWakeAfterMs(self: *Window, delay_ms: u32) void {
        self.scheduleWakeAt(now() + @as(i64, @max(1, delay_ms)) * std.time.ns_per_ms);
    }

    pub fn scheduleFrameWake(self: *Window, delay_sec: f64) void {
        const start = if (self.frame_start == 0) now() else self.frame_start;
        self.scheduleWakeAt(start +| ui.wakeTicks(delay_sec, self.frequency));
    }

    pub fn cancelWake(self: *Window) void {
        self.timer_deadline_ns = null;
        self.timer_fired = false;
    }

    pub fn takeTimerFired(self: *Window) bool {
        const fired = self.timer_fired;
        self.timer_fired = false;
        return fired;
    }

    pub fn postWake(self: *const Window) void {
        self.wake.signal();
    }

    pub fn pump(self: *Window) void {
        const clock = now();
        if (self.timer_deadline_ns) |deadline| {
            if (clock >= deadline) {
                self.timer_deadline_ns = null;
                self.timer_fired = true;
                self.send(.wake);
            }
        }
        self.pumpKeyRepeat(@intCast(@divTrunc(clock, std.time.ns_per_ms)));
        if (self.wake.drain()) {
            self.send(.wake);
        }
        if (self.pending_tray_quit.swap(false, .acq_rel)) {
            self.send(.tray_quit);
            return;
        }
        if (self.pending_tray_show.swap(false, .acq_rel)) {
            self.restoreFromTray();
        }
        if (self.pending_tray_host_lost.swap(false, .acq_rel)) {
            if (self.hidden_to_tray) self.restoreFromTray();
        }
        if (self.takePendingBringToFront()) {
            self.bringToFront();
        }
        if (self.wl) |api| if (self.display) |d| {
            while (api.display_prepare_read(d) != 0) {
                if (api.display_dispatch_pending(d) < 0) {
                    self.display_disconnected = true;
                    self.send(.close_requested);
                    return;
                }
            }
            _ = api.display_flush(d);
            var wl_pfd = [_]std.c.pollfd{.{
                .fd = api.display_get_fd(d),
                .events = std.c.POLL.IN,
                .revents = 0,
            }};
            const rc = std.c.poll(&wl_pfd, 1, 0);
            if (rc > 0 and (wl_pfd[0].revents & std.c.POLL.IN) != 0) {
                _ = api.display_read_events(d);
            } else {
                api.display_cancel_read(d);
            }
            if (rc > 0 and (wl_pfd[0].revents & (std.c.POLL.ERR | std.c.POLL.HUP)) != 0) {
                self.display_disconnected = true;
                self.send(.close_requested);
                return;
            }
            _ = api.display_dispatch_pending(d);
            _ = api.display_flush(d);
        };
    }

    pub fn wait(self: *Window, animate: bool) bool {
        return self.waitRate(animate, 0);
    }

    pub fn waitRange(self: *Window, range: ui.FrameRateRange) bool {
        return self.waitRate(!range.isIdle(), range.preferred);
    }

    pub fn lowPowerMode(_: *const Window) bool {
        return false;
    }

    pub fn waitRate(self: *Window, animate: bool, max_hz: u32) bool {
        const frame_due = self.frame_start + ui.framePeriod(self.frequency, self.refresh_hz, max_hz);
        var deadline = self.timer_deadline_ns;
        if (animate) deadline = @min(deadline orelse frame_due, frame_due);
        if (self.repeat_deadline_ms) |repeat_ms| {
            const repeat_ns: i64 = @intCast(repeat_ms * std.time.ns_per_ms);
            deadline = @min(deadline orelse repeat_ns, repeat_ns);
        }
        var fds: [2]std.c.pollfd = undefined;
        var count: usize = 0;
        if (self.wake.read_fd >= 0) {
            fds[count] = .{ .fd = self.wake.read_fd, .events = std.c.POLL.IN, .revents = 0 };
            count += 1;
        }
        var wl_idx: ?usize = null;
        if (self.wl) |api| if (self.display) |d| {
            if (api.display_prepare_read(d) != 0) {
                if (api.display_dispatch_pending(d) < 0) {
                    self.display_disconnected = true;
                    self.send(.close_requested);
                }
                return animate and now() >= frame_due;
            }
            var wl_events: i16 = std.c.POLL.IN;
            if (api.display_flush(d) < 0) {
                if (std.c._errno().* == @backingInt(std.c.E.AGAIN)) {
                    wl_events |= std.c.POLL.OUT;
                }
            }
            wl_idx = count;
            fds[count] = .{ .fd = api.display_get_fd(d), .events = wl_events, .revents = 0 };
            count += 1;
        };

        var timeout: std.c.timespec = undefined;
        if (deadline) |at| {
            const ns = @max(0, at - now());
            timeout = .{ .sec = @intCast(@divTrunc(ns, std.time.ns_per_s)), .nsec = @intCast(@mod(ns, std.time.ns_per_s)) };
        }
        const rc = std.c.ppoll(&fds, @intCast(count), if (deadline != null) &timeout else null, null);
        if (wl_idx) |idx| {
            const api = self.wl.?;
            const d = self.display.?;
            const revents = fds[idx].revents;
            if (rc > 0 and (revents & std.c.POLL.IN) != 0) {
                _ = api.display_read_events(d);
            } else {
                api.display_cancel_read(d);
            }
            if (rc > 0 and (revents & std.c.POLL.OUT) != 0) {
                _ = api.display_flush(d);
            }
            if (rc > 0 and (revents & (std.c.POLL.ERR | std.c.POLL.HUP)) != 0) {
                self.display_disconnected = true;
                self.send(.close_requested);
                return false;
            }
        }
        return animate and now() >= frame_due;
    }

    pub fn monitorRefreshRate(self: *const Window) u32 {
        return self.refresh_hz;
    }

    pub fn setCursor(self: *Window, shape: ui.Cursor) void {
        if (shape == self.cursor) return;
        self.cursor = shape;
        self.applyCursor();
    }

    fn applyCursor(self: *Window) void {
        if (!self.pointer_inside) return;
        const device = self.cursor_shape_device orelse return;
        var args = [_]WlArgument{ .{ .u = self.pointer_enter_serial }, .{ .u = cursorShape(self.cursor) } };
        self.wl.?.marshal(device, 1, &args); // set_shape
    }

    fn bindCursorShape(self: *Window) void {
        const api = self.wl orelse return;
        const manager = self.cursor_shape_manager orelse return;
        const pointer = self.pointer orelse return;
        if (self.cursor_shape_device != null) return;
        var args = [_]WlArgument{ .{ .o = null }, .{ .o = pointer } };
        self.cursor_shape_device = api.marshalConstructor(manager, 1, &cursor_shape_device_interface, &args);
        self.applyCursor();
    }

    fn releaseCursorShapeManager(self: *Window, api: *const WlApi) void {
        if (self.cursor_shape_device) |device| api.marshalDestroy(device, 0);
        self.cursor_shape_device = null;
        if (self.cursor_shape_manager) |manager| api.marshalDestroy(manager, 0);
        self.cursor_shape_manager = null;
        self.cursor_shape_manager_name = null;
    }

    pub fn setImeTarget(self: *Window, target: ?ui.ImeTarget) void {
        self.ime.target = target;
        self.syncTextInput();
    }

    fn bindTextInput(self: *Window) void {
        const api = self.wl orelse return;
        const manager = self.text_manager orelse return;
        const seat = self.seat orelse return;
        if (self.text_input != null) return;
        var args = [_]WlArgument{ .{ .o = null }, .{ .o = seat } };
        const input = api.marshalConstructor(manager, 1, &text_input_interface, &args) orelse return;
        if (api.proxy_add_listener(input, &text_input_listener, self) != 0) {
            api.marshalDestroy(input, 0);
            return;
        }
        self.text_input = input;
    }

    fn commitTextInput(self: *Window, input: *WlProxy) void {
        self.wl.?.marshal(input, 7, null);
        self.ime.serial +%= 1;
    }

    fn syncTextInput(self: *Window) void {
        const input = self.text_input orelse return;
        const api = &self.wl.?;
        const next = self.ime.logicalTarget(self.scale_factor);
        if (self.ime.active) |previous| {
            if (next == null or !WaylandIme.sameEditor(previous, next.?)) {
                api.marshal(input, 2, null); // disable the old editor
                self.commitTextInput(input);
                self.ime.deactivate();
            } else if (self.ime.defer_updates or std.meta.eql(previous.caret, next.?.caret)) return;
        }
        const target = next orelse return;
        if (self.ime.active == null) {
            api.marshal(input, 1, null); // enable
            const hint: u32 = if (target.password) 0x40 | 0x80 else if (target.multiline) 0x200 else 0;
            var content = [_]WlArgument{ .{ .u = hint }, .{ .u = if (target.password) 8 else 0 } };
            api.marshal(input, 5, &content); // set_content_type
        }
        const r = target.caret;
        var rect = [_]WlArgument{ .{ .i = r.x }, .{ .i = r.y }, .{ .i = r.w }, .{ .i = r.h } };
        api.marshal(input, 6, &rect); // set_cursor_rectangle
        self.commitTextInput(input);
        self.ime.active = target;
    }

    fn leaveTextInput(self: *Window) void {
        // Disable an enabled text input on leave and before destroy. Hyprland
        // keeps it enabled across leave, so the enable at the next enter is a
        // plain commit and the input method stays inactive. On destroy alone it
        // sends no done: fcitx5 keeps its keyboard grab after Kephal quits.
        if (self.text_input) |input| if (self.ime.active != null) {
            self.wl.?.marshal(input, 2, null); // disable
            self.commitTextInput(input);
        };
        if (self.ime.composing and self.initialized) self.send(.ime_end);
        self.ime.deactivate();
        self.ime.entered = false;
    }

    fn releaseTextInput(self: *Window, api: *const WlApi) void {
        self.leaveTextInput();
        if (self.text_input) |input| api.marshalDestroy(input, 0);
        self.text_input = null;
        self.ime.serial = 0;
        self.ime.retired_serial = null;
    }

    fn releaseTextManager(self: *Window, api: *const WlApi) void {
        if (self.text_input != null) self.releaseTextInput(api);
        if (self.text_manager) |manager| api.marshalDestroy(manager, 0);
        self.text_manager = null;
        self.text_manager_name = null;
    }

    fn releaseSeat(self: *Window, api: *const WlApi) void {
        self.releaseTextInput(api);
        self.releasePointer(api);
        self.releaseKeyboard(api);
        if (self.seat) |seat| {
            if (api.proxy_get_version(seat) >= 5) api.marshalDestroy(seat, 3) else api.proxy_destroy(seat);
        }
        self.seat = null;
        self.seat_name = null;
    }

    pub fn clipboardWrite(_: *Window, utf8: []const u8) !void {
        var env = try clipboardEnvironment(std.heap.c_allocator);
        defer env.deinit();
        writeClipboardBytes(&.{"wl-copy"}, utf8, &env) catch
            writeClipboardBytes(&.{ "xclip", "-selection", "clipboard" }, utf8, &env) catch
            return error.Clipboard;
    }

    pub fn clipboardRead(_: *Window, allocator: std.mem.Allocator) ![]u8 {
        var env = try clipboardEnvironment(allocator);
        defer env.deinit();
        return clipboardReadTextWithEnviron(allocator, &env, processEnviron());
    }

    // ── Internal helpers & Wayland protocol listeners ───────────────────────

    fn send(self: *Window, event: ui.Event) void {
        self.handler(self.context, event);
    }

    fn fromData(data: ?*anyopaque) ?*Window {
        const ptr = data orelse return null;
        return @ptrCast(@alignCast(ptr));
    }

    fn releasePointer(self: *Window, api: *const WlApi) void {
        self.pointer_inside = false;
        if (self.cursor_shape_device) |device| api.marshalDestroy(device, 0);
        self.cursor_shape_device = null;
        if (self.pointer) |p| {
            if (api.proxy_get_version(p) >= 3) {
                api.marshalDestroy(p, 1); // wl_pointer.release
            } else {
                api.proxy_destroy(p);
            }
            self.pointer = null;
        }
    }

    fn releaseKeyboard(self: *Window, api: *const WlApi) void {
        if (self.keyboard) |kb| {
            if (api.proxy_get_version(kb) >= 3) {
                api.marshalDestroy(kb, 0); // wl_keyboard.release
            } else {
                api.proxy_destroy(kb);
            }
            self.keyboard = null;
        }
    }

    /// Mark the entire opaque surface so Wayland compositors skip behind-window
    /// alpha blending and can promote the window to Direct Scanout / hardware overlay.
    fn updateOpaqueRegion(self: *Window) void {
        const api = self.wl orelse return;
        const compositor = self.compositor orelse return;
        const surf = self.wl_surface orelse return;
        const region_iface = api.iface_region orelse return;
        var create_args = [_]WlArgument{.{ .o = null }};
        const region = api.marshalConstructor(compositor, 1, region_iface, &create_args) orelse return; // wl_compositor.create_region
        var add_args = [_]WlArgument{
            .{ .i = 0 },
            .{ .i = 0 },
            .{ .i = @intCast(self.logical_width) },
            .{ .i = @intCast(self.logical_height) },
        };
        api.marshal(region, 1, &add_args); // wl_region.add
        var set_args = [_]WlArgument{.{ .o = region }};
        api.marshal(surf, 4, &set_args); // wl_surface.set_opaque_region
        api.marshalDestroy(region, 0); // wl_region.destroy
    }

    fn applyScaleFactor(self: *Window, factor: i32, notify_events: bool) void {
        const clamped = std.math.clamp(factor, 1, 8);
        const new_dpi: u32 = @intCast(clamped * 96);
        const new_w = self.logical_width * @as(u32, @intCast(clamped));
        const new_h = self.logical_height * @as(u32, @intCast(clamped));
        const dpi_changed = new_dpi != self.dpi;
        const size_changed = new_w != self.width or new_h != self.height;
        self.scale_factor = clamped;
        self.dpi = new_dpi;
        self.width = new_w;
        self.height = new_h;
        if (self.wl) |api| {
            if (self.wl_surface) |surf| {
                if (api.proxy_get_version(surf) >= 3) {
                    var scale_args = [_]WlArgument{.{ .i = clamped }};
                    api.marshal(surf, 8, &scale_args); // wl_surface.set_buffer_scale
                }
            }
        }
        if (notify_events and self.initialized) {
            if (dpi_changed) self.send(.{ .dpi_change = new_dpi });
            if (size_changed) self.send(.{ .resize = .{ .w = new_w, .h = new_h } });
        }
    }

    fn pointerPixels(self: *const Window, fixed_x: i32, fixed_y: i32) ui.Point {
        const s: f32 = @floatFromInt(@max(1, self.scale_factor));
        return .{
            .x = @intFromFloat(@round(wlFixedToF32(fixed_x) * s)),
            .y = @intFromFloat(@round(wlFixedToF32(fixed_y) * s)),
        };
    }

    fn flushScroll(self: *Window) void {
        if (!self.axis_pending and !self.axis_stopped) return;
        const raw_dx = self.axis_raw_dx;
        const raw_dy = self.axis_raw_dy;
        const source = self.axis_source;
        const stopped = self.axis_stopped;
        self.axis_raw_dx = 0;
        self.axis_raw_dy = 0;
        self.axis_pending = false;
        self.axis_stopped = false;
        const dx = scrollDeltaFromWayland(raw_dx, source, true);
        const dy = scrollDeltaFromWayland(raw_dy, source, false);
        const precise = isPreciseAxisSource(source) or (stopped and self.axis_precise_active);
        if (precise and (dx != 0 or dy != 0) and !stopped) {
            self.axis_precise_active = true;
        }
        const ended = stopped and precise;
        if (ended) self.axis_precise_active = false;
        if (dx == 0 and dy == 0 and !ended) return;
        self.send(.{ .scroll = .{
            .at = .{ .x = self.pointer_x, .y = self.pointer_y },
            .dx = dx,
            .dy = dy,
            .precise = precise,
            .ended = ended,
        } });
    }

    fn hitTestPoint(self: *const Window, pt: ui.Point) ui.Hit {
        const hit = ui.hitTest(
            pt,
            @intCast(self.width),
            @intCast(self.height),
            self.dpi,
            self.maximized or self.fullscreen,
            self.title_height,
            self.caption_buttons_width,
        );
        if (hit == .caption) {
            if (self.modal) return .client;
            const scale = @as(f32, @floatFromInt(self.dpi)) / 96.0;
            const dip_x = @as(f32, @floatFromInt(pt.x)) / scale;
            const dip_y = @as(f32, @floatFromInt(pt.y)) / scale;
            for (self.caption_exclusions) |r| {
                if (r.contains(.{ .x = dip_x, .y = dip_y })) return .client;
            }
        }
        return hit;
    }

    fn emitKeyEvent(self: *Window, evdev_key: u32, down: bool, repeated: bool) void {
        const xkb_keycode = evdev_key + 8;
        var keysym: u32 = 0;
        if (self.xkb) |xkb| {
            if (self.xkb_state) |state| {
                keysym = xkb.state_key_get_one_sym(state, xkb_keycode);
            }
        }
        const mapped = mapWaylandKey(evdev_key, keysym);
        const k = ui.Key{
            .code = mapped.code,
            .scan = @truncate(evdev_key),
            .extended = mapped.extended,
            .repeated = repeated,
            .shift = self.mod_shift,
            .ctrl = self.mod_ctrl,
            .alt = self.mod_alt,
            .super = self.mod_super,
        };
        self.send(if (down) .{ .key_down = k } else .{ .key_up = k });

        // Unconsumed keys still arrive through wl_keyboard when an IME is
        // available. Keep XKB for those keys, but never echo a live preedit.
        if (down and !self.ime.composing and !self.mod_ctrl and !self.mod_alt and !self.mod_super) {
            if (self.xkb) |xkb| {
                if (self.xkb_state) |state| {
                    var utf8_buf: [64]u8 = undefined;
                    const n = xkb.state_key_get_utf8(state, xkb_keycode, &utf8_buf, utf8_buf.len);
                    if (n > 0) {
                        const len: usize = @min(@as(usize, @intCast(n)), utf8_buf.len - 1);
                        if (!(len == 1 and (utf8_buf[0] < 0x20 or utf8_buf[0] == 0x7f))) {
                            self.send(.{ .text_input = utf8_buf[0..len] });
                        }
                    }
                }
            }
        }
    }

    fn pumpKeyRepeat(self: *Window, cur_ms: u64) void {
        const evdev = self.repeat_evdev orelse return;
        const deadline = self.repeat_deadline_ms orelse return;
        if (self.repeat_rate <= 0) {
            self.repeat_deadline_ms = null;
            return;
        }
        if (cur_ms < deadline) return;
        const interval_ms: u64 = @max(1, @as(u64, @intCast(@divTrunc(1000, self.repeat_rate))));
        var next_deadline = deadline;
        var steps: usize = 0;
        while (cur_ms >= next_deadline and steps < 8) : (steps += 1) {
            self.emitKeyEvent(evdev, true, true);
            next_deadline += interval_ms;
            if (self.repeat_evdev == null) return;
        }
        self.repeat_deadline_ms = if (next_deadline <= cur_ms) cur_ms + interval_ms else next_deadline;
    }

    // ── Wayland C callbacks ─────────────────────────────────────────────────

    fn onRegistryGlobal(data: ?*anyopaque, registry: *WlProxy, name: u32, interface_z: [*:0]const u8, version: u32) callconv(.c) void {
        const self = fromData(data) orelse return;
        const api = self.wl orelse return;
        const iface_name = std.mem.span(interface_z);

        if (std.mem.eql(u8, iface_name, "wl_compositor") and self.compositor == null) {
            const ver = WlApi.clampVersion(version, api.iface_compositor, 6);
            self.compositor = api.registryBind(registry, name, api.iface_compositor, ver);
        } else if (std.mem.eql(u8, iface_name, "xdg_wm_base") and self.xdg_wm_base == null) {
            const ver = WlApi.clampVersion(version, &xdg_wm_base_interface, 2);
            if (api.registryBind(registry, name, &xdg_wm_base_interface, ver)) |wm| {
                self.xdg_wm_base = wm;
                _ = api.proxy_add_listener(wm, &xdg_wm_base_listener, self);
            }
        } else if (std.mem.eql(u8, iface_name, "wl_seat") and self.seat == null) {
            const ver = WlApi.clampVersion(version, api.iface_seat, 7);
            if (api.registryBind(registry, name, api.iface_seat, ver)) |seat| {
                self.seat = seat;
                self.seat_name = name;
                _ = api.proxy_add_listener(seat, &seat_listener, self);
                self.bindTextInput();
            }
        } else if (std.mem.eql(u8, iface_name, "zwp_text_input_manager_v3") and self.text_manager == null) {
            if (api.registryBind(registry, name, &text_manager_interface, 1)) |manager| {
                self.text_manager = manager;
                self.text_manager_name = name;
                self.bindTextInput();
            }
        } else if (std.mem.eql(u8, iface_name, "wp_cursor_shape_manager_v1") and self.cursor_shape_manager == null) {
            if (api.registryBind(registry, name, &cursor_shape_manager_interface, 1)) |manager| {
                self.cursor_shape_manager = manager;
                self.cursor_shape_manager_name = name;
                self.bindCursorShape();
            }
        } else if (std.mem.eql(u8, iface_name, "xdg_activation_v1") and self.xdg_activation == null) {
            if (api.registryBind(registry, name, &xdg_activation_v1_interface, 1)) |act| {
                self.xdg_activation = act;
                self.xdg_activation_name = name;
            }
        } else if (std.mem.eql(u8, iface_name, "wl_output")) {
            const ver = WlApi.clampVersion(version, api.iface_output, 4);
            if (api.registryBind(registry, name, api.iface_output, ver)) |out| {
                self.outputs.append(std.heap.c_allocator, .{ .name = name, .proxy = out }) catch {
                    releaseOutput(&api, out);
                    return;
                };
                _ = api.proxy_add_listener(out, &output_listener, self);
            }
        }
    }

    fn releaseOutput(api: *const WlApi, proxy: *WlProxy) void {
        if (api.proxy_get_version(proxy) >= 3) api.marshalDestroy(proxy, 0) else api.proxy_destroy(proxy);
    }

    fn onRegistryGlobalRemove(data: ?*anyopaque, _: *WlProxy, name: u32) callconv(.c) void {
        const self = fromData(data) orelse return;
        if (self.xdg_activation_name == name) return self.releaseActivation(&self.wl.?);
        if (self.text_manager_name == name) return self.releaseTextManager(&self.wl.?);
        if (self.cursor_shape_manager_name == name) return self.releaseCursorShapeManager(&self.wl.?);
        if (self.seat_name == name) {
            self.releaseSeat(&self.wl.?);
            self.repeat_evdev = null;
            self.repeat_deadline_ms = null;
            self.setFocused(false);
            return;
        }
        for (self.outputs.items, 0..) |output, i| {
            if (output.name != name) continue;
            releaseOutput(&self.wl.?, output.proxy);
            _ = self.outputs.orderedRemove(i);
            self.updateOutputs();
            return;
        }
    }

    fn outputFor(self: *Window, proxy: *WlProxy) ?*Output {
        for (self.outputs.items) |*output| if (output.proxy == proxy) return output;
        return null;
    }

    fn updateOutputs(self: *Window) void {
        var hz: u32 = 0;
        var scale: i32 = 1;
        for (self.outputs.items) |output| {
            if (!output.entered) continue;
            hz = @max(hz, output.hz);
            scale = @max(scale, output.scale);
        }
        self.mapped = self.configured and hz != 0;
        if (hz == 0 and self.outputs.items.len != 0) {
            hz = self.outputs.items[0].hz;
            scale = self.outputs.items[0].scale;
        }
        self.refresh_hz = if (hz != 0) hz else 60;
        const factor = self.preferred_scale orelse scale;
        if (factor != self.scale_factor) self.applyScaleFactor(factor, true);
    }

    fn onSurfaceEnter(data: ?*anyopaque, _: *WlProxy, proxy: *WlProxy) callconv(.c) void {
        const self = fromData(data) orelse return;
        const output = self.outputFor(proxy) orelse return;
        output.entered = true;
        self.seen_surface_enter = true;
        self.updateOutputs();
    }
    fn onSurfaceLeave(data: ?*anyopaque, _: *WlProxy, proxy: *WlProxy) callconv(.c) void {
        const self = fromData(data) orelse return;
        const output = self.outputFor(proxy) orelse return;
        output.entered = false;
        self.updateOutputs();
    }
    fn onSurfacePreferredBufferScale(data: ?*anyopaque, _: *WlProxy, factor: i32) callconv(.c) void {
        const self = fromData(data) orelse return;
        if (factor > 0) {
            self.preferred_scale = factor;
            self.updateOutputs();
        }
    }
    fn onSurfacePreferredBufferTransform(_: ?*anyopaque, _: *WlProxy, _: u32) callconv(.c) void {}

    fn onOutputGeometry(_: ?*anyopaque, _: *WlProxy, _: i32, _: i32, _: i32, _: i32, _: i32, _: [*:0]const u8, _: [*:0]const u8, _: i32) callconv(.c) void {}
    fn onOutputMode(data: ?*anyopaque, proxy: *WlProxy, flags: u32, _: i32, _: i32, refresh: i32) callconv(.c) void {
        const self = fromData(data) orelse return;
        if ((flags & wl_output_mode_current) != 0 and refresh > 0) {
            const output = self.outputFor(proxy) orelse return;
            output.hz = @intCast(std.math.clamp(@divTrunc(@as(i64, refresh) + 500, 1000), 1, 1000));
            self.updateOutputs();
        }
    }
    fn onOutputDone(_: ?*anyopaque, _: *WlProxy) callconv(.c) void {}
    fn onOutputScale(data: ?*anyopaque, proxy: *WlProxy, factor: i32) callconv(.c) void {
        const self = fromData(data) orelse return;
        if (factor > 0) {
            const output = self.outputFor(proxy) orelse return;
            output.scale = factor;
            self.updateOutputs();
        }
    }
    fn onOutputName(_: ?*anyopaque, _: *WlProxy, _: [*:0]const u8) callconv(.c) void {}
    fn onOutputDescription(_: ?*anyopaque, _: *WlProxy, _: [*:0]const u8) callconv(.c) void {}

    fn onXdgWmBasePing(data: ?*anyopaque, wm_base: *WlProxy, serial: u32) callconv(.c) void {
        const self = fromData(data) orelse return;
        const api = self.wl orelse return;
        var args = [_]WlArgument{.{ .u = serial }};
        api.marshal(wm_base, 3, &args); // xdg_wm_base.pong
        if (self.display) |d| _ = api.display_flush(d);
    }

    fn onXdgToplevelConfigure(data: ?*anyopaque, _: *WlProxy, width: i32, height: i32, states: *WlArray) callconv(.c) void {
        const self = fromData(data) orelse return;
        self.pending_width = width;
        self.pending_height = height;
        var max_state = false;
        var full_state = false;
        var act_state = false;
        if (states.data) |raw| {
            const n = states.size / @sizeOf(u32);
            const slice: [*]const u32 = @ptrCast(@alignCast(raw));
            for (slice[0..n]) |st| {
                if (st == xdg_toplevel_state_maximized) max_state = true;
                if (st == xdg_toplevel_state_fullscreen) full_state = true;
                if (st == xdg_toplevel_state_activated) act_state = true;
            }
        }
        self.pending_maximized = max_state;
        self.pending_fullscreen = full_state;
        self.pending_activated = act_state;
    }

    fn onXdgToplevelClose(data: ?*anyopaque, _: *WlProxy) callconv(.c) void {
        const self = fromData(data) orelse return;
        self.send(.close_requested);
    }

    fn onActivationTokenDone(data: ?*anyopaque, proxy: *WlProxy, token_z: [*:0]const u8) callconv(.c) void {
        const self = fromData(data) orelse return;
        const api = self.wl orelse return;
        const is_current = self.activation_token_proxy == proxy;
        if (is_current) self.activation_token_proxy = null;
        api.marshalDestroy(proxy, 4); // xdg_activation_token_v1.destroy
        if (!is_current) return;
        const act = self.xdg_activation orelse return;
        const surf = self.wl_surface orelse return;
        const token = std.mem.span(token_z);
        if (token.len == 0) return;
        marshalActivate(&api, act, surf, token);
        if (self.display) |d| _ = api.display_flush(d);
    }

    fn onXdgSurfaceConfigure(data: ?*anyopaque, xdg_surface: *WlProxy, serial: u32) callconv(.c) void {
        const self = fromData(data) orelse return;
        const api = self.wl orelse return;
        var ack_args = [_]WlArgument{.{ .u = serial }};
        api.marshal(xdg_surface, 4, &ack_args); // xdg_surface.ack_configure

        self.maximized = self.pending_maximized;
        self.fullscreen = self.pending_fullscreen;
        if (self.pending_activated) self.minimized = false;
        if (self.keyboard == null) self.setFocused(self.pending_activated);

        const scale: u32 = @intCast(@max(1, self.scale_factor));
        const next_lw: u32 = if (self.pending_width > 0) @intCast(self.pending_width) else self.logical_width;
        const next_lh: u32 = if (self.pending_height > 0) @intCast(self.pending_height) else self.logical_height;
        const next_w = next_lw * scale;
        const next_h = next_lh * scale;
        const changed = next_w != self.width or next_h != self.height or !self.configured;
        self.logical_width = next_lw;
        self.logical_height = next_lh;
        self.width = next_w;
        self.height = next_h;
        if (!self.maximized and !self.fullscreen) {
            self.normal_width = next_w;
            self.normal_height = next_h;
        }
        self.configured = true;
        if (!self.hidden_to_tray) self.mapped = true;
        self.updateOutputs();

        var geom = [_]WlArgument{
            .{ .i = 0 },
            .{ .i = 0 },
            .{ .i = @intCast(next_lw) },
            .{ .i = @intCast(next_lh) },
        };
        api.marshal(xdg_surface, 3, &geom); // xdg_surface.set_window_geometry
        self.updateOpaqueRegion();
        if (self.display) |d| _ = api.display_flush(d);

        if (changed and self.initialized) {
            self.send(.{ .resize = .{ .w = next_w, .h = next_h } });
        }
    }

    fn onSeatCapabilities(data: ?*anyopaque, seat: *WlProxy, caps: u32) callconv(.c) void {
        const self = fromData(data) orelse return;
        const api = self.wl orelse return;

        if ((caps & wl_seat_cap_pointer) != 0) {
            if (self.pointer == null) {
                var args = [_]WlArgument{.{ .o = null }};
                if (api.marshalConstructor(seat, 0, api.iface_pointer, &args)) |p| {
                    self.pointer = p;
                    _ = api.proxy_add_listener(p, &pointer_listener, self);
                    self.bindCursorShape();
                }
            }
        } else {
            self.releasePointer(&api);
        }

        if ((caps & wl_seat_cap_keyboard) != 0) {
            if (self.keyboard == null) {
                var args = [_]WlArgument{.{ .o = null }};
                if (api.marshalConstructor(seat, 1, api.iface_keyboard, &args)) |kb| {
                    self.keyboard = kb;
                    _ = api.proxy_add_listener(kb, &keyboard_listener, self);
                }
            }
        } else {
            self.releaseKeyboard(&api);
            self.repeat_evdev = null;
            self.repeat_deadline_ms = null;
            self.setFocused(self.pending_activated);
        }
    }

    fn onSeatName(_: ?*anyopaque, _: *WlProxy, _: [*:0]const u8) callconv(.c) void {}

    fn onPointerEnter(data: ?*anyopaque, _: *WlProxy, serial: u32, _: ?*WlProxy, sx: i32, sy: i32) callconv(.c) void {
        const self = fromData(data) orelse return;
        self.pointer_enter_serial = serial;
        self.pointer_inside = true;
        self.applyCursor();
        const pt = self.pointerPixels(sx, sy);
        self.pointer_x = pt.x;
        self.pointer_y = pt.y;
        self.send(.{ .pointer_move = pt });
    }

    fn onPointerLeave(data: ?*anyopaque, _: *WlProxy, _: u32, _: ?*WlProxy) callconv(.c) void {
        const self = fromData(data) orelse return;
        self.pointer_inside = false;
        if (self.axis_precise_active) self.axis_stopped = true;
        self.flushScroll();
        self.send(.pointer_leave);
    }

    fn onPointerMotion(data: ?*anyopaque, _: *WlProxy, _: u32, sx: i32, sy: i32) callconv(.c) void {
        const self = fromData(data) orelse return;
        const pt = self.pointerPixels(sx, sy);
        self.pointer_x = pt.x;
        self.pointer_y = pt.y;
        self.send(.{ .pointer_move = pt });
    }

    fn onPointerButton(data: ?*anyopaque, _: *WlProxy, serial: u32, _: u32, button: u32, state: u32) callconv(.c) void {
        const self = fromData(data) orelse return;
        self.last_input_serial = serial;
        const mapped = mapLinuxButton(button) orelse return;
        const down = state != 0;
        const pt = ui.Point{ .x = self.pointer_x, .y = self.pointer_y };

        // Native Wayland CSD interactive move / resize / double-click maximize
        if (down and mapped == .left) {
            const hit = self.hitTestPoint(pt);
            if (hit == .caption) {
                const now_ms = tickMs();
                if (now_ms -| self.last_caption_click_ms <= 350) {
                    self.last_caption_click_ms = 0;
                    self.caption(.maximize);
                    return;
                }
                self.last_caption_click_ms = now_ms;
                if (self.wl) |api| if (self.xdg_toplevel) |top| if (self.seat) |seat| {
                    var move_args = [_]WlArgument{ .{ .o = seat }, .{ .u = serial } };
                    api.marshal(top, 5, &move_args); // xdg_toplevel.move
                    if (self.display) |d| _ = api.display_flush(d);
                    return;
                };
            } else if (hitToXdgResizeEdge(hit)) |edge| {
                if (self.wl) |api| if (self.xdg_toplevel) |top| if (self.seat) |seat| {
                    var resize_args = [_]WlArgument{ .{ .o = seat }, .{ .u = serial }, .{ .u = edge } };
                    api.marshal(top, 6, &resize_args); // xdg_toplevel.resize
                    if (self.display) |d| _ = api.display_flush(d);
                    return;
                };
            }
        }

        const ev = ui.Pointer{ .at = pt, .button = mapped };
        self.send(if (down) .{ .pointer_down = ev } else .{ .pointer_up = ev });
    }

    fn onPointerAxis(data: ?*anyopaque, pointer: *WlProxy, _: u32, axis: u32, value: i32) callconv(.c) void {
        const self = fromData(data) orelse return;
        const px = wlFixedToF32(value);
        if (axis == wl_pointer_axis_vertical) {
            self.axis_raw_dy += px;
            self.axis_pending = true;
        } else if (axis == wl_pointer_axis_horizontal) {
            self.axis_raw_dx += px;
            self.axis_pending = true;
        }
        if (self.wl) |api| {
            if (api.proxy_get_version(pointer) < 5) self.flushScroll();
        }
    }

    fn onPointerFrame(data: ?*anyopaque, _: *WlProxy) callconv(.c) void {
        const self = fromData(data) orelse return;
        self.flushScroll();
        self.axis_source = wl_pointer_axis_source_wheel;
    }

    fn onPointerAxisSource(data: ?*anyopaque, _: *WlProxy, source: u32) callconv(.c) void {
        const self = fromData(data) orelse return;
        self.axis_source = source;
    }

    fn onPointerAxisStop(data: ?*anyopaque, _: *WlProxy, _: u32, axis: u32) callconv(.c) void {
        const self = fromData(data) orelse return;
        if (axis == wl_pointer_axis_vertical or axis == wl_pointer_axis_horizontal) {
            self.axis_stopped = true;
        }
    }
    fn onPointerAxisDiscrete(_: ?*anyopaque, _: *WlProxy, _: u32, _: i32) callconv(.c) void {}

    fn onTextEnter(data: ?*anyopaque, input: *WlProxy, surface_ptr: ?*WlProxy) callconv(.c) void {
        const self = fromData(data) orelse return;
        if (input != self.text_input or surface_ptr == null or surface_ptr != self.wl_surface) return;
        self.ime.entered = true;
        self.syncTextInput();
    }

    fn onTextLeave(data: ?*anyopaque, input: *WlProxy, _: ?*WlProxy) callconv(.c) void {
        const self = fromData(data) orelse return;
        if (input == self.text_input) self.leaveTextInput();
    }

    fn onPreedit(data: ?*anyopaque, input: *WlProxy, value: ?[*:0]const u8, begin: i32, end: i32) callconv(.c) void {
        const self = fromData(data) orelse return;
        if (input == self.text_input) self.ime.setPreedit(value, begin, end);
    }

    fn onCommitString(data: ?*anyopaque, input: *WlProxy, value: ?[*:0]const u8) callconv(.c) void {
        const self = fromData(data) orelse return;
        if (input == self.text_input) self.ime.setCommit(value);
    }

    fn onDeleteSurrounding(_: ?*anyopaque, _: *WlProxy, _: u32, _: u32) callconv(.c) void {
        // We don't advertise set_surrounding_text support. Never infer a
        // deletion from byte counts without the corresponding text snapshot.
    }

    fn onTextDone(data: ?*anyopaque, input: *WlProxy, serial: u32) callconv(.c) void {
        const self = fromData(data) orelse return;
        if (input != self.text_input or self.ime.active == null) return;
        if (self.ime.preedit.items.len != 0 or self.ime.commit.items.len != 0) {
            self.repeat_evdev = null;
            self.repeat_deadline_ms = null;
        }
        self.ime.done(serial, self.context, self.handler);
        self.syncTextInput();
    }

    fn onKeyboardKeymap(data: ?*anyopaque, _: *WlProxy, format: u32, fd: i32, size_u32: u32) callconv(.c) void {
        defer _ = std.c.close(fd);
        const self = fromData(data) orelse return;
        if (format != wl_keyboard_keymap_format_xkb_v1 or size_u32 == 0) return;
        const xkb = self.xkb orelse return;
        const ctx = self.xkb_ctx orelse return;

        const map_len: usize = @intCast(size_u32);
        const mapped = std.c.mmap(null, map_len, .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0);
        if (mapped == std.c.MAP_FAILED) return;
        defer _ = std.c.munmap(@alignCast(mapped), map_len);

        const str: [*:0]const u8 = @ptrCast(mapped);
        const keymap = xkb.keymap_new_from_string(ctx, str, xkb_keymap_format_text_v1, 0) orelse return;
        const state = xkb.state_new(keymap) orelse {
            xkb.keymap_unref(keymap);
            return;
        };
        if (self.xkb_state) |old_state| xkb.state_unref(old_state);
        if (self.xkb_keymap) |old_km| xkb.keymap_unref(old_km);
        self.xkb_keymap = keymap;
        self.xkb_state = state;
    }

    fn onKeyboardEnter(data: ?*anyopaque, _: *WlProxy, _: u32, _: ?*WlProxy, _: *WlArray) callconv(.c) void {
        const self = fromData(data) orelse return;
        self.minimized = false;
        self.setFocused(true);
    }

    fn onKeyboardLeave(data: ?*anyopaque, _: *WlProxy, _: u32, _: ?*WlProxy) callconv(.c) void {
        const self = fromData(data) orelse return;
        self.repeat_evdev = null;
        self.repeat_deadline_ms = null;
        self.mod_shift = false;
        self.mod_ctrl = false;
        self.mod_alt = false;
        self.mod_super = false;
        self.setFocused(false);
    }

    fn onKeyboardKey(data: ?*anyopaque, _: *WlProxy, serial: u32, _: u32, key: u32, state: u32) callconv(.c) void {
        const self = fromData(data) orelse return;
        self.last_input_serial = serial;
        if (state == wl_keyboard_key_state_pressed) {
            self.emitKeyEvent(key, true, false);
            var repeats = true;
            if (self.xkb) |xkb| {
                if (self.xkb_keymap) |km| {
                    if (xkb.keymap_key_repeats) |fn_rep| {
                        repeats = fn_rep(km, key + 8) != 0;
                    }
                }
            }
            if (repeats and !self.ime.composing and self.repeat_rate > 0 and self.repeat_delay > 0) {
                self.repeat_evdev = key;
                self.repeat_deadline_ms = tickMs() + @as(u64, @intCast(self.repeat_delay));
            } else {
                self.repeat_evdev = null;
                self.repeat_deadline_ms = null;
            }
        } else if (state == wl_keyboard_key_state_released) {
            if (self.repeat_evdev) |held| {
                if (held == key) {
                    self.repeat_evdev = null;
                    self.repeat_deadline_ms = null;
                }
            }
            self.emitKeyEvent(key, false, false);
        }
    }

    fn onKeyboardModifiers(
        data: ?*anyopaque,
        _: *WlProxy,
        _: u32,
        mods_depressed: u32,
        mods_latched: u32,
        mods_locked: u32,
        group: u32,
    ) callconv(.c) void {
        const self = fromData(data) orelse return;
        if (self.xkb) |xkb| {
            if (self.xkb_state) |state| {
                _ = xkb.state_update_mask(state, mods_depressed, mods_latched, mods_locked, 0, 0, group);
                self.mod_shift = xkb.state_mod_name_is_active(state, "Shift", xkb_state_mods_effective) > 0;
                self.mod_ctrl = xkb.state_mod_name_is_active(state, "Control", xkb_state_mods_effective) > 0;
                self.mod_alt = xkb.state_mod_name_is_active(state, "Mod1", xkb_state_mods_effective) > 0;
                self.mod_super = xkb.state_mod_name_is_active(state, "Mod4", xkb_state_mods_effective) > 0;
                return;
            }
        }
        // Standard XKB/evdev fallback modifier bits when xkb_state is unavailable.
        self.mod_shift = (mods_depressed & (1 << 0)) != 0;
        self.mod_ctrl = (mods_depressed & (1 << 2)) != 0;
        self.mod_alt = (mods_depressed & (1 << 3)) != 0;
        self.mod_super = (mods_depressed & (1 << 6)) != 0;
    }

    fn onKeyboardRepeatInfo(data: ?*anyopaque, _: *WlProxy, rate: i32, delay: i32) callconv(.c) void {
        const self = fromData(data) orelse return;
        self.repeat_rate = rate;
        self.repeat_delay = delay;
    }
};

test "Linux clipboard helpers inherit PATH, display and locale without unrelated process variables" {
    var env = try clipboardEnvironment(std.testing.allocator);
    defer env.deinit();
    for ([_][:0]const u8{ "PATH", "XDG_RUNTIME_DIR", "WAYLAND_DISPLAY", "LANG" }) |key| {
        if (std.c.getenv(key)) |value| try std.testing.expectEqualStrings(std.mem.span(value), env.get(key) orelse return error.MissingClipboardEnvironment);
    }
    try std.testing.expect(env.get("USER") == null);

    var desktop_env = try desktopHelperEnvironment(std.testing.allocator);
    defer desktop_env.deinit();
    for ([_][:0]const u8{ "PATH", "HOME", "XDG_RUNTIME_DIR", "WAYLAND_DISPLAY", "DBUS_SESSION_BUS_ADDRESS", "LANG" }) |key| {
        if (std.c.getenv(key)) |value| try std.testing.expectEqualStrings(std.mem.span(value), desktop_env.get(key) orelse return error.MissingDesktopEnvironment);
    }
    try std.testing.expect(desktop_env.get("USER") == null);
}

test "Linux clipboard and desktop helper spawners resolve bare commands on non-FHS PATH (NixOS)" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bin_dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(bin_dir);
    const out_file = try std.fs.path.join(a, &.{ bin_dir, "copied.txt" });
    defer a.free(out_file);

    // Put mock clipboard helpers only in a custom directory outside /usr/bin and /bin.
    const paste_script =
        \\#!/bin/sh
        \\printf '%s|%s' "$WAYLAND_DISPLAY" "$PATH"
        \\
    ;
    const copy_script = try std.fmt.allocPrint(a,
        \\#!/bin/sh
        \\cat > "{s}"
        \\
    , .{out_file});
    defer a.free(copy_script);

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "mock-wl-paste", .data = paste_script });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "mock-wl-copy", .data = copy_script });
    for ([_][]const u8{ "mock-wl-paste", "mock-wl-copy" }) |name| {
        const p = try std.fs.path.join(a, &.{ bin_dir, name });
        defer a.free(p);
        const pz = try a.dupeSentinel(u8, p, 0);
        defer a.free(pz);
        _ = std.c.chmod(pz.ptr, 0o755);
    }

    const custom_path = try std.fmt.allocPrint(a, "{s}:/bin:/usr/bin", .{bin_dir});
    defer a.free(custom_path);
    const path_kv = try std.fmt.allocPrintSentinel(a, "PATH={s}", .{custom_path}, 0);
    defer a.free(path_kv);
    const search_block = [_:null]?[*:0]const u8{path_kv.ptr};
    const search_env = std.process.Environ{ .block = .{ .slice = &search_block } };

    var child_env = std.process.Environ.Map.init(a);
    defer child_env.deinit();
    try child_env.put("PATH", custom_path);
    try child_env.put("WAYLAND_DISPLAY", "wayland-nix-0");

    const pasted = try captureOutputWithEnviron(a, &.{"mock-wl-paste"}, &child_env, search_env);
    defer a.free(pasted);
    const expected_paste = try std.fmt.allocPrint(a, "wayland-nix-0|{s}", .{custom_path});
    defer a.free(expected_paste);
    try std.testing.expectEqualStrings(expected_paste, pasted);

    try writeClipboardBytesWithEnviron(&.{"mock-wl-copy"}, "hello nix clipboard", &child_env, search_env);
    const copied = try tmp.dir.readFileAlloc(std.testing.io, "copied.txt", a, .limited(256));
    defer a.free(copied);
    try std.testing.expectEqualStrings("hello nix clipboard", copied);
}

test "Wayland active selection blocks stale XWayland fallback, preserves text MIME order, and empty clipboard never errors" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bin_dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(bin_dir);

    // Mock wl-paste: active Wayland text selection (no files, no image); supports MIME fallback test via env.
    const wl_paste_script =
        \\#!/bin/sh
        \\if [ "$1" = "--list-types" ]; then
        \\  if [ "$MOCK_WL_MODE" = "empty" ]; then
        \\    exit 1
        \\  elif [ "$MOCK_WL_MODE" = "utf8_only" ]; then
        \\    printf 'UTF8_STRING\n'
        \\    exit 0
        \\  else
        \\    printf 'text/plain;charset=utf-8\ntext/plain\nUTF8_STRING\n'
        \\    exit 0
        \\  fi
        \\fi
        \\if [ "$1" = "--no-newline" ] && [ "$2" = "--type" ]; then
        \\  case "$3" in
        \\    "text/plain;charset=utf-8") printf 'fresh-wayland-utf8'; exit 0 ;;
        \\    "text/plain") printf 'fresh-wayland-plain'; exit 0 ;;
        \\    "UTF8_STRING") printf 'fresh-wayland-utf8-string'; exit 0 ;;
        \\  esac
        \\fi
        \\exit 1
        \\
    ;
    // Mock xclip: holds STALE XWayland file list, PNG image, and text.
    const xclip_script =
        \\#!/bin/sh
        \\target=""
        \\prev=""
        \\for arg in "$@"; do
        \\  if [ "$prev" = "-t" ]; then target="$arg"; fi
        \\  prev="$arg"
        \\done
        \\case "$target" in
        \\  "text/uri-list") printf 'file:///tmp/stale-x11.txt\n'; exit 0 ;;
        \\  "image/png") printf '\211PNG\r\n\032\nstale'; exit 0 ;;
        \\  "UTF8_STRING") printf 'x11-utf8-text'; exit 0 ;;
        \\esac
        \\exit 1
        \\
    ;
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "wl-paste", .data = wl_paste_script });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "xclip", .data = xclip_script });
    for ([_][]const u8{ "wl-paste", "xclip" }) |name| {
        const p = try std.fs.path.join(a, &.{ bin_dir, name });
        defer a.free(p);
        const pz = try a.dupeSentinel(u8, p, 0);
        defer a.free(pz);
        _ = std.c.chmod(pz.ptr, 0o755);
    }

    const custom_path = try std.fmt.allocPrint(a, "{s}:/bin:/usr/bin", .{bin_dir});
    defer a.free(custom_path);
    const path_kv = try std.fmt.allocPrintSentinel(a, "PATH={s}", .{custom_path}, 0);
    defer a.free(path_kv);
    const search_block = [_:null]?[*:0]const u8{path_kv.ptr};
    const search_env = std.process.Environ{ .block = .{ .slice = &search_block } };

    // 1. Wayland has active text selection while XWayland holds stale file list + image:
    //    files and image must NOT fall back to X11; text reads the new Wayland UTF-8 text.
    {
        var env = std.process.Environ.Map.init(a);
        defer env.deinit();
        try env.put("PATH", custom_path);
        try env.put("WAYLAND_DISPLAY", "wayland-0");
        try env.put("DISPLAY", ":0");

        const files = try clipboardReadFilesWithEnviron(a, &env, search_env);
        defer ui.freeStringList(a, files);
        try std.testing.expectEqual(@as(usize, 0), files.len);

        const png = try clipboardReadImagePngWithEnviron(a, &env, search_env);
        defer if (png) |bytes| a.free(bytes);
        try std.testing.expect(png == null);

        const text = try clipboardReadTextWithEnviron(a, &env, search_env);
        defer a.free(text);
        try std.testing.expectEqualStrings("fresh-wayland-utf8", text);
    }

    // 2. Wayland selection offering only UTF8_STRING falls through text MIME order cleanly.
    {
        var env = std.process.Environ.Map.init(a);
        defer env.deinit();
        try env.put("PATH", custom_path);
        try env.put("WAYLAND_DISPLAY", "wayland-0");
        try env.put("MOCK_WL_MODE", "utf8_only");

        const text = try clipboardReadTextWithEnviron(a, &env, search_env);
        defer a.free(text);
        try std.testing.expectEqualStrings("fresh-wayland-utf8-string", text);
    }

    // 3. Pure X11 session (WAYLAND_DISPLAY unset) reads files, PNG, and UTF8_STRING text via xclip.
    {
        var env = std.process.Environ.Map.init(a);
        defer env.deinit();
        try env.put("PATH", custom_path);
        try env.put("DISPLAY", ":0");

        const files = try clipboardReadFilesWithEnviron(a, &env, search_env);
        defer ui.freeStringList(a, files);
        try std.testing.expectEqual(@as(usize, 1), files.len);
        try std.testing.expectEqualStrings("/tmp/stale-x11.txt", files[0]);

        const png = (try clipboardReadImagePngWithEnviron(a, &env, search_env)) orelse return error.ExpectedX11Png;
        defer a.free(png);
        try std.testing.expect(std.mem.startsWith(u8, png, "\x89PNG"));

        const text = try clipboardReadTextWithEnviron(a, &env, search_env);
        defer a.free(text);
        try std.testing.expectEqualStrings("x11-utf8-text", text);
    }

    // 4. No clipboard tools on PATH -> empty string/list/null, NEVER error.Clipboard.
    {
        const empty_dir = try std.fs.path.join(a, &.{ bin_dir, "empty-bin" });
        defer a.free(empty_dir);
        try tmp.dir.createDirPath(std.testing.io, "empty-bin");
        const empty_path_kv = try std.fmt.allocPrintSentinel(a, "PATH={s}", .{empty_dir}, 0);
        defer a.free(empty_path_kv);
        const empty_block = [_:null]?[*:0]const u8{empty_path_kv.ptr};
        const empty_search = std.process.Environ{ .block = .{ .slice = &empty_block } };

        var env = std.process.Environ.Map.init(a);
        defer env.deinit();
        try env.put("PATH", empty_dir);
        try env.put("WAYLAND_DISPLAY", "wayland-0");
        try env.put("DISPLAY", ":0");

        const files = try clipboardReadFilesWithEnviron(a, &env, empty_search);
        defer ui.freeStringList(a, files);
        try std.testing.expectEqual(@as(usize, 0), files.len);

        const png = try clipboardReadImagePngWithEnviron(a, &env, empty_search);
        defer if (png) |bytes| a.free(bytes);
        try std.testing.expect(png == null);

        const text = try clipboardReadTextWithEnviron(a, &env, empty_search);
        defer a.free(text);
        try std.testing.expectEqualStrings("", text);
    }
}

test "Wayland text input follows the entered surface and editor, scales the caret and rejects retired batches" {
    const Trace = struct {
        requests: std.ArrayList(u8) = .empty,
        edits: usize = 0,
        fn request(proxy: *WlProxy, op: u32, args: ?[*]WlArgument) callconv(.c) void {
            const trace: *@This() = @ptrCast(@alignCast(proxy));
            const a = std.testing.allocator;
            const buf = &trace.requests;
            switch (op) {
                1 => buf.appendSlice(a, "enable ") catch unreachable,
                2 => buf.appendSlice(a, "disable ") catch unreachable,
                5 => buf.print(a, "type({d},{d}) ", .{ args.?[0].u, args.?[1].u }) catch unreachable,
                6 => buf.print(a, "rect({d},{d},{d},{d}) ", .{ args.?[0].i, args.?[1].i, args.?[2].i, args.?[3].i }) catch unreachable,
                7 => buf.appendSlice(a, "commit ") catch unreachable,
                else => unreachable,
            }
        }
        fn event(ctx: *anyopaque, ev: ui.Event) void {
            const trace: *@This() = @ptrCast(@alignCast(ctx));
            switch (ev) {
                .ime_composition, .ime_commit, .ime_end => trace.edits += 1,
                else => unreachable,
            }
        }
    };
    var trace: Trace = .{};
    defer trace.requests.deinit(std.testing.allocator);
    var api: WlApi = undefined;
    api.proxy_marshal_array_flags = null;
    api.proxy_marshal_array = Trace.request;
    const surface: *WlProxy = @ptrFromInt(1);
    const input: *WlProxy = @ptrCast(&trace);
    var win: Window = .{ .wl = api, .wl_surface = surface, .initialized = true, .context = &trace, .handler = Trace.event, .scale_factor = 2 };
    defer win.ime.deinit();
    const field = ui.ImeTarget{ .id = 11, .caret = .{ .x = 41, .y = 13, .w = 1, .h = 33 }, .multiline = true };
    win.setImeTarget(field); // No manager, ordinary keyboard remains usable.
    win.text_input = input;
    Window.onTextEnter(&win, input, @ptrFromInt(2));
    try std.testing.expectEqual(0, trace.requests.items.len);
    Window.onTextEnter(&win, input, surface);
    win.setImeTarget(field);
    try std.testing.expectEqualStrings("enable type(512,0) rect(20,6,1,17) commit ", trace.requests.items);
    trace.requests.clearRetainingCapacity();
    win.repeat_evdev = 42;
    Window.onPreedit(&win, input, "ni", 2, 2);
    Window.onTextDone(&win, input, 1);
    try std.testing.expect(win.ime.composing and win.repeat_evdev == null);
    Window.onCommitString(&win, input, "你");
    win.setImeTarget(.{ .id = 12, .caret = field.caret, .password = true });
    try std.testing.expectEqualStrings("disable commit enable type(192,8) rect(20,6,1,17) commit ", trace.requests.items);
    Window.onCommitString(&win, input, "好");
    Window.onTextDone(&win, input, 1);
    try std.testing.expectEqual(1, trace.edits);
    Window.onPreedit(&win, input, "pin", 3, 3);
    Window.onTextDone(&win, input, 3);
    Window.onTextLeave(&win, input, surface);
    Window.onCommitString(&win, input, "拼");
    Window.onTextDone(&win, input, 3);
    try std.testing.expectEqual(3, trace.edits); // two preedits and one cancel
    try std.testing.expect(!win.ime.composing and win.ime.active == null);
    trace.requests.clearRetainingCapacity();
    win.setImeTarget(null);
    Window.onTextEnter(&win, input, surface);
    try std.testing.expectEqual(0, trace.requests.items.len);
}

test "Wayland follows entered outputs, including mode changes and the last leave" {
    var window: Window = .{ .configured = true };
    defer window.outputs.deinit(std.testing.allocator);
    const internal: *WlProxy = @ptrFromInt(1);
    const external: *WlProxy = @ptrFromInt(2);
    try window.outputs.appendSlice(std.testing.allocator, &.{
        .{ .name = 1, .proxy = internal }, .{ .name = 2, .proxy = external },
    });
    Window.onOutputMode(&window, internal, wl_output_mode_current, 0, 0, 119880);
    Window.onOutputMode(&window, external, wl_output_mode_current, 0, 0, 239760);
    try std.testing.expect(!window.drawable() and window.needsInitialPresent());
    Window.onSurfaceEnter(&window, internal, internal);
    try std.testing.expect(window.drawable() and !window.needsInitialPresent());
    try std.testing.expectEqual(120, window.refreshRate());
    Window.onSurfaceEnter(&window, internal, external);
    try std.testing.expectEqual(240, window.refreshRate());
    Window.onOutputMode(&window, external, wl_output_mode_current, 0, 0, 165000);
    try std.testing.expectEqual(165, window.refreshRate());
    Window.onSurfaceLeave(&window, internal, external);
    try std.testing.expectEqual(120, window.refreshRate());
    Window.onSurfaceLeave(&window, internal, internal);
    try std.testing.expect(!window.drawable() and !window.needsInitialPresent());
}

test "Wayland coalesces sub-millisecond deadlines and parks until a widget wake" {
    const Probe = struct {
        fn event(_: *anyopaque, _: ui.Event) void {}
    };
    var ctx: u8 = 0;
    var window: Window = .{ .handler = Probe.event, .context = &ctx, .refresh_hz = 360 };
    const start = now();
    window.beginFrame(start);
    window.scheduleFrameWake(0.004);
    window.scheduleFrameWake(0.00025);
    window.scheduleFrameWake(0.003);
    try std.testing.expectEqual(start + 250_000, window.timer_deadline_ns.?);
    try std.testing.expect(!window.waitRate(false, 0));
    window.pump();
    try std.testing.expect(window.takeTimerFired());
    try std.testing.expect(!window.takeTimerFired());
    window.scheduleFrameWake(0.000125);
    window.cancelWake();
    try std.testing.expect(window.timer_deadline_ns == null);
    try std.testing.expect(window.waitRate(true, 0));
    try std.testing.expect(now() >= start + ui.framePeriod(window.frequency, 360, 0));
}

test "Wayland key, button, scroll and fixed-point conversions match platform contract" {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(Window);
    try std.testing.expectEqual(@as(f32, 12.5), wlFixedToF32(12 * 256 + 128));
    try std.testing.expectEqual(@as(?ui.Button, .left), mapLinuxButton(btn_left));
    try std.testing.expectEqual(@as(?ui.Button, .right), mapLinuxButton(btn_right));
    try std.testing.expectEqual(@as(?ui.Button, .middle), mapLinuxButton(btn_middle));
    try std.testing.expectEqual(@as(?ui.Button, null), mapLinuxButton(0x999));

    // Downward wheel tick (+15px on Wayland) -> -1.0 dy (matching Win32/macOS)
    try std.testing.expectEqual(@as(f32, -1.0), scrollDeltaFromWayland(15.0, wl_pointer_axis_source_wheel, false));
    try std.testing.expectEqual(@as(f32, 1.0), scrollDeltaFromWayland(15.0, wl_pointer_axis_source_wheel, true));

    // Wayland trackpad finger scroll emits precise=true (1:1 DIP with px_per_unit=40) and ended=true on axis_stop.
    const ScrollTrace = struct {
        events: [8]ui.Event = undefined,
        len: usize = 0,
        fn onEvent(ctx: *anyopaque, ev: ui.Event) void {
            const tr: *@This() = @ptrCast(@alignCast(ctx));
            if (tr.len < tr.events.len) {
                tr.events[tr.len] = ev;
                tr.len += 1;
            }
        }
    };
    var strace: ScrollTrace = .{};
    var swin: Window = .{ .context = &strace, .handler = ScrollTrace.onEvent, .pointer_x = 120, .pointer_y = 240 };
    const dummy_ptr: *WlProxy = @ptrFromInt(1);
    // 1. Axis arriving BEFORE axis_source(finger) in the same frame still scales by 40 and sets precise=true.
    Window.onPointerAxis(&swin, dummy_ptr, 1, wl_pointer_axis_vertical, 20 * 256);
    Window.onPointerAxisSource(&swin, dummy_ptr, wl_pointer_axis_source_finger);
    Window.onPointerFrame(&swin, dummy_ptr);
    try std.testing.expectEqual(@as(usize, 1), strace.len);
    const s0 = strace.events[0].scroll;
    try std.testing.expect(s0.precise and !s0.ended);
    try std.testing.expectApproxEqAbs(@as(f32, -0.5), s0.dy, 0.0001);
    // 2. Finger lift sends axis_stop + frame -> ended=true with precise=true even when delta is 0.
    Window.onPointerAxisStop(&swin, dummy_ptr, 2, wl_pointer_axis_vertical);
    Window.onPointerFrame(&swin, dummy_ptr);
    try std.testing.expectEqual(@as(usize, 2), strace.len);
    const s1 = strace.events[1].scroll;
    try std.testing.expect(s1.precise and s1.ended and s1.dy == 0 and s1.dx == 0);
    // 3. Mouse wheel tick emits precise=false and ended=false.
    Window.onPointerAxisSource(&swin, dummy_ptr, wl_pointer_axis_source_wheel);
    Window.onPointerAxis(&swin, dummy_ptr, 3, wl_pointer_axis_vertical, 15 * 256);
    Window.onPointerFrame(&swin, dummy_ptr);
    try std.testing.expectEqual(@as(usize, 3), strace.len);
    const s2 = strace.events[2].scroll;
    try std.testing.expect(!s2.precise and !s2.ended);
    try std.testing.expectApproxEqAbs(@as(f32, -1.0), s2.dy, 0.0001);

    // Semantic VK codes matching macos.m, win32.zig, desktop.zig, and browser.zig
    try std.testing.expectEqual(@as(u32, 27), mapWaylandKey(1, 0xff1b).code);
    try std.testing.expectEqual(@as(u32, 13), mapWaylandKey(28, 0xff0d).code);
    try std.testing.expectEqual(@as(u32, 'K'), mapWaylandKey(37, 'k').code);
    try std.testing.expectEqual(@as(u32, 0xBC), mapWaylandKey(51, ',').code);
    try std.testing.expectEqual(@as(u32, 0xDC), mapWaylandKey(43, '\\').code);
    try std.testing.expectEqual(@as(u32, 37), mapWaylandKey(105, 0xff51).code);
    try std.testing.expect(mapWaylandKey(105, 0xff51).extended);
    // Non-Latin keysym falls back to physical evdev keycode for shortcuts
    try std.testing.expectEqual(@as(u32, 'K'), mapWaylandKey(37, 0x06cc).code);
}

test "Wayland bringToFront restores minimized or unmapped windows and activates via xdg_activation_v1" {
    const Trace = struct {
        requests: std.ArrayList(u8) = .empty,
        token_proxy: u8 = 0,
        xdg_surf_proxy: u8 = 0,
        xdg_top_proxy: u8 = 0,
        act_proxy_ptr: *WlProxy = undefined,
        wm_proxy_ptr: *WlProxy = undefined,
        surf_proxy_ptr: *WlProxy = undefined,

        var active: ?*@This() = null;

        fn marshal(proxy: *WlProxy, op: u32, args: ?[*]WlArgument) callconv(.c) void {
            const tr = active.?;
            const a = std.testing.allocator;
            if (proxy == tr.act_proxy_ptr) {
                if (op == 2) tr.requests.print(a, "activate({s}) ", .{std.mem.span(args.?[0].s.?)}) catch unreachable;
                if (op == 0) tr.requests.appendSlice(a, "act_destroy ") catch unreachable;
            } else if (proxy == @as(*WlProxy, @ptrCast(&tr.token_proxy))) {
                switch (op) {
                    0 => tr.requests.print(a, "set_serial({d}) ", .{args.?[0].u}) catch unreachable,
                    1 => tr.requests.print(a, "set_app_id({s}) ", .{std.mem.span(args.?[0].s.?)}) catch unreachable,
                    2 => tr.requests.appendSlice(a, "set_surface ") catch unreachable,
                    3 => tr.requests.appendSlice(a, "tok_commit ") catch unreachable,
                    4 => tr.requests.appendSlice(a, "tok_destroy ") catch unreachable,
                    else => unreachable,
                }
            } else if (proxy == @as(*WlProxy, @ptrCast(&tr.xdg_top_proxy))) {
                switch (op) {
                    2 => tr.requests.print(a, "title({s}) ", .{std.mem.span(args.?[0].s.?)}) catch unreachable,
                    3 => tr.requests.print(a, "app_id({s}) ", .{std.mem.span(args.?[0].s.?)}) catch unreachable,
                    8 => tr.requests.appendSlice(a, "min_size ") catch unreachable,
                    else => {},
                }
            } else if (proxy == tr.surf_proxy_ptr and op == 6) {
                tr.requests.appendSlice(a, "surf_commit ") catch unreachable;
            }
        }

        fn constructor(proxy: *WlProxy, op: u32, _: ?[*]WlArgument, _: *const WlInterface) callconv(.c) ?*WlProxy {
            const tr = active.?;
            const a = std.testing.allocator;
            if (proxy == tr.act_proxy_ptr and op == 1) {
                tr.requests.appendSlice(a, "get_token ") catch unreachable;
                return @ptrCast(&tr.token_proxy);
            }
            if (proxy == tr.wm_proxy_ptr and op == 2) {
                tr.requests.appendSlice(a, "get_xdg_surface ") catch unreachable;
                return @ptrCast(&tr.xdg_surf_proxy);
            }
            if (proxy == @as(*WlProxy, @ptrCast(&tr.xdg_surf_proxy)) and op == 1) {
                tr.requests.appendSlice(a, "get_toplevel ") catch unreachable;
                return @ptrCast(&tr.xdg_top_proxy);
            }
            return null;
        }

        fn addListener(_: *WlProxy, _: *const anyopaque, _: ?*anyopaque) callconv(.c) c_int {
            return 0;
        }

        fn destroy(_: *WlProxy) callconv(.c) void {}
    };

    var act_obj: u8 = 0;
    var wm_obj: u8 = 0;
    var surf_obj: u8 = 0;
    var trace = Trace{
        .act_proxy_ptr = @ptrCast(&act_obj),
        .wm_proxy_ptr = @ptrCast(&wm_obj),
        .surf_proxy_ptr = @ptrCast(&surf_obj),
    };
    defer trace.requests.deinit(std.testing.allocator);
    Trace.active = &trace;
    defer Trace.active = null;

    var api: WlApi = undefined;
    api.proxy_marshal_array_flags = null;
    api.proxy_marshal_array = Trace.marshal;
    api.proxy_marshal_array_constructor = Trace.constructor;
    api.proxy_add_listener = Trace.addListener;
    api.proxy_destroy = Trace.destroy;
    api.iface_region = null;

    var win: Window = .{
        .wl = api,
        .wl_surface = trace.surf_proxy_ptr,
        .xdg_wm_base = trace.wm_proxy_ptr,
        .xdg_activation = trace.act_proxy_ptr,
        .mapped = true,
        .minimized = true,
        .configured = true,
    };

    // 1. Minimized & unmapped toplevel with D-Bus ActivationToken -> recreates toplevel, clears minimized, activates directly.
    try std.testing.expect(!win.drawable());
    win.queueNotificationActivation("dbus-wayland-token-1", false);
    win.bringToFront();
    try std.testing.expect(!win.isMinimized());
    try std.testing.expect(win.drawable());
    try std.testing.expect(win.xdg_toplevel != null);
    try std.testing.expectEqualStrings(
        "get_xdg_surface get_toplevel title(Kephal) app_id(kephal) min_size surf_commit activate(dbus-wayland-token-1) ",
        trace.requests.items,
    );

    // 2. Without external token -> requests a self-token, then activates on done(token) and destroys the token proxy.
    trace.requests.clearRetainingCapacity();
    win.bringToFront();
    try std.testing.expectEqualStrings("get_token set_app_id(kephal) set_surface tok_commit ", trace.requests.items);
    trace.requests.clearRetainingCapacity();
    Window.onActivationTokenDone(&win, @ptrCast(&trace.token_proxy), "compositor-token-2");
    try std.testing.expectEqualStrings("tok_destroy activate(compositor-token-2) ", trace.requests.items);
    try std.testing.expect(win.activation_token_proxy == null);
}

test "Niri IPC focusNiriWindow queries Windows and sends FocusWindow for matching PID" {
    const a = std.testing.allocator;
    const sock_path = try std.fmt.allocPrintSentinel(a, "/tmp/kephal-niri-test-{d}-{d}.sock", .{ currentPid(), tickMs() }, 0);
    defer a.free(sock_path);
    _ = std.c.unlink(sock_path.ptr);
    defer _ = std.c.unlink(sock_path.ptr);

    const listen_fd = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM | std.c.SOCK.CLOEXEC, 0);
    try std.testing.expect(listen_fd >= 0);
    defer _ = std.c.close(listen_fd);

    var addr = std.mem.zeroes(std.c.sockaddr.un);
    addr.family = std.c.AF.UNIX;
    @memcpy(addr.path[0..sock_path.len], sock_path);
    const addr_len: std.c.socklen_t = @intCast(@offsetOf(std.c.sockaddr.un, "path") + sock_path.len + 1);
    try std.testing.expectEqual(@as(c_int, 0), std.c.bind(listen_fd, @ptrCast(&addr), addr_len));
    try std.testing.expectEqual(@as(c_int, 0), std.c.listen(listen_fd, 4));

    const MockNiri = struct {
        fd: std.c.fd_t,
        target_pid: u32,
        saw_windows: std.atomic.Value(bool) = .init(false),
        saw_focus: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            var handled: usize = 0;
            while (handled < 2) : (handled += 1) {
                const cfd = std.c.accept(self.fd, null, null);
                if (cfd < 0) return;
                defer _ = std.c.close(cfd);
                var buf: [512]u8 = undefined;
                const n = std.c.read(cfd, &buf, buf.len);
                if (n <= 0) continue;
                const req = std.mem.trim(u8, buf[0..@intCast(n)], " \t\r\n");
                if (std.mem.eql(u8, req, "\"Windows\"")) {
                    self.saw_windows.store(true, .release);
                    var reply_buf: [256]u8 = undefined;
                    const reply = std.fmt.bufPrint(
                        &reply_buf,
                        "{{\"Ok\":{{\"Windows\":[{{\"id\":7,\"pid\":999999,\"app_id\":\"other\",\"is_focused\":true}},{{\"id\":42,\"pid\":{d},\"app_id\":\"kephal\",\"is_focused\":false}}]}}}}\n",
                        .{self.target_pid},
                    ) catch return;
                    _ = std.c.send(cfd, reply.ptr, reply.len, std.c.MSG.NOSIGNAL);
                } else if (std.mem.eql(u8, req, "{\"Action\":{\"FocusWindow\":{\"id\":42}}}")) {
                    self.saw_focus.store(true, .release);
                    const reply = "{\"Ok\":\"Handled\"}\n";
                    _ = std.c.send(cfd, reply.ptr, reply.len, std.c.MSG.NOSIGNAL);
                }
            }
        }
    };

    var mock = MockNiri{ .fd = listen_fd, .target_pid = 12345 };
    const th = try std.Thread.spawn(.{}, MockNiri.run, .{&mock});
    defer th.join();

    try std.testing.expect(focusNiriWindow(sock_path, 12345, "kephal"));
    try std.testing.expect(mock.saw_windows.load(.acquire));
    try std.testing.expect(mock.saw_focus.load(.acquire));
}

test {
    _ = linux_notify;
    _ = linux_tray;
}

test "Wayland tray hide unmaps toplevel with null attach and restore remaps with surface invalidation" {
    const Trace = struct {
        var active: ?*@This() = null;
        requests: std.ArrayList(u8) = .empty,
        wm_proxy_ptr: *WlProxy = undefined,
        surf_proxy_ptr: *WlProxy = undefined,
        xdg_surf_proxy: u8 = 0,
        xdg_top_proxy: u8 = 0,

        fn marshal(proxy: *WlProxy, op: u32, args: ?[*]WlArgument) callconv(.c) void {
            const tr = active.?;
            const a = std.testing.allocator;
            if (proxy == tr.surf_proxy_ptr) {
                switch (op) {
                    1 => {
                        const is_null = args != null and args.?[0].o == null;
                        tr.requests.appendSlice(a, if (is_null) "surf_attach(null) " else "surf_attach ") catch unreachable;
                    },
                    6 => tr.requests.appendSlice(a, "surf_commit ") catch unreachable,
                    else => {},
                }
            } else if (proxy == @as(*WlProxy, @ptrCast(&tr.xdg_top_proxy)) and op == 0) {
                tr.requests.appendSlice(a, "top_destroy ") catch unreachable;
            } else if (proxy == @as(*WlProxy, @ptrCast(&tr.xdg_surf_proxy)) and op == 0) {
                tr.requests.appendSlice(a, "xdg_surf_destroy ") catch unreachable;
            }
        }

        fn constructor(proxy: *WlProxy, op: u32, _: ?[*]WlArgument, _: *const WlInterface) callconv(.c) ?*WlProxy {
            const tr = active.?;
            const a = std.testing.allocator;
            if (proxy == tr.wm_proxy_ptr and op == 2) {
                tr.requests.appendSlice(a, "get_xdg_surface ") catch unreachable;
                return @ptrCast(&tr.xdg_surf_proxy);
            }
            if (proxy == @as(*WlProxy, @ptrCast(&tr.xdg_surf_proxy)) and op == 1) {
                tr.requests.appendSlice(a, "get_toplevel ") catch unreachable;
                return @ptrCast(&tr.xdg_top_proxy);
            }
            return null;
        }

        fn addListener(_: *WlProxy, _: *const anyopaque, _: ?*anyopaque) callconv(.c) c_int {
            return 0;
        }
        fn destroy(_: *WlProxy) callconv(.c) void {}
    };

    var wm_obj: u8 = 0;
    var surf_obj: u8 = 0;
    var trace = Trace{
        .wm_proxy_ptr = @ptrCast(&wm_obj),
        .surf_proxy_ptr = @ptrCast(&surf_obj),
    };
    defer trace.requests.deinit(std.testing.allocator);
    Trace.active = &trace;
    defer Trace.active = null;

    var api: WlApi = undefined;
    api.proxy_marshal_array_flags = null;
    api.proxy_marshal_array = Trace.marshal;
    api.proxy_marshal_array_constructor = Trace.constructor;
    api.proxy_add_listener = Trace.addListener;
    api.proxy_destroy = Trace.destroy;
    api.iface_region = null;

    var win: Window = .{
        .wl = api,
        .wl_surface = trace.surf_proxy_ptr,
        .xdg_wm_base = trace.wm_proxy_ptr,
        .xdg_surface = @ptrCast(&trace.xdg_surf_proxy),
        .xdg_toplevel = @ptrCast(&trace.xdg_top_proxy),
        .mapped = true,
        .configured = true,
    };

    // Without a StatusNotifier host registered, hideToTray MUST return false (fallback to exit).
    try std.testing.expect(!win.trayAvailable());
    try std.testing.expect(!win.hideToTray());

    // Unmapping for tray destroys xdg_toplevel + xdg_surface, attaches null buffer, and clears drawable.
    win.unmapForTray();
    try std.testing.expect(win.hidden_to_tray);
    try std.testing.expect(!win.drawable());
    try std.testing.expect(win.xdg_toplevel == null);
    try std.testing.expect(win.xdg_surface == null);
    try std.testing.expectEqualStrings(
        "top_destroy xdg_surf_destroy surf_attach(null) surf_commit ",
        trace.requests.items,
    );

    // Restoring from tray recreates xdg_surface + xdg_toplevel, flags surface invalidation, and remaps.
    trace.requests.clearRetainingCapacity();
    win.restoreFromTray();
    try std.testing.expect(!win.hidden_to_tray);
    try std.testing.expect(win.drawable());
    try std.testing.expect(win.xdg_surface != null);
    try std.testing.expect(win.xdg_toplevel != null);
    try std.testing.expect(win.takeSurfaceInvalidated());
    try std.testing.expect(!win.takeSurfaceInvalidated());
    try std.testing.expectEqualStrings("get_xdg_surface get_toplevel surf_commit ", trace.requests.items);
}

test "Wayland disables an enabled text input before it destroys it" {
    const Trace = struct {
        requests: std.ArrayList(u8) = .empty,
        fn request(proxy: *WlProxy, op: u32, _: ?[*]WlArgument) callconv(.c) void {
            const trace: *@This() = @ptrCast(@alignCast(proxy));
            const name = switch (op) {
                0 => "destroy ",
                1 => "enable ",
                2 => "disable ",
                5 => "type ",
                6 => "rect ",
                7 => "commit ",
                else => unreachable,
            };
            trace.requests.appendSlice(std.testing.allocator, name) catch unreachable;
        }
        fn freed(_: *WlProxy) callconv(.c) void {}
        fn event(_: *anyopaque, _: ui.Event) void {}
    };
    var trace: Trace = .{};
    defer trace.requests.deinit(std.testing.allocator);
    var api: WlApi = undefined;
    api.proxy_marshal_array_flags = null;
    api.proxy_marshal_array = Trace.request;
    api.proxy_destroy = Trace.freed;
    const surface: *WlProxy = @ptrFromInt(1);
    const input: *WlProxy = @ptrCast(&trace);
    var win: Window = .{ .wl = api, .wl_surface = surface, .initialized = true, .context = &trace, .handler = Trace.event };
    defer win.ime.deinit();

    // An editor has the focus: the text input is enabled when the window closes.
    win.text_input = input;
    Window.onTextEnter(&win, input, surface);
    win.setImeTarget(.{ .id = 7, .caret = .{ .x = 1, .y = 1, .w = 1, .h = 10 } });
    trace.requests.clearRetainingCapacity();
    win.releaseTextInput(&win.wl.?);
    try std.testing.expectEqualStrings("disable commit destroy ", trace.requests.items);

    // A text input that no editor enabled is destroyed without a disable.
    win.setImeTarget(null);
    win.text_input = input;
    Window.onTextEnter(&win, input, surface);
    trace.requests.clearRetainingCapacity();
    win.releaseTextInput(&win.wl.?);
    try std.testing.expectEqualStrings("destroy ", trace.requests.items);
}

test "Wayland sets the cursor shape on every pointer enter and on each change while inside" {
    const Trace = struct {
        requests: std.ArrayList(u8) = .empty,
        manager: u8 = 0,
        device: u8 = 0,

        var active: ?*@This() = null;

        fn name(proxy: *WlProxy) []const u8 {
            const tr = active.?;
            if (proxy == @as(*WlProxy, @ptrCast(&tr.manager))) return "manager";
            if (proxy == @as(*WlProxy, @ptrCast(&tr.device))) return "device";
            unreachable;
        }
        fn request(proxy: *WlProxy, op: u32, args: ?[*]WlArgument) callconv(.c) void {
            const buf = &active.?.requests;
            const a = std.testing.allocator;
            switch (op) {
                0 => buf.print(a, "{s}.destroy ", .{name(proxy)}) catch unreachable,
                1 => buf.print(a, "shape({d},{d}) ", .{ args.?[0].u, args.?[1].u }) catch unreachable,
                else => unreachable,
            }
        }
        fn bind(_: *WlProxy, _: u32, _: ?[*]WlArgument, iface: *const WlInterface, _: u32) callconv(.c) ?*WlProxy {
            std.debug.assert(iface == &cursor_shape_manager_interface);
            return @ptrCast(&active.?.manager);
        }
        fn create(proxy: *WlProxy, op: u32, args: ?[*]WlArgument, _: *const WlInterface) callconv(.c) ?*WlProxy {
            const tr = active.?;
            std.debug.assert(op == 1 and args.?[1].o == @as(?*WlProxy, @ptrFromInt(8)));
            tr.requests.print(std.testing.allocator, "{s}.get_pointer ", .{name(proxy)}) catch unreachable;
            return @ptrCast(&tr.device);
        }
        fn version(_: *WlProxy) callconv(.c) u32 {
            return 1;
        }
        fn freed(_: *WlProxy) callconv(.c) void {}
        fn event(_: *anyopaque, _: ui.Event) void {}
    };
    var trace: Trace = .{};
    defer trace.requests.deinit(std.testing.allocator);
    Trace.active = &trace;
    defer Trace.active = null;
    var api: WlApi = undefined;
    api.proxy_marshal_array_flags = null;
    api.proxy_marshal_array = Trace.request;
    api.proxy_marshal_array_constructor = Trace.create;
    api.proxy_marshal_array_constructor_versioned = Trace.bind;
    api.proxy_get_version = Trace.version;
    api.proxy_destroy = Trace.freed;
    const registry: *WlProxy = @ptrFromInt(16);
    const pointer: *WlProxy = @ptrFromInt(8);
    var win: Window = .{ .wl = api, .pointer = pointer, .context = &trace, .handler = Trace.event };

    // A compositor without cursor-shape-v1 gets no requests.
    win.setCursor(.ibeam);
    Window.onPointerEnter(&win, pointer, 5, null, 0, 0);
    try std.testing.expectEqualStrings("", trace.requests.items);

    // The global binds a device for the pointer, which is inside, so the shape is set at once.
    Window.onRegistryGlobal(&win, registry, 30, "wp_cursor_shape_manager_v1", 2);
    try std.testing.expectEqualStrings("manager.get_pointer shape(5,9) ", trace.requests.items);

    // Inside the window each change is sent once, with the serial of the last enter.
    trace.requests.clearRetainingCapacity();
    win.setCursor(.ibeam);
    win.setCursor(.hand);
    win.setCursor(.hand);
    try std.testing.expectEqualStrings("shape(5,4) ", trace.requests.items);

    // Outside the window a change waits for the next enter.
    trace.requests.clearRetainingCapacity();
    Window.onPointerLeave(&win, pointer, 6, null);
    win.setCursor(.arrow);
    try std.testing.expectEqualStrings("", trace.requests.items);
    Window.onPointerEnter(&win, pointer, 7, null, 0, 0);
    try std.testing.expectEqualStrings("shape(7,1) ", trace.requests.items);

    // Every ui.Cursor value maps to its cursor-shape-v1 enum value.
    const shapes = [_]struct { ui.Cursor, u32 }{
        .{ .hand, 4 },         .{ .ibeam, 9 },        .{ .resize_ns, 27 }, .{ .resize_ew, 26 },
        .{ .resize_nwse, 29 }, .{ .resize_nesw, 28 }, .{ .arrow, 1 },
    };
    try std.testing.expectEqual(std.enums.values(ui.Cursor).len, shapes.len);
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(std.testing.allocator);
    trace.requests.clearRetainingCapacity();
    for (shapes) |entry| {
        win.setCursor(entry[0]);
        try expected.print(std.testing.allocator, "shape(7,{d}) ", .{entry[1]});
    }
    try std.testing.expectEqualStrings(expected.items, trace.requests.items);

    // Losing the pointer destroys the device; the next pointer gets a new one.
    trace.requests.clearRetainingCapacity();
    Window.onSeatCapabilities(&win, @ptrFromInt(24), 0);
    win.setCursor(.hand);
    try std.testing.expectEqualStrings("device.destroy ", trace.requests.items);
    win.pointer = pointer;
    win.bindCursorShape();
    Window.onPointerEnter(&win, pointer, 9, null, 0, 0);
    try std.testing.expectEqualStrings("device.destroy manager.get_pointer shape(9,4) ", trace.requests.items);

    // Removing the global destroys the device before the manager, and the cursor stops following.
    trace.requests.clearRetainingCapacity();
    Window.onRegistryGlobalRemove(&win, registry, 30);
    win.setCursor(.ibeam);
    try std.testing.expectEqualStrings("device.destroy manager.destroy ", trace.requests.items);
}

test "Wayland text input disables on leave and enables again in the next enter" {
    const Trace = struct {
        requests: std.ArrayList(u8) = .empty,
        commits: std.ArrayList(u8) = .empty,
        fn request(proxy: *WlProxy, op: u32, _: ?[*]WlArgument) callconv(.c) void {
            const trace: *@This() = @ptrCast(@alignCast(proxy));
            const name = switch (op) {
                1 => "enable ",
                2 => "disable ",
                5 => "type ",
                6 => "rect ",
                7 => "commit ",
                else => unreachable,
            };
            trace.requests.appendSlice(std.testing.allocator, name) catch unreachable;
        }
        fn event(ctx: *anyopaque, ev: ui.Event) void {
            const trace: *@This() = @ptrCast(@alignCast(ctx));
            trace.commits.appendSlice(std.testing.allocator, ev.ime_commit) catch unreachable;
        }
    };
    var trace: Trace = .{};
    defer trace.requests.deinit(std.testing.allocator);
    defer trace.commits.deinit(std.testing.allocator);
    var api: WlApi = undefined;
    api.proxy_marshal_array_flags = null;
    api.proxy_marshal_array = Trace.request;
    const surface: *WlProxy = @ptrFromInt(1);
    const input: *WlProxy = @ptrCast(&trace);
    var win: Window = .{ .wl = api, .wl_surface = surface, .text_input = input, .initialized = true, .context = &trace, .handler = Trace.event };
    defer win.ime.deinit();

    Window.onTextEnter(&win, input, surface);
    win.setImeTarget(.{ .id = 3, .caret = .{ .x = 1, .y = 1, .w = 1, .h = 10 } });
    try std.testing.expectEqualStrings("enable type rect commit ", trace.requests.items);

    // Another window takes the keyboard. The compositor must see the text input disabled.
    trace.requests.clearRetainingCapacity();
    Window.onTextLeave(&win, input, surface);
    try std.testing.expectEqualStrings("disable commit ", trace.requests.items);

    // Back in Kephal, the same editor is enabled in the enter handler, before any frame.
    trace.requests.clearRetainingCapacity();
    Window.onTextEnter(&win, input, surface);
    try std.testing.expectEqualStrings("enable type rect commit ", trace.requests.items);

    // The serial counts all three commits: a batch for the disable is stale, the next one applies.
    Window.onCommitString(&win, input, "旧");
    Window.onTextDone(&win, input, 2);
    Window.onCommitString(&win, input, "好");
    Window.onTextDone(&win, input, 3);
    try std.testing.expectEqualStrings("好", trace.commits.items);
}
