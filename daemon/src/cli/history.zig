//! `kephal history`: print the conversation of a thread from the daemon.
//!
//! Output is plain text, a key-marker table (--markers), JSON (--json) or a thread list (--list).
//! When stdin and stdout are terminals and no output flag is set, history_viewer.zig opens
//! the keyboard viewer of the Go CLI.
//! The marker and line rules follow the Go viewer (internal/cli/history_viewer.go)
//! at the terminal width, or at width 80 when stdout is not a terminal.
const std = @import("std");
const cli = @import("registry.zig");
const args = @import("args.zig");
const tty_viewer = @import("history_viewer.zig");

const Value = std.json.Value;
const Allocator = std.mem.Allocator;

const Flag = args.Flag;

pub const commands = [_]cli.Command{
    .{ .command = "history", .run = run },
};

pub const subs = [_]args.Sub{
    .{ .path = "history", .flags = &history_flags, .run = cmdHistory, .args = "[thread_id]", .max_args = 1, .errors = .go_history, .usage = usage_text, .help = "Print the conversation of a thread (default: the most recent one)." },
};

pub const history_flags = [_]Flag{
    .{ .flag = "--list" },
    .{ .flag = "--limit", .value = true },
    .{ .flag = "--markers" },
    .{ .flag = "--plain" },
    .{ .flag = "--json" },
    .{ .flag = "--top" },
};

