const std = @import("std");
const b = @import("mod.zig");
const tools = @import("tool_classify.zig");
const plans = @import("plan_card.zig");
const diffs = @import("inline_diff.zig");
const agents = @import("subagent_card.zig");
const ask = @import("ask_card.zig");
const a = std.testing.allocator;
const eq = std.testing.expectEqual;
const expect = std.testing.expect;
const strings = std.testing.expectEqualStrings;
const rect = b.rect;
const key = b.id("card-test");
const plan_json =
    \\{"steps":[{"step":"Inspect the timeline","status":"completed"},{"step":"Paint cards","status":"inProgress"},{"title":"Verify output","status":"pending"},{"content":"Retry","status":"failed"},{"text":"Publish","status":"skipped"}]}
;
const patch =
    \\diff --git a/ui/view.zig b/ui/view.zig
    \\--- a/ui/view.zig
    \\+++ b/ui/view.zig
    \\@@ -1,2 +1,2 @@
    \\ context
    \\-old line
    \\+new line
    \\diff --git a/README.md b/README.md
    \\--- a/README.md
    \\+++ b/README.md
    \\@@ -0,0 +1 @@
    \\+Document the change.
;
const delegation =
    \\{"executorAgent":"codex","title":"Review parser","model":"gpt-6.2-astra","effort":"xhigh","_stepCount":9,"prompt":"Inspect the changed files","_steps":[{"tool":"Read","target":"ui/view.zig"},{"tool":"Bash","arguments":{"cmd":"zig build test"}}],"output":"All changes verified.\nNo regressions found."}
;
const approval = b.p.Approval{ .ID = "confirm", .Digest = "digest", .Method = "item/tool/requestUserInput", .Summary =
    \\{"questions":[{"id":"design","header":"Design","question":"Choose the layout","allow_custom":false,"options":[{"label":"Cards (Recommended)","description":"Display the structured timeline."},{"label":"Compact"}]},{"header":"Details","question":"Choose details to include","isMultiSelect":true,"allow_custom":true,"options":[{"label":"Files"},{"label":"Tests"},{"label":"Other..."}]}]}
};

test "semantic classifier extracts decoded targets, line ranges, patch counts and localized traces" {
    const Case = struct { kind: []const u8 = "tool", title: []const u8, text: []const u8, cat: tools.ToolCategory, target: []const u8, icon: b.rich.icons.IconId };
    const cases = [_]Case{
        .{ .title = "Read", .text =
        \\{"Arguments":"{\"file_path\":\"C:\\\\project\\\\app.zig\",\"offset\":10,\"limit\":31}"}
        , .cat = .read, .target = "app.zig L10-L40", .icon = .file_text },
        .{ .title = "replace_file_content", .text =
        \\{"TargetFile":"src/a.zig","TargetContent":"before\nold\nafter","ReplacementContent":"before\nnew\nextra\nafter"}
        , .cat = .edit, .target = "src/a.zig", .icon = .pen_line },
        .{ .title = "functions.exec_command", .text =
        \\{"Arguments":{"cmd":"zig build test"}}
        , .cat = .shell, .target = "zig build test", .icon = .square_terminal },
        .{ .title = "Shell · /bin/bash -lc 'rg -n needle src'", .text = "many output lines", .cat = .search, .target = "needle", .icon = .search },
        .{ .title = "view_file", .text = "{\"absolutePath\":\"/tmp/input.txt\"}\n{\"output\":\"contents\"}", .cat = .read, .target = "input.txt", .icon = .file_text },
        .{ .title = "grep_search", .text = "{\"Query\":\"needle\"}", .cat = .search, .target = "needle", .icon = .search },
        .{ .title = "web_fetch", .text = "{\"url\":\"https://example.com/a\"}", .cat = .web, .target = "https://example.com/a", .icon = .globe },
        .{ .title = "browser_navigate", .text = "{\"url\":\"about:blank\"}", .cat = .browser, .target = "about:blank", .icon = .globe },
        .{ .title = "delegate_task", .text = "{\"role\":\"Review\"}", .cat = .subagent, .target = "Review", .icon = .bot },
        .{ .title = "call_mcp_tool", .text = "{\"serverName\":\"docs\",\"toolName\":\"lookup\",\"Arguments\":{}}", .cat = .mcp, .target = "docs / lookup", .icon = .plug },
        .{ .title = "computer_click", .text = "{\"app_name\":\"Editor\"}", .cat = .computer, .target = "Editor", .icon = .monitor },
        .{ .title = "kephal / ask_user", .text = "{\"questions\":[{\"question\":\"Deploy now?\"}]}", .cat = .other, .target = "Deploy now?", .icon = .circle_help },
        .{ .title = "mcp__kephal__ask_user", .text = "{\"questions\":[{\"header\":\"Scope\",\"question\":\"Which package?\"}]}", .cat = .other, .target = "Which package?", .icon = .circle_help },
        .{ .title = "AskUserQuestion", .text = "{\"questions\":[{\"question\":\"Continue?\"}]}", .cat = .other, .target = "Continue?", .icon = .circle_help },
        .{ .title = "send_message_to_user_async", .text = "{\"message\":\"Running tests in background\"}", .cat = .other, .target = "Running tests in background", .icon = .circle_help },
        .{ .title = "update_steps", .text = plan_json, .cat = .plan, .target = "Inspect the timeline", .icon = .list_checks },
        .{ .kind = "reasoning", .title = "Thinking", .text = "Inspecting the layout\nOther details", .cat = .reasoning, .target = "Inspecting the layout", .icon = .brain },
        .{ .title = "unknown", .text = "{\"Arguments\":{\"unknown\":\"value\"}}", .cat = .other, .target = "value", .icon = .wrench },
        .{ .title = "File /D:/code/Akivili/gui/src/platform/win32.zig", .text = "", .cat = .read, .target = "win32.zig", .icon = .file_text },
        .{ .title = "File /D:/code/Akivili/browser-engine/build.zig", .text = "", .cat = .read, .target = "build.zig", .icon = .file_text },
        .{ .title = "read · File /D:/code/Akivili/gui/src/main.zig", .text = "", .cat = .read, .target = "main.zig", .icon = .file_text },
        .{ .title = "read · File /D:/code/Akivili/daemon/src/browser/browser.zig", .text = "", .cat = .read, .target = "browser.zig", .icon = .file_text },
        .{ .title = "Shell · Stop-Process kephal-browser-engine", .text = "", .cat = .shell, .target = "Stop-Process kephal-browser-engine", .icon = .square_terminal },
        .{ .title = "browser / navigate", .text = "{\"url\":\"https://example.com\"}", .cat = .browser, .target = "https://example.com", .icon = .globe },
        .{ .title = "execute · git log -n 15 --oneline", .text = "", .cat = .shell, .target = "git log -n 15 --oneline", .icon = .square_terminal },
        .{ .title = "git log -n 15 --oneline", .text = "", .cat = .shell, .target = "git log -n 15 --oneline", .icon = .square_terminal },
    };
    for (cases) |case| {
        var info = tools.classify(.{ .Kind = case.kind, .Title = case.title, .Text = case.text });
        defer info.deinit();
        try eq(case.cat, info.category);
        try eq(case.icon, info.icon);
        try strings(case.target, info.target);
        try eq(case.cat == .plan, info.is_plan_update);
        if (case.cat == .edit) {
            try eq(2, info.diff_add);
            try eq(1, info.diff_del);
        }
    }
    {
        var edit_hint = tools.classify(.{ .Kind = "tool", .Title = "edit · File /D:/code/Akivili/gui/src/main.zig", .Text = "" });
        defer edit_hint.deinit();
        try eq(tools.ToolCategory.edit, edit_hint.category);
        try strings("main.zig", edit_hint.target);
    }
    const segment = [_]b.p.Entry{ .{ .Title = "Read" }, .{ .Title = "Read" }, .{ .Title = "Read" }, .{ .Title = "Edit" }, .{ .Title = "Edit" }, .{ .Title = "Bash" }, .{ .Title = "Bash" }, .{ .Kind = "reasoning", .Text = "First note" }, .{ .Kind = "reasoning", .Text = "Second note" } };
    const en = try tools.summarizeSegment(a, &segment, .en);
    defer a.free(en);
    try strings("Read 3 files · 2 edits · 2 commands · 2 thoughts", en);
    const zh = try tools.summarizeSegment(a, &segment, .zh_CN);
    defer a.free(zh);
    try strings("读取 3 个文件 · 编辑 2 处 · 运行 2 条命令 · 思考 2 次", zh);
}

