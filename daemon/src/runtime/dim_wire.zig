//! DimAgent wire helpers. Port of Go internal/runtime/dim (wire.go AskUser
//! parsing, turn.go custom-provider binding, resolve.go companion discovery)
//! and internal/runtime/plan.go (DecodeStepsPlan).

const std = @import("std");
const catalog = @import("../providers/catalog.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

fn getStr(o: ObjectMap, k: []const u8) []const u8 {
    const v = o.get(k) orelse return "";
    return if (v == .string) v.string else "";
}

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

// -- AskUser questions (Go parseDimQuestions) --------------------------------

pub const QuestionOption = struct { label: []const u8, description: []const u8 = "" };

pub const Question = struct {
    id: []const u8,
    header: []const u8 = "",
    question: []const u8,
    options: []const QuestionOption,
    multi_select: bool = false,
    allow_custom: bool = true,
};

/// Go parseDimQuestions: 1-4 questions, unique ids, header at most 40 runes,
/// 2-6 options with unique non-empty labels. Strings borrow from input.
pub fn parseQuestions(ar: Allocator, input: ?Value) ?[]Question {
    const in = input orelse return null;
    if (in != .object) return null;
    const qv = in.object.get("questions") orelse return null;
    if (qv != .array) return null;
    const items = qv.array.items;
    if (items.len == 0 or items.len > 4) return null;
    var out: std.ArrayList(Question) = .empty;
    for (items, 0..) |raw, i| {
        if (raw != .object) return null;
        const o = raw.object;
        var id: []const u8 = getStr(o, "id");
        if (id.len == 0) id = std.fmt.allocPrint(ar, "{d}", .{i + 1}) catch return null;
        for (out.items) |prev| if (std.mem.eql(u8, prev.id, id)) return null;
        const header = getStr(o, "header");
        const header_runes = std.unicode.utf8CountCodepoints(header) catch return null;
        if (header_runes > 40) return null;
        const question = getStr(o, "question");
        if (trim(question).len == 0) return null;
        const ov = o.get("options") orelse return null;
        if (ov != .array) return null;
        if (ov.array.items.len < 2 or ov.array.items.len > 6) return null;
        var opts: std.ArrayList(QuestionOption) = .empty;
        for (ov.array.items) |opt| {
            if (opt != .object) return null;
            const label = getStr(opt.object, "label");
            if (trim(label).len == 0) return null;
            for (opts.items) |prev| if (std.mem.eql(u8, prev.label, label)) return null;
            opts.append(ar, .{ .label = label, .description = getStr(opt.object, "description") }) catch return null;
        }
        const ms = o.get("multiSelect");
        const ac = o.get("allowCustom");
        out.append(ar, .{
            .id = id,
            .header = header,
            .question = question,
            .options = opts.items,
            .multi_select = ms != null and ms.? == .bool and ms.?.bool,
            .allow_custom = if (ac) |v| (v != .bool or v.bool) else true,
        }) catch return null;
    }
    return out.items;
}

/// Go buildKephalAskUserSummary: the native Ask Card summary JSON.
pub fn askUserSummaryAlloc(a: Allocator, qs: []const Question) ![]u8 {
    const Opt = struct { label: []const u8, description: ?[]const u8 = null };
    const Q = struct {
        id: []const u8,
        header: ?[]const u8 = null,
        question: []const u8,
        isOther: bool,
        multiSelect: ?bool = null,
        options: []const Opt,
    };
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const out = try ar.alloc(Q, qs.len);
    for (qs, 0..) |q, i| {
        const opts = try ar.alloc(Opt, q.options.len);
        for (q.options, 0..) |o, j| opts[j] = .{ .label = o.label, .description = if (o.description.len > 0) o.description else null };
        out[i] = .{
            .id = q.id,
            .header = if (q.header.len > 0) q.header else null,
            .question = q.question,
            .isOther = q.allow_custom,
            .multiSelect = if (q.multi_select) true else null,
            .options = opts,
        };
    }
    return std.json.Stringify.valueAlloc(a, .{ .questions = out }, .{ .emit_null_optional_fields = false });
}

/// Go buildQuestionRespondParams. decision is the Ask Card reply:
/// "answer:{<questionId>:[values]}" answers, anything else declines.
pub fn questionRespondParamsAlloc(
    a: Allocator,
    session_id: []const u8,
    branch_id: []const u8,
    request_id: []const u8,
    call_id: []const u8,
    qs: []const Question,
    decision: []const u8,
) ![]u8 {
    const Answer = struct { questionId: []const u8, selected: []const []const u8, custom: ?[]const u8 = null };
    const Params = struct {
        sessionId: []const u8,
        branchId: []const u8,
        requestId: []const u8,
        callId: []const u8,
        answers: ?[]const Answer = null,
        declined: ?bool = null,
    };
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    var p: Params = .{
        .sessionId = session_id,
        .branchId = if (branch_id.len > 0) branch_id else "main",
        .requestId = request_id,
        .callId = call_id,
    };
    const opts: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
    if (!std.mem.startsWith(u8, decision, "answer:")) {
        p.declined = true;
        return std.json.Stringify.valueAlloc(a, p, opts);
    }
    const parsed = std.json.parseFromSliceLeaky(Value, ar, decision["answer:".len..], .{}) catch {
        p.declined = true;
        return std.json.Stringify.valueAlloc(a, p, opts);
    };
    if (parsed != .object) {
        p.declined = true;
        return std.json.Stringify.valueAlloc(a, p, opts);
    }
    var answers: std.ArrayList(Answer) = .empty;
    for (qs) |q| {
        var selected: std.ArrayList([]const u8) = .empty;
        var custom: std.ArrayList(u8) = .empty;
        if (parsed.object.get(q.id)) |vals| if (vals == .array) for (vals.array.items) |v| {
            if (v != .string or v.string.len == 0) continue;
            var known = false;
            for (q.options) |o| if (std.mem.eql(u8, o.label, v.string)) {
                known = true;
                break;
            };
            if (known) {
                try selected.append(ar, v.string);
            } else if (q.allow_custom) {
                if (custom.items.len > 0) try custom.appendSlice(ar, ", ");
                try custom.appendSlice(ar, v.string);
            }
        };
        try answers.append(ar, .{
            .questionId = q.id,
            .selected = selected.items,
            .custom = if (custom.items.len > 0) custom.items else null,
        });
    }
    p.answers = answers.items;
    return std.json.Stringify.valueAlloc(a, p, opts);
}

// -- Plan cards (Go runtime/plan.go) -----------------------------------------

/// Go normalizePlanToolName + IsPlanToolName.
pub fn isPlanToolName(name: []const u8) bool {
    var buf: [128]u8 = undefined;
    const t = trim(name);
    if (t.len == 0 or t.len > buf.len) return false;
    var low: []const u8 = std.ascii.lowerString(&buf, t);
    if (std.mem.lastIndexOf(u8, low, "__")) |i| {
        if (i + 2 < low.len) low = low[i + 2 ..];
    }
    if (std.mem.lastIndexOfAny(u8, low, ":/")) |i| {
        if (i + 1 < low.len) low = low[i + 1 ..];
    }
    low = trim(low);
    const names = [_][]const u8{ "update_steps", "update_plan", "todowrite", "todo_write" };
    for (names) |n| if (std.mem.eql(u8, low, n)) return true;
    return false;
}

/// Go NormalizePlanStepStatus.
fn planStepStatus(raw: []const u8) []const u8 {
    var buf: [32]u8 = undefined;
    const t = trim(raw);
    if (t.len > buf.len) return "pending";
    const low = std.ascii.lowerString(&buf, t);
    const groups = [_]struct { out: []const u8, in: []const []const u8 }{
        .{ .out = "completed", .in = &.{ "completed", "done", "finished", "success" } },
        .{ .out = "inProgress", .in = &.{ "in_progress", "inprogress", "running", "active" } },
        .{ .out = "failed", .in = &.{ "failed", "error" } },
        .{ .out = "skipped", .in = &.{ "skipped", "skip", "cancelled", "canceled" } },
    };
    for (groups) |g| for (g.in) |n| if (std.mem.eql(u8, low, n)) return g.out;
    return "pending";
}

fn planPriority(raw: []const u8) ?[]const u8 {
    const t = trim(raw);
    for ([_][]const u8{ "high", "medium", "low" }) |p| if (std.ascii.eqlIgnoreCase(t, p)) return p;
    return null;
}

pub const Plan = struct { json: []u8, status: []const u8 };

/// Go DecodeStepsPlan: accepts a bare step array or a wrapper with
/// explanation and steps/entries/plan/todos/items. Returns the canonical
/// {"explanation"?, "steps"?} JSON and the overall status.
pub fn decodeStepsPlan(a: Allocator, v: Value) ?Plan {
    var items: []const Value = &.{};
    var explanation: []const u8 = "";
    switch (v) {
        .array => |arr| items = arr.items,
        .object => |o| {
            explanation = trim(getStr(o, "explanation"));
            for ([_][]const u8{ "steps", "entries", "plan", "todos", "items" }) |k| {
                if (o.get(k)) |x| if (x == .array and x.array.items.len > 0) {
                    items = x.array.items;
                    break;
                };
            }
        },
        .string => |s| {
            const t = trim(s);
            if (t.len == 0 or std.mem.eql(u8, t, "null")) return null;
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const inner = std.json.parseFromSliceLeaky(Value, arena.allocator(), t, .{}) catch return null;
            if (inner == .string) return null;
            return decodeStepsPlan(a, inner);
        },
        else => return null,
    }
    const Step = struct { step: []const u8, status: []const u8, priority: ?[]const u8 = null };
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    var steps: std.ArrayList(Step) = .empty;
    var active = false;
    var failed = false;
    for (items) |it| {
        if (it != .object) continue;
        const o = it.object;
        var label: []const u8 = "";
        for ([_][]const u8{ "step", "title", "content", "text", "activeForm" }) |k| {
            const s = trim(getStr(o, k));
            if (s.len > 0) {
                label = s;
                break;
            }
        }
        if (label.len == 0) continue;
        const st = planStepStatus(getStr(o, "status"));
        if (std.mem.eql(u8, st, "inProgress") or std.mem.eql(u8, st, "pending")) active = true;
        if (std.mem.eql(u8, st, "failed")) failed = true;
        steps.append(ar, .{ .step = label, .status = st, .priority = planPriority(getStr(o, "priority")) }) catch return null;
    }
    if (steps.items.len == 0 and explanation.len == 0) return null;
    const Payload = struct { explanation: ?[]const u8 = null, steps: ?[]const Step = null };
    const json = std.json.Stringify.valueAlloc(a, Payload{
        .explanation = if (explanation.len > 0) explanation else null,
        .steps = if (steps.items.len > 0) steps.items else null,
    }, .{ .emit_null_optional_fields = false }) catch return null;
    const status: []const u8 = if (steps.items.len > 0 and !active) (if (failed) "failed" else "completed") else "inProgress";
    return .{ .json = json, .status = status };
}

/// Go tryEmitPlanFromToolResult: structuredContent, then content as a JSON
/// string, a plan value, or text blocks that hold a plan.
pub fn planFromToolResult(a: Allocator, result: ?Value) ?Plan {
    const r = result orelse return null;
    if (r != .object) return null;
    if (r.object.get("structuredContent")) |sc| if (sc == .object and sc.object.count() > 0) {
        if (decodeStepsPlan(a, sc)) |p| return p;
    };
    const c = r.object.get("content") orelse return null;
    switch (c) {
        .string => return decodeStepsPlan(a, c),
        .array => |arr| {
            // A list of content blocks carries the plan as block text.
            const blocks = arr.items.len > 0 and arr.items[0] == .object and arr.items[0].object.get("type") != null;
            if (!blocks) if (decodeStepsPlan(a, c)) |p| return p;
            for (arr.items) |b| if (b == .object) {
                const t = getStr(b.object, "text");
                if (t.len > 0) if (decodeStepsPlan(a, .{ .string = t })) |p| return p;
            };
        },
        .object => return decodeStepsPlan(a, c),
        else => {},
    }
    return null;
}

// -- Custom-provider model binding (Go resolveDimCustomModelWithTier) --------

/// A custom model that Dim reaches through startup.connection.
pub const Binding = struct {
    /// Go CustomModelQualifiedID: "<provider slug>/<model id>".
    model_id: []const u8,
    /// startupInputWire JSON.
    startup_json: []const u8,
};

/// Go SanitizeProviderSlug.
pub fn sanitizeProviderSlug(ar: Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var last_dash = false;
    for (trim(raw)) |c0| {
        const c = std.ascii.toLower(c0);
        if (std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '_') {
            try out.append(ar, c);
            last_dash = false;
        } else if (c == '-' or c == ' ' or c == '.' or c == '/') {
            if (!last_dash and out.items.len > 0) {
                try out.append(ar, '-');
                last_dash = true;
            }
        }
    }
    return @constCast(std.mem.trim(u8, out.items, "-"));
}

fn enabled(o: ObjectMap) bool {
    const v = o.get("enabled") orelse return true;
    return v != .bool or v.bool;
}

/// True when an agents list is empty (all non-AGY runtimes) or names "dim" / "dimagent".
fn agentsAllowDim(v: ?Value) bool {
    const x = v orelse return true;
    if (x != .array or x.array.items.len == 0) return true;
    for (x.array.items) |it| if (it == .string) {
        const s = trim(it.string);
        if (std.ascii.eqlIgnoreCase(s, "dim") or std.ascii.eqlIgnoreCase(s, "dimagent")) return true;
    };
    return false;
}

fn modelEntryServes(p: ObjectMap, m: ObjectMap, id: []const u8) bool {
    if (!enabled(m)) return false;
    const mid = trim(getStr(m, "id"));
    if (mid.len == 0 or !std.ascii.eqlIgnoreCase(mid, id)) return false;
    const ma = m.get("agents");
    if (ma != null and ma.? == .array and ma.?.array.items.len > 0) return agentsAllowDim(ma);
    return agentsAllowDim(p.get("agents"));
}

fn providerServesDim(p: ObjectMap) bool {
    return enabled(p) and agentsAllowDim(p.get("agents"));
}

const Wire = enum { responses, completions, anthropic, google };

fn wireFor(api: catalog.Api) ?Wire {
    return switch (api) {
        .openai_responses => .responses,
        .openai_completions => .completions,
        .anthropic => .anthropic,
        .google => .google,
        else => null,
    };
}

fn wireFromKey(k: []const u8) ?Wire {
    return wireFor(catalog.normalizeApi(k));
}

/// Go CustomModelEntry.PreferredNativeAPI.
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

/// Go CustomModelEntry.PrefersAnthropicNative.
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

const Endpoint = struct { wire: Wire, url: []const u8 };

/// Go ResolveMagpieModelEndpointForRuntime for runtime "dim". Dim supports
/// all four wires; Magpie and multi-protocol providers prefer Responses.
fn endpointFor(ar: Allocator, p: ObjectMap, m: ObjectMap) ?Endpoint {
    const api = if (catalog.isMagpieProvider(getStr(p, "id"), getStr(p, "api"))) catalog.Api.magpie else catalog.normalizeApi(getStr(p, "api"));
    const base = std.mem.trimEnd(u8, trim(getStr(p, "base_url")), "/");
    switch (api) {
        .magpie => {
            const root = catalog.magpieRoot(base);
            if (root.len == 0) return null;
            if (prefersAnthropic(m)) return .{ .wire = .anthropic, .url = root };
            return .{ .wire = .responses, .url = std.fmt.allocPrint(ar, "{s}/v1", .{root}) catch return null };
        },
        .multi => {
            var urls: [4][]const u8 = .{ "", "", "", "" };
            if (p.get("protocol_urls")) |pu| if (pu == .object) {
                var it = pu.object.iterator();
                while (it.next()) |kv| if (kv.value_ptr.* == .string) {
                    if (wireFromKey(kv.key_ptr.*)) |w| urls[@backingInt(w)] = trim(kv.value_ptr.string);
                };
            };
            // Derive standard multi-protocol URLs for known hosts when `protocol_urls` is omitted.
            if (base.len > 0) {
                if (catalog.Url.parse(base)) |u| {
                    const h = u.host;
                    const o = u.origin;
                    if (catalog.isOpenCodeHost(h)) {
                        const oai = std.fmt.allocPrint(ar, "{s}/openai/v1", .{base}) catch "";
                        const anth = std.fmt.allocPrint(ar, "{s}/anthropic", .{base}) catch "";
                        const goog = std.fmt.allocPrint(ar, "{s}/google/v1beta", .{base}) catch "";
                        if (urls[@backingInt(Wire.responses)].len == 0) urls[@backingInt(Wire.responses)] = oai;
                        if (urls[@backingInt(Wire.completions)].len == 0) urls[@backingInt(Wire.completions)] = oai;
                        if (urls[@backingInt(Wire.anthropic)].len == 0) urls[@backingInt(Wire.anthropic)] = anth;
                        if (urls[@backingInt(Wire.google)].len == 0) urls[@backingInt(Wire.google)] = goog;
                    } else if (std.ascii.eqlIgnoreCase(h, "api.deepseek.com")) {
                        if (urls[@backingInt(Wire.completions)].len == 0) urls[@backingInt(Wire.completions)] = std.fmt.allocPrint(ar, "{s}/v1", .{o}) catch "";
                        if (urls[@backingInt(Wire.anthropic)].len == 0) urls[@backingInt(Wire.anthropic)] = std.fmt.allocPrint(ar, "{s}/anthropic", .{o}) catch "";
                    } else if (std.ascii.eqlIgnoreCase(h, "openrouter.ai") or std.ascii.eqlIgnoreCase(h, "www.openrouter.ai")) {
                        if (urls[@backingInt(Wire.completions)].len == 0) urls[@backingInt(Wire.completions)] = std.fmt.allocPrint(ar, "{s}/api/v1", .{o}) catch "";
                        if (urls[@backingInt(Wire.anthropic)].len == 0) urls[@backingInt(Wire.anthropic)] = std.fmt.allocPrint(ar, "{s}/api", .{o}) catch "";
                    } else if (std.ascii.eqlIgnoreCase(h, "api.minimaxi.com") or std.ascii.eqlIgnoreCase(h, "api.minimax.io")) {
                        if (urls[@backingInt(Wire.completions)].len == 0) urls[@backingInt(Wire.completions)] = std.fmt.allocPrint(ar, "{s}/v1", .{o}) catch "";
                        if (urls[@backingInt(Wire.anthropic)].len == 0) urls[@backingInt(Wire.anthropic)] = std.fmt.allocPrint(ar, "{s}/anthropic", .{o}) catch "";
                    } else if (std.ascii.eqlIgnoreCase(h, "open.bigmodel.cn") or std.ascii.eqlIgnoreCase(h, "api.z.ai")) {
                        const coding = std.ascii.findIgnoreCase(u.path, "/coding") != null;
                        if (urls[@backingInt(Wire.completions)].len == 0) urls[@backingInt(Wire.completions)] = std.fmt.allocPrint(ar, "{s}{s}", .{ o, if (coding) "/api/coding/paas/v4" else "/api/paas/v4" }) catch "";
                        if (urls[@backingInt(Wire.anthropic)].len == 0) urls[@backingInt(Wire.anthropic)] = std.fmt.allocPrint(ar, "{s}/api/anthropic", .{o}) catch "";
                    } else if ((std.ascii.eqlIgnoreCase(h, "api.kimi.com") or std.ascii.eqlIgnoreCase(h, "api.kimi.ai")) and std.ascii.findIgnoreCase(u.path, "/coding") != null) {
                        if (urls[@backingInt(Wire.completions)].len == 0) urls[@backingInt(Wire.completions)] = std.fmt.allocPrint(ar, "{s}/coding/v1", .{o}) catch "";
                        if (urls[@backingInt(Wire.anthropic)].len == 0) urls[@backingInt(Wire.anthropic)] = std.fmt.allocPrint(ar, "{s}/coding", .{o}) catch "";
                    } else if (std.ascii.eqlIgnoreCase(h, "api.siliconflow.cn") or std.ascii.eqlIgnoreCase(h, "api.siliconflow.com")) {
                        if (urls[@backingInt(Wire.completions)].len == 0) urls[@backingInt(Wire.completions)] = std.fmt.allocPrint(ar, "{s}/v1", .{o}) catch "";
                        if (urls[@backingInt(Wire.anthropic)].len == 0) urls[@backingInt(Wire.anthropic)] = o;
                    }
                }
            }
            if (preferredNative(m)) |w| if (urls[@backingInt(w)].len > 0) return .{ .wire = w, .url = urls[@backingInt(w)] };
            if (std.ascii.findIgnoreCase(getStr(m, "id"), "claude") != null and urls[@backingInt(Wire.anthropic)].len > 0)
                return .{ .wire = .anthropic, .url = urls[@backingInt(Wire.anthropic)] };
            for ([_]Wire{ .responses, .completions, .anthropic, .google }) |w| {
                if (urls[@backingInt(w)].len > 0) return .{ .wire = w, .url = urls[@backingInt(w)] };
            }
            if (base.len > 0) return .{ .wire = .completions, .url = base };
            return null;
        },
        else => {
            if (base.len == 0) return null;
            return .{ .wire = wireFor(api).?, .url = base };
        },
    }
}

const Hit = struct { p: ObjectMap, m: ObjectMap };

fn findModel(providers: []const Value, raw: []const u8) ?Hit {
    // 1. Exact "<providerID>/<modelID>".
    if (std.mem.indexOfScalar(u8, raw, '/')) |i| {
        const prov = raw[0..i];
        const mid = raw[i + 1 ..];
        var slug_buf: [256]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&slug_buf);
        const norm = sanitizeProviderSlug(fba.allocator(), prov) catch "";
        for (providers) |pv| {
            if (pv != .object or !providerServesDim(pv.object)) continue;
            const pid = getStr(pv.object, "id");
            var pid_buf: [256]u8 = undefined;
            var pid_fba = std.heap.FixedBufferAllocator.init(&pid_buf);
            const pid_slug = sanitizeProviderSlug(pid_fba.allocator(), pid) catch "";
            if (!std.ascii.eqlIgnoreCase(pid, norm) and !std.ascii.eqlIgnoreCase(pid, prov) and !std.ascii.eqlIgnoreCase(pid_slug, norm)) continue;
            const models = pv.object.get("models") orelse continue;
            if (models != .array) continue;
            for (models.array.items) |mv| if (mv == .object and modelEntryServes(pv.object, mv.object, mid))
                return .{ .p = pv.object, .m = mv.object };
        }
    }
    // 2. A unique bare model id.
    var found: ?Hit = null;
    for (providers) |pv| {
        if (pv != .object or !providerServesDim(pv.object)) continue;
        const models = pv.object.get("models") orelse continue;
        if (models != .array) continue;
        for (models.array.items) |mv| if (mv == .object and modelEntryServes(pv.object, mv.object, raw)) {
            if (found != null) return null;
            found = .{ .p = pv.object, .m = mv.object };
        };
    }
    return found;
}

