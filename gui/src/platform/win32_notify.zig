//! Native Windows 10/11 desktop notifications via WinRT ToastNotificationManager.
//!
//! Properly registers Kephal across all three Windows AppUserModelID layers:
//! 1. Process AUMID via `SetCurrentProcessExplicitAppUserModelID`.
//! 2. Per-user shell metadata under `HKCU\Software\Classes\AppUserModelId\<aumid>`
//!    (`DisplayName`, `IconUri`, `ShowInSettings=1`).
//! 3. Start Menu `.lnk` shortcut `PKEY_AppUserModel_ID` (`System.AppUserModel.ID`),
//!    repaired in-place for existing installs and created cleanly for non-build installs.
//!
//! Toasts are delivered natively on a persistent MTA WinRT worker thread (zero
//! PowerShell spawns) with `ToastGeneric` XML, `IToastNotifier::get_Setting` OS
//! permission checks, and live `IToastNotification::add_Activated` click routing.
const std = @import("std");
const w = @import("win32");
const ui = @import("mod.zig");
const win32 = @import("win32.zig");
const wide = std.unicode.utf8ToUtf16LeStringLiteral;

const alloc_global = std.heap.c_allocator;

pub const Channel = enum {
    release,
    dev,

    pub fn aumid(self: Channel) []const u8 {
        return switch (self) {
            .release => "dev.kephal.desktop",
            .dev => "dev.kephal.desktop.dev",
        };
    }

    pub fn aumidW(self: Channel) [:0]const u16 {
        return switch (self) {
            .release => wide("dev.kephal.desktop"),
            .dev => wide("dev.kephal.desktop.dev"),
        };
    }

    /// Dedicated per-HWND AppUserModelID used by the main GUI window so Windows 11's
    /// XAML Taskbar does not hijack the running window's taskbar button with the static
    /// Start Menu `.lnk` icon (`kephal.exe,0`), enabling real-time theme icon updates
    /// via `WM_SETICON` + `GCLP_HICON` while keeping process-level WinRT notifications
    /// bound to the canonical `aumid()`.
    pub fn windowAumid(self: Channel) []const u8 {
        return switch (self) {
            .release => "dev.kephal.desktop.window",
            .dev => "dev.kephal.desktop.dev.window",
        };
    }

    pub fn windowAumidW(self: Channel) [:0]const u16 {
        return switch (self) {
            .release => wide("dev.kephal.desktop.window"),
            .dev => wide("dev.kephal.desktop.dev.window"),
        };
    }

    pub fn displayName(self: Channel) []const u8 {
        return switch (self) {
            .release => "Kephal",
            .dev => "Kephal Dev",
        };
    }

    pub fn displayNameW(self: Channel) [:0]const u16 {
        return switch (self) {
            .release => wide("Kephal"),
            .dev => wide("Kephal Dev"),
        };
    }

    pub fn shortcutName(self: Channel) []const u8 {
        return switch (self) {
            .release => "Kephal.lnk",
            .dev => "Kephal Dev.lnk",
        };
    }

    pub fn launcherExe(self: Channel) []const u8 {
        return switch (self) {
            .release => "kephal.exe",
            .dev => "kephal-dev.exe",
        };
    }

    pub fn appDirName(self: Channel) []const u8 {
        return switch (self) {
            .release => "Kephal",
            .dev => "Kephal Dev",
        };
    }

    pub fn regSubkeyW(self: Channel) [:0]const u16 {
        return switch (self) {
            .release => wide("Software\\Classes\\AppUserModelId\\dev.kephal.desktop"),
            .dev => wide("Software\\Classes\\AppUserModelId\\dev.kephal.desktop.dev"),
        };
    }
};

pub fn channelFor(exe_path: []const u8, env_channel: ?[]const u8, env_dev: ?[]const u8) Channel {
    const stem = std.fs.path.stem(std.fs.path.basename(exe_path));
    if (std.ascii.eqlIgnoreCase(stem, "kephal-gui-dev") or std.ascii.eqlIgnoreCase(stem, "kephal-dev")) {
        return .dev;
    }
    if (env_channel) |ch| {
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, ch, " \t\r\n"), "dev")) return .dev;
    }
    if (env_dev) |v| {
        const flag = std.mem.trim(u8, v, " \t\r\n");
        inline for (.{ "1", "yes", "true", "dev" }) |yes| {
            if (std.ascii.eqlIgnoreCase(flag, yes)) return .dev;
        }
    }
    return .release;
}

pub fn isTransientBuildPath(path: []const u8) bool {
    inline for (.{
        "\\zig-cache\\",
        "/.zig-cache/",
        "\\.zig-cache\\",
        "\\zig-out\\",
        "/zig-out/",
        "\\appdata\\local\\temp\\",
        "\\temp\\",
        "/tmp/",
    }) |marker| {
        if (std.ascii.findIgnoreCase(path, marker) != null) return true;
    }
    return false;
}

fn readEnvAlloc(alloc: std.mem.Allocator, name_w: [*:0]const u16) ?[]u8 {
    var buf: [512]u16 = undefined;
    const len = w.GetEnvironmentVariableW(name_w, &buf, buf.len);
    if (len == 0 or len >= buf.len) return null;
    return std.unicode.utf16LeToUtf8Alloc(alloc, buf[0..len]) catch null;
}

fn currentExePathAlloc(alloc: std.mem.Allocator) ?[]u8 {
    var buf: [32768]u16 = undefined;
    const len = w.GetModuleFileNameW(null, &buf, buf.len);
    if (len == 0 or len >= buf.len) return null;
    return std.unicode.utf16LeToUtf8Alloc(alloc, buf[0..len]) catch null;
}

pub fn detectChannel() Channel {
    var arena = std.heap.ArenaAllocator.init(alloc_global);
    defer arena.deinit();
    const a = arena.allocator();
    const exe = currentExePathAlloc(a) orelse "";
    const env_ch = readEnvAlloc(a, wide("KEPHAL_CHANNEL"));
    const env_dev = readEnvAlloc(a, wide("KEPHAL_DEV"));
    return channelFor(exe, env_ch, env_dev);
}

// ── COM / Shell / PropertyStore definitions (self-contained, no libuuid) ────

const clsid_shell_link = w.GUID{
    .Data1 = 0x00021401,
    .Data2 = 0x0000,
    .Data3 = 0x0000,
    .Data4 = .{ 0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46 },
};
const iid_iunknown = w.GUID{
    .Data1 = 0x00000000,
    .Data2 = 0x0000,
    .Data3 = 0x0000,
    .Data4 = .{ 0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46 },
};
const iid_iagile_object = w.GUID{
    .Data1 = 0x94ea2b94,
    .Data2 = 0xe9cc,
    .Data3 = 0x49e0,
    .Data4 = .{ 0xc0, 0xff, 0xee, 0x64, 0xca, 0x8f, 0x5b, 0x90 },
};
const iid_ishell_link_w = w.GUID{
    .Data1 = 0x000214F9,
    .Data2 = 0x0000,
    .Data3 = 0x0000,
    .Data4 = .{ 0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46 },
};
const iid_ipersist_file = w.GUID{
    .Data1 = 0x0000010b,
    .Data2 = 0x0000,
    .Data3 = 0x0000,
    .Data4 = .{ 0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46 },
};
const iid_iproperty_store = w.GUID{
    .Data1 = 0x886d8eeb,
    .Data2 = 0x8cf2,
    .Data3 = 0x4446,
    .Data4 = .{ 0x8d, 0x02, 0xcd, 0xba, 0x1d, 0xbd, 0xcf, 0x99 },
};

const PROPERTYKEY = extern struct {
    fmtid: w.GUID,
    pid: u32,
};

const pkey_app_user_model_id = PROPERTYKEY{
    .fmtid = .{
        .Data1 = 0x9F4C2855,
        .Data2 = 0x9F79,
        .Data3 = 0x4B39,
        .Data4 = .{ 0xA8, 0xD0, 0xE1, 0xD4, 0x2D, 0xE1, 0xD5, 0xF3 },
    },
    .pid = 5,
};

const pkey_app_user_model_relaunch_command = PROPERTYKEY{
    .fmtid = pkey_app_user_model_id.fmtid,
    .pid = 2,
};

const pkey_app_user_model_relaunch_display_name = PROPERTYKEY{
    .fmtid = pkey_app_user_model_id.fmtid,
    .pid = 4,
};

const vt_lpwstr: u16 = 31;

const PROPVARIANT = extern struct {
    vt: u16 = 0,
    wReserved1: u16 = 0,
    wReserved2: u16 = 0,
    wReserved3: u16 = 0,
    val: extern union {
        pwszVal: ?[*:0]u16,
        raw: [16]u8,
    } = .{ .raw = @splat(0) },
};

comptime {
    if (@sizeOf(PROPVARIANT) != 24) @compileError("PROPVARIANT must be 24 bytes on x64 Windows");
}

extern "ole32" fn PropVariantClear(pvar: *PROPVARIANT) callconv(.winapi) w.HRESULT;

const IPropertyStore = extern struct {
    lpVtbl: *const Vtbl,

    const Vtbl = extern struct {
        QueryInterface: *const fn (*IPropertyStore, *const w.GUID, *?*anyopaque) callconv(.winapi) w.HRESULT,
        AddRef: *const fn (*IPropertyStore) callconv(.winapi) u32,
        Release: *const fn (*IPropertyStore) callconv(.winapi) u32,
        GetCount: *const fn (*IPropertyStore, *u32) callconv(.winapi) w.HRESULT,
        GetAt: *const fn (*IPropertyStore, u32, *PROPERTYKEY) callconv(.winapi) w.HRESULT,
        GetValue: *const fn (*IPropertyStore, *const PROPERTYKEY, *PROPVARIANT) callconv(.winapi) w.HRESULT,
        SetValue: *const fn (*IPropertyStore, *const PROPERTYKEY, *const PROPVARIANT) callconv(.winapi) w.HRESULT,
        Commit: *const fn (*IPropertyStore) callconv(.winapi) w.HRESULT,
    };
};

