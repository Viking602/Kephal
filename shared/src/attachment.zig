const std = @import("std");

pub fn inferMimeType(path: []const u8) []const u8 {
    const ext = std.fs.path.extension(path);
    if (std.ascii.eqlIgnoreCase(ext, ".png")) return "image/png";
    if (std.ascii.eqlIgnoreCase(ext, ".jpg") or std.ascii.eqlIgnoreCase(ext, ".jpeg")) return "image/jpeg";
    if (std.ascii.eqlIgnoreCase(ext, ".gif")) return "image/gif";
    if (std.ascii.eqlIgnoreCase(ext, ".webp")) return "image/webp";
    if (std.ascii.eqlIgnoreCase(ext, ".bmp")) return "image/bmp";
    if (std.ascii.eqlIgnoreCase(ext, ".svg")) return "image/svg+xml";
    if (std.ascii.eqlIgnoreCase(ext, ".pdf")) return "application/pdf";
    return "";
}

test "attachment MIME recognizes uppercase extensions without assuming unknown file types" {
    try std.testing.expectEqualStrings("image/jpeg", inferMimeType("photo.JPEG"));
    try std.testing.expectEqualStrings("application/pdf", inferMimeType("file.pdf"));
    try std.testing.expectEqualStrings("", inferMimeType("file.dat"));
}
