//! Bot-owned project tools. Each directory is opened relative to a verified
//! parent handle. A lexical prefix check alone would follow nested symlinks.
const std = @import("std");
const builtin = @import("builtin");
const workspace = @import("../workspace/workspace.zig");
const proc = @import("../ext/proc.zig");
const Call = @import("llm.zig").Call;
const Str = []const u8;
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const json = std.json.Stringify.valueAlloc;
const limit = 1024 * 1024;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn protected(name: Str) bool {
    for ([_]Str{ ".git", ".ssh", ".aws", ".gnupg", ".kephal", ".kephal-dev", ".npmrc", ".netrc", "id_rsa", "id_ed25519" }) |entry| {
        if (std.ascii.eqlIgnoreCase(name, entry)) return true;
    }
    return std.ascii.startsWithIgnoreCase(name, ".env") or std.ascii.endsWithIgnoreCase(name, ".pem") or std.ascii.endsWithIgnoreCase(name, ".key");
}

fn check(ar: Allocator, root: Str, path: Str) !void {
    if (!std.fs.path.isAbsolute(root) or path.len == 0 or std.mem.indexOfAny(u8, path, "\\\r\n\x00:") != null) return error.InvalidBotPath;
    _ = try workspace.resolveJailedPath(ar, root, path);
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, "..") or std.mem.eql(u8, part, ".") or protected(part)) return error.Forbidden;
        for (part) |ch| if (ch < 32) return error.InvalidBotPath;
    }
}

fn open(root: Str, rel: Str, iterate: bool) !Dir {
    var dir = try Dir.openDirAbsolute(io(), root, .{ .iterate = iterate and rel.len == 0, .follow_symlinks = false });
    errdefer dir.close(io());
    var parts = std.mem.tokenizeScalar(u8, rel, '/');
    while (parts.next()) |part| {
        const next = try dir.openDir(io(), part, .{ .iterate = iterate and parts.rest().len == 0, .follow_symlinks = false });
        dir.close(io());
        dir = next;
    }
    return dir;
}

pub fn list(ar: Allocator, root: Str, path: Str) !Str {
    const rel = if (std.mem.eql(u8, path, ".")) "" else path;
    if (rel.len != 0) try check(ar, root, rel);
    const dir = try open(root, rel, true);
    defer dir.close(io());
    var it = dir.iterate();
    var items: std.ArrayList(struct { name: Str, directory: bool }) = .empty;
    var truncated = false;
    while (try it.next(io())) |entry| {
        if (entry.kind != .file and entry.kind != .directory) continue;
        if (protected(entry.name) or !std.unicode.utf8ValidateSlice(entry.name)) continue;
        if (items.items.len == 160) {
            truncated = true;
            break;
        }
        try items.append(ar, .{ .name = try ar.dupe(u8, entry.name), .directory = entry.kind == .directory });
    }
    return json(ar, .{ .entries = items.items, .truncated = truncated }, .{});
}

const Source = struct {
    bytes: Str,
    permissions: std.Io.File.Permissions,
};

fn source(ar: Allocator, dir: Dir, name: Str) !Source {
    const stat = try dir.statFile(io(), name, .{ .follow_symlinks = false });
    if (stat.kind != .file or stat.nlink > 1) return error.Forbidden;
    const file = try dir.openFile(io(), name, .{ .follow_symlinks = false, .allow_directory = false });
    defer file.close(io());
    const actual = try file.stat(io());
    if (actual.kind != .file or actual.inode != stat.inode or actual.nlink > 1) return error.FileChanged;
    if (actual.size > limit) return error.FileTooBig;
    const bytes = try ar.alloc(u8, @intCast(actual.size));
    if (try file.readPositionalAll(io(), bytes, 0) != bytes.len) return error.FileChanged;
    if (std.mem.indexOfScalar(u8, bytes, 0) != null or !std.unicode.utf8ValidateSlice(bytes)) return error.NotTextFile;
    return .{ .bytes = bytes, .permissions = actual.permissions };
}

