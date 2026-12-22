//! Credential formats shared by account discovery and isolated runtime profiles.
const std = @import("std");
const builtin = @import("builtin");

/// The active Codex login is at the document root. Inactive saved sessions
/// must not influence local status, refresh eligibility or process reuse.
pub const CodexAuthFile = struct {
    auth_mode: ?[]const u8 = null,
    OPENAI_API_KEY: ?[]const u8 = null,
    tokens: ?struct {
        id_token: ?[]const u8 = null,
        access_token: ?[]const u8 = null,
        refresh_token: ?[]const u8 = null,
        account_id: ?[]const u8 = null,
    } = null,
    last_refresh: ?std.json.Value = null,
    personal_access_token: ?[]const u8 = null,
    agent_identity: ?std.json.Value = null,
    bedrock_api_key: ?struct {
        api_key: ?[]const u8 = null,
        region: ?[]const u8 = null,
    } = null,
    bedrock_access_keys: ?struct {
        access_key_id: ?[]const u8 = null,
        secret_access_key: ?[]const u8 = null,
    } = null,

    const Method = enum { oauth, api_key, personal_access_token, agent_identity, bedrock_api_key, bedrock_access_keys, invalid };

    fn present(s: ?[]const u8) bool {
        return std.mem.trim(u8, s orelse "", " \r\n\t").len != 0;
    }

    /// Match Codex's explicit mode first, then its legacy field precedence.
    /// A missing credential in the selected mode cannot activate a stale field.
    pub fn method(self: *const CodexAuthFile) Method {
        const mode = std.mem.trim(u8, self.auth_mode orelse "", " \r\n\t");
        if (std.ascii.eqlIgnoreCase(mode, "agentIdentity")) {
            const v = self.agent_identity orelse return .invalid;
            if (v == .string and present(v.string)) return .agent_identity;
            if (v == .object) {
                const field = @import("shared").fields.trimmedString;
                if (field(v.object, "agent_runtime_id").len != 0 and field(v.object, "agent_private_key").len != 0) return .agent_identity;
            }
            return .invalid;
        }
        if (std.ascii.eqlIgnoreCase(mode, "personalAccessToken") or (mode.len == 0 and self.personal_access_token != null))
            return if (present(self.personal_access_token)) .personal_access_token else .invalid;
        if (std.ascii.eqlIgnoreCase(mode, "bedrockApiKey") or (mode.len == 0 and self.bedrock_api_key != null)) {
            const auth = self.bedrock_api_key orelse return .invalid;
            return if (present(auth.api_key) and present(auth.region)) .bedrock_api_key else .invalid;
        }
        if (std.ascii.eqlIgnoreCase(mode, "bedrockAccessKeys") or (mode.len == 0 and self.bedrock_access_keys != null)) {
            const auth = self.bedrock_access_keys orelse return .invalid;
            return if (present(auth.access_key_id) and present(auth.secret_access_key)) .bedrock_access_keys else .invalid;
        }
        if (std.ascii.eqlIgnoreCase(mode, "apikey") or std.ascii.eqlIgnoreCase(mode, "api_key") or
            (mode.len == 0 and present(self.OPENAI_API_KEY))) return if (present(self.OPENAI_API_KEY)) .api_key else .invalid;
        if (std.ascii.eqlIgnoreCase(mode, "headers")) return .invalid;
        return .oauth;
    }
};

// AGY reads each format under its original name. Keep both when present.
pub const agy_tokens = [_][]const u8{
    "antigravity-oauth-token-unified",
    "antigravity-oauth-token",
};

/// Mirror a credential into a Kephal-owned scratch profile. A missing source
/// invalidates the previous copy. A transient read error must not look like a
/// logout. Concurrent CLI probes must never see an empty or half-written file.
pub fn mirror(a: std.mem.Allocator, io: std.Io, source: []const u8, target: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const bytes = cwd.readFileAlloc(io, source, a, .limited(256 << 10)) catch |err| switch (err) {
        error.FileNotFound => {
            cwd.deleteFile(io, target) catch |remove_err| if (remove_err != error.FileNotFound) return remove_err;
            return;
        },
        else => return err,
    };
    defer a.free(bytes);
    var tmp = try cwd.createFileAtomic(io, target, .{
        .replace = true,
        .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600),
    });
    defer tmp.deinit(io);
    try tmp.file.writeStreamingAll(io, bytes);
    try tmp.replace(io);
}
