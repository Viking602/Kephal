//! Some CLI adapters replace undecodable bytes with U+FFFD before sending JSON.
//! Never transcode that JSON again. Only reconstruct fixed diagnostics with
//! recognizable framing, preserving the actual command and its coordinates.
const std = @import("std");
const A = std.mem.Allocator;
const Str = []const u8;

inline fn lossy(comptime bytes: Str) Str {
    @setEvalBranchQuota(100000);
    return comptime std.fmt.comptimePrint("{f}", .{std.unicode.fmtUtf8(bytes)});
}

// Windows PowerShell 5.1 can fail *before* its UTF-8 prelude runs. These are
// the CP936 labels for "所在位置 行:" and " 字符: " as seen by a UTF-8 reader.
const row_label = lossy("\xcb\xf9\xd4\xda\xce\xbb\xd6\xc3 \xd0\xd0:");
const col_label = lossy(" \xd7\xd6\xb7\xfb: ");

fn location(line: Str, buf: []u8) ?Str {
    if (!std.mem.startsWith(u8, line, row_label)) return null;
    const rest = line[row_label.len..];
    const split = std.mem.indexOf(u8, rest, col_label) orelse return null;
    const row = rest[0..split];
    const col = rest[split + col_label.len ..];
    for ([_]Str{ row, col }) |s| {
        if (s.len == 0 or s.len > 10) return null;
        for (s) |c| if (!std.ascii.isDigit(c)) return null;
    }
    return std.fmt.bufPrint(buf, "所在位置 行:{s} 字符: {s}", .{ row, col }) catch null;
}

fn field(line: Str, name: Str) ?Str {
    const split = std.mem.indexOfScalar(u8, line, ':') orelse return null;
    if (!std.mem.eql(u8, std.mem.trim(u8, line[0..split], " \t"), name)) return null;
    return std.mem.trim(u8, line[split + 1 ..], " \t\r");
}

// Compare the complete fixed parts of the original CP936 message, even on
// clients without a Windows code page converter. Keep only intact ASCII tokens.
fn legacy(comptime hex: Str) Str {
    @setEvalBranchQuota(100000);
    var bytes: [hex.len / 2]u8 = undefined;
    return lossy(std.fmt.hexToBytes(&bytes, hex) catch unreachable);
}

const diagnostics = .{
    .{ "MissingArgument", "参数列表中缺少参量。", legacy("b2cecafdc1d0b1edd6d0c8b1c9d9b2cec1bfa1a3") },
    .{ "MissingEndCurlyBrace", "语句块或类型定义中缺少右“}”。", legacy("d3efbee4bfe9bbf2c0e0d0cdb6a8d2e5d6d0c8b1c9d9d3d2a1b07da1b1a1a3") },
    .{ "MissingEndParenthesisInExpression", "表达式中缺少右“)”。", legacy("b1edb4efcabdd6d0c8b1c9d9d3d2a1b029a1b1a1a3") },
    .{ "EmptyPipeElement", "不允许使用空管道元素。", legacy("b2bbd4cad0edcab9d3c3bfd5b9dcb5c0d4aacbd8a1a3") },
    .{ "MissingFileSpecification", "重定向运算符后面缺少文件规范。", legacy("d6d8b6a8cff2d4cbcbe3b7fbbaf3c3e6c8b1c9d9cec4bcfeb9e6b7b6a1a3") },
    .{ "MissingPropertyName", "引用运算符后面缺少属性名称。", legacy("d2fdd3c3d4cbcbe3b7fbbaf3c3e6c8b1c9d9caf4d0d4c3fbb3c6a1a3") },
    .{ "InvalidEndOfLine", "标记“{s}”不是此版本中的有效语句分隔符。", legacy("b1eabcc7a1b0"), legacy("a1b1b2bbcac7b4cbb0e6b1bed6d0b5c4d3d0d0a7d3efbee4b7d6b8f4b7fba1a3") },
    .{ "TerminatorExpectedAtEndOfString", "字符串缺少终止符: {s}。", legacy("d7d6b7fbb4aec8b1c9d9d6d5d6b9b7fb3a20"), legacy("a1a3") },
    .{ "UnexpectedToken", "表达式或语句中包含意外的标记“{s}”。", legacy("b1edb4efcabdbbf2d3efbee4d6d0b0fcbaacd2e2cde2b5c4b1eabcc7a1b0"), legacy("a1b1a1a3") },
    .{ "MissingExpressionAfterOperator", "一元运算符“{s}”后面缺少表达式。", legacy("d2bbd4aad4cbcbe3b7fba1b0"), legacy("a1b1baf3c3e6c8b1c9d9b1edb4efcabda1a3") },
    .{ "MissingExpressionAfterToken", "“{s}”后面缺少表达式。", legacy("a1b0"), legacy("a1b1baf3c3e6c8b1c9d9b1edb4efcabda1a3") },
};

