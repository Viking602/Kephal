//! A bounded Mermaid parser. All strings borrow the fence and layout is frame-local.
const std = @import("std");
const widgets = @import("widgets.zig");
const C = widgets.UiContext;
const R = widgets.Rect;
const Point = @import("core").geometry.Vec2;
const rect = widgets.rect;
const Ink = widgets.Color;
const alpha = @import("theme.zig").withAlpha;
const num = @import("scene.zig").number;
const keyId = std.hash.Wyhash.hash;

fn same(a: []const u8, other: []const u8) bool {
    return std.mem.eql(u8, a, other);
}

fn textWidth(c: *C, bytes: []const u8, px: f32, weight: widgets.FontWeight) !f32 {
    if (bytes.len == 0) return 0;
    return @ceil((try c.text.measure(bytes, .{ .px = px * c.scale, .weight = weight }, 0)).width / c.scale);
}

const Direction = enum { TD, TB, LR, RL, BT };
const Shape = enum { rectangle, rounded, pill, diamond, circle };
const Stroke = enum { arrow, plain, dashed, thick };
const Node = struct {
    id: []const u8,
    title: []const u8,
    shape: Shape = .rectangle,
    group: ?usize,
    rank: usize = 0,
    box: R = .{},
};
const Edge = struct { from: usize, to: usize, stroke: Stroke, label: []const u8 = "", back: bool = false, outer_lane: ?usize = null };
const Group = struct { title: []const u8, bounds: R = .{} };

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \r\t");
}
fn starts(s: []const u8, token: []const u8) bool {
    return std.mem.startsWith(u8, s, token);
}
fn unquote(s: []const u8) []const u8 {
    const t = trim(s);
    return if (t.len >= 2 and t[0] == '"' and t[t.len - 1] == '"') t[1 .. t.len - 1] else t;
}
const Cursor = struct {
    rest: []const u8,
    fn take(self: *Cursor, s: []const u8) bool {
        if (!starts(self.rest, s)) return false;
        self.rest = self.rest[s.len..];
        return true;
    }
    fn spaces(self: *Cursor) void {
        self.rest = std.mem.trimStart(u8, self.rest, " \t");
    }
    fn id(self: *Cursor) ![]const u8 {
        self.spaces();
        const s = self.rest;
        var i: usize = 0;
        while (i < s.len) : (i += 1) {
            const ch = s[i];
            if (std.ascii.isAlphanumeric(ch) or ch == '_' or ch >= 128) continue;
            if (ch == '-' and i > 0 and i + 1 < s.len and std.ascii.isAlphanumeric(s[i + 1])) continue;
            break;
        }
        if (i == 0) return error.Invalid;
        self.rest = s[i..];
        return s[0..i];
    }
    fn until(self: *Cursor, end: []const u8) ![]const u8 {
        const s = self.rest;
        var quoted = false;
        for (s, 0..) |ch, i| {
            if (ch == '"' and (i == 0 or s[i - 1] != '\\')) quoted = !quoted;
            if (!quoted and starts(s[i..], end)) {
                self.rest = s[i + end.len ..];
                const title = unquote(s[0..i]);
                if (title.len == 0) return error.Invalid;
                return title;
            }
        }
        return error.Invalid;
    }
};

