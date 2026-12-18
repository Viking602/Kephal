//! Custom model provider routing for OpenCode 2 (`OPENCODE_CONFIG_CONTENT`),
//! plus one-time settings.json upgrade so pre-existing full-pool providers
//! include `"opencode"` alongside codex/claude/pi/dim.
const std = @import("std");
const builtin = @import("builtin");
const catalog = @import("catalog.zig");
const opencode_oauth = @import("opencode_oauth.zig");
const providers_mod = @import("providers.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

pub const Wire = enum { responses, completions, anthropic, google };

pub const Route = struct {
    /// JSON payload passed via `OPENCODE_CONFIG_CONTENT` to `opencode serve`.
    config_content: []u8,
    /// Namespaced OpenCode provider ID (e.g. `kephal-opencode-go`).
    provider_id: []u8,
    /// Upstream model ID inside that provider (e.g. `subq-savant-1.4-free` or `openai/gpt-5.4`).
    model_id: []u8,
    /// Optional `#variant` suffix extracted from the input model string.
    variant: ?[]u8 = null,
    /// Wyhash of `config_content` so warm servers respawn whenever config or OAuth tokens change.
    fingerprint: u64 = 0,

    pub fn deinit(self: Route, a: Allocator) void {
        a.free(self.config_content);
        a.free(self.provider_id);
        a.free(self.model_id);
        if (self.variant) |v| a.free(v);
    }
};

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

fn getStr(o: ObjectMap, k: []const u8) []const u8 {
    const v = o.get(k) orelse return "";
    return if (v == .string) trim(v.string) else "";
}

fn getInt(o: ObjectMap, k: []const u8) i64 {
    const v = o.get(k) orelse return 0;
    return switch (v) {
        .integer => |i| i,
        .float => |f| if (f > 0 and f < 1e15) @intFromFloat(f) else 0,
        else => 0,
    };
}

fn getBool(o: ObjectMap, k: []const u8, default: bool) bool {
    const v = o.get(k) orelse return default;
    return if (v == .bool) v.bool else default;
}

fn jsonEnabled(o: ObjectMap) bool {
    return getBool(o, "enabled", true);
}

fn isOpenCodeAgentName(raw: []const u8) bool {
    const s = trim(raw);
    return std.ascii.eqlIgnoreCase(s, "opencode") or std.ascii.eqlIgnoreCase(s, "oc");
}

fn agentsAllowOpenCode(v: ?Value) bool {
    const x = v orelse return true;
    if (x != .array or x.array.items.len == 0) return true;
    for (x.array.items) |it| {
        if (it == .string and isOpenCodeAgentName(it.string)) return true;
    }
    return false;
}

fn providerServesOpenCode(p: ObjectMap) bool {
    return jsonEnabled(p) and agentsAllowOpenCode(p.get("agents"));
}

fn modelEntryServes(p: ObjectMap, m: ObjectMap, id: []const u8) bool {
    if (!jsonEnabled(m)) return false;
    const mid = getStr(m, "id");
    if (mid.len == 0 or !std.ascii.eqlIgnoreCase(mid, id)) return false;
    const ma = m.get("agents");
    if (ma != null and ma.? == .array and ma.?.array.items.len > 0) return agentsAllowOpenCode(ma);
    return agentsAllowOpenCode(p.get("agents"));
}

/// Safe OpenCode provider key slug matching `^[^/#]+$`.
pub fn sanitizeSlugAlloc(ar: Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var last_dash = false;
    for (trim(raw)) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '_') {
            try out.append(ar, std.ascii.toLower(c));
            last_dash = false;
        } else if (c == '-' or c == ' ' or c == '.' or c == '/') {
            if (!last_dash and out.items.len > 0) {
                try out.append(ar, '-');
                last_dash = true;
            }
        }
    }
    const trimmed = std.mem.trim(u8, out.items, "-");
    return ar.dupe(u8, trimmed);
}

fn wireFor(api: catalog.Api) ?Wire {
    return switch (api) {
        .openai_responses => .responses,
        .openai_completions => .completions,
        .anthropic => .anthropic,
        .google => .google,
        else => null,
    };
}

fn preferredNative(m: ObjectMap) ?Wire {
    const eps = m.get("native_endpoints") orelse return null;
    if (eps != .array) return null;
    for (eps.array.items) |e| if (e == .string) {
        var buf: [64]u8 = undefined;
        const t = trim(e.string);
        if (t.len > buf.len) continue;
        const low = std.ascii.lowerString(&buf, t);
        const table = [_]struct { w: Wire, names: []const []const u8 }{
            .{ .w = .anthropic, .names = &.{ "/v1/messages", "messages", "anthropic-messages", "anthropic_messages" } },
            .{ .w = .responses, .names = &.{ "/v1/responses", "responses", "openai-responses" } },
            .{ .w = .completions, .names = &.{ "/v1/chat/completions", "chat-completions", "openai-completions" } },
            .{ .w = .google, .names = &.{ "/v1beta/generatecontent", "generate-content", "interactions", "google-generative-ai" } },
        };
        for (table) |row| for (row.names) |n| if (std.mem.eql(u8, low, n)) return row.w;
    };
    return null;
}