test "unclassified tool rows keep the runtime tool name and a short argument summary" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Unknown tool with JSON arguments: the name replaces the generic verb, the first string argument is the target.
    const named = try tools.classifyIn(alloc, .{ .Kind = "tool", .Title = "frobnicate_widget", .Text = "{\"count\":2,\"widget\":\"alpha\"}" });
    try eq(tools.ToolCategory.other, named.category);
    try eq(b.rich.icons.IconId.wrench, named.icon);
    try strings("frobnicate_widget", named.verb_en);
    try strings("frobnicate_widget", named.verb_zh);
    try strings("alpha", named.target);
    try strings("frobnicate_widget", try named.stepVerb(alloc, .zh_CN, false));
    try strings("frobnicate_widget", try named.stepVerb(alloc, .en, true));
    // Unknown tool with no arguments: the name stays, the target is empty.
    const bare = try tools.classifyIn(alloc, .{ .Kind = "tool", .Title = "ToolSearch" });
    try strings("ToolSearch", bare.verb_en);
    try strings("ToolSearch", bare.verb_zh);
    try strings("", bare.target);
    // A namespaced name keeps the last segment, as the classifier already does for known tools.
    try strings("frobnicate", (try tools.classifyIn(alloc, .{ .Kind = "tool", .Title = "functions.frobnicate", .Text = "{}" })).verb_en);
    // ACP runtimes send a human title. Show it whole and do not repeat an argument that the title already holds.
    const human = try tools.classifyIn(alloc, .{ .Kind = "tool", .Title = "Read file main.zig", .Text = "{\"path\":\"main.zig\"}" });
    try strings("Read file main.zig", human.verb_en);
    try strings("", human.target);
    // The daemon stores the title "tool" when the runtime sent no name. That is "no name": the generic word stays.
    const nameless = try tools.classifyIn(alloc, .{ .Kind = "tool", .Title = "tool" });
    try strings("Tool", nameless.verb_en);
    try strings("工具", nameless.verb_zh);
    try strings("", nameless.target);
    const empty = try tools.classifyIn(alloc, .{ .Kind = "tool", .Title = "", .Text = "{\"widget\":\"alpha\"}" });
    try strings("Tool", empty.verb_en);
    try strings("alpha", empty.target);
}

test "tool summaries handle archived ACP commands and structured inputs across runtimes" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const Case = struct { []const u8, []const u8, tools.ToolCategory, []const u8, []const u8 };
    for ([_]Case{
        .{ "Run update_steps", "", .other, "更新计划", "" },
        .{ "Run manage_task", "", .other, "管理任务", "" },
        .{ "Write-Host 'mcp / server'", "", .shell, "执行命令", "Write-Host 'mcp / server'" },
        .{ "rg -n 'abc' src", "", .search, "搜索", "abc" },
        .{ "Get-Content -Raw a.zig | Set-Content b.zig", "", .edit, "编辑", "b.zig" },
        .{ "Bash {\"command\":\"cat /tmp/App.vue\"}", "", .read, "读取", "App.vue" },
        .{ "shell", "{\"cmd\":\"/bin/zsh -lc 'git status'\"}", .shell, "执行命令", "git status" },
        .{ "Web search", "zig build windows", .web, "联网搜索", "zig build windows" },
        .{ "NotebookEdit", "{\"notebook_path\":\"/src/main.ipynb\",\"new_source\":\"print(1)\"}", .edit, "编辑", "main.ipynb" },
        .{ "list", "{\"path\":\"src\"}", .search, "搜索", "src" },
    }) |case| {
        const item = try tools.classifyIn(alloc, .{ .Kind = "tool", .Title = case[0], .Text = case[1] });
        try eq(case[2], item.category);
        try strings(case[3], item.verb_zh);
        try strings(case[4], item.target);
        try expect(!item.is_plan_update);
    }
}

test "Claude tool rows read their target from the stored input and keep the output" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    // The exact entry text the daemon stores for a Claude tool: "<input JSON>\n<tool_result text>".
    const read = try tools.classifyIn(alloc, .{ .Kind = "tool", .Title = "Read", .Text = "{\"file_path\": \"/repo/src/main.zig\"}\n     1\tconst std = @import(\"std\");" });
    try eq(tools.ToolCategory.read, read.category);
    try strings("main.zig", read.target);
    const bash = try tools.classifyIn(alloc, .{ .Kind = "tool", .Title = "Bash", .Text = "{\"command\": \"zig build test\", \"description\": \"Run tests\"}\nExit code 1\nerror: test failed" });
    try eq(tools.ToolCategory.shell, bash.category);
    try strings("zig build test", bash.target);
    try strings("Exit code 1\nerror: test failed", try tools.outputPreview(alloc, .{ .Kind = "tool", .Title = "Bash", .Text = "{\"command\": \"zig build test\", \"description\": \"Run tests\"}\nExit code 1\nerror: test failed" }));
    const edit = try tools.classifyIn(alloc, .{ .Kind = "tool", .Title = "Edit", .Text = "{\"file_path\":\"/repo/src/view.zig\",\"old_string\":\"old\",\"new_string\":\"new\"}\nThe file /repo/src/view.zig has been updated." });
    try eq(tools.ToolCategory.edit, edit.category);
    try strings("view.zig", edit.target);
    // A partial input while the tool still streams keeps the path once the path is complete.
    try strings("main.zig", (try tools.classifyIn(alloc, .{ .Kind = "tool", .Title = "Read", .Text = "{\"file_path\": \"/repo/src/main.zig\", \"offs" })).target);
    // A tool with no input stores "{}", so its output is not read as arguments.
    try strings("- /repo/", try tools.outputPreview(alloc, .{ .Kind = "tool", .Title = "LS", .Text = "{}\n- /repo/" }));
}

