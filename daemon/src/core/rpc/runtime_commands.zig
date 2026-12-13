//! runtime.commands RPC: the slash-command and skill catalog of one runtime.
//! The composer uses it for its `/` and `$` menus (Go App.runtimeCommands).
const std = @import("std");
const rpc = @import("registry.zig");
const Daemon = @import("../actor.zig").Daemon;
const ext = @import("../../ext/ext.zig");
const commands = @import("../../ext/commands.zig");
const Allocator = std.mem.Allocator;

/// Tests set it to a temporary home, so they never read the real home.
pub var home_override: ?[]const u8 = null;

pub const methods = [_]rpc.Method{
    // Blocking: the scan reads skill directories from disk, so it runs without `actor_mu`.
    .{ .method = "runtime.commands", .handle = runtimeCommands, .blocking = true },
};

/// Params of runtime.commands. An empty Runtime means "codex".
const Params = struct {
    Runtime: []const u8 = "",
    Worktree: []const u8 = "",
    ProjectPath: []const u8 = "",
};

/// Copies of the daemon state that the scan reads.
const Snapshot = struct {
    data_dir: []const u8,
    /// In-memory extension settings, or null to read extensions.json.
    settings_json: ?[]const u8,
    /// The runtime probe map: `{"<runtime>": Info, ...}`.
    probe_json: []const u8,
};

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// Copies the state under `actor_mu`, so the scan can run without the lock.
fn snapshot(d: *Daemon, a: Allocator) !Snapshot {
    d.actor_mu.lockUncancelable(io());
    defer d.actor_mu.unlock(io());
    return .{
        .data_dir = try a.dupe(u8, d.data_dir),
        .settings_json = if (d.extensions_settings_json) |s| try a.dupe(u8, s) else null,
        .probe_json = try a.dupe(u8, d.probe_json),
    };
}

/// Returns a JSON array of Go domain.AgentCommand objects, or [] when nothing matches.
/// The probed commands come from the cached probe of the runtime.
fn runtimeCommands(ctx: *const rpc.Ctx) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(ctx.a);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = try ctx.parse(Params);
    defer parsed.deinit();
    const p = parsed.value;

    const lowered = try std.ascii.allocLowerString(a, std.mem.trim(u8, p.Runtime, " \t\r\n"));
    const rt: []const u8 = if (lowered.len > 0) lowered else "codex";
    const snap = try snapshot(ctx.daemon, a);
    const settings = try ext.loadSettings(a, snap.data_dir, snap.settings_json);
    const cmds = try commands.discoverManaged(a, &settings, .{
        .runtime = rt,
        .worktree = p.Worktree,
        .project_path = p.ProjectPath,
        .home = if (home_override) |h| h else ext.defaultHomeDirAlloc(a),
        .probed = try commands.probedCommands(a, snap.probe_json, rt),
    });
    return commands.writeJsonAlloc(ctx.a, cmds);
}

test {
    _ = @import("runtime_commands_tests.zig");
}
