//! Windows Setup, packer and portable extraction for Kephal's KEPHSFX1 archive.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

pub const trailer_magic: [8]u8 = "KEPHSFX1".*;
pub const trailer_size: usize = 64;
const archive_magic: [4]u8 = "KPK2".*;

extern "c" fn ZSTD_compressBound(srcSize: usize) usize;
extern "c" fn ZSTD_compress(dst: [*]u8, dstCapacity: usize, src: [*]const u8, srcSize: usize, compressionLevel: c_int) usize;
extern "c" fn ZSTD_decompress(dst: [*]u8, dstCapacity: usize, src: [*]const u8, compressedSize: usize) usize;
extern "c" fn ZSTD_isError(code: usize) c_uint;

pub const Trailer = struct {
    payload_offset: u64,
    payload_len: u64,
    uncompressed_bytes: u64,
    payload_sha256: [32]u8,

    pub fn encode(self: Trailer) [trailer_size]u8 {
        var buf: [trailer_size]u8 = undefined;
        @memcpy(buf[0..8], &trailer_magic);
        std.mem.writeInt(u64, buf[8..16], self.payload_offset, .little);
        std.mem.writeInt(u64, buf[16..24], self.payload_len, .little);
        std.mem.writeInt(u64, buf[24..32], self.uncompressed_bytes, .little);
        @memcpy(buf[32..64], &self.payload_sha256);
        return buf;
    }

    pub fn decode(buf: []const u8, file_size: u64) !Trailer {
        if (buf.len != trailer_size) return error.InvalidTrailerSize;
        if (!std.mem.eql(u8, buf[0..8], &trailer_magic)) return error.TrailerNotFound;
        const off = std.mem.readInt(u64, buf[8..16], .little);
        const len = std.mem.readInt(u64, buf[16..24], .little);
        const raw = std.mem.readInt(u64, buf[24..32], .little);
        if (off == 0 or len == 0) return error.InvalidTrailerBounds;
        if (off +| len +| trailer_size != file_size or raw > package_limit or file_size > package_limit) return error.TrailerBoundsMismatch;
        var sha: [32]u8 = undefined;
        @memcpy(&sha, buf[32..64]);
        return .{ .payload_offset = off, .payload_len = len, .uncompressed_bytes = raw, .payload_sha256 = sha };
    }
};

pub fn isSafeRelPath(rel: []const u8) bool {
    if (rel.len == 0 or std.fs.path.isAbsolute(rel)) return false;
    if (std.mem.indexOfAny(u8, rel, "\x00\r\n:") != null) return false;
    var it = std.mem.splitAny(u8, rel, "/\\");
    while (it.next()) |seg| {
        if (seg.len == 0 or seg[seg.len - 1] == '.' or seg[seg.len - 1] == ' ') return false;
    }
    return true;
}

const package_limit = 1024 << 20;

fn readWholeFileAlloc(a: Allocator, io: std.Io, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(package_limit));
}

fn checkSize(total: usize, added: usize) !void {
    if (total > package_limit or added > package_limit - total) return error.PackageTooLarge;
}

