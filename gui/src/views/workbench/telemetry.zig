const std = @import("std");
const b = @import("mod.zig");
const models = @import("model_catalog.zig");
const A = std.mem.Allocator;
const Value = std.json.Value;
const rect = b.rect;
const w = b.w;
const Color = b.ui.theme.Color;
const rates = b.app.token_rate;

pub const SessionTelemetry = struct {
    total_tokens: i64 = 0,
    input_tokens: i64 = 0,
    output_tokens: i64 = 0,
    context_tokens: i64 = 0,
    context_window: i64 = 0,
    context_percent: f32 = 0,
    tok_per_sec: f32 = 0,
    turns: usize = 0,
    steps: usize = 0,
    tool_calls: usize = 0,
    records: usize = 0,
    cache_read_tokens: i64 = 0,
    cache_write_tokens: i64 = 0,
    cache_known: bool = false,
    context_exact: bool = false,
    context_legacy: bool = false,
    compact_count: usize = 0,
    compacting: bool = false,
    total_duration_ms: i64 = 0,
    turn_duration_ms: i64 = 0,
    turn_total: i64 = 0,
    turn_input: i64 = 0,
    turn_output: i64 = 0,
    turn_cache_read: i64 = 0,
    turn_cache_write: i64 = 0,
    turn_cache_known: bool = false,
    turn_spend_estimated: bool = false,
    turn_speed: f32 = 0,
    turn_average: bool = false,
    overall_speed: f32 = 0,
    turn_service_tier: []const u8 = "",
    running: bool = false,
    has_data: bool = false,
};

const Usage = struct {
    total: i64 = 0,
    input: i64 = 0,
    output: i64 = 0,
    read: i64 = 0,
    write: i64 = 0,
    cache_known: bool = false,
    estimated: bool = false,
    context: i64 = 0,
    window: i64 = 0,
    speed: f32 = 0,
    duration: i64 = 0,
    stream_ms: i64 = 0,
    scope: rates.Scope = .provider,
    tier: []const u8 = "",

    fn accumulate(m: Usage, st: *SessionTelemetry) void {
        st.total_tokens +|= m.total;
        st.input_tokens +|= m.input;
        st.output_tokens +|= m.output;
        st.cache_read_tokens +|= m.read;
        st.cache_write_tokens +|= m.write;
        st.cache_known = st.cache_known or m.cache_known;
        st.total_duration_ms +|= m.duration;
    }
};

// Some providers wrap counters in "usage" and leave speed, duration and window beside it.
const Fields = struct {
    root: Value,
    usage: Value = .null,

    fn get(f: Fields, names: []const []const u8) Value {
        for ([_]Value{ f.usage, f.root }) |obj| {
            if (obj != .object) continue;
            for (names) |key| if (obj.object.get(key)) |v| return v;
        }
        return .null;
    }

    fn count(f: Fields, names: []const []const u8) i64 {
        const v = f.get(names);
        return @max(0, switch (v) {
            .integer => v.integer,
            .string => std.fmt.parseInt(i64, v.string, 10) catch 0,
            else => 0,
        });
    }
};

fn jsonObject(a: A, raw: []const u8) !Value {
    const v = std.json.parseFromSliceLeaky(Value, a, raw, .{ .duplicate_field_behavior = .use_last }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return .null,
    };
    return if (v == .object) v else .null;
}

fn parseUsage(a: A, runtime: []const u8, raw: []const u8) !?Usage {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return null;
    if (s[0] != '{') {
        const total = std.fmt.parseInt(i64, s, 10) catch return null;
        return if (total > 0) Usage{ .total = total } else null;
    }
    return usageFromObject(try jsonObject(a, s), runtime);
}

pub fn captionRate(root: Value, runtime: []const u8) f32 {
    const m = usageFromObject(root, runtime) orelse return 0;
    return m.speed;
}

fn usageFromObject(root: Value, runtime: []const u8) ?Usage {
    if (root != .object) return null;
    const f = Fields{ .root = root, .usage = root.object.get("usage") orelse .null };
    const read = f.count(&.{ "cache_read_tokens", "cacheReadTokens", "cachedReadTokens", "cache_read_input_tokens", "cached_input_tokens", "cachedInputTokens", "cached_tokens" });
    const write = f.count(&.{ "cache_write_tokens", "cacheWriteTokens", "cachedWriteTokens", "cache_creation_input_tokens", "cacheCreationInputTokens", "cache_write_input_tokens" });
    const known = f.get(&.{ "cache_known", "cacheKnown" });
    const est = f.get(&.{"estimated"});
    const tps = f.get(&.{ "tok_per_sec", "tokens_per_sec", "tokPerSec", "tokensPerSec" });
    const speed: f32 = switch (tps) {
        .integer => b.num(tps.integer),
        .float => @floatCast(tps.float),
        .string => std.fmt.parseFloat(f32, tps.string) catch 0,
        else => 0,
    };
    const tier = f.get(&.{ "service_tier", "serviceTier" });
    const output = f.count(&.{ "output_tokens", "outputTokens", "completion_tokens", "completionTokens" });
    const duration_ms = f.count(&.{ "duration_ms", "durationMs" });
    const stream_ms = f.count(&.{ "stream_duration_ms", "streamDurationMs" });
    const tag = f.get(&.{ "usage_scope", "usageScope" });
    const scope = rates.Scope.resolve(runtime, if (tag == .string) tag.string else "", known != .null);
    const m = Usage{
        .total = f.count(&.{ "total_tokens", "totalTokens" }),
        .input = f.count(&.{ "input_tokens", "inputTokens", "prompt_tokens", "promptTokens" }),
        .output = output,
        .read = read,
        .write = write,
        .cache_known = (known == .bool and known.bool) or read > 0 or write > 0,
        .estimated = est == .bool and est.bool,
        .context = f.count(&.{ "context_tokens", "contextTokens" }),
        .window = f.count(&.{ "context_window", "contextWindow" }),
        .duration = duration_ms,
        .stream_ms = stream_ms,
        .speed = @floatCast(scope.rate(output, duration_ms, stream_ms, speed)),
        .scope = scope,
        .tier = if (tier == .string) tier.string else "",
    };
    if (m.total > 0 or m.input > 0 or m.output > 0 or m.read > 0 or m.write > 0 or m.context > 0 or m.window > 0 or m.speed > 0) return m;
    return null;
}

fn hasAny(raw: []const u8, needles: []const []const u8) bool {
    for (needles) |n| if (b.contains(raw, n)) return true;
    return false;
}

pub fn inferModelContextWindow(runtime: []const u8, model: []const u8) i64 {
    const m = std.mem.trim(u8, model, " \t\r\n");
    if (hasAny(m, &.{ "[1m]", "1m-context", "gemini", "orchestrator" }) or std.ascii.endsWithIgnoreCase(m, "-1m")) return 1_000_000;
    if (b.contains(m, "claude")) return 200_000;
    for ([_][]const u8{ "opus", "sonnet", "haiku", "fable" }) |name| if (std.ascii.eqlIgnoreCase(m, name)) return 200_000;
    if (hasAny(m, &.{ "gpt-6", "gpt-5.4", "gpt-5.3" })) return 400_000;
    if (hasAny(m, &.{ "gpt-5", "codex" })) return 272_000;
    for ([_][]const u8{ "o1", "o3", "o4" }) |prefix| if (std.ascii.startsWithIgnoreCase(m, prefix)) return 200_000;
    if (hasAny(m, &.{ "deepseek", "qwen", "kimi", "glm", "minimax" })) return 128_000;
    const rt = std.mem.trim(u8, runtime, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(rt, "agy")) return 1_000_000;
    if (std.ascii.eqlIgnoreCase(rt, "codex")) return 272_000;
    return 200_000;
}

fn usableWindow(cw: b.p.ContextWindowInfo, selected: i64) i64 {
    var n = if (selected > 0) selected else if (cw.default > 0) cw.default else cw.max;
    if (cw.max > 0) n = @min(n, cw.max);
    if (cw.effective_percent > 0 and cw.effective_percent < 100)
        n = @divTrunc(n, 100) * cw.effective_percent + @divTrunc(@rem(n, 100) * cw.effective_percent, 100);
    return n;
}

fn modelWindow(f: *b.Frame) !i64 {
    const selected = if (f.s.compose.current != null) b.composer.selection(f) else b.Model{ .runtime = b.fallback(f.thread.Runtime, f.thread_model.runtime), .model = b.fallback(f.thread.Model, f.thread_model.model), .provider = f.thread_model.provider };
    for (f.s.runtimes) |rt| {
        const runtime = models.runtimeID(rt);
        if (!b.same(runtime, selected.runtime)) continue;
        for (rt.Models orelse &.{}) |m| {
            const row = models.Row{ .choice = .{ .runtime = runtime, .model = m.id, .provider = m.custom_provider_id }, .label = m.name, .resolved = m.resolved_id, .aliases = m.aliases orelse &.{}, .is_default = m.is_default };
            if (row.matches(selected)) {
                if (m.context_window) |cw| {
                    const usable = usableWindow(cw, f.thread.ContextWindow);
                    if (usable > 0) return usable;
                }
                break;
            }
        }
        break;
    }
    if (selected.provider.len > 0 or std.mem.indexOfScalar(u8, selected.model, '/') != null) {
        const catalog = try models.Catalog.init(f, selected, false);
        if (catalog.find(selected)) |row| if (row.context > 0) return usableWindow(.{ .max = row.context }, f.thread.ContextWindow);
    }
    if (f.thread.ContextWindow > 0) return f.thread.ContextWindow;
    return inferModelContextWindow(selected.runtime, selected.model);
}

fn estimateTokens(s: []const u8) i64 {
    if (s.len == 0) return 0;
    var ascii: usize = 0;
    var other: usize = 0;
    // Each incoming tool delta invalidates the run metrics, even if the
    // long assistant text on screen hasn't changed. Count UTF-8 leading
    // bytes in parallel without holding onto any message storage.
    var rest = s;
    const Bytes = @Vector(16, u8);
    const Counts = @Vector(16, u16);
    while (rest.len >= 16) {
        var single: Bytes = @splat(0);
        var multi: Bytes = @splat(0);
        // At most 255 increments per lane before widening.
        const blocks: usize = @min(rest.len / 16, 255);
        for (0..blocks) |i| {
            const bytes: Bytes = rest[i * 16 ..][0..16].*;
            single += @intFromBool(bytes < @as(Bytes, @splat(0x80)));
            multi += @intFromBool(bytes >= @as(Bytes, @splat(0xc0)));
        }
        ascii += @reduce(.Add, @as(Counts, single));
        other += @reduce(.Add, @as(Counts, multi));
        rest = rest[blocks * 16 ..];
    }
    for (rest) |ch| {
        if (ch < 0x80) ascii += 1 else if (ch & 0xc0 != 0x80) other += 1;
    }
    return @intFromFloat(@max(1, @round(b.num(ascii) / 4 + b.num(other) / 1.5)));
}

test "streaming token estimates count byte classes across partial UTF-8 and vector boundaries" {
    const t = std.testing;
    try t.expectEqual(0, estimateTokens(""));
    var bytes: [8193]u8 = undefined;
    for (&bytes, 0..) |*v, i| v.* = @truncate(i * 131);
    for ([_]usize{ 1, 15, 16, 17, 4080, 4095, 4096, 8193 }) |len| {
        var ascii: usize = 0;
        var other: usize = 0;
        for (bytes[0..len]) |v| {
            if (v < 0x80) ascii += 1 else if (v & 0xc0 != 0x80) other += 1;
        }
        const expected: i64 = @intFromFloat(@max(1, @round(b.num(ascii) / 4 + b.num(other) / 1.5)));
        try t.expectEqual(expected, estimateTokens(bytes[0..len]));
    }
    @memset(&bytes, 'a');
    try t.expectEqual(2048, estimateTokens(&bytes));
}

fn cacheHitRate(input: i64, read: i64, write: i64, known: bool) ?f32 {
    if (!known and read == 0 and write == 0) return null;
    const denom = b.num(input) + b.num(read) + b.num(write);
    return if (denom > 0) std.math.clamp(100 * b.num(read) / denom, 0, 100) else null;
}

pub const Cache = struct {
    const Key = struct { revision: u64, thread: u64, run: ?u64, second: i64, window: i64, window_seq: i64 };
    key: ?Key = null,
    stats: SessionTelemetry = .{},
    tier: std.ArrayList(u8) = .empty,
};

pub fn measure(f: *b.Frame) !SessionTelemetry {
    const window = try modelWindow(f);
    const key = Cache.Key{
        .revision = f.store.generation,
        .thread = b.keyId(b.id("telemetry.thread"), f.thread.ID),
        .run = if (f.run) |r| b.keyId(b.id("telemetry.run"), r.ID) else null,
        .second = if (b.isAnimatingRun(f, f.run)) f.s.now_unix else 0,
        .window = window,
        .window_seq = f.thread.ContextWindowSeq,
    };
    const cache = &f.s.telemetry_cache;
    const use_cache = std.meta.eql(f.s.session_telemetry, SessionTelemetry{});
    if (use_cache and cache.key != null and std.meta.eql(cache.key.?, key)) return cache.stats;
    var st = try buildSessionStats(f.c.temp(), f.thread, f.store.timeline, f.snap.Runs orelse &.{}, f.run, f.s.now_unix, window, f.s.session_telemetry);
    if (use_cache) {
        // Parsed JSON strings can belong to the frame arena. Retain the one
        // string in the cached result before that arena is reset.
        try cache.tier.ensureTotalCapacity(f.s.allocator, st.turn_service_tier.len);
        cache.tier.clearRetainingCapacity();
        cache.tier.appendSliceAssumeCapacity(st.turn_service_tier);
        st.turn_service_tier = cache.tier.items;
        cache.stats = st;
        cache.key = key;
    }
    return st;
}

fn isCompactEventTitle(raw: []const u8) bool {
    const t = std.mem.trim(u8, raw, " \t\r\n");
    for ([_][]const u8{ "compact", "compaction", "context_compaction", "contextCompaction", "auto_compact", "auto-compact" }) |name| {
        if (std.ascii.eqlIgnoreCase(t, name)) return true;
    }
    return false;
}