const usage_text =
    \\Usage: kephal history [thread_id] [--list] [--limit N] [--markers] [--plain] [--json] [--top]
    \\  --list      list conversation threads
    \\  --limit N   load at most N timeline entries (default 400)
    \\  --markers   print the key-marker table
    \\  --plain     print the transcript as plain text
    \\  --json      print thread, entries, markers and approvals as JSON
    \\  --top       open the terminal viewer at the first line (default: the latest message)
    \\
    \\Interactive keyboard navigation (TTY):
    \\  j/k, Up/Down    Scroll line      Space/b, PgDn/PgUp  Scroll page
    \\  g/G, Home/End   Top / Latest     ]/n, [/p            Next / Prev key message
    \\  u/U             User message     e/E                 Error / Interrupted
    \\  w/W             Waiting input    m / Tab             Key message picker
    \\  ? / h           Help             q / Ctrl+C          Quit
;

/// Go history_tty_*.go: 80 columns when the output is not a terminal.
const view_width = 80;
/// The snapshot and history RPCs return at most this many entries per page.
const page_limit = 300;

fn run(ctx: *const cli.Ctx) anyerror!u8 {
    return args.runSub(ctx, subs[0], ctx.args);
}

fn cmdHistory(c: *args.Call) anyerror!u8 {
    const ctx = c.ctx;
    const a = ctx.a;
    const p = &c.p;
    const limit = parseLimit(if (p.has("--limit")) p.get("--limit") else null);
    const query = if (p.positionals.items.len == 1) std.mem.trim(u8, p.positionals.items[0], " \t\r\n") else "";

    args.ensureDaemon(ctx);
    var arena_state: std.heap.ArenaAllocator = .init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const overview = try callJson(ctx, arena, "snapshot", "{\"SkipExtras\":true}");
    const threads = arrayField(overview, "Threads");
    if (p.has("--list")) {
        try renderThreadList(arena, ctx.out, threads, p.has("--json"));
        return args.exit_ok;
    }

    const thread = resolveThread(arena, threads, query) catch |err| switch (err) {
        error.NoThreads => args.fail("no conversation threads found", .{}),
        error.Ambiguous => args.fail("ambiguous thread prefix \"{s}\" ({d} matches)", .{ query, countPrefix(threads, query) }),
        else => return err,
    };
    const thread_id = str(thread, "ID");
    const hist = try loadHistory(ctx, arena, thread_id, limit);
    // Thread metadata from the thread snapshot is newer than the overview.
    var thread_value = thread;
    for (arrayField(hist.snapshot, "Threads")) |th| {
        if (std.mem.eql(u8, str(th, "ID"), thread_id)) thread_value = th;
    }
    const approvals = try filterApprovals(arena, arrayField(hist.snapshot, "Approvals"), thread_id);
    var v = Viewer{ .a = arena, .thread = thread_value, .entries = hist.entries.items, .runs = arrayField(hist.snapshot, "Runs"), .approvals = approvals, .has_older = hist.has_older };
    v.cw = tty_viewer.contentWidth(tty_viewer.outputSize().width);
    try v.build();

    if (p.has("--json")) {
        var markers: std.json.Array = .empty;
        for (v.markers.items) |m| try markers.append(arena, try m.toValue(arena));
        var obj: std.json.ObjectMap = .empty;
        try obj.put(arena, "thread", thread_value);
        try obj.put(arena, "has_older", .{ .bool = hist.has_older });
        try obj.put(arena, "entries", .{ .array = hist.entries });
        try obj.put(arena, "markers", .{ .array = markers });
        try obj.put(arena, "approvals", .{ .array = approvalsArray(arena, approvals) });
        try std.json.Stringify.value(Value{ .object = obj }, .{ .whitespace = .indent_2 }, ctx.out);
        try ctx.out.writeAll("\n");
        return args.exit_ok;
    }
    if (p.has("--markers")) {
        try v.renderMarkersTable(ctx.out);
        return args.exit_ok;
    }
    if (!p.has("--plain") and tty_viewer.interactive()) {
        try tty_viewer.run(ctx.out, &v, p.has("--top"));
        return args.exit_ok;
    }
    try v.renderPlain(ctx.out);
    return args.exit_ok;
}

fn parseLimit(raw: ?[]const u8) usize {
    const s = raw orelse return 400;
    const n = std.fmt.parseInt(i64, std.mem.trim(u8, s, " \t"), 10) catch args.fail("invalid --limit value \"{s}\"", .{s});
    if (n <= 0) args.fail("invalid --limit value \"{s}\"", .{s});
    return @intCast(n);
}

fn callJson(ctx: *const cli.Ctx, arena: Allocator, method: []const u8, params: []const u8) !Value {
    const body = args.callOrExit(ctx, method, params);
    defer ctx.a.free(body);
    return std.json.parseFromSliceLeaky(Value, arena, body, .{ .allocate = .alloc_always });
}

// ── JSON helpers ──────────────────────────────────────────────────────

pub fn str(v: Value, key: []const u8) []const u8 {
    if (v != .object) return "";
    const f = v.object.get(key) orelse return "";
    return if (f == .string) f.string else "";
}

fn int(v: Value, key: []const u8) ?i64 {
    if (v != .object) return null;
    const f = v.object.get(key) orelse return null;
    return switch (f) {
        .integer => |i| i,
        .float => |x| @intFromFloat(x),
        else => null,
    };
}

fn boolField(v: Value, key: []const u8) bool {
    if (v != .object) return false;
    const f = v.object.get(key) orelse return false;
    return f == .bool and f.bool;
}

fn arrayField(v: Value, key: []const u8) []Value {
    if (v != .object) return &.{};
    const f = v.object.get(key) orelse return &.{};
    return if (f == .array) f.array.items else &.{};
}

pub fn firstNonEmpty(vals: []const []const u8) []const u8 {
    for (vals) |s| {
        const t = std.mem.trim(u8, s, " \t\r\n");
        if (t.len > 0) return t;
    }
    return "";
}

// ── thread list and lookup ────────────────────────────────────────────

fn newerFirst(_: void, x: Value, y: Value) bool {
    const lx = str(x, "LastActiveAt");
    const ly = str(y, "LastActiveAt");
    const ord = std.mem.order(u8, lx, ly);
    if (ord != .eq) return ord == .gt;
    return std.mem.lessThan(u8, str(x, "ID"), str(y, "ID"));
}

fn renderThreadList(arena: Allocator, out: *std.Io.Writer, threads: []Value, as_json: bool) !void {
    const ordered = try arena.dupe(Value, threads);
    std.mem.sort(Value, ordered, {}, newerFirst);
    if (as_json) {
        var arr: std.json.Array = .empty;
        try arr.appendSlice(arena, ordered);
        try std.json.Stringify.value(Value{ .array = arr }, .{ .whitespace = .indent_2 }, out);
        try out.writeAll("\n");
        return;
    }
    if (ordered.len == 0) {
        try out.writeAll("No conversation threads found.\n");
        return;
    }
    for (ordered) |th| {
        const title = firstNonEmpty(&.{ str(th, "Title"), "(untitled)" });
        const rt = firstNonEmpty(&.{ str(th, "Runtime"), "agent" });
        try out.print("{s}  {s}  {s}  {s}\n", .{ try padRight(arena, str(th, "ID"), 26), try padRight(arena, rt, 8), try padRight(arena, listTime(str(th, "LastActiveAt")), 16), title });
    }
}

/// "2006-01-02T15:04:05Z" -> "2006-01-02 15:04" (UTC; Go prints local time).
fn listTime(ts: []const u8) []const u8 {
    if (ts.len < 16 or std.mem.startsWith(u8, ts, "0001-")) return "";
    return ts[0..16];
}

fn padRight(a: Allocator, s: []const u8, n: usize) ![]const u8 {
    if (s.len >= n) return s;
    const out = try a.alloc(u8, n);
    @memcpy(out[0..s.len], s);
    @memset(out[s.len..], ' ');
    return out;
}

fn countPrefix(threads: []Value, query: []const u8) usize {
    var n: usize = 0;
    for (threads) |th| {
        if (std.ascii.startsWithIgnoreCase(str(th, "ID"), query)) n += 1;
    }
    return n;
}

/// Empty query: the most recent thread. Else an exact ID, then a unique prefix, then the query as an ID
/// (archived threads are not in the overview but the snapshot still serves them).
fn resolveThread(arena: Allocator, threads: []Value, query: []const u8) !Value {
    if (threads.len == 0 and query.len == 0) return error.NoThreads;
    if (query.len == 0) {
        var best = threads[0];
        for (threads[1..]) |th| {
            if (std.mem.order(u8, str(th, "LastActiveAt"), str(best, "LastActiveAt")) == .gt) best = th;
        }
        return best;
    }
    for (threads) |th| if (std.mem.eql(u8, str(th, "ID"), query)) return th;
    var match: ?Value = null;
    const n = countPrefix(threads, query);
    if (n > 1) return error.Ambiguous;
    for (threads) |th| {
        if (std.ascii.startsWithIgnoreCase(str(th, "ID"), query)) match = th;
    }
    if (match) |m| return m;
    var obj: std.json.ObjectMap = .empty;
    try obj.put(arena, "ID", .{ .string = query });
    return .{ .object = obj };
}

// ── history loading ───────────────────────────────────────────────────

const History = struct {
    snapshot: Value,
    entries: std.json.Array,
    has_older: bool,
};

/// Loads the newest `limit` entries: the thread snapshot, then older "history" pages.
fn loadHistory(ctx: *const cli.Ctx, arena: Allocator, thread_id: []const u8, limit: usize) !History {
    const params = try std.json.Stringify.valueAlloc(arena, .{ .ThreadID = thread_id, .Limit = @min(limit, page_limit), .SkipExtras = true }, .{});
    const snap = try callJson(ctx, arena, "snapshot", params);
    var entries: std.json.Array = .empty;
    try entries.appendSlice(arena, arrayField(snap, "Timeline"));
    var has_older = boolField(snap, "HasOlder");
    if (entries.items.len > limit) {
        const drop = entries.items.len - limit;
        std.mem.copyForwards(Value, entries.items[0..limit], entries.items[drop..]);
        entries.shrinkRetainingCapacity(limit);
        has_older = true;
    }
    while (has_older and entries.items.len > 0 and entries.items.len < limit) {
        const before = int(entries.items[0], "Seq") orelse break;
        if (before <= 1) break;
        const need = @min(page_limit, limit - entries.items.len);
        const hp = try std.json.Stringify.valueAlloc(arena, .{ .ThreadID = thread_id, .Before = before, .Limit = need }, .{});
        const page = try callJson(ctx, arena, "history", hp);
        const older = arrayField(page, "Entries");
        if (older.len == 0) {
            has_older = false;
            break;
        }
        try entries.insertSlice(arena, 0, older);
        has_older = boolField(page, "HasOlder");
    }
    return .{ .snapshot = snap, .entries = entries, .has_older = has_older };
}

fn filterApprovals(arena: Allocator, approvals: []Value, thread_id: []const u8) ![]Value {
    var out: std.ArrayList(Value) = .empty;
    for (approvals) |ap| {
        const tid = str(ap, "ThreadID");
        if (tid.len == 0 or std.mem.eql(u8, tid, thread_id)) try out.append(arena, ap);
    }
    return out.items;
}

fn approvalsArray(arena: Allocator, approvals: []Value) std.json.Array {
    var arr: std.json.Array = .empty;
    arr.appendSlice(arena, approvals) catch {};
    return arr;
}

// ── viewer layout (Go historyViewer.rebuildLayout) ────────────────────

pub const MarkerKind = enum {
    user,
    @"error",
    interrupted,
    waiting,

    fn name(k: MarkerKind) []const u8 {
        return @tagName(k);
    }
    pub fn tag(k: MarkerKind) []const u8 {
        return switch (k) {
            .user => "USER",
            .@"error" => "ERROR",
            .interrupted => "INT",
            .waiting => "WAIT",
        };
    }
    pub fn label(k: MarkerKind) []const u8 {
        return switch (k) {
            .user => "User",
            .@"error" => "Error",
            .interrupted => "Interrupted",
            .waiting => "Waiting",
        };
    }
};

pub const Marker = struct {
    index: usize,
    kind: MarkerKind,
    entry_id: []const u8,
    line: usize,
    title: []const u8,
    preview: []const u8,
    pending: bool,

    /// Go historyMarker JSON: index, kind, entry_id (omitempty), line, title, preview (omitempty), pending (omitempty).
    fn toValue(m: Marker, arena: Allocator) !Value {
        var obj: std.json.ObjectMap = .empty;
        try obj.put(arena, "index", .{ .integer = @intCast(m.index) });
        try obj.put(arena, "kind", .{ .string = m.kind.name() });
        if (m.entry_id.len > 0) try obj.put(arena, "entry_id", .{ .string = m.entry_id });
        try obj.put(arena, "line", .{ .integer = @intCast(m.line) });
        try obj.put(arena, "title", .{ .string = m.title });
        if (m.preview.len > 0) try obj.put(arena, "preview", .{ .string = m.preview });
        if (m.pending) try obj.put(arena, "pending", .{ .bool = true });
        return .{ .object = obj };
    }
};

pub const Viewer = struct {
    a: Allocator,
    thread: Value,
    entries: []Value,
    runs: []Value,
    approvals: []Value,
    has_older: bool,
    lines: std.ArrayList([]const u8) = .empty,
    /// The same lines with ANSI colors (Go historyRenderedLine.ansi). history_viewer.zig draws them.
    ansi: std.ArrayList([]const u8) = .empty,
    markers: std.ArrayList(Marker) = .empty,
    /// Go contentWidth: the width minus the scrollbar rail (3 columns) when width >= 54.
    cw: usize = view_width - 3,

    /// Go rebuildLayout. A second call replaces the lines and markers (history_viewer.zig calls it on resize).
    pub fn build(v: *Viewer) !void {
        const a = v.a;
        v.lines.clearRetainingCapacity();
        v.ansi.clearRetainingCapacity();
        v.markers.clearRetainingCapacity();
        if (v.has_older) {
            try v.line("(earlier messages exist; rerun with larger --limit to load more)", "2");
            try v.blank();
        }
        const pending = try pendingAsyncAsks(a, v.entries);
        for (v.entries) |e| {
            const kind = str(e, "Kind");
            const text = std.mem.trim(u8, str(e, "Text"), " \t\r\n");
            if (eqAny(kind, &.{ "usage", "changes" })) continue;
            if (eqAny(kind, &.{ "input", "user", "steer" })) {
                var body = text;
                const atts = arrayField(e, "Attachments");
                if (body.len == 0 and atts.len > 0) {
                    body = try std.fmt.allocPrint(a, "[{d} attachment(s): {s}]", .{ atts.len, firstNonEmpty(&.{ str(atts[0], "Name"), "file" }) });
                }
                var lbl: []const u8 = "You";
                if (std.mem.eql(u8, kind, "steer")) {
                    lbl = "Steering";
                } else if (std.mem.trim(u8, str(e, "Title"), " ").len > 0 and !std.ascii.eqlIgnoreCase(std.mem.trim(u8, str(e, "Title"), " "), "user")) {
                    lbl = std.mem.trim(u8, str(e, "Title"), " ");
                }
                const hp = try splitHeadline(a, body, lbl);
                const idx = try v.addMarker(.user, str(e, "ID"), hp.title, hp.prev, false);
                try v.line(try std.fmt.allocPrint(a, "[{s} #{d}] {s}", .{ MarkerKind.user.tag(), idx + 1, lbl }), "1;36");
                if (body.len > 0) try v.wrapped(body, "  ", "");
                try v.blank();
            } else if (std.mem.eql(u8, kind, "assistant")) {
                if (text.len == 0) continue;
                try v.line(try std.fmt.allocPrint(a, "[{s}]", .{firstNonEmpty(&.{ str(e, "Title"), str(e, "Runtime"), str(v.thread, "Runtime"), "Assistant" })}), "1;32");
                try v.wrapped(text, "  ", "");
                try v.blank();
            } else if (std.mem.eql(u8, kind, "reasoning")) {
                if (text.len == 0) continue;
                try v.line(try std.fmt.allocPrint(a, "[thinking] {s}", .{try truncateRunes(a, oneLine(text), @max(24, v.cw -| 14))}), "2;35");
                try v.blank();
            } else if (eqAny(kind, &.{ "tool", "command", "mcp", "file_change" })) {
                const title = firstNonEmpty(&.{ str(e, "Title"), kind });
                const status = firstNonEmpty(&.{ str(e, "Status"), "done" });
                const low = try std.ascii.allocLowerString(a, status);
                const exit_code = int(e, "ExitCode");
                const failed = std.mem.startsWith(u8, low, "failed") or std.mem.eql(u8, low, "error") or std.mem.eql(u8, low, "rejected") or (exit_code != null and exit_code.? != 0);
                if (failed) {
                    const detail = firstNonEmpty(&.{ str(e, "OutputTail"), str(e, "OutputHead"), str(e, "Text") });
                    const hp = try splitHeadline(a, firstNonEmpty(&.{try std.fmt.allocPrint(a, "{s}: {s}", .{ title, oneLine(detail) })}), title);
                    const idx = try v.addMarker(.@"error", str(e, "ID"), hp.title, hp.prev, false);
                    try v.line(try std.fmt.allocPrint(a, "[{s} #{d}] Tool {s} ({s})", .{ MarkerKind.@"error".tag(), idx + 1, title, status }), "1;31");
                    if (detail.len > 0) try v.wrapped(try truncateRunes(a, detail, 240), "  ", "2");
                    try v.blank();
                } else {
                    try v.line(try std.fmt.allocPrint(a, "· {s} ({s})", .{ title, status }), "2");
                }
            } else if (std.mem.eql(u8, kind, "result")) {
                const st = std.mem.trim(u8, str(e, "Status"), " ");
                if (std.mem.eql(u8, st, "completed") and text.len == 0) continue;
                if (std.mem.eql(u8, st, "failed")) {
                    const hp = try splitHeadline(a, text, "Runtime error");
                    const idx = try v.addMarker(.@"error", str(e, "ID"), hp.title, hp.prev, false);
                    try v.line(try std.fmt.allocPrint(a, "[{s} #{d}] Failed", .{ MarkerKind.@"error".tag(), idx + 1 }), "1;31");
                    if (text.len > 0) try v.wrapped(text, "  ", "31");
                    try v.blank();
                } else if (eqAny(st, &.{ "interrupted", "cancelled", "needs_reconcile" })) {
                    const hp = try splitHeadline(a, text, st);
                    const idx = try v.addMarker(.interrupted, str(e, "ID"), hp.title, hp.prev, false);
                    try v.line(try std.fmt.allocPrint(a, "[{s} #{d}] {s}", .{ MarkerKind.interrupted.tag(), idx + 1, try std.ascii.allocUpperString(a, st) }), "1;33");
                    if (text.len > 0) try v.wrapped(text, "  ", "33");
                    try v.blank();
                } else if (text.len > 0) {
                    try v.line(try std.fmt.allocPrint(a, "[result] {s}", .{oneLine(text)}), "2");
                    try v.blank();
                }
            } else if (std.mem.eql(u8, kind, "error")) {
                const hp = try splitHeadline(a, text, firstNonEmpty(&.{ str(e, "Title"), "Error" }));
                const idx = try v.addMarker(.@"error", str(e, "ID"), hp.title, hp.prev, false);
                try v.line(try std.fmt.allocPrint(a, "[{s} #{d}] Error", .{ MarkerKind.@"error".tag(), idx + 1 }), "1;31");
                if (text.len > 0) try v.wrapped(text, "  ", "31");
                try v.blank();
            } else if (eqAny(kind, &.{ "event", "diagnostic" })) {
                const title_key = try std.ascii.allocLowerString(a, std.mem.trim(u8, str(e, "Title"), " \t"));
                if (std.mem.eql(u8, title_key, "async_user_input")) {
                    const ask = try asyncAskText(a, str(e, "Text"));
                    const is_pending = pending.contains(str(e, "ID"));
                    const idx = try v.addMarker(.waiting, str(e, "ID"), ask.title, ask.prev, is_pending);
                    try v.line(try std.fmt.allocPrint(a, "[{s} #{d}] Waiting for input{s}", .{ MarkerKind.waiting.tag(), idx + 1, if (is_pending) " (pending)" else "" }), "1;35");
                    try v.wrapped(ask.title, "  ", "");
                    if (ask.prev.len > 0) try v.wrapped(ask.prev, "  ", "2");
                    try v.blank();
                } else if (std.mem.eql(u8, title_key, "interrupt")) {
                    const msg = try eventMessage(a, str(e, "Text"));
                    const hp = try splitHeadline(a, msg, "Interrupted");
                    const idx = try v.addMarker(.interrupted, str(e, "ID"), hp.title, hp.prev, false);
                    try v.line(try std.fmt.allocPrint(a, "[{s} #{d}] Interrupt", .{ MarkerKind.interrupted.tag(), idx + 1 }), "1;33");
                    if (msg.len > 0) try v.wrapped(msg, "  ", "33");
                    try v.blank();
                } else if (std.mem.eql(u8, title_key, "error") or std.ascii.eqlIgnoreCase(str(e, "Status"), "failed") or hardRateLimit(a, title_key, str(e, "Status"), str(e, "Text"))) {
                    const msg = try eventMessage(a, str(e, "Text"));
                    const hp = try splitHeadline(a, msg, firstNonEmpty(&.{ str(e, "Title"), "Runtime error" }));
                    const idx = try v.addMarker(.@"error", str(e, "ID"), hp.title, hp.prev, false);
                    try v.line(try std.fmt.allocPrint(a, "[{s} #{d}] {s}", .{ MarkerKind.@"error".tag(), idx + 1, firstNonEmpty(&.{ str(e, "Title"), "Error" }) }), "1;31");
                    if (msg.len > 0) try v.wrapped(msg, "  ", "31");
                    try v.blank();
                }
            }
        }
        // Pending approvals of this thread close the transcript.
        for (v.approvals) |ap| {
            const st = str(ap, "State");
            if (st.len > 0 and !std.ascii.eqlIgnoreCase(st, "pending")) continue;
            const title = firstNonEmpty(&.{ str(ap, "Summary"), str(ap, "Title"), str(ap, "Method"), str(ap, "Kind"), "Waiting for approval" });
            const hp = try splitHeadline(a, title, "Waiting for approval");
            const prev = firstNonEmpty(&.{ hp.prev, str(ap, "Detail") });
            const idx = try v.addMarker(.waiting, str(ap, "ID"), hp.title, prev, true);
            try v.line(try std.fmt.allocPrint(a, "[{s} #{d}] Waiting for approval (pending)", .{ MarkerKind.waiting.tag(), idx + 1 }), "1;35");
            try v.wrapped(hp.title, "  ", "");
            if (prev.len > 0) try v.wrapped(prev, "  ", "2");
            try v.blank();
        }
        // An interrupted or unreconciled last run without its own marker.
        if (v.entries.len > 0) {
            const last_run = str(v.entries[v.entries.len - 1], "RunID");
            for (v.runs) |r| {
                if (!std.mem.eql(u8, str(r, "ID"), last_run) or last_run.len == 0) continue;
                const st = str(r, "State");
                if (!std.mem.eql(u8, st, "interrupted") and !std.mem.eql(u8, st, "needs_reconcile")) continue;
                var has_int = false;
                for (v.markers.items) |m| if (m.kind == .interrupted) {
                    has_int = true;
                };
                if (!has_int) {
                    const idx = try v.addMarker(.interrupted, last_run, "Run needs reconcile", "", true);
                    try v.line(try std.fmt.allocPrint(a, "[{s} #{d}] Needs reconcile", .{ MarkerKind.interrupted.tag(), idx + 1 }), "1;33");
                }
            }
        }
        while (v.lines.items.len > 1 and v.lines.items[v.lines.items.len - 1].len == 0) {
            _ = v.lines.pop();
            _ = v.ansi.pop();
        }
        if (v.lines.items.len == 0) try v.line("(no messages in this conversation)", "2");
    }

    fn addMarker(v: *Viewer, kind: MarkerKind, entry_id: []const u8, title: []const u8, prev: []const u8, pending: bool) !usize {
        const idx = v.markers.items.len;
        try v.markers.append(v.a, .{ .index = idx + 1, .kind = kind, .entry_id = entry_id, .line = v.lines.items.len, .title = title, .preview = prev, .pending = pending });
        return idx;
    }

    /// Go appendStyledLine: wrap text at cw; ansi_code colors each non-empty row.
    fn line(v: *Viewer, text: []const u8, ansi_code: []const u8) !void {
        for (try wrapDisplay(v.a, text, v.cw)) |l| try v.push("", l, ansi_code);
    }

    fn blank(v: *Viewer) !void {
        if (v.lines.items.len > 0 and v.lines.items[v.lines.items.len - 1].len != 0) try v.push("", "", "");
    }

    /// Go appendWrappedBlock: the indent stays uncolored.
    fn wrapped(v: *Viewer, text: []const u8, indent: []const u8, ansi_code: []const u8) !void {
        const body_w = @max(8, v.cw -| displayWidth(indent));
        const norm = try std.mem.replaceOwned(u8, v.a, text, "\r\n", "\n");
        var it = std.mem.splitScalar(u8, norm, '\n');
        while (it.next()) |raw| {
            for (try wrapDisplay(v.a, raw, body_w)) |l| try v.push(indent, l, ansi_code);
        }
    }

    fn push(v: *Viewer, indent: []const u8, l: []const u8, ansi_code: []const u8) !void {
        const plain = if (indent.len == 0) l else try std.mem.concat(v.a, u8, &.{ indent, l });
        try v.lines.append(v.a, plain);
        const styled = if (ansi_code.len > 0 and l.len > 0)
            try std.fmt.allocPrint(v.a, "{s}\x1b[{s}m{s}\x1b[0m", .{ indent, ansi_code, l })
        else
            plain;
        try v.ansi.append(v.a, styled);
    }

    pub fn renderPlain(v: *Viewer, out: *std.Io.Writer) !void {
        const title = firstNonEmpty(&.{ str(v.thread, "Title"), str(v.thread, "ID"), "Conversation" });
        try out.print("=== Kephal History: {s} ({d} lines, {d} key markers) ===\n\n", .{ title, v.lines.items.len, v.markers.items.len });
        for (v.lines.items) |l| {
            try out.writeAll(l);
            try out.writeAll("\n");
        }
    }

    fn renderMarkersTable(v: *Viewer, out: *std.Io.Writer) !void {
        const title = firstNonEmpty(&.{ str(v.thread, "Title"), str(v.thread, "ID"), "Conversation" });
        try out.print("Key markers for {s} ({d} total):\n", .{ title, v.markers.items.len });
        if (v.markers.items.len == 0) {
            try out.writeAll("  (none)\n");
            return;
        }
        const total: f64 = @floatFromInt(@max(1, v.lines.items.len -| 1));
        for (v.markers.items) |m| {
            const pct: i64 = std.math.clamp(@as(i64, @intFromFloat(@round(@as(f64, @floatFromInt(m.line)) * 100.0 / total))), 0, 100);
            try out.print("  #{d}  {s}  L{d: <4} ({d: >3}%){s}  {s}\n", .{ m.index, try padRight(v.a, m.kind.label(), 11), m.line + 1, pct, if (m.pending) " [PENDING]" else "", m.title });
        }
    }
};

fn eqAny(s: []const u8, list: []const []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, s, x)) return true;
    return false;
}

