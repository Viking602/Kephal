const std = @import("std");
const builtin = @import("builtin");
const p = @import("protocol.zig");
pub const framing = @import("framing.zig");
const pipe = @import("windows_pipe.zig");
const unix = @import("unix_socket.zig");
pub const pipePathForSid = pipe.pipePathForSid;
pub const socketPath = unix.socketPath;
pub const CallResult = framing.CallResult;
pub const AsyncWorker = @import("worker.zig").AsyncWorker;
pub const Completion = @import("worker.zig").Completion;
pub const resolveDefaultDataDir = @import("daemon.zig").resolveDefaultDataDir;
pub const ensureDaemon = @import("daemon.zig").ensureDaemon;
const Allocator = std.mem.Allocator;
pub const default_timeout_ms = 45_000;
pub const Stop = if (builtin.os.tag == .windows) pipe.Stop else unix.Stop;

/// Synchronous convenience for the current user's configured data directory.
/// Explicit targets and background workers use Client.
pub fn call(a: Allocator, method: []const u8, command_id: []const u8, params_json: []const u8, timeout_ms: u32) !CallResult {
    const dir = try resolveDefaultDataDir(a);
    defer a.free(dir);
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    const client: Client = .{ .io = threaded.io(), .data_dir = dir };
    return client.call(a, method, command_id, params_json, timeout_ms);
}

