//! Canonical Kephal wire protocol & domain schema (Single Source of Truth).
//! Shared directly between `daemon/`, `sidecar/browser-engine/`, and `gui/`.
//! JSON field names match existing Kephal wire contract and `protocol/rpc-fixtures/`.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Tailnet = @import("tailnet.zig");
pub const String = []const u8;
pub const Map = std.json.ArrayHashMap;
pub const Value = std.json.Value;

pub const RuntimeAuthStatusParams = struct {
    IncludeFinished: bool = false,
};

pub const RuntimeInstallJob = struct {
    runtime: String = "",
    method: String = "",
    action: String = "",
    state: String = "",
    stage: String = "",
    downloaded_bytes: u64 = 0,
    total_bytes: u64 = 0,
    http_status: u16 = 0,
    exit_code: ?i32 = null,
    message: String = "",
    output: String = "",
    binary_path: String = "",
    version: String = "",
    started_at: String = "",
    finished_at: String = "",
};

/// When the pane is hidden, skip the entire tab list unless this thread
/// needs to show a pending transfer. An empty result is JSON null.
pub const BrowserStatusParams = struct {
    thread_id: String = "",
    handoff_only: bool = false,
};

/// The foreground conversation can follow agent tabs even with its pane
/// closed. A missing watch_thread_id is a legacy visibility-only report.
pub const BrowserVisibleParams = struct {
    tab_ids: ?[]const u64 = null,
    watch_thread_id: ?String = null,
    reveal_id: u64 = 0,
};

/// Transient, desktop-only request. Only a frame of this tab can acknowledge it.
pub const BrowserReveal = struct {
    id: u64,
    tab_id: u64,
};

/// Desktop-only state. The same request appears on every tab in the thread.
/// tab_id identifies the tab to reveal when the request first arrives.
pub const BrowserHandoff = struct {
    id: String,
    tab_id: u64,
    reason: String,
    /// Empty for a standalone MCP client or a restored, pinned tab.
    run_id: String = "",
    taken_over: bool = false,
};

/// Acknowledgement for the native overlay. No user instruction survives a return.
pub const BrowserAgentControl = struct {
    id: String,
    tab_id: u64,
    run_id: String = "",
};

/// The user may finish on another tab in the same thread.
pub const BrowserReturnControl = struct {
    thread_id: String,
    handoff_id: String,
    tab_id: u64,
};

/// A takeover must still refer to the transfer that the desktop displayed.
pub const BrowserTakeControl = BrowserReturnControl;

/// End the displayed browser transfer only. No agent run ID is accepted.
pub const BrowserStopTask = BrowserReturnControl;

// Shared with the desktop to validate partial settings updates before saving.
pub const ServiceTierOption = struct {
    tier: String = "",
    name: String = "",
    description: String = "",
};

pub const RuntimeConfig = struct {
    executable: String = "",
    mode: String = "",
    model: String = "",
    effort: String = "",
    service_tier: String = "",
    orchestrator: ?OrchestratorConfig = null,
    extra_args: String = "",
    env: ?[]const EnvVar = null,
};

pub const EnvVar = struct {
    key: String = "",
    value: String = "",
};

pub const ProviderConfig = struct {
    id: String = "",
    name: String = "",
    api: String = "",
    base_url: String = "",
    protocol_urls: ?Map(String) = null,
    auth_mode: String = "",
    api_key: String = "",
    headers: ?Map(String) = null,
    /// Codex image tool output handling for Responses gateways: "" (auto), "user_message" or "native".
    codex_tool_image_compat: String = "",
    enabled: bool = false,
    agents: ?[]const String = null,
    models: ?[]const CustomModelEntry = null,
};

pub const CustomModelEntry = struct {
    id: String = "",
    name: String = "",
    enabled: bool = false,
    reasoning: bool = false,
    efforts: ?[]const String = null,
    service_tiers: ?[]const ServiceTierOption = null,
    default_service_tier: String = "",
    context_window: i64 = 0,
    max_tokens: i64 = 0,
    input_images: bool = false,
    tool_calling: ?bool = null,
    owned_by: String = "",
    is_group: bool = false,
    native_endpoints: ?[]const String = null,
    agents: ?[]const String = null,
};

// A Bot chooses a provider model directly. No CLI profile or credentials cross this boundary.
pub const BotModelRef = struct {
    source: String = "provider",
    provider_id: String = "",
    model_id: String = "",

    pub fn eql(a: BotModelRef, b: BotModelRef) bool {
        return std.mem.eql(u8, a.source, b.source) and std.mem.eql(u8, a.provider_id, b.provider_id) and std.mem.eql(u8, a.model_id, b.model_id);
    }
};

