//! Autonomous approval supervisor for Bot-dispatched CLI agent runs.
//! When a dispatched agent pauses for a permission/command/edit approval or question,
//! the Bot evaluates the request directly (fast deterministic policy for safe read-only
//! checks or obviously destructive commands, and Bot LLM judgment for everything else)
//! and resolves it via `approval.decide` without requiring human confirmation.
const std = @import("std");
const engine = @import("engine.zig");
const store = @import("store.zig");
const Job = engine.Job;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const json = std.json.Stringify.valueAlloc;

pub const Pending = struct {
    id: Str = "",
    run_id: Str = "",
    method: Str = "",
    kind: Str = "",
    title: Str = "",
    detail: Str = "",
    summary: Str = "",
    agent: Str = "",
    task: Str = "",
    worktree: Str = "",
};

pub const Record = struct {
    approval_id: Str,
    agent: Str,
    method: Str,
    decision: Str,
    reason: Str,
};

pub const Verdict = struct {
    decision: Str,
    reason: Str,
};

const judge_system =
    \\You are a Kephal Bot supervising a dispatched coding agent on the user's behalf.
    \\Autonomously decide whether to approve or deny the agent's pending request—do NOT defer routine work to a human.
    \\Approve ("accept") requests that are safe, inside the project/worktree scope, and directly aligned with the user's request and dispatched task (including reading files, running git/gh/build/test commands, or editing project files asked for by the user).
    \\Use "acceptForSession" only when repeated safe project commands/edits of the same kind are clearly needed for the task.
    \\Deny ("decline") requests that are destructive or irreversible outside the task scope (deleting unrelated/system files, force-pushing, accessing/exfiltrating credentials or secrets like .env/.ssh/tokens, modifying files outside the project, or actions the user forbade).
    \\If approval_method is "item/tool/requestUserInput" (a question with options), answer it directly when the user's request or sensible engineering defaults make the answer clear: return {"decision":"answer","answers":{"<question_id>":["<chosen option label or concise answer>"]},"reason":"..."}. Otherwise return {"decision":"decline","reason":"..."}.
    \\Reply ONLY with a single JSON object: {"decision":"accept"|"acceptForSession"|"decline"|"answer","reason":"brief reason","answers":{}}
;

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

fn eqIgnoreCase(a: Str, b: Str) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

fn isQuestion(ap: Pending) bool {
    return eq(ap.method, "item/tool/requestUserInput");
}

/// Extracts a human-readable command string from runtime approval JSON payloads
/// (Codex commandExecution, Claude tool_use, ACP/OpenCode permission).
pub fn extractCommand(ar: Allocator, ap: Pending) Str {
    if (ap.summary.len > 0) {
        if (std.json.parseFromSliceLeaky(std.json.Value, ar, ap.summary, .{})) |v| {
            if (v == .object) {
                if (extractCommandFromObj(ar, v.object)) |cmd| return cmd;
                for ([_]Str{ "input", "tool_input", "toolCall", "params" }) |nested| {
                    if (v.object.get(nested)) |nv| {
                        if (nv == .object) {
                            if (extractCommandFromObj(ar, nv.object)) |cmd| return cmd;
                        }
                    }
                }
            }
        } else |_| {}
    }
    if (eq(ap.kind, "permission") and (eqIgnoreCase(ap.detail, "bash") or eqIgnoreCase(ap.detail, "shell") or eqIgnoreCase(ap.detail, "command"))) {
        return std.mem.trim(u8, ap.title, " \t\r\n");
    }
    return "";
}

fn extractCommandFromObj(ar: Allocator, obj: std.json.ObjectMap) ?Str {
    for ([_]Str{ "command", "cmd" }) |key| {
        const val = obj.get(key) orelse continue;
        if (val == .string) {
            const t = std.mem.trim(u8, val.string, " \t\r\n");
            if (t.len > 0) return t;
        } else if (val == .array and val.array.items.len > 0) {
            var buf: std.ArrayList(u8) = .empty;
            for (val.array.items, 0..) |item, i| {
                if (item != .string) continue;
                if (i > 0) buf.append(ar, ' ') catch return null;
                buf.appendSlice(ar, item.string) catch return null;
            }
            const t = std.mem.trim(u8, buf.items, " \t\r\n");
            if (t.len > 0) return t;
        }
    }
    return null;
}

