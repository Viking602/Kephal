//! Launch previews for runtime adapters (Go agent.LaunchPreview).
//!
//! Go builds previews from the same args builders that execution uses, so the
//! preview never drifts from the real launch. The Zig executor builds argv inline,
//! so this module mirrors the executor's static launch flags for each runtime.
//! Keep both in sync when you change a launch flag in runtime/executor.zig.
//! Per-turn values (MCP bridge entries, profile dirs, resume ids, tokens) stay out
//! of the preview, like in Go.
const std = @import("std");
const shared = @import("shared");
const efforts = @import("effort.zig");
const pi_profile = @import("pi_profile.zig");
const Allocator = std.mem.Allocator;

/// Thread-level launch inputs. Empty fields fall back to the runtime config.
pub const Thread = struct {
    model: []const u8 = "",
    effort: []const u8 = "",
    permission_mode: []const u8 = "",
    service_tier: []const u8 = "",
    role: []const u8 = "",
};

/// Runtime config fields from settings.runtimes.<id> that affect the launch.
pub const Config = struct {
    executable: []const u8 = "",
    mode: []const u8 = "",
    model: []const u8 = "",
    effort: []const u8 = "",
    service_tier: []const u8 = "",
};

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

fn firstNonEmpty(a: []const u8, b: []const u8) []const u8 {
    const ta = trim(a);
    return if (ta.len > 0) ta else trim(b);
}

/// Strict parser for values entering via thread.create, thread.config and thread.mode.
/// Empty means no choice. The caller decides which default is appropriate.
pub fn parseMode(raw: []const u8) ?[]const u8 {
    const m = trim(raw);
    const eq = std.ascii.eqlIgnoreCase;
    if (m.len == 0) return "";
    if (eq(m, "full-access") or eq(m, "bypass") or eq(m, "bypasspermissions") or eq(m, "yolo")) return "full-access";
    if (eq(m, "approval-required") or eq(m, "default") or eq(m, "ask") or eq(m, "supervised") or eq(m, "plan")) return "approval-required";
    if (eq(m, "auto-accept-edits") or eq(m, "acceptedits") or eq(m, "accept-edits") or eq(m, "auto_edit")) return "auto-accept-edits";
    if (eq(m, "auto") or eq(m, "auto-review")) return "auto";
    return null;
}

/// Preserve the historical preview default for old threads and settings.
pub fn normalizeMode(raw: []const u8) []const u8 {
    const mode = parseMode(raw) orelse return "full-access";
    return if (mode.len == 0) "full-access" else mode;
}

/// Port of Go domain.EffectiveMode.
pub fn effectiveMode(thread_mode: []const u8, cfg_mode: []const u8) []const u8 {
    return normalizeMode(firstNonEmpty(thread_mode, cfg_mode));
}

pub fn normalizeEffort(raw: []const u8) []const u8 {
    return efforts.normalize(raw) orelse "";
}

/// Returns "fast", "ultrafast" or "" (standard).
pub fn normalizeTier(raw: []const u8) []const u8 {
    const t = trim(raw);
    if (std.ascii.eqlIgnoreCase(t, "fast") or std.ascii.eqlIgnoreCase(t, "priority")) return "fast";
    if (std.ascii.eqlIgnoreCase(t, "ultrafast")) return "ultrafast";
    return "";
}

/// Mirrors executor mapEffortToPiThinking (Go pi mapEffortToPiThinking).
fn piThinking(effort: []const u8) []const u8 {
    const e = trim(effort);
    if (e.len == 0) return "";
    const eq = std.ascii.eqlIgnoreCase;
    if (eq(e, "low")) return "low";
    if (eq(e, "medium")) return "medium";
    if (eq(e, "high")) return "high";
    if (eq(e, "xhigh")) return "xhigh";
    if (eq(e, "max") or eq(e, "ultra")) return "max";
    if (eq(e, "minimal")) return "minimal";
    if (eq(e, "off") or eq(e, "none")) return "off";
    return "";
}

