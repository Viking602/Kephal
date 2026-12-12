//! System-1 Judgment HTTP Client (`qybaihe/mude-1.0` / `/v1/systemone`, default port 8790).
const std = @import("std");
const http = @import("../net/http.zig");
const Allocator = std.mem.Allocator;

pub const default_port: u16 = 8790;

pub fn evaluateJsonAlloc(a: Allocator, base_url: []const u8, payload_json: []const u8) ![]u8 {
    const base = if (base_url.len > 0) std.mem.trimEnd(u8, base_url, "/") else "http://127.0.0.1:8790";
    const url = try std.fmt.allocPrint(a, "{s}/v1/systemone", .{base});
    defer a.free(url);
    const resp = try http.fetch(a, .{
        .method = "POST",
        .url = url,
        .headers = &.{.{ .name = "Content-Type", .value = "application/json" }},
        .body = payload_json,
        .timeout_ms = 60_000,
    });
    defer resp.deinit(a);
    if (resp.status < 200 or resp.status >= 300) return error.JudgeFailed;
    return a.dupe(u8, resp.body);
}
