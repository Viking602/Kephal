//! Browser-engine NDJSON wire protocol shared 1:1 with `gui/src/rich/browser_shm.zig`
//! and `daemon/src/browser/browser.zig`.
const std = @import("std");
const shared = @import("shared");
const Allocator = std.mem.Allocator;

pub const engine_revision: u32 = 1;

pub const mod_shift: u8 = 1 << 0;
pub const mod_ctrl: u8 = 1 << 1;
pub const mod_alt: u8 = 1 << 2;
pub const mod_cmd: u8 = 1 << 3;

pub const ContextKind = struct {
    kind: []const u8 = "default", // "default" | "private" | "preview"
    workspace: []const u8 = "",
    grant: []const u8 = "",
};

pub const TabSnapshot = struct {
    tab_id: u64 = 0,
    url: []const u8 = "",
    title: []const u8 = "",
    loading: bool = false,
    can_go_back: bool = false,
    can_go_forward: bool = false,
    zoom: f64 = 1.0,
    cursor: []const u8 = "default",
    load_error: []const u8 = "",
    favicon: []const u8 = "",
    context: ContextKind = .{},
    agent_driven: bool = false,
    document: u64 = 0,
    audible: bool = false,
    fullscreen: bool = false,
    muted: bool = false,
};

pub const PageDialog = struct {
    id: u64 = 0,
    kind: []const u8 = "alert",
    origin: []const u8 = "",
    message: []const u8 = "",
    default_text: []const u8 = "",
};

pub const PageContextMenu = struct {
    id: u64 = 0,
    x: i32 = 0,
    y: i32 = 0,
    link: []const u8 = "",
    image: []const u8 = "",
    text: []const u8 = "",
    edit: bool = false,
    edit_flags: ?u32 = null,
};

pub const PageFilePicker = struct {
    id: u64 = 0,
    mode: []const u8 = "open",
    name: []const u8 = "",
    accept: []const []const u8 = &.{},
};

pub const PermissionPrompt = struct {
    id: u64 = 0,
    origin: []const u8 = "",
    top_origin: []const u8 = "",
    kinds: []const []const u8 = &.{},
    is_media: bool = false,
};

pub const DownloadFile = struct {
    id: []const u8 = "",
    tab_id: u64 = 0,
    name: []const u8 = "",
    mime: []const u8 = "",
    bytes: u64 = 0,
    total: u64 = 0,
    state: []const u8 = "waiting",
    path: []const u8 = "",
    source_url: []const u8 = "",
};

pub const HostMsg = struct {
    type: []const u8 = "",

    // Hello
    pid: u32 = 0,
    role: []const u8 = "", // "control" | "surface"
    prompts: bool = false,
    tab_lifecycle: bool = false,
    shm_frames: bool = false,
    texture: []const u8 = "",
    texture_port: []const u8 = "",

    // Tab addressing
    tab_id: u64 = 0,
    tab_ids: ?[]const u64 = null,

    // OpenTab / Navigate / Resize (accepts both width_pt/height_pt and legacy width/height)
    url: []const u8 = "",
    width_pt: f32 = 0,
    height_pt: f32 = 0,
    width: f32 = 0,
    height: f32 = 0,
    scale: f32 = 0,
    focused: ?bool = null,
    context: ?ContextKind = null,
    agent_driven: bool = false,
    isolated: bool = false,
    keep_alive: bool = false,

    // Lifecycle / Reload / Zoom / Theme / FPS
    active: bool = false,
    frozen: bool = false,
    ignore_cache: bool = false,
    factor: f64 = 0,
    dark: bool = false,
    fps: u32 = 0,
    language: []const u8 = "",

    // Pointer & Keyboard & IME
    x: f32 = 0,
    y: f32 = 0,
    dx: f32 = 0,
    dy: f32 = 0,
    precise: bool = false,
    mods: u8 = 0,
    leave: bool = false,
    button: []const u8 = "",
    up: bool = false,
    clicks: u32 = 0,
    down: bool = false,
    repeat: bool = false,
    raw: bool = false,
    physical: []const u8 = "",
    text: []const u8 = "",
    named: []const u8 = "",
    commit: []const u8 = "",
    preedit: []const u8 = "",
    caret: ?i64 = null,
    cmd: []const u8 = "",

    // Find
    query: []const u8 = "",
    forward: bool = false,
    match_case: bool = false,
    find_next: bool = false,
    clear_selection: bool = false,

    // CDP
    request_id: u64 = 0,
    method: []const u8 = "",
    params: ?std.json.Value = null,
    session_id: []const u8 = "",

    // FrameRead ack
    pool: u64 = 0,
    frame_id: u64 = 0,

    // Dialog / Permission / FilePicker answers
    id: u64 = 0,
    accept: bool = false,
    allow: bool = false,
    dismiss: bool = false,
    persist: bool = false,
    path: []const u8 = "",
    paths: ?[]const []const u8 = null,

    pub fn effectiveWidthPt(self: HostMsg) f32 {
        return if (self.width_pt > 0) self.width_pt else self.width;
    }

    pub fn effectiveHeightPt(self: HostMsg) f32 {
        return if (self.height_pt > 0) self.height_pt else self.height;
    }
};

