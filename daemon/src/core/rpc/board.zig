//! board.* RPC methods: the Kanban board of each project.
//! Cards persist in <data_dir>/board.json, the file and shape that the Go daemon
//! wrote, so a board saved before the Zig port loads unchanged. Replies use the
//! BoardState shape that gui/src/app/protocol.zig parses. After each board.* reply
//! the GUI sends board.list again, so mutations reply with the same state.
//! board.generate runs one read-only planner turn (blocking, without actor_mu).
//! board.launch_tern and board.launch_dag open a CLI terminal tab on a task
//! contract. board.sync_github lives in rpc/github.zig.
const std = @import("std");
const rpc = @import("registry.zig");
const title_gen = @import("../../runtime/title.zig");
const executor = @import("../../runtime/executor.zig");
const catalog = @import("../../dag/catalog.zig");
const gh = @import("../../github/gh.zig");
const Allocator = std.mem.Allocator;

pub const methods = [_]rpc.Method{
    .{ .method = "board.list", .handle = list },
    .{ .method = "board.create", .handle = create },
    .{ .method = "board.update", .handle = update },
    .{ .method = "board.delete", .handle = delete },
    .{ .method = "board.generate", .handle = generate, .blocking = true },
    .{ .method = "board.launch_tern", .handle = launchTern },
    .{ .method = "board.launch_dag", .handle = launchDag },
};

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

const Item = struct {
    id: []const u8 = "",
    project_id: []const u8 = "",
    title: []const u8 = "",
    description: []const u8 = "",
    source: []const u8 = "",
    issue_number: i64 = 0,
    issue_url: []const u8 = "",
    labels: ?[]const []const u8 = null,
    column: []const u8 = "",
    assigned_agent: []const u8 = "",
    workflow: []const u8 = "",
    tern_block_id: []const u8 = "",
    created_at: []const u8 = "",
    updated_at: []const u8 = "",
};

/// board.json. issue_cache and repo_slugs round-trip unchanged.
/// `items` is optional because Go's `json.Marshal` serializes an empty nil slice as `"items": null`.
pub const Persisted = struct {
    items: ?[]Item = null,
    issue_cache: ?std.json.Value = null,
    repo_slugs: ?std.json.Value = null,

    fn slice(self: Persisted) []Item {
        return self.items orelse &.{};
    }
};

const UpdateParams = struct {
    id: []const u8 = "",
    column: []const u8 = "",
    assigned_agent: []const u8 = "",
    workflow: ?[]const u8 = null,
    tern_block_id: []const u8 = "",
    title: []const u8 = "",
    description: []const u8 = "",
    desc_set: bool = false,
    labels: ?[]const []const u8 = null,
};

const parse_opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always };

fn paramsJson(raw: []const u8) []const u8 {
    return if (raw.len > 0 and !std.mem.eql(u8, raw, "null")) raw else "{}";
}

fn boardPath(ar: Allocator, data_dir: []const u8) ![]u8 {
    if (data_dir.len == 0 or std.mem.eql(u8, data_dir, ":memory:")) return error.NotOnDisk;
    return std.fs.path.join(ar, &.{ data_dir, "board.json" });
}

pub fn load(ar: Allocator, data_dir: []const u8) !Persisted {
    const path = boardPath(ar, data_dir) catch |e| switch (e) {
        error.NotOnDisk => return .{},
        else => return e,
    };
    const raw = std.Io.Dir.cwd().readFileAlloc(io(), path, ar, .limited(64 << 20)) catch |e| switch (e) {
        error.FileNotFound => return .{},
        else => return e,
    };
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return .{};
    return std.json.parseFromSliceLeaky(Persisted, ar, trimmed, parse_opts) catch return .{};
}

pub fn save(ar: Allocator, data_dir: []const u8, data: Persisted) !void {
    const path = try boardPath(ar, data_dir);
    try std.Io.Dir.cwd().createDirPath(io(), data_dir);
    const json = try std.json.Stringify.valueAlloc(ar, data, .{ .emit_null_optional_fields = false, .whitespace = .indent_2 });
    const tmp = try std.fmt.allocPrint(ar, "{s}.tmp", .{path});
    try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = tmp, .data = json });
    try std.Io.Dir.rename(std.Io.Dir.cwd(), tmp, std.Io.Dir.cwd(), path, io());
}

fn lookup(map: ?std.json.Value, key: []const u8) ?std.json.Value {
    const v = map orelse return null;
    if (v != .object) return null;
    return v.object.get(key);
}