/// Go resolveDimCustomModelWithTier (direct connection part). Binds a model
/// of an enabled custom provider that serves "dim". settings_json is the
/// daemon settings, with or without the {"settings":...} wrapper. session_hint
/// names the x-opencode-session for OpenCode hosts. Returns null when the
/// model is not a custom provider model; the caller then uses the plain
/// provider/model selection.
pub fn resolveCustomModel(ar: Allocator, settings_json: []const u8, raw_model: []const u8, session_hint: []const u8) ?Binding {
    return resolveCustomModelWithDataDir(ar, "", settings_json, raw_model, session_hint);
}

pub fn resolveCustomModelWithDataDir(ar: Allocator, data_dir: []const u8, settings_json: []const u8, raw_model: []const u8, session_hint: []const u8) ?Binding {
    const providers_mod = @import("../providers/providers.zig");
    const opencode_oauth = @import("../providers/opencode_oauth.zig");
    const q = trim(raw_model);
    if (q.len == 0 or settings_json.len == 0) return null;
    const parsed = std.json.parseFromSliceLeaky(Value, ar, settings_json, .{}) catch return null;
    if (parsed != .object) return null;
    const root = if (parsed.object.get("settings")) |s| (if (s == .object) s.object else parsed.object) else parsed.object;
    const hit: ?Hit = if (root.get("model_providers")) |list| (if (list == .array) findModel(list.array.items, q) else null) else null;
    if (hit == null) {
        // Fallback: shared Codex OAuth bridge (ONLY Codex OAuth may be shared with other agents).
        if (data_dir.len > 0) if (providers_mod.codexOAuthModelId(q)) |codex_mid| {
            if (providers_mod.codexOAuthProxyEndpointAlloc(ar, data_dir, settings_json, null) catch null) |ep| {
                const Conn = struct { apiFormat: []const u8, baseUrl: []const u8, apiKey: []const u8 };
                const Startup = struct { connection: Conn, contextWindow: u64 = 400_000, maxOutputTokens: u64 = 32_768 };
                const startup = std.json.Stringify.valueAlloc(ar, Startup{
                    .connection = .{
                        .apiFormat = "openai-responses",
                        .baseUrl = ep.base_url,
                        .apiKey = ep.proxy_token,
                    },
                }, .{}) catch return null;
                const model_id = std.fmt.allocPrint(ar, "kephal-codex-oauth/{s}", .{codex_mid}) catch return null;
                return .{ .model_id = model_id, .startup_json = startup };
            }
        };
        return null;
    }
    const matched = hit.?;
    const ep = endpointFor(ar, matched.p, matched.m) orelse return null;

    const raw_key = catalog.resolveKeyRefAlloc(ar, getStr(matched.p, "api_key")) catch return null;
    var key: []const u8 = raw_key;
    var oauth_org: []const u8 = "";
    if (key.len == 0 and data_dir.len > 0 and catalog.isOAuthMode(getStr(matched.p, "auth_mode"))) {
        const pid = getStr(matched.p, "id");
        if (opencode_oauth.providerSupportsOAuth(pid, ep.url)) {
            if (opencode_oauth.forDataDir(data_dir)) |mgr| {
                if (mgr.resolveBearer(ar, pid, ep.url, "")) |b| {
                    if (b.access.len > 0) key = b.access;
                    if (b.org_id.len > 0) oauth_org = b.org_id;
                } else |_| {}
            } else |_| {}
        }
    }
    if (catalog.isMagpieProvider(getStr(matched.p, "id"), getStr(matched.p, "api"))) {
        const k = trim(key);
        key = if (k.len > 0 and !std.ascii.eqlIgnoreCase(k, "magpie")) k else "magpie-dim";
    }
    const api_format: []const u8 = switch (ep.wire) {
        .responses => "openai-responses",
        .google => "gemini",
        .anthropic => "anthropic",
        .completions => "openai-compatible",
    };
    const skip: []const u8 = if (key.len == 0) "" else switch (ep.wire) {
        .anthropic => "x-api-key",
        .google => "x-goog-api-key",
        else => "authorization",
    };
    var headers: std.json.ObjectMap = .empty;
    if (matched.p.get("headers")) |hv| if (hv == .object) {
        var it = hv.object.iterator();
        while (it.next()) |kv| {
            const k = trim(kv.key_ptr.*);
            const v = if (kv.value_ptr.* == .string) trim(kv.value_ptr.string) else "";
            if (k.len == 0 or v.len == 0) continue;
            if (skip.len > 0 and std.ascii.eqlIgnoreCase(k, skip)) continue;
            headers.put(ar, k, .{ .string = v }) catch return null;
        }
    };
    if (oauth_org.len > 0 and !hasHeader(headers, "x-opencode-org-id")) {
        headers.put(ar, "x-opencode-org-id", .{ .string = oauth_org }) catch return null;
    }
    if (catalog.Url.parse(ep.url)) |u| if (catalog.isOpenCodeHost(u.host)) {
        if (!hasHeader(headers, "x-opencode-session") and trim(session_hint).len > 0)
            headers.put(ar, "x-opencode-session", .{ .string = std.fmt.allocPrint(ar, "ses_{s}", .{trim(session_hint)}) catch return null }) catch return null;
        if (!hasHeader(headers, "user-agent")) headers.put(ar, "User-Agent", .{ .string = "Kephal/1.0" }) catch return null;
    };
    const ctx = getInt(matched.m, "context_window");
    const max_out = getInt(matched.m, "max_tokens");
    const Conn = struct {
        apiFormat: []const u8,
        baseUrl: []const u8,
        apiKey: ?[]const u8 = null,
        headers: ?std.json.Value = null,
    };
    const Startup = struct { connection: Conn, contextWindow: ?u64 = null, maxOutputTokens: ?u64 = null };
    const startup = std.json.Stringify.valueAlloc(ar, Startup{
        .connection = .{
            .apiFormat = api_format,
            .baseUrl = ep.url,
            .apiKey = if (key.len > 0) key else null,
            .headers = if (headers.count() > 0) .{ .object = headers } else null,
        },
        .contextWindow = if (ctx > 0) @intCast(ctx) else null,
        .maxOutputTokens = if (max_out > 0) @intCast(max_out) else null,
    }, .{ .emit_null_optional_fields = false }) catch return null;
    const slug = sanitizeProviderSlug(ar, getStr(matched.p, "id")) catch return null;
    const mid = trim(getStr(matched.m, "id"));
    const model_id = if (slug.len == 0) mid else if (mid.len == 0) slug else std.fmt.allocPrint(ar, "{s}/{s}", .{ slug, mid }) catch return null;
    return .{ .model_id = model_id, .startup_json = startup };
}

