//! Built separately for each x86 target. Never run its code before the
//! baseline program has checked the full feature set.
const std = @import("std");
const cpu = @import("cpu.zig");
const strings = @import("strings.zig");
const quad = @import("quad.zig");

const table = cpu.Kernels{
    .scan = scan,
    .unescape = unescape,
    .skip = skip,
    .fractions = if (quad.supported) fractions else null,
};
comptime {
    const target = @import("builtin").target;
    std.debug.assert(cpu.supports(target.cpu, if (quad.supported) .vbmi else .avx2));
    std.debug.assert(!cpu.generic(target, @import("builtin").mode));
    @export(&table, .{ .name = if (quad.supported) "kephal_json_vbmi" else "kephal_json_avx2" });
}

fn status(err: std.json.Scanner.Error) cpu.Status {
    return switch (err) {
        error.UnexpectedEndOfInput => .truncated,
        error.SyntaxError => .invalid,
    };
}

fn scan(ptr: [*]const u8, len: usize, out: ?[*]u8, result: *cpu.Progress) callconv(.c) cpu.Status {
    const in = ptr[0..len];
    const s = (if (out) |dest| strings.scanInto(in, dest[0..len]) else strings.scan(in)) catch |err| return status(err);
    result.* = .{ .read = s.bytes.len, .written = s.len };
    return .ok;
}

fn unescape(ptr: [*]const u8, len: usize, out: [*]u8, size: usize) callconv(.c) void {
    const token: strings.String = .{ .bytes = ptr[0..len], .len = size };
    token.unescape(out[0..size]);
}

fn skip(ptr: [*]const u8, len: usize, result: *usize) callconv(.c) cpu.Status {
    const n = @import("skip.zig").length(ptr[0..len]) catch |err| return status(err);
    // A valid token is never empty. Zero asks for the growable stack.
    result.* = n orelse 0;
    return .ok;
}

fn fractions(ptr: [*]const u8, len: usize, out: [*]f64, cap: usize, result: *cpu.Progress) callconv(.c) void {
    const batch = quad.batch(ptr[0..len], out[0..cap]);
    result.* = .{ .read = batch.bytes, .written = batch.count };
}
