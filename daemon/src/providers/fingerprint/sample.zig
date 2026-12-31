//! Streaming SSE / JSON sampler (`sdk/go/sample.go`, MIT License, Ikaleio/dubias).
const std = @import("std");
const shared = @import("shared");
const http = @import("../../net/http.zig");
const types = @import("types.zig");
const feats = @import("features.zig");
const req_mod = @import("request.zig");
const Allocator = std.mem.Allocator;

pub const SampleCallback = struct {
    ctx: *anyopaque,
    on_sample: *const fn (ctx: *anyopaque, sample: types.Sample) void,
};

const max_response_bytes: usize = 8 * 1024 * 1024;
const max_error_bytes: usize = 128 * 1024;

fn isCompletedFinish(finish: []const u8) bool {
    return std.mem.eql(u8, finish, "stop") or
        std.mem.eql(u8, finish, "end_turn") or
        std.mem.eql(u8, finish, "completed");
}

fn jsonObj(v: ?std.json.Value) ?std.json.ObjectMap {
    const x = v orelse return null;
    return if (x == .object) x.object else null;
}

fn jsonArr(v: ?std.json.Value) []const std.json.Value {
    const x = v orelse return &.{};
    return if (x == .array) x.array.items else &.{};
}

fn jsonStr(v: ?std.json.Value) []const u8 {
    const x = v orelse return "";
    return if (x == .string) x.string else "";
}

fn jsonOptStr(v: ?std.json.Value) ?[]const u8 {
    const x = v orelse return null;
    return if (x == .string) x.string else null;
}

fn jsonTruthy(v: ?std.json.Value) bool {
    const x = v orelse return false;
    return switch (x) {
        .null => false,
        .bool => |b| b,
        .string => |s| s.len > 0,
        .integer => |i| i != 0,
        .float => |f| f != 0.0 and !std.math.isNan(f),
        .number_string => |s| s.len > 0 and !std.mem.eql(u8, s, "0"),
        .array, .object => true,
    };
}

fn firstNonEmpty(values: []const ?std.json.Value) []const u8 {
    for (values) |v| {
        const s = jsonStr(v);
        if (s.len > 0) return s;
    }
    return "";
}

fn responseTextAlloc(a: Allocator, data: std.json.ObjectMap) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (jsonArr(data.get("output"))) |item_v| {
        const item = jsonObj(item_v) orelse continue;
        if (!std.mem.eql(u8, jsonStr(item.get("type")), "message")) continue;
        for (jsonArr(item.get("content"))) |part_v| {
            const part = jsonObj(part_v) orelse continue;
            if (std.mem.eql(u8, jsonStr(part.get("type")), "output_text")) {
                try out.appendSlice(a, jsonStr(part.get("text")));
            }
        }
    }
    return out.toOwnedSlice(a);
}

fn upstreamErrorAlloc(ar: Allocator, data: std.json.ObjectMap) !?[]const u8 {
    const err_v = data.get("error");
    const kind = jsonStr(data.get("type"));
    if (jsonTruthy(err_v) or std.mem.eql(u8, kind, "error")) {
        const err_obj = jsonObj(err_v);
        const msg = firstNonEmpty(&.{
            if (err_obj) |eo| eo.get("message") else null,
            data.get("message"),
            err_v,
        });
        const final_msg = if (msg.len > 0) msg else "Request failed.";
        return try std.fmt.allocPrint(ar, "Upstream error: {s}", .{final_msg});
    }
    return null;
}

