//! Model selection and Responses framing shared by the Codex OAuth adapters.
//! A provider-qualified selection is local to Kephal. Only the upstream slug
//! belongs in a Responses request.
const std = @import("std");
const effort = @import("../runtime/effort.zig");
const Allocator = std.mem.Allocator;
const Str = []const u8;

pub const provider_id = "kephal-codex-oauth";
pub const dim_effort_header = "X-Kephal-Codex-Effort";

fn stripProvider(raw: Str) ?Str {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    const slash = std.mem.indexOfScalar(u8, s, '/') orelse return null;
    inline for (.{ "openai-codex", "codex", provider_id }) |prefix| {
        if (std.ascii.eqlIgnoreCase(s[0..slash], prefix)) {
            const id = std.mem.trim(u8, s[slash + 1 ..], " \t\r\n");
            if (id.len == 0 or std.mem.indexOfScalar(u8, id, '/') != null) return null;
            return id;
        }
    }
    return null;
}

/// Compatibility for old saved selections without an explicit provider.
/// Qualified IDs accept new models without guessing a version number.
pub fn modelId(raw: Str) ?Str {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.indexOfScalar(u8, s, '/') != null) return stripProvider(s);
    if (std.ascii.startsWithIgnoreCase(s, "gpt-5") or
        std.ascii.startsWithIgnoreCase(s, "gpt-6") or
        std.ascii.startsWithIgnoreCase(s, "codex-") or
        std.ascii.eqlIgnoreCase(s, "o3") or
        std.ascii.startsWithIgnoreCase(s, "o3-") or
        std.ascii.startsWithIgnoreCase(s, "o4-")) return s;
    return null;
}

pub const Model = struct {
    id: Str = "",
    custom_provider_id: Str = "",
    efforts: ?[]const Str = null,
    context_window: ?struct { default: u64 = 0 } = null,
    max_tokens: u64 = 0,
    reasoning: bool = true,
    input_images: bool = true,
    tool_calling: bool = true,

    pub fn context(self: Model) u64 {
        if (self.context_window) |window| if (window.default > 0) return window.default;
        return 400_000;
    }

    pub fn output(self: Model) u64 {
        return if (self.max_tokens > 0) self.max_tokens else 32_768;
    }
};

/// The turn owns the selected metadata. Never retain slices into actor.probe_json.
pub const Selection = struct {
    model: Model = .{},
    requested_effort: Str = "",

    pub fn fromProbe(ar: Allocator, probe: Str, raw: Str, level: Str) Selection {
        const name = std.mem.sliceTo(raw, '#');
        const id = modelId(name) orelse if (std.mem.indexOfScalar(u8, name, '/') == null) name else return .{};
        if (id.len == 0) return .{};
        const fallback = Selection{ .requested_effort = level };
        const Probe = struct { codex: ?struct { Models: ?[]const Model = null } = null };
        const snapshot = std.json.parseFromSliceLeaky(Probe, ar, probe, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        }) catch return fallback;
        const codex = snapshot.codex orelse return fallback;
        for (codex.Models orelse &.{}) |m| {
            if (m.custom_provider_id.len == 0 and std.mem.eql(u8, id, m.id))
                return .{ .model = m, .requested_effort = level };
        }
        return fallback;
    }

    pub fn resolve(self: Selection, name: Str) ?Str {
        if (self.model.id.len > 0 and std.mem.eql(u8, name, self.model.id)) return name;
        return modelId(name);
    }

    pub fn useUltra(self: Selection) bool {
        if (!self.model.reasoning or !std.ascii.eqlIgnoreCase(self.requested_effort, "ultra")) return false;
        const levels_available = self.model.efforts orelse return true;
        for (levels_available) |level| if (std.ascii.eqlIgnoreCase(level, "ultra")) return true;
        return false;
    }

    /// OpenCode only accepts variants declared in the model capabilities.
    /// When the probe is unavailable, keep the explicit choice for this turn.
    pub fn levels(self: Selection, ar: Allocator, variant: ?Str) ![]const Str {
        if (!self.model.reasoning) return &.{};
        const selected = [_]Str{variant orelse self.requested_effort};
        var out: std.ArrayList(Str) = .empty;
        for (self.model.efforts orelse &selected) |raw| {
            const level = effort.normalize(raw) orelse continue;
            if (level.len == 0 or effort.isPersistent(level)) continue;
            try out.append(ar, level);
        }
        return out.items;
    }
};

fn string(scanner: *std.json.Scanner, ar: Allocator) !Str {
    return switch (try scanner.nextAlloc(ar, .alloc_if_needed)) {
        .string, .allocated_string => |s| s,
        else => error.InvalidResponsesBody,
    };
}