pub const BotModel = struct {
    ref: BotModelRef = .{},
    label: String = "",
    provider_name: String = "",
    efforts: ?[]const String = null,
    tool_calling: ?bool = null,
    reasoning: bool = false,
    input_images: bool = false,
    context_window: i64 = 0,
    unavailable: String = "",
};

pub const Bot = struct {
    id: String = "",
    name: String = "",
    avatar: String = "",
    project_id: String = "",
    invalidated: bool = false,
    conversation_id: String = "",
    binding: String = "",
    model: BotModelRef = .{},
    effort: String = "",
    instructions: String = "",
    version: i64 = 0,
    // Sidebar projections, never accepted from bot.save.
    preview: String = "",
    running: bool = false,

    pub const Symbol = enum { bot, sparkles, rocket, code, terminal, globe, layers, cpu, database, wrench, flame, brain };

    // Photo references are local content hashes, never paths or URLs.
    pub fn isPhoto(key: String) bool {
        if (key.len != 64) return false;
        for (key) |ch| if (!std.ascii.isDigit(ch) and !(ch >= 'a' and ch <= 'f')) return false;
        return true;
    }
};

pub const BotMessage = struct {
    id: String = "",
    turn_id: String = "",
    created_at: String = "",
    routine_id: String = "",
    routine_name: String = "",
    scheduled_for: i64 = 0,
    role: String = "", // Both user and steer are chat messages. turn_id groups related work.
    content: String = "",
    tool: String = "",
    status: String = "",
};

pub const BotRoutine = struct {
    pub const Kind = enum { after, at, every, daily, weekly };
    pub const Action = enum { save, pause, @"resume", run, delete };
    id: String = "",
    version: i64 = 0,
    name: String = "",
    prompt: String = "",
    kind: Kind = .daily,
    seconds: i64 = 0,
    time: String = "",
    weekday: u8 = 1, // Monday = 1, Sunday = 7
    state: enum { active, paused, finished } = .active,
    next_at: i64 = 0,
    next_local: String = "",
    last_local: String = "",
    last_status: String = "",
    last_result: String = "",
};

pub const BotThread = struct {
    id: String = "",
    project_id: String = "",
    title: String = "",
    agent: String = "",
    state: String = "",
    archived: bool = false,
    managed: bool = false,
};

pub const BotDispatch = struct {
    project_id: String = "",
    thread_id: String = "",
    run_id: String = "",
    agent: String = "",
    task: String = "",
    state: String = "",
    result: String = "",
};

pub const BotApproval = struct {
    id: String = "",
    project: String = "",
    path: String = "",
    old_text: String = "",
    new_text: String = "",
};

pub const BotState = struct {
    bot_id: String = "",
    bots: []const Bot = &.{},
    models: []const BotModel = &.{},
    messages: []const BotMessage = &.{},
    routines: []const BotRoutine = &.{},
    has_older: bool = false,
    threads: []const BotThread = &.{},
    dispatches: []const BotDispatch = &.{},
    busy: bool = false,
    active_message: String = "",
    queued: usize = 0, // Background prompts waiting for a worker, separate from live chat.
    approval: ?BotApproval = null,
    test_result: String = "",
};

pub const BotRequest = struct {
    bot_id: String = "",
    summary_only: bool = false,
    before_turn: String = "",
    conversation_id: String = "",
    approval_id: String = "",
    decision: String = "",
    bot: ?Bot = null,
    routine: ?BotRoutine = null,
    routine_action: ?BotRoutine.Action = null,
    client_id: String = "",
    text: String = "",
    project_id: String = "",
    thread_id: String = "",
    agent: String = "",
    run_id: String = "", // Omit for bot.send. A supplied ID strictly guards active_message.
};

pub const TitleGeneratorConfig = struct {
    disabled: bool = false,
    runtime: String = "",
    model: String = "",
};

pub const NotificationConfig = struct {
    disable_all: bool = false,
    disable_completed: bool = false,
    disable_waiting_input: bool = false,
    disable_error: bool = false,
    mute_sound: bool = false,
};

pub const UpdaterConfig = struct {
    disable_auto_check: bool = false,
    include_prerelease: bool = false,
};

pub const ProxyConfig = struct {
    mode: String = "",
    url: String = "",
    no_proxy: String = "",
    pac_url: String = "",
};

pub const StorageConfig = struct {
    auto_archive_days: i64 = 0,
    archive_mode: String = "",
    native_cache_max_mb: i64 = 0,
    native_cache_max_sessions: i64 = 0,
    disable_auto_archive: bool = false,
    disable_native_cache_gc: bool = false,
};

/// Opt-in System One (Jev) integration switches. Every consumer requires both an
/// enabled `api = "jev"` provider in `model_providers` AND its explicit toggle.
pub const JevConfig = struct {
    provider_id: String = "",
    model: String = "",
    dag_judge_enabled: bool = false,
    handoff_prune_enabled: bool = false,
    bot_approval_enabled: bool = false,
};

