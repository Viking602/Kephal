//! `kephal hook-shim`: run one shell hook for an agent CLI (Claude Code, Codex, AGY, Pi, DimCode).
//! The hook gets the agent's hook JSON on stdin and KEPHAL_* environment variables.
//! Exit 0 allows and exit 2 blocks (reason on stderr). AGY gets a JSON decision on stdout.
//! Go reference: internal/cli/commands.go runHookShim, internal/extensions/hooks.go RunHookShim.
const std = @import("std");
const builtin = @import("builtin");
const cli = @import("registry.zig");
const args = @import("args.zig");
const gojson = @import("gojson.zig");
const ext = @import("../ext/ext.zig");
const proc = @import("../ext/proc.zig");
const Allocator = std.mem.Allocator;
const Flag = args.Flag;

pub const commands = [_]cli.Command{
    .{ .command = "hook-shim", .run = run },
};

pub const subs = [_]args.Sub{
    .{ .path = "hook-shim", .flags = &hook_shim_flags, .run = cmdShim, .args = "-- <shell command>", .max_args = std.math.maxInt(usize), .errors = .go_flag, .usage = usage, .interspersed = false, .go_help = true, .help = "Run a shell hook with the Kephal hook protocol." },
};

pub const hook_shim_flags = [_]Flag{
    .{ .flag = "--runtime", .value = true },
    .{ .flag = "--event", .value = true },
    .{ .flag = "--id", .value = true },
    .{ .flag = "--cwd", .value = true },
    .{ .flag = "--timeout", .value = true },
    .{ .flag = "--plugin-dir", .value = true },
    .{ .flag = "--handler", .value = true },
    .{ .flag = "--data-dir", .value = true },
};

/// Go flag.PrintDefaults of the hook-shim flag set.
const usage =
    "Usage of hook-shim:\n" ++
    "  -cwd string\n" ++
    "    \toptional working directory\n" ++
    "  -data-dir string\n" ++
    "    \toptional Kephal data directory for plugin KV/data\n" ++
    "  -event string\n" ++
    "    \tcanonical hook event name\n" ++
    "  -handler string\n" ++
    "    \toptional exported JS/TS handler name\n" ++
    "  -id string\n" ++
    "    \thook id\n" ++
    "  -plugin-dir string\n" ++
    "    \toptional moejs script plugin root directory\n" ++
    "  -runtime string\n" ++
    "    \tagent runtime id (claude, codex, agy, pi, dim)\n" ++
    "  -timeout int\n" ++
    "    \thook timeout in seconds (default 30)";

/// Go maxHookPayloadBytes: PostToolUse payloads carry whole tool results.
const max_payload = 64 << 20;

fn run(ctx: *const cli.Ctx) anyerror!u8 {
    return args.runSub(ctx, subs[0], ctx.args);
}

fn cmdShim(c: *args.Call) anyerror!u8 {
    const p = &c.p;
    var timeout_sec: i64 = 30;
    if (p.has("--timeout")) {
        const raw = p.get("--timeout");
        timeout_sec = std.fmt.parseInt(i64, raw, 0) catch {
            try c.err.print("invalid value \"{s}\" for flag -timeout: parse error\n{s}\n", .{ raw, usage });
            return args.exit_error;
        };
    }
    const plugin_dir = std.mem.trim(u8, p.get("--plugin-dir"), " \t\r\n");
    const handler = std.mem.trim(u8, p.get("--handler"), " \t\r\n");
    const shell_cmd = std.mem.trim(u8, try std.mem.join(c.a, " ", p.positionals.items), " \t\r\n");
    if (plugin_dir.len == 0 or handler.len == 0) {
        if (shell_cmd.len == 0) {
            try c.err.writeAll("hook-shim: missing shell command after --\n");
            return args.exit_error;
        }
    }
    const payload = try readStdin(c.a, max_payload);
    const shim: Shim = .{
        .runtime = p.get("--runtime"),
        .event = p.get("--event"),
        .id = p.get("--id"),
        .cwd = p.get("--cwd"),
        .timeout_sec = timeout_sec,
        .command = shell_cmd,
        .payload = payload,
        .script_plugin = plugin_dir.len > 0 and handler.len > 0,
    };
    return runShim(c.a, shim, envVar, c.out, c.err);
}