fn prefersAnthropic(m: ObjectMap) bool {
    const eps = m.get("native_endpoints") orelse return false;
    if (eps != .array) return false;
    var messages = false;
    var responses = false;
    for (eps.array.items) |e| if (e == .string) {
        const t = trim(e.string);
        for ([_][]const u8{ "/v1/messages", "anthropic-messages", "anthropic_messages" }) |n| {
            if (std.ascii.eqlIgnoreCase(t, n)) messages = true;
        }
        for ([_][]const u8{ "/v1/responses", "responses", "openai-responses" }) |n| {
            if (std.ascii.eqlIgnoreCase(t, n)) responses = true;
        }
    };
    return messages and !responses;
}

fn hostIs(host: []const u8, name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(host, name);
}

fn hostUnder(host: []const u8, domain: []const u8) bool {
    if (hostIs(host, domain)) return true;
    return host.len > domain.len + 1 and host[host.len - domain.len - 1] == '.' and std.ascii.endsWithIgnoreCase(host, domain);
}

fn deriveMultiUrls(ar: Allocator, base_url: []const u8) ![4][]const u8 {
    var urls: [4][]const u8 = .{ "", "", "", "" };
    const u = catalog.Url.parse(base_url) orelse return urls;
    const h = u.host;
    const o = u.origin;

    if ((catalog.isOpenCodeHost(h) and catalog.isOpenCodeGoPath(u.path)) or catalog.isOpenCodeGoPath(u.path)) {
        const root = try catalog.openCodeGoRootAlloc(ar, base_url);
        urls[@backingInt(Wire.responses)] = try std.fmt.allocPrint(ar, "{s}/openai/v1", .{root});
        urls[@backingInt(Wire.completions)] = try std.fmt.allocPrint(ar, "{s}/openai/v1", .{root});
        urls[@backingInt(Wire.anthropic)] = try std.fmt.allocPrint(ar, "{s}/anthropic", .{root});
        urls[@backingInt(Wire.google)] = try std.fmt.allocPrint(ar, "{s}/google/v1beta", .{root});
        return urls;
    }
    if (hostIs(h, "api.deepseek.com")) {
        urls[@backingInt(Wire.completions)] = try std.fmt.allocPrint(ar, "{s}/v1", .{o});
        urls[@backingInt(Wire.anthropic)] = try std.fmt.allocPrint(ar, "{s}/anthropic", .{o});
        return urls;
    }
    if (hostIs(h, "openrouter.ai") or hostIs(h, "www.openrouter.ai")) {
        urls[@backingInt(Wire.completions)] = try std.fmt.allocPrint(ar, "{s}/api/v1", .{o});
        urls[@backingInt(Wire.anthropic)] = try std.fmt.allocPrint(ar, "{s}/api", .{o});
        return urls;
    }
    if (hostIs(h, "open.bigmodel.cn") or hostIs(h, "api.z.ai")) {
        const coding = std.ascii.findIgnoreCase(u.path, "/coding") != null;
        urls[@backingInt(Wire.completions)] = try std.fmt.allocPrint(ar, "{s}{s}", .{ o, if (coding) "/api/coding/paas/v4" else "/api/paas/v4" });
        urls[@backingInt(Wire.anthropic)] = try std.fmt.allocPrint(ar, "{s}/api/anthropic", .{o});
        return urls;
    }
    if (hostIs(h, "api.minimaxi.com") or hostIs(h, "api.minimax.io")) {
        urls[@backingInt(Wire.completions)] = try std.fmt.allocPrint(ar, "{s}/v1", .{o});
        urls[@backingInt(Wire.anthropic)] = try std.fmt.allocPrint(ar, "{s}/anthropic", .{o});
        return urls;
    }
    if ((hostIs(h, "api.kimi.com") or hostIs(h, "api.kimi.ai")) and std.ascii.findIgnoreCase(u.path, "/coding") != null) {
        urls[@backingInt(Wire.completions)] = try std.fmt.allocPrint(ar, "{s}/coding/v1", .{o});
        urls[@backingInt(Wire.anthropic)] = try std.fmt.allocPrint(ar, "{s}/coding", .{o});
        return urls;
    }
    if (hostIs(h, "api.siliconflow.cn") or hostIs(h, "api.siliconflow.com")) {
        urls[@backingInt(Wire.completions)] = try std.fmt.allocPrint(ar, "{s}/v1", .{o});
        urls[@backingInt(Wire.anthropic)] = o;
        return urls;
    }
    if (hostUnder(h, "dashscope.aliyuncs.com") or hostUnder(h, "maas.aliyuncs.com")) {
        urls[@backingInt(Wire.completions)] = try std.fmt.allocPrint(ar, "{s}/compatible-mode/v1", .{o});
        urls[@backingInt(Wire.anthropic)] = try std.fmt.allocPrint(ar, "{s}/apps/anthropic", .{o});
        return urls;
    }

    // Generic New API / One API relay: OpenAI at <root>/v1, Anthropic at <root>.
    var root = catalog.magpieRoot(u.path);
    if (std.ascii.endsWithIgnoreCase(root, "/anthropic")) {
        root = std.mem.trimEnd(u8, root[0 .. root.len - "/anthropic".len], "/");
    }
    urls[@backingInt(Wire.completions)] = try std.fmt.allocPrint(ar, "{s}{s}/v1", .{ o, root });
    urls[@backingInt(Wire.anthropic)] = try std.fmt.allocPrint(ar, "{s}{s}", .{ o, root });
    return urls;
}

