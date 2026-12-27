//! Structured, human-readable inspection card for `kephal_computer` (CUA) tool calls.
//! Parses request parameters, daemon/driver result envelopes, window/app/UI lists,
//! permissions, post-action observations, and embedded base64 PNG screenshots into a
//! clean Atelier card — never dumping raw JSON or base64 strings.
const std = @import("std");
const b = @import("mod.zig");
const t = @import("tool_classify.zig");
const w = b.w;
const A = std.mem.Allocator;
const V = std.json.Value;
const Lang = b.app.i18n.Language;
const rect = b.rect;

pub const Tone = enum { neutral, ok, running, warn, fail };

pub const KeyVal = struct {
    label: []const u8,
    value: []const u8,
    mono: bool = false,
};

pub const WindowItem = struct {
    app: []const u8 = "",
    title: []const u8 = "",
    meta: []const u8 = "",
    focused: bool = false,
};

pub const AppItem = struct {
    name: []const u8 = "",
    detail: []const u8 = "",
    running: bool = false,
};

pub const ElementItem = struct {
    role: []const u8 = "",
    label: []const u8 = "",
    meta: []const u8 = "",
};

pub const Screenshot = struct {
    caption: []const u8 = "",
    mime: []const u8 = "image/png",
    base64: []const u8 = "",
    mem_key: []const u8 = "",
    width: u32 = 0,
    height: u32 = 0,
    approx_bytes: usize = 0,
};

pub const ParsedCua = struct {
    tool: []const u8 = "",
    title: []const u8 = "",
    icon: b.rich.icons.IconId = .monitor,
    tone: Tone = .neutral,
    status_label: []const u8 = "",
    error_title: []const u8 = "",
    error_message: []const u8 = "",
    error_hint: []const u8 = "",
    /// Parsed request parameters (`label: value`).
    params: []const KeyVal = &.{},
    /// Parsed result summary key-value rows (`label: value`).
    facts: []const KeyVal = &.{},
    /// Clean non-JSON prose notes (e.g. concise textual summaries from driver).
    notes: []const []const u8 = &.{},
    /// Window list items (from `list_windows` or desktop state).
    windows: []const WindowItem = &.{},
    windows_total: usize = 0,
    /// App list items (from `list_apps`).
    apps: []const AppItem = &.{},
    apps_total: usize = 0,
    /// Accessibility / interactive element items.
    elements: []const ElementItem = &.{},
    elements_total: usize = 0,
    /// Localized tool list (from `list_tools`).
    tools_listed: []const []const u8 = &.{},
    tools_total: usize = 0,
    /// Post-action observation key-value summary.
    observation_facts: []const KeyVal = &.{},
    /// Postcondition verification result, if any.
    postcondition_ok: ?bool = null,
    postcondition_text: []const u8 = "",
    /// Embedded base64 screenshots extracted from result and/or observation.
    screenshots: []const Screenshot = &.{},
    live: bool = false,
};

fn tr(lang: Lang, en: []const u8, zh: []const u8) []const u8 {
    return if (lang == .en) en else zh;
}

fn optBool(v: V, names: []const []const u8) ?bool {
    const val = t.field(v, names);
    return if (val == .bool) val.bool else null;
}

fn optInt(v: V, names: []const []const u8) ?i64 {
    const val = t.field(v, names);
    return switch (val) {
        .integer => val.integer,
        .float => @intFromFloat(@round(val.float)),
        .string => std.fmt.parseInt(i64, t.trim(val.string), 10) catch null,
        else => null,
    };
}

fn optFloat(v: V, names: []const []const u8) ?f64 {
    const val = t.field(v, names);
    return switch (val) {
        .float => val.float,
        .integer => @floatFromInt(val.integer),
        .string => std.fmt.parseFloat(f64, t.trim(val.string)) catch null,
        else => null,
    };
}

fn tryParseJson(a: A, raw: []const u8) ?V {
    const s = t.trim(raw);
    if (s.len < 2 or (s[0] != '{' and s[0] != '[')) return null;
    const doc = t.payload(a, s) catch return null;
    return if (doc.root == .null) null else doc.root;
}

fn boundedText(a: A, raw: []const u8, max_bytes: usize) ![]const u8 {
    const s = t.firstLine(raw);
    if (s.len <= max_bytes) return s;
    var end = max_bytes;
    while (end > 0 and s[end] & 0xc0 == 0x80) end -= 1;
    return std.fmt.allocPrint(a, "{s}…", .{s[0..end]});
}

fn cleanMimeFromDataUri(raw: []const u8) struct { mime: []const u8, b64: []const u8 } {
    const s = t.trim(raw);
    if (std.ascii.startsWithIgnoreCase(s, "data:")) {
        if (std.mem.indexOf(u8, s[0..@min(s.len, 64)], ";base64,")) |cut| {
            return .{ .mime = s[5..cut], .b64 = t.trim(s[cut + ";base64,".len ..]) };
        }
    }
    const mime = if (std.mem.startsWith(u8, s, "/9j/"))
        "image/jpeg"
    else if (std.mem.startsWith(u8, s, "UklGR"))
        "image/webp"
    else
        "image/png";
    return .{ .mime = mime, .b64 = s };
}

fn readPngDimsFromBase64(b64: []const u8) [2]u32 {
    if (b64.len < 36) return .{ 0, 0 };
    // First 24 bytes of PNG contain signature (8) + IHDR len/type (8) + width (4) + height (4).
    // 32 base64 chars decode cleanly to 24 bytes.
    var raw_prefix: [32]u8 = undefined;
    var n: usize = 0;
    for (b64) |ch| {
        if (ch == '\r' or ch == '\n' or ch == ' ' or ch == '\t') continue;
        raw_prefix[n] = ch;
        n += 1;
        if (n == 32) break;
    }
    if (n < 32) return .{ 0, 0 };
    var hdr: [24]u8 = undefined;
    std.base64.standard.Decoder.decode(&hdr, &raw_prefix) catch return .{ 0, 0 };
    const png_sig = [_]u8{ 0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a };
    if (!std.mem.eql(u8, hdr[0..8], &png_sig)) return .{ 0, 0 };
    if (!std.mem.eql(u8, hdr[12..16], "IHDR")) return .{ 0, 0 };
    const w_px = std.mem.readInt(u32, hdr[16..20], .big);
    const h_px = std.mem.readInt(u32, hdr[20..24], .big);
    if (w_px == 0 or h_px == 0 or w_px > 32768 or h_px > 32768) return .{ 0, 0 };
    return .{ w_px, h_px };
}

fn makeScreenshot(a: A, caption: []const u8, mime_in: []const u8, raw_data: []const u8) !?Screenshot {
    const cleaned = cleanMimeFromDataUri(raw_data);
    if (cleaned.b64.len < 32) return null;
    const mime = if (mime_in.len > 0) mime_in else cleaned.mime;
    // Hash length + leading/middle/trailing slices for O(1) stable cache key.
    var h = std.hash.Wyhash.init(0x43554150);
    h.update(std.mem.asBytes(&cleaned.b64.len));
    const head_len = @min(cleaned.b64.len, 128);
    h.update(cleaned.b64[0..head_len]);
    if (cleaned.b64.len > 256) {
        const mid = cleaned.b64.len / 2;
        h.update(cleaned.b64[mid .. mid + 64]);
        h.update(cleaned.b64[cleaned.b64.len - 128 ..]);
    }
    const ext = if (std.ascii.findIgnoreCase(mime, "jpeg") != null or std.ascii.findIgnoreCase(mime, "jpg") != null)
        "jpg"
    else if (std.ascii.findIgnoreCase(mime, "webp") != null)
        "webp"
    else
        "png";
    const key = try std.fmt.allocPrint(a, "mem://cua/{x:0>16}.{s}", .{ h.final(), ext });
    const dims = readPngDimsFromBase64(cleaned.b64);
    return .{
        .caption = caption,
        .mime = mime,
        .base64 = cleaned.b64,
        .mem_key = key,
        .width = dims[0],
        .height = dims[1],
        .approx_bytes = (cleaned.b64.len * 3) / 4,
    };
}

fn errorCodeTitle(lang: Lang, code: []const u8) []const u8 {
    if (code.len == 0) return tr(lang, "Action failed", "操作失败");
    if (t.nameIs(code, "DISABLED")) return tr(lang, "Computer automation disabled", "电脑自动化未启用");
    if (t.nameIs(code, "DRIVER_NOT_FOUND")) return tr(lang, "Desktop driver not installed", "未安装桌面自动化驱动");
    if (t.nameIs(code, "HOTKEY_BLOCKED")) return tr(lang, "Shortcut blocked for safety", "快捷键已被安全策略拦截");
    if (t.nameIs(code, "ACTION_OUTCOME_UNKNOWN")) return tr(lang, "Action outcome unconfirmed", "操作结果未确认");
    if (t.nameIs(code, "UNKNOWN_TOOL")) return tr(lang, "Unknown desktop tool", "未知的桌面操作工具");
    if (t.nameIs(code, "CONFLICTING_ARGS") or t.nameIs(code, "INVALID_ARGS")) return tr(lang, "Invalid action parameters", "操作参数有冲突或无效");
    if (t.nameIs(code, "PERMISSION_DENIED") or t.nameIs(code, "ACCESSIBILITY_DENIED")) return tr(lang, "Desktop permission required", "需要桌面访问权限");
    if (t.nameIs(code, "TIMEOUT") or t.nameIs(code, "TIMED_OUT")) return tr(lang, "Desktop action timed out", "桌面操作超时");
    if (t.nameIs(code, "WINDOW_NOT_FOUND")) return tr(lang, "Target window not found", "未找到目标窗口");
    if (t.nameIs(code, "ELEMENT_NOT_FOUND")) return tr(lang, "Target UI element not found", "未找到目标界面控件");
    if (t.nameIs(code, "FOCUS_FAILED") or t.nameIs(code, "FOREGROUND_DENIED")) return tr(lang, "Foreground authorization denied", "前台窗口切换未获批准");
    if (t.nameIs(code, "DRIVER_ERROR") or t.nameIs(code, "DRIVER_DISCONNECTED")) return tr(lang, "Desktop driver error", "桌面驱动异常");
    return tr(lang, "Desktop action failed", "桌面操作失败");
}

fn translateFieldName(lang: Lang, key: []const u8) ?[]const u8 {
    if (t.oneOf(key, &.{ "app_name", "app", "application" })) return tr(lang, "App", "应用");
    if (t.oneOf(key, &.{ "process_name", "process" })) return tr(lang, "Process", "进程");
    if (t.oneOf(key, &.{ "window_title", "title" })) return tr(lang, "Window", "窗口");
    if (t.oneOf(key, &.{ "window_id", "windowId" })) return tr(lang, "Window ID", "窗口编号");
    if (t.nameIs(key, "pid")) return "PID";
    if (t.oneOf(key, &.{ "element_name", "element", "label" })) return tr(lang, "Element", "控件");
    if (t.oneOf(key, &.{ "element_token", "token" })) return tr(lang, "Element token", "控件标识");
    if (t.nameIs(key, "role")) return tr(lang, "Role", "控件类型");
    if (t.oneOf(key, &.{ "focused", "is_focused", "active" })) return tr(lang, "Focused", "焦点状态");
    if (t.oneOf(key, &.{ "minimized", "is_minimized" })) return tr(lang, "Minimized", "最小化");
    if (t.oneOf(key, &.{ "visible", "is_visible" })) return tr(lang, "Visible", "可见状态");
    if (t.oneOf(key, &.{ "snapshot_id", "snapshotId" })) return tr(lang, "Snapshot", "快照");
    if (t.oneOf(key, &.{ "delivery_mode", "deliveryMode" })) return tr(lang, "Delivery", "投递方式");
    if (t.oneOf(key, &.{ "focus_restored", "focusRestored" })) return tr(lang, "Focus restored", "焦点恢复");
    if (t.oneOf(key, &.{ "delivered", "performed", "clicked", "typed", "scrolled" })) return tr(lang, "Execution", "执行结果");
    if (t.oneOf(key, &.{ "platform", "os" })) return tr(lang, "Platform", "平台");
    if (t.oneOf(key, &.{ "driver_version", "version" })) return tr(lang, "Version", "版本");
    if (t.oneOf(key, &.{ "recording_id", "session_id" })) return tr(lang, "Recording", "录制编号");
    if (t.oneOf(key, &.{ "step_count", "steps_count", "actions_count" })) return tr(lang, "Steps", "步骤数");
    if (t.oneOf(key, &.{ "duration_ms", "elapsed_ms" })) return tr(lang, "Duration", "耗时");
    if (t.oneOf(key, &.{ "scale", "dpi_scale", "scale_factor" })) return tr(lang, "Scale", "缩放倍率");
    if (t.oneOf(key, &.{"button"})) return tr(lang, "Mouse button", "鼠标按键");
    if (t.oneOf(key, &.{ "clicks", "count" })) return tr(lang, "Count", "次数");
    if (t.oneOf(key, &.{"direction"})) return tr(lang, "Direction", "方向");
    if (t.oneOf(key, &.{"query"})) return tr(lang, "Filter", "筛选");
    if (t.oneOf(key, &.{"workspace_root"})) return tr(lang, "Workspace", "工作区");
    if (t.oneOf(key, &.{ "bundle_id", "aumid" })) return tr(lang, "Identifier", "应用标识");
    if (t.oneOf(key, &.{ "executable", "path", "launch_path", "file_path" })) return tr(lang, "Path", "路径");
    if (t.oneOf(key, &.{ "status", "state" })) return tr(lang, "Status", "状态");
    return null;
}