/// BoardState of one project, allocated with `a` for the reply.
pub fn stateAlloc(a: Allocator, ar: Allocator, data: Persisted, project_id: []const u8) ![]u8 {
    var items: std.ArrayList(Item) = .empty;
    for (data.slice()) |it| if (project_id.len == 0 or std.mem.eql(u8, it.project_id, project_id)) try items.append(ar, it);
    const slug = lookup(data.repo_slugs, project_id);
    const State = struct {
        project_id: []const u8,
        repo_slug: []const u8,
        gh_available: bool,
        items: []const Item,
        issues: ?std.json.Value,
    };
    return std.json.Stringify.valueAlloc(a, State{
        .project_id = project_id,
        .repo_slug = if (slug) |s| (if (s == .string) s.string else "") else "",
        .gh_available = gh.available(ar),
        .items = items.items,
        .issues = lookup(data.issue_cache, project_id),
    }, .{ .emit_null_optional_fields = false });
}

fn normalizeColumn(col: []const u8) []const u8 {
    const t = std.mem.trim(u8, col, " \t\r\n");
    for ([_][]const u8{ "backlog", "in_progress", "review", "done" }) |c| if (std.ascii.eqlIgnoreCase(t, c)) return c;
    return "backlog";
}

fn normalizeAgent(rt: []const u8) []const u8 {
    const t = std.mem.trim(u8, rt, " \t\r\n");
    for ([_][]const u8{ "claude", "codex", "agy", "pi", "dim" }) |c| if (std.ascii.eqlIgnoreCase(t, c)) return c;
    return "claude";
}

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

fn nowIso(ar: Allocator) ![]u8 {
    const secs_i64 = std.Io.Clock.real.now(io()).toSeconds();
    const es = std.time.epoch.EpochSeconds{ .secs = if (secs_i64 > 0) @intCast(secs_i64) else 0 };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.allocPrint(ar, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        yd.year, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
    });
}

fn list(ctx: *const rpc.Ctx) anyerror![]u8 {
    return listAlloc(ctx.a, ctx.daemon.data_dir, ctx.params_json);
}
fn create(ctx: *const rpc.Ctx) anyerror![]u8 {
    return createAlloc(ctx.a, ctx.daemon.data_dir, ctx.params_json);
}
fn update(ctx: *const rpc.Ctx) anyerror![]u8 {
    return updateAlloc(ctx.a, ctx.daemon.data_dir, ctx.params_json);
}
fn delete(ctx: *const rpc.Ctx) anyerror![]u8 {
    return deleteAlloc(ctx.a, ctx.daemon.data_dir, ctx.params_json);
}

fn listAlloc(a: Allocator, data_dir: []const u8, params_json: []const u8) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const P = struct { project_id: []const u8 = "" };
    const p = try std.json.parseFromSliceLeaky(P, ar, paramsJson(params_json), parse_opts);
    return stateAlloc(a, ar, try load(ar, data_dir), p.project_id);
}

fn createAlloc(a: Allocator, data_dir: []const u8, params_json: []const u8) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const p = try std.json.parseFromSliceLeaky(Item, ar, paramsJson(params_json), parse_opts);
    const title = trim(p.title);
    if (title.len == 0) return error.InvalidParams;
    var data = try load(ar, data_dir);
    const existing = data.slice();
    if (p.issue_number > 0) for (existing) |it| {
        if (std.mem.eql(u8, it.project_id, p.project_id) and it.issue_number == p.issue_number)
            return stateAlloc(a, ar, data, p.project_id);
    };
    var id_raw: [6]u8 = undefined;
    io().randomSecure(&id_raw) catch @memset(&id_raw, 0x5a);
    const now = try nowIso(ar);
    const item: Item = .{
        .id = try std.fmt.allocPrint(ar, "tsk-{s}", .{std.fmt.bytesToHex(id_raw, .lower)}),
        .project_id = p.project_id,
        .title = title,
        .description = trim(p.description),
        .source = if (trim(p.source).len > 0) trim(p.source) else "manual",
        .issue_number = p.issue_number,
        .issue_url = trim(p.issue_url),
        .labels = p.labels,
        .column = normalizeColumn(p.column),
        .assigned_agent = normalizeAgent(p.assigned_agent),
        .workflow = trim(p.workflow),
        .created_at = now,
        .updated_at = now,
    };
    // Newest card first, as the Go board stored it.
    const items = try ar.alloc(Item, existing.len + 1);
    items[0] = item;
    @memcpy(items[1..], existing);
    data.items = items;
    try save(ar, data_dir, data);
    return stateAlloc(a, ar, data, p.project_id);
}

fn updateAlloc(a: Allocator, data_dir: []const u8, params_json: []const u8) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const p = try std.json.parseFromSliceLeaky(UpdateParams, ar, paramsJson(params_json), parse_opts);
    if (trim(p.id).len == 0) return error.InvalidParams;
    const data = try load(ar, data_dir);
    const it = for (data.slice()) |*it| {
        if (std.mem.eql(u8, it.id, p.id)) break it;
    } else return stateAlloc(a, ar, data, "");
    if (p.column.len > 0) it.column = normalizeColumn(p.column);
    if (p.assigned_agent.len > 0) it.assigned_agent = normalizeAgent(p.assigned_agent);
    if (p.workflow) |w| it.workflow = trim(w);
    if (trim(p.tern_block_id).len > 0) it.tern_block_id = trim(p.tern_block_id);
    if (trim(p.title).len > 0) it.title = trim(p.title);
    if (p.description.len > 0 or p.desc_set) it.description = trim(p.description);
    if (p.labels) |labels| it.labels = labels;
    it.updated_at = try nowIso(ar);
    try save(ar, data_dir, data);
    return stateAlloc(a, ar, data, it.project_id);
}

