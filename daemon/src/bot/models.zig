//! Bot model discovery reads the two immutable daemon snapshots only. The
//! separate request path resolves credentials outside the actor lock.
const std = @import("std");
const shared = @import("shared");
const protocol = shared.protocol;
const providers = @import("../providers/providers.zig");
const endpoints = providers.opencode_route;
const catalog = @import("../providers/catalog.zig");
const oauth = @import("../providers/opencode_oauth.zig");
const store = @import("store.zig");
const transport = @import("llm/transport.zig");

const Allocator = std.mem.Allocator;
const Str = []const u8;
const Value = std.json.Value;
const Obj = std.json.ObjectMap;
const Ref = protocol.BotModelRef;
const Model = protocol.BotModel;
pub const Wire = endpoints.Wire;

pub const Route = struct {
    wire: Wire,
    url: Str,
    model_id: Str,
    headers: []const std.http.Header,
    codex_oauth: bool = false,
    tool_calling: ?bool = null,
    max_tokens: i64 = 0,
    default_effort: Str = "",
};

/// Picks a snappy default reasoning effort when the user leaves Bot reasoning on "Automatic".
/// Only selects a level explicitly advertised by the model so incompatible endpoints never receive
/// unsupported parameters.
fn preferredDefaultEffort(efforts: ?[]const Str) Str {
    const levels = efforts orelse return "";
    for ([_]Str{ "low", "minimal" }) |want| {
        for (levels) |level| {
            if (std.ascii.eqlIgnoreCase(level, want)) return level;
        }
    }
    return "";
}

fn str(o: Obj, name: Str) Str {
    const v = o.get(name) orelse return "";
    return if (v == .string) std.mem.trim(u8, v.string, " \r\n\t") else "";
}
fn flag(o: Obj, name: Str) ?bool {
    const v = o.get(name) orelse return null;
    return if (v == .bool) v.bool else null;
}
fn number(o: Obj, name: Str) i64 {
    const v = o.get(name) orelse return 0;
    return if (v == .integer) @max(v.integer, 0) else 0;
}
fn object(o: Obj, name: Str) Obj {
    const v = o.get(name) orelse return .empty;
    return if (v == .object) v.object else .empty;
}
fn array(o: Obj, name: Str) []const Value {
    const v = o.get(name) orelse return &.{};
    return if (v == .array) v.array.items else &.{};
}

fn parseSnapshot(ar: Allocator, raw: Str) !Obj {
    if (raw.len == 0) return .empty;
    const v = try std.json.parseFromSliceLeaky(Value, ar, raw, .{ .allocate = .alloc_always });
    return if (v == .object) v.object else .empty;
}

fn eligible(p: Obj, m: Obj) bool {
    if (!(flag(m, "enabled") orelse false)) return false;
    for ([_]Obj{ p, m }) |obj| if (obj.get("agents")) |ids| {
        if (ids != .null and ids != .array) return false;
    };
    for (providers.custom_provider_agents) |id| {
        if (providers.supportsAgent(p, id) and providers.supportsAgent(m, id)) return true;
    }
    return false;
}

const Candidate = struct {
    row: Model,
    provider: ?Obj,
    model: Obj,
    endpoint: ?endpoints.Endpoint,
};

