//! Semantic timeline tools. Decoded payloads borrow the entry and their supplied arena.
const std = @import("std");
const b = @import("mod.zig");
const A = std.mem.Allocator;
const V = std.json.Value;
pub const ToolCategory = enum { read, edit, shell, search, web, browser, subagent, mcp, computer, plan, reasoning, other };
pub const ToolInfo = struct {
    category: ToolCategory,
    icon: b.rich.icons.IconId,
    verb_en: []const u8,
    verb_zh: []const u8,
    // Concrete invocation, independent of the localized action and its operand.
    tool_name: []const u8 = "",
    target: []const u8 = "",
    /// Public website hostname extracted for `.web` / `.browser` rows (e.g. `ask.oceanbase.com`).
    site_host: []const u8 = "",
    read_paths: []const []const u8 = &.{},
    read_start_line: usize = 0,
    read_end_line: usize = 0,
    diff_add: usize = 0,
    diff_del: usize = 0,
    is_plan_update: bool = false,
    listing: bool = false,
    storage: ?std.heap.ArenaAllocator = null,

    pub fn livePhase(self: ToolInfo, title: []const u8) b.ui.kubai_motion.Phase {
        return switch (self.category) {
            .read, .search => .tool_search,
            .edit => .tool_edit,
            .web, .browser => .tool_web,
            .reasoning => .thinking,
            .subagent => .tool_wait,
            else => if (b.contains(self.target, "test") or b.contains(title, "test")) .tool_test else .tool_shell,
        };
    }

    pub fn stepVerb(self: ToolInfo, a: A, lang: b.app.i18n.Language, running: bool) ![]const u8 {
        const en = lang == .en;
        return switch (self.category) {
            .read => if (running) (if (en) "Reading" else "正在读取") else (if (en) "Read" else "已读取"),
            .edit => if (running) (if (en) "Editing" else "正在编辑") else (if (en) "Edited" else "已编辑"),
            .shell => if (running) (if (en) "Running" else "正在执行") else (if (en) "Ran" else "已执行"),
            .search => if (self.listing)
                (if (running) (if (en) "Listing" else "正在列出") else (if (en) "Listed" else "已列出"))
            else if (running) (if (en) "Searching" else "正在搜索") else if (self.target.len == 0) (if (en) "Searched" else "已搜索") else if (en) try std.fmt.allocPrint(a, "Searched for “{s}”", .{self.target}) else try std.fmt.allocPrint(a, "已对“{s}”进行搜索", .{self.target}),
            else => if (en) self.verb_en else self.verb_zh,
        };
    }

    pub fn deinit(self: *ToolInfo) void {
        if (self.storage) |*arena| arena.deinit();
        self.* = undefined;
    }
};

pub fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

pub fn firstLine(s: []const u8) []const u8 {
    const value = trim(s);
    return trim(value[0 .. std.mem.indexOfAny(u8, value, "\r\n") orelse value.len]);
}

pub fn preview(s: []const u8) []const u8 {
    var line = firstLine(s);
    if (std.ascii.findIgnoreCase(line, "\"arguments\"")) |arg| {
        if (std.mem.indexOfScalar(u8, line[0..arg], '{')) |brace| line = trim(line[0..brace]);
    }
    if (line.len == 0 or line[0] == '{' or line[0] == '[' or std.ascii.startsWithIgnoreCase(line, "Arguments:")) return "";
    return boundedLine(line);
}

fn boundedLine(line: []const u8) []const u8 {
    var end = @min(120, line.len);
    while (end < line.len and end > 0 and line[end] & 0xc0 == 0x80) end -= 1;
    return line[0..end];
}

pub const nameIs = b.p.agent_events.nameIs;
pub const oneOf = b.p.agent_events.oneOf;

pub fn field(v: V, names: []const []const u8) V {
    if (v != .object) return .null;
    for (names) |name| {
        if (v.object.get(name)) |item| return item;
        for (v.object.keys(), v.object.values()) |k, item| if (nameIs(k, name)) return item;
    }
    return .null;
}

pub fn string(v: V, names: []const []const u8) []const u8 {
    for (names) |name| {
        const val = field(v, &.{name});
        if (val == .string and val.string.len > 0) return val.string;
    }
    return "";
}

pub fn number(v: V, names: []const []const u8) usize {
    const val = field(v, names);
    return switch (val) {
        .integer => @intCast(@max(0, val.integer)),
        .string => std.fmt.parseInt(usize, val.string, 10) catch 0,
        else => 0,
    };
}

pub const Payload = struct {
    root: V = .null,
    args: V = .null,
    wrapped_server: []const u8 = "",
    wrapped_tool: []const u8 = "",
    trailing: []const u8 = "",
    trailing_raw: []const u8 = "",
};

pub const NamedTool = struct {
    icon: b.rich.icons.IconId,
    verb_en: []const u8,
    verb_zh: []const u8,
};

fn trimNewlines(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, "\r\n");
}

// A tool call can be followed by a newline and an independent result object or prose.
fn leadingJson(a: A, s: []const u8) !Payload {
    const raw = trim(s);
    if (raw.len == 0 or (raw[0] != '{' and raw[0] != '[')) return .{ .trailing = raw, .trailing_raw = trimNewlines(s) };
    var depth: usize = 0;
    var quoted = false;
    var escaped = false;
    for (raw, 0..) |ch, i| {
        if (quoted) {
            if (escaped) escaped = false else if (ch == '\\') escaped = true else if (ch == '"') quoted = false;
            continue;
        }
        switch (ch) {
            '"' => quoted = true,
            '{', '[' => depth += 1,
            '}', ']' => {
                depth -= 1;
                if (depth == 0) {
                    const value = std.json.parseFromSliceLeaky(V, a, raw[0 .. i + 1], .{ .duplicate_field_behavior = .use_last }) catch |err| switch (err) {
                        error.OutOfMemory => return err,
                        else => return .{},
                    };
                    return .{
                        .root = value,
                        .args = value,
                        .trailing = trim(raw[i + 1 ..]),
                        .trailing_raw = trimNewlines(raw[i + 1 ..]),
                    };
                }
            },
            else => {},
        }
    }
    return .{};
}

pub fn payload(a: A, text: []const u8) !Payload {
    var raw = trim(text);
    if (std.ascii.startsWithIgnoreCase(raw, "arguments:")) raw = trim(raw["arguments:".len..]);
    var doc = try leadingJson(a, raw);
    for (0..8) |depth| {
        const srv = string(doc.args, &.{ "server", "serverName", "mcp_server" });
        if (srv.len > 0 and doc.wrapped_server.len == 0) doc.wrapped_server = srv;

        var next_args = field(doc.args, &.{ "arguments", "parameters", "tool_input", "input", "args" });
        if (next_args == .string) next_args = (try leadingJson(a, next_args.string)).root;
        const has_nested = next_args == .object or next_args == .array;

        const explicit_tool = string(doc.args, &.{ "toolName", "tool" });
        const named_tool = string(doc.args, &.{"name"});
        const prev_is_wrapper = doc.wrapped_tool.len == 0 or b.p.agent_events.isWrapper(b.p.agent_events.leaf(doc.wrapped_tool));
        if (explicit_tool.len > 0 and (depth == 0 or has_nested or prev_is_wrapper)) {
            if (prev_is_wrapper) doc.wrapped_tool = explicit_tool;
        } else if (named_tool.len > 0 and (has_nested or (depth > 0 and prev_is_wrapper))) {
            if (prev_is_wrapper) doc.wrapped_tool = named_tool;
            if (!has_nested and depth > 0) {
                doc.args = .null;
                break;
            }
        }

        if (!has_nested) break;
        doc.args = next_args;
    }
    return doc;
}

/// True when `s` is a raw base64-encoded raster image payload (data URI or raw PNG/JPEG/WebP/GIF).
pub fn isBase64ImageBlob(s: []const u8) bool {
    const v = trim(s);
    if (v.len < 32) return false;
    if (std.ascii.startsWithIgnoreCase(v, "data:image/") and std.mem.indexOf(u8, v[0..@min(v.len, 64)], ";base64,") != null) return true;
    if (v.len >= 64) {
        if (std.mem.startsWith(u8, v, "iVBORw0KGgo") or
            std.mem.startsWith(u8, v, "/9j/") or
            std.mem.startsWith(u8, v, "UklGR") or
            std.mem.startsWith(u8, v, "R0lGOD"))
        {
            return true;
        }
    }
    return false;
}

/// Replace any large embedded base64 image strings in raw JSON/text so preview & original views
/// never stall wrapping megabytes of base64 characters.
pub fn redactBase64Images(a: A, raw: []const u8) ![]const u8 {
    if (raw.len < 96) return raw;
    if (std.mem.indexOf(u8, raw, "iVBORw0KGgo") == null and
        std.mem.indexOf(u8, raw, "data:image/") == null and
        std.mem.indexOf(u8, raw, "\"/9j/") == null and
        std.mem.indexOf(u8, raw, "\"UklGR") == null)
    {
        return raw;
    }
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var copied: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '"') {
            var j = i + 1;
            var escaped = false;
            while (j < raw.len) : (j += 1) {
                if (escaped) {
                    escaped = false;
                } else if (raw[j] == '\\') {
                    escaped = true;
                } else if (raw[j] == '"') {
                    break;
                }
            }
            if (j > i + 1) {
                const closed = j < raw.len;
                const inner = raw[i + 1 .. j];
                if (inner.len >= 96 and isBase64ImageBlob(inner)) {
                    try out.appendSlice(a, raw[copied .. i + 1]);
                    const kb = (inner.len * 3 / 4) / 1024;
                    if (!closed) {
                        try out.appendSlice(a, "<truncated image base64 omitted>");
                    } else if (kb > 0) {
                        try out.print(a, "<image base64 omitted, ~{d} KB>", .{kb});
                    } else {
                        try out.appendSlice(a, "<image base64 omitted>");
                    }
                    copied = j;
                }
                i = if (closed) j + 1 else raw.len;
                continue;
            }
        }
        i += 1;
    }
    if (copied == 0) return raw;
    try out.appendSlice(a, raw[copied..]);
    return out.items;
}

/// Decode text results from MCP content arrays, native runtime envelopes and plain stdout.
pub fn outputText(a: A, raw: []const u8) ![]const u8 {
    var rest = trim(raw);
    var parts: std.ArrayList([]const u8) = .empty;
    while (rest.len != 0 and !b.same(rest, "null")) {
        if (rest[0] == '"') {
            const value = std.json.parseFromSliceLeaky([]const u8, a, rest, .{}) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => break,
            };
            try parts.append(a, if (isBase64ImageBlob(value)) "[Image]" else value);
            break;
        }
        if (rest[0] != '{' and rest[0] != '[') {
            try parts.append(a, try redactBase64Images(a, rest));
            break;
        }
        const before_len = parts.items.len;
        const doc = try leadingJson(a, rest);
        if (doc.root == .null) {
            try parts.append(a, try redactBase64Images(a, rest));
            break;
        }
        try collectOutput(a, doc.root, 0, &parts);
        if (parts.items.len == before_len) {
            const consumed_len = rest.len - doc.trailing.len;
            const raw_json = trim(rest[0..consumed_len]);
            if (raw_json.len > 0 and !b.same(raw_json, "{}") and !b.same(raw_json, "[]")) {
                try parts.append(a, try redactBase64Images(a, raw_json));
            }
        }
        rest = doc.trailing;
    }
    return if (parts.items.len == 1) parts.items[0] else try std.mem.join(a, "\n", parts.items);
}

fn collectOutput(a: A, v: V, depth: usize, parts: *std.ArrayList([]const u8)) A.Error!void {
    if (depth >= 12) return;
    switch (v) {
        .string => {
            const s = trim(v.string);
            if (s.len > 0) {
                try parts.append(a, if (isBase64ImageBlob(s)) "[Image]" else try redactBase64Images(a, s));
            }
        },
        .array => for (v.array.items) |part| try collectOutput(a, part, depth + 1, parts),
        .object => {
            const item_type = string(v, &.{"type"});
            const mime = string(v, &.{ "mimeType", "mime_type" });
            if (nameIs(item_type, "image") or std.ascii.startsWithIgnoreCase(mime, "image/")) {
                if (string(v, &.{ "data", "image", "base64" }).len > 0) {
                    try parts.append(a, "[Image]");
                    return;
                }
            }
            const primary = field(v, &.{ "final_summary", "summary", "output", "stdout", "result", "response", "content", "message", "text", "detail", "structuredContent" });
            try collectOutput(a, primary, depth + 1, parts);
            const err_val = field(v, &.{ "error", "stderr" });
            if (err_val != .null) {
                const prev = parts.items.len;
                try collectOutput(a, err_val, depth + 1, parts);
                if (prev > 0 and parts.items.len > prev and b.same(parts.items[prev - 1], parts.items[prev])) {
                    _ = parts.orderedRemove(prev);
                }
            }
        },
        else => {},
    }
}

/// A short result for an expanded trace row. Input-only tool arguments have no result.
pub fn outputPreview(a: A, e: b.p.Entry) ![]const u8 {
    const doc = try payload(a, e.Text);
    const retained = b.fallback(e.OutputTail, b.fallback(e.OutputHead, doc.trailing));
    const raw = if (retained.len > 0) try outputText(a, retained) else blk: {
        var parts: std.ArrayList([]const u8) = .empty;
        try collectOutput(a, field(doc.root, &.{ "output", "stdout", "result", "response", "error", "stderr" }), 0, &parts);
        break :blk try std.mem.join(a, "\n", parts.items);
    };
    // Bound work during animated expansion. Keep enough lookahead past the
    // 4 KiB preview for a trailing PowerShell error ID.
    const sample = raw[0..@min(raw.len, 8192)];
    const output = try b.app.shell_output.repairAlloc(a, sample) orelse raw;
    var lines = std.mem.splitScalar(u8, output, '\n');
    var end: usize = 0;
    for (0..16) |_| {
        const line = lines.next() orelse return output;
        end = @intFromPtr(line.ptr) - @intFromPtr(output.ptr) + line.len;
        if (end >= 4096) {
            end = 4096;
            break;
        }
    }
    if (end == output.len) return output;
    while (end > 0 and output[end] & 0xc0 == 0x80) end -= 1;
    return std.mem.concat(a, u8, &.{ output[0..end], "\n…" });
}

