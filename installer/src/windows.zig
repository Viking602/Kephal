const std = @import("std");
const w = @import("win32");
const archive = @import("main.zig");
const sys = @import("system.zig");
const files = @import("files.zig");
const Options = archive.Options;
const wide = std.unicode.utf8ToUtf16LeStringLiteral;
const Allocator = std.mem.Allocator;
const title = wide(sys.app ++ " 安装程序");
const join = std.fs.path.join;

const Setup = struct {
    a: Allocator,
    io: std.Io,
    exe: []const u8,
    opts: Options,
    shell: sys.Shell,
    dir: []const u8,
    hwnd: w.HWND = null,
    percent: usize = 0,
    shortcut_failed: bool = false,

    fn install(s: *Setup) !void {
        try files.install(s.a, s.io, s.exe, s.dir, s.shell, s.hwnd, s.opts.silent, progress);
        progress(98, "");
        if (!s.opts.no_shortcuts) s.shell.shortcuts(s.a, s.dir, false) catch {
            s.shortcut_failed = true;
        };
        progress(100, "");
    }

    fn prompt(s: *Setup, bytes: u64) ![]const u8 {
        const upgrade = try sys.installed(s.a, s.dir);
        return std.fmt.allocPrint(s.a, "即将安装 " ++ sys.app ++ "（含内置 Chromium 浏览器引擎，约 {d} MB）。\r\n\r\n" ++
            "{s}\r\n{s}\r\n\r\n" ++
            "• 点击「是」{s}\r\n" ++
            "• 点击「否」选择其他安装目录\r\n" ++
            "• 点击「取消」退出安装", .{
            @max(1, (bytes + (1 << 19)) >> 20),
            if (upgrade) "已检测到旧版，覆盖安装将保留会话和设置。" else "默认安装目录",
            s.dir,
            if (upgrade) "覆盖安装到此目录" else "立即安装到此目录",
        });
    }

    fn confirm(s: *Setup, bytes: u64) !bool {
        const text = try sys.toWide(s.a, try s.prompt(bytes));
        switch (w.MessageBoxW(null, text, title, w.MB_YESNOCANCEL | w.MB_ICONQUESTION)) {
            w.IDYES => return true,
            w.IDNO => return s.browse(),
            w.IDCANCEL => return false,
            else => return error.DialogCreationFailed,
        }
    }

    fn browse(s: *Setup) !bool {
        var display: [w.MAX_PATH]u16 = undefined;
        var info = w.BROWSEINFOW{
            .pszDisplayName = &display,
            .lpszTitle = wide("选择 " ++ sys.app ++ " 安装目录"),
            .ulFlags = w.BIF_RETURNONLYFSDIRS | w.BIF_NEWDIALOGSTYLE | w.BIF_EDITBOX,
        };
        const pidl = w.SHBrowseForFolderW(&info) orelse return false;
        defer w.CoTaskMemFree(pidl);
        var buf: [w.MAX_PATH]u16 = undefined;
        if (w.SHGetPathFromIDListW(pidl, &buf) == 0) return error.InvalidDirectory;
        const selected = try std.unicode.utf16LeToUtf8Alloc(s.a, std.mem.sliceTo(&buf, 0));
        const candidate = if (std.ascii.eqlIgnoreCase(std.fs.path.basename(selected), sys.app) or try sys.installed(s.a, selected))
            selected
        else
            try join(s.a, &.{ selected, sys.app });
        s.dir = try sys.fullPath(s.a, candidate);
        return true;
    }

    fn installWithProgress(s: *Setup) !void {
        const dialog = try createProgressWindow(progressProc);
        s.hwnd = dialog;
        s.percent = 0;
        defer {
            s.hwnd = null;
            _ = w.DestroyWindow(dialog);
        }
        const initial = try std.fmt.allocPrint(s.a, "正在校验并安装 " ++ sys.app ++ " 到\r\n{s}", .{s.dir});
        _ = w.SetDlgItemTextW(dialog, 108, try sys.toWide(s.a, initial));
        _ = w.ShowWindow(dialog, w.SW_SHOWNORMAL);
        _ = w.UpdateWindow(dialog);
        try s.installInBackground();
        if (s.shortcut_failed) _ = w.MessageBoxW(dialog, wide("安装已完成，但未能创建快捷方式。可从安装目录启动程序。"), title, w.MB_ICONWARNING);
    }

    fn installInBackground(s: *Setup) !void {
        var job = InstallJob{ .setup = s };
        const thread = try std.Thread.spawn(.{}, InstallJob.run, .{&job});
        pumpUntilDone(thread);
        try job.result;
    }

    fn message(s: *Setup, err: anyerror) void {
        if (err == error.Cancelled) return;
        const hint: []const u8 = switch (err) {
            error.UnrelatedDirectory => "请选择空目录或已有的 " ++ sys.app ++ " 安装目录。",
            error.UnsafeDirectory, error.InvalidDirectory => "请选择有效的安装目录，不能使用链接或重定向目录。",
            error.Sha256Mismatch, error.ZstdDecompressFailed, error.TrailerNotFound => "安装包已损坏，请重新下载安装包。",
            error.ApplicationRunning, error.AccessDenied, error.FileBusy, error.SharingViolation => "请退出目标目录中正在运行的程序，并检查目录写入权限后重试。",
            error.NoSpaceLeft => "请释放磁盘空间后重试。",
            else => "请检查安装目录和可用磁盘空间后重试。",
        };
        const msg = std.fmt.allocPrint(s.a, "{s}失败。\n\n{s}\n{s}\n\n{s}", .{ if (s.opts.uninstall) "卸载" else "安装", hint, s.dir, @errorName(err) }) catch return;
        _ = w.MessageBoxW(s.hwnd, sys.toWide(s.a, msg) catch return, title, w.MB_ICONERROR);
    }
};