fn deleteAlloc(a: Allocator, data_dir: []const u8, params_json: []const u8) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const P = struct { id: []const u8 = "" };
    const p = try std.json.parseFromSliceLeaky(P, ar, paramsJson(params_json), parse_opts);
    if (trim(p.id).len == 0) return error.InvalidParams;
    var data = try load(ar, data_dir);
    const existing = data.slice();
    var kept: std.ArrayList(Item) = .empty;
    var project_id: []const u8 = "";
    for (existing) |it| {
        if (std.mem.eql(u8, it.id, p.id)) project_id = it.project_id else try kept.append(ar, it);
    }
    if (kept.items.len == existing.len) return stateAlloc(a, ar, data, "");
    data.items = kept.items;
    try save(ar, data_dir, data);
    return stateAlloc(a, ar, data, project_id);
}

// ── board.generate / board.launch_tern / board.launch_dag ─────────────────
// Ports Go internal/app/board.go: generateBoardTasks, launchBoardItemInTern
// and launchDAGWorkflowInTern.

/// Go waits 45 s for the planner turn. The GUI request timeout is also 45 s.
const generate_timeout_ms: i64 = 45_000;

/// Codex developer instructions for the planner turn (other runners take
/// the whole contract from the prompt).
const planner_instructions =
    "You plan engineering work for a task board. Reply with ONLY a JSON array. " ++
    "Do not run commands, inspect files, or invoke tools.";

/// Runtimes the ephemeral read-only runner can drive, in Go fallback order.
const planner_runtimes = [_][]const u8{ "claude", "codex", "agy", "pi" };

fn hexIdAlloc(a: Allocator, comptime prefix: []const u8, comptime n: usize) ![]u8 {
    var raw: [n]u8 = undefined;
    io().randomSecure(&raw) catch @memset(&raw, 0x5a);
    return std.fmt.allocPrint(a, prefix ++ "{s}", .{std.fmt.bytesToHex(raw, .lower)});
}

/// Keep the first `max` code points and add "…" when `s` is longer
/// (Go: string([]rune(s)[:max]) + "…").
fn truncRunesAlloc(a: Allocator, s: []const u8, max: usize) ![]u8 {
    var count: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (count == max) return std.fmt.allocPrint(a, "{s}…", .{s[0..i]});
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        i = @min(s.len, i + n);
        count += 1;
    }
    return a.dupe(u8, s);
}

fn upperAlloc(a: Allocator, s: []const u8) ![]u8 {
    return std.ascii.allocUpperString(a, s);
}

/// Prompt of the planner turn (Go generateBoardTasks).
fn plannerPromptAlloc(a: Allocator, goal: []const u8) ![]u8 {
    return std.mem.join(a, "\n", &.{
        "You are decomposing a software engineering goal into 2 to 5 concrete, independently verifiable board tasks.",
        "Reply with ONLY a valid JSON array (no markdown prose outside JSON). Each element must have:",
        "{\"title\": \"short task title\", \"description\": \"clear scope, files/blackbox checks, and acceptance criteria\", \"agent\": \"claude|codex|agy|pi|dim\", \"workflow\": \"pr_merge|bug_fix|direct_cli\"}",
        "Match the user's language (Simplified Chinese if Chinese).",
        "",
        "Goal:",
        goal,
    });
}

const GeneratedTask = struct {
    title: []const u8 = "",
    description: []const u8 = "",
    agent: []const u8 = "",
    workflow: []const u8 = "",
};

/// Go parseGeneratedBoardTasks: parse the text between the first "[" and the
/// last "]" as a task array. Returns an empty slice when nothing parses.
fn parseGeneratedTasks(ar: Allocator, raw: []const u8) []GeneratedTask {
    var s = trim(raw);
    if (s.len == 0) return &.{};
    if (std.mem.indexOfScalar(u8, s, '[')) |start| {
        if (std.mem.lastIndexOfScalar(u8, s, ']')) |end| {
            if (end > start) s = s[start .. end + 1];
        }
    }
    return std.json.parseFromSliceLeaky([]GeneratedTask, ar, s, parse_opts) catch &.{};
}

