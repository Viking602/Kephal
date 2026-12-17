//! Magpie auto-sync: writes the models that providers.detect_magpie found on the
//! local gateway into settings.model_providers. Port of Go applyLocalMagpieSyncStatus,
//! mergeSyncedMagpieModels and nextUniqueModelProviderID (internal/app/magpie.go, adcd38f).
//!
//! Rules (as in Go):
//! - Only a running gateway with models and no error is synced.
//! - An existing Magpie provider for the same root URL is refreshed only when it is
//!   enabled. Its own fields (name, key, headers, agents) stay. Each model keeps its
//!   enabled flag and agents; models that the gateway no longer lists are removed.
//! - A new provider is added only when auto_sync_local_magpie is on. Unset means on.
//! - Settings are saved only when the model list changed.
const std = @import("std");
const catalog = @import("catalog.zig");
const magpie = @import("magpie.zig");
const Allocator = std.mem.Allocator;

/// Runtimes that run Magpie providers (Go RuntimeIDsSupportingProviderAPI(magpie)).
pub const magpie_agents = [_][]const u8{ "codex", "claude", "pi", "dim", "opencode" };

/// The stored model shape (gui CustomModelEntry). Used to compare and to write.
const StoredModel = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    enabled: bool = false,
    reasoning: bool = false,
    efforts: ?[]const []const u8 = null,
    service_tiers: ?[]const catalog.ServiceTierOption = null,
    default_service_tier: []const u8 = "",
    context_window: i64 = 0,
    max_tokens: i64 = 0,
    input_images: bool = false,
    tool_calling: ?bool = null,
    owned_by: []const u8 = "",
    is_group: bool = false,
    native_endpoints: ?[]const []const u8 = null,
    agents: ?[]const []const u8 = null,
};

fn str(o: std.json.ObjectMap, key: []const u8) []const u8 {
    const v = o.get(key) orelse return "";
    return if (v == .string) std.mem.trim(u8, v.string, " \t\r\n") else "";
}

fn boolOr(o: std.json.ObjectMap, key: []const u8, default: bool) bool {
    const v = o.get(key) orelse return default;
    return if (v == .bool) v.bool else default;
}

pub fn isMagpieAgent(id: []const u8) bool {
    for (magpie_agents) |m| if (std.ascii.eqlIgnoreCase(m, id)) return true;
    return false;
}

/// Go NormalizeCustomModelAgents(magpie, agents): known runtimes only, no duplicates; null when empty.
fn normalizeAgents(ar: Allocator, v: ?std.json.Value) !?[]const []const u8 {
    const x = v orelse return null;
    if (x != .array) return null;
    var out: std.ArrayList([]const u8) = .empty;
    for (x.array.items) |it| {
        if (it != .string) continue;
        const id = try std.ascii.allocLowerString(ar, std.mem.trim(u8, it.string, " \t"));
        if (!isMagpieAgent(id)) continue;
        for (out.items) |o| {
            if (std.mem.eql(u8, o, id)) break;
        } else try out.append(ar, id);
    }
    return if (out.items.len == 0) null else out.items;
}

fn toStored(e: catalog.Entry) StoredModel {
    return .{
        .id = e.id,
        .name = e.name,
        .enabled = true,
        .reasoning = e.reasoning,
        .efforts = e.efforts,
        .service_tiers = e.service_tiers,
        .default_service_tier = e.default_service_tier,
        .context_window = @max(0, e.context_window),
        .max_tokens = @max(0, e.max_tokens),
        .input_images = e.input_images,
        .tool_calling = e.tool_calling,
        .owned_by = e.owned_by,
        .is_group = e.isRoutingGroup(),
        .native_endpoints = e.native_endpoints,
    };
}

/// Go mergeSyncedMagpieModels: the discovered list, with enabled and agents kept from
/// the existing entry of the same ID.
fn mergeModels(ar: Allocator, existing: ?std.json.Value, discovered: []const catalog.Entry) ![]StoredModel {
    var cur: std.StringHashMapUnmanaged(std.json.ObjectMap) = .empty;
    if (existing) |ex| if (ex == .array) for (ex.array.items) |it| {
        if (it != .object) continue;
        const id = str(it.object, "id");
        if (id.len == 0) continue;
        try cur.put(ar, try std.ascii.allocLowerString(ar, id), it.object);
    };
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var out: std.ArrayList(StoredModel) = .empty;
    for (discovered) |d| {
        const key = try std.ascii.allocLowerString(ar, std.mem.trim(u8, d.id, " \t"));
        if (key.len == 0 or seen.contains(key)) continue;
        try seen.put(ar, key, {});
        var m = toStored(d);
        if (cur.get(key)) |o| {
            m.enabled = boolOr(o, "enabled", false);
            m.agents = try normalizeAgents(ar, o.get("agents"));
        }
        try out.append(ar, m);
    }
    return out.items;
}

/// A canonical JSON form of a model list, for change detection.
fn canonicalAlloc(ar: Allocator, list: ?std.json.Value) ![]const u8 {
    const v = list orelse return "[]";
    const raw = try std.json.Stringify.valueAlloc(ar, v, .{});
    const parsed = std.json.parseFromSliceLeaky([]const StoredModel, ar, raw, .{ .ignore_unknown_fields = true }) catch return raw;
    return std.json.Stringify.valueAlloc(ar, parsed, .{ .emit_null_optional_fields = false });
}

fn toValue(ar: Allocator, x: anytype) !std.json.Value {
    const raw = try std.json.Stringify.valueAlloc(ar, x, .{ .emit_null_optional_fields = false });
    return std.json.parseFromSliceLeaky(std.json.Value, ar, raw, .{});
}