// Only the installer thread accesses the setup arena while the dialog pumps
// messages. SendMessage copies the label to the control before returning.
threadlocal var active: ?*Setup = null;

const InstallJob = struct {
    setup: *Setup,
    result: anyerror!void = undefined,

    fn run(job: *InstallJob) void {
        const com = w.CoInitializeEx(null, w.COINIT_APARTMENTTHREADED);
        defer if (com >= 0) w.CoUninitialize();
        active = job.setup;
        defer active = null;
        job.setup.shortcut_failed = false;
        job.result = job.setup.install();
    }
};

// Keep the dialog alive through completion, including rollback. Waiting on
// the thread itself avoids polling and cannot lose a completion message.
fn pumpUntilDone(thread: std.Thread) void {
    const handles = [_]w.HANDLE{thread.getHandle()};
    var quit: ?c_int = null;
    while (true) {
        const result = w.MsgWaitForMultipleObjectsEx(handles.len, &handles, w.INFINITE, w.QS_ALLINPUT, w.MWMO_INPUTAVAILABLE);
        if (result == w.WAIT_OBJECT_0) break;
        if (result == w.WAIT_FAILED and w.WaitForSingleObject(handles[0], 10) == w.WAIT_OBJECT_0) break;
        var msg: w.MSG = undefined;
        while (w.PeekMessageW(&msg, null, 0, 0, w.PM_REMOVE) != 0) {
            if (msg.message == w.WM_QUIT) {
                quit = @bitCast(@as(u32, @truncate(msg.wParam)));
                continue;
            }
            _ = w.TranslateMessage(&msg);
            _ = w.DispatchMessageW(&msg);
        }
    }
    thread.join();
    if (quit) |code| w.PostQuitMessage(code);
}

// MAKEINTRESOURCEW(1) is an integer ID, not an aligned UTF-16 string.
extern "user32" fn LoadIconW(instance: w.HINSTANCE, resource_id: usize) callconv(.winapi) w.HICON;

fn createProgressWindow(proc: w.DLGPROC) !w.HWND {
    var controls = w.INITCOMMONCONTROLSEX{ .dwSize = @sizeOf(w.INITCOMMONCONTROLSEX), .dwICC = w.ICC_PROGRESS_CLASS };
    if (w.InitCommonControlsEx(&controls) == 0) return error.DialogCreationFailed;
    const instance = w.GetModuleHandleW(null);
    const dialog = w.CreateDialogParamW(instance, @ptrFromInt(100), null, proc, 0) orelse return error.DialogCreationFailed;
    _ = w.SetWindowTextW(dialog, title);
    if (LoadIconW(instance, 1)) |icon| {
        _ = w.SendMessageW(dialog, w.WM_SETICON, w.ICON_BIG, @bitCast(@intFromPtr(icon)));
        _ = w.SendMessageW(dialog, w.WM_SETICON, w.ICON_SMALL, @bitCast(@intFromPtr(icon)));
    }
    _ = w.EnableMenuItem(w.GetSystemMenu(dialog, 0), w.SC_CLOSE, w.MF_BYCOMMAND | w.MF_GRAYED);
    _ = w.SendDlgItemMessageW(dialog, 107, w.PBM_SETRANGE32, 0, 100);
    return dialog;
}

