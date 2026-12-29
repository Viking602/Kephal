//! Asynchronous provider creation and refresh. Jobs own just an ID and
//! progress. The settings snapshot owns the connection details and credentials.
const std = @import("std");
const root = @import("desktop.zig");
const actions = @import("actions.zig");
const data = @import("data.zig");
const p = root.app.protocol;
const D = root.Desktop;
const Sync = root.settings.ProviderSync;
const Str = root.Str;
const same = root.wb.same;

pub fn prepare(d: *D, id: Str) !*Sync {
    const jobs = &d.catalog.provider_syncs;
    if (jobs.getPtr(id)) |job| return job;
    const key = try d.a.dupe(u8, id);
    errdefer d.a.free(key);
    try jobs.put(d.a, key, .{});
    return jobs.getPtr(key).?;
}

pub fn busy(d: *D, id: Str) bool {
    const job = d.catalog.provider_syncs.get(id) orelse return false;
    return job.busy();
}

pub fn cancel(d: *D, id: Str) void {
    if (d.catalog.provider_syncs.fetchSwapRemove(id)) |kv| d.a.free(kv.key);
}

// Model discovery shares the serial background lane with probes and quotas.
// Defer those until the catalog write (or a failed first fetch), so adding a
// provider doesn't queue discovery behind two unrelated network round trips.
fn refreshCatalog(d: *D) void {
    d.rpc("probe", .{}) catch {};
    d.rpc("providers.quotas", .{}) catch {};
}

pub fn saveTicket(d: *D) ?u64 {
    return if (d.catalog.deferred_settings_save) null else d.catalog.settings_ticket;
}

// A legacy full settings save can be deferred behind a CLI settings edit.
pub fn resumeDeferred(d: *D) void {
    for (d.catalog.provider_syncs.values()) |*job| {
        if (job.ticket == null and job.busy()) job.ticket = d.catalog.settings_ticket;
    }
}

pub fn refresh(d: *D, cfg: p.ProviderConfig) !void {
    if (busy(d, cfg.id)) return;
    const job = try prepare(d, cfg.id);
    job.* = .{
        .phase = .fetching,
        .ticket = try actions.submitProviderFetch(d, cfg),
        .wizard_defaults = if (job.phase == .fetch_failed or job.phase == .empty) job.wizard_defaults else null,
    };
    d.c.requestFrame();
}

fn failed(d: *D, job: *Sync, empty: bool) void {
    const save_failed = job.phase == .saving;
    if (job.added and !save_failed) refreshCatalog(d);
    job.phase = if (save_failed) .save_failed else if (empty) .empty else .fetch_failed;
    job.ticket = null;
    d.c.requestFrame();
    if (save_failed) return; // The normal settings error includes validation details.
    const msg = if (empty)
        d.modal.local("No models returned. Existing models kept.", "供应商未返回模型，已保留原列表。")
    else if (job.added)
        d.modal.local("Provider saved. Model sync failed. Retry in provider settings.", "供应商已保存，模型同步失败，可在供应商设置中重试。")
    else
        d.modal.local("Model sync failed. Existing models kept.", "模型同步失败，已保留原列表。");
    d.noticeKind(if (empty) .info else .err, msg);
}

fn ready(d: *D, job: *Sync) void {
    job.phase = .ready;
    job.ticket = null;
    job.completed_at = d.c.now;
    var buf: [192]u8 = undefined;
    const msg = if (d.modal.language() != .en)
        std.fmt.bufPrint(&buf, "{s}已同步 {d} 个模型", .{ if (job.added) @as(Str, "供应商已添加，") else "", job.count })
    else
        std.fmt.bufPrint(&buf, "{s}Synced {d} models", .{ if (job.added) @as(Str, "Provider added. ") else "", job.count });
    d.noticeKindIcon(.success, msg catch return, .check_circle);
}

fn fetched(d: *D, id: Str, job: *Sync, bytes: Str) !void {
    const a = d.c.temp();
    const response = try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, p.parse_options);
    if (response != .object) return error.InvalidModels;
    if (response.object.get("error")) |err| {
        if (err == .string and err.string.len > 0) return failed(d, job, false);
    }
    const models = try data.discoveredModels(a, d.catalog.settings_json, id, response, job.wizard_defaults);
    if (models.array.items.len == 0) return failed(d, job, true);
    // Validate the entire catalog before replacing anything, including malformed IDs.
    const entries = try std.json.parseFromValueLeaky([]const p.CustomModelEntry, a, models, p.parse_options);
    for (entries) |entry| if (std.mem.trim(u8, entry.id, " \t\r\n").len == 0) return error.InvalidModels;
    try actions.saveProviderModels(d, id, models);
    job.phase = .updating;
    job.count = entries.len;
    job.ticket = saveTicket(d);
}

/// The store applies settings before calling the desktop. A v2 save returns
/// only a receipt, so wait for the matching readback before fetching or showing
/// success. One settings read can confirm several overlapping provider writes.
pub fn consume(d: *D, node: *const root.app.worker.Completion) bool {
    const method = node.method;
    const read = same(method, "settings.get");
    const patch = same(method, "providers.save");
    const fetch = same(method, "providers.fetch_models");
    if (!read and !patch and !fetch and !same(method, "settings.save")) return false;
    const jobs = &d.catalog.provider_syncs;
    for (jobs.keys(), jobs.values()) |id, *job| {
        const ticket = job.ticket orelse continue;
        if (read) {
            if (job.phase != .reading or node.ticket <= ticket or node.ticket < d.catalog.settings_ticket) continue;
        } else if (ticket != node.ticket) continue;
        d.c.requestFrame();
        const result = node.outcome.rpc catch {
            failed(d, job, false);
            if (fetch) return true;
            continue;
        };
        if (result.response.value.@"error" != null) {
            failed(d, job, false);
            if (fetch) return true;
            continue;
        }
        const bytes = result.response.value.result.bytes;
        if (fetch) {
            fetched(d, id, job, bytes) catch failed(d, job, false);
            return true;
        }
        if (patch) {
            _ = std.json.parseFromSliceLeaky(p.SettingsChange, d.c.temp(), bytes, p.parse_options) catch {
                failed(d, job, false);
                continue;
            };
            const initial = job.phase == .saving;
            job.phase = .reading;
            if (initial) {
                d.store.refresh_settings = true;
                return true;
            }
            continue;
        }
        const list = if (d.store.settings) |state| state.value.settings.model_providers orelse &.{} else &.{};
        for (list) |cfg| {
            if (!same(cfg.id, id)) continue;
            if (job.count > 0) {
                if (cfg.models != null and cfg.models.?.len == job.count) ready(d, job) else failed(d, job, false);
            } else {
                job.phase = .fetching;
                job.ticket = actions.submitProviderFetch(d, cfg) catch {
                    failed(d, job, false);
                    break;
                };
            }
            break;
        } else failed(d, job, false);
    }
    return false;
}
