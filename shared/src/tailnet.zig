//! Local Kephal remote access contract. Device IDs are stable Tailscale IDs
//! or LAN application IDs. A peer ID identifies
//! one pairing, including its transport and both application node IDs.
const std = @import("std");
const Str = []const u8;

pub const Mode = enum { system, embedded, lan };
pub const lan_port = 48173;
pub const default_port = 48172;

/// Large reads extend only while their own response is progressing. Keep
/// the local IPC deadline outside the entire remote retry budget.
pub const read_idle_ms: u32 = 12_000;
pub const read_limit_ms: u32 = 120_000;
pub const read_ipc_ms: u32 = read_limit_ms + 5000;

pub fn bulkRead(method: Str) bool {
    inline for (.{ "sync", "snapshot", "events", "history" }) |name|
        if (std.mem.eql(u8, method, name)) return true;
    return false;
}

pub const Methods = struct {
    pub const status = "tailnet.status";
    pub const config = "tailnet.config";
    pub const login = "tailnet.login";
    pub const logout = "tailnet.logout";
    pub const match = "tailnet.match";
    pub const invite = "tailnet.invite";
    pub const pair = "tailnet.pair";
    pub const revoke = "tailnet.revoke";
    pub const call = "tailnet.call";
    pub const enqueue = "tailnet.enqueue";
    pub const outbox = "tailnet.outbox";
};

pub const StatusParams = struct { include_login: bool = false, discover: bool = false };
pub const MatchParams = struct {
    mode: Mode,
    device_id: Str,
    node_id: Str,
    action: enum { request, allow, deny, cancel } = .request,
    request_id: Str = "",
};
pub const Match = struct {
    mode: Mode,
    device_id: Str,
    node_id: Str,
    name: Str,
    request_id: Str,
    verification: Str,
    outgoing: bool,
    expires: i64,
    denied: bool = false,
};
pub const Config = struct {
    mode: Mode,
    enabled: bool,
    /// First-use discovery enables LAN and system Tailscale in a single save.
    include_system: bool = false,
    /// Other options apply only to the selected transport.
    port: ?u16 = null,
    hostname: ?Str = null,
    direct: ?bool = null,
};
pub const InviteParams = struct {
    mode: Mode,
    device_id: Str,
    thread_id: Str = "",
    all_threads: bool = false,
    control: bool = false,
    approve: bool = false,

    pub fn validScope(p: InviteParams) bool {
        if (p.all_threads) return p.thread_id.len == 0;
        return std.mem.trim(u8, p.thread_id, " \t\r\n").len != 0 and p.thread_id.len <= 240 and
            std.mem.indexOfScalar(u8, p.thread_id, 0) == null;
    }
};
pub const Invite = struct { peer_id: Str = "", code: Str = "", expires: i64 = 0 };
pub const PairParams = struct { mode: Mode, code: Str };
pub const RevokeParams = struct { peer_id: Str };

pub const Device = struct {
    /// Present only after a recent Kephal discovery response.
    node_id: Str = "",
    id: Str = "",
    name: Str = "",
    ipv4: Str = "",
    ipv6: Str = "",
    online: ?bool = null,
    usable: bool = false,
    path: Str = "unknown",
};
pub const Network = struct {
    mode: Mode = .system,
    enabled: bool = false,
    state: Str = "disabled",
    port: u16 = default_port,
    hostname: Str = "",
    direct: bool = true,
    local_id: Str = "",
    name: Str = "",
    domain: Str = "",
    ipv4: Str = "",
    ipv6: Str = "",
    login_url: Str = "",
    last_error: Str = "",
    home_derp: u16 = 0,
    relay_connected: bool = false,
    peers: []const Device = &.{},
};
pub const Peer = struct {
    peer_id: Str = "",
    mode: Mode = .system,
    node_id: Str = "",
    device_id: Str = "",
    name: Str = "",
    /// For an outgoing record the peer is a host. For an incoming record
    /// this machine is the host and owns the permissions below.
    outgoing: bool = false,
    pending: bool = false,
    expires: i64 = 0,
    thread_id: Str = "",
    control: bool = false,
    approve: bool = false,
};
pub const Status = struct {
    node_id: Str = "",
    networks: []const Network = &.{},
    peers: []const Peer = &.{},
    matches: []const Match = &.{},
    last_error: Str = "",

    /// Pairings survive a disabled network, and discovery may have no peers yet.
    pub fn anyNetworkEnabled(self: Status) bool {
        for (self.networks) |n| if (n.enabled) return true;
        return false;
    }
};
pub const Call = struct {
    peer_id: Str,
    method: Str,
    command_id: Str = "",
    params: std.json.Value = .null,
};

/// Local-only, durable delivery of ordinary messages. No other mutation can
/// be queued. Responses identify the exact grant, thread and command.
pub const EnqueueParams = struct {
    peer_id: Str,
    thread_id: Str,
    command_id: Str,
    text: Str,
};
pub const OutboxParams = struct {
    peer_id: Str,
    thread_id: Str,
    command_id: Str = "",
    action: enum { list, retry, cancel, dismiss } = .list,
};
pub const Delivery = struct {
    peer_id: Str,
    thread_id: Str,
    command_id: Str,
    state: State,
    created_ms: i64,
    expires_ms: i64,
    retry_at_ms: i64 = 0,
    attempts: u32 = 0,
    uncertain: bool = false,
    text: Str = "",
    run_id: Str = "",
    detail: Str = "",

    pub const State = enum { queued, sending, confirming, checking, accepted, failed, expired, canceled, unknown };
    pub fn pending(row: Delivery) bool {
        return switch (row.state) {
            .queued, .sending, .confirming, .checking => true,
            else => false,
        };
    }
    pub fn cancelable(row: Delivery) bool {
        return row.state == .queued and !row.uncertain;
    }
};
pub const Outbox = struct {
    peer_id: Str,
    thread_id: Str,
    items: []const Delivery = &.{},
};