fn envVar(name: [:0]const u8) []const u8 {
    return args.env(name);
}

/// Reads stdin up to limit bytes. Like Go io.LimitReader, more input is cut, not an error.
fn readStdin(a: Allocator, limit: usize) ![]u8 {
    var buf: [64 * 1024]u8 = undefined;
    var r = std.Io.File.stdin().readerStreaming(args.io(), &buf);
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(a);
    r.interface.appendRemaining(a, &list, .limited(limit)) catch |e| switch (e) {
        error.StreamTooLong => {},
        error.ReadFailed => {},
        else => |x| return x,
    };
    return list.toOwnedSlice(a);
}

pub const Getenv = *const fn (name: [:0]const u8) []const u8;

pub const Shim = struct {
    runtime: []const u8,
    event: []const u8,
    id: []const u8 = "",
    cwd: []const u8 = "",
    timeout_sec: i64 = 30,
    /// Shell command, run with sh -c (cmd /c on Windows).
    command: []const u8,
    /// Hook JSON from the agent CLI.
    payload: []const u8 = "",
    /// --plugin-dir and --handler select a JS/TS script plugin hook (Go moejs).
    script_plugin: bool = false,
};

/// The Zig build has no JS engine. The daemon removed script plugins (PluginsRemoved).
const script_plugin_error = "hook-shim: script plugin hooks were removed; configure the hook as a shell command";

/// Runs the hook and writes the reply in the protocol of the runtime. Returns the exit code.
pub fn runShim(a: Allocator, s: Shim, getenv: Getenv, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    const rt = try std.ascii.allocLowerString(a, std.mem.trim(u8, s.runtime, " \t\r\n"));
    const ev = ext.normalizeHookEvent(s.event);
    if (s.script_plugin) return respond(a, rt, ev, s.id, 1, "", script_plugin_error, out, err);

    var timeout_sec = s.timeout_sec;
    if (timeout_sec <= 0 or timeout_sec > 600) timeout_sec = 30;
    const raw = try augmentPayloadExtra(a, s.payload, rt, getenv);
    const meta = payloadMeta(a, raw);
    var cwd = std.mem.trim(u8, s.cwd, " \t\r\n");
    if (cwd.len == 0) cwd = meta.cwd;
    const run_cwd = if (cwd.len > 0 and ext.isDirPath(args.io(), cwd)) cwd else "";

    const argv: []const []const u8 = if (builtin.os.tag == .windows) &.{ "cmd", "/c", s.command } else &.{ "/bin/sh", "-c", s.command };
    const res = proc.run(a, .{
        .argv = argv,
        .cwd = run_cwd,
        .env = &.{
            .{ .key = "KEPHAL_RUNTIME", .val = rt },
            .{ .key = "KEPHAL_HOOK_EVENT", .val = ev },
            .{ .key = "KEPHAL_HOOK_ID", .val = s.id },
            .{ .key = "KEPHAL_TOOL_NAME", .val = meta.tool_name },
            .{ .key = "KEPHAL_CWD", .val = cwd },
            .{ .key = "KEPHAL_PAYLOAD_JSON", .val = std.mem.trim(u8, raw, " \t\r\n") },
        },
        .stdin = raw,
        .timeout_ms = timeout_sec * 1000,
        .max_output = max_payload,
    }) catch |e| return respond(a, rt, ev, s.id, 1, "", @errorName(e), out, err);
    return respond(a, rt, ev, s.id, res.exit_code, std.mem.trim(u8, res.stdout, " \t\r\n"), std.mem.trim(u8, res.stderr, " \t\r\n"), out, err);
}