fn closeAnswer(hwnd: w.HWND, force: bool, consent: bool) w.INT_PTR {
    if (consent) _ = w.SetDlgItemTextW(hwnd, 108, if (force)
        wide("正在结束剩余的后台进程…\r\n进程退出后将继续安装。")
    else
        wide("正在等待 " ++ sys.app ++ " 退出…\r\n界面和后台服务关闭后将继续安装。"));
    _ = w.SetWindowLongPtrW(hwnd, w.DWLP_MSGRESULT, @intFromBool(consent));
    return 1;
}

fn progressProc(hwnd: w.HWND, msg: w.UINT, param: w.WPARAM, _: w.LPARAM) callconv(.c) w.INT_PTR {
    // Do not tear down the owner of file-in-use prompts in the middle of replacement.
    return switch (msg) {
        w.WM_INITDIALOG, w.WM_CLOSE, w.WM_COMMAND => 1,
        sys.confirm_close_msg => closeAnswer(hwnd, param != 0, sys.confirmClose(hwnd, param != 0)),
        else => 0,
    };
}

fn progress(percent: usize, rel: []const u8) void {
    const s = active orelse return;
    if (s.percent == percent) return;
    s.percent = percent;
    const phase: []const u8 = if (percent < 10) "正在校验安装包" else if (percent < 20) "正在解压安装包" else if (percent < 70) "正在释放文件" else if (percent < 98) "正在更新程序文件" else if (percent < 100) "正在完成安装" else "安装完成";
    const text = std.fmt.allocPrint(s.a, "{s}（{d}%）\r\n{s}", .{ phase, percent, std.fs.path.basename(rel) }) catch return;
    _ = w.SetDlgItemTextW(s.hwnd, 108, sys.toWide(s.a, text) catch return);
    _ = w.SendDlgItemMessageW(s.hwnd, 107, w.PBM_SETPOS, percent, 0);
}

fn targetDir(a: Allocator, shell: sys.Shell, opts: Options, exe: []const u8) ![]const u8 {
    if (opts.dir.len != 0) return sys.fullPath(a, opts.dir);
    const parent = std.fs.path.dirname(exe) orelse return error.InvalidDirectory;
    if (opts.uninstall) return sys.fullPath(a, parent);
    if (try shell.location(a)) |dir| {
        if (try sys.installed(a, dir)) return dir;
    }
    const standard = try join(a, &.{ try sys.knownFolder(a, w.CSIDL_LOCAL_APPDATA), "Programs", sys.app });
    if (try sys.installed(a, standard)) return standard;
    const portable = try join(a, &.{ parent, sys.app });
    if (try sys.installed(a, portable)) return portable;
    return standard;
}

pub fn run(a: Allocator, io: std.Io, exe: []const u8, opts_in: Options) !void {
    var opts = opts_in;
    if (std.ascii.eqlIgnoreCase(std.fs.path.basename(exe), "uninstall.exe")) opts.uninstall = true;
    _ = w.SetProcessDPIAware();
    const com = w.CoInitializeEx(null, w.COINIT_APARTMENTTHREADED);
    defer if (com >= 0) w.CoUninitialize();
    var root: w.HKEY = null;
    if (w.RegOpenCurrentUser(w.KEY_READ | w.KEY_WRITE, &root) != 0) return error.RegistryOpenFailed;
    defer _ = w.RegCloseKey(root);
    const shell = sys.Shell{
        .root = root,
        .desktop = sys.knownFolder(a, w.CSIDL_DESKTOPDIRECTORY) catch "",
        .programs = sys.knownFolder(a, w.CSIDL_PROGRAMS) catch "",
    };
    var s = Setup{ .a = a, .io = io, .exe = exe, .opts = opts, .shell = shell, .dir = opts.dir };
    execute(&s) catch |err| {
        if (!opts.silent) s.message(err);
        return err;
    };
}