pub const Endpoint = struct { wire: Wire, url: []const u8 };

/// Resolve the provider protocol and base URL without creating any CLI configuration.
pub fn resolveEndpoint(ar: Allocator, p: ObjectMap, m: ObjectMap) !?Endpoint {
    const api = if (catalog.isMagpieProvider(getStr(p, "id"), getStr(p, "api"))) catalog.Api.magpie else catalog.normalizeApi(getStr(p, "api"));
    const base = std.mem.trimEnd(u8, getStr(p, "base_url"), "/");
    switch (api) {
        .magpie => {
            const root = catalog.magpieRoot(base);
            if (root.len == 0) return null;
            if (preferredNative(m)) |pref| {
                return switch (pref) {
                    .anthropic => .{ .wire = .anthropic, .url = root },
                    .completions => .{ .wire = .completions, .url = try std.fmt.allocPrint(ar, "{s}/v1", .{root}) },
                    .google => .{ .wire = .google, .url = try std.fmt.allocPrint(ar, "{s}/v1beta", .{root}) },
                    .responses => .{ .wire = .responses, .url = try std.fmt.allocPrint(ar, "{s}/v1", .{root}) },
                };
            }
            if (prefersAnthropic(m)) return .{ .wire = .anthropic, .url = root };
            return .{ .wire = .responses, .url = try std.fmt.allocPrint(ar, "{s}/v1", .{root}) };
        },
        .multi => {
            var urls = if (base.len > 0) try deriveMultiUrls(ar, base) else [4][]const u8{ "", "", "", "" };
            if (p.get("protocol_urls")) |pu| if (pu == .object) {
                var it = pu.object.iterator();
                while (it.next()) |kv| if (kv.value_ptr.* == .string) {
                    const val = std.mem.trimEnd(u8, trim(kv.value_ptr.string), "/");
                    if (val.len == 0) continue;
                    if (wireFor(catalog.normalizeApi(kv.key_ptr.*))) |w| urls[@backingInt(w)] = val;
                };
            };
            if (preferredNative(m)) |w| if (urls[@backingInt(w)].len > 0) return .{ .wire = w, .url = urls[@backingInt(w)] };
            const mid = getStr(m, "id");
            if (std.ascii.findIgnoreCase(mid, "claude") != null and urls[@backingInt(Wire.anthropic)].len > 0) {
                return .{ .wire = .anthropic, .url = urls[@backingInt(Wire.anthropic)] };
            }
            if (std.ascii.findIgnoreCase(mid, "gemini") != null and urls[@backingInt(Wire.google)].len > 0) {
                return .{ .wire = .google, .url = urls[@backingInt(Wire.google)] };
            }
            for ([_]Wire{ .responses, .completions, .anthropic, .google }) |w| {
                if (urls[@backingInt(w)].len > 0) return .{ .wire = w, .url = urls[@backingInt(w)] };
            }
            return null;
        },
        else => {
            const w = wireFor(api) orelse return null;
            if (base.len > 0) return .{ .wire = w, .url = base };
            if (p.get("protocol_urls")) |pu| if (pu == .object) {
                var it = pu.object.iterator();
                while (it.next()) |kv| if (kv.value_ptr.* == .string) {
                    if (wireFor(catalog.normalizeApi(kv.key_ptr.*)) == w) {
                        const val = std.mem.trimEnd(u8, trim(kv.value_ptr.string), "/");
                        if (val.len > 0) return .{ .wire = w, .url = val };
                    }
                };
            };
            return null;
        },
    }
}

/// `@opencode/ai/providers/anthropic` appends `/messages` directly to `baseURL`
/// (unlike `@anthropic-ai/sdk` which appends `/v1/messages`), so Anthropic URLs
/// must normalize to `<root>/v1`.
fn openCodeBaseUrlForWire(ar: Allocator, wire: Wire, raw_url: []const u8) ![]const u8 {
    const trimmed = std.mem.trimEnd(u8, trim(raw_url), "/");
    if (wire != .anthropic) return trimmed;
    if (catalog.Url.parse(trimmed)) |u| {
        return std.fmt.allocPrint(ar, "{s}{s}/v1", .{ u.origin, catalog.anthropicSdkRoot(u.path) });
    }
    if (std.ascii.endsWithIgnoreCase(trimmed, "/v1")) return trimmed;
    return std.fmt.allocPrint(ar, "{s}/v1", .{trimmed});
}

fn packageForWire(wire: Wire) []const u8 {
    return switch (wire) {
        .responses => "@opencode/ai/providers/openai",
        .completions => "@opencode/ai/providers/openai-compatible",
        .anthropic => "@opencode/ai/providers/anthropic",
        .google => "@opencode/ai/providers/google",
    };
}

