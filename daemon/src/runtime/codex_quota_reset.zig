//! Codex quota reset. Redeems one rate-limit reset credit through `codex app-server`
//! and reads the usage that results. Port of Go internal/runtime/codex/quota_reset.go
//! and the result handling of internal/app/quota_reset.go.
const std = @import("std");
const builtin = @import("builtin");
const auth = @import("auth.zig");
const build_info = @import("../build_info.zig");
const Allocator = std.mem.Allocator;

const is_windows = builtin.os.tag == .windows;

/// RPC params of `codex.quota.reset`. The GUI sends them in snake_case.
pub const Params = struct {
    email: []const u8 = "",
    workspace: []const u8 = "",
    credit_id: []const u8 = "",
    idempotency_key: []const u8 = "",
};

pub const Outcome = enum { reset, alreadyRedeemed, nothingToReset, noCredit, unsupported, accountChanged };

pub const Result = struct {
    outcome: Outcome,
    quota: ?auth.QuotaInfo = null,

    pub fn deinit(self: *Result, a: Allocator) void {
        if (self.quota) |*q| q.deinit(a);
        self.quota = null;
    }

    /// Go shape: {"outcome":"reset","quota":{...}}. The quota key is omitted when null.
    pub fn toJsonAlloc(self: *const Result, a: Allocator) ![]u8 {
        const q_json: ?[]u8 = if (self.quota) |*q| try q.toJsonAlloc(a) else null;
        defer if (q_json) |q| a.free(q);
        if (q_json) |q| return std.fmt.allocPrint(a, "{{\"outcome\":\"{s}\",\"quota\":{s}}}", .{ @tagName(self.outcome), q });
        return std.fmt.allocPrint(a, "{{\"outcome\":\"{s}\"}}", .{@tagName(self.outcome)});
    }
};

/// Same checks as Go App.resetCodexQuota: an email, a 8..128 byte idempotency key, and
/// a credit id that is either absent or not blank.
pub fn validParams(p: Params) bool {
    if (std.mem.trim(u8, p.email, " \t\r\n").len == 0) return false;
    if (p.idempotency_key.len < 8 or p.idempotency_key.len > 128) return false;
    if (p.credit_id.len > 0 and std.mem.trim(u8, p.credit_id, " \t\r\n").len == 0) return false;
    return true;
}

/// True when the signed-in Codex account is the ChatGPT account the GUI showed.
pub fn matchesAccount(p: Params, acc: *const auth.AccountInfo) bool {
    const email = std.mem.trim(u8, p.email, " \t\r\n");
    return acc.logged_in and std.mem.eql(u8, acc.auth_method, "chatgpt") and email.len > 0 and
        std.ascii.eqlIgnoreCase(email, acc.email) and std.mem.eql(u8, p.workspace, acc.workspace);
}

/// Time limits of the three protocol phases, in ms (Go: 12 s, 15 s, 7 s).
pub const Timeouts = struct {
    status_ms: i64 = 12_000,
    consume_ms: i64 = 15_000,
    read_ms: i64 = 7_000,
};

