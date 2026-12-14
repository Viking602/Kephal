//! End-to-end tests for terminal split panes. The wire contract is docs/terminal-panes.md.
//! Each test starts the real kephal daemon on a temporary data dir and talks to it over its
//! socket, as the GUI does: pane RPCs go through the CLI RPC client, and each pane stream is
//! one v1 "terminal.stream" / "tern.pty.stream" connection. Every test runs twice: once for
//! "terminal.*" (key ThreadID) and once for "tern.pty.*" (key block_id).
//! The comment above each test names the contract rule that it checks.

const std = @import("std");
const builtin = @import("builtin");
const shared = @import("shared");
const e2e = @import("../../cli/e2e.zig");
const args = @import("../../cli/args.zig");

const A = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

/// Time limit for shell output and pane exit. Login shells can start slowly.
const shell_ms: i64 = 10_000;
/// Time limit for a layout heartbeat. The contract asks for about 100 ms.
const heartbeat_ms: i64 = 1_000;
/// The ThreadID of the session terminal under test.
const thread_key = "pane-e2e";

const Prefix = enum { terminal, tern };

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn nowMs() i64 {
    return std.Io.Clock.awake.now(io()).toMilliseconds();
}

const Reply = union(enum) {
    ok: Value,
    err: struct { code: []const u8, message: []const u8 },
};

/// One daemon on a temporary data dir. All helper memory comes from one arena.
const Harness = struct {
    env: e2e.Env,
    arena_state: std.heap.ArenaAllocator,
    streams: std.ArrayList(*Stream) = .empty,
    stream_ids: usize = 0,

    fn init(h: *Harness) !void {
        h.env = try e2e.Env.init(std.testing.allocator);
        errdefer h.env.deinit();
        h.arena_state = .init(std.testing.allocator);
        h.streams = .empty;
        h.stream_ids = 0;
        // A plain POSIX shell without rc files keeps the output predictable.
        try h.env.environ.put("SHELL", "/bin/sh");
        // The daemon PATH holds only <root>/bin. The resize tests need stty.
        try linkHostTool(&h.env, "stty");
        try h.env.startDaemon(&.{}, .ignore);
        // Pin the pane shell to a plain sh without profile or rc files. The daemon
        // starts a login shell, and a host profile can switch to another shell
        // (zsh shows a new-user menu in an empty HOME and eats the test input).
        const plain = try writePlainShell(&h.env, h.arena());
        _ = try h.ok("tern.config.save", try std.fmt.allocPrint(h.arena(), "{{\"shell\":\"custom\",\"custom_shell_path\":\"{s}\"}}", .{plain}));
    }

    fn deinit(h: *Harness) void {
        for (h.streams.items) |s| s.conn.close(h.arena());
        h.env.deinit();
        h.arena_state.deinit();
    }

    fn arena(h: *Harness) A {
        return h.arena_state.allocator();
    }

    fn call(h: *Harness, method: []const u8, params: []const u8) !Reply {
        const a = h.arena();
        var body: ?[]u8 = null;
        const r = try args.call(h.env.a, h.env.data_dir, method, "", params, &body);
        defer if (body) |b| h.env.a.free(b);
        return switch (r) {
            .ok => |b| .{ .ok = std.json.parseFromSliceLeaky(Value, a, b, .{ .allocate = .alloc_always }) catch |err| {
                std.debug.print("{s} {s}: reply is not JSON: {s}\n", .{ method, params, b });
                return err;
            } },
            .err => |e| .{ .err = .{ .code = try a.dupe(u8, e.code), .message = try a.dupe(u8, e.message) } },
        };
    }

    fn ok(h: *Harness, method: []const u8, params: []const u8) !Value {
        return switch (try h.call(method, params)) {
            .ok => |v| v,
            .err => |e| {
                std.debug.print("{s} {s} failed: code={s} message={s}\n", .{ method, params, e.code, e.message });
                return error.RpcFailed;
            },
        };
    }

    /// Starts a terminal with one pane at 80x24 and returns it.
    fn term(h: *Harness, prefix: Prefix) !Term {
        const a = h.arena();
        switch (prefix) {
            .terminal => {
                _ = try h.ok("terminal.attach", "{\"ThreadID\":\"" ++ thread_key ++ "\",\"size\":{\"Cols\":80,\"Rows\":24}}");
                return .{ .h = h, .prefix = prefix, .key = thread_key };
            },
            .tern => {
                const v = try h.ok("tern.spawn", "{\"agent_kind\":\"shell\",\"size\":{\"Cols\":80,\"Rows\":24}}");
                const bid = try strField(v, "block_id");
                const p = try std.fmt.allocPrint(a, "{{\"block_id\":\"{s}\",\"size\":{{\"Cols\":80,\"Rows\":24}}}}", .{bid});
                _ = try h.ok("tern.pty.attach", p);
                return .{ .h = h, .prefix = prefix, .key = bid };
            },
        }
    }
};

/// Writes <root>/bin/plainsh: a portable POSIX /bin/sh without profile or rc files.
/// Avoids bash-only flags (`--noprofile`/`--norc`) which fail on Ubuntu's dash `/bin/sh`.
fn writePlainShell(env: *e2e.Env, a: A) ![]const u8 {
    const path = try std.fs.path.join(a, &.{ env.bin_dir, "plainsh" });
    try std.Io.Dir.cwd().writeFile(io(), .{
        .sub_path = path,
        .data = "#!/bin/sh\nENV=/dev/null PS1='$ ' exec /bin/sh\n",
        .flags = .{ .permissions = .executable_file },
    });
    return path;
}