/// Store the planner output as new backlog cards, newest first, and return
/// the BoardState of the project. error.NoParsableTasks when the output
/// holds no task array.
fn addGeneratedAlloc(a: Allocator, data_dir: []const u8, project_id: []const u8, runtime: []const u8, raw_output: []const u8) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const tasks = parseGeneratedTasks(ar, raw_output);
    if (tasks.len == 0) return error.NoParsableTasks;
    var data = try load(ar, data_dir);
    const now = try nowIso(ar);
    var items: std.ArrayList(Item) = .empty;
    for (tasks) |g| {
        const t = trim(g.title);
        if (t.len == 0) continue;
        const agent = if (trim(g.agent).len > 0) trim(g.agent) else runtime;
        try items.append(ar, .{
            .id = try hexIdAlloc(ar, "tsk-", 6),
            .project_id = project_id,
            .title = t,
            .description = trim(g.description),
            .source = "agent",
            .column = "backlog",
            .assigned_agent = normalizeAgent(agent),
            .workflow = trim(g.workflow),
            .created_at = now,
            .updated_at = now,
        });
    }
    try items.appendSlice(ar, data.slice());
    data.items = items.items;
    try save(ar, data_dir, data);
    return stateAlloc(a, ar, data, project_id);
}

fn lockActor(ctx: *const rpc.Ctx) void {
    ctx.daemon.actor_mu.lockUncancelable(io());
}

fn unlockActor(ctx: *const rpc.Ctx) void {
    ctx.daemon.actor_mu.unlock(io());
}

/// First runtime the planner can start: the requested one, then Go's order.
fn pickPlannerRuntime(a: Allocator, probe_json: []const u8, wanted: []const u8) ?[]const u8 {
    var buf: [planner_runtimes.len + 1][]const u8 = undefined;
    buf[0] = wanted;
    @memcpy(buf[1..], &planner_runtimes);
    for (buf) |cand| {
        var known = false;
        for (planner_runtimes) |r| known = known or std.mem.eql(u8, r, cand);
        if (!known) continue;
        const exe = executor.resolveRuntimeExeAlloc(a, probe_json, cand) catch continue;
        a.free(exe);
        return cand;
    }
    return null;
}

/// board.generate: one read-only planner turn splits the goal into 2 to 5
/// backlog cards. Blocking: the turn runs without actor_mu.
fn generate(ctx: *const rpc.Ctx) anyerror![]u8 {
    var arena = std.heap.ArenaAllocator.init(ctx.a);
    defer arena.deinit();
    const ar = arena.allocator();
    const P = struct { project_id: []const u8 = "", runtime: []const u8 = "", prompt: []const u8 = "" };
    const p = try std.json.parseFromSliceLeaky(P, ar, paramsJson(ctx.params_json), parse_opts);
    const goal = trim(p.prompt);
    if (goal.len == 0) return error.InvalidParams;

    const d = ctx.daemon;
    var probe_json: []const u8 = "";
    var model: []const u8 = "";
    var cwd: []const u8 = "";
    var settings_json: []const u8 = "";
    {
        lockActor(ctx);
        defer unlockActor(ctx);
        probe_json = try ar.dupe(u8, d.probe_json);
        settings_json = try ar.dupe(u8, d.settings_json);
        cwd = try resolveCwdLocked(ctx, ar, trim(p.project_id));
    }
    const runtime = pickPlannerRuntime(ar, probe_json, normalizeAgent(p.runtime)) orelse return error.NoRuntimeAvailable;
    if (title_gen.runtimeConfiguredModelAlloc(ar, settings_json, runtime)) |m| model = m;

    const prompt = try plannerPromptAlloc(ar, goal);
    const output = title_gen.runEphemeralTurnAlloc(ar, probe_json, runtime, model, cwd, prompt, .{
        .timeout_ms = generate_timeout_ms,
        .instructions = planner_instructions,
        .data_dir = d.data_dir,
    }) catch |err| {
        std.log.warn("board.generate: planner turn on {s} failed: {s}", .{ runtime, @errorName(err) });
        return err;
    };

    lockActor(ctx);
    defer unlockActor(ctx);
    return addGeneratedAlloc(ctx.a, d.data_dir, p.project_id, runtime, output);
}

/// Workspace path of a project, or "" when the project is unknown.
/// Caller holds actor_mu.
fn resolveCwdLocked(ctx: *const rpc.Ctx, ar: Allocator, project_id: []const u8) ![]const u8 {
    if (project_id.len == 0) return "";
    const store = &ctx.daemon.store;
    const dir = (store.resolveWorkspaceDirAlloc(project_id, "") catch null) orelse return "";
    defer store.allocator.free(dir);
    return ar.dupe(u8, dir);
}

/// Write the task contract to <data_dir>/tern/tasks/<id>.md and return the
/// path. Go ignores write errors, so this does too.
fn writeTaskFileAlloc(ar: Allocator, data_dir: []const u8, id: []const u8, contract: []const u8) ![]u8 {
    const dir = try std.fs.path.join(ar, &.{ data_dir, "tern", "tasks" });
    const name = try std.fmt.allocPrint(ar, "{s}.md", .{id});
    const path = try std.fs.path.join(ar, &.{ dir, name });
    std.Io.Dir.cwd().createDirPath(io(), dir) catch return path;
    std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = path, .data = contract }) catch {};
    return path;
}