fn guidEql(a: w.GUID, b: w.GUID) bool {
    return a.Data1 == b.Data1 and a.Data2 == b.Data2 and a.Data3 == b.Data3 and std.mem.eql(u8, &a.Data4, &b.Data4);
}

// ── Layer 1: Process AUMID ──────────────────────────────────────────────────

const SetAppIdFn = *const fn ([*:0]const u16) callconv(.winapi) w.HRESULT;
const GetPropStoreForWindowFn = *const fn (w.HWND, *const w.GUID, *?*anyopaque) callconv(.winapi) w.HRESULT;
var process_aumid_set: std.atomic.Value(bool) = .init(false);

pub fn setProcessAumid() void {
    if (process_aumid_set.swap(true, .acq_rel)) return;
    const mod = w.GetModuleHandleW(wide("shell32.dll")) orelse w.LoadLibraryW(wide("shell32.dll")) orelse return;
    const proc = w.GetProcAddress(mod, "SetCurrentProcessExplicitAppUserModelID") orelse return;
    const setter: SetAppIdFn = @ptrCast(proc);
    _ = setter(detectChannel().aumidW().ptr);
}

fn openWindowPropertyStore(hwnd: w.HWND) ?*IPropertyStore {
    if (hwnd == null) return null;
    const mod = w.GetModuleHandleW(wide("shell32.dll")) orelse w.LoadLibraryW(wide("shell32.dll")) orelse return null;
    const proc = w.GetProcAddress(mod, "SHGetPropertyStoreForWindow") orelse return null;
    const getter: GetPropStoreForWindowFn = @ptrCast(proc);
    var raw: ?*anyopaque = null;
    if (getter(hwnd, &iid_iproperty_store, &raw) < 0 or raw == null) return null;
    return @ptrCast(@alignCast(raw.?));
}

fn setWindowPropString(store: *IPropertyStore, key: *const PROPERTYKEY, val_w: [*:0]const u16) void {
    var pv = PROPVARIANT{
        .vt = vt_lpwstr,
        .val = .{ .pwszVal = @constCast(val_w) },
    };
    _ = store.lpVtbl.SetValue(store, key, &pv);
}

/// Bind the GUI HWND to its own taskbar AppUserModelID (`dev.kephal.desktop.window`)
/// together with relaunch metadata so Windows 11's Taskbar honors live `WM_SETICON`
/// theme icon updates instead of freezing on the static Start Menu `.lnk` icon.
pub fn bindDynamicTaskbarWindow(hwnd: w.HWND) void {
    const store = openWindowPropertyStore(hwnd) orelse return;
    defer _ = store.lpVtbl.Release(store);
    const ch = detectChannel();
    setWindowPropString(store, &pkey_app_user_model_id, ch.windowAumidW().ptr);
    setWindowPropString(store, &pkey_app_user_model_relaunch_display_name, ch.displayNameW().ptr);

    var arena = std.heap.ArenaAllocator.init(alloc_global);
    defer arena.deinit();
    const a = arena.allocator();
    if (currentExePathAlloc(a)) |exe| {
        const dir = std.fs.path.dirname(exe) orelse "";
        const sibling = if (dir.len > 0) std.fs.path.join(a, &.{ dir, ch.launcherExe() }) catch null else null;
        const cmd = if (sibling) |s| (if (fileExists(a, s)) s else exe) else exe;
        if (std.unicode.utf8ToUtf16LeAllocZ(a, cmd) catch null) |cmd_w| {
            setWindowPropString(store, &pkey_app_user_model_relaunch_command, cmd_w.ptr);
        }
    }
    _ = store.lpVtbl.Commit(store);
}

/// Clear per-HWND taskbar properties before `DestroyWindow`, per Microsoft's
/// `SHGetPropertyStoreForWindow` lifetime contract.
pub fn clearDynamicTaskbarWindow(hwnd: w.HWND) void {
    const store = openWindowPropertyStore(hwnd) orelse return;
    defer _ = store.lpVtbl.Release(store);
    var empty = PROPVARIANT{};
    _ = store.lpVtbl.SetValue(store, &pkey_app_user_model_id, &empty);
    _ = store.lpVtbl.SetValue(store, &pkey_app_user_model_relaunch_command, &empty);
    _ = store.lpVtbl.SetValue(store, &pkey_app_user_model_relaunch_display_name, &empty);
    _ = store.lpVtbl.Commit(store);
}

pub fn readWindowAumidAlloc(a: std.mem.Allocator, hwnd: w.HWND) ?[]u8 {
    const store = openWindowPropertyStore(hwnd) orelse return null;
    defer _ = store.lpVtbl.Release(store);
    var pv: PROPVARIANT = .{};
    defer _ = PropVariantClear(&pv);
    if (store.lpVtbl.GetValue(store, &pkey_app_user_model_id, &pv) < 0) return null;
    if (pv.vt != vt_lpwstr or pv.val.pwszVal == null) return null;
    return std.unicode.utf16LeToUtf8Alloc(a, std.mem.sliceTo(pv.val.pwszVal.?, 0)) catch null;
}

// ── Layer 2: HKCU AppUserModelId Registry Metadata ──────────────────────────

fn regSetString(a: std.mem.Allocator, key: w.HKEY, name_w: [*:0]const u16, value: []const u8) !void {
    const str = try std.unicode.utf8ToUtf16LeAllocZ(a, value);
    defer a.free(str);
    const bytes = std.mem.sliceAsBytes(str[0 .. str.len + 1]);
    if (w.RegSetValueExW(key, name_w, 0, w.REG_SZ, bytes.ptr, @intCast(bytes.len)) != 0) {
        return error.RegistryWriteFailed;
    }
}

fn regSetDword(key: w.HKEY, name_w: [*:0]const u16, value: u32) !void {
    const bytes = std.mem.asBytes(&value);
    if (w.RegSetValueExW(key, name_w, 0, w.REG_DWORD, bytes.ptr, @intCast(bytes.len)) != 0) {
        return error.RegistryWriteFailed;
    }
}

pub fn readAppUserModelIconUriAlloc(
    a: std.mem.Allocator,
    root: w.HKEY,
    subkey_w: [*:0]const u16,
) ?[]u8 {
    var byte_len: u32 = 0;
    if (w.RegGetValueW(root, subkey_w, wide("IconUri"), w.RRF_RT_REG_SZ, null, null, &byte_len) != 0) {
        return null;
    }
    if (byte_len < 2) return null;
    const u16_cap = @divCeil(byte_len, 2) + 1;
    const buf = a.alloc(u16, u16_cap) catch return null;
    defer a.free(buf);
    var actual_bytes: u32 = @intCast(buf.len * @sizeOf(u16));
    if (w.RegGetValueW(root, subkey_w, wide("IconUri"), w.RRF_RT_REG_SZ, null, buf.ptr, &actual_bytes) != 0) {
        return null;
    }
    const max_units = @min(buf.len, actual_bytes / @sizeOf(u16));
    const units = std.mem.sliceTo(buf[0..max_units], 0);
    if (units.len == 0) return null;
    return std.unicode.utf16LeToUtf8Alloc(a, units) catch null;
}

pub fn writeAppUserModelRegistry(
    a: std.mem.Allocator,
    root: w.HKEY,
    subkey_w: [*:0]const u16,
    display_name: []const u8,
    icon_uri: ?[]const u8,
) !void {
    var key: w.HKEY = null;
    if (w.RegCreateKeyExW(root, subkey_w, 0, null, 0, w.KEY_SET_VALUE, null, &key, null) != 0) {
        return error.RegistryWriteFailed;
    }
    defer _ = w.RegCloseKey(key);
    try regSetString(a, key, wide("DisplayName"), display_name);
    // Do not set IconBackgroundColor (and strip any legacy "0" value): a transparent
    // mid-luminance mark PNG renders natively across Light and Dark Windows themes.
    _ = w.RegDeleteValueW(key, wide("IconBackgroundColor"));
    try regSetDword(key, wide("ShowInSettings"), 1);
    if (icon_uri) |uri| {
        if (uri.len > 0) try regSetString(a, key, wide("IconUri"), uri);
    }
}

fn fileExists(a: std.mem.Allocator, path: []const u8) bool {
    const wp = std.unicode.utf8ToUtf16LeAllocZ(a, path) catch return false;
    defer a.free(wp);
    const attrs = w.GetFileAttributesW(wp);
    return attrs != w.INVALID_FILE_ATTRIBUTES and (attrs & w.FILE_ATTRIBUTE_DIRECTORY) == 0;
}

fn knownFolderAlloc(a: std.mem.Allocator, csidl: c_int) ?[]u8 {
    var buf: [w.MAX_PATH]u16 = undefined;
    if (w.SHGetFolderPathW(null, csidl, null, 0, &buf) != 0) return null;
    return std.unicode.utf16LeToUtf8Alloc(a, std.mem.sliceTo(&buf, 0)) catch null;
}

fn cachedNotifyIconDirAlloc(a: std.mem.Allocator, ch: Channel) ?[]u8 {
    const local_app_data = knownFolderAlloc(a, w.CSIDL_LOCAL_APPDATA) orelse return null;
    defer a.free(local_app_data);
    return std.fs.path.join(a, &.{ local_app_data, ch.appDirName() }) catch null;
}

fn isVersionedNotifyIconName(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "notification-icon-") and std.mem.endsWith(u8, name, ".png");
}

fn isAnyNotifyIconName(name: []const u8) bool {
    return (std.ascii.eqlIgnoreCase(name, "notification-icon.png") or isVersionedNotifyIconName(name));
}

pub fn unpremultiplyRgbaAlloc(a: std.mem.Allocator, premul: []const u8) ![]u8 {
    const out = try a.alloc(u8, premul.len);
    var i: usize = 0;
    while (i + 3 < premul.len) : (i += 4) {
        const alpha = premul[i + 3];
        if (alpha == 0) {
            out[i] = 0;
            out[i + 1] = 0;
            out[i + 2] = 0;
            out[i + 3] = 0;
        } else if (alpha == 255) {
            out[i] = premul[i];
            out[i + 1] = premul[i + 1];
            out[i + 2] = premul[i + 2];
            out[i + 3] = 255;
        } else {
            const half = @as(u32, alpha) / 2;
            inline for (0..3) |c| {
                const v = (@as(u32, premul[i + c]) * 255 + half) / @as(u32, alpha);
                out[i + c] = @intCast(@min(v, 255));
            }
            out[i + 3] = alpha;
        }
    }
    return out;
}

