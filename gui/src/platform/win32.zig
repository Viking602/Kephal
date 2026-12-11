const std = @import("std");
const w = @import("win32");
const ui = @import("mod.zig");
const wide = std.unicode.utf8ToUtf16LeStringLiteral;
const a = std.heap.c_allocator;
const class = wide("KephalNativeZigWindow");

fn lo(v: anytype) u16 {
    return @truncate(@as(u64, @bitCast(v)));
}
fn hi(v: anytype) u16 {
    return @truncate(@as(u64, @bitCast(v)) >> 16);
}
fn signed(x: u16) i32 {
    return @as(i16, @bitCast(x));
}
fn point(lp: w.LPARAM) ui.Point {
    return .{ .x = signed(lo(lp)), .y = signed(hi(lp)) };
}
fn pressed(k: c_int) bool {
    return w.GetKeyState(k) < 0;
}

const appearance = @import("kit_appearance");
pub fn systemAppearance() appearance.Appearance {
    return appearance.detect();
}
pub fn systemPrefersDark() bool {
    return systemAppearance().dark;
}
pub fn now() i64 {
    var t: w.LARGE_INTEGER = undefined;
    _ = w.QueryPerformanceCounter(&t);
    return t.QuadPart;
}
pub fn tickMs() u64 {
    return w.GetTickCount64();
}
pub fn threadCpuNs() !u64 {
    var times: [4]w.FILETIME = undefined;
    if (w.GetThreadTimes(w.GetCurrentThread(), &times[0], &times[1], &times[2], &times[3]) == 0) return error.ThreadTimesUnavailable;
    const ticks100ns = (@as(u64, times[2].dwHighDateTime) << 32) + times[2].dwLowDateTime + (@as(u64, times[3].dwHighDateTime) << 32) + times[3].dwLowDateTime;
    return ticks100ns * 100;
}
pub fn sleepMs(ms: u32) void {
    w.Sleep(ms);
}
pub fn currentPid() u32 {
    return w.GetCurrentProcessId();
}
pub const ProcessWaiter = struct {
    handle: w.HANDLE = null,
    pub fn open(pid: u32) ProcessWaiter {
        return .{ .handle = w.OpenProcess(w.SYNCHRONIZE, 0, pid) };
    }
    pub fn wait(self: *ProcessWaiter, timeout_ms: u32) void {
        if (self.handle != null) _ = w.WaitForSingleObject(self.handle, timeout_ms);
    }
    pub fn close(self: *ProcessWaiter) void {
        if (self.handle != null) {
            _ = w.CloseHandle(self.handle);
            self.handle = null;
        }
    }
};
pub const ThreadInit = struct {
    initialized: bool = false,
    pub fn init() ThreadInit {
        return .{ .initialized = w.CoInitializeEx(null, w.COINIT_APARTMENTTHREADED) >= 0 };
    }
    pub fn deinit(self: *ThreadInit) void {
        if (self.initialized) {
            w.CoUninitialize();
            self.initialized = false;
        }
    }
};
pub fn windowsDirectory(alloc: std.mem.Allocator) ?[]u8 {
    var buf: [32768]u16 = undefined;
    const len = w.GetWindowsDirectoryW(&buf, buf.len);
    if (len == 0 or len >= buf.len) return null;
    return std.unicode.utf16LeToUtf8Alloc(alloc, buf[0..len]) catch null;
}
pub fn selectPath(alloc: std.mem.Allocator, window: ?*Window, kind: ui.PathKind) !?[]u8 {
    var buffer: [32768]u16 = @splat(0);
    const hwnd = if (window) |wnd| wnd.hwnd else null;
    if (kind == .directory) {
        var info = w.BROWSEINFOW{ .hwndOwner = hwnd, .ulFlags = w.BIF_RETURNONLYFSDIRS | w.BIF_NEWDIALOGSTYLE };
        const pidl = w.SHBrowseForFolderW(&info) orelse return null;
        defer w.CoTaskMemFree(pidl);
        if (w.SHGetPathFromIDListW(pidl, &buffer) == 0) return error.InvalidFolder;
    } else {
        var dialog = w.OPENFILENAMEW{
            .lStructSize = @sizeOf(w.OPENFILENAMEW),
            .hwndOwner = hwnd,
            .lpstrFile = &buffer,
            .nMaxFile = buffer.len,
            .Flags = w.OFN_NOCHANGEDIR | w.OFN_PATHMUSTEXIST,
        };
        if (kind == .new_directory) {
            dialog.lpstrTitle = wide("New project folder");
            if (w.GetSaveFileNameW(&dialog) == 0) return null;
        } else {
            dialog.Flags |= w.OFN_FILEMUSTEXIST;
            if (w.GetOpenFileNameW(&dialog) == 0) return null;
        }
    }
    return try std.unicode.utf16LeToUtf8Alloc(alloc, std.mem.sliceTo(&buffer, 0));
}
pub fn selectFiles(alloc: std.mem.Allocator, window: ?*Window) ![][]u8 {
    var buffer: [65536]u16 = @splat(0);
    const hwnd = if (window) |wnd| wnd.hwnd else null;
    var dialog = w.OPENFILENAMEW{
        .lStructSize = @sizeOf(w.OPENFILENAMEW),
        .hwndOwner = hwnd,
        .lpstrFile = &buffer,
        .nMaxFile = buffer.len,
        .Flags = w.OFN_NOCHANGEDIR | w.OFN_PATHMUSTEXIST | w.OFN_FILEMUSTEXIST | w.OFN_ALLOWMULTISELECT | w.OFN_EXPLORER,
    };
    if (w.GetOpenFileNameW(&dialog) == 0) return &.{};
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |p| alloc.free(p);
        out.deinit(alloc);
    }
    var pos: usize = 0;
    const first_end = std.mem.indexOfScalar(u16, buffer[pos..], 0) orelse return &.{};
    if (first_end == 0) return &.{};
    const dir_or_file = try std.unicode.utf16LeToUtf8Alloc(alloc, buffer[0..first_end]);
    pos = first_end + 1;
    if (pos >= buffer.len or buffer[pos] == 0) {
        try out.append(alloc, dir_or_file);
        return try out.toOwnedSlice(alloc);
    }
    defer alloc.free(dir_or_file);
    while (pos < buffer.len and buffer[pos] != 0) {
        const rel = std.mem.indexOfScalar(u16, buffer[pos..], 0) orelse break;
        if (rel == 0) break;
        const name = try std.unicode.utf16LeToUtf8Alloc(alloc, buffer[pos .. pos + rel]);
        defer alloc.free(name);
        try out.append(alloc, try std.fs.path.join(alloc, &.{ dir_or_file, name }));
        pos += rel + 1;
    }
    return try out.toOwnedSlice(alloc);
}
pub fn openUrl(alloc: std.mem.Allocator, url: []const u8) !void {
    const path = try std.unicode.utf8ToUtf16LeAllocZ(alloc, url);
    defer alloc.free(path);
    if (@intFromPtr(w.ShellExecuteW(null, wide("open"), path, null, null, w.SW_SHOWNORMAL)) <= 32) return error.OpenLinkFailed;
}
pub fn openPath(alloc: std.mem.Allocator, path: []const u8) !void {
    return openUrl(alloc, path);
}
pub fn revealPath(alloc: std.mem.Allocator, path: []const u8) !void {
    const arg = try std.fmt.allocPrint(alloc, "/select,\"{s}\"", .{path});
    defer alloc.free(arg);
    const warg = try std.unicode.utf8ToUtf16LeAllocZ(alloc, arg);
    defer alloc.free(warg);
    if (@intFromPtr(w.ShellExecuteW(null, wide("open"), wide("explorer.exe"), warg, null, w.SW_SHOWNORMAL)) <= 32) return error.OpenLinkFailed;
}
pub fn clipboardReadImagePng(_: std.mem.Allocator, _: ?*Window) !?[]u8 {
    return null;
}
const WinSpinLock = struct {
    locked: std.atomic.Value(bool) = .init(false),
    fn lock(self: *WinSpinLock) void {
        while (self.locked.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }
    fn unlock(self: *WinSpinLock) void {
        self.locked.store(false, .release);
    }
};

var win_notify_mu: WinSpinLock = .{};
var win_notify_window: ?*Window = null;
var win_notify_ctx: ?*anyopaque = null;
var win_notify_outcome: ?ui.NotifyOutcomeFn = null;

pub fn setNotificationHandlers(window: ?*Window, ctx: ?*anyopaque, on_outcome: ?ui.NotifyOutcomeFn, _: ?ui.NotifyClickFn) void {
    win_notify_mu.lock();
    defer win_notify_mu.unlock();
    win_notify_window = window;
    win_notify_ctx = ctx;
    win_notify_outcome = on_outcome;
}

fn reportWinNotify(tag: u64, outcome: ui.NotifyOutcome) void {
    win_notify_mu.lock();
    const cb = win_notify_outcome;
    const ctx = win_notify_ctx;
    const wnd = win_notify_window;
    win_notify_mu.unlock();
    if (cb) |f| f(ctx, tag, outcome);
    if (wnd) |win| win.postWake();
}

const WinNotifyJob = struct {
    title: []u8,
    body: []u8,
    silent: bool,
    tag: u64,
};

fn escapePsSingle(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (s) |ch| {
        if (ch == '\'') {
            try out.appendSlice(alloc, "''");
        } else if (ch == '\r' or ch == '\n') {
            try out.append(alloc, ' ');
        } else {
            try out.append(alloc, ch);
        }
    }
    return try out.toOwnedSlice(alloc);
}

fn runWinNotify(job: *WinNotifyJob) void {
    const alloc = std.heap.c_allocator;
    defer {
        alloc.free(job.title);
        alloc.free(job.body);
        alloc.destroy(job);
    }
    const ok = blk: {
        const t_esc = escapePsSingle(alloc, job.title) catch break :blk false;
        defer alloc.free(t_esc);
        const b_esc = escapePsSingle(alloc, job.body) catch break :blk false;
        defer alloc.free(b_esc);
        const audio_xml = if (job.silent) "<audio silent=\"true\"/>" else "";
        const script = std.fmt.allocPrint(
            alloc,
            "$ErrorActionPreference='Stop';" ++
                "[Windows.UI.Notifications.ToastNotificationManager,Windows.UI.Notifications,ContentType=WindowsRuntime]|Out-Null;" ++
                "[Windows.Data.Xml.Dom.XmlDocument,Windows.Data.Xml.Dom.XmlDocument,ContentType=WindowsRuntime]|Out-Null;" ++
                "$xml=New-Object Windows.Data.Xml.Dom.XmlDocument;" ++
                "$xml.LoadXml('<toast><visual><binding template=\"ToastText02\"><text id=\"1\"></text><text id=\"2\"></text></binding></visual>{s}</toast>');" ++
                "$nodes=$xml.GetElementsByTagName('text');" ++
                "$nodes.Item(0).AppendChild($xml.CreateTextNode('{s}'))|Out-Null;" ++
                "$nodes.Item(1).AppendChild($xml.CreateTextNode('{s}'))|Out-Null;" ++
                "$toast=[Windows.UI.Notifications.ToastNotification]::new($xml);" ++
                "[Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier('Kephal').Show($toast)",
            .{ audio_xml, t_esc, b_esc },
        ) catch break :blk false;
        defer alloc.free(script);
        const utf16 = std.unicode.utf8ToUtf16LeAlloc(alloc, script) catch break :blk false;
        defer alloc.free(utf16);
        const raw_bytes = std.mem.sliceAsBytes(utf16);
        const enc_len = std.base64.standard.Encoder.calcSize(raw_bytes.len);
        const encoded = alloc.alloc(u8, enc_len) catch break :blk false;
        defer alloc.free(encoded);
        _ = std.base64.standard.Encoder.encode(encoded, raw_bytes);
        var threaded = std.Io.Threaded.init(alloc, .{});
        defer threaded.deinit();
        const res = std.process.run(alloc, threaded.io(), .{
            .argv = &.{ "powershell.exe", "-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden", "-EncodedCommand", encoded },
        }) catch break :blk false;
        defer alloc.free(res.stdout);
        defer alloc.free(res.stderr);
        break :blk res.term.success();
    };
    reportWinNotify(job.tag, if (ok) .ok else .unavailable);
}

pub fn notifyAsync(_: std.mem.Allocator, spec: ui.NotifySpec, tag: u64) void {
    const alloc = std.heap.c_allocator;
    const job = alloc.create(WinNotifyJob) catch {
        reportWinNotify(tag, .unavailable);
        return;
    };
    const title_src = if (spec.title.len > 0) spec.title else "Kephal";
    const body_owned = if (spec.subtitle.len > 0 and spec.body.len > 0)
        std.fmt.allocPrint(alloc, "{s} — {s}", .{ spec.subtitle, spec.body }) catch null
    else if (spec.subtitle.len > 0)
        alloc.dupe(u8, spec.subtitle) catch null
    else
        alloc.dupe(u8, spec.body) catch null;
    const title_owned = alloc.dupe(u8, title_src) catch null;
    if (title_owned == null or body_owned == null) {
        if (title_owned) |t| alloc.free(t);
        if (body_owned) |b| alloc.free(b);
        alloc.destroy(job);
        reportWinNotify(tag, .unavailable);
        return;
    }
    job.* = .{ .title = title_owned.?, .body = body_owned.?, .silent = spec.silent, .tag = tag };
    const thread = std.Thread.spawn(.{}, runWinNotify, .{job}) catch {
        alloc.free(job.title);
        alloc.free(job.body);
        alloc.destroy(job);
        reportWinNotify(tag, .unavailable);
        return;
    };
    thread.detach();
}
pub fn enumerateFontFamilies(alloc: std.mem.Allocator) ![]const []const u8 {
    const defaults = [_][]const u8{
        "OpenSI Mono",     "Segoe UI",    "Microsoft YaHei UI", "Cascadia Mono",
        "Cascadia Code",   "Consolas",    "JetBrains Mono",     "Fira Code",
        "Inter",           "Arial",       "Calibri",            "Georgia",
        "Times New Roman", "Courier New",
    };
    const out = try alloc.alloc([]const u8, defaults.len);
    for (defaults, out) |name, *dst| dst.* = try alloc.dupe(u8, name);
    return out;
}

pub const Window = struct {
    hwnd: w.HWND = null,
    module: w.HINSTANCE = null,
    timer: w.HANDLE = null,
    frequency: i64 = 1,
    refresh_hz: u32 = 60,
    dpi: u32 = 96,
    context: *anyopaque,
    handler: ui.Handler,
    title_height: i32 = 48,
    caption_buttons_width: i32 = 138,
    caption_exclusions: []const @import("core").geometry.Rect = &.{},
    maximize_rect: ?@import("core").geometry.Rect = null,
    modal: bool = false,
    caret: ?[3]i32 = null,
    high: u16 = 0,
    tracking: bool = false,
    cursor: ui.Cursor = .arrow,
    pressed_buttons: u8 = 0,
    timer_fired: bool = false,
    wake_deadline: i64 = 0,
    frame_start: i64 = 0,
    monitor: w.HMONITOR = null,
    appearance_changed: bool = true,
    in_live_resize: bool = false,
    app_icon: w.HICON = null,

    pub fn open(self: *Window, ctx: *anyopaque, cb: ui.Handler, smoke: bool) !void {
        return self.openConfigured(ctx, cb, smoke, .{});
    }

    pub fn openConfigured(self: *Window, ctx: *anyopaque, cb: ui.Handler, smoke: bool, initial: ui.InitialWindow) !void {
        self.* = .{ .context = ctx, .handler = cb };
        _ = w.SetProcessDpiAwarenessContext(w.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
        self.module = w.GetModuleHandleW(null);
        const cls = w.WNDCLASSW{ .hInstance = self.module, .lpszClassName = class, .lpfnWndProc = proc, .style = w.CS_DBLCLKS, .hCursor = w.LoadCursorW(null, @ptrFromInt(32512)) };
        if (w.RegisterClassW(&cls) == 0 and w.GetLastError() != w.ERROR_CLASS_ALREADY_EXISTS) return error.RegisterWindow;
        const dpi = w.GetDpiForSystem();
        var width: i32 = if (initial.width) |iw| @intCast(iw) else ui.pixels(if (smoke) 800 else 1600, dpi);
        var height: i32 = if (initial.height) |ih| @intCast(ih) else ui.pixels(if (smoke) 570 else 1020, dpi);
        var pos_x: i32 = w.CW_USEDEFAULT;
        var pos_y: i32 = w.CW_USEDEFAULT;
        var has_valid_pos = false;
        if (initial.x) |ix| if (initial.y) |iy| {
            var cand = w.RECT{ .left = ix, .top = iy, .right = ix + width, .bottom = iy + height };
            if (w.MonitorFromRect(&cand, w.MONITOR_DEFAULTTONULL)) |hmon| {
                var mon = w.MONITORINFO{ .cbSize = @sizeOf(w.MONITORINFO) };
                if (w.GetMonitorInfoW(hmon, &mon) != 0) {
                    const work_w = mon.rcWork.right - mon.rcWork.left;
                    const work_h = mon.rcWork.bottom - mon.rcWork.top;
                    if (!smoke and work_w > 0 and work_h > 0) {
                        if (width > work_w + 16) width = @max(ui.pixels(740, dpi), work_w);
                        if (height > work_h + 16) height = @max(ui.pixels(560, dpi), work_h);
                        var nx = ix;
                        var ny = iy;
                        if (ny < mon.rcWork.top) ny = mon.rcWork.top;
                        if (ny > mon.rcWork.bottom - 64) ny = mon.rcWork.bottom - 64;
                        const min_vis = @min(width, 160);
                        if (nx + width < mon.rcWork.left + min_vis) nx = mon.rcWork.left + min_vis - width;
                        if (nx > mon.rcWork.right - min_vis) nx = mon.rcWork.right - min_vis;
                        pos_x = nx;
                        pos_y = ny;
                    } else {
                        pos_x = ix;
                        pos_y = iy;
                    }
                    has_valid_pos = true;
                }
            }
        };
        if (!smoke and !has_valid_pos) {
            var mon = w.MONITORINFO{ .cbSize = @sizeOf(w.MONITORINFO) };
            if (w.GetMonitorInfoW(w.MonitorFromPoint(.{ .x = 0, .y = 0 }, w.MONITOR_DEFAULTTOPRIMARY), &mon) != 0) {
                const work_w = mon.rcWork.right - mon.rcWork.left;
                const work_h = mon.rcWork.bottom - mon.rcWork.top;
                if (work_w > 0 and work_h > 0) {
                    const max_w: i32 = if (initial.width != null) work_w else @intFromFloat(@as(f32, @floatFromInt(work_w)) * 0.92);
                    const max_h: i32 = if (initial.height != null) work_h else @intFromFloat(@as(f32, @floatFromInt(work_h)) * 0.90);
                    width = @max(ui.pixels(740, dpi), @min(width, max_w));
                    height = @max(ui.pixels(560, dpi), @min(height, max_h));
                }
            }
        }
        self.hwnd = w.CreateWindowExW(w.WS_EX_ACCEPTFILES, class, wide("Kephal"), w.WS_OVERLAPPEDWINDOW, pos_x, pos_y, width, height, null, null, self.module, null);
        if (self.hwnd == null) return error.CreateWindow;
        errdefer _ = w.DestroyWindow(self.hwnd);
        _ = w.SetWindowLongPtrW(self.hwnd, w.GWLP_USERDATA, @intCast(@intFromPtr(self)));
        self.dpi = w.GetDpiForWindow(self.hwnd);
        _ = w.DwmExtendFrameIntoClientArea(self.hwnd, &.{ .cyTopHeight = 1 });
        _ = w.SetWindowPos(self.hwnd, null, 0, 0, 0, 0, w.SWP_NOMOVE | w.SWP_NOSIZE | w.SWP_NOZORDER | w.SWP_FRAMECHANGED | w.SWP_NOACTIVATE);
        w.DragAcceptFiles(self.hwnd, 1);
        var freq: w.LARGE_INTEGER = undefined;
        _ = w.QueryPerformanceFrequency(&freq);
        self.frequency = freq.QuadPart;
        self.timer = w.CreateWaitableTimerExW(null, null, w.CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, w.TIMER_ALL_ACCESS);
        if (self.timer == null) self.timer = w.CreateWaitableTimerExW(null, null, 0, w.TIMER_ALL_ACCESS);
        self.monitor = w.MonitorFromWindow(self.hwnd, w.MONITOR_DEFAULTTONEAREST);
        self.refresh_hz = self.monitorRefreshRate();
        const show_cmd = if (smoke) w.SW_SHOWNOACTIVATE else if (initial.maximized) w.SW_SHOWMAXIMIZED else w.SW_SHOW;
        _ = w.ShowWindow(self.hwnd, show_cmd);
    }
    pub fn close(self: *Window) void {
        if (self.app_icon != null) {
            _ = w.DestroyIcon(self.app_icon);
            self.app_icon = null;
        }
        if (self.timer != null) _ = w.CloseHandle(self.timer);
        if (self.hwnd != null) {
            _ = w.SetWindowLongPtrW(self.hwnd, w.GWLP_USERDATA, 0);
            _ = w.DestroyWindow(self.hwnd);
        }
        self.hwnd = null;
    }
    pub fn size(self: *const Window) ui.Size {
        var rect: w.RECT = .{};
        _ = w.GetClientRect(self.hwnd, &rect);
        return .{ .w = @intCast(@max(0, rect.right)), .h = @intCast(@max(0, rect.bottom)) };
    }
    pub fn surface(self: *Window) @import("zui").Surface {
        return .{ .display = @ptrCast(self.module), .window = @ptrCast(self.hwnd) };
    }
    pub fn resize(self: *Window, width: u32, height: u32) void {
        _ = w.SetWindowPos(self.hwnd, null, 0, 0, @intCast(width), @intCast(height), w.SWP_NOMOVE | w.SWP_NOACTIVATE | w.SWP_NOZORDER);
    }
    pub fn caption(self: *Window, action: ui.CaptionAction) void {
        switch (action) {
            .close => self.send(.close_requested),
            .minimize => _ = w.ShowWindow(self.hwnd, w.SW_MINIMIZE),
            .maximize => _ = w.ShowWindow(self.hwnd, if (w.IsZoomed(self.hwnd) != 0) w.SW_RESTORE else w.SW_MAXIMIZE),
        }
    }
    pub fn bringToFront(self: *Window) void {
        if (w.IsIconic(self.hwnd) != 0) _ = w.ShowWindow(self.hwnd, w.SW_RESTORE);
        _ = w.ShowWindow(self.hwnd, w.SW_SHOW);
        _ = w.SetForegroundWindow(self.hwnd);
    }
    pub fn titlebarInsets(_: *const Window) ui.TitlebarInsets {
        return .{ .left = 0, .right = 0, .native_window_controls = false };
    }
    pub fn isMinimized(self: *const Window) bool {
        return w.IsIconic(self.hwnd) != 0;
    }
    pub fn needsInitialPresent(_: *const Window) bool {
        return false;
    }
    pub fn drawable(self: *const Window) bool {
        if (self.isMinimized() or w.IsWindowVisible(self.hwnd) == 0) return false;
        var cloaked: u32 = 0;
        if (w.DwmGetWindowAttribute(self.hwnd, w.DWMWA_CLOAKED, &cloaked, @sizeOf(u32)) >= 0 and cloaked != 0) return false;
        const dc = w.GetDC(self.hwnd) orelse return true;
        defer _ = w.ReleaseDC(self.hwnd, dc);
        var box: w.RECT = .{};
        return w.GetClipBox(dc, &box) != w.NULLREGION;
    }
    pub fn focused(self: *const Window) bool {
        return w.GetForegroundWindow() == self.hwnd;
    }
    pub fn isMaximized(self: *const Window) bool {
        return w.IsZoomed(self.hwnd) != 0;
    }
    pub fn bounds(self: *const Window) ?ui.Bounds {
        if (w.IsZoomed(self.hwnd) != 0) {
            var wp = std.mem.zeroes(w.WINDOWPLACEMENT);
            wp.length = @sizeOf(w.WINDOWPLACEMENT);
            if (w.GetWindowPlacement(self.hwnd, &wp) != 0) {
                var r = wp.rcNormalPosition;
                if (r.right > r.left and r.bottom > r.top) {
                    var mon = w.MONITORINFO{ .cbSize = @sizeOf(w.MONITORINFO) };
                    if (w.GetMonitorInfoW(w.MonitorFromWindow(self.hwnd, w.MONITOR_DEFAULTTONEAREST), &mon) != 0) {
                        const dx = mon.rcWork.left - mon.rcMonitor.left;
                        const dy = mon.rcWork.top - mon.rcMonitor.top;
                        r.left += dx;
                        r.right += dx;
                        r.top += dy;
                        r.bottom += dy;
                    }
                    return .{ .x = r.left, .y = r.top, .w = r.right - r.left, .h = r.bottom - r.top };
                }
            }
        }
        var r: w.RECT = .{};
        if (w.GetWindowRect(self.hwnd, &r) == 0 or r.right <= r.left or r.bottom <= r.top) return null;
        return .{ .x = r.left, .y = r.top, .w = r.right - r.left, .h = r.bottom - r.top };
    }
    pub fn setPosition(self: *Window, x: i32, y: i32) void {
        var cur: w.RECT = .{};
        const cur_w = if (w.GetWindowRect(self.hwnd, &cur) != 0 and cur.right > cur.left) cur.right - cur.left else ui.pixels(740, self.dpi);
        const cur_h = if (cur.bottom > cur.top) cur.bottom - cur.top else ui.pixels(560, self.dpi);
        var cand = w.RECT{ .left = x, .top = y, .right = x + cur_w, .bottom = y + cur_h };
        if (w.MonitorFromRect(&cand, w.MONITOR_DEFAULTTONULL) != null)
            _ = w.SetWindowPos(self.hwnd, null, x, y, 0, 0, w.SWP_NOSIZE | w.SWP_NOZORDER | w.SWP_NOACTIVATE);
    }
    pub fn inLiveResize(self: *const Window) bool {
        return self.in_live_resize;
    }
    pub fn setBackgroundDark(_: *Window, _: bool) void {}
    pub fn setAppIcon(self: *Window, rgba: []const u8, width: u32, height: u32) void {
        if (self.hwnd == null or width == 0 or height == 0) return;
        const count = @as(usize, width) * @as(usize, height);
        if (rgba.len < count * 4) return;
        var bi = std.mem.zeroes(w.BITMAPV5HEADER);
        bi.bV5Size = @sizeOf(w.BITMAPV5HEADER);
        bi.bV5Width = @intCast(width);
        bi.bV5Height = -@as(i32, @intCast(height));
        bi.bV5Planes = 1;
        bi.bV5BitCount = 32;
        bi.bV5Compression = w.BI_BITFIELDS;
        bi.bV5RedMask = 0x00FF0000;
        bi.bV5GreenMask = 0x0000FF00;
        bi.bV5BlueMask = 0x000000FF;
        bi.bV5AlphaMask = 0xFF000000;
        var bits: ?*anyopaque = null;
        const hdc = w.GetDC(null);
        defer _ = w.ReleaseDC(null, hdc);
        const color_bmp = w.CreateDIBSection(hdc, @ptrCast(&bi), w.DIB_RGB_COLORS, &bits, null, 0);
        if (color_bmp == null or bits == null) return;
        defer _ = w.DeleteObject(color_bmp);
        const dst: [*]u8 = @ptrCast(bits.?);
        for (0..count) |i| {
            const o = i * 4;
            dst[o + 0] = rgba[o + 2];
            dst[o + 1] = rgba[o + 1];
            dst[o + 2] = rgba[o + 0];
            dst[o + 3] = rgba[o + 3];
        }
        const mask_bmp = w.CreateBitmap(@intCast(width), @intCast(height), 1, 1, null);
        if (mask_bmp == null) return;
        defer _ = w.DeleteObject(mask_bmp);
        var info = w.ICONINFO{ .fIcon = 1, .xHotspot = 0, .yHotspot = 0, .hbmMask = mask_bmp, .hbmColor = color_bmp };
        const icon = w.CreateIconIndirect(&info);
        if (icon == null) return;
        _ = w.SendMessageW(self.hwnd, w.WM_SETICON, w.ICON_BIG, @intCast(@intFromPtr(icon)));
        _ = w.SendMessageW(self.hwnd, w.WM_SETICON, w.ICON_SMALL, @intCast(@intFromPtr(icon)));
        if (self.app_icon != null) _ = w.DestroyIcon(self.app_icon);
        self.app_icon = icon;
    }
    pub fn refreshRate(self: *const Window) u32 {
        return self.refresh_hz;
    }
    pub fn beginFrame(self: *Window, ts: i64) void {
        self.frame_start = ts;
    }
    pub fn takeAppearanceChanged(self: *Window) bool {
        const changed = self.appearance_changed;
        self.appearance_changed = false;
        return changed;
    }
    fn scheduleWakeAt(self: *Window, deadline: i64) void {
        if (self.hwnd == null or self.isMinimized()) return;
        if (self.wake_deadline == 0 or deadline < self.wake_deadline) self.wake_deadline = deadline;
    }
    pub fn scheduleFrameWake(self: *Window, delay_sec: f64) void {
        const base = if (self.frame_start == 0) now() else self.frame_start;
        self.scheduleWakeAt(base +| ui.wakeTicks(delay_sec, self.frequency));
    }
    pub fn scheduleWakeAfterMs(self: *Window, delay_ms: u32) void {
        self.scheduleWakeAt(now() + @divTrunc(@as(i64, @max(1, delay_ms)) * self.frequency + 999, 1000));
    }
    pub fn cancelWake(self: *Window) void {
        self.wake_deadline = 0;
        self.timer_fired = false;
    }
    pub fn takeTimerFired(self: *Window) bool {
        const fired = self.timer_fired;
        self.timer_fired = false;
        return fired;
    }
    pub fn postWake(self: *const Window) void {
        _ = w.PostMessageW(self.hwnd, w.WM_APP + 1, 0, 0);
    }
    pub fn pump(self: *Window) void {
        var msg: w.MSG = .{};
        while (w.PeekMessageW(&msg, null, 0, 0, w.PM_REMOVE) != 0) {
            if (msg.message == w.WM_QUIT) {
                self.send(.close_requested);
                return;
            }
            _ = w.TranslateMessage(&msg);
            _ = w.DispatchMessageW(&msg);
        }
        if (self.wake_deadline != 0 and now() >= self.wake_deadline) {
            self.wake_deadline = 0;
            self.timer_fired = true;
            self.send(.wake);
        }
    }
    pub fn wait(self: *Window, animate: bool) bool {
        return self.waitRate(animate, 0);
    }
    pub fn waitRate(self: *Window, animate: bool, max_hz: u32) bool {
        const frame_due: ?i64 = if (animate) self.frameDeadline(max_hz) else null;
        // A single interruptible timer serves both VBlank and widget deadlines.
        const deadline = if (self.wake_deadline == 0) frame_due else @min(frame_due orelse self.wake_deadline, self.wake_deadline);
        var delay_ms: u32 = w.INFINITE;
        var count: u32 = 0;
        if (deadline) |at| {
            const clock = now();
            const ticks = at - clock;
            if (ticks <= 0) return frame_due != null and clock >= frame_due.?;
            delay_ms = std.math.lossyCast(u32, @divTrunc(@as(i128, ticks) * 1000 + self.frequency - 1, self.frequency));
            delay_ms = @min(delay_ms, w.INFINITE - 1);
            const remaining = std.math.lossyCast(i64, @divTrunc(@as(i128, ticks) * 10_000_000 + self.frequency - 1, self.frequency));
            var due = w.LARGE_INTEGER{ .QuadPart = -remaining };
            if (self.timer != null and w.SetWaitableTimer(self.timer, &due, 0, null, null, 0) != 0) {
                count = 1;
                delay_ms = w.INFINITE;
            }
        }
        const result = w.MsgWaitForMultipleObjectsEx(count, if (count == 0) null else &self.timer, delay_ms, w.QS_ALLINPUT, w.MWMO_INPUTAVAILABLE);
        if (count != 0 and result != w.WAIT_OBJECT_0) _ = w.CancelWaitableTimer(self.timer);
        return frame_due != null and now() >= frame_due.?;
    }
    fn compositionTiming() ?w.DWM_TIMING_INFO {
        var timing = w.DWM_TIMING_INFO{ .cbSize = @sizeOf(w.DWM_TIMING_INFO) };
        if (w.DwmGetCompositionTimingInfo(null, &timing) < 0) return null;
        return timing;
    }

    fn frameDeadline(self: *Window, max_hz: u32) i64 {
        const period = ui.framePeriod(self.frequency, self.refresh_hz, max_hz);
        if (max_hz == 0 or max_hz >= self.refresh_hz) {
            if (compositionTiming()) |timing| {
                const physical = std.math.cast(i64, timing.qpcRefreshPeriod) orelse return self.frame_start + period;
                if (physical == 0) return self.frame_start + period;
                // DWM can describe a different output on mixed-refresh desktops.
                const hz = @divTrunc(self.frequency + @divTrunc(physical, 2), physical);
                if (hz == self.refresh_hz and timing.qpcVBlank != 0) {
                    const clock = now();
                    const next = clock + ui.phaseDelay(clock, @intCast(timing.qpcVBlank), physical);
                    // A VBlank may have passed while rendering or dispatching input.
                    return if (next - physical > self.frame_start) clock else next;
                }
            }
        }
        return self.frame_start + period;
    }

    pub fn monitorRefreshRate(self: *const Window) u32 {
        var hz: u32 = 0;
        var primary = false;
        var mon = w.MONITORINFOEXW{ .unnamed_0 = .{ .cbSize = @sizeOf(w.MONITORINFOEXW) } };
        if (w.GetMonitorInfoW(w.MonitorFromWindow(self.hwnd, w.MONITOR_DEFAULTTONEAREST), @ptrCast(&mon)) != 0) {
            primary = (mon.unnamed_0.dwFlags & w.MONITORINFOF_PRIMARY) != 0;
            var mode = w.DEVMODEW{ .dmSize = @sizeOf(w.DEVMODEW) };
            if (w.EnumDisplaySettingsW(&mon.szDevice, w.ENUM_CURRENT_SETTINGS, &mode) != 0 and mode.dmDisplayFrequency > 1 and mode.dmDisplayFrequency <= 1000)
                hz = mode.dmDisplayFrequency;
        }
        if (compositionTiming()) |timing| {
            var dwm_hz: u32 = 0;
            const ratio = timing.rateRefresh;
            if (ratio.uiDenominator != 0) {
                const rate = (@as(u64, ratio.uiNumerator) + ratio.uiDenominator / 2) / ratio.uiDenominator;
                if (rate >= 1 and rate <= 1000) dwm_hz = @intCast(rate);
            }
            if (timing.qpcRefreshPeriod != 0) {
                const period = timing.qpcRefreshPeriod;
                const rate = (@as(u64, @intCast(self.frequency)) + period / 2) / period;
                if (rate >= 1 and rate <= 1000) dwm_hz = @max(dwm_hz, @as(u32, @intCast(rate)));
            }
            // DWM reports desktop timing. On a secondary output use it only
            // when its cadence agrees with that output's rounded display mode.
            if (primary or hz == 0 or @abs(@as(i64, hz) - dwm_hz) <= 1) hz = @max(hz, dwm_hz);
        }
        return if (hz != 0) hz else 60;
    }
    pub fn setCursor(self: *Window, shape: ui.Cursor) void {
        self.cursor = shape;
        const id: usize = switch (shape) {
            .arrow => 32512,
            .hand => 32649,
            .ibeam => 32513,
            .resize_ns => 32645,
            .resize_ew => 32644,
            .resize_nwse => 32642,
            .resize_nesw => 32643,
        };
        _ = w.SetCursor(w.LoadCursorA(null, @ptrFromInt(id)));
    }
    pub fn setImeCaretRect(self: *Window, x: i32, y: i32, h: i32) void {
        const next = [3]i32{ x, y, h };
        if (self.caret) |last| if (std.meta.eql(last, next)) return;
        const im = w.ImmGetContext(self.hwnd);
        if (im == null) return;
        defer _ = w.ImmReleaseContext(self.hwnd, im);
        var comp = w.COMPOSITIONFORM{ .dwStyle = w.CFS_POINT, .ptCurrentPos = .{ .x = x, .y = y } };
        var cand = w.CANDIDATEFORM{ .dwStyle = w.CFS_EXCLUDE, .ptCurrentPos = .{ .x = x, .y = y + h }, .rcArea = .{ .left = x, .right = x + 1, .top = y, .bottom = y + h } };
        const ok = w.ImmSetCompositionWindow(im, &comp);
        if (w.ImmSetCandidateWindow(im, &cand) != 0 and ok != 0) self.caret = next;
    }
    pub fn clipboardWrite(self: *Window, utf8: []const u8) !void {
        const str = try std.unicode.utf8ToUtf16LeAllocZ(a, utf8);
        defer a.free(str);
        const block = w.GlobalAlloc(w.GMEM_MOVEABLE, (str.len + 1) * 2) orelse return error.Clipboard;
        errdefer _ = w.GlobalFree(block);
        const dst: [*]u16 = @ptrCast(@alignCast(w.GlobalLock(block) orelse return error.Clipboard));
        @memcpy(dst[0 .. str.len + 1], str.ptr[0 .. str.len + 1]);
        _ = w.GlobalUnlock(block);
        if (w.OpenClipboard(self.hwnd) == 0) return error.Clipboard;
        defer _ = w.CloseClipboard();
        if (w.EmptyClipboard() == 0 or w.SetClipboardData(w.CF_UNICODETEXT, block) == null) return error.Clipboard;
    }
    pub fn clipboardRead(self: *Window, allocator: std.mem.Allocator) ![]u8 {
        if (w.OpenClipboard(self.hwnd) == 0) return error.Clipboard;
        defer _ = w.CloseClipboard();
        const block = w.GetClipboardData(w.CF_UNICODETEXT) orelse return error.Clipboard;
        const src: [*]const u16 = @ptrCast(@alignCast(w.GlobalLock(block) orelse return error.Clipboard));
        defer _ = w.GlobalUnlock(block);
        return std.unicode.utf16LeToUtf8Alloc(allocator, std.mem.sliceTo(src[0 .. w.GlobalSize(block) / 2], 0));
    }
    fn send(self: *Window, event: ui.Event) void {
        self.handler(self.context, event);
    }
    fn string(im: w.HIMC, flags: u32, allocator: std.mem.Allocator) ![]u16 {
        const n = w.ImmGetCompositionStringW(im, flags, null, 0);
        if (n <= 0) return &.{};
        const buf = try allocator.alloc(u16, @intCast(@divTrunc(n, 2)));
        const got = w.ImmGetCompositionStringW(im, flags, buf.ptr, @intCast(n));
        if (got < 0 or got > n) return error.ImeRead;
        return buf[0..@intCast(@divTrunc(got, 2))];
    }
    fn composition(self: *Window, flags: i64) !void {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const alloc = arena.allocator();
        var pre: ?[]u8 = null;
        var result: ?[]u8 = null;
        var caret: usize = 0;
        {
            const im = w.ImmGetContext(self.hwnd);
            if (im == null) return;
            defer _ = w.ImmReleaseContext(self.hwnd, im);
            if (flags & w.GCS_RESULTSTR != 0) result = try std.unicode.utf16LeToUtf8Alloc(alloc, try string(im, w.GCS_RESULTSTR, alloc));
            if (flags & (w.GCS_COMPSTR | w.GCS_CURSORPOS) != 0) {
                const src = try string(im, w.GCS_COMPSTR, alloc);
                pre = try std.unicode.utf16LeToUtf8Alloc(alloc, src);
                const at: usize = @intCast(@max(0, w.ImmGetCompositionStringW(im, w.GCS_CURSORPOS, null, 0)));
                caret = (try std.unicode.utf16LeToUtf8Alloc(alloc, src[0..@min(at, src.len)])).len;
            }
        }
        if (result) |s| self.send(.{ .ime_commit = s });
        if (pre) |s| self.send(.{ .ime_composition = .{ .text = s, .caret = caret } });
    }
    fn character(self: *Window, unit: u16) void {
        if (unit >= 0xd800 and unit <= 0xdbff) {
            self.high = unit;
            return;
        }
        const cp: u21 = if (unit >= 0xdc00 and unit <= 0xdfff and self.high != 0) 0x10000 + (@as(u21, self.high - 0xd800) << 10) + (unit - 0xdc00) else unit;
        self.high = 0;
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &buf) catch return;
        self.send(.{ .text_input = buf[0..len] });
    }
    fn drop(self: *Window, handle: w.HDROP) !void {
        defer w.DragFinish(handle);
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const alloc = arena.allocator();
        const count = w.DragQueryFileW(handle, 0xffffffff, null, 0);
        const paths = try alloc.alloc([]const u8, count);
        for (paths, 0..) |*p, j| {
            const n = w.DragQueryFileW(handle, @intCast(j), null, 0);
            const buf = try alloc.alloc(u16, n + 1);
            const got = w.DragQueryFileW(handle, @intCast(j), buf.ptr, n + 1);
            p.* = try std.unicode.utf16LeToUtf8Alloc(alloc, buf[0..got]);
        }
        self.send(.{ .file_drop = paths });
    }
    fn proc(hwnd: w.HWND, msg: w.UINT, wp: w.WPARAM, lp: w.LPARAM) callconv(.c) w.LRESULT {
        const data = w.GetWindowLongPtrW(hwnd, w.GWLP_USERDATA);
        if (data == 0) return w.DefWindowProcW(hwnd, msg, wp, lp);
        const self: *Window = @ptrFromInt(@as(usize, @bitCast(data)));
        switch (msg) {
            w.WM_NCCALCSIZE => {
                if (wp != 0 and w.IsZoomed(hwnd) != 0) {
                    var mon = w.MONITORINFO{ .cbSize = @sizeOf(w.MONITORINFO) };
                    if (w.GetMonitorInfoW(w.MonitorFromWindow(hwnd, w.MONITOR_DEFAULTTONEAREST), &mon) != 0) {
                        const calc: *w.NCCALCSIZE_PARAMS = @ptrFromInt(@as(usize, @bitCast(lp)));
                        calc.rgrc[0] = mon.rcWork;
                    }
                }
                return 0;
            },
            w.WM_NCHITTEST => {
                const at = point(lp);
                var pt = w.POINT{ .x = at.x, .y = at.y };
                _ = w.ScreenToClient(hwnd, &pt);
                const sz = self.size();
                const hit = ui.hitTest(.{ .x = pt.x, .y = pt.y }, @intCast(sz.w), @intCast(sz.h), self.dpi, w.IsZoomed(hwnd) != 0, self.title_height, self.caption_buttons_width);
                if (hit == .caption) {
                    if (self.modal) return w.HTCLIENT;
                    const scale = @as(f32, @floatFromInt(self.dpi)) / 96;
                    const dip = @import("core").geometry.Vec2{ .x = @as(f32, @floatFromInt(pt.x)) / scale, .y = @as(f32, @floatFromInt(pt.y)) / scale };
                    if (self.maximize_rect) |mr| if (mr.contains(dip)) return w.HTMAXBUTTON;
                    for (self.caption_exclusions) |r| if (r.contains(dip)) return w.HTCLIENT;
                }
                return @backingInt(hit);
            },
            w.WM_NCMOUSEMOVE => {
                if (wp == w.HTMAXBUTTON) {
                    const at = point(lp);
                    var pt = w.POINT{ .x = at.x, .y = at.y };
                    _ = w.ScreenToClient(hwnd, &pt);
                    self.send(.{ .pointer_move = .{ .x = pt.x, .y = pt.y } });
                    return 0;
                }
                return w.DefWindowProcW(hwnd, msg, wp, lp);
            },
            w.WM_NCLBUTTONDOWN => {
                if (wp == w.HTMAXBUTTON) {
                    const at = point(lp);
                    var pt = w.POINT{ .x = at.x, .y = at.y };
                    _ = w.ScreenToClient(hwnd, &pt);
                    self.send(.{ .pointer_down = .{ .at = .{ .x = pt.x, .y = pt.y }, .button = .left } });
                    return 0;
                }
                return w.DefWindowProcW(hwnd, msg, wp, lp);
            },
            w.WM_NCLBUTTONUP => {
                if (wp == w.HTMAXBUTTON) {
                    const at = point(lp);
                    var pt = w.POINT{ .x = at.x, .y = at.y };
                    _ = w.ScreenToClient(hwnd, &pt);
                    self.send(.{ .pointer_up = .{ .at = .{ .x = pt.x, .y = pt.y }, .button = .left } });
                    return 0;
                }
                return w.DefWindowProcW(hwnd, msg, wp, lp);
            },
            w.WM_NCMOUSELEAVE => {
                self.send(.pointer_leave);
                return w.DefWindowProcW(hwnd, msg, wp, lp);
            },
            w.WM_GETMINMAXINFO => {
                const mm: *w.MINMAXINFO = @ptrFromInt(@as(usize, @bitCast(lp)));
                mm.ptMinTrackSize = .{ .x = ui.pixels(740, self.dpi), .y = ui.pixels(560, self.dpi) };
                return 0;
            },
            w.WM_DPICHANGED => {
                self.dpi = hi(wp);
                self.refresh_hz = self.monitorRefreshRate();
                const rc: *const w.RECT = @ptrFromInt(@as(usize, @bitCast(lp)));
                _ = w.SetWindowPos(hwnd, null, rc.left, rc.top, rc.right - rc.left, rc.bottom - rc.top, w.SWP_NOZORDER | w.SWP_NOACTIVATE);
                self.send(.{ .dpi_change = self.dpi });
            },
            w.WM_ENTERSIZEMOVE => self.in_live_resize = true,
            w.WM_EXITSIZEMOVE => {
                self.in_live_resize = false;
                self.send(.{ .resize = self.size() });
            },
            w.WM_SIZE => self.send(.{ .resize = self.size() }),
            w.WM_MOVE => self.send(.move),
            w.WM_DISPLAYCHANGE => self.refresh_hz = self.monitorRefreshRate(),
            w.WM_WINDOWPOSCHANGED => {
                const monitor = w.MonitorFromWindow(hwnd, w.MONITOR_DEFAULTTONEAREST);
                if (self.monitor != monitor) {
                    self.monitor = monitor;
                    self.refresh_hz = self.monitorRefreshRate();
                }
                // DefWindowProc delivers WM_SIZE and WM_MOVE for this change.
                return w.DefWindowProcW(hwnd, msg, wp, lp);
            },
            w.WM_MOUSEMOVE => {
                if (!self.tracking) {
                    var track = w.TRACKMOUSEEVENT{ .cbSize = @sizeOf(w.TRACKMOUSEEVENT), .dwFlags = w.TME_LEAVE, .hwndTrack = hwnd };
                    self.tracking = w.TrackMouseEvent(&track) != 0;
                }
                self.send(.{ .pointer_move = point(lp) });
            },
            w.WM_MOUSELEAVE => {
                self.tracking = false;
                self.send(.pointer_leave);
            },
            w.WM_LBUTTONDOWN, w.WM_LBUTTONDBLCLK, w.WM_LBUTTONUP, w.WM_RBUTTONDOWN, w.WM_RBUTTONUP, w.WM_MBUTTONDOWN, w.WM_MBUTTONUP, w.WM_XBUTTONDOWN, w.WM_XBUTTONUP => {
                const down = msg == w.WM_LBUTTONDOWN or msg == w.WM_LBUTTONDBLCLK or msg == w.WM_RBUTTONDOWN or msg == w.WM_MBUTTONDOWN or msg == w.WM_XBUTTONDOWN;
                const b: ui.Button = switch (msg) {
                    w.WM_LBUTTONDOWN, w.WM_LBUTTONDBLCLK, w.WM_LBUTTONUP => .left,
                    w.WM_RBUTTONDOWN, w.WM_RBUTTONUP => .right,
                    w.WM_MBUTTONDOWN, w.WM_MBUTTONUP => .middle,
                    else => if (hi(wp) == 1) .x1 else .x2,
                };
                const mask = @as(u8, 1) << @backingInt(b);
                if (down) {
                    _ = w.SetCapture(hwnd);
                    self.pressed_buttons |= mask;
                } else {
                    self.pressed_buttons &= ~mask;
                    if (self.pressed_buttons == 0) _ = w.ReleaseCapture();
                }
                const p = ui.Pointer{ .at = point(lp), .button = b };
                self.send(if (down) .{ .pointer_down = p } else .{ .pointer_up = p });
            },
            w.WM_CAPTURECHANGED => self.pressed_buttons = 0,
            w.WM_MOUSEWHEEL, w.WM_MOUSEHWHEEL => {
                const pt = point(lp);
                var pos = w.POINT{ .x = pt.x, .y = pt.y };
                _ = w.ScreenToClient(hwnd, &pos);
                const delta = @as(f32, @floatFromInt(signed(hi(wp)))) / 120;
                self.send(.{ .scroll = .{ .at = .{ .x = pos.x, .y = pos.y }, .dx = if (msg == w.WM_MOUSEHWHEEL) delta else 0, .dy = if (msg == w.WM_MOUSEWHEEL) delta else 0 } });
            },
            w.WM_KEYDOWN, w.WM_KEYUP, w.WM_SYSKEYDOWN, w.WM_SYSKEYUP => {
                const k = ui.Key{
                    .code = @truncate(wp),
                    .scan = @truncate(hi(lp)),
                    .extended = (hi(lp) & 256) != 0,
                    .repeated = (hi(lp) & 0x4000) != 0,
                    .shift = pressed(w.VK_SHIFT),
                    .ctrl = pressed(w.VK_CONTROL),
                    .alt = pressed(w.VK_MENU),
                    .super = pressed(w.VK_LWIN) or pressed(w.VK_RWIN),
                };
                self.send(if (msg == w.WM_KEYDOWN or msg == w.WM_SYSKEYDOWN) .{ .key_down = k } else .{ .key_up = k });
                return w.DefWindowProcW(hwnd, msg, wp, lp);
            },
            w.WM_CHAR => self.character(lo(wp)),
            w.WM_IME_SETCONTEXT => return w.DefWindowProcW(hwnd, msg, wp, lp & ~@as(i64, 0x80000000)),
            w.WM_IME_STARTCOMPOSITION => {
                if (self.caret) |last| {
                    self.caret = null;
                    self.setImeCaretRect(last[0], last[1], last[2]);
                }
                self.send(.{ .ime_composition = .{ .text = "", .caret = 0 } });
            },
            w.WM_IME_COMPOSITION => self.composition(lp) catch {},
            w.WM_IME_ENDCOMPOSITION => self.send(.ime_end),
            w.WM_SETFOCUS, w.WM_KILLFOCUS => {
                self.high = 0;
                self.send(.{ .focus_change = msg == w.WM_SETFOCUS });
            },
            w.WM_DROPFILES => self.drop(@ptrFromInt(wp)) catch {},
            w.WM_CLOSE => self.send(.close_requested),
            w.WM_SETTINGCHANGE, w.WM_THEMECHANGED => {
                self.appearance_changed = true;
                self.send(.wake);
            },
            w.WM_APP + 1 => self.send(.wake),
            w.WM_ERASEBKGND => return 1,
            w.WM_PAINT => {
                var ps: w.PAINTSTRUCT = .{};
                _ = w.BeginPaint(hwnd, &ps);
                _ = w.EndPaint(hwnd, &ps);
                self.send(.wake);
            },
            w.WM_SETCURSOR => {
                if (lo(lp) == w.HTCLIENT) {
                    self.setCursor(self.cursor);
                    return 1;
                }
                return w.DefWindowProcW(hwnd, msg, wp, lp);
            },
            else => return w.DefWindowProcW(hwnd, msg, wp, lp),
        }
        return 0;
    }
};

test "Win32 UTF-16, composition lifecycle, wheel and posted wake dispatch" {
    const Probe = struct {
        text: [32]u8 = undefined,
        length: usize = 0,
        started: bool = false,
        ended: bool = false,
        woke: bool = false,
        dx: f32 = 0,
        fn onEvent(ctx: *anyopaque, event: ui.Event) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            switch (event) {
                .text_input => |buf| {
                    if (self.length + buf.len <= self.text.len) {
                        @memcpy(self.text[self.length..][0..buf.len], buf);
                        self.length += buf.len;
                    }
                },
                .ime_composition => |c| self.started = c.text.len == 0 and c.caret == 0,
                .ime_end => self.ended = true,
                .wake => self.woke = true,
                .scroll => |v| self.dx = v.dx,
                else => {},
            }
        }
    };
    var probe = Probe{};
    var window: Window = undefined;
    try window.open(&probe, Probe.onEvent, true);
    defer window.close();
    window.pump();
    for (wide("你好😀")) |ch| _ = w.SendMessageW(window.hwnd, w.WM_CHAR, ch, 0);
    window.setImeCaretRect(10, 24, 17);
    window.setImeCaretRect(10, 24, 17);
    _ = w.SendMessageW(window.hwnd, w.WM_IME_STARTCOMPOSITION, 0, 0);
    _ = w.SendMessageW(window.hwnd, w.WM_IME_ENDCOMPOSITION, 0, 0);
    _ = w.SendMessageW(window.hwnd, w.WM_MOUSEHWHEEL, 120 << 16, 0);
    probe.woke = false;
    window.postWake();
    window.pump();
    try std.testing.expectEqualStrings("你好😀", probe.text[0..probe.length]);
    try std.testing.expect(probe.started and probe.ended and probe.woke and probe.dx == 1);
    const write_fn: *const fn (*Window, []const u8) anyerror!void = Window.clipboardWrite;
    const read_fn: *const fn (*Window, std.mem.Allocator) anyerror![]u8 = Window.clipboardRead;
    std.mem.doNotOptimizeAway(write_fn);
    std.mem.doNotOptimizeAway(read_fn);
}

