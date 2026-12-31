//! Token-optimal four-layer cross-agent context handoff engine.
//!
//! Synthesizes:
//! - Layer 0: Identity transition + Workspace-Wins ground-truth contract
//! - Layer 1: Zero-cost Work Ledger (modified files, command outcomes, latest plan, attachments)
//! - Layer 2: Dual-anchor + query-relevance-boosted conversation replay under dynamic token budget
//! - Layer 3: Omitted seq index + on-demand `thread_history_search` / `thread_history_read` MCP recall
//!
//! Supports full handoff (first switch / branch / eviction / auto-downgraded overflow),
//! delta handoff (switching back to a parked native session with watermark `after_seq`),
//! and native Codex `thread/inject_items` structured message array generation.
const std = @import("std");
const shared = @import("shared");
const Daemon = @import("../core/actor.zig").Daemon;
const catalog = @import("../providers/catalog.zig");
const judge = @import("../judge/judge.zig");
const executor = @import("executor.zig");
const LiveTurnSpec = executor.LiveTurnSpec;
const Allocator = std.mem.Allocator;

pub const parked_min_remaining_tokens: i64 = 24_000;
const default_context_window: i64 = 128_000;
const max_full_handoff_tokens: usize = 14_000;
const max_delta_handoff_tokens: usize = 6_000;
const min_full_handoff_tokens: usize = 2_048;
const min_delta_handoff_tokens: usize = 1_024;
const recent_window_messages: usize = 8; // ~4 user/assistant turns
const max_relevance_promoted: usize = 4;
const max_recent_msg_tokens: usize = 1_500;
const max_promoted_msg_tokens: usize = 1_200;
const max_tool_notes_recent: usize = 4;
const max_tool_note_bytes: usize = 360;
const max_tools_per_block: usize = 12;
const max_touched_files: usize = 25;
const max_commands_ledger: usize = 10;
const max_omitted_listed: usize = 15;
const max_attachment_refs: usize = 8;

pub const Mode = enum {
    none,
    full,
    delta,
};

pub const Plan = struct {
    mode: Mode = .none,
    after_seq: i64 = 0,
    downgraded_from_parked: bool = false,
    target_context_window: i64 = default_context_window,
    parked_context_tokens: i64 = 0,
};

pub const BuildOptions = struct {
    mode: Mode = .full,
    after_seq: i64 = 0,
    target_context_window: i64 = 0,
    parked_context_tokens: i64 = 0,
    has_history_mcp: bool = true,
    milestone_summary: []const u8 = "",
    branch: []const u8 = "",
    cancel: ?*const std.atomic.Value(bool) = null,
};

const HandoffEntry = struct {
    ID: []const u8 = "",
    RunID: []const u8 = "",
    Runtime: []const u8 = "",
    Seq: i64 = 0,
    Kind: []const u8 = "",
    Title: []const u8 = "",
    Text: []const u8 = "",
    OutputTail: []const u8 = "",
    OutputHead: []const u8 = "",
    Status: []const u8 = "",
    Attachments: ?[]const struct {
        Name: []const u8 = "",
        Path: []const u8 = "",
    } = null,
};

const ToolNote = struct {
    title: []const u8,
    excerpt: []u8,
};

const CommandLedgerEntry = struct {
    cmd: []u8,
    outcome: []const u8,
    failed: bool,
};

const TimelineItem = struct {
    seq: i64 = 0,
    role: []const u8,
    text: []const u8,
    tools: std.ArrayList([]const u8) = .empty,
    tool_notes: std.ArrayList(ToolNote) = .empty,
    note: []const u8 = "",
    is_user: bool = false,
    is_steer: bool = false,
    is_decision: bool = false,
};

pub const SelectedMsg = struct {
    seq: i64,
    role: []const u8,
    is_user: bool,
    body: []u8,
    was_truncated: bool = false,
    is_summary: bool = false,
};

const OmittedRef = struct {
    seq: i64,
    role: []const u8,
    hint: []u8,
};

pub const HandoffBundle = struct {
    mode: Mode,
    source_name: []u8,
    target_name: []u8,
    cross_agent: bool,
    downgraded_from_parked: bool = false,
    header_block: []u8,
    ledger_block: []u8,
    messages: []SelectedMsg,
    omitted_block: []u8,
    total_omitted: usize,
    jev_pruned: bool = false,
    jev_kept: usize = 0,
    jev_dropped: usize = 0,

    pub fn deinit(self: *HandoffBundle, a: Allocator) void {
        a.free(self.source_name);
        a.free(self.target_name);
        a.free(self.header_block);
        a.free(self.ledger_block);
        for (self.messages) |m| a.free(m.body);
        a.free(self.messages);
        a.free(self.omitted_block);
    }
};

/// Estimate tokens with separate CJK / ASCII weights (no external tokenizer).
/// ASCII ≈ 0.35 tok/byte; non-ASCII UTF-8 codepoint ≈ 1.0 tok.
pub fn estimateTokens(text: []const u8) usize {
    var hundredths: usize = 0;
    for (text) |b| {
        if (b < 0x80) {
            hundredths += 35;
        } else if (b >= 0xC0) {
            hundredths += 100;
        }
    }
    return (hundredths + 99) / 100;
}

/// Auto-downgrade a parked native session to fresh + full when its usable window
/// (70% of target context window minus parked occupancy) leaves less than 24k tokens.
pub fn shouldDowngradeParkedToFresh(target_window: i64, parked_tokens: i64) bool {
    if (target_window <= 0 or parked_tokens <= 0) return false;
    const usable = @divFloor(target_window * 70, 100);
    return (usable - parked_tokens) < parked_min_remaining_tokens;
}

/// True when the user prompt is a pure control slash command (`/compact`, `/clear`, `/reset`)
/// that must NOT consume or receive a prepended handoff block.
pub fn isPureControlSlashCommand(prompt: []const u8) bool {
    const trimmed = std.mem.trim(u8, prompt, " \t\r\n");
    if (trimmed.len < 2 or trimmed[0] != '/') return false;
    const rest = trimmed[1..];
    for ([_][]const u8{ "compact", "clear", "reset" }) |cmd| {
        if (rest.len >= cmd.len and std.ascii.eqlIgnoreCase(rest[0..cmd.len], cmd)) {
            if (rest.len == cmd.len or std.ascii.isWhitespace(rest[cmd.len])) return true;
        }
    }
    return false;
}

/// Pi and OpenCode/ACP interpret leading `/cmd` commands; preserve the prefix by
/// appending handoff context after the command instead of prepending before `/`.
pub fn shouldAppendAfterSlash(runtime: []const u8, prompt: []const u8) bool {
    const trimmed = std.mem.trim(u8, prompt, " \t\r\n");
    if (trimmed.len < 2 or trimmed[0] != '/') return false;
    if (isPureControlSlashCommand(trimmed)) return false;
    // Ignore file paths like `/usr/bin/foo` (contains a second `/` in the first word).
    var end: usize = 1;
    while (end < trimmed.len and !std.ascii.isWhitespace(trimmed[end])) : (end += 1) {
        if (trimmed[end] == '/') return false;
    }
    return std.ascii.eqlIgnoreCase(runtime, "pi") or std.ascii.eqlIgnoreCase(runtime, "opencode");
}

/// Escape quoted `/cmd` tokens inside historical text with a UTF-8 word joiner (`/\u2060`)
/// when targeting AGY so quoted slash commands in history cannot accidentally execute.
pub fn escapeSlashCommandsForAgyAlloc(a: Allocator, text: []const u8) ![]u8 {
    if (std.mem.indexOfScalar(u8, text, '/') == null) return a.dupe(u8, text);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.ensureTotalCapacity(a, text.len + 16);
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        try out.append(a, text[i]);
        if (text[i] == '/') {
            const at_boundary = (i == 0) or std.ascii.isWhitespace(text[i - 1]);
            if (at_boundary and i + 1 < text.len and (std.ascii.isAlphabetic(text[i + 1]) or text[i + 1] == '_')) {
                // Only escape single-segment slash commands (no second `/` before whitespace).
                var j = i + 1;
                var is_path = false;
                while (j < text.len and !std.ascii.isWhitespace(text[j])) : (j += 1) {
                    if (text[j] == '/') {
                        is_path = true;
                        break;
                    }
                }
                if (!is_path) {
                    try out.appendSlice(a, "\xe2\x81\xa0"); // U+2060 WORD JOINER
                }
            }
        }
    }
    return out.toOwnedSlice(a);
}

fn canonicalRuntimeName(rt: []const u8) []const u8 {
    if (std.ascii.eqlIgnoreCase(rt, "claude") or std.ascii.eqlIgnoreCase(rt, "claude-code")) return "Claude Code";
    if (std.ascii.eqlIgnoreCase(rt, "codex")) return "Codex";
    if (std.ascii.eqlIgnoreCase(rt, "agy") or std.ascii.eqlIgnoreCase(rt, "antigravity")) return "AGY";
    if (std.ascii.eqlIgnoreCase(rt, "opencode")) return "OpenCode";
    if (std.ascii.eqlIgnoreCase(rt, "pi")) return "Pi";
    if (std.ascii.eqlIgnoreCase(rt, "dim") or std.ascii.eqlIgnoreCase(rt, "dimagent")) return "DimAgent";
    return if (rt.len > 0) rt else "Agent";
}

const jsonGetStr = @import("shared").fields.string;

fn jsonGetInt(obj: std.json.ObjectMap, key: []const u8) i64 {
    const v = obj.get(key) orelse return 0;
    return switch (v) {
        .integer => |i| i,
        .float => |f| if (f > 0 and f < 1e12) @intFromFloat(f) else 0,
        else => 0,
    };
}

fn mapGetIntCaseInsensitive(obj: std.json.ObjectMap, map_field: []const u8, key: []const u8) i64 {
    const mv = obj.get(map_field) orelse return 0;
    if (mv != .object) return 0;
    var it = mv.object.iterator();
    while (it.next()) |kv| {
        if (std.ascii.eqlIgnoreCase(kv.key_ptr.*, key)) {
            return switch (kv.value_ptr.*) {
                .integer => |i| i,
                .float => |f| if (f > 0 and f < 1e12) @intFromFloat(f) else 0,
                else => 0,
            };
        }
    }
    return 0;
}

/// Resolve the target model's context window from daemon `probe_json`, model catalog heuristics,
/// or thread's last reported context window (when same runtime). Falls back to 128,000.
pub fn resolveTargetContextWindow(
    a: Allocator,
    probe_json: []const u8,
    runtime: []const u8,
    model: []const u8,
    thread_ctx_window: i64,
    thread_runtime: []const u8,
) i64 {
    if (model.len > 0 and probe_json.len > 2) {
        if (std.json.parseFromSlice(std.json.Value, a, probe_json, .{})) |parsed| {
            defer parsed.deinit();
            const list: ?[]const std.json.Value = if (parsed.value == .array)
                parsed.value.array.items
            else if (parsed.value == .object) blk: {
                if (parsed.value.object.get("Runtimes")) |rv| if (rv == .array) break :blk rv.array.items;
                break :blk null;
            } else null;
            if (list) |rts| {
                for (rts) |rv| {
                    if (rv != .object) continue;
                    const rid = jsonGetStr(rv.object, "ID");
                    if (rid.len > 0 and runtime.len > 0 and !std.ascii.eqlIgnoreCase(rid, runtime)) continue;
                    const models_v = rv.object.get("Models") orelse continue;
                    if (models_v != .array) continue;
                    for (models_v.array.items) |mv| {
                        if (mv != .object) continue;
                        const mid = jsonGetStr(mv.object, "id");
                        if (mid.len > 0 and std.ascii.eqlIgnoreCase(mid, model)) {
                            const cw = jsonGetInt(mv.object, "context_window");
                            if (cw > 0) return cw;
                        }
                    }
                }
            }
        } else |_| {}
    }
    if (model.len > 0) {
        var low_buf: [256]u8 = undefined;
        const n = @min(model.len, low_buf.len);
        const low = low_buf[0..n];
        std.ascii.lowerString(low, model[0..n]);
        const inferred = catalog.inferContextWindow(low);
        if (inferred > 0) return inferred;
    }
    if (thread_ctx_window > 0 and (thread_runtime.len == 0 or std.ascii.eqlIgnoreCase(thread_runtime, runtime))) {
        return thread_ctx_window;
    }
    return default_context_window;
}

