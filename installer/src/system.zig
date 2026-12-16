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
pub const aumid = if (options.dev) "dev.kephal.desktop.dev" else "dev.kephal.desktop";
const key_path = wide("Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\" ++ if (options.dev) "KephalDev" else "Kephal");
pub const aumid_key_path = wide("Software\\Classes\\AppUserModelId\\" ++ aumid);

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

        var aumid_key: w.HKEY = null;
        if (w.RegCreateKeyExW(s.root, aumid_key_path, 0, null, 0, w.KEY_SET_VALUE, null, &aumid_key, null) != 0) return error.RegistryWriteFailed;
        defer _ = w.RegCloseKey(aumid_key);
        try setString(a, aumid_key, "DisplayName", app);
        _ = w.RegDeleteValueW(aumid_key, wide("IconBackgroundColor"));
        try setValue(aumid_key, "ShowInSettings", w.REG_DWORD, std.mem.asBytes(&@as(u32, 1)));
        const notify_png = try std.fs.path.join(a, &.{ dir, "kephal-notify.png" });
        const icon_uri = if (try attributes(a, notify_png) != null)
            notify_png
        else
            try std.fmt.allocPrint(a, "{s},0", .{exe});
        try setString(a, aumid_key, "IconUri", icon_uri);
    }

    pub fn unregister(s: Shell, a: Allocator, dir: []const u8) !void {
        const current = try s.location(a) orelse return;
        if (!try samePath(a, dir, current)) return;
        try s.shortcuts(a, dir, true);
        const del_aumid = w.RegDeleteKeyW(s.root, aumid_key_path);
        if (del_aumid != 0 and del_aumid != w.ERROR_FILE_NOT_FOUND and del_aumid != w.ERROR_PATH_NOT_FOUND) {
            return error.RegistryWriteFailed;
        }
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
                    v.SetIconLocation.?(link, dest, 0) < 0) return error.ShortcutFailed;
                var store_raw: ?*anyopaque = null;
                if (v.QueryInterface.?(link, &iid_iproperty_store, &store_raw) < 0 or store_raw == null) return error.ShortcutFailed;
                const store: *IPropertyStore = @ptrCast(@alignCast(store_raw.?));
                defer _ = store.lpVtbl.Release(store);
                const aumid_w = try toWide(a, aumid);
                var pv = PROPVARIANT{ .vt = vt_lpwstr, .val = .{ .pwszVal = aumid_w.ptr } };
                if (store.lpVtbl.SetValue(store, &pkey_app_user_model_id, &pv) < 0 or
                    store.lpVtbl.Commit(store) < 0 or
                    file.lpVtbl.*.Save.?(file, path, 1) < 0) return error.ShortcutFailed;
            }
        }
    }
};

pub fn readShortcutAumidAlloc(a: Allocator, lnk_path: []const u8) !?[]u8 {
    var link: *w.IShellLinkW = undefined;
    if (w.CoCreateInstance(&w.CLSID_ShellLink, null, w.CLSCTX_INPROC_SERVER, &w.IID_IShellLinkW, @ptrCast(&link)) < 0) return error.ShortcutFailed;
    const v = link.lpVtbl.*;
    defer _ = v.Release.?(link);
    var file: *w.IPersistFile = undefined;
    if (v.QueryInterface.?(link, &w.IID_IPersistFile, @ptrCast(&file)) < 0) return error.ShortcutFailed;
    defer _ = file.lpVtbl.*.Release.?(file);
    if (file.lpVtbl.*.Load.?(file, try toWide(a, lnk_path), w.STGM_READ) < 0) return error.ShortcutFailed;
    var store_raw: ?*anyopaque = null;
    if (v.QueryInterface.?(link, &iid_iproperty_store, &store_raw) < 0 or store_raw == null) return error.ShortcutFailed;
    const store: *IPropertyStore = @ptrCast(@alignCast(store_raw.?));
    defer _ = store.lpVtbl.Release(store);
    var pv: PROPVARIANT = .{};
    defer _ = PropVariantClear(&pv);
    if (store.lpVtbl.GetValue(store, &pkey_app_user_model_id, &pv) < 0) return null;
    if (pv.vt != vt_lpwstr or pv.val.pwszVal == null) return null;
    return try std.unicode.utf16LeToUtf8Alloc(a, std.mem.sliceTo(pv.val.pwszVal.?, 0));
}

fn closeWindow(hwnd: w.HWND, pid: w.LPARAM) callconv(.c) w.WINBOOL {
    var owner: u32 = 0;
    _ = w.GetWindowThreadProcessId(hwnd, &owner);
    if (owner != pid) return 1;
    if (w.IsWindowVisible(hwnd) == 0) {
        var name: [128]u16 = undefined;
        const n = w.GetClassNameW(hwnd, &name, name.len);
        if (n <= 0 or !std.mem.eql(u16, name[0..@intCast(n)], wide("KephalNativeZigWindow"))) return 1;
    }
    _ = w.PostMessageW(hwnd, w.WM_CLOSE, 0, 0);
    return 1;
}