/// Redacts the API key, strips ANSI CSI escapes and C0/C1 control characters,
/// and caps output at 500 UTF-16 code units.
pub fn cleanErrorAlloc(a: Allocator, raw_msg: []const u8, api_key: []const u8) ![]u8 {
    // Step 1: redact key
    var redacted: std.ArrayList(u8) = .empty;
    defer redacted.deinit(a);
    if (api_key.len > 0) {
        var pos: usize = 0;
        while (std.mem.indexOfPos(u8, raw_msg, pos, api_key)) |hit| {
            try redacted.appendSlice(a, raw_msg[pos..hit]);
            try redacted.appendSlice(a, "[REDACTED]");
            pos = hit + api_key.len;
        }
        try redacted.appendSlice(a, raw_msg[pos..]);
    } else {
        try redacted.appendSlice(a, raw_msg);
    }

    // Step 2: strip ANSI CSI (`\x1b\[[0-?]*[ -/]*[@-~]`)
    const src = redacted.items;
    var stripped: std.ArrayList(u8) = .empty;
    defer stripped.deinit(a);
    var i: usize = 0;
    while (i < src.len) {
        if (src[i] == 0x1b and i + 1 < src.len and src[i + 1] == '[') {
            var j = i + 2;
            while (j < src.len and src[j] >= 0x30 and src[j] <= 0x3f) : (j += 1) {}
            while (j < src.len and src[j] >= 0x20 and src[j] <= 0x2f) : (j += 1) {}
            if (j < src.len and src[j] >= 0x40 and src[j] <= 0x7e) {
                i = j + 1;
                continue;
            }
        }
        try stripped.append(a, src[i]);
        i += 1;
    }

    // Step 3: replace C0/C1 controls with ' ' and cap at 500 UTF-16 code units
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var utf16_units: usize = 0;
    var k: usize = 0;
    const s = stripped.items;
    while (k < s.len) {
        const b = s[k];
        if (b < 0x80) {
            const out_b: u8 = if (b <= 0x1f or b == 0x7f) ' ' else b;
            if (utf16_units + 1 > 500) break;
            try out.append(a, out_b);
            utf16_units += 1;
            k += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(b) catch {
            if (utf16_units + 1 > 500) break;
            try out.appendSlice(a, "\xef\xbf\xbd");
            utf16_units += 1;
            k += 1;
            continue;
        };
        if (k + seq_len > s.len) {
            if (utf16_units + 1 > 500) break;
            try out.appendSlice(a, "\xef\xbf\xbd");
            utf16_units += 1;
            break;
        }
        const cp = std.unicode.utf8Decode(s[k .. k + seq_len]) catch {
            if (utf16_units + 1 > 500) break;
            try out.appendSlice(a, "\xef\xbf\xbd");
            utf16_units += 1;
            k += 1;
            continue;
        };
        if (cp >= 0x80 and cp <= 0x9f) {
            if (utf16_units + 1 > 500) break;
            try out.append(a, ' ');
            utf16_units += 1;
        } else {
            const units: usize = if (cp > 0xffff) 2 else 1;
            if (utf16_units + units > 500) break;
            try out.appendSlice(a, s[k .. k + seq_len]);
            utf16_units += units;
        }
        k += seq_len;
    }
    return out.toOwnedSlice(a);
}

fn lossyUtf8Alloc(a: Allocator, bytes: []const u8) ![]u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return a.dupe(u8, bytes);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < bytes.len) {
        const b = bytes[i];
        if (b < 0x80) {
            try out.append(a, b);
            i += 1;
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(b) catch {
            try out.appendSlice(a, "\xef\xbf\xbd");
            i += 1;
            continue;
        };
        if (i + len > bytes.len or std.unicode.utf8Decode(bytes[i .. i + len]) == error.Utf8InvalidStartByte) {
            try out.appendSlice(a, "\xef\xbf\xbd");
            i += 1;
            continue;
        }
        if (std.unicode.utf8Decode(bytes[i .. i + len])) |_| {
            try out.appendSlice(a, bytes[i .. i + len]);
            i += len;
        } else |_| {
            try out.appendSlice(a, "\xef\xbf\xbd");
            i += 1;
        }
    }
    return out.toOwnedSlice(a);
}

const FrameDelims = struct { index: usize, size: usize };

fn findFrameEnd(buf: []const u8) ?FrameDelims {
    for (0..buf.len) |i| {
        if (std.mem.startsWith(u8, buf[i..], "\r\n\r\n")) return .{ .index = i, .size = 4 };
        if (std.mem.startsWith(u8, buf[i..], "\n\n")) return .{ .index = i, .size = 2 };
        if (std.mem.startsWith(u8, buf[i..], "\r\r")) return .{ .index = i, .size = 2 };
    }
    return null;
}

