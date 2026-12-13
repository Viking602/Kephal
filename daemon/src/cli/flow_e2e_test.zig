//! End-to-end tests of `kephal flow` and `kephal node`: the built kephal
//! binary (KEPHAL_E2E_EXE in the working directory, see build.zig) against a real daemon on a
//! temporary data directory, with real shell nodes. Each wait polls a
//! condition with a deadline; no test sleeps for a fixed time.
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("shared");

const a = std.testing.allocator;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

var exe_buf: [4096]u8 = undefined;
var exe_len: usize = 0;

fn exePath() ![]const u8 {
    if (exe_len == 0) {
        const v = std.c.getenv("KEPHAL_E2E_EXE") orelse return error.SkipZigTest;
        const n = try std.Io.Dir.cwd().realPathFile(io(), std.mem.span(v), &exe_buf);
        exe_len = n;
    }
    return exe_buf[0..exe_len];
}

const Out = struct {
    code: u8,
    stdout: []u8,
    stderr: []u8,
    fn deinit(o: Out) void {
        a.free(o.stdout);
        a.free(o.stderr);
    }
    fn has(o: Out, needle: []const u8) bool {
        return std.mem.indexOf(u8, o.stdout, needle) != null;
    }
};

const Env = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    data: []u8,
    work: []u8,
    daemon: ?std.process.Child = null,

    fn init() !Env {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io(), "data");
        try tmp.dir.createDirPath(io(), "work");
        const root = try tmp.dir.realPathFileAlloc(io(), ".", a);
        return .{
            .tmp = tmp,
            .root = root,
            .data = try std.fs.path.join(a, &.{ root, "data" }),
            .work = try std.fs.path.join(a, &.{ root, "work" }),
        };
    }

    fn deinit(e: *Env) void {
        e.stop();
        a.free(e.root);
        a.free(e.data);
        a.free(e.work);
        e.tmp.cleanup();
    }

    /// Start `kephal daemon` and wait until it answers.
    fn start(e: *Env) !void {
        const log_path = try std.fs.path.join(a, &.{ e.root, "daemon.log" });
        defer a.free(log_path);
        const log = try std.Io.Dir.cwd().createFile(io(), log_path, .{ .truncate = false });
        defer log.close(io());
        e.daemon = try std.process.spawn(std.testing.io, .{
            .argv = &.{ try exePath(), "daemon", "--data-dir", e.data },
            .stdin = .ignore,
            .stdout = .{ .file = log },
            .stderr = .{ .file = log },
        });
        var i: usize = 0;
        while (i < 400) : (i += 1) {
            if (shared.transport.V2Client.connect(a, e.data)) |cl| {
                var c = cl;
                c.close();
                return;
            } else |_| {}
            io().sleep(.fromMilliseconds(25), .awake) catch {};
        }
        return error.DaemonDidNotStart;
    }

    /// SIGKILL the daemon, as a crash does.
    fn stop(e: *Env) void {
        if (e.daemon) |*d| d.kill(std.testing.io);
        e.daemon = null;
    }

    /// Run `kephal <args> --data-dir <data>` in the work directory.
    fn kephal(e: *Env, args: []const []const u8) !Out {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(a);
        try argv.append(a, try exePath());
        try argv.appendSlice(a, args);
        try argv.appendSlice(a, &.{ "--data-dir", e.data });
        const r = try std.process.run(a, std.testing.io, .{ .argv = argv.items, .cwd = .{ .path = e.work } });
        return .{ .code = switch (r.term) {
            .exited => |c| c,
            else => 255,
        }, .stdout = r.stdout, .stderr = r.stderr };
    }

    fn spawnKephal(e: *Env, args: []const []const u8, out_name: []const u8) !std.process.Child {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(a);
        try argv.append(a, try exePath());
        try argv.appendSlice(a, args);
        try argv.appendSlice(a, &.{ "--data-dir", e.data });
        const out = try e.tmp.dir.createFile(io(), out_name, .{});
        defer out.close(io());
        return std.process.spawn(std.testing.io, .{ .argv = argv.items, .cwd = .{ .path = e.work }, .stdin = .ignore, .stdout = .{ .file = out }, .stderr = .ignore });
    }

    fn readTmp(e: *Env, name: []const u8) ![]u8 {
        return e.tmp.dir.readFileAlloc(io(), name, a, .limited(1 << 20));
    }

    fn save(e: *Env, name: []const u8, json: []const u8) !void {
        try e.tmp.dir.writeFile(io(), .{ .sub_path = name, .data = json });
        const path = try std.fs.path.join(a, &.{ e.root, name });
        defer a.free(path);
        const o = try e.kephal(&.{ "flow", "save", path });
        defer o.deinit();
        try expectCode(0, o);
    }

    /// Wait until a file in the work directory exists; return its trimmed text.
    fn waitWorkFile(e: *Env, name: []const u8) ![]u8 {
        const path = try std.fs.path.join(a, &.{ e.work, name });
        defer a.free(path);
        var i: usize = 0;
        while (i < 400) : (i += 1) {
            if (std.Io.Dir.cwd().readFileAlloc(io(), path, a, .limited(4096))) |raw| {
                if (std.mem.trim(u8, raw, " \n").len > 0) return raw;
                a.free(raw);
            } else |_| {}
            io().sleep(.fromMilliseconds(25), .awake) catch {};
        }
        return error.Timeout;
    }

    fn touchWork(e: *Env, name: []const u8) !void {
        const path = try std.fs.path.join(a, &.{ e.work, name });
        defer a.free(path);
        try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = path, .data = "go" });
    }
};