fn execute(s: *Setup) !void {
    const a = s.a;
    const opts = s.opts;
    s.dir = try targetDir(a, s.shell, opts, s.exe);
    const mutex = w.CreateMutexW(null, 0, wide("Local\\KephalSetup-" ++ sys.app)) orelse return error.SetupMutexFailed;
    defer _ = w.CloseHandle(mutex);
    if (w.GetLastError() == w.ERROR_ALREADY_EXISTS) return error.AnotherSetupRunning;
    if (opts.uninstall) {
        if (!opts.silent) {
            const text = try std.fmt.allocPrint(a, "确定卸载 {s} 吗？\n\n{s}\n\n会话、设置和自行添加的文件将保留。", .{ sys.app, s.dir });
            if (w.MessageBoxW(null, try sys.toWide(a, text), wide(sys.app ++ " 卸载程序"), w.MB_YESNO | w.MB_ICONQUESTION | w.MB_DEFBUTTON2) != w.IDYES) return;
        }
        files.uninstall(a, s.io, s.dir, s.shell, opts.silent) catch |err| if (err == error.Cancelled) return else return err;
        if (!opts.silent) _ = w.MessageBoxW(null, wide("卸载完成。"), wide(sys.app), w.MB_ICONINFORMATION);
        return files.removeStub(a, s.io, s.dir, s.exe);
    }

    if (opts.silent) {
        try s.install();
    } else {
        const trailer = try archive.readTrailer(s.io, s.exe);
        while (try s.confirm(trailer.uncompressed_bytes)) {
            s.installWithProgress() catch |err| {
                if (err == error.Cancelled) return;
                s.message(err);
                continue;
            };
            break;
        } else return;
    }
    if (!s.opts.no_launch) {
        const target = try sys.toWide(a, try join(a, &.{ s.dir, sys.launcher }));
        if (@intFromPtr(w.ShellExecuteW(null, wide("open"), target, null, try sys.toWide(a, s.dir), w.SW_SHOWNORMAL)) <= 32 and !opts.silent)
            _ = w.MessageBoxW(null, wide("安装已完成。请从安装目录手动启动程序。"), title, w.MB_ICONWARNING);
    }
}

// Lock an executable in the test directory without running application code,
// starting the user's daemon or opening a console.
fn busyFixture(s: *Setup, path: []const u8) !w.HANDLE {
    const cwd = std.Io.Dir.cwd();
    try cwd.deleteFile(s.io, path);
    try cwd.copyFile(try std.process.executablePathAlloc(s.io, s.a), cwd, path, s.io, .{});
    var startup = w.STARTUPINFOW{ .cb = @sizeOf(w.STARTUPINFOW) };
    var child: w.PROCESS_INFORMATION = undefined;
    try std.testing.expect(w.CreateProcessW(try sys.toWide(s.a, path), null, null, null, 0, w.CREATE_SUSPENDED | w.CREATE_NO_WINDOW, null, null, &startup, &child) != 0);
    _ = w.CloseHandle(child.hThread);
    return child.hProcess;
}

fn releaseFixture(handle: w.HANDLE) void {
    if (w.WaitForSingleObject(handle, 0) == w.WAIT_TIMEOUT) {
        _ = w.TerminateProcess(handle, 0);
        _ = w.WaitForSingleObject(handle, 2000);
    }
    _ = w.CloseHandle(handle);
}

// Exercise the real IPC shutdown with two independent installations and
// nondefault data directories. Never use a live user's profile or console.
fn fixtureProcess(a: Allocator, path: []const u8, data: []const u8) !w.HANDLE {
    const args = try std.fmt.allocPrint(a, "\"{s}\" daemon --data-dir \"{s}\"", .{ path, data });
    var startup = w.STARTUPINFOW{ .cb = @sizeOf(w.STARTUPINFOW) };
    var child: w.PROCESS_INFORMATION = undefined;
    if (w.CreateProcessW(try sys.toWide(a, path), try sys.toWide(a, args), null, null, 0, w.CREATE_NO_WINDOW, null, null, &startup, &child) == 0) return error.SpawnFailed;
    _ = w.CloseHandle(child.hThread);
    return child.hProcess;
}

