const std = @import("std");
pub const Raw = struct {
    bytes: []const u8 = "null",
    pub const json_raw: std.json.Scanner.AllocWhen = .alloc_if_needed;
    pub fn jsonParse(a: std.mem.Allocator, source: anytype, opts: std.json.ParseOptions) !Raw {
        const scanner = if (@TypeOf(source.*) == std.json.Scanner) source else &source.scanner;
        _ = try source.peekNextTokenType();
        const begin = scanner.cursor;
        try source.skipValue();
        const s = scanner.input[begin..scanner.cursor];
        return .{ .bytes = if (opts.allocate == .alloc_always) try a.dupe(u8, s) else s };
    }
    pub fn jsonStringify(raw: Raw, output: *std.json.Stringify) !void {
        try output.beginWriteRaw();
        try output.writer.writeAll(raw.bytes);
        output.endWriteRaw();
    }
};