/// Inspect only the envelope. In particular, do not deserialize large image
/// inputs or rewrite model-like strings inside tool schemas and arguments.
/// Return null when the original body can be relayed directly.
pub fn adaptBodyAlloc(a: Allocator, body: Str, dim_ultra: bool) !?[]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    var scanner = std.json.Scanner.initCompleteInput(ar, body);
    defer scanner.deinit();
    if (try scanner.next() != .object_begin) return error.InvalidResponsesBody;
    var model = false;
    var stream = false;
    var store = false;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var offset: usize = 0;
    while (try scanner.peekNextTokenType() != .object_end) {
        const key = try string(&scanner, ar);
        const kind = try scanner.peekNextTokenType();
        const start = scanner.cursor;
        var replacement: ?Str = null;
        if (std.mem.eql(u8, key, "model")) {
            if (model or kind != .string) return error.InvalidResponsesModel;
            model = true;
            const raw = try string(&scanner, ar);
            const id = std.mem.trim(u8, raw, " \t\r\n");
            if (id.len == 0) return error.InvalidResponsesModel;
            const upstream = if (std.mem.indexOfScalar(u8, id, '/') != null)
                stripProvider(id) orelse return error.InvalidResponsesModel
            else
                id;
            if (!std.mem.eql(u8, raw, upstream)) replacement = try std.json.Stringify.valueAlloc(ar, upstream, .{});
        } else {
            if (std.mem.eql(u8, key, "stream")) {
                if (stream) return error.InvalidResponsesBody;
                stream = true;
                if (kind != .true) replacement = "true";
            } else if (std.mem.eql(u8, key, "store")) {
                if (store) return error.InvalidResponsesBody;
                store = true;
                if (kind != .false) replacement = "false";
            }
            try scanner.skipValue();
            if (dim_ultra and kind == .object_begin and std.mem.eql(u8, key, "reasoning")) {
                // Dim only accepts "max" locally. Restore the explicit Codex
                // choice without changing lower-effort requests from the CLI.
                var reasoning = try std.json.parseFromSliceLeaky(std.json.Value, ar, body[start..scanner.cursor], .{});
                if (reasoning.object.getPtr("effort")) |level| {
                    if (level.* == .string and std.mem.eql(u8, level.string, "max")) {
                        level.* = .{ .string = "ultra" };
                        replacement = try std.json.Stringify.valueAlloc(ar, reasoning, .{});
                    }
                }
            }
        }
        if (replacement) |value| {
            try out.appendSlice(a, body[offset..start]);
            try out.appendSlice(a, value);
            offset = scanner.cursor;
        }
    }
    const end = scanner.cursor;
    _ = try scanner.next();
    if (try scanner.next() != .end_of_document or !model) return error.InvalidResponsesBody;
    if (offset == 0 and stream and store) return null;
    try out.appendSlice(a, body[offset..end]);
    if (!stream) try out.appendSlice(a, ",\"stream\":true");
    if (!store) try out.appendSlice(a, ",\"store\":false");
    try out.appendSlice(a, body[end..]);
    return try out.toOwnedSlice(a);
}

const Target = struct { profile: ?u64, suffix: Str, responses: bool };

pub fn target(path: Str) ?Target {
    const prefix = for ([_]Str{ "/_kephal/codex-oauth", "/_kephal/pi-codex" }) |p| {
        if (std.mem.startsWith(u8, path, p) and (path.len == p.len or path[p.len] == '/')) break p;
    } else return null;
    var sub = path[prefix.len..];
    var profile: ?u64 = null;
    if (std.mem.startsWith(u8, sub, "/_profile/")) {
        sub = sub["/_profile/".len..];
        const id = std.mem.sliceTo(sub, '/');
        profile = std.fmt.parseUnsigned(u64, id, 16) catch return null;
        sub = sub[id.len..];
    }
    if (std.mem.startsWith(u8, sub, "/codex/")) sub = sub["/codex".len..];
    if (sub.len == 0) sub = "/responses";
    return .{ .profile = profile, .suffix = sub, .responses = std.mem.eql(u8, std.mem.sliceTo(sub, '?'), "/responses") };
}