fn hasHeader(h: std.json.ObjectMap, name: []const u8) bool {
    var it = h.iterator();
    while (it.next()) |kv| if (std.ascii.eqlIgnoreCase(kv.key_ptr.*, name)) return true;
    return false;
}

fn getInt(o: ObjectMap, k: []const u8) i64 {
    const v = o.get(k) orelse return 0;
    return switch (v) {
        .integer => |i| i,
        .float => |f| @intFromFloat(@max(0, f)),
        else => 0,
    };
}

// -- Companion assets (Go discoverDimCompanions) -----------------------------

pub const Companions = struct { web_assets: []const u8 = "", defaults: []const u8 = "" };

/// Go discoverDimCompanions. The package root is two levels above the native
/// binary. Web assets are a directory with index.html; defaults is
/// default-plugins.json in the package root.
pub fn discoverCompanions(io: std.Io, ar: Allocator, bin_path: []const u8) Companions {
    if (bin_path.len == 0) return .{};
    const bin_dir = std.fs.path.dirname(bin_path) orelse return .{};
    const pkg = std.fs.path.dirname(bin_dir) orelse return .{};
    var out: Companions = .{};
    const parent = std.fs.path.dirname(pkg) orelse pkg;
    const cands = [_][]const []const u8{
        &.{ pkg, "web" },
        &.{ parent, "dimcode-web", "web" },
        &.{ pkg, "node_modules", "dimcode-web", "web" },
    };
    for (cands) |parts| {
        const dir = std.fs.path.join(ar, parts) catch continue;
        const index = std.fs.path.join(ar, &.{ dir, "index.html" }) catch continue;
        if (isFile(io, index)) {
            out.web_assets = dir;
            break;
        }
    }
    const defaults = std.fs.path.join(ar, &.{ pkg, "default-plugins.json" }) catch return out;
    if (isFile(io, defaults)) out.defaults = defaults;
    return out;
}