fn buildSessionStats(a: A, thread: b.p.Thread, timeline: []const b.p.Entry, runs: []const b.p.Run, active: ?b.p.Run, now: i64, window: i64, supplied: SessionTelemetry) !SessionTelemetry {
    var st = SessionTelemetry{ .records = timeline.len, .running = active != null };
    var usage_by_run = std.StringHashMap(Usage).init(a);
    defer usage_by_run.deinit();
    var tools_by_run = std.StringHashMap(usize).init(a);
    defer tools_by_run.deinit();
    var latest_run: []const u8 = "";
    var live_tokens: i64 = 0;
    var live_stream_ms: i64 = 0;
    var inflight_tokens: i64 = 0;
    var inflight_stream_ms: i64 = 0;
    var average: rates.Average = .{};
    const active_runtime = if (active) |run| b.fallback(run.Runtime, thread.Runtime) else thread.Runtime;
    const codex = b.same(active_runtime, "codex");
    var has_usage = false;
    var have_real_context = false;
    for (timeline) |e| {
        const is_carry_usage = b.same(e.Kind, "usage") and std.mem.endsWith(u8, e.ID, "-usage-ctx");
        if (e.RunID.len > 0 and (!is_carry_usage or latest_run.len == 0)) latest_run = e.RunID;
        if (b.same(e.Kind, "input")) {
            st.turns += 1;
        } else if (b.same(e.Kind, "tool")) {
            st.steps += 1;
            st.tool_calls += 1;
            if (e.RunID.len > 0) {
                const count = try tools_by_run.getOrPutValue(e.RunID, 0);
                count.value_ptr.* += 1;
            }
        } else if (b.same(e.Kind, "reasoning")) {
            st.steps += 1;
            if (active != null and b.same(active.?.ID, e.RunID)) {
                const est = estimateTokens(e.Text);
                live_tokens +|= est;
                const in_progress = b.same(e.Status, "inProgress");
                var span_ms: i64 = 0;
                if (timestampMs(e.StartedAt)) |s_ms| {
                    const e_ms = if (in_progress or e.EndedAt.len == 0)
                        now * 1000
                    else
                        timestampMs(e.EndedAt) orelse s_ms;
                    if (e_ms > s_ms) span_ms = e_ms - s_ms;
                }
                live_stream_ms +|= span_ms;
                if (in_progress) {
                    inflight_tokens +|= est;
                    inflight_stream_ms +|= span_ms;
                }
            }
        } else if (b.same(e.Kind, "event") and isCompactEventTitle(e.Title)) {
            if (b.same(e.Status, "inProgress")) {
                st.compacting = true;
            } else if (b.same(e.Status, "failed") or b.same(e.Status, "cancelled")) {
                st.compacting = false;
            } else {
                st.compacting = false;
                st.compact_count += 1;
                const data = Fields{ .root = try jsonObject(a, e.Text) };
                const after = @max(data.count(&.{"postTokens"}), data.count(&.{"post_tokens"}));
                if (after > 0) {
                    st.context_tokens = after;
                    st.context_exact = true;
                    have_real_context = true;
                }
            }
        } else if (b.same(e.Kind, "usage")) {
            const entry_rt: []const u8 = if (e.Runtime.len > 0) e.Runtime else blk: {
                if (e.RunID.len > 0) {
                    if (active) |ar| if (b.same(ar.ID, e.RunID) and ar.Runtime.len > 0) break :blk ar.Runtime;
                    for (runs) |run| {
                        if (b.same(run.ID, e.RunID) and run.Runtime.len > 0) break :blk run.Runtime;
                    }
                }
                break :blk thread.Runtime;
            };
            const m = try parseUsage(a, entry_rt, e.Text) orelse continue;
            if (m.context > 0 and (!is_carry_usage or !have_real_context)) {
                st.context_tokens = m.context;
                st.context_exact = true;
                if (!is_carry_usage) have_real_context = true;
            }
            if (m.window > 0 and (thread.ContextWindowSeq == 0 or e.Seq > thread.ContextWindowSeq)) st.context_window = m.window;
            // An older daemon may still be streaming thread-wide counters after
            // a GUI restart. Preserve context but estimate live output from text.
            if (m.scope == .legacy_thread and active != null and b.same(e.RunID, active.?.ID)) continue;
            has_usage = true;
            if (e.RunID.len > 0) {
                if (!is_carry_usage or !usage_by_run.contains(e.RunID)) {
                    try usage_by_run.put(e.RunID, m);
                }
            } else {
                m.accumulate(&st);
                average.add(m.output, m.speed);
            }
        } else if (b.same(e.Kind, "assistant") and active != null and b.same(active.?.ID, e.RunID)) {
            const est = estimateTokens(e.Text);
            live_tokens +|= est;
            const in_progress = b.same(e.Status, "inProgress");
            var span_ms: i64 = 0;
            if (timestampMs(e.StartedAt)) |s_ms| {
                const e_ms = if (in_progress or e.EndedAt.len == 0)
                    now * 1000
                else
                    timestampMs(e.EndedAt) orelse s_ms;
                if (e_ms > s_ms) span_ms = e_ms - s_ms;
            }
            live_stream_ms +|= span_ms;
            if (in_progress) {
                inflight_tokens +|= est;
                inflight_stream_ms +|= span_ms;
            }
        }
    }
    if (st.running) st.turns = @max(1, st.turns);
    const target = if (active) |run| run.ID else latest_run;
    var run_total_ms: i64 = 0;
    for (runs) |run| {
        if (!b.same(run.ThreadID, thread.ID)) continue;
        const start = timestampMs(run.StartedAt) orelse continue;
        const end = timestampMs(run.FinishedAt) orelse start;
        const dur = if (end > start) end - start else if (active != null and b.same(run.ID, target)) @max(0, now * 1000 - start) else 0;
        run_total_ms +|= dur;
        if (b.same(run.ID, target)) st.turn_duration_ms = dur;
    }
    // Fold live streaming thinking/assistant output into the active turn's
    // usage record (both before output usage arrives and during multi-step
    // streaming after an earlier step emitted usage).
    if (st.running) if (usage_by_run.getPtr(target)) |m| {
        if (m.output == 0 and live_tokens > 0) {
            m.output = live_tokens;
            if (m.total == 0) m.total = live_tokens;
            if (m.input == 0 and m.read == 0 and m.write == 0 and !m.cache_known) m.estimated = true;
            const live_ms = if (m.scope == .turn or live_stream_ms == 0)
                @max(st.turn_duration_ms, m.duration)
            else
                live_stream_ms;
            m.speed = @floatCast(rates.perSecond(live_tokens, live_ms, 0));
        } else if (m.scope == .turn) {
            // During tool waits there may be no new usage events for minutes. Use the
            // same running clock as the duration beside the rate in the header.
            st.turn_duration_ms = @max(st.turn_duration_ms, m.duration);
            if (inflight_tokens > 0) {
                m.output +|= inflight_tokens;
                m.total +|= inflight_tokens;
            }
            m.speed = @floatCast(rates.perSecond(m.output, st.turn_duration_ms, 0));
        } else if (inflight_tokens > 0) {
            const base_ms: i64 = if (m.stream_ms > 0)
                m.stream_ms
            else if (m.output > 0 and m.speed > 0)
                @intFromFloat(@round(1000.0 * @as(f64, @floatFromInt(m.output)) / @as(f64, m.speed)))
            else
                m.duration;
            const total_out = m.output +| inflight_tokens;
            const total_ms = base_ms +| inflight_stream_ms;
            m.output = total_out;
            m.total +|= inflight_tokens;
            if (total_ms > 500) {
                m.speed = @floatCast(rates.perSecond(total_out, total_ms, 0));
            }
        }
    };
    var usages = usage_by_run.valueIterator();
    while (usages.next()) |m| {
        m.accumulate(&st);
        average.add(m.output, m.speed);
    }
    st.total_duration_ms = @max(st.total_duration_ms, run_total_ms);
    if (st.context_window <= 0) st.context_window = if (supplied.context_window > 0) supplied.context_window else window;
    if (!st.context_exact and supplied.context_tokens > 0) {
        st.context_tokens = supplied.context_tokens;
        st.context_exact = true;
    }
    if (!has_usage) {
        st.total_tokens = supplied.total_tokens;
        st.input_tokens = supplied.input_tokens;
        st.output_tokens = supplied.output_tokens;
    }
    if (usage_by_run.get(target)) |m| {
        st.turn_total = m.total;
        st.turn_input = m.input;
        st.turn_output = m.output;
        st.turn_cache_read = m.read;
        st.turn_cache_write = m.write;
        st.turn_cache_known = m.cache_known;
        st.turn_spend_estimated = m.estimated and m.input == 0 and m.read == 0 and m.write == 0 and !m.cache_known;
        st.turn_service_tier = m.tier;
        st.turn_speed = m.speed;
        st.turn_average = m.scope == .turn;
        if (!st.running and st.turn_duration_ms == 0) st.turn_duration_ms = m.duration;
        if (!st.context_exact and st.turns > 0 and st.context_window > 0) {
            const sum = m.input +| m.read +| m.write +| m.output;
            const single = if (sum > 0) sum else m.total;
            if (single > 0) {
                if (single <= st.context_window and (tools_by_run.get(target) orelse 0) <= 1) st.context_tokens = single else st.context_legacy = true;
            }
        }
    } else if (st.running and live_tokens > 0) {
        st.turn_total = live_tokens;
        st.turn_output = live_tokens;
        st.turn_spend_estimated = true;
        st.total_tokens +|= live_tokens;
        st.output_tokens +|= live_tokens;
        const live_ms = if (codex or live_stream_ms == 0) st.turn_duration_ms else live_stream_ms;
        st.turn_speed = @floatCast(rates.perSecond(live_tokens, live_ms, 0));
        st.turn_average = codex;
    }
    if (st.context_window > 0) st.context_percent = std.math.clamp(100 * b.num(st.context_tokens) / b.num(st.context_window), 0, 100);
    st.overall_speed = if (average.seconds > 0) @floatCast(average.value()) else st.turn_speed;
    if (!has_usage and st.overall_speed == 0) st.overall_speed = supplied.tok_per_sec;
    st.tok_per_sec = if (st.running) st.turn_speed else st.overall_speed;
    if (!st.running) st.compacting = false;
    st.has_data = st.turns > 0 or st.steps > 0 or st.total_tokens > 0 or st.running;
    return st;
}

pub fn formatCompactContext(a: A, n: i64) ![]const u8 {
    const divisor: i64 = if (n >= 1_000_000) 1_000_000 else if (n >= 1_000) 1_000 else 1;
    if (divisor == 1) return std.fmt.allocPrint(a, "{d}", .{@max(0, n)});
    const suffix: []const u8 = if (divisor == 1_000) "k" else "M";
    if (@rem(n, divisor) == 0) return std.fmt.allocPrint(a, "{d}{s}", .{ @divTrunc(n, divisor), suffix });
    return std.fmt.allocPrint(a, "{d:.1}{s}", .{ @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(divisor)), suffix });
}

// Daemon timestamps use RFC 3339, including fractional seconds and zone offsets.
fn timestampMs(raw: []const u8) ?i64 {
    return (b.app.time.parse(raw, .{}) orelse return null).milliseconds();
}

fn contextColor(p: b.ui.theme.Palette, pct: f32) Color {
    return if (pct >= 80) p.danger else if (pct >= 60) p.warning else if (pct > 0) p.accent else p.icon_muted;
}

fn reliefColor(p: b.ui.theme.Palette) Color {
    return b.ui.theme.mix(p.success, p.accent, if (p.dark) 0.25 else 0.35);
}

fn easeOutCubic(u: f32) f32 {
    const t = std.math.clamp(u, 0, 1);
    const inv = 1.0 - t;
    return 1.0 - inv * inv * inv;
}

fn easeOutQuart(u: f32) f32 {
    const t = std.math.clamp(u, 0, 1);
    const inv = 1.0 - t;
    const inv2 = inv * inv;
    return 1.0 - inv2 * inv2;
}

fn pulseEnvelope(u: f32, peak_u: f32) f32 {
    const t = std.math.clamp(u, 0, 1);
    if (t <= 0 or t >= 1) return 0;
    if (t < peak_u) {
        const r = t / peak_u;
        return @sin(r * (std.math.pi * 0.5));
    }
    const d = (t - peak_u) / (1.0 - peak_u);
    const inv = 1.0 - d;
    return inv * inv;
}

/// Per-workbench visual effect state for context growth (surge) and compaction (squeeze + rewind + relief).
/// Guards against false triggers on startup, thread switches, and model context-window changes,
/// advances at most once per UI frame, and settles cleanly to 0 FPS once complete.
pub const ContextFx = struct {
    pub const Kind = enum { idle, rising, compacting_live, compacted };

    pub const rise_duration: f64 = 0.72;
    pub const compact_duration: f64 = 0.96;
    pub const reduced_duration: f64 = 0.18;

    initialized: bool = false,
    thread_key: u64 = 0,
    last_window: i64 = 0,
    last_pct: f32 = 0,
    last_tokens: i64 = 0,
    last_compact_count: usize = 0,
    was_compacting: bool = false,
    last_frame_serial: u64 = 0,

    kind: Kind = .idle,
    display_pct: f32 = 0,
    anim_from_pct: f32 = 0,
    anim_to_pct: f32 = 0,
    freed_pct: f32 = 0,
    elapsed: f64 = 0,
    duration: f64 = 0,
    intensity: f32 = 0,

    pub fn update(fx: *ContextFx, f: *const b.Frame, st: SessionTelemetry) void {
        const c = f.c;
        if (fx.initialized and c.serial != 0 and fx.last_frame_serial == c.serial) return;
        fx.last_frame_serial = c.serial;

        const thread_key = b.keyId(b.id("ctx.fx.thread"), f.thread.ID);
        if (!fx.initialized or fx.thread_key != thread_key) {
            fx.snapTo(thread_key, st, c);
            return;
        }
        // Switching model context window (e.g. 200k -> 1M) or pending legacy stats must not fire a fake compaction/rise burst.
        if (st.context_legacy or (fx.last_window > 0 and st.context_window != fx.last_window)) {
            fx.snapTo(thread_key, st, c);
            return;
        }

        var triggered_this_frame = false;
        const compact_event_arrived = st.compact_count > fx.last_compact_count;
        const compact_just_finished = fx.was_compacting and !st.compacting;
        const pct_dropped = (fx.last_pct - st.context_percent >= 1.5) and st.context_tokens < fx.last_tokens and fx.last_tokens > 0;
        const pct_rose = (st.context_percent > fx.last_pct + 0.05) or (st.context_tokens > fx.last_tokens and st.context_tokens - fx.last_tokens >= 250 and st.context_percent >= fx.last_pct);

        if (st.compacting) {
            if (fx.kind != .compacting_live) {
                fx.anim_from_pct = @max(fx.display_pct, fx.last_pct);
                fx.kind = .compacting_live;
                fx.elapsed = 0;
                fx.duration = 0;
                fx.intensity = 1.0;
                triggered_this_frame = true;
            }
            fx.anim_to_pct = st.context_percent;
        } else if (compact_event_arrived or compact_just_finished or pct_dropped) {
            const from = if (fx.kind == .compacting_live)
                @max(fx.anim_from_pct, @max(fx.display_pct, fx.last_pct))
            else
                @max(fx.display_pct, fx.last_pct);
            const to = st.context_percent;
            const freed = @max(@as(f32, 0), from - to);
            fx.kind = .compacted;
            fx.anim_from_pct = from;
            fx.anim_to_pct = to;
            fx.freed_pct = freed;
            fx.elapsed = 0;
            fx.duration = if (c.scheduler.reduce_motion) reduced_duration else compact_duration;
            fx.intensity = std.math.clamp(@max(@as(f32, 0.58), freed / 32.0), 0.58, 1.0);
            triggered_this_frame = true;
        } else if (pct_rose) {
            if (fx.kind == .compacted and fx.elapsed < fx.duration * 0.65 and st.context_percent <= fx.anim_to_pct + 0.5) {
                // Keep a just-landed compaction burst intact across a minor follow-up usage tick.
                fx.anim_to_pct = st.context_percent;
            } else {
                const from = fx.display_pct;
                const to = st.context_percent;
                const delta = @max(@as(f32, 0), to - from);
                fx.kind = .rising;
                fx.anim_from_pct = from;
                fx.anim_to_pct = to;
                fx.freed_pct = 0;
                fx.elapsed = 0;
                fx.duration = if (c.scheduler.reduce_motion) reduced_duration else rise_duration;
                fx.intensity = std.math.clamp(0.46 + delta / 12.0, 0.46, 1.0);
                triggered_this_frame = true;
            }
        } else if (fx.kind == .idle) {
            fx.display_pct = st.context_percent;
            fx.anim_from_pct = st.context_percent;
            fx.anim_to_pct = st.context_percent;
        }

        fx.last_window = st.context_window;
        fx.last_pct = st.context_percent;
        fx.last_tokens = st.context_tokens;
        fx.last_compact_count = st.compact_count;
        fx.was_compacting = st.compacting;

        switch (fx.kind) {
            .idle => {
                fx.display_pct = st.context_percent;
            },
            .compacting_live => {
                fx.display_pct = st.context_percent;
                if (!c.paused() and !c.instant_transition and !c.scheduler.reduce_motion) {
                    if (!triggered_this_frame) fx.elapsed = @mod(fx.elapsed + @min(c.dt, 0.05), 60.0);
                    c.animate();
                }
            },
            .rising, .compacted => {
                if (c.instant_transition) {
                    fx.display_pct = fx.anim_to_pct;
                    fx.kind = .idle;
                    fx.elapsed = 0;
                    return;
                }
                // Never consume a stale idle wakeup c.dt on the frame a burst starts; cap per-frame step so stalls stay smooth.
                if (!triggered_this_frame and !c.paused()) fx.elapsed += @min(c.dt, 0.05);
                if (c.scheduler.reduce_motion) {
                    fx.display_pct = fx.anim_to_pct;
                } else if (fx.kind == .rising) {
                    const u: f32 = @floatCast(std.math.clamp(fx.elapsed / 0.42, 0, 1));
                    fx.display_pct = fx.anim_from_pct + (fx.anim_to_pct - fx.anim_from_pct) * easeOutCubic(u);
                } else {
                    const u: f32 = @floatCast(std.math.clamp((fx.elapsed - 0.08) / 0.50, 0, 1));
                    fx.display_pct = fx.anim_from_pct + (fx.anim_to_pct - fx.anim_from_pct) * easeOutQuart(u);
                }
                if (fx.elapsed >= fx.duration) {
                    fx.display_pct = fx.anim_to_pct;
                    fx.kind = .idle;
                    fx.elapsed = 0;
                } else if (!c.paused()) {
                    c.animate();
                }
            },
        }
    }

    fn snapTo(fx: *ContextFx, thread_key: u64, st: SessionTelemetry, c: *b.C) void {
        fx.initialized = true;
        fx.thread_key = thread_key;
        fx.last_window = st.context_window;
        fx.last_pct = st.context_percent;
        fx.last_tokens = st.context_tokens;
        fx.last_compact_count = st.compact_count;
        fx.was_compacting = st.compacting;
        fx.display_pct = st.context_percent;
        fx.anim_from_pct = st.context_percent;
        fx.anim_to_pct = st.context_percent;
        fx.freed_pct = 0;
        fx.elapsed = 0;
        fx.duration = 0;
        fx.intensity = 0;
        fx.kind = if (st.compacting and !st.context_legacy) .compacting_live else .idle;
        if (fx.kind == .compacting_live and !c.paused() and !c.instant_transition and !c.scheduler.reduce_motion) c.animate();
    }

    pub fn progress(fx: *const ContextFx) f32 {
        if (fx.duration <= 0) return 0;
        return @floatCast(std.math.clamp(fx.elapsed / fx.duration, 0, 1));
    }

    pub fn compactTrailFrac(fx: *const ContextFx) f32 {
        if (fx.kind != .compacted) return std.math.clamp(fx.display_pct / 100.0, 0, 1);
        const u = fx.progress();
        const trail_u = easeOutCubic(std.math.clamp((u - 0.14) / 0.68, 0, 1));
        const trail_pct = fx.anim_from_pct + (fx.anim_to_pct - fx.anim_from_pct) * trail_u;
        return std.math.clamp(@max(fx.display_pct, trail_pct) / 100.0, 0, 1);
    }
};