test "Codex edits take precedence over ACP file reads and preserve patch counts across files" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const multi_patch =
        \\--- a/D:\repo\gui\chat.zig
        \\+++ b/D:\repo\gui\chat.zig
        \\@@ -1 +1,2 @@
        \\-old
        \\+new
        \\+extra
        \\
        \\--- a/gui/sidebar.zig
        \\+++ b/gui/sidebar.zig
        \\@@ -1 +0,0 @@
        \\-deleted
    ;
    for ([_][]const u8{ "File changes", "File Change", "fileChange", "file_changes" }) |title| {
        const edit = try tools.classifyIn(alloc, .{ .Kind = "tool", .Title = title, .Text = multi_patch });
        try eq(tools.ToolCategory.edit, edit.category);
        try eq(2, edit.diff_add);
        try eq(2, edit.diff_del);
        try strings("chat.zig", edit.target);
        try strings("fileChange", edit.tool_name);
        try strings("正在编辑", try edit.stepVerb(alloc, .zh_CN, true));
        try strings("已编辑", try edit.stepVerb(alloc, .zh_CN, false));
    }
    const entries = [_]b.p.Entry{
        .{ .Kind = "tool", .Title = "File /D:/repo/gui/chat.zig" },
        .{ .Kind = "tool", .Title = "File changes", .OutputHead = multi_patch },
        .{ .Kind = "tool", .Title = "Shell · git diff", .Text = multi_patch },
    };
    try strings("读取 1 个文件 · 编辑 1 处 · 运行 1 条命令", try tools.summarizeSegment(alloc, &entries, .zh_CN));
    try strings("chat.zig", (try tools.classifyIn(alloc, entries[1])).target);
    const empty = try tools.classifyIn(alloc, .{ .Kind = "tool", .Title = "File changes" });
    try eq(tools.ToolCategory.edit, empty.category);
    try strings("", empty.target);
    const structured = try tools.classifyIn(alloc, .{ .Kind = "tool", .Title = "tool", .Text =
        \\{"type":"fileChange","changes":[{"path":"src/foo.zig","diff":"@@ -0,0 +1 @@\n+hi"},{"path":"src/bar.zig","deletions":5}]}
    });
    try strings("src/foo.zig", structured.target);
    try eq(1, structured.diff_add);
    try eq(5, structured.diff_del);
}

test "PowerShell previews decode Codex quoting and skip setup without interpreting stdout as input" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const prefix = "Shell · \"C:\\\\WINDOWS\\\\System32\\\\WindowsPowerShell\\\\v1.0\\\\powershell.exe\" -Command ";
    const script =
        \\'[Console]::OutputEncoding=[System.Text.Encoding]::UTF8
        \\$ErrorActionPreference='"'Stop'
        \\"'$tc = "$env:USERPROFILE'"\\tools\"
        \\"'$env:PATH = "$tc'"\\bin;"'$env:PATH"
        \\$flags = @('"'-Dtarget=x86_64-windows-gnu')
        \\Push-Location gui
        \\try { & "'$env:ZIG build test-workbench @flags; if($LASTEXITCODE){throw '"'test failed'} } finally { Pop-Location }"
    ;
    const build = try tools.classifyIn(alloc, .{ .Kind = "tool", .Title = prefix ++ script, .Text =
        \\{"command":"cat unrelated.txt","steps":[{"step":"unrelated"}]}
    });
    try eq(tools.ToolCategory.shell, build.category);
    try strings("PowerShell", build.tool_name);
    try strings("$env:ZIG build test-workbench @flags", build.target);
    const Case = struct { []const u8, tools.ToolCategory, []const u8, []const u8 };
    for ([_]Case{
        .{ "\"[Console]::OutputEncoding=[Text.Encoding]::UTF8; Get-Content -Encoding UTF8 'src/a b.zig'\"", .read, "Get-Content", "src/a b.zig" },
        .{ "'[Console]::OutputEncoding=[Text.Encoding]::UTF8\r\n$lines=Get-Content -Raw src/chat.zig; $lines[2]'", .read, "Get-Content", "src/chat.zig" },
        .{ "'$ErrorActionPreference=\"Stop\"; rg -n \"two words\" gui'", .search, "rg", "two words" },
        .{ "'Set-Content -Encoding UTF8 -LiteralPath \"src/a b.zig\" -Value example'", .edit, "Set-Content", "src/a b.zig" },
        .{ "'git status -sb'", .shell, "PowerShell", "git status -sb" },
        .{ "'[IO.File]::ReadAllText(\"chat.zig\")'", .shell, "PowerShell", "[IO.File]::ReadAllText(\"chat.zig\")" },
        .{ "'Get-Date -Format HH:mm:ss;Get-Content src/a.zig|Select-Object -First 1'", .read, "Get-Content", "src/a.zig" },
        .{ "'Get-Content a.txt | Set-Content -Path b.txt'", .edit, "Set-Content", "b.txt" },
        .{ "'[Console]::OutputEncoding=[Text.Encoding]::UTF8\n[void](New-Item -Path scratch -ItemType Directory)'", .edit, "New-Item", "scratch" },
        .{ "\"@'\nSet-Content ignore.txt\n'@ | python -\"", .shell, "PowerShell", "python -" },
    }) |case| {
        const item = try tools.classifyIn(alloc, .{ .Kind = "tool", .Title = try std.mem.concat(alloc, u8, &.{ prefix, case[0] }) });
        try eq(case[1], item.category);
        try strings(case[2], item.tool_name);
        try strings(case[3], item.target);
    }
}

test "Pi and Codex tool rows read their target from the stored entry text" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Pi stores "<compact args JSON>\n<result text>" under the lower-case tool name. A relative path is shown whole.
    try strings("src/main.zig", (try tools.classifyIn(alloc, .{ .Kind = "tool", .Title = "read", .Text = "{\"path\":\"src/main.zig\"}\nconst std = @import(\"std\");" })).target);
    try strings("zig build test", (try tools.classifyIn(alloc, .{ .Kind = "tool", .Title = "bash", .Text = "{\"command\":\"zig build test\"}\nAll 3 tests passed." })).target);
    try strings("src/view.zig", (try tools.classifyIn(alloc, .{ .Kind = "tool", .Title = "edit", .Text = "{\"path\":\"src/view.zig\",\"oldText\":\"a\",\"newText\":\"b\"}\nSuccessfully replaced text in src/view.zig." })).target);
    // Codex puts the command in the title and stores only the aggregated output.
    try strings("zig build test", (try tools.classifyIn(alloc, .{ .Kind = "tool", .Title = "Shell · zig build test", .Text = "All 3 tests passed." })).target);
}

test "POSIX shell previews skip Codex umask/set/export/cd/date preambles and preserve standalone commands" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();

    // Real Codex zsh wrapper: umask + set -o pipefail + multiple exports + heredoc python command.
    const uv_cmd =
        \\Shell · /bin/zsh -lc "umask 077; set -o pipefail; export XLS=/tmp/a.xlsx; export D=\"/tmp/out dir\"; export W=\"/tmp/w\"; uv run --project scripts --no-sync python -B - <<'IPCHECK'
        \\print('ok')
        \\IPCHECK"
    ;
    const uv = try tools.classifyIn(alloc, .{ .Kind = "tool", .Title = uv_cmd });
    try eq(tools.ToolCategory.shell, uv.category);
    try strings("zsh", uv.tool_name);
    try strings("uv run --project scripts --no-sync python -B - <<'IPCHECK'", uv.target);

    // Codex preamble ending in date + sed read command classifies as a file read.
    const sed_cmd =
        \\Shell · /bin/zsh -lc "umask 077; set -o pipefail; export W=\"/tmp/w\"; date; sed -n '5,13p' src/app/repo.go"
    ;
    const read = try tools.classifyIn(alloc, .{ .Kind = "tool", .Title = sed_cmd });
    try eq(tools.ToolCategory.read, read.category);
    try strings("src/app/repo.go", read.target);

    // Chained with `&&` instead of `;`.
    const chained = try tools.classifyIn(alloc, .{
        .Kind = "tool",
        .Title = "Shell · /bin/bash -lc 'umask 077 && set -euo pipefail && cd /repo && rg -n \"needle\" src'",
    });
    try eq(tools.ToolCategory.search, chained.category);
    try strings("needle", chained.target);

    // Plain POSIX assignment line skipped, while inline `FOO=1 cmd` is preserved.
    const assign_skip = try tools.classifyIn(alloc, .{
        .Kind = "tool",
        .Title = "Shell · /bin/sh -c 'XLS=/tmp/a.xlsx\npython3 check.py'",
    });
    try strings("python3 check.py", assign_skip.target);

    const inline_env = try tools.classifyIn(alloc, .{
        .Kind = "tool",
        .Title = "Shell · /bin/sh -c 'umask 077; FOO=1 pytest -q'",
    });
    try strings("FOO=1 pytest -q", inline_env.target);

    // A standalone `umask 077` with no following command is kept verbatim.
    const solo = try tools.classifyIn(alloc, .{
        .Kind = "tool",
        .Title = "Shell · /bin/zsh -lc 'umask 077'",
    });
    try strings("umask 077", solo.target);
}