/// Append a `TabSnapshot` JSON object into `rb`.
pub fn appendTabSnapshot(rb: *shared.json_raw.RawBuilder, a: Allocator, snap: TabSnapshot) !void {
    var f = true;
    try rb.beginObject(a);
    try rb.fieldInt(a, &f, "tab_id", snap.tab_id);
    try rb.fieldString(a, &f, "url", snap.url);
    try rb.fieldString(a, &f, "title", snap.title);
    try rb.fieldBool(a, &f, "loading", snap.loading);
    try rb.fieldBool(a, &f, "can_go_back", snap.can_go_back);
    try rb.fieldBool(a, &f, "can_go_forward", snap.can_go_forward);
    try appendFloatField(rb, a, &f, "zoom", snap.zoom);
    try rb.fieldString(a, &f, "cursor", if (snap.cursor.len > 0) snap.cursor else "default");
    if (snap.load_error.len > 0) try rb.fieldString(a, &f, "load_error", snap.load_error);
    if (snap.favicon.len > 0) try rb.fieldString(a, &f, "favicon", snap.favicon);
    if (snap.context.kind.len > 0) {
        try rb.fieldKey(a, &f, "context");
        var cf = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &cf, "kind", snap.context.kind);
        if (snap.context.workspace.len > 0) try rb.fieldString(a, &cf, "workspace", snap.context.workspace);
        if (snap.context.grant.len > 0) try rb.fieldString(a, &cf, "grant", snap.context.grant);
        try rb.endObject(a);
    }
    if (snap.agent_driven) try rb.fieldBool(a, &f, "agent_driven", true);
    if (snap.document > 0) try rb.fieldInt(a, &f, "document", snap.document);
    if (snap.audible) try rb.fieldBool(a, &f, "audible", true);
    if (snap.fullscreen) try rb.fieldBool(a, &f, "fullscreen", true);
    if (snap.muted) try rb.fieldBool(a, &f, "muted", true);
    try rb.endObject(a);
}

pub fn appendFloatField(rb: *shared.json_raw.RawBuilder, a: Allocator, first: *bool, key: []const u8, val: f64) !void {
    try rb.fieldKey(a, first, key);
    const clean = if (std.math.isFinite(val)) val else 0.0;
    var tmp: [64]u8 = undefined;
    const s = std.fmt.bufPrint(&tmp, "{d}", .{clean}) catch "0";
    try rb.appendRaw(a, s);
}

/// Fast-path NDJSON line encoder for `shm_frame` (called on every painted frame).
pub fn encodeShmFrameLine(buf: *[320]u8, tab_id: u64, pool: u64, slot: u32, frame_id: u64, width: u32, height: u32, scale: f32) []const u8 {
    const clean_scale: f32 = if (std.math.isFinite(scale)) scale else 1.0;
    return std.fmt.bufPrint(
        buf,
        "{{\"type\":\"shm_frame\",\"tab_id\":{d},\"pool\":{d},\"slot\":{d},\"frame_id\":{d},\"width\":{d},\"height\":{d},\"scale\":{d}}}\n",
        .{ tab_id, pool, slot, frame_id, width, height, clean_scale },
    ) catch unreachable;
}