test "close request reaches the hidden Kephal window but leaves unrelated hidden windows alone" {
    const t = std.testing;
    const instance = w.GetModuleHandleW(null);
    const class = wide("KephalNativeZigWindow");
    const native = w.WNDCLASSW{ .lpfnWndProc = w.DefWindowProcW, .hInstance = instance, .lpszClassName = class };
    try t.expect(w.RegisterClassW(&native) != 0);
    defer _ = w.UnregisterClassW(class, instance);
    const main = w.CreateWindowExW(0, class, null, 0, 0, 0, 10, 10, null, null, instance, null) orelse return error.TestWindowFailed;
    defer _ = w.DestroyWindow(main);
    const other = w.CreateWindowExW(0, wide("STATIC"), null, 0, 0, 0, 10, 10, null, null, instance, null) orelse return error.TestWindowFailed;
    defer _ = w.DestroyWindow(other);
    _ = closeWindow(main, w.GetCurrentProcessId());
    _ = closeWindow(other, w.GetCurrentProcessId());
    var msg: w.MSG = undefined;
    try t.expect(w.PeekMessageW(&msg, main, w.WM_CLOSE, w.WM_CLOSE, w.PM_REMOVE) != 0);
    try t.expect(w.PeekMessageW(&msg, other, w.WM_CLOSE, w.WM_CLOSE, w.PM_REMOVE) == 0);
}

// The progress dialog owns the prompts. Uninstall has no progress window
// and already runs on the UI thread.
pub const confirm_close_msg = w.WM_APP + 1;

pub fn confirmClose(hwnd: w.HWND, force: bool) bool {
    const text = if (force)
        wide("仍有后台进程在使用安装文件。强制结束可能中断任务。\n\n是否结束所选目录中剩余的进程并继续？")
    else
        wide("所选目录中的 " ++ app ++ " 正在运行。关闭会中断正在执行的任务，请先保存工作。\n\n是否关闭该版本的界面和后台服务并继续？");
    const icon: c_int = if (force) w.MB_ICONWARNING else w.MB_ICONQUESTION;
    return w.MessageBoxW(hwnd, text, wide(app), @intCast(w.MB_YESNO | icon | w.MB_DEFBUTTON2)) == w.IDYES;
}

fn askClose(hwnd: w.HWND, force: bool) bool {
    if (hwnd == null) return confirmClose(null, force);
    return w.SendMessageW(hwnd, confirm_close_msg, @intFromBool(force), 0) == 1;
}

const Process = struct {
    handle: w.HANDLE,
    launcher: bool,
    shutdown_sent: bool = false,
};

fn closeHandles(processes: []const Process) void {
    for (processes) |proc| _ = w.CloseHandle(proc.handle);
}

fn findApps(a: Allocator, dir: []const u8) ![]Process {
    const names = [_][]const u8{ launcher, gui, "Kephal Browser Engine\\kephal-browser-engine.exe", "Kephal Browser Engine\\kephal-browser-engine-helper.exe" };
    const snap = w.CreateToolhelp32Snapshot(w.TH32CS_SNAPPROCESS, 0);
    if (snap == w.INVALID_HANDLE_VALUE) return error.ProcessCheckFailed;
    defer _ = w.CloseHandle(snap);
    var handles: std.ArrayList(Process) = .empty;
    errdefer closeHandles(handles.items);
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
                errdefer _ = w.CloseHandle(process);
                try handles.append(a, .{ .handle = process, .launcher = std.mem.eql(u8, relative, launcher) });
            } else _ = w.CloseHandle(process);
            break;
        }
    }
    return handles.items;
}

// The pipe suffix is derived from the SID and data directory, not the
// installation path. Bind the request to the server PID of the open pipe
// and a live, path-checked launcher handle, including custom data directories.
pub fn daemonPipe(handle: w.HANDLE) w.HANDLE {
    if (w.WaitForSingleObject(handle, 0) != w.WAIT_TIMEOUT) return null;
    const prefix = wide("\\\\.\\pipe\\");
    const stem = wide("kephal-");
    const name_len = stem.len + 28;
    var data: w.WIN32_FIND_DATAW = undefined;
    const it = w.FindFirstFileW(wide("\\\\.\\pipe\\kephal-*"), &data);
    if (it == w.INVALID_HANDLE_VALUE) return null;
    defer _ = w.FindClose(it);
    var more: w.WINBOOL = 1;
    while (more != 0) : (more = w.FindNextFileW(it, &data)) {
        const name = std.mem.sliceTo(&data.cFileName, 0);
        if (name.len != name_len or !std.mem.startsWith(u16, name, stem)) continue;
        for (name[stem.len..]) |ch| {
            if ((ch < '0' or ch > '9') and (ch < 'a' or ch > 'f')) break;
        } else {
            var path: [prefix.len + name_len:0]u16 = @splat(0);
            @memcpy(path[0..prefix.len], prefix);
            @memcpy(path[prefix.len..], name);
            const pipe = w.CreateFileW(&path, w.GENERIC_READ | w.GENERIC_WRITE, 0, null, w.OPEN_EXISTING, w.SECURITY_SQOS_PRESENT | w.SECURITY_IDENTIFICATION, null);
            if (pipe == w.INVALID_HANDLE_VALUE) continue;
            var pid: u32 = 0;
            if (w.GetNamedPipeServerProcessId(pipe, &pid) != 0 and w.GetProcessId(handle) == pid and
                w.WaitForSingleObject(handle, 0) == w.WAIT_TIMEOUT) return pipe;
            _ = w.CloseHandle(pipe);
        }
    }
    return null;
}