pub fn isJevRunner(raw: String) bool {
    const r = std.mem.trim(u8, raw, " \t\r\n");
    const eq = std.ascii.eqlIgnoreCase;
    return eq(r, "jev") or eq(r, "systemone") or eq(r, "jev-systemone") or
        eq(r, "mude-1.0") or eq(r, "openjev-9b") or eq(r, "openjev");
}

pub const DagExecution = enum { agent, shell, judge, human };

/// Legacy workflows can carry conflicting kind and runner fields. The
/// scheduler, terminal launcher and Studio must all use this precedence.
pub fn dagExecution(kind: String, runner: String) DagExecution {
    const eq = std.ascii.eqlIgnoreCase;
    const r = std.mem.trim(u8, runner, " \t\r\n");
    if (eq(kind, "human_gate") or eq(kind, "gate") or eq(kind, "human") or eq(r, "human")) return .human;
    if (eq(kind, "shell") or eq(kind, "exec") or eq(r, "shell") or eq(r, "exec")) return .shell;
    if (eq(kind, "judge") or eq(kind, "evaluator") or eq(kind, "jev") or isJevRunner(r)) return .judge;
    return .agent;
}

pub fn dagRunner(kind: String, runner: String, lead: String) String {
    switch (dagExecution(kind, runner)) {
        .human => return "human",
        .shell => return "shell",
        .judge => if (std.ascii.eqlIgnoreCase(kind, "jev") or isJevRunner(runner)) return "jev",
        .agent => {},
    }
    const selected = std.mem.trim(u8, runner, " \t\r\n");
    if (selected.len > 0 and !std.ascii.eqlIgnoreCase(selected, "agent")) return selected;
    return if (lead.len > 0) lead else "codex";
}

test "DAG kind and runner resolution agree on conflicting saved configurations" {
    for ([_]String{ "human", "shell", "exec", " SHELL " }) |r| {
        const human = std.mem.eql(u8, r, "human");
        try std.testing.expectEqual(if (human) DagExecution.human else DagExecution.shell, dagExecution("jev", r));
        try std.testing.expectEqualStrings(if (human) "human" else "shell", dagRunner("jev", r, "codex"));
    }
    try std.testing.expectEqualStrings("human", dagRunner("gate", "jev", "codex"));
    try std.testing.expectEqualStrings("shell", dagRunner("exec", "systemone", "codex"));
    try std.testing.expectEqualStrings("jev", dagRunner("jev", "claude", "codex"));
    try std.testing.expectEqualStrings("claude", dagRunner("judge", "agent", "claude"));
}

pub fn isJevApi(raw: String) bool {
    const t = std.mem.trim(u8, raw, " \t\r\n");
    return std.ascii.eqlIgnoreCase(t, "jev") or
        std.ascii.eqlIgnoreCase(t, "systemone") or
        std.ascii.eqlIgnoreCase(t, "jev-systemone") or
        std.ascii.eqlIgnoreCase(t, "typesafe-jev");
}

/// Small receipt for settings.patch, runtimes.save and providers.save/delete.
pub const SettingsChange = struct {
    probe: bool = false,
    quotas: bool = false,
};

/// OpenCode 2 integration.list IDs and OAuth method IDs, never plugin labels.
pub const opencode_oauth = [_]struct { id: String, name: String, method: String, answer: String = "" }{
    .{ .id = "opencode", .name = "OpenCode", .method = "device" },
    .{ .id = "openai", .name = "OpenAI (ChatGPT)", .method = "chatgpt-token-sharing" },
    .{ .id = "github-copilot", .name = "GitHub Copilot", .method = "device", .answer = "deploymentType=github.com" },
    .{ .id = "google-ai-plan", .name = "Google AI Ultra", .method = "google" },
    .{ .id = "xai", .name = "xAI (SuperGrok)", .method = "device" },
    .{ .id = "gitlab", .name = "GitLab Duo", .method = "pkce", .answer = "instanceUrl=https://gitlab.com" },
    .{ .id = "poe", .name = "Poe", .method = "browser" },
    .{ .id = "digitalocean", .name = "DigitalOcean", .method = "browser" },
    .{ .id = "snowflake-cortex", .name = "Snowflake Cortex", .method = "browser", .answer = "role=" },
};

pub const parse_options: std.json.ParseOptions = .{
    .ignore_unknown_fields = true,
    .allocate = .alloc_always,
    .duplicate_field_behavior = .use_last,
};

pub fn parse(comptime T: type, allocator: Allocator, json_bytes: String) !std.json.Parsed(T) {
    if (T == V1Request or T == V1Response)
        return @import("timeline_json.zig").parse(T, allocator, json_bytes, parse_options);
    return std.json.parseFromSlice(T, allocator, json_bytes, parse_options);
}