fn localizedBool(lang: Lang, v: bool) []const u8 {
    return if (v) tr(lang, "Yes", "是") else tr(lang, "No", "否");
}

fn localizedDelivery(lang: Lang, raw: []const u8) []const u8 {
    if (t.nameIs(raw, "background") or t.nameIs(raw, "ax") or t.nameIs(raw, "accessibility")) return tr(lang, "Background (no focus steal)", "后台投递（不抢占焦点）");
    if (t.nameIs(raw, "foreground") or t.nameIs(raw, "hid") or t.nameIs(raw, "input")) return tr(lang, "Foreground input", "前台模拟输入");
    if (t.nameIs(raw, "auto")) return tr(lang, "Automatic", "自动选择");
    return raw;
}

fn localizedButton(lang: Lang, raw: []const u8) []const u8 {
    if (t.nameIs(raw, "left")) return tr(lang, "Left button", "左键");
    if (t.nameIs(raw, "right")) return tr(lang, "Right button", "右键");
    if (t.nameIs(raw, "middle")) return tr(lang, "Middle button", "中键");
    return raw;
}

fn localizedDirection(lang: Lang, raw: []const u8) []const u8 {
    if (t.nameIs(raw, "up")) return tr(lang, "Up", "向上");
    if (t.nameIs(raw, "down")) return tr(lang, "Down", "向下");
    if (t.nameIs(raw, "left")) return tr(lang, "Left", "向左");
    if (t.nameIs(raw, "right")) return tr(lang, "Right", "向右");
    if (t.nameIs(raw, "in")) return tr(lang, "Zoom in", "放大");
    if (t.nameIs(raw, "out")) return tr(lang, "Zoom out", "缩小");
    return raw;
}

fn localizedRole(lang: Lang, raw: []const u8) []const u8 {
    if (raw.len == 0) return "";
    if (t.oneOf(raw, &.{ "button", "AXButton", "ButtonControl" })) return tr(lang, "Button", "按钮");
    if (t.oneOf(raw, &.{ "text_field", "textfield", "AXTextField", "EditControl", "textbox", "input" })) return tr(lang, "Input", "输入框");
    if (t.oneOf(raw, &.{ "text_area", "textarea", "AXTextArea" })) return tr(lang, "Text area", "文本区");
    if (t.oneOf(raw, &.{ "static_text", "AXStaticText", "TextControl", "text" })) return tr(lang, "Text", "文本");
    if (t.oneOf(raw, &.{ "checkbox", "AXCheckBox", "CheckBoxControl" })) return tr(lang, "Checkbox", "复选框");
    if (t.oneOf(raw, &.{ "radio", "AXRadioButton", "RadioButtonControl" })) return tr(lang, "Radio", "单选框");
    if (t.oneOf(raw, &.{ "link", "AXLink", "HyperlinkControl" })) return tr(lang, "Link", "链接");
    if (t.oneOf(raw, &.{ "menu_item", "AXMenuItem", "MenuItemControl", "menuitem" })) return tr(lang, "Menu item", "菜单项");
    if (t.oneOf(raw, &.{ "tab", "AXTab", "TabItemControl" })) return tr(lang, "Tab", "标签页");
    if (t.oneOf(raw, &.{ "list_item", "listitem", "AXRow", "ListItemControl" })) return tr(lang, "List item", "列表项");
    if (t.oneOf(raw, &.{ "window", "AXWindow", "WindowControl" })) return tr(lang, "Window", "窗口");
    if (t.oneOf(raw, &.{ "combo_box", "combobox", "AXPopUpButton", "ComboBoxControl" })) return tr(lang, "Dropdown", "下拉框");
    if (t.oneOf(raw, &.{ "slider", "AXSlider", "SliderControl" })) return tr(lang, "Slider", "滑块");
    if (t.oneOf(raw, &.{ "image", "AXImage", "ImageControl" })) return tr(lang, "Image", "图片");
    if (t.oneOf(raw, &.{ "scroll_area", "AXScrollArea", "PaneControl" })) return tr(lang, "Scroll area", "滚动区");
    return raw;
}

fn formatFrame(a: A, obj: V) ![]const u8 {
    const f = blk: {
        const nested = t.field(obj, &.{ "frame", "bounds", "rect" });
        break :blk if (nested == .object) nested else obj;
    };
    const w_v = optInt(f, &.{ "width", "w" });
    const h_v = optInt(f, &.{ "height", "h" });
    const x_v = optInt(f, &.{"x"});
    const y_v = optInt(f, &.{"y"});
    if (w_v != null and h_v != null and w_v.? > 0 and h_v.? > 0) {
        if (x_v != null and y_v != null) {
            return std.fmt.allocPrint(a, "{d} × {d}  ({d}, {d})", .{ w_v.?, h_v.?, x_v.?, y_v.? });
        }
        return std.fmt.allocPrint(a, "{d} × {d}", .{ w_v.?, h_v.? });
    }
    return "";
}

fn monoTnumWidth(c: *b.C, text: []const u8, px: f32) !f32 {
    if (text.len == 0) return 0;
    const m = try c.text.measure(text, .{ .px = px * c.scale, .mono = true, .tnum = true }, 0);
    return @ceil(m.width / c.scale);
}

fn addFact(a: A, list: *std.ArrayList(KeyVal), label: []const u8, value: []const u8, mono: bool) !void {
    const clean = t.trim(value);
    if (label.len == 0 or clean.len == 0) return;
    if (t.isBase64ImageBlob(clean)) return;
    // Deduplicate identical label+value pairs.
    for (list.items) |it| {
        if (b.same(it.label, label) and b.same(it.value, clean)) return;
    }
    if (list.items.len >= 12) return;
    try list.append(a, .{ .label = label, .value = clean, .mono = mono });
}

fn parseRequestParams(a: A, lang: Lang, tool: []const u8, args: V, out: *std.ArrayList(KeyVal)) !void {
    if (args != .object) return;

    const app = t.string(args, &.{ "app_name", "app", "process_name" });
    const win_title = t.string(args, &.{ "window_title", "title" });
    const wid = optInt(args, &.{ "window_id", "windowId" });
    const pid = optInt(args, &.{"pid"});

    if (app.len > 0) try addFact(a, out, tr(lang, "App", "应用"), t.shortPath(app), false);
    if (win_title.len > 0) try addFact(a, out, tr(lang, "Window", "窗口"), try boundedText(a, win_title, 80), false);
    if (wid) |id| try addFact(a, out, tr(lang, "Window ID", "窗口编号"), try std.fmt.allocPrint(a, "#{d}", .{id}), true);
    if (pid) |p| try addFact(a, out, "PID", try std.fmt.allocPrint(a, "{d}", .{p}), true);

    const el_name = t.string(args, &.{ "element_name", "label", "selector" });
    const el_tok = t.string(args, &.{"element_token"});
    if (el_name.len > 0) try addFact(a, out, tr(lang, "Element", "目标控件"), try boundedText(a, el_name, 72), false);
    if (el_tok.len > 0) try addFact(a, out, tr(lang, "Element token", "控件标识"), el_tok, true);

    if (t.nameIs(tool, "drag")) {
        const fx = optInt(args, &.{ "from_x", "start_x", "x1", "x" });
        const fy = optInt(args, &.{ "from_y", "start_y", "y1", "y" });
        const tx = optInt(args, &.{ "to_x", "end_x", "x2" });
        const ty = optInt(args, &.{ "to_y", "end_y", "y2" });
        if (fx != null and fy != null and tx != null and ty != null) {
            try addFact(a, out, tr(lang, "Drag path", "拖拽轨迹"), try std.fmt.allocPrint(a, "({d}, {d}) → ({d}, {d})", .{ fx.?, fy.?, tx.?, ty.? }), true);
        }
    } else if (t.nameIs(tool, "set_window_frame")) {
        const frame = try formatFrame(a, args);
        if (frame.len > 0) try addFact(a, out, tr(lang, "Target frame", "目标区域"), frame, true);
    } else {
        const x = optInt(args, &.{"x"});
        const y = optInt(args, &.{"y"});
        if (x != null and y != null) {
            try addFact(a, out, tr(lang, "Position", "坐标"), try std.fmt.allocPrint(a, "({d}, {d})", .{ x.?, y.? }), true);
        }
    }

    if (t.nameIs(tool, "hotkey") or t.nameIs(tool, "press_key")) {
        var parts: std.ArrayList([]const u8) = .empty;
        const mods = t.field(args, &.{"modifiers"});
        if (mods == .array) for (mods.array.items) |m| if (m == .string and m.string.len > 0) try parts.append(a, m.string);
        const keys = t.field(args, &.{ "keys", "chord", "shortcut" });
        if (keys == .array) {
            for (keys.array.items) |k| if (k == .string and k.string.len > 0) try parts.append(a, k.string);
        } else if (keys == .string and keys.string.len > 0) {
            try parts.append(a, keys.string);
        }
        const single = t.string(args, &.{"key"});
        if (single.len > 0) try parts.append(a, single);
        if (parts.items.len > 0) {
            try addFact(a, out, tr(lang, "Keys", "按键"), try std.mem.join(a, " + ", parts.items), true);
        }
    }

    if (t.nameIs(tool, "invoke_menu")) {
        const mp = t.field(args, &.{ "menu_path", "path", "items" });
        if (mp == .array) {
            var parts: std.ArrayList([]const u8) = .empty;
            for (mp.array.items) |it| if (it == .string and it.string.len > 0) try parts.append(a, it.string);
            if (parts.items.len > 0) try addFact(a, out, tr(lang, "Menu path", "菜单路径"), try std.mem.join(a, " → ", parts.items), false);
        } else {
            const m = t.string(args, &.{ "menu_path", "menu_item", "item" });
            if (m.len > 0) try addFact(a, out, tr(lang, "Menu item", "菜单项"), m, false);
        }
    }

    const txt = t.string(args, &.{ "text", "value" });
    if (txt.len > 0) try addFact(a, out, tr(lang, "Text", "输入内容"), try std.fmt.allocPrint(a, "“{s}”", .{try boundedText(a, txt, 96)}), false);

    const btn = t.string(args, &.{"button"});
    if (btn.len > 0) try addFact(a, out, tr(lang, "Mouse button", "鼠标按键"), localizedButton(lang, btn), false);

    const dir = t.string(args, &.{"direction"});
    if (dir.len > 0) try addFact(a, out, tr(lang, "Direction", "方向"), localizedDirection(lang, dir), false);
    const dx = optInt(args, &.{ "dx", "delta_x" });
    const dy = optInt(args, &.{ "dy", "delta_y", "amount" });
    if (dx != null or dy != null) {
        const sx = dx orelse 0;
        const sy = dy orelse 0;
        if (sx != 0 or sy != 0) {
            const label = if (sy > 0 and sx == 0)
                try std.fmt.allocPrint(a, "{s} {d}", .{ tr(lang, "Down", "向下"), sy })
            else if (sy < 0 and sx == 0)
                try std.fmt.allocPrint(a, "{s} {d}", .{ tr(lang, "Up", "向上"), -sy })
            else if (sx > 0 and sy == 0)
                try std.fmt.allocPrint(a, "{s} {d}", .{ tr(lang, "Right", "向右"), sx })
            else if (sx < 0 and sy == 0)
                try std.fmt.allocPrint(a, "{s} {d}", .{ tr(lang, "Left", "向左"), -sx })
            else
                try std.fmt.allocPrint(a, "Δ({d}, {d})", .{ sx, sy });
            try addFact(a, out, tr(lang, "Scroll", "滚动幅度"), label, true);
        }
    }

    if (optFloat(args, &.{ "factor", "scale", "zoom" })) |sc| {
        if (sc > 0) try addFact(a, out, tr(lang, "Zoom", "缩放"), try std.fmt.allocPrint(a, "{d:.0}%", .{sc * 100}), true);
    }

    const q = t.string(args, &.{"query"});
    if (q.len > 0) try addFact(a, out, tr(lang, "Filter", "筛选关键词"), q, false);
    const ws = t.string(args, &.{"workspace_root"});
    if (ws.len > 0) try addFact(a, out, tr(lang, "Workspace", "工作区"), t.shortPath(ws), true);
    if (optBool(args, &.{"running_only"})) |ro| if (ro) {
        try addFact(a, out, tr(lang, "Scope", "范围"), tr(lang, "Running apps only", "仅运行中的应用"), false);
    };

    const dm = t.string(args, &.{"delivery_mode"});
    if (dm.len > 0) try addFact(a, out, tr(lang, "Delivery", "投递方式"), localizedDelivery(lang, dm), false);

    if (t.nameIs(tool, "list_tools")) {
        const names = t.field(args, &.{"names"});
        if (names == .array and names.array.items.len > 0) {
            var labels: std.ArrayList([]const u8) = .empty;
            for (names.array.items) |it| {
                if (it != .string) continue;
                if (t.computerToolMeta(it.string)) |m| {
                    try labels.append(a, tr(lang, m.verb_en, m.verb_zh));
                } else {
                    try labels.append(a, it.string);
                }
                if (labels.items.len >= 6) break;
            }
            if (labels.items.len > 0) {
                try addFact(a, out, tr(lang, "Requested", "查询项"), try std.mem.join(a, " · ", labels.items), false);
            }
        }
    }
}

