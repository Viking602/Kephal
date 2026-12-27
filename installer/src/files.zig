//! Stage on the target volume. Only package-owned names are replaced; never
//! rename or recursively delete the user's existing installation directory.
const std = @import("std");
const archive = @import("main.zig");
const sys = @import("system.zig");
const w = @import("win32");
const Allocator = std.mem.Allocator;
const join = std.fs.path.join;
const manifest = ".kephal-files";

// Compare the spellings Windows resolves to the same installed path.
// Keep original spellings for the inventory and all filesystem operations.
fn inventoryKey(a: Allocator, rel: []const u8) ![]const u8 {
    if (!archive.isSafeRelPath(rel) or !std.unicode.wtf8ValidateSlice(rel)) return error.UnsafeArchivePath;
    const wide = try std.unicode.wtf8ToWtf16LeAlloc(a, rel);
    for (wide) |*unit| unit.* = if (unit.* == '/') '\\' else std.os.windows.toUpperWtf16(unit.*);
    return std.mem.sliceAsBytes(wide);
}

const Change = struct {
    dest: []const u8,
    backup: []const u8,
    saved: bool = false,
    placed: bool = false,
};

fn checkDirectory(a: Allocator, dir: []const u8) !void {
    const flags = try sys.attributes(a, dir) orelse return;
    if (flags & w.FILE_ATTRIBUTE_REPARSE_POINT != 0 or flags & w.FILE_ATTRIBUTE_DIRECTORY == 0) return error.UnsafeDirectory;
}

fn checkedPath(a: Allocator, dir: []const u8, rel: []const u8) ![]const u8 {
    if (!archive.isSafeRelPath(rel)) return error.UnsafeArchivePath;
    for (rel, 0..) |ch, i| {
        if (ch == '/' or ch == '\\') try checkDirectory(a, try join(a, &.{ dir, rel[0..i] }));
    }
    const file = try join(a, &.{ dir, rel });
    if (try sys.attributes(a, file)) |flags| {
        if (flags & (w.FILE_ATTRIBUTE_REPARSE_POINT | w.FILE_ATTRIBUTE_DIRECTORY) != 0) return error.UnsafeDirectory;
    }
    return file;
}

fn readManifest(a: Allocator, io: std.Io, dir: []const u8) ![]const u8 {
    const cwd = std.Io.Dir.cwd();
    const file = try checkedPath(a, dir, manifest);
    return cwd.readFileAlloc(io, file, a, .limited(4 << 20)) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return err,
    };
}

fn rollback(io: std.Io, changes: []const Change) bool {
    const cwd = std.Io.Dir.cwd();
    var restored = true;
    var i = changes.len;
    while (i > 0) {
        i -= 1;
        const item = changes[i];
        if (item.placed) cwd.deleteFile(io, item.dest) catch {
            restored = false;
        };
        if (item.saved) cwd.renamePreserve(item.backup, cwd, item.dest, io) catch {
            restored = false;
        };
    }
    return restored;
}

pub fn install(a: Allocator, io: std.Io, exe: []const u8, dir: []const u8, shell: sys.Shell, hwnd: w.HWND, silent: bool, progress: *const fn (usize, []const u8) void) !void {
    const cwd = std.Io.Dir.cwd();
    try checkDirectory(a, dir);
    try cwd.createDirPath(io, dir);
    // Don't adopt an arbitrary non-empty directory as a fresh installation.
    if (!try sys.installed(a, dir)) {
        var target = try cwd.openDir(io, dir, .{ .iterate = true });
        defer target.close(io);
        var entries = target.iterate();
        if (try entries.next(io) != null) return error.UnrelatedDirectory;
    }
    var nonce: [12]u8 = undefined;
    io.random(&nonce);
    const work = try join(a, &.{ dir, ".kephal-setup-" ++ std.fmt.bytesToHex(nonce, .lower) });
    try cwd.createDir(io, work, .default_dir);
    var keep_backup = false;
    defer if (!keep_backup) cwd.deleteTree(io, work) catch {};
    const pending = try join(a, &.{ work, "new" });
    var stage = archive.Staging{ .arena = a, .progress = progress };
    progress(2, "");
    _ = try archive.extract(std.heap.page_allocator, io, exe, pending, &stage);
    if (!try sys.installed(a, pending) or try sys.attributes(a, try join(a, &.{ pending, sys.gui })) == null) return error.WrongPackage;

    const old = try readManifest(a, io, dir);
    var names: std.StringHashMapUnmanaged(void) = .empty;
    try names.put(a, try inventoryKey(a, manifest), {});
    for (stage.files.items) |file| {
        const entry = try names.getOrPut(a, try inventoryKey(a, file));
        if (entry.found_existing) return error.DuplicateArchivePath;
    }
    const inventory = try std.mem.join(a, "\n", stage.files.items);
    try cwd.writeFile(io, .{ .sub_path = try join(a, &.{ pending, manifest }), .data = inventory });
    try stage.files.append(a, manifest);
    const new_count = stage.files.items.len;
    // The previous installer may predate manifests. In that case keep anything
    // that doesn't have a direct replacement in this package.
    var lines = std.mem.tokenizeAny(u8, old, "\r\n");
    while (lines.next()) |rel| {
        const entry = try names.getOrPut(a, try inventoryKey(a, rel));
        if (!entry.found_existing) try stage.files.append(a, rel);
    }
    for (stage.files.items) |rel| _ = try checkedPath(a, dir, rel);
    try sys.closeApps(a, dir, hwnd, silent);
    var changes: std.ArrayList(Change) = .empty;
    try changes.ensureTotalCapacity(a, stage.files.items.len);
    errdefer keep_backup = !rollback(io, changes.items);
    for (stage.files.items, 0..) |rel, i| {
        const dest = try checkedPath(a, dir, rel);
        const backup = try join(a, &.{ work, "old", rel });
        const item = changes.addOneAssumeCapacity();
        item.* = .{ .dest = dest, .backup = backup };
        if (try sys.attributes(a, dest) != null) {
            try cwd.createDirPath(io, std.fs.path.dirname(backup).?);
            try cwd.renamePreserve(dest, cwd, backup, io);
            item.saved = true;
        }
        if (i < new_count) {
            try cwd.createDirPath(io, std.fs.path.dirname(dest).?);
            try cwd.renamePreserve(try join(a, &.{ pending, rel }), cwd, dest, io);
            item.placed = true;
        }
        progress(70 + (i + 1) * 26 / stage.files.items.len, rel);
    }
    try shell.register(a, dir, stage.size);
}