const Sampler = struct {
    ar: Allocator,
    opts: req_mod.Options,
    expected: usize,
    sample: types.Sample,
    finish: []const u8 = "",
    terminal: bool = false,
    truncated: bool = false,
    raw: std.ArrayList(u8) = .empty,
    sse_buf: std.ArrayList(u8) = .empty,
    event_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    numbers: feats.NumberScanner = .{},
    received: usize = 0,
    body_buf: std.ArrayList(u8) = .empty,
    body_started: bool = false,
    is_sse: bool = false,
    status: u16 = 0,
    started_ms: i64,
    first_byte_seen: bool = false,
    early_stopped: bool = false,
    stream_err: ?[]const u8 = null,
    cb: ?SampleCallback = null,

    fn nowMs() i64 {
        return shared.time.awakeMs();
    }

    fn report(self: *const Sampler) void {
        if (self.cb) |cb| cb.on_sample(cb.ctx, self.sample);
    }

    fn markFirstByte(self: *Sampler) void {
        if (!self.first_byte_seen) {
            self.first_byte_seen = true;
            self.sample.first_byte_ms = @max(@as(i64, 0), nowMs() - self.started_ms);
        }
    }

    fn acceptText(self: *Sampler, text: []const u8, final: bool) !void {
        // Stream callbacks borrow the growing answer. Only a final replacement
        // needs copying out of an event's scratch arena.
        const raw = if (final) try self.ar.dupe(u8, text) else text;
        self.sample.raw_text = raw;
        self.sample.text = raw;
        const run = self.numbers.scan(raw, final);
        self.sample.count = run.len;
        if (!self.opts.strict and run.len >= self.expected) {
            const numbers = try run.valuesAlloc(self.ar, self.expected);
            self.sample.text = try feats.joinNumbersAlloc(self.ar, numbers);
            self.sample.count = self.expected;
            self.truncated = !final or run.len > self.expected;
        }
        self.report();
    }

    fn appendText(self: *Sampler, part: []const u8) !void {
        if (part.len == 0 or self.truncated) return;
        try self.raw.appendSlice(self.ar, part);
        try self.acceptText(self.raw.items, false);
    }

    fn captureMetadata(self: *Sampler, data: std.json.ObjectMap) !void {
        const model_field = if (self.opts.api == .gemini) "modelVersion" else "model";
        const id_field = if (self.opts.api == .gemini) "responseId" else "id";
        if (jsonOptStr(data.get(model_field))) |m| {
            if (!std.mem.eql(u8, self.sample.response_model orelse "", m)) self.sample.response_model = try self.ar.dupe(u8, m);
        }
        if (jsonOptStr(data.get(id_field))) |id| {
            if (!std.mem.eql(u8, self.sample.response_id orelse "", id)) self.sample.response_id = try self.ar.dupe(u8, id);
        }
    }

    fn geminiTextAlloc(self: *Sampler, data: std.json.ObjectMap) ![]u8 {
        var candidate: ?std.json.ObjectMap = null;
        for (jsonArr(data.get("candidates"))) |item_v| {
            const item = jsonObj(item_v) orelse continue;
            if (item.get("index")) |iv| {
                const is_zero = switch (iv) {
                    .integer => |n| n == 0,
                    .float => |f| f == 0.0,
                    else => false,
                };
                if (is_zero) {
                    candidate = item;
                    break;
                }
            } else if (candidate == null) {
                candidate = item;
            }
        }
        var reason = if (candidate) |c| jsonStr(c.get("finishReason")) else "";
        if (jsonObj(data.get("promptFeedback"))) |pf| {
            const blocked = jsonStr(pf.get("blockReason"));
            if (blocked.len > 0 and !std.mem.eql(u8, blocked, "BLOCK_REASON_UNSPECIFIED")) {
                reason = "content_filter";
            }
        }
        if (std.mem.eql(u8, reason, "SAFETY") or std.mem.eql(u8, reason, "RECITATION") or
            std.mem.eql(u8, reason, "BLOCKLIST") or std.mem.eql(u8, reason, "PROHIBITED_CONTENT") or
            std.mem.eql(u8, reason, "SPII") or std.mem.eql(u8, reason, "MODEL_ARMOR") or
            std.mem.eql(u8, reason, "IMAGE_SAFETY") or std.mem.eql(u8, reason, "IMAGE_PROHIBITED_CONTENT") or
            std.mem.eql(u8, reason, "IMAGE_RECITATION"))
        {
            reason = "content_filter";
        } else if (std.mem.eql(u8, reason, "STOP")) {
            reason = "stop";
        } else if (std.mem.eql(u8, reason, "MAX_TOKENS")) {
            reason = "length";
        } else if (std.mem.eql(u8, reason, "FINISH_REASON_UNSPECIFIED")) {
            reason = "";
        }
        if (reason.len > 0) {
            self.finish = try self.ar.dupe(u8, reason);
            self.terminal = true;
        }
        var text: std.ArrayList(u8) = .empty;
        if (candidate) |c| {
            if (jsonObj(c.get("content"))) |content| {
                for (jsonArr(content.get("parts"))) |pv| {
                    const part = jsonObj(pv) orelse continue;
                    const is_thought = if (part.get("thought")) |tv| (tv == .bool and tv.bool) else false;
                    if (!is_thought) try text.appendSlice(self.ar, jsonStr(part.get("text")));
                }
            }
        }
        return text.toOwnedSlice(self.ar);
    }

    fn processEvent(self: *Sampler, bytes: []const u8) !?[]const u8 {
        // Dynamic JSON, multi-line joins and replacement characters live
        // for one event. Persist only fields that the sample actually uses.
        defer _ = self.event_arena.reset(.{ .retain_with_limit = 256 << 10 });
        const temp = self.event_arena.allocator();
        const frame = if (std.unicode.utf8ValidateSlice(bytes)) bytes else try lossyUtf8Alloc(temp, bytes);
        var data_lines: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeAny(u8, frame, "\r\n");
        while (it.next()) |line| {
            if (std.mem.startsWith(u8, line, "data:")) {
                var payload = line["data:".len..];
                if (payload.len > 0 and payload[0] == ' ') payload = payload[1..];
                try data_lines.append(temp, payload);
            }
        }
        if (data_lines.items.len == 0) return null;
        const text = if (data_lines.items.len == 1) data_lines.items[0] else try std.mem.join(temp, "\n", data_lines.items);
        if (text.len == 0) return null;
        if (std.mem.eql(u8, std.mem.trim(u8, text, " \t\r\n"), "[DONE]")) {
            self.terminal = true;
            return null;
        }

        const parsed = std.json.parseFromSliceLeaky(std.json.Value, temp, text, .{ .allocate = .alloc_if_needed }) catch {
            return "The SSE response contains invalid JSON.";
        };
        const data = jsonObj(parsed) orelse return null;
        if (try upstreamErrorAlloc(self.ar, data)) |emsg| return emsg;
        try self.captureMetadata(data);

        const kind = jsonStr(data.get("type"));
        switch (self.opts.api) {
            .chat_completions => {
                const choices = jsonArr(data.get("choices"));
                var choice: ?std.json.ObjectMap = null;
                for (choices) |cv| {
                    const co = jsonObj(cv) orelse continue;
                    if (co.get("index")) |iv| {
                        const is_zero = switch (iv) {
                            .integer => |n| n == 0,
                            .float => |f| f == 0.0,
                            else => false,
                        };
                        if (is_zero) {
                            choice = co;
                            break;
                        }
                    }
                }
                if (choice == null and choices.len > 0) choice = jsonObj(choices[0]);
                if (choice) |co| {
                    if (jsonObj(co.get("delta"))) |delta| {
                        if (jsonTruthy(delta.get("refusal"))) return "The model refused the request.";
                        if (jsonOptStr(delta.get("content"))) |content| try self.appendText(content);
                    }
                    if (jsonTruthy(co.get("finish_reason"))) {
                        const fr = jsonStr(co.get("finish_reason"));
                        if (fr.len > 0) self.finish = try self.ar.dupe(u8, fr);
                    }
                }
            },
            .messages => {
                if (std.mem.eql(u8, kind, "message_start")) {
                    if (jsonObj(data.get("message"))) |msg| try self.captureMetadata(msg);
                } else if (std.mem.eql(u8, kind, "content_block_start")) {
                    if (jsonObj(data.get("content_block"))) |blk| {
                        if (std.mem.eql(u8, jsonStr(blk.get("type")), "text")) {
                            try self.appendText(jsonStr(blk.get("text")));
                        }
                    }
                } else if (std.mem.eql(u8, kind, "content_block_delta")) {
                    if (jsonObj(data.get("delta"))) |delta| {
                        if (std.mem.eql(u8, jsonStr(delta.get("type")), "text_delta")) {
                            try self.appendText(jsonStr(delta.get("text")));
                        }
                    }
                } else if (std.mem.eql(u8, kind, "message_delta")) {
                    if (jsonObj(data.get("delta"))) |delta| {
                        const sr = jsonStr(delta.get("stop_reason"));
                        if (sr.len > 0) self.finish = try self.ar.dupe(u8, sr);
                    }
                } else if (std.mem.eql(u8, kind, "message_stop")) {
                    self.terminal = true;
                }
            },
            .gemini => {
                const content = try self.geminiTextAlloc(data);
                if (content.len > 0 and !std.mem.eql(u8, self.finish, "content_filter")) {
                    try self.appendText(content);
                }
            },
            .responses => {
                if (std.mem.eql(u8, kind, "response.created") or std.mem.eql(u8, kind, "response.in_progress")) {
                    if (jsonObj(data.get("response"))) |resp| try self.captureMetadata(resp);
                } else if (std.mem.eql(u8, kind, "response.output_text.delta")) {
                    try self.appendText(jsonStr(data.get("delta")));
                } else if (std.mem.eql(u8, kind, "response.output_text.done")) {
                    if (self.sample.raw_text.len == 0) try self.acceptText(jsonStr(data.get("text")), true);
                } else if (std.mem.eql(u8, kind, "response.output_item.done")) {
                    if (self.sample.raw_text.len == 0) {
                        if (data.get("item")) |item_v| {
                            var wrap = std.json.ObjectMap.empty;
                            var arr: std.json.Array = .empty;
                            try arr.append(self.ar, item_v);
                            try wrap.put(self.ar, "output", .{ .array = arr });
                            const txt = try responseTextAlloc(self.ar, wrap);
                            try self.acceptText(txt, true);
                        }
                    }
                } else if (std.mem.eql(u8, kind, "response.refusal.delta")) {
                    return "The model refused the request.";
                } else if (std.mem.eql(u8, kind, "response.completed")) {
                    if (jsonObj(data.get("response"))) |resp| {
                        try self.captureMetadata(resp);
                        self.terminal = true;
                        const st = jsonStr(resp.get("status"));
                        self.finish = if (st.len > 0) try self.ar.dupe(u8, st) else "completed";
                        const full = try responseTextAlloc(self.ar, resp);
                        if (full.len > 0 and !self.truncated) try self.acceptText(full, true);
                    } else {
                        self.terminal = true;
                        self.finish = "completed";
                    }
                } else if (std.mem.eql(u8, kind, "response.failed") or std.mem.eql(u8, kind, "response.incomplete")) {
                    const resp = jsonObj(data.get("response"));
                    const err_obj = if (resp) |r| jsonObj(r.get("error")) else null;
                    const inc_obj = if (resp) |r| jsonObj(r.get("incomplete_details")) else null;
                    const reason = firstNonEmpty(&.{
                        if (err_obj) |e| e.get("message") else null,
                        if (inc_obj) |ic| ic.get("reason") else null,
                    });
                    const chosen = if (reason.len > 0) reason else kind;
                    return try std.fmt.allocPrint(self.ar, "Responses request did not complete: {s}.", .{chosen});
                }
            },
        }
        if (std.mem.eql(u8, self.finish, "refusal") or std.mem.eql(u8, self.finish, "content_filter")) {
            return "The model refused the request.";
        }
        return null;
    }

    fn processJsonBody(self: *Sampler, content: []const u8) !?[]const u8 {
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, self.ar, content, .{ .allocate = .alloc_always }) catch {
            return "The server did not return valid JSON or SSE.";
        };
        self.markFirstByte();
        const data = jsonObj(parsed) orelse return "The server did not return valid JSON or SSE.";
        if (try upstreamErrorAlloc(self.ar, data)) |emsg| return emsg;
        try self.captureMetadata(data);

        var text: []const u8 = "";
        switch (self.opts.api) {
            .responses => {
                text = try responseTextAlloc(self.ar, data);
                const st = jsonStr(data.get("status"));
                self.finish = try self.ar.dupe(u8, st);
                self.terminal = std.mem.eql(u8, self.finish, "completed");
            },
            .messages => {
                var b: std.ArrayList(u8) = .empty;
                for (jsonArr(data.get("content"))) |pv| {
                    const part = jsonObj(pv) orelse continue;
                    if (std.mem.eql(u8, jsonStr(part.get("type")), "text")) {
                        try b.appendSlice(self.ar, jsonStr(part.get("text")));
                    }
                }
                text = try b.toOwnedSlice(self.ar);
                self.finish = try self.ar.dupe(u8, jsonStr(data.get("stop_reason")));
                self.terminal = true;
            },
            .gemini => {
                text = try self.geminiTextAlloc(data);
            },
            .chat_completions => {
                const choices = jsonArr(data.get("choices"));
                const choice = if (choices.len > 0) jsonObj(choices[0]) else null;
                if (choice) |co| {
                    if (jsonObj(co.get("message"))) |msg| {
                        if (jsonTruthy(msg.get("refusal"))) return "The model refused the request.";
                        text = jsonStr(msg.get("content"));
                    }
                    self.finish = try self.ar.dupe(u8, jsonStr(co.get("finish_reason")));
                }
                self.terminal = true;
            },
        }
        if (std.mem.eql(u8, self.finish, "refusal") or std.mem.eql(u8, self.finish, "content_filter")) {
            return "The model refused the request.";
        }
        if (!self.terminal or !isCompletedFinish(self.finish)) {
            return try self.incompleteErrorAlloc();
        }
        try self.acceptText(text, true);
        return null;
    }

    fn incompleteErrorAlloc(self: *Sampler) ![]const u8 {
        const f = if (self.finish.len > 0) self.finish else "missing finish status";
        return std.fmt.allocPrint(self.ar, "The response did not complete ({s}).", .{f});
    }

    fn httpStatusErrorAlloc(self: *Sampler) ![]const u8 {
        const body = try lossyUtf8Alloc(self.ar, self.body_buf.items);
        var detail: []const u8 = if (std.mem.startsWith(u8, std.mem.trimStart(u8, body, " \t\r\n"), "<")) "The server returned HTML instead of a model response." else body;
        if (std.json.parseFromSliceLeaky(std.json.Value, self.ar, self.body_buf.items, .{ .allocate = .alloc_always })) |parsed| {
            if (jsonObj(parsed)) |data| {
                const err_obj = jsonObj(data.get("error"));
                const msg = firstNonEmpty(&.{
                    if (err_obj) |eo| eo.get("message") else null,
                    data.get("message"),
                    data.get("detail"),
                    data.get("error"),
                });
                if (msg.len > 0) detail = msg;
            }
        } else |_| {}
        if (detail.len == 0) {
            const st_enum: std.http.Status = @fromBackingInt(@intCast(self.status));
            detail = st_enum.phrase() orelse "Error";
        }
        return std.fmt.allocPrint(self.ar, "HTTP {d}: {s}", .{ self.status, detail });
    }

    fn onHead(ctx_ptr: *anyopaque, head: shared.HttpClient.Head) anyerror!void {
        const self: *Sampler = @ptrCast(@alignCast(ctx_ptr));
        self.status = @backingInt(head.status);
        self.is_sse = shared.HttpClient.isEventStream(head);
    }

    // Some gateways drop the MIME type or replace it with application/json.
    // Buffer only until the first field is identifiable, even if the UTF-8
    // BOM or "data:" is split across callbacks. Never retry a paid request.
    fn startBody(self: *Sampler, chunk: []const u8) !?[]const u8 {
        try self.body_buf.appendSlice(self.ar, chunk);
        const bom = "\xef\xbb\xbf";
        var payload = std.mem.trimStart(u8, self.body_buf.items, " \t\r\n");
        if (payload.len != 0 and payload.len < bom.len and std.mem.startsWith(u8, bom, payload)) return null;
        if (std.mem.startsWith(u8, payload, bom)) payload = std.mem.trimStart(u8, payload[bom.len..], " \t\r\n");
        if (payload.len == 0) {
            self.body_buf.clearRetainingCapacity();
            return null;
        }
        if (payload[0] == '<') {
            self.stream_err = "The server returned HTML instead of a model response.";
            return null;
        }
        if (payload[0] == '{' or payload[0] == '[') {
            self.is_sse = false;
        } else {
            for ([_][]const u8{ "data:", "event:", "id:", "retry:", ":" }) |field| {
                if (std.mem.startsWith(u8, payload, field)) {
                    self.is_sse = true;
                    break;
                }
                if (std.mem.startsWith(u8, field, payload)) return null;
            }
        }
        self.body_started = true;
        self.markFirstByte();
        if (!self.is_sse) {
            // Keep the JSON body contiguous without a leading BOM.
            const body = self.body_buf.items;
            if (payload.len != body.len) std.mem.copyForwards(u8, body[0..payload.len], payload);
            self.body_buf.items.len = payload.len;
            return null;
        }
        self.sample.state = "streaming";
        self.report();
        return payload;
    }

    fn onChunk(ctx_ptr: *anyopaque, chunk: []const u8) bool {
        const self: *Sampler = @ptrCast(@alignCast(ctx_ptr));
        if (chunk.len == 0) return true;
        if (self.status < 200 or self.status > 299) {
            const rem = max_error_bytes -| self.body_buf.items.len;
            if (rem > 0) {
                self.body_buf.appendSlice(self.ar, chunk[0..@min(rem, chunk.len)]) catch return false;
            }
            return true;
        }
        if (chunk.len > max_response_bytes -| self.received) {
            self.stream_err = "The model response exceeded the size limit.";
            return false;
        }
        self.received += chunk.len;
        const bytes = if (!self.body_started) blk: {
            const initial = self.startBody(chunk) catch return false;
            break :blk initial orelse return self.stream_err == null;
        } else if (!self.is_sse) {
            self.body_buf.appendSlice(self.ar, chunk) catch return false;
            return true;
        } else chunk;
        if (self.terminal or self.truncated) {
            self.early_stopped = true;
            return false;
        }
        // A delimiter can straddle callbacks. Scan each completed frame
        // once and compact only the final incomplete suffix of this chunk.
        var search = self.sse_buf.items.len -| 3;
        self.sse_buf.appendSlice(self.ar, bytes) catch return false;
        var consumed: usize = 0;
        while (!self.terminal and !self.truncated) {
            const delim = findFrameEnd(self.sse_buf.items[search..]) orelse break;
            const end = search + delim.index;
            const maybe_err = self.processEvent(self.sse_buf.items[consumed..end]) catch return false;
            consumed = end + delim.size;
            search = consumed;
            if (maybe_err) |emsg| {
                self.stream_err = emsg;
                return false;
            }
        }
        if (consumed > 0) {
            const rest = self.sse_buf.items[consumed..];
            std.mem.copyForwards(u8, self.sse_buf.items[0..rest.len], rest);
            self.sse_buf.items.len = rest.len;
        }
        if (self.terminal or self.truncated) {
            self.early_stopped = true;
            return false;
        }
        return true;
    }
};