const CollectCtx = struct {
    a: A,
    lang: Lang,
    facts: *std.ArrayList(KeyVal),
    notes: *std.ArrayList([]const u8),
    windows: *std.ArrayList(WindowItem),
    windows_total: *usize,
    apps: *std.ArrayList(AppItem),
    apps_total: *usize,
    elements: *std.ArrayList(ElementItem),
    elements_total: *usize,
    tools_listed: *std.ArrayList([]const u8),
    tools_total: *usize,
    screenshots: *std.ArrayList(Screenshot),
    screenshot_caption: []const u8,
};

fn parseWindowList(ctx: *CollectCtx, arr: []const V) !void {
    ctx.windows_total.* = @max(ctx.windows_total.*, arr.len);
    for (arr) |item| {
        if (ctx.windows.items.len >= 12) break;
        if (item != .object) continue;
        const app = t.shortPath(t.string(item, &.{ "app_name", "app", "process_name", "owner_name", "bundle_id" }));
        const title = t.string(item, &.{ "title", "window_title", "name" });
        const focused = optBool(item, &.{ "focused", "is_focused", "is_active", "active", "frontmost" }) orelse false;
        const frame = try formatFrame(ctx.a, item);
        const wid = optInt(item, &.{ "window_id", "windowId", "id" });
        const pid = optInt(item, &.{"pid"});
        var meta_parts: std.ArrayList([]const u8) = .empty;
        if (frame.len > 0) try meta_parts.append(ctx.a, frame);
        if (wid) |id| try meta_parts.append(ctx.a, try std.fmt.allocPrint(ctx.a, "#{d}", .{id}));
        if (pid) |p| if (meta_parts.items.len < 2) try meta_parts.append(ctx.a, try std.fmt.allocPrint(ctx.a, "PID {d}", .{p}));
        if (app.len == 0 and title.len == 0 and meta_parts.items.len == 0) continue;
        try ctx.windows.append(ctx.a, .{
            .app = app,
            .title = try boundedText(ctx.a, title, 84),
            .meta = try std.mem.join(ctx.a, " · ", meta_parts.items),
            .focused = focused,
        });
    }
}

fn parseAppList(ctx: *CollectCtx, arr: []const V) !void {
    ctx.apps_total.* = @max(ctx.apps_total.*, arr.len);
    for (arr) |item| {
        if (ctx.apps.items.len >= 12) break;
        if (item == .string and item.string.len > 0) {
            try ctx.apps.append(ctx.a, .{ .name = item.string });
            continue;
        }
        if (item != .object) continue;
        const name = b.fallback(t.string(item, &.{ "display_name", "name", "app_name" }), t.shortPath(t.string(item, &.{ "executable", "path", "bundle_id" })));
        if (name.len == 0) continue;
        const running = optBool(item, &.{ "running", "is_running" }) orelse ((optInt(item, &.{"pid"}) orelse 0) > 0);
        const pid = optInt(item, &.{"pid"});
        const bid = t.string(item, &.{ "bundle_id", "aumid" });
        const detail = if (pid) |p|
            try std.fmt.allocPrint(ctx.a, "PID {d}", .{p})
        else if (bid.len > 0)
            bid
        else
            t.shortPath(t.string(item, &.{ "executable", "launch_path", "path" }));
        try ctx.apps.append(ctx.a, .{
            .name = try boundedText(ctx.a, name, 64),
            .detail = try boundedText(ctx.a, detail, 48),
            .running = running,
        });
    }
}

fn parseElementsList(ctx: *CollectCtx, arr: []const V) !void {
    ctx.elements_total.* = @max(ctx.elements_total.*, arr.len);
    for (arr) |item| {
        if (ctx.elements.items.len >= 8) break;
        if (item != .object) continue;
        const role = localizedRole(ctx.lang, t.string(item, &.{ "role", "control_type", "type" }));
        const label = b.fallback(t.string(item, &.{ "name", "title", "label", "text", "value", "description" }), t.string(item, &.{ "placeholder", "identifier" }));
        const tok = t.string(item, &.{ "element_token", "token", "ref" });
        const idx = optInt(item, &.{ "element_index", "index" });
        if (label.len == 0 and role.len == 0) continue;
        const meta = if (tok.len > 0)
            tok
        else if (idx) |i|
            try std.fmt.allocPrint(ctx.a, "#{d}", .{i})
        else
            "";
        try ctx.elements.append(ctx.a, .{
            .role = role,
            .label = try boundedText(ctx.a, b.fallback(label, tr(langOrEn(ctx.lang), "(unnamed)", "（无名称）")), 72),
            .meta = meta,
        });
    }
}

fn langOrEn(lang: Lang) Lang {
    return lang;
}

fn parseToolsIndex(ctx: *CollectCtx, arr: []const V) !void {
    ctx.tools_total.* = @max(ctx.tools_total.*, arr.len);
    for (arr) |item| {
        const raw_name = if (item == .string) item.string else if (item == .object) t.string(item, &.{"name"}) else "";
        if (raw_name.len == 0) continue;
        const display = if (t.computerToolMeta(raw_name)) |m|
            tr(ctx.lang, m.verb_en, m.verb_zh)
        else
            raw_name;
        var dup = false;
        for (ctx.tools_listed.items) |ex| if (b.same(ex, display)) {
            dup = true;
            break;
        };
        if (!dup and ctx.tools_listed.items.len < 24) try ctx.tools_listed.append(ctx.a, display);
    }
}

fn parseStatusOrPermissions(ctx: *CollectCtx, obj: V) !bool {
    var matched = false;
    if (optBool(obj, &.{"enabled"})) |en| {
        matched = true;
        try addFact(ctx.a, ctx.facts, tr(ctx.lang, "Automation", "桌面自动化"), if (en) tr(ctx.lang, "Enabled", "已启用") else tr(ctx.lang, "Disabled", "未启用"), false);
    }
    if (optBool(obj, &.{ "driver_found", "driverFound", "installed", "ready" })) |ok| {
        matched = true;
        try addFact(ctx.a, ctx.facts, tr(ctx.lang, "Driver", "桌面驱动"), if (ok) tr(ctx.lang, "Ready", "已就绪") else tr(ctx.lang, "Not installed", "未安装"), false);
    }
    const perms = t.field(obj, &.{"permissions"});
    const perm_src = if (perms == .object) perms else obj;
    if (optBool(perm_src, &.{ "accessibility", "accessibility_granted", "ax_trusted" })) |ax| {
        matched = true;
        try addFact(ctx.a, ctx.facts, tr(ctx.lang, "Accessibility", "辅助功能权限"), if (ax) tr(ctx.lang, "Granted", "已授权") else tr(ctx.lang, "Not granted", "未授权"), false);
    }
    if (optBool(perm_src, &.{ "screen_recording", "screenRecording", "screen_capture" })) |sr| {
        matched = true;
        try addFact(ctx.a, ctx.facts, tr(ctx.lang, "Screen recording", "屏幕录制权限"), if (sr) tr(ctx.lang, "Granted", "已授权") else tr(ctx.lang, "Not granted", "未授权"), false);
    }
    const plat = t.string(obj, &.{ "platform", "os" });
    if (plat.len > 0) {
        matched = true;
        try addFact(ctx.a, ctx.facts, tr(ctx.lang, "Platform", "运行平台"), plat, false);
    }
    const dpath = t.string(obj, &.{ "driver_path", "driverPath", "binary" });
    if (dpath.len > 0) {
        matched = true;
        try addFact(ctx.a, ctx.facts, tr(ctx.lang, "Driver binary", "驱动文件"), t.shortPath(dpath), true);
    }
    return matched;
}

fn collectAxTreeNodes(ctx: *CollectCtx, node: V, depth: usize) A.Error!void {
    if (depth >= 6 or node != .object) return;
    const role_raw = t.string(node, &.{ "role", "control_type", "type" });
    const role = localizedRole(ctx.lang, role_raw);
    const label = b.fallback(t.string(node, &.{ "name", "title", "label", "text", "value", "description" }), "");
    const tok = t.string(node, &.{ "element_token", "token", "ref" });
    const has_meaning = label.len > 0 or tok.len > 0;
    if (role_raw.len > 0 or has_meaning) {
        ctx.elements_total.* += 1;
        if (has_meaning and ctx.elements.items.len < 8) {
            try ctx.elements.append(ctx.a, .{
                .role = role,
                .label = try boundedText(ctx.a, b.fallback(label, role), 72),
                .meta = tok,
            });
        }
    }
    const children = t.field(node, &.{ "children", "nodes", "items" });
    if (children == .array) {
        for (children.array.items) |child| try collectAxTreeNodes(ctx, child, depth + 1);
    }
}

fn unwrapMcpTextEnvelope(a: A, v: V) V {
    var cur = v;
    for (0..4) |_| {
        if (cur != .object) break;
        if (t.field(cur, &.{ "ok", "errorCode", "error_code", "windows", "apps", "window", "result", "data", "observation", "postcondition" }) != .null) break;
        const content = t.field(cur, &.{"content"});
        if (content != .array or content.array.items.len != 1) break;
        const only = content.array.items[0];
        if (only != .object or !t.nameIs(t.string(only, &.{"type"}), "text")) break;
        const inner = tryParseJson(a, t.string(only, &.{"text"})) orelse break;
        if (inner != .object) break;
        cur = inner;
    }
    return cur;
}

fn sniffJsonString(raw: []const u8, key: []const u8) []const u8 {
    var needle_buf: [64]u8 = undefined;
    const needle = std.fmt.bufPrint(&needle_buf, "\"{s}\"", .{key}) catch return "";
    const pos = std.mem.indexOf(u8, raw, needle) orelse return "";
    var rest = std.mem.trimStart(u8, raw[pos + needle.len ..], " \t\r\n");
    if (rest.len == 0 or rest[0] != ':') return "";
    rest = std.mem.trimStart(u8, rest[1..], " \t\r\n");
    if (rest.len < 2 or rest[0] != '"') return "";
    var i: usize = 1;
    var escaped = false;
    while (i < rest.len) : (i += 1) {
        if (escaped) {
            escaped = false;
        } else if (rest[i] == '\\') {
            escaped = true;
        } else if (rest[i] == '"') {
            return rest[1..i];
        }
    }
    return "";
}

fn sniffJsonBool(raw: []const u8, key: []const u8) ?bool {
    var needle_buf: [64]u8 = undefined;
    const needle = std.fmt.bufPrint(&needle_buf, "\"{s}\"", .{key}) catch return null;
    const pos = std.mem.indexOf(u8, raw, needle) orelse return null;
    var rest = std.mem.trimStart(u8, raw[pos + needle.len ..], " \t\r\n");
    if (rest.len == 0 or rest[0] != ':') return null;
    rest = std.mem.trimStart(u8, rest[1..], " \t\r\n");
    if (std.mem.startsWith(u8, rest, "true")) return true;
    if (std.mem.startsWith(u8, rest, "false")) return false;
    return null;
}