pub const Client = struct {
    io: std.Io,
    data_dir: []const u8,
    stop: ?*Stop = null,

    /// One connection per request. Remote error details are owned by CallResult.
    pub fn call(self: Client, a: Allocator, method: []const u8, command_id: []const u8, params_json: []const u8, timeout_ms: u32) !CallResult {
        return self.request(a, method, command_id, params_json, timeout_ms, {}, null);
    }
    /// A terminal subscription keeps a single connection and receives every response until stopped.
    pub fn request(self: Client, a: Allocator, method: []const u8, command_id: []const u8, params_json: []const u8, timeout_ms: u32, consumer: anytype, comptime on_result: anytype) !CallResult {
        if (self.data_dir.len == 0 or timeout_ms == 0) return error.InvalidArgument;
        if (params_json.len > framing.max_frame) return error.InvalidFrameSize;
        if (!try std.json.validate(a, params_json)) return error.InvalidParams;
        var nonce: [16]u8 = undefined;
        try self.io.randomSecure(&nonce);
        const id = std.fmt.bytesToHex(nonce, .lower);
        const payload = try std.json.Stringify.valueAlloc(a, framing.Request{
            .request_id = &id,
            .method = method,
            .command_id = command_id,
            .params = .{ .bytes = params_json },
            .timeout_ms = @max(1000, timeout_ms),
        }, .{});
        defer a.free(payload);
        const bytes = try framing.frame(a, payload);
        defer a.free(bytes);
        if (@TypeOf(on_result) != @TypeOf(null)) {
            const Sink = struct {
                a: Allocator,
                id: []const u8,
                owner: @TypeOf(consumer),
                fn receive(s: @This(), reply: []const u8) !void {
                    const result = try framing.decodeResponse(s.a, reply, s.id);
                    errdefer result.deinit();
                    try on_result(s.owner, result);
                }
            };
            const sink = Sink{ .a = a, .id = &id, .owner = consumer };
            if (builtin.os.tag == .windows) {
                _ = try pipe.exchangeFrames(a, self.data_dir, bytes, timeout_ms, self.stop, null, sink, Sink.receive);
            } else {
                _ = try unix.exchangeFrames(self.io, a, self.data_dir, bytes, timeout_ms, self.stop, null, sink, Sink.receive);
            }
            unreachable;
        }
        var peer_pid: ?u32 = null;
        const reply = if (builtin.os.tag == .windows)
            try pipe.exchangeFrames(a, self.data_dir, bytes, timeout_ms, self.stop, &peer_pid, {}, null)
        else
            try unix.exchangeFrames(self.io, a, self.data_dir, bytes, timeout_ms, self.stop, &peer_pid, {}, null);
        defer a.free(reply);
        var result = try framing.decodeResponse(a, reply, &id);
        result.peer_pid = peer_pid;
        return result;
    }

    pub fn typed(self: Client, comptime T: type, a: Allocator, method: []const u8, command_id: []const u8, params: anytype, timeout_ms: u32) !std.json.Parsed(T) {
        const encoded = try std.json.Stringify.valueAlloc(a, params, .{ .emit_null_optional_fields = false });
        defer a.free(encoded);
        const result = try self.call(a, method, command_id, encoded, timeout_ms);
        defer result.deinit();
        return result.decode(T, a);
    }

    pub fn ping(self: Client, a: Allocator) !std.json.Parsed(p.ConnectInfo) {
        return self.typed(p.ConnectInfo, a, "ping", "", null, default_timeout_ms);
    }

    pub fn snapshot(self: Client, a: Allocator, params: p.ThreadParams) !std.json.Parsed(p.Snapshot) {
        return self.typed(p.Snapshot, a, "snapshot", "", params, default_timeout_ms);
    }

    pub fn events(self: Client, a: Allocator, params: p.EventsParams) !std.json.Parsed(?[]const p.DaemonEvent) {
        return self.typed(?[]const p.DaemonEvent, a, "events", "", params, @intCast(@max(1000, @min(params.WaitMillis, 4000) + 3000)));
    }

    pub fn settingsGet(self: Client, a: Allocator) !std.json.Parsed(p.SettingsState) {
        return self.typed(p.SettingsState, a, "settings.get", "", null, default_timeout_ms);
    }

    pub fn settingsSave(self: Client, a: Allocator, command_id: []const u8, params: p.Settings) !std.json.Parsed(p.SettingsState) {
        return self.typed(p.SettingsState, a, "settings.save", command_id, params, default_timeout_ms);
    }

    pub fn storageStats(self: Client, a: Allocator) !std.json.Parsed(p.StorageStats) {
        return self.typed(p.StorageStats, a, "storage.stats", "", null, default_timeout_ms);
    }

    pub fn storageMaintain(self: Client, a: Allocator, params: p.StorageMaintainParams) !std.json.Parsed(p.StorageMaintainResult) {
        return self.typed(p.StorageMaintainResult, a, "storage.maintain", "", params, default_timeout_ms);
    }

    pub fn usageStats(self: Client, a: Allocator) !std.json.Parsed(p.UsageStats) {
        return self.typed(p.UsageStats, a, "usage.stats", "", null, default_timeout_ms);
    }

    pub fn threadCreate(self: Client, a: Allocator, command_id: []const u8, params: p.CreateParams) !std.json.Parsed(p.Thread) {
        return self.typed(p.Thread, a, "thread.create", command_id, params, default_timeout_ms);
    }

    pub fn threadConfig(self: Client, a: Allocator, command_id: []const u8, params: p.ThreadConfigParams) !std.json.Parsed(p.Thread) {
        return self.typed(p.Thread, a, "thread.config", command_id, params, default_timeout_ms);
    }

    pub fn threadRename(self: Client, a: Allocator, command_id: []const u8, params: p.RenameThreadParams) !std.json.Parsed(p.Thread) {
        return self.typed(p.Thread, a, "thread.rename", command_id, params, default_timeout_ms);
    }

    pub fn threadArchive(self: Client, a: Allocator, command_id: []const u8, params: p.ArchiveThreadParams) !std.json.Parsed(p.ArchiveResult) {
        return self.typed(p.ArchiveResult, a, "thread.archive", command_id, params, default_timeout_ms);
    }

    pub fn threadDelete(self: Client, a: Allocator, command_id: []const u8, params: p.DeleteThreadParams) !std.json.Parsed(bool) {
        return self.typed(bool, a, "thread.delete", command_id, params, default_timeout_ms);
    }

    pub fn runSend(self: Client, a: Allocator, command_id: []const u8, params: p.TextParams) !std.json.Parsed(p.Run) {
        return self.typed(p.Run, a, "run.send", command_id, params, default_timeout_ms);
    }

    pub fn runCancel(self: Client, a: Allocator, command_id: []const u8, params: p.RunParams) !std.json.Parsed(p.Run) {
        return self.typed(p.Run, a, "run.cancel", command_id, params, default_timeout_ms);
    }

    pub fn runSteer(self: Client, a: Allocator, command_id: []const u8, params: p.TextParams) !std.json.Parsed(p.Run) {
        return self.typed(p.Run, a, "run.steer", command_id, params, default_timeout_ms);
    }

    /// The daemon replies with the updated thread.
    pub fn draftSave(self: Client, a: Allocator, command_id: []const u8, params: p.TextParams) !std.json.Parsed(p.Thread) {
        return self.typed(p.Thread, a, "draft.save", command_id, params, default_timeout_ms);
    }

    pub fn history(self: Client, a: Allocator, params: p.HistoryParams) !std.json.Parsed(p.History) {
        return self.typed(p.History, a, "history", "", params, default_timeout_ms);
    }

    pub fn approvalDecide(self: Client, a: Allocator, command_id: []const u8, params: p.ApprovalParams) !std.json.Parsed(p.Approval) {
        return self.typed(p.Approval, a, "approval.decide", command_id, params, default_timeout_ms);
    }

    pub fn projectUpdate(self: Client, a: Allocator, command_id: []const u8, params: p.ProjectUpdateParams) !std.json.Parsed(p.Project) {
        return self.typed(p.Project, a, "project.update", command_id, params, default_timeout_ms);
    }

    pub fn projectRemove(self: Client, a: Allocator, command_id: []const u8, params: p.ProjectRemoveParams) !std.json.Parsed(bool) {
        return self.typed(bool, a, "project.remove", command_id, params, default_timeout_ms);
    }

    pub fn providersQuotas(self: Client, a: Allocator, params: p.ProviderQuotasParams) !std.json.Parsed(p.ProviderQuotasResult) {
        return self.typed(p.ProviderQuotasResult, a, "providers.quotas", "", params, default_timeout_ms);
    }

    pub fn providersFetchModels(self: Client, a: Allocator, params: p.FetchProviderModelsParams) !std.json.Parsed(p.FetchProviderModelsResult) {
        return self.typed(p.FetchProviderModelsResult, a, "providers.fetch_models", "", params, default_timeout_ms);
    }

    pub fn providersTestConnection(self: Client, a: Allocator, params: p.TestProviderConnectionParams) !std.json.Parsed(p.TestProviderConnectionResult) {
        return self.typed(p.TestProviderConnectionResult, a, "providers.test_connection", "", params, default_timeout_ms);
    }

    pub fn runtimeAuthStatus(self: Client, a: Allocator) !std.json.Parsed(p.AuthStatusResponse) {
        return self.typed(p.AuthStatusResponse, a, "runtime.auth.status", "", null, default_timeout_ms);
    }

    pub fn extensionsGet(self: Client, a: Allocator, params: p.ExtensionsQueryParams) !std.json.Parsed(p.ExtensionsState) {
        return self.typed(p.ExtensionsState, a, "extensions.get", "", params, default_timeout_ms);
    }

    pub fn relayStatus(self: Client, a: Allocator) !std.json.Parsed(p.RelayStatus) {
        return self.typed(p.RelayStatus, a, "relay.status", "", null, default_timeout_ms);
    }

    pub fn sandboxConfigGet(self: Client, a: Allocator, params: p.SandboxConfigGetParams) !std.json.Parsed(p.SandboxCapabilities) {
        return self.typed(p.SandboxCapabilities, a, "sandbox.config.get", "", params, default_timeout_ms);
    }

    pub fn files(self: Client, a: Allocator, params: p.FileParams) !std.json.Parsed(?[]const p.FileNode) {
        return self.typed(?[]const p.FileNode, a, "files", "", params, default_timeout_ms);
    }

    pub fn file(self: Client, a: Allocator, params: p.FileParams) !std.json.Parsed(p.File) {
        return self.typed(p.File, a, "file", "", params, default_timeout_ms);
    }

    pub fn changes(self: Client, a: Allocator, params: p.FileParams) !std.json.Parsed(?[]const p.Change) {
        return self.typed(?[]const p.Change, a, "changes", "", params, default_timeout_ms);
    }

    pub fn diff(self: Client, a: Allocator, params: p.FileParams) !std.json.Parsed(p.FileDiff) {
        return self.typed(p.FileDiff, a, "diff", "", params, default_timeout_ms);
    }

    pub fn gitBranches(self: Client, a: Allocator, params: p.GitBranchesParams) !std.json.Parsed(p.GitBranchesResult) {
        return self.typed(p.GitBranchesResult, a, "git.branches", "", params, default_timeout_ms);
    }

    pub fn gitLog(self: Client, a: Allocator, params: p.GitLogParams) !std.json.Parsed(p.GitLogResult) {
        return self.typed(p.GitLogResult, a, "git.log", "", params, default_timeout_ms);
    }

    pub fn boardList(self: Client, a: Allocator, params: p.BoardQueryParams) !std.json.Parsed(p.BoardState) {
        return self.typed(p.BoardState, a, "board.list", "", params, default_timeout_ms);
    }

    pub fn dagStudioGet(self: Client, a: Allocator, params: p.DAGStudioParams) !std.json.Parsed(p.DAGStudioState) {
        return self.typed(p.DAGStudioState, a, "dag.studio.get", "", params, default_timeout_ms);
    }

    pub fn shutdown(self: Client, a: Allocator) !std.json.Parsed(bool) {
        return self.typed(bool, a, "shutdown", "", null, default_timeout_ms);
    }
};
