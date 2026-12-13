//! flow_* MCP tools of the workspace server (workflow DAG runs).
const tools = @import("registry.zig");
const ToolSpec = tools.ToolSpec;

pub const workspace_tools = [_]ToolSpec{
    .{ .name = "flow_cancel", .ipc_method = "dag.run.cancel", .description = "Cancel a running DAG workflow.", .input_schema = "{\"type\":\"object\",\"properties\":{\"run_id\":{\"type\":\"string\"}},\"required\":[\"run_id\"]}" },
};

test "mcp seam: flow_cancel registered only in mcp/tools/flow.zig is listed and called through Bridge.handleJsonRpcLine" {
    const std = @import("std");
    const shared = @import("shared");
    const Bridge = @import("../bridge.zig").Bridge;
    const a = std.testing.allocator;
    const dir = @import("../../test_tmp.zig").path("mcp-flow-unit-test");
    var ln = try shared.transport.Listener.bind(a, dir);
    defer ln.close();

    const MockDaemon = struct {
        fn serve(alloc: std.mem.Allocator, listener: *shared.transport.Listener) void {
            var conn = listener.accept() catch return;
            defer conn.close(alloc);
            const sniff = conn.sniffPrefix() catch return;
            if (sniff.version != .v2) return;
            var first4: ?[4]u8 = sniff.first4;
            // Serve requests until the bridge closes the connection: tools/list
            // first asks for the DAG node context of the session.
            while (true) {
                const f = conn.readV2FrameWithPrefix(alloc, first4) catch return;
                first4 = null;
                const req = shared.frame.V2Request.decode(f.body) catch return;
                const resp = if (std.mem.eql(u8, req.method, "dag.run.cancel")) "{\"cancelled\":\"via-dag.run.cancel\"}" else "{}";
                conn.writeV2Frame(alloc, .{ .kind = .res_ok, .codec = .json, .stream_id = f.header.stream_id, .body_len = 0 }, resp) catch return;
            }
        }
    };
    const t = try std.Thread.spawn(.{}, MockDaemon.serve, .{ a, &ln });
    {
        var bridge: Bridge = .{
            .allocator = a,
            .mode = .workspace,
            .data_dir = dir,
            .token = "012345678901234567890123456789012345678901234",
            .thread_id = "t1",
        };
        defer bridge.deinit();

        const list_resp = (try bridge.handleJsonRpcLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}")).?;
        defer a.free(list_resp);
        try std.testing.expect(std.mem.indexOf(u8, list_resp, "\"flow_cancel\"") != null);

        const call_resp = (try bridge.handleJsonRpcLine("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"flow_cancel\",\"arguments\":{\"run_id\":\"r1\"}}}")).?;
        defer a.free(call_resp);
        try std.testing.expect(std.mem.indexOf(u8, call_resp, "via-dag.run.cancel") != null);
    }
    t.join();
}
