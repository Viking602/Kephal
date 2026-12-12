// Copyright (c) 2026 Bintis@Xiryn
// SPDX-License-Identifier: MIT
const std = @import("std");
const opts = @import("kit_options");

pub const Features = struct {
    lean: bool = false,
    glass: bool = true,
    surfaces: bool = true,
    rich_text: bool = true,
    markdown: bool = true,
    code_view: bool = true,
    diff_view: bool = true,
    terminal: bool = true,
    charts: bool = true,
    overlays_extra: bool = true,
    widgets_extra: bool = true,
    image_formats: bool = true,
    webview_multi: bool = true,
    appearance: bool = true,
    flex_shrink: bool = true,
    borrowed_catalogs: bool = false,
    release_fontconfig: bool = false,
    rest_ms: u32 = 500,
};

pub const active: Features = blk: {
    var out: Features = .{};
    for (@typeInfo(Features).@"struct".field_names) |name| {
        @field(out, name) = @field(opts, name);
    }
    break :blk out;
};

test "active feature struct matches build options" {
    try std.testing.expectEqual(opts.glass, active.glass);
    try std.testing.expectEqual(opts.markdown, active.markdown);
    try std.testing.expectEqual(opts.charts, active.charts);
    try std.testing.expectEqual(opts.image_formats, active.image_formats);
}