const Selection = struct {
    ar: Allocator,
    ref: ?Ref = null,
    rows: std.ArrayList(Model) = .empty,
    hit: ?Candidate = null,
    codex_account: Obj = .empty,

    fn add(self: *Selection, p: ?Obj, m: Obj) !void {
        const id = str(m, "id");
        if (id.len == 0) return;
        const entry: catalog.Entry = .{ .id = id, .name = str(m, "name"), .owned_by = str(m, "owned_by"), .is_group = flag(m, "is_group") orelse false };
        if (entry.isRoutingGroup()) return;
        const ref = if (p) |provider|
            Ref{ .provider_id = str(provider, "id"), .model_id = id }
        else
            Ref{ .source = "codex_oauth", .provider_id = "openai-codex", .model_id = id };
        if (self.ref) |query| if (!query.eql(ref)) return;

        var efforts: std.ArrayList(Str) = .empty;
        for (array(m, "efforts")) |e| {
            if (e == .string and e.string.len > 0 and !std.ascii.eqlIgnoreCase(e.string, "persistent"))
                try efforts.append(self.ar, e.string);
        }
        const ep = if (p) |provider| try endpoints.resolveEndpoint(self.ar, provider, m) else null;
        const name = if (p) |provider| str(provider, "name") else "OpenAI (Codex OAuth)";
        var row: Model = .{
            .ref = ref,
            .provider_name = if (name.len == 0) ref.provider_id else name,
            .label = try shared.model_name.resolveDisplayName(self.ar, entry.name, id),
            .efforts = if (efforts.items.len == 0) null else efforts.items,
            .tool_calling = flag(m, "tool_calling"),
            .input_images = flag(m, "input_images") orelse false,
            .reasoning = (flag(m, "reasoning") orelse false) or efforts.items.len != 0,
            .context_window = @max(number(m, "context_window"), number(object(m, "context_window"), "default")),
        };
        if (p != null and (ep == null or !validBase(ep.?.url))) row.unavailable = "InvalidEndpoint";
        if (self.ref != null) {
            if (self.hit != null) return error.AmbiguousModel;
            self.hit = .{ .row = row, .provider = p, .model = m, .endpoint = ep };
        } else try self.rows.append(self.ar, row);
    }

    fn scan(self: *Selection, settings: Obj, probe_json: Str) !void {
        for (array(settings, "model_providers")) |prov| {
            if (prov != .object) continue;
            const p = prov.object;
            if (str(p, "id").len == 0 or !(flag(p, "enabled") orelse false)) continue;
            for (array(p, "models")) |model| {
                if (model == .object and eligible(p, model.object)) try self.add(p, model.object);
            }
        }
        if (self.ref) |ref| if (!std.mem.eql(u8, ref.source, "codex_oauth")) return;
        const codex = object(try parseSnapshot(self.ar, probe_json), "codex");
        const account = object(codex, "Account");
        self.codex_account = account;
        const method = str(account, "auth_method");
        const status = str(account, "status");
        const needs_relogin = flag(account, "needs_relogin") orelse false;
        const expired_status = needs_relogin or
            std.ascii.eqlIgnoreCase(status, "expired") or
            std.ascii.eqlIgnoreCase(status, "verification_required") or
            std.ascii.eqlIgnoreCase(status, "needs_auth") or
            std.ascii.eqlIgnoreCase(status, "invalid");
        if (!(flag(account, "logged_in") orelse true) or expired_status or str(account, "endpoint").len != 0) return;
        if (method.len != 0 and !std.ascii.eqlIgnoreCase(method, "chatgpt") and !std.ascii.eqlIgnoreCase(method, "oauth") and
            !std.ascii.eqlIgnoreCase(method, "chatgptAuthTokens")) return;
        for (array(codex, "Models")) |m| {
            if (m == .object and str(m.object, "custom_provider_id").len == 0 and (flag(m.object, "enabled") orelse true))
                try self.add(null, m.object);
        }
    }

    fn selected(self: *Selection, settings: Obj, probe_json: Str) !Candidate {
        try self.scan(settings, probe_json);
        const hit = self.hit orelse return error.ModelUnavailable;
        if (hit.row.unavailable.len != 0) return error.InvalidEndpoint;
        return hit;
    }
};

fn settingsObject(ar: Allocator, raw: Str) !Obj {
    const o = try parseSnapshot(ar, raw);
    return if (o.contains("settings")) object(o, "settings") else o;
}

