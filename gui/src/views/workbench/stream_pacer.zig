//! Thin re-export of `ui.stream_text` for workbench streaming views.
const std = @import("std");
const st = @import("ui").stream_text;

pub const Effect = st.Effect;
pub const Unit = st.Unit;
pub const Context = st.Context;
pub const Config = st.Config;
pub const Boundary = st.Boundary;
pub const Sample = st.Sample;
pub const RevealTrack = st.RevealTrack;
pub const StreamReveal = st.StreamReveal;
pub const StreamPacer = st.StreamPacer;
pub const GlyphInfo = st.GlyphInfo;

pub const safeMarkdownStreamEnd = st.safeMarkdownStreamEnd;
pub const snapMarkdownStreamBoundary = st.snapMarkdownStreamBoundary;
pub const fenceStateAt = st.fenceStateAt;
pub const countVisualChars = st.countVisualChars;
pub const applyGlyphsReveal = st.applyGlyphsReveal;
pub const applyLayoutReveal = st.applyLayoutReveal;
pub const applyDecorationReveal = st.applyDecorationReveal;
pub const applyRiseToRange = st.applyRiseToRange;
pub const paintWaitFigure = st.paintWaitFigure;
pub const waitFigureSide = st.waitFigureSide;

test "workbench stream_pacer re-export preserves table, link, stall, and reduced motion guarantees" {
    const table = "| A | B |\n| --- | :---: |\n";
    const rows = table ++ "| 新 | [a](file:///a";
    try std.testing.expectEqual(table.len, safeMarkdownStreamEnd(rows, true));
    try std.testing.expectEqual(table.len, snapMarkdownStreamBoundary(rows, 0, 1, table.len).end);
    const link = "[go](file:///a/long/path/(v2)/module.zig)";
    const rich = link ++ " **bold** \x60code\x60";
    const first = snapMarkdownStreamBoundary(rich, 0, 2, rich.len);
    try std.testing.expectEqual(link.len, first.end);
    try std.testing.expectEqual(@as(usize, 2), first.cost);
    try std.testing.expectEqual(link.len + 9, snapMarkdownStreamBoundary(rich, first.end, first.end + 2, rich.len).end);
    try std.testing.expectEqual(rich.len, snapMarkdownStreamBoundary(rich, link.len + 9, link.len + 11, rich.len).end);

    const part = "一二三 test stream **bold** ";
    const text = part ++ part ++ part ++ part ++ part;
    const partial = text ++ "[tail](url";
    var stalled: StreamPacer = .{};
    stalled.step(0, partial, 2, true, true, false);
    stalled.step(1.5, partial, 2, true, true, false);
    try std.testing.expectEqual(text.len, stalled.shown);
    try std.testing.expect(!stalled.active(1.5));

    var reduced: StreamPacer = .{};
    reduced.step(0, partial, 2, true, true, true);
    try std.testing.expectEqual(text.len, reduced.shown);
    try std.testing.expect(!reduced.active(0));
    reduced.step(0.1, partial, 2, false, false, true);
    try std.testing.expectEqual(partial.len, reduced.shown);

    var bg: StreamPacer = .{};
    bg.step(0, part, 1, true, true, false);
    bg.step(0.5, part, 1, true, false, false);
    bg.shown = part.len;
    bg.pacing = false;
    bg.step(3.0, text, 2, false, false, false);
    try std.testing.expectEqual(text.len, bg.shown);
    try std.testing.expect(!bg.active(3.0));
}