/// Runs one `codex app-server` process: initialize, verify the account, consume one
/// reset credit, then read the new usage. A retry with the same idempotency key is safe,
/// also after a timeout that may have happened after the redemption.
pub fn resetAlloc(a: Allocator, cli_path: []const u8, env: *const std.process.Environ.Map, p: Params, limits: Timeouts) !Result {
    var threaded = std.Io.Threaded.init(a, .{ .environ = .{
        .block = if (is_windows) .global else .{ .slice = std.mem.span(std.c.environ) },
    } });
    defer threaded.deinit();
    const io = threaded.io();

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();

    // Same launch as auth.probeCodexRateLimitsAlloc: Windows batch shims run through cmd.exe.
    var batch_env: ?std.process.Environ.Map = null;
    defer if (batch_env) |*e| e.deinit();
    var argv: std.ArrayList([]const u8) = .empty;
    const ext = std.fs.path.extension(cli_path);
    if (is_windows and (std.ascii.eqlIgnoreCase(ext, ".cmd") or std.ascii.eqlIgnoreCase(ext, ".bat"))) {
        batch_env = try env.clone(a);
        try batch_env.?.put("KEPHAL_PROBE_CLI", try std.fmt.allocPrint(temp, "\"{s}\"", .{cli_path}));
        const system = try std.unicode.wtf16LeToWtf8Alloc(temp, std.os.windows.getSystemDirectoryWtf16Le());
        try argv.appendSlice(temp, &.{ try std.fs.path.join(temp, &.{ system, "cmd.exe" }), "/d", "/v:off", "/c", "%KEPHAL_PROBE_CLI%" });
    } else {
        try argv.append(temp, cli_path);
    }
    try argv.appendSlice(temp, &.{ "app-server", "--listen", "stdio://" });

    var child = std.process.spawn(io, .{
        .argv = argv.items,
        .environ_map = if (batch_env) |*e| e else env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
        .create_no_window = true,
    }) catch return error.CodexAppServerUnavailable;

    var dog = Watchdog{ .io = io, .child = &child };
    dog.arm(limits.status_ms);
    const dog_thread = std.Thread.spawn(.{}, Watchdog.run, .{&dog}) catch null;
    defer {
        dog.done.store(true, .release);
        if (dog_thread) |t| t.join();
        child.kill(io);
    }

    var s = Session{ .a = a, .io = io, .stdin = child.stdin orelse return error.CodexAppServerUnavailable, .stdout = child.stdout orelse return error.CodexAppServerUnavailable };
    defer s.buf.deinit(a);

    // 1. Initialize and verify the signed-in account.
    {
        try s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"clientInfo\":{\"name\":\"kephal\",\"title\":\"kephal\",\"version\":\"" ++ build_info.version ++ "\"},\"capabilities\":{\"experimentalApi\":true}}}\n");
        var init = s.response(1) catch return error.CodexAppServerUnavailable;
        defer init.deinit();
        if (init.value.object.get("error") != null) return error.CodexAppServerUnavailable;
    }
    try s.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"account/read\",\"params\":{\"refreshToken\":false}}\n");
    {
        var acc_resp = s.response(2) catch return error.CodexAccountUnverified;
        defer acc_resp.deinit();
        if (acc_resp.value.object.get("error") != null) return error.CodexAccountUnverified;
        var acc = try parseAccountAlloc(a, acc_resp.value.object.get("result") orelse .null);
        defer acc.deinit(a);
        if (acc.logged_in and std.mem.eql(u8, acc.auth_method, "chatgpt") and (acc.email.len == 0 or acc.plan.len == 0)) {
            if (auth.readCodexLocalAccountAlloc(a, env) catch null) |local_const| {
                var local = local_const;
                defer local.deinit(a);
                try fillAccountBlanks(a, &acc, &local);
            }
        }
        if (!matchesAccount(p, &acc)) return .{ .outcome = .accountChanged };
    }

    // 2. Consume one reset credit.
    dog.arm(limits.consume_ms);
    const ConsumeParams = struct { idempotencyKey: []const u8, creditId: ?[]const u8 = null };
    const consume_params = try std.json.Stringify.valueAlloc(temp, ConsumeParams{
        .idempotencyKey = p.idempotency_key,
        .creditId = if (p.credit_id.len > 0) p.credit_id else null,
    }, .{ .emit_null_optional_fields = false });
    try s.send(try std.fmt.allocPrint(temp, "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"account/rateLimitResetCredit/consume\",\"params\":{s}}}\n", .{consume_params}));
    const outcome: Outcome = blk: {
        var resp = s.response(3) catch return error.CodexQuotaResetUnconfirmed;
        defer resp.deinit();
        if (resp.value.object.get("error")) |err_v| {
            if (err_v == .object) if (err_v.object.get("code")) |code| if (code == .integer and code.integer == -32601)
                return .{ .outcome = .unsupported };
            return error.CodexQuotaResetUnconfirmed;
        }
        const res = resp.value.object.get("result") orelse return error.CodexQuotaResetUnconfirmed;
        if (res != .object) return error.CodexQuotaResetUnconfirmed;
        const ov = res.object.get("outcome") orelse return error.CodexQuotaResetUnconfirmed;
        if (ov != .string) return error.CodexQuotaResetUnconfirmed;
        const o = std.meta.stringToEnum(Outcome, ov.string) orelse return error.CodexQuotaResetUnconfirmed;
        switch (o) {
            .reset, .alreadyRedeemed, .nothingToReset, .noCredit => break :blk o,
            else => return error.CodexQuotaResetUnconfirmed,
        }
    };

    // 3. Read the usage after the reset. A failed read keeps the outcome without a quota.
    dog.arm(limits.read_ms);
    var result: Result = .{ .outcome = outcome };
    s.send("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"account/rateLimits/read\",\"params\":{}}\n") catch return result;
    var read = s.response(4) catch return result;
    defer read.deinit();
    if (read.value.object.get("result")) |rv| if (rv == .object) {
        result.quota = auth.parseCodexRateLimitsResultAlloc(a, rv.object) catch null;
    };
    return result;
}