fn formatTimeoutSecondsAlloc(ar: Allocator, timeout_ms: u32) ![]u8 {
    if (timeout_ms % 1000 == 0) {
        return std.fmt.allocPrint(ar, "{d}", .{timeout_ms / 1000});
    }
    var buf: [32]u8 = undefined;
    const raw = std.fmt.bufPrint(&buf, "{d:.3}", .{@as(f64, @floatFromInt(timeout_ms)) / 1000.0}) catch unreachable;
    const trimmed = std.mem.trimEnd(u8, raw, "0");
    return ar.dupe(u8, std.mem.trimEnd(u8, trimmed, "."));
}

/// Sends one challenge request and returns the settled `Sample` (strings live in `ar`).
pub fn requestSampleAlloc(
    ar: Allocator,
    opts: req_mod.Options,
    challenge: types.Challenge,
    cancel: ?*const std.atomic.Value(bool),
    cb: ?SampleCallback,
) !types.Sample {
    var sampler = Sampler{
        .ar = ar,
        .opts = opts,
        .expected = challenge.expected_count,
        .sample = .{
            .state = "waiting",
            .expected_count = challenge.expected_count,
        },
        .started_ms = Sampler.nowMs(),
        .cb = cb,
    };
    defer sampler.event_arena.deinit();
    sampler.report();

    if (cancel) |flag| {
        if (flag.load(.acquire)) {
            sampler.sample.state = "cancelled";
            sampler.sample.@"error" = "Cancelled.";
            sampler.report();
            return sampler.sample;
        }
    }

    const built = switch (try req_mod.buildRequestAlloc(ar, opts, challenge.prompt)) {
        .ok => |b| b,
        .err => |emsg| {
            sampler.sample.state = "failed";
            sampler.sample.@"error" = try cleanErrorAlloc(ar, emsg, opts.api_key);
            sampler.report();
            return sampler.sample;
        },
    };

    const http_headers = try ar.alloc(http.HeaderKV, built.headers.len);
    for (built.headers, 0..) |h, i| http_headers[i] = .{ .name = h.name, .value = h.value };

    // For streaming requests, timeout_ms bounds the idle wait (including waiting for first SSE byte).
    // For JSON requests, timeout_ms bounds the whole request.
    const req_timeout: u32 = if (opts.stream) 0 else opts.timeout_ms;
    const req_idle: u32 = if (opts.stream) opts.timeout_ms else 0;

    const fetch_res = http.fetchStream(ar, .{
        .method = "POST",
        .url = built.url,
        .headers = http_headers,
        .body = built.body_json,
        .timeout_ms = req_timeout,
        .idle_timeout_ms = req_idle,
        .follow_redirects = false,
        .cancel = cancel,
    }, .{
        .ctx = &sampler,
        .on_head = Sampler.onHead,
        .on_chunk = Sampler.onChunk,
    });

    var err_msg: ?[]const u8 = null;
    if (fetch_res) |_| {
        if (sampler.status < 200 or sampler.status > 299) {
            err_msg = try sampler.httpStatusErrorAlloc();
        } else if (sampler.stream_err) |se| {
            err_msg = se;
        } else if (!sampler.body_started) {
            err_msg = "The server returned an empty response.";
        } else if (sampler.is_sse) {
            const trailing = std.mem.trim(u8, sampler.sse_buf.items, " \t\r\n");
            if (!sampler.terminal and !sampler.truncated and trailing.len > 0) {
                err_msg = try sampler.processEvent(sampler.sse_buf.items);
            }
        } else {
            err_msg = try sampler.processJsonBody(sampler.body_buf.items);
        }
    } else |err| {
        if (sampler.early_stopped and sampler.stream_err == null and sampler.status >= 200 and sampler.status <= 299) {
            // Intentional early abort after truncation or terminal SSE event.
        } else if (sampler.stream_err) |se| {
            err_msg = se;
        } else if (cancel != null and cancel.?.load(.acquire)) {
            sampler.sample.state = "cancelled";
            sampler.sample.@"error" = "Cancelled.";
            sampler.report();
            return sampler.sample;
        } else if (err == error.Timeout and opts.timeout_ms > 0) {
            const secs = try formatTimeoutSecondsAlloc(ar, opts.timeout_ms);
            const waiting = if (opts.stream) "the first SSE byte" else "the JSON response";
            err_msg = try std.fmt.allocPrint(ar, "Timed out after {s}s waiting for {s}.", .{ secs, waiting });
        } else {
            err_msg = @errorName(err);
        }
    }

    if (err_msg == null) {
        if (cancel != null and cancel.?.load(.acquire)) {
            sampler.sample.state = "cancelled";
            sampler.sample.@"error" = "Cancelled.";
            sampler.report();
            return sampler.sample;
        }
        if (!sampler.truncated and (!sampler.terminal or !isCompletedFinish(sampler.finish))) {
            err_msg = try sampler.incompleteErrorAlloc();
        } else {
            if (!sampler.truncated) {
                try sampler.acceptText(sampler.sample.raw_text, true);
            }
            const min_n = feats.minimumNumbers(sampler.expected);
            if (sampler.sample.count < min_n) {
                err_msg = try std.fmt.allocPrint(ar, "Too few valid numbers: {d}; need at least {d}.", .{ sampler.sample.count, min_n });
            }
        }
    }

    if (err_msg) |emsg| {
        sampler.sample.state = "failed";
        sampler.sample.@"error" = try cleanErrorAlloc(ar, emsg, opts.api_key);
    } else {
        sampler.sample.state = if (sampler.truncated) "truncated" else "complete";
    }
    sampler.report();
    return sampler.sample;
}