/// Compute dynamic token budget for full or delta handoff.
pub fn computeTokenBudget(
    mode: Mode,
    target_window: i64,
    parked_tokens: i64,
    prompt_tokens: usize,
    attachment_count: usize,
    override_kb: i64,
) usize {
    const win: usize = @intCast(@max(@as(i64, 32_000), if (target_window > 0) target_window else default_context_window));
    const att_tokens: usize = attachment_count * 4_096;
    const input_reserve: usize = prompt_tokens + att_tokens;

    if (override_kb > 0) {
        const clamped_kb: usize = @intCast(std.math.clamp(override_kb, 16, 512));
        // 1 KB UTF-8 ≈ 300 tokens conservative average; still bound to 35% of window.
        const from_kb = clamped_kb * 300;
        const win_cap = (win * 35) / 100;
        const chosen = @min(from_kb, win_cap);
        return if (mode == .delta) @min(chosen, max_delta_handoff_tokens * 2) else chosen;
    }

    if (mode == .delta) {
        const usable = (win * 70) / 100;
        const parked: usize = if (parked_tokens > 0) @intCast(parked_tokens) else 0;
        const rem = if (usable > parked) usable - parked else 0;
        const after_input = if (rem > input_reserve) rem - input_reserve else 0;
        const cap = @min((rem * 40) / 100, max_delta_handoff_tokens);
        return @max(@min(cap, after_input), @min(min_delta_handoff_tokens, after_input));
    }

    const pct20 = (win * 20) / 100;
    const safe_room = (win * 65) / 100;
    const after_input = if (safe_room > input_reserve) safe_room - input_reserve else 0;
    const cap = @min(pct20, max_full_handoff_tokens);
    return @max(@min(cap, after_input), @min(min_full_handoff_tokens, after_input));
}

fn readOverrideBudgetKb(a: Allocator, settings_json: []const u8) i64 {
    const parsed = std.json.parseFromSlice(std.json.Value, a, std.mem.trim(u8, settings_json, " \t\r\n"), .{}) catch return 0;
    defer parsed.deinit();
    if (parsed.value != .object) return 0;
    const root = if (parsed.value.object.get("settings")) |s| (if (s == .object) s.object else parsed.value.object) else parsed.value.object;
    const st = if (root.get("storage")) |v| (if (v == .object) v.object else return 0) else return 0;
    if (st.get("handoff_budget_kb")) |v| {
        return switch (v) {
            .integer => |i| i,
            .float => |f| if (f > 0 and f < 1e6) @intFromFloat(f) else 0,
            else => 0,
        };
    }
    return 0;
}

/// Decide the optimal handoff strategy for `spec`:
/// - Pure control slash command -> `.none`
/// - Fresh session (`provider_id` empty) -> `.full`
/// - Saved native session (`provider_id` non-empty):
///   - No unseen entries from other runtimes after `RuntimeSessionSeqs[rt]` -> `.none`
///   - Unseen entries exist AND parked session has >= 24k tokens headroom -> `.delta` (`after_seq`)
///   - Unseen entries exist AND parked session is overfull (< 24k headroom) -> `.full` with `downgraded_from_parked = true`
pub fn resolvePlan(a: Allocator, daemon: *Daemon, spec: *const LiveTurnSpec) Plan {
    const user_part = if (spec.user_offset <= spec.prompt.len) spec.prompt[spec.user_offset..] else spec.prompt;
    if (isPureControlSlashCommand(user_part)) return .{ .mode = .none };

    const rt = if (spec.runtime.len > 0) spec.runtime else "codex";
    var saved_seq: i64 = 0;
    var saved_tokens: i64 = 0;
    var pending_from_owned: []u8 = &.{};
    defer if (pending_from_owned.len > 0) a.free(pending_from_owned);
    var thread_ctx_win: i64 = 0;
    var thread_rt_owned: []u8 = &.{};
    defer if (thread_rt_owned.len > 0) a.free(thread_rt_owned);
    var probe_copy: []u8 = &.{};
    defer if (probe_copy.len > 0) a.free(probe_copy);
    var delta_json: ?[]u8 = null;
    defer if (delta_json) |dj| a.free(dj);

    {
        const io = std.Io.Threaded.global_single_threaded.io();
        daemon.actor_mu.lockUncancelable(io);
        defer daemon.actor_mu.unlock(io);
        if (daemon.probe_json.len > 0) probe_copy = a.dupe(u8, daemon.probe_json) catch &.{};
        if (daemon.store.getThreadJsonAlloc(spec.thread_id) catch null) |raw| {
            defer daemon.store.allocator.free(raw);
            if (std.json.parseFromSlice(std.json.Value, a, raw, .{})) |parsed| {
                defer parsed.deinit();
                if (parsed.value == .object) {
                    const obj = parsed.value.object;
                    saved_seq = mapGetIntCaseInsensitive(obj, "RuntimeSessionSeqs", rt);
                    saved_tokens = mapGetIntCaseInsensitive(obj, "RuntimeSessionTokens", rt);
                    thread_ctx_win = jsonGetInt(obj, "ContextWindow");
                    const trt = jsonGetStr(obj, "Runtime");
                    if (trt.len > 0) thread_rt_owned = a.dupe(u8, trt) catch &.{};
                    const pfrom = jsonGetStr(obj, "PendingHandoffFrom");
                    if (pfrom.len > 0) pending_from_owned = a.dupe(u8, pfrom) catch &.{};
                }
            } else |_| {}
        }
        if (spec.provider_id.len > 0) {
            if (saved_seq > 0) {
                if (daemon.store.queryThreadTimelinePageAlloc(spec.thread_id, saved_seq, 0, 128)) |page| {
                    delta_json = page.entries_json;
                } else |_| {}
            } else if (pending_from_owned.len > 0 and !std.ascii.eqlIgnoreCase(pending_from_owned, rt)) {
                // Legacy thread switched back without a recorded RuntimeSessionSeqs entry:
                // inspect recent timeline to infer the last seq executed by `rt`.
                if (daemon.store.queryThreadTimelinePageAlloc(spec.thread_id, 0, 0, 200)) |page| {
                    delta_json = page.entries_json;
                } else |_| {}
            }
        }
    }

    const target_window = resolveTargetContextWindow(a, probe_copy, rt, spec.model, thread_ctx_win, thread_rt_owned);

    if (spec.provider_id.len == 0) {
        return .{
            .mode = .full,
            .target_context_window = target_window,
        };
    }

    // Saved native session: check whether another runtime produced entries since `saved_seq`.
    const dj = delta_json orelse return .{ .mode = .none, .target_context_window = target_window, .parked_context_tokens = saved_tokens };
    if (dj.len <= 2) return .{ .mode = .none, .target_context_window = target_window, .parked_context_tokens = saved_tokens };

    const parsed_entries = std.json.parseFromSlice([]const HandoffEntry, a, dj, .{ .ignore_unknown_fields = true }) catch {
        return .{ .mode = .none, .target_context_window = target_window, .parked_context_tokens = saved_tokens };
    };
    defer parsed_entries.deinit();

    var effective_after_seq: i64 = saved_seq;
    if (effective_after_seq <= 0) {
        // Infer last seq executed by `rt` on legacy threads.
        for (parsed_entries.value) |e| {
            if (spec.run_id.len > 0 and std.mem.eql(u8, e.RunID, spec.run_id)) continue;
            if (e.Runtime.len > 0 and std.ascii.eqlIgnoreCase(e.Runtime, rt) and e.Seq > effective_after_seq) {
                effective_after_seq = e.Seq;
            }
        }
    }

    var has_unseen_other_work = false;
    for (parsed_entries.value) |e| {
        if (spec.run_id.len > 0 and std.mem.eql(u8, e.RunID, spec.run_id)) continue;
        if (effective_after_seq > 0 and e.Seq <= effective_after_seq) continue;
        if (std.mem.eql(u8, e.Kind, "thinking") or std.mem.eql(u8, e.Kind, "reasoning")) continue;
        if (std.mem.eql(u8, e.Kind, "input") or std.mem.eql(u8, e.Kind, "user") or
            std.mem.eql(u8, e.Kind, "assistant") or std.mem.eql(u8, e.Kind, "tool") or
            std.mem.eql(u8, e.Kind, "changes") or std.mem.eql(u8, e.Kind, "steer") or
            std.mem.eql(u8, e.Kind, "plan") or std.mem.eql(u8, e.Kind, "task"))
        {
            const from_other_rt = e.Runtime.len > 0 and !std.ascii.eqlIgnoreCase(e.Runtime, rt);
            const has_pending_flag = pending_from_owned.len > 0 and !std.ascii.eqlIgnoreCase(pending_from_owned, rt);
            if (from_other_rt or has_pending_flag) {
                has_unseen_other_work = true;
                break;
            }
        }
    }

    if (!has_unseen_other_work) {
        return .{
            .mode = .none,
            .target_context_window = target_window,
            .parked_context_tokens = saved_tokens,
        };
    }

    if (shouldDowngradeParkedToFresh(target_window, saved_tokens) or effective_after_seq <= 0) {
        return .{
            .mode = .full,
            .downgraded_from_parked = true,
            .target_context_window = target_window,
            .parked_context_tokens = saved_tokens,
        };
    }

    return .{
        .mode = .delta,
        .after_seq = effective_after_seq,
        .target_context_window = target_window,
        .parked_context_tokens = saved_tokens,
    };
}

fn truncateUtf8(s: []const u8, max_bytes: usize) []const u8 {
    if (s.len <= max_bytes) return s;
    var end = max_bytes;
    while (end > 0 and (s[end] & 0xC0) == 0x80) : (end -= 1) {}
    return std.mem.trimEnd(u8, s[0..end], " \t\r\n");
}

fn tailUtf8(s: []const u8, max_bytes: usize) []const u8 {
    if (s.len <= max_bytes) return s;
    var start = s.len - max_bytes;
    while (start < s.len and (s[start] & 0xC0) == 0x80) : (start += 1) {}
    return std.mem.trimStart(u8, s[start..], " \t\r\n");
}

/// Excerpt long text keeping 45% head + 55% tail (preserving conclusions & trailing errors).
fn excerptHeadTailAlloc(a: Allocator, text: []const u8, max_tokens: usize) !struct { text: []u8, truncated: bool } {
    if (estimateTokens(text) <= max_tokens) {
        return .{ .text = try a.dupe(u8, text), .truncated = false };
    }
    const marker = "\n…(middle omitted)…\n";
    // Approximate max bytes corresponding to max_tokens based on actual token density of `text`.
    const cur_tok = @max(@as(usize, 1), estimateTokens(text));
    const target_bytes = @max(marker.len + 64, (text.len * max_tokens) / cur_tok);
    if (target_bytes >= text.len) {
        return .{ .text = try a.dupe(u8, text), .truncated = false };
    }
    const body_bytes = target_bytes - marker.len;
    const head_bytes = (body_bytes * 45) / 100;
    const tail_bytes = body_bytes - head_bytes;
    const head = truncateUtf8(text, head_bytes);
    const tail = tailUtf8(text, tail_bytes);
    const joined = try std.fmt.allocPrint(a, "{s}{s}{s}", .{ head, marker, tail });
    return .{ .text = joined, .truncated = true };
}

fn compactSingleLineAlloc(a: Allocator, raw: []const u8, max_bytes: usize) ![]u8 {
    var lb: std.ArrayList(u8) = .empty;
    errdefer lb.deinit(a);
    var prev_space = true;
    var written: usize = 0;
    for (raw) |ch| {
        if (written >= max_bytes) break;
        if (ch == '\n' or ch == '\r' or ch == '\t' or ch == ' ') {
            if (!prev_space) {
                try lb.append(a, ' ');
                written += 1;
                prev_space = true;
            }
        } else {
            try lb.append(a, ch);
            written += 1;
            prev_space = false;
        }
    }
    while (lb.items.len > 0 and (lb.items[lb.items.len - 1] & 0xC0) == 0x80) lb.items.len -= 1;
    if (lb.items.len > 0 and (lb.items[lb.items.len - 1] & 0xC0) == 0xC0) lb.items.len -= 1;
    while (lb.items.len > 0 and lb.items[lb.items.len - 1] == ' ') lb.items.len -= 1;
    return lb.toOwnedSlice(a);
}