/// Reads settings.runtimes.<id>. Accepts the settings object or the
/// {"settings":{...}} wrapper that the daemon stores.
pub fn configFromSettings(settings: ?std.json.Value, runtime_id: []const u8) Config {
    const root = settings orelse return .{};
    if (root != .object) return .{};
    const obj = if (root.object.get("settings")) |sv| (if (sv == .object) sv.object else root.object) else root.object;
    const rts = obj.get("runtimes") orelse return .{};
    if (rts != .object) return .{};
    const cv = rts.object.get(runtime_id) orelse return .{};
    if (cv != .object) return .{};
    const o = cv.object;
    return .{
        .executable = strField(o, "executable"),
        .mode = strField(o, "mode"),
        .model = strField(o, "model"),
        .effort = strField(o, "effort"),
        .service_tier = strField(o, "service_tier"),
    };
}

const strField = @import("shared").fields.trimmedString;

const Args = std.ArrayList([]const u8);

/// Port of Go runtime.quoteDisplayArg.
fn appendDisplayArg(a: Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    if (s.len == 0) return out.appendSlice(a, "\"\"");
    var needs = false;
    for (s) |c| {
        if (std.ascii.isWhitespace(c) or std.mem.indexOfScalar(u8, "\"'{}[]|&;<>()$", c) != null) {
            needs = true;
            break;
        }
    }
    if (!needs) return out.appendSlice(a, s);
    if (std.mem.indexOfScalar(u8, s, '\'') == null and std.mem.indexOfScalar(u8, s, '\\') == null) {
        try out.append(a, '\'');
        try out.appendSlice(a, s);
        return out.append(a, '\'');
    }
    try out.append(a, '"');
    for (s) |c| {
        if (c == '"') try out.append(a, '\\');
        try out.append(a, c);
    }
    try out.append(a, '"');
}

/// Port of Go runtime.FormatCommand.
pub fn formatCommandAlloc(a: Allocator, exe: []const u8, args: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var first = true;
    if (exe.len > 0) {
        try appendDisplayArg(a, &out, exe);
        first = false;
    }
    for (args) |arg| {
        if (!first) try out.append(a, ' ');
        first = false;
        try appendDisplayArg(a, &out, arg);
    }
    return out.toOwnedSlice(a);
}

pub fn isDimAppServerPath(path: []const u8) bool {
    var base = std.fs.path.basename(path);
    if (std.ascii.endsWithIgnoreCase(base, ".exe")) base = base[0 .. base.len - 4];
    return std.ascii.eqlIgnoreCase(base, "dim-app-server");
}