pub fn read(ar: Allocator, root: Str, path: Str, offset: Str) !Str {
    try check(ar, root, path);
    const dir = try open(root, std.fs.path.dirname(path) orelse "", false);
    defer dir.close(io());
    const bytes = (try source(ar, dir, std.fs.path.basename(path))).bytes;
    const start = if (offset.len == 0) 0 else try std.fmt.parseInt(usize, offset, 10);
    if (start > bytes.len or (start < bytes.len and bytes[start] & 0xc0 == 0x80)) return error.InvalidOffset;
    var end = @min(bytes.len, start + 16384);
    while (end < bytes.len and bytes[end] & 0xc0 == 0x80) end -= 1;
    const next: Str = if (end < bytes.len) try std.fmt.allocPrint(ar, "{d}", .{end}) else "";
    return json(ar, .{ .text = bytes[start..end], .next_offset = next }, .{});
}

pub const Edit = struct {
    original: ?[64]u8,
    next: Str,
    permissions: std.Io.File.Permissions = .default_file,

    pub fn apply(edit: Edit, ar: Allocator, root: Str, path: Str) !void {
        try check(ar, root, path);
        const dir = try open(root, std.fs.path.dirname(path) orelse "", false);
        defer dir.close(io());
        const name = std.fs.path.basename(path);
        var tmp = try dir.createFileAtomic(io(), name, .{ .replace = edit.original != null, .permissions = edit.permissions });
        defer tmp.deinit(io());
        try tmp.file.writeStreamingAll(io(), edit.next);
        try tmp.file.sync(io());
        if (edit.original) |digest| {
            const current = try source(ar, dir, name);
            if (!std.mem.eql(u8, &digest, &workspace.sha256Hex(current.bytes))) return error.FileChanged;
            try tmp.replace(io());
        } else try tmp.link(io());
    }
};

pub fn prepare(ar: Allocator, root: Str, call: Call) !Edit {
    try check(ar, root, call.path);
    if (std.mem.eql(u8, call.old_text, call.new_text)) return error.NoChange;
    const dir = try open(root, std.fs.path.dirname(call.path) orelse "", false);
    defer dir.close(io());
    const name = std.fs.path.basename(call.path);
    if (call.old_text.len == 0) {
        if (dir.statFile(io(), name, .{ .follow_symlinks = false })) |_| return error.PathAlreadyExists else |err| if (err != error.FileNotFound) return err;
        return .{ .original = null, .next = call.new_text };
    }
    const cur = try source(ar, dir, name);
    const pos = std.mem.indexOf(u8, cur.bytes, call.old_text) orelse return error.TextNotFound;
    if (std.mem.indexOf(u8, cur.bytes[pos + 1 ..], call.old_text) != null) return error.AmbiguousEdit;
    return .{
        .original = workspace.sha256Hex(cur.bytes),
        .next = try std.mem.concat(ar, u8, &.{ cur.bytes[0..pos], call.new_text, cur.bytes[pos + call.old_text.len ..] }),
        .permissions = cur.permissions,
    };
}

fn skippedDir(name: Str) bool {
    if (protected(name)) return true;
    for ([_]Str{ "node_modules", ".zig-cache", "zig-out", "target", "dist", "bin", ".venv", "__pycache__", ".next", ".turbo" }) |skip| {
        if (std.ascii.eqlIgnoreCase(name, skip)) return true;
    }
    return false;
}

const SearchMatch = struct { path: Str, line: usize, text: Str };

