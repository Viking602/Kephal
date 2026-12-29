//! Managed wallpaper files and shared, platform-independent presets.
const std = @import("std");
const art = @import("ui").wallpaper_art;
pub const PresetId = art.PresetId;
pub const PresetSpec = art.PresetSpec;
pub const presets = art.presets;
pub const GeneratedImage = art.GeneratedImage;
pub const matchPreset = art.matchPreset;
pub const generatePreset = art.generatePreset;
pub const averageLuminance = art.averageLuminance;

pub fn wallpaperDir(a: std.mem.Allocator, data_dir: []const u8) ![]u8 {
    return std.fs.path.join(a, &.{ data_dir, "wallpapers" });
}

pub fn importFile(a: std.mem.Allocator, io: std.Io, data_dir: []const u8, src_path: []const u8) ![]u8 {
    const dir_path = try wallpaperDir(a, data_dir);
    defer a.free(dir_path);
    std.Io.Dir.cwd().createDirPath(io, dir_path) catch {};
    const base = std.fs.path.basename(src_path);
    const ext = std.fs.path.extension(base);
    const hash = std.hash.Wyhash.hash(0x57414c4c, src_path);
    const dest_name = try std.fmt.allocPrint(a, "wp-{x}{s}", .{ hash, if (ext.len > 0) ext else ".png" });
    defer a.free(dest_name);
    const dest_path = try std.fs.path.join(a, &.{ dir_path, dest_name });
    errdefer a.free(dest_path);

    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, src_path, a, .limited(64 << 20));
    defer a.free(bytes);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dest_path, .data = bytes });
    return dest_path;
}

/// Stores a pasted wallpaper under a new name. unix_s is wall-clock time; a
/// random id keeps names unique, so an earlier wallpaper is never replaced.
pub fn savePastedPng(a: std.mem.Allocator, io: std.Io, data_dir: []const u8, png_bytes: []const u8, unix_s: i64) ![]u8 {
    const dir_path = try wallpaperDir(a, data_dir);
    defer a.free(dir_path);
    std.Io.Dir.cwd().createDirPath(io, dir_path) catch {};
    const stored = try @import("workbench").attachment_names.store(a, io, dir_path, "paste-", ".png", png_bytes, unix_s);
    a.free(stored.id);
    return stored.path;
}

pub fn listSaved(a: std.mem.Allocator, io: std.Io, data_dir: []const u8) ![][]u8 {
    const dir_path = try wallpaperDir(a, data_dir);
    defer a.free(dir_path);
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return &.{};
    defer dir.close(io);
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |p| a.free(p);
        out.deinit(a);
    }
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const ext = std.fs.path.extension(entry.name);
        if (std.ascii.eqlIgnoreCase(ext, ".png") or std.ascii.eqlIgnoreCase(ext, ".jpg") or std.ascii.eqlIgnoreCase(ext, ".jpeg") or std.ascii.eqlIgnoreCase(ext, ".webp")) {
            try out.append(a, try std.fs.path.join(a, &.{ dir_path, entry.name }));
        }
    }
    return try out.toOwnedSlice(a);
}

pub fn deleteSaved(io: std.Io, path: []const u8) void {
    std.Io.Dir.cwd().deleteFile(io, path) catch {};
}