// ── v1 Envelope (legacy compatibility with existing CLI / pre-v2 GUI) ────────

pub const V1Raw = struct {
    bytes: String,

    pub const json_raw: std.json.Scanner.AllocWhen = .alloc_always;
    pub fn jsonParse(a: Allocator, source: anytype, _: std.json.ParseOptions) !V1Raw {
        const scanner = if (@TypeOf(source.*) == std.json.Scanner) source else &source.scanner;
        _ = try source.peekNextTokenType();
        const start = scanner.cursor;
        try source.skipValue();
        return .{ .bytes = try a.dupe(u8, scanner.input[start..scanner.cursor]) };
    }

    pub fn jsonStringify(raw: V1Raw, output: *std.json.Stringify) !void {
        try output.beginWriteRaw();
        try output.writer.writeAll(if (raw.bytes.len == 0) "null" else raw.bytes);
        output.endWriteRaw();
    }
};

pub const V1Request = struct {
    version: u32 = 1,
    request_id: String = "",
    command_id: String = "",
    method: String = "",
    params: V1Raw = .{ .bytes = "null" },
    timeout_ms: u32 = 45_000,
};

pub const RpcError = struct {
    code: String = "",
    /// The error name (for example "GhCommandFailed"). Clients compare it.
    message: String = "",
    /// Optional short human-readable text (for example the first gh stderr line).
    /// Old clients ignore the unknown field; old daemons do not send it.
    detail: String = "",
};

pub const V1Response = struct {
    version: u32 = 1,
    request_id: String = "",
    result: V1Raw = .{ .bytes = "null" },
    @"error": ?RpcError = null,
};

test "v1 preserves exact validated raw payloads after releasing the transport frame" {
    const t = std.testing;
    const raw =
        \\[ { "nested": ["\uD83D\uDE80", "a\"b", 1.234e+25] }, true, null ]
    ;
    var input = ("{\"result\":  " ++ raw ++ " \n , \"request_id\":\"ok\"}").*;
    const parsed = try parse(V1Response, t.allocator, &input);
    defer parsed.deinit();
    const reference = try std.json.parseFromSlice(V1Response, t.allocator, &input, parse_options);
    defer reference.deinit();
    @memset(&input, '!');
    try t.expectEqualStrings(raw, parsed.value.result.bytes);
    try t.expectEqualDeep(reference.value, parsed.value);
    try t.expectError(error.SyntaxError, parse(V1Request, t.allocator, "{\"params\":[{\"bad\":\"\\q\"}]}"));
}

// ── Daemon / Connect / Events ────────────────────────────────────────────────

pub const daemon_api_level: i64 = 1;

/// Older Windows daemons always reported zero. A positive PID then proves
/// the responder changed, even if another client took the lock between pings.
/// A negative previous PID means we never identified the old daemon.
pub fn isDaemonSuccessor(previous_pid: i64, responding_pid: i64) bool {
    return previous_pid >= 0 and responding_pid > 0 and responding_pid != previous_pid;
}

test "daemon handoff accepts a positive successor to a legacy zero PID" {
    try std.testing.expect(isDaemonSuccessor(0, 42));
    try std.testing.expect(isDaemonSuccessor(13, 42));
    try std.testing.expect(!isDaemonSuccessor(0, 0));
    try std.testing.expect(!isDaemonSuccessor(42, 42));
    try std.testing.expect(!isDaemonSuccessor(42, 0));
    try std.testing.expect(!isDaemonSuccessor(-1, 42));
}

pub const ConnectInfo = struct {
    Version: String = "",
    Backend: String = "kephal",
    BuildID: String = "",
    ExePath: String = "",
    DataDir: String = "",
    PID: i64 = 0,
    APILevel: i64 = daemon_api_level,
    ActiveJobs: i64 = 0,
    ActiveRuns: i64 = 0,
    ActiveDAGRuns: i64 = 0,
    ActiveTerminals: i64 = 0,
    Clients: i64 = 0,
};

pub const DaemonEvent = struct {
    seq: i64 = 0,
    event_id: String = "",
    kind: String = "",
    source: String = "",
    thread_id: String = "",
    run_id: String = "",
    epoch: i64 = 0,
    at: String = "",
    schema_version: i64 = 1,
};

pub const EventsParams = struct {
    After: i64 = 0,
    WaitMillis: i64 = 1000,
    ClientKind: String = "",
};

pub const PrepareRestartParams = struct {
    PID: i64 = 0,
    BuildID: String = "",
    Force: bool = false,
};

// ── Core Domain Models (Projects, Threads, Runs, Entries, Approvals, Tasks) ──

pub const ProjectIcon = struct {
    kind: String = "",
    text: String = "",
    name: String = "",
    color: String = "",
};

