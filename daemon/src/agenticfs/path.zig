const std = @import("std");
const builtin = @import("builtin");
const workspace = @import("../workspace/workspace.zig");
const A = std.mem.Allocator;
const Str = []const u8;
const Dir = std.Io.Dir;
pub const io = workspace.sharedProcIo;
pub const hash = workspace.sha256Hex;
pub const windows = builtin.os.tag == .windows;
pub const private_dir: Dir.Permissions = if (windows) .default_dir else .fromMode(0o700);
pub const private_file: Dir.Permissions = if (windows) .default_file else .fromMode(0o600);

pub fn eq(x: Str, y: Str) bool {
    return std.mem.eql(u8, x, y);
}

pub fn join(a: A, x: Str, y: Str) !Str {
    return std.fs.path.join(a, &.{ x, y });
}

pub fn canonical(a: A, path: Str) !Str {
    if (path.len == 0 or !std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidProjectRoot;
    return Dir.realPathFileAbsoluteAlloc(io(), path, a);
}

/// Resolve an existing prefix even when a project has not yet allocated
/// its directory or a fully copied source has since been removed.
pub fn prospective(a: A, path: Str) !Str {
    if (!std.fs.path.isAbsolute(path)) return error.InvalidProjectRoot;
    var head = path;
    while (true) {
        const prefix = canonical(a, head) catch |err| switch (err) {
            error.FileNotFound => {
                const parent_dir = std.fs.path.dirname(head) orelse return error.InvalidProjectRoot;
                if (parent_dir.len >= head.len) return error.InvalidProjectRoot;
                head = parent_dir;
                continue;
            },
            else => return err,
        };
        if (head.len == path.len) return prefix;
        const tail = std.mem.trimStart(u8, path[head.len..], if (windows) "/\\" else "/");
        return std.fs.path.resolve(a, &.{ prefix, tail });
    }
}

/// Paths provided by native sessions may use aliases such as /tmp on macOS.
/// Compare the filesystem's canonical name when coordinating these writers.
fn leasePath(path: Str, buf: []u8) Str {
    if (!std.fs.path.isAbsolute(path)) return path;
    const len = Dir.realPathFileAbsolute(io(), path, buf) catch return path;
    return buf[0..len];
}

pub fn leaseKey(path: Str) [64]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    return hash(leasePath(path, &buf));
}

pub fn usesDirectory(root: Str, path: Str) bool {
    if (within(root, path)) return true;
    var parent_buf: [std.fs.max_path_bytes]u8 = undefined;
    var child_buf: [std.fs.max_path_bytes]u8 = undefined;
    return within(leasePath(root, &parent_buf), leasePath(path, &child_buf));
}

pub fn digest(a: A, bytes: Str) !Str {
    return a.dupe(u8, &hash(bytes));
}

pub fn signature(a: A, value: anytype) !Str {
    const encoded = try std.json.Stringify.valueAlloc(a, value, .{});
    defer a.free(encoded);
    return digest(a, encoded);
}

pub fn newId(a: A) !Str {
    var bytes: [16]u8 = undefined;
    try io().randomSecure(&bytes);
    return a.dupe(u8, &std.fmt.bytesToHex(bytes, .lower));
}

/// Keep temporary siblings out of the published ID namespace. Appending a
/// nonce to a 64-byte ID can exceed the Windows working directory limit
/// before Git has a chance to apply core.longpaths.
pub fn stagingPath(a: A, destination: Str) !Str {
    const parent_dir = std.fs.path.dirname(destination) orelse return error.InvalidProjectRoot;
    var nonce: [16]u8 = undefined;
    try io().randomSecure(&nonce);
    return join(a, parent_dir, &(".preparing-".* ++ std.fmt.bytesToHex(nonce, .lower)));
}

/// A project owner can wait. Inventory must neither wait nor create a lock,
/// and a writer holding a different project must report contention immediately.
pub fn acquireLock(dir: Dir, name: Str, mode: enum { owner, inventory, writer }) !std.Io.File {
    const file = while (true) {
        break dir.openFile(io(), name, .{
            .mode = .read_write,
            .follow_symlinks = false,
            .lock = .exclusive,
            .lock_nonblocking = mode != .owner,
        }) catch |err| {
            if (mode == .inventory) return err;
            if (err != error.FileNotFound) return if (mode == .writer) error.WorkspaceBusy else err;
            break dir.createFile(io(), name, .{
                .read = true, // Windows needs read access for stat on a new handle.
                .exclusive = true,
                .lock = .exclusive,
                .lock_nonblocking = mode == .writer,
                .permissions = private_file,
            }) catch |create_err| {
                if (create_err != error.PathAlreadyExists) return create_err;
                if (mode == .writer) return error.WorkspaceBusy;
                continue;
            };
        };
    };
    errdefer file.close(io());
    const st = try file.stat(io());
    if (st.kind != .file or st.nlink != 1) return error.InvalidProjectRoot;
    return file;
}