/// Go writeHookShimResponse: exit 2 blocks with the reason on stderr; exit 0 allows.
/// AGY wants JSON on stdout and exit 0 in every case.
fn respond(a: Allocator, rt: []const u8, ev: []const u8, hook_id: []const u8, exit_code: i32, out_str: []const u8, err_str: []const u8, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    if (std.mem.eql(u8, rt, "agy")) {
        if (exit_code == 2) {
            var reason = err_str;
            if (reason.len == 0) reason = out_str;
            if (reason.len == 0) reason = try std.fmt.allocPrint(a, "Blocked by Kephal hook {s}", .{hook_id});
            try out.writeAll("{\"decision\":\"deny\",\"reason\":");
            try gojson.writeString(out, reason);
            try out.writeAll("}\n");
            return 0;
        }
        if (std.mem.startsWith(u8, out_str, "{") and try std.json.validate(a, out_str)) {
            try out.print("{s}\n", .{out_str});
            return 0;
        }
        if (std.mem.eql(u8, ev, "PreToolUse")) {
            try out.writeAll("{\"decision\":\"allow\"}\n");
            return 0;
        }
        try out.writeAll("{}\n");
        return 0;
    }
    if (out_str.len > 0) try out.print("{s}\n", .{out_str});
    if (err_str.len > 0) try err.print("{s}\n", .{err_str});
    // Go os.Exit keeps the low 8 bits: -1 (killed or timed out) exits with 255.
    return @truncate(@as(u32, @bitCast(exit_code)));
}

const Meta = struct { tool_name: []const u8 = "", cwd: []const u8 = "" };

/// Go extractHookPayloadMeta: tool name and working directory of the hook payload.
fn payloadMeta(a: Allocator, raw: []const u8) Meta {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{ .duplicate_field_behavior = .use_last }) catch return .{};
    if (parsed != .object) return .{};
    const o = parsed.object;
    var m: Meta = .{};
    if (o.get("cwd")) |v| if (v == .string) {
        m.cwd = std.mem.trim(u8, v.string, " \t\r\n");
    };
    if (m.cwd.len == 0) if (o.get("workspacePaths")) |v| if (v == .array and v.array.items.len > 0 and v.array.items[0] == .string) {
        m.cwd = std.mem.trim(u8, v.array.items[0].string, " \t\r\n");
    };
    for ([_][]const u8{ "tool_name", "toolName" }) |k| {
        if (o.get(k)) |v| if (v == .string and std.mem.trim(u8, v.string, " \t\r\n").len > 0) {
            m.tool_name = std.mem.trim(u8, v.string, " \t\r\n");
            break;
        };
    }
    if (m.tool_name.len == 0) if (o.get("toolCall")) |tc| if (tc == .object) if (tc.object.get("name")) |v| if (v == .string) {
        m.tool_name = std.mem.trim(u8, v.string, " \t\r\n");
    };
    return m;
}