/// Kills the app server when the current phase runs past its deadline.
const Watchdog = struct {
    io: std.Io,
    child: *std.process.Child,
    done: std.atomic.Value(bool) = .init(false),
    deadline_ms: std.atomic.Value(i64) = .init(0),

    fn now(io: std.Io) i64 {
        return std.Io.Clock.awake.now(io).toMilliseconds();
    }

    fn arm(self: *Watchdog, ms: i64) void {
        self.deadline_ms.store(now(self.io) + ms, .release);
    }

    fn run(self: *Watchdog) void {
        while (!self.done.load(.acquire)) {
            if (now(self.io) >= self.deadline_ms.load(.acquire)) {
                self.child.kill(self.io);
                return;
            }
            std.Io.sleep(self.io, .fromMilliseconds(50), .awake) catch return;
        }
    }
};

/// Line-delimited JSON-RPC over the app server's stdio.
const Session = struct {
    a: Allocator,
    io: std.Io,
    stdin: std.Io.File,
    stdout: std.Io.File,
    buf: std.ArrayList(u8) = .empty,

    fn send(self: *Session, line: []const u8) !void {
        self.stdin.writeStreamingAll(self.io, line) catch return error.CodexAppServerUnavailable;
    }

    /// Reads lines until the response with `id`. Notifications and server requests are skipped.
    /// The returned value is an object that has "result" or "error".
    fn response(self: *Session, id: i64) !std.json.Parsed(std.json.Value) {
        var chunk: [4096]u8 = undefined;
        while (true) {
            while (std.mem.indexOfScalar(u8, self.buf.items, '\n')) |nl| {
                const line = std.mem.trim(u8, self.buf.items[0..nl], " \t\r");
                var hit: ?std.json.Parsed(std.json.Value) = null;
                if (line.len > 0 and line[0] == '{') {
                    if (std.json.parseFromSlice(std.json.Value, self.a, line, .{ .allocate = .alloc_always })) |parsed| {
                        if (isResponse(parsed.value, id)) hit = parsed else parsed.deinit();
                    } else |_| {}
                }
                const rest = self.buf.items.len - (nl + 1);
                std.mem.copyForwards(u8, self.buf.items[0..rest], self.buf.items[nl + 1 ..]);
                self.buf.items.len = rest;
                if (hit) |h| return h;
            }
            if (self.buf.items.len > 1 << 20) return error.CodexAppServerUnavailable;
            const n = self.stdout.readStreaming(self.io, &.{&chunk}) catch return error.CodexAppServerUnavailable;
            if (n == 0) return error.CodexAppServerUnavailable;
            try self.buf.appendSlice(self.a, chunk[0..n]);
        }
    }

    fn isResponse(v: std.json.Value, id: i64) bool {
        if (v != .object) return false;
        if (v.object.get("method") != null) return false;
        const idv = v.object.get("id") orelse return false;
        if (idv != .integer or idv.integer != id) return false;
        return v.object.get("result") != null or v.object.get("error") != null;
    }
};

/// Parses the result of `account/read` (Go parseCodexAccount).
fn parseAccountAlloc(a: Allocator, result: std.json.Value) !auth.AccountInfo {
    if (result != .object) return .{};
    const acc = result.object.get("account") orelse return .{};
    if (acc != .object) return .{};
    var out: auth.AccountInfo = .{ .logged_in = true };
    errdefer out.deinit(a);
    out.auth_method = try a.dupe(u8, trimmedStr(acc.object, "type"));
    out.email = try a.dupe(u8, trimmedStr(acc.object, "email"));
    out.plan = try auth.formatCodexPlan(a, trimmedStr(acc.object, "planType"));
    out.workspace = try a.dupe(u8, trimmedStr(acc.object, "workspaceName"));
    return out;
}