fn resolveKeyRef(ar: Allocator, raw: []const u8, env: *const std.process.Environ.Map) ![]const u8 {
    const s = trim(raw);
    if (s.len == 0) return "";
    if (std.mem.startsWith(u8, s, "$")) {
        const key_name = std.mem.trim(u8, s[1..], "{} ");
        if (env.get(key_name)) |v| return ar.dupe(u8, trim(v));
        return "";
    }
    if (std.ascii.startsWithIgnoreCase(s, "env:")) {
        const key_name = trim(s[4..]);
        if (env.get(key_name)) |v| return ar.dupe(u8, trim(v));
        return "";
    }
    return ar.dupe(u8, s);
}

fn hasHeaderFold(headers: ObjectMap, name: []const u8) bool {
    var it = headers.iterator();
    while (it.next()) |kv| if (std.ascii.eqlIgnoreCase(kv.key_ptr.*, name)) return true;
    return false;
}

const Hit = struct { p: ObjectMap, m: ObjectMap };

fn findModel(ar: Allocator, providers: []const Value, raw: []const u8) !?Hit {
    // 1. Exact "<provider_id>/<model_id>" (handles upstream model IDs containing slashes like "openai/gpt-5.4").
    if (std.mem.indexOfScalar(u8, raw, '/')) |slash| {
        const prov = raw[0..slash];
        const mid = raw[slash + 1 ..];
        const norm_prov = try sanitizeSlugAlloc(ar, prov);
        for (providers) |pv| {
            if (pv != .object or !providerServesOpenCode(pv.object)) continue;
            const pid = getStr(pv.object, "id");
            const pid_slug = try sanitizeSlugAlloc(ar, pid);
            if (!std.ascii.eqlIgnoreCase(pid, prov) and !std.ascii.eqlIgnoreCase(pid, norm_prov) and !std.ascii.eqlIgnoreCase(pid_slug, norm_prov)) continue;
            const models = pv.object.get("models") orelse continue;
            if (models != .array) continue;
            for (models.array.items) |mv| {
                if (mv == .object and modelEntryServes(pv.object, mv.object, mid)) return .{ .p = pv.object, .m = mv.object };
            }
        }
    }
    // 2. Unique bare model ID across enabled OpenCode-eligible providers.
    var found: ?Hit = null;
    for (providers) |pv| {
        if (pv != .object or !providerServesOpenCode(pv.object)) continue;
        const models = pv.object.get("models") orelse continue;
        if (models != .array) continue;
        for (models.array.items) |mv| {
            if (mv == .object and modelEntryServes(pv.object, mv.object, raw)) {
                if (found != null) return null;
                found = .{ .p = pv.object, .m = mv.object };
            }
        }
    }
    return found;
}