/// Async asks after the last user input are still waiting for an answer.
fn pendingAsyncAsks(a: Allocator, entries: []Value) !std.StringHashMapUnmanaged(void) {
    var pending: std.StringHashMapUnmanaged(void) = .empty;
    for (entries) |e| {
        const kind = str(e, "Kind");
        if (eqAny(kind, &.{ "input", "user", "steer" })) {
            pending.clearRetainingCapacity();
            continue;
        }
        if (std.mem.eql(u8, kind, "event") and std.ascii.eqlIgnoreCase(std.mem.trim(u8, str(e, "Title"), " "), "async_user_input") and str(e, "ID").len > 0) {
            try pending.put(a, str(e, "ID"), {});
        }
    }
    return pending;
}

const Headline = struct { title: []const u8, prev: []const u8 };

/// Go splitCLIHeadline: the first non-empty line (96 runes) and the next two joined (120 runes).
fn splitHeadline(a: Allocator, raw: []const u8, fallback: []const u8) !Headline {
    var non_empty: [3][]const u8 = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |ln| {
        const t = std.mem.trim(u8, ln, " \t\r");
        if (t.len == 0) continue;
        non_empty[n] = t;
        n += 1;
        if (n == 3) break;
    }
    if (n == 0) return .{ .title = fallback, .prev = "" };
    const title = try truncateRunes(a, non_empty[0], 96);
    const prev = if (n > 1) try truncateRunes(a, try std.mem.join(a, " ", non_empty[1..n]), 120) else "";
    return .{ .title = title, .prev = prev };
}