/// Go nextUniqueModelProviderID(existing, "magpie").
fn nextUniqueId(ar: Allocator, providers: []const std.json.Value) ![]const u8 {
    var n: usize = 1;
    while (true) : (n += 1) {
        const cand = if (n == 1) "magpie" else try std.fmt.allocPrint(ar, "magpie-{d}", .{n});
        const used = for (providers) |p| {
            if (p == .object and std.ascii.eqlIgnoreCase(str(p.object, "id"), cand)) break true;
        } else false;
        if (!used) return cand;
    }
}

/// Applies the detection result to the settings object (the bare settings, not the
/// {"settings":...} wrapper). Returns true when model_providers changed.
pub fn apply(ar: Allocator, settings: *std.json.ObjectMap, st: magpie.Status) !bool {
    return try applyProvider(ar, settings, st) != null;
}

/// Return just the changed provider for a scoped write under the actor lock.
pub fn applyProvider(ar: Allocator, settings: *std.json.ObjectMap, st: magpie.Status) !?std.json.Value {
    if (!st.running or st.@"error".len > 0 or st.models.len == 0) return null;
    const root = catalog.magpieRoot(st.base_url);
    if (root.len == 0) return null;

    var providers: std.json.Array = if (settings.get("model_providers")) |v| (if (v == .array) v.array else .init(ar)) else .init(ar);
    for (providers.items) |*p| {
        if (p.* != .object) continue;
        if (!catalog.isMagpieProvider(str(p.object, "id"), str(p.object, "api"))) continue;
        if (!std.ascii.eqlIgnoreCase(catalog.magpieRoot(str(p.object, "base_url")), root)) continue;
        if (!boolOr(p.object, "enabled", false)) return null;
        const merged = try mergeModels(ar, p.object.get("models"), st.models);
        const next = try toValue(ar, merged);
        const before = try canonicalAlloc(ar, p.object.get("models"));
        const after = try canonicalAlloc(ar, next);
        if (std.mem.eql(u8, before, after)) return null;
        try p.object.put(ar, "models", next);
        try settings.put(ar, "model_providers", .{ .array = providers });
        return p.*;
    }

    if (!boolOr(settings.*, "auto_sync_local_magpie", true)) return null;
    const models = try mergeModels(ar, null, st.models);
    const prov = try toValue(ar, .{
        .id = try nextUniqueId(ar, providers.items),
        .name = "Magpie (Local Gateway)",
        .api = "multi",
        .base_url = root,
        .enabled = true,
        .agents = magpie_agents,
        .models = models,
    });
    try providers.append(prov);
    try settings.put(ar, "model_providers", .{ .array = providers });
    return prov;
}

test "magpie sync merges models without overwriting user choices" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const found = [_]catalog.Entry{
        .{ .id = "zz-model", .name = "ZZ" },
        .{ .id = "group/coding", .name = "Coding", .is_group = true },
    };
    const st: magpie.Status = .{ .running = true, .base_url = "http://127.0.0.1:3425", .models = &found };

    // Refresh an enabled provider: keep the user's flags and fields, drop gone models.
    var s1 = try std.json.parseFromSliceLeaky(std.json.Value, ar,
        \\{"model_providers":[{"id":"my-gw","name":"Mine","api":"magpie","base_url":"http://127.0.0.1:3425/v1","api_key":"k","enabled":true,
        \\  "models":[{"id":"ZZ-model","enabled":false,"agents":["claude","agy","claude"]},{"id":"gone","enabled":true}]}]}
    , .{});
    try std.testing.expect(try apply(ar, &s1.object, st));
    const p = s1.object.get("model_providers").?.array.items[0].object;
    try std.testing.expectEqualStrings("Mine", p.get("name").?.string);
    try std.testing.expectEqualStrings("k", p.get("api_key").?.string);
    const ms = p.get("models").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), ms.len);
    try std.testing.expectEqualStrings("zz-model", ms[0].object.get("id").?.string);
    try std.testing.expect(!ms[0].object.get("enabled").?.bool);
    try std.testing.expectEqual(@as(usize, 1), ms[0].object.get("agents").?.array.items.len);
    try std.testing.expect(ms[1].object.get("enabled").?.bool and ms[1].object.get("is_group").?.bool);
    // The same result again is no change.
    try std.testing.expect(!try apply(ar, &s1.object, st));

    // A disabled provider stays as it is.
    var s2 = try std.json.parseFromSliceLeaky(std.json.Value, ar,
        \\{"model_providers":[{"id":"magpie","api":"magpie","base_url":"http://127.0.0.1:3425","enabled":false,"models":[]}]}
    , .{});
    try std.testing.expect(!try apply(ar, &s2.object, st));

    // No provider: only with auto_sync_local_magpie on (unset means on); the ID avoids a clash.
    var s3 = try std.json.parseFromSliceLeaky(std.json.Value, ar, "{\"auto_sync_local_magpie\":false,\"model_providers\":[{\"id\":\"magpie\",\"api\":\"openai-completions\"}]}", .{});
    try std.testing.expect(!try apply(ar, &s3.object, st));
    try s3.object.put(ar, "auto_sync_local_magpie", .{ .bool = true });
    try std.testing.expect(try apply(ar, &s3.object, st));
    const np = s3.object.get("model_providers").?.array.items[1].object;
    try std.testing.expectEqualStrings("magpie-2", np.get("id").?.string);
    try std.testing.expectEqualStrings("multi", np.get("api").?.string);
    try std.testing.expectEqualStrings("http://127.0.0.1:3425", np.get("base_url").?.string);
    try std.testing.expectEqual(@as(usize, 5), np.get("agents").?.array.items.len);

    // A failed probe changes nothing.
    try std.testing.expect(!try apply(ar, &s3.object, .{ .running = false, .base_url = "http://127.0.0.1:3425", .models = &found }));
}
