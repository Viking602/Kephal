//! JSON field names mirror the daemon. A Go nil slice or map may arrive as null.
const std = @import("std");
const wire = @import("shared").protocol;
pub const Tailnet = wire.Tailnet;
pub const String = []const u8;
pub const BotModelRef = wire.BotModelRef;
pub const BotModel = wire.BotModel;
pub const Bot = wire.Bot;
pub const BotMessage = wire.BotMessage;
pub const BotRoutine = wire.BotRoutine;
pub const BotThread = wire.BotThread;
pub const BotDispatch = wire.BotDispatch;
pub const BotState = wire.BotState;
pub const BotRequest = wire.BotRequest;
pub const TurnReply = wire.TurnReply;
pub const BrowserHandoff = wire.BrowserHandoff;
pub const BrowserAgentControl = wire.BrowserAgentControl;
pub const BrowserTakeControl = wire.BrowserTakeControl;
pub const BrowserStopTask = wire.BrowserStopTask;
pub const BrowserStatusParams = wire.BrowserStatusParams;
pub const BrowserVisibleParams = wire.BrowserVisibleParams;
pub const BrowserReveal = wire.BrowserReveal;
pub const BrowserReturnControl = wire.BrowserReturnControl;
pub const Map = std.json.ArrayHashMap;
pub const Value = std.json.Value;
pub const parse_options: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always, .duplicate_field_behavior = .use_last };

/// The returned arena owns every string, including unescaped input strings.
pub fn parse(comptime T: type, allocator: std.mem.Allocator, json: String) !std.json.Parsed(T) {
    if (T == ?[]const DaemonEvent or T == ?[]const Entry or T == ThreadMarkers or T == History or T == Snapshot)
        return @import("shared").timeline_json.parse(T, allocator, json, parse_options);
    return std.json.parseFromSlice(T, allocator, json, parse_options);
}

pub const CliTerminal = struct {
    host: String = "",
    custom_host_path: String = "",
    custom_host_args: String = "",
    shell: String = "",
    custom_shell_path: String = "",
    custom_shell_args: String = "",
    program_resume: ?bool = null,
};

pub const CliTerminalHostOption = struct {
    id: String = "",
    name: String = "",
    name_zh: String = "",
    desc: String = "",
    desc_zh: String = "",
    kind: String = "",
    available: bool = false,
    path: String = "",
};

pub const CliShellOption = struct {
    id: String = "",
    name: String = "",
    name_zh: String = "",
    available: bool = false,
    path: String = "",
};

pub const CliTerminalCapabilities = struct {
    config: CliTerminal = .{},
    hosts: ?[]const CliTerminalHostOption = null,
    shells: ?[]const CliShellOption = null,
    launch_preview: String = "",
};

pub const ProbeParams = struct {
    Runtime: String = "",
    Force: bool = false,
    ManualQuota: bool = false,
    ColdStart: bool = false,
    CachedOnly: bool = false,
};