fn asyncAskText(a: Allocator, raw: []const u8) !Headline {
    const Payload = struct {
        questions: []const struct {
            header: []const u8 = "",
            question: []const u8 = "",
            options: []const struct { label: []const u8 = "" } = &.{},
        } = &.{},
    };
    if (std.json.parseFromSliceLeaky(Payload, a, std.mem.trim(u8, raw, " \t\r\n"), .{ .ignore_unknown_fields = true, .allocate = .alloc_always })) |p| {
        if (p.questions.len > 0) {
            const q = p.questions[0];
            const title = firstNonEmpty(&.{ q.question, q.header, "Waiting for input" });
            var opts: std.ArrayList([]const u8) = .empty;
            for (q.options) |o| {
                const l = std.mem.trim(u8, o.label, " \t");
                if (l.len > 0) try opts.append(a, l);
            }
            return .{ .title = try truncateRunes(a, oneLine(title), 120), .prev = try std.mem.join(a, " · ", opts.items) };
        }
    } else |_| {}
    return splitHeadline(a, raw, "Waiting for input");
}

fn eventMessage(a: Allocator, raw: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.startsWith(u8, trimmed, "{")) {
        if (std.json.parseFromSliceLeaky(Value, a, trimmed, .{ .allocate = .alloc_always })) |obj| {
            for ([_][]const u8{ "message", "error", "detail", "summary", "rationale", "status" }) |key| {
                const val = std.mem.trim(u8, str(obj, key), " \t\r\n");
                if (val.len > 0) return val;
            }
        } else |_| {}
    }
    return trimmed;
}

