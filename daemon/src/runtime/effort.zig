//! Values understood by Kephal. The model catalog, not this vocabulary,
//! determines the choices available to the user.
const std = @import("std");
const Str = []const u8;

pub fn normalize(raw: Str) ?Str {
    const value = std.mem.trim(u8, raw, " \t\r\n");
    if (value.len == 0) return "";
    inline for (.{ "low", "medium", "high", "xhigh", "max", "ultra", "persistent" }) |level| {
        if (std.ascii.eqlIgnoreCase(value, level)) return level;
    }
    return null;
}

pub fn isPersistent(value: Str) bool {
    return std.ascii.eqlIgnoreCase(std.mem.trim(u8, value, " \t\r\n"), "persistent");
}

// Sharing ChatGPT credentials does not give another CLI Codex's long-running mode.
pub fn forRuntime(runtime: Str, value: Str) Str {
    if (!isPersistent(value)) return value;
    return if (std.ascii.eqlIgnoreCase(runtime, "codex")) "persistent" else "";
}

pub fn inherited(configured_model: Str, model: Str, value: Str) Str {
    if (isPersistent(value) and !std.mem.eql(u8, configured_model, model)) return "";
    return value;
}

/// A saved choice can outlive the CLI or an account change. Only inspect the
/// cached catalog for this mode. An unavailable probe at startup must not erase
/// an explicit choice for a model Codex has not reported yet.
pub fn resolve(a: std.mem.Allocator, probe: Str, runtime: Str, model: Str, raw: Str) !Str {
    const value = forRuntime(runtime, raw);
    if (!isPersistent(value)) return value;
    const Model = struct {
        id: Str = "",
        is_default: bool = false,
        custom_provider_id: Str = "",
        efforts: ?[]const Str = null,
    };
    const Probe = struct { codex: ?struct { Models: ?[]const Model = null } = null };
    const parsed = std.json.parseFromSlice(Probe, a, probe, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return value,
    };
    defer parsed.deinit();
    const codex = parsed.value.codex orelse return value;
    for (codex.Models orelse &.{}) |m| {
        if (if (model.len == 0) !m.is_default else !std.mem.eql(u8, m.id, model)) continue;
        if (m.custom_provider_id.len != 0) return "";
        for (m.efforts orelse &.{}) |level| if (isPersistent(level)) return value;
        return "";
    }
    return value;
}