fn sniffTruncatedImageDims(raw: []const u8) ?[2]u32 {
    if (std.mem.indexOf(u8, raw, "iVBORw0KGgo")) |pos| {
        return readPngDimsFromBase64(raw[pos..]);
    }
    if (std.mem.indexOf(u8, raw, "\"/9j/") != null or std.mem.indexOf(u8, raw, "\"UklGR") != null or std.mem.indexOf(u8, raw, "data:image/") != null) {
        return .{ 0, 0 };
    }
    return null;
}

fn collectStructuredData(ctx: *CollectCtx, v: V, depth: usize) A.Error!void {
    if (depth >= 8) return;
    switch (v) {
        .string => {
            const s = t.trim(v.string);
            if (s.len == 0) return;
            if (t.isBase64ImageBlob(s)) {
                if (ctx.screenshots.items.len < 2) {
                    if (try makeScreenshot(ctx.a, ctx.screenshot_caption, "", s)) |shot| {
                        try ctx.screenshots.append(ctx.a, shot);
                    }
                }
                return;
            }
            if (tryParseJson(ctx.a, s)) |nested| {
                try collectStructuredData(ctx, nested, depth + 1);
                return;
            }
            // Never dump truncated JSON strings into prose notes.
            if (s[0] == '{' or s[0] == '[') return;
            // Skip redundant machine-generated driver prose like "3 matching windows. See structuredContent."
            if (std.ascii.findIgnoreCase(s, "See structuredContent") != null) return;
            if (ctx.notes.items.len < 4) {
                const clean = try t.redactBase64Images(ctx.a, s);
                try ctx.notes.append(ctx.a, try boundedText(ctx.a, clean, 220));
            }
        },
        .array => {
            if (v.array.items.len > 0 and v.array.items[0] == .object) {
                const first = v.array.items[0];
                if (t.field(first, &.{ "window_id", "windowId" }) != .null or
                    (t.string(first, &.{ "title", "window_title" }).len > 0 and t.string(first, &.{ "app_name", "app", "process_name" }).len > 0))
                {
                    try parseWindowList(ctx, v.array.items);
                    return;
                }
                if (t.field(first, &.{ "bundle_id", "aumid", "running", "is_running" }) != .null and t.string(first, &.{ "name", "display_name" }).len > 0) {
                    try parseAppList(ctx, v.array.items);
                    return;
                }
                if (t.field(first, &.{ "element_token", "control_type", "role" }) != .null and t.field(first, &.{"type"}) == .null) {
                    try parseElementsList(ctx, v.array.items);
                    return;
                }
            }
            for (v.array.items) |it| try collectStructuredData(ctx, it, depth + 1);
        },
        .object => {
            // 1. Check MCP image content item: {"type":"image","data":"iVBOR...","mimeType":"image/png"}
            const item_type = t.string(v, &.{"type"});
            const mime = t.string(v, &.{ "mimeType", "mime_type" });
            const img_data = t.string(v, &.{ "data", "image", "image_base64", "png_base64", "screenshot" });
            if ((t.nameIs(item_type, "image") or std.ascii.startsWithIgnoreCase(mime, "image/")) and img_data.len > 0) {
                if (ctx.screenshots.items.len < 2) {
                    if (try makeScreenshot(ctx.a, ctx.screenshot_caption, mime, img_data)) |shot| {
                        try ctx.screenshots.append(ctx.a, shot);
                    }
                }
                return;
            }
            // Standalone screenshot field inside an object alongside other fields.
            if (img_data.len > 0 and t.isBase64ImageBlob(img_data) and ctx.screenshots.items.len < 2) {
                if (try makeScreenshot(ctx.a, ctx.screenshot_caption, mime, img_data)) |shot| {
                    try ctx.screenshots.append(ctx.a, shot);
                }
            }

            // 2. Unwrap MCP CallToolResult (`structuredContent` + `content[]`).
            const sc = t.field(v, &.{"structuredContent"});
            const content = t.field(v, &.{"content"});
            if (sc != .null or content == .array) {
                if (sc != .null) try collectStructuredData(ctx, sc, depth + 1);
                if (content == .array) {
                    for (content.array.items) |part| try collectStructuredData(ctx, part, depth + 1);
                }
                return;
            }

            // 2b. Unwrap nested `result` / `data` envelopes (e.g. stringified inside MCP text).
            const nested_res = t.field(v, &.{"result"});
            const nested_data = t.field(v, &.{"data"});
            if (nested_res == .object or nested_res == .array or (nested_res == .string and tryParseJson(ctx.a, nested_res.string) != null)) {
                try collectStructuredData(ctx, nested_res, depth + 1);
            }
            if (nested_data == .object or nested_data == .array) {
                try collectStructuredData(ctx, nested_data, depth + 1);
            }

            // 3. Unwrap MCP text content item: {"type":"text","text":"..."}
            if (t.nameIs(item_type, "text")) {
                const txt = t.string(v, &.{"text"});
                if (txt.len > 0) try collectStructuredData(ctx, .{ .string = txt }, depth + 1);
                return;
            }

            // 4. Known structured CUA collections.
            if (t.field(v, &.{"windows"}) == .array) try parseWindowList(ctx, t.field(v, &.{"windows"}).array.items);
            if (t.field(v, &.{"apps"}) == .array) try parseAppList(ctx, t.field(v, &.{"apps"}).array.items);
            if (t.field(v, &.{ "elements", "controls", "nodes", "interactive_elements" }) == .array) {
                try parseElementsList(ctx, t.field(v, &.{ "elements", "controls", "nodes", "interactive_elements" }).array.items);
            }
            if (t.field(v, &.{"tools"}) == .array) try parseToolsIndex(ctx, t.field(v, &.{"tools"}).array.items);

            // 4b. Recursive accessibility tree object (`children` or `tree` object).
            const tree_obj = t.field(v, &.{ "tree", "ax_tree", "root" });
            if (tree_obj == .object and ctx.elements.items.len == 0) {
                try collectAxTreeNodes(ctx, tree_obj, 0);
            } else if (t.field(v, &.{"children"}) == .array and ctx.elements.items.len == 0) {
                try collectAxTreeNodes(ctx, v, 0);
            }

            // 5. Window / desktop metadata object.
            const win_obj = t.field(v, &.{ "window", "focused_window", "active_window", "target_window" });
            if (win_obj == .object) {
                const app = t.shortPath(t.string(win_obj, &.{ "app_name", "app", "process_name" }));
                const title = t.string(win_obj, &.{ "title", "window_title", "name" });
                const frame = try formatFrame(ctx.a, win_obj);
                if (app.len > 0) try addFact(ctx.a, ctx.facts, tr(ctx.lang, "App", "应用"), app, false);
                if (title.len > 0) try addFact(ctx.a, ctx.facts, tr(ctx.lang, "Window", "窗口"), try boundedText(ctx.a, title, 88), false);
                if (frame.len > 0) try addFact(ctx.a, ctx.facts, tr(ctx.lang, "Window frame", "窗口尺寸"), frame, true);
                if (optBool(win_obj, &.{ "focused", "is_focused", "active" })) |foc| {
                    try addFact(ctx.a, ctx.facts, tr(ctx.lang, "Focus", "焦点状态"), if (foc) tr(ctx.lang, "Focused", "前台焦点") else tr(ctx.lang, "Background", "后台"), false);
                }
                if (optInt(win_obj, &.{ "window_id", "windowId", "id" })) |id| {
                    try addFact(ctx.a, ctx.facts, tr(ctx.lang, "Window ID", "窗口编号"), try std.fmt.allocPrint(ctx.a, "#{d}", .{id}), true);
                }
                if (optInt(win_obj, &.{"pid"})) |p| {
                    try addFact(ctx.a, ctx.facts, "PID", try std.fmt.allocPrint(ctx.a, "{d}", .{p}), true);
                }
            }

            // 6. Status / permissions.
            _ = try parseStatusOrPermissions(ctx, v);

            // 7. Screen size / cursor position / frame directly on object.
            if (t.field(v, &.{ "frame", "bounds", "rect" }) == .object) {
                const frame = try formatFrame(ctx.a, v);
                if (frame.len > 0) try addFact(ctx.a, ctx.facts, tr(ctx.lang, "Window frame", "窗口尺寸"), frame, true);
            }
            const w_px = optInt(v, &.{ "width", "screen_width" });
            const h_px = optInt(v, &.{ "height", "screen_height" });
            if (w_px != null and h_px != null and w_px.? > 0 and h_px.? > 0) {
                try addFact(ctx.a, ctx.facts, tr(ctx.lang, "Dimensions", "尺寸"), try std.fmt.allocPrint(ctx.a, "{d} × {d}", .{ w_px.?, h_px.? }), true);
            }
            const cx = optInt(v, &.{"x"});
            const cy = optInt(v, &.{"y"});
            if (cx != null and cy != null and (w_px == null or h_px == null)) {
                try addFact(ctx.a, ctx.facts, tr(ctx.lang, "Position", "坐标"), try std.fmt.allocPrint(ctx.a, "({d}, {d})", .{ cx.?, cy.? }), true);
            }
            if (t.field(v, &.{"cursor"}) == .object) {
                const cur = t.field(v, &.{"cursor"});
                const cur_x = optInt(cur, &.{"x"});
                const cur_y = optInt(cur, &.{"y"});
                if (cur_x != null and cur_y != null) {
                    try addFact(ctx.a, ctx.facts, tr(ctx.lang, "Cursor", "鼠标位置"), try std.fmt.allocPrint(ctx.a, "({d}, {d})", .{ cur_x.?, cur_y.? }), true);
                }
            }
            if (t.field(v, &.{"displays"}) == .array) {
                const disps = t.field(v, &.{"displays"}).array.items;
                if (disps.len > 0) {
                    try addFact(ctx.a, ctx.facts, tr(ctx.lang, "Displays", "显示器"), try std.fmt.allocPrint(ctx.a, "{d}", .{disps.len}), true);
                }
            }

            // 8. Verification status (`verified`, `matched`, `passed`).
            if (optBool(v, &.{ "verified", "passed", "matched" })) |ok| {
                try addFact(ctx.a, ctx.facts, tr(ctx.lang, "Verification", "状态验证"), if (ok) tr(ctx.lang, "Passed", "验证通过") else tr(ctx.lang, "Did not match", "未满足预期"), false);
            }

            // 9. Extract remaining clean scalar fields with translated labels.
            var it = v.object.iterator();
            while (it.next()) |entry| {
                const k = entry.key_ptr.*;
                const val = entry.value_ptr.*;
                // Skip keys already handled or noisy internal/raw fields.
                if (t.oneOf(k, &.{
                    "ok",                   "tool",          "result",        "data",          "content",          "structuredContent",
                    "isError",              "errorCode",     "hint",          "observation",   "postcondition",    "windows",
                    "apps",                 "elements",      "controls",      "nodes",         "tools",            "window",
                    "focused_window",       "active_window", "target_window", "permissions",   "enabled",          "driver_found",
                    "driverFound",          "installed",     "ready",         "accessibility", "screen_recording", "platform",
                    "driver_path",          "driverPath",    "width",         "height",        "x",                "y",
                    "cursor",               "displays",      "verified",      "passed",        "matched",          "workflow",
                    "image",                "screenshot",    "image_base64",  "png_base64",    "tree",             "ax_tree",
                    "interactive_elements", "raw",
                })) continue;
                const label = translateFieldName(ctx.lang, k) orelse continue;
                switch (val) {
                    .string => {
                        const s = t.trim(val.string);
                        if (s.len == 0 or t.isBase64ImageBlob(s)) continue;
                        const rendered = if (t.oneOf(k, &.{ "delivery_mode", "deliveryMode" }))
                            localizedDelivery(ctx.lang, s)
                        else if (t.oneOf(k, &.{ "executable", "path", "launch_path", "file_path", "app_name", "process_name" }))
                            t.shortPath(s)
                        else
                            try boundedText(ctx.a, s, 96);
                        try addFact(ctx.a, ctx.facts, label, rendered, t.oneOf(k, &.{ "snapshot_id", "window_id", "bundle_id", "recording_id", "path", "file_path" }));
                    },
                    .bool => try addFact(ctx.a, ctx.facts, label, localizedBool(ctx.lang, val.bool), false),
                    .integer => {
                        const formatted = if (t.oneOf(k, &.{ "duration_ms", "elapsed_ms" }))
                            try std.fmt.allocPrint(ctx.a, "{d} ms", .{val.integer})
                        else if (t.oneOf(k, &.{ "window_id", "windowId" }))
                            try std.fmt.allocPrint(ctx.a, "#{d}", .{val.integer})
                        else
                            try std.fmt.allocPrint(ctx.a, "{d}", .{val.integer});
                        try addFact(ctx.a, ctx.facts, label, formatted, true);
                    },
                    .float => try addFact(ctx.a, ctx.facts, label, try std.fmt.allocPrint(ctx.a, "{d:.2}", .{val.float}), true),
                    else => {},
                }
            }

            // 10. Concise summary/message text if present (only when not a JSON blob).
            const summary_txt = t.string(v, &.{ "summary", "message", "detail", "reason" });
            if (summary_txt.len > 0 and !t.isBase64ImageBlob(summary_txt) and tryParseJson(ctx.a, summary_txt) == null) {
                if (ctx.notes.items.len < 4 and std.ascii.findIgnoreCase(summary_txt, "See structuredContent") == null) {
                    try ctx.notes.append(ctx.a, try boundedText(ctx.a, summary_txt, 220));
                }
            }

            // 11. Nested tree text (e.g. `tree` / `ax_tree` string outline) — count lines without dumping raw JSON.
            const tree_v = t.field(v, &.{ "tree", "ax_tree" });
            if (tree_v == .string and tree_v.string.len > 0 and ctx.elements.items.len == 0) {
                var line_it = std.mem.splitScalar(u8, t.trim(tree_v.string), '\n');
                var total_lines: usize = 0;
                while (line_it.next()) |raw_line| {
                    const line = t.trim(raw_line);
                    if (line.len == 0) continue;
                    total_lines += 1;
                    if (ctx.elements.items.len < 8) {
                        try ctx.elements.append(ctx.a, .{
                            .label = try boundedText(ctx.a, line, 92),
                        });
                    }
                }
                ctx.elements_total.* = @max(ctx.elements_total.*, total_lines);
            }
        },
        else => {},
    }
}