test "fingerprint detects split field names and BOM and still reports live deltas" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const opts = (try req_mod.validateOptions(ar, .{
        .base_url = "https://example.invalid",
        .api_key = "test",
        .model = "test",
        .api = "responses",
    })).ok;
    for ([_][]const u8{ "", "\xef\xbb\xbf", "  \n", "event: response.output_text.delta\r\n", ":ping\r\n\r\n" }) |prefix| {
        var s = Sampler{ .ar = ar, .opts = opts, .expected = 90, .sample = .{}, .status = 200, .started_ms = Sampler.nowMs() };
        defer s.event_arena.deinit();
        for ([_][]const u8{ prefix, "data: {\"type\":\"response.output_text.delta\",\"delta\":\"12,34, \"}\r\n\r\n" }) |part| {
            for (0..part.len) |i| try std.testing.expect(Sampler.onChunk(&s, part[i..][0..1]));
        }
        try std.testing.expectEqualStrings("streaming", s.sample.state);
        try std.testing.expectEqualStrings("12,34, ", s.sample.raw_text);
        try std.testing.expectEqual(2, s.sample.count);
        try std.testing.expect(!Sampler.onChunk(&s, "data: {\"type\":\"response.completed\"}\n\n"));
        try std.testing.expect(s.terminal and s.early_stopped and s.stream_err == null);
    }
}

