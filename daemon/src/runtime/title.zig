//! Go-parity AI session title generation (`backend/internal/app/title.go`).
//! Supports:
//!   - `settings.title_generator` (`disabled`, `runtime`, `model`) normalization & gating
//!   - `pickFastTitleModel` scoring (`flash-lite`/`nano`=100, `haiku`=95, `flash`=90, `mini`/`spark`=85, `sonnet`=60, `is_default`=50)
//!   - `resolveTitleTarget` fallback chain across `settings`, `probe`, and `thread`
//!   - `buildTitlePrompt` (1200 UTF-8 codepoint excerpt + exact 4-rule instruction prompt)
//!   - `sanitizeGeneratedTitle` (single-line extraction, 3-pass pair unwrapping, markdown/prefix stripping, 48-codepoint truncation)
//!   - Non-pooled, strictly read-only, no-tools, low-effort `Role: "title"` CLI runner with 30s watchdog & auto-decline
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("shared");
const build_info = @import("../build_info.zig");
const reg = @import("registry.zig");
const core = reg.core;
const executor = @import("executor.zig");
const Allocator = std.mem.Allocator;

pub const title_gen_timeout_ms: i64 = 30_000;
pub const title_prompt_max_chars: usize = 1200;
pub const title_max_runes: usize = 48;
pub const derive_title_max_runes: usize = 36;

pub const title_gen_developer_instructions =
    "You are generating a concise session title. Reply with ONLY the plain title text on a single line. Do not use quotes, markdown, prefixes, or trailing punctuation. Do not run any commands, inspect files, or invoke tools.";

pub const known_runtimes = [_][]const u8{ "codex", "claude", "agy", "pi", "dim", "opencode" };

pub fn isKnownRuntime(id: []const u8) bool {
    for (known_runtimes) |rt| {
        if (std.ascii.eqlIgnoreCase(rt, id)) return true;
    }
    return false;
}

pub fn runtimeSupportsSpeed(id: []const u8) bool {
    return std.ascii.eqlIgnoreCase(id, "codex") or
        std.ascii.eqlIgnoreCase(id, "pi") or
        std.ascii.eqlIgnoreCase(id, "dim");
}

pub fn isOrchestratorModel(model_id: []const u8) bool {
    const trimmed = std.mem.trim(u8, model_id, " \t\r\n");
    if (trimmed.len < "orchestrator".len) return false;
    return asciiIndexOfIgnoreCase(trimmed, "orchestrator") != null;
}

fn asciiIndexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (haystack.len < needle.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return i;
    }
    return null;
}

fn asciiStartsWithIgnoreCase(haystack: []const u8, prefix: []const u8) bool {
    if (haystack.len < prefix.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[0..prefix.len], prefix);
}

fn lowerDupAlloc(a: Allocator, s: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, s, " \t\r\n");
    const out = try a.alloc(u8, trimmed.len);
    for (trimmed, 0..) |ch, i| out[i] = std.ascii.toLower(ch);
    return out;
}

pub const TitleGeneratorConfig = struct {
    disabled: bool = false,
    runtime: []u8 = &.{},
    model: []u8 = &.{},

    pub fn deinit(self: TitleGeneratorConfig, a: Allocator) void {
        if (self.runtime.len > 0) a.free(self.runtime);
        if (self.model.len > 0) a.free(self.model);
    }

    pub fn isEnabled(self: TitleGeneratorConfig) bool {
        return !self.disabled;
    }
};

pub const ModelEntry = struct {
    id: []const u8,
    is_default: bool = false,
};

pub const TitleTarget = struct {
    runtime: []u8,
    model: []u8,

    pub fn deinit(self: TitleTarget, a: Allocator) void {
        if (self.runtime.len > 0) a.free(self.runtime);
        if (self.model.len > 0) a.free(self.model);
    }
};

/// Parse & normalize `settings.title_generator` from `Daemon.settings_json` (which wraps `{"settings":{...}}` or raw settings object).
pub fn parseTitleGeneratorConfig(a: Allocator, settings_state_json: []const u8) TitleGeneratorConfig {
    if (settings_state_json.len < 2) return .{};
    const parsed = std.json.parseFromSlice(std.json.Value, a, settings_state_json, .{}) catch return .{};
    defer parsed.deinit();
    if (parsed.value != .object) return .{};

    const root_obj = if (parsed.value.object.get("settings")) |sv|
        (if (sv == .object) sv.object else parsed.value.object)
    else
        parsed.value.object;

    const tg_val = root_obj.get("title_generator") orelse return .{};
    if (tg_val != .object) return .{};
    const tg = tg_val.object;

    var cfg: TitleGeneratorConfig = .{};
    if (tg.get("disabled")) |dv| {
        if (dv == .bool) cfg.disabled = dv.bool;
    }
    const raw_rt = if (tg.get("runtime")) |rv| (if (rv == .string) rv.string else "") else "";
    const raw_model = if (tg.get("model")) |mv| (if (mv == .string) mv.string else "") else "";
    const trim_rt = std.mem.trim(u8, raw_rt, " \t\r\n");
    const trim_model = std.mem.trim(u8, raw_model, " \t\r\n");

    if (trim_rt.len > 0) {
        if (isKnownRuntime(trim_rt)) {
            cfg.runtime = lowerDupAlloc(a, trim_rt) catch &.{};
            if (trim_model.len > 0) cfg.model = a.dupe(u8, trim_model) catch &.{};
        } else {
            // Matching domain.NormalizeTitleGeneratorConfig: unknown runtime clears both runtime and model.
            cfg.runtime = &.{};
            cfg.model = &.{};
        }
    } else if (trim_model.len > 0) {
        cfg.model = a.dupe(u8, trim_model) catch &.{};
    }
    return cfg;
}

/// Exact Go `pickFastTitleModel` scoring (`backend/internal/app/title.go:99-134`).
pub fn pickFastTitleModel(models: []const ModelEntry) []const u8 {
    if (models.len == 0) return "";
    var best_id: []const u8 = "";
    var best_score: i32 = -1;
    for (models) |m| {
        const id = std.mem.trim(u8, m.id, " \t\r\n");
        if (id.len == 0 or isOrchestratorModel(id)) continue;
        const sc: i32 = if (asciiIndexOfIgnoreCase(id, "flash-lite") != null or asciiIndexOfIgnoreCase(id, "nano") != null)
            100
        else if (asciiIndexOfIgnoreCase(id, "haiku") != null)
            95
        else if (asciiIndexOfIgnoreCase(id, "flash") != null)
            90
        else if (asciiIndexOfIgnoreCase(id, "mini") != null or asciiIndexOfIgnoreCase(id, "spark") != null)
            85
        else if (asciiIndexOfIgnoreCase(id, "sonnet") != null)
            60
        else if (m.is_default)
            50
        else
            10;
        if (sc > best_score) {
            best_score = sc;
            best_id = id;
        }
    }
    return best_id;
}

