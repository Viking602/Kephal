//! Names for images that a user pastes into the app.
//! A pasted image has no file name of its own. The app writes it to a new file
//! and shows a readable name in the composer chip.
//! The file name uses a random id and the wall clock, never a tick clock:
//! the Windows tick clock starts again at zero after a reboot, so a tick
//! stamp can repeat and overwrite an earlier attachment.
//! The file is created exclusively, so an existing file is never replaced.
const std = @import("std");

/// Number of random bytes in a stored file id (16 hex characters).
pub const id_bytes = 8;

/// Reports whether a name says nothing about the image ("", "image", "image.png").
/// The app replaces such a name with a timestamped name.
pub fn isGenericImageName(name: []const u8) bool {
    const trimmed = std.mem.trim(u8, name, " \t\r\n");
    if (trimmed.len == 0) return true;
    const base = std.fs.path.basename(trimmed);
    const ext = std.fs.path.extension(base);
    const stem = base[0 .. base.len - ext.len];
    if (!std.ascii.eqlIgnoreCase(stem, "image")) return false;
    return ext.len == 0 or isImageExtension(ext);
}

pub fn isImageExtension(ext: []const u8) bool {
    inline for (.{ ".png", ".jpg", ".jpeg", ".gif", ".webp", ".bmp", ".svg", ".heic", ".tif", ".tiff" }) |known| {
        if (std.ascii.eqlIgnoreCase(ext, known)) return true;
    }
    return false;
}

/// Display name of a pasted image: "image-YYYYMMDD-HHMMSS-<first 4 id chars>.<ext>".
/// The time is UTC wall-clock seconds. An empty ext gives ".png".
pub fn tempImageName(a: std.mem.Allocator, id: []const u8, ext: []const u8, unix_s: i64) ![]u8 {
    const trimmed = std.mem.trim(u8, id, " \t\r\n");
    var suffix: [4]u8 = undefined;
    const n = @min(trimmed.len, suffix.len);
    for (trimmed[0..n], 0..) |ch, i| suffix[i] = std.ascii.toLower(ch);
    const dot = if (ext.len == 0) ".png" else ext;
    const sep: []const u8 = if (dot[0] == '.') "" else ".";
    const secs: u64 = @intCast(@max(0, unix_s));
    const es = std.time.epoch.EpochSeconds{ .secs = secs };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.allocPrint(a, "image-{d:0>4}{d:0>2}{d:0>2}-{d:0>2}{d:0>2}{d:0>2}-{s}{s}{s}", .{
        yd.year,                  md.month.numeric(),      @as(u32, md.day_index) + 1,
        ds.getHoursIntoDay(),     ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
        suffix[0..n],             sep,                     dot,
    });
}

pub const Stored = struct {
    /// Absolute or dir-relative path of the new file. Owned by the caller.
    path: []u8,
    /// Hex id inside the file name. Owned by the caller.
    id: []u8,

    pub fn deinit(self: Stored, a: std.mem.Allocator) void {
        a.free(self.path);
        a.free(self.id);
    }
};

/// Writes data to a new file "<prefix><unix_s>-<random hex>.<ext>" in dir.
/// It never replaces an existing file: on a name collision it draws a new id.
pub fn store(a: std.mem.Allocator, io: std.Io, dir: []const u8, prefix: []const u8, ext: []const u8, data: []const u8, unix_s: i64) !Stored {
    var attempt: usize = 0;
    while (attempt < 8) : (attempt += 1) {
        var raw: [id_bytes]u8 = undefined;
        io.random(&raw);
        if (try storeWithId(a, io, dir, prefix, ext, data, unix_s, &raw)) |stored| return stored;
    }
    return error.PathAlreadyExists;
}

/// One store attempt with a given id. Returns null when the name is taken.
pub fn storeWithId(a: std.mem.Allocator, io: std.Io, dir: []const u8, prefix: []const u8, ext: []const u8, data: []const u8, unix_s: i64, raw: *const [id_bytes]u8) !?Stored {
    const hex = std.fmt.bytesToHex(raw.*, .lower);
    const dot = if (ext.len == 0) ".png" else ext;
    const sep: []const u8 = if (dot[0] == '.') "" else ".";
    const name = try std.fmt.allocPrint(a, "{s}{d}-{s}{s}{s}", .{ prefix, @max(0, unix_s), &hex, sep, dot });
    defer a.free(name);
    const path = try std.fs.path.join(a, &.{ dir, name });
    errdefer a.free(path);
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data, .flags = .{ .exclusive = true } }) catch |err| switch (err) {
        error.PathAlreadyExists => {
            a.free(path);
            return null;
        },
        else => return err,
    };
    return .{ .path = path, .id = try a.dupe(u8, &hex) };
}

const testing = std.testing;

// Go: TestIsGenericImageNameAndTempFormatter.
test "generic image names get a timestamped name and real names stay" {
    for ([_][]const u8{ "", " ", "image", "image.png", "IMAGE.JPG", "image.webp", "/tmp/image.png" }) |generic| {
        try testing.expect(isGenericImageName(generic));
    }
    for ([_][]const u8{ "screenshot.png", "image-20261208-005908-abcd.png", "image2.png", "report.pdf", "image.pdf" }) |real| {
        try testing.expect(!isGenericImageName(real));
    }
    // 2026-12-08 00:59:08 UTC.
    const name = try tempImageName(testing.allocator, "GZDVWFZBMM", ".png", 1796691548);
    defer testing.allocator.free(name);
    try testing.expectEqualStrings("image-20261208-005908-gzdv.png", name);
    const bare = try tempImageName(testing.allocator, "ab", "", 0);
    defer testing.allocator.free(bare);
    try testing.expectEqualStrings("image-19700101-000000-ab.png", bare);
}

test "pasting twice in the same second keeps both images and never overwrites an earlier file" {
    const a = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);

    // A reboot restarts the tick clock, so the same stamp comes back. Both
    // pastes happen in the same wall-clock second as well.
    const first = try store(a, io, dir, "paste-", ".png", "first image", 1796691548);
    defer first.deinit(a);
    const second = try store(a, io, dir, "paste-", ".png", "second image", 1796691548);
    defer second.deinit(a);
    try testing.expect(!std.mem.eql(u8, first.path, second.path));

    const one = try std.Io.Dir.cwd().readFileAlloc(io, first.path, a, .limited(64));
    defer a.free(one);
    try testing.expectEqualStrings("first image", one);
    const two = try std.Io.Dir.cwd().readFileAlloc(io, second.path, a, .limited(64));
    defer a.free(two);
    try testing.expectEqualStrings("second image", two);

    // A forced collision on the same id leaves the existing file unchanged.
    var raw: [id_bytes]u8 = undefined;
    _ = try std.fmt.hexToBytes(&raw, first.id);
    try testing.expect(try storeWithId(a, io, dir, "paste-", ".png", "intruder", 1796691548, &raw) == null);
    const again = try std.Io.Dir.cwd().readFileAlloc(io, first.path, a, .limited(64));
    defer a.free(again);
    try testing.expectEqualStrings("first image", again);
}