/// Versioned, additive projection used by the workspace selector. Detailed
/// candidate inputs and write journals remain owned by the daemon.
pub const WorkspaceProjection = struct {
    WorkspaceID: String,
    WorkspaceName: String,
    WorkspaceMode: String,
    WorkspaceState: String,
    WorkspaceToken: String,
    WorkspaceRevision: u64,
    WorkspaceRoot: String,
    WorkspaceFormat: String = "",
    WorkspaceInode: u64,
    TerminalID: String,
    Worktree: String,
    Branch: String,
    BaseCommit: String,
    BuildCache: String,
    BindingSeq: u64,
    LeaseEpoch: u64,
};

pub const WorkspaceSelection = struct {
    workspace_id: String,
    name: String,
    backend: String,
    source_root: String = "",
    entered: bool,
    pending_next_turn: bool,
    current: ?WorkspaceProjection = null,
    instruction: String = "",
};

/// A project remembers a preference for isolation, never a backend override.
/// Explicit per-operation modes and existing thread identities remain intact.
pub fn projectWorkspaceMode(value: String) String {
    const mode = std.mem.trim(u8, value, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(mode, "worktree") or std.ascii.eqlIgnoreCase(mode, "agenticfs") or
        std.ascii.eqlIgnoreCase(mode, "isolated")) return "isolated";
    if (std.ascii.eqlIgnoreCase(mode, "direct") or std.ascii.eqlIgnoreCase(mode, "local")) return "local";
    return mode;
}

/// One switch for this Kephal data directory, independent of project policies.
pub const AgenticFSControl = struct {
    enabled: bool = true,
    revision: u64 = 0,
};

pub const AgenticFSStatus = struct {
    control: AgenticFSControl = .{},
    current: ?WorkspaceProjection = null,
    policy: struct { native_clone: bool = true, chunk_large_files: bool = false, revision: u64 = 0, protection: String = "native", idle_cache_bytes: u64 = 0, reserve_bytes: u64 = 0, max_base_bytes: u64 = 0 } = .{},
    recovery: ?[]const String = null,
    base_ids: ?[]const String = null,
    checkpoint_ids: ?[]const String = null,
    candidate_ids: ?[]const String = null,
    pending_cleanup: ?[]const String = null,
    free_bytes: ?u64 = null,
    protocol: u32 = 1,
    workspace_token: String = "",
    workspaces: ?[]const WorkspaceInfo = null,
    cache: struct { idle_bytes: u64 = 0, resident_bytes: u64 = 0, idle_budget: u64 = 0, unmeasured_active: usize = 0 } = .{},
    latest_preview: ?struct {
        id: String = "",
        source_id: String = "",
        target_id: String = "",
        destination: String = "origin",
        include_parent: bool = false,
        partial: bool = false,
        revision: u64 = 0,
        source_validation: String = "not_run",
        clean: bool = false,
        candidate_validation: String = "not_run",
        validation_blocked: bool = false,
        stale: bool = false,
        changes: usize = 0,
        conflicts: usize = 0,
        applied: bool = false,
    } = null,
};

pub const WorkspaceInfo = struct {
    format: String = "git_v1",
    id: String,
    name: String,
    parent_id: String = "",
    state: String = "",
    revision: u64 = 0,
    retained_reason: String = "",
    cloned_files: usize = 0,
    kept_sources: bool = false,
};

pub const Project = struct {
    ID: String = "",
    Name: String = "",
    Path: String = "",
    GitRoot: String = "",
    Branch: String = "",
    BaseCommit: String = "",
    HasChanges: bool = false,
    Icon: ?ProjectIcon = null,
    Pinned: bool = false,
    Archived: bool = false,
    DefaultRuntime: String = "",
    DefaultModel: String = "",
    DefaultEffort: String = "",
    DefaultServiceTier: String = "",
    WorkspaceMode: String = "",
};

pub const AgentMention = struct {
    id: String = "",
    raw: String = "",
    agent: String = "",
    model: String = "",
    effort: String = "",
    read_only: ?bool = null,
    start: i64 = 0,
    end: i64 = 0,
};

pub const OrchestratorConfig = struct {
    planner_model: String = "",
    planner_effort: String = "",
    executor_model: String = "",
    executor_effort: String = "",
};