/// Puts a symlink to a host tool in <root>/bin, the PATH of the test daemon.
fn linkHostTool(env: *e2e.Env, name: []const u8) !void {
    const path_env = std.mem.span(std.c.getenv("PATH") orelse return error.ToolNotFound);
    var it = std.mem.tokenizeScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        const full = try std.fs.path.join(env.a, &.{ dir, name });
        defer env.a.free(full);
        std.Io.Dir.cwd().access(io(), full, .{ .execute = true }) catch continue;
        const link = try std.fs.path.join(env.a, &.{ env.bin_dir, name });
        defer env.a.free(link);
        try std.Io.Dir.cwd().symLink(io(), full, link, .{});
        return;
    }
    return error.ToolNotFound;
}

/// The layout state that every pane RPC returns.
const State = struct {
    layout: Value,
    active: i64,
    rev: i64,
    /// Pane IDs from "panes", in ascending order.
    ids: []i64,
    panes: []Value,
};

/// One terminal under test: "terminal.*" with ThreadID, or "tern.pty.*" with block_id.
const Term = struct {
    h: *Harness,
    prefix: Prefix,
    key: []const u8,

    fn method(t: Term, comptime name: []const u8) []const u8 {
        return switch (t.prefix) {
            .terminal => "terminal." ++ name,
            .tern => "tern.pty." ++ name,
        };
    }

    /// Params JSON: the key field, then extra, which starts with a comma or is empty.
    fn params(t: Term, extra: []const u8) ![]u8 {
        const key_field = switch (t.prefix) {
            .terminal => "ThreadID",
            .tern => "block_id",
        };
        return std.fmt.allocPrint(t.h.arena(), "{{\"{s}\":\"{s}\"{s}}}", .{ key_field, t.key, extra });
    }

    fn fmt(t: Term, comptime f: []const u8, a: anytype) ![]u8 {
        return std.fmt.allocPrint(t.h.arena(), f, a);
    }

    fn call(t: Term, comptime name: []const u8, extra: []const u8) !Reply {
        return t.h.call(t.method(name), try t.params(extra));
    }

    fn ok(t: Term, comptime name: []const u8, extra: []const u8) !Value {
        return t.h.ok(t.method(name), try t.params(extra));
    }

    /// Calls a pane RPC whose reply is the layout state.
    fn state(t: Term, comptime name: []const u8, extra: []const u8) !State {
        const v = try t.ok(name, extra);
        return parseState(t.h.arena(), v) catch |err| {
            std.debug.print("{s} {s}: reply is not a layout state: {f}\n", .{ t.method(name), extra, std.json.fmt(v, .{}) });
            return err;
        };
    }

    fn layout(t: Term) !State {
        return t.state("layout", "");
    }

    fn split(t: Term, pane: i64, vertical: bool) !State {
        return t.state("split", try t.fmt(",\"pane\":{d},\"vertical\":{}", .{ pane, vertical }));
    }

    fn closePane(t: Term, pane: i64) !State {
        return t.state("closePane", try t.fmt(",\"pane\":{d}", .{pane}));
    }

    fn focus(t: Term, pane: i64) !State {
        return t.state("focus", try t.fmt(",\"pane\":{d}", .{pane}));
    }

    fn ratio(t: Term, split_id: i64, r: []const u8) !State {
        return t.state("ratio", try t.fmt(",\"split\":{d},\"ratio\":{s}", .{ split_id, r }));
    }

    /// Sends text to a pane (0 = the active pane).
    fn input(t: Term, pane: i64, text: []const u8) !void {
        const enc = std.base64.standard.Encoder;
        const buf = try t.h.arena().alloc(u8, enc.calcSize(text.len));
        _ = try t.ok("input", try t.fmt(",\"pane\":{d},\"input\":\"{s}\"", .{ pane, enc.encode(buf, text) }));
    }

    fn resize(t: Term, pane: i64, cols: u16, rows: u16) !void {
        _ = try t.ok("resize", try t.fmt(",\"pane\":{d},\"size\":{{\"Cols\":{d},\"Rows\":{d}}}", .{ pane, cols, rows }));
    }

    /// Expects the RPC to fail with the error name want (the message of the RPC error).
    fn expectError(t: Term, comptime name: []const u8, extra: []const u8, want: []const u8) !void {
        switch (try t.call(name, extra)) {
            .ok => |v| {
                std.debug.print("{s} {s}: want error {s}, got {f}\n", .{ t.method(name), extra, want, std.json.fmt(v, .{}) });
                return error.TestExpectedError;
            },
            .err => |e| if (!std.mem.eql(u8, e.message, want)) {
                std.debug.print("{s} {s}: want error {s}, got code={s} message={s}\n", .{ t.method(name), extra, want, e.code, e.message });
                return error.TestUnexpectedError;
            },
        }
    }

    /// The KEPHAL_PANE_ID value of a pane (contract rule 3, Amendment 1): the Go prefix
    /// "thread:<ThreadID>:<pane id>" for session terminals, "cli:<block_id>:<pane id>" for CLI tabs.
    fn paneEnv(t: Term, pane: i64) ![]u8 {
        const kind = switch (t.prefix) {
            .terminal => "thread",
            .tern => "cli",
        };
        return t.fmt("{s}:{s}:{d}", .{ kind, t.key, pane });
    }

    /// Opens the raw-byte stream of one pane (0 = the first pane that exists).
    fn stream(t: Term, pane: i64) !*Stream {
        const h = t.h;
        const a = h.arena();
        const s = try a.create(Stream);
        s.* = .{ .a = a, .conn = try shared.transport.Conn.dial(a, h.env.data_dir), .label = try t.fmt("{s} pane {d}", .{ t.method("stream"), pane }) };
        try h.streams.append(a, s);
        h.stream_ids += 1;
        const req = try t.fmt("{{\"version\":1,\"request_id\":\"pane-stream-{d}\",\"method\":\"{s}\",\"params\":{s}}}", .{
            h.stream_ids, t.method("stream"), try t.params(try t.fmt(",\"pane\":{d},\"after\":0", .{pane})),
        });
        try s.conn.writeV1Frame(a, req);
        // The first update arrives at once and carries the pane fields.
        try s.waitUntil(.{ .frames = 1 }, shell_ms);
        return s;
    }
};