fn ringStroke(c: *b.C, r: b.R, pct: f32, stroke: f32) !void {
    const track = b.ui.theme.withAlpha(c.palette.border_strong, if (c.palette.dark) 0.55 else 0.36);
    const fill = contextColor(c.palette, pct);
    if (pct <= 0.1 or pct >= 99.8) {
        try c.border(r, r.h / 2, @splat(0), if (pct <= 0.1) track else fill, stroke);
    } else {
        const fraction = pct / 100;
        try c.scene.conicBorder(c.pixels(r), r.h / 2 * c.scale, stroke * c.scale, 0, &.{
            .{ .at = 0, .color = fill },         .{ .at = fraction, .color = fill },
            .{ .at = fraction, .color = track }, .{ .at = 1, .color = track },
        });
    }
}

fn paintSparkDot(c: *b.C, cx: f32, cy: f32, radius: f32, angle: f32, color: Color, alpha: f32) !void {
    if (alpha <= 0.015 or radius <= 1) return;
    const tx = cx + radius * @sin(angle);
    const ty = cy - radius * @cos(angle);
    const halo_r: f32 = 2.7;
    try c.box(rect(tx - halo_r, ty - halo_r, 2 * halo_r, 2 * halo_r), halo_r, b.ui.theme.withAlpha(color, 0.38 * alpha));
    const core_r: f32 = 1.3;
    const core_col = b.ui.theme.mix(color, b.ui.theme.hex(0xffffff), 0.74);
    try c.box(rect(tx - core_r, ty - core_r, 2 * core_r, 2 * core_r), core_r, b.ui.theme.withAlpha(core_col, 0.96 * alpha));
}

fn ringAnimated(c: *b.C, r: b.R, pct: f32, fx: *const ContextFx, stroke: f32) !void {
    if (fx.kind == .idle) return ringStroke(c, r, pct, stroke);

    const p = c.palette;
    const white = b.ui.theme.hex(0xffffff);
    const track = b.ui.theme.withAlpha(p.border_strong, if (p.dark) 0.55 else 0.36);
    const base_fill = contextColor(p, pct);
    const relief = reliefColor(p);
    const motion_on = !c.scheduler.reduce_motion and !c.instant_transition;
    const cx = r.x + r.w * 0.5;
    const cy = r.y + r.h * 0.5;
    const mid_r = @max(@as(f32, 1), r.h * 0.5 - stroke * 0.5);

    switch (fx.kind) {
        .idle => unreachable,
        .compacting_live => {
            const t: f32 = @floatCast(fx.elapsed);
            const scale: f32 = if (motion_on) 0.93 + 0.05 * @sin(t * 6.0) else 1.0;
            const first = c.scene.items.items.len;
            const clips = c.scene.clips.items.len;
            const start_angle: f32 = if (motion_on) -t * 4.8 else 0;
            const bright_a = b.ui.theme.mix(relief, white, 0.36);
            const bright_b = b.ui.theme.mix(p.accent, white, 0.25);
            try c.scene.conicBorder(c.pixels(r), r.h / 2 * c.scale, stroke * c.scale, start_angle, &.{
                .{ .at = 0.0, .color = bright_a }, .{ .at = 0.34, .color = track },
                .{ .at = 0.5, .color = track },    .{ .at = 0.5, .color = bright_b },
                .{ .at = 0.84, .color = track },   .{ .at = 1.0, .color = track },
            });
            const core_r: f32 = if (motion_on) 1.7 + 0.35 * @sin(t * 6.0) else 1.8;
            try c.box(rect(cx - core_r, cy - core_r, 2 * core_r, 2 * core_r), core_r, b.ui.theme.withAlpha(relief, 0.78));
            if (scale != 1) c.scene.applyPoseAndOpacity(first, clips, 0, 0, scale, scale, cx * c.scale, cy * c.scale, 1);
        },
        .rising => {
            const u = fx.progress();
            const glow = pulseEnvelope(u, 0.18) * fx.intensity;
            if (motion_on and u < 0.76) {
                const ur = easeOutCubic(u / 0.76);
                const expand = 4.6 * ur;
                const aura_r = rect(r.x - expand, r.y - expand, r.w + 2 * expand, r.h + 2 * expand);
                const aura_a = 0.44 * (1.0 - ur) * (1.0 - ur) * fx.intensity;
                if (aura_a > 0.01) try c.border(aura_r, aura_r.h / 2, @splat(0), b.ui.theme.withAlpha(base_fill, aura_a), 1.15);
            }
            const first = c.scene.items.items.len;
            const clips = c.scene.clips.items.len;
            const frac = std.math.clamp(pct / 100.0, 0, 1);
            if (frac <= 0.001) {
                try c.border(r, r.h / 2, @splat(0), track, stroke);
            } else if (frac >= 0.998) {
                try c.border(r, r.h / 2, @splat(0), b.ui.theme.mix(base_fill, white, 0.35 * glow), stroke);
            } else {
                const bright_head = b.ui.theme.mix(base_fill, white, 0.56 * glow);
                const tail_start = std.math.clamp(@min(fx.anim_from_pct / 100.0, @max(@as(f32, 0), frac - 0.14)), 0, frac);
                try c.scene.conicBorder(c.pixels(r), r.h / 2 * c.scale, stroke * c.scale, 0, &.{
                    .{ .at = 0, .color = base_fill },
                    .{ .at = tail_start, .color = base_fill },
                    .{ .at = frac, .color = bright_head },
                    .{ .at = frac, .color = track },
                    .{ .at = 1, .color = track },
                });
                if (motion_on) try paintSparkDot(c, cx, cy, mid_r, frac * 2.0 * std.math.pi, base_fill, glow);
            }
            const pop_u = std.math.clamp(u / 0.65, 0, 1);
            const scale: f32 = if (motion_on) 1.0 + 0.10 * pulseEnvelope(pop_u, 0.25) * fx.intensity else 1.0;
            if (scale != 1) c.scene.applyPoseAndOpacity(first, clips, 0, 0, scale, scale, cx * c.scale, cy * c.scale, 1);
        },
        .compacted => {
            const u = fx.progress();
            const env = pulseEnvelope(u, 0.24) * fx.intensity;
            // Phase 1: inward implosion halo pulling context inward.
            if (motion_on and u < 0.28) {
                const ui = easeOutCubic(u / 0.28);
                const shrink = 4.6 * (1.0 - ui);
                const imp_r = rect(r.x - shrink, r.y - shrink, r.w + 2 * shrink, r.h + 2 * shrink);
                const imp_a = 0.48 * @sin(ui * std.math.pi) * fx.intensity;
                if (imp_a > 0.01) try c.border(imp_r, imp_r.h / 2, @splat(0), b.ui.theme.withAlpha(relief, imp_a), 1.25);
            }
            // Phase 2: outward fresh emerald relief ripple after rebound.
            if (motion_on and u >= 0.22 and u < 0.90) {
                const uo = easeOutCubic((u - 0.22) / 0.68);
                const expand = 5.0 * uo;
                const rel_r = rect(r.x - expand, r.y - expand, r.w + 2 * expand, r.h + 2 * expand);
                const rel_a = 0.54 * (1.0 - uo) * (1.0 - uo) * fx.intensity;
                if (rel_a > 0.01) try c.border(rel_r, rel_r.h / 2, @splat(0), b.ui.theme.withAlpha(relief, rel_a), 1.2);
            }
            const first = c.scene.items.items.len;
            const clips = c.scene.clips.items.len;
            const frac = std.math.clamp(pct / 100.0, 0, 1);
            const trail_end = fx.compactTrailFrac();
            const trail_fade = 1.0 - easeOutCubic(std.math.clamp((u - 0.14) / 0.68, 0, 1));
            const active_col = b.ui.theme.mix(base_fill, relief, 0.78 * env);
            const bright_tip = b.ui.theme.mix(relief, white, 0.62 * env);
            const trail_col = b.ui.theme.mix(track, relief, 0.76 * trail_fade * fx.intensity);
            if (trail_end > frac + 0.005) {
                if (frac <= 0.002) {
                    try c.scene.conicBorder(c.pixels(r), r.h / 2 * c.scale, stroke * c.scale, 0, &.{
                        .{ .at = 0, .color = trail_col },
                        .{ .at = trail_end, .color = track },
                        .{ .at = 1, .color = track },
                    });
                } else {
                    try c.scene.conicBorder(c.pixels(r), r.h / 2 * c.scale, stroke * c.scale, 0, &.{
                        .{ .at = 0, .color = active_col },
                        .{ .at = frac, .color = bright_tip },
                        .{ .at = frac, .color = trail_col },
                        .{ .at = trail_end, .color = track },
                        .{ .at = 1, .color = track },
                    });
                }
            } else if (frac <= 0.001) {
                try c.border(r, r.h / 2, @splat(0), b.ui.theme.mix(track, relief, 0.45 * env), stroke);
            } else if (frac >= 0.998) {
                try c.border(r, r.h / 2, @splat(0), active_col, stroke);
            } else {
                try c.scene.conicBorder(c.pixels(r), r.h / 2 * c.scale, stroke * c.scale, 0, &.{
                    .{ .at = 0, .color = active_col },
                    .{ .at = frac, .color = bright_tip },
                    .{ .at = frac, .color = track },
                    .{ .at = 1, .color = track },
                });
            }
            if (motion_on and frac > 0.004 and frac < 0.996) {
                try paintSparkDot(c, cx, cy, mid_r, frac * 2.0 * std.math.pi, relief, env);
            }
            // Physical compression squeeze (0..24%) -> damped elastic rebound (24..72%).
            const scale: f32 = if (!motion_on)
                1.0
            else if (u < 0.24)
                1.0 - 0.20 * @sin((u / 0.24) * (std.math.pi * 0.5)) * fx.intensity
            else if (u < 0.72) blk: {
                const rb = (u - 0.24) / 0.48;
                break :blk 1.0 - 0.20 * @cos(rb * 1.65 * std.math.pi) * @exp(-rb * 3.8) * fx.intensity;
            } else 1.0;
            if (scale != 1) c.scene.applyPoseAndOpacity(first, clips, 0, 0, scale, scale, cx * c.scale, cy * c.scale, 1);
        },
    }
}