fn hardRateLimit(a: Allocator, title_key: []const u8, status: []const u8, raw: []const u8) bool {
    if (!std.mem.eql(u8, title_key, "ratelimit")) return false;
    if (std.ascii.eqlIgnoreCase(status, "failed")) return true;
    const obj = std.json.parseFromSliceLeaky(Value, a, std.mem.trim(u8, raw, " \t\r\n"), .{ .allocate = .alloc_always }) catch return false;
    if (boolField(obj, "depleted")) return true;
    if (obj == .object) if (obj.object.get("usedPercent")) |u| return switch (u) {
        .integer => |i| i >= 100,
        .float => |f| f >= 100,
        else => false,
    };
    return false;
}

/// Go oneLineSummary: the first line, trimmed.
fn oneLine(s: []const u8) []const u8 {
    const t = std.mem.trim(u8, s, " \t\r\n");
    const end = std.mem.indexOfScalar(u8, t, '\n') orelse t.len;
    return std.mem.trim(u8, t[0..end], " \t\r");
}

fn truncateRunes(a: Allocator, s: []const u8, max_runes: usize) ![]const u8 {
    const view = std.unicode.Utf8View.init(s) catch return s;
    var it = view.iterator();
    var n: usize = 0;
    var cut: usize = 0;
    while (it.nextCodepointSlice()) |cp| {
        if (n == max_runes - 1) cut = it.i - cp.len;
        n += 1;
    }
    if (n <= max_runes) return s;
    return std.mem.concat(a, u8, &.{ s[0..cut], "…" });
}