pub const Thread = struct {
    ID: String = "",
    ProjectID: String = "",
    ParentThreadID: String = "",
    SubagentClosed: ?bool = null,
    Title: String = "",
    Runtime: String = "",
    Model: String = "",
    ProviderID: String = "",
    Worktree: String = "",
    WorkspaceID: String = "",
    WorkspaceName: String = "",
    WorkspaceState: String = "",
    WorkspaceToken: String = "",
    WorkspaceRoot: String = "",
    WorkspaceFormat: String = "",
    WorkspaceRevision: u64 = 0,
    LeaseEpoch: u64 = 0,
    BindingSeq: u64 = 0,
    TerminalID: String = "",
    WorkspaceInode: u64 = 0,
    BuildCache: String = "",
    Branch: String = "",
    BaseCommit: String = "",
    Draft: String = "",
    InstanceID: String = "",
    DraftDelegations: ?[]const AgentMention = null,
    Epoch: i64 = 0,
    TaskID: String = "",
    Role: String = "",
    PermissionMode: String = "",
    Effort: String = "",
    ModelEfforts: ?Map(String) = null,
    ServiceTier: String = "",
    Orchestrator: ?OrchestratorConfig = null,
    RuntimeSessions: ?Map(String) = null,
    RuntimeSessionSeqs: ?Map(i64) = null,
    RuntimeSessionTokens: ?Map(i64) = null,
    PendingHandoffFrom: String = "",
    ContextWindow: i64 = 0,
    ContextWindowSeq: i64 = 0,
    WorkspaceMode: String = "",
    Archived: bool = false,
    StorageTier: String = "hot",
    LastActiveAt: String = "",
    ArchivedAt: String = "",
    ArchiveMode: String = "",
    ArchiveBytes: i64 = 0,
    HandoffSummary: String = "",
    NativeEvicted: bool = false,
    /// Set by thread.fork: the parent thread, the history entry, and its Seq.
    ForkedFrom: String = "",
    ForkEntryID: String = "",
    ForkSeq: i64 = 0,
};

pub const Attachment = struct {
    id: String = "",
    name: String = "",
    path: String = "",
    mimeType: String = "",
    sizeBytes: i64 = 0,
};

pub const SkillInvocation = struct {
    name: String = "",
    path: String = "",
};

/// Presentation metadata for a reply to a non-blocking question. Choices are
/// in question order, with secret values masked before they leave the form.
pub const QuestionReply = struct {
    QuestionID: String = "",
    QuestionSeq: i64 = 0,
    Choices: []const String = &.{},
};

/// Present only while the runtime reports a retry. Zero means the runtime
/// did not provide a usable attempt count.
pub const RunRetry = struct {
    Attempt: u32 = 0,
    Limit: u32 = 0,
};

pub const Run = struct {
    ID: String = "",
    ThreadID: String = "",
    State: String = "",
    Runtime: String = "",
    Model: String = "",
    ProviderID: String = "",
    Input: String = "",
    AskReply: ?QuestionReply = null,
    Error: String = "",
    Retry: ?RunRetry = null,
    Ordinal: i64 = 0,
    Epoch: i64 = 0,
    CreatedAt: String = "",
    StartedAt: String = "",
    FinishedAt: String = "",
    Attachments: ?[]const Attachment = null,
    Skills: ?[]const SkillInvocation = null,
    Delegations: ?[]const AgentMention = null,
};

/// Only set for assistant text when the runtime identifies its role in the
/// turn. An item's completion status alone does not make it the final answer.
pub const AssistantPhase = enum { commentary, final_answer };

/// Feed visible assistant items of one run in timeline order. Use indices
/// from the full list so tools and user messages break untagged text blocks.
pub const TurnReply = struct {
    last: ?usize = null,
    first_legacy: usize = 0,
    explicit: bool = false,

    pub fn observe(self: *TurnReply, index: usize, phase: ?AssistantPhase) void {
        if (phase == .final_answer) {
            self.explicit = true;
            self.last = index;
        } else if (!self.explicit) {
            // Some providers split a reply into adjacent untagged messages.
            // A trailing progress update cannot stand in for a missing reply.
            if (self.last == null or self.last.? + 1 != index) self.first_legacy = index;
            self.last = if (phase == null) index else null;
        }
    }

    pub fn includes(self: TurnReply, index: usize, phase: ?AssistantPhase) bool {
        if (self.explicit) return phase == .final_answer;
        const last = self.last orelse return false;
        return phase == null and index >= self.first_legacy and index <= last;
    }
};

pub const Entry = struct {
    ID: String = "",
    ThreadID: String = "",
    RunID: String = "",
    Runtime: String = "",
    Seq: i64 = 0,
    Kind: String = "",
    Phase: ?AssistantPhase = null,
    Title: String = "",
    Status: String = "",
    Text: String = "",
    AskReply: ?QuestionReply = null,
    OutputHead: String = "",
    OutputTail: String = "",
    /// Transient projection of a folded tool. Fetch its original entry by Seq.
    DetailDeferred: ?bool = null,
    ExitCode: ?i32 = null,
    StartedAt: String = "",
    EndedAt: String = "",
    At: String = "",
    Attachments: ?[]const Attachment = null,
};

pub const ThreadTimeline = struct {
    Entries: ?[]const Entry = null,
    HasOlder: bool = false,
    Delta: bool = false,
};