fn parserMessage(line: Str, following: Str, grouped: bool, buf: []u8) ?Str {
    // A group of parser diagnostics has just one error ID (the first one).
    // Only allow other IDs inside a chain of location + source + caret frames.
    var id: Str = "";
    if (!std.mem.startsWith(u8, following, row_label)) {
        var lines = std.mem.splitScalar(u8, following, '\n');
        const category = field(lines.next() orelse return null, "+ CategoryInfo") orelse return null;
        if (!std.mem.startsWith(u8, category, "ParserError:")) return null;
        id = field(lines.next() orelse return null, "+ FullyQualifiedErrorId") orelse return null;
    } else if (!grouped) return null;
    inline for (diagnostics) |d| {
        if (grouped or std.mem.eql(u8, id, d[0])) {
            if (d.len == 3) {
                if (std.mem.eql(u8, line, d[2])) return d[1];
            } else if (line.len > d[2].len + d[3].len and std.mem.startsWith(u8, line, d[2]) and std.mem.endsWith(u8, line, d[3])) {
                const token = line[d[2].len .. line.len - d[3].len];
                for (token) |c| if (!std.ascii.isPrint(c)) return null;
                return std.fmt.bufPrint(buf, d[1], .{token}) catch null;
            }
        }
    }
    return null;
}

const wsl_notice = "wsl: 检测到 localhost 代理配置，但未镜像到 WSL。NAT 模式下的 WSL 不支持 localhost 代理。\r\n";
// Older sessions can contain this UTF-16LE notice followed by regular UTF-8.
// Match its entire lossy byte sequence, including the embedded NULs.
const wsl_damaged = blk: {
    @setEvalBranchQuota(100000);
    const wide = std.unicode.utf8ToUtf16LeStringLiteral(wsl_notice);
    const bytes: [(wide.len + 1) * 2]u8 = @bitCast(wide.*);
    break :blk lossy(bytes[0 .. wide.len * 2]);
};
// Some adapters use one replacement per run of invalid bytes.
const wsl_compact = blk: {
    @setEvalBranchQuota(100000);
    const pair = "\u{fffd}\u{fffd}";
    var bytes: [std.mem.replacementSize(u8, wsl_damaged, pair, "\u{fffd}")]u8 = undefined;
    _ = std.mem.replace(u8, wsl_damaged, pair, "\u{fffd}", &bytes);
    break :blk bytes;
};