/// Fills empty account fields from the local auth.json account (Go mergeCodexAccount).
fn fillAccountBlanks(a: Allocator, acc: *auth.AccountInfo, local: *const auth.AccountInfo) !void {
    if (!local.logged_in) return;
    const slots = [_]struct { dst: *[]u8, src: []const u8 }{
        .{ .dst = &acc.auth_method, .src = local.auth_method },
        .{ .dst = &acc.email, .src = local.email },
        .{ .dst = &acc.plan, .src = local.plan },
        .{ .dst = &acc.workspace, .src = local.workspace },
    };
    for (slots) |slot| if (slot.dst.*.len == 0 and slot.src.len > 0) {
        slot.dst.* = try a.dupe(u8, slot.src);
    };
}

fn trimmedStr(obj: std.json.ObjectMap, key: []const u8) []const u8 {
    const v = obj.get(key) orelse return "";
    return if (v == .string) std.mem.trim(u8, v.string, " \t\r\n") else "";
}

// ── Probe cache merge ───────────────────────────────────────────────────────

/// Merges a new quota into the cached probe quota (Go mergeLiveQuota). Both values use
/// the probe JSON shape of auth.QuotaInfo.toJsonAlloc. Cached buckets come first and new
/// bucket ids follow. A bucket whose window already reset (0 < resets_at <= now) is
/// dropped. Reset credit fields come from the new quota only when it knows them.
/// Returns null when the result holds no quota data.
pub fn mergeQuotaJsonAlloc(a: Allocator, existing: ?std.json.Value, incoming: std.json.Value, now: i64) !?[]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const t = arena.allocator();

    var buckets: std.ArrayList(std.json.ObjectMap) = .empty;
    var keys: std.ArrayList([]const u8) = .empty;
    var out = std.json.ObjectMap.empty;
    var credits: []const u8 = "";
    var unlimited = false;
    var reset_credits: i64 = 0;
    var reset_known = false;
    var reset_cards: std.json.Value = .null;

    if (existing) |ex| if (ex == .object) {
        credits = objStr(ex.object, "credits");
        unlimited = objBool(ex.object, "unlimited");
        reset_credits = objInt(ex.object, "reset_credits");
        reset_known = objBool(ex.object, "reset_credits_known");
        reset_cards = ex.object.get("reset_cards") orelse .null;
        if (ex.object.get("buckets")) |bv| if (bv == .array) for (bv.array.items) |b| {
            if (b == .object) try upsertBucket(t, &buckets, &keys, b.object, now);
        };
    };
    if (incoming == .object) {
        const in = incoming.object;
        if (objStr(in, "credits").len > 0) credits = objStr(in, "credits");
        if (objBool(in, "unlimited")) unlimited = true;
        if (objBool(in, "reset_credits_known") or objInt(in, "reset_credits") > 0) {
            reset_credits = objInt(in, "reset_credits");
            reset_known = objBool(in, "reset_credits_known");
            reset_cards = in.get("reset_cards") orelse .null;
        }
        if (in.get("buckets")) |bv| if (bv == .array) for (bv.array.items) |b| {
            if (b == .object) try upsertBucket(t, &buckets, &keys, b.object, now);
        };
    }
    // Stable insertion sort: shorter windows first inside one group (Go sort.SliceStable).
    var i: usize = 1;
    while (i < buckets.items.len) : (i += 1) {
        var j = i;
        while (j > 0 and bucketLess(buckets.items[j], buckets.items[j - 1])) : (j -= 1) {
            std.mem.swap(std.json.ObjectMap, &buckets.items[j], &buckets.items[j - 1]);
        }
    }

    const has_cards = reset_cards == .array and reset_cards.array.items.len > 0;
    if (buckets.items.len == 0 and credits.len == 0 and !unlimited and !reset_known and reset_credits == 0) return null;

    var arr = std.json.Array.init(t);
    for (buckets.items) |b| try arr.append(.{ .object = b });
    if (arr.items.len > 0) try out.put(t, "buckets", .{ .array = arr });
    if (credits.len > 0) try out.put(t, "credits", .{ .string = credits });
    if (unlimited) try out.put(t, "unlimited", .{ .bool = true });
    if (reset_credits > 0 or reset_known) {
        try out.put(t, "reset_credits", .{ .integer = reset_credits });
        try out.put(t, "reset_credits_known", .{ .bool = true });
    }
    if (has_cards) try out.put(t, "reset_cards", reset_cards);
    try out.put(t, "updated_at", .{ .integer = now });
    return try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = out }, .{});
}