const Diagram = struct {
    nodes: [128]Node = undefined,
    edges: [256]Edge = undefined,
    groups: [32]Group = undefined,
    n: usize = 0,
    e: usize = 0,
    g: usize = 0,
    group: ?usize = null,
    direction: Direction = .TD,
    sequence: bool = false,

    fn intern(d: *Diagram, id: []const u8) !usize {
        for (d.nodes[0..d.n], 0..) |*node, i| if (same(node.id, id)) {
            if (node.group == null) node.group = d.group;
            return i;
        };
        if (d.n == d.nodes.len) return error.Invalid;
        d.nodes[d.n] = .{ .id = id, .title = id, .group = d.group };
        d.n += 1;
        return d.n - 1;
    }
    fn edge(d: *Diagram, value: Edge) !void {
        if (d.e == d.edges.len) return error.Invalid;
        d.edges[d.e] = value;
        d.e += 1;
    }
    fn flowNode(d: *Diagram, c: *Cursor) !usize {
        const idx = try d.intern(try c.id());
        c.spaces();
        const forms = .{ .{ "([", "])", Shape.pill }, .{ "((", "))", Shape.circle }, .{ "[", "]", Shape.rectangle }, .{ "(", ")", Shape.rounded }, .{ "{", "}", Shape.diamond } };
        inline for (forms) |form| if (c.take(form[0])) {
            d.nodes[idx].title = try c.until(form[1]);
            d.nodes[idx].shape = form[2];
            break;
        };
        c.spaces();
        return idx;
    }
    fn flowLine(d: *Diagram, line: []const u8) !void {
        var c = Cursor{ .rest = line };
        if (c.take("subgraph ")) {
            if (d.group != null or d.g == d.groups.len) return error.Invalid;
            var title = unquote(c.rest);
            if (std.mem.indexOfScalar(u8, title, '[')) |i| {
                c.rest = title[i + 1 ..];
                title = try c.until("]");
                if (trim(c.rest).len != 0) return error.Invalid;
            }
            if (title.len == 0) return error.Invalid;
            d.group = d.g;
            d.groups[d.g] = .{ .title = title };
            d.g += 1;
            return;
        }
        if (same(line, "end")) {
            if (d.group == null) return error.Invalid;
            d.group = null;
            return;
        }
        if (same(line, "subgraph")) return error.Invalid;
        var from = try d.flowNode(&c);
        while (c.rest.len > 0) {
            var label: []const u8 = "";
            const stroke: Stroke = if (c.take("-->")) .arrow else if (c.take("---")) .plain else if (c.take("-.->")) .dashed else if (c.take("==>")) .thick else if (c.take("-- ")) blk: {
                label = try c.until("-->");
                break :blk .arrow;
            } else return error.Invalid;
            c.spaces();
            if (c.take("|")) label = try c.until("|");
            const to = try d.flowNode(&c);
            try d.edge(.{ .from = from, .to = to, .stroke = stroke, .label = label });
            from = to;
        }
    }
    fn sequenceLine(d: *Diagram, line: []const u8) !void {
        var c = Cursor{ .rest = line };
        if (c.take("participant ") or c.take("actor ")) {
            const actor = try d.intern(try c.id());
            c.spaces();
            if (c.rest.len != 0) {
                if (!c.take("as ") or trim(c.rest).len == 0) return error.Invalid;
                d.nodes[actor].title = unquote(c.rest);
            }
            return;
        }
        const from = try d.intern(try c.id());
        c.spaces();
        const stroke: Stroke = if (c.take("-->>") or c.take("-->")) .dashed else if (c.take("->>") or c.take("->")) .arrow else return error.Invalid;
        const to = try d.intern(try c.id());
        c.spaces();
        if (!c.take(":") or trim(c.rest).len == 0) return error.Invalid;
        try d.edge(.{ .from = from, .to = to, .stroke = stroke, .label = trim(c.rest) });
    }
    fn parse(d: *Diagram, src: []const u8, valid_end: ?*usize) !void {
        if (!std.unicode.utf8ValidateSlice(src)) return error.Invalid;
        var lines = std.mem.splitScalar(u8, src, '\n');
        var header = false;
        while (lines.next()) |raw| {
            var line = trim(raw);
            if (line.len == 0 or starts(line, "%%")) continue;
            while (line.len != 0) {
                var end: usize = 0;
                var quoted = false;
                var depth: usize = 0;
                while (end < line.len) : (end += 1) {
                    const ch = line[end];
                    if (ch == '"' and (end == 0 or line[end - 1] != '\\')) quoted = !quoted;
                    if (quoted) continue;
                    if (!d.sequence) switch (ch) {
                        '(', '{', '[' => depth += 1,
                        ')', '}', ']' => depth -|= 1,
                        else => {},
                    };
                    if (depth == 0 and (starts(line[end..], "%%") or (ch == ';' and !d.sequence))) break;
                }
                const part = trim(line[0..end]);
                line = if (end == line.len or starts(line[end..], "%%")) "" else trim(line[end + 1 ..]);
                if (part.len == 0) continue;
                if (!header) {
                    header = true;
                    if (same(part, "sequenceDiagram")) {
                        d.sequence = true;
                    } else {
                        var words = std.mem.tokenizeAny(u8, part, " \t");
                        const kind = words.next() orelse return error.Invalid;
                        if (!same(kind, "graph") and !same(kind, "flowchart")) return error.Invalid;
                        d.direction = std.meta.stringToEnum(Direction, words.next() orelse return error.Invalid) orelse return error.Invalid;
                        if (words.next() != null) return error.Invalid;
                    }
                } else if (d.sequence) try d.sequenceLine(part) else try d.flowLine(part);
                if (valid_end) |end_pos| end_pos.* = @intFromPtr(part.ptr) - @intFromPtr(src.ptr) + part.len;
            }
        }
        if (d.n == 0 or (d.group != null and valid_end == null)) return error.Invalid;
    }

    // Remove only DFS back edges for rank assignment. Draw those edges in exterior lanes.
    fn visit(d: *Diagram, id: usize, marks: *[128]u8) void {
        marks[id] = 1;
        for (d.edges[0..d.e]) |*e| if (e.from == id) {
            if (marks[e.to] == 1) e.back = true else if (marks[e.to] == 0) d.visit(e.to, marks);
        };
        marks[id] = 2;
    }
    fn assignRanks(d: *Diagram) void {
        var marks: [128]u8 = @splat(0);
        for (0..d.n) |i| if (marks[i] == 0) d.visit(i, &marks);
        var incoming = @as([128]usize, @splat(0));
        var queue: [128]usize = undefined;
        var count: usize = 0;
        for (d.edges[0..d.e]) |e| if (!e.back) {
            incoming[e.to] += 1;
        };
        for (incoming[0..d.n], 0..) |n, i| if (n == 0) {
            queue[count] = i;
            count += 1;
        };
        var index: usize = 0;
        while (index < count) : (index += 1) {
            const from = queue[index];
            for (d.edges[0..d.e]) |e| if (e.from == from and !e.back) {
                const node = &d.nodes[e.to];
                node.rank = @max(node.rank, d.nodes[from].rank + 1);
                incoming[e.to] -= 1;
                if (incoming[e.to] == 0) {
                    queue[count] = e.to;
                    count += 1;
                }
            };
        }
        std.debug.assert(count == d.n);
    }
    fn horizontal(d: *const Diagram) bool {
        return d.direction == .LR or d.direction == .RL;
    }
    fn layout(d: *Diagram, c: *C) !R {
        var node_w: f32 = 0;
        var node_h: f32 = 0;
        var gap: f32 = 52;
        for (d.nodes[0..d.n]) |*node| {
            const tw = @min(260, try textWidth(c, node.title, 13, .semibold));
            var w = @max(78, tw + 26);
            var h: f32 = 38;
            switch (node.shape) {
                .diamond => {
                    w = @max(96, tw * 2 + 22);
                    h = 68;
                },
                .circle => {
                    w = @max(55, tw + 24);
                    h = w;
                },
                else => {},
            }
            node.box = rect(0, 0, w, h);
            node_w = @max(node_w, w);
            node_h = @max(node_h, h);
        }
        for (d.edges[0..d.e]) |e| if (e.label.len != 0) {
            const label_w = @min(240, try textWidth(c, e.label, 12, .regular)) + 24;
            if (d.sequence or !d.horizontal()) node_w = @max(node_w, label_w) else gap = @max(gap, label_w);
        };
        if (d.sequence) {
            for (d.nodes[0..d.n], 0..) |*node, i| node.box.x = 12 + (node_w - node.box.w) / 2 + num(i) * (node_w + 24);
            for (d.nodes[0..d.n]) |*node| node.box.y = 12;
            return rect(0, 0, num(d.n) * (node_w + 24), 68 + num(d.e) * 54);
        }
        const horiz = d.horizontal();
        const reversed = d.direction == .RL or d.direction == .BT;
        var max_rank: usize = 0;
        for (d.nodes[0..d.n]) |node| max_rank = @max(max_rank, node.rank);
        const step_x = node_w + if (horiz) gap else 54;
        const step_y = node_h + if (horiz) @as(f32, 58) else gap + 18;
        // Allocate separate cross-axis lanes to each subgraph, then center each layer in its lanes.
        var lanes: usize = 0;
        for (0..d.g + 1) |group_index| {
            var layer_counts = @as([128]usize, @splat(0));
            const group: ?usize = if (group_index == d.g) null else group_index;
            var group_width: usize = 0;
            for (d.nodes[0..d.n]) |node| if (node.group == group) {
                layer_counts[node.rank] += 1;
                group_width = @max(group_width, layer_counts[node.rank]);
            };
            var slots = @as([128]usize, @splat(0));
            for (d.nodes[0..d.n]) |*node| if (node.group == group) {
                const major = num(if (reversed) max_rank - node.rank else node.rank);
                const cross = num(lanes + slots[node.rank]) + num(group_width - layer_counts[node.rank]) / 2;
                slots[node.rank] += 1;
                node.box.x = 18 + (if (horiz) major else cross) * step_x + (node_w - node.box.w) / 2;
                node.box.y = 32 + (if (horiz) cross else major) * step_y + (node_h - node.box.h) / 2;
                if (group) |g| d.groups[g].bounds = d.groups[g].bounds.united(node.box);
            };
            lanes += group_width;
        }
        var outer_lanes: usize = 0;
        for (d.edges[0..d.e]) |*e| if (e.back or d.nodes[e.to].rank > d.nodes[e.from].rank + 1) {
            e.outer_lane = outer_lanes;
            outer_lanes += 1;
        };
        const extra = num(outer_lanes) * 26;
        return rect(0, 0, (if (horiz) @as(f32, 0) else extra) + 36 + node_w + num(if (horiz) max_rank else lanes - 1) * step_x, (if (horiz) extra else 0) + 48 + node_h + num(if (horiz) lanes - 1 else max_rank) * step_y);
    }
};