fn writeWholeFile(io: std.Io, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |dir| {
        if (dir.len > 0) try std.Io.Dir.cwd().createDirPath(io, dir);
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

fn appendDirFiles(a: Allocator, io: std.Io, root: []const u8, rel_prefix: []const u8, out: *std.ArrayList(u8), file_count: *usize) !void {
    const cur_path = if (rel_prefix.len == 0) try a.dupe(u8, root) else try std.fs.path.join(a, &.{ root, rel_prefix });
    defer a.free(cur_path);

    var dir = try std.Io.Dir.cwd().openDir(io, cur_path, .{ .iterate = true });
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |ent| {
        const rel = if (rel_prefix.len == 0)
            try a.dupe(u8, ent.name)
        else
            try std.fmt.allocPrint(a, "{s}/{s}", .{ rel_prefix, ent.name });
        defer a.free(rel);

        if (ent.kind == .directory) {
            try appendDirFiles(a, io, root, rel, out, file_count);
        } else if (ent.kind == .file) {
            if (!isSafeRelPath(rel)) return error.UnsafeArchivePath;
            const full = try std.fs.path.join(a, &.{ root, rel });
            defer a.free(full);
            var len_buf: [12]u8 = undefined;
            try checkSize(out.items.len, len_buf.len + rel.len);
            const remaining = package_limit - out.items.len - len_buf.len - rel.len;
            const data = try std.Io.Dir.cwd().readFileAlloc(io, full, a, .limited(remaining));
            defer a.free(data);
            std.mem.writeInt(u32, len_buf[0..4], @intCast(rel.len), .little);
            std.mem.writeInt(u64, len_buf[4..12], data.len, .little);
            try out.appendSlice(a, &len_buf);
            try out.appendSlice(a, rel);
            try out.appendSlice(a, data);
            file_count.* += 1;
        }
    }
}

pub fn pack(a: Allocator, io: std.Io, stub_path: []const u8, src_dir: []const u8, out_path: []const u8) !struct { files: usize, raw: usize, compressed: usize } {
    const stub = try readWholeFileAlloc(a, io, stub_path);
    defer a.free(stub);
    if (stub.len == 0) return error.EmptyStub;

    var raw_buf: std.ArrayList(u8) = .empty;
    defer raw_buf.deinit(a);
    try raw_buf.appendSlice(a, &archive_magic);
    var file_count: usize = 0;
    try appendDirFiles(a, io, src_dir, "", &raw_buf, &file_count);

    const max_comp = ZSTD_compressBound(raw_buf.items.len);
    const comp_buf = try a.alloc(u8, max_comp);
    defer a.free(comp_buf);
    const comp_len = ZSTD_compress(comp_buf.ptr, comp_buf.len, raw_buf.items.ptr, raw_buf.items.len, 6);
    if (ZSTD_isError(comp_len) != 0) return error.ZstdCompressFailed;
    const comp = comp_buf[0..comp_len];

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(comp, &digest, .{});
    const tr = (Trailer{
        .payload_offset = stub.len,
        .payload_len = comp.len,
        .uncompressed_bytes = raw_buf.items.len,
        .payload_sha256 = digest,
    }).encode();

    // Use the same limit as verify/extract. Stream each part directly to
    // staging so a failed build leaves the previous setup executable usable.
    try checkSize(stub.len, comp.len + tr.len);
    var result = try std.Io.Dir.cwd().createFileAtomic(io, out_path, .{ .replace = true, .make_path = true });
    defer result.deinit(io);
    try result.file.writeStreamingAll(io, stub);
    try result.file.writeStreamingAll(io, comp);
    try result.file.writeStreamingAll(io, &tr);
    try result.file.sync(io);
    try result.replace(io);
    return .{ .files = file_count, .raw = raw_buf.items.len, .compressed = comp.len };
}

/// Only read the trailer for the install prompt. Extraction still verifies the entire payload.
pub fn readTrailer(io: std.Io, exe_path: []const u8) !Trailer {
    const file = try std.Io.Dir.cwd().openFile(io, exe_path, .{});
    defer file.close(io);
    const size = try file.length(io);
    var bytes: [trailer_size]u8 = undefined;
    if (size < bytes.len or try file.readPositionalAll(io, &bytes, size - bytes.len) != bytes.len) return error.FileTooSmall;
    return Trailer.decode(&bytes, size);
}

pub fn verifyPayload(a: Allocator, io: std.Io, exe_path: []const u8) !Trailer {
    const all = try readWholeFileAlloc(a, io, exe_path);
    defer a.free(all);
    return verifyBytes(all);
}

fn verifyBytes(all: []const u8) !Trailer {
    if (all.len < trailer_size) return error.FileTooSmall;
    const tr = try Trailer.decode(all[all.len - trailer_size ..], all.len);
    const payload = all[@intCast(tr.payload_offset)..][0..@intCast(tr.payload_len)];
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(payload, &digest, .{});
    if (!std.mem.eql(u8, &digest, &tr.payload_sha256)) return error.Sha256Mismatch;
    return tr;
}

pub fn verifyAndExtract(a: Allocator, io: std.Io, exe_path: []const u8, dest_dir: []const u8) !usize {
    return extract(a, io, exe_path, dest_dir, null);
}

pub const Staging = struct {
    arena: Allocator,
    files: std.ArrayList([]const u8) = .empty,
    progress: *const fn (usize, []const u8) void,
    size: u64 = 0,
};

pub fn extract(a: Allocator, io: std.Io, exe_path: []const u8, dest_dir: []const u8, stage: ?*Staging) !usize {
    const all = try readWholeFileAlloc(a, io, exe_path);
    defer a.free(all);
    const tr = try verifyBytes(all);
    const payload = all[@intCast(tr.payload_offset)..][0..@intCast(tr.payload_len)];
    if (stage) |s| s.progress(10, "");

    const raw = try a.alloc(u8, @intCast(tr.uncompressed_bytes));
    defer a.free(raw);
    const dec_len = ZSTD_decompress(raw.ptr, raw.len, payload.ptr, payload.len);
    if (ZSTD_isError(dec_len) != 0 or dec_len != raw.len) return error.ZstdDecompressFailed;
    if (raw.len < 4 or !std.mem.eql(u8, raw[0..4], &archive_magic)) return error.BadArchiveMagic;

    try std.Io.Dir.cwd().createDirPath(io, dest_dir);
    var pos: usize = 4;
    var count: usize = 0;
    while (pos < raw.len) {
        if (pos + 12 > raw.len) return error.TruncatedArchive;
        const name_len = std.mem.readInt(u32, raw[pos..][0..4], .little);
        const data_len = std.mem.readInt(u64, raw[pos + 4 ..][0..8], .little);
        pos += 12;
        if (name_len > raw.len - pos or data_len > raw.len - pos - name_len) return error.TruncatedArchive;
        const rel = raw[pos..][0..name_len];
        pos += name_len;
        const data = raw[pos..][0..@intCast(data_len)];
        pos += @intCast(data_len);
        if (!isSafeRelPath(rel)) return error.UnsafeArchivePath;

        const target = try std.fs.path.join(a, &.{ dest_dir, rel });
        defer a.free(target);
        try writeWholeFile(io, target, data);
        if (stage) |s| {
            try s.files.append(s.arena, try s.arena.dupe(u8, rel));
            s.progress(20 + pos * 50 / raw.len, rel);
        }
        count += 1;
    }
    if (stage) |s| {
        s.size = tr.uncompressed_bytes;
        try writeWholeFile(io, try std.fs.path.join(s.arena, &.{ dest_dir, "uninstall.exe" }), all[0..@intCast(tr.payload_offset)]);
        try s.files.append(s.arena, "uninstall.exe");
    }
    return count;
}

pub const Options = struct {
    dir: []const u8 = "",
    silent: bool = false,
    extract_only: bool = false,
    uninstall: bool = false,
    no_launch: bool = false,
    no_shortcuts: bool = false,
};

fn writeOut(io: std.Io, s: []const u8) void {
    std.Io.File.stdout().writeStreamingAll(io, s) catch {};
}

pub fn main(init: std.process.Init) !void {
    const a = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const io = init.io;

    var pack_mode = false;
    var verify_mode = false;
    var stub_path: []const u8 = "";
    var src_dir: []const u8 = "";
    var out_path: []const u8 = "";
    var opts: Options = .{};

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-pack") or std.mem.eql(u8, arg, "--pack")) {
            pack_mode = true;
        } else if (std.mem.eql(u8, arg, "-verify") or std.mem.eql(u8, arg, "--verify")) {
            verify_mode = true;
        } else if ((std.mem.eql(u8, arg, "-stub") or std.mem.eql(u8, arg, "--stub")) and i + 1 < args.len) {
            i += 1;
            stub_path = args[i];
        } else if ((std.mem.eql(u8, arg, "-src") or std.mem.eql(u8, arg, "--src")) and i + 1 < args.len) {
            i += 1;
            src_dir = args[i];
        } else if ((std.mem.eql(u8, arg, "-out") or std.mem.eql(u8, arg, "--out")) and i + 1 < args.len) {
            i += 1;
            out_path = args[i];
        } else if ((std.mem.eql(u8, arg, "-dir") or std.mem.eql(u8, arg, "--dir")) and i + 1 < args.len) {
            i += 1;
            opts.dir = args[i];
        } else if (std.mem.eql(u8, arg, "-extract-only") or std.mem.eql(u8, arg, "--extract-only")) {
            opts.extract_only = true;
        } else if (std.mem.eql(u8, arg, "-uninstall") or std.mem.eql(u8, arg, "--uninstall")) {
            opts.uninstall = true;
        } else if (std.mem.eql(u8, arg, "-no-launch") or std.mem.eql(u8, arg, "--no-launch")) {
            opts.no_launch = true;
        } else if (std.mem.eql(u8, arg, "-no-shortcuts") or std.mem.eql(u8, arg, "--no-shortcuts")) {
            opts.no_shortcuts = true;
        } else if (std.mem.eql(u8, arg, "-silent") or std.mem.eql(u8, arg, "--silent") or std.ascii.eqlIgnoreCase(arg, "/S") or std.ascii.eqlIgnoreCase(arg, "/SILENT")) {
            opts.silent = true;
        } else return error.InvalidArgument;
    }

    if (pack_mode) {
        const st = try pack(a, io, stub_path, src_dir, out_path);
        const line = try std.fmt.allocPrint(a, "Packed {s}: files={d} raw={d} compressed={d}\n", .{ out_path, st.files, st.raw, st.compressed });
        defer a.free(line);
        writeOut(io, line);
        return;
    }

    const self_exe = try std.process.executablePathAlloc(io, a);
    defer a.free(self_exe);

    if (verify_mode) {
        const tr = try verifyPayload(a, io, self_exe);
        const line = try std.fmt.allocPrint(a, "OK offset={d} compressed={d} raw={d}\n", .{ tr.payload_offset, tr.payload_len, tr.uncompressed_bytes });
        defer a.free(line);
        writeOut(io, line);
        return;
    }

    if (builtin.os.tag == .windows and !opts.extract_only) {
        return @import("windows.zig").run(init.arena.allocator(), io, self_exe, opts);
    }
    if (opts.uninstall) return error.InvalidArgument;
    const target_dir = if (opts.dir.len > 0) opts.dir else "./Kephal";
    const n = try verifyAndExtract(a, io, self_exe, target_dir);
    const line = try std.fmt.allocPrint(a, "Installed {d} files to {s}\n", .{ n, target_dir });
    defer a.free(line);
    writeOut(io, line);
}