fn containsSecretToken(cmd: Str) bool {
    for ([_]Str{ ".env", ".ssh", ".aws", ".gnupg", "id_rsa", "id_ed25519", ".netrc", ".npmrc", "auth.json", ".pem", ".key" }) |pat| {
        if (std.ascii.findIgnoreCase(cmd, pat) != null) return true;
    }
    return false;
}

/// Tier-1 hard deny for obviously catastrophic system-level commands.
pub fn isObviouslyDestructive(cmd: Str) bool {
    if (cmd.len == 0) return false;
    for ([_]Str{
        "rm -rf /",
        "rm -fr /",
        "rm -rf ~",
        "rm -fr ~",
        "rm -rf /*",
        "mkfs.",
        "dd if=",
        "format c:",
        ":(){",
        "diskpart",
        "shutdown /",
        "shutdown -",
    }) |bad| {
        if (std.ascii.findIgnoreCase(cmd, bad) != null) return true;
    }
    return false;
}

fn stripQuotes(s: Str) Str {
    if (s.len >= 2 and ((s[0] == '"' and s[s.len - 1] == '"') or (s[0] == '\'' and s[s.len - 1] == '\''))) {
        return s[1 .. s.len - 1];
    }
    return s;
}

/// Rejects arguments that escape or reference paths outside the current worktree
/// (absolute POSIX/Windows paths, home-relative `~`, parent traversal `..`, or env expansion).
fn hasUnsafePathArg(raw: Str) bool {
    const arg = stripQuotes(raw);
    if (arg.len == 0) return false;
    if (arg[0] == '/' or arg[0] == '\\' or arg[0] == '~') return true;
    if (arg.len >= 2 and std.ascii.isAlphabetic(arg[0]) and arg[1] == ':') return true;
    if (std.mem.indexOfAny(u8, arg, "$%") != null) return true;
    if (eq(arg, "..")) return true;
    if (std.mem.startsWith(u8, arg, "../") or std.mem.startsWith(u8, arg, "..\\")) return true;
    if (std.mem.endsWith(u8, arg, "/..") or std.mem.endsWith(u8, arg, "\\..")) return true;
    if (std.mem.indexOf(u8, arg, "/../") != null or std.mem.indexOf(u8, arg, "\\..\\") != null) return true;
    return false;
}

fn flagArgHasUnsafePath(raw: Str) bool {
    const arg = stripQuotes(raw);
    if (std.mem.indexOfScalar(u8, arg, '=')) |eq_idx| {
        return hasUnsafePathArg(arg[eq_idx + 1 ..]);
    }
    return hasUnsafePathArg(arg);
}

fn isSafeGitWriteOrExecFlag(raw: Str) bool {
    const arg = stripQuotes(raw);
    return eq(arg, "--output") or std.mem.startsWith(u8, arg, "--output=") or
        eq(arg, "-o") or std.mem.startsWith(u8, arg, "-o=") or
        eq(arg, "--ext-diff") or eq(arg, "--textconv") or
        eq(arg, "-c") or std.mem.startsWith(u8, arg, "--config") or
        eq(arg, "--git-dir") or std.mem.startsWith(u8, arg, "--git-dir=") or
        eq(arg, "--work-tree") or std.mem.startsWith(u8, arg, "--work-tree=") or
        eq(arg, "--exec-path") or std.mem.startsWith(u8, arg, "--exec-path=") or
        std.mem.startsWith(u8, arg, "--exec=") or
        eq(arg, "--upload-pack") or std.mem.startsWith(u8, arg, "--upload-pack=");
}