test "plan wire and markdown formats retain order, terminal states, nested wrappers and invalid input" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const plan = (try plans.parsePlan(alloc, .{ .Text = plan_json })).?;
    try eq(5, plan.steps.len);
    try eq(1, plan.completed);
    try eq(1, plan.skipped);
    try eq(1, plan.active.?);
    try strings("Paint cards", plan.current().?.text);
    try eq(plans.StepStatus.failed, plan.steps[3].status);
    const nested = (try plans.parsePlan(alloc, .{ .Text =
        \\{"Arguments":{"plan":[{"text":"Compile","status":"in_progress"}]}}
    })).?;
    try eq(plans.StepStatus.in_progress, nested.steps[0].status);
    const wrapped = b.p.Entry{ .Text = "{\"result\":{\"steps\":[{\"step\":\"Publish\",\"status\":\"completed\"}]}}" };
    try expect((try tools.classifyIn(alloc, wrapped)).is_plan_update);
    const completed = (try plans.parsePlan(alloc, wrapped)).?;
    try expect(completed.allDone());
    try strings("Publish", completed.steps[0].text);
    const archived = try tools.classifyIn(alloc, .{ .Title = "Read {\"Arguments\":{\"path\":\"src/main.zig\"}}" });
    try eq(tools.ToolCategory.read, archived.category);
    try strings("src/main.zig", archived.target);
    const markdown = (try plans.parsePlan(alloc, .{ .Text = "# Checklist\r\n- [x] Finished\r\n- [ ] Pending\r\n1. Verify\r\n" })).?;
    try eq(3, markdown.steps.len);
    try eq(1, markdown.completed);
    try strings("Pending", markdown.current().?.text);
    for ([_][]const u8{ "", "plain text", "{\"steps\":[]}", "{\"steps\":[{}]}", "{\"steps\":[" }) |bad| try expect((try plans.parsePlan(alloc, .{ .Text = bad })) == null);
    for ([_][]const u8{ "update_plan", "todo_write", "write_todos", "update_steps" }) |name| try expect((try tools.classifyIn(alloc, .{ .Title = name })).is_plan_update);
    try expect((try tools.classifyIn(alloc, .{ .Text = plan_json })).is_plan_update);
}

test "child activities preserve every tool and distinguish a spawn from its eventual outcome" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const data = try agents.parseSubagent(alloc, .{ .Kind = "tool", .Title = "delegate_task", .Status = "completed", .Text =
        \\{"request":"Review","Subagents":[{"ThreadID":"child","Agent":"pi","State":"running","Model":"test","Steps":[
        \\{"tool":"Read","target":"first.zig"},{"tool":"Edit","target":"src/view.zig"},
        \\{"tool":"Bash","arguments":{"cmd":"zig build test"},"exitCode":1,"output":"failure"},
        \\{"tool":"Read"},{"tool":"Read"},{"tool":"Read"},{"tool":"Read"},{"type":"reasoning","text":"Think"}]}]}
    }, true);
    try eq(agents.Status.running, data.status);
    try strings("child", data.thread_id);
    try strings("pi", data.runtime);
    try eq(@as(usize, 8), data.steps.len);
    try strings("first.zig", data.steps[0].tool.target);
    try eq(tools.ToolCategory.edit, data.steps[1].tool.category);
    try eq(@as(i64, 1), data.steps[2].entry.ExitCode.?);
    try strings("failure", data.steps[2].entry.OutputHead);
    try strings("reasoning", data.steps[7].entry.Kind);
}

test "Codex wait results belong to their receiver in the same run and controls do not inflate the drawer" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    var reports = agents.Reports{};
    defer reports.sources.deinit(a);
    const spawn = b.p.Entry{ .Kind = "tool", .RunID = "one", .Title = "collab:spawnAgent", .Status = "completed", .EndedAt = "2026-11-01T16:00:00Z", .Text =
        \\{"prompt":"Check","receiverThreadIds":["a"],"agentsStates":{"a":{"status":"running"}}}
    };
    const rows = [_]b.p.Entry{
        spawn,
        .{ .Kind = "tool", .RunID = "one", .Title = "collab:wait", .Text =
        \\{"agentsStates":{"b":{"status":"errored","message":"failed"},"a":{"status":"completed","message":"**OK**"}}}
        },
        .{ .Kind = "tool", .RunID = "two", .Title = "collab:wait", .Text =
        \\{"agentsStates":{"a":{"status":"completed","message":"unrelated"}}}
        },
    };
    var child = try agents.parseSubagent(alloc, spawn, true);
    try eq(agents.Status.running, child.status);
    try strings("Check", child.prompt);
    try strings("", child.ended_at);
    try eq(@as(usize, 1), spawn.agentCount());
    try eq(@as(usize, 0), rows[1].agentCount());
    try reports.update(a, alloc, &rows, 0);
    try reports.resolve(alloc, &rows, spawn.RunID, true, &child);
    try eq(agents.Status.completed, child.status);
    try strings("**OK**", child.summary);
    try reports.update(a, alloc, rows[0..2], 1);
    child.thread_id = "b";
    try reports.resolve(alloc, &rows, spawn.RunID, true, &child);
    try eq(agents.Status.failed, child.status);
    try strings("failed", child.summary);
    try eq(@as(usize, 2), reports.sources.count());
}

test "MCP child status messages update their original delegation" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    var reports = agents.Reports{};
    defer reports.sources.deinit(a);
    const rows = [_]b.p.Entry{
        .{ .Kind = "tool", .Title = "kephal:subagent_start", .Text =
        \\{"agent":"claude","prompt":"Review"}
        \\{"content":[{"type":"text","text":"{\"Subagents\":[{\"ThreadID\":\"x\",\"RunID\":\"r\",\"State\":\"running\"}]}"}]}
        },
        .{ .Kind = "tool", .Title = "mcp__kephal__subagent_status", .Text =
        \\{"Subagents":[{"ThreadID":"x","State":"completed","Output":"Review **done**."}]}
        },
    };
    try eq(@as(usize, 0), rows[1].agentCount());
    var data = try agents.parseSubagent(alloc, rows[0], true);
    try strings("x", data.thread_id);
    try strings("r", data.run_id);
    try reports.update(a, alloc, &rows, 0);
    try reports.resolve(alloc, &rows, "", false, &data);
    try eq(agents.Status.completed, data.status);
    try strings("Review **done**.", data.summary);
}