fn paintContextPillFx(c: *b.C, r: b.R, fx: *const ContextFx, display_pct: f32) !void {
    if (fx.kind == .idle) return;
    const p = c.palette;
    const white = b.ui.theme.hex(0xffffff);
    const motion_on = !c.scheduler.reduce_motion and !c.instant_transition;

    switch (fx.kind) {
        .idle => unreachable,
        .compacting_live => {
            const relief = reliefColor(p);
            const breath: f32 = if (motion_on) 0.5 + 0.5 * @sin(@as(f32, @floatCast(fx.elapsed * 5.2))) else 0.7;
            const fill_a: f32 = if (p.dark) 0.11 else 0.065;
            const edge_a: f32 = if (p.dark) 0.50 else 0.40;
            try c.border(
                r,
                8,
                b.ui.theme.withAlpha(relief, fill_a * (0.5 + 0.5 * breath)),
                b.ui.theme.withAlpha(relief, edge_a * (0.45 + 0.55 * breath)),
                1,
            );
        },
        .rising => {
            const u = fx.progress();
            const env = pulseEnvelope(u, 0.18) * fx.intensity;
            const tone = contextColor(p, display_pct);
            const fill_a: f32 = if (p.dark) 0.14 else 0.085;
            const edge_a: f32 = if (p.dark) 0.62 else 0.46;
            try c.border(
                r,
                8,
                b.ui.theme.withAlpha(tone, fill_a * env),
                b.ui.theme.withAlpha(tone, edge_a * env),
                1,
            );
            if (motion_on and u < 0.78) {
                const sw = easeOutCubic(u / 0.78);
                const band_w = @max(@as(f32, 18), r.w * 0.58);
                const sx = r.x - band_w + (r.w + band_w * 1.35) * sw;
                const sheen_col = b.ui.theme.mix(tone, white, if (p.dark) 0.45 else 0.65);
                const sheen_peak: f32 = if (p.dark) 0.28 else 0.24;
                const a_mid = sheen_peak * (1.0 - sw) * fx.intensity;
                if (a_mid > 0.01) {
                    try c.scene.pushClip(c.pixels(r), 8 * c.scale);
                    defer c.scene.popClip() catch unreachable;
                    const q = c.pixels(rect(sx, r.y, band_w, r.h));
                    try c.scene.linearOklab(q, 0, .{ q[0], q[1], q[0] + q[2], q[1] }, &.{
                        .{ .at = 0, .color = b.ui.theme.withAlpha(sheen_col, 0) },
                        .{ .at = 0.5, .color = b.ui.theme.withAlpha(sheen_col, a_mid) },
                        .{ .at = 1, .color = b.ui.theme.withAlpha(sheen_col, 0) },
                    });
                }
            }
        },
        .compacted => {
            const u = fx.progress();
            const env = pulseEnvelope(u, 0.24) * fx.intensity;
            const relief = reliefColor(p);
            const fill_a: f32 = if (p.dark) 0.18 else 0.115;
            const edge_a: f32 = if (p.dark) 0.74 else 0.58;
            try c.border(
                r,
                8,
                b.ui.theme.withAlpha(relief, fill_a * env),
                b.ui.theme.withAlpha(relief, edge_a * env),
                1,
            );
            if (motion_on) {
                try c.scene.pushClip(c.pixels(r), 8 * c.scale);
                defer c.scene.popClip() catch unreachable;
                // Phase 1: dual converging pinch beams collapsing inward from both edges.
                if (u < 0.42) {
                    const pc = easeOutCubic(u / 0.42);
                    const pinch_peak: f32 = if (p.dark) 0.30 else 0.24;
                    const pa = pinch_peak * @sin(pc * std.math.pi) * fx.intensity;
                    if (pa > 0.01) {
                        const bw = @max(@as(f32, 12), r.w * 0.36);
                        const beam_col = b.ui.theme.mix(relief, white, 0.50);
                        const lx = r.x - bw * 0.5 + (r.w * 0.5) * pc;
                        const rx = r.right() - bw * 0.5 - (r.w * 0.5) * pc;
                        for ([_]f32{ lx, rx }) |bx| {
                            const q = c.pixels(rect(bx, r.y, bw, r.h));
                            try c.scene.linearOklab(q, 0, .{ q[0], q[1], q[0] + q[2], q[1] }, &.{
                                .{ .at = 0, .color = b.ui.theme.withAlpha(beam_col, 0) },
                                .{ .at = 0.5, .color = b.ui.theme.withAlpha(beam_col, pa) },
                                .{ .at = 1, .color = b.ui.theme.withAlpha(beam_col, 0) },
                            });
                        }
                    }
                }
                // Phase 2: right-to-left fresh relief sheen tracking the rewind drop.
                if (u >= 0.20 and u < 0.88) {
                    const sw = easeOutCubic((u - 0.20) / 0.68);
                    const band_w = @max(@as(f32, 20), r.w * 0.62);
                    const sx = r.right() - (r.w + band_w * 1.2) * sw;
                    const sheen_col = b.ui.theme.mix(relief, white, if (p.dark) 0.48 else 0.68);
                    const sweep_peak: f32 = if (p.dark) 0.32 else 0.26;
                    const a_mid = sweep_peak * (1.0 - sw) * fx.intensity;
                    if (a_mid > 0.01) {
                        const q = c.pixels(rect(sx, r.y, band_w, r.h));
                        try c.scene.linearOklab(q, 0, .{ q[0], q[1], q[0] + q[2], q[1] }, &.{
                            .{ .at = 0, .color = b.ui.theme.withAlpha(sheen_col, 0) },
                            .{ .at = 0.5, .color = b.ui.theme.withAlpha(sheen_col, a_mid) },
                            .{ .at = 1, .color = b.ui.theme.withAlpha(sheen_col, 0) },
                        });
                    }
                }
            }
        },
    }
}

fn formatPctValue(a: A, pct: f32, tokens: i64, legacy: bool, precise: bool) ![]const u8 {
    if (legacy) return "—";
    if (pct <= 0.05 and tokens == 0) return "0%";
    if (pct > 0 and pct < 1.0) return "<1%";
    if (precise) return std.fmt.allocPrint(a, "{d:.1}%", .{std.math.clamp(pct, 0, 100)});
    return std.fmt.allocPrint(a, "{d:.0}%", .{std.math.clamp(pct, 0, 100)});
}

fn percent(a: A, st: SessionTelemetry, precise: bool) ![]const u8 {
    return formatPctValue(a, st.context_percent, st.context_tokens, st.context_legacy, precise);
}

fn displayPercent(a: A, st: SessionTelemetry, fx: *const ContextFx, precise: bool) ![]const u8 {
    if (fx.kind == .rising or fx.kind == .compacted) {
        return formatPctValue(a, fx.display_pct, if (fx.display_pct > 0.05) 1 else st.context_tokens, st.context_legacy, precise);
    }
    return percent(a, st, precise);
}

fn usageTip(f: *b.Frame, st: SessionTelemetry) ![]const u8 {
    const a = f.c.temp();
    const limit = try formatCompactContext(a, st.context_window);
    if (st.context_legacy) return std.fmt.allocPrint(a, "{s} · {s} {s}", .{ f.s.tr("Context pending next turn", "待下一轮更新上下文"), f.s.tr("Model limit", "模型窗口上限"), limit });
    return std.fmt.allocPrint(a, "{s} {s} / {s} ({s}) · {s} {s}", .{
        f.s.tr("Context", "当前上下文"),
        try formatCompactContext(a, st.context_tokens),
        limit,
        try percent(a, st, true),
        f.s.tr("Remaining", "剩余"),
        try formatCompactContext(a, @max(@as(i64, 0), st.context_window - st.context_tokens)),
    });
}

pub fn contextPillWidth(f: *b.Frame, st: SessionTelemetry) !f32 {
    if (st.context_window <= 0) return 0;
    const c = f.c;
    const fx = &f.s.context_fx;
    fx.update(f, st);
    var text_w = try b.tnumWidth(c, try percent(c.temp(), st, false), 11.5, b.weight(550));
    // Hold the wider of {from, to} during rise/compaction bursts so rolling tabular digits never truncate or jitter siblings.
    if (fx.kind == .rising or fx.kind == .compacted) {
        const max_pct = @max(fx.anim_from_pct, fx.anim_to_pct);
        const peak = try formatPctValue(c.temp(), max_pct, 1, st.context_legacy, false);
        text_w = @max(text_w, try b.tnumWidth(c, peak, 11.5, b.weight(550)));
    }
    return 7 + 14 + 5.5 + text_w + 8;
}

pub fn paintContextPill(f: *b.Frame, r: b.R, st: SessionTelemetry) !void {
    const c = f.c;
    const s = &f.s.compose;
    const fx = &f.s.context_fx;
    fx.update(f, st);
    s.ctx_rect = r;
    const hit = try c.control(b.id("composer.ctx"), r, true);
    if (hit.clicked) {
        const open = !s.ctx_pop_open;
        b.composer.closeAllMenus(s);
        f.s.stats_pop_open = false;
        f.s.monitor.open = false;
        s.ctx_pop_open = open;
        c.requestFrame();
    }
    if (hit.hovered or s.ctx_pop_open or (hit.focused and c.focus_visible)) {
        const ink = if (hit.focused and c.focus_visible) c.palette.focus else if (s.ctx_pop_open) c.palette.border_strong else b.ui.glass.glassHoverBorder(c.palette);
        try c.border(r, 8, b.ui.glass.glassHoverBg(c.palette), ink, 1);
    }
    try paintContextPillFx(c, r, fx, fx.display_pct);
    const gauge = rect(r.x + 7, r.y + (r.h - 14) / 2, 14, 14);
    try ringAnimated(c, gauge, fx.display_pct, fx, 1.8);
    const x = gauge.right() + 5.5;
    const txt_r = rect(x, r.y, @max(0, r.right() - x - 8), r.h);
    const base_ink = if (fx.display_pct >= 60) contextColor(c.palette, fx.display_pct) else c.palette.text_muted;
    const motion_on = !c.scheduler.reduce_motion and !c.instant_transition;
    const text_ink = switch (fx.kind) {
        .idle => base_ink,
        .compacting_live => b.ui.theme.mix(base_ink, reliefColor(c.palette), 0.72),
        .rising => b.ui.theme.mix(base_ink, contextColor(c.palette, fx.display_pct), 0.85 * pulseEnvelope(fx.progress(), 0.20) * fx.intensity),
        .compacted => b.ui.theme.mix(base_ink, reliefColor(c.palette), 0.92 * pulseEnvelope(fx.progress(), 0.24) * fx.intensity),
    };
    const txt_first = c.scene.items.items.len;
    const txt_clips = c.scene.clips.items.len;
    try b.composer.drawTnumLabel(c, txt_r, try displayPercent(c.temp(), st, fx, false), 11.5, b.weight(550), false, text_ink);
    if (motion_on) {
        const ty: f32 = switch (fx.kind) {
            .rising => -1.7 * pulseEnvelope(std.math.clamp(fx.progress() / 0.65, 0, 1), 0.22) * fx.intensity,
            .compacted => 1.9 * pulseEnvelope(std.math.clamp(fx.progress() / 0.62, 0, 1), 0.26) * fx.intensity,
            else => 0,
        };
        const tscale: f32 = if (fx.kind == .compacted and fx.progress() >= 0.24 and fx.progress() < 0.70) blk: {
            const ru = (fx.progress() - 0.24) / 0.46;
            break :blk 1.0 + 0.055 * pulseEnvelope(ru, 0.30) * fx.intensity;
        } else 1.0;
        if (ty != 0 or tscale != 1) {
            c.scene.applyPoseAndOpacity(txt_first, txt_clips, 0, ty * c.scale, tscale, tscale, (txt_r.x + txt_r.w * 0.5) * c.scale, (txt_r.y + txt_r.h * 0.5) * c.scale, 1);
        }
    }
    if (hit.hovered and !s.ctx_pop_open) {
        const delay = 0.35 - (c.now - c.hover_since);
        if (delay > 0) c.scheduleWake(delay) else try w.tooltip(c, r, try usageTip(f, st));
    }
}

fn keyValue(c: *b.C, r: b.R, key: []const u8, value: []const u8) !void {
    const kw = @min(r.w * 0.52, try b.textWidth(c, key, 12, .regular));
    try c.label(rect(r.x, r.y, kw + 1, r.h), key, 12, c.palette.text_muted, false);
    try c.labelStyled(rect(r.x + kw + 6, r.y, @max(0, r.w - kw - 6), r.h), value, .{ .px = 11.5, .weight = .medium, .tnum = true, .align_x = .right });
}

pub fn contextPopover(f: *b.Frame, st: SessionTelemetry) !void {
    const s = &f.s.compose;
    const key = b.id("composer.ctx.pop");
    if (!s.ctx_pop_open and !w.popoverMounted(f.c, key)) return;
    const height = 188 + @as(f32, if (st.compact_count > 0) 24 else 0) + @as(f32, if (st.total_tokens > 0) 24 else 0);
    var anchor = s.ctx_rect;
    // w.popover prefers the bottom edge. Extending that edge makes its standard
    // flip choose top-end when the entire card fits above the actual control.
    if (anchor.y - f.c.viewport.y >= height + 12) anchor.h = f.c.viewport.bottom() - anchor.y;
    _ = try w.popover(f.c, key, anchor, .{ .w = 316, .h = height, .radius = 16, .align_end = true }, &s.ctx_pop_open, contextContent);
}