fn requestShutdown(handle: w.HANDLE) bool {
    const pipe = daemonPipe(handle) orelse return false;
    defer _ = w.CloseHandle(pipe);
    // One length-prefixed shutdown RPC. Never wait for a stalled pipe
    // on the installer worker. Process handles are the completion signal.
    var mode: u32 = w.PIPE_NOWAIT;
    if (w.SetNamedPipeHandleState(pipe, &mode, null, null) == 0) return false;
    const body =
        \\{"version":1,"request_id":"setup-close","command_id":"","method":"shutdown","params":null,"timeout_ms":5000}
    ;
    var frame: [4 + body.len]u8 = undefined;
    std.mem.writeInt(u32, frame[0..4], body.len, .big);
    @memcpy(frame[4..], body);
    var sent: u32 = 0;
    return w.WriteFile(pipe, &frame, frame.len, &sent, null) != 0 and sent == frame.len;
}

fn waitForExit(handles: []const Process, timeout_ms: u32) !bool {
    const until = w.GetTickCount64() + timeout_ms;
    for (handles) |proc| {
        switch (w.WaitForSingleObject(proc.handle, @intCast(until -| w.GetTickCount64()))) {
            w.WAIT_OBJECT_0 => continue,
            w.WAIT_TIMEOUT => return false,
            else => return error.ProcessCheckFailed,
        }
    }
    return true;
}

// Scope process handling to this install. Other portable installations and Dev may be live.
pub fn closeApps(a: Allocator, dir: []const u8, hwnd: w.HWND, silent: bool) !void {
    var processes = try findApps(a, dir);
    defer closeHandles(processes);
    if (processes.len == 0) return;
    if (silent) return error.ApplicationRunning;
    if (!askClose(hwnd, false)) return error.Cancelled;

    // A launcher may have started its GUI or daemon while the prompt was open.
    // Ask both to stop before waiting, then catch late starts before replacement.
    for (0..2) |_| {
        const current = try findApps(a, dir);
        closeHandles(processes);
        processes = current;
        if (processes.len == 0) return;
        for (processes) |proc| {
            if (w.WaitForSingleObject(proc.handle, 0) == w.WAIT_TIMEOUT)
                _ = w.EnumWindows(closeWindow, w.GetProcessId(proc.handle));
        }
        // If a backend is still binding its pipe, retry within the same
        // grace period. Never resend a shutdown that was already written.
        const deadline = w.GetTickCount64() + 5000;
        while (true) {
            var pending = false;
            for (processes) |*proc| {
                if (!proc.launcher or proc.shutdown_sent or w.WaitForSingleObject(proc.handle, 0) != w.WAIT_TIMEOUT) continue;
                proc.shutdown_sent = requestShutdown(proc.handle);
                pending = pending or !proc.shutdown_sent;
            }
            const left = deadline -| w.GetTickCount64();
            if (!pending or left == 0 or try waitForExit(processes, @intCast(@min(left, 250)))) break;
        }
        if (!try waitForExit(processes, @intCast(deadline -| w.GetTickCount64()))) break;
    }
    if (try waitForExit(processes, 0)) return;
    if (!askClose(hwnd, true)) return error.Cancelled;
    // Signal every remaining process first, then share one deadline across
    // the group, including any browser helpers.
    for (processes) |proc| {
        const h = proc.handle;
        if (w.WaitForSingleObject(h, 0) == w.WAIT_OBJECT_0) continue;
        const terminate = w.OpenProcess(w.PROCESS_TERMINATE, 0, w.GetProcessId(h)) orelse {
            if (w.WaitForSingleObject(h, 0) == w.WAIT_OBJECT_0) continue;
            return error.ApplicationRunning;
        };
        defer _ = w.CloseHandle(terminate);
        if (w.TerminateProcess(terminate, 0) == 0 and w.WaitForSingleObject(h, 0) != w.WAIT_OBJECT_0) return error.ApplicationRunning;
    }
    if (!try waitForExit(processes, 2000)) return error.ApplicationRunning;
}