/// Resolve an enabled custom provider model from `settings_json` into an
/// `OPENCODE_CONFIG_CONTENT` payload for `opencode serve`. Returns `null` when
/// `raw_model` does not refer to an enabled custom provider serving `opencode`.
pub fn routeAlloc(
    a: Allocator,
    data_dir: []const u8,
    settings_json: []const u8,
    raw_model: []const u8,
    session_hint: []const u8,
    child_env: ?*const std.process.Environ.Map,
) !?Route {
    const trimmed_model = trim(raw_model);
    if (trimmed_model.len == 0 or trim(settings_json).len == 0) return null;

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    const hash_pos = std.mem.indexOfScalar(u8, trimmed_model, '#');
    const model_query = if (hash_pos) |hp| trimmed_model[0..hp] else trimmed_model;
    const explicit_variant: ?[]const u8 = if (hash_pos) |hp| (if (hp + 1 < trimmed_model.len) trimmed_model[hp + 1 ..] else null) else null;

    const parsed = std.json.parseFromSliceLeaky(Value, ar, trim(settings_json), .{}) catch return null;
    if (parsed != .object) return null;
    const root_obj = if (parsed.object.get("settings")) |sv| (if (sv == .object) sv.object else parsed.object) else parsed.object;
    const mp_v = root_obj.get("model_providers");

    const hit_opt: ?Hit = if (mp_v) |mv| (if (mv == .array) try findModel(ar, mv.array.items, model_query) else null) else null;
    const hit = hit_opt orelse {
        // Fallback: shared Codex OAuth bridge (ONLY Codex OAuth may be shared with other agents).
        if (providers_mod.codexOAuthModelId(model_query)) |codex_mid| {
            if (try providers_mod.codexOAuthProxyEndpointAlloc(a, data_dir, settings_json, child_env)) |ep| {
                defer ep.deinit(a);
                var settings_obj: ObjectMap = .empty;
                try settings_obj.put(ar, "baseURL", .{ .string = ep.base_url });
                try settings_obj.put(ar, "apiKey", .{ .string = ep.proxy_token });

                var caps_obj: ObjectMap = .empty;
                try caps_obj.put(ar, "tools", .{ .bool = true });
                var in_modal = std.json.Array.init(ar);
                try in_modal.append(.{ .string = "text" });
                try in_modal.append(.{ .string = "image" });
                try caps_obj.put(ar, "input", .{ .array = in_modal });
                var out_modal = std.json.Array.init(ar);
                try out_modal.append(.{ .string = "text" });
                try caps_obj.put(ar, "output", .{ .array = out_modal });
                var r_obj: ObjectMap = .empty;
                try r_obj.put(ar, "supported", .{ .bool = true });
                try caps_obj.put(ar, "reasoning", .{ .object = r_obj });

                var model_obj: ObjectMap = .empty;
                try model_obj.put(ar, "modelID", .{ .string = codex_mid });
                try model_obj.put(ar, "name", .{ .string = codex_mid });
                try model_obj.put(ar, "capabilities", .{ .object = caps_obj });
                var lim_obj: ObjectMap = .empty;
                try lim_obj.put(ar, "context", .{ .integer = 400_000 });
                try lim_obj.put(ar, "output", .{ .integer = 32_768 });
                try model_obj.put(ar, "limit", .{ .object = lim_obj });

                var models_map: ObjectMap = .empty;
                try models_map.put(ar, codex_mid, .{ .object = model_obj });
                var prov_obj: ObjectMap = .empty;
                try prov_obj.put(ar, "name", .{ .string = "OpenAI (Codex OAuth)" });
                try prov_obj.put(ar, "package", .{ .string = packageForWire(.responses) });
                try prov_obj.put(ar, "settings", .{ .object = settings_obj });
                try prov_obj.put(ar, "models", .{ .object = models_map });
                var providers_map: ObjectMap = .empty;
                try providers_map.put(ar, "kephal-codex-oauth", .{ .object = prov_obj });
                var top_obj: ObjectMap = .empty;
                try top_obj.put(ar, "providers", .{ .object = providers_map });

                const cfg_json = try std.json.Stringify.valueAlloc(a, Value{ .object = top_obj }, .{});
                errdefer a.free(cfg_json);
                const out_pid = try a.dupe(u8, "kephal-codex-oauth");
                errdefer a.free(out_pid);
                const out_mid = try a.dupe(u8, codex_mid);
                errdefer a.free(out_mid);
                const out_var = if (explicit_variant) |v| try a.dupe(u8, v) else null;
                return .{
                    .config_content = cfg_json,
                    .provider_id = out_pid,
                    .model_id = out_mid,
                    .variant = out_var,
                    .fingerprint = std.hash.Wyhash.hash(0x0c0de0a7, cfg_json),
                };
            }
        }
        return null;
    };
    const ep = (try resolveEndpoint(ar, hit.p, hit.m)) orelse return null;
    const final_url = try openCodeBaseUrlForWire(ar, ep.wire, ep.url);
    if (final_url.len == 0) return null;

    var fallback_env: ?std.process.Environ.Map = null;
    defer if (fallback_env) |*fe| fe.deinit();
    const env_ptr: *const std.process.Environ.Map = if (child_env) |ce| ce else blk: {
        fallback_env = (std.process.Environ{
            .block = if (builtin.os.tag == .windows) .global else .{ .slice = std.mem.span(std.c.environ) },
        }).createMap(a) catch std.process.Environ.Map.init(a);
        break :blk &fallback_env.?;
    };

    const pid = getStr(hit.p, "id");
    const slug = try sanitizeSlugAlloc(ar, pid);
    if (slug.len == 0) return null;
    const oc_provider_id = try std.fmt.allocPrint(ar, "kephal-{s}", .{slug});
    const display_name = if (getStr(hit.p, "name").len > 0) getStr(hit.p, "name") else pid;
    const upstream_mid = getStr(hit.m, "id");
    if (upstream_mid.len == 0) return null;
    const model_name = if (getStr(hit.m, "name").len > 0) getStr(hit.m, "name") else upstream_mid;

    // Resolve credential (OAuth for OpenCode Go, Magpie token, or static/$ENV API key).
    const base_url = getStr(hit.p, "base_url");
    const is_oauth = catalog.isOAuthMode(getStr(hit.p, "auth_mode"));
    var resolved_key: []const u8 = "";
    var oauth_org: []const u8 = "";
    if (is_oauth and opencode_oauth.providerSupportsOAuth(pid, if (base_url.len > 0) base_url else final_url)) {
        if (data_dir.len > 0 and !std.mem.eql(u8, data_dir, ":memory:")) {
            if (opencode_oauth.forDataDir(data_dir)) |mgr| {
                if (mgr.resolveBearer(ar, pid, if (base_url.len > 0) base_url else final_url, "")) |b| {
                    resolved_key = b.access;
                    oauth_org = b.org_id;
                } else |_| {}
            } else |_| {}
        }
    }
    if (resolved_key.len == 0) {
        resolved_key = try resolveKeyRef(ar, getStr(hit.p, "api_key"), env_ptr);
    }
    if (catalog.isMagpieProvider(getStr(hit.p, "id"), getStr(hit.p, "api"))) {
        const k = trim(resolved_key);
        resolved_key = if (k.len > 0 and !std.ascii.eqlIgnoreCase(k, "magpie")) k else "magpie-opencode";
    }

    const oauth_bearer_header = is_oauth and (ep.wire == .anthropic or ep.wire == .google) and resolved_key.len > 0;

    var headers: ObjectMap = .empty;
    if (oauth_bearer_header) {
        try headers.put(ar, "Authorization", .{ .string = try std.fmt.allocPrint(ar, "Bearer {s}", .{resolved_key}) });
    }
    if (hit.p.get("headers")) |hv| if (hv == .object) {
        var it = hv.object.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.* != .string) continue;
            const hk = trim(kv.key_ptr.*);
            const val = trim(kv.value_ptr.string);
            if (hk.len == 0 or val.len == 0) continue;
            if (oauth_bearer_header and std.ascii.eqlIgnoreCase(hk, "authorization")) continue;
            try headers.put(ar, hk, .{ .string = val });
        }
    };
    if (oauth_org.len > 0 and !hasHeaderFold(headers, "x-opencode-org-id")) {
        try headers.put(ar, "x-opencode-org-id", .{ .string = oauth_org });
    }
    if (catalog.Url.parse(final_url)) |u| if (catalog.isOpenCodeHost(u.host)) {
        if (!hasHeaderFold(headers, "user-agent")) {
            try headers.put(ar, "User-Agent", .{ .string = catalog.user_agent });
        }
        if (trim(session_hint).len > 0 and !hasHeaderFold(headers, "x-opencode-session")) {
            try headers.put(ar, "x-opencode-session", .{ .string = try std.fmt.allocPrint(ar, "ses_{s}", .{trim(session_hint)}) });
        }
    };

    var settings_obj: ObjectMap = .empty;
    try settings_obj.put(ar, "baseURL", .{ .string = final_url });
    if (oauth_bearer_header) {
        try settings_obj.put(ar, "apiKey", .{ .string = "" });
    } else if (resolved_key.len > 0) {
        try settings_obj.put(ar, "apiKey", .{ .string = resolved_key });
    }

    // Model capabilities & limits for OpenCode 2 Config.ModelEncoded schema.
    var model_obj: ObjectMap = .empty;
    try model_obj.put(ar, "modelID", .{ .string = upstream_mid });
    try model_obj.put(ar, "name", .{ .string = model_name });

    var caps_obj: ObjectMap = .empty;
    try caps_obj.put(ar, "tools", .{ .bool = getBool(hit.m, "tool_calling", true) });
    var in_modal = std.json.Array.init(ar);
    try in_modal.append(.{ .string = "text" });
    if (getBool(hit.m, "input_images", false)) try in_modal.append(.{ .string = "image" });
    try caps_obj.put(ar, "input", .{ .array = in_modal });
    var out_modal = std.json.Array.init(ar);
    try out_modal.append(.{ .string = "text" });
    try caps_obj.put(ar, "output", .{ .array = out_modal });

    var efforts_arr = std.json.Array.init(ar);
    if (hit.m.get("efforts")) |ev| if (ev == .array) {
        for (ev.array.items) |it| if (it == .string) {
            const e = trim(it.string);
            if (e.len > 0) try efforts_arr.append(.{ .string = e });
        };
    };
    const reasoning = getBool(hit.m, "reasoning", false) or efforts_arr.items.len > 0;
    if (reasoning) {
        var r_obj: ObjectMap = .empty;
        try r_obj.put(ar, "supported", .{ .bool = true });
        if (efforts_arr.items.len > 0) try r_obj.put(ar, "effort", .{ .array = efforts_arr });
        try caps_obj.put(ar, "reasoning", .{ .object = r_obj });
    }
    try model_obj.put(ar, "capabilities", .{ .object = caps_obj });

    const ctx_win = getInt(hit.m, "context_window");
    const max_out = getInt(hit.m, "max_tokens");
    if (ctx_win > 0 or max_out > 0) {
        var lim_obj: ObjectMap = .empty;
        if (ctx_win > 0) try lim_obj.put(ar, "context", .{ .integer = ctx_win });
        if (max_out > 0) try lim_obj.put(ar, "output", .{ .integer = max_out });
        try model_obj.put(ar, "limit", .{ .object = lim_obj });
    }

    var models_map: ObjectMap = .empty;
    try models_map.put(ar, upstream_mid, .{ .object = model_obj });

    var prov_obj: ObjectMap = .empty;
    try prov_obj.put(ar, "name", .{ .string = display_name });
    try prov_obj.put(ar, "package", .{ .string = packageForWire(ep.wire) });
    try prov_obj.put(ar, "settings", .{ .object = settings_obj });
    if (headers.count() > 0) try prov_obj.put(ar, "headers", .{ .object = headers });
    try prov_obj.put(ar, "models", .{ .object = models_map });

    var providers_map: ObjectMap = .empty;
    try providers_map.put(ar, oc_provider_id, .{ .object = prov_obj });

    var top_obj: ObjectMap = .empty;
    try top_obj.put(ar, "providers", .{ .object = providers_map });

    const cfg_json = try std.json.Stringify.valueAlloc(a, Value{ .object = top_obj }, .{});
    errdefer a.free(cfg_json);
    const out_pid = try a.dupe(u8, oc_provider_id);
    errdefer a.free(out_pid);
    const out_mid = try a.dupe(u8, upstream_mid);
    errdefer a.free(out_mid);
    const out_var = if (explicit_variant) |v| try a.dupe(u8, v) else null;
    errdefer if (out_var) |v| a.free(v);

    return .{
        .config_content = cfg_json,
        .provider_id = out_pid,
        .model_id = out_mid,
        .variant = out_var,
        .fingerprint = std.hash.Wyhash.hash(0x0c0de5e1, cfg_json),
    };
}