const Until = union(enum) {
    frames: usize,
    text: []const u8,
    rev: i64,
    active: i64,
    ended,
    eof,
};

/// One pane stream: the bytes it delivered and the last pane fields it reported.
const Stream = struct {
    a: A,
    conn: shared.transport.Conn,
    label: []const u8,
    bytes: std.ArrayList(u8) = .empty,
    frames: usize = 0,
    pane: i64 = -1,
    active: i64 = -1,
    rev: i64 = -1,
    ended: bool = false,
    eof: bool = false,
    err_message: []const u8 = "",

    /// Reads one update if one arrives within timeout_ms. False on timeout or after the end.
    fn pumpOnce(s: *Stream, timeout_ms: i64) !bool {
        if (s.eof) return false;
        if (builtin.os.tag == .windows) {
            return error.SkipZigTest;
        } else {
            var fds = [_]std.c.pollfd{.{ .fd = s.conn.inner, .events = std.c.POLL.IN, .revents = 0 }};
            const rc = std.c.poll(&fds, 1, @intCast(@max(timeout_ms, 0)));
            if (rc <= 0) return false;
        }
        const body = s.conn.readV1Frame(s.a) catch {
            s.eof = true;
            return true;
        };
        try s.absorb(body);
        return true;
    }

    fn absorb(s: *Stream, body: []const u8) !void {
        const v = try std.json.parseFromSliceLeaky(Value, s.a, body, .{ .allocate = .alloc_always });
        if (v.object.get("error")) |e| if (e == .object) {
            s.err_message = if (e.object.get("message")) |m| m.string else "error";
            s.eof = true;
            return;
        };
        const r = v.object.get("result") orelse return;
        if (r != .object) return;
        s.frames += 1;
        const o = r.object;
        if (o.get("raw")) |raw| if (raw == .string and raw.string.len > 0) {
            const dec = std.base64.standard.Decoder;
            const buf = try s.a.alloc(u8, try dec.calcSizeForSlice(raw.string));
            try dec.decode(buf, raw.string);
            try s.bytes.appendSlice(s.a, buf);
        };
        if (o.get("pane")) |x| if (x == .integer) {
            s.pane = x.integer;
        };
        if (o.get("active")) |x| if (x == .integer) {
            s.active = x.integer;
        };
        if (o.get("layout_rev")) |x| if (x == .integer) {
            s.rev = x.integer;
        };
        if (o.get("ended")) |x| if (x == .bool and x.bool) {
            s.ended = true;
        };
    }

    fn met(s: *Stream, cond: Until) bool {
        return switch (cond) {
            .frames => |n| s.frames >= n,
            .text => |t| std.mem.indexOf(u8, s.bytes.items, t) != null,
            .rev => |r| s.rev >= r,
            .active => |id| s.active == id,
            .ended => s.ended,
            .eof => s.eof,
        };
    }

    fn waitUntil(s: *Stream, cond: Until, timeout_ms: i64) !void {
        const deadline = nowMs() + timeout_ms;
        while (!s.met(cond)) {
            const left = deadline - nowMs();
            if (left <= 0 or (s.eof and !s.met(cond))) {
                std.debug.print("{s}: timeout waiting for {any}; frames={d} pane={d} active={d} layout_rev={d} ended={} eof={} error={s}\nbytes:\n{s}\n", .{
                    s.label, cond, s.frames, s.pane, s.active, s.rev, s.ended, s.eof, s.err_message, s.bytes.items,
                });
                return error.Timeout;
            }
            _ = try s.pumpOnce(left);
        }
    }

    /// Reads every update that arrives within ms.
    fn drain(s: *Stream, ms: i64) !void {
        const deadline = nowMs() + ms;
        while (nowMs() < deadline) {
            if (!try s.pumpOnce(deadline - nowMs())) if (s.eof) return;
        }
    }

    fn lacks(s: *Stream, text: []const u8) !void {
        if (std.mem.indexOf(u8, s.bytes.items, text) == null) return;
        std.debug.print("{s}: unexpected \"{s}\" in:\n{s}\n", .{ s.label, text, s.bytes.items });
        return error.TestUnexpectedText;
    }
};

fn field(v: Value, name: []const u8) !Value {
    if (v != .object) return error.NotAnObject;
    return v.object.get(name) orelse {
        std.debug.print("missing field \"{s}\" in {f}\n", .{ name, std.json.fmt(v, .{}) });
        return error.MissingField;
    };
}

fn intField(v: Value, name: []const u8) !i64 {
    const x = try field(v, name);
    if (x != .integer) return error.NotAnInteger;
    return x.integer;
}

fn strField(v: Value, name: []const u8) ![]const u8 {
    const x = try field(v, name);
    if (x != .string) return error.NotAString;
    return x.string;
}

fn floatField(v: Value, name: []const u8) !f64 {
    return switch (try field(v, name)) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        else => error.NotANumber,
    };
}

fn boolField(v: Value, name: []const u8) bool {
    if (v != .object) return false;
    const x = v.object.get(name) orelse return false;
    return x == .bool and x.bool;
}

fn parseState(a: A, v: Value) !State {
    const panes = try field(v, "panes");
    if (panes != .array) return error.NotAnArray;
    const ids = try a.alloc(i64, panes.array.items.len);
    for (panes.array.items, ids) |p, *id| {
        id.* = try intField(p, "id");
        // Every pane entry carries the contract fields.
        for ([_][]const u8{ "title", "cwd", "location", "ended", "exit_code" }) |name| _ = try field(p, name);
    }
    std.mem.sort(i64, ids, {}, std.sort.asc(i64));
    return .{
        .layout = try field(v, "layout"),
        .active = try intField(v, "active"),
        .rev = try intField(v, "layout_rev"),
        .ids = ids,
        .panes = panes.array.items,
    };
}