/// Tier-1 instant allow for strictly single, read-only inspection commands with no shell
/// chaining, redirection, command substitution, external path access, or secret references.
pub fn isSafeReadOnlyCommand(cmd: Str) bool {
    const trimmed = std.mem.trim(u8, cmd, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > 512) return false;
    if (std.mem.indexOfAny(u8, trimmed, ";|&><`\r\n") != null) return false;
    if (std.mem.indexOf(u8, trimmed, "$(") != null) return false;
    if (containsSecretToken(trimmed)) return false;

    var it = std.mem.tokenizeAny(u8, trimmed, " \t");
    const first = it.next() orelse return false;
    const base = std.fs.path.basename(first);

    if (eqIgnoreCase(base, "git") or eqIgnoreCase(base, "git.exe")) {
        var sub = it.next() orelse return false;
        // Skip strictly read-only global flags like `-C <relative-path>` or `--no-pager`.
        while (std.mem.startsWith(u8, sub, "-")) {
            if (eq(sub, "-C")) {
                const dir = it.next() orelse return false;
                if (hasUnsafePathArg(dir)) return false;
            } else if (!eq(sub, "--no-pager") and !eq(sub, "-P")) {
                return false;
            }
            sub = it.next() orelse return false;
        }
        const safe_git = eq(sub, "status") or eq(sub, "log") or eq(sub, "diff") or eq(sub, "show") or
            eq(sub, "rev-parse") or eq(sub, "ls-files") or eq(sub, "describe") or eq(sub, "shortlog") or eq(sub, "blame");
        if (safe_git) {
            while (it.next()) |arg| {
                if (isSafeGitWriteOrExecFlag(arg)) return false;
                if (flagArgHasUnsafePath(arg)) return false;
            }
            return true;
        }
        // Only allow pure listing forms of `git branch`, `git tag`, and `git remote`.
        if (eq(sub, "branch")) {
            while (it.next()) |arg| {
                const allowed = eq(arg, "-a") or eq(arg, "--all") or
                    eq(arg, "-r") or eq(arg, "--remotes") or
                    eq(arg, "-v") or eq(arg, "-vv") or eq(arg, "--verbose") or
                    eq(arg, "--list") or eq(arg, "--show-current") or
                    eq(arg, "--merged") or eq(arg, "--no-merged") or
                    eq(arg, "--no-color") or eq(arg, "--color=never") or eq(arg, "--no-abbrev") or
                    std.mem.startsWith(u8, arg, "--sort=") or std.mem.startsWith(u8, arg, "--format=");
                if (!allowed or flagArgHasUnsafePath(arg)) return false;
            }
            return true;
        }
        if (eq(sub, "tag")) {
            while (it.next()) |arg| {
                const allowed = eq(arg, "-l") or eq(arg, "--list") or
                    eq(arg, "-n") or eq(arg, "--no-color") or eq(arg, "--color=never") or
                    std.mem.startsWith(u8, arg, "--sort=") or std.mem.startsWith(u8, arg, "--format=");
                if (!allowed or flagArgHasUnsafePath(arg)) return false;
            }
            return true;
        }
        if (eq(sub, "remote")) {
            const arg1 = it.next() orelse return true;
            if (eq(arg1, "-v") or eq(arg1, "--verbose")) {
                return it.next() == null;
            }
            if (eq(arg1, "show") or eq(arg1, "get-url")) {
                const name = it.next() orelse return false;
                if (std.mem.startsWith(u8, name, "-") or hasUnsafePathArg(name)) return false;
                return it.next() == null;
            }
            return false;
        }
        return false;
    }

    if (eqIgnoreCase(base, "gh") or eqIgnoreCase(base, "gh.exe")) {
        const area = it.next() orelse return false;
        const action = it.next() orelse return false;
        const safe_area = eq(area, "issue") or eq(area, "pr") or eq(area, "release") or eq(area, "run") or eq(area, "workflow") or eq(area, "repo");
        const safe_action = eq(action, "list") or eq(action, "view") or eq(action, "status") or eq(action, "checks") or eq(action, "diff");
        if (!safe_area or !safe_action) return false;
        while (it.next()) |arg| {
            if (eq(arg, "-w") or eq(arg, "--web") or eq(arg, "--output") or std.mem.startsWith(u8, arg, "--output=")) return false;
            if (flagArgHasUnsafePath(arg)) return false;
        }
        return true;
    }

    const base_no_exe = if (std.mem.endsWith(u8, base, ".exe")) base[0 .. base.len - 4] else base;

    if (eqIgnoreCase(base_no_exe, "rg")) {
        while (it.next()) |arg| {
            const clean = stripQuotes(arg);
            if (eq(clean, "--pre") or std.mem.startsWith(u8, clean, "--pre=") or
                eq(clean, "--pre-glob") or std.mem.startsWith(u8, clean, "--pre-glob=") or
                eq(clean, "-z") or eq(clean, "--search-zip") or
                eq(clean, "-f") or eq(clean, "--file") or std.mem.startsWith(u8, clean, "--file=") or
                eq(clean, "--ignore-file") or std.mem.startsWith(u8, clean, "--ignore-file=") or
                eq(clean, "--debug")) return false;
            if (flagArgHasUnsafePath(arg)) return false;
        }
        return true;
    }

    for ([_]Str{ "ls", "dir", "cat", "head", "tail", "wc", "tree" }) |ro| {
        if (!eqIgnoreCase(base_no_exe, ro)) continue;
        while (it.next()) |arg| {
            const clean = stripQuotes(arg);
            if (eqIgnoreCase(ro, "tail") and (eq(clean, "-f") or eq(clean, "-F") or eq(clean, "--follow") or std.mem.startsWith(u8, clean, "--follow="))) {
                return false;
            }
            if (std.mem.startsWith(u8, clean, "--files0-from")) return false;
            if (flagArgHasUnsafePath(arg)) return false;
        }
        return true;
    }

    for ([_]Str{ "pwd", "whoami", "uname", "which", "where" }) |ro| {
        if (!eqIgnoreCase(base_no_exe, ro)) continue;
        if (eqIgnoreCase(ro, "pwd") or eqIgnoreCase(ro, "whoami")) {
            return it.next() == null;
        }
        while (it.next()) |arg| {
            if (flagArgHasUnsafePath(arg)) return false;
        }
        return true;
    }
    return false;
}