test "writer and reader share the package size limit" {
    try checkSize(package_limit - trailer_size, trailer_size);
    try std.testing.expectError(error.PackageTooLarge, checkSize(package_limit - trailer_size, trailer_size + 1));
    try std.testing.expectError(error.PackageTooLarge, checkSize(std.math.maxInt(usize), 1));
}

test "installer pack -> verify -> extract roundtrip with Zstd and SHA-256" {
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const root = arena.allocator();
    const stub = try std.fs.path.join(root, &.{ base, "stub.bin" });
    const source = try std.fs.path.join(root, &.{ base, "src" });
    const setup = try std.fs.path.join(root, &.{ base, "setup.exe" });
    const dest = try std.fs.path.join(root, &.{ base, "out" });

    try writeWholeFile(io, stub, "MZ-STUB-HEADER");
    try writeWholeFile(io, try std.fs.path.join(root, &.{ source, "kephal.txt" }), "hello-kephal");
    try writeWholeFile(io, try std.fs.path.join(root, &.{ source, "sub", "data.bin" }), "payload-1234567890");

    const packed_info = try pack(a, io, stub, source, setup);
    try std.testing.expectEqual(@as(usize, 2), packed_info.files);

    const tr = try verifyPayload(a, io, setup);
    try std.testing.expectEqual(@as(u64, 14), tr.payload_offset);
    try writeWholeFile(io, stub, "");
    try std.testing.expectError(error.EmptyStub, pack(a, io, stub, source, setup));
    try std.testing.expectEqualDeep(tr, try readTrailer(io, setup));

    const extracted = try verifyAndExtract(a, io, setup, dest);
    try std.testing.expectEqual(@as(usize, 2), extracted);

    const c1 = try readWholeFileAlloc(a, io, try std.fs.path.join(root, &.{ dest, "kephal.txt" }));
    defer a.free(c1);
    try std.testing.expectEqualStrings("hello-kephal", c1);

    try std.testing.expect(!isSafeRelPath("../evil"));
    try std.testing.expect(!isSafeRelPath("/etc/passwd"));
    try std.testing.expect(!isSafeRelPath("docs\\..\\oops"));
    try std.testing.expect(!isSafeRelPath("c:outside"));
    try std.testing.expect(!isSafeRelPath("a\nb"));
}

test {
    if (builtin.os.tag == .windows) _ = @import("windows.zig");
}