/// Go runeDisplayWidth: 2 columns for East Asian wide and emoji ranges, 0 for controls.
pub fn runeWidth(r: u21) usize {
    if (r == 0 or r < 0x20 or (r >= 0x7f and r < 0xa0)) return 0;
    if (r >= 0x0300 and r <= 0x036f) return 0;
    if (r >= 0x1100 and (r <= 0x115f or r == 0x2329 or r == 0x232a or
        (r >= 0x2e80 and r <= 0xa4cf and r != 0x303f) or
        (r >= 0xac00 and r <= 0xd7a3) or (r >= 0xf900 and r <= 0xfaff) or
        (r >= 0xfe10 and r <= 0xfe19) or (r >= 0xfe30 and r <= 0xfe6f) or
        (r >= 0xff00 and r <= 0xff60) or (r >= 0xffe0 and r <= 0xffe6) or
        (r >= 0x1f300 and r <= 0x1faff) or (r >= 0x20000 and r <= 0x3fffd))) return 2;
    return 1;
}

pub fn displayWidth(s: []const u8) usize {
    const view = std.unicode.Utf8View.init(s) catch return s.len;
    var it = view.iterator();
    var w: usize = 0;
    while (it.nextCodepoint()) |r| w += runeWidth(r);
    return w;
}