/// Go AugmentHookPayloadExtra: when the agent runs as a DAG node, add a top-level
/// "extra" object with KEPHAL_DAG_EXTRA_JSON keys, "kephal_runtime" and "kephal_dag".
/// The payload stays as it is when no KEPHAL_DAG_* variable is set, when it is not a
/// JSON object, or when its own "extra" is not an object. Keys of the agent's own
/// "extra" object win over Kephal's.
pub fn augmentPayloadExtra(a: Allocator, raw: []const u8, rt: []const u8, getenv: Getenv) ![]const u8 {
    var extra: std.json.ObjectMap = .empty;
    const ej = std.mem.trim(u8, getenv("KEPHAL_DAG_EXTRA_JSON"), " \t\r\n");
    if (ej.len > 0) {
        if (std.json.parseFromSliceLeaky(std.json.Value, a, ej, .{ .duplicate_field_behavior = .use_last })) |v| {
            if (v == .object) {
                var it = v.object.iterator();
                while (it.next()) |kv| try extra.put(a, kv.key_ptr.*, kv.value_ptr.*);
            }
        } else |_| {}
    }
    var dag: std.json.ObjectMap = .empty;
    const dag_env = [_]struct { []const u8, [:0]const u8 }{
        .{ "run_id", "KEPHAL_DAG_RUN_ID" },       .{ "flow_id", "KEPHAL_DAG_FLOW_ID" },
        .{ "node_id", "KEPHAL_DAG_NODE_ID" },     .{ "attempt", "KEPHAL_DAG_ATTEMPT" },
        .{ "iteration", "KEPHAL_DAG_ITERATION" },
    };
    for (dag_env) |kv| {
        const v = std.mem.trim(u8, getenv(kv[1]), " \t\r\n");
        if (v.len == 0) continue;
        if (std.mem.eql(u8, kv[0], "attempt") or std.mem.eql(u8, kv[0], "iteration")) {
            if (std.fmt.parseInt(i64, v, 10)) |n| {
                try dag.put(a, kv[0], .{ .integer = n });
                continue;
            } else |_| {}
        }
        try dag.put(a, kv[0], .{ .string = v });
    }
    if (extra.count() == 0 and dag.count() == 0) return raw;
    if (dag.count() > 0) try extra.put(a, "kephal_dag", .{ .object = dag });
    const rt_trim = std.mem.trim(u8, rt, " \t\r\n");
    if (rt_trim.len > 0) try extra.put(a, "kephal_runtime", .{ .string = rt_trim });

    var trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) trimmed = "{}";
    if (trimmed[0] != '{') return raw;
    const members = objectMembers(a, trimmed) catch return raw;

    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    const existing = for (members) |m| {
        if (std.mem.eql(u8, m.key, "extra")) break m.value;
    } else null;
    if (existing) |agent_raw| {
        // Go re-marshals the payload as map[string]json.RawMessage: sorted keys, compact values.
        const agent_members = objectMembers(a, agent_raw) catch return raw;
        var merged: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
        var it = extra.iterator();
        while (it.next()) |kv| {
            var vb: std.Io.Writer.Allocating = .init(a);
            try gojson.writeValue(a, &vb.writer, kv.value_ptr.*);
            try merged.put(a, kv.key_ptr.*, vb.written());
        }
        for (agent_members) |m| try merged.put(a, m.key, m.value);
        var extra_buf: std.Io.Writer.Allocating = .init(a);
        try writeRawObject(a, &extra_buf.writer, merged);
        var top: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
        for (members) |m| try top.put(a, m.key, m.value);
        try top.put(a, "extra", extra_buf.written());
        try writeRawObject(a, w, top);
        return out.written();
    }
    // Splice "extra" in before the closing brace, so every original byte stays.
    const body = std.mem.trim(u8, trimmed[1 .. trimmed.len - 1], " \t\r\n");
    try w.writeByte('{');
    if (body.len > 0) {
        try w.writeAll(body);
        try w.writeByte(',');
    }
    try w.writeAll("\"extra\":");
    try gojson.writeValue(a, w, .{ .object = extra });
    try w.writeByte('}');
    return out.written();
}

/// Go json.Marshal of a map[string]json.RawMessage.
fn writeRawObject(a: Allocator, w: *std.Io.Writer, m: std.StringArrayHashMapUnmanaged([]const u8)) !void {
    const keys = try a.dupe([]const u8, m.keys());
    std.mem.sort([]const u8, keys, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    try w.writeByte('{');
    for (keys, 0..) |k, i| {
        if (i > 0) try w.writeByte(',');
        try gojson.writeString(w, k);
        try w.writeByte(':');
        try gojson.writeCompact(w, m.get(k).?);
    }
    try w.writeByte('}');
}

const Member = struct { key: []const u8, value: []const u8 };

/// The members of one JSON object: decoded keys and the raw text of each value.
/// error.NotObject when text is not exactly one valid JSON object.
fn objectMembers(a: Allocator, text: []const u8) ![]Member {
    if (!try std.json.validate(a, text)) return error.NotObject;
    var i = skipWs(text, 0);
    if (i >= text.len or text[i] != '{') return error.NotObject;
    i = skipWs(text, i + 1);
    var list: std.ArrayList(Member) = .empty;
    if (i < text.len and text[i] == '}') return list.toOwnedSlice(a);
    while (true) {
        const key_end = skipString(text, i);
        const key = try std.json.parseFromSliceLeaky([]const u8, a, text[i..key_end], .{});
        i = skipWs(text, key_end);
        i = skipWs(text, i + 1); // ':'
        const v_end = skipValue(text, i);
        try list.append(a, .{ .key = key, .value = text[i..v_end] });
        i = skipWs(text, v_end);
        if (text[i] == '}') break;
        i = skipWs(text, i + 1); // ','
    }
    return list.toOwnedSlice(a);
}

fn skipWs(s: []const u8, start: usize) usize {
    var i = start;
    while (i < s.len and (s[i] == ' ' or s[i] == '\t' or s[i] == '\n' or s[i] == '\r')) i += 1;
    return i;
}

/// s[start] is '"'. Returns the index after the closing quote.
fn skipString(s: []const u8, start: usize) usize {
    var i = start + 1;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\') {
            i += 1;
        } else if (s[i] == '"') return i + 1;
    }
    return s.len;
}