fn upsertBucket(t: Allocator, buckets: *std.ArrayList(std.json.ObjectMap), keys: *std.ArrayList([]const u8), src: std.json.ObjectMap, now: i64) !void {
    const resets = objInt(src, "resets_at");
    if (resets > 0 and resets <= now) return;
    var b = try src.clone(t);
    const key = try bucketKeyAlloc(t, b);
    for (keys.items, 0..) |k, idx| if (std.mem.eql(u8, k, key)) {
        const prev = buckets.items[idx];
        // Keep richer fields of the cached bucket when the new one omits them.
        if (objInt(b, "window_minutes") == 0 and objInt(prev, "window_minutes") > 0) {
            try b.put(t, "window_minutes", .{ .integer = objInt(prev, "window_minutes") });
            const label = objStr(b, "label");
            if (label.len == 0 or std.mem.eql(u8, label, "Quota")) try b.put(t, "label", .{ .string = objStr(prev, "label") });
        }
        if (objStr(b, "group").len == 0 and objStr(prev, "group").len > 0) try b.put(t, "group", .{ .string = objStr(prev, "group") });
        if (resets == 0 and objInt(prev, "resets_at") > now) try b.put(t, "resets_at", .{ .integer = objInt(prev, "resets_at") });
        if (objStr(b, "description").len == 0 and objStr(prev, "description").len > 0) try b.put(t, "description", .{ .string = objStr(prev, "description") });
        buckets.items[idx] = b;
        return;
    };
    try keys.append(t, key);
    try buckets.append(t, b);
}

fn bucketKeyAlloc(t: Allocator, b: std.json.ObjectMap) ![]u8 {
    const id = std.mem.trim(u8, objStr(b, "id"), " \t\r\n");
    const raw = if (id.len > 0) try t.dupe(u8, id) else try std.fmt.allocPrint(t, "{s}:{s}", .{
        std.mem.trim(u8, objStr(b, "group"), " \t\r\n"),
        std.mem.trim(u8, objStr(b, "label"), " \t\r\n"),
    });
    return std.ascii.lowerString(raw, raw);
}

fn bucketLess(x: std.json.ObjectMap, y: std.json.ObjectMap) bool {
    if (!std.mem.eql(u8, objStr(x, "group"), objStr(y, "group"))) return false;
    const wx = objInt(x, "window_minutes");
    const wy = objInt(y, "window_minutes");
    return wx != 0 and wy != 0 and wx < wy;
}

fn objStr(obj: std.json.ObjectMap, key: []const u8) []const u8 {
    const v = obj.get(key) orelse return "";
    return if (v == .string) v.string else "";
}

fn objBool(obj: std.json.ObjectMap, key: []const u8) bool {
    const v = obj.get(key) orelse return false;
    return v == .bool and v.bool;
}

fn objInt(obj: std.json.ObjectMap, key: []const u8) i64 {
    const v = obj.get(key) orelse return 0;
    return switch (v) {
        .integer => |n| n,
        .float => |f| @intFromFloat(f),
        else => 0,
    };
}

/// True when a cached probe "Account" object is the account of the reset request.
pub fn matchesAccountJson(p: Params, account: std.json.Value) bool {
    if (account != .object) return false;
    const o = account.object;
    const acc: auth.AccountInfo = .{
        .logged_in = objBool(o, "logged_in"),
        .auth_method = @constCast(objStr(o, "auth_method")),
        .email = @constCast(objStr(o, "email")),
        .workspace = @constCast(objStr(o, "workspace")),
    };
    return matchesAccount(p, &acc);
}

// ── Tests ───────────────────────────────────────────────────────────────────

