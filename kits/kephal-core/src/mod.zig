//! Renderer-independent UI state. Rectangles use logical pixels. Timelines
//! keep document offsets in f64 and expose half-open visible row ranges.
//! Editor selection, IME and completion ranges use UTF-8 byte offsets.
//! Hosts supply intrinsic measurement, input timestamps and frame deltas.
pub const geometry = @import("geometry.zig");
pub const layout = @import("layout.zig");
pub const virtual_list = @import("virtual_list.zig");
pub const editor_core = @import("editor_core.zig");
pub const motion = @import("motion.zig");
pub const utf8 = @import("utf8.zig");
pub const search = @import("search.zig");
pub const selection = @import("selection.zig");
pub const popover = @import("popover.zig");
pub const profiler = @import("profiler.zig");

test {
    _ = geometry;
    _ = layout;
    _ = virtual_list;
    _ = editor_core;
    _ = motion;
    _ = utf8;
    _ = search;
    _ = selection;
    _ = popover;
    _ = profiler;
    _ = @import("core_tests.zig");
}