/// Builds the Go agent.LaunchPreview JSON for one runtime. resolved_path is the
/// probed executable path ("" when unknown). Unknown runtimes get the Go
/// PreviewRuntime default: executable and mode only.
pub fn previewJsonAlloc(a: Allocator, runtime_id: []const u8, t: Thread, cfg: Config, resolved_path: []const u8) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const ar = arena_state.allocator();

    const mode = effectiveMode(t.permission_mode, cfg.mode);
    const model = firstNonEmpty(t.model, cfg.model);
    const raw_effort = firstNonEmpty(t.effort, efforts.inherited(cfg.model, model, cfg.effort));
    const effort = efforts.forRuntime(runtime_id, normalizeEffort(raw_effort));
    const tier = normalizeTier(firstNonEmpty(t.service_tier, cfg.service_tier));
    const role = trim(t.role);
    const full = std.mem.eql(u8, mode, "full-access");
    var exe: []const u8 = if (trim(cfg.executable).len > 0) trim(cfg.executable) else defaultCommand(runtime_id);

    var args: Args = .empty;
    var params: shared.json_raw.RawBuilder = .{};
    var pf = true;
    try params.beginObject(ar);
    var known = true;

    if (std.mem.eql(u8, runtime_id, "codex")) {
        // executor runCodexLive argv; it treats "auto" like full access.
        try args.appendSlice(ar, &.{ "app-server", "--listen", "stdio://" });
        const codex_full = full or std.mem.eql(u8, mode, "auto");
        if (codex_full) try args.appendSlice(ar, &.{ "-c", "approval_policy=never", "-c", "sandbox_mode=danger-full-access" });
        if (effort.len > 0) try args.appendSlice(ar, &.{ "-c", try std.fmt.allocPrint(ar, "model_reasoning_effort={s}", .{effort}) });
        try args.appendSlice(ar, &.{ "-c", "model_reasoning_summary=detailed" });
        if (std.mem.eql(u8, tier, "fast")) try args.appendSlice(ar, &.{ "-c", "features.fast_mode=true", "-c", "service_tier=fast" });
        if (std.mem.eql(u8, tier, "ultrafast")) try args.appendSlice(ar, &.{ "-c", "features.ultrafast_mode=true", "-c", "service_tier=ultrafast" });
        // thread/start + turn/start params (executor sendThreadOpen/sendTurnStart).
        if (model.len > 0) try params.fieldString(ar, &pf, "model", model);
        if (codex_full) {
            try params.fieldString(ar, &pf, "approvalPolicy", "never");
            try params.fieldString(ar, &pf, "sandbox", "danger-full-access");
        }
        if (effort.len > 0) try params.fieldString(ar, &pf, "effort", effort);
        try params.fieldString(ar, &pf, "summary", "detailed");
        if (tier.len > 0) try params.fieldString(ar, &pf, "serviceTier", tier);
    } else if (std.mem.eql(u8, runtime_id, "claude")) {
        // executor runClaudeLive argv; permission flags follow Go claude.PermissionArgs.
        try args.appendSlice(ar, &.{ "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--include-partial-messages" });
        if (full) {
            try args.appendSlice(ar, &.{ "--permission-mode", "bypassPermissions", "--dangerously-skip-permissions" });
        } else if (std.mem.eql(u8, mode, "auto-accept-edits")) {
            try args.appendSlice(ar, &.{ "--permission-mode", "acceptEdits" });
        } else if (std.mem.eql(u8, mode, "auto")) {
            try args.appendSlice(ar, &.{ "--permission-mode", "auto" });
        } else {
            try args.appendSlice(ar, &.{ "--permission-mode", "plan" });
        }
        if (model.len > 0) try args.appendSlice(ar, &.{ "--model", model });
        if (effort.len > 0) try args.appendSlice(ar, &.{ "--effort", effort });
    } else if (std.mem.eql(u8, runtime_id, "agy")) {
        // executor runAgyLive argv; session config follows Go desiredACPConfig.
        try args.append(ar, "acp");
        if (full) try args.append(ar, "--dangerously-skip-permissions");
        try params.fieldString(ar, &pf, "protocol", "acp");
        if (model.len > 0) try params.fieldString(ar, &pf, "model", model);
        if (effort.len > 0) try params.fieldString(ar, &pf, "thought_level", effort);
        const acp_mode: []const u8 = if (std.mem.eql(u8, mode, "auto"))
            "auto"
        else if (std.mem.eql(u8, mode, "auto-accept-edits"))
            "accept-edits"
        else if (std.mem.eql(u8, mode, "approval-required"))
            "default"
        else
            "";
        if (acp_mode.len > 0) try params.fieldString(ar, &pf, "mode", acp_mode);
    } else if (std.mem.eql(u8, runtime_id, "pi")) {
        // executor runPiLive argv; RPC params follow Go pi Preview.
        try args.appendSlice(ar, &pi_profile.rpc_args);
        try args.appendSlice(ar, &pi_profile.mcp_args);
        const thinking = piThinking(effort);
        if (model.len > 0) try args.appendSlice(ar, &.{ "--model", model });
        if (thinking.len > 0) try args.appendSlice(ar, &.{ "--thinking", thinking });
        try params.fieldString(ar, &pf, "protocol", "pi-rpc");
        if (model.len > 0) try params.fieldString(ar, &pf, "model", model);
        if (thinking.len > 0) try params.fieldString(ar, &pf, "thinkingLevel", thinking);
        if (tier.len > 0) try params.fieldString(ar, &pf, "serviceTier", tier);
        try params.fieldString(ar, &pf, "permissionMode", mode);
    } else if (std.mem.eql(u8, runtime_id, "dim")) {
        // Port of Go dim Adapter.Preview (internal/runtime/dim/probe.go).
        if (resolved_path.len > 0) exe = resolved_path;
        if (resolved_path.len == 0 or !isDimAppServerPath(resolved_path)) try args.append(ar, "app-server");
        try args.appendSlice(ar, &.{ "--no-ws", "--product-home", "<kephal-dim-home>" });
        try params.fieldInt(ar, &pf, "protocolVersion", @as(i64, 4));
        try params.fieldKey(ar, &pf, "permissionPolicy");
        try params.appendRaw(ar, "{\"preset\":");
        try params.appendQuoted(ar, dimPermissionPreset(role, mode));
        try params.appendRaw(ar, "}");
        if (model.len > 0) {
            try params.fieldKey(ar, &pf, "model");
            var mf = true;
            try params.beginObject(ar);
            if (std.mem.indexOfScalar(u8, model, '/')) |slash| {
                if (slash > 0 and slash + 1 < model.len) {
                    try params.fieldString(ar, &mf, "provider", model[0..slash]);
                    try params.fieldString(ar, &mf, "modelId", model[slash + 1 ..]);
                } else try params.fieldString(ar, &mf, "modelId", model);
            } else try params.fieldString(ar, &mf, "modelId", model);
            try params.endObject(ar);
        }
        const dim_effort: []const u8 = if (std.mem.eql(u8, effort, "ultra")) "max" else effort;
        const wire_tier: []const u8 = if (std.mem.eql(u8, tier, "fast")) "priority" else tier;
        if (dim_effort.len > 0 or wire_tier.len > 0) {
            try params.fieldKey(ar, &pf, "modelPreferences");
            var mp = true;
            try params.beginObject(ar);
            if (dim_effort.len > 0) try params.fieldString(ar, &mp, "reasoningEffort", dim_effort);
            if (wire_tier.len > 0) try params.fieldString(ar, &mp, "serviceTier", wire_tier);
            try params.endObject(ar);
        }
    } else if (std.mem.eql(u8, runtime_id, "opencode")) {
        // executor runOpenCodeLive argv.
        try args.appendSlice(ar, &.{ "serve", "--hostname", "127.0.0.1", "--port", "0" });
    } else {
        known = false;
    }
    try params.endObject(ar);

    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    var f = true;
    try rb.beginObject(a);
    try rb.fieldString(a, &f, "executable", exe);
    if (!known) {
        try rb.fieldString(a, &f, "mode", mode);
        try rb.endObject(a);
        return rb.buf.toOwnedSlice(a);
    }
    if (resolved_path.len > 0) try rb.fieldString(a, &f, "resolved_path", resolved_path);
    try rb.fieldKey(a, &f, "args");
    try rb.beginArray(a);
    for (args.items, 0..) |arg, i| {
        if (i > 0) try rb.appendByte(a, ',');
        try rb.appendQuoted(a, arg);
    }
    try rb.endArray(a);
    const cmdline = try formatCommandAlloc(ar, exe, args.items);
    try rb.fieldString(a, &f, "command_line", cmdline);
    if (params.bytes().len > 2) try rb.fieldRaw(a, &f, "rpc_params", params.bytes());
    try rb.fieldString(a, &f, "mode", mode);
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