/// Terminal tab opened by a launch, in the reply next to the card.
const Tab = struct {
    block_id: []const u8,
    name: []const u8,
    agent_kind: []const u8,
    project_id: []const u8,
    cwd: []const u8,
    task_file: []const u8,
};

/// Open a CLI terminal tab (same path as tern.spawn) and announce it.
/// Caller holds actor_mu.
fn openTab(ctx: *const rpc.Ctx, ar: Allocator, project_id: []const u8, cwd: []const u8, agent_kind: []const u8, prompt: []const u8, name: []const u8, task_file: []const u8) !Tab {
    const d = ctx.daemon;
    const bid = try d.pty.spawnCliTabSized(project_id, cwd, agent_kind, prompt, "", 0, 0);
    defer d.pty.allocator.free(bid);
    _ = d.pty.setCliTabTitle(bid, name) catch false;
    _ = d.store.emitEvent("tern.updated", "tern", bid, "", 0, null) catch {};
    d.event_cv.broadcast(io());
    return .{ .block_id = try ar.dupe(u8, bid), .name = name, .agent_kind = agent_kind, .project_id = project_id, .cwd = cwd, .task_file = task_file };
}

fn launchResultAlloc(a: Allocator, item: Item, tab: Tab) ![]u8 {
    return std.json.Stringify.valueAlloc(a, .{ .item = item, .tab = tab }, .{ .emit_null_optional_fields = false });
}

/// Task contract of a card (Go launchBoardItemInTern).
fn ternContractAlloc(ar: Allocator, item: Item, runtime: []const u8) ![]u8 {
    var w: std.Io.Writer.Allocating = .init(ar);
    const out = &w.writer;
    try out.print("# Task: {s}\n", .{item.title});
    try out.print("- Task ID: `{s}`\n- Assigned Agent: `{s}`\n", .{ item.id, runtime });
    if (item.issue_number > 0) try out.print("- GitHub Issue: #{d} ({s})\n", .{ item.issue_number, item.issue_url });
    if (item.workflow.len > 0) try out.print("- Workflow: `{s}`\n", .{item.workflow});
    if (item.description.len > 0) try out.print("\n## Description & Acceptance Criteria\n{s}\n", .{item.description});
    return w.toOwnedSlice();
}

/// Tab name of a card: "CODEX · short title" or "CODEX · #7 short title".
fn ternTabNameAlloc(ar: Allocator, item: Item, runtime: []const u8) ![]u8 {
    const short = try truncRunesAlloc(ar, item.title, 18);
    const up = try upperAlloc(ar, runtime);
    if (item.issue_number > 0) return std.fmt.allocPrint(ar, "{s} · #{d} {s}", .{ up, item.issue_number, short });
    return std.fmt.allocPrint(ar, "{s} · {s}", .{ up, short });
}

/// board.launch_tern: write the task contract of a card, open a terminal
/// tab with the assigned agent, and move the card to in_progress.
fn launchTern(ctx: *const rpc.Ctx) anyerror![]u8 {
    var arena = std.heap.ArenaAllocator.init(ctx.a);
    defer arena.deinit();
    const ar = arena.allocator();
    const P = struct { id: []const u8 = "", runtime: []const u8 = "" };
    const p = try std.json.parseFromSliceLeaky(P, ar, paramsJson(ctx.params_json), parse_opts);
    const id = trim(p.id);
    if (id.len == 0) return error.InvalidParams;
    const data_dir = ctx.daemon.data_dir;
    const data = try load(ar, data_dir);
    const it = for (data.slice()) |*x| {
        if (std.mem.eql(u8, x.id, id)) break x;
    } else return error.NotFound;

    const runtime = if (trim(p.runtime).len > 0) normalizeAgent(p.runtime) else it.assigned_agent;
    const cwd = try resolveCwdLocked(ctx, ar, it.project_id);
    const task_file = try writeTaskFileAlloc(ar, data_dir, it.id, try ternContractAlloc(ar, it.*, runtime));
    const prompt = try std.fmt.allocPrint(ar, "请先阅读任务契约文件 {s} ，确认目标、沙盒边界与验收标准后立即开始执行。", .{task_file});
    const tab = try openTab(ctx, ar, it.project_id, cwd, runtime, prompt, try ternTabNameAlloc(ar, it.*, runtime), task_file);

    it.column = "in_progress";
    it.assigned_agent = runtime;
    it.tern_block_id = tab.block_id;
    it.updated_at = try nowIso(ar);
    try save(ar, data_dir, data);
    return launchResultAlloc(ctx.a, it.*, tab);
}

const TemplateSpec = struct { key: []const u8, label: []const u8, goal: []const u8, stages: []const u8 };