fn contextContent(c: *b.C, panel: b.R) !void {
    const f = b.Frame.get(c);
    const s = f.s;
    const st = try b.computeSessionTelemetry(f);
    const fx = &s.context_fx;
    fx.update(f, st);
    const a = c.temp();
    const p = c.palette;
    const shown_pct = if (fx.kind == .rising or fx.kind == .compacted) fx.display_pct else st.context_percent;
    const base_ink = contextColor(p, shown_pct);
    const relief = reliefColor(p);
    const ink = if (fx.kind == .compacted)
        b.ui.theme.mix(base_ink, relief, 0.85 * pulseEnvelope(fx.progress(), 0.24) * fx.intensity)
    else if (fx.kind == .compacting_live)
        relief
    else
        base_ink;
    const r = panel.inset(.symmetric(15, 13));
    const badge = try displayPercent(a, st, fx, true);
    const bw = 16 + try b.tnumWidth(c, badge, 11.5, .semibold);
    try ringAnimated(c, rect(r.x, r.y + 2, 16, 16), shown_pct, fx, 2.0);
    try c.labelWeight(rect(r.x + 23, r.y, r.w - bw - 27, 20), s.tr("Context window", "上下文窗口"), 13.5, .semibold, p.text, false);
    const br = rect(r.right() - bw, r.y, bw, 20);
    const badge_boost: f32 = if (fx.kind == .rising or fx.kind == .compacted) pulseEnvelope(fx.progress(), 0.22) * fx.intensity else 0;
    try c.border(br, 10, b.ui.theme.withAlpha(ink, 0.10 + 0.10 * badge_boost), b.ui.theme.withAlpha(ink, 0.24 + 0.34 * badge_boost), 1);
    try c.labelStyled(br, badge, .{ .px = 11.5, .tnum = true, .weight = .semibold, .align_x = .center, .color = ink });

    const card = rect(r.x, r.y + 30, r.w, 102);
    try c.border(card, 11, b.ui.glass.glassCardFill(p), b.ui.glass.glassCardBorder(p), 1);
    const inner = card.inset(.symmetric(12, 10));
    const used = if (st.context_legacy) "—" else try formatCompactContext(a, st.context_tokens);
    const limit = try formatCompactContext(a, st.context_window);
    const uw = try b.tnumWidth(c, used, 18, .bold) + 1;
    try b.composer.drawTnumLabel(c, rect(inner.x, inner.y, uw, 23), used, 18, .bold, false, p.text);
    const rem = if (st.context_legacy) "" else try std.fmt.allocPrint(a, "{s} {s}", .{ s.tr("Remaining", "剩余"), try formatCompactContext(a, @max(@as(i64, 0), st.context_window - st.context_tokens)) });
    const rw = try b.tnumWidth(c, rem, 11, .regular) + 1;
    try c.labelStyled(rect(inner.x + uw + 4, inner.y + 3, @max(0, inner.w - uw - rw - 7), 20), try std.fmt.allocPrint(a, "/ {s} tokens", .{limit}), .{ .px = 11.5, .tnum = true, .color = p.text_subtle });
    try c.labelStyled(rect(inner.right() - rw, inner.y + 3, rw, 20), rem, .{ .px = 11, .tnum = true, .align_x = .right, .color = p.text_muted });
    const bar = rect(inner.x, inner.y + 31, inner.w, 6.5);
    try c.box(bar, 3.25, b.ui.theme.withAlpha(p.border_strong, if (p.dark) 0.55 else 0.32));
    const progress = if (fx.kind == .rising or fx.kind == .compacted)
        std.math.clamp(fx.display_pct / 100.0, 0, 1)
    else
        try c.tween(b.keyId(b.id("ctx.progress"), f.thread.ID), st.context_percent / 100, 0.2, .easeOut);
    const motion_on = !c.scheduler.reduce_motion and !c.instant_transition;
    if (fx.kind == .compacted and !st.context_legacy and motion_on) {
        const trail_end = fx.compactTrailFrac();
        if (trail_end > progress + 0.004) {
            const u = fx.progress();
            const fade = (1.0 - easeOutCubic(std.math.clamp((u - 0.14) / 0.68, 0, 1))) * fx.intensity;
            const ghost_x = bar.x + bar.w * progress;
            const ghost_w = @max(@as(f32, 0), bar.w * (trail_end - progress));
            if (ghost_w > 0.5 and fade > 0.01) {
                try c.scene.pushClip(c.pixels(bar), 3.25 * c.scale);
                defer c.scene.popClip() catch unreachable;
                const gq = c.pixels(rect(ghost_x, bar.y, ghost_w, bar.h));
                try c.scene.linearOklab(gq, 0, .{ gq[0], gq[1], gq[0] + gq[2], gq[1] }, &.{
                    .{ .at = 0, .color = b.ui.theme.withAlpha(relief, 0.62 * fade) },
                    .{ .at = 1, .color = b.ui.theme.withAlpha(relief, 0.06 * fade) },
                });
            }
        }
    }
    if (progress > 0.001 and !st.context_legacy) {
        const fill = rect(bar.x, bar.y, @min(bar.w, @max(bar.h, bar.w * progress)), bar.h);
        if (shown_pct >= 70) {
            try c.box(fill, 3.25, ink);
        } else {
            const q = c.pixels(fill);
            try c.scene.linearOklab(q, 3.25 * c.scale, .{ q[0], q[1], q[0] + q[2], q[1] }, &.{ .{ .at = 0, .color = p.send_grad[0] }, .{ .at = 1, .color = p.send_grad[1] } });
        }
        if (motion_on and (fx.kind == .rising or fx.kind == .compacted)) {
            const u = fx.progress();
            if (u < 0.80) {
                const sw = easeOutCubic(u / 0.80);
                const band_w = @max(@as(f32, 22), fill.w * 0.42);
                const sx = if (fx.kind == .rising)
                    fill.x - band_w + (fill.w + band_w) * sw
                else
                    fill.right() - (fill.w + band_w) * sw;
                const glow_col = b.ui.theme.mix(if (fx.kind == .compacted) relief else ink, b.ui.theme.hex(0xffffff), 0.70);
                const ga = 0.58 * (1.0 - sw) * fx.intensity;
                if (ga > 0.01) {
                    try c.scene.pushClip(c.pixels(fill), 3.25 * c.scale);
                    defer c.scene.popClip() catch unreachable;
                    const sq = c.pixels(rect(sx, fill.y, band_w, fill.h));
                    try c.scene.linearOklab(sq, 0, .{ sq[0], sq[1], sq[0] + sq[2], sq[1] }, &.{
                        .{ .at = 0, .color = b.ui.theme.withAlpha(glow_col, 0) },
                        .{ .at = 0.5, .color = b.ui.theme.withAlpha(glow_col, ga) },
                        .{ .at = 1, .color = b.ui.theme.withAlpha(glow_col, 0) },
                    });
                }
            }
        }
    }
    try c.box(rect(bar.x + bar.w * 0.88 - 1, bar.y - 1, 2, bar.h + 2), 1, p.warning);
    const sub = rect(inner.x, bar.bottom() + 5, inner.w, 15);
    try c.label(sub, s.tr("Context", "当前上下文"), 10.5, p.text_subtle, false);
    try c.labelStyled(sub, s.tr("Auto-compact ≈ 88%", "自动压缩 ≈ 88%"), .{ .px = 10.5, .align_x = .right, .color = p.text_subtle });
    const status = if (st.context_legacy) s.tr("Context pending next turn", "待下一轮更新上下文") else if (st.context_percent >= 80) s.tr("Context nearly full", "上下文接近上限，建议压缩或新开会话") else if (st.context_percent >= 60) s.tr("Context elevated", "上下文偏高，接近自动压缩阈值") else if (st.context_tokens > 0) s.tr("Context healthy", "上下文充裕") else s.tr("No messages in context yet", "暂无上下文消息");
    try c.label(rect(inner.x, sub.bottom() + 5, inner.w, 17), status, 11, if (st.context_percent >= 60) ink else if (st.context_tokens > 0 or st.context_legacy) p.text_muted else p.text_subtle, false);

    var row = rect(r.x, card.bottom() + 10, r.w, 20);
    // Interactive Model limit switcher (cycles common context window sizes wired to thread.config)
    const limit_btn = rect(row.right() - 74, row.y - 2, 74, 24);
    const limit_hit = try c.control(b.id("ctx.model_limit"), limit_btn, f.thread.ID.len > 0);
    try c.label(rect(row.x, row.y, @max(0, limit_btn.x - row.x - 6), row.h), s.tr("Model limit", "模型窗口上限"), 12, p.text_muted, false);
    if (limit_hit.hovered and f.thread.ID.len > 0) try c.border(limit_btn, 6, b.ui.glass.glassHoverBg(p), b.ui.glass.glassHoverBorder(p), 1);
    try c.labelStyled(rect(limit_btn.x, row.y, limit_btn.w - (if (f.thread.ID.len > 0) @as(f32, 16) else 0), row.h), limit, .{ .px = 11.5, .weight = .medium, .tnum = true, .align_x = .right, .color = p.text });
    if (f.thread.ID.len > 0) try c.icon(.chevron_down, rect(limit_btn.right() - 14, row.y + 4.5, 11, 11), p.icon_muted);
    if (limit_hit.clicked and f.thread.ID.len > 0) {
        const presets = [_]i64{ 128_000, 200_000, 400_000, 1_000_000 };
        var next_tok: i64 = presets[0];
        for (presets, 0..) |pv, pi| {
            if (st.context_window <= pv) {
                next_tok = presets[(pi + 1) % presets.len];
                break;
            }
        }
        try f.emit(.{ .set_context_window = .{ .thread_id = f.thread.ID, .tokens = next_tok } });
    }
    if (st.compact_count > 0) {
        row.y += 24;
        try keyValue(c, row, s.tr("Compactions", "自动压缩"), try std.fmt.allocPrint(a, "{d}{s}", .{ st.compact_count, s.tr("", " 次") }));
    }
    if (st.total_tokens > 0) {
        row.y += 24;
        try keyValue(c, row, s.tr("Session cumulative", "会话累计用量"), try std.fmt.allocPrint(a, "{s} tok", .{try b.app.i18n.compactTokens(a, @intCast(st.total_tokens), s.language, "k")}));
    }
}

fn duration(f: *b.Frame, ms: i64) ![]const u8 {
    if (ms <= 0 or (ms < 1000 and f.run != null)) return f.s.tr("0s", "0 秒");
    return captionDuration(f, @intCast(ms));
}

pub fn captionDuration(f: *b.Frame, ms: u64) ![]const u8 {
    if (ms < 1000) return f.s.tr("<1s", "不到 1 秒");
    const total = ms / 1000;
    const a = f.c.temp();
    const unit = f.s.tr("s", " 秒");
    if (total < 60) return std.fmt.allocPrint(a, "{d}{s}", .{ total, unit });
    const h = total / 3600;
    const m = (total / 60) % 60;
    const s = total % 60;
    const minute = f.s.tr("m", " 分");
    if (h > 0) return std.fmt.allocPrint(a, "{d}{s} {d:0>2}{s} {d:0>2}{s}", .{ h, f.s.tr("h", " 小时"), m, minute, s, unit });
    return std.fmt.allocPrint(a, "{d}{s} {d:0>2}{s}", .{ m, minute, s, unit });
}

fn turnLabel(f: *b.Frame, n: usize) ![]const u8 {
    return std.fmt.allocPrint(f.c.temp(), "{s}{d}{s}", .{ f.s.tr("Turn ", "第 "), n, f.s.tr("", " 轮") });
}

pub fn paintSessionPill(f: *b.Frame, header: b.R, edge: f32) !f32 {
    const c = f.c;
    const s = f.s;
    const p = c.palette;
    const st = try b.computeSessionTelemetry(f);
    if (!st.has_data) return edge;
    const a = c.temp();
    const speed = if (st.running) st.turn_speed else st.overall_speed;
    const primary = if (st.running)
        try std.fmt.allocPrint(a, "{s} · {s}", .{ try turnLabel(f, st.turns), try duration(f, st.turn_duration_ms) })
    else if (st.total_tokens > 0)
        try b.app.i18n.compactTokens(a, @intCast(st.total_tokens), s.language, "k")
    else if (speed == 0)
        try std.fmt.allocPrint(a, "{d}{s} · {d}{s}", .{ @max(1, st.turns), s.tr(" turns", " 轮"), st.steps, s.tr(" steps", " 步") })
    else
        "";
    const label = if (speed <= 0) primary else blk: {
        const separator: []const u8 = if (primary.len > 0) " · " else "";
        break :blk if (st.running and speed < 100)
            try std.fmt.allocPrint(a, "{s}{s}{d:.1} tok/s", .{ primary, separator, speed })
        else
            try std.fmt.allocPrint(a, "{s}{s}{d:.0} tok/s", .{ primary, separator, speed });
    };
    const hit_rate = cacheHitRate(st.input_tokens, st.cache_read_tokens, st.cache_write_tokens, st.cache_known);
    const hit_label = if (hit_rate != null and !st.running)
        try std.fmt.allocPrint(a, "{s}{d:.1}%{s}", .{ s.tr("", "命中 "), hit_rate.?, s.tr(" hit", "") })
    else
        "";
    const green_dot = (hit_rate orelse 0) >= 50;
    const cache_gap: f32 = if (green_dot) 19 else 11;
    const text_w = try b.tnumWidth(c, label, 11, .medium);
    const cache_w = if (hit_label.len > 0) cache_gap + try b.tnumWidth(c, hit_label, 11, .medium) else 0;
    const available = @max(0, edge - header.x - 35);
    const show_cache = cache_w > 0 and 44 + text_w + cache_w <= available;
    const width = @min(available, 44 + text_w + (if (show_cache) cache_w else 0));
    if (width < 34) return edge;
    const pill = rect(edge - width, header.y + (header.h - 24) / 2, width, 24);
    s.stats_rect = pill;
    const hit = try c.control(b.id("header.telemetry"), pill, true);
    if (hit.clicked) {
        b.composer.closeAllMenus(&s.compose);
        s.monitor.open = false;
        s.stats_pop_open = !s.stats_pop_open;
        c.requestFrame();
    }
    if (hit.hovered or s.stats_pop_open or (hit.focused and c.focus_visible))
        try c.border(pill, 8, b.ui.glass.glassHoverBg(p), if (hit.focused and c.focus_visible) p.focus else b.ui.glass.glassHoverBorder(p), 1);
    const mark = rect(pill.x + 7, pill.y + 5, 14, 14);
    const orb_rt = if (f.run) |run| b.fallback(run.Runtime, f.thread_model.runtime) else f.thread_model.runtime;
    if (st.running and b.isAnimatingRun(f, f.run)) try b.thinking_orb.paint(f, mark, orb_rt, true) else try c.icon(.activity, mark, p.icon_muted);
    try b.composer.drawTnumLabel(c, rect(mark.right() + 5, pill.y, @max(0, @min(text_w + 1, pill.w - 42)), pill.h), label, 11, .medium, false, p.text_muted);
    if (show_cache) {
        const x = mark.right() + 6 + text_w;
        try c.label(rect(x, pill.y, 7, pill.h), "·", 11, p.text_subtle, false);
        if (green_dot) try c.box(rect(x + 8, pill.y + 9.75, 4.5, 4.5), 2.25, p.success);
        try b.composer.drawTnumLabel(c, rect(x + cache_gap - 2, pill.y, cache_w - cache_gap + 1, pill.h), hit_label, 11, .medium, false, if (green_dot) p.ok_text else p.text_muted);
    }
    try b.live_shimmer.paintDownChevron(c, rect(pill.right() - 14, pill.y + 7, 10, 10), try c.tween(b.id("header.telemetry.chevron"), if (s.stats_pop_open) 1 else 0, 0.16, .easeOut), p.icon_muted);
    return pill.x - 6;
}

fn metricTile(c: *b.C, r: b.R, label: []const u8, value: []const u8, ink: Color) !void {
    const p = c.palette;
    const t = b.ui.theme;
    const white = t.hex(0xffffff);
    const base = if (p.dark) (if (p.surface[3] >= 200.0 / 255.0) p.surface else t.mix(t.withAlpha(p.panel_opaque, 1), white, 0.06)) else if (p.surface_raised[3] >= 200.0 / 255.0) p.surface_raised else white;
    const solid = p.glass_level <= 0.005;
    const border = if (solid) p.border else if (p.dark) t.mix(p.border, t.withAlpha(white, 0.24), 0.34) else t.mix(p.border, t.withAlpha(white, 0.78), 0.38);
    if (!solid and !p.dark) {
        var q = c.pixels(r);
        q[1] += c.scale;
        try c.scene.shadow(q, 11 * c.scale, t.withAlpha(p.shadow, 0.14), 3 * c.scale, c.pixels(r), false);
    }
    try c.border(r, 11, t.withAlpha(base, t.glassTint(if (p.dark) 0.34 else 0.56, p.glass_level)), border, 1);
    var line = try c.text.layoutLines(c.temp(), value, .{ .px = 14.5 * c.scale, .weight = b.weight(660), .tnum = true }, @max(0, r.w - 16) * c.scale, .none, true);
    defer line.deinit();
    try line.emitGlyphs(c.scene, (r.x + r.w / 2) * c.scale - line.metrics.width / 2, (r.y + 9) * c.scale, ink);
    const label_y = r.y + 9 + line.line_height / c.scale + 2.5;
    try c.labelStyled(rect(r.x + 8, label_y, r.w - 16, 13), label, .{ .px = 10.5, .weight = b.weight(500), .color = p.text_subtle, .align_x = .center });
}