pub fn parse(a: A, e: b.p.Entry, lang: Lang, live: bool) !ParsedCua {
    const resolved = try t.resolveToolInvocation(a, e);
    var tool = resolved.tool;
    const args = resolved.doc.args;

    // Locate response JSON (prefer OutputTail -> OutputHead -> trailing JSON after call args -> inline root result).
    const raw_resp = b.fallback(e.OutputTail, b.fallback(e.OutputHead, resolved.doc.trailing));
    var resp_val: V = .null;
    if (raw_resp.len > 0) {
        if (tryParseJson(a, raw_resp)) |parsed| resp_val = parsed;
    }
    if (resp_val == .null and resolved.doc.root == .object) {
        if (t.field(resolved.doc.root, &.{ "ok", "result", "errorCode", "structuredContent", "content", "observation" }) != .null) {
            resp_val = resolved.doc.root;
        }
    }
    resp_val = unwrapMcpTextEnvelope(a, resp_val);

    // Refine tool name from response envelope (or truncated prefix) if wrapper didn't carry it.
    if (resp_val == .object) {
        const resp_tool = t.string(resp_val, &.{"tool"});
        if (resp_tool.len > 0 and (tool.len == 0 or b.p.agent_events.isWrapper(tool) or t.computerToolMeta(tool) == null)) {
            tool = b.p.agent_events.leaf(resp_tool);
        }
    } else if (raw_resp.len > 0 and (raw_resp[0] == '{' or raw_resp[0] == '[')) {
        const sniffed_tool = sniffJsonString(raw_resp, "tool");
        if (sniffed_tool.len > 0 and (tool.len == 0 or b.p.agent_events.isWrapper(tool) or t.computerToolMeta(tool) == null)) {
            tool = b.p.agent_events.leaf(sniffed_tool);
        }
    }

    const meta = t.computerToolMeta(tool) orelse t.NamedTool{
        .icon = .monitor,
        .verb_en = "Desktop action",
        .verb_zh = "桌面操作",
    };

    var params: std.ArrayList(KeyVal) = .empty;
    var facts: std.ArrayList(KeyVal) = .empty;
    var obs_facts: std.ArrayList(KeyVal) = .empty;
    var notes: std.ArrayList([]const u8) = .empty;
    var windows: std.ArrayList(WindowItem) = .empty;
    var apps: std.ArrayList(AppItem) = .empty;
    var elements: std.ArrayList(ElementItem) = .empty;
    var tools_listed: std.ArrayList([]const u8) = .empty;
    var screenshots: std.ArrayList(Screenshot) = .empty;
    var windows_total: usize = 0;
    var apps_total: usize = 0;
    var elements_total: usize = 0;
    var tools_total: usize = 0;

    try parseRequestParams(a, lang, tool, args, &params);

    var ok_flag: ?bool = null;
    var err_code: []const u8 = "";
    var err_msg: []const u8 = "";
    var err_hint: []const u8 = "";
    var post_ok: ?bool = null;
    var post_text: []const u8 = "";

    const primary_shot_caption = if (t.nameIs(tool, "get_window_state"))
        tr(lang, "Window screenshot", "窗口截图")
    else if (t.nameIs(tool, "get_desktop_state"))
        tr(lang, "Desktop screenshot", "桌面截图")
    else
        tr(lang, "Screenshot", "屏幕截图");

    if (resp_val == .object) {
        if (optBool(resp_val, &.{"ok"})) |ok| ok_flag = ok;
        if (optBool(resp_val, &.{ "isError", "is_error" })) |is_err| if (is_err) {
            ok_flag = false;
        };
        err_code = t.string(resp_val, &.{ "errorCode", "error_code", "code" });
        err_hint = t.string(resp_val, &.{"hint"});

        if (ok_flag == false) {
            err_msg = b.fallback(t.string(resp_val, &.{ "message", "error", "detail" }), "");
            const res_inner = t.field(resp_val, &.{"result"});
            if (err_msg.len == 0 and res_inner != .null) {
                var tmp_notes: std.ArrayList([]const u8) = .empty;
                var err_ctx = CollectCtx{
                    .a = a,
                    .lang = lang,
                    .facts = &facts,
                    .notes = &tmp_notes,
                    .windows = &windows,
                    .windows_total = &windows_total,
                    .apps = &apps,
                    .apps_total = &apps_total,
                    .elements = &elements,
                    .elements_total = &elements_total,
                    .tools_listed = &tools_listed,
                    .tools_total = &tools_total,
                    .screenshots = &screenshots,
                    .screenshot_caption = primary_shot_caption,
                };
                try collectStructuredData(&err_ctx, res_inner, 0);
                if (tmp_notes.items.len > 0) err_msg = tmp_notes.items[0];
            }
        } else {
            // Unwrap daemon envelope `result` / `data` or parse object directly.
            const inner_data = fallbackVal(t.field(resp_val, &.{"result"}), t.field(resp_val, &.{"data"}));
            const target_val = if (inner_data != .null) inner_data else resp_val;
            if (target_val == .object and (optBool(target_val, &.{ "isError", "is_error" }) orelse false)) {
                ok_flag = false;
            }
            var main_ctx = CollectCtx{
                .a = a,
                .lang = lang,
                .facts = &facts,
                .notes = &notes,
                .windows = &windows,
                .windows_total = &windows_total,
                .apps = &apps,
                .apps_total = &apps_total,
                .elements = &elements,
                .elements_total = &elements_total,
                .tools_listed = &tools_listed,
                .tools_total = &tools_total,
                .screenshots = &screenshots,
                .screenshot_caption = primary_shot_caption,
            };
            try collectStructuredData(&main_ctx, target_val, 0);

            if (ok_flag == false and err_msg.len == 0 and notes.items.len > 0) {
                err_msg = notes.orderedRemove(0);
            }

            // Optional post-action `observation`.
            const obs = t.field(resp_val, &.{"observation"});
            if (obs != .null) {
                var obs_notes: std.ArrayList([]const u8) = .empty;
                var obs_ctx = CollectCtx{
                    .a = a,
                    .lang = lang,
                    .facts = &obs_facts,
                    .notes = &obs_notes,
                    .windows = &windows,
                    .windows_total = &windows_total,
                    .apps = &apps,
                    .apps_total = &apps_total,
                    .elements = &elements,
                    .elements_total = &elements_total,
                    .tools_listed = &tools_listed,
                    .tools_total = &tools_total,
                    .screenshots = &screenshots,
                    .screenshot_caption = tr(lang, "After action", "操作后画面"),
                };
                try collectStructuredData(&obs_ctx, obs, 0);
                for (obs_notes.items) |n| if (notes.items.len < 4) try notes.append(a, n);
            }

            // Optional `postcondition` verification summary.
            const pc = t.field(resp_val, &.{"postcondition"});
            if (pc == .object) {
                post_ok = optBool(pc, &.{ "passed", "ok", "verified", "matched", "satisfied" });
                post_text = try boundedText(a, b.fallback(t.string(pc, &.{ "summary", "message", "reason", "detail" }), ""), 140);
            }
        }
    } else if (raw_resp.len > 0) {
        const trimmed_resp = t.trim(raw_resp);
        if (trimmed_resp.len > 0 and (trimmed_resp[0] == '{' or trimmed_resp[0] == '[')) {
            // Truncated JSON (e.g. 8 KiB history preview cut off mid-base64 PNG):
            // sniff clean metadata and screenshot header dimensions, NEVER display raw JSON!
            if (sniffJsonBool(trimmed_resp, "ok")) |ok_v| ok_flag = ok_v;
            const ec = sniffJsonString(trimmed_resp, "errorCode");
            if (ec.len > 0) err_code = ec;
            if (ok_flag == false) {
                err_msg = sniffJsonString(trimmed_resp, "message");
                err_hint = sniffJsonString(trimmed_resp, "hint");
            }
            const app_s = sniffJsonString(trimmed_resp, "app_name");
            if (app_s.len > 0) try addFact(a, &facts, tr(lang, "App", "应用"), t.shortPath(app_s), false);
            const title_s = sniffJsonString(trimmed_resp, "title");
            if (title_s.len > 0) try addFact(a, &facts, tr(lang, "Window", "窗口"), try boundedText(a, title_s, 88), false);
            if (sniffTruncatedImageDims(trimmed_resp)) |dims| {
                const cap = try std.fmt.allocPrint(a, "{s} ({s})", .{ primary_shot_caption, tr(lang, "truncated in history", "历史快照已截断") });
                try screenshots.append(a, .{
                    .caption = cap,
                    .width = dims[0],
                    .height = dims[1],
                    .approx_bytes = 0,
                });
            }
        } else {
            // Non-JSON plain text response (never base64).
            const cleaned = try t.redactBase64Images(a, trimmed_resp);
            if (cleaned.len > 0) try notes.append(a, try boundedText(a, cleaned, 220));
        }
    }

    // Remove result facts already shown verbatim in request params (e.g. Window ID #123).
    var fi: usize = 0;
    while (fi < facts.items.len) {
        var dup = false;
        for (params.items) |pv| {
            if (b.same(pv.label, facts.items[fi].label) and b.same(pv.value, facts.items[fi].value)) {
                dup = true;
                break;
            }
        }
        if (dup) _ = facts.orderedRemove(fi) else fi += 1;
    }

    const failed = ok_flag == false or (e.ExitCode != null and e.ExitCode.? != 0) or t.oneOf(e.Status, &.{ "failed", "error" });
    const tone: Tone = if (failed)
        .fail
    else if (live)
        .running
    else if (post_ok == false)
        .warn
    else if (ok_flag == true or raw_resp.len > 0)
        .ok
    else
        .neutral;

    const status_label = switch (tone) {
        .fail => tr(lang, "Failed", "失败"),
        .running => tr(lang, "Running…", "执行中…"),
        .warn => tr(lang, "Unverified", "未通过验证"),
        .ok => tr(lang, "Done", "已完成"),
        .neutral => if (e.EndedAt.len > 0) tr(lang, "Done", "已完成") else tr(lang, "Prepared", "已发起"),
    };

    return .{
        .tool = tool,
        .title = tr(lang, meta.verb_en, meta.verb_zh),
        .icon = meta.icon,
        .tone = tone,
        .status_label = status_label,
        .error_title = if (failed) errorCodeTitle(lang, err_code) else "",
        .error_message = try boundedText(a, err_msg, 220),
        .error_hint = try boundedText(a, err_hint, 200),
        .params = params.items,
        .facts = facts.items,
        .notes = notes.items,
        .windows = windows.items,
        .windows_total = windows_total,
        .apps = apps.items,
        .apps_total = apps_total,
        .elements = elements.items,
        .elements_total = elements_total,
        .tools_listed = tools_listed.items,
        .tools_total = tools_total,
        .observation_facts = obs_facts.items,
        .postcondition_ok = post_ok,
        .postcondition_text = post_text,
        .screenshots = screenshots.items,
        .live = live,
    };
}