fn collectRawOutput(a: A, v: V, depth: usize, parts: *std.ArrayList([]const u8)) A.Error!void {
    if (depth >= 12) return;
    switch (v) {
        .string => if (trimNewlines(v.string).len > 0) {
            try parts.append(a, trimNewlines(v.string));
        },
        .array => for (v.array.items) |part| try collectRawOutput(a, part, depth + 1, parts),
        .object => {
            const primary = field(v, &.{ "final_summary", "summary", "output", "stdout", "result", "response", "content", "message", "text", "detail", "structuredContent" });
            try collectRawOutput(a, primary, depth + 1, parts);
            const err_val = field(v, &.{ "error", "stderr" });
            if (err_val != .null) {
                const prev = parts.items.len;
                try collectRawOutput(a, err_val, depth + 1, parts);
                if (prev > 0 and parts.items.len > prev and b.same(parts.items[prev - 1], parts.items[prev])) {
                    _ = parts.orderedRemove(prev);
                }
            }
        },
        else => {},
    }
}

fn isToolEnvelopeObject(v: V) bool {
    if (v != .object or v.object.count() == 0) return false;
    var has_payload = false;
    var it = v.object.iterator();
    while (it.next()) |entry| {
        const k = entry.key_ptr.*;
        if (oneOf(k, &.{ "final_summary", "summary", "output", "stdout", "result", "response", "content", "message", "text", "detail", "structuredContent", "error", "stderr" })) {
            has_payload = true;
        } else if (!oneOf(k, &.{ "type", "status", "isError", "is_error", "exitCode", "exit_code", "truncated", "metadata", "meta", "ok", "success" })) {
            return false;
        }
    }
    return has_payload;
}

fn isToolEnvelope(v: V) bool {
    return switch (v) {
        .object => isToolEnvelopeObject(v),
        .array => blk: {
            if (v.array.items.len == 0) break :blk false;
            for (v.array.items) |item| {
                if (item != .object or !isToolEnvelopeObject(item)) break :blk false;
            }
            break :blk true;
        },
        else => false,
    };
}

fn outputTextPreserveIndent(a: A, raw: []const u8) ![]const u8 {
    const trimmed_all = trim(raw);
    if (trimmed_all.len == 0 or b.same(trimmed_all, "null")) return "";
    // Plain code/text output: preserve leading horizontal indentation on line 1.
    if (trimmed_all[0] != '"' and trimmed_all[0] != '{' and trimmed_all[0] != '[') {
        return trimNewlines(raw);
    }
    var rest = trimmed_all;
    var parts: std.ArrayList([]const u8) = .empty;
    while (rest.len != 0 and !b.same(rest, "null")) {
        if (rest[0] == '"') {
            const value = std.json.parseFromSliceLeaky([]const u8, a, rest, .{}) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return trimNewlines(raw),
            };
            try parts.append(a, trimNewlines(value));
            break;
        }
        if (rest[0] != '{' and rest[0] != '[') {
            try parts.append(a, trimNewlines(rest));
            break;
        }
        const before_len = parts.items.len;
        const doc = try leadingJson(a, rest);
        // Only unwrap top-level JSON objects/arrays that match a tool-result envelope;
        // reading a real `.json` file keeps its raw formatted text intact.
        if (doc.root == .null or !isToolEnvelope(doc.root)) {
            if (parts.items.len == 0) return trimNewlines(raw);
            try parts.append(a, trimNewlines(rest));
            break;
        }
        try collectRawOutput(a, doc.root, 0, &parts);
        if (parts.items.len == before_len) {
            const consumed_len = rest.len - doc.trailing.len;
            const raw_json = trim(rest[0..consumed_len]);
            if (raw_json.len > 0 and !b.same(raw_json, "{}") and !b.same(raw_json, "[]")) {
                try parts.append(a, raw_json);
            }
        }
        rest = doc.trailing_raw;
    }
    return if (parts.items.len == 1) parts.items[0] else try std.mem.join(a, "\n", parts.items);
}

fn stripXmlTagWrapper(s: []const u8, open_tag: []const u8, close_tag: []const u8) ?[]const u8 {
    const t = trimNewlines(s);
    if (!std.mem.startsWith(u8, t, open_tag)) return null;
    const after_open = t[open_tag.len..];
    if (after_open.len == 0 or (after_open[0] != '\n' and after_open[0] != '\r')) return null;
    if (!std.mem.endsWith(u8, t, close_tag)) return null;
    return trimNewlines(after_open[0 .. after_open.len - close_tag.len]);
}

pub const ReadOutput = struct {
    text: []const u8 = "",
    truncated: bool = false,
};

/// Indentation-preserving code output for `.read` tool inspections (bounded safely
/// to 300 lines / 32 KiB so large reads scroll smoothly without hard 16-line cuts).
pub fn readOutput(a: A, e: b.p.Entry) !ReadOutput {
    const doc = try payload(a, e.Text);
    const retained = if (trimNewlines(e.OutputTail).len > 0)
        e.OutputTail
    else if (trimNewlines(e.OutputHead).len > 0)
        e.OutputHead
    else
        doc.trailing_raw;
    var raw = if (retained.len > 0) try outputTextPreserveIndent(a, retained) else blk: {
        var parts: std.ArrayList([]const u8) = .empty;
        try collectRawOutput(a, field(doc.root, &.{ "output", "stdout", "result", "response", "error", "stderr" }), 0, &parts);
        break :blk try std.mem.join(a, "\n", parts.items);
    };
    if (stripXmlTagWrapper(raw, "<file>", "</file>")) |inner| raw = inner;
    if (stripXmlTagWrapper(raw, "<content>", "</content>")) |inner| raw = inner;
    const sample = raw[0..@min(raw.len, 32 * 1024)];
    const output = try b.app.shell_output.repairAlloc(a, sample) orelse raw;

    const max_bytes: usize = 32 * 1024;
    const max_lines: usize = 300;
    var lines = std.mem.splitScalar(u8, output, '\n');
    var end: usize = 0;
    var count: usize = 0;
    while (lines.next()) |line| {
        const line_end = @intFromPtr(line.ptr) - @intFromPtr(output.ptr) + line.len;
        count += 1;
        if (count > max_lines or line_end > max_bytes) {
            if (end == 0) end = @min(output.len, max_bytes);
            while (end > 0 and end < output.len and output[end] & 0xc0 == 0x80) end -= 1;
            return .{ .text = output[0..end], .truncated = true };
        }
        end = line_end;
    }
    return .{ .text = output, .truncated = false };
}

fn info(category: ToolCategory) ToolInfo {
    const words: struct { b.rich.icons.IconId, []const u8, []const u8 } = switch (category) {
        .read => .{ .file_text, "Read", "读取" },
        .edit => .{ .pen_line, "Edit", "编辑" },
        .shell => .{ .square_terminal, "Run", "执行命令" },
        .search => .{ .search, "Search", "搜索" },
        .web => .{ .globe, "Web", "网络" },
        .browser => .{ .globe, "Browse", "浏览" },
        .subagent => .{ .bot, "Subagent", "子智能体" },
        .mcp => .{ .plug, "MCP", "MCP 工具" },
        .computer => .{ .monitor, "Computer", "电脑操作" },
        .plan => .{ .list_checks, "Plan", "计划" },
        .reasoning => .{ .brain, "Thinking", "思考" },
        .other => .{ .wrench, "Tool", "工具" },
    };
    return .{ .category = category, .icon = words[0], .verb_en = words[1], .verb_zh = words[2], .is_plan_update = category == .plan };
}

pub fn shortPath(raw: []const u8) []const u8 {
    const path = trim(raw);
    if (path.len == 0) return "";
    if (path[0] == '/' or path[0] == '\\' or (path.len > 1 and path[1] == ':')) {
        if (std.mem.lastIndexOfAny(u8, path, "/\\")) |i| return path[i + 1 ..];
    }
    return if (std.mem.startsWith(u8, path, "./")) path[2..] else path;
}

pub const path_fields: []const []const u8 = &.{ "file_path", "path", "absolutePath", "targetFile", "uri", "filename", "notebook_path" };

/// Locate a plan in a tool-call envelope without mistaking a subagent's "_steps" for one.
pub fn planSteps(v: V) V {
    if (v == .array) return v;
    if (v != .object) return .null;
    const steps = field(v, &.{ "steps", "plan", "todos" });
    if (steps == .array) return steps;
    if (steps == .object) return field(steps, &.{ "steps", "entries", "items" });
    for ([_][]const u8{ "payload", "result", "output", "data" }) |wrapper| {
        const nested = field(v, &.{wrapper});
        const list = field(nested, &.{ "steps", "plan" });
        if (list == .array) return list;
    }
    return .null;
}

fn looksLikePlanSteps(list: V) bool {
    if (list != .array or list.array.items.len == 0) return false;
    for (list.array.items) |item| {
        if (item == .string and trim(item.string).len > 0) return true;
        if (item == .object and trim(string(item, &.{ "step", "title", "content", "text", "activeForm" })).len > 0) return true;
    }
    return false;
}

fn isToolScope(raw_tool: []const u8, keyword: []const u8) bool {
    if (std.mem.indexOfAny(u8, raw_tool, "\r\n") != null) return false;
    if (!b.contains(raw_tool, keyword)) return false;
    var rest = raw_tool;
    while (std.mem.indexOf(u8, rest, " / ")) |cut| {
        if (std.mem.indexOfScalar(u8, trim(rest[0..cut]), ' ') != null) return false;
        rest = rest[cut + 3 ..];
    }
    return std.mem.indexOfScalar(u8, trim(rest), ' ') == null;
}

fn isFileChange(name: []const u8) bool {
    return oneOf(name, &.{ "file changes", "file change", "fileChange", "fileChanges", "changes" });
}

const NamedEntry = struct {
    names: []const []const u8,
    meta: NamedTool,
};

const computer_named_tools = [_]NamedEntry{
    .{ .names = &.{"list_tools"}, .meta = .{ .icon = .wrench, .verb_en = "List desktop tools", .verb_zh = "查看桌面操作工具" } },
    .{ .names = &.{"status"}, .meta = .{ .icon = .activity, .verb_en = "Check desktop driver", .verb_zh = "检查桌面驱动状态" } },
    .{ .names = &.{"check_permissions"}, .meta = .{ .icon = .shield_check, .verb_en = "Check desktop permissions", .verb_zh = "检查桌面权限" } },
    .{ .names = &.{"get_accessibility_tree"}, .meta = .{ .icon = .layers, .verb_en = "Read UI tree", .verb_zh = "读取界面元素树" } },
    .{ .names = &.{ "launch_app", "open_app" }, .meta = .{ .icon = .rocket, .verb_en = "Launch app", .verb_zh = "启动应用" } },
    .{ .names = &.{"list_apps"}, .meta = .{ .icon = .blocks, .verb_en = "List apps", .verb_zh = "列出桌面应用" } },
    .{ .names = &.{"list_windows"}, .meta = .{ .icon = .app_window, .verb_en = "List windows", .verb_zh = "列出桌面窗口" } },
    .{ .names = &.{"get_window_state"}, .meta = .{ .icon = .monitor, .verb_en = "Inspect window", .verb_zh = "获取窗口状态" } },
    .{ .names = &.{ "bring_to_front", "focus_window" }, .meta = .{ .icon = .maximize, .verb_en = "Focus window", .verb_zh = "置顶窗口" } },
    .{ .names = &.{"invoke_menu"}, .meta = .{ .icon = .menu, .verb_en = "Invoke menu", .verb_zh = "调用应用菜单" } },
    .{ .names = &.{"set_window_frame"}, .meta = .{ .icon = .maximize_2, .verb_en = "Resize window", .verb_zh = "调整窗口位置" } },
    .{ .names = &.{"get_desktop_state"}, .meta = .{ .icon = .monitor, .verb_en = "Inspect desktop", .verb_zh = "获取桌面状态" } },
    .{ .names = &.{"verify_state"}, .meta = .{ .icon = .check_circle, .verb_en = "Verify UI state", .verb_zh = "验证界面状态" } },
    .{ .names = &.{"click"}, .meta = .{ .icon = .mouse_pointer_click, .verb_en = "Click element", .verb_zh = "点击桌面元素" } },
    .{ .names = &.{"double_click"}, .meta = .{ .icon = .mouse_pointer_click, .verb_en = "Double-click", .verb_zh = "双击桌面元素" } },
    .{ .names = &.{"right_click"}, .meta = .{ .icon = .mouse_pointer_click, .verb_en = "Right-click", .verb_zh = "右键点击" } },
    .{ .names = &.{"drag"}, .meta = .{ .icon = .mouse_pointer_click, .verb_en = "Drag element", .verb_zh = "拖拽桌面元素" } },
    .{ .names = &.{"type_text"}, .meta = .{ .icon = .keyboard, .verb_en = "Type text", .verb_zh = "输入文本" } },
    .{ .names = &.{"set_value"}, .meta = .{ .icon = .pen_line, .verb_en = "Set field value", .verb_zh = "设置控件内容" } },
    .{ .names = &.{"press_key"}, .meta = .{ .icon = .keyboard, .verb_en = "Press key", .verb_zh = "按下按键" } },
    .{ .names = &.{"hotkey"}, .meta = .{ .icon = .command, .verb_en = "Press shortcut", .verb_zh = "发送快捷键" } },
    .{ .names = &.{"scroll"}, .meta = .{ .icon = .chevrons_up_down, .verb_en = "Scroll window", .verb_zh = "滚动窗口" } },
    .{ .names = &.{"zoom"}, .meta = .{ .icon = .zoom_in, .verb_en = "Zoom view", .verb_zh = "缩放视图" } },
    .{ .names = &.{"get_screen_size"}, .meta = .{ .icon = .monitor, .verb_en = "Get screen size", .verb_zh = "获取屏幕尺寸" } },
    .{ .names = &.{"get_cursor_position"}, .meta = .{ .icon = .locate_fixed, .verb_en = "Get cursor position", .verb_zh = "获取鼠标位置" } },
    .{ .names = &.{"move_cursor"}, .meta = .{ .icon = .locate_fixed, .verb_en = "Move cursor", .verb_zh = "移动鼠标" } },
    .{ .names = &.{"get_agent_cursor_state"}, .meta = .{ .icon = .locate_fixed, .verb_en = "Check agent cursor", .verb_zh = "查看智能体光标" } },
    .{ .names = &.{"start_recording"}, .meta = .{ .icon = .radio, .verb_en = "Start recording", .verb_zh = "开始录制操作" } },
    .{ .names = &.{"stop_recording"}, .meta = .{ .icon = .square, .verb_en = "Stop recording", .verb_zh = "停止录制操作" } },
    .{ .names = &.{"replay_trajectory"}, .meta = .{ .icon = .play, .verb_en = "Replay actions", .verb_zh = "回放操作轨迹" } },
    .{ .names = &.{ "screenshot", "capture_screenshot", "take_screenshot" }, .meta = .{ .icon = .camera, .verb_en = "Capture screenshot", .verb_zh = "截取屏幕" } },
    .{ .names = &.{"close_window"}, .meta = .{ .icon = .window_close, .verb_en = "Close window", .verb_zh = "关闭窗口" } },
};

