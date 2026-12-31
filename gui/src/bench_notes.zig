//! Shared inputs for the headless parser and settings paint benchmarks.
const Str = []const u8;
const note =
    "## Desktop update\n\n" ++
    "Read [the notes](https://example.org/release) and **review** the changes.\n\n" ++
    "- Fixed the scrollbar\n- [x] 修复中文输入\n\n" ++
    "| Platform | Status |\n| --- | --- |\n| Linux | ready |\n\n" ++
    "~~~zig\nconst value = 1;\n~~~\n\n";

fn repeated(comptime part: Str, comptime count: usize) Str {
    @setEvalBranchQuota(10_000);
    var result: Str = "";
    for (0..count) |_| result = result ++ part;
    return result;
}

const prose = repeated("Some text and more long text in a paragraph with some symbols. ", 96);

pub const Case = struct { name: Str, source: Str, extended: bool };
pub const cases = [_]Case{
    .{ .name = "mixed", .source = repeated(note, 8), .extended = false },
    .{ .name = "short", .source = "## Fixes\n\n- Launch faster\n- **Open** a [new project](https://example.org/docs)\n", .extended = false },
    .{ .name = "extended", .source = note ++ "[docs][d] &amp; https://example.org.\n\n[d]: https://example.org/\n", .extended = true },
    // Vary density separately from byte length to catch over-reserving
    // styles for long code, or reallocating for every individual list item.
    .{ .name = "plain", .source = prose, .extended = false },
    .{ .name = "code", .source = "~~~\n" ++ prose ++ "\n~~~\n", .extended = false },
    .{ .name = "bullets", .source = repeated("- tiny\n", 120), .extended = false },
    .{ .name = "links", .source = repeated("[Code](https://example.org) **strong** ", 64), .extended = false },
    .{ .name = "releases", .source = repeated(note, 56), .extended = false },
};
