//! RPC validates user-supplied questions strictly. Runtime input may contain
//! vendor-specific entries, so it keeps the usable questions and skips the rest.
const std = @import("std");
const shared = @import("shared");
const fields = shared.fields;
const RawBuilder = shared.json_raw.RawBuilder;
const getOptBool = fields.optionalBool;
const max_questions = 8;
const max_options = 12;
const default_ids = blk: {
    var ids: [max_questions][]const u8 = undefined;
    for (&ids, 1..) |*id, index| id.* = std.fmt.comptimePrint("q{d}", .{index});
    break :blk ids;
};

/// Metadata borrows the parsed request or static IDs. Only json is owned.
const Question = struct { id: []const u8, header: []const u8, question: []const u8 };
pub const Summary = struct {
    json: []u8,
    items: [max_questions]Question,
    count: usize,

    pub fn questions(self: *const Summary) []const Question {
        return self.items[0..self.count];
    }
};

pub fn normalize(a: std.mem.Allocator, questions: ?std.json.Value, mode: enum { rpc, runtime }) !Summary {
    const qs = questions orelse return error.InvalidParams;
    if (qs != .array) return error.InvalidParams;
    var rb: RawBuilder = .{};
    errdefer rb.deinit(a);
    var items: [max_questions]Question = undefined;
    var count: usize = 0;
    try rb.appendRaw(a, "{\"questions\":[");
    for (qs.array.items) |q| {
        if (count == max_questions) break;
        const q_text = if (q == .object) fields.trimmedString(q.object, "question") else "";
        if (q_text.len == 0) {
            if (mode == .rpc) return error.InvalidParams;
            continue;
        }
        const qo = q.object;
        const raw_id = fields.trimmedString(qo, "id");
        const qid = if (raw_id.len > 0) raw_id else default_ids[count];
        const header = fields.trimmedString(qo, "header");
        const multi = (getOptBool(qo, "multi_select") orelse false) or
            (getOptBool(qo, "multiSelect") orelse false) or
            (getOptBool(qo, "is_multi_select") orelse false) or
            (getOptBool(qo, "isMultiSelect") orelse false);
        const secret = (getOptBool(qo, "secret") orelse false) or
            (getOptBool(qo, "isSecret") orelse false);
        // MCP names the option allow_custom, while native runtimes use isOther.
        // Keep each source's precedence for payloads containing both fields.
        const custom = getOptBool(qo, "allow_custom");
        const other = getOptBool(qo, "isOther");
        const preferred = if (mode == .rpc) custom orelse other else other orelse custom;
        var allow_other = preferred orelse getOptBool(qo, "is_other") orelse true;

        var opt_buf: RawBuilder = .{};
        defer opt_buf.deinit(a);
        var opt_count: usize = 0;
        if (qo.get("options")) |ov| {
            if (ov == .array) {
                try opt_buf.beginArray(a);
                for (ov.array.items) |opt| {
                    if (opt_count >= max_options) break;
                    var lbl: []const u8 = "";
                    var desc: []const u8 = "";
                    if (opt == .string) {
                        lbl = std.mem.trim(u8, opt.string, " \t\r\n");
                    } else if (opt == .object) {
                        lbl = fields.trimmedString(opt.object, "label");
                        if (lbl.len == 0) lbl = fields.trimmedString(opt.object, "title");
                        if (lbl.len == 0) lbl = fields.trimmedString(opt.object, "value");
                        desc = fields.trimmedString(opt.object, "description");
                    }
                    if (lbl.len == 0) continue;
                    if (opt_count > 0) try opt_buf.appendByte(a, ',');
                    var of = true;
                    try opt_buf.beginObject(a);
                    try opt_buf.fieldString(a, &of, "label", lbl);
                    if (desc.len > 0) try opt_buf.fieldString(a, &of, "description", desc);
                    try opt_buf.endObject(a);
                    opt_count += 1;
                }
                try opt_buf.endArray(a);
            }
        }
        if (opt_count == 0) allow_other = true;

        if (count > 0) try rb.appendByte(a, ',');
        var qf = true;
        try rb.beginObject(a);
        try rb.fieldString(a, &qf, "id", qid);
        if (header.len > 0) try rb.fieldString(a, &qf, "header", header);
        try rb.fieldString(a, &qf, "question", q_text);
        try rb.fieldBool(a, &qf, "isOther", allow_other);
        if (multi) try rb.fieldBool(a, &qf, "multiSelect", true);
        if (secret) try rb.fieldBool(a, &qf, "isSecret", true);
        if (opt_count > 0) try rb.fieldRaw(a, &qf, "options", opt_buf.bytes());
        try rb.endObject(a);

        items[count] = .{ .id = qid, .header = header, .question = q_text };
        count += 1;
    }
    if (count == 0) return error.InvalidParams;
    try rb.appendRaw(a, "]}");
    return .{ .json = try rb.buf.toOwnedSlice(a), .items = items, .count = count };
}

test "question aliases, generated IDs, option fallback and validation modes" {
    const t = std.testing;
    var parsed = try std.json.parseFromSlice(std.json.Value, t.allocator,
        \\[null,{"question":" Mode? ","isOther":false,"allow_custom":true,"options":[{"title":" A "}]},{"question":"More?","isOther":false}]
    , .{});
    defer parsed.deinit();
    try t.expectError(error.InvalidParams, normalize(t.allocator, parsed.value, .rpc));
    const tolerant = try normalize(t.allocator, parsed.value, .runtime);
    defer t.allocator.free(tolerant.json);
    try t.expectEqualStrings("q2", tolerant.questions()[1].id);
    try t.expectEqualStrings(
        \\{"questions":[{"id":"q1","question":"Mode?","isOther":false,"options":[{"label":"A"}]},{"id":"q2","question":"More?","isOther":true}]}
    , tolerant.json);
    _ = parsed.value.array.orderedRemove(0);
    const strict = try normalize(t.allocator, parsed.value, .rpc);
    defer t.allocator.free(strict.json);
    const normalized = try std.json.parseFromSlice(std.json.Value, t.allocator, strict.json, .{});
    defer normalized.deinit();
    try t.expect(normalized.value.object.get("questions").?.array.items[0].object.get("isOther").?.bool);
}