fn startFixtureDaemon(a: Allocator, path: []const u8, data: []const u8) !w.HANDLE {
    const process = try fixtureProcess(a, path, data);
    errdefer releaseFixture(process);
    for (0..50) |_| {
        if (w.WaitForSingleObject(process, 50) != w.WAIT_TIMEOUT) return error.DaemonExited;
        if (sys.daemonPipe(process)) |pipe| {
            _ = w.CloseHandle(pipe);
            return process;
        }
    }
    return error.DaemonDidNotStart;
}

test "one confirmation shuts down only the selected daemon, even with custom data directories" {
    const t = std.testing;
    const source = t.environ.getWindows(wide("KEPHAL_TEST_DAEMON")) orelse return;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const cwd = std.Io.Dir.cwd();
    const dir = try join(a, &.{ base, "升级目标" });
    try cwd.createDirPath(io, dir);
    const target = try join(a, &.{ dir, sys.launcher });
    const other = try join(a, &.{ base, sys.launcher });
    try cwd.copyFile(try std.unicode.utf16LeToUtf8Alloc(a, source), cwd, target, io, .{});
    try cwd.copyFile(target, cwd, other, io, .{});
    const first = try startFixtureDaemon(a, target, try join(a, &.{ base, "profile 1" }));
    defer releaseFixture(first);
    const second = try startFixtureDaemon(a, other, try join(a, &.{ base, "profile 2" }));
    defer releaseFixture(second);

    const Probe = struct {
        var allow = false;
        var prompts: u32 = 0;
        fn proc(hwnd: w.HWND, msg: w.UINT, param: w.WPARAM, lp: w.LPARAM) callconv(.c) w.INT_PTR {
            if (msg == sys.confirm_close_msg) {
                prompts += 1;
                return closeAnswer(hwnd, param != 0, allow and param == 0);
            }
            return progressProc(hwnd, msg, param, lp);
        }
    };
    const dialog = try createProgressWindow(Probe.proc);
    defer _ = w.DestroyWindow(dialog);
    try t.expectError(error.Cancelled, sys.closeApps(a, dir, dialog, false));
    try t.expect(w.WaitForSingleObject(first, 0) == w.WAIT_TIMEOUT);
    Probe.allow = true;
    try sys.closeApps(a, dir, dialog, false);
    try t.expectEqual(2, Probe.prompts);
    try t.expect(w.WaitForSingleObject(first, 0) == w.WAIT_OBJECT_0);
    try t.expect(w.WaitForSingleObject(second, 0) == w.WAIT_TIMEOUT);
    try sys.closeApps(a, base, dialog, false);
    try t.expectEqual(3, Probe.prompts);
    std.debug.print("Setup: two isolated daemon exits, no force prompt and no cross-install shutdown\n", .{});
}