/// Remote reads deliberately project a smaller schema than local snapshots.
/// Do not add credentials, provider settings, worktrees, drafts or local paths.
pub const Conversation = struct {
    ID: Str = "",
    ProjectID: Str = "",
    Title: Str = "",
    Runtime: Str = "",
    Model: Str = "",
    Effort: Str = "",
    Branch: Str = "",
    PermissionMode: Str = "",
    ServiceTier: Str = "",
    ActiveRunID: Str = "",
    ActiveState: Str = "",
    ActiveSince: Str = "",
    Archived: bool = false,
    LastActiveAt: Str = "",
    Epoch: i64 = 0,
};
pub const Project = struct { ID: Str = "", Name: Str = "", Branch: Str = "", Pinned: bool = false, Archived: bool = false };
pub const Message = struct {
    ID: Str = "",
    ThreadID: Str = "",
    RunID: Str = "",
    Seq: i64 = 0,
    Runtime: Str = "",
    ExitCode: ?i64 = null,
    Kind: Str = "",
    Phase: ?Str = null,
    Title: Str = "",
    Status: Str = "",
    Text: Str = "",
    At: Str = "",
    StartedAt: Str = "",
    EndedAt: Str = "",
    OutputHead: Str = "",
    OutputTail: Str = "",
    DetailDeferred: ?bool = null,
};
pub const Run = struct {
    ID: Str = "",
    ThreadID: Str = "",
    State: Str = "",
    Runtime: Str = "",
    Kind: Str = "",
    StartedAt: Str = "",
    Input: Str = "",
    Ordinal: i64 = 0,
    Epoch: i64 = 0,
    CreatedAt: Str = "",
    FinishedAt: Str = "",
    Error: Str = "",
};
pub const Approval = struct {
    ID: Str = "",
    ThreadID: Str = "",
    RunID: Str = "",
    State: Str = "",
    Kind: Str = "",
    Title: Str = "",
    Detail: Str = "",
    At: Str = "",
    Method: Str = "",
    Summary: Str = "",
    Digest: Str = "",
    ExpiresAt: Str = "",
    Reviewable: bool = false,
};
/// Only advertise a base after receiving StateID from a capable host. The
/// optional tail proof lets a growing message travel as a suffix. Bytes are
/// UTF-8 bytes, the hash is over the exact original bytes, before escaping.
pub const TextPrefix = struct {
    ID: Str,
    Bytes: u32,
    SHA256: Str,

    pub const minimum = 1024;
    pub fn digest(data: Str) [64]u8 {
        var sum: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(data, &sum, .{});
        return std.fmt.bytesToHex(sum, .lower);
    }

    pub fn matches(prefix: TextPrefix, item: Message) bool {
        if (prefix.Bytes < minimum or prefix.Bytes > item.Text.len or prefix.ID.len == 0 or
            !std.mem.eql(u8, prefix.ID, item.ID) or prefix.SHA256.len != 64) return false;
        if (prefix.Bytes < item.Text.len and item.Text[prefix.Bytes] & 0xc0 == 0x80) return false;
        return std.mem.eql(u8, &digest(item.Text[0..prefix.Bytes]), prefix.SHA256);
    }
};
pub const SyncBase = struct { StateID: Str, Tail: ?TextPrefix = null };
pub const SyncParams = struct {
    ThreadID: Str = "",
    /// A cutoff belongs to this exact host, device grant and selected thread.
    Cursor: i64 = 0,
    CursorThreadID: Str = "",
    CursorNodeID: Str = "",
    CursorPeerID: Str = "",
    WaitMillis: i64 = 0,
    Reuse: ?SyncBase = null,
};
pub const Snapshot = struct {
    NodeID: Str = "",
    PeerID: Str = "",
    ThreadID: Str = "",
    CutoffSeq: i64 = 0,
    Unchanged: bool = false,
    TimelineDelta: bool = false,
    /// SameState covers Projects, Threads, Runs and Approvals only.
    StateID: Str = "",
    SameState: bool = false,
    AppendTo: ?TextPrefix = null,
    HasOlder: bool = false,
    Projects: []const Project = &.{},
    Threads: []const Conversation = &.{},
    Timeline: []const Message = &.{},
    Runs: []const Run = &.{},
    Approvals: []const Approval = &.{},
};
pub const History = struct {
    NodeID: Str = "",
    PeerID: Str = "",
    ThreadID: Str = "",
    Entries: []const Message = &.{},
    HasOlder: bool = false,
    HasNewer: bool = false,
};
pub const HistoryParams = struct { ThreadID: Str, Before: i64 = 0, Limit: i64 = 80 };
/// Use only a project already registered by the host. Runtime, workspace
/// and permission defaults are resolved on that machine.
pub const CreateParams = struct { ProjectID: Str, Text: Str };
pub const RunParams = struct { ThreadID: Str, Text: Str = "", RunID: Str = "" };
pub const Decision = struct { ThreadID: Str, ID: Str, Digest: Str, Decision: Str };
pub const ReceiptParams = struct { CommandID: Str };
pub const Receipt = struct {
    command_id: Str = "",
    method: Str = "",
    state: Str = "missing",
    thread_id: Str = "",
    run_id: Str = "",
    detail: Str = "",
};