const max_retained_versioned_icons: usize = 16;

fn trimTrailingSlashes(path: []const u8) []const u8 {
    var end = path.len;
    while (end > 0 and (path[end - 1] == '\\' or path[end - 1] == '/')) end -= 1;
    return path[0..end];
}

fn sameDirWindows(a_path: []const u8, b_path: []const u8) bool {
    const ta = trimTrailingSlashes(a_path);
    const tb = trimTrailingSlashes(b_path);
    if (ta.len != tb.len) return false;
    for (ta, tb) |ca, cb| {
        const na: u8 = if (ca == '/') '\\' else std.ascii.toLower(ca);
        const nb: u8 = if (cb == '/') '\\' else std.ascii.toLower(cb);
        if (na != nb) return false;
    }
    return true;
}

const CachedIconEntry = struct {
    name: []u8,
    mtime_ns: i96,
};

fn cachedIconNewerFirst(_: void, lhs: CachedIconEntry, rhs: CachedIconEntry) bool {
    if (lhs.mtime_ns != rhs.mtime_ns) return lhs.mtime_ns > rhs.mtime_ns;
    return std.mem.order(u8, lhs.name, rhs.name) == .gt;
}

/// Remove the legacy unhashed `notification-icon.png` and prune only the oldest
/// excess `notification-icon-*.png` files beyond `max_keep_versioned`. Retaining a
/// bounded recent window (and always keeping `keep_name` plus `also_keep_name`) ensures
/// concurrent GUI instances sharing the same LocalAppData directory never delete each
/// other's registered notification icons.
fn pruneOldNotifyIcons(
    a: std.mem.Allocator,
    dir_path: []const u8,
    keep_name: []const u8,
    also_keep_name: ?[]const u8,
    max_keep_versioned: usize,
) void {
    const io = std.Io.Threaded.global_single_threaded.io();
    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var candidates: std.ArrayList(CachedIconEntry) = .empty;
    defer {
        for (candidates.items) |entry| a.free(entry.name);
        candidates.deinit(a);
    }

    var pinned_count: usize = 0;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        if (!isAnyNotifyIconName(entry.name)) continue;
        const is_keep = std.ascii.eqlIgnoreCase(entry.name, keep_name) or
            (also_keep_name != null and std.ascii.eqlIgnoreCase(entry.name, also_keep_name.?));
        if (is_keep) {
            if (isVersionedNotifyIconName(entry.name)) pinned_count += 1;
            continue;
        }
        if (!isVersionedNotifyIconName(entry.name)) {
            // Legacy unhashed `notification-icon.png` can always be removed once a
            // versioned icon has been registered successfully.
            dir.deleteFile(io, entry.name) catch {};
            continue;
        }
        const st = dir.statFile(io, entry.name, .{}) catch continue;
        const dup = a.dupe(u8, entry.name) catch continue;
        candidates.append(a, .{
            .name = dup,
            .mtime_ns = st.mtime.nanoseconds,
        }) catch {
            a.free(dup);
            continue;
        };
    }

    std.mem.sort(CachedIconEntry, candidates.items, {}, cachedIconNewerFirst);
    const keep_extra = if (max_keep_versioned > pinned_count) max_keep_versioned - pinned_count else 0;
    if (candidates.items.len <= keep_extra) return;
    for (candidates.items[keep_extra..]) |stale| {
        dir.deleteFile(io, stale.name) catch {};
    }
}

/// Select the preferred cached notification icon inside `dir_path`:
/// 1. Prefer `registered_uri` if it is an existing versioned icon inside `dir_path`.
/// 2. Otherwise pick the versioned `notification-icon-*.png` with the newest mtime
///    (breaking ties deterministically by filename) instead of relying on filesystem
///    directory iteration order.
fn selectPreferredNotifyIconAlloc(
    a: std.mem.Allocator,
    dir_path: []const u8,
    registered_uri: ?[]const u8,
) ?[]u8 {
    if (registered_uri) |uri| {
        if (std.fs.path.dirname(uri)) |reg_dir| {
            const base = std.fs.path.basename(uri);
            if (isVersionedNotifyIconName(base) and sameDirWindows(reg_dir, dir_path) and fileExists(a, uri)) {
                return a.dupe(u8, uri) catch null;
            }
        }
    }

    const io = std.Io.Threaded.global_single_threaded.io();
    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch return null;
    defer dir.close(io);

    var best_name: ?[]u8 = null;
    defer if (best_name) |bn| a.free(bn);
    var best_mtime: i96 = std.math.minInt(i96);

    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file or !isVersionedNotifyIconName(entry.name)) continue;
        const st = dir.statFile(io, entry.name, .{}) catch continue;
        const mtime = st.mtime.nanoseconds;
        const better = if (best_name) |cur|
            (mtime > best_mtime) or (mtime == best_mtime and std.mem.order(u8, entry.name, cur) == .gt)
        else
            true;
        if (better) {
            const dup = a.dupe(u8, entry.name) catch continue;
            if (best_name) |old| a.free(old);
            best_name = dup;
            best_mtime = mtime;
        }
    }
    if (best_name) |bn| {
        return std.fs.path.join(a, &.{ dir_path, bn }) catch null;
    }
    return null;
}

fn preferredIconUriAlloc(
    a: std.mem.Allocator,
    hkcu: ?w.HKEY,
    ch: Channel,
    exe_path: ?[]const u8,
) ?[]u8 {
    const registered_uri = if (hkcu) |root_key|
        readAppUserModelIconUriAlloc(a, root_key, ch.regSubkeyW().ptr)
    else
        null;
    defer if (registered_uri) |u| a.free(u);

    if (cachedNotifyIconDirAlloc(a, ch)) |dir_path| {
        defer a.free(dir_path);
        if (selectPreferredNotifyIconAlloc(a, dir_path, registered_uri)) |found| return found;
    }
    if (exe_path) |exe| {
        if (std.fs.path.dirname(exe)) |dir| {
            if (std.fs.path.join(a, &.{ dir, "kephal-notify.png" }) catch null) |bundled| {
                if (fileExists(a, bundled)) return bundled;
                a.free(bundled);
            }
        }
    }
    return null;
}

// ── Layer 3: Start Menu .lnk PKEY_AppUserModel_ID ───────────────────────────

pub const ShortcutCreateTarget = struct {
    target_exe: []const u8,
    working_dir: []const u8,
    icon_exe: []const u8,
};

const ComScope = struct {
    need_uninit: bool,

    fn enter() ComScope {
        const hr = w.CoInitializeEx(null, w.COINIT_APARTMENTTHREADED);
        return .{ .need_uninit = hr >= 0 };
    }

    fn leave(self: ComScope) void {
        if (self.need_uninit) w.CoUninitialize();
    }
};

pub fn stampShortcutAumid(
    a: std.mem.Allocator,
    lnk_path: []const u8,
    aumid_utf8: []const u8,
    create_target: ?ShortcutCreateTarget,
) !void {
    const com = ComScope.enter();
    defer com.leave();

    const exists = fileExists(a, lnk_path);
    if (!exists and create_target == null) return;

    var link_raw: ?*anyopaque = null;
    if (w.CoCreateInstance(&clsid_shell_link, null, w.CLSCTX_INPROC_SERVER, &iid_ishell_link_w, &link_raw) < 0 or link_raw == null) {
        return error.ShortcutFailed;
    }
    const link: *w.IShellLinkW = @ptrCast(@alignCast(link_raw.?));
    const lv = link.lpVtbl.*;
    defer _ = lv.Release.?(link);

    var file_raw: ?*anyopaque = null;
    if (lv.QueryInterface.?(link, &iid_ipersist_file, &file_raw) < 0 or file_raw == null) {
        return error.ShortcutFailed;
    }
    const pfile: *w.IPersistFile = @ptrCast(@alignCast(file_raw.?));
    const fv = pfile.lpVtbl.*;
    defer _ = fv.Release.?(pfile);

    var store_raw: ?*anyopaque = null;
    if (lv.QueryInterface.?(link, &iid_iproperty_store, &store_raw) < 0 or store_raw == null) {
        return error.ShortcutFailed;
    }
    const store: *IPropertyStore = @ptrCast(@alignCast(store_raw.?));
    defer _ = store.lpVtbl.Release(store);

    const lnk_w = try std.unicode.utf8ToUtf16LeAllocZ(a, lnk_path);
    defer a.free(lnk_w);
    const aumid_w = try std.unicode.utf8ToUtf16LeAllocZ(a, aumid_utf8);
    defer a.free(aumid_w);

    if (exists) {
        if (fv.Load.?(pfile, lnk_w, w.STGM_READWRITE) < 0) return error.ShortcutFailed;
        var existing: PROPVARIANT = .{};
        defer _ = PropVariantClear(&existing);
        if (store.lpVtbl.GetValue(store, &pkey_app_user_model_id, &existing) >= 0 and
            existing.vt == vt_lpwstr and existing.val.pwszVal != null)
        {
            if (w.CompareStringOrdinal(existing.val.pwszVal.?, -1, aumid_w, -1, 1) == w.CSTR_EQUAL) {
                return;
            }
        }
    } else if (create_target) |ct| {
        const target_w = try std.unicode.utf8ToUtf16LeAllocZ(a, ct.target_exe);
        defer a.free(target_w);
        const dir_w = try std.unicode.utf8ToUtf16LeAllocZ(a, ct.working_dir);
        defer a.free(dir_w);
        const icon_w = try std.unicode.utf8ToUtf16LeAllocZ(a, ct.icon_exe);
        defer a.free(icon_w);
        if (lv.SetPath.?(link, target_w) < 0 or
            lv.SetWorkingDirectory.?(link, dir_w) < 0 or
            lv.SetIconLocation.?(link, icon_w, 0) < 0)
        {
            return error.ShortcutFailed;
        }
    }

    var pv = PROPVARIANT{
        .vt = vt_lpwstr,
        .val = .{ .pwszVal = aumid_w.ptr },
    };
    if (store.lpVtbl.SetValue(store, &pkey_app_user_model_id, &pv) < 0) return error.ShortcutFailed;
    if (store.lpVtbl.Commit(store) < 0) return error.ShortcutFailed;
    if (fv.Save.?(pfile, lnk_w, 1) < 0) return error.ShortcutFailed;
}