/// Default command name per runtime (Go adapter commandName without config).
pub fn defaultCommand(runtime_id: []const u8) []const u8 {
    if (std.mem.eql(u8, runtime_id, "dim")) return "dimcode";
    return runtime_id;
}

/// Port of Go dim mapPermissionPreset.
pub fn dimPermissionPreset(role: []const u8, mode: []const u8) []const u8 {
    const r = trim(role);
    const ro_roles = [_][]const u8{ "title", "reviewer", "subagent-readonly", "dag-node-readonly" };
    for (ro_roles) |x| if (std.ascii.eqlIgnoreCase(r, x)) return "read-only";
    const m = normalizeMode(mode);
    if (std.mem.eql(u8, m, "approval-required")) return "read-only";
    if (std.mem.eql(u8, m, "full-access")) return "full-access";
    return "workspace-write";
}

/// Builds the Go SettingsState.previews map: one launch preview per runtime id.
/// settings_json is the settings (or {"settings":...} wrapper) JSON. probe_json
/// is the probe cache map; its Path gives resolved_path.
pub fn previewsMapJsonAlloc(a: Allocator, ids: []const []const u8, settings_json: []const u8, probe_json: []const u8) ![]u8 {
    var settings = std.json.parseFromSlice(std.json.Value, a, if (settings_json.len >= 2) settings_json else "{}", .{}) catch null;
    defer if (settings) |*s| s.deinit();
    var probe = std.json.parseFromSlice(std.json.Value, a, if (probe_json.len >= 2) probe_json else "{}", .{}) catch null;
    defer if (probe) |*p| p.deinit();

    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    var f = true;
    try rb.beginObject(a);
    for (ids) |id| {
        const cfg = configFromSettings(if (settings) |s| s.value else null, id);
        var path: []const u8 = "";
        if (probe) |p| if (p.value == .object) if (p.value.object.get(id)) |e| if (e == .object) {
            if (e.object.get("Path")) |pv| if (pv == .string) {
                path = pv.string;
            };
        };
        // Go settingsState passes Thread{Runtime: id, PermissionMode: cfg.Mode}.
        const one = try previewJsonAlloc(a, id, .{ .permission_mode = cfg.mode }, cfg, path);
        defer a.free(one);
        try rb.fieldRaw(a, &f, id, one);
    }
    try rb.endObject(a);
    return rb.buf.toOwnedSlice(a);
}

