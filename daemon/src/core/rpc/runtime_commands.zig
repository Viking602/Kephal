//! runtime.commands RPC: the slash-command and skill catalog of one runtime.
//! The composer uses it for its `/` and `$` menus (Go App.runtimeCommands).
const std = @import("std");
const rpc = @import("registry.zig");
const wire = @import("shared").protocol;
const Daemon = @import("../actor.zig").Daemon;
const ext = @import("../../ext/ext.zig");
const commands = @import("../../ext/commands.zig");
const Allocator = std.mem.Allocator;

/// Tests set it to a temporary home, so they never read the real home.
pub var home_override: ?[]const u8 = null;

pub const methods = [_]rpc.Method{
    // Blocking: the scan reads skill directories from disk, so it runs without `actor_mu`.
    .{ .method = "runtime.commands", .handle = runtimeCommands, .blocking = true },
    .{ .method = "tool.skill_catalog", .handle = skillCatalog, .blocking = true },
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
    const parsed = try ctx.parse(wire.RuntimeCommandsParams);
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

/// Bound to the caller by the MCP bridge. Never take a runtime, workspace
/// path, or file path from the model. The editor uses its separate admin RPC.
fn skillCatalog(ctx: *const rpc.Ctx) ![]u8 {
    const params = try ctx.parse(wire.SkillCatalogParams);
    defer params.deinit();
    const tid = params.value.ThreadID;
    if (tid.len == 0) return error.InvalidParams;
    var arena = std.heap.ArenaAllocator.init(ctx.a);
    defer arena.deinit();
    const a = arena.allocator();
    const d = ctx.daemon;
    const binding = blk: {
        d.actor_mu.lockUncancelable(io());
        defer d.actor_mu.unlock(io());
        const raw = (try d.store.getThreadJsonAlloc(tid)) orelse return error.NotFound;
        defer d.allocator.free(raw);
        const t = try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{ .allocate = .alloc_always });
        if (t != .object) return error.InvalidState;
        const pid = ext.jsonString(t.object, "ProjectID");
        const rt = ext.jsonString(t.object, "Runtime");
        const project = try d.store.resolveWorkspaceDirAlloc(pid, "");
        defer if (project) |p| d.allocator.free(p);
        const cwd = try d.store.resolveWorkspaceDirAlloc(pid, tid);
        defer if (cwd) |p| d.allocator.free(p);
        break :blk .{
            .runtime = if (rt.len > 0) rt else "codex",
            .project = try a.dupe(u8, project orelse ""),
            .cwd = try a.dupe(u8, cwd orelse project orelse ""),
            .settings = if (d.extensions_settings_json) |s| try a.dupe(u8, s) else null,
        };
    };
    const settings = try ext.loadSettings(a, d.data_dir, binding.settings);
    const project = ext.effectiveProjectOverride(a, &settings, binding.project, binding.cwd);
    const home = home_override orelse ext.defaultHomeDirAlloc(a);
    var entries: std.ArrayList(wire.SkillCatalog.Item) = .empty;
    for (try ext.discoverSkillItems(a, &settings, home, binding.cwd, .paths)) |sk| {
        if (params.value.key.len > 0 and !std.mem.eql(u8, params.value.key, sk.key)) continue;
        if (!ext.skillEnabled(sk, project, binding.runtime)) continue;
        // Never serve file bodies through the bridge. A runtime must use its
        // regular, permission-checked file tool on the approved path.
        const fm = try ext.readSkillMetadata(a, sk.skill_file) orelse continue;
        const name = if (fm.name.len != 0) fm.name else sk.name;
        if (std.mem.startsWith(u8, name, "__")) continue;
        try entries.append(a, .{
            .key = sk.key,
            .name = name,
            .description = if (fm.description.len > 0) fm.description else sk.description,
            .path = sk.skill_file,
        });
    }
    return std.json.Stringify.valueAlloc(ctx.a, wire.SkillCatalog{ .skills = entries.items }, .{});
}

test {
    _ = @import("runtime_commands_tests.zig");
}