test "turn file statistics, per-file patch boundaries, paths and subagent wire variants" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const files = try diffs.parseTurnChanges(alloc, .{ .Text = patch });
    try eq(2, files.len);
    try strings("ui/view.zig", files[0].path);
    try eq(1, files[0].removed);
    try eq(1, files[0].added);
    try expect(!b.contains(files[0].diff, "Document"));
    try eq(1, files[1].added);
    const summary = try diffs.parseTurnChanges(alloc, .{ .Text =
        \\{"files":[{"path":"src/main.zig","added":4,"removed":2,"status":"M"},{"path":"a.md","diff":"@@ -0,0 +1 @@\n+new"}]}
    });
    try strings("M", summary[0].status);
    try eq(4, summary[0].added);
    try eq(1, summary[1].added);
    const list = try diffs.parseTurnChanges(alloc, .{ .Text = "M\tone.c\nA\ttwo.c" });
    try strings("two.c", list[1].path);
    const codex = try diffs.parseTurnChanges(alloc, .{ .Text = "one.c\n@@ -1 +1 @@\n-old\n+new\n\ntwo.c\n@@ -0,0 +1 @@\n+new" });
    try eq(2, codex.len);
    try eq(1, codex[0].removed);
    const agent = try agents.parseSubagent(alloc, .{ .Title = "kephal:subagent", .Text = delegation, .Status = "inProgress" }, true);
    try strings("codex", agent.runtime);
    try strings("gpt-6.2-astra", agent.model);
    try strings("xhigh", agent.effort);
    try eq(9, agent.step_count);
    try eq(agents.Status.running, agent.status);
    try eq(tools.ToolCategory.read, agent.steps[0].tool.category);
    try strings("zig build test", agent.steps[1].tool.target);
    const nested = try agents.parseSubagent(alloc, .{ .Title = "invoke_subagent", .Text = "{\"Arguments\":{\"Role\":\"Review\",\"target\":{\"provider\":\"agy\",\"model\":\"flash\",\"options\":{\"effort\":\"low\"}}}}\n{\"result\":\"Done\"}", .Status = "completed" }, true);
    try strings("agy", nested.runtime);
    try strings("low", nested.effort);
    try strings("Done", nested.summary);
    try eq(agents.Status.completed, nested.status);
    try eq(agents.Status.failed, (try agents.parseSubagent(alloc, .{ .Status = "failed" }, true)).status);
    try strings("方案", ask.optionLabel("方案（推荐）").text);
    try expect(ask.optionLabel("Cards (Recommended)").recommended);
    try expect(!ask.optionLabel("Normal").recommended);
}

test "tool preview repairs historical PowerShell errors in plain and retained output" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const fields = "\n    + CategoryInfo          : ParserError: (:) [], ParentContainsErrorRecordException\n    + FullyQualifiedErrorId : TerminatorExpectedAtEndOfString";
    const raw = "�ַ���ȱ����ֹ��: \"��" ++ fields;
    const fixed = "字符串缺少终止符: \"。" ++ fields;
    const alloc = arena.allocator();
    try strings(fixed, try tools.outputPreview(alloc, .{ .Title = "Shell · powershell.exe", .Text = raw }));
    try strings(fixed, try tools.outputPreview(alloc, .{ .Title = "run_command", .OutputTail = raw }));
    try strings("正常中文 🧪", try tools.outputPreview(alloc, .{ .Text = "正常中文 🧪" }));
}

test "compound shell reads count distinct paths, partial tool inputs keep a useful target, retained output is decoded" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const reads = [_]b.p.Entry{
        .{ .Title = "Shell · /bin/bash -lc 'cat src/{frame,parser}.zig'" },
        .{ .Title = "view_file", .Text = "{\"path\":\"src/parser.zig\",\"offset\":2}" },
        .{ .Title = "Shell · [Console]::OutputEncoding = [Text.Encoding]::UTF8; Get-Content -Encoding UTF8 'src/frame.zig'" },
    };
    try strings("Read 2 files", try tools.summarizeSegment(alloc, &reads, .en));
    try strings("src/frame.zig, src/parser.zig", (try tools.classifyIn(alloc, reads[0])).target);
    try strings("src/frame.zig", (try tools.classifyIn(alloc, reads[2])).target);
    try strings("view.zig", (try tools.classifyIn(alloc, .{ .Title = "Edit", .Text = "{\"file_path\":\"D:\\\\src\\\\view.zig\",\"new_string\":\"..." })).target);
    const edit = try tools.classifyIn(alloc, .{ .Title = "apply_patch", .Text = "{\"path\":\"doc.md\"}", .OutputTail = "{\"output\":\"@@ -1 +1 @@\\n-old\\n+new\"}" });
    try eq(1, edit.diff_del);
    try eq(1, edit.diff_add);
    try strings("first\nsecond", try tools.outputText(alloc,
        \\{"content":[{"type":"text","text":"first"},{"type":"text","text":"second"}]}
    ));
    try strings("done", try tools.outputPreview(alloc, .{ .Text = "{\"cmd\":\"zig build\"}\n{\"content\":[{\"text\":\"done\"}]}" }));
    try strings("ok\nwarn", try tools.outputPreview(alloc, .{ .Text = "{\"cmd\":\"zig build\"}\n{\"stdout\":\"ok\",\"stderr\":\"warn\"}" }));
    try strings("{\"files\":[\"a.zig\"]}", try tools.outputPreview(alloc, .{ .Text = "{\"path\":\".\"}\n{\"files\":[\"a.zig\"]}" }));
    try strings("", try tools.outputPreview(alloc, .{ .Title = "Bash", .Text = "{\"cmd\":\"zig build\"}" }));
}

test "turn previews recover same-run hunks in order and keep authoritative daemon totals" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const summary = b.p.Entry{ .Kind = "changes", .RunID = "one", .Seq = 9, .Text =
        \\{"files":[{"path":"src/a.zig","added":7,"removed":3},{"path":"notes.md","added":1,"diff":"@@ -0,0 +1 @@\n+original"}]}
    };
    const history = [_]b.p.Entry{
        .{ .RunID = "one", .Seq = 1, .Kind = "tool", .Title = "Edit", .Text =
        \\{"file_path":"D:\\project\\src\\a.zig","old_string":"same\nbefore\nend","new_string":"same\nafter\nend"}
        },
        .{ .RunID = "other", .Kind = "tool", .Title = "Edit", .Text = "{\"path\":\"src/a.zig\",\"content\":\"wrong turn\"}" },
        .{ .RunID = "one", .Kind = "tool", .Title = "Edit", .Status = "failed", .Text = "{\"path\":\"src/a.zig\",\"content\":\"failed attempt\"}" },
        .{ .RunID = "one", .Seq = 8, .Kind = "tool", .Title = "apply_patch", .Text = "*** Begin Patch\n*** Update File: src/a.zig\n@@\n-later\n+final\n*** End Patch" },
        .{ .RunID = "one", .Seq = 10, .Kind = "tool", .Title = "Edit", .Text = "{\"path\":\"src/a.zig\",\"content\":\"future\"}" },
    };
    const files = try diffs.parseTurnChangesWithHistory(alloc, summary, &history, "D:/project");
    try eq(2, files.len);
    try eq(7, files[0].added);
    try eq(3, files[0].removed);
    try strings("@@ -1,3 +1,3 @@\n same\n-before\n+after\n end\n@@\n-later\n+final", files[0].diff);
    try strings("@@ -0,0 +1 @@\n+original", files[1].diff);
    const write = try diffs.parseTurnChanges(alloc, .{ .Text = "{\"targetFile\":\"a.zig\",\"CodeContent\":\"a\\n\\n\"}" });
    try eq(2, write[0].added);
}