/// Fake `codex app-server`. It reads the outcome to return from the file "outcome" next
/// to it: reset, alreadyRedeemed, nothingToReset, noCredit, unsupported, accountChanged,
/// refreshFailed (reset, then the usage read fails) or hang (no consume reply).
pub const fake_app_server =
    \\#!/bin/sh
    \\dir=$(dirname "$0")
    \\outcome=$(cat "$dir/outcome")
    \\email=reset@example.test
    \\[ "$outcome" = accountChanged ] && email=other@example.test
    \\while IFS= read -r line; do
    \\  case "$line" in
    \\  *'"method":"initialize"'*) echo '{"id":1,"result":{"userAgent":"fixture"}}' ;;
    \\  *'"method":"account/read"'*)
    \\    echo '{"method":"account/updated","params":{}}'
    \\    echo "{\"id\":2,\"result\":{\"account\":{\"type\":\"chatgpt\",\"email\":\"$email\",\"planType\":\"pro\",\"workspaceName\":\"Personal\"}}}" ;;
    \\  *'"method":"account/rateLimitResetCredit/consume"'*)
    \\    printf '%s\n' "$line" > "$dir/consume"
    \\    case "$outcome" in
    \\    hang) exec sleep 5 ;;
    \\    unsupported) echo '{"id":3,"error":{"code":-32601,"message":"Unknown method"}}' ;;
    \\    refreshFailed) echo '{"id":3,"result":{"outcome":"reset"}}' ;;
    \\    *) echo "{\"id\":3,\"result\":{\"outcome\":\"$outcome\"}}" ;;
    \\    esac ;;
    \\  *'"method":"account/rateLimits/read"'*)
    \\    if [ "$outcome" = refreshFailed ]; then
    \\      echo '{"id":4,"error":{"code":-32000,"message":"Read failed"}}'
    \\    else
    \\      used=0; count=0
    \\      [ "$outcome" = nothingToReset ] && used=74 && count=1
    \\      echo "{\"id\":4,\"result\":{\"rateLimits\":{\"limitId\":\"codex\",\"secondary\":{\"usedPercent\":$used,\"windowDurationMins\":10080}},\"rateLimitResetCredits\":{\"availableCount\":$count}}}"
    \\    fi ;;
    \\  esac
    \\done
    \\
;

/// Writes the fake app server and its outcome file into `dir`. Returns the script path.
pub fn writeFakeAppServerAlloc(a: Allocator, io: std.Io, dir: []const u8, outcome: []const u8) ![]u8 {
    const path = try std.fs.path.join(a, &.{ dir, "codex" });
    errdefer a.free(path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = fake_app_server, .flags = .{ .permissions = .executable_file } });
    const outcome_path = try std.fs.path.join(a, &.{ dir, "outcome" });
    defer a.free(outcome_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = outcome_path, .data = outcome });
    return path;
}

fn testEnv(a: Allocator) !std.process.Environ.Map {
    var env = std.process.Environ.Map.init(a);
    errdefer env.deinit();
    try env.put("PATH", "/usr/bin:/bin:/run/current-system/sw/bin");
    return env;
}

const test_params: Params = .{ .email = "reset@example.test", .workspace = "Personal", .idempotency_key = "fixture-reset-key" };