fn isAgyWarningText(raw: []const u8) bool {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    const warn_utf8 = "\xe2\x9a\xa0";
    if (!std.mem.startsWith(u8, trimmed, warn_utf8)) return false;
    var rest = trimmed[warn_utf8.len..];
    if (std.mem.startsWith(u8, rest, "\xef\xb8\x8f")) rest = rest[3..];
    rest = std.mem.trim(u8, rest, " \t\r\n");
    if (rest.len == 0 or rest.len > 360) return false;
    for ([_][]const u8{
        "quota", "rate limit", "capacity", "overloaded", "exhausted", "limit reached", "temporarily unavailable",
    }) |kw| {
        if (std.ascii.findIgnoreCase(rest, kw) != null) return true;
    }
    return false;
}

fn isCommandToolTitle(title: []const u8) bool {
    const t = std.mem.trim(u8, title, " \t\r\n");
    if (t.len == 0) return false;
    for ([_][]const u8{ "bash", "shell", "powershell", "pwsh", "run_command", "exec", "cmd", "terminal", "sh ", "$ " }) |kw| {
        if (t.len >= kw.len and std.ascii.eqlIgnoreCase(t[0..kw.len], kw)) return true;
    }
    if (std.ascii.findIgnoreCase(t, "run_command") != null or std.ascii.findIgnoreCase(t, "exec_command") != null) return true;
    return false;
}

fn isFailedStatus(status: []const u8, detail: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(status, "failed") or std.ascii.eqlIgnoreCase(status, "error")) return true;
    if (std.ascii.findIgnoreCase(detail, "exit code: 1") != null or std.ascii.findIgnoreCase(detail, "exited with code 1") != null or
        std.ascii.findIgnoreCase(detail, "FAIL ") != null or std.ascii.findIgnoreCase(detail, "error:") != null)
    {
        return true;
    }
    return false;
}

fn isStopWord(w: []const u8) bool {
    const stops = [_][]const u8{
        "the",    "and",   "for",  "with",  "this",   "that",  "from",  "have",  "been", "were",
        "will",   "what",  "when", "where", "which",  "about", "into",  "your",  "just", "make",
        "please", "check", "look", "also",  "then",   "than",  "here",  "there", "now",  "continue",
        "next",   "help",  "need", "want",  "should", "could", "would",
    };
    for (stops) |s| if (std.ascii.eqlIgnoreCase(w, s)) return true;
    return false;
}

const QueryTerm = struct {
    text: []const u8,
    weight: u32,
};

/// Extract ASCII identifiers/filenames and CJK bigrams from the user's new prompt for zero-cost relevance scoring.
fn extractQueryTermsAlloc(a: Allocator, prompt: []const u8) ![]QueryTerm {
    var terms: std.ArrayList(QueryTerm) = .empty;
    errdefer terms.deinit(a);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(a);

    // 1. ASCII identifier / path tokens (>= 3 chars)
    var i: usize = 0;
    while (i < prompt.len) {
        if (prompt[i] < 0x80 and (std.ascii.isAlphanumeric(prompt[i]) or prompt[i] == '_' or prompt[i] == '.' or prompt[i] == '-' or prompt[i] == '/')) {
            const start = i;
            var has_special = false;
            while (i < prompt.len and prompt[i] < 0x80 and (std.ascii.isAlphanumeric(prompt[i]) or prompt[i] == '_' or prompt[i] == '.' or prompt[i] == '-' or prompt[i] == '/')) : (i += 1) {
                if (prompt[i] == '.' or prompt[i] == '_' or prompt[i] == '/') has_special = true;
            }
            const tok = std.mem.trim(u8, prompt[start..i], ".-/");
            if (tok.len >= 3 and !isStopWord(tok) and !seen.contains(tok) and terms.items.len < 24) {
                try seen.put(a, tok, {});
                try terms.append(a, .{ .text = tok, .weight = if (has_special) 3 else 1 });
            }
        } else {
            i += 1;
        }
    }

    // 2. Non-ASCII (CJK) 2-codepoint overlapping bigrams (up to 16 terms)
    var cjk_count: usize = 0;
    var pos: usize = 0;
    while (pos < prompt.len and cjk_count < 16) {
        const len1 = std.unicode.utf8ByteSequenceLength(prompt[pos]) catch 1;
        if (len1 >= 3 and pos + len1 < prompt.len) {
            const next_pos = pos + len1;
            const len2 = std.unicode.utf8ByteSequenceLength(prompt[next_pos]) catch 1;
            if (len2 >= 3 and next_pos + len2 <= prompt.len) {
                const bg = prompt[pos .. next_pos + len2];
                if (!seen.contains(bg)) {
                    try seen.put(a, bg, {});
                    try terms.append(a, .{ .text = bg, .weight = 2 });
                    cjk_count += 1;
                }
            }
        }
        pos += @max(@as(usize, 1), len1);
    }

    return terms.toOwnedSlice(a);
}

fn scoreItemRelevance(item: *const TimelineItem, terms: []const QueryTerm) u32 {
    if (terms.len == 0) return 0;
    var score: u32 = 0;
    for (terms) |t| {
        var matched = false;
        if (t.text[0] < 0x80) {
            if (std.ascii.findIgnoreCase(item.text, t.text) != null) matched = true;
            if (!matched) {
                for (item.tools.items) |tl| {
                    if (std.ascii.findIgnoreCase(tl, t.text) != null) {
                        matched = true;
                        break;
                    }
                }
            }
        } else {
            if (std.mem.indexOf(u8, item.text, t.text) != null) matched = true;
        }
        if (matched) score += t.weight;
    }
    return score;
}

fn formatItemBodyAlloc(
    a: Allocator,
    item: *const TimelineItem,
    max_tokens: usize,
    include_tool_details: bool,
    escape_agy: bool,
) !struct { body: []u8, truncated: bool } {
    var cb: std.ArrayList(u8) = .empty;
    errdefer cb.deinit(a);

    const ex = try excerptHeadTailAlloc(a, item.text, max_tokens);
    defer a.free(ex.text);
    const final_text = if (escape_agy) try escapeSlashCommandsForAgyAlloc(a, ex.text) else try a.dupe(u8, ex.text);
    defer a.free(final_text);

    try cb.appendSlice(a, final_text);
    if (item.tools.items.len > 0) {
        try cb.appendSlice(a, "\n[Tools: ");
        const shown = @min(item.tools.items.len, max_tools_per_block);
        for (item.tools.items[0..shown], 0..) |tn, ti| {
            if (ti > 0) try cb.appendSlice(a, "; ");
            try cb.appendSlice(a, tn);
        }
        if (item.tools.items.len > shown) {
            try cb.print(a, "; +{d} more", .{item.tools.items.len - shown});
        }
        try cb.append(a, ']');
    }
    if (include_tool_details and item.tool_notes.items.len > 0) {
        try cb.appendSlice(a, "\n[Tool details:");
        const shown_notes = @min(item.tool_notes.items.len, max_tool_notes_recent);
        for (item.tool_notes.items[0..shown_notes]) |tn| {
            const note_txt = if (escape_agy) try escapeSlashCommandsForAgyAlloc(a, tn.excerpt) else try a.dupe(u8, tn.excerpt);
            defer a.free(note_txt);
            try cb.appendSlice(a, "\n  - ");
            try cb.appendSlice(a, tn.title);
            try cb.appendSlice(a, ": ");
            try cb.appendSlice(a, note_txt);
        }
        try cb.appendSlice(a, "\n]");
    }
    if (item.note.len > 0) {
        try cb.appendSlice(a, "\n[Turn status: ");
        try cb.appendSlice(a, item.note);
        try cb.append(a, ']');
    }
    return .{ .body = try cb.toOwnedSlice(a), .truncated = ex.truncated };
}

fn formatSummaryLineAlloc(a: Allocator, item: *const TimelineItem, escape_agy: bool) ![]u8 {
    var lb: std.ArrayList(u8) = .empty;
    errdefer lb.deinit(a);
    const limit: usize = if (item.is_user) 200 else 260;
    const compact = try compactSingleLineAlloc(a, item.text, limit);
    defer a.free(compact);
    const safe = if (escape_agy) try escapeSlashCommandsForAgyAlloc(a, compact) else try a.dupe(u8, compact);
    defer a.free(safe);
    try lb.appendSlice(a, safe);
    if (item.tools.items.len > 0) {
        try lb.print(a, " [{d} tool actions]", .{item.tools.items.len});
    }
    if (item.note.len > 0) {
        try lb.print(a, " [{s}]", .{item.note});
    }
    return lb.toOwnedSlice(a);
}

const max_jev_candidates: usize = 24;
const jev_keep_threshold: f64 = 0.65;
const jev_drop_threshold: f64 = 0.35;
const jev_handoff_timeout_ms: u32 = 4_000;

/// Opt-in System One (Jev) context-pruning evaluator.
/// Runs ONE parallel `/v1/systemone` request with a `noul` question per non-P0
/// candidate historical turn, returning calibrated relevance probabilities `[0..1]`.
/// Returns `null` immediately (0 overhead) unless BOTH an enabled Jev provider is
/// configured AND `settings.jev.handoff_prune_enabled == true`.
fn evaluateJevPruneScoresAlloc(
    a: Allocator,
    settings_json: []const u8,
    user_prompt: []const u8,
    source_name: []const u8,
    target_name: []const u8,
    mode: Mode,
    items: []const TimelineItem,
    locked_p0: []const bool,
    cancel: ?*const std.atomic.Value(bool),
) !?[]?f64 {
    if (settings_json.len < 2 or items.len <= 4) return null;
    if (cancel) |flag| if (flag.load(.acquire)) return null;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    const cfg = judge.resolveConfig(ar, settings_json);
    if (!cfg.canUseForHandoff()) return null;
    const prov = cfg.provider.?;

    // Collect non-P0 candidate indices (up to max_jev_candidates, preferring newest + lexically matched).
    const terms = extractQueryTermsAlloc(ar, user_prompt) catch &.{};
    const Cand = struct { idx: usize, priority: u32 };
    var cands: std.ArrayList(Cand) = .empty;
    for (items, 0..) |*it, idx| {
        if (locked_p0[idx]) continue;
        const lex = scoreItemRelevance(it, terms);
        const recency: u32 = if (idx + recent_window_messages >= items.len) 4 else 0;
        try cands.append(ar, .{ .idx = idx, .priority = lex * 2 + recency });
    }
    if (cands.items.len < 2) return null;
    if (cands.items.len > max_jev_candidates) {
        std.mem.sort(Cand, cands.items, {}, struct {
            fn less(_: void, lhs: Cand, rhs: Cand) bool {
                if (lhs.priority != rhs.priority) return lhs.priority > rhs.priority;
                return lhs.idx > rhs.idx;
            }
        }.less);
        cands.items.len = max_jev_candidates;
        std.mem.sort(Cand, cands.items, {}, struct {
            fn less(_: void, lhs: Cand, rhs: Cand) bool {
                return lhs.idx < rhs.idx;
            }
        }.less);
    }

    var rb: shared.json_raw.RawBuilder = .{};
    var f = true;
    try rb.beginObject(ar);
    try rb.fieldString(ar, &f, "model", prov.model);
    try rb.fieldKey(ar, &f, "state");
    try rb.beginObject(ar);
    var sf = true;
    try rb.fieldString(ar, &sf, "source_agent", source_name);
    try rb.fieldString(ar, &sf, "target_agent", target_name);
    try rb.fieldString(ar, &sf, "handoff_mode", @tagName(mode));
    try rb.fieldString(ar, &sf, "new_user_prompt", truncateUtf8(std.mem.trim(u8, user_prompt, " \t\r\n"), 1400));
    try rb.fieldKey(ar, &sf, "candidate_turns");
    try rb.beginArray(ar);
    for (cands.items, 0..) |cand, ci| {
        if (ci > 0) try rb.appendByte(ar, ',');
        const it = &items[cand.idx];
        const excerpt = try compactSingleLineAlloc(ar, it.text, 260);
        const tid = try std.fmt.allocPrint(ar, "t{d}", .{cand.idx});
        var cf = true;
        try rb.beginObject(ar);
        try rb.fieldString(ar, &cf, "id", tid);
        try rb.fieldInt(ar, &cf, "seq", it.seq);
        try rb.fieldString(ar, &cf, "role", it.role);
        try rb.fieldString(ar, &cf, "excerpt", excerpt);
        try rb.endObject(ar);
    }
    try rb.endArray(ar);
    try rb.endObject(ar);

    try rb.fieldKey(ar, &f, "questions");
    try rb.beginObject(ar);
    var qf = true;
    for (cands.items) |cand| {
        const it = &items[cand.idx];
        const qkey = try std.fmt.allocPrint(ar, "keep_{d}", .{cand.idx});
        const instr = try std.fmt.allocPrint(
            ar,
            "Is historical turn t{d} (seq={d}, {s}) relevant or necessary context for the target agent to handle new_user_prompt accurately (e.g. constraints, bugs, decisions, architecture, or active subtasks), rather than unrelated or superseded chatter?",
            .{ cand.idx, it.seq, it.role },
        );
        try rb.fieldKey(ar, &qf, qkey);
        try rb.beginObject(ar);
        var qof = true;
        try rb.fieldString(ar, &qof, "type", "noul");
        try rb.fieldString(ar, &qof, "instructions", instr);
        try rb.endObject(ar);
    }
    try rb.endObject(ar);
    try rb.endObject(ar);

    const resp = judge.decideWithCancel(ar, prov, rb.buf.items, jev_handoff_timeout_ms, cancel) catch return null;
    if (resp.answers.count() == 0) return null;

    const scores = try a.alloc(?f64, items.len);
    @memset(scores, null);
    var any_scored = false;
    for (cands.items) |cand| {
        const qkey = try std.fmt.allocPrint(ar, "keep_{d}", .{cand.idx});
        if (resp.answers.get(qkey)) |ans| {
            if (ans.noul) |prob| {
                scores[cand.idx] = std.math.clamp(prob, 0.0, 1.0);
                any_scored = true;
            }
        }
    }
    if (!any_scored) {
        a.free(scores);
        return null;
    }
    return scores;
}