/// The caller owns the turn arena. No credential, endpoint or CLI-specific ID in the public rows.
pub fn list(ar: Allocator, settings_json: Str, probe_json: Str) ![]const Model {
    var sel: Selection = .{ .ar = ar };
    try sel.scan(try settingsObject(ar, settings_json), probe_json);
    return sel.rows.items;
}

/// A binding survives token rotation, but cannot silently follow a provider or account change.
pub fn binding(ar: Allocator, settings_json: Str, probe_json: Str, ref: Ref) ![64]u8 {
    const settings = try settingsObject(ar, settings_json);
    var sel: Selection = .{ .ar = ar, .ref = ref };
    const hit = try sel.selected(settings, probe_json);
    const endpoint = hit.endpoint orelse endpoints.Endpoint{ .wire = .responses, .url = providers.default_codex_oauth_upstream };
    const account = sel.codex_account;
    const env = try codexEnvironment(ar, if (hit.provider == null) settings else .empty);
    const identity = try std.json.Stringify.valueAlloc(ar, .{
        .model = ref,
        .api = if (hit.provider) |p| str(p, "api") else "",
        .protocol = @tagName(endpoint.wire),
        .endpoint = endpoint.url,
        .auth = if (hit.provider) |p| str(p, "auth_mode") else str(account, "auth_method"),
        .profile = env.get("CODEX_HOME") orelse env.get("HOME") orelse env.get("USERPROFILE") orelse "",
        .account = str(account, "account_id"),
        .email = str(account, "email"),
        .workspace = str(account, "workspace"),
    }, .{});
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(identity, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn validBase(url: Str) bool {
    _ = catalog.Url.parse(url) orelse return false;
    const uri = std.Uri.parse(url) catch return false;
    if (uri.host == null or uri.user != null or uri.password != null or uri.fragment != null or uri.query != null) return false;
    for (url) |c| if (c <= 32 or c == 127 or c == '\\') return false;
    return std.ascii.eqlIgnoreCase(uri.scheme, "https") or std.ascii.eqlIgnoreCase(uri.scheme, "http");
}

fn requestUrl(ar: Allocator, ep: endpoints.Endpoint, model_id: Str) !Str {
    const base = std.mem.trimEnd(u8, ep.url, "/");
    const suffix: Str = switch (ep.wire) {
        .responses => "/responses",
        .completions => "/chat/completions",
        .anthropic => return std.fmt.allocPrint(ar, "{s}/v1/messages", .{catalog.anthropicSdkRoot(base)}),
        .google => {
            const mid = if (std.mem.startsWith(u8, model_id, "models/")) model_id["models/".len..] else model_id;
            if (mid.len == 0 or std.mem.eql(u8, mid, "..") or std.mem.eql(u8, mid, ".")) return error.InvalidModel;
            const escaped: std.Uri.Component = .{ .raw = mid };
            return std.fmt.allocPrint(ar, "{s}/models/{f}:streamGenerateContent?alt=sse", .{ base, std.fmt.alt(escaped, .formatEscaped) });
        },
    };
    return if (std.ascii.endsWithIgnoreCase(base, suffix)) base else try std.fmt.allocPrint(ar, "{s}{s}", .{ base, suffix });
}

const Headers = struct {
    ar: Allocator,
    values: std.ArrayList(std.http.Header) = .empty,

    fn put(self: *Headers, key: Str, value: Str) !void {
        for (self.values.items) |*h| if (std.ascii.eqlIgnoreCase(h.name, key)) {
            h.value = value;
            return;
        };
        try self.values.append(self.ar, .{ .name = key, .value = value });
    }

    fn bearer(self: *Headers, token: Str) !void {
        try self.put("Authorization", try std.fmt.allocPrint(self.ar, "Bearer {s}", .{token}));
    }

    fn custom(self: *Headers, p: Obj, is_oauth: bool) !void {
        const extra = object(p, "headers");
        var it = extra.iterator();
        while (it.next()) |pair| {
            if (pair.value_ptr.* != .string) continue;
            const key = std.mem.trim(u8, pair.key_ptr.*, " \t");
            const value = std.mem.trim(u8, pair.value_ptr.string, " \t");
            if (value.len == 0) continue;
            if (is_oauth and (std.ascii.eqlIgnoreCase(key, "Authorization") or std.ascii.eqlIgnoreCase(key, "x-opencode-org-id"))) continue;
            try self.put(key, value);
        }
    }
};

fn refresh(ar: Allocator, url: Str, body: Str, timeout_ms: u32) !transport.Reply {
    return transport.post(ar, url, &.{
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "Accept", .value = "application/json" },
        .{ .name = "User-Agent", .value = catalog.user_agent },
    }, body, null, timeout_ms);
}

fn providerHeaders(ar: Allocator, data_dir: Str, p: Obj, ep: endpoints.Endpoint, conversation_id: Str, h: *Headers) !void {
    const pid = str(p, "id");
    const endpoint = catalog.Url.parse(ep.url) orelse return error.InvalidEndpoint;
    const is_oauth = catalog.isOAuthMode(str(p, "auth_mode"));
    if (catalog.isOpenCodeHost(endpoint.host)) {
        try h.put("User-Agent", catalog.user_agent);
        // OpenCode Go requires a session even for a connection test before the Bot is saved.
        const id = if (conversation_id.len > 0) conversation_id else try store.id(ar);
        try h.put("x-opencode-session", try std.fmt.allocPrint(ar, "ses_{s}", .{id}));
    }
    if (ep.wire == .anthropic) try h.put("anthropic-version", "2023-06-01");
    if (is_oauth) {
        const base = str(p, "base_url");
        const provider_url = catalog.Url.parse(base) orelse return error.InvalidEndpoint;
        if (!oauth.providerSupportsOAuth(pid, base) or !validBase(base) or !std.ascii.eqlIgnoreCase(endpoint.origin, provider_url.origin))
            return error.InvalidOAuthEndpoint;
        if (data_dir.len == 0 or std.mem.eql(u8, data_dir, ":memory:")) return error.OAuthNotSignedIn;
        const mgr = try oauth.forDataDir(data_dir);
        const credentials = try mgr.resolveBearerWithPost(ar, pid, base, "", refresh);
        try h.bearer(credentials.access);
        if (credentials.org_id.len > 0) try h.put("x-opencode-org-id", credentials.org_id);
    } else {
        const raw = str(p, "api_key");
        var key: Str = try catalog.resolveKeyRefAlloc(ar, raw);
        if (raw.len != 0 and key.len == 0) return error.MissingProviderKey;
        if (catalog.isMagpieProvider(pid, str(p, "api"))) key = catalog.magpieToken(key);
        if (key.len != 0) switch (ep.wire) {
            .anthropic => try h.put("x-api-key", key),
            .google => try h.put("x-goog-api-key", key),
            else => try h.bearer(key),
        };
    }
    try h.custom(p, is_oauth);
}

fn codexEnvironment(ar: Allocator, settings: Obj) !std.process.Environ.Map {
    var env = std.process.Environ.Map.init(ar);
    const rt = object(object(settings, "runtimes"), "codex");
    for (array(rt, "env")) |item| {
        if (item != .object) continue;
        const key = str(item.object, "key");
        if (std.mem.eql(u8, key, "CODEX_HOME") or std.mem.eql(u8, key, "HOME") or std.mem.eql(u8, key, "USERPROFILE"))
            try env.put(key, str(item.object, "value"));
    }
    return env;
}

fn codexHeaders(ar: Allocator, settings: Obj, account: Obj, h: *Headers) !void {
    const env = try codexEnvironment(ar, settings);
    const auth = (try providers.readCodexHostOAuthForAccountAlloc(ar, if (env.count() > 0) &env else null, account)) orelse
        return error.CodexOAuthNotSignedIn;
    try h.bearer(auth.access_token);
    try h.put("originator", "codex_cli_rs");
    if (auth.account_id.len > 0) try h.put("ChatGPT-Account-Id", auth.account_id);
}

/// Re-evaluate provider/model permissions on every turn. Never route by a bare model name.
pub fn resolve(ar: Allocator, data_dir: Str, settings_json: Str, probe_json: Str, ref: Ref, conversation_id: Str) !Route {
    const settings = try settingsObject(ar, settings_json);
    var sel: Selection = .{ .ar = ar, .ref = ref };
    const hit = try sel.selected(settings, probe_json);
    var h: Headers = .{ .ar = ar };
    try h.put("Content-Type", "application/json");
    try h.put("Accept", "text/event-stream");
    var result: Route = .{
        .model_id = hit.row.ref.model_id,
        .wire = .responses,
        .url = providers.default_codex_oauth_upstream ++ "/codex/responses",
        .headers = &.{},
        .max_tokens = number(hit.model, "max_tokens"),
        .tool_calling = hit.row.tool_calling,
        .default_effort = preferredDefaultEffort(hit.row.efforts),
    };
    if (hit.provider) |p| {
        const ep = hit.endpoint orelse return error.InvalidEndpoint;
        result.wire = ep.wire;
        result.url = try requestUrl(ar, ep, result.model_id);
        try providerHeaders(ar, data_dir, p, ep, conversation_id, &h);
    } else {
        if (!providers.isCodexOAuthShareEnabled(settings_json)) return error.ModelUnavailable;
        try codexHeaders(ar, settings, sel.codex_account, &h);
        result.codex_oauth = true;
    }
    try transport.checkHeaders(h.values.items);
    result.headers = h.values.items;
    return result;
}

const t = std.testing;

fn header(route: Route, name: Str) ?Str {
    for (route.headers) |h| if (std.ascii.eqlIgnoreCase(name, h.name)) return h.value;
    return null;
}

test "bot models: shared scope, identity, effort and no provider secrets" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const settings =
        \\{"settings":{"model_providers":[
        \\ {"id":"off","enabled":false,"models":[{"id":"m","enabled":true}]},
        \\ {"id":"agy","agents":["agy"],"enabled":true,"models":[{"id":"a","enabled":true}]},
        \\ {"id":"primary","name":"Primary","api":"openai-completions","enabled":true,"agents":["pi","claude"],
        \\  "api_key":"fixture-secret","base_url":"https://host.invalid/v1","headers":{"X-Extra":"extra-secret"},
        \\  "models":[{"id":"off","enabled":false},{"id":"a","is_group":true,"enabled":true},{"id":"auto/other","enabled":true},
        \\            {"id":"disjoint","enabled":true,"agents":["codex"]},
        \\            {"id":"team/model","enabled":true,"agents":["pi"],"tool_calling":false}]},
        \\ {"id":"secondary","enabled":true,"api":"anthropic","base_url":"https://a.invalid/v1",
        \\  "api_key":"test2","models":[{"id":"team/model","enabled":true,"tool_calling":true}]}
        \\]}}
    ;
    const probe =
        \\{"codex":{"Account":{"logged_in":true,"auth_method":"chatgpt"},"Models":[
        \\ {"id":"team/model","efforts":["medium","persistent"],"context_window":{"default":50000}},
        \\ {"id":"projected","custom_provider_id":"primary"}]},
        \\ "agy":{"Models":[{"id":"private"}]},"opencode":{"Models":[{"id":"free"}]}}
    ;
    const rows = try list(ar, settings, probe);
    try t.expectEqual(3, rows.len);
    const json = try std.json.Stringify.valueAlloc(ar, rows, .{});
    for ([_]Str{ "secret", "host.invalid", "api_key", "headers", "persistent", "private", "projected", "disjoint" }) |blocked|
        try t.expect(std.mem.indexOf(u8, json, blocked) == null);
    try t.expectEqualStrings("codex_oauth", rows[2].ref.source);
    try t.expectEqual(50000, rows[2].context_window);
    try t.expectEqualStrings("medium", rows[2].efforts.?[0]);

    const a = try resolve(ar, ":memory:", settings, probe, rows[0].ref, "");
    try t.expectEqualStrings("team/model", a.model_id);
    try t.expectEqualStrings("https://host.invalid/v1/chat/completions", a.url);
    try t.expectEqualStrings("Bearer fixture-secret", header(a, "Authorization").?);
    try t.expectEqualStrings("extra-secret", header(a, "X-Extra").?);
    try t.expect(!a.tool_calling.?);
    const b = try resolve(ar, ":memory:", settings, probe, rows[1].ref, "");
    try t.expectEqualStrings("https://a.invalid/v1/messages", b.url);
    try t.expectEqualStrings("test2", header(b, "x-api-key").?);
    try t.expect(b.tool_calling.?);
    try t.expectError(error.ModelUnavailable, resolve(ar, ":memory:", "{}", probe, rows[1].ref, ""));
    try t.expectError(error.ModelUnavailable, resolve(ar, ":memory:", settings, probe, .{ .provider_id = "primary", .model_id = "disjoint" }, ""));
}

