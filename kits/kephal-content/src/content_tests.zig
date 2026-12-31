const std = @import("std");
const md = @import("markdown.zig");
const syntax = @import("syntax.zig");
const diff = @import("diff.zig");
const t = std.testing;

test "one streamed chat block provides the language and bytes for a code viewport" {
    var doc = md.Document.init(t.allocator);
    defer doc.deinit();
    try doc.feed("# Example\n\n```zig\nconst wide = ");
    try t.expectEqual(md.BlockKind.heading, doc.blocks[0].kind);
    try t.expect(!doc.blocks[1].closed);
    try doc.feed("\"中文\";\n```\n");
    const code = doc.blocks[1];
    try t.expect(code.closed);
    const lang = syntax.normalizeLanguage(doc.text(code.language));
    try t.expectEqual(syntax.Language.zig, lang);
    const line = std.mem.trimEnd(u8, doc.text(code.raw_code), "\r\n");
    var state: syntax.LineState = .{};
    const tokens = try syntax.tokenizeLine(t.allocator, lang, line, &state);
    defer t.allocator.free(tokens);
    try t.expectEqual(syntax.TokenKind.keyword, tokens[0].kind);
    for (tokens) |token| {
        if (token.kind == .string) {
            try t.expectEqualStrings("\"中文\"", line[token.start..][0..token.len]);
            return;
        }
    }
    return error.MissingString;
}

test "unified and split rows share text, numbers, hunk ranges and disjoint intraline changes" {
    const raw = "diff --git a/lib.zig b/lib.zig\n--- a/lib.zig\n+++ b/lib.zig\n" ++
        "@@ -10,4 +20,3 @@ pub fn example\n common\n-const old = x + 10;\n-removed\n+const new = x + 20;\n tail\n" ++
        "@@ -24,0 +35,1 @@\n+fresh\n\\ No newline at end of file\n" ++
        "diff --git a/readme b/readme\n--- a/readme\n+++ b/readme\n@@ -1 +1 @@\n-a\n+b\n";
    var p = try diff.parseUnifiedDiff(t.allocator, raw);
    defer p.deinit();
    try t.expectEqual(@as(usize, 2), p.files.len);
    try t.expectEqualStrings("lib.zig", p.files[0].old_path);
    try t.expectEqual(diff.Span{ .start = 0, .len = 8 }, p.files[0].unified);
    try t.expectEqual(diff.Span{ .start = 0, .len = 7 }, p.files[0].split);
    try t.expectEqual(diff.Span{ .start = 8, .len = 3 }, p.files[1].unified);
    try t.expectEqual(diff.Span{ .start = 7, .len = 2 }, p.files[1].split);
    const header = p.unified_rows[0].header.?;
    try t.expectEqualStrings("pub fn example", header.section);
    try t.expectEqual(diff.LineRange{ .start = 10, .count = 4 }, header.old);
    try t.expectEqual(diff.LineRange{ .start = 20, .count = 3 }, header.new);
    try t.expectEqual(diff.SplitRow{ .left = 0, .right = 0 }, p.split_rows[0]);
    try t.expectEqual(diff.SplitRow{ .left = 2, .right = 4 }, p.split_rows[2]);
    try t.expectEqual(diff.SplitRow{ .left = 3, .right = null }, p.split_rows[3]);
    try t.expectEqual(diff.SplitRow{ .left = null, .right = 7 }, p.split_rows[6]);
    const old = p.unified_rows[2];
    const new = p.unified_rows[4];
    try t.expectEqual(diff.RowKind.del, old.kind);
    try t.expectEqual(diff.RowKind.add, new.kind);
    try t.expectEqual(@as(?usize, 11), old.old_line);
    try t.expectEqual(@as(?usize, 21), new.new_line);
    try t.expectEqual(@as(?usize, null), old.new_line);
    try t.expectEqual(@as(?usize, 13), p.unified_rows[5].old_line);
    try t.expectEqual(@as(?usize, 22), p.unified_rows[5].new_line);
    try t.expectEqualSlices(diff.Span, &.{ .{ .start = 6, .len = 3 }, .{ .start = 16, .len = 1 } }, old.changes);
    try t.expectEqualSlices(diff.Span, old.changes, new.changes);
    try t.expect(p.unified_rows[7].no_newline);
}