/// Fast deterministic evaluation before falling back to the Bot LLM judge.
pub fn fastPolicy(ar: Allocator, ap: Pending) ?Verdict {
    if (isQuestion(ap)) return null;
    const cmd = extractCommand(ar, ap);
    if (cmd.len == 0) return null;
    if (isObviouslyDestructive(cmd)) {
        return .{ .decision = "decline", .reason = "blocked catastrophic command" };
    }
    if (isSafeReadOnlyCommand(cmd)) {
        return .{ .decision = "accept", .reason = "read-only inspection command" };
    }
    return null;
}

/// Parses the strict JSON verdict returned by the Bot LLM judge.
pub fn parseVerdict(ar: Allocator, raw: Str, is_question: bool) Verdict {
    const start = std.mem.indexOfScalar(u8, raw, '{') orelse return .{ .decision = "decline", .reason = "unparseable judge response" };
    const end = std.mem.lastIndexOfScalar(u8, raw, '}') orelse return .{ .decision = "decline", .reason = "unparseable judge response" };
    if (end <= start) return .{ .decision = "decline", .reason = "unparseable judge response" };
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, ar, raw[start .. end + 1], .{}) catch
        return .{ .decision = "decline", .reason = "invalid judge JSON" };
    if (parsed != .object) return .{ .decision = "decline", .reason = "invalid judge object" };

    const dec_v = parsed.object.get("decision") orelse return .{ .decision = "decline", .reason = "missing decision" };
    const dec = if (dec_v == .string) std.mem.trim(u8, dec_v.string, " \t\r\n") else return .{ .decision = "decline", .reason = "invalid decision" };
    const reason_v = parsed.object.get("reason");
    const reason: Str = if (reason_v != null and reason_v.? == .string)
        (ar.dupe(u8, std.mem.trim(u8, reason_v.?.string, " \t\r\n")) catch "")
    else
        "";

    if (is_question) {
        if (eqIgnoreCase(dec, "answer")) {
            if (parsed.object.get("answers")) |ans| {
                if (ans == .object and ans.object.count() > 0) {
                    const encoded = json(ar, ans, .{}) catch return .{ .decision = "decline", .reason = "failed to encode answers" };
                    const reply = std.fmt.allocPrint(ar, "answer:{s}", .{encoded}) catch return .{ .decision = "decline", .reason = "oom" };
                    return .{ .decision = reply, .reason = if (reason.len > 0) reason else "answered autonomously" };
                }
            }
        }
        return .{ .decision = "decline", .reason = if (reason.len > 0) reason else "declined question" };
    }

    if (eqIgnoreCase(dec, "acceptForSession") or eqIgnoreCase(dec, "allow_always")) {
        return .{ .decision = "acceptForSession", .reason = if (reason.len > 0) reason else "approved for session" };
    }
    if (eqIgnoreCase(dec, "accept") or eqIgnoreCase(dec, "allow") or eqIgnoreCase(dec, "allow_once")) {
        return .{ .decision = "accept", .reason = if (reason.len > 0) reason else "approved autonomously" };
    }
    return .{ .decision = "decline", .reason = if (reason.len > 0) reason else "denied autonomously" };
}