test "bot models: Magpie native endpoints, OpenCode Go and multi-protocol override" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const settings =
        \\{"model_providers":[
        \\ {"id":"magpie","api":"multi","enabled":true,"base_url":"http://127.0.0.1:3425/v1",
        \\  "models":[{"id":"r","enabled":true,"native_endpoints":["/v1/responses"]},
        \\            {"id":"g","enabled":true,"native_endpoints":["/v1beta/generatecontent"]},
        \\            {"id":"a","enabled":true,"native_endpoints":["/v1/messages"]}]},
        \\ {"id":"opencode-go","api":"multi","enabled":true,"base_url":"https://opencode.ai/zen/go","api_key":"fixture",
        \\  "models":[{"id":"c","enabled":true,"native_endpoints":["/v1/chat/completions"]}]},
        \\ {"id":"multi","api":"multi","enabled":true,"base_url":"https://base.invalid/v1",
        \\  "protocol_urls":{"openai-responses":"https://secondary.invalid/edge/v1"},
        \\  "models":[{"id":"org/id","enabled":true,"native_endpoints":["responses"]}]}
        \\]}
    ;
    const rows = try list(ar, settings, "{}");
    try t.expectEqual(5, rows.len);
    for (rows, [_]Str{
        "http://127.0.0.1:3425/v1/responses",
        "http://127.0.0.1:3425/v1beta/models/g:streamGenerateContent?alt=sse",
        "http://127.0.0.1:3425/v1/messages",
        "https://opencode.ai/inference/go/openai/v1/chat/completions",
        "https://secondary.invalid/edge/v1/responses",
    }, [_]Wire{ .responses, .google, .anthropic, .completions, .responses }) |row, url, expected| {
        const route = try resolve(ar, ":memory:", settings, "{}", row.ref, "thread-1");
        try t.expectEqualStrings(url, route.url);
        try t.expectEqual(expected, route.wire);
        if (expected == .google) try t.expectEqualStrings("magpie-kephal", header(route, "x-goog-api-key").?);
        if (std.mem.eql(u8, row.ref.provider_id, "opencode-go")) {
            try t.expectEqualStrings("ses_thread-1", header(route, "x-opencode-session").?);
            const probe = try resolve(ar, ":memory:", settings, "{}", row.ref, "");
            const session = header(probe, "x-opencode-session").?;
            try t.expect(std.mem.startsWith(u8, session, "ses_") and session.len > 4);
        } else try t.expect(header(route, "x-opencode-session") == null);
    }
}