// ── One-time settings.json upgrade for pre-existing model_providers ──────────

fn legacyFullAgents(api: catalog.Api) []const []const u8 {
    return switch (api) {
        .anthropic => &.{ "claude", "pi", "dim" },
        .google => &.{ "pi", "dim" },
        .multi, .magpie => &.{ "codex", "claude", "pi", "dim" },
        .openai_responses, .openai_completions => &.{ "codex", "pi", "dim" },
    };
}

fn canonicalAgentAlias(raw: []const u8) []const u8 {
    const s = trim(raw);
    if (std.ascii.eqlIgnoreCase(s, "claude") or std.ascii.eqlIgnoreCase(s, "claude code")) return "claude";
    if (std.ascii.eqlIgnoreCase(s, "codex") or std.ascii.eqlIgnoreCase(s, "openai")) return "codex";
    if (std.ascii.eqlIgnoreCase(s, "dim") or std.ascii.eqlIgnoreCase(s, "dimagent")) return "dim";
    if (std.ascii.eqlIgnoreCase(s, "pi") or std.ascii.eqlIgnoreCase(s, "pi coding agent")) return "pi";
    if (isOpenCodeAgentName(s)) return "opencode";
    return s;
}

fn arrayHasAgent(items: []const Value, target: []const u8) bool {
    for (items) |it| {
        if (it == .string and std.ascii.eqlIgnoreCase(canonicalAgentAlias(it.string), target)) return true;
    }
    return false;
}