test "formatCommandAlloc quotes like Go FormatCommand" {
    const a = std.testing.allocator;
    const s = try formatCommandAlloc(a, "codex", &.{ "app-server", "--listen", "stdio://", "", "a b", "it's" });
    defer a.free(s);
    try std.testing.expectEqualStrings("codex app-server --listen stdio:// \"\" 'a b' \"it's\"", s);
}

test "effectiveMode prefers thread mode and normalizes aliases" {
    try std.testing.expectEqualStrings("full-access", effectiveMode("", ""));
    try std.testing.expectEqualStrings("auto-accept-edits", effectiveMode("", "acceptEdits"));
    try std.testing.expectEqualStrings("approval-required", effectiveMode("plan", "yolo"));
}

test "codex preview mirrors executor argv and turn params" {
    const a = std.testing.allocator;
    const js = try previewJsonAlloc(a, "codex", .{ .model = "gpt-5", .effort = "high", .service_tier = "fast" }, .{ .executable = "/opt/codex" }, "/opt/codex");
    defer a.free(js);
    var p = try std.json.parseFromSlice(std.json.Value, a, js, .{});
    defer p.deinit();
    const o = p.value.object;
    try std.testing.expectEqualStrings("/opt/codex", o.get("executable").?.string);
    try std.testing.expectEqualStrings("full-access", o.get("mode").?.string);
    try std.testing.expectEqualStrings(
        "/opt/codex app-server --listen stdio:// -c approval_policy=never -c sandbox_mode=danger-full-access -c model_reasoning_effort=high -c model_reasoning_summary=detailed -c features.fast_mode=true -c service_tier=fast",
        o.get("command_line").?.string,
    );
    const rp = o.get("rpc_params").?.object;
    try std.testing.expectEqualStrings("gpt-5", rp.get("model").?.string);
    try std.testing.expectEqualStrings("fast", rp.get("serviceTier").?.string);
}

test "persistent is passed to Codex only and never inherited by another model" {
    const a = std.testing.allocator;
    const cfg: Config = .{ .model = "gpt-6.3-astra", .effort = " Persistent " };
    const js = try previewJsonAlloc(a, "codex", .{}, cfg, "");
    defer a.free(js);
    const p = try std.json.parseFromSlice(std.json.Value, a, js, .{});
    defer p.deinit();
    const o = p.value.object;
    try std.testing.expectEqualStrings("persistent", o.get("rpc_params").?.object.get("effort").?.string);
    try std.testing.expect(std.mem.indexOf(u8, o.get("command_line").?.string, "model_reasoning_effort=persistent") != null);
    for ([_][]const u8{ "codex", "dim", "pi", "claude", "agy", "opencode" }) |rt| {
        const thread: Thread = if (std.mem.eql(u8, rt, "codex")) .{ .model = "gpt-6.2-astra" } else .{ .effort = "persistent" };
        const other = try previewJsonAlloc(a, rt, thread, cfg, "");
        defer a.free(other);
        try std.testing.expect(std.mem.indexOf(u8, other, "persistent") == null);
    }
}

test "claude preview maps permission modes" {
    const a = std.testing.allocator;
    const js = try previewJsonAlloc(a, "claude", .{ .permission_mode = "auto-accept-edits", .model = "opus" }, .{}, "");
    defer a.free(js);
    var p = try std.json.parseFromSlice(std.json.Value, a, js, .{});
    defer p.deinit();
    try std.testing.expectEqualStrings(
        "claude -p --input-format stream-json --output-format stream-json --verbose --include-partial-messages --permission-mode acceptEdits --model opus",
        p.value.object.get("command_line").?.string,
    );
    try std.testing.expect(p.value.object.get("rpc_params") == null);
    try std.testing.expect(p.value.object.get("resolved_path") == null);
}

