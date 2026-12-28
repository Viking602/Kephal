const std = @import("std");

pub fn videoMimeType(path: []const u8) []const u8 {
    const ext = std.fs.path.extension(path);
    const types = [_][2][]const u8{
        .{ ".mp4", "video/mp4" },       .{ ".m4v", "video/mp4" },      .{ ".mp4v", "video/mp4" },
        .{ ".mov", "video/quicktime" }, .{ ".webm", "video/webm" },    .{ ".mkv", "video/x-matroska" },
        .{ ".avi", "video/x-msvideo" }, .{ ".wmv", "video/x-ms-wmv" }, .{ ".flv", "video/x-flv" },
        .{ ".mpg", "video/mpeg" },      .{ ".mpeg", "video/mpeg" },    .{ ".ogv", "video/ogg" },
        .{ ".3gp", "video/3gpp" },      .{ ".3g2", "video/3gpp2" },
    };
    for (types) |pair| if (std.ascii.eqlIgnoreCase(ext, pair[0])) return pair[1];
    return "";
}

pub fn inferMimeType(path: []const u8) []const u8 {
    const ext = std.fs.path.extension(path);
    if (std.ascii.eqlIgnoreCase(ext, ".png")) return "image/png";
    if (std.ascii.eqlIgnoreCase(ext, ".jpg") or std.ascii.eqlIgnoreCase(ext, ".jpeg")) return "image/jpeg";
    if (std.ascii.eqlIgnoreCase(ext, ".gif")) return "image/gif";
    if (std.ascii.eqlIgnoreCase(ext, ".webp")) return "image/webp";
    if (std.ascii.eqlIgnoreCase(ext, ".bmp")) return "image/bmp";
    if (std.ascii.eqlIgnoreCase(ext, ".svg")) return "image/svg+xml";
    if (std.ascii.eqlIgnoreCase(ext, ".pdf")) return "application/pdf";
    return videoMimeType(path);
}

test "attachment MIME recognizes uppercase extensions without assuming unknown file types" {
    try std.testing.expectEqualStrings("image/jpeg", inferMimeType("photo.JPEG"));
    try std.testing.expectEqualStrings("application/pdf", inferMimeType("file.pdf"));
    try std.testing.expectEqualStrings("video/mp4", inferMimeType("recording.MP4"));
    try std.testing.expectEqualStrings("video/quicktime", inferMimeType("screen.MoV"));
    try std.testing.expectEqualStrings("", videoMimeType("not-a-video.mov.exe"));
    try std.testing.expectEqualStrings("", inferMimeType("file.dat"));
}