pub fn runtimeConfiguredModelAlloc(a: Allocator, settings_state_json: []const u8, rt: []const u8) ?[]u8 {
    if (settings_state_json.len < 2 or rt.len == 0) return null;
    const parsed = std.json.parseFromSlice(std.json.Value, a, settings_state_json, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const root_obj = if (parsed.value.object.get("settings")) |sv|
        (if (sv == .object) sv.object else parsed.value.object)
    else
        parsed.value.object;
    const rts = root_obj.get("runtimes") orelse return null;
    if (rts != .object) return null;
    const cfg_v = rts.object.get(rt) orelse return null;
    if (cfg_v != .object) return null;
    const mv = cfg_v.object.get("model") orelse return null;
    if (mv != .string) return null;
    const m = std.mem.trim(u8, mv.string, " \t\r\n");
    if (m.len == 0 or isOrchestratorModel(m)) return null;
    return a.dupe(u8, m) catch null;
}

fn pickFastModelFromProbeAlloc(a: Allocator, probe_json: []const u8, rt: []const u8) ?[]u8 {
    if (probe_json.len < 2 or rt.len == 0) return null;
    const parsed = std.json.parseFromSlice(std.json.Value, a, probe_json, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const rt_v = parsed.value.object.get(rt) orelse return null;
    if (rt_v != .object) return null;
    const models_v = rt_v.object.get("Models") orelse rt_v.object.get("models") orelse return null;
    if (models_v != .array or models_v.array.items.len == 0) return null;

    var entries: std.ArrayList(ModelEntry) = .empty;
    defer entries.deinit(a);
    for (models_v.array.items) |item| {
        if (item != .object) continue;
        const id_v = item.object.get("ID") orelse item.object.get("id") orelse continue;
        if (id_v != .string) continue;
        const is_def = if (item.object.get("IsDefault") orelse item.object.get("is_default")) |dv|
            (dv == .bool and dv.bool)
        else
            false;
        entries.append(a, .{ .id = id_v.string, .is_default = is_def }) catch continue;
    }
    const picked = pickFastTitleModel(entries.items);
    if (picked.len == 0) return null;
    return a.dupe(u8, picked) catch null;
}

/// Exact Go `resolveTitleTarget` (`backend/internal/app/title.go:137-180`).
pub fn resolveTitleTargetAlloc(
    a: Allocator,
    settings_state_json: []const u8,
    probe_json: []const u8,
    thread_runtime: []const u8,
    thread_model: []const u8,
) !TitleTarget {
    const cfg = parseTitleGeneratorConfig(a, settings_state_json);
    defer cfg.deinit(a);

    var rt_owned: []u8 = &.{};
    errdefer if (rt_owned.len > 0) a.free(rt_owned);

    if (cfg.runtime.len > 0 and isKnownRuntime(cfg.runtime)) {
        rt_owned = try a.dupe(u8, cfg.runtime);
    }
    if (rt_owned.len == 0) {
        const cand = std.mem.trim(u8, thread_runtime, " \t\r\n");
        if (cand.len > 0 and isKnownRuntime(cand)) {
            rt_owned = try lowerDupAlloc(a, cand);
        }
    }
    if (rt_owned.len == 0) {
        rt_owned = try a.dupe(u8, known_runtimes[0]);
    }

    // 1. Explicit model from title_generator settings
    if (cfg.model.len > 0 and (cfg.runtime.len == 0 or std.mem.eql(u8, cfg.runtime, rt_owned))) {
        return .{ .runtime = rt_owned, .model = try a.dupe(u8, cfg.model) };
    }
    // 2. Fastest lightweight model from cached probe catalog
    if (pickFastModelFromProbeAlloc(a, probe_json, rt_owned)) |fast| {
        return .{ .runtime = rt_owned, .model = fast };
    }
    // 3. Configured default model for rt
    if (runtimeConfiguredModelAlloc(a, settings_state_json, rt_owned)) |m| {
        return .{ .runtime = rt_owned, .model = m };
    }
    // 4. Thread's own model if same runtime and non-orchestrator
    const tm_trim = std.mem.trim(u8, thread_model, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(rt_owned, std.mem.trim(u8, thread_runtime, " \t\r\n")) and tm_trim.len > 0 and !isOrchestratorModel(tm_trim)) {
        return .{ .runtime = rt_owned, .model = try a.dupe(u8, tm_trim) };
    }
    return .{ .runtime = rt_owned, .model = &.{} };
}

/// Truncate UTF-8 string to at most `max_cp` Unicode scalar values.
/// Returns byte slice prefix and whether truncation occurred.
pub fn utf8PrefixByCodepoints(s: []const u8, max_cp: usize) struct { slice: []const u8, truncated: bool } {
    var count: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const step = if (i + seq_len <= s.len) seq_len else 1;
        if (count == max_cp) return .{ .slice = s[0..i], .truncated = true };
        count += 1;
        i += step;
    }
    return .{ .slice = s, .truncated = false };
}

/// Exact Go `buildTitlePrompt` (`backend/internal/app/title.go:182-198`).
pub fn buildTitlePromptAlloc(a: Allocator, user_prompt: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, user_prompt, " \t\r\n");
    const cut = utf8PrefixByCodepoints(trimmed, title_prompt_max_chars);
    const ellipsis = if (cut.truncated) "\xE2\x80\xA6" else "";
    return std.fmt.allocPrint(a,
        \\Generate a concise, descriptive title summarizing this user request.
        \\Rules:
        \\- Reply with ONLY the plain title text on a single line (no quotes, no markdown, no prefixes like "Title:", no trailing period, and no explanation).
        \\- Match the language of the user's request (Simplified Chinese if Chinese, English if English).
        \\- Keep it short and easy to scan in a sidebar: 6-18 Chinese characters or 3-7 English words.
        \\- Do NOT run commands, read files, or invoke any tools.
        \\
        \\User request:
        \\{s}{s}
    , .{ cut.slice, ellipsis });
}

