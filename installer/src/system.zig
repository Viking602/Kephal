//! Per-user Windows shell integration. All paths are UTF-8 and use the setup arena.
const std = @import("std");
const w = @import("win32");
const options = @import("options");
const Allocator = std.mem.Allocator;
const wide = std.unicode.utf8ToUtf16LeStringLiteral;
pub const toWide = std.unicode.utf8ToUtf16LeAllocZ;
pub const app = if (options.dev) "Kephal Dev" else "Kephal";
pub const launcher = if (options.dev) "kephal-dev.exe" else "kephal.exe";
pub const gui = if (options.dev) "kephal-gui-dev.exe" else "kephal-gui.exe";
const key_path = wide("Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\" ++ if (options.dev) "KephalDev" else "Kephal");

pub fn fullPath(a: Allocator, path: []const u8) ![]const u8 {
    var buf: [32768]u16 = undefined;
    const len = w.GetFullPathNameW(try toWide(a, path), buf.len, &buf, null);
    if (len == 0 or len >= buf.len) return error.InvalidDirectory;
    const normalized = std.mem.trimEnd(u16, buf[0..len], &.{ '\\', '/' });
    if (normalized.len <= 2) return error.InvalidDirectory;
    return std.unicode.utf16LeToUtf8Alloc(a, normalized);
}

pub fn samePath(a: Allocator, left: []const u8, right: []const u8) !bool {
    return w.CompareStringOrdinal(try toWide(a, left), -1, try toWide(a, right), -1, 1) == w.CSTR_EQUAL;
}

pub fn knownFolder(a: Allocator, id: c_int) ![]const u8 {
    var buf: [w.MAX_PATH]u16 = undefined;
    if (w.SHGetFolderPathW(null, id, null, 0, &buf) != 0) return error.FolderUnavailable;
    return std.unicode.utf16LeToUtf8Alloc(a, std.mem.sliceTo(&buf, 0));
}

pub fn attributes(a: Allocator, path: []const u8) !?u32 {
    const flags = w.GetFileAttributesW(try toWide(a, path));
    if (flags != w.INVALID_FILE_ATTRIBUTES) return flags;
    return switch (w.GetLastError()) {
        w.ERROR_FILE_NOT_FOUND, w.ERROR_PATH_NOT_FOUND => null,
        else => error.AccessDenied,
    };
}

pub fn installed(a: Allocator, dir: []const u8) !bool {
    const flags = try attributes(a, try std.fs.path.join(a, &.{ dir, launcher })) orelse return false;
    return flags & (w.FILE_ATTRIBUTE_DIRECTORY | w.FILE_ATTRIBUTE_REPARSE_POINT) == 0;
}

fn setValue(key: w.HKEY, comptime name: []const u8, kind: u32, bytes: []const u8) !void {
    if (w.RegSetValueExW(key, wide(name), 0, kind, bytes.ptr, @intCast(bytes.len)) != 0) return error.RegistryWriteFailed;
}
fn setString(a: Allocator, key: w.HKEY, comptime name: []const u8, value: []const u8) !void {
    const str = try toWide(a, value);
    try setValue(key, name, w.REG_SZ, std.mem.sliceAsBytes(str[0 .. str.len + 1]));
}

pub const Shell = struct {
    root: w.HKEY,
    desktop: []const u8,
    programs: []const u8,

    pub fn location(s: Shell, a: Allocator) !?[]const u8 {
        var buf: [32768]u16 = undefined;
        var size: u32 = @sizeOf(@TypeOf(buf));
        if (w.RegGetValueW(s.root, key_path, wide("InstallLocation"), w.RRF_RT_REG_SZ, null, &buf, &size) != 0 or size <= 2) return null;
        const dir = try std.unicode.utf16LeToUtf8Alloc(a, std.mem.sliceTo(&buf, 0));
        if (!std.fs.path.isAbsolute(dir)) return null;
        return try fullPath(a, dir);
    }

    pub fn register(s: Shell, a: Allocator, dir: []const u8, bytes: u64) !void {
        const exe = try std.fs.path.join(a, &.{ dir, launcher });
        const uninstaller = try std.fs.path.join(a, &.{ dir, "uninstall.exe" });
        var key: w.HKEY = null;
        if (w.RegCreateKeyExW(s.root, key_path, 0, null, 0, w.KEY_SET_VALUE, null, &key, null) != 0) return error.RegistryWriteFailed;
        defer _ = w.RegCloseKey(key);
        try setString(a, key, "DisplayName", app);
        try setString(a, key, "Publisher", "Kephal");
        try setValue(key, "NoModify", w.REG_DWORD, std.mem.asBytes(&@as(u32, 1)));
        try setValue(key, "NoRepair", w.REG_DWORD, std.mem.asBytes(&@as(u32, 1)));
        try setValue(key, "EstimatedSize", w.REG_DWORD, std.mem.asBytes(&@as(u32, @intCast(bytes / 1024))));
        try setString(a, key, "DisplayIcon", try std.fmt.allocPrint(a, "{s},0", .{exe}));
        try setString(a, key, "UninstallString", try std.fmt.allocPrint(a, "\"{s}\" --uninstall", .{uninstaller}));
        try setString(a, key, "QuietUninstallString", try std.fmt.allocPrint(a, "\"{s}\" --uninstall --silent", .{uninstaller}));
        try setString(a, key, "DisplayVersion", options.version);
        try setString(a, key, "InstallLocation", dir);
    }

    pub fn unregister(s: Shell, a: Allocator, dir: []const u8) !void {
        const current = try s.location(a) orelse return;
        if (!try samePath(a, dir, current)) return;
        try s.shortcuts(a, dir, true);
        if (w.RegDeleteKeyW(s.root, key_path) != 0) return error.RegistryWriteFailed;
    }

    pub fn shortcuts(s: Shell, a: Allocator, dir: []const u8, remove: bool) !void {
        const target = try std.fs.path.join(a, &.{ dir, launcher });
        for ([_][]const u8{ s.programs, s.desktop }) |folder| {
            if (folder.len == 0) continue;
            const name = try std.fs.path.join(a, &.{ folder, app ++ ".lnk" });
            if (remove and try attributes(a, name) == null) continue;
            var link: *w.IShellLinkW = undefined;
            if (w.CoCreateInstance(&w.CLSID_ShellLink, null, w.CLSCTX_INPROC_SERVER, &w.IID_IShellLinkW, @ptrCast(&link)) < 0) return error.ShortcutFailed;
            const v = link.lpVtbl.*;
            defer _ = v.Release.?(link);
            var file: *w.IPersistFile = undefined;
            if (v.QueryInterface.?(link, &w.IID_IPersistFile, @ptrCast(&file)) < 0) return error.ShortcutFailed;
            defer _ = file.lpVtbl.*.Release.?(file);
            const path = try toWide(a, name);
            if (remove) {
                if (file.lpVtbl.*.Load.?(file, path, w.STGM_READ) < 0) continue;
                var buf: [w.MAX_PATH]u16 = @splat(0);
                if (v.GetPath.?(link, &buf, buf.len, null, 0) < 0) continue;
                if (w.CompareStringOrdinal(&buf, -1, try toWide(a, target), -1, 1) == w.CSTR_EQUAL) _ = w.DeleteFileW(path);
            } else {
                const dest = try toWide(a, target);
                if (v.SetPath.?(link, dest) < 0 or v.SetWorkingDirectory.?(link, try toWide(a, dir)) < 0 or
                    v.SetIconLocation.?(link, dest, 0) < 0 or file.lpVtbl.*.Save.?(file, path, 1) < 0) return error.ShortcutFailed;
            }
        }
    }
};

fn closeWindow(hwnd: w.HWND, pid: w.LPARAM) callconv(.c) w.WINBOOL {
    var owner: u32 = 0;
    _ = w.GetWindowThreadProcessId(hwnd, &owner);
    if (owner == pid and w.IsWindowVisible(hwnd) != 0) _ = w.PostMessageW(hwnd, w.WM_CLOSE, 0, 0);
    return 1;
}

// The progress dialog owns the prompts. Uninstall has no progress window
// and already runs on the UI thread.
pub const confirm_close_msg = w.WM_APP + 1;

pub fn confirmClose(hwnd: w.HWND, force: bool) bool {
    const text = if (force)
        wide("仍有后台进程在使用安装文件。强制结束可能中断任务。\n\n是否结束所选目录中剩余的进程并继续？")
    else
        wide("所选目录中的 " ++ app ++ " 正在运行。请先保存工作。\n\n是否关闭该版本并继续？");
    const icon: c_int = if (force) w.MB_ICONWARNING else w.MB_ICONQUESTION;
    return w.MessageBoxW(hwnd, text, wide(app), @intCast(w.MB_YESNO | icon | w.MB_DEFBUTTON2)) == w.IDYES;
}

fn askClose(hwnd: w.HWND, force: bool) bool {
    if (hwnd == null) return confirmClose(null, force);
    return w.SendMessageW(hwnd, confirm_close_msg, @intFromBool(force), 0) == 1;
}

fn waitForExit(handles: []const w.HANDLE, timeout_ms: u32) !bool {
    const until = w.GetTickCount64() + timeout_ms;
    for (handles) |h| {
        switch (w.WaitForSingleObject(h, @intCast(until -| w.GetTickCount64()))) {
            w.WAIT_OBJECT_0 => continue,
            w.WAIT_TIMEOUT => return false,
            else => return error.ProcessCheckFailed,
        }
    }
    return true;
}

// Scope process handling to this install. Other portable installations and Dev may be live.
pub fn closeApps(a: Allocator, dir: []const u8, hwnd: w.HWND, silent: bool) !void {
    const names = [_][]const u8{ launcher, gui, "Kephal Browser Engine\\kephal-browser-engine.exe", "Kephal Browser Engine\\kephal-browser-engine-helper.exe" };
    const snap = w.CreateToolhelp32Snapshot(w.TH32CS_SNAPPROCESS, 0);
    if (snap == w.INVALID_HANDLE_VALUE) return error.ProcessCheckFailed;
    defer _ = w.CloseHandle(snap);
    var handles: std.ArrayList(w.HANDLE) = .empty;
    defer for (handles.items) |h| {
        _ = w.CloseHandle(h);
    };
    var entry = w.PROCESSENTRY32W{ .dwSize = @sizeOf(w.PROCESSENTRY32W) };
    var ok = w.Process32FirstW(snap, &entry);
    while (ok != 0) : (ok = w.Process32NextW(snap, &entry)) {
        for (names) |relative| {
            if (w.CompareStringOrdinal(&entry.szExeFile, -1, try toWide(a, std.fs.path.basename(relative)), -1, 1) != w.CSTR_EQUAL) continue;
            const process = w.OpenProcess(w.PROCESS_QUERY_LIMITED_INFORMATION | w.SYNCHRONIZE, 0, entry.th32ProcessID) orelse continue;
            var path: [32768]u16 = undefined;
            var len: u32 = path.len;
            const expected = try toWide(a, try std.fs.path.join(a, &.{ dir, relative }));
            if (w.QueryFullProcessImageNameW(process, 0, &path, &len) != 0 and w.CompareStringOrdinal(&path, @intCast(len), expected, -1, 1) == w.CSTR_EQUAL) {
                try handles.append(a, process);
            } else _ = w.CloseHandle(process);
            break;
        }
    }
    if (handles.items.len == 0) return;
    if (silent) return error.ApplicationRunning;
    if (!askClose(hwnd, false)) return error.Cancelled;
    for (handles.items) |h| _ = w.EnumWindows(closeWindow, w.GetProcessId(h));
    if (try waitForExit(handles.items, 3500)) return;
    if (!askClose(hwnd, true)) return error.Cancelled;
    // Signal every remaining process first, then share one deadline across
    // the group, including any browser helpers.
    for (handles.items) |h| {
        if (w.WaitForSingleObject(h, 0) == w.WAIT_OBJECT_0) continue;
        const terminate = w.OpenProcess(w.PROCESS_TERMINATE, 0, w.GetProcessId(h)) orelse {
            if (w.WaitForSingleObject(h, 0) == w.WAIT_OBJECT_0) continue;
            return error.ApplicationRunning;
        };
        defer _ = w.CloseHandle(terminate);
        if (w.TerminateProcess(terminate, 0) == 0 and w.WaitForSingleObject(h, 0) != w.WAIT_OBJECT_0) return error.ApplicationRunning;
    }
    if (!try waitForExit(handles.items, 2000)) return error.ApplicationRunning;
}