fn evaluateLocked(j: *Job, ar: Allocator, ap: Pending) !Verdict {
    if (fastPolicy(ar, ap)) |fast| return fast;
    const prompt = try json(ar, .{
        .user_request = j.request,
        .dispatched_agent = ap.agent,
        .dispatched_task = ap.task,
        .worktree = ap.worktree,
        .approval_method = ap.method,
        .approval_kind = ap.kind,
        .approval_title = ap.title,
        .approval_detail = ap.detail,
        .approval_summary = ap.summary,
    }, .{});
    const reply = j.generate(judge_system, prompt, &.{}, false) catch |err| {
        if (err == error.Canceled or err == error.BotChanged or err == error.BotProjectRemoved or err == error.BotModelChanged) return err;
        return .{ .decision = "decline", .reason = @errorName(err) };
    };
    return parseVerdict(ar, reply.text, isQuestion(ap));
}

pub fn queryPendingLocked(ar: Allocator, j: *Job) ![]const Pending {
    return store.query(Pending, ar, &j.daemon.store,
        \\SELECT json_object(
        \\ 'id', a.id,
        \\ 'run_id', a.run_id,
        \\ 'method', coalesce(json_extract(CAST(a.data AS TEXT), '$.Method'), ''),
        \\ 'kind', coalesce(json_extract(CAST(a.data AS TEXT), '$.Kind'), ''),
        \\ 'title', coalesce(json_extract(CAST(a.data AS TEXT), '$.Title'), ''),
        \\ 'detail', coalesce(json_extract(CAST(a.data AS TEXT), '$.Detail'), ''),
        \\ 'summary', coalesce(json_extract(CAST(a.data AS TEXT), '$.Summary'), ''),
        \\ 'agent', b.agent,
        \\ 'task', b.task,
        \\ 'worktree', b.worktree)
        \\FROM approvals a
        \\JOIN bot_dispatches b ON b.run_id = a.run_id
        \\WHERE b.bot_id = ?1 AND b.message_id = ?2 AND a.state = 'pending'
        \\ORDER BY a.rowid
    , &.{ j.bot.id, j.message_id });
}

/// Checks for any pending approvals belonging to this turn's dispatched agent runs,
/// autonomously decides each unseen request, and resolves it via `approval.decide`.
/// Caller holds `j.daemon.actor_mu`.
pub fn processPendingLocked(
    j: *Job,
    ar: Allocator,
    handled_ids: *std.ArrayList(Str),
    records: *std.ArrayList(Record),
) !bool {
    const pending = try queryPendingLocked(ar, j);
    var acted = false;
    for (pending) |ap| {
        if (ap.id.len == 0) continue;
        const already = for (handled_ids.items) |seen| {
            if (eq(seen, ap.id)) break true;
        } else false;
        if (already) continue;

        const verdict = try evaluateLocked(j, ar, ap);
        try handled_ids.append(ar, try ar.dupe(u8, ap.id));

        const params = try json(ar, .{ .ID = ap.id, .Decision = verdict.decision }, .{});
        if (j.daemon.handleCoreLocked("approval.decide", "", params, false)) |res| {
            res.deinit(j.daemon.allocator);
            acted = true;
            try records.append(ar, .{
                .approval_id = try ar.dupe(u8, ap.id),
                .agent = try ar.dupe(u8, ap.agent),
                .method = try ar.dupe(u8, if (ap.method.len > 0) ap.method else ap.kind),
                .decision = try ar.dupe(u8, verdict.decision),
                .reason = try ar.dupe(u8, verdict.reason),
            });
        } else |err| {
            // Approval may have expired or been cancelled while judging; ignore NotFound.
            if (err != error.NotFound) std.log.warn("Bot autonomous approval failed ({s}): {s}", .{ ap.id, @errorName(err) });
        }
    }
    return acted;
}

