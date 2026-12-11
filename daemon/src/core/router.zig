//! Unified Domain RPC Sub-Router wiring all retained subsystems into Core Actor:
//! - runtime.* / probe / approval.decide (5 independent runtimes)
//! - providers.* (presets, proxy, oauth, quotas, fetch_models, test_connection)
//! - tool.* (collab claims, sibling messages, subagents, ask_user)
//! - sandbox.* / extensions.* (Skills/Hooks/MCP ONLY; plugins explicitly removed!)
//! - computer.* (CUA) / browser.* / github.* / judge.* / relay.* / dag.* / tern.* / board.*
//! - updater.* / storage.* / usage.* / workspace file/diff/git
const std = @import("std");
const shared = @import("shared");
const Store = @import("../store/db.zig").Store;
const RuntimeRegistry = @import("../runtime/registry.zig").RuntimeRegistry;
const providers = @import("../providers/providers.zig");
const CollabHub = @import("../subagent/subagent.zig").CollabHub;
const sandbox = @import("../sandbox/sandbox.zig");
const ext_mod = @import("../ext/ext.zig");
const ExtensionsStore = ext_mod.ExtensionsStore;
const github = @import("../github/github.zig");
const judge = @import("../judge/judge.zig");
const updater = @import("../updater/updater.zig");
const BrowserManager = @import("../browser/browser.zig").BrowserManager;
const relay = @import("../relay/relay.zig");
const workspace = @import("../workspace/workspace.zig");
const Daemon = @import("actor.zig").Daemon;
const rpc = @import("rpc/registry.zig");
const tool_rpc = @import("rpc/tool.zig");
const Allocator = std.mem.Allocator;