const Mode = enum { plan, dock, diff, files, agent, approval };
const Harness = struct {
    t: *b.ui.tester.Tester,
    state: b.WorkbenchState,
    store: b.Store,
    mode: Mode,
    diff_text: []const u8 = "@@ -1 +1 @@\n-old\n+new",
    ask_state: ask.AskState,
    expanded: bool = false,
    open_files: std.AutoHashMapUnmanaged(u64, void) = .empty,
    height: f32 = 0,
    plan_text: []const u8 = plan_json,
    plan_run_cancelled: bool = false,
    run: ?b.p.Run = null,
    e: b.p.Entry = .{ .Title = "kephal:subagent", .Text = delegation, .Status = "running" },
    approval_item: b.p.Approval = approval,
    actions: []const b.WorkbenchAction = &.{},
    fn init(mode: Mode) !Harness {
        const t = try b.ui.tester.Tester.init(a, 640, 520, true);
        errdefer t.deinit();
        var state = try b.WorkbenchState.init(a);
        errdefer state.deinit();
        t.ctx.scheduler.reduce_motion = true;
        return .{ .t = t, .state = state, .store = try b.Store.init(a, "gui:1:1"), .mode = mode, .ask_state = .init(a) };
    }
    fn deinit(h: *Harness) void {
        h.ask_state.deinit();
        h.open_files.deinit(a);
        h.store.deinit();
        h.state.deinit();
        h.t.deinit();
    }
    fn draw(c: *b.C, _: b.R) !void {
        const h: *Harness = @ptrCast(@alignCast(c.user_data.?));
        var f = b.Frame{ .c = c, .s = &h.state, .store = &h.store, .snap = .{}, .run = h.run };
        const r = rect(16, 18, 600, 350);
        h.height = switch (h.mode) {
            .plan => blk: {
                var parsed = (try plans.parsePlan(c.temp(), .{ .Text = h.plan_text })).?;
                parsed.run_cancelled = h.plan_run_cancelled;
                break :blk try plans.paintCard(&f, key, r, parsed, &h.expanded);
            },
            .dock => blk: {
                var parsed = (try plans.parsePlan(c.temp(), .{ .Text = h.plan_text })).?;
                parsed.run_cancelled = h.plan_run_cancelled;
                break :blk try plans.paintTopPulldown(&f, r, parsed, &h.expanded);
            },
            .diff => try diffs.paintInlineDiff(&f, key, r, h.diff_text, 3),
            .files => try diffs.paintTurnChangesCard(&f, key, r, try diffs.parseTurnChanges(c.temp(), .{ .Text = patch }), &h.expanded, &h.open_files),
            .agent => blk: {
                const source = b.chat.AgentSource{ .row = .{ .entry = h.e, .active = true } };
                break :blk try b.chat.agentCard(&f, key, r, source, try source.identity(&f), &h.expanded);
            },
            .approval => try ask.paintApproval(&f, &h.ask_state, r, h.approval_item),
        };
        h.actions = f.actions.items;
    }
    fn start(h: *Harness) !void {
        h.t.setView(draw, h);
        try h.t.frame();
    }
    fn click(h: *Harness, id: u64) !void {
        for (h.t.ctx.layout.regions.items) |reg| if (reg.id == id) {
            const r = reg.rect.intersect(reg.clip);
            const x = r.x + r.w / 2;
            const y = r.y + r.h / 2;
            // The header of the changes card also contains a View all control.
            try eq(id, h.t.hitIdAt(x, y) orelse return error.NoHit);
            try h.t.click(x, y);
            try h.t.frame();
            return;
        };
        return error.MissingControl;
    }
    fn area(h: *Harness, x: usize, y: usize, w: usize, height: usize) !u64 {
        const pixels = try h.t.readbackBGRA(a);
        defer a.free(pixels);
        var hash = std.hash.Wyhash.init(0);
        var different: usize = 0;
        const first = pixels[4 * (y * h.t.width + x) ..][0..3];
        for (y..y + height) |yy| {
            const row = pixels[4 * (yy * h.t.width + x) ..][0 .. 4 * w];
            hash.update(row);
            for (0..w) |xx| if (!std.mem.eql(u8, first, row[xx * 4 ..][0..3])) {
                different += 1;
            };
        }
        try expect(different > 8);
        return hash.final();
    }
};

test "pending plan steps and waiting subagents park even when their parent run is active" {
    var h = try Harness.init(.dock);
    defer h.deinit();
    h.t.ctx.scheduler.reduce_motion = false;
    h.store.connected = true;
    h.run = .{ .ID = "run", .State = "running" };
    h.plan_text = "- [ ] Deploy";
    try h.start();
    try expect(!h.t.frameRequested() and h.t.ctx.next_wake_at == 0);
    h.plan_text = "- [~] Deploy";
    try h.t.advance(4);
    try expect(h.t.frameRequested() and h.t.ctx.next_wake_at == 0);
    h.mode = .agent;
    try h.t.advance(4);
    try expect(h.t.frameRequested() and h.t.ctx.next_wake_at == 0);
    for ([_][]const u8{ "queued", "ready", "human_wait", "needs_reconcile" }) |status| {
        h.e.Status = status;
        try h.t.advance(4);
        try expect(!h.t.frameRequested() and h.t.ctx.next_wake_at == 0);
    }
}

test "RTX 5070 plan, top pull-down shade, colored diff gutters and expandable file previews" {
    var h = try Harness.init(.plan);
    defer h.deinit();
    try h.start();
    const adapter = std.mem.sliceTo(&h.t.lastStats().adapter_name, 0);
    std.debug.print("\nStructured cards Vulkan adapter: {s}\n", .{adapter});
    try expect(adapter.len > 0);
    const closed = h.height;
    try eq(@as(f32, 38), closed);
    _ = try h.area(24, 21, 250, 28);
    try h.click(key);
    try h.t.frame();
    try expect(h.expanded and h.height >= closed + 26 * 5);
    _ = try h.area(24, 62, 250, 110);
    try h.click(key);
    try h.t.frame();
    try eq(closed, h.height);
    h.mode = .dock;
    try h.t.frame();
    try eq(24, h.height);
    _ = try h.area(280, 18, 75, 24);
    const dock_key = b.keyId(b.id("plan.shade"), "");
    try h.click(dock_key);
    try h.t.frame();
    try expect(h.expanded and h.height > 160);
    _ = try h.area(65, 60, 250, 116);
    try h.click(dock_key);
    try h.t.frame();
    try eq(24, h.height);
    h.mode = .diff;
    try h.t.frame();
    const pixels = try h.t.readbackBGRA(a);
    defer a.free(pixels);
    const del = pixels[4 * (65 * h.t.width + 300) ..][0..3];
    const add = pixels[4 * (88 * h.t.width + 300) ..][0..3];
    try expect(del[2] > add[2] and add[1] > del[1]);
    try eq(@as(f32, 32 + 4 + 2 * 22 + 5), h.height);
    // Both right-aligned line numbers occupy the 42px gutter after the change stripe.
    _ = try h.area(22, 54, 36, 22);
    _ = try h.area(22, 76, 36, 22);
    h.mode = .files;
    try h.t.frame();
    try eq(103, h.height);
    try h.click(key);
    try expect(h.expanded);
    const list_h = h.height;
    const zig = try h.area(48, 93, 14, 14);
    const md = try h.area(32, 122, 14, 14);
    try expect(zig != md);
    const file = b.keyId(key, "ui/view.zig");
    try h.click(file);
    try expect(h.open_files.contains(file) and h.height > list_h);
    try h.click(file);
    try eq(list_h, h.height);
    try h.click(b.keyId(key, "view"));
    try eq(1, h.actions.len);
    try expect(h.actions[0] == .open_changes);
    try h.click(key);
    try eq(103, h.height);
}

