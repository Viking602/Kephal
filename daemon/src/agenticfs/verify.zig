//! Validations are opt-in, independent runs in disposable native directories.
//! Callers supply their normal permission/sandbox wrapper. No shell is implied.
//! Release the project lock between prepare and finish while the command runs.
const std = @import("std");
const builtin = @import("builtin");
const afs = @import("mod.zig");
const command = @import("../runtime/command_process.zig");
const fs = afs.fs;
const merge = afs.merge;
const Str = []const u8;
const A = std.mem.Allocator;
const eq = fs.eq;

pub const Job = struct {
    id: Str,
    dir: Str,
    source: Str,
    candidate: Str,
    source_files: []const afs.tree.Entry,
    merged_files: []const afs.tree.Entry,
    binding: afs.Binding,
    candidate_id: Str,
    source_root: Str,
    merged_root: Str,
    argv: []const Str,
    fingerprint: Str,

    pub fn cleanup(job: Job) void {
        std.Io.Dir.cwd().deleteTree(fs.io(), job.dir) catch {};
    }
};

pub const Report = struct {
    source: merge.Validation,
    candidate: merge.Validation,
    source_output: Str = "",
    candidate_output: Str = "",
};

const env_keys = [_]Str{
    "PATH",        "HOME",         "USER",    "LOGNAME",      "LANG",    "LC_ALL", "TMPDIR",  "TEMP",          "TMP",            "SHELL",         "SYSTEMROOT",      "COMSPEC",
    "USERPROFILE", "LOCALAPPDATA", "APPDATA", "PROGRAMFILES", "PATHEXT", "WINDIR", "SDKROOT", "DEVELOPER_DIR", "XDG_CACHE_HOME", "XDG_DATA_HOME", "XDG_CONFIG_HOME",
};

fn environment(a: A) !std.process.Environ.Map {
    var source = try @import("../workspace/workspace.zig").processEnviron().createMap(a);
    defer source.deinit();
    var child = std.process.Environ.Map.init(a);
    for (env_keys) |name| if (source.get(name)) |v| try child.put(name, v);
    return child;
}

fn commandIdentity(a: A, argv: []const Str) !Str {
    const env = try environment(a);
    var args: std.ArrayList(Str) = .empty;
    for (env_keys) |name| try args.append(a, env.get(name) orelse "");
    const name = argv[0];
    var dirs = std.mem.tokenizeScalar(u8, env.get("PATH") orelse "", std.fs.path.delimiter);
    while (dirs.next()) |dir| {
        if (!std.fs.path.isAbsolute(dir)) continue;
        const path = if (std.fs.path.isAbsolute(name)) name else try fs.join(a, dir, name);
        const actual = fs.canonical(a, path) catch continue;
        const st = std.Io.Dir.cwd().statFile(fs.io(), actual, .{}) catch continue;
        if (st.kind != .file) continue;
        return fs.signature(a, .{ argv, args.items, actual, st.inode, st.size, st.mtime.nanoseconds, @tagName(builtin.os.tag), @tagName(builtin.cpu.arch) });
    }
    return fs.signature(a, .{ argv, args.items, @tagName(builtin.os.tag), @tagName(builtin.cpu.arch) });
}

pub fn prepare(p: afs.Project, expected: afs.Binding, id: Str, argv: []const Str, request_id: Str) !Job {
    if (argv.len == 0 or argv[0].len == 0 or argv.len > 512 or request_id.len == 0) return error.InvalidValidationCommand;
    for (argv) |arg| if (arg.len > 32768 or std.mem.indexOfScalar(u8, arg, 0) != null) return error.InvalidValidationCommand;
    var c = try merge.get(p, id);
    if (!c.clean) return error.MergeConflict;
    if (c.source_validation.state == .running or c.candidate_validation.state == .running) return error.VerificationInProgress;
    if (c.applied) return error.CandidateAlreadyApplied;
    if (try p.db.has("verification", request_id)) return error.VerificationAlreadyStarted;
    const base = try merge.recheck(p, expected, c);
    try merge.freeze(p, base, &c);
    try afs.cache.requireSpace(p, 2 *| base.bytes);
    const dir = try std.fs.path.join(p.a, &.{ p.db.root, "views", try fs.newId(p.a) });
    errdefer std.Io.Dir.cwd().deleteTree(fs.io(), dir) catch {};
    const job = Job{
        .id = request_id,
        .dir = dir,
        .source = try fs.join(p.a, dir, "source"),
        .candidate = try fs.join(p.a, dir, "candidate"),
        .source_files = try afs.tree.list(p.db, c.sourceRoot()),
        .merged_files = try afs.tree.list(p.db, c.merged_root),
        .binding = expected,
        .candidate_id = id,
        .source_root = c.sourceRoot(),
        .merged_root = c.merged_root,
        .argv = argv,
        .fingerprint = try commandIdentity(p.a, argv),
    };
    try afs.checkout.populate(p.db, base, job.source, job.source_root, job.source_root);
    try afs.checkout.populate(p.db, base, job.candidate, job.merged_root, job.merged_root);
    // Do not put full arbitrary command-line arguments in durable metadata.
    c.validation_argv = argv[0..1];
    c.validation_context = try commandIdentity(p.a, c.validation_argv);
    c.verification_id = request_id;
    c.source_validation = .{ .state = .running };
    c.candidate_validation = .{ .state = .running };
    try p.db.begin();
    errdefer p.db.rollback();
    try p.db.put("verification", request_id, id);
    try p.db.put("candidate", id, c);
    try p.db.commit();
    return job;
}