const browser_named_tools = [_]NamedEntry{
    .{ .names = &.{"list_tools"}, .meta = .{ .icon = .browser, .verb_en = "List browser tools", .verb_zh = "查看浏览器工具" } },
    .{ .names = &.{"browser_status"}, .meta = .{ .icon = .browser, .verb_en = "Check browser status", .verb_zh = "查看浏览器状态" } },
    .{ .names = &.{"browser_handoff"}, .meta = .{ .icon = .user_check, .verb_en = "Hand off browser", .verb_zh = "移交浏览器控制" } },
    .{ .names = &.{"browser_wait_for_control"}, .meta = .{ .icon = .clock, .verb_en = "Wait for browser control", .verb_zh = "等待归还浏览器控制" } },
    .{ .names = &.{"browser_attachments"}, .meta = .{ .icon = .paperclip, .verb_en = "List browser attachments", .verb_zh = "查看可用附件" } },
    .{ .names = &.{"browser_upload"}, .meta = .{ .icon = .upload, .verb_en = "Upload file", .verb_zh = "上传网页文件" } },
    .{ .names = &.{"browser_open"}, .meta = .{ .icon = .browser, .verb_en = "Open browser tab", .verb_zh = "打开网页标签" } },
    .{ .names = &.{"browser_navigate"}, .meta = .{ .icon = .globe, .verb_en = "Navigate page", .verb_zh = "访问网页" } },
    .{ .names = &.{"browser_snapshot"}, .meta = .{ .icon = .eye, .verb_en = "Read page snapshot", .verb_zh = "读取页面快照" } },
    .{ .names = &.{"browser_read_data"}, .meta = .{ .icon = .database, .verb_en = "Read data link", .verb_zh = "读取数据链接" } },
    .{ .names = &.{"browser_extract"}, .meta = .{ .icon = .list_filter, .verb_en = "Extract page data", .verb_zh = "提取页面数据" } },
    .{ .names = &.{"browser_inspect"}, .meta = .{ .icon = .search, .verb_en = "Inspect page control", .verb_zh = "检查页面控件" } },
    .{ .names = &.{"browser_focus"}, .meta = .{ .icon = .locate_fixed, .verb_en = "Focus page control", .verb_zh = "聚焦页面控件" } },
    .{ .names = &.{"browser_check"}, .meta = .{ .icon = .check_circle, .verb_en = "Toggle checkbox", .verb_zh = "切换勾选状态" } },
    .{ .names = &.{"browser_fill"}, .meta = .{ .icon = .pen_line, .verb_en = "Fill input", .verb_zh = "填写输入框" } },
    .{ .names = &.{"browser_type"}, .meta = .{ .icon = .keyboard, .verb_en = "Type in page", .verb_zh = "页面输入文本" } },
    .{ .names = &.{"browser_select"}, .meta = .{ .icon = .list_checks, .verb_en = "Select option", .verb_zh = "选择下拉选项" } },
    .{ .names = &.{"browser_click"}, .meta = .{ .icon = .mouse_pointer_click, .verb_en = "Click page element", .verb_zh = "点击页面元素" } },
    .{ .names = &.{"browser_press"}, .meta = .{ .icon = .keyboard, .verb_en = "Press page key", .verb_zh = "页面按键" } },
    .{ .names = &.{"browser_hover"}, .meta = .{ .icon = .mouse_pointer_click, .verb_en = "Hover page element", .verb_zh = "悬停页面元素" } },
    .{ .names = &.{"browser_scroll"}, .meta = .{ .icon = .chevrons_up_down, .verb_en = "Scroll page", .verb_zh = "滚动网页" } },
    .{ .names = &.{"browser_drag"}, .meta = .{ .icon = .mouse_pointer_click, .verb_en = "Drag on page", .verb_zh = "拖拽页面元素" } },
    .{ .names = &.{"browser_wait"}, .meta = .{ .icon = .clock, .verb_en = "Wait for page", .verb_zh = "等待页面状态" } },
    .{ .names = &.{"browser_frames"}, .meta = .{ .icon = .layers, .verb_en = "List page frames", .verb_zh = "查看页面框架" } },
    .{ .names = &.{"browser_dialog"}, .meta = .{ .icon = .message_square, .verb_en = "Handle page dialog", .verb_zh = "处理网页弹窗" } },
    .{ .names = &.{"browser_batch"}, .meta = .{ .icon = .zap, .verb_en = "Run browser steps", .verb_zh = "批量执行网页操作" } },
    .{ .names = &.{"browser_screenshot"}, .meta = .{ .icon = .camera, .verb_en = "Capture page screenshot", .verb_zh = "截取网页截图" } },
    .{ .names = &.{"browser_close"}, .meta = .{ .icon = .window_close, .verb_en = "Close browser tab", .verb_zh = "关闭网页标签" } },
    .{ .names = &.{"browser_subagent"}, .meta = .{ .icon = .browser, .verb_en = "Run browser task", .verb_zh = "执行浏览器任务" } },
};

const kephal_named_tools = [_]NamedEntry{
    .{ .names = &.{"list_agents"}, .meta = .{ .icon = .bot, .verb_en = "List agents", .verb_zh = "查看可用智能体" } },
    .{ .names = &.{"delegate_task"}, .meta = .{ .icon = .bot, .verb_en = "Delegate task", .verb_zh = "委派子任务" } },
    .{ .names = &.{"subagent_wait"}, .meta = .{ .icon = .clock, .verb_en = "Wait for subagents", .verb_zh = "等待子智能体完成" } },
    .{ .names = &.{"subagent_status"}, .meta = .{ .icon = .activity, .verb_en = "Check subagent status", .verb_zh = "查看子智能体状态" } },
    .{ .names = &.{"subagent_followup"}, .meta = .{ .icon = .message_square, .verb_en = "Follow up subagent", .verb_zh = "向子智能体追问" } },
    .{ .names = &.{"subagent_cancel"}, .meta = .{ .icon = .circle_stop, .verb_en = "Cancel subagent", .verb_zh = "取消子智能体" } },
    .{ .names = &.{"subagent_close"}, .meta = .{ .icon = .check_circle, .verb_en = "Close subagent", .verb_zh = "关闭子智能体" } },
    .{ .names = &.{"thread_list"}, .meta = .{ .icon = .users, .verb_en = "List project sessions", .verb_zh = "查看项目会话" } },
    .{ .names = &.{"thread_history_search"}, .meta = .{ .icon = .search, .verb_en = "Search session history", .verb_zh = "搜索会话历史" } },
    .{ .names = &.{"thread_history_read"}, .meta = .{ .icon = .history, .verb_en = "Read session history", .verb_zh = "读取会话历史" } },
    .{ .names = &.{"session_claim_files"}, .meta = .{ .icon = .lock, .verb_en = "Claim files", .verb_zh = "声明占用文件" } },
    .{ .names = &.{"session_release_files"}, .meta = .{ .icon = .unlock, .verb_en = "Release files", .verb_zh = "释放文件占用" } },
    .{ .names = &.{"message_send"}, .meta = .{ .icon = .send, .verb_en = "Send session message", .verb_zh = "发送会话消息" } },
    .{ .names = &.{"session_messages"}, .meta = .{ .icon = .inbox, .verb_en = "Read session messages", .verb_zh = "读取会话消息" } },
    .{ .names = &.{"task_status"}, .meta = .{ .icon = .list_checks, .verb_en = "Check task status", .verb_zh = "查看任务状态" } },
    .{ .names = &.{"artifact_publish"}, .meta = .{ .icon = .upload, .verb_en = "Publish artifact", .verb_zh = "发布共享产物" } },
    .{ .names = &.{"artifact_read"}, .meta = .{ .icon = .file_text, .verb_en = "Read artifact", .verb_zh = "读取共享产物" } },
    .{ .names = &.{"dag_node_result"}, .meta = .{ .icon = .workflow_dag, .verb_en = "Submit workflow result", .verb_zh = "提交工作流结果" } },
    .{ .names = &.{"flow_list"}, .meta = .{ .icon = .workflow_dag, .verb_en = "List workflows", .verb_zh = "查看工作流模板" } },
    .{ .names = &.{"flow_run"}, .meta = .{ .icon = .play, .verb_en = "Start workflow", .verb_zh = "启动工作流" } },
    .{ .names = &.{"flow_status"}, .meta = .{ .icon = .workflow_dag, .verb_en = "Check workflow status", .verb_zh = "查看工作流状态" } },
    .{ .names = &.{"flow_wait"}, .meta = .{ .icon = .clock, .verb_en = "Wait for workflow", .verb_zh = "等待工作流完成" } },
    .{ .names = &.{"flow_confirm_timeout"}, .meta = .{ .icon = .alert_triangle, .verb_en = "Confirm workflow timeout", .verb_zh = "确认工作流超时" } },
    .{ .names = &.{"flow_resolve"}, .meta = .{ .icon = .check_circle, .verb_en = "Resolve workflow gate", .verb_zh = "审批工作流节点" } },
    .{ .names = &.{"flow_cancel"}, .meta = .{ .icon = .circle_stop, .verb_en = "Cancel workflow", .verb_zh = "取消工作流" } },
};

const builtin_named_tools = [_]NamedEntry{
    .{ .names = &.{ "invoke_subagent", "spawn_agent", "spawn_subagent", "run_subagent", "subagent_start" }, .meta = .{ .icon = .bot, .verb_en = "Launch subagent", .verb_zh = "启动子智能体" } },
    .{ .names = &.{"define_subagent"}, .meta = .{ .icon = .bot, .verb_en = "Define subagent", .verb_zh = "定义子智能体" } },
    .{ .names = &.{"manage_subagents"}, .meta = .{ .icon = .bot, .verb_en = "Manage subagents", .verb_zh = "管理子智能体" } },
    .{ .names = &.{"close_agent"}, .meta = .{ .icon = .check_circle, .verb_en = "Close subagent", .verb_zh = "关闭子智能体" } },
    .{ .names = &.{"wait_agent"}, .meta = .{ .icon = .clock, .verb_en = "Wait for subagent", .verb_zh = "等待子智能体" } },
    .{ .names = &.{"send_message"}, .meta = .{ .icon = .send, .verb_en = "Send agent message", .verb_zh = "发送协作消息" } },
    .{ .names = &.{"send_input"}, .meta = .{ .icon = .send, .verb_en = "Send agent input", .verb_zh = "发送子智能体输入" } },
    .{ .names = &.{ "taskoutput", "task_output" }, .meta = .{ .icon = .file_text, .verb_en = "Read task output", .verb_zh = "读取任务输出" } },
    .{ .names = &.{"swarm"}, .meta = .{ .icon = .users, .verb_en = "Coordinate swarm", .verb_zh = "协调智能体群" } },
    .{ .names = &.{ "manage_task", "task_stop", "stop_task", "kill_shell" }, .meta = .{ .icon = .activity, .verb_en = "Manage task", .verb_zh = "管理后台任务" } },
    .{ .names = &.{ "schedule", "cron_create", "cron_delete", "cron_list", "remote_trigger" }, .meta = .{ .icon = .clock, .verb_en = "Manage schedule", .verb_zh = "管理定时任务" } },
    .{ .names = &.{"run_workflow"}, .meta = .{ .icon = .workflow_dag, .verb_en = "Run workflow", .verb_zh = "执行工作流" } },
    .{ .names = &.{ "generate_image", "image_gen", "imageGeneration" }, .meta = .{ .icon = .sparkles, .verb_en = "Generate image", .verb_zh = "生成图片" } },
    .{ .names = &.{ "list_resources", "list_mcp_resources" }, .meta = .{ .icon = .plug, .verb_en = "List MCP resources", .verb_zh = "查看 MCP 资源" } },
    .{ .names = &.{ "read_resource", "read_mcp_resource" }, .meta = .{ .icon = .file_text, .verb_en = "Read MCP resource", .verb_zh = "读取 MCP 资源" } },
    .{ .names = &.{ "skill", "read_skill" }, .meta = .{ .icon = .sparkles, .verb_en = "Load skill", .verb_zh = "加载技能" } },
    .{ .names = &.{ "lsp", "code_navigation", "find_references", "go_to_definition" }, .meta = .{ .icon = .code, .verb_en = "Inspect code symbol", .verb_zh = "代码符号跳转" } },
    .{ .names = &.{"enter_plan_mode"}, .meta = .{ .icon = .list_checks, .verb_en = "Enter plan mode", .verb_zh = "进入规划模式" } },
    .{ .names = &.{"exit_plan_mode"}, .meta = .{ .icon = .check_circle, .verb_en = "Exit plan mode", .verb_zh = "退出规划模式" } },
    .{ .names = &.{"enter_worktree"}, .meta = .{ .icon = .git_branch, .verb_en = "Create worktree", .verb_zh = "创建工作树" } },
    .{ .names = &.{"exit_worktree"}, .meta = .{ .icon = .git_branch, .verb_en = "Exit worktree", .verb_zh = "退出工作树" } },
    .{ .names = &.{ "tool_search", "search_tools", "list_tools" }, .meta = .{ .icon = .search, .verb_en = "Search tools", .verb_zh = "查找可用工具" } },
    .{ .names = &.{ "memory", "save_memory", "recall_memory", "read_memory", "write_memory" }, .meta = .{ .icon = .brain, .verb_en = "Access memory", .verb_zh = "读写记忆" } },
    .{ .names = &.{ "command_status", "send_command_input", "read_terminal" }, .meta = .{ .icon = .square_terminal, .verb_en = "Inspect command", .verb_zh = "查看命令状态" } },
};