/// Fast-path NDJSON line encoder for `shm_pool`.
pub fn encodeShmPoolLine(
    a: Allocator,
    tab_id: u64,
    pool: u64,
    shm_name: []const u8,
    slots: u32,
    width: u32,
    height: u32,
    stride: u32,
    slot_bytes: u64,
    pixel_fmt: []const u8,
) ![]u8 {
    var rb: shared.json_raw.RawBuilder = .{};
    errdefer rb.deinit(a);
    var f = true;
    try rb.beginObject(a);
    try rb.fieldString(a, &f, "type", "shm_pool");
    try rb.fieldInt(a, &f, "tab_id", tab_id);
    try rb.fieldInt(a, &f, "pool", pool);
    try rb.fieldString(a, &f, "shm_name", shm_name);
    try rb.fieldInt(a, &f, "slots", slots);
    try rb.fieldInt(a, &f, "width", width);
    try rb.fieldInt(a, &f, "height", height);
    try rb.fieldInt(a, &f, "stride", stride);
    try rb.fieldInt(a, &f, "slot_bytes", slot_bytes);
    try rb.fieldString(a, &f, "pixel_fmt", pixel_fmt);
    try rb.endObject(a);
    try rb.appendByte(a, '\n');
    return rb.buf.toOwnedSlice(a);
}

/// Retire a mapping without invalidating a new pool for the same tab.
pub fn encodeShmReleaseLine(buf: *[96]u8, tab_id: u64, pool: u64) []const u8 {
    return std.fmt.bufPrint(buf, "{{\"type\":\"shm_release\",\"tab_id\":{d},\"pool\":{d}}}\n", .{ tab_id, pool }) catch unreachable;
}

/// Fast-path NDJSON line encoder for `tab_cursor`.
pub fn encodeTabCursorLine(a: Allocator, tab_id: u64, cursor: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "{{\"type\":\"tab_cursor\",\"tab_id\":{d},\"cursor\":\"{s}\"}}\n", .{ tab_id, cursor });
}

test "wire NDJSON fast-path encoders produce valid JSON" {
    const a = std.testing.allocator;
    var frame_buf: [320]u8 = undefined;
    const f_line = encodeShmFrameLine(&frame_buf, 7, 3, 1, 99, 1280, 800, 2.0);
    const parsed_f = try std.json.parseFromSlice(std.json.Value, a, std.mem.trimEnd(u8, f_line, "\n"), .{});
    defer parsed_f.deinit();
    try std.testing.expectEqualStrings("shm_frame", parsed_f.value.object.get("type").?.string);
    try std.testing.expectEqual(@as(i64, 99), parsed_f.value.object.get("frame_id").?.integer);
    const max = std.math.maxInt(u64);
    const dim = std.math.maxInt(u32);
    for ([_]f32{ -std.math.floatMax(f32), -std.math.floatTrueMin(f32), std.math.inf(f32) }) |scale| {
        const line = encodeShmFrameLine(&frame_buf, max, max, dim, max, dim, dim, scale);
        try std.testing.expect(std.mem.endsWith(u8, line, "}\n"));
    }

    const p_line = try encodeShmPoolLine(a, 7, 3, "/tmp/a.shm", 3, 1280, 800, 5120, 4096000, "bgra");
    defer a.free(p_line);
    const parsed_p = try std.json.parseFromSlice(std.json.Value, a, std.mem.trimEnd(u8, p_line, "\n"), .{});
    defer parsed_p.deinit();
    try std.testing.expectEqualStrings("bgra", parsed_p.value.object.get("pixel_fmt").?.string);

    var buf: [96]u8 = undefined;
    const release = encodeShmReleaseLine(&buf, std.math.maxInt(u64), std.math.maxInt(u64));
    try std.testing.expectEqualStrings("{\"type\":\"shm_release\",\"tab_id\":18446744073709551615,\"pool\":18446744073709551615}\n", release);
}