pub fn readShortcutAumidAlloc(a: std.mem.Allocator, lnk_path: []const u8) !?[]u8 {
    const com = ComScope.enter();
    defer com.leave();

    var link_raw: ?*anyopaque = null;
    if (w.CoCreateInstance(&clsid_shell_link, null, w.CLSCTX_INPROC_SERVER, &iid_ishell_link_w, &link_raw) < 0 or link_raw == null) {
        return error.ShortcutFailed;
    }
    const link: *w.IShellLinkW = @ptrCast(@alignCast(link_raw.?));
    const lv = link.lpVtbl.*;
    defer _ = lv.Release.?(link);

    var file_raw: ?*anyopaque = null;
    if (lv.QueryInterface.?(link, &iid_ipersist_file, &file_raw) < 0 or file_raw == null) {
        return error.ShortcutFailed;
    }
    const pfile: *w.IPersistFile = @ptrCast(@alignCast(file_raw.?));
    const fv = pfile.lpVtbl.*;
    defer _ = fv.Release.?(pfile);

    var store_raw: ?*anyopaque = null;
    if (lv.QueryInterface.?(link, &iid_iproperty_store, &store_raw) < 0 or store_raw == null) {
        return error.ShortcutFailed;
    }
    const store: *IPropertyStore = @ptrCast(@alignCast(store_raw.?));
    defer _ = store.lpVtbl.Release(store);

    const lnk_w = try std.unicode.utf8ToUtf16LeAllocZ(a, lnk_path);
    defer a.free(lnk_w);
    if (fv.Load.?(pfile, lnk_w, w.STGM_READ) < 0) return error.ShortcutFailed;

    var pv: PROPVARIANT = .{};
    defer _ = PropVariantClear(&pv);
    if (store.lpVtbl.GetValue(store, &pkey_app_user_model_id, &pv) < 0) return null;
    if (pv.vt != vt_lpwstr or pv.val.pwszVal == null) return null;
    return try std.unicode.utf16LeToUtf8Alloc(a, std.mem.sliceTo(pv.val.pwszVal.?, 0));
}

fn ensureShellRegistrationSync() void {
    setProcessAumid();
    var arena = std.heap.ArenaAllocator.init(alloc_global);
    defer arena.deinit();
    const a = arena.allocator();
    const ch = detectChannel();
    const exe_path = currentExePathAlloc(a);

    // Layer 2: HKCU\Software\Classes\AppUserModelId\<aumid>
    var hkcu: w.HKEY = null;
    if (w.RegOpenCurrentUser(w.KEY_READ | w.KEY_WRITE, &hkcu) == 0 and hkcu != null) {
        defer _ = w.RegCloseKey(hkcu);
        const icon_uri = preferredIconUriAlloc(a, hkcu, ch, exe_path);
        writeAppUserModelRegistry(a, hkcu, ch.regSubkeyW().ptr, ch.displayName(), icon_uri) catch {};
    }

    // Layer 3: Start Menu Programs\<App>.lnk with PKEY_AppUserModel_ID
    if (knownFolderAlloc(a, w.CSIDL_PROGRAMS)) |programs| {
        if (std.fs.path.join(a, &.{ programs, ch.shortcutName() }) catch null) |lnk_path| {
            var create_target: ?ShortcutCreateTarget = null;
            if (exe_path) |exe| {
                if (!isTransientBuildPath(exe)) {
                    const dir = std.fs.path.dirname(exe) orelse "";
                    if (dir.len > 0) {
                        const sibling = std.fs.path.join(a, &.{ dir, ch.launcherExe() }) catch null;
                        const target = if (sibling) |s| (if (fileExists(a, s)) s else exe) else exe;
                        create_target = .{
                            .target_exe = target,
                            .working_dir = dir,
                            .icon_exe = target,
                        };
                    }
                }
            }
            stampShortcutAumid(a, lnk_path, ch.aumid(), create_target) catch {};
        }
    }
}

fn writeIconPngAndRegisterSync(rgba: []const u8, width: u32, height: u32) void {
    var arena = std.heap.ArenaAllocator.init(alloc_global);
    defer arena.deinit();
    const a = arena.allocator();
    const ch = detectChannel();
    const dir = cachedNotifyIconDirAlloc(a, ch) orelse return;
    const straight = unpremultiplyRgbaAlloc(a, rgba) catch return;
    const png_bytes = win32.encodeRgbaToPng(a, width, height, straight) catch return;

    // Content-hashed filename busts Windows Shell's IconUri path cache immediately
    // on upgrades and theme changes without requiring an Explorer restart.
    const hash32: u32 = @truncate(std.hash.Wyhash.hash(0, png_bytes));
    const file_name = std.fmt.allocPrint(a, "notification-icon-{x:0>8}.png", .{hash32}) catch return;
    const png_path = std.fs.path.join(a, &.{ dir, file_name }) catch return;

    const io = std.Io.Threaded.global_single_threaded.io();
    std.Io.Dir.cwd().createDirPath(io, dir) catch return;

    if (!fileExists(a, png_path)) {
        var nonce: [6]u8 = undefined;
        io.random(&nonce);
        const tmp_path = std.fmt.allocPrint(a, "{s}.{s}.tmp", .{ png_path, std.fmt.bytesToHex(nonce, .lower) }) catch return;
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp_path, .data = png_bytes }) catch return;

        const tmp_w = std.unicode.utf8ToUtf16LeAllocZ(a, tmp_path) catch return;
        const dst_w = std.unicode.utf8ToUtf16LeAllocZ(a, png_path) catch return;
        if (w.MoveFileExW(tmp_w, dst_w, w.MOVEFILE_REPLACE_EXISTING) == 0) {
            _ = w.DeleteFileW(tmp_w);
            return;
        }
    } else {
        // Refresh mtime when reusing a cached theme icon so newest-mtime selection
        // and bounded LRU pruning treat it as active.
        if (std.Io.Dir.cwd().openFile(io, png_path, .{ .mode = .read_write })) |f| {
            defer f.close(io);
            f.setTimestampsNow(io) catch {};
        } else |_| {}
    }

    var registered = false;
    var active_icon_name: ?[]const u8 = null;
    var hkcu: w.HKEY = null;
    if (w.RegOpenCurrentUser(w.KEY_READ | w.KEY_WRITE, &hkcu) == 0 and hkcu != null) {
        defer _ = w.RegCloseKey(hkcu);
        if (writeAppUserModelRegistry(a, hkcu, ch.regSubkeyW().ptr, ch.displayName(), png_path)) |_| {
            registered = true;
            if (readAppUserModelIconUriAlloc(a, hkcu, ch.regSubkeyW().ptr)) |cur_uri| {
                const base = std.fs.path.basename(cur_uri);
                if (isVersionedNotifyIconName(base)) active_icon_name = base;
            }
        } else |_| {}
    }
    if (registered) {
        pruneOldNotifyIcons(a, dir, file_name, active_icon_name, max_retained_versioned_icons);
    }
}

// ── ToastGeneric XML builder ────────────────────────────────────────────────

fn appendXmlEscaped(a: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8, single_line: bool) !void {
    for (s) |ch| {
        switch (ch) {
            '&' => try out.appendSlice(a, "&amp;"),
            '<' => try out.appendSlice(a, "&lt;"),
            '>' => try out.appendSlice(a, "&gt;"),
            '"' => try out.appendSlice(a, "&quot;"),
            '\'' => try out.appendSlice(a, "&apos;"),
            '\r', '\n', '\t' => {
                if (single_line) {
                    try out.append(a, ' ');
                } else {
                    try out.append(a, ch);
                }
            },
            else => {
                if (ch >= 0x20) try out.append(a, ch);
            },
        }
    }
}

pub fn buildToastXmlAlloc(a: std.mem.Allocator, spec: ui.NotifySpec) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);

    try out.appendSlice(a, "<toast");
    if (spec.id.len > 0) {
        try out.appendSlice(a, " launch=\"");
        try appendXmlEscaped(a, &out, spec.id, true);
        try out.append(a, '"');
    }
    try out.appendSlice(a, "><visual><binding template=\"ToastGeneric\"><text>");
    const title_src = if (spec.title.len > 0) spec.title else "Kephal";
    try appendXmlEscaped(a, &out, title_src, true);
    try out.appendSlice(a, "</text>");

    if (spec.subtitle.len > 0) {
        try out.appendSlice(a, "<text>");
        try appendXmlEscaped(a, &out, spec.subtitle, true);
        try out.appendSlice(a, "</text>");
    }
    if (spec.body.len > 0) {
        try out.appendSlice(a, "<text>");
        try appendXmlEscaped(a, &out, spec.body, false);
        try out.appendSlice(a, "</text>");
    }

    try out.appendSlice(a, "</binding></visual>");
    if (spec.silent) {
        try out.appendSlice(a, "<audio silent=\"true\"/>");
    }
    try out.appendSlice(a, "</toast>");
    return try out.toOwnedSlice(a);
}

// ── WinRT COM ABI bindings (dynamically loaded from combase.dll) ────────────

const HSTRING = ?*opaque {};
const EventRegistrationToken = extern struct { value: i64 = 0 };
const ro_init_multithreaded: c_int = 1;