fn lookupNamed(table: []const NamedEntry, name: []const u8) ?NamedTool {
    if (name.len == 0) return null;
    for (table) |entry| {
        if (oneOf(name, entry.names)) return entry.meta;
    }
    return null;
}

pub fn computerToolMeta(name: []const u8) ?NamedTool {
    return lookupNamed(&computer_named_tools, name);
}

pub fn browserToolMeta(name: []const u8) ?NamedTool {
    return lookupNamed(&browser_named_tools, name);
}

pub fn kephalToolMeta(name: []const u8) ?NamedTool {
    return lookupNamed(&kephal_named_tools, name);
}

pub fn builtinToolMeta(name: []const u8) ?NamedTool {
    return lookupNamed(&builtin_named_tools, name);
}

fn isDistinctComputerTool(name: []const u8) bool {
    if (name.len == 0 or nameIs(name, "list_tools") or nameIs(name, "status") or nameIs(name, "scroll") or nameIs(name, "zoom") or nameIs(name, "click") or nameIs(name, "drag")) return false;
    return computerToolMeta(name) != null;
}

fn categoryFor(e: b.p.Entry, raw_tool: []const u8, title: []const u8, doc: Payload) ToolCategory {
    if (isFileChange(title) or isFileChange(e.Kind)) return .edit;
    if (oneOf(title, &.{ "bash", "shell", "execute", "terminal", "powershell", "pwsh", "exec_command", "run_command", "shell_command", "execute_command", "commandExecution" })) return .shell;
    if (nameIs(e.Kind, "plan") or oneOf(title, &.{ "update_steps", "update_plan", "todo_write", "write_todos" })) return .plan;
    if (oneOf(e.Kind, &.{ "reasoning", "thinking" })) return .reasoning;
    if (e.isSubagentEntry()) return .subagent;
    const srv = b.fallback(doc.wrapped_server, string(doc.root, &.{ "server", "serverName" }));
    if (isToolScope(title, "browser") or isToolScope(raw_tool, "browser") or isToolScope(srv, "browser") or (browserToolMeta(title) != null and !nameIs(title, "list_tools"))) return .browser;
    if (isToolScope(title, "computer") or isToolScope(raw_tool, "computer") or b.contains(srv, "computer") or b.contains(title, "cua") or isToolScope(raw_tool, "cua") or isToolScope(srv, "cua") or isDistinctComputerTool(title)) return .computer;
    if (b.contains(title, "web") or oneOf(title, &.{ "fetch", "fetch_url", "open_url", "read_url_content", "webfetch", "google_search", "internet_search" })) return .web;
    if (oneOf(title, &.{ "tool", "result" })) {
        if (std.meta.stringToEnum(ToolCategory, e.Kind)) |category| return category;
    }
    if (oneOf(title, &.{ "read", "read_file", "view_file", "view_file_outline", "view_code_item", "image", "imageView", "view_image", "cat" })) return .read;
    if (oneOf(title, &.{ "edit", "multiedit", "multi_edit", "notebook_edit", "write", "move", "delete", "edit_file", "write_file", "apply_patch", "write_to_file", "replace_file_content", "multi_replace_file_content", "str_replace", "patch", "create_file", "delete_file", "remove_file" })) return .edit;
    if (oneOf(title, &.{ "grep", "rg", "grep_search", "search", "glob", "find", "find_by_name", "ls", "list", "list_dir", "list_directory", "file_search", "search_files" })) return .search;
    if (kephalToolMeta(title) != null or b.contains(e.Title, "mcp") or b.contains(e.Title, " / ") or nameIs(e.Kind, "mcp") or srv.len > 0) return .mcp;
    if (doc.args == .object and looksLikePlanSteps(planSteps(doc.args))) return .plan;
    if (oneOf(title, &.{ "thinking", "think", "reasoning" })) return .reasoning;
    return .other;
}

fn nextWord(rest: *[]const u8) []const u8 {
    const s = trim(rest.*);
    if (s.len == 0) return "";
    const quote = s[0] == '\'' or s[0] == '"';
    const start: usize = @intFromBool(quote);
    const end = if (quote) (std.mem.indexOfScalar(u8, s[1..], s[0]) orelse s.len - 1) + 1 else std.mem.indexOfAny(u8, s, " \t\r\n") orelse s.len;
    rest.* = trim(s[@min(end + start, s.len)..]);
    return s[start..end];
}

// Codex quotes a command as one shell word. A single PowerShell script can
// alternate '...' and "..." fragments (including literal quote characters).
// Decode the wrapper only, without expanding variables or evaluating the script.
fn unquoteScript(a: A, raw: []const u8) ![]const u8 {
    if (raw.len < 2 or (raw[0] != '\'' and raw[0] != '"')) return raw;
    const end = raw[raw.len - 1];
    if (end != '\'' and end != '"') return raw;
    const fallback = if (raw[0] == end) raw[1 .. raw.len - 1] else raw;
    if (std.mem.indexOf(u8, raw, "'\"") == null and std.mem.indexOf(u8, raw, "\"'") == null and
        std.mem.indexOf(u8, raw, "\\\"") == null) return fallback;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) {
        const quote = raw[i];
        if (quote != '\'' and quote != '"') return fallback;
        i += 1;
        while (i < raw.len and raw[i] != quote) : (i += 1) {
            if (quote == '"' and raw[i] == '\\' and i + 1 < raw.len and
                (raw[i + 1] == '"' or raw[i + 1] == '\\' or raw[i + 1] == '$')) i += 1;
            try out.append(a, raw[i]);
        }
        if (i == raw.len) return fallback;
        i += 1;
    }
    return out.items;
}

// Find a statement boundary outside quoted strings, e.g. $env:PATH="a;b".
fn statement(rest: *[]const u8, separator: u8) []const u8 {
    const src = rest.*;
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < src.len) : (i += 1) {
        const ch = src[i];
        if (quote != 0) {
            if (quote == '"' and ch == '\\' and i + 1 < src.len) {
                i += 1;
            } else if (ch == quote) {
                quote = 0;
            }
        } else if (ch == '"' or ch == '\'') {
            quote = ch;
        } else if (ch == separator or ch == '\n') {
            rest.* = trim(src[i + 1 ..]);
            return trim(src[0..i]);
        }
    }
    rest.* = "";
    return trim(src);
}

fn isPosixIdentStart(ch: u8) bool {
    return std.ascii.isAlphabetic(ch) or ch == '_';
}

fn isPosixIdentChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