fn isFile(io: std.Io, path: []const u8) bool {
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind != .directory;
}

// -- Tests --------------------------------------------------------------------

test "dim ask_user questions parse, summarize and answer like Go" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const input = try std.json.parseFromSliceLeaky(Value, ar,
        \\{"questions":[{"header":"Scope","question":"Which modules?","multiSelect":true,
        \\"options":[{"label":"Core","description":"daemon"},{"label":"UI"}]},
        \\{"id":"when","question":"When?","allowCustom":false,"options":[{"label":"Now"},{"label":"Later"}]}]}
    , .{});
    const qs = parseQuestions(ar, input).?;
    try std.testing.expectEqual(@as(usize, 2), qs.len);
    try std.testing.expectEqualStrings("1", qs[0].id);
    try std.testing.expect(!qs[1].allow_custom);

    const sum = try askUserSummaryAlloc(a, qs);
    defer a.free(sum);
    try std.testing.expectEqualStrings(
        \\{"questions":[{"id":"1","header":"Scope","question":"Which modules?","isOther":true,"multiSelect":true,"options":[{"label":"Core","description":"daemon"},{"label":"UI"}]},{"id":"when","question":"When?","isOther":false,"options":[{"label":"Now"},{"label":"Later"}]}]}
    , sum);

    const ok = try questionRespondParamsAlloc(a, "s1", "", "r1", "c1", qs, "answer:{\"1\":[\"Core\",\"Tests\"],\"when\":[\"Soon\"]}");
    defer a.free(ok);
    try std.testing.expectEqualStrings(
        \\{"sessionId":"s1","branchId":"main","requestId":"r1","callId":"c1","answers":[{"questionId":"1","selected":["Core"],"custom":"Tests"},{"questionId":"when","selected":[]}]}
    , ok);
    const no = try questionRespondParamsAlloc(a, "s1", "b1", "r1", "c1", qs, "decline");
    defer a.free(no);
    try std.testing.expectEqualStrings(
        \\{"sessionId":"s1","branchId":"b1","requestId":"r1","callId":"c1","declined":true}
    , no);

    // Go limits: too few options, duplicate ids.
    const bad = try std.json.parseFromSliceLeaky(Value, ar,
        \\{"questions":[{"question":"x","options":[{"label":"only"}]}]}
    , .{});
    try std.testing.expect(parseQuestions(ar, bad) == null);
}