/// Returns the index after the valid JSON value that starts at s[start].
fn skipValue(s: []const u8, start: usize) usize {
    if (s[start] == '"') return skipString(s, start);
    if (s[start] == '{' or s[start] == '[') {
        var depth: usize = 0;
        var i = start;
        while (i < s.len) {
            switch (s[i]) {
                '"' => {
                    i = skipString(s, i);
                    continue;
                },
                '{', '[' => depth += 1,
                '}', ']' => {
                    depth -= 1;
                    if (depth == 0) return i + 1;
                },
                else => {},
            }
            i += 1;
        }
        return s.len;
    }
    var i = start;
    while (i < s.len and std.mem.indexOfScalar(u8, ",}] \t\n\r", s[i]) == null) i += 1;
    return i;
}

test {
    _ = gojson;
}

fn noEnv(_: [:0]const u8) []const u8 {
    return "";
}

fn dagEnv(name: [:0]const u8) []const u8 {
    if (std.mem.eql(u8, name, "KEPHAL_DAG_RUN_ID")) return "run1";
    if (std.mem.eql(u8, name, "KEPHAL_DAG_NODE_ID")) return "n1";
    if (std.mem.eql(u8, name, "KEPHAL_DAG_ATTEMPT")) return "2";
    if (std.mem.eql(u8, name, "KEPHAL_DAG_EXTRA_JSON")) return "{\"team\":\"x\",\"kephal_runtime\":\"old\"}";
    return "";
}

test "hook-shim augments the payload only for DAG nodes, like Go AugmentHookPayloadExtra" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = "{\"tool_name\":\"Bash\", \"n\":1.50}";
    try std.testing.expectEqualStrings(raw, try augmentPayloadExtra(a, raw, "claude", noEnv));
    try std.testing.expectEqualStrings(
        "{\"tool_name\":\"Bash\", \"n\":1.50,\"extra\":{\"kephal_dag\":{\"attempt\":2,\"node_id\":\"n1\",\"run_id\":\"run1\"},\"kephal_runtime\":\"claude\",\"team\":\"x\"}}",
        try augmentPayloadExtra(a, raw, "claude", dagEnv),
    );
    // The agent's own "extra" object wins, and Go re-marshals the payload with sorted keys.
    const merged = try augmentPayloadExtra(a, "{\"z\":[1, 2] ,\"extra\":{\"team\":\"mine\"}}", "claude", dagEnv);
    try std.testing.expectEqualStrings("{\"extra\":{\"kephal_dag\":{\"attempt\":2,\"node_id\":\"n1\",\"run_id\":\"run1\"},\"kephal_runtime\":\"claude\",\"team\":\"mine\"},\"z\":[1,2]}", merged);
    // No change for a non-object payload or a non-object "extra".
    try std.testing.expectEqualStrings("[1]", try augmentPayloadExtra(a, "[1]", "claude", dagEnv));
    try std.testing.expectEqualStrings("{\"extra\":3}", try augmentPayloadExtra(a, "{\"extra\":3}", "claude", dagEnv));
    try std.testing.expectEqualStrings("{\"extra\":{\"kephal_dag\":{\"attempt\":2,\"node_id\":\"n1\",\"run_id\":\"run1\"},\"kephal_runtime\":\"pi\",\"team\":\"x\"}}", try augmentPayloadExtra(a, "", "pi", dagEnv));
}

