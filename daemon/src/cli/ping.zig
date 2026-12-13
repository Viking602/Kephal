//! `kephal ping`: ask the running daemon for its ping reply (v2, then v1).
const std = @import("std");
const shared = @import("shared");
const cli = @import("registry.zig");

pub const commands = [_]cli.Command{
    .{ .command = "ping", .run = run },
};

fn run(ctx: *const cli.Ctx) anyerror!u8 {
    const a = ctx.a;
    var v2 = shared.transport.V2Client.connect(a, ctx.data_dir) catch {
        const v1 = try shared.transport.callV1(a, ctx.data_dir, "ping", "", "null", 3000);
        defer v1.deinit();
        try ctx.out.writeAll(v1.value.result.bytes);
        try ctx.out.writeAll("\n");
        return 0;
    };
    defer v2.close();
    const reply = try v2.call("ping", "", "null", 3000);
    defer reply.deinit(a);
    try ctx.out.writeAll(reply.body);
    try ctx.out.writeAll("\n");
    return 0;
}

test "cli seam: ping registered only in cli/ping.zig runs through cli.dispatch" {
    const a = std.testing.allocator;
    const dir = @import("../test_tmp.zig").path("cli-ping-unit-test");
    var ln = try shared.transport.Listener.bind(a, dir);
    defer ln.close();

    const MockDaemon = struct {
        fn serve(alloc: std.mem.Allocator, listener: *shared.transport.Listener) void {
            var conn = listener.accept() catch return;
            defer conn.close(alloc);
            const sniff = conn.sniffPrefix() catch return;
            if (sniff.version != .v2) return;
            const f = conn.readV2FrameWithPrefix(alloc, sniff.first4) catch return;
            const req = shared.frame.V2Request.decode(f.body) catch return;
            const resp = if (std.mem.eql(u8, req.method, "ping")) "{\"pong\":\"mock\"}" else "{}";
            conn.writeV2Frame(alloc, .{ .kind = .res_ok, .codec = .json, .stream_id = f.header.stream_id, .body_len = 0 }, resp) catch return;
        }
    };
    const t = try std.Thread.spawn(.{}, MockDaemon.serve, .{ a, &ln });
    defer t.join();

    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const ctx: cli.Ctx = .{ .a = a, .self_exe = "", .data_dir = dir, .token = "", .thread_id = "", .args = &.{}, .out = &out.writer };
    try std.testing.expect(try cli.dispatch("ping", &ctx));
    try std.testing.expectEqualStrings("{\"pong\":\"mock\"}\n", out.written());
    try std.testing.expect(!try cli.dispatch("no-such-command", &ctx));
}