fn unwrapPairsSlice(input: []const u8) []const u8 {
    const pairs = [_][2][]const u8{
        .{ "**", "**" },
        .{ "__", "__" },
        .{ "`", "`" },
        .{ "\"", "\"" },
        .{ "'", "'" },
        .{ "\xE2\x80\x9C", "\xE2\x80\x9D" }, // “ ”
        .{ "\xE3\x80\x8C", "\xE3\x80\x8D" }, // 「 」
        .{ "\xE3\x80\x8E", "\xE3\x80\x8F" }, // 『 』
        .{ "\xE3\x80\x8A", "\xE3\x80\x8B" }, // 《 》
    };
    var s = input;
    for (0..3) |_| {
        const prev = s;
        s = std.mem.trim(u8, s, " \t\r\n");
        for (pairs) |pair| {
            if (std.mem.startsWith(u8, s, pair[0]) and std.mem.endsWith(u8, s, pair[1]) and s.len > pair[0].len + pair[1].len) {
                s = std.mem.trim(u8, s[pair[0].len .. s.len - pair[1].len], " \t\r\n");
            }
        }
        if (s.len == prev.len and s.ptr == prev.ptr) break;
    }
    return s;
}

fn trimLeftChars(s: []const u8, prefixes: []const []const u8) []const u8 {
    var cur = s;
    while (cur.len > 0) {
        var matched = false;
        for (prefixes) |p| {
            if (std.mem.startsWith(u8, cur, p)) {
                cur = cur[p.len..];
                matched = true;
                break;
            }
        }
        if (!matched) break;
    }
    return cur;
}

fn trimRightChars(s: []const u8, suffixes: []const []const u8) []const u8 {
    var cur = s;
    while (cur.len > 0) {
        var matched = false;
        for (suffixes) |p| {
            if (std.mem.endsWith(u8, cur, p)) {
                cur = cur[0 .. cur.len - p.len];
                matched = true;
                break;
            }
        }
        if (!matched) break;
    }
    return cur;
}

/// Exact Go `sanitizeGeneratedTitle` (`backend/internal/app/title.go:201-261`).
pub fn sanitizeGeneratedTitleAlloc(a: Allocator, raw: []const u8) ![]u8 {
    // Pick first non-empty line that does not start with ```
    var candidate: []const u8 = "";
    var i: usize = 0;
    while (i < raw.len) {
        var j = i;
        while (j < raw.len and raw[j] != '\n' and raw[j] != '\r') : (j += 1) {}
        const line = std.mem.trim(u8, raw[i..j], " \t");
        if (line.len > 0 and !std.mem.startsWith(u8, line, "```")) {
            candidate = line;
            break;
        }
        i = j + 1;
        if (j + 1 < raw.len and raw[j] == '\r' and raw[j + 1] == '\n') i = j + 2;
    }
    if (candidate.len == 0) return a.dupe(u8, "");

    candidate = unwrapPairsSlice(candidate);
    candidate = trimLeftChars(candidate, &.{ "#", ">", "\xE2\x80\xA2", "-", " " });
    if (std.mem.startsWith(u8, candidate, "* ")) {
        candidate = std.mem.trim(u8, candidate[2..], " \t");
    }
    candidate = std.mem.trim(u8, candidate, " \t");

    const label_prefixes = [_][]const u8{
        "title:",
        "session title:",
        "task title:",
        "\xE6\xA0\x87\xE9\xA2\x98\xEF\xBC\x9A", // 标题：
        "\xE6\xA0\x87\xE9\xA2\x98:", // 标题:
        "\xE4\xBC\x9A\xE8\xAF\x9D\xE6\xA0\x87\xE9\xA2\x98\xEF\xBC\x9A", // 会话标题：
        "\xE4\xBC\x9A\xE8\xAF\x9D\xE6\xA0\x87\xE9\xA2\x98:", // 会话标题:
        "\xE4\xBB\xBB\xE5\x8A\xA1\xE6\xA0\x87\xE9\xA2\x98\xEF\xBC\x9A", // 任务标题：
        "\xE4\xBB\xBB\xE5\x8A\xA1\xE6\xA0\x87\xE9\xA2\x98:", // 任务标题:
    };
    for (label_prefixes) |pref| {
        if (asciiStartsWithIgnoreCase(candidate, pref)) {
            candidate = std.mem.trim(u8, candidate[pref.len..], " \t");
        }
    }
    candidate = unwrapPairsSlice(candidate);

    // Collapse internal whitespace runs to single ASCII space (strings.Fields + Join(" "))
    var collapsed: std.ArrayList(u8) = .empty;
    defer collapsed.deinit(a);
    var in_space = true;
    for (candidate) |ch| {
        const is_ws = ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r' or ch == 0x0B or ch == 0x0C;
        if (is_ws) {
            if (!in_space and collapsed.items.len > 0) {
                try collapsed.append(a, ' ');
                in_space = true;
            }
        } else {
            try collapsed.append(a, ch);
            in_space = false;
        }
    }
    var clean = std.mem.trim(u8, collapsed.items, " \t");
    clean = trimRightChars(clean, &.{
        "\xE3\x80\x82", // 。
        ".",
        "!",
        "\xEF\xBC\x81", // ！
        ";",
        "\xEF\xBC\x9B", // ；
        ":",
        "\xEF\xBC\x9A", // ：
    });
    clean = std.mem.trim(u8, clean, " \t");
    if (clean.len == 0) return a.dupe(u8, "");

    const cut = utf8PrefixByCodepoints(clean, title_max_runes);
    if (cut.truncated) {
        const prefix = std.mem.trim(u8, cut.slice, " \t");
        return std.fmt.allocPrint(a, "{s}\xE2\x80\xA6", .{prefix});
    }
    return a.dupe(u8, clean);
}

/// Exact Go UI `deriveSessionTitle` (`5a69be4:internal/ui/actions_session.go:1120`):
/// First non-empty line stripped of leading `#-*•> `, truncated to 36 runes + `…`.
pub fn deriveSessionTitleAlloc(a: Allocator, prompt: []const u8, fallback: []const u8) ![]u8 {
    var i: usize = 0;
    while (i < prompt.len) {
        var j = i;
        while (j < prompt.len and prompt[j] != '\n' and prompt[j] != '\r') : (j += 1) {}
        var line = std.mem.trim(u8, prompt[i..j], " \t");
        line = trimLeftChars(line, &.{ "#", "-", "*", "\xE2\x80\xA2", ">", " " });
        line = std.mem.trim(u8, line, " \t");
        if (line.len > 0) {
            const cut = utf8PrefixByCodepoints(line, derive_title_max_runes);
            if (cut.truncated) {
                return std.fmt.allocPrint(a, "{s}\xE2\x80\xA6", .{cut.slice});
            }
            return a.dupe(u8, line);
        }
        i = j + 1;
        if (j + 1 < prompt.len and prompt[j] == '\r' and prompt[j + 1] == '\n') i = j + 2;
    }
    return a.dupe(u8, fallback);
}

// ── Ephemeral Read-Only `Role: "title"` CLI Execution (30s Watchdog) ────────