const DetailRow = struct { key: []const u8, value: []const u8 };
fn detailRows(f: *b.Frame, st: SessionTelemetry) ![]const DetailRow {
    const s = f.s;
    const a = f.c.temp();
    var rows: std.ArrayList(DetailRow) = .empty;
    try rows.append(a, .{ .key = s.tr("Status", "状态"), .value = if (st.running) s.tr("In progress", "进行中") else s.tr("Completed", "已完成") });
    if (st.turn_total > 0 or st.turn_output > 0) {
        if (st.turn_spend_estimated) {
            try rows.append(a, .{ .key = s.tr("Tokens", "用量"), .value = try std.fmt.allocPrint(a, "~{s} ({s})", .{
                try formatCompactContext(a, st.turn_output),
                s.tr("est. output", "估算输出"),
            }) });
        } else {
            try rows.append(a, .{ .key = s.tr("Tokens", "用量"), .value = try std.fmt.allocPrint(a, "{s} ({s} {s} · {s} {s})", .{
                try formatCompactContext(a, st.turn_total),
                s.tr("Input", "输入"),
                try formatCompactContext(a, st.turn_input),
                s.tr("Output", "输出"),
                try formatCompactContext(a, st.turn_output),
            }) });
        }
    }
    if (cacheHitRate(st.turn_input, st.turn_cache_read, st.turn_cache_write, st.turn_cache_known)) |pct| {
        try rows.append(a, .{ .key = s.tr("Cache", "缓存"), .value = try std.fmt.allocPrint(a, "{s} {s} · {s} {s} · {d:.1}%", .{
            s.tr("Read", "读取"),
            try formatCompactContext(a, st.turn_cache_read),
            s.tr("Write", "写入"),
            try formatCompactContext(a, st.turn_cache_write),
            pct,
        }) });
    } else if (st.running and (st.turn_total > 0 or st.turn_output > 0 or st.context_tokens > 0)) {
        try rows.append(a, .{ .key = s.tr("Cache", "缓存"), .value = s.tr("Pending turn usage", "待本轮结算") });
    } else if (st.turn_spend_estimated) {
        try rows.append(a, .{ .key = s.tr("Cache", "缓存"), .value = s.tr("Unsettled", "未结算") });
    } else if (st.turn_total > 0) {
        try rows.append(a, .{ .key = s.tr("Cache", "缓存"), .value = s.tr("Not reported", "服务商未上报") });
    }
    if (st.turn_duration_ms > 0 or st.running) try rows.append(a, .{ .key = s.tr("Duration", "时长"), .value = try duration(f, st.turn_duration_ms) });
    if (st.total_duration_ms > 0) try rows.append(a, .{ .key = s.tr("Total duration", "累计耗时"), .value = try duration(f, st.total_duration_ms) });
    if (st.turn_speed > 0) try rows.append(a, .{ .key = if (st.turn_average) s.tr("Turn average", "本轮平均速率") else s.tr("Speed", "速度"), .value = try std.fmt.allocPrint(a, "{d:.1} tok/s", .{st.turn_speed}) });
    if (st.context_tokens > 0 and !st.context_legacy) try rows.append(a, .{ .key = s.tr("Context", "当前上下文"), .value = try std.fmt.allocPrint(a, "{s} / {s} ({s})", .{
        try formatCompactContext(a, st.context_tokens), try formatCompactContext(a, st.context_window), try percent(a, st, true),
    }) });
    const model = if (f.s.compose.current != null) b.composer.selection(f) else b.Model{
        .runtime = b.fallback(f.thread.Runtime, f.thread_model.runtime),
        .model = b.fallback(f.thread.Model, f.thread_model.model),
        .provider = f.thread_model.provider,
    };
    try rows.append(a, .{ .key = s.tr("Model", "模型"), .value = if (model.model.len == 0) model.runtime else try std.fmt.allocPrint(a, "{s} / {s}", .{ model.runtime, model.model }) });
    return rows.items;
}

const SessionPanel = struct {
    frame: *b.Frame,
    stats: SessionTelemetry,
    rows: []const DetailRow,

    fn paint(c: *b.C, panel: b.R) !void {
        const view: *const SessionPanel = @ptrCast(@alignCast(c.user_data.?));
        const f = view.frame;
        const s = f.s;
        const st = view.stats;
        const p = c.palette;
        const a = c.temp();
        const r = panel.inset(.symmetric(15, 13));
        try c.icon(.activity, rect(r.x, r.y + 3, 14, 14), p.accent);
        try c.labelWeight(rect(r.x + 21, r.y, r.w * 0.48, 20), s.tr("Turn telemetry", "会话遥测"), 13.5, .semibold, p.text, false);
        const counts = if (s.language == .en)
            try std.fmt.allocPrint(a, "{d} turns · {d} steps", .{ st.turns, st.steps })
        else
            try std.fmt.allocPrint(a, "{d} 轮 · {d} 步 · {d} 条", .{ st.turns, st.steps, st.records });
        try c.labelStyled(rect(r.x + r.w * 0.49, r.y, r.w * 0.51, 20), counts, .{ .px = 11, .tnum = true, .color = p.text_subtle, .align_x = .right });

        const width = (r.w - 14) / 3;
        var tile = rect(r.x, r.y + 29, width, 52);
        try metricTile(c, tile, s.tr("Total tokens", "累计令牌"), if (st.total_tokens > 0) try b.app.i18n.compactTokens(a, @intCast(st.total_tokens), s.language, "k") else "—", p.text);
        tile.x += width + 7;
        try metricTile(c, tile, s.tr("Avg speed", "平均速率"), if (st.overall_speed > 0) try std.fmt.allocPrint(a, "{d:.0}/s", .{st.overall_speed}) else "—", p.accent);
        tile.x += width + 7;
        try metricTile(c, tile, s.tr("Tool calls", "工具调用"), try std.fmt.allocPrint(a, "{d}", .{st.tool_calls}), p.info);

        const bar = rect(r.x, tile.bottom() + 10, r.w, 6.5);
        const total = b.num(st.input_tokens) + b.num(st.output_tokens) + b.num(st.cache_read_tokens) + b.num(st.cache_write_tokens);
        try c.box(bar, 3.25, p.border_subtle);
        if (total > 0) {
            try c.scene.pushClip(c.pixels(bar), 3.25 * c.scale);
            defer c.scene.popClip() catch unreachable;
            var x = bar.x;
            for ([_]i64{ st.cache_read_tokens, st.cache_write_tokens, st.input_tokens, st.output_tokens }, [_]Color{ p.success, p.warning, p.accent, p.info }) |tokens, col| {
                if (tokens == 0) continue;
                const span = bar.w * b.num(tokens) / total;
                try c.box(rect(x, bar.y, span, bar.h), 0, col);
                x += span;
            }
        }
        var row = rect(r.x, bar.bottom() + 5, r.w, 18);
        try c.labelStyled(row, try std.fmt.allocPrint(a, "{s} {s}", .{ s.tr("Input", "输入"), try formatCompactContext(a, st.input_tokens) }), .{ .px = 11, .tnum = true, .color = p.text_muted });
        try c.labelStyled(row, try std.fmt.allocPrint(a, "{s} {s}", .{ s.tr("Output", "输出"), try formatCompactContext(a, st.output_tokens) }), .{ .px = 11, .tnum = true, .align_x = .right, .color = p.text_muted });
        if (cacheHitRate(st.input_tokens, st.cache_read_tokens, st.cache_write_tokens, st.cache_known)) |pct| {
            row.y += 20;
            try c.box(rect(row.x, row.y + 6, 6, 6), 3, if (pct >= 50) p.success else p.warning);
            try c.labelStyled(rect(row.x + 10, row.y, row.w * 0.48, row.h), try std.fmt.allocPrint(a, "{s} {d:.1}%", .{ s.tr("Cache hit", "缓存命中"), pct }), .{ .px = 11, .tnum = true, .color = p.text_muted });
            try c.labelStyled(row, try std.fmt.allocPrint(a, "{s} {s} · {s} {s}", .{
                s.tr("Read", "读取"),
                try formatCompactContext(a, st.cache_read_tokens),
                s.tr("Write", "写入"),
                try formatCompactContext(a, st.cache_write_tokens),
            }), .{ .px = 11, .tnum = true, .align_x = .right, .color = p.text_subtle });
        }
        const divider = row.bottom() + 7;
        try c.box(rect(r.x, divider, r.w, 1), 0, p.border_subtle);
        row.y = divider + 8;
        try c.labelWeight(row, s.tr("Current turn", "当前回合"), 12, .medium, p.text, false);
        for (view.rows) |detail| {
            row.y += 22;
            try keyValue(c, row, detail.key, detail.value);
        }
        try c.label(rect(row.x, row.bottom() + 7, row.w, 16), s.tr("Live metrics include reasoning, tool calls, and network latency.", "实时统计含推理、工具调用与网络等待耗时。"), 10.5, p.text_subtle, false);
    }
};

pub fn sessionPopover(f: *b.Frame) !void {
    const key = b.id("header.telemetry.pop");
    if (!f.s.stats_pop_open and !w.popoverMounted(f.c, key)) return;
    const st = try b.computeSessionTelemetry(f);
    const rows = try detailRows(f, st);
    const cache_h: f32 = if (cacheHitRate(st.input_tokens, st.cache_read_tokens, st.cache_write_tokens, st.cache_known) != null) 20 else 0;
    var panel = SessionPanel{ .frame = f, .stats = st, .rows = rows };
    const prev = f.c.user_data;
    f.c.user_data = &panel;
    defer f.c.user_data = prev;
    _ = try w.popover(f.c, key, f.s.stats_rect, .{ .w = 360, .h = 206 + cache_h + 22 * b.num(rows.len), .align_end = true, .radius = 16 }, &f.s.stats_pop_open, SessionPanel.paint);
}

test "latest usage per run, exact context and compaction order are independent of cumulative totals" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const thread = b.p.Thread{ .ID = "session", .ContextWindowSeq = 4 };
    const events = [_]b.p.Entry{
        .{ .Kind = "input", .RunID = "r" },
        .{ .Kind = "tool", .RunID = "r" },
        .{ .Kind = "tool", .RunID = "r" },
        .{ .Kind = "reasoning", .RunID = "r" },
        .{ .Kind = "usage", .Seq = 4, .RunID = "r", .Text = "{\"contextWindow\":50000,\"total_tokens\":10200000,\"contextTokens\":484300}" },
        .{ .Kind = "usage", .Text = " 37 " },
        .{ .Kind = "usage", .RunID = "r", .Seq = 5, .Text = "{\"usage\":{\"total_tokens\":83400000,\"prompt_tokens\":2000,\"cached_input_tokens\":97000,\"cache_creation_input_tokens\":1000,\"completion_tokens\":240,\"context_window\":1048576},\"durationMs\":10000,\"tokens_per_sec\":30.5,\"service_tier\":\"fast\"}" },
    };
    const st = try buildSessionStats(a, thread, &events, &.{}, null, 0, 272000, .{});
    try std.testing.expectEqual(1, st.turns);
    try std.testing.expectEqual(3, st.steps);
    try std.testing.expectEqual(2, st.tool_calls);
    try std.testing.expectEqual(events.len, st.records);
    try std.testing.expectEqual(83_400_037, st.total_tokens);
    try std.testing.expectEqual(484_300, st.context_tokens);
    try std.testing.expectEqual(1_048_576, st.context_window);
    try std.testing.expectApproxEqAbs(@as(f32, 46.186), st.context_percent, 0.01);
    try std.testing.expect(st.context_exact and !st.context_legacy and st.has_data);
    try std.testing.expectEqual(2000, st.turn_input);
    try std.testing.expectEqual(240, st.turn_output);
    try std.testing.expectEqual(97000, st.turn_cache_read);
    try std.testing.expectEqual(1000, st.turn_cache_write);
    try std.testing.expectEqual(97, cacheHitRate(st.input_tokens, st.cache_read_tokens, st.cache_write_tokens, st.cache_known).?);
    try std.testing.expectEqual(@as(f32, 30.5), st.tok_per_sec);
    try std.testing.expectEqual(10000, st.turn_duration_ms);
    try std.testing.expectEqual(@as(f32, 30.5), st.turn_speed);
    try std.testing.expectEqualStrings("fast", st.turn_service_tier);

    const compact = [_]b.p.Entry{.{ .Kind = "event", .Title = " CoMpAct ", .Text = "{\"postTokens\":12,\"post_tokens\":5000}" }};
    const after = try buildSessionStats(a, thread, &(events ++ compact), &.{}, null, 0, 272000, .{});
    try std.testing.expectEqual(1, after.compact_count);
    try std.testing.expectEqual(5000, after.context_tokens);
    const before = try buildSessionStats(a, thread, events[0..5], &.{}, null, 0, 272000, .{});
    try std.testing.expectEqual(272000, before.context_window);
}

test "legacy context uses one bounded request and distinguishes missing cache from cold cache" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var entries = [_]b.p.Entry{
        .{ .RunID = "r", .Kind = "input" },
        .{ .RunID = "r", .Kind = "usage", .Text = "{\"input_tokens\":41,\"cache_read_input_tokens\":20,\"cache_write_input_tokens\":30,\"output_tokens\":9}" },
        .{ .RunID = "r", .Kind = "tool" },
        .{ .RunID = "r", .Kind = "tool" },
    };
    const single = try buildSessionStats(a, .{}, entries[0..3], &.{}, null, 0, 1000, .{});
    try std.testing.expectEqual(100, single.context_tokens);
    try std.testing.expect(!single.context_exact and !single.context_legacy);
    const multi = try buildSessionStats(a, .{}, &entries, &.{}, null, 0, 1000, .{});
    try std.testing.expect(multi.context_legacy and multi.context_percent == 0 and multi.context_tokens == 0);
    entries[1].Text = "10200000";
    const large = try buildSessionStats(a, .{}, entries[0..2], &.{}, null, 0, 872000, .{});
    try std.testing.expect(large.context_legacy);
    try std.testing.expectEqualStrings("—", try percent(a, large, true));
    entries[1].Text = "{\"input_tokens\":20,\"cache_known\":true,\"output_tokens\":1}";
    const cold = try buildSessionStats(a, .{}, &entries, &.{}, null, 0, 1000, .{});
    try std.testing.expectEqual(0, cacheHitRate(cold.input_tokens, cold.cache_read_tokens, cold.cache_write_tokens, cold.cache_known).?);
    try std.testing.expect(cacheHitRate(20, 0, 0, false) == null);
}

test "active speed uses live output until usage arrives and elapsed time excludes other threads" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const runs = [_]b.p.Run{
        .{ .ThreadID = "t", .ID = "old", .StartedAt = "1970-01-01T08:00:10.100+08:00", .FinishedAt = "1970-01-01T00:00:14.600Z" },
        .{ .ThreadID = "t", .ID = "active", .StartedAt = "1970-01-01T00:00:15.500Z" },
        .{ .ThreadID = "other", .StartedAt = "1970-01-01T00:00:00Z", .FinishedAt = "1970-01-01T00:00:40Z" },
    };
    const entries = [_]b.p.Entry{
        .{ .Kind = "usage", .RunID = "old", .Text = "{\"output_tokens\":40,\"total_tokens\":50,\"duration_ms\":700}" },
        .{ .Kind = "assistant", .RunID = "old", .Text = "Do not count this." },
        .{ .Kind = "assistant", .RunID = "active", .Text = "12345678你好啊" },
        .{ .Kind = "usage", .RunID = "active", .Text = "{\"total_tokens\":100,\"output_tokens\":10,\"tok_per_sec\":30.5}" },
    };
    const live = try buildSessionStats(arena.allocator(), .{ .ID = "t" }, entries[0..3], &runs, runs[1], 17, 1000, .{});
    try std.testing.expect(live.running and live.has_data);
    try std.testing.expectEqual(1, live.turns);
    try std.testing.expectEqual(1500, live.turn_duration_ms);
    try std.testing.expectEqual(6000, live.total_duration_ms);
    try std.testing.expectEqual(4, live.turn_output);
    try std.testing.expectEqual(54, live.total_tokens);
    try std.testing.expectApproxEqAbs(@as(f32, 4.0 / 1.5), live.tok_per_sec, 0.001);
    const exact = try buildSessionStats(arena.allocator(), .{ .ID = "t" }, &entries, &runs, runs[1], 17, 1000, .{});
    try std.testing.expectEqual(150, exact.total_tokens);
    try std.testing.expectEqual(@as(f32, 30.5), exact.tok_per_sec);
    // Weighted streaming speed across turns (40 tok @ 40/0.7s + 10 tok @ 30.5/s), ignoring global run wall time.
    const expected_overall: f32 = @floatCast(50.0 / (0.7 + 10.0 / 30.5));
    try std.testing.expectApproxEqAbs(expected_overall, exact.overall_speed, 0.01);
}

