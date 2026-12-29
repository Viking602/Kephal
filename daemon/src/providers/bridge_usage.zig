//! Token accounting for one upstream response. A stream can repeat counters,
//! omit them from later chunks, or put them after the last choice.
const std = @import("std");
const Object = std.json.ObjectMap;

fn child(obj: ?Object, key: []const u8) ?Object {
    const v = (obj orelse return null).get(key) orelse return null;
    return if (v == .object) v.object else null;
}

fn number(obj: ?Object, key: []const u8) i64 {
    const v = (obj orelse return 0).get(key) orelse return 0;
    return switch (v) {
        .integer => @max(v.integer, 0),
        .float => if (v.float > 0 and v.float < 0x1p63 and @floor(v.float) == v.float) @intFromFloat(v.float) else 0,
        .string => @max(0, std.fmt.parseInt(i64, v.string, 10) catch 0),
        else => 0,
    };
}

fn first(obj: ?Object, keys: []const []const u8) i64 {
    for (keys) |key| {
        const n = number(obj, key);
        if (n > 0) return n;
    }
    return 0;
}

pub const Usage = struct {
    prompt: i64 = 0,
    misses: i64 = 0,
    output: i64 = 0,
    total: i64 = 0,
    read: i64 = 0,
    write: i64 = 0,
    reasoning: i64 = 0,
    separate: bool = false,
    anthropic_names: bool = false,

    pub fn observe(self: *Usage, envelope: Object, source: enum { chat, anthropic }) void {
        const u = child(envelope, "usage") orelse return;
        const prompt = child(u, "prompt_tokens_details") orelse child(u, "input_tokens_details");
        const completion = child(u, "completion_tokens_details") orelse child(u, "output_tokens_details");
        const creation = child(u, "cache_creation");
        const nested_read = first(prompt, &.{ "cached_tokens", "cache_read_tokens", "cache_read_input_tokens" });
        const alias_read = first(u, &.{ "prompt_cache_hit_tokens", "cached_tokens", "num_cached_tokens", "cached_input_tokens", "cache_read_tokens" });
        const nested_write = first(prompt, &.{ "cache_write_tokens", "cache_creation_tokens", "cache_creation_input_tokens" });
        const alias_write = first(u, &.{ "cache_write_tokens", "cache_write_input_tokens" });
        const read = if (nested_read > 0) nested_read else alias_read;
        const write = if (nested_write > 0) nested_write else alias_write;
        const anth_read = number(u, "cache_read_input_tokens");
        const anth_write = @max(number(u, "cache_creation_input_tokens"), number(creation, "ephemeral_5m_input_tokens") +| number(creation, "ephemeral_1h_input_tokens"));
        self.separate = source == .anthropic;
        if (read == 0 and write == 0 and (anth_read > 0 or anth_write > 0)) self.anthropic_names = true;
        self.read = @max(self.read, if (read > 0) read else anth_read);
        self.write = @max(self.write, if (write > 0) write else anth_write);
        self.prompt = @max(self.prompt, first(u, &.{ "prompt_tokens", "input_tokens" }));
        self.misses = @max(self.misses, number(u, "prompt_cache_miss_tokens"));
        self.output = @max(self.output, first(u, &.{ "completion_tokens", "output_tokens" }));
        self.total = @max(self.total, number(u, "total_tokens"));
        self.reasoning = @max(self.reasoning, number(completion, "reasoning_tokens"), number(u, "reasoning_tokens"));
    }

    pub const Responses = struct {
        input_tokens: i64,
        input_tokens_details: struct { cached_tokens: i64, cache_write_tokens: i64 },
        output_tokens: i64,
        output_tokens_details: struct { reasoning_tokens: i64 },
        total_tokens: i64,
    };

    pub fn responses(self: Usage) Responses {
        const output = @max(self.output, self.reasoning);
        const cached = self.read +| self.write;
        // Messages counts only fresh input. Chat counts the entire prompt.
        // A few Chat relays forward a separate Messages count verbatim.
        const apart = self.separate or (self.anthropic_names and (self.prompt < cached or
            (cached > 0 and self.total == self.prompt +| cached +| output)));
        var input = if (apart) self.prompt +| cached else @max(self.prompt, cached);
        if (self.prompt == 0) input = @max(input, self.total - output, self.read +| self.misses);
        return .{
            .input_tokens = input,
            .input_tokens_details = .{ .cached_tokens = self.read, .cache_write_tokens = self.write },
            .output_tokens = output,
            .output_tokens_details = .{ .reasoning_tokens = self.reasoning },
            .total_tokens = input +| output,
        };
    }

    pub const Messages = struct {
        input_tokens: i64,
        cache_read_input_tokens: i64,
        cache_creation_input_tokens: i64,
        output_tokens: i64,
    };

    pub fn messages(self: Usage) Messages {
        const r = self.responses();
        return .{
            .input_tokens = r.input_tokens - (self.read +| self.write),
            .cache_read_input_tokens = self.read,
            .cache_creation_input_tokens = self.write,
            .output_tokens = r.output_tokens,
        };
    }
};