test "bot models: binding tracks route and identity, not key rotation" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const settings =
        \\{"model_providers":[{"id":"p","api":"openai-responses","base_url":"https://a.invalid/v1","enabled":true,"api_key":"old_key","models":[{"id":"m","enabled":true}]}]}
    ;
    const ref: Ref = .{ .provider_id = "p", .model_id = "m" };
    const digest = try binding(ar, settings, "{}", ref);
    const rotated = try std.mem.replaceOwned(u8, ar, settings, "old_key", "rotated_key");
    try t.expectEqual(digest, try binding(ar, rotated, "{}", ref));
    const different = try std.mem.replaceOwned(u8, ar, settings, "a.invalid", "b.invalid");
    try t.expect(!std.mem.eql(u8, &digest, &try binding(ar, different, "{}", ref)));
    const duplicate = try std.mem.replaceOwned(u8, ar, settings, "[{\"id\":\"m\"", "[{\"id\":\"m\",\"enabled\":true},{\"id\":\"m\"");
    try t.expectError(error.AmbiguousModel, binding(ar, duplicate, "{}", ref));
    const invalid = try std.mem.replaceOwned(u8, ar, settings, "a.invalid", "user@a.invalid");
    try t.expectError(error.InvalidEndpoint, resolve(ar, ":memory:", invalid, "{}", ref, ""));
    const bad_header = try std.mem.replaceOwned(u8, ar, settings, "old_key", "name\\r\\nExtra: test");
    try t.expectError(error.InvalidHeader, resolve(ar, ":memory:", bad_header, "{}", ref, ""));
}

