//! Shared inputs for the headless parser and settings paint benchmarks.
const Str = []const u8;
const note =
    "## Desktop update\n\n" ++
    "Read [the notes](https://example.org/release) and **review** the changes.\n\n" ++
    "- Fixed the scrollbar\n- [x] 修复中文输入\n\n" ++
    "| Platform | Status |\n| --- | --- |\n| Linux | ready |\n\n" ++
    "~~~zig\nconst value = 1;\n~~~\n\n";

const long = blk: {
    var s: Str = "";
    for (0..8) |_| s = s ++ note;
    break :blk s;
};

pub const Case = struct { name: Str, source: Str, extended: bool };
pub const cases = [_]Case{
    .{ .name = "mixed", .source = long, .extended = false },
    .{ .name = "short", .source = "## Fixes\n\n- Launch faster\n- **Open** a [new project](https://example.org/docs)\n", .extended = false },
    .{ .name = "extended", .source = note ++ "[docs][d] &amp; https://example.org.\n\n[d]: https://example.org/\n", .extended = true },
};
