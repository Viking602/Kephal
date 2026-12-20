//! Rich content engines used by the chat, code, diff and terminal views.
pub const html = @import("html.zig");
pub const markdown = @import("markdown.zig");
pub const syntax = @import("syntax.zig");
pub const diff = @import("diff.zig");
pub const terminal_vt = @import("terminal_vt.zig");
pub const svg = @import("svg.zig");
pub const kubai = @import("kubai.zig");
pub const ai_logo = @import("ai_logo.zig");
pub const kephal_brand = @import("kephal_brand.zig");
pub const file_icons = @import("file_icons.zig");
pub const icons = @import("icons.zig");
pub const browser_shm = @import("browser_shm.zig");
pub const image_decode = @import("image_decode.zig");

test {
    _ = html;
    _ = @import("rich_tests.zig");
    _ = @import("media_tests.zig");
}