test "bot models: direct shared Codex OAuth uses only isolated fixture and binds its account" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", ar);
    const settings = try std.json.Stringify.valueAlloc(ar, .{
        .runtimes = .{ .codex = .{ .env = .{.{ .key = "CODEX_HOME", .value = dir }} } },
    }, .{});
    const probe =
        \\{"codex":{"Account":{"logged_in":true,"auth_method":"chatgpt","email":"a@example.invalid"},"Models":[{"id":"m"}]}}
    ;
    const ref = (try list(ar, settings, probe))[0].ref;
    const digest = try binding(ar, settings, probe, ref);
    try t.expect(!std.mem.eql(u8, &digest, &try binding(ar, "{}", probe, ref)));
    const changed = try std.mem.replaceOwned(u8, ar, probe, "a@example", "b@example");
    try t.expect(!std.mem.eql(u8, &digest, &try binding(ar, settings, changed, ref)));
    const private = try std.mem.replaceOwned(u8, ar, probe, "chatgpt", "api_key");
    try t.expectEqual(0, (try list(ar, settings, private)).len);
    try t.expectError(error.CodexOAuthNotSignedIn, resolve(ar, dir, settings, probe, ref, ""));
    try tmp.dir.writeFile(t.io, .{ .sub_path = "auth.json", .data =
        \\{"tokens":{"access_token":"example-secret","account_id":"example-id"}}
    });
    const route = try resolve(ar, dir, settings, probe, ref, "");
    try t.expect(route.codex_oauth);
    try t.expectEqualStrings("https://chatgpt.com/backend-api/codex/responses", route.url);
    try t.expectEqualStrings("Bearer example-secret", header(route, "authorization").?);
    try t.expectEqualStrings("example-id", header(route, "chatgpt-account-id").?);
    const claims = try std.fmt.allocPrint(ar, "header.{b64}.fixture", .{"{\"email\":\"other@example.invalid\"}"});
    const other = try std.json.Stringify.valueAlloc(ar, .{ .tokens = .{ .access_token = "other", .id_token = claims } }, .{});
    try tmp.dir.writeFile(t.io, .{ .sub_path = "auth.json", .data = other });
    try t.expectError(error.CodexOAuthAccountChanged, resolve(ar, dir, settings, probe, ref, ""));
}