/// Build the structured four-layer `HandoffBundle` from Kephal's persisted SQLite timeline
/// (including warm chunks and `.karc` cold archives). Returns `null` when there are no prior
/// entries in scope (e.g. fresh Turn 1 or empty delta).
pub fn buildHandoffBundleAlloc(
    a: Allocator,
    daemon: *Daemon,
    spec: *const LiveTurnSpec,
    latest_user_prompt: []const u8,
    opts: BuildOptions,
) !?HandoffBundle {
    if (opts.mode == .none) return null;
    const is_delta = opts.mode == .delta and opts.after_seq > 0;

    var thread_branch_owned: []u8 = &.{};
    defer if (thread_branch_owned.len > 0) a.free(thread_branch_owned);
    var thread_summary_owned: []u8 = &.{};
    defer if (thread_summary_owned.len > 0) a.free(thread_summary_owned);
    var thread_ctx_win: i64 = 0;
    var thread_rt_owned: []u8 = &.{};
    defer if (thread_rt_owned.len > 0) a.free(thread_rt_owned);
    var probe_copy: []u8 = &.{};
    defer if (probe_copy.len > 0) a.free(probe_copy);

    const timeline_json: []u8 = blk: {
        const io = std.Io.Threaded.global_single_threaded.io();
        daemon.actor_mu.lockUncancelable(io);
        defer daemon.actor_mu.unlock(io);
        if (daemon.probe_json.len > 0) probe_copy = a.dupe(u8, daemon.probe_json) catch &.{};
        if (daemon.store.getThreadJsonAlloc(spec.thread_id) catch null) |raw| {
            defer daemon.store.allocator.free(raw);
            if (std.json.parseFromSlice(std.json.Value, a, raw, .{})) |tp| {
                defer tp.deinit();
                if (tp.value == .object) {
                    const obj = tp.value.object;
                    thread_ctx_win = jsonGetInt(obj, "ContextWindow");
                    const trt = jsonGetStr(obj, "Runtime");
                    if (trt.len > 0) thread_rt_owned = a.dupe(u8, trt) catch &.{};
                    if (opts.branch.len == 0) {
                        const br = jsonGetStr(obj, "Branch");
                        if (br.len > 0) thread_branch_owned = a.dupe(u8, br) catch &.{};
                    }
                    if (opts.milestone_summary.len == 0) {
                        const hs = jsonGetStr(obj, "HandoffSummary");
                        if (hs.len > 0) thread_summary_owned = a.dupe(u8, hs) catch &.{};
                    }
                }
            } else |_| {}
        }
        const query_after = if (is_delta) opts.after_seq else 0;
        const page = daemon.store.queryThreadTimelinePageAlloc(spec.thread_id, query_after, 0, 500) catch return null;
        break :blk page.entries_json;
    };
    defer a.free(timeline_json);
    if (timeline_json.len <= 2) return null;

    const settings_snap = daemon.snapshotSettingsJsonAlloc() catch null;
    defer if (settings_snap) |s| daemon.allocator.free(s);
    const override_kb = if (settings_snap) |s| readOverrideBudgetKb(a, s) else 0;

    const target_window = if (opts.target_context_window > 0)
        opts.target_context_window
    else
        resolveTargetContextWindow(a, probe_copy, spec.runtime, spec.model, thread_ctx_win, thread_rt_owned);

    const parsed = std.json.parseFromSlice([]const HandoffEntry, a, timeline_json, .{ .ignore_unknown_fields = true }) catch return null;
    defer parsed.deinit();

    var items: std.ArrayList(TimelineItem) = .empty;
    defer {
        for (items.items) |*it| {
            it.tools.deinit(a);
            for (it.tool_notes.items) |tn| a.free(tn.excerpt);
            it.tool_notes.deinit(a);
        }
        items.deinit(a);
    }
    var pending_tools: std.ArrayList([]const u8) = .empty;
    defer pending_tools.deinit(a);
    var pending_tool_notes: std.ArrayList(ToolNote) = .empty;
    defer {
        for (pending_tool_notes.items) |tn| a.free(tn.excerpt);
        pending_tool_notes.deinit(a);
    }

    var touched_files: std.ArrayList([]u8) = .empty;
    defer {
        for (touched_files.items) |f| a.free(f);
        touched_files.deinit(a);
    }
    var seen_files: std.StringHashMapUnmanaged(void) = .empty;
    defer seen_files.deinit(a);

    var commands: std.ArrayList(CommandLedgerEntry) = .empty;
    defer {
        for (commands.items) |cm| a.free(cm.cmd);
        commands.deinit(a);
    }

    var att_refs: std.ArrayList([]u8) = .empty;
    defer {
        for (att_refs.items) |ar| a.free(ar);
        att_refs.deinit(a);
    }
    var seen_atts: std.StringHashMapUnmanaged(void) = .empty;
    defer seen_atts.deinit(a);

    var latest_plan: []const u8 = "";
    var last_source_rt: []const u8 = "";

    for (parsed.value) |e| {
        if (spec.run_id.len > 0 and std.mem.eql(u8, e.RunID, spec.run_id)) continue;
        if (is_delta and e.Seq > 0 and e.Seq <= opts.after_seq) continue;
        if (std.mem.eql(u8, e.Kind, "thinking") or std.mem.eql(u8, e.Kind, "reasoning")) continue;

        const e_rt = std.mem.trim(u8, e.Runtime, " \t\r\n");
        if (e_rt.len > 0) last_source_rt = e_rt;

        if (std.mem.eql(u8, e.Kind, "changes")) {
            const ChangesPayload = struct { files: ?[]const struct { path: []const u8 = "" } = null };
            if (std.json.parseFromSlice(ChangesPayload, a, e.Text, .{ .ignore_unknown_fields = true })) |cp| {
                defer cp.deinit();
                for (cp.value.files orelse &.{}) |f| {
                    const fp = std.mem.trim(u8, f.path, " \t\r\n");
                    if (fp.len == 0 or seen_files.contains(fp)) continue;
                    const dup = try a.dupe(u8, fp);
                    errdefer a.free(dup);
                    try seen_files.put(a, dup, {});
                    try touched_files.append(a, dup);
                }
            } else |_| {}
            continue;
        }
        if (std.mem.eql(u8, e.Kind, "plan")) {
            const ptxt = std.mem.trim(u8, e.Text, " \t\r\n");
            if (ptxt.len > 0) latest_plan = ptxt;
            continue;
        }
        if (std.mem.eql(u8, e.Kind, "input") or std.mem.eql(u8, e.Kind, "user")) {
            if (e.Attachments) |atts| {
                for (atts) |at| {
                    const label = if (at.Name.len > 0) at.Name else at.Path;
                    if (label.len == 0 or seen_atts.contains(label) or att_refs.items.len >= max_attachment_refs) continue;
                    const ref = if (at.Path.len > 0 and at.Name.len > 0 and !std.mem.eql(u8, at.Name, at.Path))
                        try std.fmt.allocPrint(a, "{s} ({s})", .{ at.Name, at.Path })
                    else
                        try a.dupe(u8, label);
                    errdefer a.free(ref);
                    try seen_atts.put(a, label, {});
                    try att_refs.append(a, ref);
                }
            }
            const txt = std.mem.trim(u8, e.Text, " \t\r\n");
            if (txt.len == 0) continue;
            pending_tools.clearRetainingCapacity();
            for (pending_tool_notes.items) |tn| a.free(tn.excerpt);
            pending_tool_notes.clearRetainingCapacity();
            try items.append(a, .{ .seq = e.Seq, .role = "User", .text = txt, .is_user = true });
        } else if (std.mem.eql(u8, e.Kind, "steer")) {
            if (std.mem.eql(u8, e.Status, "declined") or std.mem.eql(u8, e.Status, "not_delivered")) continue;
            const txt = std.mem.trim(u8, e.Text, " \t\r\n");
            if (txt.len == 0) continue;
            try items.append(a, .{ .seq = e.Seq, .role = "User (steering)", .text = txt, .is_user = true, .is_steer = true });
        } else if (std.mem.eql(u8, e.Kind, "event") and (std.mem.eql(u8, e.Title, "async_user_input") or std.mem.eql(u8, e.Title, "ask_user"))) {
            const txt = std.mem.trim(u8, e.Text, " \t\r\n");
            if (txt.len > 0) {
                try items.append(a, .{ .seq = e.Seq, .role = "User (decision)", .text = txt, .is_user = true, .is_decision = true });
            }
        } else if (std.mem.eql(u8, e.Kind, "tool")) {
            const title = std.mem.trim(u8, e.Title, " \t\r\n");
            if (title.len > 0) {
                const short_title = truncateUtf8(title, 96);
                try pending_tools.append(a, short_title);
                const detail_raw = if (std.mem.trim(u8, e.OutputTail, " \t\r\n").len > 0)
                    e.OutputTail
                else if (std.mem.trim(u8, e.OutputHead, " \t\r\n").len > 0)
                    e.OutputHead
                else
                    e.Text;
                const detail_trim = std.mem.trim(u8, detail_raw, " \t\r\n");
                if (detail_trim.len > 0 and !std.mem.eql(u8, detail_trim, "{}") and pending_tool_notes.items.len < 6) {
                    // Keep tail for command/error output so verdicts/stack traces survive!
                    const tail_slice = tailUtf8(detail_trim, max_tool_note_bytes * 2);
                    const excerpt = try compactSingleLineAlloc(a, tail_slice, max_tool_note_bytes);
                    if (excerpt.len > 0) {
                        try pending_tool_notes.append(a, .{ .title = short_title, .excerpt = excerpt });
                    } else {
                        a.free(excerpt);
                    }
                }
                if (isCommandToolTitle(title)) {
                    const failed = isFailedStatus(e.Status, detail_trim);
                    const outcome: []const u8 = if (failed) "failed" else if (e.Status.len > 0) e.Status else "ok";
                    const cmd_line = try compactSingleLineAlloc(a, short_title, 100);
                    if (cmd_line.len > 0) {
                        try commands.append(a, .{ .cmd = cmd_line, .outcome = outcome, .failed = failed });
                    } else {
                        a.free(cmd_line);
                    }
                }
            }
        } else if (std.mem.eql(u8, e.Kind, "assistant")) {
            const txt = std.mem.trim(u8, e.Text, " \t\r\n");
            if (txt.len == 0 or isAgyWarningText(txt)) continue;
            var item: TimelineItem = .{ .seq = e.Seq, .role = "Assistant", .text = txt };
            if (pending_tools.items.len > 0) {
                try item.tools.appendSlice(a, pending_tools.items);
                pending_tools.clearRetainingCapacity();
            }
            if (pending_tool_notes.items.len > 0) {
                try item.tool_notes.appendSlice(a, pending_tool_notes.items);
                pending_tool_notes.clearRetainingCapacity();
            }
            try items.append(a, item);
        } else if (std.mem.eql(u8, e.Kind, "task")) {
            const txt = std.mem.trim(u8, e.Text, " \t\r\n");
            const title = std.mem.trim(u8, e.Title, " \t\r\n");
            const body = if (txt.len > 0) txt else title;
            if (body.len == 0) continue;
            try items.append(a, .{ .seq = e.Seq, .role = "Delegated task", .text = body });
        } else if (std.mem.eql(u8, e.Kind, "result")) {
            if (std.mem.eql(u8, e.Status, "failed") or std.mem.eql(u8, e.Status, "interrupted")) {
                if (pending_tools.items.len > 0) {
                    if (items.items.len > 0 and !items.items[items.items.len - 1].is_user) {
                        try items.items[items.items.len - 1].tools.appendSlice(a, pending_tools.items);
                        try items.items[items.items.len - 1].tool_notes.appendSlice(a, pending_tool_notes.items);
                    } else {
                        var item: TimelineItem = .{ .seq = e.Seq, .role = "Assistant", .text = "(performed tool actions before stopping)" };
                        try item.tools.appendSlice(a, pending_tools.items);
                        try item.tool_notes.appendSlice(a, pending_tool_notes.items);
                        try items.append(a, item);
                    }
                    pending_tools.clearRetainingCapacity();
                    pending_tool_notes.clearRetainingCapacity();
                }
                if (items.items.len > 0) {
                    items.items[items.items.len - 1].note = e.Status;
                }
            }
        }
    }
    if (pending_tools.items.len > 0 and items.items.len > 0) {
        try items.items[items.items.len - 1].tools.appendSlice(a, pending_tools.items);
        try items.items[items.items.len - 1].tool_notes.appendSlice(a, pending_tool_notes.items);
        pending_tool_notes.clearRetainingCapacity();
    }
    if (items.items.len == 0) return null;

    const target_name = try a.dupe(u8, canonicalRuntimeName(spec.runtime));
    errdefer a.free(target_name);
    const source_name = try a.dupe(u8, if (last_source_rt.len > 0) canonicalRuntimeName(last_source_rt) else target_name);
    errdefer a.free(source_name);
    const cross_agent = last_source_rt.len > 0 and !std.ascii.eqlIgnoreCase(last_source_rt, spec.runtime);
    const escape_agy = std.ascii.eqlIgnoreCase(spec.runtime, "agy");

    // ── Layer 0: Identity transition + Workspace-Wins contract ───────────────
    var hdr: std.ArrayList(u8) = .empty;
    errdefer hdr.deinit(a);
    if (is_delta) {
        try hdr.print(
            a,
            "You ({s}) previously worked on this thread; while you were away, {s} handled the updates below in the same workspace. " ++
                "Merge these updates into your existing session memory and continue directly without asking the user to repeat anything. " ++
                "Always verify real files and `git status`/`git diff` before editing: when this handoff conflicts with the workspace, the workspace always wins.",
            .{ target_name, source_name },
        );
    } else if (cross_agent) {
        try hdr.print(
            a,
            "You are seamlessly continuing an existing coding session handed off from {s} to {s} in the same workspace. " ++
                "The structured work ledger and prioritized conversation history below are your session context: do NOT ask the user to repeat it and do NOT restart from scratch. " ++
                "Always verify real files and `git status`/`git diff` before editing: when this handoff conflicts with the workspace, the workspace always wins.",
            .{ source_name, target_name },
        );
    } else {
        try hdr.print(
            a,
            "You are seamlessly continuing an existing {s} coding session in the same workspace on a fresh native session. " ++
                "Treat the work ledger and conversation history below as your own session context: do NOT ask the user to repeat it and do NOT restart from scratch. " ++
                "Always verify real files and `git status`/`git diff` before editing: when this handoff conflicts with the workspace, the workspace always wins.",
            .{target_name},
        );
    }
    const header_block = try hdr.toOwnedSlice(a);
    errdefer a.free(header_block);

    // ── Layer 1: Zero-cost Work Ledger ───────────────────────────────────────
    var led: std.ArrayList(u8) = .empty;
    errdefer led.deinit(a);
    const branch_str = if (opts.branch.len > 0) opts.branch else thread_branch_owned;
    const summary_str = if (opts.milestone_summary.len > 0) opts.milestone_summary else thread_summary_owned;

    if (spec.cwd.len > 0) {
        try led.appendSlice(a, "Workspace: ");
        try led.appendSlice(a, spec.cwd);
        if (branch_str.len > 0) {
            try led.appendSlice(a, " (branch: ");
            try led.appendSlice(a, branch_str);
            try led.append(a, ')');
        }
        try led.append(a, '\n');
    }
    if (touched_files.items.len > 0) {
        try led.appendSlice(a, "Modified files in session: ");
        const max_f = @min(touched_files.items.len, max_touched_files);
        for (touched_files.items[0..max_f], 0..) |fp, fi| {
            if (fi > 0) try led.appendSlice(a, ", ");
            try led.appendSlice(a, fp);
        }
        if (touched_files.items.len > max_f) {
            try led.print(a, " (+{d} more)", .{touched_files.items.len - max_f});
        }
        try led.append(a, '\n');
    }
    if (commands.items.len > 0) {
        try led.appendSlice(a, "Recent commands:\n");
        const start_cmd = if (commands.items.len > max_commands_ledger) commands.items.len - max_commands_ledger else 0;
        for (commands.items[start_cmd..]) |cm| {
            try led.print(a, "- {s} -> {s}\n", .{ cm.cmd, cm.outcome });
        }
    }
    if (latest_plan.len > 0) {
        const plan_line = try compactSingleLineAlloc(a, latest_plan, 600);
        defer a.free(plan_line);
        if (plan_line.len > 0) {
            try led.appendSlice(a, "Latest plan: ");
            try led.appendSlice(a, plan_line);
            try led.append(a, '\n');
        }
    }
    if (att_refs.items.len > 0) {
        try led.appendSlice(a, "Referenced attachments (not re-attached; read from path if needed): ");
        for (att_refs.items, 0..) |ar, ai| {
            if (ai > 0) try led.appendSlice(a, "; ");
            try led.appendSlice(a, ar);
        }
        try led.append(a, '\n');
    }
    if (!is_delta and summary_str.len > 0) {
        const sline = try compactSingleLineAlloc(a, summary_str, 900);
        defer a.free(sline);
        if (sline.len > 0) {
            try led.appendSlice(a, "Earlier milestone summary: ");
            try led.appendSlice(a, sline);
            try led.append(a, '\n');
        }
    }
    const ledger_block = try led.toOwnedSlice(a);
    errdefer a.free(ledger_block);

    // ── Dynamic Token Budget Calculation ─────────────────────────────────────
    const user_part = if (spec.user_offset <= latest_user_prompt.len) latest_user_prompt[spec.user_offset..] else latest_user_prompt;
    const total_budget = computeTokenBudget(
        opts.mode,
        target_window,
        opts.parked_context_tokens,
        estimateTokens(user_part),
        spec.attachments.len,
        override_kb,
    );
    const fixed_tokens = estimateTokens(header_block) + estimateTokens(ledger_block) + 220;
    const conv_budget: usize = if (total_budget > fixed_tokens + 400) total_budget - fixed_tokens else 400;

    // ── Layer 2: Priority-Tiered Selection (Verbatim Fast Path -> P0/P1/P2/P3) ──
    const n = items.items.len;
    const SlotState = enum { none, summary, full };
    const slot_state = try a.alloc(SlotState, n);
    defer a.free(slot_state);
    @memset(slot_state, .none);

    const slot_body = try a.alloc(?[]u8, n);
    defer {
        for (slot_body) |sb| if (sb) |s| a.free(s);
        a.free(slot_body);
    }
    @memset(slot_body, null);

    const slot_trunc = try a.alloc(bool, n);
    defer a.free(slot_trunc);
    @memset(slot_trunc, false);

    // Fast path: check if entire conversation fits verbatim within conv_budget!
    var verbatim_tokens: usize = 0;
    for (items.items) |*it| {
        verbatim_tokens += estimateTokens(it.text) + 12 + it.tools.items.len * 8 + it.tool_notes.items.len * 45;
    }

    // Identify protected P0 anchors before optional Jev context-pruning evaluation.
    const locked_p0 = try a.alloc(bool, n);
    defer a.free(locked_p0);
    @memset(locked_p0, false);
    const last_idx = n - 1;
    locked_p0[last_idx] = true;
    if (!items.items[last_idx].is_user and last_idx > 0) {
        var k = last_idx;
        while (k > 0) {
            k -= 1;
            if (items.items[k].is_user) {
                locked_p0[k] = true;
                break;
            }
        }
    }
    if (!is_delta) {
        for (items.items, 0..) |it, idx| {
            if (it.is_user) {
                locked_p0[idx] = true;
                break;
            }
        }
    }
    {
        var steer_kept: usize = 0;
        var idx = n;
        while (idx > 0 and steer_kept < 4) {
            idx -= 1;
            if (items.items[idx].is_steer or items.items[idx].is_decision) {
                locked_p0[idx] = true;
                steer_kept += 1;
            }
        }
    }

    // Optional opt-in System One (Jev) context-pruning judgment on agent handoff.
    const jev_scores: ?[]?f64 = if (settings_snap) |snap|
        try evaluateJevPruneScoresAlloc(a, snap, user_part, source_name, target_name, opts.mode, items.items, locked_p0, opts.cancel)
    else
        null;
    defer if (jev_scores) |sc| a.free(sc);

    var jev_pruned = false;
    var jev_kept: usize = 0;
    var jev_dropped: usize = 0;
    var jev_has_drops = false;
    if (jev_scores) |scores| {
        jev_pruned = true;
        for (scores) |maybe_p| {
            if (maybe_p) |prob| {
                if (prob < jev_drop_threshold) {
                    jev_dropped += 1;
                    jev_has_drops = true;
                } else {
                    jev_kept += 1;
                }
            }
        }
    }

    if (verbatim_tokens <= conv_budget and !jev_has_drops) {
        const recent_detail_floor = if (n > 4) n - 4 else 0;
        for (items.items, 0..) |*it, idx| {
            const res = try formatItemBodyAlloc(a, it, std.math.maxInt(usize), idx >= recent_detail_floor, escape_agy);
            slot_body[idx] = res.body;
            slot_state[idx] = .full;
            slot_trunc[idx] = false;
        }
    } else if (verbatim_tokens <= conv_budget and jev_has_drops) {
        // Jev actively pruned irrelevant turns even when raw length fit the budget:
        // keep P0 anchors and Jev-approved turns verbatim, and move Jev-dropped turns to Layer 3.
        const recent_detail_floor = if (n > 4) n - 4 else 0;
        const scores = jev_scores.?;
        for (items.items, 0..) |*it, idx| {
            if (!locked_p0[idx]) {
                if (scores[idx]) |prob| if (prob < jev_drop_threshold) continue;
            }
            const res = try formatItemBodyAlloc(a, it, std.math.maxInt(usize), idx >= recent_detail_floor, escape_agy);
            slot_body[idx] = res.body;
            slot_state[idx] = .full;
            slot_trunc[idx] = false;
        }
    } else {
        var remaining: usize = conv_budget;
        const recent_start: usize = if (n > recent_window_messages) n - recent_window_messages else 0;
        const detail_start: usize = if (n > 4) n - 4 else 0;

        // Helper to place a full/excerpted item if budget permits (or force for P0).
        const PlaceHelper = struct {
            fn tryPlaceFull(
                alloc: Allocator,
                all: []const TimelineItem,
                states: []SlotState,
                bodies: []?[]u8,
                truncs: []bool,
                rem: *usize,
                idx: usize,
                cap_tokens: usize,
                with_details: bool,
                esc_agy: bool,
                force: bool,
            ) !void {
                if (idx >= all.len or states[idx] == .full) return;
                const res = try formatItemBodyAlloc(alloc, &all[idx], cap_tokens, with_details, esc_agy);
                const cost = estimateTokens(res.body) + 12;
                if (!force and cost > rem.*) {
                    alloc.free(res.body);
                    return;
                }
                if (bodies[idx]) |old| alloc.free(old);
                bodies[idx] = res.body;
                states[idx] = .full;
                truncs[idx] = res.truncated;
                rem.* = if (rem.* > cost) rem.* - cost else 0;
            }
        };

        // P0-1: Latest turn (always force the newest item + preceding user message so continuity never breaks).
        try PlaceHelper.tryPlaceFull(a, items.items, slot_state, slot_body, slot_trunc, &remaining, last_idx, max_recent_msg_tokens, true, escape_agy, true);
        if (!items.items[last_idx].is_user and last_idx > 0) {
            var k = last_idx;
            while (k > 0) {
                k -= 1;
                if (items.items[k].is_user) {
                    try PlaceHelper.tryPlaceFull(a, items.items, slot_state, slot_body, slot_trunc, &remaining, k, max_recent_msg_tokens, false, escape_agy, true);
                    break;
                }
            }
        }

        // P0-2: First user message in full mode (anchors the original task goal!).
        if (!is_delta) {
            for (items.items, 0..) |it, idx| {
                if (it.is_user) {
                    try PlaceHelper.tryPlaceFull(a, items.items, slot_state, slot_body, slot_trunc, &remaining, idx, 800, false, escape_agy, false);
                    break;
                }
            }
        }

        // P0-3: Up to 4 newest user steering corrections / ask_user decisions.
        {
            var steer_kept: usize = 0;
            var idx = n;
            while (idx > 0 and steer_kept < 4) {
                idx -= 1;
                if (items.items[idx].is_steer or items.items[idx].is_decision) {
                    try PlaceHelper.tryPlaceFull(a, items.items, slot_state, slot_body, slot_trunc, &remaining, idx, 700, false, escape_agy, false);
                    steer_kept += 1;
                }
            }
        }

        // P1: Query-relevance boost (Jev semantic relevance + lexical match fallback).
        if (remaining > 300) {
            if (jev_scores) |scores| {
                const JevScored = struct { idx: usize, prob: f64 };
                var j_scored: std.ArrayList(JevScored) = .empty;
                defer j_scored.deinit(a);
                for (items.items, 0..) |_, idx| {
                    if (slot_state[idx] == .full) continue;
                    if (scores[idx]) |prob| {
                        if (prob >= jev_keep_threshold) try j_scored.append(a, .{ .idx = idx, .prob = prob });
                    }
                }
                std.mem.sort(JevScored, j_scored.items, {}, struct {
                    fn lessThan(_: void, lhs: JevScored, rhs: JevScored) bool {
                        if (lhs.prob != rhs.prob) return lhs.prob > rhs.prob;
                        return lhs.idx > rhs.idx;
                    }
                }.lessThan);
                const promote_n = @min(j_scored.items.len, max_relevance_promoted + 2);
                for (j_scored.items[0..promote_n]) |sc| {
                    if (remaining < 200) break;
                    try PlaceHelper.tryPlaceFull(a, items.items, slot_state, slot_body, slot_trunc, &remaining, sc.idx, max_promoted_msg_tokens, sc.idx >= detail_start, escape_agy, false);
                }
            }
        }
        if (recent_start > 0 and remaining > 300) {
            const terms = try extractQueryTermsAlloc(a, user_part);
            defer a.free(terms);
            if (terms.len > 0) {
                const Scored = struct { idx: usize, score: u32 };
                var scored: std.ArrayList(Scored) = .empty;
                defer scored.deinit(a);
                for (items.items[0..recent_start], 0..) |*it, idx| {
                    if (slot_state[idx] == .full) continue;
                    if (jev_scores) |scores| {
                        if (scores[idx]) |prob| if (prob < jev_drop_threshold) continue;
                    }
                    const sc = scoreItemRelevance(it, terms);
                    if (sc >= 2) try scored.append(a, .{ .idx = idx, .score = sc });
                }
                // Sort descending by score, tie-break by newest index.
                std.mem.sort(Scored, scored.items, {}, struct {
                    fn lessThan(_: void, lhs: Scored, rhs: Scored) bool {
                        if (lhs.score != rhs.score) return lhs.score > rhs.score;
                        return lhs.idx > rhs.idx;
                    }
                }.lessThan);
                const promote_n = @min(scored.items.len, max_relevance_promoted);
                for (scored.items[0..promote_n]) |sc| {
                    if (remaining < 200) break;
                    try PlaceHelper.tryPlaceFull(a, items.items, slot_state, slot_body, slot_trunc, &remaining, sc.idx, max_promoted_msg_tokens, false, escape_agy, false);
                }
            }
        }

        // P2: Recent window high-fidelity (newest to oldest; skip turns Jev marked irrelevant).
        {
            var idx = n;
            while (idx > recent_start) {
                idx -= 1;
                if (slot_state[idx] == .full) continue;
                if (jev_scores) |scores| {
                    if (scores[idx]) |prob| if (prob < jev_drop_threshold) continue;
                }
                try PlaceHelper.tryPlaceFull(a, items.items, slot_state, slot_body, slot_trunc, &remaining, idx, max_recent_msg_tokens, idx >= detail_start, escape_agy, false);
            }
        }

        // P3: Earlier summary lines (newest to oldest; skip turns Jev pruned into Layer 3).
        {
            var idx = n;
            while (idx > 0 and remaining >= 32) {
                idx -= 1;
                if (slot_state[idx] != .none) continue;
                if (jev_scores) |scores| {
                    if (scores[idx]) |prob| if (prob < jev_drop_threshold) continue;
                }
                const line = try formatSummaryLineAlloc(a, &items.items[idx], escape_agy);
                const cost = estimateTokens(line) + 8;
                if (cost > remaining) {
                    a.free(line);
                    continue;
                }
                slot_body[idx] = line;
                slot_state[idx] = .summary;
                remaining -= cost;
            }
        }
    }

    // Collect chronological selected messages + omitted/truncated seq refs for Layer 3.
    var sel_list: std.ArrayList(SelectedMsg) = .empty;
    errdefer {
        for (sel_list.items) |m| a.free(m.body);
        sel_list.deinit(a);
    }
    var omitted_refs: std.ArrayList(OmittedRef) = .empty;
    defer {
        for (omitted_refs.items) |o| a.free(o.hint);
        omitted_refs.deinit(a);
    }
    var total_omitted: usize = 0;

    for (items.items, 0..) |it, idx| {
        switch (slot_state[idx]) {
            .full => {
                const body = slot_body[idx].?;
                slot_body[idx] = null; // transfer ownership
                try sel_list.append(a, .{
                    .seq = it.seq,
                    .role = it.role,
                    .is_user = it.is_user,
                    .body = body,
                    .was_truncated = slot_trunc[idx],
                    .is_summary = false,
                });
                if (slot_trunc[idx]) {
                    total_omitted += 1;
                    if (it.seq > 0) {
                        const hint = try compactSingleLineAlloc(a, it.text, 48);
                        try omitted_refs.append(a, .{ .seq = it.seq, .role = it.role, .hint = hint });
                    }
                }
            },
            .summary => {
                const body = slot_body[idx].?;
                slot_body[idx] = null; // transfer ownership
                try sel_list.append(a, .{
                    .seq = it.seq,
                    .role = it.role,
                    .is_user = it.is_user,
                    .body = body,
                    .was_truncated = true,
                    .is_summary = true,
                });
                total_omitted += 1;
                if (it.seq > 0) {
                    const hint = try compactSingleLineAlloc(a, it.text, 48);
                    try omitted_refs.append(a, .{ .seq = it.seq, .role = it.role, .hint = hint });
                }
            },
            .none => {
                total_omitted += 1;
                if (it.seq > 0) {
                    const hint = try compactSingleLineAlloc(a, it.text, 48);
                    try omitted_refs.append(a, .{ .seq = it.seq, .role = it.role, .hint = hint });
                }
            },
        }
    }

    // ── Layer 3: Omitted Index + MCP On-Demand Retrieval Hint ────────────────
    var om: std.ArrayList(u8) = .empty;
    errdefer om.deinit(a);
    if (total_omitted > 0 and opts.has_history_mcp) {
        try om.print(a, "Omitted or abbreviated history ({d} items", .{total_omitted});
        if (omitted_refs.items.len > 0) {
            const start_om = if (omitted_refs.items.len > max_omitted_listed) omitted_refs.items.len - max_omitted_listed else 0;
            try om.appendSlice(a, "; newest seqs: ");
            for (omitted_refs.items[start_om..], 0..) |ref, ri| {
                if (ri > 0) try om.appendSlice(a, ", ");
                try om.print(a, "{d}", .{ref.seq});
            }
        }
        try om.appendSlice(a, ").\n");
        try om.appendSlice(
            a,
            "Only if you need an omitted detail (such as an exact earlier error or prior design constraint), " ++
                "call `thread_history_search` or `thread_history_read` on this thread; do NOT dump full history.",
        );
    }
    const omitted_block = try om.toOwnedSlice(a);
    errdefer a.free(omitted_block);

    return .{
        .mode = opts.mode,
        .source_name = source_name,
        .target_name = target_name,
        .cross_agent = cross_agent,
        .header_block = header_block,
        .ledger_block = ledger_block,
        .messages = try sel_list.toOwnedSlice(a),
        .omitted_block = omitted_block,
        .total_omitted = total_omitted,
        .jev_pruned = jev_pruned,
        .jev_kept = jev_kept,
        .jev_dropped = jev_dropped,
    };
}