test "fingerprint stream handles packed frames, a split delimiter and cumulative size limits" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const opts = (try req_mod.validateOptions(ar, .{ .base_url = "https://example.invalid", .api_key = "test", .model = "test", .api = "responses" })).ok;
    var s = Sampler{ .ar = ar, .opts = opts, .expected = 20, .sample = .{}, .status = 200, .started_ms = Sampler.nowMs() };
    defer s.event_arena.deinit();
    const first = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"12,3\"}\r\n\r\n";
    const second = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"4, \"}\r\n\r\n";
    try t.expect(Sampler.onChunk(&s, first ++ second ++ first[0 .. first.len - 1]));
    try t.expectEqual(2, s.sample.count);
    try t.expectEqualStrings("12,34, ", s.sample.raw_text);
    try t.expect(Sampler.onChunk(&s, "\n" ++ second));
    try t.expectEqual(4, s.sample.count);
    try t.expectEqual(0, s.sse_buf.items.len);
    try t.expectEqualStrings("12,34, 12,34, ", s.sample.raw_text);
    try t.expectEqual(2 * (first.len + second.len), s.received);
    s.received = max_response_bytes - 1;
    try t.expect(!Sampler.onChunk(&s, ":ping\n\n"));
    try t.expect(s.stream_err != null);
}