test "dim plan tools decode into the canonical plan payload" {
    const a = std.testing.allocator;
    try std.testing.expect(isPlanToolName("TodoWrite"));
    try std.testing.expect(isPlanToolName("mcp__kephal__update_plan"));
    try std.testing.expect(isPlanToolName("functions:todo_write"));
    try std.testing.expect(!isPlanToolName("bash"));
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const v = try std.json.parseFromSliceLeaky(Value, arena.allocator(),
        \\{"explanation":" why ","todos":[{"content":"Read","status":"done","priority":"High"},{"content":"Edit","status":"in_progress"}]}
    , .{});
    const p = decodeStepsPlan(a, v).?;
    defer a.free(p.json);
    try std.testing.expectEqualStrings(
        \\{"explanation":"why","steps":[{"step":"Read","status":"completed","priority":"high"},{"step":"Edit","status":"inProgress"}]}
    , p.json);
    try std.testing.expectEqualStrings("inProgress", p.status);
    const r = try std.json.parseFromSliceLeaky(Value, arena.allocator(),
        \\{"content":[{"type":"text","text":"[{\"step\":\"A\",\"status\":\"completed\"}]"}]}
    , .{});
    const p2 = planFromToolResult(a, r).?;
    defer a.free(p2.json);
    try std.testing.expectEqualStrings("completed", p2.status);
}