/// Returns an owned result only if a diagnostic changed.
pub fn repairAlloc(a: A, text: Str) A.Error!?[]u8 {
    if (std.mem.indexOf(u8, text, "\u{fffd}") == null) return null;
    const powershell = std.mem.indexOf(u8, text, "ParserError:") != null;
    if (!powershell and std.mem.indexOf(u8, text, "w\x00s\x00l\x00:") == null) return null;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var copied: usize = 0;
    var pos: usize = 0;
    var grouped = false;
    var frame: enum { none, source, caret, message } = .none;
    while (pos < text.len) {
        const notice_len = if (std.mem.startsWith(u8, text[pos..], wsl_damaged))
            wsl_damaged.len
        else if (std.mem.startsWith(u8, text[pos..], &wsl_compact))
            wsl_compact.len
        else
            0;
        if (notice_len > 0) {
            try out.appendSlice(a, text[copied..pos]);
            try out.appendSlice(a, wsl_notice);
            pos += notice_len;
            copied = pos;
            frame = .none;
            grouped = false;
            continue;
        }
        const end = std.mem.indexOfScalarPos(u8, text, pos, '\n') orelse text.len;
        const line = std.mem.trimEnd(u8, text[pos..end], "\r");
        const next = @min(end + 1, text.len);
        if (powershell) {
            var buf: [512]u8 = undefined;
            const header = location(line, &buf);
            const more = frame == .message and std.mem.startsWith(u8, text[next..], row_label);
            const in_group = frame == .message and (grouped or more);
            const fixed_line = header orelse if (std.mem.indexOf(u8, line, "\u{fffd}") != null)
                parserMessage(line, text[next..], in_group, &buf)
            else
                null;
            if (fixed_line) |fixed| {
                try out.appendSlice(a, text[copied..pos]);
                try out.appendSlice(a, fixed);
                copied = pos + line.len;
            }
            if (frame == .message) grouped = more;
            frame = if (header != null) .source else switch (frame) {
                .source => if (std.mem.startsWith(u8, line, "+ ")) .caret else .none,
                .caret => if (std.mem.startsWith(u8, line, "+ ") and std.mem.indexOfScalar(u8, line, '~') != null) .message else .none,
                else => .none,
            };
            if (frame == .none and !more) grouped = false;
        }
        pos = next;
    }
    if (copied == 0) return null;
    try out.appendSlice(a, text[copied..]);
    return try out.toOwnedSlice(a);
}

const error_fields = "\r\n    + CategoryInfo          : ParserError: (:) [], ParentContainsErrorRecordException\r\n    + FullyQualifiedErrorId : ";

test "PowerShell parser diagnostics keep source, caret, coordinates and error ID" {
    const a = std.testing.allocator;
    const source = "\r\n+ rg foo gui/src/platform/{win32,macos}.zig\r\n+                               ~\r\n";
    const message = diagnostics[0][2];
    const tail = error_fields ++ "MissingArgument\r\n \r\n";
    const text = "前文\n" ++ row_label ++ "16" ++ col_label ++ "219" ++ source ++ message ++ tail;
    const result = (try repairAlloc(a, text)).?;
    defer a.free(result);
    try std.testing.expectEqualStrings("前文\n所在位置 行:16 字符: 219" ++ source ++ "参数列表中缺少参量。" ++ tail, result);
    try std.testing.expect(try repairAlloc(a, result) == null);
    try std.testing.expect(try repairAlloc(a, message ++ error_fields ++ "OtherError") == null);
    try std.testing.expect(try repairAlloc(a, "文本\u{fffd}" ++ tail) == null);
    try std.testing.expect(try repairAlloc(a, "Write-Output " ++ message) == null);
}

test "damaged UTF-16 WSL notice can precede normal UTF-8 or another diagnostic" {
    const a = std.testing.allocator;
    const rest = "中文输出 🐧\n";
    const fixed = (try repairAlloc(a, wsl_damaged ++ rest ++ wsl_compact)).?;
    defer a.free(fixed);
    try std.testing.expectEqualStrings(wsl_notice ++ rest ++ wsl_notice, fixed);
    try std.testing.expect(try repairAlloc(a, "w\x00s\x00l\x00:\x00\u{fffd}") == null);
}

test "one PowerShell error record may cover multiple locations with different diagnostic IDs" {
    const a = std.testing.allocator;
    const pos = row_label ++ "1" ++ col_label ++ "7";
    const source = "\r\n+ $x = ,bad\r\n+       ~\r\n";
    const tail = error_fields ++ "MissingExpressionAfterOperator";
    const raw = pos ++ source ++ "һԪ�������,������ȱ�ٱ���ʽ��\r\n" ++ pos ++ source ++ "����ʽ������а�������ı�ǡ�bad����" ++ tail;
    const fixed = (try repairAlloc(a, raw)).?;
    defer a.free(fixed);
    const clean = "所在位置 行:1 字符: 7" ++ source;
    try std.testing.expectEqualStrings(clean ++ "一元运算符“,”后面缺少表达式。\r\n" ++ clean ++ "表达式或语句中包含意外的标记“bad”。" ++ tail, fixed);
}
