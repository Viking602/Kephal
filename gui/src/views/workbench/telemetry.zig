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
    total_duration_ms: i64 = 0,
    turn_duration_ms: i64 = 0,
    turn_total: i64 = 0,
    turn_input: i64 = 0,
    turn_output: i64 = 0,
    turn_cache_read: i64 = 0,
    turn_cache_write: i64 = 0,
    turn_cache_known: bool = false,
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
    for (s) |ch| {
        if (ch < 0x80) ascii += 1 else if (ch & 0xc0 != 0x80) other += 1;
    }
    return @intFromFloat(@max(1, @round(b.num(ascii) / 4 + b.num(other) / 1.5)));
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
    const codex = b.same(thread.Runtime, "codex");
    var has_usage = false;
    for (timeline) |e| {
        if (e.RunID.len > 0) latest_run = e.RunID;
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
        } else if (b.same(e.Kind, "event") and std.ascii.eqlIgnoreCase(std.mem.trim(u8, e.Title, " \t\r\n"), "compact")) {
            st.compact_count += 1;
            const data = Fields{ .root = try jsonObject(a, e.Text) };
            const after = @max(data.count(&.{"postTokens"}), data.count(&.{"post_tokens"}));
            if (after > 0) {
                st.context_tokens = after;
                st.context_exact = true;
            }
        } else if (b.same(e.Kind, "usage")) {
            const m = try parseUsage(a, thread.Runtime, e.Text) orelse continue;
            if (m.context > 0) {
                st.context_tokens = m.context;
                st.context_exact = true;
            }
            if (m.window > 0 and (thread.ContextWindowSeq == 0 or e.Seq > thread.ContextWindowSeq)) st.context_window = m.window;
            // An older daemon may still be streaming thread-wide counters after
            // a GUI restart. Preserve context but estimate live output from text.
            if (m.scope == .legacy_thread and active != null and b.same(e.RunID, active.?.ID)) continue;
            has_usage = true;
            if (e.RunID.len > 0) try usage_by_run.put(e.RunID, m) else {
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
    if (raw.len < 20 or raw[4] != '-' or raw[7] != '-' or raw[10] != 'T' or raw[13] != ':' or raw[16] != ':') return null;
    const year = std.fmt.parseUnsigned(u16, raw[0..4], 10) catch return null;
    const month = std.fmt.parseUnsigned(u8, raw[5..7], 10) catch return null;
    const day = std.fmt.parseUnsigned(u8, raw[8..10], 10) catch return null;
    if (year <= 1 or month == 0 or month > 12 or day == 0 or day > std.time.epoch.getDaysInMonth(year, @fromBackingInt(@intCast(month)))) return null;
    const h = std.fmt.parseUnsigned(u8, raw[11..13], 10) catch return null;
    const m = std.fmt.parseUnsigned(u8, raw[14..16], 10) catch return null;
    const sec = std.fmt.parseUnsigned(u8, raw[17..19], 10) catch return null;
    if (h > 23 or m > 59 or sec > 59) return null;
    var pos: usize = 19;
    var fraction: i64 = 0;
    if (raw[pos] == '.') {
        pos += 1;
        var scale: i64 = 100;
        while (pos < raw.len and std.ascii.isDigit(raw[pos])) : (pos += 1) {
            fraction += (raw[pos] - '0') * scale;
            scale = @divTrunc(scale, 10);
        }
    }
    const zone = raw[pos..];
    var offset: i64 = 0;
    if (!b.same(zone, "Z")) {
        if (zone.len != 6 or (zone[0] != '+' and zone[0] != '-') or zone[3] != ':') return null;
        const oh = std.fmt.parseUnsigned(u8, zone[1..3], 10) catch return null;
        const om = std.fmt.parseUnsigned(u8, zone[4..6], 10) catch return null;
        if (oh > 23 or om > 59) return null;
        offset = @as(i64, oh) * 3600 + @as(i64, om) * 60;
        if (zone[0] == '-') offset = -offset;
    }
    const y = @as(i64, year) - @intFromBool(month <= 2);
    const mo = @as(i64, month) + (if (month <= 2) @as(i64, 9) else -3);
    const days = 365 * y + @divFloor(y, 4) - @divFloor(y, 100) + @divFloor(y, 400) + @divFloor(153 * mo + 2, 5) + day - 719469;
    return (days * 86400 + @as(i64, h) * 3600 + @as(i64, m) * 60 + sec - offset) * 1000 + fraction;
}

fn contextColor(p: b.ui.theme.Palette, pct: f32) Color {
    return if (pct >= 80) p.danger else if (pct >= 60) p.warning else if (pct > 0) p.accent else p.icon_muted;
}

fn ring(c: *b.C, r: b.R, pct: f32) !void {
    const track = b.ui.theme.withAlpha(c.palette.border_strong, if (c.palette.dark) 0.55 else 0.36);
    const fill = contextColor(c.palette, pct);
    const stroke: f32 = 1.8;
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

fn percent(a: A, st: SessionTelemetry, precise: bool) ![]const u8 {
    if (st.context_legacy) return "—";
    if (st.context_tokens == 0) return "0%";
    if (st.context_percent > 0 and st.context_percent < 1.0) return "<1%";
    if (precise) return std.fmt.allocPrint(a, "{d:.1}%", .{st.context_percent});
    return std.fmt.allocPrint(a, "{d:.0}%", .{st.context_percent});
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

pub fn contextPillWidth(c: *b.C, st: SessionTelemetry) !f32 {
    if (st.context_window <= 0) return 0;
    const m = try c.text.measure(try percent(c.temp(), st, false), .{ .px = 11.5 * c.scale, .weight = b.weight(550), .mono = true, .tnum = true }, 120 * c.scale);
    return 7 + 14 + 5.5 + @ceil(m.width / c.scale) + 8;
}

pub fn paintContextPill(f: *b.Frame, r: b.R, st: SessionTelemetry) !void {
    const c = f.c;
    const s = &f.s.compose;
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
    const gauge = rect(r.x + 7, r.y + (r.h - 14) / 2, 14, 14);
    try ring(c, gauge, st.context_percent);
    const x = gauge.right() + 5.5;
    try b.composer.drawTnumLabel(c, rect(x, r.y, @max(0, r.right() - x - 8), r.h), try percent(c.temp(), st, false), 11.5, b.weight(550), true, if (st.context_percent >= 60) contextColor(c.palette, st.context_percent) else c.palette.text_muted);
    if (hit.hovered and !s.ctx_pop_open) {
        const delay = 0.35 - (c.now - c.hover_since);
        if (delay > 0) c.scheduleWake(delay) else try w.tooltip(c, r, try usageTip(f, st));
    }
}

fn keyValue(c: *b.C, r: b.R, key: []const u8, value: []const u8) !void {
    const kw = @min(r.w * 0.52, try b.textWidth(c, key, 12, .regular));
    try c.label(rect(r.x, r.y, kw + 1, r.h), key, 12, c.palette.text_muted, false);
    try c.labelStyled(rect(r.x + kw + 6, r.y, @max(0, r.w - kw - 6), r.h), value, .{ .px = 11.5, .weight = .medium, .mono = true, .align_x = .right });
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
    const a = c.temp();
    const p = c.palette;
    const ink = contextColor(p, st.context_percent);
    const r = panel.inset(.symmetric(15, 13));
    const badge = try percent(a, st, true);
    const bw = 16 + try b.textWidth(c, badge, 11.5, .semibold);
    try ring(c, rect(r.x, r.y + 2, 16, 16), st.context_percent);
    try c.labelWeight(rect(r.x + 23, r.y, r.w - bw - 27, 20), s.tr("Context window", "上下文窗口"), 13.5, .semibold, p.text, false);
    const br = rect(r.right() - bw, r.y, bw, 20);
    try c.border(br, 10, b.ui.theme.withAlpha(ink, 0.10), b.ui.theme.withAlpha(ink, 0.24), 1);
    try c.labelStyled(br, badge, .{ .px = 11.5, .mono = true, .weight = .semibold, .align_x = .center, .color = ink });

    const card = rect(r.x, r.y + 30, r.w, 102);
    try c.border(card, 11, b.ui.glass.glassCardFill(p), b.ui.glass.glassCardBorder(p), 1);
    const inner = card.inset(.symmetric(12, 10));
    const used = if (st.context_legacy) "—" else try formatCompactContext(a, st.context_tokens);
    const limit = try formatCompactContext(a, st.context_window);
    const used_metrics = try c.text.measure(used, .{ .px = 18 * c.scale, .weight = .bold, .mono = true, .tnum = true }, inner.w * c.scale);
    const uw = @ceil(used_metrics.width / c.scale) + 1;
    try b.composer.drawTnumLabel(c, rect(inner.x, inner.y, uw, 23), used, 18, .bold, true, p.text);
    const rem = if (st.context_legacy) "" else try std.fmt.allocPrint(a, "{s} {s}", .{ s.tr("Remaining", "剩余"), try formatCompactContext(a, @max(@as(i64, 0), st.context_window - st.context_tokens)) });
    const rem_measure = try c.text.measure(rem, .{ .px = 11 * c.scale, .mono = true }, inner.w * c.scale);
    const rw = @ceil(rem_measure.width / c.scale) + 1;
    try c.labelStyled(rect(inner.x + uw + 4, inner.y + 3, @max(0, inner.w - uw - rw - 7), 20), try std.fmt.allocPrint(a, "/ {s} tokens", .{limit}), .{ .px = 11.5, .mono = true, .color = p.text_subtle });
    try c.labelStyled(rect(inner.right() - rw, inner.y + 3, rw, 20), rem, .{ .px = 11, .mono = true, .align_x = .right, .color = p.text_muted });
    const bar = rect(inner.x, inner.y + 31, inner.w, 6.5);
    try c.box(bar, 3.25, b.ui.theme.withAlpha(p.border_strong, if (p.dark) 0.55 else 0.32));
    const progress = try c.tween(b.keyId(b.id("ctx.progress"), f.thread.ID), st.context_percent / 100, 0.2, .easeOut);
    if (progress > 0.001 and !st.context_legacy) {
        const fill = rect(bar.x, bar.y, @min(bar.w, @max(bar.h, bar.w * progress)), bar.h);
        if (st.context_percent >= 70) {
            try c.box(fill, 3.25, ink);
        } else {
            const q = c.pixels(fill);
            try c.scene.linearOklab(q, 3.25 * c.scale, .{ q[0], q[1], q[0] + q[2], q[1] }, &.{ .{ .at = 0, .color = p.send_grad[0] }, .{ .at = 1, .color = p.send_grad[1] } });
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
    try c.labelStyled(rect(limit_btn.x, row.y, limit_btn.w - (if (f.thread.ID.len > 0) @as(f32, 16) else 0), row.h), limit, .{ .px = 11.5, .weight = .medium, .mono = true, .align_x = .right, .color = p.text });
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
    const sec = @divTrunc(ms, 1000);
    if (sec == 0 and ms > 0 and f.run == null) return f.s.tr("<1s", "不到 1 秒");
    if (sec < 60) return std.fmt.allocPrint(f.c.temp(), "{d}{s}", .{ sec, f.s.tr("s", " 秒") });
    const hours = sec >= 3600;
    const major = if (hours) @divTrunc(sec, 3600) else @divTrunc(sec, 60);
    const minor = if (hours) @rem(@divTrunc(sec, 60), 60) else @rem(sec, 60);
    const major_unit = if (hours) f.s.tr("h", " 小时") else f.s.tr("m", " 分");
    const minor_unit = if (hours) f.s.tr("m", " 分") else f.s.tr("s", " 秒");
    if (minor == 0) return std.fmt.allocPrint(f.c.temp(), "{d}{s}", .{ major, major_unit });
    return std.fmt.allocPrint(f.c.temp(), "{d}{s} {d}{s}", .{ major, major_unit, minor, minor_unit });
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
    const label_metrics = try c.text.measure(label, .{ .px = 11 * c.scale, .weight = .medium, .mono = !st.running, .tnum = true }, 0);
    const text_w = @ceil(label_metrics.width / c.scale);
    const cache_metrics = try c.text.measure(hit_label, .{ .px = 11 * c.scale, .weight = .medium, .mono = true, .tnum = true }, 0);
    const cache_w = if (hit_label.len > 0) cache_gap + @ceil(cache_metrics.width / c.scale) else 0;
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
    if (st.running and b.isAnimatingRun(f, f.run)) try b.thinking_orb.paint(f, mark, f.thread_model.runtime, true) else try c.icon(.activity, mark, p.icon_muted);
    try b.composer.drawTnumLabel(c, rect(mark.right() + 5, pill.y, @max(0, @min(text_w + 1, pill.w - 42)), pill.h), label, 11, .medium, !st.running, p.text_muted);
    if (show_cache) {
        const x = mark.right() + 6 + text_w;
        try c.label(rect(x, pill.y, 7, pill.h), "·", 11, p.text_subtle, false);
        if (green_dot) try c.box(rect(x + 8, pill.y + 9.75, 4.5, 4.5), 2.25, p.success);
        try b.composer.drawTnumLabel(c, rect(x + cache_gap - 2, pill.y, cache_w - cache_gap + 1, pill.h), hit_label, 11, .medium, true, if (green_dot) p.ok_text else p.text_muted);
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
        try rows.append(a, .{ .key = s.tr("Tokens", "用量"), .value = try std.fmt.allocPrint(a, "{s} ({s} {s} · {s} {s})", .{
            try formatCompactContext(a, st.turn_total),
            s.tr("Input", "输入"),
            try formatCompactContext(a, st.turn_input),
            s.tr("Output", "输出"),
            try formatCompactContext(a, st.turn_output),
        }) });
    }
    if (cacheHitRate(st.turn_input, st.turn_cache_read, st.turn_cache_write, st.turn_cache_known)) |pct| {
        try rows.append(a, .{ .key = s.tr("Cache", "缓存"), .value = try std.fmt.allocPrint(a, "{s} {s} · {s} {s} · {d:.1}%", .{
            s.tr("Read", "读取"),
            try formatCompactContext(a, st.turn_cache_read),
            s.tr("Write", "写入"),
            try formatCompactContext(a, st.turn_cache_write),
            pct,
        }) });
    } else if (st.turn_total > 0) {
        try rows.append(a, .{ .key = s.tr("Cache", "缓存"), .value = s.tr("Not captured (legacy)", "未记录（旧版）") });
    }
    if (st.turn_duration_ms > 0 or st.running) try rows.append(a, .{ .key = s.tr("Duration", "时长"), .value = try duration(f, st.turn_duration_ms) });
    if (st.total_duration_ms > 0) try rows.append(a, .{ .key = s.tr("Total duration", "累计耗时"), .value = try duration(f, st.total_duration_ms) });
    if (st.turn_speed > 0) try rows.append(a, .{ .key = if (st.turn_average) s.tr("Turn average", "本轮平均速率") else s.tr("Speed", "速度"), .value = try std.fmt.allocPrint(a, "{d:.1} tok/s", .{st.turn_speed}) });
    if (st.context_tokens > 0 and !st.context_legacy) try rows.append(a, .{ .key = s.tr("Context", "当前上下文"), .value = try std.fmt.allocPrint(a, "{s} / {s} ({s})", .{
        try formatCompactContext(a, st.context_tokens), try formatCompactContext(a, st.context_window), try percent(a, st, true),
    }) });
    const model = b.composer.selection(f);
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
        try c.labelStyled(rect(r.x + r.w * 0.49, r.y, r.w * 0.51, 20), counts, .{ .px = 11, .color = p.text_subtle, .align_x = .right });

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
        try c.label(row, try std.fmt.allocPrint(a, "{s} {s}", .{ s.tr("Input", "输入"), try formatCompactContext(a, st.input_tokens) }), 11, p.text_muted, false);
        try c.labelStyled(row, try std.fmt.allocPrint(a, "{s} {s}", .{ s.tr("Output", "输出"), try formatCompactContext(a, st.output_tokens) }), .{ .px = 11, .align_x = .right, .color = p.text_muted });
        if (cacheHitRate(st.input_tokens, st.cache_read_tokens, st.cache_write_tokens, st.cache_known)) |pct| {
            row.y += 20;
            try c.box(rect(row.x, row.y + 6, 6, 6), 3, if (pct >= 50) p.success else p.warning);
            try c.label(rect(row.x + 10, row.y, row.w * 0.48, row.h), try std.fmt.allocPrint(a, "{s} {d:.1}%", .{ s.tr("Cache hit", "缓存命中"), pct }), 11, p.text_muted, false);
            try c.labelStyled(row, try std.fmt.allocPrint(a, "{s} {s} · {s} {s}", .{
                s.tr("Read", "读取"),
                try formatCompactContext(a, st.cache_read_tokens),
                s.tr("Write", "写入"),
                try formatCompactContext(a, st.cache_write_tokens),
            }), .{ .px = 11, .align_x = .right, .color = p.text_subtle });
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

test "Vulkan context and session popovers anchor to their pills and dismiss on Escape and outside click" {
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