/// True when `line` is solely a POSIX variable assignment (`NAME=VALUE`) with no
/// trailing command on the same statement (so `FOO=1 pytest` is NOT skipped).
fn isPosixAssignmentOnly(line: []const u8) bool {
    if (line.len < 2 or !isPosixIdentStart(line[0])) return false;
    var i: usize = 1;
    while (i < line.len and isPosixIdentChar(line[i])) : (i += 1) {}
    if (i >= line.len or line[i] != '=') return false;
    i += 1;
    var quote: u8 = 0;
    var parens: usize = 0;
    while (i < line.len) : (i += 1) {
        const ch = line[i];
        if (quote != 0) {
            if (quote == '"' and ch == '\\' and i + 1 < line.len) {
                i += 1;
            } else if (ch == quote) {
                quote = 0;
            }
        } else if (ch == '\\' and i + 1 < line.len) {
            i += 1;
        } else if (ch == '\'' or ch == '"') {
            quote = ch;
        } else if (ch == '(') {
            parens += 1;
        } else if (ch == ')' and parens > 0) {
            parens -= 1;
        } else if (parens == 0 and (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n')) {
            return false;
        }
    }
    return true;
}

fn startsWithWord(line: []const u8, word: []const u8) bool {
    if (!std.ascii.startsWithIgnoreCase(line, word)) return false;
    return line.len == word.len or line[word.len] == ' ' or line[word.len] == '\t';
}

/// Non-substantive shell setup / preamble statement that should be skipped in
/// previews whenever a real command follows it.
fn isShellSetup(line: []const u8) bool {
    if (line.len == 0) return true;
    if (line[0] == '#') return true;
    // Windows / PowerShell preamble
    if (std.ascii.startsWithIgnoreCase(line, "[Console]::OutputEncoding") or
        std.ascii.startsWithIgnoreCase(line, "[Console]::InputEncoding") or
        std.ascii.startsWithIgnoreCase(line, "chcp 65001") or
        std.ascii.startsWithIgnoreCase(line, "Get-Date -Format ") or
        std.ascii.startsWithIgnoreCase(line, "Push-Location ") or
        std.ascii.startsWithIgnoreCase(line, "Set-Location ")) return true;
    // POSIX / Bash / Zsh preamble (e.g. Codex `umask 077; set -o pipefail; export ...; cd ...; date; <cmd>`)
    if (startsWithWord(line, "umask") or
        startsWithWord(line, "export") or
        startsWithWord(line, "unset") or
        startsWithWord(line, "readonly") or
        startsWithWord(line, "typeset") or
        startsWithWord(line, "declare") or
        startsWithWord(line, "local") or
        startsWithWord(line, "setopt") or
        startsWithWord(line, "unsetopt") or
        startsWithWord(line, "shopt") or
        startsWithWord(line, "cd") or
        startsWithWord(line, "pushd") or
        startsWithWord(line, "popd") or
        startsWithWord(line, "date")) return true;
    if (std.mem.startsWith(u8, line, "set -") or std.mem.startsWith(u8, line, "set +")) return true;
    if (isPosixAssignmentOnly(line)) return true;
    return false;
}

/// Split `head && tail` at the first unquoted `&&` so leading setup chains like
/// `umask 077 && set -e && cd /repo && rg foo` skip to the real command.
fn splitAndPrefix(line: []const u8) ?struct { head: []const u8, tail: []const u8 } {
    var quote: u8 = 0;
    var i: usize = 0;
    while (i + 1 < line.len) : (i += 1) {
        const ch = line[i];
        if (quote != 0) {
            if (quote == '"' and ch == '\\' and i + 1 < line.len) {
                i += 1;
            } else if (ch == quote) {
                quote = 0;
            }
        } else if (ch == '\'' or ch == '"') {
            quote = ch;
        } else if (ch == '&' and line[i + 1] == '&') {
            return .{ .head = trim(line[0..i]), .tail = trim(line[i + 2 ..]) };
        }
    }
    return null;
}

fn commandPreview(script: []const u8) []const u8 {
    var rest = trim(script);
    while (rest.len > 0) {
        // A PowerShell here-string is data. Use its pipeline consumer.
        if (rest.len >= 3 and rest[0] == '@' and (rest[1] == '\'' or rest[1] == '"') and (rest[2] == '\n' or rest[2] == '\r')) {
            const end = [_]u8{ '\n', rest[1], '@' };
            if (std.mem.indexOf(u8, rest, &end)) |stop| {
                rest = trim(rest[stop + end.len ..]);
                if (std.mem.startsWith(u8, rest, "|")) rest = trim(rest[1..]);
                continue;
            }
        }
        var line = statement(&rest, ';');
        if (line.len == 0) continue;
        while (splitAndPrefix(line)) |pair| {
            if (pair.tail.len == 0 or !isShellSetup(pair.head)) break;
            line = pair.tail;
        }
        if (rest.len > 0 and isShellSetup(line)) continue;
        if (line[0] == '$') {
            if (std.mem.indexOfScalar(u8, line, '=')) |eq| {
                const key = trim(line[1..eq]);
                if (std.mem.indexOfAny(u8, key, " \t|()") == null) {
                    const rhs = trim(line[eq + 1 ..]);
                    // Preserve the operation in "$lines = Get-Content ...".
                    if (std.ascii.startsWithIgnoreCase(rhs, "Get-") or std.ascii.startsWithIgnoreCase(rhs, "Select-String ") or
                        std.ascii.startsWithIgnoreCase(rhs, "rg ")) return firstLine(rhs);
                    if (rest.len > 0) continue;
                }
            }
        }
        if (std.ascii.startsWithIgnoreCase(line, "[void](") and line[line.len - 1] == ')') line = trim(line[7 .. line.len - 1]);
        if (std.ascii.startsWithIgnoreCase(line, "try {")) line = trim(line[5..]);
        if (std.mem.startsWith(u8, line, "& ")) line = trim(line[2..]);
        if (line.len > 0) return firstLine(line);
    }
    return firstLine(script);
}

fn shellCommand(a: A, raw: []const u8, command: *ToolInfo) ![]const u8 {
    const script = trim(raw);
    var rest = script;
    const exe = executableName(nextWord(&rest));
    if (oneOf(exe, &.{ "powershell", "pwsh", "cmd", "bash", "sh", "zsh", "fish" })) {
        command.tool_name = if (nameIs(exe, "powershell")) "PowerShell" else exe;
        while (rest.len > 0) {
            const flag = nextWord(&rest);
            if (oneOf(flag, &.{ "-command", "-lc", "-c", "/c", "/k" })) {
                return commandPreview(try unquoteScript(a, rest));
            }
        }
    }
    return commandPreview(script);
}

// Preserve quoted operands. Never expand globs or environment variables into
// purported filenames. Comma braces have bounded, purely lexical expansion.
fn expandOperand(a: A, paths: *std.ArrayList([]const u8), word: []const u8, depth: usize) A.Error!bool {
    if (paths.items.len >= 64 or word.len > 4096 or depth > 12) return false;
    const open = std.mem.indexOfScalar(u8, word, '{') orelse {
        try paths.append(a, word);
        return true;
    };
    var level: usize = 1;
    var close = open + 1;
    while (close < word.len) : (close += 1) {
        switch (word[close]) {
            '{' => level += 1,
            '}' => level -= 1,
            else => {},
        }
        if (level == 0) break;
    }
    if (close == word.len) return false;
    const group = word[open + 1 .. close];
    if (std.mem.indexOfScalar(u8, group, ',') == null) return false;
    var start = open + 1;
    for (word[open + 1 .. close + 1], open + 1..) |ch, i| {
        if ((ch == ',' and level == 0) or i == close) {
            const next = try std.mem.concat(a, u8, &.{ word[0..open], word[start..i], word[close + 1 ..] });
            if (!try expandOperand(a, paths, next, depth + 1)) return false;
            start = i + 1;
        } else if (ch == '{') level += 1 else if (ch == '}') level -= 1;
    }
    return true;
}

fn executableName(word: []const u8) []const u8 {
    const exe = std.fs.path.basenameWindows(word);
    return if (std.ascii.endsWithIgnoreCase(exe, ".exe")) exe[0 .. exe.len - 4] else exe;
}

fn shellOperation(exe: []const u8) ToolCategory {
    if (oneOf(exe, &.{ "set-content", "add-content", "out-file", "new-item", "remove-item", "move-item", "copy-item", "rename-item" })) return .edit;
    if (oneOf(exe, &.{ "sed", "cat", "nl", "head", "tail", "less", "more", "bat", "get-content", "gc", "type" })) return .read;
    if (oneOf(exe, &.{ "rg", "grep", "egrep", "fgrep", "ag", "ack", "findstr", "select-string", "sls", "find", "fd", "ls", "dir", "get-childitem" })) return .search;
    return .shell;
}

// Older ACP history can contain only the command in the title. Limit inference
// to command syntax and known executables so human descriptions stay intact.
fn bareCommand(title: []const u8) bool {
    if (title.len == 0 or std.mem.indexOfAny(u8, title, " \t\r\n") == null) return false;
    if (title[0] == '$' or std.mem.startsWith(u8, title, "@'") or std.mem.startsWith(u8, title, "@\"") or
        std.ascii.startsWithIgnoreCase(title, "[Console]::") or std.mem.startsWith(u8, title, "& ") or
        (title[0] == '#' and std.mem.indexOfScalar(u8, title, '\n') != null)) return true;
    var rest = title;
    const word = nextWord(&rest);
    // "Bash {"command":...}" is a stored tool with structured arguments.
    if (std.mem.startsWith(u8, rest, "{\"") or b.same(rest, "{}")) return false;
    if (std.fs.path.isAbsoluteWindows(word) and std.ascii.endsWithIgnoreCase(word, ".exe")) return true;
    const exe = executableName(word);
    return shellOperation(exe) != .shell or oneOf(exe, &.{
        "powershell", "pwsh", "cmd",    "bash", "sh", "zsh",             "fish",        "git",      "zig",         "python",     "python3",      "node",     "npm",     "tar",
        "umask",      "set",  "export", "cd",   "uv", "get-ciminstance", "get-process", "get-item", "get-command", "write-host", "write-output", "add-type", "foreach",
    });
}

fn shellInfo(a: A, raw: []const u8) !ToolInfo {
    var command = info(.shell);
    var cmd = try shellCommand(a, raw, &command);
    // Only a literal write command in the pipeline denotes an edit. A
    // quoted search expression or output containing its name does not.
    var pipeline = cmd;
    var rest = statement(&pipeline, '|');
    while (pipeline.len > 0) {
        const stage = statement(&pipeline, '|');
        var args = stage;
        if (oneOf(nextWord(&args), &.{ "set-content", "add-content", "out-file" })) {
            cmd = stage;
            rest = stage;
            break;
        }
    }
    const exe = executableName(nextWord(&rest));
    // A decoded shell command may start with a PowerShell type literal
    // such as [IO.File] or a script block. Neither is an argument JSON blob.
    command.target = boundedLine(firstLine(cmd));
    const op = shellOperation(exe);
    if (op == .edit) {
        var edit = info(.edit);
        edit.tool_name = exe;
        while (rest.len > 0) {
            const word = nextWord(&rest);
            if (oneOf(word, &.{ "-encoding", "-value", "-itemtype", "-inputobject" })) {
                _ = nextWord(&rest);
            } else if (word.len > 0 and word[0] != '-') {
                edit.target = shortPath(word);
                return edit;
            }
        }
        return command;
    }
    const sed = nameIs(exe, "sed");
    const read = op == .read;
    const search = op == .search;
    if (!read and !search) return command;
    var paths: std.ArrayList([]const u8) = .empty;
    var sed_range = sed;
    var sed_start: usize = 0;
    var sed_end: usize = 0;
    var listing = oneOf(exe, &.{ "ls", "dir", "get-childitem" });
    while (rest.len > 0) {
        const quoted = rest[0] == '\'' or rest[0] == '"';
        const word = nextWord(&rest);
        if (word.len == 0) continue;
        if (!quoted and (word[0] == '|' or word[0] == ';' or word[0] == '&')) break;
        if (sed and (std.mem.startsWith(u8, word, "-i") or std.mem.startsWith(u8, word, "--in-place"))) return command;
        if (oneOf(word, &.{ "-encoding", "-totalcount", "-g", "--glob", "-t", "--type", "--context", "-C", "-A", "-B" }) or (oneOf(exe, &.{ "head", "tail" }) and b.same(word, "-n"))) {
            _ = nextWord(&rest);
            continue;
        }
        if (b.same(word, "--files")) listing = true;
        if (word[0] == '-') continue;
        if (sed_range) {
            sed_range = false;
            if (word[word.len - 1] != 'p') return command;
            const body = word[0 .. word.len - 1];
            if (std.mem.indexOfScalar(u8, body, ',')) |comma| {
                sed_start = std.fmt.parseInt(usize, body[0..comma], 10) catch 0;
                sed_end = std.fmt.parseInt(usize, body[comma + 1 ..], 10) catch 0;
            } else {
                sed_start = std.fmt.parseInt(usize, body, 10) catch 0;
                sed_end = sed_start;
            }
            continue;
        }
        if (search) {
            var result = info(.search);
            result.tool_name = exe;
            result.listing = listing;
            result.target = preview(word);
            return result;
        }
        if (!quoted and std.mem.indexOfScalar(u8, word, '>') != null) {
            if (word[word.len - 1] == '>') _ = nextWord(&rest);
            continue;
        }
        if (!quoted and std.mem.indexOfAny(u8, word, "$*?[<;|&") != null) return command;
        if (quoted or oneOf(exe, &.{ "get-content", "gc", "type" })) {
            try paths.append(a, word);
        } else if (!try expandOperand(a, &paths, word, 0)) return command;
    }
    var result = info(if (read) .read else .search);
    result.tool_name = exe;
    result.listing = listing;
    if (read and paths.items.len == 1 and sed_start > 0) {
        result.read_start_line = sed_start;
        result.read_end_line = if (sed_end >= sed_start) sed_end else 0;
    }
    if (paths.items.len == 0) {
        result.target = preview(cmd);
    } else {
        result.read_paths = paths.items;
        var names: std.ArrayList([]const u8) = .empty;
        for (paths.items) |path| try names.append(a, shortPath(path));
        result.target = try std.mem.join(a, ", ", names.items);
    }
    return result;
}

fn partialPath(a: A, raw: []const u8) ![]const u8 {
    if (!std.mem.startsWith(u8, trim(raw), "{")) return "";
    // A streaming edit can already have a complete path before new_string closes.
    for (path_fields) |name| {
        const quoted = try std.fmt.allocPrint(a, "\"{s}\"", .{name});
        const i = std.ascii.findIgnoreCase(raw, quoted) orelse continue;
        const rest = trim(raw[i + quoted.len ..]);
        if (rest.len == 0 or rest[0] != ':') continue;
        const val = trim(rest[1..]);
        if (val.len < 2 or val[0] != '"') continue;
        var escaped = false;
        for (val[1..], 1..) |ch, j| {
            if (escaped) {
                escaped = false;
                continue;
            }
            if (ch == '\\') {
                escaped = true;
                continue;
            }
            if (ch == '"') {
                const path = std.json.parseFromSliceLeaky([]const u8, a, val[0 .. j + 1], .{}) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => return "",
                };
                return shortPath(path);
            }
        }
    }
    return "";
}

fn textLines(a: A, s: []const u8) ![]const []const u8 {
    if (s.len == 0) return &.{};
    var list: std.ArrayList([]const u8) = .empty;
    const end = s.len - @intFromBool(s[s.len - 1] == '\n');
    var iter = std.mem.splitScalar(u8, s[0..end], '\n');
    while (iter.next()) |line| try list.append(a, std.mem.trimEnd(u8, line, "\r"));
    return list.items;
}

pub const EditBlock = struct {
    before: []const []const u8,
    after: []const []const u8,
    prefix: usize,
    suffix: usize,

    pub fn parse(a: A, v: V) !EditBlock {
        const old = try textLines(a, string(v, &.{ "old_string", "oldText", "target", "TargetContent" }));
        const new = try textLines(a, string(v, &.{ "new_string", "newText", "replacement", "ReplacementContent", "FileContent", "CodeContent", "new_source", "content" }));
        const limit = @min(old.len, new.len);
        var prefix: usize = 0;
        while (prefix < limit and b.same(old[prefix], new[prefix])) prefix += 1;
        var suffix: usize = 0;
        while (suffix < limit - prefix and b.same(old[old.len - 1 - suffix], new[new.len - 1 - suffix])) suffix += 1;
        return .{ .before = old, .after = new, .prefix = prefix, .suffix = suffix };
    }
};

fn editBlock(a: A, result: *ToolInfo, v: V) !void {
    const block = try EditBlock.parse(a, v);
    const old = block.before[block.prefix .. block.before.len - block.suffix];
    const new = block.after[block.prefix .. block.after.len - block.suffix];
    var kept: usize = 0;
    if (old.len != 0 and new.len != 0) {
        if (old.len <= 40_000 / new.len) {
            const row = try a.alloc(usize, new.len + 1);
            @memset(row, 0);
            for (old) |line| {
                var diagonal: usize = 0;
                for (new, 1..) |other, j| {
                    const up = row[j];
                    row[j] = if (b.same(line, other)) diagonal + 1 else @max(row[j - 1], up);
                    diagonal = up;
                }
            }
            kept = row[new.len];
        } else {
            var counts: std.StringHashMapUnmanaged(usize) = .empty;
            for (old) |line| {
                const slot = try counts.getOrPutValue(a, line, 0);
                slot.value_ptr.* += 1;
            }
            for (new) |line| if (counts.getPtr(line)) |n| {
                if (n.* > 0) {
                    kept += 1;
                    n.* -= 1;
                }
            };
        }
    }
    result.diff_add += @max(new.len - kept, number(v, &.{"_kephal_write_lines"}));
    result.diff_del += old.len - kept;
}

fn editInfo(a: A, result: *ToolInfo, args: V, raw: []const u8) !void {
    result.target = shortPath(string(args, path_fields));
    const chunks = field(args, &.{ "edits", "ReplacementChunks" });
    if (chunks == .array) {
        for (chunks.array.items) |chunk| try editBlock(a, result, chunk);
    } else try editBlock(a, result, args);
    const files = if (args == .array) args else field(args, &.{ "files", "changes" });
    if (files == .array) for (files.array.items) |file| {
        if (result.target.len == 0) result.target = shortPath(string(file, path_fields));
        const patch = string(file, &.{ "diff", "patch", "patch_text", "unified_diff" });
        var parsed = info(.edit);
        if (patch.len > 0) patchStats(&parsed, patch);
        result.diff_add +|= if (field(file, &.{ "additions", "added" }) == .null) parsed.diff_add else number(file, &.{ "additions", "added" });
        result.diff_del +|= if (field(file, &.{ "deletions", "removed", "deleted" }) == .null) parsed.diff_del else number(file, &.{ "deletions", "removed", "deleted" });
        if (parsed.icon == .file_diff) result.icon = .file_diff;
    };
    patchStats(result, b.fallback(string(args, &.{ "diff", "patch", "patch_text", "unified_diff", "input", "output" }), raw));
}

fn patchStats(result: *ToolInfo, patch: []const u8) void {
    var iter = std.mem.splitScalar(u8, patch, '\n');
    var add: usize = 0;
    var del: usize = 0;
    var hunk = false;
    while (iter.next()) |line| {
        // Codex separates files with a blank line, without a diff --git marker.
        if (line.len == 0 or b.same(line, "\r")) {
            hunk = false;
        } else if (std.mem.startsWith(u8, line, "@@")) {
            hunk = true;
        } else if (std.mem.startsWith(u8, line, "diff --git ")) {
            hunk = false;
        } else if (!hunk and (std.mem.startsWith(u8, line, "+++ ") or std.mem.startsWith(u8, line, "--- "))) {
            var name = trim(line[4..]);
            if (b.same(name, "/dev/null")) continue;
            if (std.mem.startsWith(u8, name, "a/") or std.mem.startsWith(u8, name, "b/")) name = name[2..];
            if (result.target.len == 0) result.target = shortPath(name);
        } else if (std.mem.startsWith(u8, line, "*** ") and std.mem.indexOf(u8, line, " File: ") != null) {
            if (result.target.len == 0) result.target = shortPath(line[std.mem.indexOf(u8, line, " File: ").? + 7 ..]);
        } else if (std.mem.startsWith(u8, line, "+")) add += 1 else if (std.mem.startsWith(u8, line, "-")) del += 1;
    }
    if (add + del > 0) {
        result.diff_add = add;
        result.diff_del = del;
        result.icon = .file_diff;
    }
    if (result.target.len == 0 and std.mem.indexOf(u8, patch, "\n@@") != null) result.target = shortPath(preview(patch));
}