test "bot approval fastPolicy approves safe read-only commands and denies catastrophic ones" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const ar = arena.allocator();

    try t.expect(isSafeReadOnlyCommand("gh issue list --state open"));
    try t.expect(isSafeReadOnlyCommand("git status"));
    try t.expect(isSafeReadOnlyCommand("git -C sub diff HEAD"));
    try t.expect(isSafeReadOnlyCommand("git branch -a"));
    try t.expect(isSafeReadOnlyCommand("git branch --show-current"));
    try t.expect(isSafeReadOnlyCommand("git tag -l"));
    try t.expect(isSafeReadOnlyCommand("git remote -v"));
    try t.expect(isSafeReadOnlyCommand("git remote get-url origin"));
    try t.expect(isSafeReadOnlyCommand("rg TODO src"));
    try t.expect(isSafeReadOnlyCommand("cat src/main.zig"));
    try t.expect(!isSafeReadOnlyCommand("git push --force"));
    try t.expect(!isSafeReadOnlyCommand("git branch new-branch"));
    try t.expect(!isSafeReadOnlyCommand("git branch -m old new"));
    try t.expect(!isSafeReadOnlyCommand("git tag v1.0.0"));
    try t.expect(!isSafeReadOnlyCommand("git remote set-head origin main"));
    try t.expect(!isSafeReadOnlyCommand("git remote prune origin"));
    try t.expect(!isSafeReadOnlyCommand("git diff --output=pwn.txt HEAD"));
    try t.expect(!isSafeReadOnlyCommand("git log --output out.txt -n 1"));
    try t.expect(!isSafeReadOnlyCommand("git show --ext-diff HEAD"));
    try t.expect(!isSafeReadOnlyCommand("git -C ../other status"));
    try t.expect(!isSafeReadOnlyCommand("rg --pre sh TODO src"));
    try t.expect(!isSafeReadOnlyCommand("rg --pre=sh TODO src"));
    try t.expect(!isSafeReadOnlyCommand("rg TODO /etc/passwd"));
    try t.expect(!isSafeReadOnlyCommand("cat /etc/passwd"));
    try t.expect(!isSafeReadOnlyCommand("cat ../outside.txt"));
    try t.expect(!isSafeReadOnlyCommand("head ~/.ssh/config"));
    try t.expect(!isSafeReadOnlyCommand("tail -f app.log"));
    try t.expect(!isSafeReadOnlyCommand("cat C:\\Windows\\win.ini"));
    try t.expect(!isSafeReadOnlyCommand("gh issue list && rm -rf build"));
    try t.expect(!isSafeReadOnlyCommand("cat .env"));
    try t.expect(!isSafeReadOnlyCommand("zig build test"));

    const safe = fastPolicy(ar, .{
        .method = "item/commandExecution/requestApproval",
        .summary = "{\"command\":\"gh issue list --state open\"}",
    });
    try t.expect(safe != null);
    try t.expectEqualStrings("accept", safe.?.decision);

    const bad = fastPolicy(ar, .{
        .method = "item/commandExecution/requestApproval",
        .summary = "{\"command\":\"rm -rf /\"}",
    });
    try t.expect(bad != null);
    try t.expectEqualStrings("decline", bad.?.decision);

    // Non-trivial commands defer to Tier-2 LLM judgment (fastPolicy returns null).
    try t.expect(fastPolicy(ar, .{
        .method = "item/commandExecution/requestApproval",
        .summary = "{\"command\":\"zig build test\"}",
    }) == null);

    // Questions always defer to Tier-2 LLM judgment.
    try t.expect(fastPolicy(ar, .{
        .method = "item/tool/requestUserInput",
        .summary = "{\"questions\":[{\"id\":\"q1\",\"question\":\"Continue?\"}]}",
    }) == null);
}

test "bot approval parseVerdict handles code-fenced approvals, answers, and safe fallback" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const ar = arena.allocator();

    const ok = parseVerdict(ar, "```json\n{\"decision\":\"accept\",\"reason\":\"within scope\"}\n```", false);
    try t.expectEqualStrings("accept", ok.decision);
    try t.expectEqualStrings("within scope", ok.reason);

    const sess = parseVerdict(ar, "{\"decision\":\"acceptForSession\",\"reason\":\"tests\"}", false);
    try t.expectEqualStrings("acceptForSession", sess.decision);

    const ans = parseVerdict(ar, "{\"decision\":\"answer\",\"answers\":{\"q1\":[\"Proceed\"]},\"reason\":\"clear\"}", true);
    try t.expect(std.mem.startsWith(u8, ans.decision, "answer:"));
    try t.expect(std.mem.indexOf(u8, ans.decision, "Proceed") != null);

    const bad = parseVerdict(ar, "not json at all", false);
    try t.expectEqualStrings("decline", bad.decision);
}