fn fallbackVal(primary: V, secondary: V) V {
    return if (primary != .null) primary else secondary;
}

fn formatByteSize(a: A, bytes: usize) ![]const u8 {
    if (bytes >= 1 << 20) return std.fmt.allocPrint(a, "{d:.1} MB", .{@as(f64, @floatFromInt(bytes)) / (1 << 20)});
    if (bytes >= 1 << 10) return std.fmt.allocPrint(a, "{d} KB", .{bytes / 1024});
    if (bytes > 0) return std.fmt.allocPrint(a, "{d} B", .{bytes});
    return "";
}

fn decodeBase64Alloc(a: A, b64: []const u8) ![]u8 {
    // Bound max decoded screenshot buffer cleanly to 16 MiB.
    if (b64.len == 0 or b64.len > 22 * 1024 * 1024) return error.InvalidBase64;
    // Strip any whitespace if present.
    var clean: []const u8 = b64;
    var stripped_buf: ?[]u8 = null;
    defer if (stripped_buf) |buf| a.free(buf);
    if (std.mem.indexOfAny(u8, b64, " \t\r\n") != null) {
        const tmp = try a.alloc(u8, b64.len);
        var n: usize = 0;
        for (b64) |ch| {
            if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n') continue;
            tmp[n] = ch;
            n += 1;
        }
        stripped_buf = tmp;
        clean = tmp[0..n];
    }
    const decoded_len = try std.base64.standard.Decoder.calcSizeForSlice(clean);
    const out = try a.alloc(u8, decoded_len);
    errdefer a.free(out);
    try std.base64.standard.Decoder.decode(out, clean);
    return out;
}

fn resolveScreenshotTexture(f: *b.Frame, shot: Screenshot) !?b.image_lightbox.Texture {
    if (shot.mem_key.len == 0 or shot.base64.len == 0) return null;
    const cache = if (f.s.images) |*ic| ic else return null;
    if (cache.getMemoryImage(f.c, shot.mem_key)) |tex| return tex;
    const raw_bytes = decodeBase64Alloc(f.s.allocator, shot.base64) catch return null;
    defer f.s.allocator.free(raw_bytes);
    return cache.putMemoryImageBytes(f.c, shot.mem_key, raw_bytes) catch null;
}

fn cardBg(p: b.ui.theme.Palette) w.Color {
    if (!p.dark and p.preset == .spring_missive) {
        return b.ui.theme.withAlpha(b.ui.theme.mix(p.surface, p.bg2, 0.35), 0.86);
    }
    return p.code_bg;
}

fn toneColor(p: b.ui.theme.Palette, tone: Tone) w.Color {
    return switch (tone) {
        .ok => p.success,
        .running => p.run_accent,
        .warn => p.warning,
        .fail => p.fail_accent,
        .neutral => p.text_muted,
    };
}

fn paintSectionLabel(c: *b.C, x: f32, y: f32, width: f32, label: []const u8) !f32 {
    try c.labelWeight(rect(x, y, width, 16), label, 10.5, b.weight(600), c.palette.text_subtle, false);
    return 19;
}

fn paintKeyValueGrid(c: *b.C, x: f32, y: f32, width: f32, items: []const KeyVal) !f32 {
    if (items.len == 0) return 0;
    const pal = c.palette;
    const label_w: f32 = @min(108, @max(72, width * 0.24));
    const val_x = x + label_w + 8;
    const val_w = @max(40, width - label_w - 8);
    var cur_y = y;
    for (items) |kv| {
        const val_spec = b.ui.text.FontSpec{
            .px = 12 * c.scale,
            .mono = kv.mono,
            .tnum = true,
        };
        var layout_ref = try c.text.layoutLinesReadOnly(c.temp(), kv.value, val_spec, val_w * c.scale, .word, false);
        defer layout_ref.deinit();
        const layout = layout_ref.get();
        const row_h = @max(@as(f32, 20), layout.metrics.height / c.scale + 4);
        try c.labelWeight(rect(x, cur_y, label_w, 20), kv.label, 11.5, .medium, pal.text_subtle, false);
        try layout.emitGlyphs(c.scene, val_x * c.scale, (cur_y + 2) * c.scale, pal.text);
        cur_y += row_h + 2;
    }
    return cur_y - y;
}

fn paintScreenshotBlock(f: *b.Frame, key: u64, x: f32, y: f32, width: f32, shot: Screenshot, idx: usize) !f32 {
    const c = f.c;
    const a = c.temp();
    const pal = c.palette;
    const img_key = w.childId(b.keyId(key, "cua.shot"), idx);
    const tex = try resolveScreenshotTexture(f, shot);

    if (tex) |tx| {
        const ow = @max(@as(f32, 1), b.num(tx.original_width));
        const oh = @max(@as(f32, 1), b.num(tx.original_height));
        const max_w = @min(width, 440);
        const max_h: f32 = 260;
        const scale = @min(@as(f32, 1), @min(max_w / ow, max_h / oh));
        const img_w = @max(@as(f32, 48), ow * scale);
        const img_h = @max(@as(f32, 32), oh * scale);
        const radius: f32 = 8;
        const img_box = rect(x, y, img_w, img_h);

        const lb = &f.s.lightbox;
        if (lb.open and lb.origin_key == img_key) {
            lb.origin_rect = img_box;
        } else if (lb.closing_active and lb.closing_origin_key == img_key and lb.closing_origin_rect != null) {
            lb.closing_origin_rect = img_box;
        }

        const hit = try c.control(img_key, img_box, true);
        if (hit.clicked) {
            lb.openImageFrom(shot.mem_key, b.fallback(shot.caption, f.s.tr("Screenshot", "屏幕截图")), img_box, radius, img_key, tx.size_bytes);
            lb.setOpenInput(c.focus_visible);
            c.requestFrame();
        }

        if (!lb.isOriginHidden(img_key, c.scheduler.reduce_motion)) {
            const press = try c.tween(b.keyId(img_key, "press"), if (hit.pressed and !c.scheduler.reduce_motion) 1 else 0, 0.14, .easeOut);
            const box = img_box.inset(.symmetric(img_box.w * 0.015 * press, img_box.h * 0.015 * press));
            try c.box(box, radius, pal.surface_raised);
            try c.scene.image(c.pixels(box), radius * c.scale, tx.handle, .{ 0, 0, 1, 1 }, tx.handle);
            const rim = if (hit.hovered or (hit.focused and c.focus_visible)) pal.accent else pal.border_subtle;
            try c.border(box, radius, @splat(0), rim, 1);
            if (hit.hovered and box.w >= 40 and box.h >= 34) {
                const zoom = rect(box.right() - 32, box.y + 7, 25, 25);
                try c.box(zoom, 6.5, b.ui.theme.rgba(15, 23, 42, 0.72));
                try c.icon(.maximize_2, zoom.inset(.all(6)), b.ui.theme.hex(0xffffff));
            }
        }

        const sz_str = try formatByteSize(a, if (tx.size_bytes > 0) @intCast(tx.size_bytes) else shot.approx_bytes);
        const meta = if (sz_str.len > 0)
            try std.fmt.allocPrint(a, "{s} · {d} × {d} · {s}", .{ shot.caption, tx.original_width, tx.original_height, sz_str })
        else
            try std.fmt.allocPrint(a, "{s} · {d} × {d}", .{ shot.caption, tx.original_width, tx.original_height });
        try b.composer.drawTnumLabel(c, rect(x + 2, img_box.bottom() + 4, width - 4, 18), meta, 11.5, .regular, false, pal.text_subtle);
        return img_h + 24;
    }

    // Headless / un-uploaded fallback chip (never dumps base64 text).
    const chip_h: f32 = 30;
    const chip = rect(x, y, @min(width, 320), chip_h);
    try c.border(chip, 8, b.ui.theme.withAlpha(pal.surface_raised, 0.85), pal.border_subtle, 1);
    try c.icon(.camera, rect(chip.x + 9, chip.y + 8, 14, 14), pal.icon_muted);
    const sz_str = try formatByteSize(a, shot.approx_bytes);
    const label = if (shot.width > 0 and shot.height > 0 and sz_str.len > 0)
        try std.fmt.allocPrint(a, "{s} · {d} × {d} · {s}", .{ shot.caption, shot.width, shot.height, sz_str })
    else if (shot.width > 0 and shot.height > 0)
        try std.fmt.allocPrint(a, "{s} · {d} × {d}", .{ shot.caption, shot.width, shot.height })
    else if (sz_str.len > 0)
        try std.fmt.allocPrint(a, "{s} · {s}", .{ shot.caption, sz_str })
    else
        shot.caption;
    try b.composer.drawTnumLabel(c, rect(chip.x + 30, chip.y, chip.w - 38, chip_h), label, 11.5, .medium, false, pal.text_muted);
    return chip_h + 4;
}