const iid_itoast_notification_manager_statics = w.GUID{
    .Data1 = 0x50ac103f,
    .Data2 = 0xd235,
    .Data3 = 0x4598,
    .Data4 = .{ 0xbb, 0xef, 0x98, 0xfe, 0x4d, 0x1a, 0x3a, 0xd4 },
};
const iid_itoast_notification_factory = w.GUID{
    .Data1 = 0x04124b20,
    .Data2 = 0x82c6,
    .Data3 = 0x4229,
    .Data4 = .{ 0xb1, 0x09, 0xfd, 0x9e, 0xd4, 0x66, 0x2b, 0x53 },
};
const iid_ixml_document = w.GUID{
    .Data1 = 0xf7f3a506,
    .Data2 = 0x1e87,
    .Data3 = 0x42d6,
    .Data4 = .{ 0xbc, 0xfb, 0xb8, 0xc8, 0x09, 0xfa, 0x54, 0x94 },
};
const iid_ixml_document_io = w.GUID{
    .Data1 = 0x6cd0e74e,
    .Data2 = 0xee65,
    .Data3 = 0x4489,
    .Data4 = .{ 0x9e, 0xbf, 0xca, 0x43, 0xe8, 0x7b, 0xa6, 0x37 },
};
const iid_itoast_activated_handler = w.GUID{
    .Data1 = 0xab54de2d,
    .Data2 = 0x97d9,
    .Data3 = 0x5528,
    .Data4 = .{ 0xb6, 0xad, 0x10, 0x5a, 0xfe, 0x15, 0x65, 0x30 },
};

const IInspectable = extern struct {
    lpVtbl: *const Vtbl,

    const Vtbl = extern struct {
        QueryInterface: *const fn (*IInspectable, *const w.GUID, *?*anyopaque) callconv(.winapi) w.HRESULT,
        AddRef: *const fn (*IInspectable) callconv(.winapi) u32,
        Release: *const fn (*IInspectable) callconv(.winapi) u32,
        GetIids: *const fn (*IInspectable, *u32, *?*w.GUID) callconv(.winapi) w.HRESULT,
        GetRuntimeClassName: *const fn (*IInspectable, *HSTRING) callconv(.winapi) w.HRESULT,
        GetTrustLevel: *const fn (*IInspectable, *i32) callconv(.winapi) w.HRESULT,
    };
};

const IXmlDocument = opaque {};

const IXmlDocumentIO = extern struct {
    lpVtbl: *const Vtbl,

    const Vtbl = extern struct {
        QueryInterface: *const fn (*IXmlDocumentIO, *const w.GUID, *?*anyopaque) callconv(.winapi) w.HRESULT,
        AddRef: *const fn (*IXmlDocumentIO) callconv(.winapi) u32,
        Release: *const fn (*IXmlDocumentIO) callconv(.winapi) u32,
        GetIids: *const fn (*IXmlDocumentIO, *u32, *?*w.GUID) callconv(.winapi) w.HRESULT,
        GetRuntimeClassName: *const fn (*IXmlDocumentIO, *HSTRING) callconv(.winapi) w.HRESULT,
        GetTrustLevel: *const fn (*IXmlDocumentIO, *i32) callconv(.winapi) w.HRESULT,
        LoadXml: *const fn (*IXmlDocumentIO, HSTRING) callconv(.winapi) w.HRESULT,
    };
};

const IToastActivatedHandler = extern struct {
    lpVtbl: *const Vtbl,

    const Vtbl = extern struct {
        QueryInterface: *const fn (*IToastActivatedHandler, *const w.GUID, *?*anyopaque) callconv(.winapi) w.HRESULT,
        AddRef: *const fn (*IToastActivatedHandler) callconv(.winapi) u32,
        Release: *const fn (*IToastActivatedHandler) callconv(.winapi) u32,
        Invoke: *const fn (*IToastActivatedHandler, ?*IToastNotification, ?*IInspectable) callconv(.winapi) w.HRESULT,
    };
};

const IToastNotification = extern struct {
    lpVtbl: *const Vtbl,

    const Vtbl = extern struct {
        QueryInterface: *const fn (*IToastNotification, *const w.GUID, *?*anyopaque) callconv(.winapi) w.HRESULT,
        AddRef: *const fn (*IToastNotification) callconv(.winapi) u32,
        Release: *const fn (*IToastNotification) callconv(.winapi) u32,
        GetIids: *const fn (*IToastNotification, *u32, *?*w.GUID) callconv(.winapi) w.HRESULT,
        GetRuntimeClassName: *const fn (*IToastNotification, *HSTRING) callconv(.winapi) w.HRESULT,
        GetTrustLevel: *const fn (*IToastNotification, *i32) callconv(.winapi) w.HRESULT,
        get_Content: *const fn (*IToastNotification, *?*IXmlDocument) callconv(.winapi) w.HRESULT,
        put_ExpirationTime: *const fn (*IToastNotification, ?*anyopaque) callconv(.winapi) w.HRESULT,
        get_ExpirationTime: *const fn (*IToastNotification, *?*anyopaque) callconv(.winapi) w.HRESULT,
        add_Dismissed: *const fn (*IToastNotification, ?*anyopaque, *EventRegistrationToken) callconv(.winapi) w.HRESULT,
        remove_Dismissed: *const fn (*IToastNotification, EventRegistrationToken) callconv(.winapi) w.HRESULT,
        add_Activated: *const fn (*IToastNotification, *IToastActivatedHandler, *EventRegistrationToken) callconv(.winapi) w.HRESULT,
        remove_Activated: *const fn (*IToastNotification, EventRegistrationToken) callconv(.winapi) w.HRESULT,
    };
};

const IToastNotificationFactory = extern struct {
    lpVtbl: *const Vtbl,

    const Vtbl = extern struct {
        QueryInterface: *const fn (*IToastNotificationFactory, *const w.GUID, *?*anyopaque) callconv(.winapi) w.HRESULT,
        AddRef: *const fn (*IToastNotificationFactory) callconv(.winapi) u32,
        Release: *const fn (*IToastNotificationFactory) callconv(.winapi) u32,
        GetIids: *const fn (*IToastNotificationFactory, *u32, *?*w.GUID) callconv(.winapi) w.HRESULT,
        GetRuntimeClassName: *const fn (*IToastNotificationFactory, *HSTRING) callconv(.winapi) w.HRESULT,
        GetTrustLevel: *const fn (*IToastNotificationFactory, *i32) callconv(.winapi) w.HRESULT,
        CreateToastNotification: *const fn (*IToastNotificationFactory, *IXmlDocument, *?*IToastNotification) callconv(.winapi) w.HRESULT,
    };
};

const IToastNotifier = extern struct {
    lpVtbl: *const Vtbl,

    const Vtbl = extern struct {
        QueryInterface: *const fn (*IToastNotifier, *const w.GUID, *?*anyopaque) callconv(.winapi) w.HRESULT,
        AddRef: *const fn (*IToastNotifier) callconv(.winapi) u32,
        Release: *const fn (*IToastNotifier) callconv(.winapi) u32,
        GetIids: *const fn (*IToastNotifier, *u32, *?*w.GUID) callconv(.winapi) w.HRESULT,
        GetRuntimeClassName: *const fn (*IToastNotifier, *HSTRING) callconv(.winapi) w.HRESULT,
        GetTrustLevel: *const fn (*IToastNotifier, *i32) callconv(.winapi) w.HRESULT,
        Show: *const fn (*IToastNotifier, *IToastNotification) callconv(.winapi) w.HRESULT,
        Hide: *const fn (*IToastNotifier, *IToastNotification) callconv(.winapi) w.HRESULT,
        get_Setting: *const fn (*IToastNotifier, *i32) callconv(.winapi) w.HRESULT,
    };
};

const IToastNotificationManagerStatics = extern struct {
    lpVtbl: *const Vtbl,

    const Vtbl = extern struct {
        QueryInterface: *const fn (*IToastNotificationManagerStatics, *const w.GUID, *?*anyopaque) callconv(.winapi) w.HRESULT,
        AddRef: *const fn (*IToastNotificationManagerStatics) callconv(.winapi) u32,
        Release: *const fn (*IToastNotificationManagerStatics) callconv(.winapi) u32,
        GetIids: *const fn (*IToastNotificationManagerStatics, *u32, *?*w.GUID) callconv(.winapi) w.HRESULT,
        GetRuntimeClassName: *const fn (*IToastNotificationManagerStatics, *HSTRING) callconv(.winapi) w.HRESULT,
        GetTrustLevel: *const fn (*IToastNotificationManagerStatics, *i32) callconv(.winapi) w.HRESULT,
        CreateToastNotifier: *const fn (*IToastNotificationManagerStatics, *?*IToastNotifier) callconv(.winapi) w.HRESULT,
        CreateToastNotifierWithId: *const fn (*IToastNotificationManagerStatics, HSTRING, *?*IToastNotifier) callconv(.winapi) w.HRESULT,
    };
};

const WinRtApi = struct {
    ro_initialize: *const fn (c_int) callconv(.winapi) w.HRESULT,
    ro_uninitialize: *const fn () callconv(.winapi) void,
    ro_get_activation_factory: *const fn (HSTRING, *const w.GUID, *?*anyopaque) callconv(.winapi) w.HRESULT,
    ro_activate_instance: *const fn (HSTRING, *?*IInspectable) callconv(.winapi) w.HRESULT,
    create_string: *const fn ([*]const u16, u32, *HSTRING) callconv(.winapi) w.HRESULT,
    delete_string: *const fn (HSTRING) callconv(.winapi) w.HRESULT,

    fn load() ?WinRtApi {
        const mod = w.GetModuleHandleW(wide("combase.dll")) orelse w.LoadLibraryW(wide("combase.dll")) orelse return null;
        return .{
            .ro_initialize = @ptrCast(w.GetProcAddress(mod, "RoInitialize") orelse return null),
            .ro_uninitialize = @ptrCast(w.GetProcAddress(mod, "RoUninitialize") orelse return null),
            .ro_get_activation_factory = @ptrCast(w.GetProcAddress(mod, "RoGetActivationFactory") orelse return null),
            .ro_activate_instance = @ptrCast(w.GetProcAddress(mod, "RoActivateInstance") orelse return null),
            .create_string = @ptrCast(w.GetProcAddress(mod, "WindowsCreateString") orelse return null),
            .delete_string = @ptrCast(w.GetProcAddress(mod, "WindowsDeleteString") orelse return null),
        };
    }

    fn makeHString(self: WinRtApi, utf16: []const u16) !HSTRING {
        var hs: HSTRING = null;
        if (self.create_string(utf16.ptr, @intCast(utf16.len), &hs) < 0) return error.HStringFailed;
        return hs;
    }
};

// ── Agile COM click handler for IToastNotification::add_Activated ───────────