const Canvas = struct {
    c: *C,
    x: f32,
    y: f32,
    k: f32,
    fn box(v: Canvas, r: R) R {
        return rect(v.x + r.x * v.k, v.y + r.y * v.k, r.w * v.k, r.h * v.k);
    }
    fn label(v: Canvas, r: R, title: []const u8, size: f32, bold: bool) !void {
        try v.c.labelStyled(v.box(r), title, .{ .px = size * v.k, .weight = if (bold) .semibold else .regular, .align_x = .center });
    }
    fn segment(v: Canvas, a: Point, z: Point, width: f32, ink: Ink) !void {
        const d = z.sub(a);
        const len = @sqrt(d.x * d.x + d.y * d.y);
        if (len < 0.001) return;
        const s = v.k * v.c.scale;
        const radius = width * s / 2;
        try v.c.scene.box(.{ -radius, -radius, len * s + 2 * radius, 2 * radius }, radius, ink);
        const item = &v.c.scene.items.items[v.c.scene.items.items.len - 1];
        const x = (v.x + a.x * v.k) * v.c.scale;
        const y = (v.y + a.y * v.k) * v.c.scale;
        item.i.transform0 = .{ d.x / len, -d.y / len, x, 1 };
        item.i.transform1 = .{ d.y / len, d.x / len, y, 3 };
        item.classes = 1;
        item.area = .{ .left = @intFromFloat(@floor(x + @min(0, d.x * s) - radius - 2)), .top = @intFromFloat(@floor(y + @min(0, d.y * s) - radius - 2)), .right = @intFromFloat(@ceil(x + @max(0, d.x * s) + radius + 2)), .bottom = @intFromFloat(@ceil(y + @max(0, d.y * s) + radius + 2)) };
    }
    fn line(v: Canvas, a: Point, z: Point, style: Stroke, ink: Ink) !void {
        if (style != .dashed) return v.segment(a, z, if (style == .thick) 2.6 else 1.4, ink);
        const d = z.sub(a);
        const len = @sqrt(d.x * d.x + d.y * d.y);
        var at: f32 = 0;
        while (at < len) : (at += 8) {
            const end = @min(at + 4, len);
            try v.segment(pt(a.x + d.x * at / len, a.y + d.y * at / len), pt(a.x + d.x * end / len, a.y + d.y * end / len), 1.3, ink);
        }
    }
    fn arrow(v: Canvas, tip: Point, dx: f32, dy: f32, ink: Ink) !void {
        for ([_]f32{ -1, 1 }) |side| try v.segment(tip, pt(tip.x - 7 * dx - 4 * side * dy, tip.y - 7 * dy + 4 * side * dx), 1.7, ink);
    }
    fn node(v: Canvas, n: Node) !void {
        const c = v.c;
        const r = v.box(n.box);
        const ink = if (n.shape == .diamond) c.palette.wait_accent else c.palette.accent;
        if (n.shape == .diamond) {
            // A rotated, anisotropically scaled square, with damage in screen space.
            const q = c.pixels(r);
            const side = q[3] * 0.70710678;
            try c.scene.border(.{ -side / 2, -side / 2, side, side }, 2 * v.k * c.scale, c.palette.surface_raised, ink, @splat(1.2 * v.k * c.scale), false);
            const it = &c.scene.items.items[c.scene.items.items.len - 1];
            const sx = q[2] / q[3] * 0.70710678;
            it.i.transform0 = .{ sx, -sx, q[0] + q[2] / 2, 1 };
            it.i.transform1 = .{ 0.70710678, 0.70710678, q[1] + q[3] / 2, 3 };
            it.classes = 1;
            it.area = .{ .left = @intFromFloat(@floor(q[0] - 2)), .top = @intFromFloat(@floor(q[1] - 2)), .right = @intFromFloat(@ceil(q[0] + q[2] + 2)), .bottom = @intFromFloat(@ceil(q[1] + q[3] + 2)) };
        } else try c.border(r, switch (n.shape) {
            .rounded => 10 * v.k,
            .circle, .pill => r.h / 2,
            else => 4 * v.k,
        }, c.palette.surface_raised, ink, 1.2 * v.k);
        try v.label(n.box.inset(.symmetric(if (n.shape == .diamond) n.box.w * 0.22 else 6, 0)), n.title, 13, true);
    }
};
fn pt(x: f32, y: f32) Point {
    return .{ .x = x, .y = y };
}
fn center(r: R) Point {
    return pt(r.x + r.w / 2, r.y + r.h / 2);
}

