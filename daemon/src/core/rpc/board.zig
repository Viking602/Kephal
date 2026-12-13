//! board.* RPC methods: the Kanban board of each project.
//! Cards persist in <data_dir>/board.json, the file and shape that the Go daemon
//! wrote, so a board saved before the Zig port loads unchanged. Replies use the
//! BoardState shape that gui/src/app/protocol.zig parses. After each board.* reply
//! the GUI sends board.list again, so mutations reply with the same state.
//! board.sync_github lives in rpc/github.zig. board.generate and board.launch_* are not routed yet.
const std = @import("std");
const rpc = @import("registry.zig");
const gh = @import("../../github/gh.zig");
const Allocator = std.mem.Allocator;

pub const methods = [_]rpc.Method{
    .{ .method = "board.list", .handle = list },
    .{ .method = "board.create", .handle = create },
    .{ .method = "board.update", .handle = update },
    .{ .method = "board.delete", .handle = delete },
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