/// Render a `HandoffBundle` into the inline `<session_handoff>` prompt string.
pub fn renderInlinePromptAlloc(
    a: Allocator,
    bundle: *const HandoffBundle,
    runtime: []const u8,
    latest_user_prompt: []const u8,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);

    const user_trimmed = std.mem.trim(u8, latest_user_prompt, " \t\r\n");
    const append_after = shouldAppendAfterSlash(runtime, user_trimmed);

    if (append_after) {
        try out.appendSlice(a, user_trimmed);
        try out.appendSlice(a, "\n\n");
    }

    try out.appendSlice(a, "<session_handoff source_agent=\"");
    try out.appendSlice(a, bundle.source_name);
    try out.appendSlice(a, "\" target_agent=\"");
    try out.appendSlice(a, bundle.target_name);
    if (bundle.mode == .delta) {
        try out.appendSlice(a, "\" mode=\"delta\">\n");
    } else {
        try out.appendSlice(a, "\">\n");
    }
    try out.appendSlice(a, bundle.header_block);
    try out.append(a, '\n');

    if (bundle.ledger_block.len > 0) {
        try out.append(a, '\n');
        try out.appendSlice(a, bundle.ledger_block);
    }

    var has_summaries = false;
    for (bundle.messages) |m| if (m.is_summary) {
        has_summaries = true;
        break;
    };

    if (has_summaries) {
        try out.appendSlice(a, "\nEarlier conversation summary:\n");
        for (bundle.messages) |m| {
            if (!m.is_summary) continue;
            if (m.seq > 0) {
                try out.print(a, "- [seq={d}] {s}: {s}\n", .{ m.seq, m.role, m.body });
            } else {
                try out.print(a, "- {s}: {s}\n", .{ m.role, m.body });
            }
        }
    }

    try out.appendSlice(a, if (bundle.mode == .delta) "\nConversation while you were away:\n" else "\nRecent conversation history:\n");
    var first_full = true;
    for (bundle.messages) |m| {
        if (m.is_summary) continue;
        if (!first_full) try out.appendSlice(a, "\n\n");
        first_full = false;
        if (m.seq > 0 and bundle.total_omitted > 0) {
            try out.print(a, "{s} [seq={d}]:\n{s}", .{ m.role, m.seq, m.body });
        } else {
            try out.print(a, "{s}:\n{s}", .{ m.role, m.body });
        }
    }

    if (bundle.omitted_block.len > 0) {
        try out.appendSlice(a, "\n\n");
        try out.appendSlice(a, bundle.omitted_block);
    }

    try out.appendSlice(a, "\n</session_handoff>");
    if (!append_after) {
        try out.appendSlice(a, "\n\n<latest_user_message>\n");
        try out.appendSlice(a, user_trimmed);
        try out.appendSlice(a, "\n</latest_user_message>");
    }
    return out.toOwnedSlice(a);
}