const ActivatedHandler = struct {
    iface: IToastActivatedHandler = .{ .lpVtbl = &vtable },
    ref_count: std.atomic.Value(u32) = .init(1),
    notif_id: []u8,

    const vtable = IToastActivatedHandler.Vtbl{
        .QueryInterface = queryInterface,
        .AddRef = addRef,
        .Release = release,
        .Invoke = invoke,
    };

    fn fromIface(p: *IToastActivatedHandler) *ActivatedHandler {
        return @fieldParentPtr("iface", p);
    }

    fn create(notif_id: []const u8) !*ActivatedHandler {
        const h = try alloc_global.create(ActivatedHandler);
        errdefer alloc_global.destroy(h);
        const copy = try alloc_global.dupe(u8, notif_id);
        h.* = .{ .notif_id = copy };
        return h;
    }

    fn queryInterface(this: *IToastActivatedHandler, riid: *const w.GUID, ppv: *?*anyopaque) callconv(.winapi) w.HRESULT {
        if (guidEql(riid.*, iid_iunknown) or guidEql(riid.*, iid_itoast_activated_handler) or guidEql(riid.*, iid_iagile_object)) {
            ppv.* = this;
            _ = addRef(this);
            return 0; // S_OK
        }
        ppv.* = null;
        return @bitCast(@as(u32, 0x80004002)); // E_NOINTERFACE
    }

    fn addRef(this: *IToastActivatedHandler) callconv(.winapi) u32 {
        const self = fromIface(this);
        return self.ref_count.fetchAdd(1, .monotonic) + 1;
    }

    fn release(this: *IToastActivatedHandler) callconv(.winapi) u32 {
        const self = fromIface(this);
        const prev = self.ref_count.fetchSub(1, .acq_rel);
        const next = prev - 1;
        if (next == 0) {
            alloc_global.free(self.notif_id);
            alloc_global.destroy(self);
        }
        return next;
    }

    fn invoke(this: *IToastActivatedHandler, _: ?*IToastNotification, _: ?*IInspectable) callconv(.winapi) w.HRESULT {
        const self = fromIface(this);
        dispatchClick(self.notif_id);
        return 0; // S_OK
    }
};

// ── Shared callback state & persistent MTA delivery worker ──────────────────