test "bot models: Zig OAuth refresh rotates OpenCode Go credentials and rejects a changed server" {
    const http = @import("../net/http.zig");
    const Fixture = struct {
        fn handle(_: *anyopaque, req: http.HttpRequest, fd: std.c.fd_t) void {
            const ok = std.mem.eql(u8, req.target, "/console/auth/device/token") and
                std.mem.indexOf(u8, req.body, "fixture-refresh") != null;
            http.LoopbackServer.writeResponse(std.heap.c_allocator, fd, if (ok) 200 else 400, "application/json",
                \\{"access_token":"renewed","refresh_token":"rotated","expires_in":3600}
            );
        }
    };
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", ar);
    var ctx: u8 = 0;
    const srv = try http.LoopbackServer.start(std.heap.c_allocator, &ctx, Fixture.handle);
    defer srv.stop();
    const host = try std.fmt.allocPrint(ar, "http://127.0.0.1:{d}", .{srv.port});
    const fixture = try std.json.Stringify.valueAlloc(ar, .{ .providers = .{ .@"opencode-go" = .{
        .server = try std.fmt.allocPrint(ar, "{s}/console", .{host}),
        .refresh = "fixture-refresh",
        .org_id = "fixture-org",
    } } }, .{});
    try tmp.dir.writeFile(t.io, .{ .sub_path = oauth.file_name, .data = fixture });
    const settings = try std.json.Stringify.valueAlloc(ar, .{ .model_providers = .{.{
        .id = "opencode-go",
        .enabled = true,
        .api = "multi",
        .auth_mode = "oauth",
        .api_key = "no-fallback",
        .base_url = try std.fmt.allocPrint(ar, "{s}/inference/go", .{host}),
        .models = .{.{ .id = "test", .enabled = true, .native_endpoints = .{"responses"} }},
    }} }, .{});
    const ref: Ref = .{ .provider_id = "opencode-go", .model_id = "test" };
    const result = try resolve(ar, dir, settings, "{}", ref, "");
    try t.expectEqualStrings("Bearer renewed", header(result, "Authorization").?);
    try t.expectEqualStrings("fixture-org", header(result, "x-opencode-org-id").?);
    const other = try std.mem.replaceOwned(u8, ar, settings, host, "https://changed.invalid");
    try t.expectError(error.OAuthServerChanged, resolve(ar, dir, other, "{}", ref, ""));
    const raw = try tmp.dir.readFileAlloc(t.io, oauth.file_name, ar, .limited(8192));
    try t.expect(std.mem.indexOf(u8, raw, "rotated") != null);
}

