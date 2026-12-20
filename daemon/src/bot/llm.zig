//! One independent Bot model turn. The caller owns the turn arena and is the
//! only component allowed to authorize and commit any returned dispatches.
const std = @import("std");
const models = @import("models.zig");
const transport = @import("llm/transport.zig");
const decoder = @import("llm/decoder.zig");
const Allocator = std.mem.Allocator;
const Str = []const u8;

pub const Observer = struct {
    ctx: *anyopaque,
    on_text: *const fn (*anyopaque, Str) void,
};

pub const Input = struct {
    instructions: Str,
    prompt: Str,
    effort: Str = "",
    tools: bool = false,
    exchanges: []const Exchange = &.{},
    cancel: *const std.atomic.Value(bool),
    timeout_ms: u32 = 120_000,
    observer: ?Observer = null,
};

const registry = @import("llm/tools.zig");
pub const Call = registry.Call;
pub const Name = registry.Name;
pub const Exchange = registry.Exchange;

pub const Result = struct {
    text: Str = "",
    calls: []const Call = &.{},

    // Keep only the reply between tool rounds, never the provider buffers.
    pub fn clone(self: Result, ar: Allocator) !Result {
        const calls = try ar.dupe(Call, self.calls);
        for (calls) |*call| {
            inline for (@typeInfo(Call).@"struct".field_names) |key| {
                if (comptime @TypeOf(@field(call, key)) == Str)
                    @field(call, key) = try ar.dupe(u8, @field(call, key));
            }
        }
        return .{ .calls = calls, .text = try ar.dupe(u8, self.text) };
    }
};

pub const max_calls = 8;
fn optional(enabled: bool, value: anytype) ?@TypeOf(value) {
    return if (enabled) value else null;
}

fn encode(ar: Allocator, route: models.Route, input: Input) ![]u8 {
    const opts: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
    const tools = if (input.tools and (route.tool_calling orelse true)) try registry.catalogue(ar, route.wire) else null;
    const effort_val = if (input.effort.len > 0) input.effort else route.default_effort;
    const effort = effort_val.len > 0;
    const messages = try registry.messages(ar, route.wire, input.instructions, input.prompt, input.exchanges);
    return switch (route.wire) {
        .responses => std.json.Stringify.valueAlloc(ar, .{
            .model = route.model_id,
            .instructions = input.instructions,
            .input = messages,
            .stream = true,
            .store = false,
            .reasoning = optional(effort, .{ .effort = effort_val }),
            .tools = tools,
        }, opts),
        .completions => std.json.Stringify.valueAlloc(ar, .{
            .model = route.model_id,
            .messages = messages,
            .stream = true,
            .reasoning_effort = optional(effort, effort_val),
            .tools = tools,
        }, opts),
        .anthropic => std.json.Stringify.valueAlloc(ar, .{
            .model = route.model_id,
            .system = input.instructions,
            .messages = messages,
            .stream = true,
            .max_tokens = if (route.max_tokens > 0) @min(route.max_tokens, 8192) else 8192,
            .output_config = optional(effort, .{ .effort = effort_val }),
            .tools = tools,
        }, opts),
        .google => std.json.Stringify.valueAlloc(ar, .{
            .systemInstruction = .{ .parts = .{.{ .text = input.instructions }} },
            .contents = messages,
            .generationConfig = optional(effort, .{ .thinkingConfig = .{ .thinkingLevel = try std.ascii.allocUpperString(ar, effort_val) } }),
            .tools = if (tools) |definitions| .{.{ .functionDeclarations = definitions }} else null,
        }, opts),
    };
}

pub fn generate(client: *@import("shared").HttpClient, ar: Allocator, route: models.Route, input: Input) !Result {
    if (input.cancel.load(.acquire)) return error.Canceled;
    const request = try encode(ar, route, input);
    const tools = input.tools and (route.tool_calling orelse true);
    var stream = decoder.Stream.init(ar, route.wire, tools, input.observer);
    defer stream.deinit();
    const reply = try transport.postStream(client, ar, route.url, route.headers, request, input.cancel, input.timeout_ms, &stream);
    if (input.cancel.load(.acquire)) return error.Canceled;
    switch (reply.status) {
        200 => {},
        401, 403 => return error.BotUnauthorized,
        429 => return error.BotRateLimited,
        else => return error.BotProviderFailure,
    }
    const result = if (reply.sse) try stream.finish() else try decoder.decode(ar, route.wire, reply.body, false, tools);
    if (input.cancel.load(.acquire)) return error.Canceled;
    return result;
}

test "bot: each protocol sends the selected model and only advertises tools on enabled turns" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    var cancel = std.atomic.Value(bool).init(false);
    for ([_]models.Wire{ .responses, .completions, .anthropic, .google }) |wire| {
        var route = models.Route{ .wire = wire, .url = "", .model_id = "team/m", .headers = &.{} };
        var input = Input{ .instructions = "admin", .prompt = "逐一核对", .cancel = &cancel };
        const plain = try encode(ar, route, input);
        const obj = (try std.json.parseFromSliceLeaky(std.json.Value, ar, plain, .{})).object;
        try t.expect(!obj.contains("tools"));
        if (wire != .google) try t.expectEqualStrings("team/m", obj.get("model").?.string);
        input.tools = true;
        input.effort = "high";
        const body = try encode(ar, route, input);
        const rich = (try std.json.parseFromSliceLeaky(std.json.Value, ar, body, .{})).object;
        try t.expectEqual(if (wire == .google) @as(usize, 1) else std.enums.values(Name).len, rich.get("tools").?.array.items.len);
        try t.expect(std.mem.indexOf(u8, body, "read_file") != null);
        try t.expect(std.mem.indexOf(u8, body, "dispatch") != null);
        try t.expect(std.ascii.findIgnoreCase(body, "high") != null);
        route.tool_calling = false;
        try t.expect(std.mem.indexOf(u8, try encode(ar, route, input), "dispatch") == null);
    }
}

test "bot: generate respects early cancellation without a provider request" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var client = @import("shared").HttpClient.init(std.testing.allocator, std.testing.io, .{});
    defer client.deinit();
    var cancel = std.atomic.Value(bool).init(true);
    const route = models.Route{ .wire = .responses, .url = "", .model_id = "test", .headers = &.{} };
    try std.testing.expectError(error.Canceled, generate(&client, arena.allocator(), route, .{ .instructions = "test", .prompt = "test", .cancel = &cancel }));
    cancel.store(false, .release);
    try std.testing.expectError(error.Timeout, generate(&client, arena.allocator(), route, .{ .instructions = "test", .prompt = "test", .cancel = &cancel, .timeout_ms = 0 }));
}