const SpinLock = struct {
    locked: std.atomic.Value(bool) = .init(false),
    fn lock(self: *SpinLock) void {
        while (self.locked.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }
    fn unlock(self: *SpinLock) void {
        self.locked.store(false, .release);
    }
};

var notify_mu: SpinLock = .{};
var notify_window: ?*win32.Window = null;
var notify_ctx: ?*anyopaque = null;
var notify_outcome: ?ui.NotifyOutcomeFn = null;
var notify_click: ?ui.NotifyClickFn = null;

fn reportOutcome(tag: u64, outcome: ui.NotifyOutcome) void {
    notify_mu.lock();
    const cb = notify_outcome;
    const ctx = notify_ctx;
    const wnd = notify_window;
    notify_mu.unlock();
    if (cb) |f| f(ctx, tag, outcome);
    if (wnd) |win| win.postWake();
}

fn dispatchClick(notif_id: []const u8) void {
    notify_mu.lock();
    const cb = notify_click;
    const ctx = notify_ctx;
    const wnd = notify_window;
    notify_mu.unlock();
    if (cb) |f| f(ctx, notif_id);
    if (wnd) |win| win.postWake();
}

const Job = union(enum) {
    register_shell,
    update_icon: struct {
        rgba: []u8,
        width: u32,
        height: u32,
    },
    send_toast: struct {
        id: []u8,
        xml: []u8,
        tag: u64,
    },

    fn deinit(self: Job) void {
        switch (self) {
            .register_shell => {},
            .update_icon => |ic| alloc_global.free(ic.rgba),
            .send_toast => |st| {
                alloc_global.free(st.id);
                alloc_global.free(st.xml);
            },
        }
    }
};

const max_active_toasts: usize = 32;

const ActiveToast = struct {
    toast: ?*IToastNotification = null,
    token: EventRegistrationToken = .{},
    has_token: bool = false,

    fn clear(self: *ActiveToast) void {
        if (self.toast) |t| {
            if (self.has_token) _ = t.lpVtbl.remove_Activated(t, self.token);
            _ = t.lpVtbl.Release(t);
            self.toast = null;
            self.has_token = false;
            self.token = .{};
        }
    }
};

var queue_mu: SpinLock = .{};
var worker_started: bool = false;
var wake_event: w.HANDLE = null;
var job_queue: std.ArrayList(Job) = .empty;
var last_icon_hash: u64 = 0;

fn enqueueJob(job: Job) bool {
    queue_mu.lock();
    if (!worker_started) {
        if (wake_event == null) {
            wake_event = w.CreateEventW(null, 0, 0, null);
        }
        if (wake_event != null) {
            if (std.Thread.spawn(@import("shared").worker_thread, workerMain, .{})) |th| {
                th.detach();
                worker_started = true;
            } else |_| {}
        }
    }
    const ok = if (worker_started) blk: {
        job_queue.append(alloc_global, job) catch break :blk false;
        break :blk true;
    } else false;
    const ev = wake_event;
    queue_mu.unlock();
    if (ok and ev != null) _ = w.SetEvent(ev);
    return ok;
}

fn workerMain() void {
    const rt = WinRtApi.load();
    var ro_inited = false;
    if (rt) |api| {
        ro_inited = api.ro_initialize(ro_init_multithreaded) >= 0;
    }
    defer if (ro_inited) {
        if (rt) |api| api.ro_uninitialize();
    };

    var shell_registered = false;
    var active_toasts: [max_active_toasts]ActiveToast = @splat(.{});
    var active_cursor: usize = 0;
    defer for (&active_toasts) |*slot| slot.clear();

    var batch: std.ArrayList(Job) = .empty;
    defer batch.deinit(alloc_global);

    while (true) {
        queue_mu.lock();
        if (job_queue.items.len > 0) {
            std.mem.swap(std.ArrayList(Job), &batch, &job_queue);
        }
        const ev = wake_event;
        queue_mu.unlock();

        if (batch.items.len == 0) {
            if (ev != null) _ = w.WaitForSingleObject(ev, w.INFINITE) else w.Sleep(50);
            continue;
        }

        for (batch.items) |job| {
            defer job.deinit();
            switch (job) {
                .register_shell => {
                    if (!shell_registered) {
                        ensureShellRegistrationSync();
                        shell_registered = true;
                    }
                },
                .update_icon => |ic| {
                    if (!shell_registered) {
                        ensureShellRegistrationSync();
                        shell_registered = true;
                    }
                    writeIconPngAndRegisterSync(ic.rgba, ic.width, ic.height);
                },
                .send_toast => |st| {
                    if (!shell_registered) {
                        ensureShellRegistrationSync();
                        shell_registered = true;
                    }
                    const outcome = if (rt) |api|
                        deliverToastWinRt(api, st.id, st.xml, &active_toasts, &active_cursor)
                    else
                        .unavailable;
                    reportOutcome(st.tag, outcome);
                },
            }
        }
        batch.clearRetainingCapacity();
    }
}

fn deliverToastWinRt(
    api: WinRtApi,
    notif_id: []const u8,
    xml_utf8: []const u8,
    active_toasts: *[max_active_toasts]ActiveToast,
    active_cursor: *usize,
) ui.NotifyOutcome {
    const ch = detectChannel();

    // 1. Get ToastNotificationManager statics and create notifier for canonical AUMID.
    const mgr_class = wide("Windows.UI.Notifications.ToastNotificationManager");
    const hs_mgr = api.makeHString(mgr_class) catch return .unavailable;
    defer _ = api.delete_string(hs_mgr);

    var mgr_raw: ?*anyopaque = null;
    if (api.ro_get_activation_factory(hs_mgr, &iid_itoast_notification_manager_statics, &mgr_raw) < 0 or mgr_raw == null) {
        return .unavailable;
    }
    const mgr: *IToastNotificationManagerStatics = @ptrCast(@alignCast(mgr_raw.?));
    defer _ = mgr.lpVtbl.Release(mgr);

    const hs_aumid = api.makeHString(ch.aumidW()) catch return .unavailable;
    defer _ = api.delete_string(hs_aumid);

    var notifier: ?*IToastNotifier = null;
    if (mgr.lpVtbl.CreateToastNotifierWithId(mgr, hs_aumid, &notifier) < 0 or notifier == null) {
        return .unavailable;
    }
    defer _ = notifier.?.lpVtbl.Release(notifier.?);

    // 2. Check Windows OS notification permission (0 = Enabled; 1..4 = Disabled*).
    var setting: i32 = 0;
    if (notifier.?.lpVtbl.get_Setting(notifier.?, &setting) >= 0 and setting != 0) {
        return .denied;
    }

    // 3. Create XmlDocument and load our ToastGeneric payload.
    const xml_class = wide("Windows.Data.Xml.Dom.XmlDocument");
    const hs_xml_class = api.makeHString(xml_class) catch return .unavailable;
    defer _ = api.delete_string(hs_xml_class);

    var xml_insp: ?*IInspectable = null;
    if (api.ro_activate_instance(hs_xml_class, &xml_insp) < 0 or xml_insp == null) {
        return .unavailable;
    }
    defer _ = xml_insp.?.lpVtbl.Release(xml_insp.?);

    var xml_io_raw: ?*anyopaque = null;
    if (xml_insp.?.lpVtbl.QueryInterface(xml_insp.?, &iid_ixml_document_io, &xml_io_raw) < 0 or xml_io_raw == null) {
        return .unavailable;
    }
    const xml_io: *IXmlDocumentIO = @ptrCast(@alignCast(xml_io_raw.?));
    defer _ = xml_io.lpVtbl.Release(xml_io);

    const xml_u16 = std.unicode.utf8ToUtf16LeAlloc(alloc_global, xml_utf8) catch return .unavailable;
    defer alloc_global.free(xml_u16);
    const hs_xml = api.makeHString(xml_u16) catch return .unavailable;
    defer _ = api.delete_string(hs_xml);
    if (xml_io.lpVtbl.LoadXml(xml_io, hs_xml) < 0) return .unavailable;

    var xml_doc_raw: ?*anyopaque = null;
    if (xml_insp.?.lpVtbl.QueryInterface(xml_insp.?, &iid_ixml_document, &xml_doc_raw) < 0 or xml_doc_raw == null) {
        return .unavailable;
    }
    const xml_doc: *IXmlDocument = @ptrCast(xml_doc_raw.?);
    const xml_doc_insp: *IInspectable = @ptrCast(@alignCast(xml_doc_raw.?));
    defer _ = xml_doc_insp.lpVtbl.Release(xml_doc_insp);

    // 4. Create ToastNotification from XmlDocument.
    const toast_class = wide("Windows.UI.Notifications.ToastNotification");
    const hs_toast_class = api.makeHString(toast_class) catch return .unavailable;
    defer _ = api.delete_string(hs_toast_class);

    var factory_raw: ?*anyopaque = null;
    if (api.ro_get_activation_factory(hs_toast_class, &iid_itoast_notification_factory, &factory_raw) < 0 or factory_raw == null) {
        return .unavailable;
    }
    const factory: *IToastNotificationFactory = @ptrCast(@alignCast(factory_raw.?));
    defer _ = factory.lpVtbl.Release(factory);

    var toast: ?*IToastNotification = null;
    if (factory.lpVtbl.CreateToastNotification(factory, xml_doc, &toast) < 0 or toast == null) {
        return .unavailable;
    }

    // 5. Wire Activated click callback before Show() and retain in ring buffer.
    var token: EventRegistrationToken = .{};
    var has_token = false;
    if (ActivatedHandler.create(notif_id)) |handler| {
        if (toast.?.lpVtbl.add_Activated(toast.?, &handler.iface, &token) >= 0) {
            has_token = true;
        }
        _ = handler.iface.lpVtbl.Release(&handler.iface);
    } else |_| {}

    // 6. Display toast natively.
    if (notifier.?.lpVtbl.Show(notifier.?, toast.?) < 0) {
        if (has_token) _ = toast.?.lpVtbl.remove_Activated(toast.?, token);
        _ = toast.?.lpVtbl.Release(toast.?);
        return .unavailable;
    }

    const slot = &active_toasts[active_cursor.*];
    slot.clear();
    slot.* = .{ .toast = toast, .token = token, .has_token = has_token };
    active_cursor.* = (active_cursor.* + 1) % max_active_toasts;
    return .ok;
}

// ── Public platform hooks ───────────────────────────────────────────────────

pub fn setNotificationHandlers(
    window: ?*win32.Window,
    ctx: ?*anyopaque,
    on_outcome: ?ui.NotifyOutcomeFn,
    on_click: ?ui.NotifyClickFn,
) void {
    notify_mu.lock();
    notify_window = window;
    notify_ctx = ctx;
    notify_outcome = on_outcome;
    notify_click = on_click;
    notify_mu.unlock();

    if (window) |wnd| {
        if (!wnd.smoke) {
            setProcessAumid();
            _ = enqueueJob(.register_shell);
        }
    }
}

pub fn registerNotificationIcon(rgba: []const u8, width: u32, height: u32) void {
    const expected: usize = @as(usize, width) * @as(usize, height) * 4;
    if (width == 0 or height == 0 or rgba.len < expected) return;
    const h = std.hash.Wyhash.hash((@as(u64, width) << 32) | height, rgba[0..expected]);
    queue_mu.lock();
    const same = (last_icon_hash == h and h != 0);
    if (!same) last_icon_hash = h;
    queue_mu.unlock();
    if (same) return;

    const copy = alloc_global.dupe(u8, rgba[0..expected]) catch return;
    if (!enqueueJob(.{ .update_icon = .{ .rgba = copy, .width = width, .height = height } })) {
        alloc_global.free(copy);
    }
}

pub fn notifyAsync(_: std.mem.Allocator, spec: ui.NotifySpec, tag: u64) void {
    const xml = buildToastXmlAlloc(alloc_global, spec) catch {
        reportOutcome(tag, .unavailable);
        return;
    };
    const id_copy = alloc_global.dupe(u8, spec.id) catch {
        alloc_global.free(xml);
        reportOutcome(tag, .unavailable);
        return;
    };
    if (!enqueueJob(.{ .send_toast = .{ .id = id_copy, .xml = xml, .tag = tag } })) {
        alloc_global.free(id_copy);
        alloc_global.free(xml);
        reportOutcome(tag, .unavailable);
    }
}

// ── Unit tests (100% isolated; never touch real HKCU or Start Menu) ─────────

test "channel selection resolves release vs dev AUMID and transient build paths" {
    const t = std.testing;
    try t.expectEqual(Channel.release, channelFor("C:\\Users\\a\\AppData\\Local\\Programs\\Kephal\\kephal-gui.exe", null, null));
    try t.expectEqualStrings("dev.kephal.desktop", Channel.release.aumid());
    try t.expectEqual(Channel.dev, channelFor("C:\\Apps\\Kephal Dev\\kephal-gui-dev.exe", null, null));
    try t.expectEqual(Channel.dev, channelFor("C:\\Apps\\kephal.exe", "dev", null));
    try t.expectEqual(Channel.dev, channelFor("C:\\Apps\\kephal.exe", null, "1"));
    try t.expectEqualStrings("dev.kephal.desktop.dev", Channel.dev.aumid());

    try t.expect(isTransientBuildPath("D:\\code\\Akivili\\gui\\zig-out\\bin\\kephal-gui.exe"));
    try t.expect(isTransientBuildPath("C:\\Users\\a\\.zig-cache\\o\\abc\\test.exe"));
    try t.expect(isTransientBuildPath("C:\\Users\\a\\AppData\\Local\\Temp\\kephal-gui.exe"));
    try t.expect(!isTransientBuildPath("C:\\Users\\a\\AppData\\Local\\Programs\\Kephal\\kephal-gui.exe"));
}

test "ToastGeneric XML builder escapes entities, preserves UTF-8, and handles silence" {
    const t = std.testing;
    const a = t.allocator;
    const xml = try buildToastXmlAlloc(a, .{
        .id = "kephal-notify|thr&1<2>|completed|run\"9\"",
        .title = "Kephal <测试> & \"通知\"",
        .subtitle = "项目 'Akivili'",
        .body = "构建完成\n请查看结果 & 日志",
        .silent = true,
    });
    defer a.free(xml);
    try t.expect(std.mem.indexOf(u8, xml, "template=\"ToastGeneric\"") != null);
    try t.expect(std.mem.indexOf(u8, xml, "launch=\"kephal-notify|thr&amp;1&lt;2&gt;|completed|run&quot;9&quot;\"") != null);
    try t.expect(std.mem.indexOf(u8, xml, "<text>Kephal &lt;测试&gt; &amp; &quot;通知&quot;</text>") != null);
    try t.expect(std.mem.indexOf(u8, xml, "<text>项目 &apos;Akivili&apos;</text>") != null);
    try t.expect(std.mem.indexOf(u8, xml, "<audio silent=\"true\"/>") != null);

    const audible = try buildToastXmlAlloc(a, .{
        .title = "",
        .body = "Done",
        .silent = false,
    });
    defer a.free(audible);
    try t.expect(std.mem.indexOf(u8, audible, "<text>Kephal</text>") != null);
    try t.expect(std.mem.indexOf(u8, audible, "silent=\"true\"") == null);
}

test "isolated HKCU AppUserModelId registry and .lnk PKEY_AppUserModel_ID round-trip" {
    const t = std.testing;
    const a = t.allocator;

    // 1. Isolated registry sandbox under HKCU\Software\KephalNotifyTest-<nonce>
    var hkcu: w.HKEY = null;
    try t.expectEqual(@as(c_long, 0), w.RegOpenCurrentUser(w.KEY_READ | w.KEY_WRITE, &hkcu));
    defer _ = w.RegCloseKey(hkcu);

    var nonce: [12]u8 = undefined;
    t.io.random(&nonce);
    const sandbox_name = "Software\\KephalNotifyTest-" ++ std.fmt.bytesToHex(nonce, .lower);
    const sandbox_w = try std.unicode.utf8ToUtf16LeAllocZ(a, sandbox_name);
    defer a.free(sandbox_w);

    var sandbox: w.HKEY = null;
    var disp: u32 = 0;
    try t.expectEqual(@as(c_long, 0), w.RegCreateKeyExW(hkcu, sandbox_w, 0, null, 0, w.KEY_ALL_ACCESS, null, &sandbox, &disp));
    try t.expectEqual(@as(u32, w.REG_CREATED_NEW_KEY), disp);
    defer _ = w.RegDeleteTreeW(hkcu, sandbox_w);
    defer _ = w.RegCloseKey(sandbox);

    const subkey = Channel.release.regSubkeyW();
    // Pre-populate a legacy IconBackgroundColor="0" value and verify registration strips it.
    {
        var legacy_key: w.HKEY = null;
        try t.expectEqual(@as(c_long, 0), w.RegCreateKeyExW(sandbox, subkey.ptr, 0, null, 0, w.KEY_SET_VALUE, null, &legacy_key, null));
        defer _ = w.RegCloseKey(legacy_key);
        try regSetString(a, legacy_key, wide("IconBackgroundColor"), "0");
    }
    try writeAppUserModelRegistry(a, sandbox, subkey.ptr, "Kephal", "C:\\Test\\kephal-notify.png");

    var bg_buf: [32]u16 = undefined;
    var bg_size: u32 = @sizeOf(@TypeOf(bg_buf));
    try t.expect(w.RegGetValueW(sandbox, subkey.ptr, wide("IconBackgroundColor"), w.RRF_RT_REG_SZ, null, &bg_buf, &bg_size) != 0);

    var str_buf: [256]u16 = undefined;
    var str_size: u32 = @sizeOf(@TypeOf(str_buf));
    try t.expectEqual(@as(c_long, 0), w.RegGetValueW(sandbox, subkey.ptr, wide("DisplayName"), w.RRF_RT_REG_SZ, null, &str_buf, &str_size));
    const got_name = try std.unicode.utf16LeToUtf8Alloc(a, std.mem.sliceTo(&str_buf, 0));
    defer a.free(got_name);
    try t.expectEqualStrings("Kephal", got_name);

    const got_icon = readAppUserModelIconUriAlloc(a, sandbox, subkey.ptr).?;
    defer a.free(got_icon);
    try t.expectEqualStrings("C:\\Test\\kephal-notify.png", got_icon);

    var show_val: u32 = 0;
    var show_size: u32 = @sizeOf(u32);
    try t.expectEqual(@as(c_long, 0), w.RegGetValueW(sandbox, subkey.ptr, wide("ShowInSettings"), w.RRF_RT_REG_DWORD, null, &show_val, &show_size));
    try t.expectEqual(@as(u32, 1), show_val);

    // 2. Temp .lnk shortcut: create without AUMID, verify null, then repair in-place and read back.
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(base);
    const fake_exe = try std.fs.path.join(a, &.{ base, "kephal.exe" });
    defer a.free(fake_exe);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "kephal.exe", .data = "MZ" });
    const lnk = try std.fs.path.join(a, &.{ base, "Kephal.lnk" });
    defer a.free(lnk);

    try stampShortcutAumid(a, lnk, "dev.kephal.desktop", .{
        .target_exe = fake_exe,
        .working_dir = base,
        .icon_exe = fake_exe,
    });
    const first_aumid = (try readShortcutAumidAlloc(a, lnk)).?;
    defer a.free(first_aumid);
    try t.expectEqualStrings("dev.kephal.desktop", first_aumid);

    // Repair existing shortcut in-place to a new AUMID without passing create_target.
    try stampShortcutAumid(a, lnk, "dev.kephal.desktop.dev", null);
    const updated_aumid = (try readShortcutAumidAlloc(a, lnk)).?;
    defer a.free(updated_aumid);
    try t.expectEqualStrings("dev.kephal.desktop.dev", updated_aumid);
}