test "hook-shim payload meta reads cwd, workspacePaths and the tool name" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m1 = payloadMeta(a, "{\"cwd\":\" /w \",\"tool_name\":\"Bash\"}");
    try std.testing.expectEqualStrings("/w", m1.cwd);
    try std.testing.expectEqualStrings("Bash", m1.tool_name);
    const m2 = payloadMeta(a, "{\"workspacePaths\":[\"/p\"],\"toolCall\":{\"name\":\"run_command\"}}");
    try std.testing.expectEqualStrings("/p", m2.cwd);
    try std.testing.expectEqualStrings("run_command", m2.tool_name);
    const m3 = payloadMeta(a, "not json");
    try std.testing.expectEqualStrings("", m3.cwd);
}

fn testShim(a: Allocator, rt: []const u8, ev: []const u8, command: []const u8, payload: []const u8, out: *std.Io.Writer.Allocating, err: *std.Io.Writer.Allocating) !u8 {
    return runShim(a, .{ .runtime = rt, .event = ev, .id = "h1", .command = command, .payload = payload, .timeout_sec = 10 }, noEnv, &out.writer, &err.writer);
}

test "hook-shim maps exit codes to the Claude, Codex and AGY protocols" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const payload = "{\"tool_name\":\"Bash\",\"cwd\":\"/\"}";
    {
        var out: std.Io.Writer.Allocating = .init(a);
        var err: std.Io.Writer.Allocating = .init(a);
        const code = try testShim(a, "Claude", "pre_tool_use", "printf '%s|%s|%s|%s|%s' \"$KEPHAL_RUNTIME\" \"$KEPHAL_HOOK_EVENT\" \"$KEPHAL_HOOK_ID\" \"$KEPHAL_TOOL_NAME\" \"$KEPHAL_CWD\"; echo ' no' >&2; exit 2", payload, &out, &err);
        try std.testing.expectEqual(@as(u8, 2), code);
        try std.testing.expectEqualStrings("claude|PreToolUse|h1|Bash|/\n", out.written());
        try std.testing.expectEqualStrings("no\n", err.written());
    }
    {
        var out: std.Io.Writer.Allocating = .init(a);
        var err: std.Io.Writer.Allocating = .init(a);
        const code = try testShim(a, "codex", "stop", "cat", payload, &out, &err);
        try std.testing.expectEqual(@as(u8, 0), code);
        try std.testing.expectEqualStrings(payload ++ "\n", out.written());
    }
    {
        var out: std.Io.Writer.Allocating = .init(a);
        var err: std.Io.Writer.Allocating = .init(a);
        const code = try testShim(a, "agy", "PreToolUse", "echo 'no <rm>' >&2; exit 2", payload, &out, &err);
        try std.testing.expectEqual(@as(u8, 0), code);
        try std.testing.expectEqualStrings("{\"decision\":\"deny\",\"reason\":\"no \\u003crm\\u003e\"}\n", out.written());
    }
    {
        var out: std.Io.Writer.Allocating = .init(a);
        var err: std.Io.Writer.Allocating = .init(a);
        _ = try testShim(a, "agy", "PreToolUse", "exit 2", payload, &out, &err);
        try std.testing.expectEqualStrings("{\"decision\":\"deny\",\"reason\":\"Blocked by Kephal hook h1\"}\n", out.written());
    }
    {
        var out: std.Io.Writer.Allocating = .init(a);
        var err: std.Io.Writer.Allocating = .init(a);
        _ = try testShim(a, "agy", "PreToolUse", "echo hello", payload, &out, &err);
        try std.testing.expectEqualStrings("{\"decision\":\"allow\"}\n", out.written());
    }
    {
        var out: std.Io.Writer.Allocating = .init(a);
        var err: std.Io.Writer.Allocating = .init(a);
        _ = try testShim(a, "agy", "Stop", "echo '{\"ok\": true}'", payload, &out, &err);
        try std.testing.expectEqualStrings("{\"ok\": true}\n", out.written());
    }
    {
        var out: std.Io.Writer.Allocating = .init(a);
        var err: std.Io.Writer.Allocating = .init(a);
        _ = try testShim(a, "agy", "Stop", "true", payload, &out, &err);
        try std.testing.expectEqualStrings("{}\n", out.written());
    }
    {
        // A script plugin hook fails like a failing hook: exit 1 for Claude, allow for AGY.
        var out: std.Io.Writer.Allocating = .init(a);
        var err: std.Io.Writer.Allocating = .init(a);
        const code = try runShim(a, .{ .runtime = "claude", .event = "PreToolUse", .command = "", .script_plugin = true }, noEnv, &out.writer, &err.writer);
        try std.testing.expectEqual(@as(u8, 1), code);
        try std.testing.expectEqualStrings(script_plugin_error ++ "\n", err.written());
    }
}