/// A short text form of a layout tree: "1" is a leaf, "(1|2)" is left/right, "(1/2)" is top/bottom.
fn shape(a: A, node: Value) ![]const u8 {
    if (node != .object) return error.BadLayout;
    if (node.object.get("pane")) |p| return std.fmt.allocPrint(a, "{d}", .{p.integer});
    const sa = try shape(a, try field(node, "a"));
    const sb = try shape(a, try field(node, "b"));
    return std.fmt.allocPrint(a, "({s}{c}{s})", .{ sa, @as(u8, if (boolField(node, "vertical")) '/' else '|'), sb });
}

/// The split node with this ID, or null.
fn findSplit(node: Value, id: i64) ?Value {
    if (node != .object) return null;
    if (node.object.get("split")) |s| if (s == .integer and s.integer == id) return node;
    if (node.object.get("a")) |x| if (findSplit(x, id)) |n| return n;
    if (node.object.get("b")) |x| if (findSplit(x, id)) |n| return n;
    return null;
}

fn expectShape(a: A, st: State, want: []const u8) !void {
    const got = try shape(a, st.layout);
    if (std.mem.eql(u8, got, want)) return;
    std.debug.print("layout: want {s}, got {s} ({f})\n", .{ want, got, std.json.fmt(st.layout, .{}) });
    return error.TestUnexpectedLayout;
}

fn expectIds(st: State, want: []const i64) !void {
    try std.testing.expectEqualSlices(i64, want, st.ids);
}

fn expectRatio(st: State, split_id: i64, want: f64) !void {
    const node = findSplit(st.layout, split_id) orelse return error.SplitNotFound;
    try std.testing.expectApproxEqAbs(want, try floatField(node, "ratio"), 1e-9);
}

/// Polls "layout" until it lists exactly the panes in want.
fn waitPanes(t: Term, want: []const i64, timeout_ms: i64) !State {
    const deadline = nowMs() + timeout_ms;
    while (true) {
        const st = try t.layout();
        if (std.mem.eql(i64, st.ids, want)) return st;
        if (nowMs() >= deadline) {
            std.debug.print("{s}: want panes {any}, got {any}\n", .{ t.method("layout"), want, st.ids });
            return error.Timeout;
        }
        args.sleepMs(50);
    }
}

/// The "panes" entry with the ID, or null.
fn paneEntry(st: State, id: i64) !?Value {
    for (st.panes) |p| if (try intField(p, "id") == id) return p;
    return null;
}

/// Polls "layout" until the pane entry reports ended:true (Amendment 1, rule 7).
fn waitEnded(t: Term, id: i64, timeout_ms: i64) !State {
    const deadline = nowMs() + timeout_ms;
    while (true) {
        const st = try t.layout();
        if (try paneEntry(st, id)) |p| {
            if (boolField(p, "ended")) return st;
        } else {
            std.debug.print("{s}: pane {d} left the layout before it ended; ids {any}\n", .{ t.method("layout"), id, st.ids });
            return error.PaneRemoved;
        }
        if (nowMs() >= deadline) {
            std.debug.print("{s}: pane {d} did not end; ids {any}\n", .{ t.method("layout"), id, st.ids });
            return error.Timeout;
        }
        args.sleepMs(50);
    }
}

/// True when the terminal has ended: "layout" fails with NotFound, lists no pane, or lists
/// only ended panes (Amendment 1: the terminal ends only when all panes have ended).
fn terminalGone(t: Term) !bool {
    return switch (try t.call("layout", "")) {
        .err => |e| std.mem.eql(u8, e.message, "NotFound") or std.mem.eql(u8, e.code, "not_found"),
        .ok => |v| blk: {
            const panes = try field(v, "panes");
            if (panes != .array) break :blk false;
            for (panes.array.items) |p| if (!boolField(p, "ended")) break :blk false;
            break :blk true;
        },
    };
}

/// Starts a daemon and a terminal with the prefix, then runs body on the terminal.
fn run(prefix: Prefix, body: *const fn (Term) anyerror!void) !void {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try body(try h.term(prefix));
}

// ── Test bodies ──────────────────────────────────────────────────────────────

// Rules 1 and "attach": attach starts one pane, ID 1, active. A leaf has only "pane" (zero
// fields are left out). Stream: pane 0 selects the first pane, and updates carry pane,
// active and layout_rev.
fn attachHasOnePane(t: Term) !void {
    const st = try t.layout();
    try expectIds(st, &.{1});
    try std.testing.expectEqual(@as(i64, 1), st.active);
    try std.testing.expectEqual(@as(i64, 1), try intField(st.layout, "pane"));
    try std.testing.expectEqual(@as(usize, 1), st.layout.object.count());
    try std.testing.expect(!boolField(st.panes[0], "ended"));
    try std.testing.expect(st.rev >= 0);
    // A second attach keeps the running terminal and its single pane.
    switch (t.prefix) {
        .terminal => _ = try t.h.ok("terminal.attach", "{\"ThreadID\":\"" ++ thread_key ++ "\"}"),
        .tern => _ = try t.ok("attach", ""),
    }
    try expectIds(try t.layout(), &.{1});
    const s = try t.stream(0);
    try std.testing.expectEqual(@as(i64, 1), s.pane);
    try std.testing.expectEqual(@as(i64, 1), s.active);
    try std.testing.expectEqual(st.rev, s.rev);
}