// Run the real installer with a hidden progress dialog. Only the answers to
// its two prompts are scripted, so this also exercises cross-thread replies.
fn checkBusyUpgrade(setup: *Setup, old: []const u8) !void {
    const t = std.testing;
    const Probe = struct {
        var ticks: usize = 0;
        var prompts: usize = 0;
        var allow_force = false;
        var exit_during_wait: w.HANDLE = null;
        fn proc(hwnd: w.HWND, msg: w.UINT, param: w.WPARAM, lp: w.LPARAM) callconv(.c) w.INT_PTR {
            if (msg == sys.confirm_close_msg) {
                prompts += 1;
                if (param == 0) {
                    _ = w.SetTimer(hwnd, 1, 50, null);
                } else {
                    _ = w.KillTimer(hwnd, 1);
                }
                return closeAnswer(hwnd, param != 0, param == 0 or allow_force);
            }
            if (msg == w.WM_TIMER and param == 1) {
                ticks += 1;
                if (exit_during_wait) |child| {
                    _ = w.TerminateProcess(child, 0);
                    exit_during_wait = null;
                    _ = w.KillTimer(hwnd, 1);
                }
            }
            return progressProc(hwnd, msg, param, lp);
        }
    };
    const a = setup.a;
    const child = try busyFixture(setup, old);
    defer releaseFixture(child);

    try t.expectError(error.ApplicationRunning, setup.install());
    var interactive = setup.*;
    interactive.opts.silent = false;
    interactive.hwnd = try createProgressWindow(Probe.proc);
    defer _ = w.DestroyWindow(interactive.hwnd);
    try t.expectError(error.Cancelled, interactive.installInBackground());
    try t.expectEqual(2, Probe.prompts);
    try t.expect(Probe.ticks >= 10);
    try t.expect(w.WaitForSingleObject(child, 0) == w.WAIT_TIMEOUT);
    var label: [128]u16 = undefined;
    const n = w.GetDlgItemTextW(interactive.hwnd, 108, &label, label.len);
    try t.expect(std.mem.startsWith(u8, try std.unicode.utf16LeToUtf8Alloc(a, label[0..n]), "正在等待 " ++ sys.app));

    // The process exits within the grace period. Don't ask to force it.
    Probe.exit_during_wait = child;
    try interactive.installInBackground();
    try t.expectEqual(3, Probe.prompts);
    try t.expect(w.WaitForSingleObject(child, 0) == w.WAIT_OBJECT_0);

    const launcher = try busyFixture(setup, old);
    defer releaseFixture(launcher);
    const gui = try busyFixture(setup, try join(a, &.{ setup.dir, sys.gui }));
    defer releaseFixture(gui);
    Probe.allow_force = true;
    try interactive.installInBackground();
    try t.expectEqual(5, Probe.prompts);
    try t.expect(w.WaitForSingleObject(launcher, 0) == w.WAIT_OBJECT_0);
    try t.expect(w.WaitForSingleObject(gui, 0) == w.WAIT_OBJECT_0);
    try t.expectEqual(100, w.SendDlgItemMessageW(interactive.hwnd, 107, w.PBM_GETPOS, 0, 0));
}