test "streaming tok/s excludes TTFT, tool execution and global session wall time" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const runs = [_]b.p.Run{
        // 120s wall-clock run (e.g., long tool build), but streaming took only 2s (200 tok -> 100 tok/s).
        .{ .ThreadID = "t", .ID = "r1", .StartedAt = "1970-01-01T00:00:00Z", .FinishedAt = "1970-01-01T00:02:00Z" },
        // Active run started 60s ago, but assistant only began streaming 2s ago.
        .{ .ThreadID = "t", .ID = "r2", .StartedAt = "1970-01-01T00:03:00Z" },
    };
    const entries = [_]b.p.Entry{
        .{ .Kind = "usage", .RunID = "r1", .Text = "{\"output_tokens\":200,\"duration_ms\":120000,\"stream_duration_ms\":2000}" },
        .{ .Kind = "assistant", .RunID = "r2", .Status = "inProgress", .StartedAt = "1970-01-01T00:03:58Z", .Text = "12345678901234567890" },
    };
    const idle = try buildSessionStats(arena.allocator(), .{ .ID = "t" }, entries[0..1], runs[0..1], null, 240, 1000, .{});
    try std.testing.expectApproxEqAbs(@as(f32, 100.0), idle.tok_per_sec, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 100.0), idle.overall_speed, 0.01);

    const streaming = try buildSessionStats(arena.allocator(), .{ .ID = "t" }, &entries, &runs, runs[1], 240, 1000, .{});
    // 20 ASCII chars -> 5 estimated tokens over 2s streaming span = 2.5 tok/s (not 5 / 60s).
    try std.testing.expectApproxEqAbs(@as(f32, 2.5), streaming.tok_per_sec, 0.01);

    const codex = try buildSessionStats(arena.allocator(), .{ .ID = "t", .Runtime = "codex" }, &entries, &runs, runs[1], 240, 1000, .{});
    try std.testing.expectApproxEqAbs(@as(f32, 5.0 / 60.0), codex.tok_per_sec, 0.001);
}

test "Codex uses the whole turn for historical rates and keeps counting during tool waits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const thread = b.p.Thread{ .ID = "t", .Runtime = "codex" };
    var run = b.p.Run{ .ThreadID = "t", .ID = "r", .StartedAt = "1970-01-01T00:00:00Z" };
    const raw =
        \\{"usage_scope":"turn","output_tokens":31806,"duration_ms":753936,"stream_duration_ms":14247,"tok_per_sec":2232.5}
    ;
    const entries = [_]b.p.Entry{.{ .Kind = "usage", .RunID = run.ID, .Text = raw }};
    const live = try buildSessionStats(a, thread, &entries, &.{run}, run, 800, 1000, .{});
    try std.testing.expect(live.turn_average);
    try std.testing.expectApproxEqAbs(@as(f32, 31806.0 / 800.0), live.tok_per_sec, 0.001);
    const waiting = try buildSessionStats(a, thread, &entries, &.{run}, run, 900, 1000, .{});
    try std.testing.expectApproxEqAbs(@as(f32, 31806.0 / 900.0), waiting.tok_per_sec, 0.001);
    run.FinishedAt = "1970-01-01T00:12:33.936Z";
    const idle = try buildSessionStats(a, thread, &entries, &.{run}, null, 900, 1000, .{});
    try std.testing.expectApproxEqAbs(@as(f32, 42.2), idle.tok_per_sec, 0.02);
    try std.testing.expectEqual(idle.tok_per_sec, captionRate(try jsonObject(a, raw), "codex"));
    const no_time = try jsonObject(a,
        \\{"usage":{"usage_scope":"turn","output_tokens":1000,"stream_duration_ms":700,"tok_per_sec":1428.6}}
    );
    try std.testing.expectEqual(0, captionRate(no_time, "codex"));
}

test "live Codex speed never reuses a previous turn or the thread's cumulative output" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const thread = b.p.Thread{ .ID = "t", .Runtime = "codex" };
    const run = b.p.Run{ .ThreadID = "t", .ID = "new", .StartedAt = "1970-01-01T00:00:01Z" };
    const entries = [_]b.p.Entry{
        .{ .Kind = "usage", .RunID = "old", .Text = "{\"output_tokens\":149352,\"duration_ms\":1021411,\"tok_per_sec\":146.2}" },
        .{ .Kind = "usage", .RunID = "new", .Text = "{\"output_tokens\":149352,\"cache_known\":true,\"cache_write_tokens\":0,\"duration_ms\":1108,\"tok_per_sec\":134754,\"context_tokens\":171299}" },
        .{ .Kind = "usage", .RunID = "new", .Text = "{\"usage_scope\":\"turn\",\"output_tokens\":1406,\"duration_ms\":55789,\"cache_write_tokens\":0,\"cache_known\":true}" },
    };
    const waiting = try buildSessionStats(arena.allocator(), thread, entries[0..2], &.{run}, run, 2, 272000, .{});
    try std.testing.expect(waiting.overall_speed > 0);
    try std.testing.expectEqual(0, waiting.tok_per_sec);
    try std.testing.expectEqual(0, waiting.turn_output);
    try std.testing.expectEqual(171299, waiting.context_tokens);
    const sample = try buildSessionStats(arena.allocator(), thread, &entries, &.{run}, run, 57, 272000, .{});
    try std.testing.expectEqual(1406, sample.turn_output);
    try std.testing.expectApproxEqAbs(@as(f32, 1406.0 / 56.0), sample.tok_per_sec, 0.01);
    try std.testing.expectEqual(0, rates.perSecond(33, 100, 330));
    try std.testing.expectEqual(0, rates.perSecond(0, 3000, 90));
}

test "model window resolution honors capacity, reserved headroom, provider families and compact units" {
    try std.testing.expectEqual(190000, usableWindow(.{ .default = 200000, .max = 400000, .effective_percent = 95 }, 0));
    try std.testing.expectEqual(380000, usableWindow(.{ .default = 200000, .max = 400000, .effective_percent = 95 }, 1000000));
    try std.testing.expectEqual(300000, usableWindow(.{ .max = 300000 }, 0));
    for ([_][]const u8{ "Claude[1M]", "GPT-5-1M", "1m-context", "Gemini", "orchestrator" }) |model| try std.testing.expectEqual(1000000, inferModelContextWindow("pi", model));
    for ([_][]const u8{ "gpt-6", "GPT-5.4", "gpt-5.3-codex" }) |model| try std.testing.expectEqual(400000, inferModelContextWindow("agy", model));
    try std.testing.expectEqual(1000000, inferModelContextWindow("AGY", ""));
    try std.testing.expectEqual(272000, inferModelContextWindow("codex", ""));
    try std.testing.expectEqual(128000, inferModelContextWindow("codex", "Qwen3"));
    try std.testing.expectEqual(200000, inferModelContextWindow("agy", "claude-sonnet"));
    try std.testing.expectEqual(200000, inferModelContextWindow("pi", ""));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("484.3k", try formatCompactContext(arena.allocator(), 484300));
    try std.testing.expectEqualStrings("1M", try formatCompactContext(arena.allocator(), 1000000));
    try std.testing.expectEqualStrings("1.0M", try formatCompactContext(arena.allocator(), 1048576));
}

test "telemetry values use right-aligned UI punctuation with tabular digits" {
    const c = try b.C.init(std.testing.allocator, null);
    defer c.deinit();
    try c.beginFrame(720, 120, 2, 0);
    const row = rect(15, 10, 330, 22);
    const value = "165.7k / 258.4k (64.1%)";
    const start = c.scene.items.items.len;
    try keyValue(c, row, "", value);
    const end = c.scene.items.items.len;
    try std.testing.expect(end > start);

    var reference = try c.text.shapeSingleLine(value, .{ .px = 11.5 * c.scale, .weight = .medium, .tnum = true });
    defer reference.deinit();
    try reference.emit(c.scene, row.right() * c.scale - reference.width, 90, c.palette.text);
    const items = c.scene.items.items;
    try std.testing.expectEqual(end - start, items.len - end);
    for (items[start..end], items[end..]) |actual, expected| {
        try std.testing.expectEqual(expected.i.rect[0], actual.i.rect[0]);
    }
}

test "context and session popovers anchor to their pills and dismiss on Escape and outside click" {
    const a = std.testing.allocator;
    const tester = try b.ui.tester.Tester.init(a, 1200, 800, true);
    defer tester.deinit();
    var state = try b.WorkbenchState.init(a);
    defer state.deinit();
    state.language = .zh_CN;
    var store = try b.Store.init(a, "telemetry-test");
    defer store.deinit();
    try store.select("p", "t");
    const snap = try b.p.parse(b.p.Snapshot, a,
        \\{"Projects":[{"ID":"p","Name":"Workbench"}],"Threads":[{"ID":"t","ProjectID":"p","Title":"会话统计","Runtime":"codex","Model":"gpt-6"}],"Timeline":[
        \\{"Seq":1,"Kind":"input","RunID":"r","Text":"Hello"},
        \\{"Seq":2,"Kind":"usage","RunID":"r","Text":"{\"context_window\":1048576,\"context_tokens\":484300,\"total_tokens\":83400000,\"output_tokens\":240,\"input_tokens\":2400,\"cache_read_tokens\":97600,\"duration_ms\":10000,\"tok_per_sec\":24}"}]}
    );
    try store.applySnapshot(snap, "t");

    const Host = struct {
        state: *b.WorkbenchState,
        store: *b.Store,
        fn paint(c: *b.C, r: b.R) !void {
            const h: *@This() = @ptrCast(@alignCast(c.user_data.?));
            _ = try b.paintChecked(c, h.state, h.store, r);
        }
        fn panel(c: *b.C, id: u64) !b.R {
            for (c.layout.regions.items) |region| if (region.id == id) return region.rect;
            return error.MissingPopover;
        }
    };
    var host = Host{ .state = &state, .store = &store };
    tester.setView(Host.paint, &host);
    try tester.frame();
    try tester.frame();
    const ctx = state.compose.ctx_rect;
    try std.testing.expectEqual(b.id("composer.ctx"), tester.hitIdAt(ctx.x + ctx.w / 2, ctx.y + ctx.h / 2).?);
    try tester.click(ctx.x + ctx.w / 2, ctx.y + ctx.h / 2);
    try tester.frame();
    try tester.advance(240);
    try std.testing.expect(state.compose.ctx_pop_open and !state.stats_pop_open);
    const panel = try Host.panel(tester.ctx, b.id("composer.ctx.pop"));
    try std.testing.expectEqual(316, panel.w);
    try std.testing.expectApproxEqAbs(ctx.y - 6, panel.bottom(), 0.01);
    try std.testing.expectApproxEqAbs(ctx.right(), panel.right(), 0.01);
    const bar_x = panel.x + 15 + 12;
    const bar_w = panel.w - 2 * (15 + 12);
    const marker = tester.ctx.pixels(rect(bar_x + bar_w * 0.88 - 1, panel.y + 13 + 30 + 10 + 31 - 1, 2, 8.5));
    for (tester.ctx.scene.items.items) |item| {
        if (std.meta.eql(item.i.rect, marker) and std.meta.eql(item.i.color, tester.ctx.palette.warning)) break;
    } else return error.MissingAutoCompactTick;

    try tester.keyDown(.escape, .{});
    try tester.frame();
    try tester.advance(240);
    try std.testing.expect(!state.compose.ctx_pop_open);
    const stats = state.stats_rect;
    try tester.click(stats.x + stats.w / 2, stats.y + stats.h / 2);
    try tester.frame();
    try tester.advance(240);
    try std.testing.expect(state.stats_pop_open and !state.compose.ctx_pop_open);
    const detail = try Host.panel(tester.ctx, b.id("header.telemetry.pop"));
    try std.testing.expectEqual(360, detail.w);
    try std.testing.expectApproxEqAbs(stats.bottom() + 6, detail.y, 0.01);
    try tester.click(detail.x - 10, detail.y + 20);
    try tester.frame();
    try std.testing.expect(!state.stats_pop_open);

    // Optional file-changes pill appears to the left of the telemetry pill without shifting it.
    state.changes = .{ .files = 55, .added = 8126, .removed = 904 };
    tester.ctx.requestFrame();
    try tester.frame();
    try std.testing.expectApproxEqAbs(stats.x, state.stats_rect.x, 0.01);
    try std.testing.expectApproxEqAbs(stats.right(), state.stats_rect.right(), 0.01);
    try std.testing.expectEqual(b.id("header.changes"), tester.hitIdAt(state.stats_rect.x - 18, state.stats_rect.y + state.stats_rect.h / 2).?);
    state.changes = .{};

    try store.select("p", "empty");
    try store.applySnapshot(try b.p.parse(b.p.Snapshot, a,
        \\{"Threads":[{"ID":"empty","ProjectID":"p","Runtime":"agy"}],"Timeline":[]}
    ), "empty");
    tester.ctx.requestFrame();
    try tester.advance(240);
    try std.testing.expect(!state.compose.ctx_rect.isEmpty());
    try std.testing.expect(state.stats_rect.isEmpty());
    try std.testing.expectEqual(1000000, state.telemetry_cache.stats.context_window);
    try std.testing.expectEqual(0, state.telemetry_cache.stats.context_percent);
    try std.testing.expect(!state.compose.ctx_pop_open and !state.stats_pop_open);
}

test "parseUsage decodes both snake_case and legacy camelCase daemon payloads" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const camel = (try parseUsage(a, "agy", "{\"inputTokens\":9823,\"outputTokens\":21,\"cacheReadTokens\":5000,\"cacheWriteTokens\":100,\"cacheKnown\":true,\"totalTokens\":14944,\"contextTokens\":9844,\"contextWindow\":1048576,\"durationMs\":1500,\"tokPerSec\":14.0,\"serviceTier\":\"fast\"}")).?;
    try std.testing.expectEqual(@as(i64, 9823), camel.input);
    try std.testing.expectEqual(@as(i64, 21), camel.output);
    try std.testing.expectEqual(@as(i64, 5000), camel.read);
    try std.testing.expectEqual(@as(i64, 100), camel.write);
    try std.testing.expect(camel.cache_known);
    try std.testing.expectEqual(@as(i64, 14944), camel.total);
    try std.testing.expectEqual(@as(i64, 9844), camel.context);
    try std.testing.expectEqual(@as(i64, 1048576), camel.window);
    try std.testing.expectEqual(@as(i64, 1500), camel.duration);
    try std.testing.expectApproxEqAbs(@as(f32, 14.0), camel.speed, 0.01);
    try std.testing.expectEqualStrings("fast", camel.tier);
}

test "streaming thinking updates live output and tok/s after context-only or earlier-step usage" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const thread = b.p.Thread{ .ID = "t", .Runtime = "pi" };
    const run = b.p.Run{ .ThreadID = "t", .ID = "r1", .StartedAt = "1970-01-01T00:00:00Z" };
    // 400 ASCII chars -> 100 estimated thinking tokens over 2s = 50 tok/s.
    const thinking_400: [400]u8 = @splat('a');
    const thinking_slice: []const u8 = &thinking_400;

    // 1. Context-only usage (output=0, e.g. message_start / usage_update) + live thinking block:
    //    must report live thinking output and streaming rate instead of 0.
    const ctx_only = [_]b.p.Entry{
        .{ .Kind = "usage", .RunID = "r1", .Text = "{\"context_tokens\":200000,\"context_window\":1048576}" },
        .{ .Kind = "reasoning", .RunID = "r1", .Status = "inProgress", .StartedAt = "1970-01-01T00:00:08Z", .Text = thinking_slice },
    };
    const st1 = try buildSessionStats(a, thread, &ctx_only, &.{run}, run, 10, 1_000_000, .{});
    try std.testing.expectEqual(@as(i64, 200_000), st1.context_tokens);
    try std.testing.expectEqual(@as(i64, 100), st1.turn_output);
    try std.testing.expectApproxEqAbs(@as(f32, 50.0), st1.tok_per_sec, 0.1);

    // 2. Multi-step turn: Step 1 committed 1500 output over 15s (100 tok/s), then Step 2 streams
    //    100 thinking tokens over 2s -> live combined output = 1600 over 17s = 94.1 tok/s.
    const multi_step = [_]b.p.Entry{
        .{ .Kind = "reasoning", .RunID = "r1", .Status = "completed", .StartedAt = "1970-01-01T00:00:01Z", .EndedAt = "1970-01-01T00:00:16Z", .Text = "step1" },
        .{ .Kind = "usage", .RunID = "r1", .Text = "{\"input_tokens\":2000,\"output_tokens\":1500,\"cache_read_tokens\":196500,\"total_tokens\":200000,\"context_tokens\":200000,\"duration_ms\":60000,\"stream_duration_ms\":15000,\"tok_per_sec\":100.0}" },
        .{ .Kind = "reasoning", .RunID = "r1", .Status = "inProgress", .StartedAt = "1970-01-01T00:00:58Z", .Text = thinking_slice },
    };
    const st2 = try buildSessionStats(a, thread, &multi_step, &.{run}, run, 60, 1_000_000, .{});
    try std.testing.expectEqual(@as(i64, 1600), st2.turn_output);
    try std.testing.expectApproxEqAbs(@as(f32, 1600.0 / 17.0), st2.tok_per_sec, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 1600.0 / 17.0), st2.overall_speed, 0.1);
}