test "agy and pi previews carry session params" {
    const a = std.testing.allocator;
    const agy = try previewJsonAlloc(a, "agy", .{ .model = "gemini-3", .effort = "high", .permission_mode = "plan" }, .{}, "");
    defer a.free(agy);
    var pa = try std.json.parseFromSlice(std.json.Value, a, agy, .{});
    defer pa.deinit();
    try std.testing.expectEqualStrings("agy acp", pa.value.object.get("command_line").?.string);
    const ap = pa.value.object.get("rpc_params").?.object;
    try std.testing.expectEqualStrings("acp", ap.get("protocol").?.string);
    try std.testing.expectEqualStrings("high", ap.get("thought_level").?.string);
    try std.testing.expectEqualStrings("default", ap.get("mode").?.string);

    const pi = try previewJsonAlloc(a, "pi", .{ .effort = "ultra" }, .{ .model = "openai/gpt-5" }, "");
    defer a.free(pi);
    var pp = try std.json.parseFromSlice(std.json.Value, a, pi, .{});
    defer pp.deinit();
    try std.testing.expectEqualStrings(
        "pi --mode rpc --no-extensions --no-themes --no-prompt-templates --no-approve -e builtin:mcp --model openai/gpt-5 --thinking max",
        pp.value.object.get("command_line").?.string,
    );
    try std.testing.expectEqualStrings("pi-rpc", pp.value.object.get("rpc_params").?.object.get("protocol").?.string);
}

test "dim preview follows Go dim Adapter.Preview" {
    const a = std.testing.allocator;
    const js = try previewJsonAlloc(a, "dim", .{ .model = "openai-codex/gpt-6.2-sol", .service_tier = "ultrafast", .effort = "high" }, .{}, "");
    defer a.free(js);
    var p = try std.json.parseFromSlice(std.json.Value, a, js, .{});
    defer p.deinit();
    const o = p.value.object;
    try std.testing.expectEqualStrings("dimcode app-server --no-ws --product-home '<kephal-dim-home>'", o.get("command_line").?.string);
    const rp = o.get("rpc_params").?.object;
    try std.testing.expectEqual(@as(i64, 4), rp.get("protocolVersion").?.integer);
    try std.testing.expectEqualStrings("full-access", rp.get("permissionPolicy").?.object.get("preset").?.string);
    try std.testing.expectEqualStrings("openai-codex", rp.get("model").?.object.get("provider").?.string);
    try std.testing.expectEqualStrings("gpt-6.2-sol", rp.get("model").?.object.get("modelId").?.string);
    try std.testing.expectEqualStrings("ultrafast", rp.get("modelPreferences").?.object.get("serviceTier").?.string);

    const direct = try previewJsonAlloc(a, "dim", .{ .role = "title" }, .{}, "/opt/dim/dim-app-server");
    defer a.free(direct);
    var pd = try std.json.parseFromSlice(std.json.Value, a, direct, .{});
    defer pd.deinit();
    try std.testing.expectEqualStrings("/opt/dim/dim-app-server --no-ws --product-home '<kephal-dim-home>'", pd.value.object.get("command_line").?.string);
    try std.testing.expectEqualStrings("read-only", pd.value.object.get("rpc_params").?.object.get("permissionPolicy").?.object.get("preset").?.string);
}

test "previewsMapJsonAlloc reads runtime config and probe paths" {
    const a = std.testing.allocator;
    const settings =
        \\{"settings":{"runtimes":{"claude":{"mode":"plan","executable":"/x/claude"}}},"data_dir":"/d"}
    ;
    const probe =
        \\{"codex":{"Path":"/usr/bin/codex"}}
    ;
    const js = try previewsMapJsonAlloc(a, &.{ "claude", "codex", "other" }, settings, probe);
    defer a.free(js);
    var p = try std.json.parseFromSlice(std.json.Value, a, js, .{});
    defer p.deinit();
    const cl = p.value.object.get("claude").?.object;
    try std.testing.expectEqualStrings("/x/claude", cl.get("executable").?.string);
    try std.testing.expectEqualStrings("approval-required", cl.get("mode").?.string);
    try std.testing.expectEqualStrings("/usr/bin/codex", p.value.object.get("codex").?.object.get("resolved_path").?.string);
    const other = p.value.object.get("other").?.object;
    try std.testing.expectEqualStrings("other", other.get("executable").?.string);
    try std.testing.expect(other.get("command_line") == null);
}