fn stripFilePrefix(raw: []const u8) []const u8 {
    var path = trim(raw);
    if (std.ascii.startsWithIgnoreCase(path, "File ")) {
        path = trim(path["File ".len..]);
    }
    if (path.len >= 3 and path[0] == '/' and std.ascii.isAlphabetic(path[1]) and path[2] == ':') {
        path = path[1..];
    }
    return path;
}

fn signedNumber(v: V, names: []const []const u8) ?i64 {
    const val = field(v, names);
    return switch (val) {
        .integer => val.integer,
        .float => @intFromFloat(@round(val.float)),
        .string => std.fmt.parseInt(i64, trim(val.string), 10) catch null,
        else => null,
    };
}

fn joinStringArray(a: A, v: V, sep: []const u8, max_items: usize, shorten_paths: bool) ![]const u8 {
    if (v != .array or v.array.items.len == 0) return "";
    var out: std.ArrayList(u8) = .empty;
    var count: usize = 0;
    for (v.array.items) |it| {
        if (it != .string) continue;
        const raw = trim(it.string);
        if (raw.len == 0) continue;
        if (count >= max_items) {
            try out.print(a, " +{d}", .{v.array.items.len - count});
            break;
        }
        if (count > 0) try out.appendSlice(a, sep);
        try out.appendSlice(a, if (shorten_paths) shortPath(raw) else raw);
        count += 1;
    }
    return out.items;
}

fn quotedPreview(a: A, raw: []const u8, max_bytes: usize) ![]const u8 {
    const line = firstLine(raw);
    if (line.len == 0) return "";
    if (line.len <= max_bytes) return std.fmt.allocPrint(a, "“{s}”", .{line});
    var end = max_bytes;
    while (end > 0 and line[end] & 0xc0 == 0x80) end -= 1;
    return std.fmt.allocPrint(a, "“{s}…”", .{line[0..end]});
}

fn formatKeyName(raw: []const u8) []const u8 {
    const k = trim(raw);
    if (nameIs(k, "control") or nameIs(k, "ctrl")) return "Ctrl";
    if (nameIs(k, "command") or nameIs(k, "cmd") or nameIs(k, "meta") or nameIs(k, "super")) return "Cmd";
    if (nameIs(k, "shift")) return "Shift";
    if (nameIs(k, "alt") or nameIs(k, "option")) return "Alt";
    if (nameIs(k, "return") or nameIs(k, "enter")) return "Enter";
    if (nameIs(k, "escape") or nameIs(k, "esc")) return "Esc";
    if (nameIs(k, "tab")) return "Tab";
    if (nameIs(k, "space")) return "Space";
    if (nameIs(k, "backspace")) return "Backspace";
    if (nameIs(k, "delete") or nameIs(k, "del")) return "Delete";
    return k;
}

fn formatHotkey(a: A, args: V) ![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    const mods = field(args, &.{"modifiers"});
    if (mods == .array) {
        for (mods.array.items) |m| if (m == .string and trim(m.string).len > 0) try parts.append(a, formatKeyName(m.string));
    }
    const keys = field(args, &.{ "keys", "chord", "shortcut" });
    if (keys == .array) {
        for (keys.array.items) |k| if (k == .string and trim(k.string).len > 0) try parts.append(a, formatKeyName(k.string));
    } else if (keys == .string and trim(keys.string).len > 0) {
        try parts.append(a, trim(keys.string));
    }
    const single = string(args, &.{"key"});
    if (single.len > 0) try parts.append(a, formatKeyName(single));
    if (parts.items.len == 0) return "";
    return std.mem.join(a, " + ", parts.items);
}

fn formatCoords(a: A, x: ?i64, y: ?i64) ![]const u8 {
    if (x == null or y == null) return "";
    return std.fmt.allocPrint(a, "({d}, {d})", .{ x.?, y.? });
}

fn computerTarget(a: A, tool: []const u8, args: V) ![]const u8 {
    if (args != .object) return "";
    if (nameIs(tool, "list_tools")) return "";
    if (nameIs(tool, "hotkey") or nameIs(tool, "press_key")) {
        const hk = try formatHotkey(a, args);
        if (hk.len > 0) return hk;
    }
    if (nameIs(tool, "invoke_menu")) {
        const mp = field(args, &.{ "menu_path", "path", "items" });
        if (mp == .array) {
            const joined = try joinStringArray(a, mp, " → ", 5, false);
            if (joined.len > 0) return joined;
        }
        const m_str = string(args, &.{ "menu_path", "menu_item", "item", "title", "app_name" });
        if (m_str.len > 0) return m_str;
    }
    if (nameIs(tool, "type_text") or nameIs(tool, "set_value")) {
        const el = string(args, &.{ "element_name", "label", "title", "element_token" });
        const txt = try quotedPreview(a, string(args, &.{ "text", "value" }), 44);
        if (el.len > 0 and txt.len > 0) return std.fmt.allocPrint(a, "{s} · {s}", .{ el, txt });
        if (txt.len > 0) return txt;
        if (el.len > 0) return el;
    }
    if (nameIs(tool, "drag")) {
        const fx = signedNumber(args, &.{ "from_x", "start_x", "x1", "x" });
        const fy = signedNumber(args, &.{ "from_y", "start_y", "y1", "y" });
        const tx = signedNumber(args, &.{ "to_x", "end_x", "x2" });
        const ty = signedNumber(args, &.{ "to_y", "end_y", "y2" });
        if (fx != null and fy != null and tx != null and ty != null) {
            return std.fmt.allocPrint(a, "({d}, {d}) → ({d}, {d})", .{ fx.?, fy.?, tx.?, ty.? });
        }
    }
    if (nameIs(tool, "click") or nameIs(tool, "double_click") or nameIs(tool, "right_click") or nameIs(tool, "move_cursor")) {
        const el = string(args, &.{ "element_name", "label", "title", "element_token", "target" });
        if (el.len > 0) return el;
        const pt = try formatCoords(a, signedNumber(args, &.{"x"}), signedNumber(args, &.{"y"}));
        if (pt.len > 0) return pt;
    }
    if (nameIs(tool, "scroll")) {
        const dir = string(args, &.{"direction"});
        const dy = signedNumber(args, &.{ "dy", "delta_y", "amount" });
        const dx = signedNumber(args, &.{ "dx", "delta_x" });
        if (dir.len > 0) return dir;
        if (dy) |v| if (v != 0) return std.fmt.allocPrint(a, "{s} {d}", .{ if (v > 0) "↓" else "↑", @abs(v) });
        if (dx) |v| if (v != 0) return std.fmt.allocPrint(a, "{s} {d}", .{ if (v > 0) "→" else "←", @abs(v) });
    }
    if (nameIs(tool, "set_window_frame")) {
        const app = string(args, &.{ "window_title", "app_name", "process_name" });
        const w_val = signedNumber(args, &.{ "width", "w" });
        const h_val = signedNumber(args, &.{ "height", "h" });
        if (w_val != null and h_val != null) {
            if (app.len > 0) return std.fmt.allocPrint(a, "{s} · {d} × {d}", .{ app, w_val.?, h_val.? });
            return std.fmt.allocPrint(a, "{d} × {d}", .{ w_val.?, h_val.? });
        }
    }
    if (nameIs(tool, "launch_app") or nameIs(tool, "open_app")) {
        const app = string(args, &.{ "app_name", "name", "display_name", "bundle_id", "aumid", "executable", "path" });
        if (app.len > 0) return shortPath(app);
    }
    if (nameIs(tool, "list_windows") or nameIs(tool, "list_apps")) {
        return string(args, &.{ "query", "process_name", "app_name", "workspace_root" });
    }
    const named = string(args, &.{ "window_title", "app_name", "process_name", "title", "query", "element_name", "element_token", "path", "file_path", "text", "key" });
    if (named.len > 0) return shortPath(named);
    if (signedNumber(args, &.{ "window_id", "windowId" })) |wid| return std.fmt.allocPrint(a, "#{d}", .{wid});
    if (signedNumber(args, &.{"pid"})) |pid| return std.fmt.allocPrint(a, "PID {d}", .{pid});
    return "";
}

fn browserTarget(a: A, tool: []const u8, args: V) ![]const u8 {
    if (args != .object) return "";
    if (nameIs(tool, "list_tools") or nameIs(tool, "browser_status") or nameIs(tool, "browser_attachments")) return "";
    const primary = string(args, &.{ "url", "uri", "query", "selector", "css", "label", "name", "ref" });
    if (primary.len > 0) return primary;
    if (nameIs(tool, "browser_fill") or nameIs(tool, "browser_type")) {
        const txt = try quotedPreview(a, string(args, &.{"text"}), 44);
        if (txt.len > 0) return txt;
    }
    if (nameIs(tool, "browser_press")) {
        const hk = try formatHotkey(a, args);
        if (hk.len > 0) return hk;
    }
    const pt = try formatCoords(a, signedNumber(args, &.{"x"}), signedNumber(args, &.{"y"}));
    if (pt.len > 0) return pt;
    return string(args, &.{ "tab_id", "title", "reason" });
}

fn kephalTarget(a: A, tool: []const u8, args: V) ![]const u8 {
    if (args != .object) return "";
    if (nameIs(tool, "session_claim_files") or nameIs(tool, "session_release_files")) {
        return joinStringArray(a, field(args, &.{"paths"}), ", ", 2, true);
    }
    if (nameIs(tool, "subagent_wait") or nameIs(tool, "subagent_close")) {
        const single = string(args, &.{"id"});
        if (single.len > 0) return single;
        return joinStringArray(a, field(args, &.{"ids"}), ", ", 3, false);
    }
    if (nameIs(tool, "dag_node_result")) {
        const sum = string(args, &.{"summary"});
        if (sum.len > 0) return sum;
        return joinStringArray(a, field(args, &.{"ports"}), ", ", 3, false);
    }
    return string(args, &.{ "query", "workflow_id", "goal", "name", "title", "target", "task_id", "run_id", "node_id", "thread_id", "peer_thread_id", "id", "prompt", "text" });
}

fn humanizeIdentifier(a: A, raw: []const u8) ![]const u8 {
    const s = trim(raw);
    if (s.len == 0) return "";
    var out: std.ArrayList(u8) = .empty;
    var word_start = true;
    for (s, 0..) |ch, i| {
        if (ch == '_' or ch == '-') {
            if (out.items.len > 0 and out.items[out.items.len - 1] != ' ') try out.append(a, ' ');
            word_start = true;
            continue;
        }
        if (i > 0 and std.ascii.isUpper(ch) and std.ascii.isLower(s[i - 1])) {
            if (out.items.len > 0 and out.items[out.items.len - 1] != ' ') try out.append(a, ' ');
            try out.append(a, std.ascii.toLower(ch));
            word_start = false;
            continue;
        }
        try out.append(a, if (word_start and out.items.len == 0) std.ascii.toUpper(ch) else if (word_start) std.ascii.toLower(ch) else ch);
        word_start = false;
    }
    return trim(out.items);
}

pub const ResolvedTool = struct {
    tool: []const u8 = "",
    raw_tool: []const u8 = "",
    server: []const u8 = "",
    doc: Payload = .{},
};

/// Resolve the concrete inner tool name & unwrapped arguments for any entry (including
/// `call_tool` / `call_mcp_tool` double wrappers and CUA result envelope `"tool"` fallback).
pub fn resolveToolInvocation(a: A, e: b.p.Entry) !ResolvedTool {
    var title = trim(e.Title);
    var text = e.Text;
    if (std.mem.indexOf(u8, title, " {")) |start| {
        if (std.mem.indexOf(u8, title[0..start], " · ") == null) {
            if (text.len == 0) text = title[start + 1 ..];
            title = trim(title[0..start]);
        }
    }
    const sep = std.mem.indexOf(u8, title, " · ");
    const shell_title = if (sep) |i| nameIs(trim(title[0..i]), "shell") else false;
    const doc = if (shell_title) Payload{} else try payload(a, text);
    const acp_file_title = sep == null and !isFileChange(title) and !isFileChange(e.Kind) and std.ascii.startsWithIgnoreCase(title, "File ") and trim(title["File ".len..]).len > 0;
    const raw_tool = if (acp_file_title) "read" else if (sep) |s| title[0..s] else b.fallback(title, e.Kind);
    var tool = b.p.agent_events.leaf(raw_tool);
    var final_doc = doc;
    const inner = b.fallback(doc.wrapped_tool, string(doc.root, &.{ "toolName", "tool", "name" }));
    if (b.p.agent_events.isWrapper(tool)) {
        const event_type = string(doc.root, &.{"type"});
        if (inner.len > 0) {
            tool = b.p.agent_events.leaf(inner);
            if (final_doc.args == .object and final_doc.root == .object and
                final_doc.args.object.count() == final_doc.root.object.count() and
                field(final_doc.root, &.{ "arguments", "parameters", "tool_input", "input", "args" }) == .null and
                b.same(string(final_doc.root, &.{ "toolName", "tool", "name" }), inner))
            {
                final_doc.args = .null;
            }
        } else if (isFileChange(event_type) or nameIs(event_type, "commandExecution")) {
            tool = event_type;
        } else if (std.mem.startsWith(u8, trim(text), "*** Begin Patch")) {
            tool = "apply_patch";
        }
    }
    if (b.p.agent_events.isWrapper(tool)) {
        const retained = b.fallback(e.OutputTail, b.fallback(e.OutputHead, doc.trailing));
        if (retained.len > 0 and retained[0] == '{') {
            const out_doc = try leadingJson(a, retained);
            const out_tool = string(out_doc.root, &.{"tool"});
            if (out_tool.len > 0) tool = b.p.agent_events.leaf(out_tool);
        }
    }
    return .{
        .tool = tool,
        .raw_tool = raw_tool,
        .server = b.fallback(final_doc.wrapped_server, string(final_doc.root, &.{ "server", "serverName" })),
        .doc = final_doc,
    };
}