test "ContextFx animates context rises and compactions cleanly, ignores thread/window switches, and settles to 0 FPS" {
    const t = std.testing;
    const a = t.allocator;
    const tester = try b.ui.tester.Tester.init(a, 600, 300, true);
    defer tester.deinit();
    var state = try b.WorkbenchState.init(a);
    defer state.deinit();
    var store = try b.Store.init(a, "ctx-fx-test");
    defer store.deinit();

    var frame = b.Frame{
        .c = tester.ctx,
        .s = &state,
        .store = &store,
        .snap = .{},
        .thread = .{ .ID = "thread-a" },
    };

    var now: f64 = 1.0;
    // 1. Initial paint snaps immediately with zero spurious animation.
    try tester.ctx.beginFrame(600, 300, 1, now);
    const st0 = SessionTelemetry{ .context_tokens = 26_000, .context_window = 100_000, .context_percent = 26.0, .has_data = true };
    const w0 = try contextPillWidth(&frame, st0);
    try paintContextPill(&frame, rect(100, 100, w0, 28), st0);
    try t.expectEqual(ContextFx.Kind.idle, state.context_fx.kind);
    try t.expectApproxEqAbs(@as(f32, 26.0), state.context_fx.display_pct, 0.001);
    _ = try tester.ctx.finishFrame(false);

    // 2. Context rise after a long 5-second idle gap must NOT be skipped by stale wakeup dt!
    now += 5.0;
    try tester.ctx.beginFrame(600, 300, 1, now);
    const st_rise = SessionTelemetry{ .context_tokens = 42_000, .context_window = 100_000, .context_percent = 42.0, .has_data = true };
    const w_rise = try contextPillWidth(&frame, st_rise);
    try paintContextPill(&frame, rect(100, 100, w_rise, 28), st_rise);
    try t.expectEqual(ContextFx.Kind.rising, state.context_fx.kind);
    try t.expectEqual(@as(f64, 0), state.context_fx.elapsed);
    try t.expect(tester.ctx.needsFrame());
    _ = try tester.ctx.finishFrame(false);

    // Step mid-rise (~0.18s): display_pct smoothly climbs between 26% and 42%.
    for (0..9) |_| {
        now += 0.02;
        try tester.ctx.beginFrame(600, 300, 1, now);
        try paintContextPill(&frame, rect(100, 100, w_rise, 28), st_rise);
        _ = try tester.ctx.finishFrame(false);
    }
    try t.expectEqual(ContextFx.Kind.rising, state.context_fx.kind);
    try t.expect(state.context_fx.display_pct > 28.0 and state.context_fx.display_pct < 42.0);

    // Advance past rise_duration -> settles cleanly to idle (0 FPS) at exact target 42%.
    for (0..35) |_| {
        now += 0.02;
        try tester.ctx.beginFrame(600, 300, 1, now);
        try paintContextPill(&frame, rect(100, 100, w_rise, 28), st_rise);
        _ = try tester.ctx.finishFrame(false);
    }
    try t.expectEqual(ContextFx.Kind.idle, state.context_fx.kind);
    try t.expectApproxEqAbs(@as(f32, 42.0), state.context_fx.display_pct, 0.001);
    try t.expect(!tester.ctx.needsFrame());

    // 3. Live compaction (inProgress) enters .compacting_live vortex, then transitions to .compacted rewind burst.
    now += 0.5;
    try tester.ctx.beginFrame(600, 300, 1, now);
    const st_compacting = SessionTelemetry{ .context_tokens = 86_000, .context_window = 100_000, .context_percent = 86.0, .compacting = true, .running = true, .has_data = true };
    try paintContextPill(&frame, rect(100, 100, w_rise, 28), st_compacting);
    try t.expectEqual(ContextFx.Kind.compacting_live, state.context_fx.kind);
    try t.expect(tester.ctx.needsFrame());
    _ = try tester.ctx.finishFrame(false);

    now += 0.02;
    try tester.ctx.beginFrame(600, 300, 1, now);
    const st_compacted = SessionTelemetry{ .context_tokens = 18_000, .context_window = 100_000, .context_percent = 18.0, .compact_count = 1, .compacting = false, .has_data = true };
    const w_comp = try contextPillWidth(&frame, st_compacted);
    try paintContextPill(&frame, rect(100, 100, w_comp, 28), st_compacted);
    try t.expectEqual(ContextFx.Kind.compacted, state.context_fx.kind);
    try t.expectApproxEqAbs(@as(f32, 86.0), state.context_fx.anim_from_pct, 0.01);
    try t.expectApproxEqAbs(@as(f32, 18.0), state.context_fx.anim_to_pct, 0.01);
    try t.expect(tester.ctx.needsFrame());
    _ = try tester.ctx.finishFrame(false);

    // Mid-compaction (~0.24s): display_pct rewinds downward with ghost trail trailing behind.
    for (0..12) |_| {
        now += 0.02;
        try tester.ctx.beginFrame(600, 300, 1, now);
        try paintContextPill(&frame, rect(100, 100, w_comp, 28), st_compacted);
        _ = try tester.ctx.finishFrame(false);
    }
    try t.expectEqual(ContextFx.Kind.compacted, state.context_fx.kind);
    try t.expect(state.context_fx.display_pct < 86.0 and state.context_fx.display_pct > 18.0);
    try t.expect(state.context_fx.compactTrailFrac() >= state.context_fx.display_pct / 100.0);

    // Advance past compact_duration -> settles cleanly to idle (0 FPS) at 18%.
    for (0..45) |_| {
        now += 0.02;
        try tester.ctx.beginFrame(600, 300, 1, now);
        try paintContextPill(&frame, rect(100, 100, w_comp, 28), st_compacted);
        _ = try tester.ctx.finishFrame(false);
    }
    try t.expectEqual(ContextFx.Kind.idle, state.context_fx.kind);
    try t.expectApproxEqAbs(@as(f32, 18.0), state.context_fx.display_pct, 0.001);
    try t.expect(!tester.ctx.needsFrame());

    // 4. Changing model context window (100k -> 1M) drops % without firing a fake compaction celebration.
    now += 0.2;
    try tester.ctx.beginFrame(600, 300, 1, now);
    const st_win = SessionTelemetry{ .context_tokens = 18_000, .context_window = 1_000_000, .context_percent = 1.8, .compact_count = 1, .has_data = true };
    try paintContextPill(&frame, rect(100, 100, w_comp, 28), st_win);
    try t.expectEqual(ContextFx.Kind.idle, state.context_fx.kind);
    _ = try tester.ctx.finishFrame(false);

    // 5. Switching thread snaps cleanly without firing rise/compaction FX.
    frame.thread.ID = "thread-b";
    now += 0.2;
    try tester.ctx.beginFrame(600, 300, 1, now);
    const st_other = SessionTelemetry{ .context_tokens = 75_000, .context_window = 100_000, .context_percent = 75.0, .has_data = true };
    try paintContextPill(&frame, rect(100, 100, w_comp, 28), st_other);
    try t.expectEqual(ContextFx.Kind.idle, state.context_fx.kind);
    try t.expectApproxEqAbs(@as(f32, 75.0), state.context_fx.display_pct, 0.001);
    _ = try tester.ctx.finishFrame(false);
}

test "duration keeps zero-padded minutes and seconds whenever a higher unit is present" {
    const t = std.testing;
    const c = try b.C.init(t.allocator, null);
    defer c.deinit();
    var store = try b.Store.init(t.allocator, "dur-test");
    defer store.deinit();
    var state = try b.WorkbenchState.init(t.allocator);
    defer state.deinit();
    var f = b.Frame{ .c = c, .s = &state, .store = &store, .snap = .{} };

    state.language = .zh_CN;
    try t.expectEqualStrings("不到 1 秒", try duration(&f, 400));
    try t.expectEqualStrings("4 秒", try duration(&f, 4_000));
    try t.expectEqualStrings("10 分 00 秒", try duration(&f, 600_000));
    try t.expectEqualStrings("10 分 01 秒", try duration(&f, 601_000));
    try t.expectEqualStrings("10 分 04 秒", try duration(&f, 604_000));
    try t.expectEqualStrings("1 小时 00 分 00 秒", try duration(&f, 3_600_000));
    try t.expectEqualStrings("1 小时 00 分 05 秒", try duration(&f, 3_605_000));
    try t.expectEqualStrings("1 小时 02 分 09 秒", try duration(&f, 3_729_000));
    try t.expectEqualStrings("不到 1 秒", try captionDuration(&f, 20));
    try t.expectEqualStrings("59 秒", try captionDuration(&f, 59_999));
    try t.expectEqualStrings("1 分 00 秒", try captionDuration(&f, 60_000));
    try t.expectEqualStrings("9 分 12 秒", try captionDuration(&f, 552_600));
    try t.expectEqualStrings("59 分 59 秒", try captionDuration(&f, 3_599_999));
    f.run = .{ .State = "running" };
    try t.expectEqualStrings("0 秒", try duration(&f, 999));
    try t.expectEqualStrings("1 秒", try duration(&f, 1_000));
    try t.expectEqualStrings("不到 1 秒", try captionDuration(&f, 999));
    f.run = null;

    state.language = .en;
    try t.expectEqualStrings("<1s", try captionDuration(&f, 400));
    try t.expectEqualStrings("9m 12s", try captionDuration(&f, 552_600));
    try t.expectEqualStrings("1h 02m 09s", try captionDuration(&f, 3_729_500));
    try t.expectEqualStrings("10m 00s", try duration(&f, 600_000));
    try t.expectEqualStrings("10m 04s", try duration(&f, 604_000));
    try t.expectEqualStrings("1h 00m 00s", try duration(&f, 3_600_000));
    try t.expectEqualStrings("1h 02m 09s", try duration(&f, 3_729_000));
}

test "detailRows never labels running, estimated, or unreported cache as legacy and preserves carried-forward session totals" {
    const t = std.testing;
    const c = try b.C.init(t.allocator, null);
    defer c.deinit();
    var store = try b.Store.init(t.allocator, "tel-cache-label");
    defer store.deinit();
    var state = try b.WorkbenchState.init(t.allocator);
    defer state.deinit();
    state.language = .zh_CN;
    var f = b.Frame{
        .c = c,
        .s = &state,
        .store = &store,
        .snap = .{},
        .thread = .{ .ID = "t1", .Runtime = "agy", .Model = "gemini-4-neon" },
    };

    const findRow = struct {
        fn get(rows: []const DetailRow, key: []const u8) ?[]const u8 {
            for (rows) |row| if (std.mem.eql(u8, row.key, key)) return row.value;
            return null;
        }
    }.get;

    // 1. Active AGY turn before spend settles + carried-forward historical run_usage:
    //    session totals include the historical run, context keeps the live turn's newer value,
    //    and current turn cache says "待本轮结算" (NEVER "未记录（旧版）").
    const run_live = b.p.Run{ .ThreadID = "t1", .ID = "r-live", .Runtime = "agy", .StartedAt = "1970-01-01T00:01:00Z" };
    const entries = [_]b.p.Entry{
        .{ .ID = "e-old-anchor", .Seq = 100, .Kind = "input", .RunID = "r-live" },
        .{ .ID = "r-prev-usage-ctx", .Seq = 100, .Kind = "usage", .RunID = "r-prev", .Runtime = "agy", .Text = "{\"total_tokens\":1000000,\"input_tokens\":20000,\"output_tokens\":5000,\"cache_read_tokens\":975000,\"cache_write_tokens\":0,\"cache_known\":true,\"context_tokens\":200000,\"context_window\":1048576}" },
        .{ .ID = "r-live-usage", .Seq = 105, .Kind = "usage", .RunID = "r-live", .Runtime = "agy", .Text = "{\"total_tokens\":0,\"input_tokens\":0,\"output_tokens\":0,\"cache_read_tokens\":0,\"cache_write_tokens\":0,\"cache_known\":false,\"context_tokens\":346900,\"context_window\":1048576}" },
        .{ .ID = "a-live", .Seq = 106, .Kind = "assistant", .RunID = "r-live", .Status = "inProgress", .StartedAt = "1970-01-01T00:01:10Z", .Text = "12345678901234567890" },
    };
    const st_live = try buildSessionStats(c.temp(), .{ .ID = "t1", .Runtime = "agy" }, &entries, &.{run_live}, run_live, 80, 1_000_000, .{});
    try t.expectEqual(@as(i64, 346_900), st_live.context_tokens);
    try t.expectEqual(@as(i64, 975_000), st_live.cache_read_tokens);
    try t.expect(st_live.cache_known);
    try t.expect(st_live.turn_spend_estimated);
    const live_rows = try detailRows(&f, st_live);
    try t.expectEqualStrings("待本轮结算", findRow(live_rows, "缓存").?);
    try t.expect(std.mem.indexOf(u8, findRow(live_rows, "用量").?, "估算输出") != null);

    // 2. Cancelled/interrupted turn with estimated-only usage says "未结算".
    const est_entries = [_]b.p.Entry{
        .{ .ID = "u-est", .Seq = 1, .Kind = "usage", .RunID = "r-est", .Text = "{\"total_tokens\":27,\"output_tokens\":27,\"estimated\":true}" },
    };
    const st_est = try buildSessionStats(c.temp(), .{ .ID = "t1" }, &est_entries, &.{}, null, 0, 1_000_000, .{});
    const est_rows = try detailRows(&f, st_est);
    try t.expectEqualStrings("未结算", findRow(est_rows, "缓存").?);

    // 3. Completed turn where provider omitted cache fields says "服务商未上报" (EN: "Not reported").
    const no_cache_entries = [_]b.p.Entry{
        .{ .ID = "u-nc", .Seq = 1, .Kind = "usage", .RunID = "r-nc", .Text = "{\"total_tokens\":500,\"input_tokens\":400,\"output_tokens\":100}" },
    };
    const st_nc = try buildSessionStats(c.temp(), .{ .ID = "t1" }, &no_cache_entries, &.{}, null, 0, 1_000_000, .{});
    const nc_rows_zh = try detailRows(&f, st_nc);
    try t.expectEqualStrings("服务商未上报", findRow(nc_rows_zh, "缓存").?);
    state.language = .en;
    const nc_rows_en = try detailRows(&f, st_nc);
    try t.expectEqualStrings("Not reported", findRow(nc_rows_en, "Cache").?);
}
