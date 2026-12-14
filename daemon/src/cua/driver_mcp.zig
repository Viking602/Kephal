//! Minimal MCP stdio client for the computer-use driver (`<driver> mcp`).
//! One call starts the driver, runs initialize and one tools/call, then stops it.
//! The desktop state (apps, windows, cursor) lives in the OS, so a fresh driver
//! process per call sees the same state as a long-lived one.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

pub const Error = error{ DriverTimeout, DriverClosed, DriverProtocol };

/// Run tool `name` with `args_json` (a JSON object) on the driver at `bin`.
/// Returns the JSON-RPC "result" (an MCP CallToolResult) or, when the driver answers
/// with a JSON-RPC error, `{"isError":true,"error":<error>}`.
pub fn callToolAlloc(a: Allocator, bin: []const u8, name: []const u8, args_json: []const u8, timeout_ms: i64) ![]u8 {
    // Spawning needs an Io with an allocator and the environment (PATH, HOME).
    var threaded = std.Io.Threaded.init(a, .{ .environ = .{
        .block = if (builtin.os.tag == .windows) .global else .{ .slice = std.mem.span(std.c.environ) },
    } });
    defer threaded.deinit();
    const io = threaded.io();
    var child = try std.process.spawn(io, .{
        .argv = &.{ bin, "mcp" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
        .create_no_window = true,
    });
    defer child.kill(io);
    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + timeout_ms;
    var reader: LineReader = .{ .io = io, .file = child.stdout.?, .deadline = deadline };
    defer reader.buf.deinit(a);
    const stdin = child.stdin.?;

    try stdin.writeStreamingAll(io,
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"kephal","version":"0.2.0"}}}
    ++ "\n");
    const init = try reader.awaitResponse(a, 1);
    a.free(init);
    try stdin.writeStreamingAll(io, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n");

    const name_json = try std.json.Stringify.valueAlloc(a, name, .{});
    defer a.free(name_json);
    const call = try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{{\"name\":{s},\"arguments\":{s}}}}}\n", .{ name_json, args_json });
    defer a.free(call);
    try stdin.writeStreamingAll(io, call);
    return reader.awaitResponse(a, 2);
}

const LineReader = struct {
    io: std.Io,
    file: std.Io.File,
    deadline: i64,
    buf: std.ArrayList(u8) = .empty,

    /// Read lines until the response with `id` arrives. Returns its result (or error) JSON.
    fn awaitResponse(self: *LineReader, a: Allocator, id: i64) ![]u8 {
        while (true) {
            const line = try self.nextLine(a);
            defer a.free(line);
            const parsed = std.json.parseFromSlice(std.json.Value, a, line, .{}) catch continue;
            defer parsed.deinit();
            if (parsed.value != .object) continue;
            const o = parsed.value.object;
            const got = o.get("id") orelse continue; // a notification
            if (got != .integer or got.integer != id) continue;
            if (o.get("result")) |r| return std.json.Stringify.valueAlloc(a, r, .{});
            if (o.get("error")) |e| {
                const enc = try std.json.Stringify.valueAlloc(a, e, .{});
                defer a.free(enc);
                return std.fmt.allocPrint(a, "{{\"isError\":true,\"error\":{s}}}", .{enc});
            }
            return Error.DriverProtocol;
        }
    }

    fn nextLine(self: *LineReader, a: Allocator) ![]u8 {
        const io = self.io;
        while (true) {
            if (std.mem.indexOfScalar(u8, self.buf.items, '\n')) |nl| {
                const line = try a.dupe(u8, std.mem.trim(u8, self.buf.items[0..nl], " \t\r"));
                const rest = self.buf.items.len - (nl + 1);
                std.mem.copyForwards(u8, self.buf.items[0..rest], self.buf.items[nl + 1 ..]);
                self.buf.shrinkRetainingCapacity(rest);
                return line;
            }
            if (builtin.os.tag != .windows) {
                const now = std.Io.Clock.awake.now(io).toMilliseconds();
                if (now >= self.deadline) return Error.DriverTimeout;
                var fds = [_]std.posix.pollfd{.{ .fd = self.file.handle, .events = std.posix.POLL.IN, .revents = 0 }};
                const n = try std.posix.poll(&fds, @intCast(@min(self.deadline - now, 1000)));
                if (n == 0) continue;
            }
            var chunk: [4096]u8 = undefined;
            const got = self.file.readStreaming(io, &.{&chunk}) catch return Error.DriverClosed;
            if (got == 0) return Error.DriverClosed;
            try self.buf.appendSlice(a, chunk[0..got]);
        }
    }
};

test "driver MCP client runs initialize and one tools/call on a stdio driver" {
    const a = std.testing.allocator;
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.Io.Threaded.global_single_threaded.io();
    const path = @import("../test_tmp.zig").path("driver-mcp-unit-test");
    {
        var f = try std.Io.Dir.cwd().createFile(io, path, .{});
        defer f.close(io);
        try f.writeStreamingAll(io,
            \\#!/bin/sh
            \\[ "$1" = "mcp" ] || exit 2
            \\while IFS= read -r line; do
            \\  case "$line" in
            \\    *'"id":1'*) echo '{"jsonrpc":"2.0","id":1,"result":{"capabilities":{}}}' ;;
            \\    *'"get_screen_size"'*) echo '{"jsonrpc":"2.0","method":"notifications/progress"}'; echo '{"jsonrpc":"2.0","id":2,"result":{"content":[{"type":"text","text":"1920x1080"}]}}' ;;
            \\    *'"tools/call"'*) echo '{"jsonrpc":"2.0","id":2,"error":{"code":-32602,"message":"bad tool"}}' ;;
            \\  esac
            \\done
            \\
        );
        try f.setPermissions(io, .executable_file);
    }
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};

    const ok = try callToolAlloc(a, path, "get_screen_size", "{}", 10_000);
    defer a.free(ok);
    try std.testing.expect(std.mem.indexOf(u8, ok, "1920x1080") != null);

    const bad = try callToolAlloc(a, path, "nope", "{}", 10_000);
    defer a.free(bad);
    try std.testing.expect(std.mem.indexOf(u8, bad, "\"isError\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, bad, "bad tool") != null);
}