fn render(d: *const Diagram, v: Canvas, extent: R) !void {
    const c = v.c;
    for (d.groups[0..d.g]) |g| {
        if (g.bounds.isEmpty()) continue;
        const panel = g.bounds.outset(.{ .left = 12, .right = 12, .top = 27, .bottom = 10 });
        try c.border(v.box(panel), 8 * v.k, alpha(c.palette.accent, 0.045), alpha(c.palette.accent, 0.23), v.k);
        try v.label(rect(panel.x, panel.y, panel.w, 23), g.title, 12, true);
    }
    const ink = c.palette.icon_muted;
    if (d.sequence) for (d.nodes[0..d.n]) |n| {
        const x = center(n.box).x;
        try v.line(pt(x, n.box.bottom()), pt(x, extent.h - 8), .dashed, alpha(ink, 0.6));
    };
    for (d.edges[0..d.e], 0..) |e, i| {
        const a = d.nodes[e.from].box;
        const z = d.nodes[e.to].box;
        var from = center(a);
        var to = center(z);
        var middle: Point = undefined;
        var dx: f32 = 0;
        var dy: f32 = 0;
        if (d.sequence) {
            from.y = 84 + num(i) * 54;
            to.y = from.y;
            dx = if (to.x >= from.x) 1 else -1;
            if (e.from == e.to) {
                const side = from.x + a.w * 0.42;
                try v.line(from, pt(side, from.y), e.stroke, ink);
                try v.line(pt(side, from.y), pt(side, from.y + 17), e.stroke, ink);
                to.y += 17;
                try v.line(pt(side, to.y), to, e.stroke, ink);
                dx = -1;
            } else try v.line(from, to, e.stroke, ink);
            middle = pt((from.x + to.x) / 2, from.y - 13);
        } else {
            if (d.horizontal()) {
                dx = if (d.direction == .LR) 1 else -1;
                from.x += dx * a.w / 2;
                to.x -= dx * z.w / 2;
            } else {
                dy = if (d.direction == .BT) -1 else 1;
                from.y += dy * a.h / 2;
                to.y -= dy * z.h / 2;
            }
            middle = pt((from.x + to.x) / 2, (from.y + to.y) / 2);
            if (e.outer_lane) |lane| {
                const offset = 13 + num(lane) * 26;
                const out = pt(from.x + dx * 12, from.y + dy * 12);
                const dest = pt(to.x - dx * 12, to.y - dy * 12);
                const p1 = if (d.horizontal()) pt(out.x, extent.h - offset) else pt(extent.w - offset, out.y);
                const p2 = if (d.horizontal()) pt(dest.x, p1.y) else pt(p1.x, dest.y);
                const via = [_]Point{ from, out, p1, p2, dest, to };
                for (via[0..5], via[1..]) |start, end| try v.line(start, end, e.stroke, ink);
                middle = pt((p1.x + p2.x) / 2, (p1.y + p2.y) / 2);
            } else {
                const bend1 = if (d.horizontal()) pt(middle.x, from.y) else pt(from.x, middle.y);
                const bend2 = if (d.horizontal()) pt(middle.x, to.y) else pt(to.x, middle.y);
                try v.line(from, bend1, e.stroke, ink);
                try v.line(bend1, bend2, e.stroke, ink);
                try v.line(bend2, to, e.stroke, ink);
            }
        }
        if (e.stroke != .plain) try v.arrow(to, dx, dy, ink);
        if (e.label.len != 0) {
            const w = @min(extent.w, @min(240, try textWidth(c, e.label, 12, .regular)) + 14);
            const pill = rect(std.math.clamp(middle.x - w / 2, 0, extent.w - w), middle.y - 9, w, 18);
            if (!d.sequence) try c.border(v.box(pill), 9 * v.k, c.palette.surface, c.palette.border_subtle, v.k);
            try v.label(pill, e.label, 12, false);
        }
    }
    for (d.nodes[0..d.n]) |n| try v.node(n);
}