/// Build the JSON array of Responses-style `items` for Codex `thread/inject_items`:
/// - Item 0 (`role: "user"`): Layer 0 contract + Layer 1 Work Ledger + Layer 3 omitted seq index
/// - Items 1..N: Each selected historical message as native `user`/`assistant` message items.
pub fn renderCodexInjectItemsJsonAlloc(a: Allocator, bundle: *const HandoffBundle) ![]u8 {
    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    try rb.beginArray(a);

    // Item 0: Framing context + Work ledger + Omitted index
    var intro: std.ArrayList(u8) = .empty;
    defer intro.deinit(a);
    try intro.appendSlice(a, bundle.header_block);
    if (bundle.ledger_block.len > 0) {
        try intro.appendSlice(a, "\n\n");
        try intro.appendSlice(a, bundle.ledger_block);
    }
    if (bundle.omitted_block.len > 0) {
        try intro.appendSlice(a, "\n");
        try intro.appendSlice(a, bundle.omitted_block);
    }

    try appendCodexMessageItem(a, &rb, true, "user", "input_text", intro.items);

    for (bundle.messages) |m| {
        const role: []const u8 = if (m.is_user) "user" else "assistant";
        const content_type: []const u8 = if (m.is_user) "input_text" else "output_text";
        var item_text: std.ArrayList(u8) = .empty;
        defer item_text.deinit(a);
        if (m.seq > 0) {
            try item_text.print(a, "[Historical {s}; seq={d}{s}]\n{s}", .{
                m.role,
                m.seq,
                if (m.is_summary) "; summary" else "",
                m.body,
            });
        } else {
            try item_text.print(a, "[Historical {s}]\n{s}", .{ m.role, m.body });
        }
        try appendCodexMessageItem(a, &rb, false, role, content_type, item_text.items);
    }

    try rb.endArray(a);
    return rb.buf.toOwnedSlice(a);
}