fn searchDir(
    ar: Allocator,
    dir: Dir,
    prefix: Str,
    query: Str,
    depth: usize,
    files_visited: *usize,
    matches: *std.ArrayList(SearchMatch),
    truncated: *bool,
) !void {
    if (depth > 8 or matches.items.len >= 50 or files_visited.* >= 400) {
        truncated.* = true;
        return;
    }
    var it = dir.iterate();
    while (try it.next(io())) |entry| {
        if (matches.items.len >= 50 or files_visited.* >= 400) {
            truncated.* = true;
            return;
        }
        if (entry.kind != .file and entry.kind != .directory) continue;
        if (!std.unicode.utf8ValidateSlice(entry.name)) continue;
        if (entry.kind == .directory) {
            if (skippedDir(entry.name)) continue;
            var sub = dir.openDir(io(), entry.name, .{ .iterate = true, .follow_symlinks = false }) catch continue;
            defer sub.close(io());
            const next_prefix = if (prefix.len == 0)
                try ar.dupe(u8, entry.name)
            else
                try std.fmt.allocPrint(ar, "{s}/{s}", .{ prefix, entry.name });
            try searchDir(ar, sub, next_prefix, query, depth + 1, files_visited, matches, truncated);
            continue;
        }
        if (protected(entry.name)) continue;
        files_visited.* += 1;
        const stat = dir.statFile(io(), entry.name, .{ .follow_symlinks = false }) catch continue;
        if (stat.kind != .file or stat.nlink > 1 or stat.size == 0 or stat.size > 512 * 1024) continue;
        const file = dir.openFile(io(), entry.name, .{ .follow_symlinks = false, .allow_directory = false }) catch continue;
        defer file.close(io());
        const bytes = ar.alloc(u8, @intCast(stat.size)) catch continue;
        const nread = file.readPositionalAll(io(), bytes, 0) catch continue;
        const text = bytes[0..nread];
        if (std.mem.indexOfScalar(u8, text, 0) != null or !std.unicode.utf8ValidateSlice(text)) continue;
        if (std.ascii.findIgnoreCase(text, query) == null) continue;
        const rel = if (prefix.len == 0)
            try ar.dupe(u8, entry.name)
        else
            try std.fmt.allocPrint(ar, "{s}/{s}", .{ prefix, entry.name });
        var line_no: usize = 0;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw_line| {
            line_no += 1;
            if (std.ascii.findIgnoreCase(raw_line, query) == null) continue;
            var snippet = std.mem.trim(u8, raw_line, " \t\r");
            if (snippet.len > 220) {
                var cut: usize = 220;
                while (cut > 0 and snippet[cut] & 0xc0 == 0x80) cut -= 1;
                snippet = snippet[0..cut];
            }
            try matches.append(ar, .{
                .path = rel,
                .line = line_no,
                .text = try ar.dupe(u8, snippet),
            });
            if (matches.items.len >= 50) {
                truncated.* = true;
                return;
            }
        }
    }
}

pub fn search(ar: Allocator, root: Str, path: Str, query: Str) !Str {
    const q = std.mem.trim(u8, query, " \t\r\n");
    if (q.len == 0) return error.InvalidBotCall;
    const rel = if (std.mem.eql(u8, path, ".")) "" else path;
    if (rel.len != 0) try check(ar, root, rel);
    const dir = try open(root, rel, true);
    defer dir.close(io());
    var matches: std.ArrayList(SearchMatch) = .empty;
    var visited: usize = 0;
    var truncated = false;
    try searchDir(ar, dir, rel, q, 0, &visited, &matches, &truncated);
    return json(ar, .{ .matches = matches.items, .truncated = truncated }, .{});
}

fn sanitizeUtf8(ar: Allocator, raw: Str, max_bytes: usize, truncated: *bool) !Str {
    var slice = raw;
    if (slice.len > max_bytes) {
        truncated.* = true;
        var end = max_bytes;
        while (end > 0 and slice[end] & 0xc0 == 0x80) end -= 1;
        slice = slice[0..end];
    }
    if (std.unicode.utf8ValidateSlice(slice)) return ar.dupe(u8, slice);
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < slice.len) {
        const len = std.unicode.utf8ByteSequenceLength(slice[i]) catch 0;
        if (len > 0 and i + len <= slice.len) {
            if (std.unicode.utf8Decode(slice[i .. i + len])) |_| {
                try out.appendSlice(ar, slice[i .. i + len]);
                i += len;
                continue;
            } else |_| {}
        }
        try out.append(ar, '?');
        i += 1;
    }
    return out.items;
}