const TitleCollector = struct {
    a: Allocator,
    buf: std.ArrayList(u8) = .empty,
    completed: bool = false,
    failed: bool = false,
    error_message: []u8 = &.{},
    /// Watchdog limit for the CLI child.
    timeout_ms: i64 = title_gen_timeout_ms,
    /// Codex developer instructions for the ephemeral thread.
    instructions: []const u8 = title_gen_developer_instructions,

    fn deinit(self: *TitleCollector) void {
        self.buf.deinit(self.a);
        if (self.error_message.len > 0) self.a.free(self.error_message);
    }

    fn onEvent(ptr: *anyopaque, ev: core.TurnEvent) void {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        switch (ev.kind) {
            .text_delta => {
                if (ev.text.len > 0) self.buf.appendSlice(self.a, ev.text) catch {};
            },
            .completed => {
                if (self.buf.items.len == 0 and ev.text.len > 0) {
                    self.buf.appendSlice(self.a, ev.text) catch {};
                }
                self.completed = true;
            },
            .failed => {
                self.failed = true;
                if (self.error_message.len == 0 and ev.text.len > 0) {
                    self.error_message = self.a.dupe(u8, ev.text) catch &.{};
                }
            },
            else => {},
        }
    }
};

const Watchdog = struct {
    done: std.atomic.Value(bool) = .init(false),
    pid: std.process.Child.Id,
    timeout_ms: i64,

    fn run(self: *Watchdog) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + self.timeout_ms;
        while (!self.done.load(.acquire)) {
            const now = std.Io.Clock.awake.now(io).toMilliseconds();
            if (now >= deadline) {
                if (builtin.os.tag != .windows) {
                    _ = std.c.kill(self.pid, std.c.SIG.TERM);
                    io.sleep(.fromMilliseconds(200), .awake) catch {};
                    if (!self.done.load(.acquire)) _ = std.c.kill(self.pid, std.c.SIG.KILL);
                }
                return;
            }
            io.sleep(.fromMilliseconds(@min(deadline - now, 100)), .awake) catch return;
        }
    }
};

pub fn runEphemeralTitleTurnAlloc(
    a: Allocator,
    probe_json: []const u8,
    runtime_id: []const u8,
    model: []const u8,
    cwd: []const u8,
    prompt: []const u8,
    data_dir: []const u8,
) ![]u8 {
    return runEphemeralTurnAlloc(a, probe_json, runtime_id, model, cwd, prompt, .{ .data_dir = data_dir });
}

/// Options for a read-only ephemeral CLI turn. The defaults are the title role.
pub const EphemeralOpts = struct {
    timeout_ms: i64 = title_gen_timeout_ms,
    /// Codex only: developer instructions of the ephemeral thread.
    instructions: []const u8 = title_gen_developer_instructions,
    /// Daemon data dir. OpenCode reads its runtime profile (OAuth, config) from
    /// `<data_dir>/runtime-profiles/opencode`.
    data_dir: []const u8 = "",
};

/// Run one read-only CLI turn and return its text. Other roles (board
/// planning) reuse the title runner with their own timeout and instructions.
pub fn runEphemeralTurnAlloc(
    a: Allocator,
    probe_json: []const u8,
    runtime_id: []const u8,
    model: []const u8,
    cwd: []const u8,
    prompt: []const u8,
    opts: EphemeralOpts,
) ![]u8 {
    const exe = try executor.resolveRuntimeExeAlloc(a, opts.data_dir, probe_json, runtime_id);
    defer a.free(exe);

    var collector: TitleCollector = .{ .a = a, .timeout_ms = opts.timeout_ms, .instructions = opts.instructions };
    defer collector.deinit();

    if (std.mem.eql(u8, runtime_id, "codex")) {
        try runCodexTitle(a, exe, model, cwd, prompt, &collector);
    } else if (std.mem.eql(u8, runtime_id, "claude")) {
        try runClaudeTitle(a, exe, model, cwd, prompt, &collector);
    } else if (std.mem.eql(u8, runtime_id, "pi")) {
        try runPiTitle(a, exe, model, cwd, prompt, &collector);
    } else if (std.mem.eql(u8, runtime_id, "agy")) {
        try runAgyTitle(a, exe, model, cwd, prompt, &collector);
    } else if (std.mem.eql(u8, runtime_id, "opencode")) {
        try executor.runOpenCodeEphemeral(a, exe, opts.data_dir, model, cwd, prompt, collector.timeout_ms, .{ .ctx = &collector, .emit_fn = TitleCollector.onEvent });
    } else {
        return error.UnsupportedTitleRuntime;
    }

    return a.dupe(u8, collector.buf.items);
}

