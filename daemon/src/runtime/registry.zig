//! Runtime Registry managing the protocol adapters (`codex`, `claude`, `pi`, plus standalone
//! fallback `acp` serving `agy`), and `opencode`, which uses native HTTP and SSE. DimAgent turns
//! live in dim_live.zig.
const std = @import("std");
pub const core = @import("core.zig");
pub const codex = @import("codex.zig");
pub const claude = @import("claude.zig");
pub const pi = @import("pi.zig");
pub const acp = @import("acp.zig");
pub const opencode = @import("opencode.zig");
const Allocator = std.mem.Allocator;

pub const RuntimeRegistry = struct {
    codex_rt: codex.CodexAdapter,
    claude_rt: claude.ClaudeAdapter,
    pi_rt: pi.PiAdapter,
    acp_rt: acp.AcpAdapter,

    pub fn init(a: Allocator) !RuntimeRegistry {
        var cx = try codex.CodexAdapter.init(a, "codex");
        errdefer cx.deinit();
        var cl = try claude.ClaudeAdapter.init(a, "claude");
        errdefer cl.deinit();
        var pr = try pi.PiAdapter.init(a, "pi");
        errdefer pr.deinit();
        var ar = try acp.AcpAdapter.init(a, "agy");
        errdefer ar.deinit();
        return .{
            .codex_rt = cx,
            .claude_rt = cl,
            .pi_rt = pr,
            .acp_rt = ar,
        };
    }

    pub fn deinit(self: *RuntimeRegistry) void {
        self.codex_rt.deinit();
        self.claude_rt.deinit();
        self.pi_rt.deinit();
        self.acp_rt.deinit();
    }

    pub fn isSupported(id: []const u8) bool {
        inline for (.{ "codex", "claude", "pi", "dim", "agy", opencode.runtime_id }) |rt| {
            if (std.mem.eql(u8, id, rt)) return true;
        }
        return false;
    }

    pub fn resolveApproval(self: *RuntimeRegistry, id: []const u8, decision: core.ApprovalDecision) bool {
        if (self.codex_rt.approvals.resolve(id, decision)) return true;
        if (self.claude_rt.approvals.resolve(id, decision)) return true;
        if (self.pi_rt.approvals.resolve(id, decision)) return true;
        if (self.acp_rt.approvals.resolve(id, decision)) return true;
        // Live OpenCode turns run outside this registry, so they share one process-wide gate.
        if (opencode.approvals.resolve(id, decision)) return true;
        return false;
    }
};

test "RuntimeRegistry initializes and shuts down all 5 independent runtime modules cleanly" {
    var reg = try RuntimeRegistry.init(std.testing.allocator);
    defer reg.deinit();
    try std.testing.expect(RuntimeRegistry.isSupported("codex"));
    try std.testing.expect(RuntimeRegistry.isSupported("claude"));
    try std.testing.expect(RuntimeRegistry.isSupported("pi"));
    try std.testing.expect(RuntimeRegistry.isSupported("dim"));
    try std.testing.expect(RuntimeRegistry.isSupported("agy"));
    try std.testing.expect(!RuntimeRegistry.isSupported("unknown"));
}
