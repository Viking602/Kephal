//! Resolve provider endpoints before constructing runtime-specific CLI options.
//! Derived URLs live in the caller's arena.
const std = @import("std");
const catalog = @import("catalog.zig");
const Allocator = std.mem.Allocator;
const ObjectMap = std.json.ObjectMap;
const getStr = @import("shared").fields.trimmedString;
pub const Wire = enum { responses, completions, anthropic, google };
pub const Target = enum { opencode, dim };

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

fn wireFor(api: catalog.Api) ?Wire {
    return switch (api) {
        .openai_responses => .responses,
        .openai_completions => .completions,
        .anthropic => .anthropic,
        .google => .google,
        else => null,
    };
}

fn preferredNative(m: ObjectMap) ?Wire {
    const eps = m.get("native_endpoints") orelse return null;
    if (eps != .array) return null;
    for (eps.array.items) |e| if (e == .string) {
        var buf: [64]u8 = undefined;
        const t = trim(e.string);
        if (t.len > buf.len) continue;
        const low = buf[0..t.len];
        std.ascii.lowerString(low, t);
        const table = [_]struct { w: Wire, names: []const []const u8 }{
            .{ .w = .anthropic, .names = &.{ "/v1/messages", "messages", "anthropic-messages", "anthropic_messages" } },
            .{ .w = .responses, .names = &.{ "/v1/responses", "responses", "openai-responses" } },
            .{ .w = .completions, .names = &.{ "/v1/chat/completions", "chat-completions", "openai-completions" } },
            .{ .w = .google, .names = &.{ "/v1beta/generatecontent", "generate-content", "interactions", "google-generative-ai" } },
        };
        for (table) |row| for (row.names) |n| if (std.mem.eql(u8, low, n)) return row.w;
    };
    return null;
}

fn prefersAnthropic(m: ObjectMap) bool {
    const eps = m.get("native_endpoints") orelse return false;
    if (eps != .array) return false;
    var messages = false;
    var responses = false;
    for (eps.array.items) |e| if (e == .string) {
        const t = trim(e.string);
        for ([_][]const u8{ "/v1/messages", "anthropic-messages", "anthropic_messages" }) |n| {
            if (std.ascii.eqlIgnoreCase(t, n)) messages = true;
        }
        for ([_][]const u8{ "/v1/responses", "responses", "openai-responses" }) |n| {
            if (std.ascii.eqlIgnoreCase(t, n)) responses = true;
        }
    };
    return messages and !responses;
}

const Urls = [@typeInfo(Wire).@"enum".field_names.len][]const u8;
const empty_urls: Urls = @splat("");

fn deriveMultiUrls(ar: Allocator, base: []const u8, target: Target) !Urls {
    var urls = empty_urls;
    const u = catalog.Url.parse(base) orelse return urls;
    const go = switch (target) {
        .dim => catalog.isOpenCodeHost(u.host),
        .opencode => catalog.isOpenCodeGoPath(u.path),
    };
    if (go) {
        const root = try catalog.openCodeGoRootAlloc(ar, base);
        const openai = try std.mem.concat(ar, u8, &.{ root, "/openai/v1" });
        urls[@backingInt(Wire.responses)] = openai;
        urls[@backingInt(Wire.completions)] = openai;
        urls[@backingInt(Wire.anthropic)] = try std.mem.concat(ar, u8, &.{ root, "/anthropic" });
        urls[@backingInt(Wire.google)] = try std.mem.concat(ar, u8, &.{ root, "/google/v1beta" });
    } else if (catalog.multiPaths(u)) |paths| {
        if (target == .dim and !paths.dim) return urls;
        urls[@backingInt(Wire.completions)] = try std.mem.concat(ar, u8, &.{ u.origin, paths.completions });
        urls[@backingInt(Wire.anthropic)] = try std.mem.concat(ar, u8, &.{ u.origin, paths.anthropic });
    } else if (target == .opencode) {
        const root = catalog.multiRoot(u.path);
        urls[@backingInt(Wire.completions)] = try std.mem.concat(ar, u8, &.{ u.origin, root, "/v1" });
        urls[@backingInt(Wire.anthropic)] = try std.mem.concat(ar, u8, &.{ u.origin, root });
    }
    return urls;
}

fn applyOverrides(urls: *Urls, p: ObjectMap) void {
    const pu = p.get("protocol_urls") orelse return;
    if (pu != .object) return;
    var it = pu.object.iterator();
    while (it.next()) |kv| if (kv.value_ptr.* == .string) {
        const val = std.mem.trimEnd(u8, trim(kv.value_ptr.string), "/");
        if (val.len == 0) continue;
        if (wireFor(catalog.normalizeApi(kv.key_ptr.*))) |w| urls[@backingInt(w)] = val;
    };
}