fn runCodexTitle(a: Allocator, exe: []const u8, model: []const u8, cwd: []const u8, prompt: []const u8, collector: *TitleCollector) !void {
    const io = @import("../workspace/workspace.zig").sharedProcIo();

    var env = try executor.buildChildEnv(a);
    defer env.deinit();

    // Matches Go `backend/internal/runtime/codex/codex.go:97-124` 1:1
    const argv = [_][]const u8{
        exe,
        "app-server",
        "--listen",
        "stdio://",
        "-c",
        "approval_policy=never",
        "-c",
        "sandbox_mode=read-only",
        "-c",
        "model_reasoning_effort=low",
        "-c",
        "model_reasoning_summary=none",
        "-c",
        "features.apps=false",
        "-c",
        "features.plugins=false",
        "-c",
        "features.hooks=false",
    };

    var child = try std.process.spawn(io, .{
        .argv = &argv,
        .cwd = if (cwd.len > 0) .{ .path = cwd } else .inherit,
        .environ_map = &env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
        .create_no_window = true,
    });
    var wd: ?Watchdog = if (child.id) |pid| .{ .pid = pid, .timeout_ms = collector.timeout_ms } else null;
    const wd_thread = if (wd != null) (std.Thread.spawn(.{}, Watchdog.run, .{&wd.?}) catch null) else null;
    defer {
        if (wd != null) wd.?.done.store(true, .release);
        child.kill(io);
        if (wd_thread) |th| th.join();
    }

    var codex_rt = try reg.codex.CodexAdapter.init(a, exe);
    defer codex_rt.deinit();

    var stdin_f = child.stdin orelse return error.MissingStdin;
    var stdout_f = child.stdout orelse return error.MissingStdout;

    try executor.writeJsonLine(io, &stdin_f, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"clientInfo\":{\"name\":\"kephal\",\"title\":\"kephal\",\"version\":\"" ++ build_info.version ++ "\"},\"capabilities\":{\"experimentalApi\":true}}}");

    const State = struct {
        a: Allocator,
        io: std.Io,
        stdin_f: *std.Io.File,
        codex_rt: *reg.codex.CodexAdapter,
        usage: reg.codex.TurnUsage = .{},
        model: []const u8,
        cwd: []const u8,
        prompt: []const u8,
        collector: *TitleCollector,
        phase: enum { wait_init, wait_thread, wait_turn, done } = .wait_init,
        bound_thread_id: []u8 = &.{},

        fn onLine(ptr: *anyopaque, line: []const u8) void {
            const st: *@This() = @ptrCast(@alignCast(ptr));
            const trimmed = std.mem.trim(u8, line, " \t\r\n");
            if (trimmed.len == 0 or trimmed[0] != '{') return;
            const parsed = std.json.parseFromSlice(std.json.Value, st.a, trimmed, .{}) catch return;
            defer parsed.deinit();
            if (parsed.value != .object) return;
            const obj = parsed.value.object;

            if (obj.get("method")) |mv| {
                if (mv == .string) {
                    // Always decline any unexpected approval requests in title role
                    if (obj.get("id")) |id_v| {
                        if (std.mem.indexOf(u8, mv.string, "requestApproval") != null) {
                            const id_json = std.json.Stringify.valueAlloc(st.a, id_v, .{}) catch return;
                            defer st.a.free(id_json);
                            const reply = std.fmt.allocPrint(st.a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"decision\":\"decline\"}}}}", .{id_json}) catch return;
                            defer st.a.free(reply);
                            executor.writeJsonLine(st.io, st.stdin_f, reply) catch {};
                            return;
                        }
                    }
                    if (st.phase != .wait_turn) return;
                    const note = st.usage.notification(obj) orelse return;
                    if (std.mem.eql(u8, note.method, "item/completed") and st.collector.buf.items.len == 0) {
                        if (obj.get("params")) |pv| {
                            if (pv == .object) {
                                if (pv.object.get("item")) |iv| {
                                    if (iv == .object) {
                                        const itype = if (iv.object.get("type")) |tv| (if (tv == .string) tv.string else "") else "";
                                        const itext = if (iv.object.get("text")) |tx| (if (tx == .string) tx.string else "") else "";
                                        if (std.mem.eql(u8, itype, "agentMessage") and itext.len > 0) {
                                            TitleCollector.onEvent(st.collector, .{ .kind = .text_delta, .text = itext });
                                        }
                                    }
                                }
                            }
                        }
                    }
                    const turn_sink: core.TurnSink = .{ .ctx = st.collector, .emit_fn = TitleCollector.onEvent };
                    st.codex_rt.handleNotification(note, turn_sink, &st.usage) catch {};
                    if (st.collector.completed or st.collector.failed) st.phase = .done;
                    return;
                }
            }

            const id_val = obj.get("id") orelse return;
            if (st.phase == .wait_init and executor.jsonIdEquals(id_val, 1)) {
                if (executor.extractJsonErrorAlloc(st.a, obj)) |emsg| {
                    st.collector.failed = true;
                    st.collector.error_message = emsg;
                    st.phase = .done;
                    return;
                }
                executor.writeJsonLine(st.io, st.stdin_f, "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}") catch {};
                st.phase = .wait_thread;

                var rb: shared.json_raw.RawBuilder = .{};
                defer rb.deinit(st.a);
                var f = true;
                rb.beginObject(st.a) catch return;
                rb.fieldString(st.a, &f, "jsonrpc", "2.0") catch return;
                rb.fieldInt(st.a, &f, "id", @as(i64, 2)) catch return;
                rb.fieldString(st.a, &f, "method", "thread/start") catch return;
                rb.fieldKey(st.a, &f, "params") catch return;
                var pf = true;
                rb.beginObject(st.a) catch return;
                rb.fieldString(st.a, &pf, "approvalPolicy", "never") catch return;
                rb.fieldString(st.a, &pf, "sandbox", "read-only") catch return;
                rb.fieldString(st.a, &pf, "developerInstructions", st.collector.instructions) catch return;
                if (st.cwd.len > 0) rb.fieldString(st.a, &pf, "cwd", st.cwd) catch return;
                if (st.model.len > 0) rb.fieldString(st.a, &pf, "model", st.model) catch return;
                rb.endObject(st.a) catch return;
                rb.endObject(st.a) catch return;
                executor.writeJsonLine(st.io, st.stdin_f, rb.bytes()) catch {};
                return;
            }
            if (st.phase == .wait_thread and executor.jsonIdEquals(id_val, 2)) {
                if (executor.extractJsonErrorAlloc(st.a, obj)) |emsg| {
                    st.collector.failed = true;
                    st.collector.error_message = emsg;
                    st.phase = .done;
                    return;
                }
                if (obj.get("result")) |rv| {
                    if (rv == .object) {
                        if (rv.object.get("thread")) |tv| {
                            if (tv == .object) {
                                if (tv.object.get("id")) |tid_v| {
                                    if (tid_v == .string and tid_v.string.len > 0) {
                                        st.bound_thread_id = st.a.dupe(u8, tid_v.string) catch &.{};
                                    }
                                }
                            }
                        }
                    }
                }
                if (st.bound_thread_id.len == 0) {
                    st.collector.failed = true;
                    st.phase = .done;
                    return;
                }
                st.usage.thread_id = st.bound_thread_id;
                st.phase = .wait_turn;
                var rb: shared.json_raw.RawBuilder = .{};
                defer rb.deinit(st.a);
                var f = true;
                rb.beginObject(st.a) catch return;
                rb.fieldString(st.a, &f, "jsonrpc", "2.0") catch return;
                rb.fieldInt(st.a, &f, "id", @as(i64, 3)) catch return;
                rb.fieldString(st.a, &f, "method", "turn/start") catch return;
                rb.fieldKey(st.a, &f, "params") catch return;
                var pf = true;
                rb.beginObject(st.a) catch return;
                rb.fieldString(st.a, &pf, "threadId", st.bound_thread_id) catch return;
                if (st.model.len > 0) rb.fieldString(st.a, &pf, "model", st.model) catch return;
                rb.fieldString(st.a, &pf, "effort", "low") catch return;
                rb.fieldString(st.a, &pf, "summary", "none") catch return;
                rb.fieldKey(st.a, &pf, "input") catch return;
                rb.appendRaw(st.a, "[{\"type\":\"text\",\"text\":") catch return;
                rb.appendQuoted(st.a, st.prompt) catch return;
                rb.appendRaw(st.a, "}]") catch return;
                rb.endObject(st.a) catch return;
                rb.endObject(st.a) catch return;
                executor.writeJsonLine(st.io, st.stdin_f, rb.bytes()) catch {};
                return;
            }
            if (st.phase == .wait_turn and executor.jsonIdEquals(id_val, 3)) {
                if (executor.extractJsonErrorAlloc(st.a, obj)) |emsg| {
                    st.collector.failed = true;
                    st.collector.error_message = emsg;
                    st.phase = .done;
                    return;
                }
                _ = st.usage.startResponse(obj);
            }
        }
    };

    var st: State = .{
        .a = a,
        .io = io,
        .stdin_f = &stdin_f,
        .codex_rt = &codex_rt,
        .model = model,
        .cwd = cwd,
        .prompt = prompt,
        .collector = collector,
    };
    defer if (st.bound_thread_id.len > 0) a.free(st.bound_thread_id);

    var scanner: core.NdjsonScanner = .{};
    defer scanner.deinit(a);
    var buf: [4096]u8 = undefined;
    while (st.phase != .done) {
        const n = stdout_f.readStreaming(io, &.{&buf}) catch break;
        if (n == 0) break;
        try scanner.feed(a, buf[0..n], &st, State.onLine);
    }
    stdin_f.close(io);
    child.stdin = null;
}