/// Built-in DAG templates (Go dagTemplateSpec). Unknown names use pr_merge.
fn templateSpec(tpl: []const u8) TemplateSpec {
    const t = trim(tpl);
    if (std.ascii.eqlIgnoreCase(t, "bug_fix")) return .{
        .key = "bug_fix",
        .label = "Bug 复现与修复闭环流",
        .goal = "排查并复现当前仓库中的缺陷，先补齐可失败的复现用例，再完成最小化源码修复并通过回归验证",
        .stages = "1. [Trigger] 冻结复现条件与故障现象\n2. [Blackbox Container · deny src / rw tests] 编写复现测试捕获真实失败日志\n3. [System-1 Judge · mude-1.0] 校验失败特征是否命中缺陷描述 (POST http://127.0.0.1:8790/v1/systemone)\n4. [Whitebox Fix · rw src / ro tests] 在只读测试约束下修复业务源码并通过全部回归测试",
    };
    if (std.ascii.eqlIgnoreCase(t, "feature")) return .{
        .key = "feature",
        .label = "新功能双轨契约流",
        .goal = "按双轨契约模式立项开发：先冻结接口与交互契约，再同步推进源码实现与独立黑盒验收测试",
        .stages = "1. [Contract Freeze] 先产出接口/UI 行为契约并写入共享文档\n2. [Track A · 白盒实现 (rw src / ro tests)] 按契约实现核心代码\n3. [Track B · 黑盒测试 (deny src / rw tests)] 仅凭契约独立编写验收测试\n4. [System-1 Judge · mude-1.0 / OpenJev] 双轨合流门禁校验",
    };
    return .{
        .key = "pr_merge",
        .label = "PR Merge 双盲验收流",
        .goal = "对当前分支改动执行 PR Merge 双盲验收流：运行测试与架构审查，并汇总门禁合入结论",
        .stages = "1. [Supervisor Trigger] 梳理当前分支 git diff 与变更边界\n2. [Blackbox Verification · deny src / rw tests] 运行黑盒行为与回归测试\n3. [Readonly Code Review · ro all] 审查并发安全、错误处理与架构边界\n4. [System-1 Judge · mude-1.0] 汇总证据进行 accepted / retry_fix 门禁判定 (POST http://127.0.0.1:8790/v1/systemone)",
    };
}

fn jsonStr(v: ?std.json.Value) []const u8 {
    const x = v orelse return "";
    return if (x == .string) x.string else "";
}

/// Stage list of a saved workflow: one line per node, with its prompt and
/// route branches. Returns null when the JSON has no nodes.
fn savedStagesAlloc(ar: Allocator, raw: []const u8) !?struct { name: []const u8, stages: []const u8 } {
    const Doc = struct { name: []const u8 = "", nodes: ?[]const std.json.Value = null };
    const doc = std.json.parseFromSliceLeaky(Doc, ar, raw, parse_opts) catch return null;
    const nodes = doc.nodes orelse return null;
    if (nodes.len == 0) return null;
    var w: std.Io.Writer.Allocating = .init(ar);
    const out = &w.writer;
    for (nodes, 1..) |nv, i| {
        if (nv != .object) continue;
        const o = nv.object;
        try out.print("{d}. [{s} · runner={s} · {s}] {s}\n", .{ i, jsonStr(o.get("title")), jsonStr(o.get("runner")), jsonStr(o.get("sandbox")), jsonStr(o.get("desc")) });
        const prompt = trim(jsonStr(o.get("prompt")));
        if (prompt.len > 0) try out.print("   - 指令/脚本: {s}\n", .{prompt});
        const choices = trim(jsonStr(o.get("choices")));
        if (choices.len > 0) try out.print("   - 路由分支: {s}\n", .{choices});
    }
    return .{ .name = trim(doc.name), .stages = try w.toOwnedSlice() };
}

/// Orchestration contract of a DAG launch (Go launchDAGWorkflowInTern).
/// Go also appends the live Tern canvas JSON; the Zig daemon has no Tern
/// canvas state, so that section is left out.
fn dagContractAlloc(ar: Allocator, label: []const u8, item_id: []const u8, runtime: []const u8, key: []const u8, goal: []const u8, stages: []const u8) ![]u8 {
    var w: std.Io.Writer.Allocating = .init(ar);
    const out = &w.writer;
    try out.print("# Kephal DAG 编排执行契约 · {s}\n\n", .{label});
    try out.print("- Run ID: `{s}`\n- 主管 Agent (Lead Orchestrator): `{s}`\n- 模板标识: `{s}`\n\n", .{ item_id, runtime, key });
    try out.print("## 任务目标\n{s}\n\n", .{goal});
    try out.print("## 有界状态图拓扑 (Bounded DAG Stages)\n{s}\n", .{stages});
    return w.toOwnedSlice();
}