pub fn exists(path: Str) !bool {
    _ = Dir.cwd().statFile(io(), path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

pub fn inode(path: Str) !u64 {
    const st = try Dir.cwd().statFile(io(), path, .{ .follow_symlinks = false });
    if (st.kind != .directory) return error.InvalidProjectRoot;
    return @intCast(st.inode);
}

pub fn within(root: Str, path: Str) bool {
    if (root.len == 0 or path.len < root.len) return false;
    if (if (windows) !std.ascii.eqlIgnoreCase(root, path[0..root.len]) else !eq(root, path[0..root.len])) return false;
    return path.len == root.len or std.fs.path.isSep(root[root.len - 1]) or std.fs.path.isSep(path[root.len]);
}

/// Use a portable, unambiguous path subset. Project paths are always relative,
/// UTF-8 and slash separated, even on Windows. Reject aliases before lookup.
pub fn validate(path: Str) !void {
    if (path.len == 0 or path.len > 4096 or std.mem.indexOfAny(u8, path, "\\:*?\"<>|") != null) return error.InvalidAgenticPath;
    const view = std.unicode.Utf8View.init(path) catch return error.InvalidAgenticPath;
    var chars = view.iterator();
    while (chars.nextCodepoint()) |ch| switch (ch) {
        0...31, 127, 0x300...0x36f, 0x200b...0x200f, 0x202a...0x202e, 0x2060...0x206f, 0xfeff => return error.InvalidAgenticPath,
        else => {},
    };
    var it = std.mem.splitScalar(u8, path, '/');
    var depth: usize = 0;
    while (it.next()) |part| {
        depth += 1;
        if (depth > 128 or part.len == 0 or part.len > 255 or std.mem.indexOfScalar(u8, ". ", part[part.len - 1]) != null)
            return error.InvalidAgenticPath;
        if (std.ascii.eqlIgnoreCase(part, ".git") or std.ascii.startsWithIgnoreCase(part, "git~")) return error.InvalidAgenticPath;
        const stem = part[0 .. std.mem.indexOfScalar(u8, part, '.') orelse part.len];
        for ([_]Str{ "con", "prn", "aux", "nul", "conin$", "conout$" }) |device| if (std.ascii.eqlIgnoreCase(stem, device))
            return error.InvalidAgenticPath;
        if (stem.len == 4 and std.ascii.isDigit(stem[3]) and (std.ascii.eqlIgnoreCase(stem[0..3], "com") or std.ascii.eqlIgnoreCase(stem[0..3], "lpt")))
            return error.InvalidAgenticPath;
    }
}

pub fn validateLink(path: Str, target: Str) !void {
    if (target.len == 0 or target.len > 4096) return error.UnsafeAgenticLink;
    var depth = std.mem.countScalar(u8, path, '/');
    var it = std.mem.splitScalar(u8, target, '/');
    var entered = false;
    while (it.next()) |part| {
        if (eq(part, ".")) continue;
        if (eq(part, "..")) {
            // A component already traversed may itself be a link to an
            // ancestor. Only leading parent steps have a known lower bound.
            if (entered or depth == 0) return error.UnsafeAgenticLink;
            depth -= 1;
        } else {
            validate(part) catch return error.UnsafeAgenticLink;
            entered = true;
        }
    }
}

/// Open each component relative to its pinned parent. Do not resolve a path,
/// check its prefix, and later follow a potentially changed symlink.
pub fn parent(root: Str, path: Str, mode: enum { read, modify, create }) !Dir {
    try validate(path);
    // Linux O_PATH handles cannot be synced. Creation may also need to
    // persist a new entry in any of the intermediate directories.
    const creating = mode == .create;
    const syncable = mode != .read and builtin.os.tag == .linux;
    var it = std.mem.tokenizeScalar(u8, std.fs.path.dirnamePosix(path) orelse "", '/');
    var dir = try Dir.cwd().openDir(io(), root, .{ .follow_symlinks = false, .iterate = syncable and (creating or it.peek() == null) });
    errdefer dir.close(io());
    while (it.next()) |part| {
        if (creating) {
            dir.createDir(io(), part, .default_dir) catch |err| if (err != error.PathAlreadyExists) return err;
            // A previous attempt may have created the directory but failed
            // to sync its parent. Existence alone is not a durability receipt.
            try @import("files.zig").syncDir(dir);
        }
        const next = try dir.openDir(io(), part, .{ .follow_symlinks = false, .iterate = syncable and (creating or it.peek() == null) });
        dir.close(io());
        dir = next;
    }
    return dir;
}