pub const DiagramKind = enum {
    flowchart,
    sequence,
    pie,
    gantt,
    class_diagram,
    state_diagram,
    er_diagram,
    mindmap,
    timeline,
    git_graph,
    quadrant,
    unknown,

    pub fn label(self: DiagramKind) []const u8 {
        return switch (self) {
            .flowchart => "Flowchart",
            .sequence => "Sequence",
            .pie => "Pie",
            .gantt => "Gantt",
            .class_diagram => "Class",
            .state_diagram => "State",
            .er_diagram => "ER",
            .mindmap => "Mindmap",
            .timeline => "Timeline",
            .git_graph => "Git Graph",
            .quadrant => "Quadrant",
            .unknown => "Mermaid",
        };
    }

    pub fn isNative(self: DiagramKind) bool {
        return self == .flowchart or self == .sequence;
    }
};

pub fn detectDiagramKind(src: []const u8) DiagramKind {
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |raw| {
        const line = trim(raw);
        if (line.len == 0 or starts(line, "%%")) continue;
        var words = std.mem.tokenizeAny(u8, line, " \t");
        const first = words.next() orelse return .unknown;
        if (same(first, "flowchart") or same(first, "graph")) return .flowchart;
        if (same(first, "sequenceDiagram")) return .sequence;
        if (same(first, "pie")) return .pie;
        if (same(first, "gantt")) return .gantt;
        if (same(first, "classDiagram") or same(first, "classDiagram-v2")) return .class_diagram;
        if (same(first, "stateDiagram") or same(first, "stateDiagram-v2")) return .state_diagram;
        if (same(first, "erDiagram")) return .er_diagram;
        if (same(first, "mindmap")) return .mindmap;
        if (same(first, "timeline")) return .timeline;
        if (same(first, "gitGraph")) return .git_graph;
        if (same(first, "quadrantChart")) return .quadrant;
        return .unknown;
    }
    return .unknown;
}