test "Native non-client hit testing follows painted exclusions and modal ownership" {
    const Probe = struct {
        fn event(_: *anyopaque, _: ui.Event) void {}
        fn hit(window: *Window, x: i32, y: i32) !w.LRESULT {
            var pt = w.POINT{ .x = ui.pixels(x, window.dpi), .y = ui.pixels(y, window.dpi) };
            if (w.ClientToScreen(window.hwnd, &pt) == 0) return error.WindowCoordinates;
            const point_bits: u32 = (@as(u32, @as(u16, @truncate(@as(u32, @bitCast(pt.y))))) << 16) | @as(u16, @truncate(@as(u32, @bitCast(pt.x))));
            return w.SendMessageW(window.hwnd, w.WM_NCHITTEST, 0, @intCast(point_bits));
        }
    };
    var marker: u8 = 0;
    var window: Window = undefined;
    try window.open(&marker, Probe.event, true);
    defer window.close();
    window.caption_buttons_width = 0;
    window.caption_exclusions = &.{.{ .x = 120, .y = 5, .w = 80, .h = 30 }};
    try std.testing.expectEqual(@as(w.LRESULT, w.HTCLIENT), try Probe.hit(&window, 140, 20));
    try std.testing.expectEqual(@as(w.LRESULT, w.HTCAPTION), try Probe.hit(&window, 240, 20));
    window.modal = true;
    try std.testing.expectEqual(@as(w.LRESULT, w.HTCLIENT), try Probe.hit(&window, 240, 20));
    try std.testing.expectEqual(@as(w.LRESULT, w.HTTOPLEFT), try Probe.hit(&window, 2, 2));
}