/// Paint a structured, human-readable CUA inspection card and return its total height in DIP.
pub fn paint(f: *b.Frame, key: u64, r: b.R, e: b.p.Entry, live: bool) !f32 {
    const c = f.c;
    const a = c.temp();
    const pal = c.palette;
    const lang = f.s.language;
    const parsed = try parse(a, e, lang, live);

    const pad_x: f32 = 12;
    const pad_y: f32 = 10;
    const inner_x = r.x + pad_x;
    const inner_w = @max(80, r.w - pad_x * 2);

    // Reserve a scene slot for the card background & border so we can compute exact height cleanly in one pass.
    const bg_slot = c.scene.items.items.len;
    try c.border(rect(r.x, r.y, r.w, 40), 10, cardBg(pal), b.ui.theme.withAlpha(pal.code_border, pal.code_border[3] * 0.85), 1);

    var cur_y = r.y + pad_y;

    // 1. Header strip: icon + localized action title + status pill + quick counts.
    const header_h: f32 = 22;
    const accent = toneColor(pal, parsed.tone);
    const badge_bg = b.ui.theme.withAlpha(accent, if (pal.dark) 0.16 else 0.12);
    const pill_w = @min(inner_w * 0.36, try b.textWidth(c, parsed.status_label, 11, .medium) + 16);
    const pill_r = rect(inner_x + inner_w - pill_w, cur_y + 1, pill_w, 20);
    try c.border(pill_r, 6, badge_bg, b.ui.theme.withAlpha(accent, 0.28), 0.75);
    try c.labelStyled(pill_r, parsed.status_label, .{ .px = 11, .weight = .medium, .color = accent, .align_x = .center });

    try c.icon(parsed.icon, rect(inner_x, cur_y + 4, 14, 14), accent);
    const count_summary = blk: {
        if (parsed.windows_total > 0) break :blk try std.fmt.allocPrint(a, "{d} {s}", .{ parsed.windows_total, tr(lang, if (parsed.windows_total == 1) "window" else "windows", "个窗口") });
        if (parsed.apps_total > 0) break :blk try std.fmt.allocPrint(a, "{d} {s}", .{ parsed.apps_total, tr(lang, if (parsed.apps_total == 1) "app" else "apps", "个应用") });
        if (parsed.elements_total > 0) break :blk try std.fmt.allocPrint(a, "{d} {s}", .{ parsed.elements_total, tr(lang, if (parsed.elements_total == 1) "element" else "elements", "个控件") });
        if (parsed.tools_total > 0) break :blk try std.fmt.allocPrint(a, "{d} {s}", .{ parsed.tools_total, tr(lang, "tools", "项工具") });
        break :blk "";
    };
    const title_text = if (count_summary.len > 0)
        try std.fmt.allocPrint(a, "{s}  ·  {s}", .{ parsed.title, count_summary })
    else
        parsed.title;
    try b.composer.drawTnumLabel(c, rect(inner_x + 20, cur_y, @max(40, pill_r.x - inner_x - 28), header_h), title_text, 12.5, b.weight(560), false, pal.text);
    cur_y += header_h;

    // 2. Request parameters section.
    if (parsed.params.len > 0) {
        cur_y += 6;
        try c.box(rect(inner_x, cur_y, inner_w, 1), 0, b.ui.theme.withAlpha(pal.border_subtle, 0.75));
        cur_y += 7;
        cur_y += try paintKeyValueGrid(c, inner_x, cur_y, inner_w, parsed.params);
    }

    // 3. Error / hint banner.
    if (parsed.tone == .fail and (parsed.error_title.len > 0 or parsed.error_message.len > 0)) {
        cur_y += 6;
        const err_x = inner_x + 10;
        const err_w = @max(40, inner_w - 20);
        const msg_spec = b.ui.text.FontSpec{ .px = 12 * c.scale };
        const hint_spec = b.ui.text.FontSpec{ .px = 11.5 * c.scale };
        var msg_layout: ?b.ui.text.LayoutRef = if (parsed.error_message.len > 0)
            try c.text.layoutLinesReadOnly(a, parsed.error_message, msg_spec, err_w * c.scale, .word, false)
        else
            null;
        defer if (msg_layout) |*ml| ml.deinit();
        var hint_layout: ?b.ui.text.LayoutRef = if (parsed.error_hint.len > 0)
            try c.text.layoutLinesReadOnly(a, parsed.error_hint, hint_spec, err_w * c.scale, .word, false)
        else
            null;
        defer if (hint_layout) |*hl| hl.deinit();

        var err_h: f32 = 8 + 18 + 8;
        if (msg_layout) |ml| err_h += 4 + ml.get().metrics.height / c.scale;
        if (hint_layout) |hl| err_h += 5 + hl.get().metrics.height / c.scale;
        const err_r = rect(inner_x, cur_y, inner_w, err_h);
        try c.border(err_r, 8, b.ui.theme.withAlpha(pal.fail_accent, if (pal.dark) 0.13 else 0.08), b.ui.theme.withAlpha(pal.fail_accent, 0.32), 1);
        var ey = cur_y + 8;
        try c.icon(.alert_triangle, rect(err_x, ey + 2, 13, 13), pal.fail_accent);
        try c.labelWeight(rect(err_x + 18, ey, @max(20, err_w - 18), 18), parsed.error_title, 12, b.weight(580), pal.fail_accent, false);
        ey += 18;
        if (msg_layout) |ml| {
            ey += 4;
            try ml.get().emitGlyphs(c.scene, err_x * c.scale, ey * c.scale, pal.text);
            ey += ml.get().metrics.height / c.scale;
        }
        if (hint_layout) |hl| {
            ey += 5;
            try hl.get().emitGlyphs(c.scene, err_x * c.scale, ey * c.scale, pal.text_muted);
        }
        cur_y += err_h + 2;
    }

    // 4. Structured result facts.
    if (parsed.facts.len > 0) {
        cur_y += 6;
        try c.box(rect(inner_x, cur_y, inner_w, 1), 0, b.ui.theme.withAlpha(pal.border_subtle, 0.75));
        cur_y += 7;
        cur_y += try paintKeyValueGrid(c, inner_x, cur_y, inner_w, parsed.facts);
    }

    // 5. Window list (from `list_windows`).
    if (parsed.windows.len > 0) {
        cur_y += 6;
        try c.box(rect(inner_x, cur_y, inner_w, 1), 0, b.ui.theme.withAlpha(pal.border_subtle, 0.75));
        cur_y += 7;
        cur_y += try paintSectionLabel(c, inner_x, cur_y, inner_w, tr(lang, "WINDOWS", "窗口列表"));
        for (parsed.windows) |win| {
            const row_r = rect(inner_x, cur_y, inner_w, 22);
            var right_edge = row_r.right();
            if (win.meta.len > 0) {
                const mw = @min(inner_w * 0.44, try monoTnumWidth(c, win.meta, 11) + 4);
                try b.composer.drawTnumLabel(c, rect(right_edge - mw, cur_y, mw, 22), win.meta, 11, .regular, true, pal.text_subtle);
                right_edge -= mw + 8;
            }
            if (win.focused) {
                const flbl = tr(lang, "Active", "前台");
                const fw = try b.textWidth(c, flbl, 10.5, .medium) + 12;
                const fr = rect(right_edge - fw, cur_y + 2, fw, 18);
                try c.border(fr, 5, b.ui.theme.withAlpha(pal.accent, if (pal.dark) 0.18 else 0.12), b.ui.theme.withAlpha(pal.accent, 0.30), 0.75);
                try c.labelStyled(fr, flbl, .{ .px = 10.5, .weight = .medium, .color = pal.accent, .align_x = .center });
                right_edge -= fw + 6;
            }
            const dot_col = if (win.focused) pal.accent else b.ui.theme.withAlpha(pal.text_subtle, 0.55);
            try c.box(rect(inner_x + 2, cur_y + 8.5, 5, 5), 2.5, dot_col);
            const text_x = inner_x + 13;
            const avail = @max(32, right_edge - text_x);
            if (win.app.len > 0 and win.title.len > 0 and !b.same(win.app, win.title)) {
                const app_w = @min(avail * 0.36, try b.textWidth(c, win.app, 12, b.weight(560)) + 2);
                try c.labelWeight(rect(text_x, cur_y, app_w, 22), win.app, 12, b.weight(560), pal.text, false);
                const sep_x = text_x + app_w + 6;
                if (right_edge > sep_x + 16) {
                    try c.label(rect(sep_x, cur_y, right_edge - sep_x, 22), win.title, 12, pal.text_muted, false);
                }
            } else {
                try c.labelWeight(rect(text_x, cur_y, avail, 22), b.fallback(win.title, win.app), 12, if (win.focused) b.weight(560) else .regular, pal.text, false);
            }
            cur_y += 23;
        }
        if (parsed.windows_total > parsed.windows.len) {
            const more = try std.fmt.allocPrint(a, "+{d} {s}", .{ parsed.windows_total - parsed.windows.len, tr(lang, "more windows", "个更多窗口") });
            try b.composer.drawTnumLabel(c, rect(inner_x + 13, cur_y, inner_w - 13, 18), more, 11.5, .regular, false, pal.text_subtle);
            cur_y += 20;
        }
    }

    // 6. App list (from `list_apps`).
    if (parsed.apps.len > 0) {
        cur_y += 6;
        try c.box(rect(inner_x, cur_y, inner_w, 1), 0, b.ui.theme.withAlpha(pal.border_subtle, 0.75));
        cur_y += 7;
        cur_y += try paintSectionLabel(c, inner_x, cur_y, inner_w, tr(lang, "APPLICATIONS", "应用列表"));
        for (parsed.apps) |app| {
            var right_edge = inner_x + inner_w;
            if (app.detail.len > 0) {
                const dw = @min(inner_w * 0.44, try monoTnumWidth(c, app.detail, 11) + 4);
                try b.composer.drawTnumLabel(c, rect(right_edge - dw, cur_y, dw, 22), app.detail, 11, .regular, true, pal.text_subtle);
                right_edge -= dw + 8;
            }
            if (app.running) {
                const rlbl = tr(lang, "Running", "运行中");
                const rw = try b.textWidth(c, rlbl, 10.5, .medium) + 12;
                const rr = rect(right_edge - rw, cur_y + 2, rw, 18);
                try c.border(rr, 5, b.ui.theme.withAlpha(pal.success, if (pal.dark) 0.16 else 0.11), b.ui.theme.withAlpha(pal.success, 0.28), 0.75);
                try c.labelStyled(rr, rlbl, .{ .px = 10.5, .weight = .medium, .color = pal.success, .align_x = .center });
                right_edge -= rw + 6;
            }
            try c.box(rect(inner_x + 2, cur_y + 8.5, 5, 5), 2.5, if (app.running) pal.success else b.ui.theme.withAlpha(pal.text_subtle, 0.45));
            try c.labelWeight(rect(inner_x + 13, cur_y, @max(32, right_edge - inner_x - 13), 22), app.name, 12, .medium, pal.text, false);
            cur_y += 23;
        }
        if (parsed.apps_total > parsed.apps.len) {
            const more = try std.fmt.allocPrint(a, "+{d} {s}", .{ parsed.apps_total - parsed.apps.len, tr(lang, "more apps", "个更多应用") });
            try b.composer.drawTnumLabel(c, rect(inner_x + 13, cur_y, inner_w - 13, 18), more, 11.5, .regular, false, pal.text_subtle);
            cur_y += 20;
        }
    }

    // 7. Accessibility / UI elements preview.
    if (parsed.elements.len > 0) {
        cur_y += 6;
        try c.box(rect(inner_x, cur_y, inner_w, 1), 0, b.ui.theme.withAlpha(pal.border_subtle, 0.75));
        cur_y += 7;
        cur_y += try paintSectionLabel(c, inner_x, cur_y, inner_w, tr(lang, "UI ELEMENTS", "界面控件"));
        for (parsed.elements) |el| {
            var right_edge = inner_x + inner_w;
            if (el.meta.len > 0) {
                const mw = @min(inner_w * 0.30, try monoTnumWidth(c, el.meta, 11) + 4);
                try b.composer.drawTnumLabel(c, rect(right_edge - mw, cur_y, mw, 21), el.meta, 11, .regular, true, pal.text_subtle);
                right_edge -= mw + 8;
            }
            var text_x = inner_x;
            if (el.role.len > 0) {
                const rw = @min(84, try b.textWidth(c, el.role, 10.5, .medium) + 12);
                const role_r = rect(inner_x, cur_y + 2, rw, 17);
                try c.border(role_r, 4.5, b.ui.theme.withAlpha(pal.text, if (pal.dark) 0.075 else 0.055), pal.border_subtle, 0.75);
                try c.labelStyled(role_r, el.role, .{ .px = 10.5, .weight = .medium, .color = pal.text_muted, .align_x = .center });
                text_x = role_r.right() + 7;
            }
            if (right_edge > text_x + 12) {
                try c.label(rect(text_x, cur_y, right_edge - text_x, 21), el.label, 12, pal.text, false);
            }
            cur_y += 22;
        }
        if (parsed.elements_total > parsed.elements.len) {
            const more = try std.fmt.allocPrint(a, "+{d} {s}", .{ parsed.elements_total - parsed.elements.len, tr(lang, "more elements", "个更多控件") });
            try b.composer.drawTnumLabel(c, rect(inner_x, cur_y, inner_w, 18), more, 11.5, .regular, false, pal.text_subtle);
            cur_y += 20;
        }
    }

    // 8. Listed tools (from `list_tools`).
    if (parsed.tools_listed.len > 0) {
        cur_y += 6;
        try c.box(rect(inner_x, cur_y, inner_w, 1), 0, b.ui.theme.withAlpha(pal.border_subtle, 0.75));
        cur_y += 7;
        cur_y += try paintSectionLabel(c, inner_x, cur_y, inner_w, tr(lang, "AVAILABLE ACTIONS", "可用操作"));
        const joined = try std.mem.join(a, "  ·  ", parsed.tools_listed);
        const full_list = if (parsed.tools_total > parsed.tools_listed.len)
            try std.fmt.allocPrint(a, "{s}  ·  +{d}", .{ joined, parsed.tools_total - parsed.tools_listed.len })
        else
            joined;
        var layout_ref = try c.text.layoutLinesReadOnly(a, full_list, .{ .px = 12 * c.scale }, inner_w * c.scale, .word, false);
        defer layout_ref.deinit();
        const layout = layout_ref.get();
        try layout.emitGlyphs(c.scene, inner_x * c.scale, cur_y * c.scale, pal.text_muted);
        cur_y += layout.metrics.height / c.scale + 4;
    }

    // 9. Postcondition verification strip.
    if (parsed.postcondition_ok != null or parsed.postcondition_text.len > 0) {
        cur_y += 6;
        try c.box(rect(inner_x, cur_y, inner_w, 1), 0, b.ui.theme.withAlpha(pal.border_subtle, 0.75));
        cur_y += 7;
        const ok = parsed.postcondition_ok orelse true;
        const pc_col = if (ok) pal.success else pal.warning;
        const pc_lbl = if (ok) tr(lang, "Postcondition verified", "后置条件验证通过") else tr(lang, "Postcondition not met", "后置条件未满足");
        try c.icon(if (ok) .check_circle else .alert_triangle, rect(inner_x, cur_y + 3, 13, 13), pc_col);
        const text = if (parsed.postcondition_text.len > 0)
            try std.fmt.allocPrint(a, "{s} · {s}", .{ pc_lbl, parsed.postcondition_text })
        else
            pc_lbl;
        try c.labelWeight(rect(inner_x + 18, cur_y, @max(32, inner_w - 18), 20), text, 12, .medium, pc_col, false);
        cur_y += 22;
    }

    // 10. Post-action observation facts.
    if (parsed.observation_facts.len > 0) {
        cur_y += 6;
        try c.box(rect(inner_x, cur_y, inner_w, 1), 0, b.ui.theme.withAlpha(pal.border_subtle, 0.75));
        cur_y += 7;
        cur_y += try paintSectionLabel(c, inner_x, cur_y, inner_w, tr(lang, "AFTER ACTION", "操作后状态"));
        cur_y += try paintKeyValueGrid(c, inner_x, cur_y, inner_w, parsed.observation_facts);
    }

    // 11. Concise plain-text notes (non-JSON).
    if (parsed.notes.len > 0) {
        cur_y += 6;
        for (parsed.notes) |note| {
            var layout_ref = try c.text.layoutLinesReadOnly(a, note, .{ .px = 12 * c.scale }, inner_w * c.scale, .word, false);
            defer layout_ref.deinit();
            const layout = layout_ref.get();
            try layout.emitGlyphs(c.scene, inner_x * c.scale, cur_y * c.scale, pal.text_muted);
            cur_y += layout.metrics.height / c.scale + 4;
        }
    }

    // 12. Decoded inline screenshots (clickable into lightbox).
    if (parsed.screenshots.len > 0) {
        cur_y += 6;
        try c.box(rect(inner_x, cur_y, inner_w, 1), 0, b.ui.theme.withAlpha(pal.border_subtle, 0.75));
        cur_y += 8;
        for (parsed.screenshots, 0..) |shot, idx| {
            if (idx > 0) cur_y += 6;
            cur_y += try paintScreenshotBlock(f, key, inner_x, cur_y, inner_w, shot, idx);
        }
    }

    // If running with no data yet, show subtle waiting line.
    if (parsed.params.len == 0 and parsed.facts.len == 0 and parsed.windows.len == 0 and
        parsed.apps.len == 0 and parsed.elements.len == 0 and parsed.tools_listed.len == 0 and
        parsed.screenshots.len == 0 and parsed.notes.len == 0 and parsed.tone != .fail)
    {
        cur_y += 6;
        const msg = if (parsed.live)
            tr(lang, "Waiting for desktop response…", "正在等待桌面驱动返回…")
        else
            tr(lang, "Completed without extra details", "已完成，无额外输出");
        try c.label(rect(inner_x, cur_y, inner_w, 20), msg, 12, pal.text_subtle, false);
        cur_y += 20;
    }

    const total_h = (cur_y - r.y) + pad_y;
    // Patch the reserved background quad and its dirty-region bounds to exact computed height.
    if (bg_slot < c.scene.items.items.len) {
        const q = c.pixels(rect(r.x, r.y, r.w, total_h));
        var bg = &c.scene.items.items[bg_slot];
        bg.i.rect = q;
        bg.area = .{
            .left = @intFromFloat(@floor(q[0] - 1)),
            .top = @intFromFloat(@floor(q[1] - 1)),
            .right = @intFromFloat(@ceil(q[0] + q[2] + 1)),
            .bottom = @intFromFloat(@ceil(q[1] + q[3] + 1)),
        };
    }
    return total_h;
}