/// Progressive syntax repair for incomplete streaming Mermaid fences:
/// - closes unclosed quotes / node brackets ONLY when non-empty label text is present
/// - drops trailing incomplete arrows (e.g. `A -->`) if earlier content exists
/// - closes unclosed `subgraph` blocks
pub fn repairStreamingSource(a: std.mem.Allocator, src: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var lines = std.mem.splitScalar(u8, src, '\n');
    var kept_lines: std.ArrayList([]const u8) = .empty;
    defer kept_lines.deinit(a);
    while (lines.next()) |raw| try kept_lines.append(a, std.mem.trimEnd(u8, raw, "\r"));
    while (kept_lines.items.len > 0 and trim(kept_lines.items[kept_lines.items.len - 1]).len == 0) {
        _ = kept_lines.pop();
    }
    if (kept_lines.items.len == 0) return "";

    var open_subgraphs: usize = 0;
    for (kept_lines.items, 0..) |line, idx| {
        const is_last = idx + 1 == kept_lines.items.len;
        const t = trim(line);
        if (starts(t, "subgraph ")) open_subgraphs += 1 else if (same(t, "end") and open_subgraphs > 0) open_subgraphs -= 1;

        if (is_last and idx > 0) {
            // Drop trailing incomplete arrow such as `A -->` or `A -.->` or `A ==>`
            if (std.mem.endsWith(u8, t, "-->") or std.mem.endsWith(u8, t, "---") or std.mem.endsWith(u8, t, "-.->") or std.mem.endsWith(u8, t, "==>") or std.mem.endsWith(u8, t, "->>") or std.mem.endsWith(u8, t, "-->>") or std.mem.endsWith(u8, t, ":")) {
                continue;
            }
        }
        if (out.items.len > 0) try out.append(a, '\n');
        try out.appendSlice(a, line);

        if (is_last) {
            // Close unclosed quote / brackets ONLY if there is non-empty label content after opener
            var in_quote = false;
            var quote_start: usize = 0;
            var stack: [16]u8 = undefined;
            var sp: usize = 0;
            var opener_pos: [16]usize = undefined;
            for (line, 0..) |ch, ci| {
                if (ch == '"' and (ci == 0 or line[ci - 1] != '\\')) {
                    in_quote = !in_quote;
                    if (in_quote) quote_start = ci;
                    continue;
                }
                if (in_quote) continue;
                switch (ch) {
                    '[', '(', '{' => if (sp < stack.len) {
                        stack[sp] = ch;
                        opener_pos[sp] = ci;
                        sp += 1;
                    },
                    ']' => if (sp > 0 and stack[sp - 1] == '[') {
                        sp -= 1;
                    },
                    ')' => if (sp > 0 and stack[sp - 1] == '(') {
                        sp -= 1;
                    },
                    '}' => if (sp > 0 and stack[sp - 1] == '{') {
                        sp -= 1;
                    },
                    else => {},
                }
            }
            if (in_quote and trim(line[quote_start + 1 ..]).len > 0) {
                try out.append(a, '"');
            }
            if (sp > 0) {
                const top_content = trim(line[opener_pos[sp - 1] + 1 ..]);
                if (top_content.len > 0 and !same(top_content, "\"")) {
                    var k = sp;
                    while (k > 0) {
                        k -= 1;
                        const closer: u8 = switch (stack[k]) {
                            '[' => ']',
                            '(' => ')',
                            '{' => '}',
                            else => ']',
                        };
                        try out.append(a, closer);
                    }
                }
            }
        }
    }
    for (0..open_subgraphs) |_| try out.appendSlice(a, "\nend");
    return try out.toOwnedSlice(a);
}