test "Codex Responses only normalizes the envelope and preserves payload bytes" {
    const t = std.testing;
    const payload =
        \\"instructions":"keep kephal-codex-oauth/gpt-6.3-astra","tools":[{"type":"function","parameters":{"properties":{"model":{"type":"string"}}}}],
        \\"input":[{"role":"developer","content":"hello"},{"type":"function_call_output","output":"{\"model\":1}"},{"type":"input_image","image_url":"data:image/png;base64,AAA"}],
        \\"reasoning":{"effort":"high"},"max_output_tokens":32768,"metadata":{"id":1234567890123456789012345}
    ;
    const expected = "{\"model\":\"gpt-6.3-astra\"," ++ payload ++ ",\"stream\":true,\"store\":false}";
    try t.expect(try adaptBodyAlloc(t.allocator, expected, false) == null);
    inline for (.{ "kephal-codex-oauth/", "codex/", "openai-codex\\/", "OPENAI-CODEX/", "" }) |prefix| {
        const raw = "{\"model\":\"" ++ prefix ++ "gpt-6.3-astra\"," ++ payload ++ "}";
        const body = (try adaptBodyAlloc(t.allocator, raw, false)).?;
        defer t.allocator.free(body);
        try t.expectEqualStrings(expected, body);
    }
    const legacy = (try adaptBodyAlloc(t.allocator,
        \\{ "store" : true, "stream":false, "mo\u0064el" : "codex/gpt-6.2-sol" }
    , false)).?;
    defer t.allocator.free(legacy);
    try t.expectEqualStrings(
        \\{ "store" : false, "stream":true, "mo\u0064el" : "gpt-6.2-sol" }
    , legacy);
    try t.expectError(error.InvalidResponsesModel, adaptBodyAlloc(t.allocator, "{\"model\":\"codex/\"}", false));
    try t.expectError(error.InvalidResponsesModel, adaptBodyAlloc(t.allocator, "{\"model\":\"other/a\"}", false));
    try t.expectError(error.InvalidResponsesModel, adaptBodyAlloc(t.allocator, "{\"model\":\"codex/m\",\"model\":\"n\"}", false));
    try t.expectError(error.InvalidResponsesBody, adaptBodyAlloc(t.allocator, "{\"input\":{\"model\":\"x\"}}", false));
}

test "Dim only restores ultra for explicit max requests on a shared ultra connection" {
    const t = std.testing;
    const body =
        \\{"model":"gpt-6.3-astra","stream":true,"store":false,"reasoning":{"effort":"max","summary":"detailed"}}
    ;
    try t.expect(try adaptBodyAlloc(t.allocator, body, false) == null);
    const result = (try adaptBodyAlloc(t.allocator, body, true)).?;
    defer t.allocator.free(result);
    try t.expectEqualStrings(
        \\{"model":"gpt-6.3-astra","stream":true,"store":false,"reasoning":{"effort":"ultra","summary":"detailed"}}
    , result);
    try t.expect(try adaptBodyAlloc(t.allocator,
        \\{"model":"gpt-6.3-astra","stream":true,"store":false,"reasoning":{"effort":"low"}}
    , true) == null);
}

test "Codex OAuth selection uses advertised model IDs and reasoning levels" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const probe =
        \\{"codex":{"Models":[{"id":"next-release","context_window":{"default":900000},"efforts":["high","max","persistent"]},{"id":"third-party","custom_provider_id":"vendor"}]}}
    ;
    const sel = Selection.fromProbe(ar, probe, "openai-codex/next-release#high", "high");
    try t.expectEqualStrings("next-release", sel.resolve("next-release").?);
    try t.expectEqual(@as(u64, 900_000), sel.model.context());
    const levels = try sel.levels(ar, null);
    try t.expectEqual(@as(usize, 2), levels.len);
    try t.expectEqualStrings("max", levels[1]);
    try t.expect(Selection.fromProbe(ar, probe, "third-party", "").resolve("third-party") == null);
    try t.expectEqualStrings("gpt-6.3-astra", modelId("gpt-6.3-astra").?);
    try t.expectEqualStrings("gpt-6.2-sol", modelId("kephal-codex-oauth/gpt-6.2-sol").?);
    try t.expect(modelId("openrouter/openai/gpt-6.3-astra") == null);
    try t.expect(modelId("codex/vendor/m") == null);
    try t.expectEqualStrings("high", (try Selection.fromProbe(ar, "{}", "codex/gpt-6.3-astra", "high").levels(ar, null))[0]);
}

test "only Codex Responses endpoints adapt the body" {
    const t = std.testing;
    try t.expect(target("/_kephal/pi-codex/codex/responses").?.responses);
    try t.expect(target("/_kephal/codex-oauth").?.responses);
    try t.expect(!target("/_kephal/codex-oauth/models").?.responses);
    const bound = target("/_kephal/codex-oauth/_profile/abc/responses?x=1").?;
    try t.expect(bound.responses);
    try t.expectEqual(@as(u64, 0xabc), bound.profile.?);
    try t.expectEqualStrings("/responses?x=1", bound.suffix);
    try t.expect(target("/_kephal/codex-oauth-other/responses") == null);
    try t.expect(target("/_kephal/codex-chat/gw/responses") == null);
}