/// Use a frame/snapshot arena. The returned target can borrow either the entry or the arena.
pub fn classifyIn(a: A, e: b.p.Entry) !ToolInfo {
    var title = trim(e.Title);
    if (e.Text.len == 0 and nameIs(e.Kind, "tool") and std.mem.indexOf(u8, title, " · ") == null) {
        // These historical ACP events have no plan payload to render as a card.
        const steps = nameIs(title, "Run update_steps");
        if (steps or nameIs(title, "Run manage_task")) return .{
            .category = .other,
            .icon = .list_checks,
            .verb_en = if (steps) "Update plan" else "Manage task",
            .verb_zh = if (steps) "更新计划" else "管理任务",
        };
        if (bareCommand(title)) return shellInfo(a, title);
    }
    var text = e.Text;
    // Some archived entries put the argument object directly after the tool name.
    if (std.mem.indexOf(u8, title, " {")) |start| {
        if (std.mem.indexOf(u8, title[0..start], " · ") == null) {
            if (text.len == 0) text = title[start + 1 ..];
            title = trim(title[0..start]);
        }
    }
    const sep = std.mem.indexOf(u8, title, " · ");
    const resolved = try resolveToolInvocation(a, e);
    const doc = resolved.doc;
    const args = doc.args;
    const acp_file_title = sep == null and !isFileChange(title) and !isFileChange(e.Kind) and std.ascii.startsWithIgnoreCase(title, "File ") and trim(title["File ".len..]).len > 0;
    const raw_tool = resolved.raw_tool;
    const tool = resolved.tool;
    const inner = b.fallback(doc.wrapped_tool, string(doc.root, &.{ "toolName", "tool", "name" }));
    const hint = if (acp_file_title) stripFilePrefix(title) else if (sep) |s| trim(title[s + " · ".len ..]) else "";
    const is_ask_tool = oneOf(tool, &.{ "ask_user", "askuserquestion", "ask_question", "request_user_input", "request_user_input_async", "send_message_to_user_async" });
    if (is_ask_tool) {
        const is_async_tool = oneOf(tool, &.{ "request_user_input_async", "send_message_to_user_async" });
        var ask_res: ToolInfo = .{
            .category = .other,
            .icon = .circle_help,
            .verb_en = if (is_async_tool) "Async question" else "Asked user",
            .verb_zh = if (is_async_tool) "发送异步提问" else "向你提问",
            .tool_name = preview(tool),
        };
        const qv = field(args, &.{"questions"});
        if (qv == .array and qv.array.items.len > 0) {
            ask_res.target = string(qv.array.items[0], &.{ "question", "title", "header", "prompt", "text" });
        }
        if (ask_res.target.len == 0) {
            ask_res.target = b.fallback(string(args, &.{ "question", "message", "title", "header", "prompt", "text" }), hint);
        }
        ask_res.target = preview(ask_res.target);
        return ask_res;
    }
    var result = info(categoryFor(e, raw_tool, tool, doc));
    switch (result.category) {
        .read => {
            const read_hint = stripFilePrefix(hint);
            const full = b.fallback(string(args, path_fields), b.fallback(read_hint, if (doc.root == .null and doc.trailing.len == 0) try partialPath(a, e.Text) else preview(doc.trailing)));
            if (full.len > 0) result.read_paths = try a.dupe([]const u8, &.{full});
            const path = shortPath(full);
            result.target = path;
            const start = number(args, &.{ "startLine", "offset", "line" });
            if (start > 0 and path.len > 0) {
                const limit = number(args, &.{"limit"});
                var end = number(args, &.{"endLine"});
                if (end == 0 and limit > 0) end = start +| (limit - 1);
                result.read_start_line = start;
                result.read_end_line = if (end >= start) end else 0;
                result.target = if (end >= start) try std.fmt.allocPrint(a, "{s} L{d}-L{d}", .{ path, start, end }) else try std.fmt.allocPrint(a, "{s} L{d}", .{ path, start });
            }
        },
        .edit => {
            try editInfo(a, &result, args, if (args == .null) e.Text else doc.trailing);
            if (result.diff_add == 0 and result.diff_del == 0) {
                const retained = b.fallback(e.OutputTail, e.OutputHead);
                if (retained.len > 0) {
                    const out = try payload(a, retained);
                    var extra = info(.edit);
                    try editInfo(a, &extra, out.args, b.fallback(out.trailing, try outputText(a, retained)));
                    result.diff_add = extra.diff_add;
                    result.diff_del = extra.diff_del;
                    result.target = b.fallback(result.target, extra.target);
                    if (extra.icon == .file_diff) result.icon = .file_diff;
                }
            }
            if (result.target.len == 0 and hint.len > 0) result.target = shortPath(stripFilePrefix(hint));
        },
        .shell => {
            const v = field(args, &.{ "command", "cmd", "commandLine", "script" });
            var cmd = if (v == .string) v.string else b.fallback(hint, doc.trailing);
            if (v == .array) {
                var words: std.ArrayList([]const u8) = .empty;
                for (v.array.items) |word| if (word == .string) try words.append(a, word.string);
                cmd = try std.mem.join(a, " ", words.items);
            }
            result = try shellInfo(a, cmd);
            if (!oneOf(tool, &.{ "shell", "commandExecution", "execute" })) {
                // Preserve the actual tool name when the runtime supplies one.
                result.tool_name = tool;
            }
        },
        .search => {
            result.listing = oneOf(tool, &.{ "ls", "list", "list_dir", "list_directory" });
            result.target = string(args, &.{ "pattern", "query", "queryString", "searchTerm", "path", "directory", "searchDirectory", "directoryPath", "searchPath", "include" });
        },
        .web => {
            const search = oneOf(tool, &.{ "web search", "web_search", "search_web", "google_search", "internet_search" });
            if (search) {
                result.icon = .search;
                result.verb_en = "Web search";
                result.verb_zh = "联网搜索";
            } else {
                result.icon = .globe;
                result.verb_en = "Fetch webpage";
                result.verb_zh = "读取网页内容";
            }
            result.target = string(args, &.{ "url", "uri", "query", "searchTerm", "title", "action" });
            if (search and result.target.len == 0 and doc.root == .null and hint.len == 0) result.target = preview(text);
        },
        .browser => {
            if (browserToolMeta(tool)) |meta| {
                result.icon = meta.icon;
                result.verb_en = meta.verb_en;
                result.verb_zh = meta.verb_zh;
                if (nameIs(tool, "browser_navigate")) {
                    const act = string(args, &.{"action"});
                    if (nameIs(act, "back")) {
                        result.verb_en = "Go back";
                        result.verb_zh = "网页后退";
                    } else if (nameIs(act, "forward")) {
                        result.verb_en = "Go forward";
                        result.verb_zh = "网页前进";
                    } else if (nameIs(act, "reload")) {
                        result.verb_en = "Reload page";
                        result.verb_zh = "刷新网页";
                    } else if (nameIs(act, "stop")) {
                        result.verb_en = "Stop loading";
                        result.verb_zh = "停止加载网页";
                    }
                }
            } else {
                result.icon = .browser;
                result.verb_en = "Browser action";
                result.verb_zh = "浏览器操作";
            }
            result.target = try browserTarget(a, tool, args);
        },
        .subagent => {
            if (kephalToolMeta(tool) orelse builtinToolMeta(tool)) |meta| {
                result.icon = meta.icon;
                result.verb_en = meta.verb_en;
                result.verb_zh = meta.verb_zh;
            }
            result.target = string(args, &.{ "role", "title", "nickname", "agentPath", "description", "task_name", "subagent_type", "agent_type", "recipient", "prompt", "message" });
        },
        .mcp => {
            if (kephalToolMeta(tool)) |meta| {
                result.icon = meta.icon;
                result.verb_en = meta.verb_en;
                result.verb_zh = meta.verb_zh;
                result.target = try kephalTarget(a, tool, args);
            } else if (builtinToolMeta(tool)) |meta| {
                result.icon = meta.icon;
                result.verb_en = meta.verb_en;
                result.verb_zh = meta.verb_zh;
                result.target = b.fallback(try kephalTarget(a, tool, args), argSummary(args));
            } else {
                const server = resolved.server;
                const clean_inner = try humanizeIdentifier(a, b.p.agent_events.leaf(b.fallback(inner, tool)));
                if (server.len > 0 and clean_inner.len > 0) {
                    result.target = try std.fmt.allocPrint(a, "{s} · {s}", .{ server, clean_inner });
                } else if (std.ascii.startsWithIgnoreCase(title, "mcp__")) {
                    const rest = title[5..];
                    if (std.mem.indexOf(u8, rest, "__")) |cut| {
                        result.target = try std.fmt.allocPrint(a, "{s} · {s}", .{ rest[0..cut], try humanizeIdentifier(a, rest[cut + 2 ..]) });
                    } else result.target = try humanizeIdentifier(a, rest);
                } else if (std.ascii.startsWithIgnoreCase(title, "mcp_")) {
                    const name = title[4..];
                    result.target = if (std.mem.indexOfScalar(u8, name, '_')) |cut|
                        try std.fmt.allocPrint(a, "{s} · {s}", .{ name[0..cut], try humanizeIdentifier(a, name[cut + 1 ..]) })
                    else
                        try humanizeIdentifier(a, name);
                } else result.target = b.fallback(clean_inner, b.fallback(title, server));
            }
        },
        .computer => {
            if (computerToolMeta(tool)) |meta| {
                result.icon = meta.icon;
                result.verb_en = meta.verb_en;
                result.verb_zh = meta.verb_zh;
            } else {
                result.icon = .monitor;
                result.verb_en = "Desktop action";
                result.verb_zh = "桌面操作";
            }
            result.target = try computerTarget(a, tool, args);
        },
        .plan => {
            result.verb_en = "Update plan";
            result.verb_zh = "更新计划";
            result.target = string(args, &.{ "explanation", "title" });
            const steps = planSteps(args);
            if (result.target.len == 0 and steps == .array and steps.array.items.len > 0) result.target = string(steps.array.items[0], &.{ "step", "title", "content", "text" });
        },
        .reasoning => result.target = b.fallback(string(args, &.{ "summary", "text" }), doc.trailing),
        .other => {
            if (builtinToolMeta(tool) orelse kephalToolMeta(tool)) |meta| {
                result.icon = meta.icon;
                result.verb_en = meta.verb_en;
                result.verb_zh = meta.verb_zh;
                result.target = b.fallback(string(args, &.{ "description", "prompt", "name", "role", "title", "target", "path", "query", "url", "action", "uri" }), b.fallback(hint, argSummary(args)));
            } else {
                // A bare command has no separate tool name. Keep it as the activity detail.
                const title_only = text.len == 0 and sep == null and std.mem.indexOfScalar(u8, title, ' ') != null;
                const raw_name = if (title_only) "" else displayName(title, sep, tool);
                const name = if (raw_name.len > 0 and std.mem.indexOfScalar(u8, raw_name, ' ') == null)
                    try humanizeIdentifier(a, raw_name)
                else
                    raw_name;
                if (name.len > 0) {
                    result.verb_en = name;
                    result.verb_zh = name;
                }
                result.target = b.fallback(string(args, &.{ "description", "name", "target", "path", "query", "url" }), b.fallback(hint, if (title_only) title else argSummary(args)));
                if (name.len > 0 and std.mem.indexOf(u8, name, trim(result.target)) != null) result.target = "";
            }
        },
    }
    if (result.tool_name.len == 0 and result.category != .other and result.category != .mcp) {
        result.tool_name = if (isFileChange(tool) or isFileChange(e.Kind)) "fileChange" else if (acp_file_title) "read" else if (nameIs(tool, "tool")) "" else preview(tool);
    }
    if (result.category == .edit and result.target.len == 0 and args == .null) result.target = try partialPath(a, e.Text);
    if (result.category != .shell) result.target = preview(b.fallback(result.target, b.fallback(hint, if (doc.root == .null) preview(e.Text) else "")));
    if (result.category == .web or result.category == .browser) {
        result.site_host = try extractWebHost(a, result.target, e.Text);
    }
    return result;
}

fn isValidWebHost(host: []const u8) bool {
    if (host.len < 3 or host.len > 253) return false;
    if (host[0] == '.' or host[host.len - 1] == '.' or host[0] == '-' or host[host.len - 1] == '-') return false;
    var has_dot = false;
    var has_alpha = false;
    var prev_dot = false;
    for (host) |ch| {
        if (ch == '.') {
            if (prev_dot) return false;
            has_dot = true;
            prev_dot = true;
        } else if (std.ascii.isAlphabetic(ch)) {
            has_alpha = true;
            prev_dot = false;
        } else if (std.ascii.isDigit(ch) or ch == '-') {
            prev_dot = false;
        } else return false;
    }
    if (!has_dot or !has_alpha) return false;
    if (std.ascii.eqlIgnoreCase(host, "localhost") or
        std.ascii.endsWithIgnoreCase(host, ".localhost") or
        std.ascii.endsWithIgnoreCase(host, ".local") or
        std.ascii.endsWithIgnoreCase(host, ".internal")) return false;
    return true;
}

fn isGenericSearchEngineHost(host: []const u8) bool {
    const engines = [_][]const u8{
        "google.com",
        "www.google.com",
        "bing.com",
        "www.bing.com",
        "duckduckgo.com",
        "www.duckduckgo.com",
        "api.tavily.com",
        "api.exa.ai",
        "api.brave.com",
        "api.search.brave.com",
        "api.perplexity.ai",
        "google.serper.dev",
    };
    for (engines) |eng| if (std.ascii.eqlIgnoreCase(host, eng)) return true;
    return false;
}

fn lowerHost(a: A, raw: []const u8) ![]const u8 {
    const out = try a.alloc(u8, raw.len);
    for (raw, out) |ch, *dst| dst.* = std.ascii.toLower(ch);
    return out;
}

fn extractHostFromToken(raw: []const u8) ?[]const u8 {
    var s = raw;
    if (std.ascii.startsWithIgnoreCase(s, "https://")) {
        s = s["https://".len..];
    } else if (std.ascii.startsWithIgnoreCase(s, "http://")) {
        s = s["http://".len..];
    }
    // Strip userinfo if present before path.
    const slash = std.mem.indexOfAny(u8, s, "/?# \t\r\n\"'<>()[]{}`") orelse s.len;
    s = s[0..slash];
    if (std.mem.lastIndexOfScalar(u8, s, '@')) |at| s = s[at + 1 ..];
    if (std.mem.indexOfScalar(u8, s, ':')) |colon| s = s[0..colon];
    s = std.mem.trim(u8, s, ".,;");
    return if (isValidWebHost(s)) s else null;
}