pub const Approval = struct {
    ID: String = "",
    RunID: String = "",
    ThreadID: String = "",
    State: String = "",
    Kind: String = "",
    Title: String = "",
    Detail: String = "",
    Digest: String = "",
    Decision: String = "",
    At: String = "",
};

pub const Task = struct {
    ID: String = "",
    SourceThreadID: String = "",
    TargetThreadID: String = "",
    WorkerThreadID: String = "",
    CandidateID: String = "",
    CandidateRoot: String = "",
    TargetRoot: String = "",
    SourceValidation: String = "",
    MergeClean: bool = false,
    CandidateValidation: String = "",
    Title: String = "",
    State: String = "",
    Ordinal: i64 = 0,
    Summary: String = "",
};

pub const NavMarker = struct {
    ID: String = "",
    Seq: i64 = 0,
    Kind: String = "",
    Title: String = "",
    Preview: String = "",
    StartedAt: String = "",
};

pub const ThreadMarkers = struct {
    ThreadID: String = "",
    Markers: ?[]const NavMarker = null,
};

pub const Snapshot = struct {
    CutoffSeq: i64 = 0,
    BrowserRevision: u64 = 0,
    Projects: ?[]const Project = null,
    Threads: ?[]const Thread = null,
    Runs: ?[]const Run = null,
    Timeline: ?[]const Entry = null,
    TimelineDelta: bool = false,
    ExtraTimelines: ?Map(ThreadTimeline) = null,
    Approvals: ?[]const Approval = null,
    HasOlder: bool = false,
    NavMarkers: ?[]const NavMarker = null,
    Tasks: ?[]const Task = null,
};

pub const ThreadParams = struct {
    ThreadID: String = "",
    ExtraThreads: ?[]const String = null,
    Limit: i64 = 0,
    MaxTurns: i64 = 0,
    AfterSeq: i64 = 0,
    Compact: bool = false,
    Summaries: ?bool = null,
    SkipExtras: bool = false,
    TimelineEventsAfter: i64 = 0,
    TimelineCursors: ?Map(i64) = null,
    /// v2 domain revision vector for 6-domain SegmentCache skip optimization:
    /// [projects, threads, runs, approvals, tasks, browser]
    KnownRevs: ?[6]u64 = null,
};

/// One catalog per native runtime, worktree and project. Paths are opaque.
pub const RuntimeCommandsParams = struct {
    Runtime: String = "",
    Worktree: String = "",
    ProjectPath: String = "",
};

/// ThreadID is bound by the workspace bridge. Only the optional key
/// comes from the caller. File contents require a separate read.
pub const SkillCatalogParams = struct {
    ThreadID: String = "",
    key: String = "",
};

pub const SkillCatalog = struct {
    pub const Item = struct { key: String, name: String, description: String, path: String };
    skills: []const Item,
};

pub const HistoryParams = struct {
    /// Native child ID in ThreadID (Codex legacy alias). The daemon resolves
    /// the parent session from this Kephal run, never from a caller-supplied path.
    CodexParentRunID: ?String = null,
    CodexKnownBytes: ?u64 = null,
    /// Runtime-agnostic native child history query (Codex, AGY, Claude, OpenCode).
    /// Takes precedence over CodexParentRunID/CodexKnownBytes when supplied.
    NativeParentRunID: ?String = null,
    NativeKnownBytes: ?u64 = null,
    /// On IPC v2 request one seekable KARC image of the full prefix before Before.
    /// Selected conversations opt in. Drawer clients can still read a range.
    Whole: ?bool = null,
    /// A compact forward page in the open interval (AfterSeq, Before).
    AfterSeq: ?i64 = null,
    /// Project large finished tools in both Whole and Compact responses.
    /// Omit for individual details or an unmodified full export.
    Summaries: ?bool = null,
    ThreadID: String = "",
    Before: i64 = 0,
    MinSeq: i64 = 0,
    Limit: i64 = 0,
    MaxTurns: i64 = 0,
    Compact: bool = false,
};

pub const History = struct {
    /// Unchanged native history omits Entries and echoes the previous size/revision.
    CodexBytes: ?u64 = null,
    NativeBytes: ?u64 = null,
    Entries: ?[]const Entry = null,
    HasOlder: bool = false,
    HasNewer: ?bool = null,
    /// Adjusted exclusive end of a byte-bounded jump. Defaults to the request.
    /// For an empty native page with HasOlder, use this as the next Before.
    Before: ?i64 = null,
};

// ── Golden Fixture Types (Sandbox, Computer, Updater) ────────────────────────

pub const SandboxTestResult = struct {
    backend: String = "",
    ok: bool = false,
    command: String = "",
    output: String = "",
    checks: ?[]const String = null,
    duration_ms: i64 = 0,
};