test "codex quota reset maps every app-server outcome and reads the usage after a reset" {
    if (is_windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    var env = try testEnv(a);
    defer env.deinit();

    const cases = [_]struct { fixture: []const u8, outcome: Outcome, quota: bool }{
        .{ .fixture = "reset", .outcome = .reset, .quota = true },
        .{ .fixture = "alreadyRedeemed", .outcome = .alreadyRedeemed, .quota = true },
        .{ .fixture = "nothingToReset", .outcome = .nothingToReset, .quota = true },
        .{ .fixture = "noCredit", .outcome = .noCredit, .quota = true },
        .{ .fixture = "unsupported", .outcome = .unsupported, .quota = false },
        .{ .fixture = "accountChanged", .outcome = .accountChanged, .quota = false },
        .{ .fixture = "refreshFailed", .outcome = .reset, .quota = false },
    };
    for (cases) |c| {
        const exe = try writeFakeAppServerAlloc(a, io, dir, c.fixture);
        defer a.free(exe);
        var res = try resetAlloc(a, exe, &env, test_params, .{});
        defer res.deinit(a);
        errdefer std.debug.print("case {s}\n", .{c.fixture});
        try std.testing.expectEqual(c.outcome, res.outcome);
        try std.testing.expectEqual(c.quota, res.quota != null);
        if (res.quota) |q| {
            try std.testing.expect(q.reset_credits_known);
            try std.testing.expectEqual(@as(usize, 1), q.buckets.len);
            try std.testing.expectEqualStrings("codex:secondary", q.buckets[0].id);
            if (c.outcome == .reset) {
                try std.testing.expectEqual(@as(i64, 0), q.reset_credits);
                try std.testing.expectEqual(@as(f64, 0), q.buckets[0].used_percent);
            }
        }
    }
}

test "codex quota reset sends the idempotency key and the selected credit id" {
    if (is_windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    var env = try testEnv(a);
    defer env.deinit();
    const exe = try writeFakeAppServerAlloc(a, io, dir, "reset");
    defer a.free(exe);

    var p = test_params;
    p.credit_id = "chosen-opaque-reset-card";
    var res = try resetAlloc(a, exe, &env, p, .{});
    defer res.deinit(a);
    const sent = try tmp.dir.readFileAlloc(io, "consume", a, .limited(4096));
    defer a.free(sent);
    try std.testing.expect(std.mem.indexOf(u8, sent, "\"params\":{\"idempotencyKey\":\"fixture-reset-key\",\"creditId\":\"chosen-opaque-reset-card\"}") != null);

    // Without a credit id the request has no creditId key.
    var res2 = try resetAlloc(a, exe, &env, test_params, .{});
    defer res2.deinit(a);
    const sent2 = try tmp.dir.readFileAlloc(io, "consume", a, .limited(4096));
    defer a.free(sent2);
    try std.testing.expect(std.mem.indexOf(u8, sent2, "creditId") == null);
}

test "codex quota reset reports an unconfirmed reset when the consume call times out" {
    if (is_windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    var env = try testEnv(a);
    defer env.deinit();
    const exe = try writeFakeAppServerAlloc(a, io, dir, "hang");
    defer a.free(exe);
    try std.testing.expectError(error.CodexQuotaResetUnconfirmed, resetAlloc(a, exe, &env, test_params, .{ .consume_ms = 300 }));
}

test "codex quota reset params follow the Go validation rules" {
    try std.testing.expect(validParams(test_params));
    try std.testing.expect(!validParams(.{ .email = " ", .idempotency_key = "fixture-reset-key" }));
    try std.testing.expect(!validParams(.{ .email = "a@b", .idempotency_key = "short" }));
    try std.testing.expect(!validParams(.{ .email = "a@b", .idempotency_key = "fixture-reset-key", .credit_id = "  " }));
}

test "quota merge keeps cached reset cards when the new quota does not know them" {
    const a = std.testing.allocator;
    const cached =
        \\{"buckets":[{"id":"codex:secondary","label":"Weekly","window_minutes":10080,"used_percent":72}],
        \\"reset_credits":1,"reset_credits_known":true,"reset_cards":[{"id":"other-card","status":"available"}]}
    ;
    const incoming =
        \\{"buckets":[{"id":"codex:secondary","label":"Quota","used_percent":3}]}
    ;
    const ex = try std.json.parseFromSlice(std.json.Value, a, cached, .{});
    defer ex.deinit();
    const in = try std.json.parseFromSlice(std.json.Value, a, incoming, .{});
    defer in.deinit();
    const merged = (try mergeQuotaJsonAlloc(a, ex.value, in.value, 1_000)).?;
    defer a.free(merged);
    const m = try std.json.parseFromSlice(std.json.Value, a, merged, .{});
    defer m.deinit();
    try std.testing.expectEqual(@as(i64, 1), m.value.object.get("reset_credits").?.integer);
    try std.testing.expectEqualStrings("other-card", m.value.object.get("reset_cards").?.array.items[0].object.get("id").?.string);
    const b = m.value.object.get("buckets").?.array.items[0].object;
    try std.testing.expectEqual(@as(i64, 10080), b.get("window_minutes").?.integer);
    try std.testing.expectEqualStrings("Weekly", b.get("label").?.string);
    try std.testing.expectEqual(@as(i64, 3), objInt(b, "used_percent"));

    // A quota that knows the balance replaces it; an expired bucket is dropped.
    const fresh =
        \\{"buckets":[{"id":"codex:primary","used_percent":9,"resets_at":500}],"reset_credits_known":true}
    ;
    const f = try std.json.parseFromSlice(std.json.Value, a, fresh, .{});
    defer f.deinit();
    const merged2 = (try mergeQuotaJsonAlloc(a, ex.value, f.value, 1_000)).?;
    defer a.free(merged2);
    const m2 = try std.json.parseFromSlice(std.json.Value, a, merged2, .{});
    defer m2.deinit();
    try std.testing.expectEqual(@as(i64, 0), m2.value.object.get("reset_credits").?.integer);
    try std.testing.expect(m2.value.object.get("reset_cards") == null);
    try std.testing.expectEqual(@as(usize, 1), m2.value.object.get("buckets").?.array.items.len);
}