/// Prepare once when a caller needs the card height before painting its background.
/// Borrows source until draw returns, with no persistent renderer resources.
pub const Layout = struct {
    diagram: Diagram,
    extent: R,
    source: []const u8,
    pub fn prepare(self: *Layout, c: *C, source: []const u8) !bool {
        self.diagram = .{};
        self.diagram.parse(source, null) catch return false;
        self.source = source;
        return self.arrange(c);
    }
    pub fn prepareLive(self: *Layout, c: *C, source: []const u8) !bool {
        const end = std.mem.findLastAny(u8, source, "\n;") orelse return false;
        var valid_end: usize = 0;
        self.diagram = .{};
        self.diagram.parse(source[0 .. end + 1], &valid_end) catch {
            // A failed statement may already have interned nodes. Rebuild just the valid prefix.
            if (valid_end == 0 or self.diagram.n == 0) return false;
            self.diagram = .{};
            self.diagram.parse(source[0..valid_end], &valid_end) catch return false;
        };
        self.source = source[0..valid_end];
        return self.arrange(c);
    }
    pub fn zoomSource(self: *const Layout, a: std.mem.Allocator) ![]const u8 {
        if (self.diagram.group == null) return self.source;
        return std.mem.concat(a, u8, &.{ self.source, "\nend" });
    }
    fn arrange(self: *Layout, c: *C) !bool {
        if (!self.diagram.sequence) self.diagram.assignRanks();
        self.extent = try self.diagram.layout(c);
        return true;
    }
    pub fn prepareStreaming(self: *Layout, c: *C, source: []const u8, streaming: bool) !bool {
        if (try self.prepare(c, source)) return true;
        if (!streaming) return false;
        const repaired = try repairStreamingSource(c.temp(), source);
        if (repaired.len == 0 or same(repaired, source)) return false;
        return self.prepare(c, repaired);
    }
    pub fn height(self: *const Layout, width: f32) f32 {
        return self.extent.h * @min(1, @max(0, width) / self.extent.w);
    }
    pub fn drawCard(self: *Layout, c: *C, area: R, key: u64, live: bool) !void {
        if (area.intersect(c.layer.clip).isEmpty()) return;
        const motion = keyId(key, "mermaid.motion");
        if (!live) {
            const prior = c.state.getPtr(motion) orelse return self.draw(c, area);
            if (!prior.flag) return self.draw(c, area);
        }
        const fit = @min(area.h, self.height(area.w)) / self.extent.h;
        const zoom = try c.tween(motion, fit * 100, 0.18, .softEase);
        const scale = zoom / 100;
        var moving = zoom != fit * 100;
        // Interpolate in card coordinates so scrolling never moves a node relative to its edges.
        const mid = self.extent.w / 2;
        for (self.diagram.groups[0..self.diagram.g]) |*g| g.bounds = .{};
        for (self.diagram.nodes[0..self.diagram.n]) |*node| {
            const id = keyId(motion, node.id);
            const target = center(node.box);
            const x = (target.x - mid) * fit;
            const y = target.y * fit;
            const px = try c.tween(widgets.childId(id, 0), x, 0.18, .softEase);
            const py = try c.tween(widgets.childId(id, 1), y, 0.18, .softEase);
            moving = moving or px != x or py != y;
            node.box.x = mid + px / scale - node.box.w / 2;
            node.box.y = py / scale - node.box.h / 2;
            if (node.group) |g| self.diagram.groups[g].bounds = self.diagram.groups[g].bounds.united(node.box);
        }
        (try c.memory(motion)).flag = live or moving;
        try self.drawAt(c, area, scale);
    }
    pub fn zoomed(self: *const Layout, c: *C, area: R) !void {
        if (area.isEmpty()) return;
        const scale = @min(area.w / self.extent.w, area.h / self.extent.h);
        try c.scene.pushClip(c.pixels(area), 0);
        defer c.scene.popClip() catch unreachable;
        try render(&self.diagram, .{ .c = c, .x = area.x + (area.w - self.extent.w * scale) / 2, .y = area.y + (area.h - self.extent.h * scale) / 2, .k = scale }, self.extent);
    }
    pub fn draw(self: *const Layout, c: *C, area: R) !void {
        const h = self.height(area.w);
        const clip = rect(area.x, area.y, area.w, h);
        if (clip.intersect(c.layer.clip).isEmpty()) return;
        try self.drawAt(c, clip, h / self.extent.h);
    }
    fn drawAt(self: *const Layout, c: *C, area: R, scale: f32) !void {
        try c.scene.pushClip(c.pixels(area), 0);
        defer c.scene.popClip() catch unreachable;
        try render(&self.diagram, .{ .c = c, .x = area.x + (area.w - self.extent.w * scale) / 2, .y = area.y, .k = scale }, self.extent);
    }
};
/// Returns null for an unsupported or incomplete diagram without emitting any primitives.
pub fn paint(c: *C, source: []const u8, area: R, draw: bool) !?f32 {
    var layout: Layout = undefined;
    if (!try layout.prepare(c, source)) return null;
    if (draw) try layout.draw(c, area);
    return layout.height(area.w);
}