test "Git metadata-only changes, quoted byte paths and binary additions" {
    const raw = "diff --git \"a/old space\" \"b/\\346\\226\\260\"\r\n" ++
        "similarity index 100%\r\nrename from old space\r\nrename to \"\\346\\226\\260\"\r\n" ++
        "old mode 100644\r\nnew mode 100755\r\n" ++
        "diff --git a/new.png b/new.png\r\nnew file mode 100644\r\nBinary files /dev/null and b/new.png differ\r\n" ++
        "diff --git a/dead b/dead\r\ndeleted file mode 100755\r\n--- a/dead\r\n+++ /dev/null\r\n@@ -1 +0,0 @@\r\n-gone\r\n" ++
        "diff --git a/from b/to\r\ncopy from from\r\ncopy to to\r\nGIT binary patch\r\n";
    var p = try diff.parseUnifiedDiff(t.allocator, raw);
    defer p.deinit();
    try t.expectEqual(@as(usize, 4), p.files.len);
    try t.expectEqual(diff.FileKind.renamed, p.files[0].kind);
    try t.expectEqualStrings("old space", p.files[0].old_path);
    try t.expectEqualStrings("新", p.files[0].new_path);
    try t.expectEqualStrings("100755", p.files[0].new_mode);
    try t.expectEqual(@as(?u8, 100), p.files[0].similarity);
    try t.expectEqual(diff.FileKind.added, p.files[1].kind);
    try t.expect(p.files[1].binary);
    try t.expectEqual(diff.FileKind.deleted, p.files[2].kind);
    try t.expectEqualStrings("/dev/null", p.files[2].new_path);
    try t.expectEqualStrings("gone", p.unified_rows[1].text);
    try t.expectEqual(diff.FileKind.copied, p.files[3].kind);
    try t.expect(p.files[3].binary);
}

test "native Git payload preserves CR bytes and spaces in a mode-only path" {
    const raw = "diff --git a/one b/two b/one b/two\nold mode 100644\nnew mode 100755\n" ++
        "diff --git a/a b/a\nindex f41ac..de045 100644\n--- a/a\n+++ b/a\n@@ -1 +1 @@\n-x\n+x\r\n";
    var p = try diff.parseUnifiedDiff(t.allocator, raw);
    defer p.deinit();
    try t.expectEqualStrings("one b/two", p.files[0].old_path);
    try t.expectEqualStrings("one b/two", p.files[0].new_path);
    try t.expectEqualStrings("f41ac", p.files[1].old_oid);
    try t.expectEqualStrings("de045", p.files[1].new_oid);
    try t.expectEqualStrings("100644", p.files[1].old_mode);
    try t.expectEqualStrings("x\r", p.unified_rows[2].text);
    try t.expectEqualSlices(diff.Span, &.{.{ .start = 1, .len = 1 }}, p.unified_rows[2].changes);
}

fn parsePatchWith(a: std.mem.Allocator) !void {
    const bytes = "diff --git \"a/old name\" \"b/new name\"\n@@ -1,2 +1,2 @@\n-abc x def\n-q\n+z x hij\n+r\n";
    var patch = try diff.parseUnifiedDiff(a, bytes);
    defer patch.deinit();
    try t.expectEqual(@as(usize, 3), patch.split_rows.len);
}

test "diff parse releases temporary alignments on every allocation failure" {
    try t.checkAllAllocationFailures(t.allocator, parsePatchWith, .{});
}