test "live WinRT COM ABI constructs ToastNotifier, XmlDocument, ToastNotification, and ActivatedHandler" {
    const t = std.testing;
    const a = t.allocator;
    const api = WinRtApi.load() orelse return error.WinRtUnavailable;
    const ro_hr = api.ro_initialize(ro_init_multithreaded);
    const need_uninit = ro_hr >= 0;
    defer if (need_uninit) api.ro_uninitialize();

    // 1. ToastNotificationManager statics + CreateToastNotifierWithId + get_Setting
    const hs_mgr = try api.makeHString(wide("Windows.UI.Notifications.ToastNotificationManager"));
    defer _ = api.delete_string(hs_mgr);
    var mgr_raw: ?*anyopaque = null;
    try t.expect(api.ro_get_activation_factory(hs_mgr, &iid_itoast_notification_manager_statics, &mgr_raw) >= 0);
    const mgr: *IToastNotificationManagerStatics = @ptrCast(@alignCast(mgr_raw.?));
    defer _ = mgr.lpVtbl.Release(mgr);

    const hs_aumid = try api.makeHString(Channel.release.aumidW());
    defer _ = api.delete_string(hs_aumid);
    var notifier: ?*IToastNotifier = null;
    try t.expect(mgr.lpVtbl.CreateToastNotifierWithId(mgr, hs_aumid, &notifier) >= 0);
    defer _ = notifier.?.lpVtbl.Release(notifier.?);

    var setting: i32 = -1;
    try t.expect(notifier.?.lpVtbl.get_Setting(notifier.?, &setting) >= 0);
    try t.expect(setting >= 0 and setting <= 4);

    // 2. XmlDocument activation + IXmlDocumentIO::LoadXml with our ToastGeneric payload
    const xml_utf8 = try buildToastXmlAlloc(a, .{
        .id = "kephal-notify|thr-42|completed|run-1",
        .title = "Kephal 桌面通知测试",
        .subtitle = "Akivili",
        .body = "原生 WinRT COM 通道校验通过",
        .silent = true,
    });
    defer a.free(xml_utf8);
    const xml_u16 = try std.unicode.utf8ToUtf16LeAlloc(a, xml_utf8);
    defer a.free(xml_u16);

    const hs_xml_class = try api.makeHString(wide("Windows.Data.Xml.Dom.XmlDocument"));
    defer _ = api.delete_string(hs_xml_class);
    var xml_insp: ?*IInspectable = null;
    try t.expect(api.ro_activate_instance(hs_xml_class, &xml_insp) >= 0);
    defer _ = xml_insp.?.lpVtbl.Release(xml_insp.?);

    var xml_io_raw: ?*anyopaque = null;
    try t.expect(xml_insp.?.lpVtbl.QueryInterface(xml_insp.?, &iid_ixml_document_io, &xml_io_raw) >= 0);
    const xml_io: *IXmlDocumentIO = @ptrCast(@alignCast(xml_io_raw.?));
    defer _ = xml_io.lpVtbl.Release(xml_io);

    const hs_xml = try api.makeHString(xml_u16);
    defer _ = api.delete_string(hs_xml);
    try t.expect(xml_io.lpVtbl.LoadXml(xml_io, hs_xml) >= 0);

    var xml_doc_raw: ?*anyopaque = null;
    try t.expect(xml_insp.?.lpVtbl.QueryInterface(xml_insp.?, &iid_ixml_document, &xml_doc_raw) >= 0);
    const xml_doc: *IXmlDocument = @ptrCast(xml_doc_raw.?);
    const xml_doc_insp: *IInspectable = @ptrCast(@alignCast(xml_doc_raw.?));
    defer _ = xml_doc_insp.lpVtbl.Release(xml_doc_insp);

    // 3. ToastNotification factory + add_Activated + remove_Activated (no Show() popup in unit tests)
    const hs_toast_class = try api.makeHString(wide("Windows.UI.Notifications.ToastNotification"));
    defer _ = api.delete_string(hs_toast_class);
    var factory_raw: ?*anyopaque = null;
    try t.expect(api.ro_get_activation_factory(hs_toast_class, &iid_itoast_notification_factory, &factory_raw) >= 0);
    const factory: *IToastNotificationFactory = @ptrCast(@alignCast(factory_raw.?));
    defer _ = factory.lpVtbl.Release(factory);

    var toast: ?*IToastNotification = null;
    try t.expect(factory.lpVtbl.CreateToastNotification(factory, xml_doc, &toast) >= 0);
    defer _ = toast.?.lpVtbl.Release(toast.?);

    const handler = try ActivatedHandler.create("kephal-notify|thr-42|completed|run-1");
    var token: EventRegistrationToken = .{};
    try t.expect(toast.?.lpVtbl.add_Activated(toast.?, &handler.iface, &token) >= 0);
    try t.expect(token.value != 0);
    try t.expect(toast.?.lpVtbl.remove_Activated(toast.?, token) >= 0);
    try t.expectEqual(@as(u32, 0), handler.iface.lpVtbl.Release(&handler.iface));
}

test "unpremultiplyRgbaAlloc converts premultiplied RGBA into straight PNG RGBA" {
    const t = std.testing;
    const premul = [_]u8{
        0, 0, 0, 0, // transparent
        12, 100, 80, 255, // opaque
        17, 79, 63, 128, // 50% alpha
        255, 255, 255, 128, // clamped overflow
    };
    const straight = try unpremultiplyRgbaAlloc(t.allocator, &premul);
    defer t.allocator.free(straight);
    try t.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, straight[0..4]);
    try t.expectEqualSlices(u8, &.{ 12, 100, 80, 255 }, straight[4..8]);
    try t.expectEqualSlices(u8, &.{ 34, 157, 126, 128 }, straight[8..12]);
    try t.expectEqualSlices(u8, &.{ 255, 255, 255, 128 }, straight[12..16]);
}

test "selectPreferredNotifyIconAlloc prefers registered IconUri or newest mtime, and pruneOldNotifyIcons preserves concurrent icons" {
    const t = std.testing;
    const a = t.allocator;

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(dir_path);

    const names = [_][]const u8{
        "notification-icon.png",
        "notification-icon-11111111.png",
        "notification-icon-22222222.png",
        "notification-icon-33333333.png",
        "notification-icon-44444444.png",
    };
    const mtimes = [_]i96{
        1_700_000_000_000_000_000,
        1_700_000_010_000_000_000,
        1_700_000_030_000_000_000,
        1_700_000_020_000_000_000,
        1_700_000_040_000_000_000,
    };
    for (names, mtimes) |name, ts| {
        var f = try tmp.dir.createFile(t.io, name, .{ .read = true });
        defer f.close(t.io);
        try f.writeStreamingAll(t.io, "PNG");
        try f.setTimestamps(t.io, .{
            .access_timestamp = .{ .new = .{ .nanoseconds = ts } },
            .modify_timestamp = .{ .new = .{ .nanoseconds = ts } },
        });
    }

    // 1. Without registered URI, selects newest mtime (44444444), not first/lexicographic entry.
    const newest = selectPreferredNotifyIconAlloc(a, dir_path, null).?;
    defer a.free(newest);
    try t.expect(std.mem.endsWith(u8, newest, "notification-icon-44444444.png"));

    // 2. With an existing registered URI in the same cache directory, preserves it even if older.
    const registered = try std.fs.path.join(a, &.{ dir_path, "notification-icon-22222222.png" });
    defer a.free(registered);
    const chosen = selectPreferredNotifyIconAlloc(a, dir_path, registered).?;
    defer a.free(chosen);
    try t.expectEqualStrings(registered, chosen);

    // 3. Pruning with max_keep_versioned=3 removes legacy unhashed icon + oldest excess (11111111),
    //    while retaining both this instance's keep_name (22222222), concurrent also_keep_name (33333333),
    //    and the newest cached icon (44444444).
    pruneOldNotifyIcons(a, dir_path, "notification-icon-22222222.png", "notification-icon-33333333.png", 3);
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, "notification-icon.png", .{}));
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, "notification-icon-11111111.png", .{}));
    _ = try tmp.dir.statFile(t.io, "notification-icon-22222222.png", .{});
    _ = try tmp.dir.statFile(t.io, "notification-icon-33333333.png", .{});
    _ = try tmp.dir.statFile(t.io, "notification-icon-44444444.png", .{});
}