pub const Endpoint = struct { wire: Wire, url: []const u8 };

/// Resolve the provider protocol and base URL without creating any CLI configuration.
pub fn resolve(ar: Allocator, p: ObjectMap, m: ObjectMap, target: Target) !?Endpoint {
    const api = if (catalog.isMagpieProvider(getStr(p, "id"), getStr(p, "api"))) catalog.Api.magpie else catalog.normalizeApi(getStr(p, "api"));
    const base = std.mem.trimEnd(u8, getStr(p, "base_url"), "/");
    switch (api) {
        .magpie => {
            const root = catalog.magpieRoot(base);
            if (root.len == 0) return null;
            // Dim's Magpie bridge speaks Responses or Anthropic. OpenCode
            // additionally supports the first native protocol declared by the model.
            const native = if (target == .opencode) preferredNative(m) else null;
            const wire: Wire = native orelse if (prefersAnthropic(m)) Wire.anthropic else Wire.responses;
            const url = switch (wire) {
                .anthropic => root,
                .google => try std.mem.concat(ar, u8, &.{ root, "/v1beta" }),
                .responses, .completions => try std.mem.concat(ar, u8, &.{ root, "/v1" }),
            };
            return .{ .wire = wire, .url = url };
        },
        .multi => {
            var urls = try deriveMultiUrls(ar, base, target);
            applyOverrides(&urls, p);
            if (preferredNative(m)) |w| if (urls[@backingInt(w)].len > 0) return .{ .wire = w, .url = urls[@backingInt(w)] };
            const mid = getStr(m, "id");
            if (std.ascii.findIgnoreCase(mid, "claude") != null and urls[@backingInt(Wire.anthropic)].len > 0) {
                return .{ .wire = .anthropic, .url = urls[@backingInt(Wire.anthropic)] };
            }
            if (target == .opencode and std.ascii.findIgnoreCase(mid, "gemini") != null and urls[@backingInt(Wire.google)].len > 0) {
                return .{ .wire = .google, .url = urls[@backingInt(Wire.google)] };
            }
            for ([_]Wire{ .responses, .completions, .anthropic, .google }) |w| {
                if (urls[@backingInt(w)].len > 0) return .{ .wire = w, .url = urls[@backingInt(w)] };
            }
            if (target == .dim and base.len > 0) return .{ .wire = .completions, .url = base };
            return null;
        },
        else => {
            const w = wireFor(api) orelse return null;
            if (base.len > 0) return .{ .wire = w, .url = base };
            if (target == .dim) return null;
            var urls = empty_urls;
            applyOverrides(&urls, p);
            if (urls[@backingInt(w)].len > 0) return .{ .wire = w, .url = urls[@backingInt(w)] };
            return null;
        },
    }
}

test "multi routes clear protocol suffixes and preserve explicit bases" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const config = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"api":"multi","base_url":"https://opencode.ai/zen/go/openai/v1","protocol_urls":{"anthropic":"https://example.org/override/"}}
    , .{});
    const model = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"id":"example","native_endpoints":["/v1/messages"]}
    , .{});
    for ([_]Target{ .opencode, .dim }) |target| {
        const ep = (try resolve(a, config.object, .empty, target)).?;
        try t.expectEqualStrings("https://opencode.ai/inference/go/openai/v1", ep.url);
        const custom = (try resolve(a, config.object, model.object, target)).?;
        try t.expectEqual(Wire.anthropic, custom.wire);
        try t.expectEqualStrings("https://example.org/override", custom.url);
    }
}

test "Magpie and unrecognized multi hosts retain runtime-specific defaults" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const magpie = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"api":"magpie","base_url":"https://example.org/v1"}
    , .{});
    const model = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"id":"example","native_endpoints":["/v1/chat/completions"]}
    , .{});
    try t.expectEqual(Wire.responses, (try resolve(a, magpie.object, model.object, .dim)).?.wire);
    try t.expectEqual(Wire.completions, (try resolve(a, magpie.object, model.object, .opencode)).?.wire);
    const multi = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"api":"multi","base_url":"https://example.org/relay"}
    , .{});
    try t.expectEqualStrings("https://example.org/relay", (try resolve(a, multi.object, .empty, .dim)).?.url);
    try t.expectEqualStrings("https://example.org/relay/v1", (try resolve(a, multi.object, .empty, .opencode)).?.url);
}