test "hook-shim stops a hook at its timeout" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.Io.Writer.Allocating = .init(a);
    var err: std.Io.Writer.Allocating = .init(a);
    const code = try runShim(a, .{ .runtime = "claude", .event = "Stop", .command = "sleep 5", .timeout_sec = 1 }, noEnv, &out.writer, &err.writer);
    try std.testing.expectEqual(@as(u8, 255), code);
}
test "e2e: hook-shim runs the hook with the Go exit codes and messages" {
    const e2e = @import("e2e.zig");
    var env = try e2e.Env.init(std.testing.allocator);
    defer env.deinit();
    const payload = "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"ls\"}}";
    // e2e.run appends "--data-dir <dir>" after the command. "#" makes it a shell comment.
    var block = try env.run(&.{ "hook-shim", "--runtime", "claude", "--event", "pre_tool_use", "--id", "h1", "--", "echo \"$KEPHAL_HOOK_EVENT $KEPHAL_TOOL_NAME\" >&2; exit 2 #" }, payload);
    defer block.deinit(env.a);
    try std.testing.expectEqual(@as(?u8, 2), block.code);
    try std.testing.expectEqualStrings("PreToolUse Bash\n", block.stderr);

    var agy = try env.run(&.{ "hook-shim", "-runtime", "agy", "-event", "PreToolUse", "--", "exit 0 #" }, payload);
    defer agy.deinit(env.a);
    try std.testing.expectEqual(@as(?u8, 0), agy.code);
    try std.testing.expectEqualStrings("{\"decision\":\"allow\"}\n", agy.stdout);

    var missing = try env.run(&.{ "hook-shim", "--runtime", "claude" }, null);
    defer missing.deinit(env.a);
    try std.testing.expectEqual(@as(?u8, 1), missing.code);
    try std.testing.expectEqualStrings("hook-shim: missing shell command after --\n", missing.stderr);

    var bogus = try env.run(&.{ "hook-shim", "--bogus" }, null);
    defer bogus.deinit(env.a);
    try std.testing.expectEqual(@as(?u8, 1), bogus.code);
    try std.testing.expect(std.mem.startsWith(u8, bogus.stderr, "flag provided but not defined: -bogus\nUsage of hook-shim:\n  -cwd string\n"));

    var timeout = try env.run(&.{ "hook-shim", "--timeout", "abc", "--", "true #" }, null);
    defer timeout.deinit(env.a);
    try std.testing.expectEqual(@as(?u8, 1), timeout.code);
    try std.testing.expect(std.mem.startsWith(u8, timeout.stderr, "invalid value \"abc\" for flag -timeout: parse error\n"));

    var help = try env.run(&.{ "hook-shim", "-h" }, null);
    defer help.deinit(env.a);
    try std.testing.expectEqual(@as(?u8, 0), help.code);
    try std.testing.expectEqualStrings(usage ++ "\n", help.stderr);
}