test "Windows upgrade detects a main-branch install, rolls back busy files, registers shortcuts and preserves user files" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = t.io;
    const cwd = std.Io.Dir.cwd();
    var temp = t.tmpDir(.{});
    defer temp.cleanup();
    const base = try temp.dir.realPathFileAlloc(io, ".", a);
    const dir = try join(a, &.{ base, "旧安装 Kephal" });
    const src = try join(a, &.{ base, "stage" });
    const desktop = try join(a, &.{ base, "Desktop" });
    const programs = try join(a, &.{ base, "Programs" });
    for ([_][]const u8{ dir, src, desktop, programs }) |path| try cwd.createDirPath(io, path);

    // An isolated key tree and shortcut folders, never the actual app registration.
    var root: w.HKEY = null;
    try t.expect(w.RegOpenCurrentUser(w.KEY_READ | w.KEY_WRITE, &root) == 0);
    defer _ = w.RegCloseKey(root);
    var nonce: [12]u8 = undefined;
    io.random(&nonce);
    const key = try sys.toWide(a, "Software\\KephalSetupTest-" ++ std.fmt.bytesToHex(nonce, .lower));
    var sandbox: w.HKEY = null;
    var disposition: u32 = 0;
    try t.expect(w.RegCreateKeyExW(root, key, 0, null, 0, w.KEY_ALL_ACCESS, null, &sandbox, &disposition) == 0);
    try t.expect(disposition == w.REG_CREATED_NEW_KEY);
    defer _ = w.RegDeleteTreeW(root, key);
    defer _ = w.RegCloseKey(sandbox);
    const shell = sys.Shell{ .root = sandbox, .desktop = desktop, .programs = programs };
    const com = w.CoInitializeEx(null, w.COINIT_APARTMENTTHREADED);
    defer if (com >= 0) w.CoUninitialize();

    const stub = try join(a, &.{ base, "stub" });
    const exe = try join(a, &.{ base, "setup.exe" });
    const old = try join(a, &.{ dir, sys.launcher });
    const user = try join(a, &.{ dir, "preferences.json" });
    const uninstall = try join(a, &.{ dir, "uninstall.exe" });
    try cwd.writeFile(io, .{ .sub_path = stub, .data = "MZ-Test" });
    try cwd.writeFile(io, .{ .sub_path = old, .data = "previous version" });
    try cwd.writeFile(io, .{ .sub_path = user, .data = "keep me" });
    try cwd.writeFile(io, .{ .sub_path = uninstall, .data = "previous uninstaller" });
    try shell.register(a, dir, 100);
    try t.expectEqualStrings(dir, try targetDir(a, shell, .{}, exe));
    try t.expectEqualStrings(src, try targetDir(a, shell, .{ .dir = src }, exe));
    const payload = [_][]const u8{ sys.launcher, sys.gui, "obsolete.dll" };
    for (payload) |file| try cwd.writeFile(io, .{ .sub_path = try join(a, &.{ src, file }), .data = "new version" });
    const packed_info = try archive.pack(t.allocator, io, stub, src, exe);
    var setup = Setup{ .a = a, .io = io, .dir = dir, .shell = shell, .opts = .{ .silent = true, .no_launch = true }, .exe = exe };
    {
        const trailer = try archive.readTrailer(io, exe);
        try t.expectEqual(packed_info.raw, trailer.uncompressed_bytes);
        const prompt = try setup.prompt(445 << 20);
        for ([_][]const u8{ "445 MB", "覆盖安装", dir, "「是」", "「否」", "「取消」" }) |part| {
            try t.expect(std.mem.indexOf(u8, prompt, part) != null);
        }
        var fresh = setup;
        fresh.dir = try join(a, &.{ base, "new folder" });
        const new_prompt = try fresh.prompt(445 << 20);
        try t.expect(std.mem.indexOf(u8, new_prompt, "立即安装") != null);
        try t.expect(std.mem.indexOf(u8, new_prompt, "覆盖安装") == null);

        const dialog = try createProgressWindow(progressProc);
        defer _ = w.DestroyWindow(dialog);
        try t.expect(w.IsWindowVisible(dialog) == 0);
        try t.expect(w.GetDlgItem(dialog, w.IDOK) == null);
        setup.hwnd = dialog;
        active = &setup;
        defer active = null;
        progress(45, "browser/locales/zh-CN.pak");
        var label: [128]u16 = undefined;
        const n = w.GetDlgItemTextW(dialog, 108, &label, label.len);
        try t.expectEqualStrings("正在释放文件（45%）\r\nzh-CN.pak", try std.unicode.utf16LeToUtf8Alloc(a, label[0..n]));
        try t.expectEqual(45, w.SendDlgItemMessageW(dialog, 107, w.PBM_GETPOS, 0, 0));
        _ = w.SendMessageW(dialog, w.WM_CLOSE, 0, 0);
        try t.expect(w.IsWindow(dialog) != 0);
    }
    setup.hwnd = null;
    {
        // The last file is locked. Everything already replaced must be restored.
        const lock = w.CreateFileW(try sys.toWide(a, uninstall), w.GENERIC_READ, w.FILE_SHARE_READ, null, w.OPEN_EXISTING, 0, null);
        try t.expect(lock != w.INVALID_HANDLE_VALUE);
        defer _ = w.CloseHandle(lock);
        if (setup.install()) |_| return error.ExpectedSharingViolation else |_| {}
        try t.expectEqualStrings("previous version", try cwd.readFileAlloc(io, old, a, .limited(1024)));
        try t.expect(try sys.attributes(a, try join(a, &.{ dir, sys.gui })) == null);
    }
    try checkBusyUpgrade(&setup, old);
    try t.expectEqualStrings("new version", try cwd.readFileAlloc(io, old, a, .limited(1024)));
    try t.expectEqualStrings("MZ-Test", try cwd.readFileAlloc(io, uninstall, a, .limited(1024)));
    for ([_][]const u8{ desktop, programs }) |path| {
        const lnk = try join(a, &.{ path, sys.app ++ ".lnk" });
        try t.expect(try sys.attributes(a, lnk) != null);
        const got_aumid = (try sys.readShortcutAumidAlloc(a, lnk)).?;
        try t.expectEqualStrings(sys.aumid, got_aumid);
    }
    {
        var disp_buf: [128]u16 = undefined;
        var disp_size: u32 = @sizeOf(@TypeOf(disp_buf));
        try t.expectEqual(@as(c_long, 0), w.RegGetValueW(sandbox, sys.aumid_key_path, wide("DisplayName"), w.RRF_RT_REG_SZ, null, &disp_buf, &disp_size));
        try t.expectEqualStrings(sys.app, try std.unicode.utf16LeToUtf8Alloc(a, std.mem.sliceTo(&disp_buf, 0)));
        var show_settings: u32 = 0;
        var show_size: u32 = @sizeOf(u32);
        try t.expectEqual(@as(c_long, 0), w.RegGetValueW(sandbox, sys.aumid_key_path, wide("ShowInSettings"), w.RRF_RT_REG_DWORD, null, &show_settings, &show_size));
        try t.expectEqual(@as(u32, 1), show_settings);
    }
    // Previous manifests can spell an existing file with a different
    // case. It must not also be removed as an obsolete file after upgrade.
    const inventory = try join(a, &.{ dir, ".kephal-files" });
    const old_manifest = try cwd.readFileAlloc(io, inventory, a, .limited(1024));
    try cwd.writeFile(io, .{ .sub_path = inventory, .data = try std.ascii.allocUpperString(a, old_manifest) });
    try cwd.deleteFile(io, try join(a, &.{ src, "obsolete.dll" }));
    _ = try @import("main.zig").pack(t.allocator, io, stub, src, exe);
    try execute(&setup);
    try t.expect(try sys.attributes(a, try join(a, &.{ dir, "obsolete.dll" })) == null);
    try t.expectEqualStrings("new version", try cwd.readFileAlloc(io, old, a, .limited(1024)));
    try files.uninstall(a, io, dir, shell, true);
    try files.removeStub(a, io, dir, exe);
    try t.expect(try sys.attributes(a, old) == null);
    try t.expect(try shell.location(a) == null);
    {
        var probe_buf: [32]u16 = undefined;
        var probe_size: u32 = @sizeOf(@TypeOf(probe_buf));
        try t.expect(w.RegGetValueW(sandbox, sys.aumid_key_path, wide("DisplayName"), w.RRF_RT_REG_SZ, null, &probe_buf, &probe_size) != 0);
    }
    try t.expectEqualStrings("keep me", try cwd.readFileAlloc(io, user, a, .limited(1024)));
    for ([_][]const u8{ desktop, programs }) |path| try t.expect(try sys.attributes(a, try join(a, &.{ path, sys.app ++ ".lnk" })) == null);

    // Optional release check, using the real installer payload and copies of
    // the original executables under the same isolated Windows shell root.
    if (t.environ.getWindows(wide("KEPHAL_TEST_SETUP"))) |setup_path| {
        setup.exe = try std.unicode.utf16LeToUtf8Alloc(a, setup_path);
        const old_path = t.environ.getWindows(wide("KEPHAL_TEST_PREVIOUS")) orelse return error.MissingPreviousInstallation;
        const previous = try std.unicode.utf16LeToUtf8Alloc(a, old_path);
        for ([_][]const u8{ sys.launcher, "uninstall.exe" }) |file| {
            try cwd.copyFile(try join(a, &.{ previous, file }), cwd, try join(a, &.{ dir, file }), io, .{});
        }
        try shell.register(a, dir, 100);
        try t.expectEqualStrings(dir, try targetDir(a, shell, .{}, setup.exe));
        try execute(&setup);
        const installed_gui = try join(a, &.{ dir, sys.gui });
        const expected_gui = t.environ.getWindows(wide("KEPHAL_TEST_GUI")) orelse return error.MissingGui;
        try t.expectEqualSlices(u8, try cwd.readFileAlloc(io, try std.unicode.utf16LeToUtf8Alloc(a, expected_gui), a, .limited(128 << 20)), try cwd.readFileAlloc(io, installed_gui, a, .limited(128 << 20)));
        try t.expect(try sys.attributes(a, try join(a, &.{ dir, "Kephal Browser Engine", "libcef.dll" })) != null);
        try t.expectEqualStrings("keep me", try cwd.readFileAlloc(io, user, a, .limited(1024)));
        try t.expectEqualStrings(dir, (try shell.location(a)).?);
        try files.uninstall(a, io, dir, shell, true);
        try files.removeStub(a, io, dir, setup.exe);
        try t.expect(try sys.attributes(a, installed_gui) == null);
        try t.expectEqualStrings("keep me", try cwd.readFileAlloc(io, user, a, .limited(1024)));
        std.debug.print("Windows package: legacy executable upgrade, GUI byte comparison, bundled CEF, registration and uninstall passed\n", .{});
    }
}