pub const ComputerPermissionState = struct {
    platform: String = "",
    required: bool = false,
    status: String = "",
    accessibility: String = "",
    screen_recording: String = "",
    screen_recording_capturable: String = "",
    can_grant: bool = false,
};

pub const ComputerConfig = struct {
    enabled: bool = false,
    driver_path: String = "",
    disable_auto_check: bool = false,
};

pub const ComputerDriverStatus = struct {
    installed: bool = false,
    binary_path: String = "",
    version: String = "",
    daemon_running: bool = false,
    daemon_pid: i64 = 0,
    permission_state: ComputerPermissionState = .{},
};

pub const ComputerUpdateInfo = struct {
    current_version: String = "",
    latest_version: String = "",
    update_available: bool = false,
};

pub const ComputerInstallJob = struct {
    status: String = "idle",
};

pub const ComputerStatusState = struct {
    config: ComputerConfig = .{},
    status: ComputerDriverStatus = .{},
    update: ComputerUpdateInfo = .{},
    install: ComputerInstallJob = .{},
};

pub const UpdaterAsset = struct {
    name: String = "",
    download_url: String = "",
    size: i64 = 0,
    sha256: String = "",
};

pub const UpdaterRelease = struct {
    tag_name: String = "",
    version: String = "",
    name: String = "",
    body: String = "",
    html_url: String = "",
    published_at: String = "",
    prerelease: bool = false,
    asset: ?UpdaterAsset = null,
};

pub const UpdaterCheck = struct {
    status: String = "",
    current_version: String = "",
    channel: String = "",
    platform: String = "",
    repo: String = "",
    releases_url: String = "",
    include_prerelease: bool = false,
    update_available: bool = false,
    latest: ?UpdaterRelease = null,
    checked_at: String = "",
    @"error": String = "",
};

pub const UpdaterJob = struct {
    id: String = "",
    status: String = "",
    target_version: String = "",
    asset_name: String = "",
    downloaded_bytes: i64 = 0,
    total_bytes: i64 = 0,
    progress: f64 = 0,
    sha256_verified: bool = false,
    downloaded_path: String = "",
    installed_path: String = "",
    can_restart: bool = false,
    manual_install_required: bool = false,
    message: String = "",
    @"error": String = "",
    started_at: String = "",
    finished_at: String = "",
};

pub const UpdaterStatusState = struct {
    check: UpdaterCheck = .{},
    job: ?UpdaterJob = null,
};

test "turn reply requires an answer and prefers explicit parts to untagged messages" {
    const t = std.testing;
    var reply: TurnReply = .{};
    reply.observe(0, null);
    reply.observe(2, null);
    reply.observe(3, null);
    try t.expect(!reply.includes(0, null));
    try t.expect(reply.includes(2, null) and reply.includes(3, null));
    reply.observe(4, .commentary);
    try t.expect(reply.last == null);
    try t.expect(!reply.includes(4, .commentary));
    reply.observe(5, null);
    reply.observe(6, .final_answer);
    reply.observe(8, .final_answer);
    reply.observe(9, .commentary);
    reply.observe(10, null);
    try t.expectEqual(8, reply.last.?);
    try t.expect(reply.includes(6, .final_answer) and reply.includes(8, .final_answer));
    try t.expect(!reply.includes(5, null) and !reply.includes(10, null));
}

test "golden RPC fixtures parse cleanly into shared protocol structs" {
    const a = std.testing.allocator;
    const change = try parse(SettingsChange, a,
        \\{"probe":true,"quotas":false}
    );
    defer change.deinit();
    try std.testing.expect(change.value.probe and !change.value.quotas);
    const ci = try parse(ConnectInfo, a,
        \\{"Backend":"kephal","Version":"0.2.0-dev","BuildID":"dev:123456:1700000000","ExePath":"/app/kephal","DataDir":"/tmp/d","ActiveRuns":0,"ActiveDAGRuns":0}
    );
    defer ci.deinit();
    try std.testing.expectEqualStrings("kephal", ci.value.Backend);
    try std.testing.expectEqualStrings("0.2.0-dev", ci.value.Version);

    const sb = try parse(SandboxTestResult, a,
        \\{"backend":"seatbelt","ok":true,"command":"sandbox-exec","output":"ok","checks":["fs","net"],"duration_ms":14}
    );
    defer sb.deinit();
    try std.testing.expect(sb.value.ok);
    try std.testing.expectEqual(@as(i64, 14), sb.value.duration_ms);

    const req = try parse(V1Request, a,
        \\{"version":1,"request_id":"abc","method":"ping","params":{"a":1},"timeout_ms":5000}
    );
    defer req.deinit();
    try std.testing.expectEqualStrings("ping", req.value.method);
    try std.testing.expectEqualStrings("{\"a\":1}", req.value.params.bytes);
}