/// board.launch_dag: write a DAG orchestration contract, open a lead agent
/// tab on it, and add an in_progress "dag" card.
fn launchDag(ctx: *const rpc.Ctx) anyerror![]u8 {
    var arena = std.heap.ArenaAllocator.init(ctx.a);
    defer arena.deinit();
    const ar = arena.allocator();
    const P = struct { project_id: []const u8 = "", template: []const u8 = "", runtime: []const u8 = "", goal: []const u8 = "" };
    const p = try std.json.parseFromSliceLeaky(P, ar, paramsJson(ctx.params_json), parse_opts);
    const data_dir = ctx.daemon.data_dir;
    const runtime = normalizeAgent(p.runtime);
    const spec = templateSpec(p.template);
    var key = spec.key;
    var label = spec.label;
    var stages = spec.stages;
    if (trim(p.template).len > 0) {
        key = trim(p.template);
        const saved = catalog.loadAlloc(ar, data_dir, .workflows, key) catch null;
        if (saved) |raw| {
            if (try savedStagesAlloc(ar, raw)) |s| {
                if (s.name.len > 0) label = s.name;
                stages = s.stages;
            }
        }
    }
    const goal = if (trim(p.goal).len > 0) trim(p.goal) else spec.goal;
    const cwd = try resolveCwdLocked(ctx, ar, p.project_id);
    const item_id = try hexIdAlloc(ar, "dag-", 5);
    const title = try truncRunesAlloc(ar, try std.fmt.allocPrint(ar, "[{s}] {s}", .{ label, goal }), 56);
    const task_file = try writeTaskFileAlloc(ar, data_dir, item_id, try dagContractAlloc(ar, label, item_id, runtime, key, goal, stages));
    const tab_name = try std.fmt.allocPrint(ar, "DAG主管 · {s} · {s}", .{ try upperAlloc(ar, runtime), try truncRunesAlloc(ar, goal, 14) });
    const kickoff = try std.fmt.allocPrint(ar, "你是本次「{s}」的主管 Agent。任务目标：{s}。请先阅读编排契约文件 {s} ，按其中的 DAG 阶段依次推进并向我汇报关键门禁结果。", .{ label, goal, task_file });
    const tab = try openTab(ctx, ar, p.project_id, cwd, runtime, kickoff, tab_name, task_file);

    const now = try nowIso(ar);
    const item: Item = .{
        .id = item_id,
        .project_id = p.project_id,
        .title = title,
        .description = goal,
        .source = "dag",
        .column = "in_progress",
        .assigned_agent = runtime,
        .workflow = key,
        .tern_block_id = tab.block_id,
        .created_at = now,
        .updated_at = now,
    };
    var data = try load(ar, data_dir);
    const items = try ar.alloc(Item, data.slice().len + 1);
    @memcpy(items[0 .. items.len - 1], data.slice());
    items[items.len - 1] = item;
    data.items = items;
    try save(ar, data_dir, data);
    return launchResultAlloc(ctx.a, item, tab);
}

test "board cards persist in board.json through create, update and delete" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io(), ".", a);
    defer a.free(dir);
    // Go wrote issue_cache and repo_slugs; they survive a Zig write.
    try tmp.dir.writeFile(io(), .{ .sub_path = "board.json", .data =
        \\{"items":[],"repo_slugs":{"p1":"o/r"},"issue_cache":{"p1":[{"number":7,"title":"Bug"}]}}
    });

    const State = struct {
        repo_slug: []const u8 = "",
        items: []const Item = &.{},
        issues: []const struct { number: i64 = 0 } = &.{},
    };
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    try std.testing.expectError(error.InvalidParams, createAlloc(a, dir, "{\"project_id\":\"p1\",\"title\":\"  \"}"));
    const created = try createAlloc(a, dir, "{\"project_id\":\"p1\",\"title\":\" Ship \",\"column\":\"REVIEW\",\"assigned_agent\":\"codex\"}");
    defer a.free(created);
    a.free(try createAlloc(a, dir, "{\"project_id\":\"p2\",\"title\":\"Other\"}"));
    const s1 = try std.json.parseFromSliceLeaky(State, ar, created, parse_opts);
    try std.testing.expectEqual(@as(usize, 1), s1.items.len);
    try std.testing.expectEqualStrings("Ship", s1.items[0].title);
    try std.testing.expectEqualStrings("review", s1.items[0].column);
    try std.testing.expectEqualStrings("codex", s1.items[0].assigned_agent);
    try std.testing.expectEqualStrings("manual", s1.items[0].source);
    try std.testing.expectEqualStrings("o/r", s1.repo_slug);
    try std.testing.expectEqual(@as(i64, 7), s1.issues[0].number);

    const id = s1.items[0].id;
    const moved = try updateAlloc(a, dir, try std.fmt.allocPrint(ar, "{{\"id\":\"{s}\",\"column\":\"done\"}}", .{id}));
    defer a.free(moved);
    const s2 = try std.json.parseFromSliceLeaky(State, ar, moved, parse_opts);
    try std.testing.expectEqualStrings("done", s2.items[0].column);
    try std.testing.expectEqualStrings("Ship", s2.items[0].title);

    const listed = try listAlloc(a, dir, "{\"project_id\":\"p1\"}");
    defer a.free(listed);
    try std.testing.expectEqual(@as(usize, 1), (try std.json.parseFromSliceLeaky(State, ar, listed, parse_opts)).items.len);

    const removed = try deleteAlloc(a, dir, try std.fmt.allocPrint(ar, "{{\"id\":\"{s}\"}}", .{id}));
    defer a.free(removed);
    try std.testing.expectEqual(@as(usize, 0), (try std.json.parseFromSliceLeaky(State, ar, removed, parse_opts)).items.len);
    const raw = try tmp.dir.readFileAlloc(io(), "board.json", ar, .limited(1 << 20));
    try std.testing.expect(std.mem.indexOf(u8, raw, "\"repo_slugs\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, raw, "\"Other\"") != null);
}