// Rules 1, 4 and 9: split replaces the leaf with {split, ratio 0.5, vertical, a: old, b: new};
// pane and split IDs count up from 1; the new pane is active; "vertical" and "Vertical" both
// work; every split raises layout_rev.
fn splitBuildsTree(t: Term) !void {
    const a = t.h.arena();
    const s0 = try t.layout();
    const s1 = try t.split(0, false); // pane 0 = the active pane (1), "Split right"
    try expectShape(a, s1, "(1|2)");
    try expectIds(s1, &.{ 1, 2 });
    try std.testing.expectEqual(@as(i64, 2), s1.active);
    try std.testing.expectEqual(@as(i64, 1), try intField(s1.layout, "split"));
    try expectRatio(s1, 1, 0.5);
    try std.testing.expect(!boolField(s1.layout, "vertical"));
    try std.testing.expect(s1.rev > s0.rev);

    const s2 = try t.split(1, true); // "Split below" of pane 1
    try expectShape(a, s2, "((1/3)|2)");
    try std.testing.expectEqual(@as(i64, 3), s2.active);
    try std.testing.expect(findSplit(s2.layout, 2) != null);
    try std.testing.expect(boolField(findSplit(s2.layout, 2).?, "vertical"));
    try expectRatio(s2, 2, 0.5);
    try std.testing.expect(s2.rev > s1.rev);

    // The GUI sends the Go field name "Vertical".
    const s3 = try t.state("split", ",\"pane\":2,\"Vertical\":true");
    try expectShape(a, s3, "((1/3)|(2/4))");
    try expectIds(s3, &.{ 1, 2, 3, 4 });
    try std.testing.expectEqual(@as(i64, 4), s3.active);
    try std.testing.expect(findSplit(s3.layout, 3) != null);
    try std.testing.expect(s3.rev > s2.rev);

    // "layout" reports the same state as the last pane RPC reply.
    const now = try t.layout();
    try expectShape(a, now, "((1/3)|(2/4))");
    try std.testing.expectEqual(s3.active, now.active);
    try std.testing.expectEqual(s3.rev, now.rev);
}

// Rule 3 (Amendment 1) and the input row: each pane has KEPHAL_PANE_ID=thread:<ThreadID>:<id>
// or cli:<block_id>:<id>; input with "pane" goes to
// that pane only; input with pane 0 goes to the active pane; each stream carries only its pane.
fn paneEnvAndInput(t: Term) !void {
    _ = try t.split(0, false);
    const p1 = try t.stream(1);
    const p2 = try t.stream(2);
    try std.testing.expectEqual(@as(i64, 1), p1.pane);
    try std.testing.expectEqual(@as(i64, 2), p2.pane);

    try t.input(2, "echo \"P2=[$KEPHAL_PANE_ID]\"\n");
    try p2.waitUntil(.{ .text = try t.fmt("P2=[{s}]", .{try t.paneEnv(2)}) }, shell_ms);
    try t.input(1, "echo \"P1=[$KEPHAL_PANE_ID]\"\n");
    try p1.waitUntil(.{ .text = try t.fmt("P1=[{s}]", .{try t.paneEnv(1)}) }, shell_ms);
    try t.input(0, "echo \"P0=[$KEPHAL_PANE_ID]\"\n");
    try p2.waitUntil(.{ .text = try t.fmt("P0=[{s}]", .{try t.paneEnv(2)}) }, shell_ms);

    try p1.drain(300);
    try p2.drain(300);
    try p1.lacks("P2=");
    try p1.lacks("P0=");
    try p2.lacks("P1=");
}

// Resize row and rule 4: resize changes only the named pane; a new pane starts with the size
// of the pane it splits.
fn resizePerPane(t: Term) !void {
    try t.resize(1, 100, 30);
    _ = try t.split(1, false);
    const p1 = try t.stream(1);
    const p2 = try t.stream(2);
    const probe = "echo \"SZ=[$(stty size)]\"\n";
    try t.input(2, probe);
    try p2.waitUntil(.{ .text = "SZ=[30 100]" }, shell_ms);

    try t.resize(2, 70, 20);
    try t.input(2, "echo \"SZ2=[$(stty size)]\"\n");
    try p2.waitUntil(.{ .text = "SZ2=[20 70]" }, shell_ms);
    try t.input(1, "echo \"SZ1=[$(stty size)]\"\n");
    try p1.waitUntil(.{ .text = "SZ1=[30 100]" }, shell_ms);

    // pane 0 resizes the active pane (2).
    try t.resize(0, 60, 15);
    try t.input(2, "echo \"SZ0=[$(stty size)]\"\n");
    try p2.waitUntil(.{ .text = "SZ0=[15 60]" }, shell_ms);

    // Resize bounds (Amendment 1, as in Go): columns 1..500 and rows 1..200; a size outside
    // fails with InvalidParams and leaves the pane size as it was.
    try t.resize(1, 500, 200);
    try t.resize(1, 1, 1);
    for ([_][2]u16{ .{ 0, 24 }, .{ 501, 24 }, .{ 80, 0 }, .{ 80, 201 } }) |bad| {
        try t.expectError("resize", try t.fmt(",\"pane\":1,\"size\":{{\"Cols\":{d},\"Rows\":{d}}}", .{ bad[0], bad[1] }), "InvalidParams");
    }
    try t.resize(1, 100, 30);
    try t.input(1, "echo \"SZB=[$(stty size)]\"\n");
    try p1.waitUntil(.{ .text = "SZB=[30 100]" }, shell_ms);
}

// Rules 5 and 9, focus row: focus sets the active pane and raises layout_rev; keyboard input
// with pane 0 then goes to the focused pane; unknown pane or split IDs fail with PaneNotFound.
fn focusAndUnknownIds(t: Term) !void {
    _ = try t.split(0, false);
    const s2 = try t.split(0, true);
    try std.testing.expectEqual(@as(i64, 3), s2.active);
    const f = try t.focus(1);
    try std.testing.expectEqual(@as(i64, 1), f.active);
    try std.testing.expect(f.rev > s2.rev);
    try std.testing.expectEqual(@as(i64, 1), (try t.layout()).active);

    const p1 = try t.stream(1);
    try t.input(0, "echo \"F=[$KEPHAL_PANE_ID]\"\n");
    try p1.waitUntil(.{ .text = try t.fmt("F=[{s}]", .{try t.paneEnv(1)}) }, shell_ms);

    try t.expectError("focus", ",\"pane\":99", "PaneNotFound");
    try t.expectError("split", ",\"pane\":99", "PaneNotFound");
    try t.expectError("closePane", ",\"pane\":99", "PaneNotFound");
    try t.expectError("ratio", ",\"split\":99,\"ratio\":0.5", "PaneNotFound");
    try t.expectError("input", ",\"pane\":99,\"input\":\"eA==\"", "PaneNotFound");
    try t.expectError("resize", ",\"pane\":99,\"size\":{\"Cols\":80,\"Rows\":24}", "PaneNotFound");
    // A failed call leaves the layout as it was.
    const after = try t.layout();
    try expectIds(after, &.{ 1, 2, 3 });
    try std.testing.expectEqual(@as(i64, 1), after.active);
}