test "Vulkan child conversations share work disclosure, inspectable steps, reply copy and provider marks" {
    var h = try Harness.init(.agent);
    defer h.deinit();
    try h.start();
    const codex = try h.area(17, 24, 22, 20);
    const running = try h.area(512, 23, 88, 22);
    try h.click(key);
    try expect(h.height > 100);
    const work = b.keyId(key, "work");
    const step = b.w.childId(work, 8);
    const expanded = h.height;
    try h.click(step);
    try expect(h.height > expanded);
    try h.click(step);
    try eq(expanded, h.height);
    try h.click(work);
    try expect(h.height < expanded);
    try h.click(work);
    try eq(expanded, h.height);
    try h.click(key);
    try eq(32, h.height);
    h.e.Status = "completed";
    try h.t.frame();
    try expect(running != try h.area(512, 23, 88, 22));
    try h.click(key);
    try h.click(b.w.childId(b.keyId(key, "reply"), b.id("message.copy")));
    try eq(@as(usize, 1), h.actions.len);
    try std.testing.expectEqualStrings("All changes verified.\nNo regressions found.", h.actions[0].copy_text);
    try h.click(key);
    for ([_][]const u8{ "agy", "claude" }) |rt| {
        const raw = try std.mem.replaceOwned(u8, a, delegation, "codex", rt);
        defer a.free(raw);
        h.e.Text = raw;
        h.e.Status = "running";
        try h.t.frame();
        try expect(codex != try h.area(17, 24, 22, 20));
        h.e.Status = "completed";
        try h.t.frame();
        _ = try h.area(512, 23, 88, 22);
    }
}

test "Vulkan multi-step ask clicks, tabs, IME text, exact answers, decline and command approval" {
    var h = try Harness.init(.approval);
    defer h.deinit();
    const id = b.keyId(b.id("ask"), approval.ID);
    const card = b.keyId(id, approval.Digest);
    const first = b.keyId(card, "design");
    const second = b.keyId(card, "q-1");
    try h.start();
    _ = try h.area(28, 29, 190, 22);
    try h.click(b.keyId(card, "next"));
    try eq(0, h.actions.len);
    try h.click(b.keyId(first, "Compact"));
    try h.click(b.keyId(first, "Cards (Recommended)"));
    try h.click(b.keyId(card, "next"));
    try h.t.frame();
    try h.click(b.keyId(second, "Files"));
    try h.click(b.keyId(second, "Tests"));
    try h.click(b.keyId(second, "Files"));
    try h.click(b.keyId(second, "custom-choice"));
    const editor = b.keyId(second, "custom-input");
    try h.click(editor);
    try h.t.imeUpdate("验证", 6);
    try h.t.frame();
    try h.t.imeCommit("验证");
    try h.t.textInput(" \"GPU\"");
    try h.t.frame();
    try h.click(b.keyId(card, "prev"));
    try h.t.frame();
    try h.click(b.w.childId(b.keyId(card, "tab"), 1));
    try h.t.frame();
    try h.click(b.keyId(card, "submit"));
    try eq(1, h.actions.len);
    const params = h.actions[0].answer_ask_user;
    try strings("confirm", params.ID);
    try strings("digest", params.Digest);
    try strings("answer:{\"design\":[\"Cards (Recommended)\"],\"q-1\":[\"Tests\",\"验证 \\\"GPU\\\"\"]}", params.Decision);
    try h.click(b.keyId(card, "decline"));
    try strings("decline", h.actions[0].decide_approval.Decision);
    h.approval_item.Digest = "replacement";
    try h.t.frame();
    try h.click(b.keyId(b.keyId(id, "replacement"), "next"));
    try eq(0, h.actions.len);
    h.approval_item = .{ .ID = "tool", .Digest = "d2", .Method = "shell", .Summary = "{\"command\":\"zig build test\"}" };
    try h.t.frame();
    _ = try h.area(29, 60, 165, 27);
    const tool = b.keyId(b.keyId(b.id("ask"), "tool"), "d2");
    for ([_][]const u8{ "submit", "decline" }, [_][]const u8{ "accept", "decline" }) |control, decision| {
        try h.click(b.keyId(tool, control));
        try eq(1, h.actions.len);
        const p = h.actions[0].decide_approval;
        try strings("tool", p.ID);
        try strings("d2", p.Digest);
        try strings(decision, p.Decision);
    }
}

test "RTX 5070 long plans keep the top shade header reachable while scrolling later steps into view" {
    var h = try Harness.init(.dock);
    defer h.deinit();
    var long: std.ArrayList(u8) = .empty;
    defer long.deinit(a);
    for (0..40) |i| try long.print(a, "{d}. Review item {d}\n", .{ i + 1, i + 1 });
    h.plan_text = long.items;
    h.expanded = true;
    try h.start();
    try eq(350, h.height);
    const before = try h.area(44, 61, 130, 45);
    try h.t.wheel(100, 108, 1800);
    try h.t.frame();
    try expect(before != try h.area(44, 61, 130, 45));
    try h.click(b.keyId(b.id("plan.shade"), ""));
    try h.t.frame();
    try eq(24, h.height);
}

test "Vulkan secret custom answer is masked, submitted verbatim and released on dismissal" {
    var h = try Harness.init(.approval);
    defer h.deinit();
    h.approval_item.Summary =
        \\{"questions":[{"id":"token","question":"Enter token","secret":true}]}
    ;
    try h.start();
    const key_id = b.keyId(b.id("ask"), approval.ID);
    const card = b.keyId(key_id, approval.Digest);
    const qkey = b.keyId(card, "token");
    try h.click(b.keyId(qkey, "custom-choice"));
    try h.t.textInput("XXXX");
    try h.t.frame();
    const editable = b.keyId(qkey, "custom-input");
    const region = for (h.t.ctx.layout.regions.items) |reg| {
        if (reg.id == editable) break reg.rect;
    } else return error.MissingControl;
    const x: usize = @intFromFloat(region.x + 9);
    const y: usize = @intFromFloat(region.y + 4);
    const mask = try h.area(x, y, 100, 24);
    try h.t.keyDown(.a, .{ .ctrl = true });
    try h.t.textInput("YYYY");
    try h.t.frame();
    try eq(mask, try h.area(x, y, 100, 24));
    try h.click(b.keyId(card, "submit"));
    try strings("answer:{\"token\":[\"YYYY\"]}", h.actions[0].answer_ask_user.Decision);
    h.ask_state.forget(approval.ID);
    try h.t.frame();
    try h.click(b.keyId(card, "submit"));
    try eq(0, h.actions.len);
}

test "RTX 5070 scrolling a bounded diff reveals later hunks without growing the conversation row" {
    var h = try Harness.init(.diff);
    defer h.deinit();
    h.diff_text = "@@ -14,2 +22,2 @@\n first\n-old\n+new\n@@ -100 +204 @@\n-OLD\n+最终结果";
    try h.start();
    try expect(std.mem.sliceTo(&h.t.stats.adapter_name, 0).len > 0);
    const initial = try h.area(40, 22, 135, 56);
    const height = h.height;
    const scroll_key = b.keyId(key, "diff.scroll");
    try h.t.wheel(150, 70, 200);
    try h.t.frame();
    const list = h.state.timeline.diff_lists.getPtr(scroll_key).?;
    try expect(list.scroll_y == list.maxScroll() and list.scroll_y > 0);
    try eq(height, h.height);
    try expect(initial != try h.area(40, 22, 135, 56));
}