/// Go wrapDisplayLines: hard wrap at max_cols display columns; tabs become spaces, controls are dropped.
fn wrapDisplay(a: Allocator, text: []const u8, max_cols: usize) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var cur: std.ArrayList(u8) = .empty;
    var cur_w: usize = 0;
    const view = std.unicode.Utf8View.init(text) catch {
        try out.append(a, text);
        return out.items;
    };
    var it = view.iterator();
    while (it.nextCodepointSlice()) |cp_slice| {
        var r = std.unicode.utf8Decode(cp_slice) catch continue;
        var bytes = cp_slice;
        if (r == '\t') {
            r = ' ';
            bytes = " ";
        }
        if (r < 0x20 or (r >= 0x7f and r < 0xa0)) continue;
        const rw = runeWidth(r);
        if (rw > 0 and cur_w + rw > max_cols and cur_w > 0) {
            try out.append(a, try cur.toOwnedSlice(a));
            cur_w = 0;
        }
        try cur.appendSlice(a, bytes);
        cur_w += rw;
    }
    try out.append(a, try cur.toOwnedSlice(a));
    return out.items;
}

test {
    _ = tty_viewer;
}

test "history cli: wrap counts wide runes as two columns" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const lines = try wrapDisplay(arena.allocator(), "用户需求第01轮", 6);
    try std.testing.expectEqual(@as(usize, 3), lines.len);
    try std.testing.expectEqualStrings("用户需", lines[0]);
    const hp = try splitHeadline(arena.allocator(), "\n first \n second\nthird\nfourth", "fb");
    try std.testing.expectEqualStrings("first", hp.title);
    try std.testing.expectEqualStrings("second third", hp.prev);
}

