//! Content models and byte ranges independent of painting, files and sessions.
pub const html = @import("html.zig");
pub const markdown = @import("markdown.zig");
pub const syntax = @import("syntax.zig");
pub const diff = @import("diff.zig");

test {
    _ = html;
    _ = markdown;
    _ = syntax;
    _ = diff;
    _ = @import("content_tests.zig");
}