fn runClaudeTitle(a: Allocator, exe: []const u8, model: []const u8, cwd: []const u8, prompt: []const u8, collector: *TitleCollector) !void {
    const io = @import("../workspace/workspace.zig").sharedProcIo();

    var env = try executor.buildChildEnv(a);
    defer env.deinit();

    // Matches Go `backend/internal/runtime/claude/claude.go:59-74` 1:1
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(a);
    try argv.appendSlice(a, &.{
        exe,
        "-p",
        "--input-format",
        "stream-json",
        "--output-format",
        "stream-json",
        "--verbose",
        "--no-session-persistence",
        "--permission-mode",
        "plan",
        "--strict-mcp-config",
        "--mcp-config",
        "{\"mcpServers\":{}}",
        "--tools",
        "",
        "--setting-sources",
        "",
        "--settings",
        "{\"disableAllHooks\":true}",
    });
    if (model.len > 0) try argv.appendSlice(a, &.{ "--model", model });
    try argv.appendSlice(a, &.{ "--effort", "low" });

    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .cwd = if (cwd.len > 0) .{ .path = cwd } else .inherit,
        .environ_map = &env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
        .create_no_window = true,
    });
    var wd: ?Watchdog = if (child.id) |pid| .{ .pid = pid, .timeout_ms = collector.timeout_ms } else null;
    const wd_thread = if (wd != null) (std.Thread.spawn(.{}, Watchdog.run, .{&wd.?}) catch null) else null;
    defer {
        if (wd != null) wd.?.done.store(true, .release);
        child.kill(io);
        if (wd_thread) |th| th.join();
    }

    var claude_rt = try reg.claude.ClaudeAdapter.init(a, exe);
    defer claude_rt.deinit();

    if (child.stdin) |*in_f| {
        var rb: shared.json_raw.RawBuilder = .{};
        defer rb.deinit(a);
        try rb.appendRaw(a, "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":");
        try rb.appendQuoted(a, prompt);
        try rb.appendRaw(a, "}}");
        try executor.writeJsonLine(io, in_f, rb.bytes());
        in_f.close(io);
        child.stdin = null;
    }

    const Ctx = struct { rt: *reg.claude.ClaudeAdapter, collector: *TitleCollector };
    var cctx: Ctx = .{ .rt = &claude_rt, .collector = collector };
    var scanner: core.NdjsonScanner = .{};
    defer scanner.deinit(a);
    if (child.stdout) |*out_f| {
        var buf: [4096]u8 = undefined;
        while (!collector.completed and !collector.failed) {
            const n = out_f.readStreaming(io, &.{&buf}) catch break;
            if (n == 0) break;
            try scanner.feed(a, buf[0..n], &cctx, struct {
                fn onLine(ptr: *anyopaque, line: []const u8) void {
                    const c: *Ctx = @ptrCast(@alignCast(ptr));
                    const ts: core.TurnSink = .{ .ctx = c.collector, .emit_fn = TitleCollector.onEvent };
                    c.rt.handleStreamLine(line, ts) catch {};
                }
            }.onLine);
        }
    }
}

fn runPiTitle(a: Allocator, exe: []const u8, model: []const u8, cwd: []const u8, prompt: []const u8, collector: *TitleCollector) !void {
    const io = @import("../workspace/workspace.zig").sharedProcIo();

    var env = try executor.buildChildEnv(a);
    defer env.deinit();

    // Matches Go `backend/internal/runtime/pi/pi.go:144-159` 1:1
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(a);
    try argv.appendSlice(a, &.{
        exe,
        "--mode",
        "rpc",
        "--no-session",
        "--no-tools",
        "--no-mcp",
        "--no-extensions",
        "--no-skills",
        "--no-prompt-templates",
        "--no-themes",
        "--no-context-files",
    });
    if (model.len > 0) try argv.appendSlice(a, &.{ "--model", model });

    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .cwd = if (cwd.len > 0) .{ .path = cwd } else .inherit,
        .environ_map = &env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
        .create_no_window = true,
    });
    var wd: ?Watchdog = if (child.id) |pid| .{ .pid = pid, .timeout_ms = collector.timeout_ms } else null;
    const wd_thread = if (wd != null) (std.Thread.spawn(.{}, Watchdog.run, .{&wd.?}) catch null) else null;
    defer {
        if (wd != null) wd.?.done.store(true, .release);
        child.kill(io);
        if (wd_thread) |th| th.join();
    }

    var pi_rt = try reg.pi.PiAdapter.init(a, exe);
    defer pi_rt.deinit();

    if (child.stdin) |*in_f| {
        const cmd = try pi_rt.buildPromptCommandAlloc("t1", prompt);
        defer a.free(cmd);
        try executor.writeJsonLine(io, in_f, cmd);
    }

    const Ctx = struct { rt: *reg.pi.PiAdapter, collector: *TitleCollector };
    var pctx: Ctx = .{ .rt = &pi_rt, .collector = collector };
    var scanner: core.NdjsonScanner = .{};
    defer scanner.deinit(a);
    if (child.stdout) |*out_f| {
        var buf: [4096]u8 = undefined;
        while (!collector.completed and !collector.failed) {
            const n = out_f.readStreaming(io, &.{&buf}) catch break;
            if (n == 0) break;
            try scanner.feed(a, buf[0..n], &pctx, struct {
                fn onLine(ptr: *anyopaque, line: []const u8) void {
                    const c: *Ctx = @ptrCast(@alignCast(ptr));
                    const ts: core.TurnSink = .{ .ctx = c.collector, .emit_fn = TitleCollector.onEvent };
                    c.rt.handleEventLine(line, ts) catch {};
                }
            }.onLine);
        }
    }
    if (child.stdin) |*in_f| {
        in_f.close(io);
        child.stdin = null;
    }
}

