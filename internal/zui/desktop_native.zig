const std = @import("std");
const win = @import("win32");
const Window = @import("ui").platform.Window;
const wide = std.unicode.utf8ToUtf16LeStringLiteral;

pub fn clipboardRead(ctx: *anyopaque, a: std.mem.Allocator) ![]u8 {
    const window: *Window = @ptrCast(@alignCast(ctx));
    return window.clipboardRead(a);
}
pub fn clipboardWrite(ctx: *anyopaque, bytes: []const u8) !void {
    const window: *Window = @ptrCast(@alignCast(ctx));
    return window.clipboardWrite(bytes);
}
pub fn selectPath(a: std.mem.Allocator, window: ?*Window, kind: enum { file, directory, new_directory }) !?[]u8 {
    var buffer: [32768]u16 = @splat(0);
    const hwnd = if (window) |wnd| wnd.hwnd else null;
    if (kind == .directory) {
        var info = win.BROWSEINFOW{ .hwndOwner = hwnd, .ulFlags = win.BIF_RETURNONLYFSDIRS | win.BIF_NEWDIALOGSTYLE };
        const pidl = win.SHBrowseForFolderW(&info) orelse return null;
        defer win.CoTaskMemFree(pidl);
        if (win.SHGetPathFromIDListW(pidl, &buffer) == 0) return error.InvalidFolder;
    } else {
        var dialog = win.OPENFILENAMEW{ .lStructSize = @sizeOf(win.OPENFILENAMEW), .hwndOwner = hwnd, .lpstrFile = &buffer, .nMaxFile = buffer.len, .Flags = win.OFN_NOCHANGEDIR | win.OFN_PATHMUSTEXIST };
        if (kind == .new_directory) {
            dialog.lpstrTitle = wide("New project folder");
            if (win.GetSaveFileNameW(&dialog) == 0) return null;
        } else {
            dialog.Flags |= win.OFN_FILEMUSTEXIST;
            if (win.GetOpenFileNameW(&dialog) == 0) return null;
        }
    }
    return try std.unicode.utf16LeToUtf8Alloc(a, std.mem.sliceTo(&buffer, 0));
}
pub fn openLink(a: std.mem.Allocator, url: []const u8) !void {
    if (!std.ascii.startsWithIgnoreCase(url, "https://") and !std.ascii.startsWithIgnoreCase(url, "http://")) return error.UnsupportedLink;
    const path = try std.unicode.utf8ToUtf16LeAllocZ(a, url);
    defer a.free(path);
    if (@intFromPtr(win.ShellExecuteW(null, wide("open"), path, null, null, win.SW_SHOWNORMAL)) <= 32) return error.OpenLinkFailed;
}
pub fn systemDark() bool {
    return @import("ui").platform_win32.systemPrefersDark();
}