// Rules 8 and 9: ratio clamps to 0.15..0.85 and raises layout_rev; NaN and infinity fail with
// InvalidParams and change nothing; an unknown split fails with PaneNotFound.
fn ratioClamps(t: Term) !void {
    const s1 = try t.split(0, false);
    const low = try t.ratio(1, "0.05");
    try expectRatio(low, 1, 0.15);
    try std.testing.expect(low.rev > s1.rev);
    const high = try t.ratio(1, "0.95");
    try expectRatio(high, 1, 0.85);
    try std.testing.expect(high.rev > low.rev);
    const mid = try t.ratio(1, "0.3");
    try expectRatio(mid, 1, 0.3);
    // JSON has no NaN literal. std.json reads "NaN" into an f64 as NaN, and 1e999 as infinity.
    try t.expectError("ratio", ",\"split\":1,\"ratio\":\"NaN\"", "InvalidParams");
    try t.expectError("ratio", ",\"split\":1,\"ratio\":1e999", "InvalidParams");
    try t.expectError("ratio", ",\"split\":1,\"ratio\":-1e999", "InvalidParams");
    try t.expectError("ratio", ",\"split\":2,\"ratio\":0.5", "PaneNotFound");
    const now = try t.layout();
    try expectRatio(now, 1, 0.3);
    try std.testing.expectEqual(mid.rev, now.rev);
}

// Rule 5 and Amendment 1 (counting): a terminal has at most 8 panes; the ninth split fails with
// PaneLimit. An ended pane still counts toward the limit.
fn paneLimit(t: Term) !void {
    var st = try t.layout();
    var want: i64 = 2;
    while (want <= 8) : (want += 1) {
        st = try t.split(0, @mod(want, 2) == 0);
        try std.testing.expectEqual(want, st.active);
    }
    try expectIds(st, &.{ 1, 2, 3, 4, 5, 6, 7, 8 });
    try t.expectError("split", ",\"pane\":0", "PaneLimit");
    try t.expectError("split", ",\"pane\":1,\"vertical\":true", "PaneLimit");
    const now = try t.layout();
    try expectIds(now, &.{ 1, 2, 3, 4, 5, 6, 7, 8 });
    try std.testing.expectEqual(@as(i64, 8), now.active);
    try std.testing.expectEqual(st.rev, now.rev);

    // Pane 8 exits. It stays in the layout and still counts, so the limit holds.
    try t.input(8, "exit\n");
    const ended = try waitEnded(t, 8, shell_ms);
    try expectIds(ended, &.{ 1, 2, 3, 4, 5, 6, 7, 8 });
    try t.expectError("split", ",\"pane\":1", "PaneLimit");
}

// Rules 1, 6 and 9 and the stream end: closePane removes the leaf and the sibling takes the
// parent's place; a closed active pane passes focus to the first pane in tree order; the closed
// pane's stream sends ended:true and ends; IDs are not reused; the last pane fails with LastPane.
// Amendment 1 (counting): an ended pane counts for the LastPane check, so the running pane next
// to an ended pane can be closed.
fn closePaneRules(t: Term) !void {
    const a = t.h.arena();
    _ = try t.split(0, false); // (1|2)
    const s2 = try t.split(1, true); // ((1/3)|2), active 3
    try expectShape(a, s2, "((1/3)|2)");
    const p3 = try t.stream(3);

    const c1 = try t.closePane(3);
    try expectShape(a, c1, "(1|2)");
    try expectIds(c1, &.{ 1, 2 });
    try std.testing.expectEqual(@as(i64, 1), c1.active);
    try std.testing.expect(c1.rev > s2.rev);
    try p3.waitUntil(.ended, shell_ms);
    try p3.waitUntil(.eof, shell_ms);
    try t.expectError("closePane", ",\"pane\":3", "PaneNotFound");

    // Closing a pane that is not active keeps the active pane.
    _ = try t.focus(2);
    const c2 = try t.closePane(1);
    try expectShape(a, c2, "2");
    try std.testing.expectEqual(@as(i64, 2), c2.active);

    // Pane 3 and split 2 were used once; the next split gets pane 4 and split 3.
    const s3 = try t.split(0, false);
    try expectShape(a, s3, "(2|4)");
    try std.testing.expectEqual(@as(i64, 3), try intField(s3.layout, "split"));
    try std.testing.expectEqual(@as(i64, 4), s3.active);

    const c3 = try t.closePane(4);
    try expectShape(a, c3, "2");
    try t.expectError("closePane", ",\"pane\":2", "LastPane");
    const now = try t.layout();
    try expectIds(now, &.{2});
    try std.testing.expectEqual(@as(i64, 2), now.active);

    // Pane 5 exits and stays. Closing the running pane 2 is allowed, because pane 5 counts.
    // Pane 2 was active, so the first remaining pane (5) becomes active.
    const s4 = try t.split(0, false);
    try expectShape(a, s4, "(2|5)");
    try t.input(5, "exit\n");
    _ = try waitEnded(t, 5, shell_ms);
    const c4 = try t.closePane(2);
    try expectShape(a, c4, "5");
    try expectIds(c4, &.{5});
    try std.testing.expectEqual(@as(i64, 5), c4.active);
}