fn runAgyTitle(a: Allocator, exe: []const u8, model: []const u8, cwd: []const u8, prompt: []const u8, collector: *TitleCollector) !void {
    const io = @import("../workspace/workspace.zig").sharedProcIo();

    var env = try executor.buildChildEnv(a);
    defer env.deinit();

    // Matches Go `backend/internal/runtime/agy/acp.go:90-92` 1:1
    var child = try std.process.spawn(io, .{
        .argv = &.{ exe, "acp", "--include-default-customizations=false" },
        .cwd = if (cwd.len > 0) .{ .path = cwd } else .inherit,
        .environ_map = &env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
        .create_no_window = true,
    });
    var wd: ?Watchdog = if (child.id) |pid| .{ .pid = pid, .timeout_ms = collector.timeout_ms } else null;
    const wd_thread = if (wd != null) (std.Thread.spawn(.{}, Watchdog.run, .{&wd.?}) catch null) else null;
    defer {
        if (wd != null) wd.?.done.store(true, .release);
        child.kill(io);
        if (wd_thread) |th| th.join();
    }

    var acp_rt = try reg.acp.AcpAdapter.init(a, exe);
    defer acp_rt.deinit();

    var stdin_f = child.stdin orelse return error.MissingStdin;
    var stdout_f = child.stdout orelse return error.MissingStdout;

    try executor.writeJsonLine(io, &stdin_f, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1,\"clientCapabilities\":{\"fs\":{\"readTextFile\":false,\"writeTextFile\":false},\"terminal\":false},\"clientInfo\":{\"name\":\"kephal\",\"title\":\"Kephal\"}}}");

    const State = struct {
        a: Allocator,
        io: std.Io,
        stdin_f: *std.Io.File,
        acp_rt: *reg.acp.AcpAdapter,
        model: []const u8,
        cwd: []const u8,
        prompt: []const u8,
        collector: *TitleCollector,
        phase: enum { wait_init, wait_session, wait_model, wait_prompt, done } = .wait_init,
        session_id: []u8 = &.{},

        fn sendPrompt(st: *@This()) void {
            const req = st.acp_rt.buildPromptRequestAlloc(5, st.session_id, st.prompt) catch return;
            defer st.a.free(req);
            st.phase = .wait_prompt;
            executor.writeJsonLine(st.io, st.stdin_f, req) catch {};
        }

        fn onLine(ptr: *anyopaque, line: []const u8) void {
            const st: *@This() = @ptrCast(@alignCast(ptr));
            const trimmed = std.mem.trim(u8, line, " \t\r\n");
            if (trimmed.len == 0 or trimmed[0] != '{') return;
            const parsed = std.json.parseFromSlice(std.json.Value, st.a, trimmed, .{}) catch return;
            defer parsed.deinit();
            if (parsed.value != .object) return;
            const obj = parsed.value.object;

            if (obj.get("method")) |mv| {
                if (mv == .string) {
                    // Strictly decline any tool/permission request in title role
                    if (std.mem.eql(u8, mv.string, "session/request_permission")) {
                        if (obj.get("id")) |id_v| {
                            const id_json = std.json.Stringify.valueAlloc(st.a, id_v, .{}) catch return;
                            defer st.a.free(id_json);
                            const reply = std.fmt.allocPrint(st.a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"outcome\":{{\"outcome\":\"cancelled\"}}}}}}", .{id_json}) catch return;
                            defer st.a.free(reply);
                            executor.writeJsonLine(st.io, st.stdin_f, reply) catch {};
                            return;
                        }
                    }
                    const turn_sink: core.TurnSink = .{ .ctx = st.collector, .emit_fn = TitleCollector.onEvent };
                    st.acp_rt.handleAcpLine(trimmed, turn_sink) catch {};
                    return;
                }
            }

            const id_val = obj.get("id") orelse return;
            if (st.phase == .wait_init and executor.jsonIdEquals(id_val, 1)) {
                if (executor.extractJsonErrorAlloc(st.a, obj)) |emsg| {
                    st.collector.failed = true;
                    st.collector.error_message = emsg;
                    st.phase = .done;
                    return;
                }
                st.phase = .wait_session;
                var rb: shared.json_raw.RawBuilder = .{};
                defer rb.deinit(st.a);
                var f = true;
                rb.beginObject(st.a) catch return;
                rb.fieldString(st.a, &f, "jsonrpc", "2.0") catch return;
                rb.fieldInt(st.a, &f, "id", @as(i64, 2)) catch return;
                rb.fieldString(st.a, &f, "method", "session/new") catch return;
                rb.fieldKey(st.a, &f, "params") catch return;
                var pf = true;
                rb.beginObject(st.a) catch return;
                rb.fieldString(st.a, &pf, "cwd", if (st.cwd.len > 0) st.cwd else "/tmp") catch return;
                rb.fieldRaw(st.a, &pf, "mcpServers", "[]") catch return;
                rb.endObject(st.a) catch return;
                rb.endObject(st.a) catch return;
                executor.writeJsonLine(st.io, st.stdin_f, rb.bytes()) catch {};
                return;
            }
            if (st.phase == .wait_session and executor.jsonIdEquals(id_val, 2)) {
                if (executor.extractJsonErrorAlloc(st.a, obj)) |emsg| {
                    st.collector.failed = true;
                    st.collector.error_message = emsg;
                    st.phase = .done;
                    return;
                }
                if (obj.get("result")) |rv| {
                    if (rv == .object) {
                        if (rv.object.get("sessionId")) |sv| {
                            if (sv == .string and sv.string.len > 0) st.session_id = st.a.dupe(u8, sv.string) catch &.{};
                        }
                    }
                }
                if (st.session_id.len == 0) {
                    st.collector.failed = true;
                    st.phase = .done;
                    return;
                }
                if (st.model.len > 0) {
                    var rb: shared.json_raw.RawBuilder = .{};
                    defer rb.deinit(st.a);
                    var f = true;
                    rb.beginObject(st.a) catch return;
                    rb.fieldString(st.a, &f, "jsonrpc", "2.0") catch return;
                    rb.fieldInt(st.a, &f, "id", @as(i64, 3)) catch return;
                    rb.fieldString(st.a, &f, "method", "session/set_config_option") catch return;
                    rb.fieldKey(st.a, &f, "params") catch return;
                    var pf = true;
                    rb.beginObject(st.a) catch return;
                    rb.fieldString(st.a, &pf, "sessionId", st.session_id) catch return;
                    rb.fieldString(st.a, &pf, "configId", "model") catch return;
                    rb.fieldString(st.a, &pf, "value", st.model) catch return;
                    rb.endObject(st.a) catch return;
                    rb.endObject(st.a) catch return;
                    st.phase = .wait_model;
                    executor.writeJsonLine(st.io, st.stdin_f, rb.bytes()) catch {};
                } else {
                    st.sendPrompt();
                }
                return;
            }
            if (st.phase == .wait_model and executor.jsonIdEquals(id_val, 3)) {
                st.sendPrompt();
                return;
            }
            if (st.phase == .wait_prompt and executor.jsonIdEquals(id_val, 5)) {
                if (executor.extractJsonErrorAlloc(st.a, obj)) |emsg| {
                    st.collector.failed = true;
                    st.collector.error_message = emsg;
                } else {
                    st.collector.completed = true;
                }
                st.phase = .done;
            }
        }
    };

    var st: State = .{
        .a = a,
        .io = io,
        .stdin_f = &stdin_f,
        .acp_rt = &acp_rt,
        .model = model,
        .cwd = cwd,
        .prompt = prompt,
        .collector = collector,
    };
    defer if (st.session_id.len > 0) a.free(st.session_id);

    var scanner: core.NdjsonScanner = .{};
    defer scanner.deinit(a);
    var buf: [4096]u8 = undefined;
    while (st.phase != .done) {
        const n = stdout_f.readStreaming(io, &.{&buf}) catch break;
        if (n == 0) break;
        try scanner.feed(a, buf[0..n], &st, State.onLine);
    }
    stdin_f.close(io);
    child.stdin = null;
}