/// One-time migration for on-disk `settings.json`: for providers whose saved
/// `agents` array equals the legacy full set for their API (created before
/// `opencode` joined the shared model pool), append `"opencode"` and stamp
/// `provider_agents_opencode_migrated: true` so subsequent user edits are
/// strictly preserved. Returns `null` when no write is needed.
pub fn migrateSettingsOpenCodeAgentsAlloc(a: Allocator, raw_settings_json: []const u8) !?[]u8 {
    const trimmed = trim(raw_settings_json);
    if (trimmed.len < 2 or trimmed[0] != '{') return null;

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    var parsed = std.json.parseFromSliceLeaky(Value, ar, trimmed, .{}) catch return null;
    if (parsed != .object) return null;
    if (getBool(parsed.object, "provider_agents_opencode_migrated", false)) return null;

    const mp_ptr = parsed.object.getPtr("model_providers") orelse return null;
    if (mp_ptr.* != .array or mp_ptr.array.items.len == 0) return null;

    var upgraded_any = false;
    for (mp_ptr.array.items) |*item| {
        if (item.* != .object) continue;
        const agents_ptr = item.object.getPtr("agents") orelse continue;
        if (agents_ptr.* != .array or agents_ptr.array.items.len == 0) continue;
        if (arrayHasAgent(agents_ptr.array.items, "opencode")) continue;

        const api = catalog.normalizeApi(getStr(item.object, "api"));
        const legacy = legacyFullAgents(api);
        var has_all_legacy = true;
        for (legacy) |req| {
            if (!arrayHasAgent(agents_ptr.array.items, req)) {
                has_all_legacy = false;
                break;
            }
        }
        if (has_all_legacy) {
            try agents_ptr.array.append(.{ .string = "opencode" });
            upgraded_any = true;
        }
    }
    if (!upgraded_any) return null;

    try parsed.object.put(ar, "provider_agents_opencode_migrated", .{ .bool = true });
    return try std.json.Stringify.valueAlloc(a, parsed, .{});
}