fn expectCode(want: u8, o: Out) !void {
    if (o.code != want) {
        std.debug.print("exit {d} (want {d})\nstdout:\n{s}\nstderr:\n{s}\n", .{ o.code, want, o.stdout, o.stderr });
        return error.TestUnexpectedExitCode;
    }
}

fn runIdOf(o: Out) ![]const u8 {
    const key = "run_id: ";
    const i = std.mem.indexOf(u8, o.stdout, key) orelse return error.NoRunId;
    const rest = o.stdout[i + key.len ..];
    return rest[0 .. std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len];
}

/// Wait until the process catches signal `sig` (Linux /proc SigCgt mask).
fn waitSignalCaught(pid: std.posix.pid_t, sig: u6) !void {
    var buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "/proc/{d}/status", .{pid});
    var i: usize = 0;
    while (i < 400) : (i += 1) {
        if (std.Io.Dir.cwd().openFile(io(), path, .{})) |f| {
            defer f.close(io());
            var sbuf: [4096]u8 = undefined;
            var len: usize = 0;
            while (len < sbuf.len) {
                const n = f.readStreaming(io(), &.{sbuf[len..]}) catch break;
                if (n == 0) break;
                len += n;
            }
            const st = sbuf[0..len];
            if (std.mem.indexOf(u8, st, "SigCgt:")) |at| {
                const rest = std.mem.trim(u8, st[at + 7 ..][0 .. std.mem.indexOfScalar(u8, st[at..], '\n').? - 7], " \t");
                const mask = std.fmt.parseInt(u64, rest, 16) catch 0;
                if (mask & (@as(u64, 1) << (sig - 1)) != 0) return;
            }
        } else |_| {}
        io().sleep(.fromMilliseconds(10), .awake) catch {};
    }
    return error.SignalNotCaught;
}

fn processAlive(pid: std.posix.pid_t) bool {
    return std.c.kill(pid, @fromBackingInt(@intCast(0))) == 0;
}

fn waitDead(pid: std.posix.pid_t) !void {
    var i: usize = 0;
    while (i < 200) : (i += 1) {
        if (!processAlive(pid)) return;
        io().sleep(.fromMilliseconds(25), .awake) catch {};
    }
    return error.ProcessStillAlive;
}

