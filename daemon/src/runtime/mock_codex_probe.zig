//! Test-only Codex app-server peer. Use the same stdio handshake on every OS.
const std = @import("std");

const Request = struct {
    id: ?u8 = null,
    method: []const u8,
    params: struct { refreshToken: ?bool = null } = .{},
};

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const stdout = std.Io.File.stdout();
    if (args.len < 2) return error.MissingCommand;
    if (std.mem.eql(u8, args[1], "auth") and args.len == 3 and std.mem.eql(u8, args[2], "logout")) {
        const dir = init.environ_map.get("CLAUDE_CONFIG_DIR") orelse return error.MissingProfile;
        if (!std.mem.eql(u8, dir, "selected claude profile")) return error.WrongProfile;
        return;
    }
    if (std.mem.eql(u8, args[1], "logout")) {
        const dir = init.environ_map.get("DIMCODE_HOME") orelse return error.MissingProfile;
        if (!std.mem.eql(u8, dir, "selected dim profile")) return error.WrongProfile;
        return;
    }
    if (std.mem.eql(u8, args[1], "login")) return stdout.writeStreamingAll(init.io, "Logged in using ChatGPT\n");
    if (!std.mem.eql(u8, args[1], "app-server")) return error.UnexpectedCommand;
    const expected = init.environ_map.get("KEPHAL_TEST_PROBE_HOME") orelse return error.MissingTestHome;
    const home = init.environ_map.get("CODEX_HOME") orelse return error.MissingCodexHome;
    if (!std.mem.eql(u8, home, expected)) return error.UnexpectedCodexHome;

    var buf: [4096]u8 = undefined;
    var stdin = std.Io.File.stdin().readerStreaming(init.io, &buf);
    const Step = struct { id: ?u8, method: []const u8, refresh: ?bool = null, reply: []const u8 = "" };
    const steps = [_]Step{
        .{ .id = 1, .method = "initialize", .reply =
        \\{"jsonrpc":"2.0","id":1,"result":{"userAgent":"mock"}}
        },
        .{ .id = null, .method = "initialized" },
        .{ .id = 2, .method = "account/rateLimits/read", .reply =
        \\{"jsonrpc":"2.0","id":2,"error":{"code":-32603,"message":"HTTP 401 Unauthorized: token expired"}}
        },
        .{ .id = 3, .method = "account/read", .refresh = false, .reply =
        \\{"jsonrpc":"2.0","id":3,"result":{"account":{"type":"chatgpt"},"requiresOpenaiAuth":true}}
        },
        .{ .id = 4, .method = "account/read", .refresh = true, .reply =
        \\{"jsonrpc":"2.0","id":4,"result":{"account":{"type":"chatgpt"},"requiresOpenaiAuth":true}}
        },
        .{ .id = 5, .method = "account/rateLimits/read", .reply =
        \\{"jsonrpc":"2.0","id":5,"result":{"rateLimits":{"limitId":"codex","primary":{"usedPercent":12,"windowDurationMins":300,"resetsAt":1999999999}}}}
        },
    };
    for (steps) |step| {
        const line = try stdin.interface.takeDelimiter('\n') orelse return error.EarlyEof;
        const req = try std.json.parseFromSliceLeaky(Request, a, line, .{ .ignore_unknown_fields = true });
        if (req.id != step.id or !std.mem.eql(u8, req.method, step.method) or req.params.refreshToken != step.refresh)
            return error.UnexpectedRequest;
        if (step.refresh == true) {
            // Replace the profile file, including a POSIX symlink, as Codex does.
            var dir = try std.Io.Dir.cwd().openDir(init.io, home, .{});
            defer dir.close(init.io);
            try dir.rename("mock-refreshed.json", dir, "auth.json", init.io);
            if (init.environ_map.get("KEPHAL_TEST_SWITCH_ACCOUNT") != null) {
                try dir.rename("mock-switch.json", dir, "mock-host/auth.json", init.io);
            }
        }
        if (step.reply.len == 0) continue;
        try stdout.writeStreamingAll(init.io, step.reply);
        try stdout.writeStreamingAll(init.io, "\n");
    }
}