fn appendCodexMessageItem(
    a: Allocator,
    rb: *shared.json_raw.RawBuilder,
    first: bool,
    role: []const u8,
    content_type: []const u8,
    text: []const u8,
) !void {
    if (!first) try rb.appendByte(a, ',');
    var f = true;
    try rb.beginObject(a);
    try rb.fieldString(a, &f, "type", "message");
    try rb.fieldString(a, &f, "role", role);
    try rb.fieldKey(a, &f, "content");
    try rb.beginArray(a);
    var cf = true;
    try rb.beginObject(a);
    try rb.fieldString(a, &cf, "type", content_type);
    try rb.fieldString(a, &cf, "text", text);
    try rb.endObject(a);
    try rb.endArray(a);
    try rb.endObject(a);
}

/// High-level convenience: build inline handoff prompt string using explicit `BuildOptions`.
/// Background future that builds the 4-layer `HandoffBundle` (including any
/// opt-in Jev `/v1/systemone` relevance scoring) concurrently with target agent
/// subprocess spawn and protocol handshake (`initialize`, `session/new`,
/// `thread/start`, `get_state`, `opencode serve` startup).
pub const Prefetch = struct {
    a: Allocator,
    daemon: *Daemon,
    spec: *const LiveTurnSpec,
    query_prompt: []u8,
    opts: BuildOptions,
    cancel_flag: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    done: bool = false,
    result: ?HandoffBundle = null,

    pub const AwaitResult = union(enum) {
        hit: *const HandoffBundle,
        empty,
        mismatch,
    };

    pub fn start(
        a: Allocator,
        daemon: *Daemon,
        spec: *const LiveTurnSpec,
        query_prompt: []const u8,
        opts: BuildOptions,
    ) ?*Prefetch {
        if (opts.mode == .none) return null;
        const self = a.create(Prefetch) catch return null;
        const qcopy = a.dupe(u8, query_prompt) catch {
            a.destroy(self);
            return null;
        };
        self.* = .{
            .a = a,
            .daemon = daemon,
            .spec = spec,
            .query_prompt = qcopy,
            .opts = opts,
        };
        self.thread = std.Thread.spawn(.{}, workerMain, .{self}) catch {
            // Fall back cleanly to synchronous path if OS thread spawn fails.
            a.free(qcopy);
            a.destroy(self);
            return null;
        };
        return self;
    }

    fn workerMain(self: *Prefetch) void {
        var run_opts = self.opts;
        run_opts.cancel = &self.cancel_flag;
        self.result = buildHandoffBundleAlloc(self.a, self.daemon, self.spec, self.query_prompt, run_opts) catch null;
    }

    /// Wait for the background handoff build once (subsequent calls are O(1) cache hits).
    pub fn awaitMatching(self: *Prefetch, want_mode: Mode, want_after_seq: i64) AwaitResult {
        if (!self.done) {
            if (self.thread) |th| {
                th.join();
                self.thread = null;
            }
            self.done = true;
        }
        if (self.opts.mode != want_mode) return .mismatch;
        if (want_mode == .delta and self.opts.after_seq != want_after_seq) return .mismatch;
        if (self.result) |*b| return .{ .hit = b };
        return .empty;
    }

    pub fn cancel(self: *Prefetch) void {
        self.cancel_flag.store(true, .release);
    }

    pub fn deinit(self: *Prefetch) void {
        self.cancel_flag.store(true, .release);
        if (self.thread) |th| {
            th.join();
            self.thread = null;
        }
        if (self.result) |*b| {
            b.deinit(self.a);
            self.result = null;
        }
        self.a.free(self.query_prompt);
        const alloc = self.a;
        alloc.destroy(self);
    }
};

pub fn buildCodexInjectItemsFromSpecAlloc(
    a: Allocator,
    daemon: *Daemon,
    spec: *const LiveTurnSpec,
    latest_user_prompt: []const u8,
    opts: BuildOptions,
) !?[]u8 {
    if (spec.handoff_prefetch) |pf| {
        switch (pf.awaitMatching(opts.mode, opts.after_seq)) {
            .hit => |bundle| return try renderCodexInjectItemsJsonAlloc(a, bundle),
            .empty => return null,
            .mismatch => {},
        }
    }
    var bundle = (try buildHandoffBundleAlloc(a, daemon, spec, latest_user_prompt, opts)) orelse return null;
    defer bundle.deinit(a);
    return try renderCodexInjectItemsJsonAlloc(a, &bundle);
}

pub fn buildInlineHandoffAlloc(
    a: Allocator,
    daemon: *Daemon,
    spec: *const LiveTurnSpec,
    latest_user_prompt: []const u8,
    opts: BuildOptions,
) !?[]u8 {
    if (spec.handoff_prefetch) |pf| {
        switch (pf.awaitMatching(opts.mode, opts.after_seq)) {
            .hit => |bundle| return try renderInlinePromptAlloc(a, bundle, spec.runtime, latest_user_prompt),
            .empty => return null,
            .mismatch => {},
        }
    }
    var bundle = (try buildHandoffBundleAlloc(a, daemon, spec, latest_user_prompt, opts)) orelse return null;
    defer bundle.deinit(a);
    return try renderInlinePromptAlloc(a, &bundle, spec.runtime, latest_user_prompt);
}

// ── Unit Tests ───────────────────────────────────────────────────────────────

test "estimateTokens distinguishes ASCII and CJK density" {
    const ascii_tok = estimateTokens("hello world this is a test of ascii token density"); // 49 chars -> ~18 tok
    try std.testing.expect(ascii_tok >= 15 and ascii_tok <= 22);
    const cjk_tok = estimateTokens("中文测试字符串十个字"); // 10 CJK chars -> 10 tok
    try std.testing.expectEqual(@as(usize, 10), cjk_tok);
}

test "shouldDowngradeParkedToFresh enforces 24k remaining token headroom" {
    // 200k window -> 70% = 140k usable. Parked 100k -> 40k left -> keep parked.
    try std.testing.expect(!shouldDowngradeParkedToFresh(200_000, 100_000));
    // Parked 120k -> 20k left (< 24k) -> auto-downgrade to fresh + full!
    try std.testing.expect(shouldDowngradeParkedToFresh(200_000, 120_000));
    // Unknown values never force downgrade.
    try std.testing.expect(!shouldDowngradeParkedToFresh(0, 120_000));
    try std.testing.expect(!shouldDowngradeParkedToFresh(200_000, 0));
}

test "slash command guards and AGY slash escaping" {
    try std.testing.expect(isPureControlSlashCommand("/compact"));
    try std.testing.expect(isPureControlSlashCommand("  /clear  "));
    try std.testing.expect(isPureControlSlashCommand("/reset now"));
    try std.testing.expect(!isPureControlSlashCommand("/review src/main.zig"));
    try std.testing.expect(!isPureControlSlashCommand("fix /compact handling"));

    try std.testing.expect(shouldAppendAfterSlash("pi", "/review check diff"));
    try std.testing.expect(!shouldAppendAfterSlash("pi", "/usr/bin/zig build"));
    try std.testing.expect(!shouldAppendAfterSlash("claude", "/review check diff"));

    const a = std.testing.allocator;
    const esc = try escapeSlashCommandsForAgyAlloc(a, "Run /plan then inspect /usr/local/bin and /status");
    defer a.free(esc);
    try std.testing.expect(std.mem.indexOf(u8, esc, "/\xe2\x81\xa0plan") != null);
    try std.testing.expect(std.mem.indexOf(u8, esc, "/\xe2\x81\xa0status") != null);
    try std.testing.expect(std.mem.indexOf(u8, esc, "/usr/local/bin") != null);
}