const chain =
    \\{"id":"chain","name":"Chain","nodes":[
    \\ {"id":"a","kind":"shell","prompt":"echo one > f.txt","outputs":["next"]},
    \\ {"id":"b","kind":"shell","prompt":"cat f.txt >/dev/null && echo two >> f.txt","outputs":["next"]},
    \\ {"id":"c","kind":"shell","prompt":"cat f.txt","outputs":["next"]}],
    \\ "edges":[{"from":"a","fromPort":"next","to":"b"},{"from":"b","fromPort":"next","to":"c"}]}
;

test "a competing daemon never opens the database before taking ownership" {
    var e = try Env.init();
    defer e.deinit();
    var owner = try shared.transport.Listener.bind(a, e.data);
    defer owner.close();
    const duplicate = try e.kephal(&.{"daemon"});
    defer duplicate.deinit();
    try std.testing.expect(duplicate.code != 0);
    try std.testing.expectError(error.FileNotFound, e.tmp.dir.access(io(), "data/kephal.sqlite", .{}));
}

test "e2e: flow run, wait, status, logs, cancel, gates, trust, isolation" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    _ = try exePath();
    var e = try Env.init();
    defer e.deinit();
    try e.start();

    // A 3-node shell workflow: exit 0 and the JSON fields of section 9.1.
    try e.save("chain.json", chain);
    {
        const o = try e.kephal(&.{ "flow", "run", "chain", "--json", "--goal", "build it" });
        defer o.deinit();
        try expectCode(0, o);
        const R = struct { status: []const u8, run_id: []const u8, ports: []const []const u8, duration: []const u8, nodes_executed: i64, retries: i64, summary: []const u8 };
        const r = try std.json.parseFromSlice(R, a, o.stdout, .{ .ignore_unknown_fields = true });
        defer r.deinit();
        try std.testing.expectEqualStrings("completed", r.value.status);
        try std.testing.expect(std.mem.startsWith(u8, r.value.run_id, "dag-"));
        try std.testing.expectEqualStrings("next", r.value.ports[0]);
        try std.testing.expectEqual(@as(i64, 3), r.value.nodes_executed);
        try std.testing.expectEqual(@as(i64, 0), r.value.retries);
        try std.testing.expectEqualStrings("one\ntwo", r.value.summary);
    }
    // Text mode: the receipt first, then the result.
    {
        const o = try e.kephal(&.{ "flow", "run", "chain" });
        defer o.deinit();
        try expectCode(0, o);
        try std.testing.expect(std.mem.startsWith(u8, o.stdout, "status: started\nrun_id: dag-"));
        try std.testing.expect(o.has("status: completed\n"));
        try std.testing.expect(o.has("duration: "));
    }
    // A failing node: exit 1, the failed node and the resume command.
    try e.save("fail.json",
        \\{"id":"fail","nodes":[{"id":"a","kind":"shell","prompt":"echo boom; exit 3","outputs":["next"]},
        \\ {"id":"b","kind":"shell","prompt":"echo never","outputs":["next"]}],"edges":[{"from":"a","fromPort":"next","to":"b"}]}
    );
    {
        const o = try e.kephal(&.{ "flow", "run", "fail" });
        defer o.deinit();
        try expectCode(1, o);
        try std.testing.expect(o.has("status: failed\n"));
        try std.testing.expect(o.has("failed_node: a\n"));
        try std.testing.expect(o.has("--retry-failed --wait"));
        const r = try e.kephal(&.{ "flow", "resume", try runIdOf(o) });
        defer r.deinit();
        try expectCode(1, r);
        try std.testing.expect(std.mem.indexOf(u8, r.stderr, "--retry-failed") != null);
    }

    // --async returns the run id; flow wait blocks until the run ends.
    try e.save("gated.json",
        \\{"id":"gated","name":"Gated","nodes":[{"id":"s","kind":"shell","prompt":"echo started; while [ ! -f go ]; do sleep 0.02; done; echo finished","outputs":["next"]}]}
    );
    {
        const o = try e.kephal(&.{ "flow", "run", "gated", "--async", "--json" });
        defer o.deinit();
        try expectCode(0, o);
        const R = struct { status: []const u8, run_id: []const u8 };
        const r = try std.json.parseFromSlice(R, a, o.stdout, .{});
        defer r.deinit();
        try std.testing.expectEqualStrings("started", r.value.status);
        const id = r.value.run_id;

        const st = try e.kephal(&.{ "flow", "status", id });
        defer st.deinit();
        try expectCode(0, st);
        try std.testing.expect(st.has("status: running\n"));
        try std.testing.expect(st.has("active_nodes: s"));
        const list = try e.kephal(&.{ "flow", "status" });
        defer list.deinit();
        try std.testing.expect(list.has(id));
        const ls = try e.kephal(&.{ "flow", "ls" });
        defer ls.deinit();
        try std.testing.expect(ls.has("gated\tcatalog\tGated"));
        const insp = try e.kephal(&.{ "flow", "inspect", "chain" });
        defer insp.deinit();
        try expectCode(0, insp);
        try std.testing.expect(insp.has("  - b [shell]"));
        try std.testing.expect(insp.has("a.next -> b"));

        // A short wait ends with exit 2 while the run goes on.
        const short = try e.kephal(&.{ "flow", "wait", id, "--wait-timeout", "200ms" });
        defer short.deinit();
        try expectCode(2, short);
        try std.testing.expect(short.has("resume_cmd: kephal flow wait "));

        // Ctrl+C during flow wait hands off (exit 2) and the run goes on.
        if (builtin.os.tag == .linux) {
            var w = try e.spawnKephal(&.{ "flow", "wait", id }, "sigint.out");
            try waitSignalCaught(w.id.?, 2);
            _ = std.c.kill(w.id.?, .INT);
            const term = try w.wait(std.testing.io);
            try std.testing.expectEqual(@as(u8, 2), term.exited);
            const sout = try e.readTmp("sigint.out");
            defer a.free(sout);
            try std.testing.expect(std.mem.indexOf(u8, sout, "status: running\n") != null);
            const still = try e.kephal(&.{ "flow", "status", id });
            defer still.deinit();
            try std.testing.expect(still.has("status: running\n"));
        }

        var waiter = try e.spawnKephal(&.{ "flow", "wait", id, "--json" }, "wait.out");
        var tail = try e.spawnKephal(&.{ "flow", "tail", id, "--follow" }, "tail.out");
        try e.touchWork("go");
        const wt = try waiter.wait(std.testing.io);
        try std.testing.expectEqual(@as(u8, 0), wt.exited);
        const wout = try e.readTmp("wait.out");
        defer a.free(wout);
        try std.testing.expect(std.mem.indexOf(u8, wout, "\"status\": \"completed\"") != null);
        _ = try tail.wait(std.testing.io);
        const tout = try e.readTmp("tail.out");
        defer a.free(tout);
        try std.testing.expectEqualStrings("started\nfinished\n", tout);
        const logs = try e.kephal(&.{ "flow", "logs", id, "s" });
        defer logs.deinit();
        try std.testing.expectEqualStrings("started\nfinished\n", logs.stdout);
    }

    // flow cancel stops a running node and its child processes.
    try e.save("kids.json",
        \\{"id":"kids","nodes":[{"id":"k","kind":"shell","prompt":"sleep 300 & echo $! > kid.pid; wait","outputs":["next"]}]}
    );
    {
        const o = try e.kephal(&.{ "flow", "run", "kids", "--async" });
        defer o.deinit();
        try expectCode(0, o);
        const raw_pid = try e.waitWorkFile("kid.pid");
        defer a.free(raw_pid);
        const pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, raw_pid, " \n"), 10);
        try std.testing.expect(processAlive(pid));
        const c = try e.kephal(&.{ "flow", "cancel", try runIdOf(o), "--reason", "e2e stop" });
        defer c.deinit();
        try expectCode(0, c);
        try std.testing.expect(c.has("status: cancelled\n"));
        try waitDead(pid);
        const st = try e.kephal(&.{ "flow", "status", try runIdOf(o), "--json" });
        defer st.deinit();
        try std.testing.expect(st.has("\"error\": \"e2e stop\""));
    }

    // A human gate blocks; --human-timeout hands off with exit 2; resolve continues.
    try e.save("gate.json",
        \\{"id":"gate","success_ports":["approved"],"nodes":[{"id":"g","kind":"human_gate","title":"Approve","outputs":["approved","rejected"]}]}
    );
    {
        const o = try e.kephal(&.{ "flow", "run", "gate", "--human-timeout", "1s" });
        defer o.deinit();
        try expectCode(2, o);
        try std.testing.expect(o.has("status: waiting_human\n"));
        try std.testing.expect(o.has("blocked_node: g (Approve)\n"));
        try std.testing.expect(o.has("available_ports: [approved, rejected]\n"));
        const id = try runIdOf(o);
        const r = try e.kephal(&.{ "flow", "resolve", id, "g", "--port", "approved", "--note", "ok", "--wait", "--json" });
        defer r.deinit();
        try expectCode(0, r);
        try std.testing.expect(r.has("\"status\": \"completed\""));
    }
    {
        // A port outside success_ports: exit 3.
        const o = try e.kephal(&.{ "flow", "run", "gate", "--human-timeout", "0s" });
        defer o.deinit();
        try expectCode(2, o);
        const r = try e.kephal(&.{ "flow", "resolve", try runIdOf(o), "--port", "rejected", "--wait" });
        defer r.deinit();
        try expectCode(3, r);
    }

    // --require-isolation (Go dagIsolation): a node that declares deny or
    // container isolation fails closed while no sandbox backend is selected;
    // a workflow without such nodes runs.
    {
        try e.save("boxed.json",
            \\{"id":"boxed","nodes":[{"id":"x","kind":"shell","prompt":"echo x","outputs":["next"],"sandbox_cfg":{"mode":"host","mounts":[{"path":".","access":"rw"},{"path":"secret","access":"deny"}]}}]}
        );
        const o = try e.kephal(&.{ "flow", "run", "boxed", "--require-isolation" });
        defer o.deinit();
        try expectCode(1, o);
        try std.testing.expect(std.mem.indexOf(u8, o.stderr, "IsolationUnavailable") != null);
        const c = try e.kephal(&.{ "flow", "run", "chain", "--require-isolation" });
        defer c.deinit();
        try expectCode(0, c);
        const g = try e.kephal(&.{ "flow", "run", "gate", "--require-isolation", "--human-timeout", "0s" });
        defer g.deinit();
        try expectCode(2, g);
    }

    // flow trust changes what flow run accepts.
    try e.tmp.dir.createDirPath(io(), "work/.kephal/flows");
    try e.tmp.dir.writeFile(io(), .{ .sub_path = "work/.kephal/flows/proj.json", .data =
        \\{"id":"proj","name":"Project flow","nodes":[{"id":"p","kind":"shell","prompt":"echo from-project","outputs":["next"]}]}
    });
    {
        const o = try e.kephal(&.{ "flow", "run", "proj" });
        defer o.deinit();
        try expectCode(1, o);
        try std.testing.expect(std.mem.indexOf(u8, o.stderr, "UntrustedProjectPackage") != null);
        const ls = try e.kephal(&.{ "flow", "ls" });
        defer ls.deinit();
        try std.testing.expect(ls.has("# untrusted flow proj"));
        // Without a terminal the trust is refused.
        const t = try e.kephal(&.{ "flow", "trust", "proj" });
        defer t.deinit();
        try expectCode(1, t);
        try std.testing.expectEqual(@as(u8, 0), try trustOnPty(&e, "proj"));
        const ok = try e.kephal(&.{ "flow", "run", "proj", "--json" });
        defer ok.deinit();
        try expectCode(0, ok);
        try std.testing.expect(ok.has("from-project"));
        const ls2 = try e.kephal(&.{ "flow", "ls" });
        defer ls2.deinit();
        try std.testing.expect(ls2.has("proj\tproject\tProject flow"));
    }

    // kephal node: a plugin runs as a one-node workflow; kephal dag is the flow alias.
    {
        try e.tmp.dir.writeFile(io(), .{ .sub_path = "echoer.json", .data =
            \\{"id":"echoer","name":"Echoer","runner":{"kind":"shell"},"outputs":["next"],"script_name":"run.sh","script_body":"echo goal=$KEPHAL_DAG_GOAL"}
        });
        const path = try std.fs.path.join(a, &.{ e.root, "echoer.json" });
        defer a.free(path);
        const s = try e.kephal(&.{ "node", "save", path });
        defer s.deinit();
        try expectCode(0, s);
        const r = try e.kephal(&.{ "node", "run", "echoer", "--goal", "G1", "--json" });
        defer r.deinit();
        try expectCode(0, r);
        try std.testing.expect(r.has("goal=G1"));
        const d = try e.kephal(&.{ "dag", "status" });
        defer d.deinit();
        try expectCode(0, d);
        try std.testing.expect(d.has("completed"));
    }
}