test "live Mermaid keeps the valid prefix and moves an existing branch smoothly" {
    const t = std.testing;
    const c = try C.init(t.allocator, null);
    defer c.deinit();
    var layout: Layout = undefined;
    const first = "graph TD\nA --> B\n";
    const fork = first ++ "A --> C\n";
    const area = rect(0, 0, 600, 360);
    try c.beginFrame(800, 600, 1, 0);
    inline for (.{ "A -->", "A --> C[标签", "A --> C[标签\n" }) |tail| {
        try t.expect(try layout.prepareLive(c, first ++ tail));
        try t.expectEqual(2, layout.diagram.n);
        try t.expectEqual(1, layout.diagram.e);
    }
    try layout.drawCard(c, area, 42, true);
    _ = try c.finishFrame(false);
    try c.beginFrame(800, 600, 1, 0.016);
    try t.expect(try layout.prepareLive(c, fork));
    try t.expectEqual(3, layout.diagram.n);
    const target = layout.diagram.nodes[1].box.x;
    try layout.drawCard(c, area, 42, true);
    const current = layout.diagram.nodes[1].box.x;
    try t.expect(current > target and current < layout.diagram.nodes[0].box.x);
    _ = try c.finishFrame(false);
    c.scheduler.reduce_motion = true;
    try c.beginFrame(800, 600, 1, 0.032);
    try t.expect(try layout.prepareLive(c, fork));
    try layout.drawCard(c, area, 42, true);
    try t.expectApproxEqAbs(target, layout.diagram.nodes[1].box.x, 0.01);
}

test "live Mermaid handles inline edges, unfinished subgraphs and sequence messages" {
    const t = std.testing;
    const c = try C.init(t.allocator, null);
    defer c.deinit();
    try c.beginFrame(800, 600, 1, 0);
    var layout: Layout = undefined;
    try t.expect(try layout.prepareLive(c, "graph TD; A --> B; B --> C[下一步"));
    try t.expectEqual(1, layout.diagram.e);
    try t.expect(try layout.prepareLive(c, "flowchart LR\nsubgraph Core\nA --> B\nB -->\n"));
    const snapshot = try layout.zoomSource(c.temp());
    try t.expect(try layout.prepare(c, snapshot));
    try t.expectEqual(1, layout.diagram.g);
    try t.expectEqual(2, layout.diagram.n);
    try t.expect(try layout.prepareLive(c, "sequenceDiagram\nA->>B: request\nB-->>A:"));
    try t.expect(layout.diagram.sequence);
    try t.expectEqual(1, layout.diagram.e);
}