test "plan top shade blinks while in progress, switches to check on completion and x when cancelled incomplete" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    var cancelled_plan = (try plans.parsePlan(alloc, .{ .Text =
        \\{"steps":[{"step":"Step 1","status":"completed"},{"step":"Step 2","status":"in_progress"},{"step":"Step 3","status":"pending"}]}
    })).?;
    try expect(!cancelled_plan.isCancelledIncomplete());
    cancelled_plan.run_cancelled = true;
    try expect(cancelled_plan.isCancelledIncomplete());
    try eq(plans.StepStatus.completed, cancelled_plan.effectiveStepStatus(cancelled_plan.steps[0]));
    try eq(plans.StepStatus.cancelled, cancelled_plan.effectiveStepStatus(cancelled_plan.steps[1]));
    try eq(plans.StepStatus.cancelled, cancelled_plan.effectiveStepStatus(cancelled_plan.steps[2]));

    const explicit_cancelled = (try plans.parsePlan(alloc, .{ .Text =
        \\{"steps":[{"step":"Step 1","status":"completed"},{"step":"Step 2","status":"cancelled"}]}
    })).?;
    try eq(1, explicit_cancelled.cancelled);
    try expect(!explicit_cancelled.allDone());
    try expect(explicit_cancelled.isCancelledIncomplete());

    var done_even_if_cancelled = (try plans.parsePlan(alloc, .{ .Text =
        \\{"steps":[{"step":"Step 1","status":"completed"},{"step":"Step 2","status":"completed"}]}
    })).?;
    done_even_if_cancelled.run_cancelled = true;
    try expect(done_even_if_cancelled.allDone());
    try expect(!done_even_if_cancelled.isCancelledIncomplete());

    // Live Vulkan verification of blinking, checkmark, and cancelled X states on top pull-down tab.
    var h = try Harness.init(.dock);
    defer h.deinit();
    h.t.ctx.scheduler.reduce_motion = false;
    h.store.connected = true;
    h.run = .{ .ID = "run-live", .State = "running" };
    h.plan_text =
        \\{"steps":[{"step":"Step 1","status":"completed"},{"step":"Step 2","status":"in_progress"},{"step":"Step 3","status":"pending"}]}
    ;
    try h.start();
    try expect(h.t.frameRequested());
    const tab_t0 = try h.area(280, 18, 76, 24);
    try h.t.advance(450);
    try expect(h.t.frameRequested());
    const tab_t1 = try h.area(280, 18, 76, 24);
    try expect(tab_t0 != tab_t1);

    // Completed state: switches to checkmark and stops blinking.
    h.plan_text =
        \\{"steps":[{"step":"Step 1","status":"completed"},{"step":"Step 2","status":"completed"},{"step":"Step 3","status":"completed"}]}
    ;
    try h.t.frame();
    try expect(!h.t.frameRequested());
    const tab_done = try h.area(280, 18, 76, 24);
    try expect(tab_done != tab_t0 and tab_done != tab_t1);

    // Cancelled incomplete state: switches to X and stops blinking.
    h.run = null;
    h.plan_run_cancelled = true;
    h.plan_text =
        \\{"steps":[{"step":"Step 1","status":"completed"},{"step":"Step 2","status":"in_progress"},{"step":"Step 3","status":"pending"}]}
    ;
    try h.t.frame();
    try expect(!h.t.frameRequested());
    const tab_cancelled = try h.area(280, 18, 76, 24);
    try expect(tab_cancelled != tab_done and tab_cancelled != tab_t0);
}

test "web search extracts site host for site: queries and URLs and renders favicon with globe fallback" {
    // 1. `site:<domain>` operator extraction (case-insensitive, preserves subdomain, rejects local/private).
    var q1 = tools.classify(.{
        .Kind = "tool",
        .Title = "web_search",
        .Text = "{\"query\":\"site:Ask.OceanBase.com OceanBase 3.1.4 NOT NULL 1138\"}",
    });
    defer q1.deinit();
    try eq(tools.ToolCategory.web, q1.category);
    try std.testing.expectEqualStrings("ask.oceanbase.com", q1.site_host);

    var q2 = tools.classify(.{
        .Kind = "tool",
        .Title = "web_fetch",
        .Text = "{\"url\":\"https://docs.ziglang.org/learn/overview/\"}",
    });
    defer q2.deinit();
    try std.testing.expectEqualStrings("docs.ziglang.org", q2.site_host);

    var q3 = tools.classify(.{
        .Kind = "tool",
        .Title = "web_search",
        .Text = "{\"query\":\"zig allocPrint\"}\nResult: https://www.google.com/search?q=zig and https://ziglang.org/documentation/master/",
    });
    defer q3.deinit();
    try std.testing.expectEqualStrings("ziglang.org", q3.site_host);

    var q4 = tools.classify(.{
        .Kind = "tool",
        .Title = "web_search",
        .Text = "{\"query\":\"site:localhost:8080 test\"}",
    });
    defer q4.deinit();
    try std.testing.expectEqualStrings("", q4.site_host);

    // 2. Live Vulkan paint: falls back to default globe when uncached, renders favicon image quad once loaded.
    const tester = try b.ui.tester.Tester.init(a, 960, 560, true);
    defer tester.deinit();
    var state = try b.WorkbenchState.init(a);
    defer state.deinit();
    state.language = .zh_CN;
    state.auto_fold = false;
    state.images = b.image_lightbox.ImageCache.init(a, std.testing.io);
    defer state.deinitImages(tester.ctx.renderer.?);

    var store = try b.Store.init(a, "favicon-test");
    defer store.deinit();
    try store.select("p", "t");
    const snap = try b.p.parse(b.p.Snapshot, a,
        \\{"CutoffSeq":10,"Projects":[{"ID":"p","Name":"P"}],"Threads":[{"ID":"t","ProjectID":"p","Title":"Favicon","Runtime":"codex"}],"Timeline":[
        \\{"Seq":1,"ID":"e1","RunID":"r1","Kind":"input","Text":"search oceanbase"},
        \\{"Seq":2,"ID":"e2","RunID":"r1","Kind":"tool","Title":"web_search","Status":"completed","Text":"{\"query\":\"site:ask.oceanbase.com OceanBase 3.1.4\"}"},
        \\{"Seq":3,"ID":"e3","RunID":"r1","Kind":"assistant","Text":"Found OceanBase docs."}]}
    );
    try store.applySnapshot(snap, "t");
    const Host = struct {
        state: *b.WorkbenchState,
        store: *b.Store,
        fn paint(c: *b.C, r: b.R) !void {
            const h: *@This() = @ptrCast(@alignCast(c.user_data.?));
            _ = try b.paintChecked(c, h.state, h.store, r);
        }
        fn region(c: *b.C, id: u64) ?b.R {
            for (c.layout.regions.items) |rg| if (rg.id == id) return rg.rect;
            return null;
        }
    };
    var host = Host{ .state = &state, .store = &store };
    tester.setView(Host.paint, &host);
    try tester.frame();
    try tester.frame();
    // Click the completed turn header to expand it, then click the tool group header to reveal the web_search row.
    for (state.timeline.segments.items) |seg| {
        if (seg.kind == .turn) {
            if (Host.region(tester.ctx, seg.key)) |hr| {
                try tester.click(hr.x + hr.w / 2, hr.y + hr.h / 2);
                try tester.frame();
                try tester.advance(300);
            }
            break;
        }
    }
    for (state.timeline.segments.items) |seg| {
        if (seg.kind == .tools) {
            if (Host.region(tester.ctx, seg.key)) |tr| {
                try tester.click(tr.x + tr.w / 2, tr.y + tr.h / 2);
                try tester.frame();
                try tester.advance(300);
            }
            break;
        }
    }

    // Uncached: no image item drawn yet (default .globe glyph used).
    var img_items_before: usize = 0;
    for (tester.ctx.scene.items.items) |it| if (it.image != 0) {
        img_items_before += 1;
    };
    try eq(@as(usize, 0), img_items_before);

    // Seed a valid SVG favicon for ask.oceanbase.com -> row now renders the cached favicon texture quad.
    const svg_icon = "<svg xmlns='http://www.w3.org/2000/svg' width='24' height='24' viewBox='0 0 24 24'><circle cx='12' cy='12' r='10' fill='#0066FF'/></svg>";
    const tex = (try state.images.?.putFaviconBytes(tester.ctx, "ask.oceanbase.com", svg_icon)).?;
    try tester.frame();

    var found_favicon_quad = false;
    for (tester.ctx.scene.items.items) |it| {
        if (it.image == tex.handle) {
            found_favicon_quad = true;
            break;
        }
    }
    try expect(found_favicon_quad);
}
