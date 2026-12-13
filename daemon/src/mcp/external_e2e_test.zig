//! End-to-end tests of "kephal mcp --external": the built kephal binary
//! against a real daemon on a temporary data dir (cli/e2e.zig helpers).
//! The MCP client is the test: it writes JSON-RPC lines to stdin and
//! reads the replies from stdout.
const std = @import("std");
const e2e = @import("../cli/e2e.zig");

const ta = std.testing.allocator;

const workflow =
    \\{"id":"w1","name":"Echo","nodes":[{"id":"a","kind":"shell","prompt":"echo hi"}]}
;

fn expectHas(hay: []const u8, needle: []const u8) !void {
    if (!e2e.contains(hay, needle)) return error.TestExpectedSubstring;
}

/// The run id in a "status: started\nrun_id: <id>\n" tool text.
fn runIdOf(out: []const u8) ![]const u8 {
    const key = "run_id: ";
    const at = std.mem.indexOf(u8, out, key) orelse return error.NoRunId;
    const rest = out[at + key.len ..];
    const end = std.mem.indexOf(u8, rest, "\\n") orelse return error.NoRunId;
    return rest[0..end];
}

test "e2e: mcp --external lists, starts and waits for a workflow without a session token" {
    var env = try e2e.Env.init(ta);
    defer env.deinit();
    try env.startDaemon(&.{}, .ignore);
    const saved = try env.rpc("dag.workflow.save", workflow);
    ta.free(saved);

    var start = try env.run(&.{ "mcp", "--external" },
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","clientInfo":{"name":"claude-code"},"capabilities":{}}}
        \\{"jsonrpc":"2.0","method":"notifications/initialized"}
        \\{"jsonrpc":"2.0","id":2,"method":"tools/list"}
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"flow_list","arguments":{}}}
        \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"flow_run","arguments":{"id":"w1","goal":"say hi"}}}
        \\{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"flow_status","arguments":{"run_id":"missing"}}}
        \\
    );
    defer start.deinit(ta);
    try std.testing.expectEqual(@as(?u8, 0), start.code);
    try expectHas(start.stdout, "\"serverInfo\":{\"name\":\"kephal-dag\"");
    try expectHas(start.stdout, "\"name\":\"flow_wait\"");
    try expectHas(start.stdout, "- w1 (catalog): Echo");
    try expectHas(start.stdout, "\"id\":5,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"dag.run.get: NotFound");
    try expectHas(start.stdout, "\"isError\":true");
    // One reply per request with an id; the notification gets none.
    try std.testing.expectEqual(@as(usize, 5), std.mem.count(u8, start.stdout, "\n"));

    const run_id = try runIdOf(start.stdout);
    const wait_in = try std.fmt.allocPrint(ta,
        \\{{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{{"name":"flow_wait","arguments":{{"run_id":"{s}","wait_timeout_sec":60}}}}}}
        \\
    , .{run_id});
    defer ta.free(wait_in);
    var wait = try env.run(&.{ "mcp", "--external" }, wait_in);
    defer wait.deinit(ta);
    try std.testing.expectEqual(@as(?u8, 0), wait.code);
    try expectHas(wait.stdout, "status: completed");
    try expectHas(wait.stdout, run_id);
}

test "e2e: plain mcp still asks for a session token" {
    var env = try e2e.Env.init(ta);
    defer env.deinit();
    var r = try env.run(&.{"mcp"}, "");
    defer r.deinit(ta);
    try std.testing.expect(r.code != @as(?u8, 0));
    try expectHas(r.stderr, "MissingSessionGrant");
}
