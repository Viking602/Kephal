//! Coordinates exposed to views are DIPs. Route native input against the last
//! presented hit tree, then beginFrame, paint the view, and finishFrame.
const std = @import("std");
const core = @import("core");
const draw = @import("scene.zig");
const fonts = @import("text.zig");
const selection_api = @import("selection.zig");
const icons = @import("icon_renderer.zig");
pub const theme = @import("theme.zig");
pub const platform = @import("platform.zig");
pub const Rect = core.geometry.Rect;
pub const Point = core.geometry.Vec2;
pub const Color = theme.Color;
pub const FontWeight = fonts.FontWeight;
pub const LabelOptions = struct {
    px: f32 = 14,
    weight: FontWeight = .regular,
    mono: bool = false,
    color: ?Color = null,
    align_x: enum { left, center, right } = .left,
    ellipsis: bool = true,
};
pub const View = *const fn (*UiContext, Rect) anyerror!void;
pub fn viewFn(comptime f: anytype) View {
    return struct {
        fn paint(c: *UiContext, r: Rect) anyerror!void {
            return f(c, r);
        }
    }.paint;
}
pub const Key = enum(u32) { backspace = 8, tab = 9, enter = 13, escape = 27, space = 32, page_up = 33, page_down = 34, end = 35, home = 36, left = 37, up = 38, right = 39, down = 40, delete = 46, a = 65, c = 67, v = 86, x = 88, y = 89, z = 90, _ };
pub const Mods = struct { ctrl: bool = false, shift: bool = false, alt: bool = false };
pub const Input = union(enum) {
    move: Point,
    down: Point,
    up: Point,
    context: Point,
    leave,
    blur,
    scroll: struct { at: Point, dy: f32, source: core.virtual_list.ScrollInput = .wheel },
    end_trackpad: bool,
    key: struct { code: Key, mods: Mods = .{} },
    text: []const u8,
    preedit: struct { bytes: []const u8, caret: usize },
    commit: []const u8,
    cancel_ime,
};
pub const Routed = struct { input: Input, target: ?u64, clicked: bool = false, dragging: bool = false };
pub const Interaction = struct { clicked: bool = false, hovered: bool = false, pressed: bool = false, focused: bool = false, down: bool = false };
pub const Clipboard = struct {
    context: *anyopaque,
    read: *const fn (*anyopaque, std.mem.Allocator) anyerror![]u8,
    write: *const fn (*anyopaque, []const u8) anyerror!void,
};
const Region = struct { hit: core.layout.HitRegion, wheel: ?u64 };
const FocusScope = struct { id: u64, opener: ?u64 };
pub const Layer = struct {
    scene: draw.Scene,
    regions: std.ArrayList(Region) = .empty,
    children: std.ArrayList(*Layer) = .empty,
    parent: ?*Layer = null,
    trap: ?u64 = null,
    initial_focus: ?u64 = null,
    modal: bool = false,
    topmost: bool = false,
    motion_layer: core.motion.Layer = .workbench,
    clip: Rect,
    wheel: ?u64 = null,
};
pub const Memory = struct {
    seen: u64,
    effort: ?*@import("effort_slider.zig").EffortSliderState = null,
    spring: ?core.motion.Spring = null,
    index: usize = 0,
    first: usize = 0,
    scroll_x: f32 = 0,
};
pub fn childId(parent: u64, index: usize) u64 {
    return std.hash.Wyhash.hash(parent, std.mem.asBytes(&index));
}
pub fn rect(x: f32, y: f32, w: f32, h: f32) Rect {
    return .{ .x = x, .y = y, .w = @max(0, w), .h = @max(0, h) };
}
pub const UiContext = struct {
    a: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    input_arena: std.heap.ArenaAllocator,
    palette: theme.Palette,
    text: fonts.Engine,
    icons: icons.IconAtlas,
    layout: core.layout.Engine,
    scheduler: core.motion.FrameScheduler,
    renderer: ?*draw.vk.Renderer,
    cache: draw.Cache,
    state: std.AutoHashMapUnmanaged(u64, Memory) = .empty,
    events: std.ArrayList(Routed) = .empty,
    wheels: std.ArrayList(?u64) = .empty,
    focus_stack: std.ArrayList(FocusScope) = .empty,
    pointer: Point = .{ .x = -1, .y = -1 },
    hovered: ?u64 = null,
    pressed: ?u64 = null,
    /// A focused editor with an open completion menu accepts unmodified Tab.
    completion_editor: ?u64 = null,
    focus_visible: bool = false,
    trackpad: ?u64 = null,
    hover_since: f64 = 0,
    hover_changed: bool = false,
    scene: *draw.Scene = undefined,
    root: *Layer = undefined,
    layer: *Layer = undefined,
    viewport: Rect = .{},
    scale: f32 = 1,
    dt: f64 = 0,
    now: f64 = 0,
    workbench_time: f64 = 0,
    serial: u64 = 0,
    requested: bool = true,
    active: [2]bool = .{ false, false },
    foremost_trap: ?*Layer = null,
    has_modal: bool = false,
    caret_screen_rect: ?draw.Rect = null,
    preedit_underlines: usize = 0,
    scroll_edge_fade: bool = true,
    wallpaper_visible: bool = false,
    user_data: ?*anyopaque = null,
    clipboard: ?Clipboard = null,
    selection: selection_api.Controller = .{},
    /// Borrowed until finishFrame. Available to hosts without a clipboard adapter.
    copy_request: ?[]const u8 = null,
    window: ?*platform.Window = null,

    pub fn init(a: std.mem.Allocator, renderer: ?*draw.vk.Renderer) !*UiContext {
        const c = try a.create(UiContext);
        errdefer a.destroy(c);
        c.* = .{ .a = a, .arena = .init(a), .input_arena = .init(a), .text = try fonts.Engine.init(a), .icons = undefined, .layout = .init(a), .scheduler = .init(a), .palette = theme.palette(.spring_missive, true), .renderer = renderer, .cache = .{ .allocator = a } };
        c.icons = .init(&c.text);
        return c;
    }
    pub fn deinit(c: *UiContext) void {
        if (c.renderer) |r| {
            for ([2]u64{ c.text.mask.handle, c.text.color.handle }) |handle| if (handle != 0) r.resources.drop(handle) catch {};
        }
        c.selection.deinit(c.a);
        c.icons.deinit();
        c.text.deinit();
        c.cache.deinit();
        c.layout.deinit();
        c.scheduler.deinit();
        var memories = c.state.valueIterator();
        while (memories.next()) |m| if (m.effort) |s| c.a.destroy(s);
        c.state.deinit(c.a);
        c.wheels.deinit(c.a);
        c.focus_stack.deinit(c.a);
        c.input_arena.deinit();
        c.arena.deinit();
        c.a.destroy(c);
    }
    pub fn temp(c: *UiContext) std.mem.Allocator {
        return c.arena.allocator();
    }
    pub fn requestFrame(c: *UiContext) void {
        c.requested = true;
    }
    pub fn needsFrame(c: *const UiContext) bool {
        return c.requested or c.scheduler.frameRequested() or (c.active[0] and !c.scheduler.modal_occludes_workbench) or c.active[1];
    }
    pub fn animate(c: *UiContext) void {
        c.active[@backingInt(c.layer.motion_layer)] = true;
    }
    pub fn paused(c: *UiContext) bool {
        return c.scheduler.isPaused(c.layer.motion_layer);
    }
    pub fn memory(c: *UiContext, id: u64) !*Memory {
        const slot = try c.state.getOrPut(c.a, id);
        if (!slot.found_existing) slot.value_ptr.* = .{ .seen = c.serial };
        slot.value_ptr.seen = c.serial;
        return slot.value_ptr;
    }
    pub fn spring(c: *UiContext, id: u64, target: f64) !f32 {
        const m = try c.memory(id);
        if (m.spring == null) m.spring = .init(target);
        const s = &m.spring.?;
        s.setTarget(target);
        if (c.scheduler.reduce_motion) s.snap() else if (!c.paused()) _ = s.step(c.dt);
        if (s.active) c.animate();
        return @floatCast(s.value);
    }
    pub fn hitIdAt(c: *const UiContext, x: f32, y: f32) ?u64 {
        return if (c.layout.hitTest(x, y)) |h| h.id else null;
    }
    fn pointAt(c: *UiContext, p: Point) ?u64 {
        c.pointer = p;
        const hit = c.hitIdAt(p.x, p.y);
        if (hit != c.hovered) c.hover_changed = true;
        c.hovered = hit;
        return hit;
    }
    fn changeFocus(c: *UiContext, id: ?u64) !void {
        const old = c.layout.focused;
        if (id) |i| {
            _ = c.layout.setFocus(i);
        } else if (c.layout.focus_trap == null) c.layout.focused = null;
        if (old != c.layout.focused and old != null) try c.events.append(c.input_arena.allocator(), .{ .input = .cancel_ime, .target = old });
    }
    /// Text payloads are copied before returning to a native event callback.
    pub fn feed(c: *UiContext, event: Input) !void {
        return c.feedTimed(event, @as(u64, @intFromFloat(@max(0, c.now) * 1000)) + 1);
    }
    fn feedTimed(c: *UiContext, event: Input, ms: u64) !void {
        c.requestFrame();
        const a = c.input_arena.allocator();
        var e = Routed{ .input = event, .target = c.layout.focused };
        switch (event) {
            .context => |p| e.target = c.pointAt(p),
            .move => |p| {
                _ = c.pointAt(p);
                if (c.selection.state.pointerDrag(.{ p.x, p.y })) return;
                e.target = c.pressed orelse c.hovered;
                e.dragging = c.pressed != null;
            },
            .down => |p| {
                c.focus_visible = false;
                e.target = c.pointAt(p);
                if (c.selection.press(e.target, p, ms)) {
                    c.pressed = null;
                    try c.changeFocus(null);
                    return;
                }
                c.pressed = e.target;
                try c.changeFocus(e.target);
            },
            .up => |p| {
                const under = c.pointAt(p);
                if (c.selection.state.dragging) {
                    _ = c.selection.state.pointerDrag(.{ p.x, p.y });
                    c.selection.state.pointerUp();
                    return;
                }
                e.target = c.pressed;
                e.clicked = e.target != null and under == e.target;
                c.pressed = null;
            },
            .leave => {
                _ = c.pointAt(.{ .x = -1, .y = -1 });
            },
            .blur => {
                c.selection.state.pointerUp();
                if (c.pressed != null and c.pressed != e.target)
                    try c.events.append(a, .{ .input = .blur, .target = c.pressed });
                c.pressed = null;
                c.hovered = null;
                c.layout.focused = null;
            },
            .scroll => |v| {
                _ = c.pointAt(v.at);
                e.target = null;
                if (c.layout.hitTest(v.at.x, v.at.y)) |h| e.target = c.wheels.items[h.document_index];
                if (v.source == .trackpad) c.trackpad = e.target;
            },
            .end_trackpad => {
                e.target = c.trackpad;
                c.trackpad = null;
            },
            .key => |k| {
                c.focus_visible = true;
                if (k.code == .c and k.mods.ctrl and !k.mods.alt and !c.editorFocused()) {
                    if (try c.selectedText(a)) |bytes| {
                        if (c.clipboard) |cb| try cb.write(cb.context, bytes) else if (c.window) |win| try win.clipboardWrite(bytes) else c.copy_request = bytes;
                        return;
                    }
                }
                if (k.code == .tab and (c.completion_editor == null or c.completion_editor != c.layout.focused or k.mods.shift or k.mods.ctrl or k.mods.alt)) {
                    const old = c.layout.focused;
                    _ = c.layout.focusNext(k.mods.shift);
                    if (old != c.layout.focused) try c.events.append(a, .{ .input = .cancel_ime, .target = old });
                    e.target = c.layout.focused;
                }
            },
            .text => |s| e.input.text = try a.dupe(u8, s),
            .commit => |s| e.input.commit = try a.dupe(u8, s),
            .preedit => |p| e.input.preedit.bytes = try a.dupe(u8, p.bytes),
            .cancel_ime => {},
        }
        try c.events.append(a, e);
    }
    fn logical(c: *UiContext, p: platform.Point) Point {
        return .{ .x = draw.number(p.x) / c.scale, .y = draw.number(p.y) / c.scale };
    }
    pub fn platformEvent(c: *UiContext, event: platform.Event) !void {
        return switch (event) {
            .pointer_move => |p| c.feed(.{ .move = c.logical(p) }),
            .pointer_down => |p| if (p.button == .left) if (@import("builtin").os.tag == .windows)
                c.feedTimed(.{ .down = c.logical(p.at) }, @import("win32").GetTickCount64())
            else
                c.feed(.{ .down = c.logical(p.at) }),
            .pointer_up => |p| switch (p.button) {
                .left => c.feed(.{ .up = c.logical(p.at) }),
                .right => c.feed(.{ .context = c.logical(p.at) }),
                else => {},
            },
            .pointer_leave => c.feed(.leave),
            .focus_change => |focused| if (!focused) c.feed(.blur),
            .scroll => |s| c.feed(.{ .scroll = .{ .at = c.logical(s.at), .dy = -s.dy * 40 } }),
            .key_down => |k| c.feed(.{ .key = .{ .code = @fromBackingInt(@intCast(k.code)), .mods = .{ .ctrl = k.ctrl, .shift = k.shift, .alt = k.alt } } }),
            .ime_composition => |p| c.feed(.{ .preedit = .{ .bytes = p.text, .caret = p.caret } }),
            .ime_end => c.feed(.cancel_ime),
            .ime_commit => |s| c.feed(.{ .commit = s }),
            .text_input => |s| if (s.len != 1 or s[0] >= 32) c.feed(.{ .text = s }),
            else => {},
        };
    }
    pub fn beginFrame(c: *UiContext, width: u32, height: u32, scale: f32, now: f64) !void {
        if (!(scale > 0) or !std.math.isFinite(scale)) return error.InvalidScale;
        try c.selection.beginFrame(c.a);
        _ = c.arena.reset(.retain_capacity);
        c.dt = @max(0, now - c.now);
        c.now = now;
        if (c.hover_changed) c.hover_since = now;
        c.hover_changed = false;
        if (!c.scheduler.isPaused(.workbench)) c.workbench_time += c.dt;
        c.serial +%= 1;
        c.scale = scale;
        c.viewport = rect(0, 0, draw.number(width) / scale, draw.number(height) / scale);
        c.root = try c.temp().create(Layer);
        c.root.* = .{ .scene = draw.Scene.init(c.temp(), width, height, c.palette.canvas), .clip = c.viewport };
        c.layer = c.root;
        c.scene = &c.root.scene;
        c.requested = false;
        c.active = .{ false, false };
        c.completion_editor = null;
        c.has_modal = false;
        c.foremost_trap = null;
        c.caret_screen_rect = null;
        c.preedit_underlines = 0;
    }
    /// Overlays record immediately, so callbacks and labels may borrow caller
    /// stack storage. Their geometry and hits are composited at frame end.
    pub fn pushOverlay(c: *UiContext, trap: ?u64, modal: bool) !void {
        const l = try c.temp().create(Layer);
        l.* = .{ .scene = draw.Scene.init(c.temp(), c.scene.width, c.scene.height, c.palette.canvas), .parent = c.layer, .clip = c.viewport, .trap = trap, .modal = modal, .motion_layer = if (modal) .overlay else c.layer.motion_layer };
        try c.layer.children.append(c.temp(), l);
        c.layer = l;
        c.scene = &l.scene;
        if (modal) {
            c.has_modal = true;
            c.scheduler.modal_occludes_workbench = true;
        }
    }
    pub fn popOverlay(c: *UiContext) void {
        c.layer = c.layer.parent.?;
        c.scene = &c.layer.scene;
    }
    fn composite(c: *UiContext, l: *Layer, regions: *std.ArrayList(Region)) anyerror!void {
        const start = regions.items.len;
        if (l.modal) c.has_modal = true;
        if (l != c.root) try c.root.scene.appendScene(&l.scene);
        if (l.trap != null) c.foremost_trap = l;
        for (l.regions.items) |registered| {
            var h = registered.hit;
            h.document_index = regions.items.len;
            h.subtree_end = h.document_index + 1;
            try regions.append(c.temp(), .{ .hit = h, .wheel = registered.wheel });
        }
        for ([_]bool{ false, true }) |modal| for (l.children.items) |child| {
            if (!child.topmost and child.modal == modal) try c.composite(child, regions);
        };
        for (l.children.items) |child| if (child.topmost) try c.composite(child, regions);
        if (l.trap != null) {
            if (regions.items.len == start or regions.items[start].hit.id != l.trap) return error.MissingTrapRegion;
            regions.items[start].hit.subtree_end = regions.items.len;
        }
    }
    /// Save each opener independently when a menu is nested inside a dialog.
    fn restoreScopes(c: *UiContext, scopes: []const *Layer) void {
        var common: usize = 0;
        while (common < @min(c.focus_stack.items.len, scopes.len) and c.focus_stack.items[common].id == scopes[common].trap) common += 1;
        while (c.focus_stack.items.len > common) {
            const closed = c.focus_stack.pop().?;
            const parent = c.focus_stack.getLastOrNull();
            c.layout.setFocusTrap(if (parent) |s| s.id else null);
            if (closed.opener) |id| _ = c.layout.setFocus(id);
        }
        for (scopes[common..]) |l| {
            c.focus_stack.appendAssumeCapacity(.{ .id = l.trap.?, .opener = c.layout.focused });
            c.layout.setFocusTrap(l.trap);
        }
        if (c.foremost_trap) |l| if (l.initial_focus) |id| {
            _ = c.layout.setFocus(id);
        };
    }
    pub fn finishFrame(c: *UiContext, present: bool) !draw.Mode {
        return c.finishFrameWithEffect(present, null);
    }
    /// Apply a desktop transition after all overlay layers and text atlases are ready.
    pub fn finishFrameWithEffect(c: *UiContext, present: bool, effect: ?*const fn (*UiContext) anyerror!void) !draw.Mode {
        defer {
            _ = c.input_arena.reset(.retain_capacity);
            c.events = .empty;
            c.copy_request = null;
        }
        c.has_modal = false;
        var regions: std.ArrayList(Region) = .empty;
        try c.composite(c.root, &regions);
        var scopes: std.ArrayList(*Layer) = .empty;
        var ancestor = c.foremost_trap;
        while (ancestor) |l| : (ancestor = l.parent) {
            if (l.trap != null) try scopes.append(c.temp(), l);
        }
        std.mem.reverse(*Layer, scopes.items);
        try c.focus_stack.ensureTotalCapacity(c.a, scopes.items.len);
        try c.layout.regions.ensureTotalCapacity(c.a, regions.items.len);
        try c.wheels.ensureTotalCapacity(c.a, regions.items.len);
        const mode = if (c.renderer) |r| blk: {
            try c.text.prepare(r, c.scene);
            if (effect) |apply| try apply(c);
            break :blk try c.scene.render(r, &c.cache, present);
        } else draw.Mode.unchanged;
        c.layout.regions.clearRetainingCapacity();
        c.wheels.clearRetainingCapacity();
        for (regions.items) |v| {
            c.layout.regions.appendAssumeCapacity(v.hit);
            c.wheels.appendAssumeCapacity(v.wheel);
        }
        const old_focus = c.layout.focused;
        c.restoreScopes(scopes.items);
        if (c.layout.focused) |id| if (!c.layout.setFocus(id)) {
            c.layout.focused = null;
        };
        if (c.foremost_trap != null and c.layout.focused == null) _ = c.layout.focusNext(false);
        c.scheduler.modal_occludes_workbench = c.has_modal;
        const old_hover = c.hovered;
        _ = c.pointAt(c.pointer);
        if (old_hover != c.hovered or old_focus != c.layout.focused) c.requestFrame();
        var iter = c.state.iterator();
        while (iter.next()) |entry| if (entry.value_ptr.seen != c.serial) {
            if (entry.value_ptr.effort) |s| c.a.destroy(s);
            _ = c.state.remove(entry.key_ptr.*);
        };
        if (c.caret_screen_rect) |q| if (c.window) |w| w.setImeCaretRect(@intFromFloat(q[0]), @intFromFloat(q[1]), @intFromFloat(q[3]));
        return mode;
    }
    pub fn paintFrame(c: *UiContext, width: u32, height: u32, scale: f32, now: f64, view: View, present: bool) !draw.Mode {
        errdefer {
            _ = c.input_arena.reset(.retain_capacity);
            c.events = .empty;
            c.copy_request = null;
            if (c.renderer) |r| if (r.cb != null) r.abandon();
            c.requestFrame();
        }
        try c.beginFrame(width, height, scale, now);
        try view(c, c.viewport);
        return c.finishFrame(present);
    }
    pub fn registerSelectable(c: *UiContext, id: u64, bounds: Rect, bytes: []const u8, callbacks: selection_api.Callbacks) !void {
        try c.selection.register(c.a, c.temp(), id, bounds, bytes, callbacks);
        // Keep inline links and other interactive regions above the text.
        var at = c.layer.regions.items.len;
        for (c.layer.regions.items, 0..) |r, i| {
            if (r.hit.cursor != .default and !c.selection.indices.contains(r.hit.id) and !r.hit.rect.intersect(bounds).isEmpty()) {
                at = i;
                break;
            }
        }
        try c.layer.regions.insert(c.temp(), at, .{ .hit = .{ .id = id, .rect = bounds, .clip = c.layer.clip, .focusable = false, .cursor = .text }, .wheel = c.layer.wheel });
    }
    pub fn paintSelectionFor(c: *UiContext, id: u64, color: Color) !void {
        for (try c.selection.rects(c.temp(), id)) |q| try c.box(rect(q.x, q.y, q.w, q.h).intersect(c.layer.clip), 0, color);
    }
    pub fn hasReadOnlySelection(c: *const UiContext) bool {
        return c.selection.state.hasSelection();
    }
    pub fn selectedText(c: *const UiContext, a: std.mem.Allocator) !?[]u8 {
        return c.selection.selectedText(a);
    }
    fn editorFocused(c: *const UiContext) bool {
        const focused = c.layout.focused orelse return false;
        for (c.layout.regions.items) |r| if (r.id == focused) return r.focusable and r.cursor == .text;
        return false;
    }
    pub fn region(c: *UiContext, id: u64, r: Rect, focusable: bool, cursor: core.layout.CursorKind) !void {
        try c.layer.regions.append(c.temp(), .{ .hit = .{ .id = id, .rect = r, .clip = c.layer.clip, .focusable = focusable, .cursor = cursor }, .wheel = c.layer.wheel });
    }
    pub fn control(c: *UiContext, id: u64, r: Rect, enabled: bool) !Interaction {
        try c.region(id, r, enabled, if (enabled) .pointer else .forbidden);
        if (!enabled) return .{};
        var v = Interaction{ .hovered = c.hovered == id, .pressed = c.pressed == id, .focused = c.layout.focused == id };
        for (c.events.items) |e| if (e.target == id) {
            switch (e.input) {
                .key => |k| v.clicked = v.clicked or k.code == .enter or k.code == .space,
                .up => v.clicked = v.clicked or e.clicked,
                .down => v.down = true,
                else => {},
            }
        };
        return v;
    }
    /// Position the context menu for a native secondary click on this region.
    pub fn contextClick(c: *UiContext, id: u64) ?Point {
        for (c.events.items) |e| if (e.target == id and e.input == .context) return e.input.context;
        return null;
    }
    pub fn pixels(c: *const UiContext, r: Rect) draw.Rect {
        return .{ r.x * c.scale, r.y * c.scale, r.w * c.scale, r.h * c.scale };
    }
    pub fn box(c: *UiContext, r: Rect, radius: f32, ink: Color) !void {
        if (!r.isEmpty()) try c.scene.box(c.pixels(r), radius * c.scale, ink);
    }
    pub fn border(c: *UiContext, r: Rect, radius: f32, fill: Color, ink: Color, width: f32) !void {
        if (!r.isEmpty()) try c.scene.border(c.pixels(r), radius * c.scale, fill, ink, @splat(width * c.scale), false);
    }
    pub fn label(c: *UiContext, r: Rect, s: []const u8, px: f32, ink: Color, center: bool) !void {
        // Existing views use 16 DIP for section headings and 20+ for titles.
        const weight: FontWeight = if (px >= 20) .bold else if (px >= 16) .semibold else .regular;
        return c.labelWeight(r, s, px, weight, ink, center);
    }
    pub fn labelWeight(c: *UiContext, r: Rect, text: []const u8, px: f32, weight: FontWeight, color: Color, center: bool) !void {
        return c.labelStyled(r, text, .{ .px = px, .weight = weight, .color = color, .align_x = if (center) .center else .left });
    }
    pub fn labelStyled(c: *UiContext, r: Rect, text: []const u8, opts: LabelOptions) !void {
        if (text.len == 0 or r.isEmpty()) return;
        const q = c.pixels(r);
        const single_line = if (opts.ellipsis) text else text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
        var lines = try c.text.layoutLines(c.temp(), single_line, .{ .px = opts.px * c.scale, .weight = opts.weight, .mono = opts.mono }, q[2], .none, opts.ellipsis);
        defer lines.deinit();
        const slack = q[2] - lines.metrics.width;
        const offset: f32 = switch (opts.align_x) {
            .left => 0,
            .center => slack / 2,
            .right => slack,
        };
        if (slack < 0) try c.scene.pushClip(q, 0);
        defer if (slack < 0) c.scene.popClip() catch unreachable;
        try lines.emitGlyphs(c.scene, q[0] + offset, q[1] + (q[3] - lines.line_height) / 2, opts.color orelse c.palette.text);
    }
    pub fn icon(c: *UiContext, id: icons.IconId, r: Rect, ink: Color) !void {
        try c.icons.drawIcon(c.scene, null, id, r, ink, c.scale);
    }
    pub fn kephalMark(c: *UiContext, r: Rect) !void {
        try c.icons.drawKephalMark(c.scene, r, &c.palette, c.scale);
    }
    pub fn brandSlug(c: *UiContext, slug: []const u8, r: Rect, ink: ?Color) !void {
        try c.icons.drawBrandSlug(c.scene, slug, r, ink, &c.palette, c.scale);
    }
    pub fn runtimeBrand(c: *UiContext, runtime: []const u8, r: Rect, ink: ?Color) !void {
        try c.icons.drawRuntimeBrand(c.scene, runtime, r, ink, &c.palette, c.scale);
    }
    pub fn modelBrand(c: *UiContext, runtime: []const u8, model: []const u8, r: Rect, ink: ?Color) !void {
        try c.icons.drawModelBrand(c.scene, runtime, model, r, ink, &c.palette, c.scale);
    }
    pub fn agentTile(c: *UiContext, runtime: []const u8, r: Rect, glow: bool) !void {
        try c.icons.drawAgentTile(c.scene, runtime, r, &c.palette, glow, c.scale);
    }
    pub fn fileIcon(c: *UiContext, path: []const u8, r: Rect) !void {
        try c.icons.drawFileIconForPath(c.scene, path, r, c.palette.dark, c.scale);
    }
};