fn unchanged(a: A, root: Str, entries: []const afs.tree.Entry) !bool {
    for (entries) |e| {
        const f = try afs.files.read(std.heap.smp_allocator, root, e.path) orelse return false;
        defer std.heap.smp_allocator.free(f.bytes);
        if ((!fs.windows and f.mode != e.mode) or !try e.contentMatches(a, f.bytes)) return false;
    }
    return true;
}

fn single(a: A, job: Job, root: Str, entries: []const afs.tree.Entry, input: Str, wrapper: anytype, output: *Str) !merge.Validation {
    if (!try unchanged(a, root, entries) or !eq(job.fingerprint, try commandIdentity(a, job.argv))) return error.ValidationStale;
    var env = try environment(a);
    const argv = try wrapper.wrap(a, job.argv, root, &env);
    const res = try command.run(a, .{ .argv = argv, .environ_map = &env, .cwd = .{ .path = root }, .timeout_ms = 600_000, .cancel = null, .stdout_limit = 2 << 20, .stderr_limit = 2 << 20 }, null);
    const code: u8 = switch (res.term) {
        .exited => |v| v,
        else => 255,
    };
    const bytes = try std.mem.concat(a, u8, &.{ res.stdout, res.stderr });
    if (std.unicode.utf8ValidateSlice(bytes)) output.* = bytes;
    const valid = try unchanged(a, root, entries) and eq(job.fingerprint, try commandIdentity(a, job.argv));
    return .{ .state = if (!valid) .stale else if (code == 0) .passed else .failed, .exit_code = code, .timestamp_ms = afs.nowMs(), .input = input, .command_hash = job.fingerprint };
}

pub fn run(a: A, job: Job, wrapper: anytype) Report {
    var report = Report{ .source = .{}, .candidate = .{} };
    report.source = single(a, job, job.source, job.source_files, job.source_root, wrapper, &report.source_output) catch |err| blk: {
        report.source_output = @errorName(err);
        break :blk .{ .state = .failed, .timestamp_ms = afs.nowMs() };
    };
    report.candidate = single(a, job, job.candidate, job.merged_files, job.merged_root, wrapper, &report.candidate_output) catch |err| blk: {
        report.candidate_output = @errorName(err);
        break :blk .{ .state = .failed, .timestamp_ms = afs.nowMs() };
    };
    return report;
}

pub fn finish(p: afs.Project, job: Job, report: Report) !merge.Candidate {
    var c = try merge.get(p, job.candidate_id);
    if (!eq(c.verification_id, job.id) or c.applied or c.source_validation.state != .running) return error.ValidationStale;
    _ = merge.recheck(p, job.binding, c) catch |err| {
        c.source_validation.state = .stale;
        c.candidate_validation.state = .stale;
        try p.db.put("candidate", c.id, c);
        return err;
    };
    c.source_validation = report.source;
    c.candidate_validation = report.candidate;
    const key = try c.inputsKey(p.a);
    try p.db.begin();
    errdefer p.db.rollback();
    // A successful build must not clear a failing test or a different test
    // filter. Save only the digest of each failed argv, never its arguments.
    // A command that could not even start cannot be required by name.
    const passed = report.source.state == .passed and report.candidate.state == .passed;
    const executed_failure = (report.source.state == .failed and report.source.exit_code != null) or
        (report.candidate.state == .failed and report.candidate.exit_code != null);
    const check = try fs.signature(p.a, job.argv);
    const scope = try c.scopeKey(p.a);
    const exact_failed = try updateFailures(p, "failed_commands", key, check, passed, executed_failure);
    const scope_failed = try updateFailures(p, "failed_scope_commands", scope, check, passed, executed_failure);
    if (!passed) {
        try p.db.put("validation_history", try c.historyKey(p.a), true);
        try p.db.put("failed_scope", scope, c.id);
        try p.db.put("failed_validation", key, c.id);
    } else {
        if (!exact_failed) try p.db.remove("failed_validation", key);
        if (!scope_failed and !exact_failed) try p.db.remove("failed_scope", scope);
    }
    c.validation_blocked = try c.blocked(p);
    try p.db.put("candidate", c.id, c);
    try p.db.commit();
    return c;
}

// Track failed commands for both a complete input and the path selection.
// A different target may fix a failure, but a weaker check cannot clear it.
fn updateFailures(p: afs.Project, kind: Str, key: Str, check: Str, passed: bool, failed: bool) !bool {
    const previous = try p.db.get([]const Str, kind, key) orelse &.{};
    var pending: std.ArrayList(Str) = .empty;
    for (previous) |hash| {
        if ((passed or failed) and eq(check, hash)) continue;
        try pending.append(p.a, hash);
    }
    if (failed) try pending.append(p.a, check);
    if (pending.items.len != 0) {
        try p.db.put(kind, key, pending.items);
    } else if (previous.len != 0) try p.db.remove(kind, key);
    return pending.items.len != 0;
}

/// The persisted argument list contains only the executable. Other arguments
/// are represented by the validation hash. Recheck host and executable
/// identity before publishing evidence from an earlier process.
pub fn checkContext(a: A, candidate: merge.Candidate) !void {
    if (candidate.validation_argv.len != 1 or candidate.validation_context.len == 0 or
        !eq(candidate.validation_context, try commandIdentity(a, candidate.validation_argv))) return error.ValidationStale;
}

/// At daemon startup no validating job is owned by this process. Preserve
/// evidence but require a fresh run. Never infer success or resume a command.
pub fn interruptPending(p: afs.Project) !void {
    for (try p.db.keys("candidate")) |id| {
        var c = try merge.get(p, id);
        if (c.source_validation.state != .running and c.candidate_validation.state != .running) continue;
        c.source_validation.state = .stale;
        c.candidate_validation.state = .stale;
        try p.db.put("candidate", id, c);
    }
}