test "buildHandoffBundleAlloc promotes query-relevant earlier turn, uses delta mode, and emits Codex inject items" {
    const a = std.testing.allocator;
    const d = try Daemon.init(a, ":memory:", "0.2.0-zig", "release:1:1", "/tmp/kephal-handoff-unit");
    defer d.deinit();

    const p = try d.dispatchRpc("project.open", "", "{\"Path\":\"/tmp/h-unit\",\"Name\":\"HUnit\"}", false);
    defer p.deinit(a);
    const parsed_p = try shared.protocol.parse(shared.protocol.Project, a, p.body);
    defer parsed_p.deinit();

    const tc = try std.fmt.allocPrint(a, "{{\"ProjectID\":\"{s}\",\"Title\":\"Delta\",\"Runtime\":\"codex\"}}", .{parsed_p.value.ID});
    defer a.free(tc);
    const t = try d.dispatchRpc("thread.create", "", tc, false);
    defer t.deinit(a);
    const parsed_t = try shared.protocol.parse(shared.protocol.Thread, a, t.body);
    defer parsed_t.deinit();
    const tid = parsed_t.value.ID;

    // Seed 14 earlier turns: turn 2 mentions a unique module `token_bucket.zig` that should be promoted
    // when the new user prompt asks about `token_bucket.zig` even under a tight token budget!
    try d.store.upsertTimelineEntry("e1", tid, "r1", 1, "{\"ID\":\"e1\",\"RunID\":\"r1\",\"Runtime\":\"codex\",\"Seq\":1,\"Kind\":\"input\",\"Text\":\"Original project goal: refactor auth middleware\"}");
    try d.store.upsertTimelineEntry("e2", tid, "r1", 2, "{\"ID\":\"e2\",\"RunID\":\"r1\",\"Runtime\":\"codex\",\"Seq\":2,\"Kind\":\"assistant\",\"Text\":\"Understood, starting auth middleware refactor.\"}");
    try d.store.upsertTimelineEntry("e3", tid, "r2", 3, "{\"ID\":\"e3\",\"RunID\":\"r2\",\"Runtime\":\"codex\",\"Seq\":3,\"Kind\":\"input\",\"Text\":\"For token_bucket.zig keep burst capacity strictly at 64\"}");
    try d.store.upsertTimelineEntry("e4", tid, "r2", 4, "{\"ID\":\"e4\",\"RunID\":\"r2\",\"Runtime\":\"codex\",\"Seq\":4,\"Kind\":\"assistant\",\"Text\":\"Locked token_bucket.zig burst capacity to 64 per requirement.\"}");

    // Fill 10 long noise turns (seqs 5..24) so turn 2 falls outside the recent 8-message window.
    const filler = try a.alloc(u8, 2200);
    defer a.free(filler);
    @memset(filler, 'z');
    var seq: i64 = 5;
    var k: usize = 0;
    while (k < 10) : (k += 1) {
        const id_u = try std.fmt.allocPrint(a, "eu-{d}", .{k});
        defer a.free(id_u);
        const json_u = try std.fmt.allocPrint(a, "{{\"ID\":\"{s}\",\"RunID\":\"rn-{d}\",\"Runtime\":\"pi\",\"Seq\":{d},\"Kind\":\"input\",\"Text\":\"Unrelated filler turn {d} {s}\"}}", .{ id_u, k, seq, k, filler });
        defer a.free(json_u);
        try d.store.upsertTimelineEntry(id_u, tid, "rn", seq, json_u);
        seq += 1;

        const id_a = try std.fmt.allocPrint(a, "ea-{d}", .{k});
        defer a.free(id_a);
        const json_a = try std.fmt.allocPrint(a, "{{\"ID\":\"{s}\",\"RunID\":\"rn-{d}\",\"Runtime\":\"pi\",\"Seq\":{d},\"Kind\":\"assistant\",\"Text\":\"Filler reply {d} {s}\"}}", .{ id_a, k, seq, k, filler });
        defer a.free(json_a);
        try d.store.upsertTimelineEntry(id_a, tid, "rn", seq, json_a);
        seq += 1;
    }

    // 1. Full handoff under tight 40k window (budget ~8k tokens -> smaller than total ~16k verbatim):
    //    `token_bucket.zig` from seq 3/4 MUST be promoted and MCP recall hint MUST be included!
    const spec_full: LiveTurnSpec = .{
        .run_id = @constCast("r-now"),
        .thread_id = @constCast(tid),
        .writer_id = @constCast("w1"),
        .epoch = 1,
        .runtime = @constCast("claude"),
        .model = @constCast("claude-sonnet-4-6"),
        .effort = @constCast(""),
        .permission_mode = @constCast("full-access"),
        .service_tier = @constCast(""),
        .provider_id = @constCast(""),
        .cwd = @constCast("/tmp/h-unit"),
        .prompt = @constCast("Update token_bucket.zig refill logic"),
        .created_at = @constCast(""),
        .started_at = @constCast(""),
    };
    var full_bundle = (try buildHandoffBundleAlloc(a, d, &spec_full, spec_full.prompt, .{
        .mode = .full,
        .target_context_window = 36_000,
        .has_history_mcp = true,
    })) orelse return error.MissingBundle;
    defer full_bundle.deinit(a);

    const rendered = try renderInlinePromptAlloc(a, &full_bundle, "claude", spec_full.prompt);
    defer a.free(rendered);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "Original project goal: refactor auth middleware") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "burst capacity strictly at 64") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "thread_history_search") != null);
    try std.testing.expect(full_bundle.total_omitted > 0);

    // 2. Delta handoff switching back to Codex after seq 4: MUST exclude seq 1..4 and include pi turns (seq >= 5)!
    var delta_bundle = (try buildHandoffBundleAlloc(a, d, &spec_full, "Sync changes", .{
        .mode = .delta,
        .after_seq = 4,
        .target_context_window = 200_000,
        .parked_context_tokens = 30_000,
        .has_history_mcp = true,
    })) orelse return error.MissingDeltaBundle;
    defer delta_bundle.deinit(a);

    const delta_rendered = try renderInlinePromptAlloc(a, &delta_bundle, "codex", "Sync changes");
    defer a.free(delta_rendered);
    try std.testing.expect(std.mem.indexOf(u8, delta_rendered, "mode=\"delta\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, delta_rendered, "Original project goal") == null);
    try std.testing.expect(std.mem.indexOf(u8, delta_rendered, "Conversation while you were away:") != null);

    // 3. Codex native inject_items JSON array renders valid JSON with role=user/assistant.
    const inject_json = try renderCodexInjectItemsJsonAlloc(a, &delta_bundle);
    defer a.free(inject_json);
    const parsed_inject = try std.json.parseFromSlice(std.json.Value, a, inject_json, .{});
    defer parsed_inject.deinit();
    try std.testing.expect(parsed_inject.value == .array);
    try std.testing.expect(parsed_inject.value.array.items.len >= 2);
}

test "buildHandoffBundleAlloc uses opt-in Jev System One pruning when configured and enabled" {
    const http = @import("../net/http.zig");
    const a = std.testing.allocator;
    const d = try Daemon.init(a, ":memory:", "0.2.0-zig", "release:1:1", "/tmp/kephal-handoff-jev");
    defer d.deinit();

    const JevPruneMock = struct {
        calls: std.atomic.Value(usize) = .init(0),
        fn handle(ctx: *anyopaque, req: http.HttpRequest, fd: std.Io.net.Socket.Handle) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            _ = self.calls.fetchAdd(1, .acq_rel);
            _ = req;
            // Mark index 2 (relevant constraint) high (0.95) and indices 3,4 (off-topic lunch chatter) low (0.05).
            http.LoopbackServer.writeResponse(std.heap.c_allocator, fd, 200, "application/json",
                \\{"model":"jev-1.16.0","answers":{
                \\  "keep_1":{"type":"noul","noul":0.85},
                \\  "keep_2":{"type":"noul","noul":0.95},
                \\  "keep_3":{"type":"noul","noul":0.05},
                \\  "keep_4":{"type":"noul","noul":0.04}
                \\},"usage":{"input_tokens":80,"output_tokens":0}}
            );
        }
    };
    var mock = JevPruneMock{};
    const srv = try http.LoopbackServer.start(std.heap.c_allocator, &mock, JevPruneMock.handle);
    defer srv.stop();

    const p = try d.dispatchRpc("project.open", "", "{\"Path\":\"/tmp/h-jev\",\"Name\":\"HJev\"}", false);
    defer p.deinit(a);
    const parsed_p = try shared.protocol.parse(shared.protocol.Project, a, p.body);
    defer parsed_p.deinit();

    const tc = try std.fmt.allocPrint(a, "{{\"ProjectID\":\"{s}\",\"Title\":\"JevPrune\",\"Runtime\":\"codex\"}}", .{parsed_p.value.ID});
    defer a.free(tc);
    const t = try d.dispatchRpc("thread.create", "", tc, false);
    defer t.deinit(a);
    const parsed_t = try shared.protocol.parse(shared.protocol.Thread, a, t.body);
    defer parsed_t.deinit();
    const tid = parsed_t.value.ID;

    try d.store.upsertTimelineEntry("j1", tid, "r1", 1, "{\"ID\":\"j1\",\"RunID\":\"r1\",\"Runtime\":\"codex\",\"Seq\":1,\"Kind\":\"input\",\"Text\":\"Main goal: optimize database pool\"}");
    try d.store.upsertTimelineEntry("j2", tid, "r1", 2, "{\"ID\":\"j2\",\"RunID\":\"r1\",\"Runtime\":\"codex\",\"Seq\":2,\"Kind\":\"assistant\",\"Text\":\"Starting DB pool optimization.\"}");
    try d.store.upsertTimelineEntry("j3", tid, "r2", 3, "{\"ID\":\"j3\",\"RunID\":\"r2\",\"Runtime\":\"codex\",\"Seq\":3,\"Kind\":\"input\",\"Text\":\"Keep max connections strictly <= 32\"}");
    try d.store.upsertTimelineEntry("j4", tid, "r3", 4, "{\"ID\":\"j4\",\"RunID\":\"r3\",\"Runtime\":\"codex\",\"Seq\":4,\"Kind\":\"input\",\"Text\":\"Unrelated off-topic note about lunch menu\"}");
    try d.store.upsertTimelineEntry("j5", tid, "r3", 5, "{\"ID\":\"j5\",\"RunID\":\"r3\",\"Runtime\":\"codex\",\"Seq\":5,\"Kind\":\"assistant\",\"Text\":\"Lunch menu noted: ramen.\"}");
    try d.store.upsertTimelineEntry("j6", tid, "r4", 6, "{\"ID\":\"j6\",\"RunID\":\"r4\",\"Runtime\":\"codex\",\"Seq\":6,\"Kind\":\"input\",\"Text\":\"Verify pool drain timeout\"}");
    try d.store.upsertTimelineEntry("j7", tid, "r4", 7, "{\"ID\":\"j7\",\"RunID\":\"r4\",\"Runtime\":\"codex\",\"Seq\":7,\"Kind\":\"assistant\",\"Text\":\"Drain timeout verified.\"}");

    const spec: LiveTurnSpec = .{
        .run_id = @constCast("r-now"),
        .thread_id = @constCast(tid),
        .writer_id = @constCast("w1"),
        .epoch = 1,
        .runtime = @constCast("claude"),
        .model = @constCast("claude-sonnet-4-6"),
        .effort = @constCast(""),
        .permission_mode = @constCast("full-access"),
        .service_tier = @constCast(""),
        .provider_id = @constCast(""),
        .cwd = @constCast("/tmp/h-jev"),
        .prompt = @constCast("Tune the pool connection cap"),
        .created_at = @constCast(""),
        .started_at = @constCast(""),
    };

    // 1. Jev provider configured, but handoff_prune_enabled = false -> 0 Jev calls, lunch chatter stays verbatim.
    const cfg_off = try std.fmt.allocPrint(a,
        \\{{"jev":{{"handoff_prune_enabled":false}},"model_providers":[{{"id":"typesafe-jev","api":"jev","base_url":"http://127.0.0.1:{d}","enabled":true,"models":[{{"id":"jev-1.16.0","enabled":true}}]}}]}}
    , .{srv.port});
    defer a.free(cfg_off);
    const s_off = try d.dispatchRpc("settings.save", "", cfg_off, false);
    defer s_off.deinit(a);

    var b_off = (try buildHandoffBundleAlloc(a, d, &spec, spec.prompt, .{ .mode = .full, .target_context_window = 200_000 })) orelse return error.MissingBundle;
    defer b_off.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), mock.calls.load(.acquire));
    try std.testing.expect(!b_off.jev_pruned);

    // 2. Enable handoff_prune_enabled = true -> Jev prunes off-topic turns (indices 3,4) while keeping P0 & high-relevance turns!
    const s_on = try d.dispatchRpc("settings.patch", "", "{\"jev\":{\"handoff_prune_enabled\":true}}", false);
    defer s_on.deinit(a);

    var b_on = (try buildHandoffBundleAlloc(a, d, &spec, spec.prompt, .{ .mode = .full, .target_context_window = 200_000 })) orelse return error.MissingBundle;
    defer b_on.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), mock.calls.load(.acquire));
    try std.testing.expect(b_on.jev_pruned);
    try std.testing.expectEqual(@as(usize, 2), b_on.jev_dropped);
    const rendered = try renderInlinePromptAlloc(a, &b_on, "claude", spec.prompt);
    defer a.free(rendered);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "Keep max connections strictly <= 32") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "Lunch menu noted: ramen.") == null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "thread_history_search") != null);

    // 3. Prefetch overlaps Jev scoring with target startup and serves both Codex inject_items
    //    and inline fallback from the single prefetched bundle (mock.calls increments by exactly 1!).
    const pf_opts: BuildOptions = .{ .mode = .full, .target_context_window = 200_000 };
    var spec_pf = spec;
    spec_pf.handoff_prefetch = Prefetch.start(a, d, &spec_pf, spec_pf.prompt, pf_opts);
    defer if (spec_pf.handoff_prefetch) |pf| {
        pf.deinit();
        spec_pf.handoff_prefetch = null;
    };
    try std.testing.expect(spec_pf.handoff_prefetch != null);

    const inj = (try buildCodexInjectItemsFromSpecAlloc(a, d, &spec_pf, spec_pf.prompt, pf_opts)) orelse return error.MissingInjectItems;
    defer a.free(inj);
    try std.testing.expect(std.mem.indexOf(u8, inj, "Keep max connections strictly <= 32") != null);
    try std.testing.expect(std.mem.indexOf(u8, inj, "Lunch menu noted: ramen.") == null);

    const inl = (try buildInlineHandoffAlloc(a, d, &spec_pf, spec_pf.prompt, pf_opts)) orelse return error.MissingInline;
    defer a.free(inl);
    try std.testing.expect(std.mem.indexOf(u8, inl, "Keep max connections strictly <= 32") != null);
    try std.testing.expect(std.mem.indexOf(u8, inl, "Lunch menu noted: ramen.") == null);

    // Strictly ONE extra Jev call across BOTH consumers (1 from step 2 + 1 from Prefetch = 2 total).
    try std.testing.expectEqual(@as(usize, 2), mock.calls.load(.acquire));
}