test "parse decodes CUA get_window_state with base64 PNG and never leaks JSON or base64" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Valid 1x1 PNG encoded as base64.
    const png_1x1_b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=";
    const out_json =
        "{\"ok\":true,\"tool\":\"get_window_state\",\"result\":{\"content\":[" ++
        "{\"type\":\"image\",\"data\":\"" ++ png_1x1_b64 ++ "\",\"mimeType\":\"image/png\"}," ++
        "{\"type\":\"text\",\"text\":\"{\\\"window\\\":{\\\"app_name\\\":\\\"Kephal\\\",\\\"title\\\":\\\"Kephal - Akivili\\\",\\\"focused\\\":true,\\\"width\\\":1440,\\\"height\\\":900,\\\"pid\\\":4210},\\\"elements\\\":[{\\\"role\\\":\\\"button\\\",\\\"name\\\":\\\"Send\\\",\\\"element_token\\\":\\\"s1:7\\\"}]}\"}" ++
        "]}}";

    const entry = b.p.Entry{
        .Kind = "tool",
        .Title = "kephal_computer / get_window_state",
        .Text = "{\"window_id\":123}",
        .OutputTail = out_json,
        .Status = "completed",
    };

    const zh = try parse(a, entry, .zh_CN, false);
    try testing.expectEqualStrings("获取窗口状态", zh.title);
    try testing.expectEqual(Tone.ok, zh.tone);
    try testing.expectEqual(@as(usize, 1), zh.screenshots.len);
    try testing.expectEqual(@as(u32, 1), zh.screenshots[0].width);
    try testing.expectEqual(@as(u32, 1), zh.screenshots[0].height);
    try testing.expect(std.mem.startsWith(u8, zh.screenshots[0].mem_key, "mem://cua/"));
    try testing.expectEqual(@as(usize, 1), zh.elements.len);
    try testing.expectEqualStrings("按钮", zh.elements[0].role);
    try testing.expectEqualStrings("Send", zh.elements[0].label);
    for (zh.notes) |n| {
        try testing.expect(std.mem.indexOf(u8, n, "iVBOR") == null);
        try testing.expect(std.mem.indexOf(u8, n, "{\"ok\"") == null);
    }

    const en = try parse(a, entry, .en, false);
    try testing.expectEqualStrings("Inspect window", en.title);
    try testing.expectEqualStrings("Button", en.elements[0].role);
}

test "parse handles CUA list_windows, click with observation, and HOTKEY_BLOCKED error cleanly" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 1. list_windows via double-wrapped call_mcp_tool -> call_tool
    const lw_entry = b.p.Entry{
        .Kind = "tool",
        .Title = "call_mcp_tool",
        .Text = "{\"ServerName\":\"kephal_computer\",\"ToolName\":\"call_tool\",\"Arguments\":{\"name\":\"list_windows\",\"args\":{\"query\":\"Kephal\"}}}",
        .OutputTail = "{\"ok\":true,\"tool\":\"list_windows\",\"result\":{\"structuredContent\":{\"windows\":[{\"app_name\":\"Kephal\",\"title\":\"Akivili\",\"focused\":true,\"width\":1280,\"height\":800,\"window_id\":77},{\"app_name\":\"Code\",\"title\":\"main.zig\",\"focused\":false,\"width\":1400,\"height\":900,\"window_id\":88}]},\"content\":[{\"type\":\"text\",\"text\":\"2 matching windows. See structuredContent.\"}]}}",
        .Status = "completed",
    };
    const lw = try parse(a, lw_entry, .zh_CN, false);
    try testing.expectEqualStrings("列出桌面窗口", lw.title);
    try testing.expectEqual(@as(usize, 2), lw.windows.len);
    try testing.expectEqual(@as(usize, 2), lw.windows_total);
    try testing.expect(lw.windows[0].focused);
    try testing.expectEqualStrings("Kephal", lw.windows[0].app);
    try testing.expectEqual(@as(usize, 0), lw.notes.len); // "See structuredContent." suppressed

    // 2. click with observation + postcondition
    const clk_entry = b.p.Entry{
        .Kind = "tool",
        .Title = "kephal_computer / click",
        .Text = "{\"x\":420,\"y\":310,\"delivery_mode\":\"background\"}",
        .OutputTail = "{\"ok\":true,\"tool\":\"click\",\"result\":{\"structuredContent\":{\"delivered\":true,\"focus_restored\":true}},\"observation\":{\"structuredContent\":{\"window\":{\"app_name\":\"Kephal\",\"title\":\"Settings\"}}},\"postcondition\":{\"passed\":true,\"summary\":\"Dialog opened\"}}",
        .Status = "completed",
    };
    const clk = try parse(a, clk_entry, .zh_CN, false);
    try testing.expectEqualStrings("点击桌面元素", clk.title);
    try testing.expect(clk.params.len >= 2);
    try testing.expectEqual(@as(?bool, true), clk.postcondition_ok);
    try testing.expectEqualStrings("Dialog opened", clk.postcondition_text);
    try testing.expect(clk.observation_facts.len >= 1);

    // 3. HOTKEY_BLOCKED error
    const err_entry = b.p.Entry{
        .Kind = "tool",
        .Title = "kephal_computer / hotkey",
        .Text = "{\"keys\":[\"Alt\",\"F4\"]}",
        .OutputTail = "{\"ok\":false,\"tool\":\"hotkey\",\"errorCode\":\"HOTKEY_BLOCKED\",\"message\":\"Destructive shortcut blocked\",\"hint\":\"Use invoke_menu instead\"}",
        .Status = "failed",
    };
    const err = try parse(a, err_entry, .zh_CN, false);
    try testing.expectEqual(Tone.fail, err.tone);
    try testing.expectEqualStrings("发送快捷键", err.title);
    try testing.expectEqualStrings("快捷键已被安全策略拦截", err.error_title);
    try testing.expectEqualStrings("Destructive shortcut blocked", err.error_message);
    try testing.expectEqualStrings("Use invoke_menu instead", err.error_hint);
    // 4. Truncated mid-base64 JSON (e.g. 8 KiB history preview): sniffs PNG IHDR dims and never leaks JSON!
    const trunc_entry = b.p.Entry{
        .Kind = "tool",
        .Title = "kephal_computer / get_window_state",
        .Text = "{\"window_id\":42}",
        .OutputHead = "{\"ok\":true,\"tool\":\"get_window_state\",\"result\":{\"content\":[{\"data\":\"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUB",
        .Status = "completed",
    };
    const trunc = try parse(a, trunc_entry, .zh_CN, false);
    try testing.expectEqual(Tone.ok, trunc.tone);
    try testing.expectEqualStrings("获取窗口状态", trunc.title);
    try testing.expectEqual(@as(usize, 1), trunc.screenshots.len);
    try testing.expectEqual(@as(u32, 1), trunc.screenshots[0].width);
    try testing.expectEqual(@as(u32, 1), trunc.screenshots[0].height);
    try testing.expectEqual(@as(usize, 0), trunc.notes.len);

    // 5. Double-wrapped MCP CallToolResult (`content: [{type: "text", text: "{\"ok\":true,...}"}]`)
    const mcp_wrapped_entry = b.p.Entry{
        .Kind = "tool",
        .Title = "kephal_computer / list_windows",
        .Text = "{}",
        .OutputTail = "{\"content\":[{\"type\":\"text\",\"text\":\"{\\\"ok\\\":true,\\\"tool\\\":\\\"list_windows\\\",\\\"result\\\":{\\\"structuredContent\\\":{\\\"windows\\\":[{\\\"app_name\\\":\\\"Safari\\\",\\\"title\\\":\\\"Docs\\\",\\\"focused\\\":true}]}}}\"}]}",
        .Status = "completed",
    };
    const unwrapped = try parse(a, mcp_wrapped_entry, .zh_CN, false);
    try testing.expectEqual(Tone.ok, unwrapped.tone);
    try testing.expectEqual(@as(usize, 1), unwrapped.windows.len);
    try testing.expectEqualStrings("Safari", unwrapped.windows[0].app);
}

test "cua_card.paint renders structured CUA card and settles at 0 FPS" {
    const testing = std.testing;
    const a = testing.allocator;
    const c = try b.C.init(a, null);
    defer c.deinit();
    var state = try b.WorkbenchState.init(a);
    defer state.deinit();
    state.language = .zh_CN;
    var store = try b.Store.init(a, "cua-card-paint");
    defer store.deinit();
    var f = b.Frame{ .c = c, .s = &state, .store = &store, .snap = .{} };

    const png_1x1_b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=";
    const entry = b.p.Entry{
        .Kind = "tool",
        .Title = "kephal_computer / get_window_state",
        .Text = "{\"window_id\":42}",
        .OutputTail = "{\"ok\":true,\"tool\":\"get_window_state\",\"result\":{\"content\":[{\"type\":\"image\",\"data\":\"" ++ png_1x1_b64 ++ "\",\"mimeType\":\"image/png\"},{\"type\":\"text\",\"text\":\"{\\\"window\\\":{\\\"app_name\\\":\\\"Kephal\\\",\\\"title\\\":\\\"Akivili\\\",\\\"focused\\\":true,\\\"width\\\":1440,\\\"height\\\":900}}\"}]}}",
        .Status = "completed",
    };

    try c.beginFrame(700, 500, 1, 1.0);
    const h = try paint(&f, b.id("test.cua"), rect(20, 20, 620, 0), entry, false);
    _ = try c.finishFrame(false);
    try testing.expect(h > 100);
    try testing.expectEqual(@as(u32, 0), c.animationRate());
}