pub const ConnectInfo = struct {
    Version: String = "",
    Backend: String = "",
    PID: i64 = 0,
    BuildID: String = "",
    ExePath: String = "",
    ActiveJobs: i64 = 0,
    ActiveRuns: i64 = 0,
    ActiveDAGRuns: i64 = 0,
    ActiveTerminals: i64 = 0,
    Clients: i64 = 0,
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

pub const WorkspaceFolder = struct {
    Alias: String = "",
    Path: String = "",
};

/// Versioned, additive projection used by the workspace selector. Detailed
/// candidate inputs and write journals remain owned by the daemon.
pub const projectWorkspaceMode = wire.projectWorkspaceMode;
pub const AgenticFSControl = wire.AgenticFSControl;
pub const AgenticFSStatus = wire.AgenticFSStatus;
pub const WorkspaceInfo = wire.WorkspaceInfo;
pub const WorkspaceSelection = wire.WorkspaceSelection;
pub const WorkspaceProjection = wire.WorkspaceProjection;

pub const Project = struct {
    ID: String = "",
    Kind: String = "",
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
    Folders: ?[]const WorkspaceFolder = null,

    pub fn isWorkspace(self: Project) bool {
        return std.mem.eql(u8, self.Kind, "workspace");
    }
};

pub const ProjectIcon = struct {
    kind: String = "",
    text: String = "",
    name: String = "",
    color: String = "",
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
    StorageTier: String = "",
    LastActiveAt: String = "",
    ArchivedAt: String = "",
    ArchiveMode: String = "",
    ArchiveBytes: i64 = 0,
    HandoffSummary: String = "",
    NativeEvicted: bool = false,

    pub fn inSessionList(self: *const Thread) bool {
        return !self.Archived and self.SubagentClosed != true;
    }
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

pub const OrchestratorConfig = wire.OrchestratorConfig;

pub const QuestionReply = wire.QuestionReply;

pub const Run = struct {
    ID: String = "",
    ThreadID: String = "",
    Kind: String = "",
    Runtime: String = "",
    Model: String = "",
    Input: String = "",
    AskReply: ?QuestionReply = null,
    ProviderID: String = "",
    InstanceID: String = "",
    Detail: String = "",
    ArtifactID: String = "",
    State: String = "",
    Retry: ?wire.RunRetry = null,
    Epoch: i64 = 0,
    CreatedAt: String = "",
    StartedAt: String = "",
    FinishedAt: String = "",
    TaskID: String = "",
    Attachments: ?[]const Attachment = null,
    Skills: ?[]const SkillInvocation = null,
    Delegations: ?[]const AgentMention = null,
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

pub const agent_events = @import("agent_events.zig");

pub const Entry = struct {
    Seq: i64 = 0,
    ID: String = "",
    RunID: String = "",
    Runtime: String = "",
    Kind: String = "",
    Phase: ?wire.AssistantPhase = null,
    Title: String = "",
    Text: String = "",
    AskReply: ?QuestionReply = null,
    Status: String = "",
    Attachments: ?[]const Attachment = null,
    Skills: ?[]const SkillInvocation = null,
    Delegations: ?[]const AgentMention = null,
    StartedAt: String = "",
    EndedAt: String = "",
    ExitCode: ?i64 = null,
    OutputHead: String = "",
    OutputTail: String = "",
    /// Transient projection of a folded tool. Fetch its original entry by Seq.
    DetailDeferred: ?bool = null,
    OutputLines: i64 = 0,
    OutputBytes: i64 = 0,

    pub fn agentEvent(e: Entry) agent_events.Event {
        return agent_events.classify(e.Kind, e.Title, e.Text);
    }

    pub fn isSubagentEntry(e: Entry) bool {
        return e.agentEvent() == .delegate;
    }

    pub fn isPeerMessage(e: Entry) bool {
        return e.agentEvent() == .peer;
    }

    pub fn agentCount(e: Entry) usize {
        return switch (e.agentEvent()) {
            .delegate, .peer => 1,
            else => 0,
        };
    }
};

pub const ThreadTimeline = struct {
    Entries: ?[]const Entry = null,
    HasOlder: bool = false,
    Delta: bool = false,
};

pub const Approval = struct {
    ID: String = "",
    ThreadID: String = "",
    RunID: String = "",
    InstanceID: String = "",
    ItemID: String = "",
    Method: String = "",
    Summary: String = "",
    Digest: String = "",
    State: String = "",
    Decision: String = "",
    Epoch: i64 = 0,
    ExpiresAt: String = "",
};

pub fn taskPipelineStage(state_name: String) i32 {
    const stages = [_]String{ "queued", "implementing", "verifying", "reviewing", "ready", "accepted" };
    for (stages, 0..) |stage, index| {
        if (std.ascii.eqlIgnoreCase(state_name, stage)) return @intCast(index);
    }
    return -1;
}

pub const Task = struct {
    ID: String = "",
    Title: String = "",
    Request: String = "",
    Contract: String = "",
    ContractDigest: String = "",
    Check: String = "",
    SourceThreadID: String = "",
    TargetThreadID: String = "",
    WorkerThreadID: String = "",
    WorkerRunID: String = "",
    CheckRunID: String = "",
    SnapshotID: String = "",
    EvidenceID: String = "",
    CandidateID: String = "",
    CandidateRoot: String = "",
    TargetRoot: String = "",
    SourceValidation: String = "",
    MergeClean: bool = false,
    CandidateValidation: String = "",
    ReviewerThreadID: String = "",
    ReviewRunID: String = "",
    ReviewID: String = "",
    ReviewSignature: String = "",
    Attempt: i64 = 0,
    Detail: String = "",
    State: String = "",
    WakeSource: bool = false,
    CreatedAt: String = "",
};

pub const DaemonEvent = struct {
    seq: i64 = 0,
    event_id: String = "",
    schema_version: i64 = 0,
    kind: String = "",
    source: String = "",
    thread_id: String = "",
    run_id: String = "",
    execution_epoch: i64 = 0,
    timestamp: String = "",
};

/// Compact identity for retained UI rows. Wire fields remain strings.
pub const RuntimeBrand = enum(u8) {
    unknown,
    agy,
    claude,
    codex,
    dim,
    pi,
    opencode,

    pub fn parse(raw: String) RuntimeBrand {
        const name = std.mem.trim(u8, raw, " \t\r\n");
        inline for (.{ .{ "agy", "antigravity", "gemini" }, .{ "claude", "claude code" }, .{ "codex", "openai" }, .{ "dim", "dimagent" }, .{ "pi", "pi coding agent" }, .{ "opencode", "oc" } }) |aliases| {
            inline for (aliases) |alias| if (std.ascii.eqlIgnoreCase(name, alias)) return @field(RuntimeBrand, aliases[0]);
        }
        return .unknown;
    }

    pub fn id(brand: RuntimeBrand) String {
        return if (brand == .unknown) "" else @tagName(brand);
    }
};

/// Empty means that the input does not identify a built-in runtime.
pub fn canonicalRuntimeId(raw: String) String {
    return RuntimeBrand.parse(raw).id();
}

/// Canonical agents eligible for third-party custom providers: every agent except `agy`.
pub const custom_provider_agents = [_]String{ "codex", "claude", "dim", "pi", "opencode" };

pub const isJevApi = wire.isJevApi;
pub const isJevRunner = wire.isJevRunner;
pub const dagRunner = wire.dagRunner;
pub const dagExecution = wire.dagExecution;

/// True iff at least one enabled Jev (System One) provider with a valid base URL is configured.
pub fn hasConfiguredJevProvider(providers: ?[]const ProviderConfig) bool {
    for (providers orelse &.{}) |prov| {
        if (!prov.enabled) continue;
        if (!isJevApi(prov.api)) continue;
        if (std.mem.trim(u8, prov.base_url, " \t\r\n").len > 0) return true;
    }
    return false;
}

pub fn defaultProviderAgents(api: String) []const String {
    return if (isJevApi(api)) &.{} else &custom_provider_agents;
}

/// The runtimes that a custom provider serves. Enabled settings can arrive
/// before runtime discovery; third-party custom providers default to every
/// built-in agent except `agy`. System One (Jev) providers do not serve chat agents.
pub fn providerAgents(provider: ProviderConfig) []const String {
    const defaults = defaultProviderAgents(provider.api);
    if (defaults.len == 0) return defaults;
    if (provider.agents) |agents| if (agents.len > 0) return agents;
    return defaults;
}

pub const RuntimeInfo = struct {
    ID: String = "",
    Name: String = "",
    Path: String = "",
    Version: String = "",
    Diagnostic: String = "",
    Available: bool = false,
    LatestVersion: String = "",
    UpdateAvailable: bool = false,
    Account: ?AccountInfo = null,
    Quota: ?QuotaInfo = null,
    Capabilities: ?Map(Capability) = null,
    Models: ?[]const ModelInfo = null,
    Commands: ?[]const AgentCommand = null,
    Launch: ?LaunchPreview = null,
};

pub const opencode_oauth = @import("shared").protocol.opencode_oauth;

pub const OAuthProviderEntry = struct {
    credential_id: []const u8 = "",
    id: String = "",
    name: String = "",
    connected: bool = false,
    email: String = "",
    expires_at: i64 = 0,
    auth_type: String = "",
    needs_relogin: bool = false,
    status: String = "",
    status_message: String = "",

    pub fn isExpired(self: OAuthProviderEntry) bool {
        return @import("shared").account.isExpired(self.needs_relogin, self.status, self.auth_type);
    }

    pub fn isUsable(self: OAuthProviderEntry) bool {
        return self.connected and !self.isExpired();
    }
};

pub const AccountInfo = struct {
    logged_in: bool = false,
    auth_method: String = "",
    email: String = "",
    plan: String = "",
    workspace: String = "",
    endpoint: String = "",
    status: String = "",
    needs_relogin: bool = false,
    status_message: String = "",
    expires_at: i64 = 0,
    checked_at: i64 = 0,
    oauth_providers: ?[]const OAuthProviderEntry = null,

    pub fn isVerificationRequired(self: AccountInfo) bool {
        return std.ascii.eqlIgnoreCase(self.status, "verification_required");
    }

    pub fn isExpired(self: AccountInfo) bool {
        return @import("shared").account.isExpired(self.needs_relogin, self.status, "");
    }

    pub fn isUsable(self: AccountInfo) bool {
        return self.logged_in and !self.isExpired();
    }

    pub fn hasExpiredOAuthProvider(self: AccountInfo) bool {
        const list = self.oauth_providers orelse return false;
        for (list) |op| {
            if (op.isExpired()) return true;
        }
        return false;
    }
};

pub fn canonicalOAuthProviderPrefix(runtime_id: String, raw: String) String {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(runtime_id, "pi")) {
        if (std.ascii.eqlIgnoreCase(trimmed, "google-gemini-cli") or
            std.ascii.eqlIgnoreCase(trimmed, "google-antigravity") or
            std.ascii.eqlIgnoreCase(trimmed, "google"))
            return "google-ai-ultra";
        if (std.ascii.eqlIgnoreCase(trimmed, "codex")) return "openai-codex";
        if (std.ascii.eqlIgnoreCase(trimmed, "copilot")) return "github-copilot";
        if (std.ascii.eqlIgnoreCase(trimmed, "kimi")) return "kimi-coding";
        if (std.ascii.eqlIgnoreCase(trimmed, "muse")) return "meta";
    }
    return trimmed;
}

/// Returns true when `model_id` belongs to a multi-OAuth provider (on Pi or OpenCode)
/// whose stored credential has expired and has no other usable credential for that provider.
pub fn modelBelongsToExpiredOAuthProvider(runtime_id: String, model_id: String, account: AccountInfo) bool {
    const list = account.oauth_providers orelse return false;
    if (list.len == 0) return false;
    const slash = std.mem.indexOfScalar(u8, model_id, '/') orelse return false;
    if (slash == 0 or slash + 1 >= model_id.len) return false;
    const raw_prefix = model_id[0..slash];
    // OpenCode's built-in `opencode/*` free models never depend on OAuth credentials.
    if (std.ascii.eqlIgnoreCase(runtime_id, "opencode") and std.ascii.eqlIgnoreCase(raw_prefix, "opencode")) {
        return false;
    }
    const target = canonicalOAuthProviderPrefix(runtime_id, raw_prefix);
    var saw_expired = false;
    var saw_usable = false;
    for (list) |op| {
        const op_canon = canonicalOAuthProviderPrefix(runtime_id, op.id);
        if (!std.ascii.eqlIgnoreCase(op_canon, target)) continue;
        if (op.isUsable()) {
            saw_usable = true;
        } else if (op.isExpired()) {
            saw_expired = true;
        }
    }
    return saw_expired and !saw_usable;
}

pub fn providerOAuthExpired(provider: ProviderConfig, statuses: []const ProviderOAuthStatus) bool {
    const uses_oauth = std.ascii.eqlIgnoreCase(std.mem.trim(u8, provider.auth_mode, " \t\r\n"), "oauth") or
        (std.mem.trim(u8, provider.api_key, " \t\r\n").len == 0 and
            (std.ascii.eqlIgnoreCase(provider.id, "opencode-go") or
                std.ascii.startsWithIgnoreCase(provider.id, "opencode-go-")));
    if (!uses_oauth) return false;
    for (statuses) |st| {
        if (std.ascii.eqlIgnoreCase(st.provider_id, provider.id)) {
            return st.isExpired();
        }
    }
    return false;
}

pub const QuotaInfo = struct {
    buckets: ?[]const QuotaBucket = null,
    credits: String = "",
    unlimited: bool = false,
    reset_credits: i64 = 0,
    reset_credits_known: bool = false,
    reset_cards: ?[]const QuotaResetCredit = null,
    note: String = "",
    updated_at: i64 = 0,
};

pub const QuotaBucket = struct {
    id: String = "",
    group: String = "",
    label: String = "",
    used_percent: f64 = 0,
    resets_at: i64 = 0,
    window_minutes: i64 = 0,
    description: String = "",
};

pub const QuotaResetCredit = struct {
    id: String = "",
    title: String = "",
    status: String = "",
    granted_at: i64 = 0,
    expires_at: i64 = 0,
};

pub const Capability = struct {
    State: String = "",
    Reason: String = "",
};

pub const ModelInfo = struct {
    id: String = "",
    name: String = "",
    custom_provider_id: String = "",
    resolved_id: String = "",
    aliases: ?[]const String = null,
    description: String = "",
    is_default: bool = false,
    efforts: ?[]const String = null,
    default_effort: String = "",
    service_tiers: ?[]const ServiceTierOption = null,
    default_service_tier: String = "",
    context_window: ?ContextWindowInfo = null,
    max_tokens: i64 = 0,
    reasoning: ?bool = null,
    input_images: ?bool = null,
    tool_calling: ?bool = null,
    orchestrator: ?OrchestratorRoleOptions = null,

    /// A shared login supplies models to other CLIs, not Codex's persistent mode.
    /// Usually this is just a borrowed prefix of the advertised levels.
    pub fn sharedCodexEfforts(self: ModelInfo, arena: std.mem.Allocator) ![]const String {
        const levels = self.efforts orelse return &.{};
        for (levels, 0..) |level, i| {
            if (!std.mem.eql(u8, level, "persistent")) continue;
            if (i + 1 == levels.len) return levels[0..i];
            const filtered = try arena.alloc(String, levels.len - 1);
            @memcpy(filtered[0..i], levels[0..i]);
            var count = i;
            for (levels[i + 1 ..]) |other| {
                if (std.mem.eql(u8, other, "persistent")) continue;
                filtered[count] = other;
                count += 1;
            }
            return filtered[0..count];
        }
        return levels;
    }
};

pub const ServiceTierOption = wire.ServiceTierOption;

pub const ContextWindowInfo = struct {
    default: i64 = 0,
    max: i64 = 0,
    effective_percent: i64 = 0,
};

pub const OrchestratorRoleOptions = struct {
    planners: ?[]const String = null,
    executors: ?[]const String = null,
    default_planner: String = "",
    default_executor: String = "",
};

pub const AgentCommand = struct {
    name: String = "",
    displayName: String = "",
    description: String = "",
    argumentHint: String = "",
    kind: String = "",
    scope: String = "",
    path: String = "",
    source: String = "",
    hostAction: String = "",
};

pub const LaunchPreview = struct {
    executable: String = "",
    resolved_path: String = "",
    args: ?[]const String = null,
    command_line: String = "",
    rpc_params: ?Map(Value) = null,
    env_keys: ?[]const String = null,
    mode: String = "",
    @"error": String = "",
};

pub const AskUserQuestion = struct {
    id: String = "",
    header: String = "",
    question: String = "",
    options: ?[]const AskUserOption = null,
    multi_select: bool = false,
    multiSelect: bool = false,
    is_multi_select: bool = false,
    isMultiSelect: bool = false,
    allow_custom: ?bool = null,
    isOther: ?bool = null,
    is_other: ?bool = null,
    secret: bool = false,
    isSecret: bool = false,
};

pub const AskUserOption = struct {
    label: String = "",
    description: String = "",
};

pub const FileNode = struct {
    Name: String = "",
    Path: String = "",
    Directory: bool = false,
};

pub const Change = struct {
    Path: String = "",
    Status: String = "",
    Added: i64 = 0,
    Removed: i64 = 0,
    Binary: bool = false,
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
    KnownRevs: ?[6]u64 = null,

    /// Startup and later selections must request the same projection.
    pub fn selectedSnapshot(thread: String, known: [6]u64) ThreadParams {
        return .{ .ThreadID = thread, .KnownRevs = known, .Summaries = true };
    }
};

pub const EventsParams = struct {
    After: i64 = 0,
    WaitMillis: i64 = 0,
    ClientKind: String = "",
};

pub const SettingsState = struct {
    /// Absent on earlier daemons. Never included in settings.save payloads.
    agenticfs: ?AgenticFSControl = null,
    settings: Settings = .{},
    settings_api: u32 = 1,
    previews: ?Map(LaunchPreview) = null,
    data_dir: String = "",
    codex_auth: ?AccountInfo = null,
    /// The proxy the daemon uses now. Set by the daemon, never saved.
    proxy_status: ?ProxyStatus = null,
};

pub const SettingsChange = wire.SettingsChange;

test "agenticFS legacy project backends become isolation, existing threads keep their mode" {
    const t = std.testing;
    for ([_]String{ "worktree", "AgenticFS", "isolated" }) |mode|
        try t.expectEqualStrings("isolated", projectWorkspaceMode(mode));
    try t.expectEqualStrings("", projectWorkspaceMode(""));
    try t.expectEqualStrings("local", projectWorkspaceMode("direct"));
    const existing = try parse(Thread, t.allocator, "{\"WorkspaceMode\":\"worktree\"}");
    defer existing.deinit();
    try t.expectEqualStrings("worktree", existing.value.WorkspaceMode);
}

test "settings protocol defaults to legacy saves and decodes v2 change receipts" {
    const a = std.testing.allocator;
    const legacy = try parse(SettingsState, a, "{\"settings\":{}}");
    defer legacy.deinit();
    try std.testing.expectEqual(1, legacy.value.settings_api);
    try std.testing.expect(legacy.value.agenticfs == null);
    const current = try parse(SettingsState, a, "{\"settings_api\":2,\"agenticfs\":{\"enabled\":true,\"revision\":3},\"settings\":{\"runtimes\":{\"pi\":{\"model\":\"x\"}}}}");
    defer current.deinit();
    try std.testing.expectEqual(2, current.value.settings_api);
    try std.testing.expectEqual(AgenticFSControl{ .enabled = true, .revision = 3 }, current.value.agenticfs.?);
    try std.testing.expectEqualStrings("x", current.value.settings.runtimes.?.map.get("pi").?.model);
    const ack = try parse(SettingsChange, a, "{\"probe\":true,\"quotas\":false}");
    defer ack.deinit();
    try std.testing.expect(ack.value.probe and !ack.value.quotas);
}

pub const Settings = struct {
    runtimes: ?Map(RuntimeConfig) = null,
    model_providers: ?[]const ProviderConfig = null,
    bridge_codex_to_pi: ?bool = null,
    auto_sync_local_magpie: ?bool = null,
    title_generator: TitleGeneratorConfig = .{},
    notifications: NotificationConfig = .{},
    computer_use: ComputerUseConfig = .{},
    updater: UpdaterConfig = .{},
    relay: RelayConfig = .{},
    proxy: ProxyConfig = .{},
    cli_terminal: CliTerminal = .{},
    storage: StorageConfig = .{},
    sandbox: SandboxConfig = .{},
    jev: JevConfig = .{},
};

pub const JevConfig = wire.JevConfig;

pub const RuntimeConfig = wire.RuntimeConfig;

pub const EnvVar = wire.EnvVar;

pub const ProviderConfig = wire.ProviderConfig;

pub const CustomModelEntry = wire.CustomModelEntry;

pub const TitleGeneratorConfig = wire.TitleGeneratorConfig;

pub const NotificationConfig = wire.NotificationConfig;

pub const ComputerUseConfig = struct {
    enabled: bool = false,
    driver_path: String = "",
    disable_auto_check: bool = false,
};

pub const UpdaterConfig = wire.UpdaterConfig;

/// settings.proxy. mode is "inherit" (empty), "manual" or "direct".
pub const ProxyConfig = wire.ProxyConfig;
/// settings.get proxy_status: the proxy the daemon resolved from ProxyConfig
/// and the environment.
pub const ProxyStatus = struct {
    mode: String = "",
    source: String = "",
    http: String = "",
    https: String = "",
    no_proxy: String = "",
    pac_url: String = "",
    problem: String = "",
    browser_restart_required: bool = false,
};
pub const RelayConfig = struct {
    enabled: bool = false,
    relay_url: String = "",
    host_name: String = "",
    registration_key: String = "",
};

pub const StorageConfig = wire.StorageConfig;

pub const SandboxConfig = struct {
    backend: String = "",
    network: ?bool = null,
    ssh_agent: bool = false,
    gpu: bool = false,
    extra_binds: ?[]const SandboxBind = null,
    container_image: String = "",
    paths: ?Map(String) = null,
    projects: ?Map(SandboxProjectOverride) = null,
};

pub const SandboxBind = struct {
    path: String = "",
    access: String = "",
};

pub const SandboxProjectOverride = struct {
    backend: String = "",
    project_read: bool = false,
};

pub const StorageStats = struct {
    store: StoreStats = .{},
    runtime_profile_bytes: ?Map(i64) = null,
    attachments_bytes: i64 = 0,
    total_managed_bytes: i64 = 0,
    storage_config: StorageConfig = .{},
};

pub const StoreStats = struct {
    db_bytes: i64 = 0,
    wal_bytes: i64 = 0,
    archives_bytes: i64 = 0,
    artifacts_bytes: i64 = 0,
    backups_bytes: i64 = 0,
    reclaimable_bytes: i64 = 0,
    hot_timeline_rows: i64 = 0,
    warm_chunk_rows: i64 = 0,
    warm_chunk_raw_bytes: i64 = 0,
    warm_chunk_stored_bytes: i64 = 0,
    archived_threads: i64 = 0,
    active_threads: i64 = 0,
    event_rows: i64 = 0,
    command_rows: i64 = 0,
};

pub const StorageMaintainParams = struct {
    PruneNonTaskSnapshots: bool = false,
    CompactLegacyTimelines: bool = false,
    RunAutoArchive: bool = false,
    RunNativeCacheGC: bool = false,
    Vacuum: bool = false,
};

pub const StorageMaintainResult = struct {
    db: MaintainReport = .{},
    artifacts_deleted: i64 = 0,
    artifacts_freed_bytes: i64 = 0,
    auto_archived_threads: i64 = 0,
    native_sessions_evicted: i64 = 0,
    native_cache_freed_bytes: i64 = 0,
};

pub const MaintainReport = struct {
    pruned_events: i64 = 0,
    pruned_commands: i64 = 0,
    pruned_snapshot_artifacts: i64 = 0,
    compacted_runs: i64 = 0,
    compacted_entries: i64 = 0,
    compacted_raw_bytes: i64 = 0,
    compacted_stored_bytes: i64 = 0,
    checkpoint_busy: i64 = 0,
    checkpoint_log_frames: i64 = 0,
    checkpoint_checkpointed: i64 = 0,
    db_bytes_before: i64 = 0,
    db_bytes_after: i64 = 0,
    wal_bytes_before: i64 = 0,
    wal_bytes_after: i64 = 0,
    freed_bytes: i64 = 0,
    reclaimed_pages: i64 = 0,
    vacuumed: bool = false,
};

pub const UsageStats = struct {
    projects: i64 = 0,
    threads: i64 = 0,
    completed_runs: i64 = 0,
    active_runs: i64 = 0,
    failed_runs: i64 = 0,
    total_tokens: i64 = 0,
    input_tokens: i64 = 0,
    output_tokens: i64 = 0,
    cache_read_tokens: i64 = 0,
    cache_write_tokens: i64 = 0,
    avg_tok_per_sec: f64 = 0,
    total_duration_ms: i64 = 0,
    daily: ?[]const UsageDayBucket = null,
    hourly_turns: ?[]const i64 = null,
    weekday_turns: ?[]const i64 = null,
    by_runtime: ?[]const RuntimeUsageStat = null,
    by_model: ?[]const ModelUsageStat = null,
    by_project: ?[]const ProjectUsageStat = null,
};

pub const UsageDayBucket = struct {
    date: String = "",
    turns: i64 = 0,
    total_tokens: i64 = 0,
    input_tokens: i64 = 0,
    output_tokens: i64 = 0,
    cache_read_tokens: i64 = 0,
    cache_write_tokens: i64 = 0,
};

pub const RuntimeUsageStat = struct {
    runtime: String = "",
    threads: i64 = 0,
    turns: i64 = 0,
    total_tokens: i64 = 0,
    input_tokens: i64 = 0,
    output_tokens: i64 = 0,
    cache_read_tokens: i64 = 0,
    cache_write_tokens: i64 = 0,
    avg_tok_per_sec: f64 = 0,
};

pub const ModelUsageStat = struct {
    runtime: String = "",
    model: String = "",
    turns: i64 = 0,
    total_tokens: i64 = 0,
    input_tokens: i64 = 0,
    cache_read_tokens: i64 = 0,
    cache_write_tokens: i64 = 0,
    avg_tok_per_sec: f64 = 0,
};

pub const ProjectUsageStat = struct {
    project_id: String = "",
    threads: i64 = 0,
    turns: i64 = 0,
    total_tokens: i64 = 0,
};

pub const CreateParams = struct {
    ProjectID: String = "",
    Title: String = "",
    Runtime: String = "",
    Model: String = "",
    ProviderID: String = "",
    PermissionMode: String = "",
    Effort: String = "",
    ModelEfforts: ?Map(String) = null,
    ServiceTier: String = "",
    Orchestrator: ?OrchestratorConfig = null,
    WorkspaceMode: String = "",
};

pub const ThreadConfigParams = struct {
    ThreadID: String = "",
    Runtime: ?String = null,
    Model: ?String = null,
    Effort: ?String = null,
    PermissionMode: ?String = null,
    ServiceTier: ?String = null,
    Orchestrator: ?OrchestratorConfig = null,
    ContextWindow: ?ContextWindowSelection = null,
};

pub const ContextWindowSelection = struct {
    Model: String = "",
    Tokens: i64 = 0,
};

pub const RenameThreadParams = struct {
    ThreadID: String = "",
    Title: String = "",
};

pub const ArchiveThreadParams = struct {
    ThreadID: String = "",
    Mode: String = "",
};

pub const ArchiveResult = struct {
    thread: Thread = .{},
    archive_path: String = "",
    archive_digest: String = "",
    archive_bytes: i64 = 0,
    original_raw_bytes: i64 = 0,
    entry_count: i64 = 0,
    frame_count: i64 = 0,
    evicted_native_sessions: ?Map(String) = null,
    pruned_artifacts: i64 = 0,
};

pub const DeleteThreadParams = struct {
    ThreadID: String = "",
};

pub const TextParams = struct {
    WorkspaceToken: ?String = null,
    RunID: String = "",
    ThreadID: String = "",
    Text: String = "",
    AskReply: ?QuestionReply = null,
    Attachments: ?[]const Attachment = null,
    Skills: ?[]const SkillInvocation = null,
    Delegations: ?[]const AgentMention = null,
};

pub const RunParams = struct {
    RunID: String = "",
};

pub const PromoteRunParams = struct {
    RunID: String = "",
    Mode: String = "",
    ActiveRunID: String = "",
};

pub const ReorderQueuedRunsParams = struct {
    ThreadID: String = "",
    RunIDs: []const String = &.{},
};

pub const EditRunParams = struct {
    RunID: String = "",
    ThreadID: String = "",
    Text: String = "",
    Attachments: ?[]const Attachment = null,
};

pub const RuntimeCommandsParams = wire.RuntimeCommandsParams;
pub const SkillCatalogParams = wire.SkillCatalogParams;
pub const SkillCatalog = wire.SkillCatalog;
pub const HistoryParams = wire.HistoryParams;

pub const History = struct {
    CodexBytes: ?u64 = null,
    NativeBytes: ?u64 = null,
    Entries: ?[]const Entry = null,
    HasOlder: bool = false,
    HasNewer: ?bool = null,
    /// Native child pages without renderable rows may still have older data.
    Before: ?i64 = null,
};

pub const ApprovalParams = struct {
    ID: String = "",
    Digest: String = "",
    Decision: String = "",
};

pub const ProjectUpdateParams = struct {
    ProjectID: String = "",
    Name: ?String = null,
    Icon: ?ProjectIcon = null,
    ResetIcon: bool = false,
    Pinned: ?bool = null,
    Archived: ?bool = null,
    DefaultRuntime: ?String = null,
    DefaultModel: ?String = null,
    DefaultEffort: ?String = null,
    DefaultServiceTier: ?String = null,
    ResetModelDefaults: bool = false,
    WorkspaceMode: ?String = null,
};

pub const ProjectRemoveParams = struct {
    ProjectID: String = "",
};

pub const ProviderQuotasParams = struct {
    force: bool = false,
    cached_only: bool = false,
};

pub const ProviderQuotasResult = struct {
    providers: ?Map(ProviderQuotaInfo) = null,
    updated_at: i64 = 0,
};

pub const ProviderQuotaInfo = struct {
    provider_id: String = "",
    provider_name: String = "",
    kind: String = "",
    plan: String = "",
    quota: ?QuotaInfo = null,
    balance: String = "",
    balance_sub: String = "",
    balance_status: String = "",
    @"error": String = "",
    updated_at: i64 = 0,
};

pub const FetchProviderModelsParams = struct {
    provider_id: String = "",
    api: String = "",
    base_url: String = "",
    auth_mode: String = "",
    api_key: String = "",
    headers: ?Map(String) = null,
};

pub const FetchProviderModelsResult = struct {
    models: ?[]const CustomModelEntry = null,
    magpie_version: String = "",
    group_count: i64 = 0,
    @"error": String = "",
};

pub const TestProviderConnectionParams = struct {
    provider_id: String = "",
    api: String = "",
    base_url: String = "",
    auth_mode: String = "",
    api_key: String = "",
    headers: ?Map(String) = null,
    test_model: String = "",
};

pub const TestProviderConnectionResult = struct {
    ok: bool = false,
    latency_ms: i64 = 0,
    model_count: i64 = 0,
    group_count: i64 = 0,
    version: String = "",
    sample_model: String = "",
    @"error": String = "",
};

pub const ProviderFingerprintStartParams = struct {
    provider_id: String = "",
    api: String = "",
    base_url: String = "",
    protocol_urls: ?Map(String) = null,
    auth_mode: String = "",
    api_key: String = "",
    headers: ?Map(String) = null,
    model: String = "",
    native_endpoints: ?[]const String = null,
    effort: String = "",
    service_tier: String = "",
    count: usize = 3,
    strict: bool = false,
    no_stream: bool = false,
};

pub const ProviderFingerprintJobParams = struct {
    job_id: String = "",
};

pub const ProviderFingerprintSample = struct {
    index: usize = 0,
    state: String = "queued",
    count: usize = 0,
    expected_count: usize = 0,
    first_byte_ms: ?i64 = null,
    response_model: String = "",
    @"error": String = "",
};

pub const ProviderFingerprintCandidate = struct {
    model: String = "",
    display_name: String = "",
    family: String = "",
    family_name: String = "",
    score: f64 = 0,
    probability: ?f64 = null,
};

pub const ProviderFingerprintStatus = struct {
    job_id: String = "",
    phase: String = "idle",
    provider_id: String = "",
    model: String = "",
    api: String = "",
    built_at: String = "",
    reference_models: usize = 0,
    downloaded_bytes: u64 = 0,
    total_bytes: u64 = 0,
    samples: ?[]const ProviderFingerprintSample = null,
    decision: String = "",
    prediction: String = "",
    prediction_name: String = "",
    family_prediction: String = "",
    family_prediction_name: String = "",
    ranking_score: ?f64 = null,
    probability: ?f64 = null,
    probability_status: String = "",
    used_outputs: usize = 0,
    evidence_label: String = "",
    evidence_reason: String = "",
    candidates: ?[]const ProviderFingerprintCandidate = null,
    @"error": String = "",

    pub fn isRunning(self: ProviderFingerprintStatus) bool {
        return std.mem.eql(u8, self.phase, "loading_data") or std.mem.eql(u8, self.phase, "sampling");
    }
};

pub const AuthStatusResponse = struct {
    jobs: ?Map(AuthJob) = null,
};

pub const AuthJob = struct {
    exit_code: ?i32 = null,
    runtime: String = "",
    provider: String = "",
    action: String = "",
    state: String = "",
    message: String = "",
    output: String = "",
    auth_url: String = "",
    user_code: String = "",
    account: ?AccountInfo = null,
    started_at: String = "",
    finished_at: String = "",
};

pub const ExtensionsQueryParams = struct {
    worktree: String = "",
    project_path: String = "",
    include_host: bool = false,
};

pub const ExtensionsState = struct {
    settings: ExtensionSettings = .{},
    skills: ?[]const SkillItem = null,
    mcps: ?[]const MCPItem = null,
    plugins: ?[]const PluginItem = null,
    hooks: ?[]const HookItem = null,
    system_skills: ?Map(?[]const AgentCommand) = null,
    host_skills: ?[]const HostSkillCandidate = null,
    host_mcps: ?[]const HostMCPCandidate = null,
    host_plugins: ?[]const HostPluginCandidate = null,
    host_hooks: ?[]const HostHookCandidate = null,
    summaries: ?Map(ExtensionSummary) = null,
    shared_agents_dir: String = "",
    data_dir: String = "",
};

pub const ExtensionSettings = struct {
    version: i64 = 0,
    clean_startup: ?bool = null,
    shared_skill_overrides: ?Map(ExtensionOverride) = null,
    managed_skills: ?[]const ManagedSkill = null,
    shared_mcp_overrides: ?Map(ExtensionOverride) = null,
    mcp_servers: ?[]const MCPServerConfig = null,
    shared_plugin_overrides: ?Map(ExtensionOverride) = null,
    managed_plugins: ?[]const ManagedPlugin = null,
    shared_hook_overrides: ?Map(ExtensionOverride) = null,
    hooks: ?[]const HookConfig = null,
    project_overrides: ?Map(ProjectExtensionOverride) = null,
    project_native_hooks: ?bool = null,
    host_live: ?bool = null,
};

pub const ExtensionOverride = struct {
    disabled: bool = false,
    runtimes: ?[]const String = null,
};

pub const ManagedSkill = struct {
    id: String = "",
    name: String = "",
    description: String = "",
    path: String = "",
    origin: String = "",
    enabled: bool = false,
    runtimes: ?[]const String = null,
};

pub const MCPServerConfig = struct {
    id: String = "",
    name: String = "",
    description: String = "",
    transport: String = "",
    command: String = "",
    args: ?[]const String = null,
    cwd: String = "",
    env: ?Map(String) = null,
    url: String = "",
    headers: ?Map(String) = null,
    bearer_token_env: String = "",
    startup_timeout_sec: i64 = 0,
    tool_timeout_sec: i64 = 0,
    origin: String = "",
    source_path: String = "",
    enabled: bool = false,
    runtimes: ?[]const String = null,
};

pub const ManagedPlugin = struct {
    id: String = "",
    name: String = "",
    version: String = "",
    description: String = "",
    path: String = "",
    source: String = "",
    format: String = "",
    origin: String = "",
    enabled: bool = false,
    runtimes: ?[]const String = null,
};

pub const HookConfig = struct {
    id: String = "",
    name: String = "",
    description: String = "",
    event: String = "",
    matcher: String = "",
    command: String = "",
    script_plugin_id: String = "",
    script_dir: String = "",
    script_handler: String = "",
    cwd: String = "",
    timeout_sec: i64 = 0,
    mode: String = "",
    origin: String = "",
    source_path: String = "",
    enabled: bool = false,
    runtimes: ?[]const String = null,
    project_path: String = "",
};

pub const ProjectExtensionOverride = struct {
    skills: ?Map(bool) = null,
    mcps: ?Map(bool) = null,
    plugins: ?Map(bool) = null,
    hooks: ?Map(bool) = null,
};

pub const SkillItem = struct {
    key: String = "",
    name: String = "",
    description: String = "",
    path: String = "",
    skill_file: String = "",
    origin: String = "",
    plugin_id: String = "",
    enabled: bool = false,
    read_only: bool = false,
    runtimes: ?[]const String = null,
    editable: bool = false,
};

pub const MCPItem = struct {
    key: String = "",
    config: MCPServerConfig = .{},
    plugin_id: String = "",
    read_only: bool = false,
};

pub const PluginItem = struct {
    key: String = "",
    id: String = "",
    name: String = "",
    version: String = "",
    description: String = "",
    path: String = "",
    source: String = "",
    format: String = "",
    origin: String = "",
    enabled: bool = false,
    runtimes: ?[]const String = null,
    skill_names: ?[]const String = null,
    mcp_ids: ?[]const String = null,
    hook_events: ?[]const String = null,
    claude_native_extra: ?[]const String = null,
    pi_native_extra: ?[]const String = null,
    pi_compat: ?PiCompatReport = null,
};

pub const PiCompatReport = struct {
    level: String = "",
    hard_blocked: bool = false,
    summary: String = "",
    summary_zh: String = "",
    inspected: bool = false,
    capabilities: ?[]const String = null,
    required_os: ?[]const String = null,
    required_node: String = "",
    has_postinstall: bool = false,
    issues: ?[]const PiCompatIssue = null,
};

pub const PiCompatIssue = struct {
    code: String = "",
    severity: String = "",
    title: String = "",
    title_zh: String = "",
    detail: String = "",
    detail_zh: String = "",
};

pub const HookItem = struct {
    key: String = "",
    config: HookConfig = .{},
    plugin_id: String = "",
    read_only: bool = false,
};

pub const HostSkillCandidate = struct {
    key: String = "",
    name: String = "",
    description: String = "",
    path: String = "",
    origin: String = "",
    imported: bool = false,
};

pub const HostMCPCandidate = struct {
    key: String = "",
    config: MCPServerConfig = .{},
    imported: bool = false,
    state: String = "",
    state_note: String = "",
};

pub const HostPluginCandidate = struct {
    key: String = "",
    id: String = "",
    name: String = "",
    version: String = "",
    description: String = "",
    path: String = "",
    source: String = "",
    format: String = "",
    origin: String = "",
    skill_count: i64 = 0,
    mcp_count: i64 = 0,
    hook_count: i64 = 0,
    claude_native_extra: ?[]const String = null,
    pi_native_extra: ?[]const String = null,
    imported: bool = false,
    state: String = "",
    state_note: String = "",
};

pub const HostHookCandidate = struct {
    key: String = "",
    config: HookConfig = .{},
    imported: bool = false,
    state: String = "",
    state_note: String = "",
};

pub const ExtensionSummary = struct {
    runtime: String = "",
    clean_startup: bool = false,
    profile_hash: String = "",
    enabled_skill_count: i64 = 0,
    disabled_skill_count: i64 = 0,
    enabled_mcp_count: i64 = 0,
    enabled_plugin_count: i64 = 0,
    enabled_hook_count: i64 = 0,
    system_item_count: i64 = 0,
    isolated_sources: ?[]const String = null,
    active_hooks: ?[]const ActiveHook = null,
    active_mcps: ?[]const ActiveMCP = null,
};

pub const ActiveHook = struct {
    key: String = "",
    name: String = "",
    event: String = "",
    matcher: String = "",
    source: String = "",
    origin: String = "",
    source_path: String = "",
    plugin_id: String = "",
};

pub const ActiveMCP = struct {
    key: String = "",
    id: String = "",
    source: String = "",
    origin: String = "",
    plugin_id: String = "",
};

pub const RelayStatus = struct {
    config: RelayConfig = .{},
    status: String = "",
    host_name: String = "",
    host_fingerprint: String = "",
    connected_count: i64 = 0,
    last_error: String = "",
    peers: ?[]const RelayPeerView = null,
    pairing: RelayPairingView = .{},
    client: RelayClientView = .{},
};

pub const RelayPeerView = struct {
    peer_id: String = "",
    label: String = "",
    mode: String = "",
    created_at: String = "",
    last_seen_at: String = "",
    online: bool = false,
    sas: String = "",
};

pub const RelayPairingView = struct {
    active: bool = false,
    kind: String = "",
    pairing_code: String = "",
    qr_uri: String = "",
    qr_png_base64: String = "",
    expires_at: String = "",
    last_paired_peer: String = "",
    last_paired_sas: String = "",
    @"error": String = "",
};

pub const RelayClientView = struct {
    connected: bool = false,
    host_id: String = "",
    host_name: String = "",
    relay_url: String = "",
    peer_id: String = "",
    sas: String = "",
    rtt_ms: i64 = 0,
    @"error": String = "",
    saved_hosts: ?[]const RelaySavedHost = null,
};

pub const RelaySavedHost = struct {
    id: String = "",
    host_name: String = "",
    relay_url: String = "",
    peer_id: String = "",
    host_fingerprint: String = "",
    mode: String = "",
    created_at: String = "",
    last_connected_at: String = "",
};

pub const SandboxConfigGetParams = struct {
    draft: ?SandboxConfig = null,
};

pub const SandboxCapabilities = struct {
    config: SandboxConfig = .{},
    backends: ?[]const SandboxBackendOption = null,
    policy_preview: String = "",
};

pub const SandboxBackendOption = struct {
    id: String = "",
    name: String = "",
    name_zh: String = "",
    desc: String = "",
    desc_zh: String = "",
    kind: String = "",
    available: bool = false,
    implemented: bool = false,
    path: String = "",
    version: String = "",
    reason: String = "",
    reason_zh: String = "",
};

pub const SandboxTestResult = struct {
    backend: String = "",
    ok: bool = false,
    command: String = "",
    output: String = "",
    @"error": String = "",
    checks: ?[]const String = null,
    duration_ms: i64 = 0,
};

pub const FileParams = struct {
    ThreadID: String = "",
    ProjectID: String = "",
    Path: String = "",
};

pub const File = struct {
    WorkspaceRevision: u64 = 0,
    Path: String = "",
    Text: String = "",
    Digest: String = "",
    Binary: bool = false,
};

pub const FileDiff = struct {
    Path: String = "",
    Before: String = "",
    After: String = "",
    Status: String = "",
    Binary: bool = false,
};

pub const GitBranchesParams = struct {
    ThreadID: String = "",
    ProjectID: String = "",
};

pub const GitBranchesResult = struct {
    dir: String = "",
    current: String = "",
    detached: bool = false,
    commit: String = "",
    branches: ?[]const GitBranchInfo = null,
};

/// A successful Git query owns the answer even for an empty repository
/// or detached HEAD. A saved thread branch describes an earlier snapshot.
pub const GitHead = struct {
    name: String = "",
    detached: bool = false,

    pub fn resolve(current: String, detached: bool, commit: String, branches: []const GitBranchInfo) GitHead {
        const name = std.mem.trim(u8, current, " \t\r\n");
        if (detached) return .{
            .name = if (commit.len > 0) commit[0..@min(commit.len, 7)] else if (name.len > 0) name else "HEAD",
            .detached = true,
        };
        if (name.len > 0) return .{ .name = name };
        for (branches) |br| {
            if (br.current and !br.remote) return .{ .name = br.name };
        }
        return .{};
    }

    pub fn isCurrent(head: GitHead, br: GitBranchInfo) bool {
        return !head.detached and !br.remote and head.name.len != 0 and std.mem.eql(u8, head.name, br.name);
    }
};

pub const GitBranchInfo = struct {
    name: String = "",
    current: bool = false,
    remote: bool = false,
    upstream: String = "",
    commit: String = "",
    worktree: String = "",
};

pub const GitLogParams = struct {
    ThreadID: String = "",
    ProjectID: String = "",
    Dir: String = "",
    Branch: String = "",
    Query: String = "",
    FirstParent: bool = false,
    IncludeBranches: bool = false,
    Limit: i64 = 0,
    Skip: i64 = 0,
};

pub const GitLogResult = struct {
    dir: String = "",
    is_git: bool = false,
    current_branch: String = "",
    head_hash: String = "",
    detached: bool = false,
    upstream: String = "",
    ahead: i64 = 0,
    behind: i64 = 0,
    branch_filter: String = "",
    commits: ?[]const GitCommitInfo = null,
    has_more: bool = false,
    branches: ?[]const GitBranchInfo = null,
};

pub const GitCommitInfo = struct {
    hash: String = "",
    short_hash: String = "",
    parents: ?[]const String = null,
    author_name: String = "",
    author_email: String = "",
    author_unix: i64 = 0,
    subject: String = "",
    refs: ?[]const GitRefInfo = null,
    is_head: bool = false,
};

pub const GitRefInfo = struct {
    name: String = "",
    kind: String = "",
    current: bool = false,
};

pub const GitCommitFile = struct {
    path: String = "",
    old_path: String = "",
    status: String = "",
    added: i64 = 0,
    removed: i64 = 0,
    binary: bool = false,
};

pub const GitCommitDetail = struct {
    hash: String = "",
    short_hash: String = "",
    parents: ?[]const String = null,
    author_name: String = "",
    author_email: String = "",
    author_unix: i64 = 0,
    committer_name: String = "",
    committer_unix: i64 = 0,
    subject: String = "",
    body: String = "",
    refs: ?[]const GitRefInfo = null,
    files: ?[]const GitCommitFile = null,
    total_added: i64 = 0,
    total_removed: i64 = 0,
};

pub const GitActionResult = struct {
    dir: String = "",
    branch: String = "",
    commit: String = "",
    detached: bool = false,
    summary: String = "",
};

pub const BoardQueryParams = struct {
    project_id: String = "",
    repo_override: String = "",
};

pub const BoardState = struct {
    project_id: String = "",
    repo_slug: String = "",
    gh_available: bool = false,
    items: ?[]const BoardItem = null,
    issues: ?[]const GitHubIssue = null,
    dag_url: String = "",
    sync_error: String = "",
};

pub const BoardItem = struct {
    id: String = "",
    project_id: String = "",
    title: String = "",
    description: String = "",
    source: String = "",
    issue_number: i64 = 0,
    issue_url: String = "",
    labels: ?[]const String = null,
    column: String = "",
    assigned_agent: String = "",
    workflow: String = "",
    terminal_block_id: String = "",
    created_at: String = "",
    updated_at: String = "",
};

pub const GitHubIssue = struct {
    number: i64 = 0,
    title: String = "",
    body: String = "",
    state: String = "",
    url: String = "",
    labels: ?[]const String = null,
    updated_at: String = "",
};

pub const DAGStudioParams = struct {
    template_id: String = "",
};

pub const DAGStudioState = struct {
    workflow: DagWorkflow = .{},
    workflows: ?[]const WorkflowMeta = null,
    nodes: ?[]const NodePlugin = null,
};

pub const NodePlugin = struct {
    id: String = "",
    name: String = "",
    version: String = "",
    category: String = "",
    description: String = "",
    inputs: ?[]const String = null,
    outputs: ?[]const String = null,
    properties: ?[]const NodeProperty = null,
    sandbox: NodeSandbox = .{},
    runner: NodeRunner = .{},
    script_name: String = "",
    script_body: String = "",
    extra: ?Map(String) = null,
    builtin: bool = false,
};

pub const NodeRunner = struct {
    kind: String = "",
    runtime: String = "",
    command: ?[]const String = null,
    min_confidence: f64 = 0,
    model: String = "",
    effort: String = "",
};

pub const DagWorkflow = struct {
    id: String = "",
    name: String = "",
    description: String = "",
    properties: ?[]const NodeProperty = null,
    human_timeout_sec: i64 = 0,
    /// Soft timeout of agent nodes (0 = daemon default 1800 s, negative = off).
    agent_soft_timeout_sec: i64 = 0,
    success_ports: ?[]const String = null,
    nodes: ?[]const DAGNode = null,
    edges: ?[]const DAGEdge = null,
};

pub const NodeProperty = struct {
    name: String = "",
    type: String = "",
    label: String = "",
    default: String = "",
};

pub const DAGNode = struct {
    id: String = "",
    plugin_id: String = "",
    x: f64 = 0,
    y: f64 = 0,
    title: String = "",
    kind: String = "",
    runner: String = "",
    sandbox: String = "",
    sandbox_cfg: ?NodeSandbox = null,
    outputs: ?[]const String = null,
    join: String = "",
    max_loops: i64 = 0,
    timeout_sec: i64 = 0,
    agent_soft_timeout_sec: i64 = 0,
    desc: String = "",
    prompt: String = "",
    prop_values: ?Map(String) = null,
    model: String = "",
    effort: String = "",
    extra: ?Map(String) = null,
};

pub const NodeSandbox = struct {
    mode: String = "",
    image: String = "",
    gpu: bool = false,
    dummy_audio: bool = false,
    mounts: ?[]const NodeMount = null,
};

pub const NodeMount = struct {
    path: String = "",
    access: String = "",
};

pub const DAGEdge = struct {
    from: String = "",
    fromPort: String = "",
    to: String = "",
    toPort: String = "",
    label: String = "",
    backEdge: bool = false,
};

pub const WorkflowMeta = struct {
    id: String = "",
    name: String = "",
    builtin: bool = false,
};

pub const AppUpdateAsset = struct {
    name: String = "",
    download_url: String = "",
    size: i64 = 0,
    content_type: String = "",
    sha256: String = "",
};

pub const AppUpdateRelease = struct {
    tag_name: String = "",
    version: String = "",
    name: String = "",
    body: String = "",
    html_url: String = "",
    published_at: String = "",
    prerelease: bool = false,
    asset: ?AppUpdateAsset = null,
};

pub const AppUpdateCheckInfo = struct {
    status: String = "",
    current_version: String = "",
    channel: String = "",
    platform: String = "",
    repo: String = "",
    releases_url: String = "",
    include_prerelease: bool = false,
    update_available: bool = false,
    latest: ?AppUpdateRelease = null,
    checked_at: String = "",
    @"error": String = "",
};

pub const AppUpdateJob = struct {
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

pub const AppUpdateState = struct {
    check: AppUpdateCheckInfo = .{},
    job: AppUpdateJob = .{},
};

pub const ComputerPermissionState = struct {
    platform: String = "",
    required: bool = false,
    status: String = "",
    accessibility: String = "",
    screen_recording: String = "",
    screen_recording_capturable: String = "",
    stale_screen_recording_grant: bool = false,
    attribution: String = "",
    can_grant: bool = false,
    guidance: String = "",
};

pub const ComputerDriverStatus = struct {
    installed: bool = false,
    binary_path: String = "",
    app_bundle_path: String = "",
    version: String = "",
    daemon_running: bool = false,
    daemon_pid: i64 = 0,
    permission_state: ComputerPermissionState = .{},
    @"error": String = "",
    checked_at: String = "",
};

pub const ComputerUpdateInfo = struct {
    current_version: String = "",
    latest_version: String = "",
    update_available: bool = false,
    asset_name: String = "",
    asset_url: String = "",
    checked_at: String = "",
    @"error": String = "",
};

pub const ComputerInstallJob = struct {
    id: String = "",
    cancel_requested: bool = false,
    activating: bool = false,
    action: String = "",
    status: String = "",
    target_version: String = "",
    started_at: String = "",
    finished_at: String = "",
    logs: ?[]const String = null,
    @"error": String = "",
};

pub const ComputerState = struct {
    config: ComputerUseConfig = .{},
    status: ComputerDriverStatus = .{},
    update: ComputerUpdateInfo = .{},
    install: ComputerInstallJob = .{},
};

pub const ProviderOAuthStatus = struct {
    provider_id: String = "",
    connected: bool = false,
    email: String = "",
    account_id: String = "",
    org_id: String = "",
    org_name: String = "",
    server: String = "",
    expires_at: i64 = 0,
    needs_auth: bool = false,
    last_error: String = "",
    state: String = "",
    auth_url: String = "",
    user_code: String = "",
    message: String = "",
    @"error": String = "",

    pub fn isExpired(self: ProviderOAuthStatus) bool {
        if (self.connected) return false;
        if (self.needs_auth) return true;
        return self.last_error.len > 0 and self.email.len > 0;
    }
};

pub const ProviderOAuthStatusResponse = struct {
    providers: ?Map(ProviderOAuthStatus) = null,
};

pub const InstallOption = struct {
    id: String = "",
    label: String = "",
    available: bool = false,
    recommended: bool = false,
};

pub const InstallJob = wire.RuntimeInstallJob;
pub const RuntimeAuthStatusParams = wire.RuntimeAuthStatusParams;

pub const InstallStatusResponse = struct {
    jobs: ?Map(InstallJob) = null,
    options: ?Map(?[]const InstallOption) = null,
};

pub const Finding = struct {
    file: String = "",
    line: i64 = 0,
    issue: String = "",
};

pub const Verdict = struct {
    decision: String = "",
    findings: ?[]const Finding = null,
};

pub const Review = struct {
    ID: String = "",
    TaskID: String = "",
    SnapshotID: String = "",
    EvidenceID: String = "",
    ArtifactID: String = "",
    Attempt: i64 = 0,
    Verdict: Verdict = .{},
    CreatedAt: String = "",
    Stale: bool = false,
};

pub const GitHubCheck = struct {
    Name: String = "",
    Workflow: String = "",
    Status: String = "",
    Conclusion: String = "",
    DetailsURL: String = "",
    RunID: String = "",
    Summary: String = "",
    StartedAt: String = "",
    CompletedAt: String = "",
};

pub const GitHubLabel = struct {
    Name: String = "",
    Color: String = "",
};

pub const GitHubReaction = struct {
    Content: String = "",
    Count: i64 = 0,
};

pub const GitHubComment = struct {
    ID: String = "",
    Author: String = "",
    Body: String = "",
    CreatedAt: String = "",
    UpdatedAt: String = "",
    URL: String = "",
    AuthorAssociation: String = "",
    Reactions: ?[]const GitHubReaction = null,
};

pub const GitHubReview = struct {
    ID: String = "",
    Author: String = "",
    State: String = "",
    Body: String = "",
    SubmittedAt: String = "",
    URL: String = "",
};

pub const GitHubReviewThread = struct {
    ID: String = "",
    Path: String = "",
    Line: i64 = 0,
    OriginalLine: i64 = 0,
    DiffHunk: String = "",
    IsResolved: bool = false,
    IsOutdated: bool = false,
    Comments: ?[]const GitHubComment = null,
};

pub const GitHubPRFile = struct {
    Path: String = "",
    Additions: i64 = 0,
    Deletions: i64 = 0,
    Status: String = "",
};

pub const GitHubPRSummary = struct {
    Number: i64 = 0,
    Title: String = "",
    State: String = "",
    IsDraft: bool = false,
    Author: String = "",
    HeadRef: String = "",
    BaseRef: String = "",
    URL: String = "",
    CreatedAt: String = "",
    UpdatedAt: String = "",
    Additions: i64 = 0,
    Deletions: i64 = 0,
    ChangedFiles: i64 = 0,
    CommentsCount: i64 = 0,
    ReviewDecision: String = "",
    Mergeable: String = "",
    MergeStateStatus: String = "",
    Labels: ?[]const String = null,
    CheckSummary: String = "",
    CheckPassCount: i64 = 0,
    CheckFailCount: i64 = 0,
    CheckPendingCount: i64 = 0,
    IsCurrentBranch: bool = false,
};

pub const GitHubPRDetail = struct {
    Number: i64 = 0,
    Title: String = "",
    State: String = "",
    IsDraft: bool = false,
    Author: String = "",
    HeadRef: String = "",
    BaseRef: String = "",
    URL: String = "",
    CreatedAt: String = "",
    UpdatedAt: String = "",
    Additions: i64 = 0,
    Deletions: i64 = 0,
    ChangedFiles: i64 = 0,
    CommentsCount: i64 = 0,
    ReviewDecision: String = "",
    Mergeable: String = "",
    MergeStateStatus: String = "",
    Labels: ?[]const String = null,
    CheckSummary: String = "",
    CheckPassCount: i64 = 0,
    CheckFailCount: i64 = 0,
    CheckPendingCount: i64 = 0,
    IsCurrentBranch: bool = false,
    RepoSlug: String = "",
    CurrentBranch: String = "",
    Body: String = "",
    Reviewers: ?[]const String = null,
    Checks: ?[]const GitHubCheck = null,
    Files: ?[]const GitHubPRFile = null,
    Comments: ?[]const GitHubComment = null,
    Reviews: ?[]const GitHubReview = null,
    ReviewThreads: ?[]const GitHubReviewThread = null,
};

pub const GitHubCheckLogResult = struct {
    Name: String = "",
    CheckName: String = "",
    RunID: String = "",
    Log: String = "",
    Truncated: bool = false,
    Error: String = "",
};

pub const DAGRunRecord = struct {
    id: String = "",
    kind: String = "",
    workflow_id: String = "",
    workflow_name: String = "",
    project_id: String = "",
    cwd: String = "",
    goal: String = "",
    props_json: String = "",
    snapshot_json: String = "",
    state: String = "",
    terminal_ports_json: String = "",
    summary: String = "",
    run_dir: String = "",
    caller_kind: String = "",
    caller_pane_id: String = "",
    caller_thread_id: String = "",
    parent_run_id: String = "",
    human_timeout_sec: i64 = 0,
    @"error": String = "",
    created_at: i64 = 0,
    updated_at: i64 = 0,
    ended_at: ?i64 = null,
    /// A pending possible_timeout of the run (dag.run.list only; no hint).
    attention: ?DAGRunAttention = null,
};

pub const DAGNodeStateRecord = struct {
    dag_run_id: String = "",
    node_id: String = "",
    state: String = "",
    attempts: i64 = 0,
    iterations: i64 = 0,
    last_ports_json: String = "",
    last_summary: String = "",
    last_run_id: String = "",
    last_output_rel: String = "",
    blocked_since: ?i64 = null,
    notified_at: ?i64 = null,
    updated_at: i64 = 0,
};

pub const DAGNodeAttemptRecord = struct {
    dag_run_id: String = "",
    node_id: String = "",
    attempt: i64 = 0,
    iteration: i64 = 0,
    thread_id: String = "",
    run_id: String = "",
    state: String = "",
    selected_ports_json: String = "",
    summary: String = "",
    output_rel: String = "",
    artifacts_json: String = "",
    @"error": String = "",
    started_at: i64 = 0,
    ended_at: ?i64 = null,
    duration_ms: i64 = 0,
};

/// A pending question from the daemon: an agent node ran past its soft timeout.
pub const DAGRunAttention = struct {
    kind: String = "",
    node_id: String = "",
    attempt: i64 = 0,
    elapsed_sec: i64 = 0,
    soft_timeout_sec: i64 = 0,
    hint: String = "",
};

pub const DAGRunSnapshot = struct {
    attention: ?DAGRunAttention = null,
    run: DAGRunRecord = .{},
    nodes: ?[]const DAGNodeStateRecord = null,
    attempts: ?[]const DAGNodeAttemptRecord = null,
};

pub const DAGRunListResult = struct {
    runs: ?[]const DAGRunRecord = null,
};

test "provider fingerprint protocol structs decode canonical RPC shapes" {
    const t = std.testing;
    const raw =
        \\{"start":{"provider_id":"custom-openai","api":"openai-responses","base_url":"https://api.example.com/v1","model":"gpt-5.4","count":3},
        \\ "job":{"job_id":"fp_0123456789abcdef"},
        \\ "status":{"job_id":"fp_0123456789abcdef","phase":"done","provider_id":"custom-openai","model":"gpt-5.4","api":"responses","reference_models":90,
        \\  "samples":[{"index":0,"state":"complete","count":304,"expected_count":304,"first_byte_ms":412,"response_model":"gpt-5.4"}],
        \\  "decision":"scored","prediction":"gpt-5.4","prediction_name":"gpt-5.4","family_prediction":"gpt","family_prediction_name":"GPT",
        \\  "ranking_score":3.412,"probability":0.942,"probability_status":"reference_calibrated","used_outputs":3,
        \\  "candidates":[{"model":"gpt-5.4","display_name":"gpt-5.4","family":"gpt","family_name":"GPT","score":3.412,"probability":0.942}]}}
    ;
    const Fixture = struct {
        start: ProviderFingerprintStartParams,
        job: ProviderFingerprintJobParams,
        status: ProviderFingerprintStatus,
    };
    const parsed = try parse(Fixture, t.allocator, raw);
    defer parsed.deinit();
    try t.expectEqualStrings("gpt-5.4", parsed.value.start.model);
    try t.expectEqualStrings("fp_0123456789abcdef", parsed.value.job.job_id);
    try t.expect(!parsed.value.status.isRunning());
    try t.expectEqual(@as(usize, 90), parsed.value.status.reference_models);
    try t.expectEqual(@as(usize, 1), parsed.value.status.samples.?.len);
    try t.expectEqual(@as(usize, 1), parsed.value.status.candidates.?.len);
}
