pub const selection = @import("core").selection;
pub const wallpaper_art = @import("wallpaper_art.zig");
pub const wallpaper = @import("wallpaper.zig");
pub const theme = @import("theme.zig");
pub const text = @import("text.zig");
pub const scene = @import("scene.zig");
pub const platform = @import("platform");
pub const icon_renderer = @import("icon_renderer.zig");
pub const liquid = @import("liquid.zig");
pub const glass = @import("glass.zig");
pub const kubai_motion = @import("kubai_motion.zig");
pub const stream_text = @import("stream_text.zig");
pub const effort_slider = @import("effort_slider.zig");
pub const mermaid = @import("mermaid.zig");
pub const widgets = @import("widgets.zig");
pub const static_markdown = @import("static_markdown.zig");
pub const tester = @import("tester.zig");
pub const gpu = @import("gpu");

test {
    _ = wallpaper_art;
    _ = wallpaper;
    _ = widgets;
    _ = static_markdown;
    _ = liquid;
    _ = @import("widget_overlays.zig");
    _ = @import("toast.zig");
    _ = glass;
    _ = platform;
    _ = stream_text;
    _ = mermaid;
    _ = kubai_motion;
}