test "openCodeRouteAlloc builds OPENCODE_CONFIG_CONTENT for multi, anthropic, google, magpie, and slash IDs" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("TEST_OC_KEY", "sk-go-secret");

    const settings =
        \\{"settings":{"model_providers":[
        \\  {"id":"opencode-go","name":"OpenCode Go","api":"multi","base_url":"https://opencode.ai/inference/go","api_key":"$TEST_OC_KEY","headers":{"X-Custom":"v1"},"enabled":true,"agents":["codex","claude","pi","dim","opencode"],"models":[
        \\    {"id":"subq-savant-1.4-free","name":"SubQ Savant 1.4 Free","enabled":true,"reasoning":true,"efforts":["low","high","max"],"context_window":200000,"max_tokens":32000,"input_images":true,"native_endpoints":["/v1/chat/completions"]},
        \\    {"id":"claude-haiku-5-5","name":"Claude Haiku 5.5","enabled":true,"native_endpoints":["/v1/messages"]},
        \\    {"id":"gpt-6-luna","name":"GPT-6 Luna","enabled":true,"native_endpoints":["/v1/responses"]},
        \\    {"id":"gemini-3-flash","name":"Gemini 3 Flash","enabled":true,"native_endpoints":["/v1beta/generatecontent"]}
        \\  ]},
        \\  {"id":"openrouter","name":"OpenRouter","api":"multi","base_url":"https://openrouter.ai/api/v1","api_key":"sk-or","enabled":true,"models":[
        \\    {"id":"openai/gpt-5.4","name":"GPT-5.4","enabled":true}
        \\  ]},
        \\  {"id":"codex-only","name":"Codex Only","api":"openai-responses","base_url":"https://api.openai.com/v1","api_key":"sk-1","enabled":true,"agents":["codex"],"models":[
        \\    {"id":"gpt-only","enabled":true}
        \\  ]}
        \\]}}
    ;

    // 1. OpenCode Go chat-completions model
    const r1 = (try routeAlloc(a, ":memory:", settings, "opencode-go/subq-savant-1.4-free", "t-123", &env)) orelse return error.ExpectedRoute;
    defer r1.deinit(a);
    try std.testing.expectEqualStrings("kephal-opencode-go", r1.provider_id);
    try std.testing.expectEqualStrings("subq-savant-1.4-free", r1.model_id);
    try std.testing.expect(std.mem.indexOf(u8, r1.config_content, "\"package\":\"@opencode/ai/providers/openai-compatible\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r1.config_content, "\"baseURL\":\"https://opencode.ai/inference/go/openai/v1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r1.config_content, "\"apiKey\":\"sk-go-secret\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r1.config_content, "\"x-opencode-session\":\"ses_t-123\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r1.config_content, "\"X-Custom\":\"v1\"") != null);

    // 2. OpenCode Go Anthropic model normalizes baseURL to /anthropic/v1 (OpenCode appends /messages).
    const r2 = (try routeAlloc(a, ":memory:", settings, "opencode-go/claude-haiku-5-5", "", &env)) orelse return error.ExpectedRoute;
    defer r2.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, r2.config_content, "\"package\":\"@opencode/ai/providers/anthropic\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r2.config_content, "\"baseURL\":\"https://opencode.ai/inference/go/anthropic/v1\"") != null);

    // 3. OpenCode Go Responses model uses @opencode/ai/providers/openai.
    const r3 = (try routeAlloc(a, ":memory:", settings, "opencode-go/gpt-6-luna#high", "", &env)) orelse return error.ExpectedRoute;
    defer r3.deinit(a);
    try std.testing.expectEqualStrings("gpt-6-luna", r3.model_id);
    try std.testing.expectEqualStrings("high", r3.variant.?);
    try std.testing.expect(std.mem.indexOf(u8, r3.config_content, "\"package\":\"@opencode/ai/providers/openai\"") != null);

    // 4. OpenCode Go Google model uses @opencode/ai/providers/google.
    const r4 = (try routeAlloc(a, ":memory:", settings, "opencode-go/gemini-3-flash", "", &env)) orelse return error.ExpectedRoute;
    defer r4.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, r4.config_content, "\"package\":\"@opencode/ai/providers/google\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r4.config_content, "\"baseURL\":\"https://opencode.ai/inference/go/google/v1beta\"") != null);

    // 5. OpenRouter slash-qualified model ID stays intact.
    const r5 = (try routeAlloc(a, ":memory:", settings, "openrouter/openai/gpt-5.4", "", &env)) orelse return error.ExpectedRoute;
    defer r5.deinit(a);
    try std.testing.expectEqualStrings("kephal-openrouter", r5.provider_id);
    try std.testing.expectEqualStrings("openai/gpt-5.4", r5.model_id);
    try std.testing.expect(std.mem.indexOf(u8, r5.config_content, "\"baseURL\":\"https://openrouter.ai/api/v1\"") != null);

    // 6. Provider restricted to non-opencode agent is ignored.
    try std.testing.expect((try routeAlloc(a, ":memory:", settings, "codex-only/gpt-only", "", &env)) == null);
}

test "migrateSettingsOpenCodeAgentsAlloc upgrades legacy full-pool providers once without clobbering custom subsets" {
    const a = std.testing.allocator;
    const raw =
        \\{"model_providers":[
        \\  {"id":"opencode-go","api":"multi","agents":["codex","claude","pi","dim"]},
        \\  {"id":"openai-custom","api":"openai-responses","agents":["codex","pi","dim"]},
        \\  {"id":"claude-only","api":"multi","agents":["claude"]}
        \\]}
    ;
    const migrated = (try migrateSettingsOpenCodeAgentsAlloc(a, raw)) orelse return error.ExpectedMigration;
    defer a.free(migrated);

    const parsed = try std.json.parseFromSlice(Value, a, migrated, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("provider_agents_opencode_migrated").?.bool);
    const list = parsed.value.object.get("model_providers").?.array.items;
    try std.testing.expectEqual(@as(usize, 5), list[0].object.get("agents").?.array.items.len);
    try std.testing.expect(arrayHasAgent(list[0].object.get("agents").?.array.items, "opencode"));
    try std.testing.expectEqual(@as(usize, 4), list[1].object.get("agents").?.array.items.len);
    try std.testing.expect(arrayHasAgent(list[1].object.get("agents").?.array.items, "opencode"));
    // User-restricted subset stays untouched.
    try std.testing.expectEqual(@as(usize, 1), list[2].object.get("agents").?.array.items.len);

    // Idempotent: second run returns null even if the user later removes opencode.
    try std.testing.expect((try migrateSettingsOpenCodeAgentsAlloc(a, migrated)) == null);
}
