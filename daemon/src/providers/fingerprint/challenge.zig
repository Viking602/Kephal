//! Challenge prompt generator (`sdk/go/challenge.go`, MIT License, Ikaleio/dubias).
const std = @import("std");
const types = @import("types.zig");
const Allocator = std.mem.Allocator;

pub const templates_json: []const u8 = @embedFile("templates.json");

const Language = struct {
    id: []const u8 = "",
    space: []const u8 = "",
    openings: []const []const u8 = &.{},
    actions: []const []const u8 = &.{},
    request: []const u8 = "",
    rules: []const u8 = "",
    endings: []const []const u8 = &.{},
    separators: []const []const u8 = &.{},
    start: []const u8 = "",
};

const TemplateFile = struct {
    languages: []const Language = &.{},
};

fn randomU64() u64 {
    var bytes: [8]u8 = undefined;
    std.Io.Threaded.global_single_threaded.io().randomSecure(&bytes) catch {
        const now = std.Io.Clock.real.now(std.Io.Threaded.global_single_threaded.io()).toNanoseconds();
        std.mem.writeInt(i64, &bytes, @truncate(now), .little);
    };
    return std.mem.readInt(u64, &bytes, .little);
}

fn randomIndex(n: usize) usize {
    return @intCast(randomU64() % @as(u64, @intCast(n)));
}

fn choose(values: []const []const u8) []const u8 {
    return values[randomIndex(values.len)];
}

fn uuidV4Alloc(a: Allocator) ![]u8 {
    var b: [16]u8 = undefined;
    std.Io.Threaded.global_single_threaded.io().randomSecure(&b) catch {
        const v1 = randomU64();
        const v2 = randomU64() ^ 0x9e3779b97f4a7c15;
        std.mem.writeInt(u64, b[0..8], v1, .little);
        std.mem.writeInt(u64, b[8..16], v2, .little);
    };
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    const h = std.fmt.bytesToHex(b, .lower);
    return std.fmt.allocPrint(a, "{s}-{s}-{s}-{s}-{s}", .{ h[0..8], h[8..12], h[12..16], h[16..20], h[20..32] });
}

fn replaceOnceAlloc(a: Allocator, hay: []const u8, needle: []const u8, repl: []const u8) ![]u8 {
    const idx = std.mem.indexOf(u8, hay, needle) orelse return a.dupe(u8, hay);
    return std.mem.concat(a, u8, &.{ hay[0..idx], repl, hay[idx + needle.len ..] });
}

/// Generates 1..3 randomized multi-language integer challenges (distinct counts in 292..332).
/// Strings are allocated inside `ar`.
pub fn generateChallengesAlloc(ar: Allocator, count: usize) ![]types.Challenge {
    if (count < 1 or count > 3) return error.InvalidChallengeCount;
    const parsed = try std.json.parseFromSliceLeaky(TemplateFile, ar, templates_json, .{ .ignore_unknown_fields = true });
    if (parsed.languages.len == 0) return error.InvalidTemplates;

    var avail: [41]usize = undefined;
    for (0..41) |i| avail[i] = 292 + i;
    var avail_len: usize = 41;

    const out = try ar.alloc(types.Challenge, count);
    var num_buf: [16]u8 = undefined;
    for (0..count) |idx| {
        const k = randomIndex(avail_len);
        const length = avail[k];
        std.mem.copyForwards(usize, avail[k .. avail_len - 1], avail[k + 1 .. avail_len]);
        avail_len -= 1;

        const lang = parsed.languages[randomIndex(parsed.languages.len)];
        const count_str = std.fmt.bufPrint(&num_buf, "{d}", .{length}) catch unreachable;
        const req1 = try replaceOnceAlloc(ar, lang.request, "{action}", choose(lang.actions));
        const req2 = try replaceOnceAlloc(ar, req1, "{count}", count_str);
        const parts = [6][]const u8{
            choose(lang.openings),
            req2,
            lang.rules,
            choose(lang.endings),
            choose(lang.separators),
            lang.start,
        };
        const prompt = try std.mem.join(ar, lang.space, &parts);
        const uid = try uuidV4Alloc(ar);
        out[idx] = .{
            .id = try std.fmt.allocPrint(ar, "probe-{d}-{s}", .{ idx + 1, uid }),
            .expected_count = length,
            .prompt = prompt,
        };
    }
    return out;
}