test "bot models: preferredDefaultEffort picks snappy low/minimal only when advertised" {
    try t.expectEqualStrings("low", preferredDefaultEffort(&.{ "minimal", "low", "medium", "high" }));
    try t.expectEqualStrings("minimal", preferredDefaultEffort(&.{ "minimal", "medium", "high" }));
    try t.expectEqualStrings("", preferredDefaultEffort(&.{ "medium", "high" }));
    try t.expectEqualStrings("", preferredDefaultEffort(null));
}

test "bot models: hides codex_oauth models when Codex account is expired or needs_relogin" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const expired_probe =
        \\{"codex":{"Account":{"logged_in":false,"needs_relogin":true,"status":"expired","auth_method":"chatgpt"},"Models":[{"id":"gpt-5.4","name":"GPT-5.4"}]}}
    ;
    const rows = try list(ar, "{}", expired_probe);
    try t.expectEqual(@as(usize, 0), rows.len);

    // Even if an older record accidentally kept logged_in=true alongside needs_relogin=true, still exclude it.
    const inconsistent_probe =
        \\{"codex":{"Account":{"logged_in":true,"needs_relogin":true,"status":"expired","auth_method":"chatgpt"},"Models":[{"id":"gpt-5.4","name":"GPT-5.4"}]}}
    ;
    const rows2 = try list(ar, "{}", inconsistent_probe);
    try t.expectEqual(@as(usize, 0), rows2.len);
}