pub fn uninstall(a: Allocator, io: std.Io, dir: []const u8, shell: sys.Shell, silent: bool) !void {
    const cwd = std.Io.Dir.cwd();
    try checkDirectory(a, dir);
    const list = try readManifest(a, io, dir);
    var paths: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.tokenizeAny(u8, list, "\r\n");
    var launcher_present = false;
    while (lines.next()) |rel| {
        if (std.ascii.eqlIgnoreCase(rel, sys.launcher)) launcher_present = true;
        try paths.append(a, try checkedPath(a, dir, rel));
    }
    if (!launcher_present or !std.ascii.eqlIgnoreCase(std.fs.path.basename(paths.items[paths.items.len - 1]), "uninstall.exe")) return error.MissingManifest;
    try sys.closeApps(a, dir, null, silent);
    // Remove only files listed by Setup and directories made empty by this uninstall.
    for (paths.items[0 .. paths.items.len - 1]) |path| {
        cwd.deleteFile(io, path) catch |err| if (err != error.FileNotFound) return err;
        var parent = std.fs.path.dirname(path);
        while (parent) |p| : (parent = std.fs.path.dirname(p)) {
            if (p.len <= dir.len) break;
            cwd.deleteDir(io, p) catch break;
        }
    }
    try shell.unregister(a, dir);
    try cwd.deleteFile(io, try join(a, &.{ dir, manifest }));
}

pub fn removeStub(a: Allocator, io: std.Io, dir: []const u8, exe: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const stub = try join(a, &.{ dir, "uninstall.exe" });
    if (try sys.samePath(a, stub, exe)) {
        // The running image is locked until this process exits. Pass its exact
        // path as data so no user-controlled text is parsed as shell syntax.
        var buf: [w.MAX_PATH]u16 = undefined;
        const n = w.GetSystemDirectoryW(&buf, buf.len);
        if (n == 0 or n >= buf.len) return error.SystemDirectoryUnavailable;
        const system = try std.unicode.utf16LeToUtf8Alloc(a, buf[0..n]);
        const ps = try join(a, &.{ system, "WindowsPowerShell", "v1.0", "powershell.exe" });
        const variable = std.unicode.utf8ToUtf16LeStringLiteral("KEPHAL_UNINSTALL_STUB");
        if (w.SetEnvironmentVariableW(variable, try sys.toWide(a, exe)) == 0) return error.CleanupFailed;
        defer _ = w.SetEnvironmentVariableW(variable, null);
        const cleanup =
            \\$stub = $env:KEPHAL_UNINSTALL_STUB
            \\if ([IO.Path]::GetFileName($stub) -ne 'uninstall.exe') { exit 1 }
            \\$dir = [IO.Path]::GetDirectoryName($stub)
            \\$manifest = [IO.Path]::Combine($dir, '.kephal-files')
            \\for ($i = 0; $i -lt 80; $i++) {
            \\  if ([IO.File]::Exists($manifest)) { exit }
            \\  try { [IO.File]::Delete($stub); break } catch { Start-Sleep -Milliseconds 125 }
            \\}
            \\try { [IO.Directory]::Delete($dir, $false) } catch {}
        ;
        _ = try std.process.spawn(io, .{
            .argv = &.{ ps, "-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden", "-Command", cleanup },
            .cwd = .{ .path = system },
            .create_no_window = true,
        });
        return;
    }
    cwd.deleteFile(io, stub) catch |err| if (err != error.FileNotFound) return err;
    cwd.deleteDir(io, dir) catch {};
}