test "dim binds a custom provider model through startup.connection" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const settings =
        \\{"settings":{"model_providers":[
        \\ {"id":"My GW","api":"anthropic","base_url":"https://gw.example/v1/","api_key":"sk-1","enabled":true,
        \\  "headers":{"x-api-key":"drop","X-Team":"t"},
        \\  "models":[{"id":"claude-x","enabled":true,"context_window":200000,"max_tokens":8192}]},
        \\ {"id":"other","api":"openai-responses","base_url":"https://o.example/v1","enabled":true,"agents":["codex"],
        \\  "models":[{"id":"m1","enabled":true}]},
        \\ {"id":"mp","api":"magpie","base_url":"http://127.0.0.1:3425/v1","enabled":true,
        \\  "models":[{"id":"m2","enabled":true}]}]}}
    ;
    const b = resolveCustomModel(ar, settings, "my-gw/claude-x", "t1").?;
    try std.testing.expectEqualStrings("my-gw/claude-x", b.model_id);
    try std.testing.expectEqualStrings(
        \\{"connection":{"apiFormat":"anthropic","baseUrl":"https://gw.example/v1","apiKey":"sk-1","headers":{"X-Team":"t"}},"contextWindow":200000,"maxOutputTokens":8192}
    , b.startup_json);
    // Bare id lookup, and a provider limited to other agents does not bind.
    try std.testing.expect(resolveCustomModel(ar, settings, "claude-x", "") != null);
    try std.testing.expect(resolveCustomModel(ar, settings, "other/m1", "") == null);
    const m = resolveCustomModel(ar, settings, "mp/m2", "").?;
    try std.testing.expectEqualStrings(
        \\{"connection":{"apiFormat":"openai-responses","baseUrl":"http://127.0.0.1:3425/v1","apiKey":"magpie-dim"}}
    , m.startup_json);
    try std.testing.expect(resolveCustomModel(ar, settings, "openai/gpt-5", "") == null);
}

test "dim companion discovery finds web assets and default plugins" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "pkg/bin");
    try tmp.dir.createDirPath(io, "pkg/web");
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/web/index.html", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/default-plugins.json", .data = "{}" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const bin = try std.fs.path.join(arena.allocator(), &.{ root, "pkg", "bin", "dimcode" });
    const c = discoverCompanions(io, arena.allocator(), bin);
    try std.testing.expect(std.mem.endsWith(u8, c.web_assets, "web"));
    try std.testing.expect(std.mem.endsWith(u8, c.defaults, "default-plugins.json"));
}