fn parseLongPair(a: std.mem.Allocator) !void {
    const terms = "a+b+c+d+e+f+g+h+i+j+k+l+m+n+o+p+";
    const prefix = terms ++ terms ++ terms ++ terms;
    const raw = "--- a/x\n+++ b/x\n@@ -1,2 +1,2 @@\n-" ++ prefix ++ "猫\n-log 10\n+" ++ prefix ++ "狗\n+log 20\n";
    var patch = try diff.parseUnifiedDiff(a, raw);
    defer patch.deinit();
    const rows = patch.unified_rows;
    try t.expectEqual(5, rows.len);
    // A long token sequence spills beyond the line workspace. Processing
    // the next pair must keep the first pair's UTF-8 spans intact.
    for ([_]usize{ 1, 3 }) |index| {
        try t.expectEqualSlices(diff.Span, &.{.{ .start = prefix.len, .len = 3 }}, rows[index].changes);
    }
    for ([_]usize{ 2, 4 }) |index| {
        try t.expectEqualSlices(diff.Span, &.{.{ .start = 4, .len = 1 }}, rows[index].changes);
    }
}

test "diff spans survive scratch reuse and long-line allocation failures" {
    try t.checkAllAllocationFailures(t.allocator, parseLongPair, .{});
}

test "bare multi-file patches distinguish header-looking hunk text" {
    const raw = "--- one\tdate\n+++ two\tdate\n@@ -1,2 +1,2 @@\n--- removed\n+++ added\n context\n" ++
        "--- three\n+++ four\n@@ -0,0 +3,2 @@\n+first\n+second";
    var p = try diff.parseUnifiedDiff(t.allocator, raw);
    defer p.deinit();
    try t.expectEqual(@as(usize, 2), p.files.len);
    try t.expectEqualStrings("one", p.files[0].old_path);
    try t.expectEqualStrings("four", p.files[1].new_path);
    try t.expectEqualStrings("-- removed", p.unified_rows[1].text);
    try t.expectEqualStrings("++ added", p.unified_rows[2].text);
    try t.expectEqual(@as(?usize, 4), p.unified_rows[6].new_line);
    try t.expectError(error.InvalidHunk, diff.parseUnifiedDiff(t.allocator, "@@ -overflow +0 @@"));
}

test "intraline UTF-8 spans preserve codepoints, unchanged islands and empty sides" {
    var c = try diff.intraLineDiff(t.allocator, "the 猫 abcdef", "the 狗 abcXdef");
    defer c.deinit(t.allocator);
    try t.expectEqualSlices(diff.Span, &.{.{ .start = 4, .len = 3 }}, c.old);
    try t.expectEqualSlices(diff.Span, &.{ .{ .start = 4, .len = 3 }, .{ .start = 11, .len = 1 } }, c.new);
    var equal = try diff.intraLineDiff(t.allocator, "a.a.a", "a.a.a");
    defer equal.deinit(t.allocator);
    try t.expectEqual(@as(usize, 0), equal.old.len + equal.new.len);
    var inserted = try diff.intraLineDiff(t.allocator, "", "hello");
    defer inserted.deinit(t.allocator);
    try t.expectEqual(@as(usize, 0), inserted.old.len);
    try t.expectEqualSlices(diff.Span, &.{.{ .start = 0, .len = 5 }}, inserted.new);
    var word = try diff.intraLineDiff(t.allocator, "oldSizeA", "newSizeBC");
    defer word.deinit(t.allocator);
    try t.expectEqualSlices(diff.Span, &.{ .{ .start = 0, .len = 3 }, .{ .start = 7, .len = 1 } }, word.old);
    try t.expectEqualSlices(diff.Span, &.{ .{ .start = 0, .len = 3 }, .{ .start = 7, .len = 2 } }, word.new);
    var accented = try diff.intraLineDiff(t.allocator, "café", "cafè");
    defer accented.deinit(t.allocator);
    try t.expectEqualSlices(diff.Span, &.{.{ .start = 3, .len = 2 }}, accented.old);
}