test "board.generate parses the planner array and prepends backlog cards" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io(), ".", a);
    defer a.free(dir);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    try std.testing.expectEqual(@as(usize, 0), parseGeneratedTasks(ar, "no tasks here").len);
    try std.testing.expectError(error.NoParsableTasks, addGeneratedAlloc(a, dir, "p1", "claude", "sorry"));

    const old = try createAlloc(a, dir, "{\"project_id\":\"p1\",\"title\":\"Old\"}");
    a.free(old);
    const raw =
        \\Here is the plan:
        \\[{"title":" Add API ","description":"scope","agent":"CODEX","workflow":"pr_merge"},
        \\ {"title":"Write tests"},{"title":"  "}]
        \\Done.
    ;
    const out = try addGeneratedAlloc(a, dir, "p1", "pi", raw);
    defer a.free(out);
    const State = struct { items: []const Item = &.{} };
    const s = try std.json.parseFromSliceLeaky(State, ar, out, parse_opts);
    try std.testing.expectEqual(@as(usize, 3), s.items.len);
    try std.testing.expectEqualStrings("Add API", s.items[0].title);
    try std.testing.expectEqualStrings("codex", s.items[0].assigned_agent);
    try std.testing.expectEqualStrings("agent", s.items[0].source);
    try std.testing.expectEqualStrings("backlog", s.items[0].column);
    try std.testing.expectEqualStrings("pr_merge", s.items[0].workflow);
    try std.testing.expectEqualStrings("Write tests", s.items[1].title);
    try std.testing.expectEqualStrings("pi", s.items[1].assigned_agent);
    try std.testing.expectEqualStrings("Old", s.items[2].title);
    try std.testing.expect(std.mem.startsWith(u8, s.items[0].id, "tsk-"));

    const prompt = try plannerPromptAlloc(ar, "Ship login");
    try std.testing.expect(std.mem.endsWith(u8, prompt, "\nGoal:\nShip login"));
}

test "board launch contracts follow the Go text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();

    try std.testing.expectEqualStrings("abc", try truncRunesAlloc(ar, "abc", 3));
    try std.testing.expectEqualStrings("ab…", try truncRunesAlloc(ar, "abc", 2));
    try std.testing.expectEqualStrings("任务…", try truncRunesAlloc(ar, "任务目标", 2));

    const item: Item = .{ .id = "tsk-1", .title = "Fix the very long login redirect bug", .issue_number = 7, .issue_url = "https://x/7", .workflow = "bug_fix", .description = "Repro first" };
    const c = try ternContractAlloc(ar, item, "codex");
    try std.testing.expect(std.mem.startsWith(u8, c, "# Task: Fix the very long login redirect bug\n- Task ID: `tsk-1`\n- Assigned Agent: `codex`\n- GitHub Issue: #7 (https://x/7)\n"));
    try std.testing.expect(std.mem.endsWith(u8, c, "Criteria\nRepro first\n"));
    try std.testing.expectEqualStrings("CODEX · #7 Fix the very long …", try ternTabNameAlloc(ar, item, "codex"));

    try std.testing.expectEqualStrings("bug_fix", templateSpec(" BUG_FIX ").key);
    try std.testing.expectEqualStrings("pr_merge", templateSpec("other").key);

    try std.testing.expect((try savedStagesAlloc(ar, "{\"name\":\"X\",\"nodes\":[]}")) == null);
    const saved = (try savedStagesAlloc(ar,
        \\{"name":" Flow ","nodes":[{"id":"n1","title":"Build","runner":"codex","sandbox":"rw","desc":"compile","prompt":"make","choices":"ok|fail"}]}
    )).?;
    try std.testing.expectEqualStrings("Flow", saved.name);
    try std.testing.expect(std.mem.startsWith(u8, saved.stages, "1. [Build · runner=codex · rw] compile\n"));
    try std.testing.expect(std.mem.indexOf(u8, saved.stages, "make\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, saved.stages, "ok|fail\n"));

    const dc = try dagContractAlloc(ar, "Flow", "dag-1", "claude", "flow", "Goal G", "1. stage\n");
    try std.testing.expect(std.mem.indexOf(u8, dc, "`dag-1`") != null);
    try std.testing.expect(std.mem.indexOf(u8, dc, "\nGoal G\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, dc, "1. stage\n\n"));
}