// Rules 7, 6 and 9 (Amendment 1) and the stream end: a pane whose process exits stays in the
// layout with ended:true and its exit_code; its stream sends ended:true and ends; layout_rev
// grows. When the active pane exits and a running pane exists, the first running pane in tree
// order becomes active; otherwise active stays. The terminal ends only when all panes ended.
fn exitedPaneStays(t: Term) !void {
    const a = t.h.arena();
    const s1 = try t.split(0, false); // (1|2), active 2
    const p1 = try t.stream(1);
    const p2 = try t.stream(2);
    try t.input(2, "exit 3\n");
    try p2.waitUntil(.ended, shell_ms);
    try p2.waitUntil(.eof, shell_ms);
    const st = try waitEnded(t, 2, shell_ms);
    try expectShape(a, st, "(1|2)");
    try expectIds(st, &.{ 1, 2 });
    const e2 = (try paneEntry(st, 2)).?;
    try std.testing.expectEqual(@as(i64, 3), try intField(e2, "exit_code"));
    try std.testing.expect(!boolField((try paneEntry(st, 1)).?, "ended"));
    try std.testing.expectEqual(@as(i64, 1), st.active);
    try std.testing.expect(st.rev > s1.rev);
    try p1.waitUntil(.{ .rev = st.rev }, heartbeat_ms);
    try std.testing.expect(!p1.ended);
    try std.testing.expect(!try terminalGone(t));

    // Pane 1 still runs.
    try t.input(1, "echo \"ALIVE=[$((40+2))]\"\n");
    try p1.waitUntil(.{ .text = "ALIVE=[42]" }, shell_ms);

    // Split pane 1: ((1/3)|2), active 3. Pane 1 exits; it is not active, so active stays 3.
    const s2 = try t.split(1, true);
    try expectShape(a, s2, "((1/3)|2)");
    try std.testing.expectEqual(@as(i64, 3), s2.active);
    try t.input(1, "exit\n");
    try p1.waitUntil(.ended, shell_ms);
    const st2 = try waitEnded(t, 1, shell_ms);
    try expectIds(st2, &.{ 1, 2, 3 });
    try std.testing.expectEqual(@as(i64, 3), st2.active);
    try std.testing.expect(st2.rev > s2.rev);
    try std.testing.expect(!try terminalGone(t));

    // The last running pane exits: no running pane remains, so the terminal ends. If the
    // terminal still answers "layout", active stays 3.
    try t.input(3, "exit\n");
    const deadline = nowMs() + shell_ms;
    while (!try terminalGone(t)) {
        if (nowMs() >= deadline) return error.Timeout;
        args.sleepMs(50);
    }
    switch (try t.call("layout", "")) {
        .ok => |v| {
            const last = try parseState(a, v);
            if (last.ids.len > 0) try std.testing.expectEqual(@as(i64, 3), last.active);
        },
        .err => {},
    }
}

// Stream rule and rule 9: a layout change sends a heartbeat with the new layout_rev and active
// pane to every open pane stream, also when that pane printed nothing.
fn heartbeatOnLayoutChange(t: Term) !void {
    const p1 = try t.stream(1);
    try p1.drain(300);
    const r0 = p1.rev;

    const started = nowMs();
    const s1 = try t.split(0, false);
    try std.testing.expect(s1.rev > r0);
    try p1.waitUntil(.{ .rev = s1.rev }, heartbeat_ms);
    try p1.waitUntil(.{ .active = 2 }, heartbeat_ms);
    std.debug.print("{s}: heartbeat after split took {d} ms\n", .{ p1.label, nowMs() - started });

    const p2 = try t.stream(2);
    try std.testing.expectEqual(@as(i64, 2), p2.active);
    const f = try t.focus(1);
    try p2.waitUntil(.{ .rev = f.rev }, heartbeat_ms);
    try p2.waitUntil(.{ .active = 1 }, heartbeat_ms);
    try p1.waitUntil(.{ .rev = f.rev }, heartbeat_ms);

    const r = try t.ratio(1, "0.4");
    try p1.waitUntil(.{ .rev = r.rev }, heartbeat_ms);
    try p2.waitUntil(.{ .rev = r.rev }, heartbeat_ms);
}

// Rule 10: terminal.stop (terminal.*) and tern.reopen (tern.pty.*) stop every pane; every pane
// stream ends; the next start has one pane with ID 1.
fn stopEndsAllPanes(t: Term) !void {
    _ = try t.split(0, false);
    _ = try t.split(0, true);
    var streams: [3]*Stream = undefined;
    for (&streams, 1..) |*s, id| s.* = try t.stream(@intCast(id));

    switch (t.prefix) {
        .terminal => {
            _ = try t.h.ok("terminal.stop", "{\"ThreadID\":\"" ++ thread_key ++ "\"}");
            for (streams) |s| try s.waitUntil(.eof, shell_ms);
            try std.testing.expect(try terminalGone(t));
            _ = try t.h.ok("terminal.attach", "{\"ThreadID\":\"" ++ thread_key ++ "\",\"size\":{\"Cols\":80,\"Rows\":24}}");
        },
        .tern => {
            _ = try t.h.ok("tern.reopen", try t.params(",\"size\":{\"Cols\":80,\"Rows\":24}"));
            for (streams) |s| try s.waitUntil(.eof, shell_ms);
            _ = try t.ok("attach", "");
        },
    }
    const st = try t.layout();
    try expectIds(st, &.{1});
    try std.testing.expectEqual(@as(i64, 1), st.active);
    try std.testing.expectEqual(@as(i64, 1), try intField(st.layout, "pane"));
    // The new pane 1 is a fresh process with the pane ID 1.
    const p1 = try t.stream(0);
    try std.testing.expectEqual(@as(i64, 1), p1.pane);
    try t.input(1, "echo \"NEW=[$KEPHAL_PANE_ID]\"\n");
    try p1.waitUntil(.{ .text = try t.fmt("NEW=[{s}]", .{try t.paneEnv(1)}) }, shell_ms);
}