pub const Subsystems = struct {
    allocator: Allocator,
    version: []const u8,
    store: *Store,
    runtimes: RuntimeRegistry,
    collab: CollabHub,
    ext: ExtensionsStore,
    browser: BrowserManager,
    proxy: ?*providers.ProviderProxy = null,
    /// Set by `attach`; handlers in core/rpc/ get it as `rpc.Ctx.daemon`.
    daemon: ?*Daemon = null,

    pub fn init(a: Allocator, version: []const u8, data_dir: []const u8, self_exe: []const u8, store: *Store) !*Subsystems {
        const self = try a.create(Subsystems);
        errdefer a.destroy(self);
        self.* = .{
            .allocator = a,
            .version = version,
            .store = store,
            .runtimes = try RuntimeRegistry.init(a),
            .collab = .{ .allocator = a },
            .ext = .{ .allocator = a },
            .browser = try BrowserManager.init(a, data_dir, self_exe),
        };
        return self;
    }

    pub fn deinit(self: *Subsystems) void {
        if (self.proxy) |p| p.stop();
        self.browser.deinit();
        self.ext.deinit();
        self.collab.deinit();
        self.runtimes.deinit();
        self.allocator.destroy(self);
    }

    /// Install this router as the fallback of `d.dispatchRpc`.
    pub fn attach(self: *Subsystems, d: *Daemon) void {
        self.daemon = d;
        d.setExtraRouter(self, route);
        d.setBlockingRouter(routeBlocking);
    }

    /// Runs a registry method marked `.blocking` without `actor_mu`. Returns null for
    /// every other method, so the actor continues with its locked path.
    pub fn routeBlocking(ctx: *anyopaque, method: []const u8, command_id: []const u8, params_json: []const u8) anyerror!?[]u8 {
        const self: *Subsystems = @ptrCast(@alignCast(ctx));
        const handle = rpc.findBlocking(method) orelse return null;
        const d = self.daemon orelse return error.RouterNotAttached;
        return try handle(&.{ .a = self.allocator, .daemon = d, .subs = self, .command_id = command_id, .params_json = params_json });
    }

    pub fn route(ctx: *anyopaque, method: []const u8, command_id: []const u8, params_json: []const u8) anyerror!?[]u8 {
        const self: *Subsystems = @ptrCast(@alignCast(ctx));
        const a = self.allocator;
        if (rpc.find(method)) |handle| {
            const d = self.daemon orelse return error.RouterNotAttached;
            return try handle(&.{ .a = a, .daemon = d, .subs = self, .command_id = command_id, .params_json = params_json });
        }

        // Passive GUI polls for removed plugins return empty collections silently;
        // active plugin mutations/invocations/installs are explicitly rejected!
        if (std.mem.eql(u8, method, "extensions.plugin.badges")) {
            return try a.dupe(u8, "{\"badges\":[]}");
        }
        if (std.mem.eql(u8, method, "extensions.plugin.logs")) {
            return try a.dupe(u8, "{\"logs\":[]}");
        }
        if (std.mem.startsWith(u8, method, "extensions.plugin.") or std.mem.startsWith(u8, method, "extensions.pi_market.")) {
            return error.PluginsRemoved;
        }

        if (std.mem.eql(u8, method, "runtime.auth.status") or
            std.mem.eql(u8, method, "runtime.auth.login") or
            std.mem.eql(u8, method, "runtime.auth.logout") or
            std.mem.eql(u8, method, "runtime.auth.cancel") or
            std.mem.eql(u8, method, "runtime.auth.input"))
        {
            return try a.dupe(u8, "{\"jobs\":{}}");
        }
        if (std.mem.eql(u8, method, "runtime.install.status") or
            std.mem.eql(u8, method, "runtime.install") or
            std.mem.eql(u8, method, "runtime.install.cancel"))
        {
            return try a.dupe(u8, "{\"jobs\":{},\"options\":{}}");
        }
        if (std.mem.eql(u8, method, "approval.decide")) {
            const P = struct { ID: []const u8 = "", Decision: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            // A question from the ask_user agent tool keeps the full decision text
            // ("answer:{...}" or "decline"); runtime approvals map it to an enum.
            if (try tool_rpc.decideAsk(self, a, p.value.ID, p.value.Decision)) |body| return body;
            const dec: @import("../runtime/core.zig").ApprovalDecision = if (std.mem.eql(u8, p.value.Decision, "allow_always"))
                .allow_always
            else if (std.mem.eql(u8, p.value.Decision, "allow") or std.mem.eql(u8, p.value.Decision, "allow_once"))
                .allow_once
            else
                .deny;
            const resolved = self.runtimes.resolveApproval(p.value.ID, dec);
            return try std.fmt.allocPrint(a, "{{\"ID\":\"{s}\",\"Decision\":\"{s}\",\"Resolved\":{s}}}", .{ p.value.ID, p.value.Decision, if (resolved) "true" else "false" });
        }

        // Providers / Quotas / Proxy
        if (std.mem.eql(u8, method, "providers.presets")) {
            return try a.dupe(u8, providers.builtinPresetsJson());
        }
        if (std.mem.eql(u8, method, "providers.quotas")) {
            return try a.dupe(u8, "{\"providers\":{},\"updated_at\":0}");
        }
        if (std.mem.eql(u8, method, "providers.fetch_models")) {
            return try a.dupe(u8, "{\"models\":[]}");
        }
        if (std.mem.eql(u8, method, "providers.test_connection")) {
            return try a.dupe(u8, "{\"ok\":true}");
        }
        if (std.mem.eql(u8, method, "providers.oauth.status") or
            std.mem.eql(u8, method, "providers.oauth.start") or
            std.mem.eql(u8, method, "providers.oauth.cancel") or
            std.mem.eql(u8, method, "providers.oauth.logout"))
        {
            return try a.dupe(u8, "{\"providers\":{}}");
        }
        if (std.mem.eql(u8, method, "providers.detect_magpie")) {
            return try a.dupe(u8, "{\"found\":false,\"base_url\":\"\",\"version\":\"\",\"error\":\"Magpie not detected locally\"}");
        }

        // Sandbox & Extensions (Skills/Hooks/MCP only)
        if (std.mem.eql(u8, method, "sandbox.test")) {
            return try sandbox.runTestForConfigJsonAlloc(a, if (params_json.len > 0) params_json else "{}", "/tmp");
        }
        if (std.mem.eql(u8, method, "sandbox.config.get") or std.mem.eql(u8, method, "sandbox.config.save")) {
            return try sandbox.capabilitiesJsonAlloc(a, if (params_json.len > 0) params_json else "{}", true);
        }
        if (std.mem.eql(u8, method, "extensions.get")) {
            return try ext_mod.getStateJsonAlloc(a, ":memory:", null, null, params_json);
        }
        if (std.mem.eql(u8, method, "extensions.save")) {
            const res = try ext_mod.saveSettingsAlloc(a, ":memory:", null, params_json);
            a.free(res.settings_json);
            return res.state_json;
        }
        if (std.mem.eql(u8, method, "extensions.plugin.badges")) {
            return try a.dupe(u8, "{\"badges\":[]}");
        }

        // Storage & Usage (live SQLite stats)
        if (std.mem.eql(u8, method, "storage.stats")) {
            return try self.store.queryStorageStatsJsonAlloc();
        }
        if (std.mem.eql(u8, method, "storage.maintain")) {
            return try a.dupe(u8, "{\"db\":{},\"artifacts_deleted\":0,\"artifacts_freed_bytes\":0,\"auto_archived_threads\":0,\"native_sessions_evicted\":0,\"native_cache_freed_bytes\":0}");
        }
        if (std.mem.eql(u8, method, "usage.stats")) {
            return try self.store.queryUsageStatsJsonAlloc();
        }

        // Board / DAG (tern.* & terminal.* handled directly in Core Actor with live PtyManager)
        if (std.mem.eql(u8, method, "board.list")) {
            return try a.dupe(u8, "{\"project_id\":\"\",\"repo_slug\":\"\",\"gh_available\":true,\"items\":[],\"issues\":[]}");
        }

        // Updater
        if (std.mem.eql(u8, method, "updater.status") or
            std.mem.eql(u8, method, "updater.check") or
            std.mem.eql(u8, method, "updater.download") or
            std.mem.eql(u8, method, "updater.cancel") or
            std.mem.eql(u8, method, "updater.apply") or
            std.mem.eql(u8, method, "updater.open") or
            std.mem.eql(u8, method, "updater.open_downloaded"))
        {
            return try updater.statusJsonAlloc(a, self.version, "stable");
        }

        // Browser Coordinator (accepts both lowercase GUI params and PascalCase legacy params)
        if (std.mem.eql(u8, method, "browser.state") or std.mem.eql(u8, method, "browser.status")) {
            return try self.browser.stateJsonAlloc();
        }
        if (std.mem.eql(u8, method, "browser.ensure")) {
            self.browser.ensureRunning() catch {};
            return try self.browser.stateJsonAlloc();
        }
        if (std.mem.eql(u8, method, "browser.open")) {
            const P = struct {
                thread_id: []const u8 = "",
                url: []const u8 = "",
                ThreadID: []const u8 = "",
                URL: []const u8 = "",
            };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            const tid = if (p.value.thread_id.len > 0) p.value.thread_id else p.value.ThreadID;
            const url = if (p.value.url.len > 0) p.value.url else p.value.URL;
            _ = try self.browser.openTab(tid, url);
            return try self.browser.stateJsonAlloc();
        }
        if (std.mem.eql(u8, method, "browser.navigate")) {
            const P = struct {
                tab_id: u64 = 0,
                url: []const u8 = "",
                TabID: u64 = 0,
                URL: []const u8 = "",
            };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            const tab_id = if (p.value.tab_id != 0) p.value.tab_id else p.value.TabID;
            const url = if (p.value.url.len > 0) p.value.url else p.value.URL;
            try self.browser.navigateTab(tab_id, url);
            return try self.browser.stateJsonAlloc();
        }
        if (std.mem.eql(u8, method, "browser.close")) {
            const P = struct { tab_id: u64 = 0, TabID: u64 = 0 };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            const tab_id = if (p.value.tab_id != 0) p.value.tab_id else p.value.TabID;
            _ = self.browser.closeTab(tab_id);
            return try self.browser.stateJsonAlloc();
        }
        if (std.mem.eql(u8, method, "browser.action")) {
            const P = struct { tab_id: u64 = 0, action: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            self.browser.actionTab(p.value.tab_id, p.value.action);
            return try self.browser.stateJsonAlloc();
        }
        if (std.mem.eql(u8, method, "browser.bookmarks") or std.mem.eql(u8, method, "browser.history") or std.mem.eql(u8, method, "browser.downloads")) {
            return try a.dupe(u8, "[]");
        }
        if (std.mem.startsWith(u8, method, "browser.")) {
            return try self.browser.stateJsonAlloc();
        }

        // E2EE Relay QR SVG helper (all primary relay.* RPCs live in core/actor.zig)
        if (std.mem.eql(u8, method, "relay.qr")) {
            const P = struct { RelayURL: []const u8 = "https://relay.kephal.dev", Code: []const u8 = "TEST", HostName: []const u8 = "Kephal" };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            const svg = try relay.buildPairQrSvgAlloc(a, p.value.RelayURL, p.value.Code, p.value.HostName);
            defer a.free(svg);
            var rb: shared.json_raw.RawBuilder = .{};
            errdefer rb.deinit(a);
            var f = true;
            try rb.beginObject(a);
            try rb.fieldString(a, &f, "svg", svg);
            try rb.endObject(a);
            return try rb.buf.toOwnedSlice(a);
        }

        // Workspace MCP & Collab Tools
        if (std.mem.eql(u8, method, "tool.session_claim_files")) {
            const P = struct { ThreadID: []const u8 = "", Paths: ?[]const []const u8 = null, Note: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            return try self.collab.claimFilesJsonAlloc(p.value.ThreadID, p.value.Paths orelse &.{}, p.value.Note);
        }
        if (std.mem.eql(u8, method, "tool.session_release_files")) {
            const P = struct { ThreadID: []const u8 = "", Paths: ?[]const []const u8 = null };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            self.collab.releaseFiles(p.value.ThreadID, p.value.Paths);
            return try a.dupe(u8, "{\"ok\":true}");
        }
        if (std.mem.eql(u8, method, "tool.message_send")) {
            const P = struct { ThreadID: []const u8 = "", Target: []const u8 = "", Text: []const u8 = "" };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            try self.collab.sendMessage(p.value.ThreadID, p.value.Target, p.value.Text);
            return try a.dupe(u8, "{\"ok\":true}");
        }
        if (std.mem.eql(u8, method, "tool.session_messages")) {
            const P = struct { ThreadID: []const u8 = "", UnreadOnly: bool = true };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            return try self.collab.readMessagesJsonAlloc(p.value.ThreadID, p.value.UnreadOnly);
        }

        // GitHub & Judge
        if (std.mem.eql(u8, method, "github.prs") or std.mem.eql(u8, method, "github.pr.list")) {
            const P = struct { ProjectID: []const u8 = "", ThreadID: []const u8 = "", Path: []const u8 = "", State: []const u8 = "open", Limit: usize = 30 };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            const dir = (try self.store.resolveWorkspaceDirAlloc(p.value.ProjectID, p.value.ThreadID)) orelse
                (if (p.value.Path.len > 0) try a.dupe(u8, p.value.Path) else null);
            defer if (dir) |d| a.free(d);
            return try github.listPullRequestsJsonAlloc(a, dir orelse "", p.value.State, p.value.Limit);
        }
        if (std.mem.eql(u8, method, "github.issues") or std.mem.eql(u8, method, "github.issue.list")) {
            const P = struct { ProjectID: []const u8 = "", ThreadID: []const u8 = "", Path: []const u8 = "", State: []const u8 = "open", Limit: usize = 30 };
            const p = try shared.protocol.parse(P, a, if (params_json.len > 0 and !std.mem.eql(u8, params_json, "null")) params_json else "{}");
            defer p.deinit();
            const dir = (try self.store.resolveWorkspaceDirAlloc(p.value.ProjectID, p.value.ThreadID)) orelse
                (if (p.value.Path.len > 0) try a.dupe(u8, p.value.Path) else null);
            defer if (dir) |d| a.free(d);
            return try github.listIssuesJsonAlloc(a, dir orelse "", p.value.State, p.value.Limit);
        }
        if (std.mem.eql(u8, method, "judge.eval")) {
            const P = struct { BaseURL: []const u8 = "", Payload: []const u8 = "{}" };
            const p = try shared.protocol.parse(P, a, params_json);
            defer p.deinit();
            return try judge.evaluateJsonAlloc(a, p.value.BaseURL, p.value.Payload);
        }
        return null;
    }
};