/// Runs a non-interactive shell command directly in the project root directory.
pub fn runCommand(ar: Allocator, root: Str, command: Str, cancel: *const std.atomic.Value(bool)) !Str {
    if (!std.fs.path.isAbsolute(root)) return error.InvalidBotPath;
    const cmd = std.mem.trim(u8, command, " \t\r\n");
    if (cmd.len == 0 or cmd.len > 8192 or std.mem.indexOfScalar(u8, cmd, 0) != null) return error.InvalidBotCall;

    const argv: []const Str = if (builtin.os.tag == .windows)
        &.{ "cmd.exe", "/d", "/c", cmd }
    else
        &.{ "/bin/sh", "-c", cmd };
    const env = [_]proc.EnvVar{
        .{ .key = "GIT_PAGER", .val = "cat" },
        .{ .key = "GH_PAGER", .val = "cat" },
        .{ .key = "PAGER", .val = "cat" },
        .{ .key = "NO_COLOR", .val = "1" },
        .{ .key = "GIT_TERMINAL_PROMPT", .val = "0" },
        .{ .key = "PYTHONUTF8", .val = "1" },
    };
    const out = try proc.run(ar, .{
        .argv = argv,
        .cwd = root,
        .env = &env,
        .timeout_ms = 30_000,
        // Retain up to 64 KiB per stream; `proc.run` drains remaining output until normal exit without killing the child.
        .max_output = 64 * 1024,
        .cancel = cancel,
    });
    if (out.canceled) return error.Canceled;
    var truncated = out.truncated;
    const stdout_clean = try sanitizeUtf8(ar, out.stdout, 16 * 1024, &truncated);
    const stderr_clean = try sanitizeUtf8(ar, out.stderr, 8 * 1024, &truncated);
    return json(ar, .{
        .exit_code = out.exit_code,
        .timed_out = out.timed_out,
        .stdout = stdout_clean,
        .stderr = stderr_clean,
        .truncated = truncated,
    }, .{});
}

test "Bot file tools reject escapes and stale edits, and atomically create rather than clobber" {
    const t = std.testing;
    var temp = t.tmpDir(.{});
    defer temp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const root = try temp.dir.realPathFileAlloc(t.io, ".", ar);
    var call = Call{ .name = .edit_file, .id = "1", .arguments = "{}", .path = "note.txt", .new_text = "你好" };
    const create = try prepare(ar, root, call);
    try create.apply(ar, root, call.path);
    try t.expectError(error.PathAlreadyExists, create.apply(ar, root, call.path));
    try t.expect(std.mem.indexOf(u8, try read(ar, root, call.path, ""), "你好") != null);
    try t.expect(std.mem.indexOf(u8, try list(ar, root, ""), call.path) != null);
    try t.expectError(error.Forbidden, read(ar, root, ".env", ""));
    try t.expectError(error.PathEscapesRoot, read(ar, root, "../private", ""));
    if (@import("builtin").os.tag != .windows) {
        try temp.dir.symLink(t.io, "note.txt", "alias", .{});
        try t.expectError(error.Forbidden, read(ar, root, "alias", ""));
    }
    call.old_text = "你好";
    call.new_text = "hello";
    const stale = try prepare(ar, root, call);
    try temp.dir.writeFile(t.io, .{ .sub_path = call.path, .data = "changed" });
    try t.expectError(error.FileChanged, stale.apply(ar, root, call.path));
    call.old_text = "changed";
    const approved = try prepare(ar, root, call);
    try approved.apply(ar, root, call.path);
    try t.expect(std.mem.indexOf(u8, try read(ar, root, call.path, ""), "hello") != null);
    try temp.dir.writeFile(t.io, .{ .sub_path = "sub_note.txt", .data = "first line\nKephal Open Issue #55\n" });
    const found = try search(ar, root, "", "open issue");
    try t.expect(std.mem.indexOf(u8, found, "sub_note.txt") != null);
    try t.expect(std.mem.indexOf(u8, found, "#55") != null);

    var cancel = std.atomic.Value(bool).init(false);
    const cmd_out = try runCommand(ar, root, "echo bot-direct-ok", &cancel);
    try t.expect(std.mem.indexOf(u8, cmd_out, "bot-direct-ok") != null);
    try t.expect(std.mem.indexOf(u8, cmd_out, "\"exit_code\":0") != null);

    // Output larger than the capture cap drains to completion and returns exit_code 0 with truncated=true.
    const noisy_cmd: Str = if (builtin.os.tag == .windows)
        "for /L %i in (1,1,1200) do @echo 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
    else
        "i=0; while [ $i -lt 1200 ]; do echo 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef; i=$((i+1)); done";
    const noisy_out = try runCommand(ar, root, noisy_cmd, &cancel);
    try t.expect(std.mem.indexOf(u8, noisy_out, "\"exit_code\":0") != null);
    try t.expect(std.mem.indexOf(u8, noisy_out, "\"truncated\":true") != null);
}
