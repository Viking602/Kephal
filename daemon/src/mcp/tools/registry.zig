//! MCP tool registry. Each file in mcp/tools/ owns the tools of one domain
//! (flow.zig owns flow_*) and exports `pub const workspace_tools`,
//! `browser_tools` or `computer_tools` = [_]tools.ToolSpec{ ... }.
//! bridge.zig appends these lists after its own arrays, so a tool registered
//! here needs no edit in bridge.zig. tools/call forwards the arguments
//! (plus Token and ThreadID) to `ipc_method` on the daemon.
const std = @import("std");

pub const ToolSpec = struct {
    name: []const u8,
    /// Daemon RPC method that tools/call invokes.
    ipc_method: []const u8,
    description: []const u8,
    /// JSON Schema object of the tool arguments.
    input_schema: []const u8,
    /// Sets the MCP readOnlyHint annotation.
    read_only: bool = false,
    /// IPC timeout of the daemon call. A tool that waits for a person or a run sets
    /// a value above its longest daemon-side wait.
    timeout_ms: u32 = 120_000,
};

/// Add one line per new tool file.
const files = .{
    @import("flow.zig"),
    @import("agenticfs.zig"),
};

pub const workspace = collect("workspace_tools");
pub const browser = collect("browser_tools");
pub const computer = collect("computer_tools");

fn count(comptime decl: []const u8) usize {
    var n: usize = 0;
    inline for (files) |f| {
        if (@hasDecl(f, decl)) n += @field(f, decl).len;
    }
    return n;
}

fn collect(comptime decl: []const u8) [count(decl)]ToolSpec {
    var out: [count(decl)]ToolSpec = undefined;
    var i: usize = 0;
    inline for (files) |f| {
        if (@hasDecl(f, decl)) for (@field(f, decl)) |t| {
            out[i] = t;
            i += 1;
        };
    }
    return out;
}

test {
    inline for (files) |f| _ = f;
}