// ── Unit Tests (1:1 parity with backend/internal/app/title_test.go) ──────────

test "pickFastTitleModel matches Go scoring and skips orchestrator models" {
    const models = [_]ModelEntry{
        .{ .id = "auto-orchestrator", .is_default = true },
        .{ .id = "gemini-2.5-pro", .is_default = false },
        .{ .id = "gemini-2.5-flash", .is_default = false },
        .{ .id = "gemini-2.5-flash-lite", .is_default = false },
    };
    try std.testing.expectEqualStrings("gemini-2.5-flash-lite", pickFastTitleModel(&models));

    const claude_models = [_]ModelEntry{
        .{ .id = "claude-opus-4-6", .is_default = true },
        .{ .id = "claude-sonnet-4-6", .is_default = false },
        .{ .id = "claude-haiku-4-5", .is_default = false },
    };
    try std.testing.expectEqualStrings("claude-haiku-4-5", pickFastTitleModel(&claude_models));

    const codex_models = [_]ModelEntry{
        .{ .id = "gpt-5.4", .is_default = true },
        .{ .id = "gpt-5.4-mini", .is_default = false },
    };
    try std.testing.expectEqualStrings("gpt-5.4-mini", pickFastTitleModel(&codex_models));
}

test "sanitizeGeneratedTitle matches Go unwrapping, prefix stripping, punctuation, and 48-rune truncation" {
    const a = std.testing.allocator;
    {
        const s = try sanitizeGeneratedTitleAlloc(a, "```\n**Title: 「修复标题生成逻辑。」**\nSecond line ignored");
        defer a.free(s);
        try std.testing.expectEqualStrings("修复标题生成逻辑", s);
    }
    {
        const s = try sanitizeGeneratedTitleAlloc(a, "\n\n  会话标题：  Fix   IPC   timeout!  ");
        defer a.free(s);
        try std.testing.expectEqualStrings("Fix IPC timeout", s);
    }
    {
        const s = try sanitizeGeneratedTitleAlloc(a, "> # - * Update   quota   popover navigation...");
        defer a.free(s);
        try std.testing.expectEqualStrings("Update quota popover navigation", s);
    }
    {
        // 50 Chinese characters -> truncated to 48 + "…"
        const fifty = "一二三四五六七八九十一二三四五六七八九十一二三四五六七八九十一二三四五六七八九十一二三四五六七八九十";
        const s = try sanitizeGeneratedTitleAlloc(a, fifty);
        defer a.free(s);
        try std.testing.expect(std.mem.endsWith(u8, s, "\xE2\x80\xA6"));
        const want = "一二三四五六七八九十一二三四五六七八九十一二三四五六七八九十一二三四五六七八九十一二三四五六七八\xE2\x80\xA6";
        try std.testing.expectEqualStrings(want, s);
    }
}

test "deriveSessionTitle matches Go UI 36-rune truncation and bullet stripping" {
    const a = std.testing.allocator;
    {
        const s = try deriveSessionTitleAlloc(a, "\n  # - Fix login redirect bug\nMore details", "Kephal");
        defer a.free(s);
        try std.testing.expectEqualStrings("Fix login redirect bug", s);
    }
    {
        const s = try deriveSessionTitleAlloc(a, "   \n  ", "Kephal");
        defer a.free(s);
        try std.testing.expectEqualStrings("Kephal", s);
    }
    {
        const forty = "一二三四五六七八九十一二三四五六七八九十一二三四五六七八九十一二三四五六七八九十";
        const s = try deriveSessionTitleAlloc(a, forty, "Kephal");
        defer a.free(s);
        try std.testing.expectEqualStrings("一二三四五六七八九十一二三四五六七八九十一二三四五六七八九十一二三四五六\xE2\x80\xA6", s);
    }
}

test "resolveTitleTarget respects settings override, probe fast model, and fallback chain" {
    const a = std.testing.allocator;
    const probe =
        \\{"codex":{"ID":"codex","Models":[{"ID":"gpt-5.4","IsDefault":true},{"ID":"gpt-5.4-mini"}]},"agy":{"ID":"agy","Models":[{"ID":"gemini-2.5-flash"}]}}
    ;
    // 1. Default settings -> follows thread runtime + picks fast mini model
    {
        const t = try resolveTitleTargetAlloc(a, "{\"settings\":{}}", probe, "codex", "gpt-5.4");
        defer t.deinit(a);
        try std.testing.expectEqualStrings("codex", t.runtime);
        try std.testing.expectEqualStrings("gpt-5.4-mini", t.model);
    }
    // 2. Explicit settings override -> picks configured runtime + model
    {
        const settings = "{\"settings\":{\"title_generator\":{\"runtime\":\"agy\",\"model\":\"gemini-2.5-flash\"}}}";
        const t = try resolveTitleTargetAlloc(a, settings, probe, "codex", "gpt-5.4");
        defer t.deinit(a);
        try std.testing.expectEqualStrings("agy", t.runtime);
        try std.testing.expectEqualStrings("gemini-2.5-flash", t.model);
    }
    // 3. Disabled flag parsed cleanly
    {
        const cfg = parseTitleGeneratorConfig(a, "{\"settings\":{\"title_generator\":{\"disabled\":true,\"runtime\":\"unknown\",\"model\":\"foo\"}}}");
        defer cfg.deinit(a);
        try std.testing.expect(!cfg.isEnabled());
        try std.testing.expectEqualStrings("", cfg.runtime);
        try std.testing.expectEqualStrings("", cfg.model);
    }
}
