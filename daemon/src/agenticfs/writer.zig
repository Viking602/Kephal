//! A project database serializes its own branches. Two project IDs may
//! still point at the same main directory. Coordinate these writers across
//! daemon processes and remember whose journal to consult after a crash.
const std = @import("std");
const fs = @import("path.zig");
const io = fs.io;
const Db = @import("db.zig");
const sync = @import("files.zig").syncDir;
const Dir = std.Io.Dir;
const Str = []const u8;
const Writer = @This();

dir: Dir,
lock: std.Io.File,
marker: Str,

pub fn acquire(db: Db, path: Str) !Writer {
    const project = std.fs.path.basename(db.root);
    const projects = std.fs.path.dirname(db.root) orelse return error.InvalidProjectRoot;
    const home = std.fs.path.dirname(projects) orelse return error.InvalidProjectRoot;
    if (!valid(project) or !fs.eq(std.fs.path.basename(projects), "projects")) return error.InvalidProjectRoot;
    var root = try Dir.cwd().openDir(io(), home, .{ .follow_symlinks = false, .iterate = true });
    defer root.close(io());
    if (root.createDir(io(), "targets", fs.private_dir)) |_| {
        try sync(root);
    } else |err| if (err != error.PathAlreadyExists) return err;
    var dir = try root.openDir(io(), "targets", .{ .follow_symlinks = false, .iterate = true });
    errdefer dir.close(io());
    const key = fs.leaseKey(path);
    const name = try std.mem.concat(db.a, u8, &.{ &key, ".lock" });
    const lock = dir.openFile(io(), name, .{ .mode = .read_write, .follow_symlinks = false, .lock = .exclusive, .lock_nonblocking = true }) catch |err| blk: {
        if (err != error.FileNotFound) return error.WorkspaceBusy;
        break :blk dir.createFile(io(), name, .{ .exclusive = true, .lock = .exclusive, .permissions = fs.private_file }) catch |create_err| {
            if (create_err == error.PathAlreadyExists) return error.WorkspaceBusy;
            return create_err;
        };
    };
    errdefer lock.close(io());
    const stat = try lock.stat(io());
    if (stat.kind != .file or stat.nlink != 1) return error.InvalidProjectRoot;
    const marker = try db.a.dupe(u8, &key);
    const self = Writer{ .dir = dir, .lock = lock, .marker = marker };
    if (dir.openFile(io(), marker, .{ .follow_symlinks = false, .allow_directory = false })) |fd| {
        defer fd.close(io());
        const st = try fd.stat(io());
        var prior: [64]u8 = undefined;
        if (st.kind != .file or st.nlink != 1 or st.size != prior.len or
            try fd.readPositionalAll(io(), &prior, 0) != prior.len or !valid(&prior)) return error.WorkspaceRecoveryRequired;
        if (fs.eq(&prior, project)) return self;
        // Never wait for another project while holding the current one.
        const other = try fs.join(db.a, projects, &prior);
        if (!fs.eq(other, try fs.prospective(db.a, other))) return error.InvalidProjectRoot;
        const previous = Db.tryExisting(db.a, other) catch return error.WorkspaceRecoveryRequired;
        defer previous.close();
        try @import("journal.zig").checkAvailable(previous, "");
    } else |err| if (err != error.FileNotFound) return err;
    var out = try dir.createFileAtomic(io(), marker, .{ .replace = true, .permissions = fs.private_file });
    defer out.deinit(io());
    try out.file.writeStreamingAll(io(), project);
    try out.file.sync(io());
    try out.replace(io());
    try sync(dir);
    return self;
}

fn valid(id: Str) bool {
    return id.len == 64 and std.mem.indexOfNone(u8, id, "0123456789abcdef") == null;
}

/// Best effort after a durable outcome. Leftover markers are reconciled on
/// acquisition, including when a process exits just after committing.
pub fn finished(self: Writer) void {
    self.dir.deleteFile(io(), self.marker) catch return;
    sync(self.dir) catch {};
}

pub fn close(self: Writer) void {
    self.lock.close(io());
    var dir = self.dir;
    dir.close(io());
}
