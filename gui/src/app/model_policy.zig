//! Model availability and grouping shared by both pickers and provider settings.
const std = @import("std");
const proto = @import("protocol.zig");
const Str = []const u8;

fn same(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

pub const runtime_order = [_]Str{ "codex", "agy", "claude", "dim", "pi", "opencode" };
pub const codex_oauth_shared_agents = [_]Str{ "dim", "pi", "opencode" };

pub fn runtimeID(rt: proto.RuntimeInfo) Str {
    return proto.canonicalRuntimeId(if (rt.ID.len > 0) rt.ID else rt.Name);
}

pub fn findRuntime(runtimes: []const proto.RuntimeInfo, id: Str) ?proto.RuntimeInfo {
    for (runtimes) |rt| {
        if (same(runtimeID(rt), id)) return rt;
    }
    return null;
}

pub fn opencodeInstalled(runtimes: []const proto.RuntimeInfo) bool {
    for (runtimes) |rt| {
        if (same(runtimeID(rt), "opencode") and rt.Available) return true;
    }
    return false;
}

pub fn isOpenCodeGoId(raw: Str) bool {
    const id = std.mem.trim(u8, raw, " \t\r\n");
    return std.ascii.eqlIgnoreCase(id, "opencode-go") or
        std.ascii.startsWithIgnoreCase(id, "opencode-go-") or
        std.ascii.eqlIgnoreCase(id, "opencode_go") or std.ascii.eqlIgnoreCase(id, "opencodego");
}

pub fn isOpenCodeGoUrl(raw: Str) bool {
    return std.ascii.findIgnoreCase(raw, "/inference/go") != null or
        std.ascii.findIgnoreCase(raw, "/zen/go") != null;
}

// These aliases only affect grouping. They do not grant OAuth or agent access.
pub fn isOpenCodeGoProvider(p: proto.ProviderConfig) bool {
    return isOpenCodeGoId(p.id) or isOpenCodeGoUrl(p.base_url) or std.ascii.eqlIgnoreCase(p.name, "OpenCode Go");
}

pub fn isOpenCodeGoProviderId(providers: []const proto.ProviderConfig, id: Str) bool {
    if (id.len == 0) return false;
    if (isOpenCodeGoId(id)) return true;
    for (providers) |p| if (same(p.id, id)) return isOpenCodeGoProvider(p);
    return false;
}

pub fn providerAllowsRuntime(p: proto.ProviderConfig, runtime: Str) bool {
    if (runtime.len == 0 or same(runtime, "agy")) return false;
    for (proto.providerAgents(p)) |ag| {
        if (same(proto.canonicalRuntimeId(ag), runtime)) return true;
    }
    return false;
}

pub fn modelAllowsRuntime(model: proto.CustomModelEntry, runtime: Str) bool {
    if (model.agents) |agents| if (agents.len > 0) {
        for (agents) |ag| {
            if (same(proto.canonicalRuntimeId(ag), runtime)) return true;
        }
        return false;
    };
    return true;
}

pub fn officialAccount(runtime_id: Str, account: proto.AccountInfo) bool {
    if (!account.isUsable()) return false;
    const method = std.mem.trim(u8, account.auth_method, " \r\n\t");
    const endpoint = std.mem.trim(u8, account.endpoint, " \r\n\t");
    if (endpoint.len > 0 and !(std.ascii.eqlIgnoreCase(runtime_id, "dim") and std.ascii.eqlIgnoreCase(method, "oauth"))) return false;
    for ([_]Str{
        "custom_providers", "custom_provider",   "codex_bridge",
        "auth_token",       "api_key",           "apikey",
        "openai_api_key",   "anthropic_api_key", "gemini-api-key",
        "gemini_api_key",   "bearer",            "token",
        "none",             "unknown",
    }) |blocked| {
        if (std.ascii.eqlIgnoreCase(method, blocked)) return false;
    }
    return true;
}

pub fn isSharedCodexTarget(runtime: Str) bool {
    for (codex_oauth_shared_agents) |ag| {
        if (same(runtime, ag)) return true;
    }
    return false;
}

pub fn dedupeKey(a: std.mem.Allocator, provider: Str, model_id: Str) !Str {
    if (provider.len == 0) return model_id;
    return std.fmt.allocPrint(a, "{s}\x00{s}", .{ provider, model_id });
}

pub const Accounts = struct {
    runtimes: []const proto.RuntimeInfo,
    providers: []const proto.ProviderConfig,
    oauth: []const proto.ProviderOAuthStatus,

    pub fn providerExpired(self: Accounts, id: Str) bool {
        if (id.len == 0) return false;
        for (self.providers) |p| {
            if (same(p.id, id)) return proto.providerOAuthExpired(p, self.oauth);
        }
        for (self.oauth) |st| {
            if (same(st.provider_id, id)) return st.isExpired();
        }
        return false;
    }

    pub fn usable(self: Accounts, rt: proto.RuntimeInfo, model: proto.ModelInfo) bool {
        if (model.custom_provider_id.len > 0) return !self.providerExpired(model.custom_provider_id);
        const id = runtimeID(rt);
        const acc = rt.Account orelse return true;
        if (!rt.Available) return false;
        if (same(id, "opencode")) return !proto.modelBelongsToExpiredOAuthProvider(id, model.id, acc);
        if (!officialAccount(id, acc)) return false;
        return !same(id, "pi") or !proto.modelBelongsToExpiredOAuthProvider(id, model.id, acc);
    }

    pub fn runtimeExpired(self: Accounts, id: Str, model: Str) bool {
        if (std.ascii.startsWithIgnoreCase(model, "openai-codex/")) {
            if (same(id, "pi")) {
                if (findRuntime(self.runtimes, "pi")) |rt| if (rt.Account) |acc| {
                    if (proto.modelBelongsToExpiredOAuthProvider("pi", model, acc)) return true;
                    for (acc.oauth_providers orelse &.{}) |op| {
                        if (same(op.id, "openai-codex") and op.isUsable()) return false;
                    }
                };
            }
            const codex = findRuntime(self.runtimes, "codex") orelse return false;
            return if (codex.Account) |acc| !officialAccount("codex", acc) else false;
        }
        const rt = findRuntime(self.runtimes, id) orelse return false;
        const acc = rt.Account orelse return false;
        if (same(id, "opencode")) return proto.modelBelongsToExpiredOAuthProvider(id, model, acc);
        return acc.isExpired() or (same(id, "pi") and proto.modelBelongsToExpiredOAuthProvider(id, model, acc));
    }
};

test "both pickers group OpenCode Go presets including renamed copies and legacy aliases" {
    const t = std.testing;
    for ([_]Str{ "opencode-go", "opencode-go-2", " opencode_go ", "OpenCodeGo" }) |id|
        try t.expect(isOpenCodeGoProvider(.{ .id = id, .name = "My provider" }));
    const providers = [_]proto.ProviderConfig{.{ .id = "custom", .base_url = "https://opencode.ai/inference/go" }};
    try t.expect(isOpenCodeGoProviderId(&providers, "custom"));
    try t.expect(isOpenCodeGoUrl("https://opencode.ai/zen/go/v1"));
    try t.expect(!isOpenCodeGoId("opencode"));
    try t.expect(!providerAllowsRuntime(.{ .id = "system", .api = "jev" }, "codex"));
    try t.expect(!providerAllowsRuntime(.{ .id = "p" }, "agy"));
}