extern "c" fn openpty(amaster: *c_int, aslave: *c_int, name: ?[*]u8, termp: ?*const anyopaque, winp: ?*const anyopaque) c_int;

/// Run `kephal flow trust <target>` with a terminal on stdin and answer "y".
fn trustOnPty(e: *Env, target: []const u8) !u8 {
    var master: c_int = -1;
    var slave: c_int = -1;
    if (openpty(&master, &slave, null, null, null) != 0) return error.OpenPtyFailed;
    defer _ = std.c.close(master);
    _ = std.c.write(master, "y\n", 2);
    const tty: std.Io.File = .{ .handle = slave, .flags = .{ .nonblocking = false } };
    const out = try e.tmp.dir.createFile(io(), "trust.out", .{});
    defer out.close(io());
    var child = try std.process.spawn(std.testing.io, .{
        .argv = &.{ try exePath(), "flow", "trust", target, "--data-dir", e.data },
        .cwd = .{ .path = e.work },
        .stdin = .{ .file = tty },
        .stdout = .{ .file = out },
        .stderr = .{ .file = out },
    });
    _ = std.c.close(slave);
    const term = try child.wait(std.testing.io);
    const text = try e.readTmp("trust.out");
    defer a.free(text);
    if (std.mem.indexOf(u8, text, "trusted: ") == null) std.debug.print("trust output:\n{s}\n", .{text});
    return switch (term) {
        .exited => |c| c,
        else => 255,
    };
}