fn findSiteOperatorHost(text: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i + 5 < text.len) : (i += 1) {
        if (!std.ascii.eqlIgnoreCase(text[i..][0..5], "site:")) continue;
        if (i > 0) {
            const prev = text[i - 1];
            if (std.ascii.isAlphanumeric(prev) or prev == '_' or prev == '-') continue;
        }
        const rest = std.mem.trimStart(u8, text[i + 5 ..], "\"'");
        if (extractHostFromToken(rest)) |host| return host;
    }
    return null;
}

fn findUrlHost(text: []const u8, skip_search_engines: bool) ?[]const u8 {
    var i: usize = 0;
    while (i + 8 < text.len) : (i += 1) {
        if (text[i] != 'h' and text[i] != 'H') continue;
        const is_https = i + 8 <= text.len and std.ascii.eqlIgnoreCase(text[i..][0..8], "https://");
        const is_http = !is_https and i + 7 <= text.len and std.ascii.eqlIgnoreCase(text[i..][0..7], "http://");
        if (!is_https and !is_http) continue;
        if (extractHostFromToken(text[i..])) |host| {
            if (!skip_search_engines or !isGenericSearchEngineHost(host)) return host;
        }
        i += 6;
    }
    return null;
}

/// Extract the best public website hostname from a web search/fetch/browser tool row:
/// 1) explicit `site:<domain>` operator in target or input,
/// 2) direct `http(s)://` URL in target,
/// 3) first non-search-engine `http(s)://` URL in the tool payload/results.
pub fn extractWebHost(a: A, target: []const u8, raw_text: []const u8) ![]const u8 {
    if (findSiteOperatorHost(target)) |host| return lowerHost(a, host);
    if (findUrlHost(target, false)) |host| return lowerHost(a, host);
    const bounded = raw_text[0..@min(raw_text.len, 8192)];
    if (findSiteOperatorHost(bounded)) |host| return lowerHost(a, host);
    if (findUrlHost(bounded, true)) |host| return lowerHost(a, host);
    return "";
}

/// The name of an unclassified tool, or "" when the runtime sent none.
/// The daemon stores the title "tool" for a nameless runtime event, so that title means "no name".
/// A human title (ACP) contains spaces and is kept whole. An identifier keeps its last namespace segment.
fn displayName(title: []const u8, sep: ?usize, tool: []const u8) []const u8 {
    const raw = trim(if (sep) |s| title[0..s] else title);
    if (raw.len == 0) return "";
    const name = preview(if (std.mem.indexOfScalar(u8, raw, ' ') != null) raw else tool);
    return if (name.len == 0 or nameIs(name, "tool")) "" else name;
}

/// The first non-empty string argument, as a short summary for an unclassified tool.
fn argSummary(args: V) []const u8 {
    if (args != .object) return "";
    for (args.object.values()) |item| {
        if (item == .string and trim(item.string).len > 0) return item.string;
    }
    return "";
}

/// Standalone convenience. Call deinit when finished. For batched painting use classifyIn.
pub fn classify(e: b.p.Entry) ToolInfo {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    var result = classifyIn(arena.allocator(), e) catch {
        arena.deinit();
        return info(.other);
    };
    result.storage = arena;
    return result;
}

pub fn summarizeSegment(a: A, entries: []const b.p.Entry, lang: b.app.i18n.Language) ![]const u8 {
    var counts = std.EnumArray(ToolCategory, usize).initFill(0);
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    var seen_paths: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var it = seen_paths.keyIterator();
        while (it.next()) |path| a.free(path.*);
        seen_paths.deinit(a);
    }
    for (entries) |e| {
        if (b.chat.hiddenEntry(e)) continue;
        const item = try classifyIn(scratch.allocator(), e);
        if (item.category == .read and item.read_paths.len != 0) {
            for (item.read_paths) |path| {
                const normal = try a.dupe(u8, path);
                for (normal) |*ch| {
                    if (ch.* == '\\') ch.* = '/';
                    if (@import("builtin").os.tag == .windows) ch.* = std.ascii.toLower(ch.*);
                }
                const slot = seen_paths.getOrPut(a, normal) catch |err| {
                    a.free(normal);
                    return err;
                };
                if (slot.found_existing) a.free(normal) else counts.getPtr(.read).* += 1;
            }
        } else counts.getPtr(item.category).* += 1;
        _ = scratch.reset(.retain_capacity);
    }
    var parts: std.ArrayList(u8) = .empty;
    errdefer parts.deinit(a);
    const order = [_]ToolCategory{ .read, .edit, .shell, .search, .web, .browser, .subagent, .mcp, .computer, .plan, .reasoning, .other };
    const en = [_][]const u8{ "file", "edit", "command", "search", "web request", "browser action", "subagent", "MCP call", "computer action", "plan update", "thought", "tool call" };
    const zh = [_][]const u8{ "读取", "编辑", "运行", "搜索", "联网", "浏览", "委派", "调用", "操作", "更新", "思考", "调用" };
    const units = [_][]const u8{ "个文件", "处", "条命令", "次", "次", "次", "个子智能体", "次 MCP 工具", "次电脑", "次计划", "次", "个工具" };
    for (order, 0..) |cat, i| {
        const count = counts.get(cat);
        if (count == 0) continue;
        if (parts.items.len > 0) try parts.appendSlice(a, " · ");
        if (lang == .en) {
            if (cat == .read) try parts.appendSlice(a, "Read ");
            try parts.print(a, "{d} {s}{s}", .{ count, en[i], if (count == 1) "" else if (cat == .search) "es" else "s" });
        } else try parts.print(a, "{s} {d} {s}", .{ zh[i], count, units[i] });
    }
    return parts.toOwnedSlice(a);
}

test "all built-in kephal_computer, kephal_browser, kephal MCP and runtime tools have real EN/ZH names" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 1. Every kephal_computer tool (all 29 driver tools + list_tools)
    const cua_tools = [_][]const u8{
        "list_tools",          "status",            "check_permissions",      "get_accessibility_tree",
        "launch_app",          "list_apps",         "list_windows",           "get_window_state",
        "bring_to_front",      "invoke_menu",       "set_window_frame",       "get_desktop_state",
        "verify_state",        "click",             "double_click",           "right_click",
        "drag",                "type_text",         "set_value",              "press_key",
        "hotkey",              "scroll",            "zoom",                   "get_screen_size",
        "get_cursor_position", "move_cursor",       "get_agent_cursor_state", "start_recording",
        "stop_recording",      "replay_trajectory",
    };
    for (cua_tools) |name| {
        const title = try std.fmt.allocPrint(a, "kephal_computer / {s}", .{name});
        const res = try classifyIn(a, .{ .Kind = "tool", .Title = title, .Text = "{}" });
        try testing.expectEqual(ToolCategory.computer, res.category);
        try testing.expect(!b.same(res.verb_en, name));
        try testing.expect(!b.same(res.verb_zh, name));
        try testing.expect(!b.same(res.verb_en, res.verb_zh));
        try testing.expect(std.mem.indexOfScalar(u8, res.verb_en, '_') == null);
        try testing.expect(std.mem.indexOfScalar(u8, res.verb_zh, '_') == null);
        // Empty args must never dump raw tool name into target!
        try testing.expectEqualStrings("", res.target);
    }

    // 2. Double-wrapped call_mcp_tool -> call_tool -> CUA tool with args
    const double_wrapped = try classifyIn(a, .{
        .Kind = "tool",
        .Title = "call_mcp_tool",
        .Text = "{\"ServerName\":\"kephal_computer\",\"ToolName\":\"call_tool\",\"Arguments\":{\"name\":\"hotkey\",\"args\":{\"keys\":[\"ctrl\",\"shift\",\"p\"]}}}",
    });
    try testing.expectEqual(ToolCategory.computer, double_wrapped.category);
    try testing.expectEqualStrings("Press shortcut", double_wrapped.verb_en);
    try testing.expectEqualStrings("发送快捷键", double_wrapped.verb_zh);
    try testing.expectEqualStrings("Ctrl + Shift + p", double_wrapped.target);

    // 3. Single-wrapped call_tool with no inner args must not leak wrapper name into target
    const single_wrapped = try classifyIn(a, .{
        .Kind = "tool",
        .Title = "kephal_computer / call_tool",
        .Text = "{\"name\":\"launch_app\"}",
    });
    try testing.expectEqual(ToolCategory.computer, single_wrapped.category);
    try testing.expectEqualStrings("Launch app", single_wrapped.verb_en);
    try testing.expectEqualStrings("启动应用", single_wrapped.verb_zh);
    try testing.expectEqualStrings("", single_wrapped.target);

    // 4. Every kephal_browser tool (all 26 browser_* + list_tools)
    const browser_tools = [_][]const u8{
        "list_tools",          "browser_status",    "browser_handoff",    "browser_wait_for_control",
        "browser_attachments", "browser_upload",    "browser_open",       "browser_navigate",
        "browser_snapshot",    "browser_read_data", "browser_extract",    "browser_inspect",
        "browser_focus",       "browser_check",     "browser_fill",       "browser_type",
        "browser_select",      "browser_click",     "browser_press",      "browser_hover",
        "browser_scroll",      "browser_drag",      "browser_wait",       "browser_frames",
        "browser_dialog",      "browser_batch",     "browser_screenshot", "browser_close",
    };
    for (browser_tools) |name| {
        const title = try std.fmt.allocPrint(a, "kephal_browser / {s}", .{name});
        const res = try classifyIn(a, .{ .Kind = "tool", .Title = title, .Text = "{}" });
        try testing.expectEqual(ToolCategory.browser, res.category);
        try testing.expect(!b.same(res.verb_en, name));
        try testing.expect(!b.same(res.verb_zh, res.verb_en));
        try testing.expect(std.mem.indexOfScalar(u8, res.verb_en, '_') == null);
    }
    const nav_reload = try classifyIn(a, .{
        .Kind = "tool",
        .Title = "kephal_browser / call_tool",
        .Text = "{\"name\":\"browser_navigate\",\"args\":{\"action\":\"reload\"}}",
    });
    try testing.expectEqual(ToolCategory.browser, nav_reload.category);
    try testing.expectEqualStrings("Reload page", nav_reload.verb_en);
    try testing.expectEqualStrings("刷新网页", nav_reload.verb_zh);

    // 5. Every kephal workspace MCP tool (excluding delegate_task/ask_user which have dedicated cards)
    const kephal_tools = [_][]const u8{
        "list_agents",         "subagent_wait",        "subagent_status",       "subagent_followup",
        "subagent_cancel",     "subagent_close",       "thread_list",           "thread_history_search",
        "thread_history_read", "session_claim_files",  "session_release_files", "message_send",
        "session_messages",    "task_status",          "artifact_publish",      "artifact_read",
        "dag_node_result",     "flow_list",            "flow_run",              "flow_status",
        "flow_wait",           "flow_confirm_timeout", "flow_resolve",          "flow_cancel",
    };
    for (kephal_tools) |name| {
        const title = try std.fmt.allocPrint(a, "kephal / {s}", .{name});
        const res = try classifyIn(a, .{ .Kind = "tool", .Title = title, .Text = "{}" });
        try testing.expectEqual(ToolCategory.mcp, res.category);
        try testing.expect(!b.same(res.verb_en, name));
        try testing.expect(!b.same(res.verb_zh, res.verb_en));
        try testing.expect(std.mem.indexOfScalar(u8, res.verb_en, '_') == null);
    }
    const claim = try classifyIn(a, .{
        .Kind = "tool",
        .Title = "kephal / session_claim_files",
        .Text = "{\"paths\":[\"gui/src/views/workbench/chat.zig\",\"gui/src/views/workbench/cua_card.zig\",\"gui/src/views/workbench/mod.zig\"]}",
    });
    try testing.expectEqualStrings("Claim files", claim.verb_en);
    try testing.expectEqualStrings("声明占用文件", claim.verb_zh);
    try testing.expectEqualStrings("gui/src/views/workbench/chat.zig, gui/src/views/workbench/cua_card.zig +1", claim.target);

    // 6. Built-in agent runtime tools
    const runtime_tools = [_][]const u8{
        "manage_subagents", "define_subagent", "send_message",   "manage_task",
        "schedule",         "run_workflow",    "swarm",          "generate_image",
        "list_resources",   "read_resource",   "skill",          "lsp",
        "enter_plan_mode",  "exit_plan_mode",  "enter_worktree", "exit_worktree",
        "tool_search",      "memory",          "command_status", "web_fetch",
    };
    for (runtime_tools) |name| {
        const res = try classifyIn(a, .{ .Kind = "tool", .Title = name, .Text = "{}" });
        try testing.expect(!b.same(res.verb_en, name));
        try testing.expect(!b.same(res.verb_zh, res.verb_en));
        try testing.expect(std.mem.indexOfScalar(u8, res.verb_en, '_') == null);
    }
}

test "outputPreview and redactBase64Images never leak giant base64 image payloads" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const fake_b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=" ++
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
    const raw = "{\"ok\":true,\"tool\":\"browser_screenshot\",\"result\":{\"content\":[{\"type\":\"image\",\"data\":\"" ++ fake_b64 ++ "\",\"mimeType\":\"image/png\"}]}}";
    const preview_out = try outputPreview(a, .{
        .Kind = "tool",
        .Title = "kephal_browser / browser_screenshot",
        .OutputTail = raw,
    });
    try testing.expect(std.mem.indexOf(u8, preview_out, "iVBORw0KGgo") == null);
    try testing.expectEqualStrings("[Image]", preview_out);

    const redacted = try redactBase64Images(a, raw);
    try testing.expect(std.mem.indexOf(u8, redacted, "iVBORw0KGgo") == null);
    try testing.expect(std.mem.indexOf(u8, redacted, "<image base64 omitted") != null);
}