test "e2e: history --json --limit on a thread with a known timeline" {
    const e2e = @import("e2e.zig");
    var env = try e2e.Env.init(std.testing.allocator);
    defer env.deinit();
    const a = env.a;
    try env.fakeRuntime("codex");
    try env.startDaemon(&.{}, .ignore);
    const tid = try env.newThread("Known");
    defer a.free(tid);
    // Known timeline: input "alpha question", result Cancelled, input "beta question", result Cancelled.
    for ([_][]const u8{ "alpha question", "beta question" }) |text| {
        const rid = try env.startRun(tid, text);
        defer a.free(rid);
        try env.waitActiveRuns(1);
        const p = try std.json.Stringify.valueAlloc(a, .{ .RunID = rid }, .{});
        defer a.free(p);
        a.free(try env.rpc("run.cancel", p));
        try env.waitActiveRuns(0);
    }

    var r = try env.run(&.{ "history", "--json", "--limit", "2", tid }, null);
    defer r.deinit(a);
    try std.testing.expectEqual(@as(?u8, 0), r.code);
    const Out = struct {
        thread: struct { ID: []const u8, Title: []const u8 },
        has_older: bool,
        entries: []const struct { Seq: i64, Kind: []const u8, Text: []const u8 = "" },
        markers: []const struct { index: i64, kind: []const u8, title: []const u8 },
        approvals: []const std.json.Value,
    };
    const out = try std.json.parseFromSlice(Out, a, r.stdout, .{ .ignore_unknown_fields = true });
    defer out.deinit();
    try std.testing.expectEqualStrings(tid, out.value.thread.ID);
    try std.testing.expectEqualStrings("Known", out.value.thread.Title);
    try std.testing.expect(out.value.has_older);
    try std.testing.expectEqual(@as(usize, 2), out.value.entries.len);
    try std.testing.expectEqual(@as(i64, 3), out.value.entries[0].Seq);
    try std.testing.expectEqualStrings("input", out.value.entries[0].Kind);
    try std.testing.expectEqualStrings("beta question", out.value.entries[0].Text);
    try std.testing.expectEqualStrings("result", out.value.entries[1].Kind);
    try std.testing.expectEqual(@as(usize, 2), out.value.markers.len);
    try std.testing.expectEqualStrings("user", out.value.markers[0].kind);
    try std.testing.expectEqualStrings("beta question", out.value.markers[0].title);
    try std.testing.expectEqualStrings("interrupted", out.value.markers[1].kind);

    // The plain view loads older pages until the limit is reached.
    var plain = try env.run(&.{ "history", "--plain", "--limit", "4", tid }, null);
    defer plain.deinit(a);
    try std.testing.expectEqual(@as(?u8, 0), plain.code);
    try std.testing.expect(e2e.contains(plain.stdout, "=== Kephal History: Known ("));
    try std.testing.expect(e2e.contains(plain.stdout, "  alpha question"));
    try std.testing.expect(std.mem.indexOf(u8, plain.stdout, "earlier messages exist") == null);

    var list = try env.run(&.{ "history", "--list" }, null);
    defer list.deinit(a);
    try std.testing.expect(e2e.contains(list.stdout, tid));

    // Go parseHistoryArgs errors.
    var no_value = try env.run(&.{ "history", "--limit" }, null);
    defer no_value.deinit(a);
    try std.testing.expectEqual(@as(?u8, 1), no_value.code);
    try std.testing.expect(e2e.contains(no_value.stderr, "--limit requires a positive integer"));
    var unknown = try env.run(&.{ "history", "--bogus" }, null);
    defer unknown.deinit(a);
    try std.testing.expectEqual(@as(?u8, 1), unknown.code);
    try std.testing.expect(e2e.contains(unknown.stderr, "unknown flag \"--bogus\""));
}