test "e2e: flow resume continues an interrupted run after a daemon restart" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    _ = try exePath();
    var e = try Env.init();
    defer e.deinit();
    try e.start();
    try e.save("again.json",
        \\{"id":"again","nodes":[{"id":"a","kind":"shell","prompt":"if [ -f resumed ]; then echo second; else touch resumed; echo $$ > a.pid; exec sleep 300; fi","outputs":["next"]},
        \\ {"id":"b","kind":"shell","prompt":"echo after","outputs":["next"]}],"edges":[{"from":"a","fromPort":"next","to":"b"}]}
    );
    const o = try e.kephal(&.{ "flow", "run", "again", "--async" });
    defer o.deinit();
    try expectCode(0, o);
    const id = try a.dupe(u8, try runIdOf(o));
    defer a.free(id);
    const raw_pid = try e.waitWorkFile("a.pid");
    defer a.free(raw_pid);
    const pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, raw_pid, " \n"), 10);

    // The daemon dies; its node process is an orphan that the test removes.
    e.stop();
    _ = std.c.kill(pid, .KILL);
    try waitDead(pid);
    try e.start();

    const st = try e.kephal(&.{ "flow", "status", id });
    defer st.deinit();
    try std.testing.expect(st.has("status: interrupted\n"));
    try std.testing.expect(st.has("--retry-interrupted --wait"));
    const r = try e.kephal(&.{ "flow", "resume", id, "--retry-interrupted", "--wait", "--json" });
    defer r.deinit();
    try expectCode(0, r);
    try std.testing.expect(r.has("\"status\": \"completed\""));
    try std.testing.expect(r.has("after"));
}

test {
    _ = @import("sandbox_e2e_test.zig");
}