// ── Tests ────────────────────────────────────────────────────────────────────

// Go "tern.send" (Tern DAG preview): text and paste turn LF into CR, so the
// shell runs the line; named keys send control bytes. ctrl+c stops a running
// command: without it, "read" waits forever. A bracketed paste does not run
// the line: the "enter" key does.
fn ternSend(t: Term) !void {
    const s = try t.stream(1);
    try s.waitUntil(.{ .frames = 1 }, shell_ms);
    _ = try t.h.ok("tern.send", try t.fmt("{{\"block_id\":\"{s}\",\"kind\":\"text\",\"value\":\"echo SENT-$((40+2))\\n\"}}", .{t.key}));
    try s.waitUntil(.{ .text = "SENT-42" }, shell_ms);
    _ = try t.h.ok("tern.send", try t.fmt("{{\"block_id\":\"{s}\",\"kind\":\"text\",\"value\":\"read WAIT\"}}", .{t.key}));
    _ = try t.h.ok("tern.send", try t.fmt("{{\"block_id\":\"{s}\",\"kind\":\"keys\",\"value\":\"enter\"}}", .{t.key}));
    try s.drain(300);
    _ = try t.h.ok("tern.send", try t.fmt("{{\"block_id\":\"{s}\",\"kind\":\"keys\",\"value\":\"ctrl+c\"}}", .{t.key}));
    _ = try t.h.ok("tern.send", try t.fmt("{{\"block_id\":\"{s}\",\"kind\":\"paste\",\"value\":\"echo PASTED-$((3+4))\\r\\n\"}}", .{t.key}));
    _ = try t.h.ok("tern.send", try t.fmt("{{\"block_id\":\"{s}\",\"kind\":\"keys\",\"value\":\"enter\"}}", .{t.key}));
    try s.waitUntil(.{ .text = "PASTED-7" }, shell_ms);
    // An unknown kind sends nothing; an unknown block fails.
    _ = try t.h.ok("tern.send", try t.fmt("{{\"block_id\":\"{s}\",\"kind\":\"mouse\",\"value\":\"x\"}}", .{t.key}));
    switch (try t.h.call("tern.send", "{\"block_id\":\"missing\",\"kind\":\"text\",\"value\":\"x\"}")) {
        .ok => return error.TestUnexpectedResult,
        .err => |e| try std.testing.expectEqualStrings("NotFound", e.message),
    }
}

test "terminal panes e2e (tern.pty.*): tern.send sends text, paste and named keys to the block" {
    try run(.tern, ternSend);
}

test "terminal panes e2e (terminal.*): attach starts one pane with ID 1" {
    try run(.terminal, attachHasOnePane);
}
test "terminal panes e2e (tern.pty.*): attach starts one pane with ID 1" {
    try run(.tern, attachHasOnePane);
}
test "terminal panes e2e (terminal.*): split right and below build the split tree" {
    try run(.terminal, splitBuildsTree);
}
test "terminal panes e2e (tern.pty.*): split right and below build the split tree" {
    try run(.tern, splitBuildsTree);
}
test "terminal panes e2e (terminal.*): KEPHAL_PANE_ID and input reach the named pane only" {
    try run(.terminal, paneEnvAndInput);
}
test "terminal panes e2e (tern.pty.*): KEPHAL_PANE_ID and input reach the named pane only" {
    try run(.tern, paneEnvAndInput);
}
test "terminal panes e2e (terminal.*): resize applies per pane" {
    try run(.terminal, resizePerPane);
}
test "terminal panes e2e (tern.pty.*): resize applies per pane" {
    try run(.tern, resizePerPane);
}
test "terminal panes e2e (terminal.*): focus moves input and unknown IDs fail with PaneNotFound" {
    try run(.terminal, focusAndUnknownIds);
}
test "terminal panes e2e (tern.pty.*): focus moves input and unknown IDs fail with PaneNotFound" {
    try run(.tern, focusAndUnknownIds);
}
test "terminal panes e2e (terminal.*): ratio clamps to 0.15..0.85 and rejects NaN" {
    try run(.terminal, ratioClamps);
}
test "terminal panes e2e (tern.pty.*): ratio clamps to 0.15..0.85 and rejects NaN" {
    try run(.tern, ratioClamps);
}
test "terminal panes e2e (terminal.*): the ninth pane fails with PaneLimit" {
    try run(.terminal, paneLimit);
}
test "terminal panes e2e (tern.pty.*): the ninth pane fails with PaneLimit" {
    try run(.tern, paneLimit);
}
test "terminal panes e2e (terminal.*): closePane removes the leaf and refuses the last pane" {
    try run(.terminal, closePaneRules);
}
test "terminal panes e2e (tern.pty.*): closePane removes the leaf and refuses the last pane" {
    try run(.tern, closePaneRules);
}
test "terminal panes e2e (terminal.*): an exited pane stays until all panes end" {
    try run(.terminal, exitedPaneStays);
}
test "terminal panes e2e (tern.pty.*): an exited pane stays until all panes end" {
    try run(.tern, exitedPaneStays);
}
test "terminal panes e2e (terminal.*): layout changes send a heartbeat to other pane streams" {
    try run(.terminal, heartbeatOnLayoutChange);
}
test "terminal panes e2e (tern.pty.*): layout changes send a heartbeat to other pane streams" {
    try run(.tern, heartbeatOnLayoutChange);
}
test "terminal panes e2e (terminal.*): terminal.stop ends all panes and a new attach has one pane" {
    try run(.terminal, stopEndsAllPanes);
}
test "terminal panes e2e (tern.pty.*): tern.reopen ends all panes and the new start has one pane" {
    try run(.tern, stopEndsAllPanes);
}
