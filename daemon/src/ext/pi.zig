//! Pi packages: marketplace search on the npm registry, compatibility checks, and
//! private installs into `<data_dir>/extensions/pi-store`. The host `~/.pi/agent`
//! is never written. Port of Go internal/extensions/{pi_marketplace,pi_compat,pi_plugins}.go.
const std = @import("std");
const builtin = @import("builtin");
const ext = @import("ext.zig");
const http = @import("../net/http.zig");
const proc = @import("proc.zig");
const Allocator = std.mem.Allocator;

/// Network endpoints. Tests point them at a loopback fake.
pub const Endpoints = struct {
    npm_registry: []const u8 = "https://registry.npmjs.org",
    github_raw: []const u8 = "https://raw.githubusercontent.com",
};
pub var endpoints: Endpoints = .{};
/// npm platform names that replace the host values in tests ("" = the host).
pub var host_os_override: []const u8 = "";
pub var host_cpu_override: []const u8 = "";

const page_limit: i64 = 24;
const cache_ttl_ms: i64 = 5 * 60 * 1000;
const max_scan_files = 64;
const max_scan_file_bytes = 256 << 10;
const max_body_bytes = 4 << 20;
const pi_timeout_ms: i64 = 3 * 60 * 1000;
const user_agent = "Kephal-Pi-Marketplace/1.0";

fn getIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

// ── Compatibility report ────────────────────────────────────────────────────

pub const Issue = struct {
    code: []const u8,
    severity: []const u8,
    title: []const u8 = "",
    title_zh: []const u8 = "",
    detail: []const u8 = "",
    detail_zh: []const u8 = "",
};

pub const Report = struct {
    level: []const u8 = "unknown",
    hard_blocked: bool = false,
    summary: []const u8 = "",
    summary_zh: []const u8 = "",
    inspected: bool = false,
    capabilities: []const []const u8 = &.{},
    required_os: []const []const u8 = &.{},
    required_node: []const u8 = "",
    has_postinstall: bool = false,
    issues: []const Issue = &.{},
};

/// Issue texts, copied from the Go reference. Titles with {s} are format strings.
const T = struct {
    pub const meta_anthropic: Issue = .{ .code = "anthropic_disallowed", .severity = "error", .title = "Anthropic / Claude provider unsupported", .title_zh = "不支持 Anthropic / Claude 供应商桥接", .detail = "Kephal disables Anthropic/Claude-SDK model providers for Pi; only OpenAI/Codex and compatible custom providers are permitted.", .detail_zh = "Kephal 已按策略禁用 Anthropic / Claude SDK 模型供应商桥接，仅支持 OpenAI / Codex 及自定义兼容供应商。" };
    pub const meta_mcp_overlap: Issue = .{ .code = "mcp_overlap", .severity = "warning", .title = "Overlaps with Kephal built-in MCP", .title_zh = "与 Kephal 内置 MCP 管理重叠", .detail = "Kephal already bridges MCP servers via builtin:mcp under the MCP tab. Installing a separate Pi MCP adapter may duplicate tools or read unmanaged host configs.", .detail_zh = "Kephal 已在 MCP 标签页通过 builtin:mcp 隔离托管 MCP 服务；额外安装 Pi MCP 适配器可能导致工具重复或读取宿主配置。" };
    pub const meta_themes_only: Issue = .{ .code = "tui_themes_only", .severity = "error", .title = "Terminal TUI theme / chrome only", .title_zh = "仅面向终端 TUI 主题/状态栏", .detail = "Kephal renders Pi inside a native desktop UI via headless RPC; terminal themes, footers, and keybindings have no effect here.", .detail_zh = "Kephal 通过无头 RPC 渲染桌面对话界面，终端 TUI 主题、底部状态栏与终端快捷键不会在桌面端生效。" };
    pub const meta_chrome_partial: Issue = .{ .code = "tui_chrome_partial", .severity = "warning", .title = "Contains terminal / custom UI elements", .title_zh = "包含终端 TUI 或自定义窗口元素", .detail = "Interactive confirm/select/input dialogs and notifications work in Kephal, but raw TUI widgets, status lines, and overlays are skipped in RPC mode.", .detail_zh = "confirm/select/input 对话框与 notify 通知在 Kephal 中可用，但终端状态栏、TUI 小部件与浮层组件在无头 RPC 模式下将被忽略。" };
    pub const os_mismatch: Issue = .{ .code = "os_mismatch", .severity = "error", .title = "Unsupported OS ({s})", .title_zh = "不支持当前操作系统（{s}）", .detail = "Package declares os={s}, which excludes your current platform ({s}).", .detail_zh = "该插件声明仅支持 os={s}，与当前系统（{s}）不兼容。" };
    pub const cpu_mismatch: Issue = .{ .code = "cpu_mismatch", .severity = "error", .title = "Unsupported CPU architecture ({s})", .title_zh = "不支持当前 CPU 架构（{s}）", .detail = "Package declares cpu={s}, which excludes your current architecture ({s}).", .detail_zh = "该插件声明仅支持 cpu={s}，与当前架构（{s}）不兼容。" };
    pub const pkg_anthropic: Issue = .{ .code = "anthropic_disallowed", .severity = "error", .title = "Anthropic / Claude provider unsupported", .title_zh = "不支持 Anthropic / Claude 供应商桥接", .detail = "This package depends on Claude Agent SDK or provides an Anthropic model bridge, which is disabled by Kephal policy.", .detail_zh = "该插件依赖 Claude Agent SDK 或提供 Anthropic 模型桥接，已被 Kephal 策略禁用（仅支持 OpenAI / Codex 与自定义兼容供应商）。" };
    pub const no_pi_manifest: Issue = .{ .code = "no_pi_manifest", .severity = "warning", .title = "No explicit Pi package manifest", .title_zh = "未声明显式 Pi 插件清单", .detail = "package.json does not declare a `pi` manifest or `pi-package` keyword. Pi will only load it if it contains conventional extensions/, skills/, or prompts/ folders.", .detail_zh = "package.json 未声明 `pi` 字段或 `pi-package` 关键词；仅当包内包含约定的 extensions/、skills/ 或 prompts/ 目录时才会被加载。" };
    pub const pkg_themes_only: Issue = .{ .code = "tui_themes_only", .severity = "error", .title = "Terminal TUI theme pack only", .title_zh = "纯终端 TUI 主题包", .detail = "This package only provides Pi terminal themes, which do not apply to Kephal's native desktop interface.", .detail_zh = "该插件仅提供 Pi 终端配色主题，在 Kephal 桌面界面中不会生效。" };
    pub const themes_ignored: Issue = .{ .code = "tui_themes_ignored", .severity = "warning", .title = "Bundled TUI themes are ignored", .title_zh = "内含的终端主题将被忽略", .detail = "Extensions, skills, and prompts from this package will load cleanly, while bundled Pi terminal themes are ignored in Kephal desktop UI.", .detail_zh = "该插件的扩展、技能与提示词可正常挂载，但附带的 Pi 终端主题在 Kephal 桌面端不会生效。" };
    pub const tui_dependency: Issue = .{ .code = "tui_dependency", .severity = "warning", .title = "Depends on terminal UI library ({s})", .title_zh = "依赖终端 TUI 库（{s}）", .detail = "Custom terminal widgets, overlays, and footers are skipped in Kephal headless RPC mode; standard tools, hooks, and confirm/select/input dialogs still work.", .detail_zh = "自定义终端小部件、浮层和底栏在无头 RPC 模式下将被跳过；标准工具、钩子与 confirm/select/input 对话框仍可正常工作。" };
    pub const pkg_chrome_partial: Issue = .{ .code = "tui_chrome_partial", .severity = "warning", .title = "Uses custom UI / terminal chrome", .title_zh = "包含自定义界面或终端 TUI 元素", .detail = "Kephal runs Pi over headless RPC. Core tools and prompt workflows work, while custom TUI widgets or native overlays may not render.", .detail_zh = "Kephal 以无头 RPC 运行 Pi：核心工具与工作流可用，但自定义 TUI 小部件或独立终端浮层可能无法显示。" };
    pub const pkg_mcp_overlap: Issue = .{ .code = "mcp_overlap", .severity = "warning", .title = "Overlaps with Kephal built-in MCP", .title_zh = "与 Kephal 内置 MCP 管理重叠", .detail = "Kephal already mounts managed MCP servers via builtin:mcp in the MCP tab. Installing another Pi MCP adapter can duplicate tools.", .detail_zh = "Kephal 已在 MCP 标签页通过 builtin:mcp 隔离托管 MCP 服务；额外安装 MCP 适配器可能导致工具重复或冲突。" };
    pub const postinstall: Issue = .{ .code = "postinstall_script", .severity = "warning", .title = "Runs npm install script", .title_zh = "包含 npm 安装生命周期脚本", .detail = "Package defines preinstall/install/postinstall scripts that execute inside Kephal's isolated pi-store during npm install.", .detail_zh = "该插件定义了 preinstall/install/postinstall 脚本，安装时会在 Kephal 隔离的 pi-store 中执行。" };
    pub const native_addon: Issue = .{ .code = "native_addon", .severity = "warning", .title = "Native binary dependency ({s})", .title_zh = "包含原生二进制依赖（{s}）", .detail = "Requires prebuilt binaries or local build toolchain for {s}/{s} during install.", .detail_zh = "安装时可能需要 {s}/{s} 预编译二进制或本地 C/C++ 编译工具链。" };
    pub const cross_agent_skills: Issue = .{ .code = "cross_agent_skills", .severity = "info", .title = "Bundled skills unpack across agents", .title_zh = "内含 Skill 可跨 Agent 复用", .detail = "Skills declared in this Pi package are unpacked by Kephal and can also be enabled for Codex, Claude, and AGY.", .detail_zh = "该 Pi 插件声明的 Skill 会自动解包，除 Pi 外也可在 Codex、Claude 与 AGY 中按需启用。" };
    pub const src_anthropic: Issue = .{ .code = "anthropic_disallowed", .severity = "error", .title = "Registers Anthropic / Claude provider", .title_zh = "注册了被禁用的 Anthropic / Claude 供应商", .detail = "Source code registers an Anthropic/Claude provider or uses claude-agent-sdk, which is disallowed in Kephal.", .detail_zh = "源码中检测到注册 Anthropic / Claude 模型供应商或使用 claude-agent-sdk，Kephal 已禁用 Anthropic 供应商。" };
    pub const raw_tty: Issue = .{ .code = "raw_tty_required", .severity = "error", .title = "Requires raw terminal stdin (setRawMode)", .title_zh = "依赖原始终端 TTY 输入（setRawMode）", .detail = "Extension directly manipulates terminal raw mode, which is unavailable in Kephal headless RPC sessions.", .detail_zh = "扩展直接操作原始终端输入模式（setRawMode），在 Kephal 无头 RPC 会话中不可用。" };
    pub const custom_overlay: Issue = .{ .code = "tui_custom_overlay", .severity = "warning", .title = "Uses custom terminal TUI component (ctx.ui.custom)", .title_zh = "调用了自定义终端 TUI 组件（ctx.ui.custom）", .detail = "Custom raw-TTY overlays via ctx.ui.custom() cannot render inside Kephal desktop UI; standard tools/hooks/dialogs still work if present.", .detail_zh = "通过 ctx.ui.custom() 绘制的终端交互浮层无法在 Kephal 桌面端渲染；若包含工具/钩子/标准对话框则那些部分仍可用。" };
    pub const chrome_ignored: Issue = .{ .code = "tui_chrome_ignored", .severity = "warning", .title = "Terminal status/widget calls ignored", .title_zh = "终端状态栏/小部件调用将被静默忽略", .detail = "Calls such as ctx.ui.setStatus / setWidget / setFooter / setTheme are safely ignored in Kephal RPC mode; agent tools & lifecycle hooks remain fully functional.", .detail_zh = "ctx.ui.setStatus / setWidget / setFooter / setTheme 等终端装饰调用在桌面端会被安全忽略，不影响核心工具与钩子运行。" };
    pub const shortcuts_ignored: Issue = .{ .code = "tui_shortcuts_ignored", .severity = "info", .title = "Terminal keyboard shortcuts inactive", .title_zh = "终端快捷键在桌面端不生效", .detail = "pi.registerShortcut() bindings apply only in terminal TUI mode.", .detail_zh = "pi.registerShortcut() 注册的终端快捷键仅在独立 CLI TUI 模式下生效。" };
    pub const src_themes_only: Issue = .{ .code = "tui_themes_only", .severity = "error", .title = "Terminal TUI theme pack only", .title_zh = "纯终端 TUI 主题包", .detail = "Contains only terminal themes, which have no visual effect in Kephal desktop UI.", .detail_zh = "仅包含终端主题文件，在 Kephal 桌面端无视觉效果。" };
    pub const git_uninspected: Issue = .{ .code = "git_uninspected", .severity = "info", .title = "No public package.json found before clone", .title_zh = "安装前未读取到公开 package.json", .detail = "Could not fetch package.json remotely. Installing will clone privately inside Kephal's pi-store without modifying host ~/.pi/agent.", .detail_zh = "未能远程读取仓库的 package.json；安装过程将完全隔离在 Kephal 私有 pi-store 中，不会修改宿主 ~/.pi/agent。" };
};

const Acc = struct {
    a: Allocator,
    issues: std.ArrayList(Issue) = .empty,
    hard: bool = false,

    /// Keeps the first issue for each code.
    fn add(self: *Acc, is: Issue) !void {
        for (self.issues.items) |x| if (std.mem.eql(u8, x.code, is.code)) return;
        try self.issues.append(self.a, is);
    }

    fn finish(self: *Acc, caps: []const []const u8, required_os: []const []const u8, required_node: []const u8, has_postinstall: bool, inspected: bool) !Report {
        var has_err = false;
        var has_warn = false;
        for (self.issues.items) |is| {
            if (std.mem.eql(u8, is.severity, "error")) has_err = true;
            if (std.mem.eql(u8, is.severity, "warning")) has_warn = true;
        }
        var rep: Report = .{
            .hard_blocked = self.hard,
            .inspected = inspected,
            .capabilities = caps,
            .required_os = required_os,
            .required_node = required_node,
            .has_postinstall = has_postinstall,
            .issues = try self.issues.toOwnedSlice(self.a),
        };
        if (has_err or self.hard) {
            rep.level = "incompatible";
            if (self.hard) {
                rep.summary = "Incompatible with Kephal (blocked by platform or policy)";
                rep.summary_zh = "与 Kephal 不兼容（平台或策略限制）";
            } else {
                rep.summary = "Incompatible with Kephal headless RPC mode";
                rep.summary_zh = "与 Kephal 桌面端无头 RPC 模式不兼容";
            }
        } else if (has_warn) {
            rep.level = "partial";
            rep.summary = "Partially compatible — core features work with caveats";
            rep.summary_zh = "部分兼容 · 核心能力可用，存在注意事项";
        } else {
            rep.level = "compatible";
            if (inspected) {
                rep.summary = "Compatible with Kephal isolated Pi RPC runtime";
                rep.summary_zh = "兼容 Kephal 0 侵入隔离运行环境";
            } else {
                rep.summary = "Likely compatible — inspect manifest before installing";
                rep.summary_zh = "预计兼容 · 安装前将自动拉取清单深度检测";
            }
        }
        return rep;
    }
};

// ── Text matchers (replace the Go regular expressions) ─────────────────────

fn isWordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn isTokSep(c: u8) bool {
    return c == '-' or c == '_' or c == '/';
}

fn partsFrom(s: []const u8, pos: usize, parts: []const []const u8) bool {
    if (parts.len == 0) return pos == s.len or isTokSep(s[pos]);
    if (!std.mem.startsWith(u8, s[pos..], parts[0])) return false;
    const next = pos + parts[0].len;
    if (partsFrom(s, next, parts[1..])) return true;
    return parts.len > 1 and next < s.len and (s[next] == '-' or s[next] == '_') and partsFrom(s, next + 1, parts[1..]);
}

/// Matches `(^|[-_/])p0[-_]?p1...($|[-_/])` for any alternative. `s` is lowercase.
fn tokenMatch(s: []const u8, alts: []const []const []const u8) bool {
    for (alts) |parts| {
        var i: usize = 0;
        while (i < s.len) : (i += 1) {
            if (i > 0 and !isTokSep(s[i - 1])) continue;
            if (partsFrom(s, i, parts)) return true;
        }
    }
    return false;
}

const anthropic_pkg = [_][]const []const u8{
    &.{ "claude", "bridge" },  &.{ "anthropic", "provider" }, &.{ "claude", "provider" },
    &.{ "claude", "auth" },    &.{ "claude", "oauth" },       &.{ "anthropic", "oauth" },
    &.{ "anthropic", "auth" }, &.{ "claude", "code", "provider" }, &.{ "pi", "claude", "code" },
};
const mcp_overlap_pkg = [_][]const []const u8{
    &.{ "pi", "mcp", "adapter" }, &.{ "pi", "mcp", "extension" }, &.{ "pi", "mcp", "bridge" },
    &.{ "pi", "mcp", "client" },  &.{ "mcp", "adapter" },
};
const pure_theme_pkg = [_][]const []const u8{
    &.{ "pi", "theme" }, &.{ "theme", "pack" }, &.{"colorscheme"}, &.{"statusline"},
    &.{ "footer", "bar" }, &.{"keybinding"},    &.{"keybindings"},
};
const tui_overlay_phrases = [_][]const u8{
    "tui overlay",    "tui widget",     "tui chrome", "tui status bar", "tui statusbar", "tui footer", "tui dashboard",
    "statusline",     "webview window", "webview windows", "micro-ui", "keybinding", "keybindings",
};
const native_addon_prefixes = [_][]const u8{
    "node-gyp", "better-sqlite3", "sqlite3", "node-pty", "sharp", "canvas", "ffi-napi", "ref-napi", "tree-sitter", "robotjs", "@napi-rs/",
};
const tui_deps = [_][]const u8{ "@mariozechner/pi-tui", "blessed", "neo-blessed", "ink", "terminal-kit", "ncurses" };

/// End index of the first `phrase` at or after `from`, with optional word boundaries.
fn phraseEnd(s: []const u8, from: usize, phrase: []const u8, lead: bool, trail: bool) ?usize {
    var pos = from;
    while (std.mem.indexOfPos(u8, s, pos, phrase)) |i| {
        const end = i + phrase.len;
        const ok_lead = !lead or i == 0 or !isWordChar(s[i - 1]);
        const ok_trail = !trail or end == s.len or !isWordChar(s[end]);
        if (ok_lead and ok_trail) return end;
        pos = i + 1;
    }
    return null;
}

/// Lowercase text with each whitespace run replaced by one space.
fn normText(a: Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var space = false;
    for (trim(s)) |c| {
        if (std.ascii.isWhitespace(c)) {
            space = true;
            continue;
        }
        if (space) try out.append(a, ' ');
        space = false;
        try out.append(a, std.ascii.toLower(c));
    }
    return out.toOwnedSlice(a);
}

fn anthropicText(t: []const u8) bool {
    for ([_][]const u8{ "use claude code", "uses claude code" }) |p| {
        if (phraseEnd(t, 0, p, false, true)) |end| {
            if (phraseEnd(t, end, "provider", true, false) != null) return true;
        }
    }
    if (phraseEnd(t, 0, "claude agent sdk", false, false)) |end| {
        if (std.mem.indexOfPos(u8, t, end, "provider") != null) return true;
    }
    for ([_][]const u8{ "anthropic provider", "anthropic model provider", "anthropic oauth bridge", "anthropic oauth login", "anthropic oauth provider", "claude pro/max oauth" }) |p| {
        if (std.mem.indexOf(u8, t, p) != null) return true;
    }
    return false;
}

fn tuiOverlayHint(t: []const u8) bool {
    for (tui_overlay_phrases) |p| if (phraseEnd(t, 0, p, true, true) != null) return true;
    return false;
}

fn isNativeAddonDep(name_lower: []const u8) bool {
    for (native_addon_prefixes) |p| if (std.mem.startsWith(u8, name_lower, p)) return true;
    return false;
}

fn isTuiDep(name_lower: []const u8) bool {
    for (tui_deps) |p| if (std.mem.eql(u8, name_lower, p)) return true;
    return false;
}

/// `\bname\s*\(` on source text (case-sensitive).
fn hasCall(src: []const u8, name: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, src, from, name)) |i| {
        from = i + 1;
        if (i > 0 and isWordChar(src[i - 1])) continue;
        var j = i + name.len;
        while (j < src.len and std.ascii.isWhitespace(src[j])) j += 1;
        if (j < src.len and src[j] == '(') return true;
    }
    return false;
}

fn isQuote(c: u8) bool {
    return c == '"' or c == '\'' or c == '\x60';
}

/// `registerProvider("…anthropic…")` or `registerProvider("…claude…")`. `low` is lowercase.
fn registersAnthropicProvider(low: []const u8) bool {
    const key = "registerprovider";
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, low, from, key)) |i| {
        from = i + 1;
        var j = i + key.len;
        while (j < low.len and std.ascii.isWhitespace(low[j])) j += 1;
        if (j >= low.len or low[j] != '(') continue;
        j += 1;
        while (j < low.len and std.ascii.isWhitespace(low[j])) j += 1;
        if (j >= low.len or !isQuote(low[j])) continue;
        j += 1;
        const start = j;
        while (j < low.len and !isQuote(low[j])) j += 1;
        if (j >= low.len) continue;
        const lit = low[start..j];
        if (std.mem.indexOf(u8, lit, "anthropic") != null or std.mem.indexOf(u8, lit, "claude") != null) return true;
    }
    return false;
}

// ── npm metadata ────────────────────────────────────────────────────────────

pub fn currentNpmOs() []const u8 {
    if (host_os_override.len > 0) return host_os_override;
    return switch (builtin.os.tag) {
        .windows => "win32",
        .macos => "darwin",
        else => @tagName(builtin.os.tag),
    };
}

pub fn currentNpmCpu() []const u8 {
    if (host_cpu_override.len > 0) return host_cpu_override;
    return switch (builtin.cpu.arch) {
        .x86_64 => "x64",
        .x86 => "ia32",
        .aarch64 => "arm64",
        else => @tagName(builtin.cpu.arch),
    };
}

/// npm `os` / `cpu` lists, including `!name` exclusions.
fn matchesPlatformList(allowed: []const []const u8, current: []const u8) bool {
    if (allowed.len == 0) return true;
    var positives: usize = 0;
    for (allowed) |raw| {
        const tok = trim(raw);
        if (tok.len == 0) continue;
        if (tok[0] == '!') {
            if (std.ascii.eqlIgnoreCase(trim(tok[1..]), current)) return false;
            continue;
        }
        positives += 1;
    }
    if (positives == 0) return true;
    for (allowed) |raw| {
        const tok = trim(raw);
        if (tok.len > 0 and tok[0] != '!' and std.ascii.eqlIgnoreCase(tok, current)) return true;
    }
    return false;
}

const Packument = struct {
    name: []const u8 = "",
    version: []const u8 = "",
    description: []const u8 = "",
    license: []const u8 = "",
    author: []const u8 = "",
    homepage: []const u8 = "",
    repository: []const u8 = "",
    keywords: []const []const u8 = &.{},
    os: []const []const u8 = &.{},
    cpu: []const []const u8 = &.{},
    node: []const u8 = "",
    scripts: ?std.json.ObjectMap = null,
    deps: ?std.json.ObjectMap = null,
    peer_deps: ?std.json.ObjectMap = null,
    has_pi: bool = false,
    pi_extensions: usize = 0,
    pi_skills: []const []const u8 = &.{},
    pi_prompts: usize = 0,
    pi_themes: usize = 0,
    unpacked_size: i64 = 0,
};

fn jStr(o: std.json.ObjectMap, key: []const u8) []const u8 {
    const v = o.get(key) orelse return "";
    return if (v == .string) trim(v.string) else "";
}

fn jObj(o: std.json.ObjectMap, key: []const u8) ?std.json.ObjectMap {
    const v = o.get(key) orelse return null;
    return if (v == .object) v.object else null;
}

fn jInt(o: std.json.ObjectMap, key: []const u8) i64 {
    const v = o.get(key) orelse return 0;
    return switch (v) {
        .integer => |i| i,
        .float => |f| @intFromFloat(f),
        else => 0,
    };
}

fn jStrList(a: Allocator, o: std.json.ObjectMap, key: []const u8) ![]const []const u8 {
    const v = o.get(key) orelse return &.{};
    if (v != .array) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (v.array.items) |it| if (it == .string) try out.append(a, it.string);
    return out.toOwnedSlice(a);
}

fn jArrayLen(o: std.json.ObjectMap, key: []const u8) usize {
    const v = o.get(key) orelse return 0;
    return if (v == .array) v.array.items.len else 0;
}

/// A string, or an object with a string field `field`.
fn jStrOrField(o: std.json.ObjectMap, key: []const u8, field: []const u8) []const u8 {
    const v = o.get(key) orelse return "";
    return switch (v) {
        .string => |s| trim(s),
        .object => |obj| jStr(obj, field),
        else => "",
    };
}

fn parsePackument(a: Allocator, raw: []const u8) !Packument {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{}) catch return error.InvalidRegistryResponse;
    if (parsed != .object) return error.InvalidRegistryResponse;
    const o = parsed.object;
    var doc: Packument = .{
        .name = jStr(o, "name"),
        .version = jStr(o, "version"),
        .description = jStr(o, "description"),
        .license = jStrOrField(o, "license", "type"),
        .author = jStrOrField(o, "author", "name"),
        .homepage = try cleanExternalRepoUrl(a, jStr(o, "homepage")),
        .repository = try cleanExternalRepoUrl(a, jStrOrField(o, "repository", "url")),
        .keywords = try jStrList(a, o, "keywords"),
        .os = try jStrList(a, o, "os"),
        .cpu = try jStrList(a, o, "cpu"),
        .scripts = jObj(o, "scripts"),
        .deps = jObj(o, "dependencies"),
        .peer_deps = jObj(o, "peerDependencies"),
    };
    if (jObj(o, "engines")) |eng| doc.node = jStr(eng, "node");
    if (jObj(o, "pi")) |pi| {
        doc.has_pi = true;
        doc.pi_extensions = jArrayLen(pi, "extensions");
        doc.pi_skills = try jStrList(a, pi, "skills");
        doc.pi_prompts = jArrayLen(pi, "prompts");
        doc.pi_themes = jArrayLen(pi, "themes");
    }
    if (jObj(o, "dist")) |dist| doc.unpacked_size = jInt(dist, "unpackedSize");
    return doc;
}

/// Turns npm repository / homepage values into a browsable https URL ("" when unknown).
pub fn cleanExternalRepoUrl(a: Allocator, raw: []const u8) ![]const u8 {
    var s = trim(raw);
    if (s.len == 0) return "";
    if (std.mem.startsWith(u8, s, "git+")) s = s[4..];
    var owned: []const u8 = s;
    if (std.mem.startsWith(u8, s, "git@github.com:")) {
        owned = try std.fmt.allocPrint(a, "https://github.com/{s}", .{s["git@github.com:".len..]});
    } else if (std.mem.startsWith(u8, s, "git://")) {
        owned = try std.fmt.allocPrint(a, "https://{s}", .{s["git://".len..]});
    } else if (std.mem.startsWith(u8, s, "ssh://git@github.com/")) {
        owned = try std.fmt.allocPrint(a, "https://github.com/{s}", .{s["ssh://git@github.com/".len..]});
    }
    if (std.mem.endsWith(u8, owned, ".git")) owned = owned[0 .. owned.len - 4];
    if (std.mem.startsWith(u8, owned, "http://") or std.mem.startsWith(u8, owned, "https://")) return owned;
    if (owned.len >= 7 and std.ascii.eqlIgnoreCase(owned[0..7], "github:")) {
        return std.fmt.allocPrint(a, "https://github.com/{s}", .{std.mem.trimStart(u8, owned[7..], "/")});
    }
    return "";
}

/// Sorted unique dependency names (dependencies + peerDependencies) that `pred` accepts.
fn depsMatching(a: Allocator, doc: Packument, comptime pred: fn ([]const u8) bool) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for ([_]?std.json.ObjectMap{ doc.deps, doc.peer_deps }) |m_opt| {
        const m = m_opt orelse continue;
        for (m.keys()) |k| {
            const low = try std.ascii.allocLowerString(a, k);
            if (!pred(low)) continue;
            var dup = false;
            for (out.items) |x| if (std.mem.eql(u8, x, k)) {
                dup = true;
            };
            if (!dup) try out.append(a, k);
        }
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    return out.toOwnedSlice(a);
}

fn hasDep(doc: Packument, name: []const u8) bool {
    if (doc.deps) |m| if (m.get(name) != null) return true;
    if (doc.peer_deps) |m| if (m.get(name) != null) return true;
    return false;
}

fn isAnthropicOnly(a: Allocator, name: []const u8, desc: []const u8, keywords: []const []const u8, doc: ?Packument) !bool {
    if (tokenMatch(try std.ascii.allocLowerString(a, name), &anthropic_pkg)) return true;
    if (anthropicText(try normText(a, desc))) return true;
    if (doc) |d| if (hasDep(d, "@anthropic-ai/claude-agent-sdk")) return true;
    // Keywords that name the Claude SDK without a multi-agent marker.
    var claude_sdk = false;
    var multi_agent = false;
    for (keywords) |kw| {
        const low = try std.ascii.allocLowerString(a, trim(kw));
        if (std.mem.eql(u8, low, "claude-agent-sdk") or std.mem.eql(u8, low, "anthropic-oauth")) claude_sdk = true;
        if (std.mem.eql(u8, low, "codex") or std.mem.eql(u8, low, "openai") or std.mem.eql(u8, low, "cursor") or std.mem.eql(u8, low, "opencode")) multi_agent = true;
    }
    return claude_sdk and !multi_agent;
}

fn fmtList(a: Allocator, list: []const []const u8) ![]u8 {
    const joined = try std.mem.join(a, " ", list);
    return std.fmt.allocPrint(a, "[{s}]", .{joined});
}

fn analyzePackument(a: Allocator, doc: Packument) !Report {
    var acc: Acc = .{ .a = a };
    var caps: std.ArrayList([]const u8) = .empty;

    // 1. OS and CPU.
    const cur_os = currentNpmOs();
    if (doc.os.len > 0 and !matchesPlatformList(doc.os, cur_os)) {
        acc.hard = true;
        const list = try fmtList(a, doc.os);
        try acc.add(.{
            .code = T.os_mismatch.code,
            .severity = T.os_mismatch.severity,
            .title = try std.fmt.allocPrint(a, T.os_mismatch.title, .{cur_os}),
            .title_zh = try std.fmt.allocPrint(a, T.os_mismatch.title_zh, .{cur_os}),
            .detail = try std.fmt.allocPrint(a, T.os_mismatch.detail, .{ list, cur_os }),
            .detail_zh = try std.fmt.allocPrint(a, T.os_mismatch.detail_zh, .{ list, cur_os }),
        });
    }
    const cur_cpu = currentNpmCpu();
    if (doc.cpu.len > 0 and !matchesPlatformList(doc.cpu, cur_cpu)) {
        acc.hard = true;
        const list = try fmtList(a, doc.cpu);
        try acc.add(.{
            .code = T.cpu_mismatch.code,
            .severity = T.cpu_mismatch.severity,
            .title = try std.fmt.allocPrint(a, T.cpu_mismatch.title, .{cur_cpu}),
            .title_zh = try std.fmt.allocPrint(a, T.cpu_mismatch.title_zh, .{cur_cpu}),
            .detail = try std.fmt.allocPrint(a, T.cpu_mismatch.detail, .{ list, cur_cpu }),
            .detail_zh = try std.fmt.allocPrint(a, T.cpu_mismatch.detail_zh, .{ list, cur_cpu }),
        });
    }

    // 2. Policy: no Anthropic-only provider bridges.
    if (try isAnthropicOnly(a, doc.name, doc.description, doc.keywords, doc)) {
        acc.hard = true;
        try acc.add(T.pkg_anthropic);
    }

    // 3. Pi manifest capabilities.
    var has_pi_keyword = false;
    for (doc.keywords) |kw| if (std.ascii.eqlIgnoreCase(trim(kw), "pi-package")) {
        has_pi_keyword = true;
    };
    const has_ext = doc.pi_extensions > 0;
    const has_skills = doc.pi_skills.len > 0;
    const has_prompts = doc.pi_prompts > 0;
    const has_themes = doc.pi_themes > 0;
    if (has_ext) try caps.append(a, "extensions");
    if (has_skills) try caps.append(a, "skills");
    if (has_prompts) try caps.append(a, "prompts");
    if (has_themes) try caps.append(a, "themes");
    if (!doc.has_pi and !has_pi_keyword) try acc.add(T.no_pi_manifest);

    // 4. Themes and TUI dependencies.
    if (has_themes and !has_ext and !has_skills and !has_prompts) {
        try acc.add(T.pkg_themes_only);
    } else if (has_themes) {
        try acc.add(T.themes_ignored);
    }
    const tui = try depsMatching(a, doc, isTuiDep);
    if (tui.len > 0) {
        const joined = try std.mem.join(a, ", ", tui);
        try acc.add(.{
            .code = T.tui_dependency.code,
            .severity = T.tui_dependency.severity,
            .title = try std.fmt.allocPrint(a, T.tui_dependency.title, .{joined}),
            .title_zh = try std.fmt.allocPrint(a, T.tui_dependency.title_zh, .{joined}),
            .detail = T.tui_dependency.detail,
            .detail_zh = T.tui_dependency.detail_zh,
        });
    } else if (tuiOverlayHint(try normText(a, doc.description)) and !has_skills) {
        try acc.add(T.pkg_chrome_partial);
    }

    // 5. Overlap with the built-in MCP bridge.
    const low_name = try std.ascii.allocLowerString(a, doc.name);
    const low_desc = try std.ascii.allocLowerString(a, doc.description);
    if (tokenMatch(low_name, &mcp_overlap_pkg) or std.mem.indexOf(u8, low_desc, "mcp (model context protocol) adapter") != null) {
        try acc.add(T.pkg_mcp_overlap);
    }

    // 6. Lifecycle scripts and native addons.
    var has_postinstall = false;
    if (doc.scripts) |scripts| {
        for ([_][]const u8{ "preinstall", "install", "postinstall" }) |name| {
            const v = scripts.get(name) orelse continue;
            if (v == .string and trim(v.string).len > 0) has_postinstall = true;
        }
    }
    if (has_postinstall) try acc.add(T.postinstall);
    const native = try depsMatching(a, doc, isNativeAddonDep);
    if (native.len > 0) {
        const joined = try std.mem.join(a, ", ", native);
        try acc.add(.{
            .code = T.native_addon.code,
            .severity = T.native_addon.severity,
            .title = try std.fmt.allocPrint(a, T.native_addon.title, .{joined}),
            .title_zh = try std.fmt.allocPrint(a, T.native_addon.title_zh, .{joined}),
            .detail = try std.fmt.allocPrint(a, T.native_addon.detail, .{ cur_os, cur_cpu }),
            .detail_zh = try std.fmt.allocPrint(a, T.native_addon.detail_zh, .{ cur_os, cur_cpu }),
        });
    }

    // 7. Skills also work for the other agents.
    if (has_skills) try acc.add(T.cross_agent_skills);

    return acc.finish(try caps.toOwnedSlice(a), doc.os, doc.node, has_postinstall, true);
}

/// A fast check from npm search metadata only, so each marketplace card has a badge.
fn assessMarketMetadata(a: Allocator, name_raw: []const u8, desc_raw: []const u8, keywords: []const []const u8) !Report {
    var acc: Acc = .{ .a = a };
    var caps: std.ArrayList([]const u8) = .empty;
    const name = trim(name_raw);
    const desc = trim(desc_raw);
    if (try isAnthropicOnly(a, name, desc, keywords, null)) {
        acc.hard = true;
        try acc.add(T.meta_anthropic);
    }
    const low_name = try std.ascii.allocLowerString(a, name);
    const low_desc = try std.ascii.allocLowerString(a, desc);
    if (tokenMatch(low_name, &mcp_overlap_pkg) or std.mem.indexOf(u8, low_desc, "mcp (model context protocol) adapter") != null) {
        try acc.add(T.meta_mcp_overlap);
    }
    var skill_hint = std.mem.indexOf(u8, low_name, "skill") != null or
        std.mem.indexOf(u8, low_desc, "skill") != null or
        std.mem.indexOf(u8, low_desc, "guidance") != null or
        std.mem.indexOf(u8, low_desc, "best practices") != null;
    for (keywords) |kw| {
        const lk = try std.ascii.allocLowerString(a, trim(kw));
        if (std.mem.eql(u8, lk, "skills") or std.mem.eql(u8, lk, "skill") or std.mem.eql(u8, lk, "agent-skills")) skill_hint = true;
    }
    if (skill_hint) try caps.append(a, "skills");
    if (tokenMatch(low_name, &pure_theme_pkg) and !skill_hint) {
        try acc.add(T.meta_themes_only);
    } else if (tuiOverlayHint(try normText(a, desc)) or std.mem.indexOf(u8, low_name, "tui") != null or
        std.mem.indexOf(u8, low_name, "statusline") != null or std.mem.indexOf(u8, low_name, "glimpseui") != null)
    {
        try acc.add(T.meta_chrome_partial);
    }
    return acc.finish(try caps.toOwnedSlice(a), &.{}, "", false, false);
}

// ── Local static inspection ─────────────────────────────────────────────────

fn isPiSourceFile(name: []const u8) bool {
    const e = std.fs.path.extension(name);
    for ([_][]const u8{ ".ts", ".tsx", ".js", ".mjs", ".cjs" }) |x| if (std.ascii.eqlIgnoreCase(e, x)) return true;
    return false;
}

fn dirHasFileWithExt(a: Allocator, dir_path: []const u8, ext_name: []const u8) bool {
    const io = getIo();
    var d = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return false;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind == .directory) continue;
        if (std.ascii.eqlIgnoreCase(std.fs.path.extension(e.name), ext_name)) return true;
    }
    _ = a;
    return false;
}

fn collectSourceFiles(a: Allocator, root: []const u8, out: *std.ArrayList([]const u8)) !void {
    const io = getIo();
    var d = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return;
    defer d.close(io);
    var walker = try d.walk(a);
    defer walker.deinit();
    while (walker.next(io) catch null) |e| {
        if (out.items.len >= max_scan_files) return;
        if (e.kind == .directory) {
            const n = std.ascii.allocLowerString(a, e.basename) catch continue;
            for ([_][]const u8{ "node_modules", ".git", "test", "tests", "__tests__", "docs", "examples" }) |skip| {
                if (std.mem.eql(u8, n, skip)) {
                    walker.leave(io);
                    break;
                }
            }
            continue;
        }
        if (!isPiSourceFile(e.basename)) continue;
        try out.append(a, try std.fs.path.join(a, &.{ root, e.path }));
    }
}

/// Static manifest and JS/TS API inspection of a local Pi extension file or directory.
/// Returns null when `path` is not a Pi extension.
pub fn analyzeLocal(a: Allocator, path_raw: []const u8) !?Report {
    const io = getIo();
    const clean = trim(path_raw);
    if (clean.len == 0) return null;
    var acc: Acc = .{ .a = a };
    var caps = std.StringArrayHashMapUnmanaged(void).empty;
    var required_os: []const []const u8 = &.{};
    var required_node: []const u8 = "";
    var has_postinstall = false;
    var files: std.ArrayList([]const u8) = .empty;

    if (!ext.isDirPath(io, clean)) {
        if (!ext.isFilePath(io, clean) or !ext.isPiExtensionFile(clean)) return null;
        try caps.put(a, "extensions", {});
        try files.append(a, clean);
    } else {
        const pkg_path = try std.fs.path.join(a, &.{ clean, "package.json" });
        if (ext.readFileOpt(a, pkg_path, max_body_bytes)) |raw| {
            if (parsePackument(a, raw)) |doc| {
                const base = try analyzePackument(a, doc);
                acc.hard = base.hard_blocked;
                required_os = base.required_os;
                required_node = base.required_node;
                has_postinstall = base.has_postinstall;
                for (base.capabilities) |c| try caps.put(a, c, {});
                // The disk shows the real folders, so a missing manifest is not an issue here.
                for (base.issues) |is| if (!std.mem.eql(u8, is.code, "no_pi_manifest")) try acc.add(is);
                for (doc.pi_skills) |rel| {
                    const p = try std.fs.path.join(a, &.{ clean, trim(rel) });
                    if (ext.isDirPath(io, p)) try caps.put(a, "skills", {});
                }
            } else |_| {}
        }
        const ext_dir = try std.fs.path.join(a, &.{ clean, "extensions" });
        if (ext.isDirPath(io, ext_dir)) try caps.put(a, "extensions", {});
        for ([_][]const u8{ "index.ts", "index.js", "index.mjs" }) |idx| {
            if (ext.isFilePath(io, try std.fs.path.join(a, &.{ clean, idx }))) try caps.put(a, "extensions", {});
        }
        if (dirHasFileWithExt(a, try std.fs.path.join(a, &.{ clean, "prompts" }), ".md")) try caps.put(a, "prompts", {});
        if (dirHasFileWithExt(a, try std.fs.path.join(a, &.{ clean, "themes" }), ".json")) try caps.put(a, "themes", {});
        const skills = ext.scanSkillRoot(a, try std.fs.path.join(a, &.{ clean, "skills" }), "kephal") catch &.{};
        if (skills.len > 0) try caps.put(a, "skills", {});
        try collectSourceFiles(a, clean, &files);
    }

    var uses = struct {
        tools: bool = false,
        commands: bool = false,
        hooks: bool = false,
        dialogs: bool = false,
        notify: bool = false,
        custom_tui: bool = false,
        chrome_tui: bool = false,
        shortcuts: bool = false,
        raw_tty: bool = false,
        anthropic: bool = false,
    }{};
    for (files.items) |fpath| {
        const src = ext.readFileOpt(a, fpath, max_scan_file_bytes) orelse continue;
        if (hasCall(src, "registerTool")) uses.tools = true;
        if (hasCall(src, "registerCommand")) uses.commands = true;
        if (hasCall(src, "pi.on")) uses.hooks = true;
        for ([_][]const u8{ "ui.confirm", "ui.select", "ui.input", "ui.editor" }) |n| if (hasCall(src, n)) {
            uses.dialogs = true;
        };
        if (hasCall(src, "ui.notify")) uses.notify = true;
        if (hasCall(src, "ui.custom")) uses.custom_tui = true;
        for ([_][]const u8{ "ui.setWidget", "ui.setStatus", "ui.setFooter", "ui.setHeader", "ui.setEditorComponent", "ui.setTheme", "ui.setWorkingMessage" }) |n| if (hasCall(src, n)) {
            uses.chrome_tui = true;
        };
        if (hasCall(src, "registerShortcut")) uses.shortcuts = true;
        if (hasCall(src, "setRawMode")) uses.raw_tty = true;
        if (registersAnthropicProvider(try std.ascii.allocLowerString(a, src)) or std.mem.indexOf(u8, src, "@anthropic-ai/claude-agent-sdk") != null) uses.anthropic = true;
    }
    if (uses.tools) try caps.put(a, "tools", {});
    if (uses.commands) try caps.put(a, "commands", {});
    if (uses.hooks) try caps.put(a, "hooks", {});
    if (uses.dialogs) try caps.put(a, "dialogs", {});
    if (uses.notify) try caps.put(a, "notify", {});

    if (uses.anthropic) {
        acc.hard = true;
        try acc.add(T.src_anthropic);
    }
    if (uses.raw_tty) try acc.add(T.raw_tty);
    if (uses.custom_tui) {
        var is = T.custom_overlay;
        if (!uses.tools and !uses.commands and !uses.hooks and !caps.contains("skills") and !caps.contains("prompts")) is.severity = "error";
        try acc.add(is);
    }
    if (uses.chrome_tui) try acc.add(T.chrome_ignored);
    if (uses.shortcuts) try acc.add(T.shortcuts_ignored);
    if (caps.contains("themes") and !caps.contains("extensions") and !caps.contains("skills") and !caps.contains("prompts")) {
        try acc.add(T.src_themes_only);
    }

    var ordered: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "extensions", "tools", "commands", "hooks", "dialogs", "notify", "skills", "prompts", "themes" }) |k| {
        if (caps.contains(k)) try ordered.append(a, k);
    }
    return try acc.finish(try ordered.toOwnedSlice(a), required_os, required_node, has_postinstall, true);
}

// ── Sources ─────────────────────────────────────────────────────────────────

fn startsWithIgnoreCase(s: []const u8, prefix: []const u8) bool {
    return s.len >= prefix.len and std.ascii.eqlIgnoreCase(s[0..prefix.len], prefix);
}

/// `npm:…`, `git:…`, `https://…`, `http://…`, `ssh://…` or `git@…`.
pub fn isRemoteSource(source: []const u8) bool {
    const s = trim(source);
    for ([_][]const u8{ "npm:", "git:", "https://", "http://", "ssh://", "git@" }) |p| if (startsWithIgnoreCase(s, p)) return true;
    return false;
}

/// The npm package name of `npm:@scope/pkg@1.0.0` ("" for other sources).
pub fn npmPackageName(source: []const u8) []const u8 {
    const s = trim(source);
    if (!startsWithIgnoreCase(s, "npm:")) return "";
    const spec = trim(s[4..]);
    if (spec.len == 0) return "";
    if (spec[0] == '@') {
        const slash = std.mem.indexOfScalar(u8, spec, '/') orelse return spec;
        if (std.mem.indexOfScalar(u8, spec[slash + 1 ..], '@')) |at| return spec[0 .. slash + 1 + at];
        return spec;
    }
    if (std.mem.indexOfScalar(u8, spec, '@')) |at| if (at > 0) return spec[0..at];
    return spec;
}

/// `name` or `@scope/name` without a path, drive letter, or file extension.
fn looksLikeBareNpmName(src_raw: []const u8) bool {
    const s = trim(src_raw);
    if (s.len == 0 or isRemoteSource(s)) return false;
    if (s[0] == '.' or s[0] == '/' or s[0] == '~') return false;
    if (s.len >= 2 and s[1] == ':') return false;
    if (std.mem.indexOfAny(u8, s, "\\ \t") != null) return false;
    if (ext.isPiExtensionFile(s)) return false;
    if (s[0] == '@') return std.mem.count(u8, s, "/") == 1;
    return std.mem.indexOfScalar(u8, s, '/') == null;
}

pub const GitPath = struct { host: []const u8, repo: []const u8 };

/// Host and repository path of a git source, as Pi stores it under `<store>/git/<host>/<path>`.
pub fn gitHostPath(a: Allocator, source: []const u8) !?GitPath {
    var s: []const u8 = trim(source);
    if (startsWithIgnoreCase(s, "git:")) {
        s = trim(s[4..]);
    } else if (!(startsWithIgnoreCase(s, "https://") or startsWithIgnoreCase(s, "http://") or startsWithIgnoreCase(s, "ssh://") or startsWithIgnoreCase(s, "git@"))) {
        return null;
    }
    if (startsWithIgnoreCase(s, "git@")) {
        const rest = s[4..];
        if (std.mem.indexOfScalar(u8, rest, ':')) |colon| {
            s = try std.fmt.allocPrint(a, "https://{s}/{s}", .{ rest[0..colon], std.mem.trimStart(u8, rest[colon + 1 ..], "/") });
        }
    }
    if (std.mem.indexOf(u8, s, "://") == null) s = try std.fmt.allocPrint(a, "https://{s}", .{s});
    const uri = std.Uri.parse(s) catch return null;
    const host_c = uri.host orelse return null;
    const host = try host_c.toRawMaybeAlloc(a);
    var p: []const u8 = std.mem.trim(u8, try uri.path.toRawMaybeAlloc(a), "/");
    if (std.mem.indexOfScalar(u8, p, '@')) |at| if (at > 0) {
        p = p[0..at];
    };
    if (std.mem.endsWith(u8, p, ".git")) p = p[0 .. p.len - 4];
    if (host.len == 0 or p.len == 0 or std.mem.indexOf(u8, p, "..") != null) return null;
    return .{ .host = host, .repo = p };
}

/// A comparable key for a source: `npm:<name>`, `git:<host>/<path>` or the lowercase text.
pub fn sourceKey(a: Allocator, source: []const u8) ![]const u8 {
    const s = trim(source);
    if (s.len == 0) return "";
    const pkg = npmPackageName(s);
    if (pkg.len > 0) return std.fmt.allocPrint(a, "npm:{s}", .{try std.ascii.allocLowerString(a, pkg)});
    if (try gitHostPath(a, s)) |g| return std.ascii.allocLowerString(a, try std.fmt.allocPrint(a, "git:{s}/{s}", .{ g.host, g.repo }));
    return std.ascii.allocLowerString(a, s);
}

fn managedKey(a: Allocator, id: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "managed-plugin:{s}", .{try std.ascii.allocLowerString(a, trim(id))});
}

// ── Registry access ─────────────────────────────────────────────────────────

const Cache = struct {
    mu: std.Io.Mutex = .init,
    map: std.StringHashMapUnmanaged(Entry) = .empty,

    const Entry = struct { body: []u8, at_ms: i64 };
    const ca = std.heap.page_allocator;

    fn get(self: *Cache, a: Allocator, key: []const u8) ?[]u8 {
        const io = getIo();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const e = self.map.get(key) orelse return null;
        if (nowMs() - e.at_ms > cache_ttl_ms) return null;
        return a.dupe(u8, e.body) catch null;
    }

    fn put(self: *Cache, key: []const u8, body: []const u8) void {
        const io = getIo();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const body_copy = ca.dupe(u8, body) catch return;
        if (self.map.getPtr(key)) |e| {
            ca.free(e.body);
            e.* = .{ .body = body_copy, .at_ms = nowMs() };
            return;
        }
        const key_copy = ca.dupe(u8, key) catch {
            ca.free(body_copy);
            return;
        };
        self.map.put(ca, key_copy, .{ .body = body_copy, .at_ms = nowMs() }) catch {
            ca.free(body_copy);
            ca.free(key_copy);
        };
    }

    fn clear(self: *Cache) void {
        const io = getIo();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        var it = self.map.iterator();
        while (it.next()) |e| {
            ca.free(e.key_ptr.*);
            ca.free(e.value_ptr.body);
        }
        self.map.clearAndFree(ca);
    }
};
var cache: Cache = .{};

fn nowMs() i64 {
    return std.Io.Clock.awake.now(getIo()).toMilliseconds();
}

/// Drops cached registry answers (tests and forced refreshes).
pub fn clearCache() void {
    cache.clear();
}

const Fetched = struct { status: u16, body: []u8 };

fn httpGet(a: Allocator, url: []const u8) !Fetched {
    const resp = try http.fetch(a, .{
        .url = url,
        .headers = &.{
            .{ .name = "Accept", .value = "application/json" },
            .{ .name = "User-Agent", .value = user_agent },
        },
        .timeout_ms = 10_000,
        .max_body_bytes = max_body_bytes,
    });
    a.free(resp.headers);
    return .{ .status = resp.status, .body = resp.body };
}

fn appendPathEscaped(a: Allocator, out: *std.ArrayList(u8), seg: []const u8) !void {
    for (seg) |c| {
        if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-._~@:+$&,;=!*'()", c) != null) {
            try out.append(a, c);
        } else {
            try out.print(a, "%{X:0>2}", .{c});
        }
    }
}

fn appendQueryEscaped(a: Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~') {
            try out.append(a, c);
        } else if (c == ' ') {
            try out.append(a, '+');
        } else {
            try out.print(a, "%{X:0>2}", .{c});
        }
    }
}

fn fetchPackument(a: Allocator, name_raw: []const u8) !Packument {
    const name = trim(name_raw);
    if (name.len == 0) return error.InvalidParams;
    var url: std.ArrayList(u8) = .empty;
    try url.appendSlice(a, std.mem.trimEnd(u8, endpoints.npm_registry, "/"));
    var it = std.mem.splitScalar(u8, name, '/');
    while (it.next()) |seg| {
        try url.append(a, '/');
        try appendPathEscaped(a, &url, seg);
    }
    try url.appendSlice(a, "/latest");
    if (cache.get(a, url.items)) |body| return parsePackument(a, body);
    const res = try httpGet(a, url.items);
    if (res.status == 404) return error.NotFound;
    if (res.status < 200 or res.status >= 300) return error.RegistryUnavailable;
    const doc = try parsePackument(a, res.body);
    cache.put(url.items, res.body);
    return doc;
}

fn fetchGitHubPackage(a: Allocator, repo_path: []const u8) !?Packument {
    var parts = std.mem.splitScalar(u8, std.mem.trim(u8, repo_path, "/"), '/');
    const owner = parts.next() orelse return null;
    const repo = parts.next() orelse return null;
    if (owner.len == 0 or repo.len == 0) return null;
    for ([_][]const u8{ "HEAD", "main", "master" }) |ref| {
        const url = try std.fmt.allocPrint(a, "{s}/{s}/{s}/{s}/package.json", .{ std.mem.trimEnd(u8, endpoints.github_raw, "/"), owner, repo, ref });
        const res = httpGet(a, url) catch continue;
        if (res.status != 200) continue;
        return parsePackument(a, res.body) catch continue;
    }
    return null;
}

// ── extensions.pi_market.search ─────────────────────────────────────────────

pub const SearchParams = struct {
    query: []const u8 = "",
    category: []const u8 = "",
    sort: []const u8 = "",
    offset: i64 = 0,
    limit: i64 = 0,
    force: bool = false,
};

const MarketPackage = struct {
    name: []const u8,
    version: []const u8 = "",
    description: []const u8 = "",
    source: []const u8 = "",
    author: []const u8 = "",
    license: []const u8 = "",
    keywords: []const []const u8 = &.{},
    category: []const u8 = "tools",
    monthly_downloads: i64 = 0,
    weekly_downloads: i64 = 0,
    updated_at: []const u8 = "",
    npm_url: []const u8 = "",
    repository_url: []const u8 = "",
    homepage_url: []const u8 = "",
    installed: bool = false,
    installed_key: []const u8 = "",
    installed_version: []const u8 = "",
    update_available: bool = false,
    compat: Report = .{},
};

const SearchResult = struct {
    query: []const u8,
    category: []const u8,
    sort: []const u8,
    total: i64,
    offset: i64,
    has_more: bool,
    packages: []const MarketPackage,
    from_cache: bool,
    refreshed_at: []const u8,
};

fn normalizeCategory(cat: []const u8) []const u8 {
    for ([_][]const u8{ "tools", "skills", "workflow", "ui" }) |c| if (std.ascii.eqlIgnoreCase(trim(cat), c)) return c;
    return "all";
}

fn normalizeSort(sort: []const u8) []const u8 {
    for ([_][]const u8{ "updated", "relevance" }) |c| if (std.ascii.eqlIgnoreCase(trim(sort), c)) return c;
    return "popular";
}

fn classifyCategory(a: Allocator, name: []const u8, desc: []const u8, keywords: []const []const u8) ![]const u8 {
    const bag = try std.ascii.allocLowerString(a, try std.mem.join(a, " ", &.{ name, desc, try std.mem.join(a, " ", keywords) }));
    const has = struct {
        fn any(b: []const u8, words: []const []const u8) bool {
            for (words) |w| if (std.mem.indexOf(u8, b, w) != null) return true;
            return false;
        }
    }.any;
    if (has(bag, &.{ "theme", "statusline", "footer", "widget", "overlay", "webview", "keybinding" })) return "ui";
    if (has(bag, &.{ "skill", "guidance", "best practices", "prompt", "rules", "review" })) return "skills";
    if (has(bag, &.{ "subagent", "workflow", "safety", "hook", "context", "memory", "orchestrat", "plan" })) return "workflow";
    return "tools";
}

fn searchText(a: Allocator, q: []const u8, cat: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "keywords:pi-package");
    const word: []const u8 = if (std.mem.eql(u8, cat, "skills")) "skill" else if (std.mem.eql(u8, cat, "workflow")) "agent" else if (std.mem.eql(u8, cat, "ui")) "ui" else if (std.mem.eql(u8, cat, "tools")) "tool" else "";
    if (word.len > 0) try out.print(a, " {s}", .{word});
    if (q.len > 0) try out.print(a, " {s}", .{q});
    return out.toOwnedSlice(a);
}

fn annotateInstalled(a: Allocator, pkgs: []MarketPackage, installed: []const ext.ManagedPlugin) !void {
    for (pkgs) |*p| {
        const want_src = try sourceKey(a, p.source);
        const want_id = try ext.slugifyAlloc(a, p.name);
        for (installed) |pl| {
            const by_src = want_src.len > 0 and std.mem.eql(u8, try sourceKey(a, pl.source), want_src);
            const by_name = std.ascii.eqlIgnoreCase(trim(pl.name), trim(p.name));
            const by_id = std.ascii.eqlIgnoreCase(pl.id, want_id);
            if (!by_src and !by_name and !by_id) continue;
            p.installed = true;
            p.installed_key = try managedKey(a, pl.id);
            p.installed_version = pl.version;
            p.update_available = pl.version.len > 0 and p.version.len > 0 and !std.mem.eql(u8, pl.version, p.version);
            break;
        }
    }
}

fn rfc3339Alloc(a: Allocator, secs: i64) ![]u8 {
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(secs, 0)) };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        yd.year,              md.month.numeric(),      @as(u32, md.day_index) + 1,
        ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
    });
}

/// Queries the npm registry for Pi packages (`keywords:pi-package`). Each card gets a
/// metadata compatibility report and its local install status. Memory comes from `a`.
pub fn search(a: Allocator, p: SearchParams, installed: []const ext.ManagedPlugin) !SearchResult {
    const q = trim(p.query);
    const cat = normalizeCategory(p.category);
    const sort = normalizeSort(p.sort);
    const offset = @max(p.offset, 0);
    var limit = p.limit;
    if (limit <= 0) limit = page_limit;
    if (limit > 50) limit = 50;

    // url.Values.Encode order: keys sorted.
    var url: std.ArrayList(u8) = .empty;
    try url.print(a, "{s}/-/v1/search?", .{std.mem.trimEnd(u8, endpoints.npm_registry, "/")});
    if (offset > 0) try url.print(a, "from={d}&", .{offset});
    const weights: [3][]const u8 = if (std.mem.eql(u8, sort, "popular"))
        .{ "0.05", "0.85", "0.10" }
    else if (std.mem.eql(u8, sort, "updated"))
        .{ "0.80", "0.15", "0.05" }
    else
        .{ "0.25", "0.40", "0.35" };
    try url.print(a, "maintenance={s}&popularity={s}&quality={s}&size={d}&text=", .{ weights[0], weights[1], weights[2], limit });
    try appendQueryEscaped(a, &url, try searchText(a, q, cat));

    var from_cache = false;
    const body = blk: {
        if (!p.force) if (cache.get(a, url.items)) |b| {
            from_cache = true;
            break :blk b;
        };
        const res = try httpGet(a, url.items);
        if (res.status < 200 or res.status >= 300) {
            std.log.warn("pi market: registry returned HTTP {d}", .{res.status});
            return error.RegistryUnavailable;
        }
        cache.put(url.items, res.body);
        break :blk res.body;
    };

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, body, .{}) catch return error.InvalidRegistryResponse;
    if (parsed != .object) return error.InvalidRegistryResponse;
    const total = jInt(parsed.object, "total");
    var pkgs: std.ArrayList(MarketPackage) = .empty;
    var object_count: usize = 0;
    if (parsed.object.get("objects")) |objs| if (objs == .array) {
        object_count = objs.array.items.len;
        for (objs.array.items) |obj_v| {
            if (obj_v != .object) continue;
            const obj = obj_v.object;
            const pkg = jObj(obj, "package") orelse continue;
            const name = jStr(pkg, "name");
            if (name.len == 0) continue;
            var kws: std.ArrayList([]const u8) = .empty;
            for (try jStrList(a, pkg, "keywords")) |kw| {
                const k = trim(kw);
                if (k.len == 0 or std.ascii.eqlIgnoreCase(k, "pi-package")) continue;
                try kws.append(a, k);
                if (kws.items.len >= 6) break;
            }
            var updated_at = jStr(obj, "updated");
            if (updated_at.len == 0) updated_at = jStr(pkg, "date");
            const links = jObj(pkg, "links");
            var npm_url = if (links) |l| jStr(l, "npm") else "";
            if (npm_url.len == 0) npm_url = try std.fmt.allocPrint(a, "https://www.npmjs.com/package/{s}", .{name});
            const downloads = jObj(obj, "downloads");
            const description = jStr(pkg, "description");
            const publisher = jObj(pkg, "publisher");
            try pkgs.append(a, .{
                .name = name,
                .version = jStr(pkg, "version"),
                .description = description,
                .source = try std.fmt.allocPrint(a, "npm:{s}", .{name}),
                .author = if (publisher) |pb| jStr(pb, "username") else "",
                .license = jStr(pkg, "license"),
                .keywords = kws.items,
                .category = try classifyCategory(a, name, description, kws.items),
                .monthly_downloads = if (downloads) |d| jInt(d, "monthly") else 0,
                .weekly_downloads = if (downloads) |d| jInt(d, "weekly") else 0,
                .updated_at = updated_at,
                .npm_url = npm_url,
                .repository_url = if (links) |l| try cleanExternalRepoUrl(a, jStr(l, "repository")) else "",
                .homepage_url = if (links) |l| try cleanExternalRepoUrl(a, jStr(l, "homepage")) else "",
                .compat = try assessMarketMetadata(a, name, description, kws.items),
            });
        }
    };

    // Stable secondary order when the registry does not rank by relevance.
    if (std.mem.eql(u8, sort, "popular") and q.len == 0) {
        std.mem.sort(MarketPackage, pkgs.items, {}, struct {
            fn lt(_: void, x: MarketPackage, y: MarketPackage) bool {
                return x.monthly_downloads > y.monthly_downloads;
            }
        }.lt);
    } else if (std.mem.eql(u8, sort, "updated")) {
        std.mem.sort(MarketPackage, pkgs.items, {}, struct {
            fn lt(_: void, x: MarketPackage, y: MarketPackage) bool {
                return std.mem.order(u8, x.updated_at, y.updated_at) == .gt;
            }
        }.lt);
    }
    try annotateInstalled(a, pkgs.items, installed);

    const now_s = @divTrunc(std.Io.Clock.real.now(getIo()).toMilliseconds(), 1000);
    return .{
        .query = q,
        .category = cat,
        .sort = sort,
        .total = total,
        .offset = offset,
        .has_more = object_count > 0 and offset + @as(i64, @intCast(object_count)) < total,
        .packages = pkgs.items,
        .from_cache = from_cache,
        .refreshed_at = try rfc3339Alloc(a, now_s),
    };
}

pub fn searchJsonAlloc(out: Allocator, a: Allocator, params_json: []const u8, installed: []const ext.ManagedPlugin) ![]u8 {
    const p = std.json.parseFromSliceLeaky(SearchParams, a, params_json, .{ .ignore_unknown_fields = true }) catch return error.InvalidParams;
    const res = try search(a, p, installed);
    return std.json.Stringify.valueAlloc(out, res, .{});
}

// ── extensions.pi_market.check_compat ───────────────────────────────────────

pub const CheckResult = struct {
    source: []const u8 = "",
    name: []const u8 = "",
    version: []const u8 = "",
    description: []const u8 = "",
    author: []const u8 = "",
    license: []const u8 = "",
    repository_url: []const u8 = "",
    homepage_url: []const u8 = "",
    npm_url: []const u8 = "",
    unpacked_bytes: i64 = 0,
    already_installed: bool = false,
    installed_key: []const u8 = "",
    installed_version: []const u8 = "",
    compat: Report = .{},
};

fn applyInstalled(a: Allocator, res: *CheckResult, installed: []const ext.ManagedPlugin) !void {
    const want_id = try std.ascii.allocLowerString(a, try ext.slugifyAlloc(a, res.name));
    const want_src = try sourceKey(a, res.source);
    for (installed) |pl| {
        const by_src = want_src.len > 0 and std.mem.eql(u8, try sourceKey(a, pl.source), want_src);
        const by_id = res.name.len > 0 and std.ascii.eqlIgnoreCase(pl.id, want_id);
        const by_name = res.name.len > 0 and std.ascii.eqlIgnoreCase(trim(pl.name), trim(res.name));
        if (!by_src and !by_id and !by_name) continue;
        res.already_installed = true;
        res.installed_key = try managedKey(a, pl.id);
        res.installed_version = pl.version;
        return;
    }
}

fn expandHome(a: Allocator, path: []const u8, home: []const u8) ![]const u8 {
    if (path.len >= 2 and path[0] == '~' and (path[1] == '/' or path[1] == '\\') and home.len > 0) {
        return std.fs.path.join(a, &.{ home, path[2..] });
    }
    return path;
}

/// Inspects a Pi source before install: `npm:…`, a bare npm name, a git URL, or a
/// local file or directory. Memory comes from `a`.
pub fn checkCompat(a: Allocator, source: []const u8, home: []const u8, installed: []const ext.ManagedPlugin) !CheckResult {
    const io = getIo();
    const src = trim(source);
    if (src.len == 0 or src[0] == '-') return error.InvalidParams;
    var res: CheckResult = .{ .source = src };

    // 1. npm package.
    var pkg = npmPackageName(src);
    if (pkg.len == 0 and looksLikeBareNpmName(src) and !ext.isDirPath(io, src) and !ext.isFilePath(io, src)) {
        res.source = try std.fmt.allocPrint(a, "npm:{s}", .{src});
        pkg = npmPackageName(res.source);
    }
    if (pkg.len > 0) {
        const doc = try fetchPackument(a, pkg);
        res.name = if (doc.name.len > 0) doc.name else pkg;
        res.version = doc.version;
        res.description = doc.description;
        res.author = doc.author;
        res.license = doc.license;
        res.homepage_url = doc.homepage;
        res.repository_url = doc.repository;
        res.npm_url = try std.fmt.allocPrint(a, "https://www.npmjs.com/package/{s}", .{res.name});
        res.unpacked_bytes = doc.unpacked_size;
        res.compat = try analyzePackument(a, doc);
        try applyInstalled(a, &res, installed);
        return res;
    }

    // 2. Remote git repository.
    if (try gitHostPath(a, src)) |g| {
        res.name = std.fs.path.basename(g.repo);
        if (std.ascii.eqlIgnoreCase(g.host, "github.com")) {
            res.repository_url = try std.fmt.allocPrint(a, "https://github.com/{s}", .{g.repo});
            if (try fetchGitHubPackage(a, g.repo)) |doc| {
                if (doc.name.len > 0) res.name = doc.name;
                res.version = doc.version;
                res.description = doc.description;
                res.author = doc.author;
                res.license = doc.license;
                res.homepage_url = doc.homepage;
                res.compat = try analyzePackument(a, doc);
                try applyInstalled(a, &res, installed);
                return res;
            }
        }
        var issues = try a.alloc(Issue, 1);
        issues[0] = T.git_uninspected;
        res.compat = .{ .level = "unknown", .summary = "Remote Git repo — full static inspection will run after cloning into isolated store", .summary_zh = "远程 Git 仓库 · 克隆到私有隔离目录后将自动执行源码静态兼容检测", .issues = issues };
        try applyInstalled(a, &res, installed);
        return res;
    }

    // 3. Local file or directory.
    const expanded = try expandHome(a, src, home);
    const up = (try ext.inspectPluginPath(a, expanded, "kephal")) orelse return error.InvalidPlugin;
    res.name = up.item.name;
    res.version = up.item.version;
    res.description = up.item.description;
    if (try analyzeLocal(a, up.item.path)) |rep| {
        res.compat = rep;
    } else {
        res.compat = .{ .level = "compatible", .summary = "Local plugin ready for isolated import", .summary_zh = "本地插件可安全导入隔离目录", .inspected = true };
    }
    try applyInstalled(a, &res, installed);
    return res;
}

/// The GUI reads the report fields at the top level; `compat` keeps the Go shape.
const CheckReply = struct {
    level: []const u8,
    hard_blocked: bool,
    summary: []const u8,
    summary_zh: []const u8,
    inspected: bool,
    capabilities: []const []const u8,
    required_os: []const []const u8,
    required_node: []const u8,
    has_postinstall: bool,
    issues: []const Issue,
    source: []const u8,
    name: []const u8,
    version: []const u8,
    description: []const u8,
    author: []const u8,
    license: []const u8,
    repository_url: []const u8,
    homepage_url: []const u8,
    npm_url: []const u8,
    unpacked_bytes: i64,
    already_installed: bool,
    installed_key: []const u8,
    installed_version: []const u8,
    compat: Report,
};

pub fn checkCompatJsonAlloc(out: Allocator, a: Allocator, params_json: []const u8, home: []const u8, installed: []const ext.ManagedPlugin) ![]u8 {
    const P = struct { spec: []const u8 = "", source: []const u8 = "", name: []const u8 = "" };
    const p = std.json.parseFromSliceLeaky(P, a, params_json, .{ .ignore_unknown_fields = true }) catch return error.InvalidParams;
    const src = if (trim(p.spec).len > 0) p.spec else if (trim(p.source).len > 0) p.source else p.name;
    const r = try checkCompat(a, src, home, installed);
    const c = r.compat;
    return std.json.Stringify.valueAlloc(out, CheckReply{
        .level = c.level,
        .hard_blocked = c.hard_blocked,
        .summary = c.summary,
        .summary_zh = c.summary_zh,
        .inspected = c.inspected,
        .capabilities = c.capabilities,
        .required_os = c.required_os,
        .required_node = c.required_node,
        .has_postinstall = c.has_postinstall,
        .issues = c.issues,
        .source = r.source,
        .name = r.name,
        .version = r.version,
        .description = r.description,
        .author = r.author,
        .license = r.license,
        .repository_url = r.repository_url,
        .homepage_url = r.homepage_url,
        .npm_url = r.npm_url,
        .unpacked_bytes = r.unpacked_bytes,
        .already_installed = r.already_installed,
        .installed_key = r.installed_key,
        .installed_version = r.installed_version,
        .compat = c,
    }, .{});
}

/// The first blocking issue as "Title: Detail", for logs.
fn firstBlockMessage(rep: Report) []const u8 {
    for (rep.issues) |is| if (std.mem.eql(u8, is.severity, "error") and is.detail.len > 0) return is.title;
    return if (rep.summary.len > 0) rep.summary else "Pi plugin is incompatible with Kephal";
}

// ── extensions.plugin.install_pi / update_pi ───────────────────────────────

pub const InstallOptions = struct {
    data_dir: []const u8,
    home: []const u8 = "",
    /// The Pi CLI. Empty when no Pi runtime is installed; only remote sources need it.
    pi_exe: []const u8 = "",
};

/// `<data_dir>/extensions/pi-store`: the `--agent-dir` for every Pi package command.
pub fn storeDir(a: Allocator, data_dir: []const u8) ![]const u8 {
    if (trim(data_dir).len == 0 or std.mem.eql(u8, data_dir, ":memory:")) return error.InvalidParams;
    return std.fs.path.join(a, &.{ data_dir, "extensions", "pi-store" });
}

fn isInside(root: []const u8, target: []const u8) bool {
    if (root.len == 0 or target.len <= root.len) return false;
    if (!std.mem.startsWith(u8, target, root)) return false;
    const sep = target[root.len];
    return (sep == '/' or sep == '\\') and std.mem.indexOf(u8, target[root.len..], "..") == null;
}

/// Where Pi placed `source` inside the store ("" when not found).
fn installedDir(a: Allocator, store: []const u8, source: []const u8) ![]const u8 {
    const io = getIo();
    const pkg = npmPackageName(source);
    if (pkg.len > 0) {
        const cand = try std.fs.path.join(a, &.{ store, "npm", "node_modules", pkg });
        if (isInside(store, cand) and ext.isDirPath(io, cand)) return cand;
    }
    if (try gitHostPath(a, source)) |g| {
        const cand = try std.fs.path.join(a, &.{ store, "git", g.host, g.repo });
        if (isInside(store, cand) and ext.isDirPath(io, cand)) return cand;
    }
    return "";
}

fn runPi(a: Allocator, opts: InstallOptions, store: []const u8, sub: []const []const u8) !void {
    if (opts.pi_exe.len == 0) return error.PiExecutableNotFound;
    const io = getIo();
    std.Io.Dir.cwd().createDirPath(io, store) catch {};
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{ opts.pi_exe, "--agent-dir", store });
    try argv.appendSlice(a, sub);
    const out = try proc.run(a, .{
        .argv = argv.items,
        .cwd = store,
        .env = &.{
            .{ .key = "PI_CODING_AGENT_DIR", .val = store },
            .{ .key = "PI_SKIP_VERSION_CHECK", .val = "1" },
            .{ .key = "GIT_TERMINAL_PROMPT", .val = "0" },
        },
        .timeout_ms = pi_timeout_ms,
    });
    if (out.exit_code == 0) return;
    const text = trim(if (trim(out.stderr).len > 0) out.stderr else out.stdout);
    std.log.warn("pi {s} failed (exit {d}{s}): {s}", .{ sub[0], out.exit_code, if (out.timed_out) ", timeout" else "", text[text.len - @min(text.len, 600) ..] });
    return error.PiCommandFailed;
}

fn pluginFromDir(a: Allocator, dir: []const u8, source: []const u8) !ext.ManagedPlugin {
    const up = try ext.inspectPluginPath(a, dir, "kephal");
    var name: []const u8 = std.fs.path.basename(dir);
    var version: []const u8 = "";
    var desc: []const u8 = "";
    var runtimes: []const []const u8 = &.{};
    if (up) |u| {
        if (u.item.name.len > 0) name = u.item.name;
        version = u.item.version;
        desc = u.item.description;
        // Pure Pi extensions only work in Pi. Skills, MCP servers and hooks work everywhere.
        if (u.skills.len == 0 and u.mcps.len == 0 and u.hooks.len == 0) runtimes = &.{"pi"};
    } else {
        runtimes = &.{"pi"};
    }
    const pkg = npmPackageName(source);
    if (pkg.len > 0) name = pkg;
    return .{
        .id = try ext.slugifyAlloc(a, name),
        .name = name,
        .version = version,
        .description = desc,
        .path = dir,
        .source = source,
        .format = "pi",
        .origin = "kephal",
        .enabled = true,
        .runtimes = runtimes,
    };
}

/// Installs a Pi package privately (`pi --agent-dir <store> install <src>`) or reads a
/// local Pi extension, after a compatibility check. Returns the record to save.
pub fn install(a: Allocator, opts: InstallOptions, source: []const u8, installed: []const ext.ManagedPlugin) !ext.ManagedPlugin {
    var src = trim(source);
    if (src.len == 0 or src[0] == '-') return error.InvalidParams;

    // Pre-install guard. Network errors fall through to the install.
    if (checkCompat(a, src, opts.home, installed)) |chk| {
        if (chk.compat.hard_blocked) {
            std.log.warn("pi install blocked for {s}: {s}", .{ src, firstBlockMessage(chk.compat) });
            return error.PiPluginIncompatible;
        }
        if (trim(chk.source).len > 0) src = trim(chk.source);
    } else |err| switch (err) {
        error.InvalidParams, error.InvalidPlugin, error.OutOfMemory => |e| return e,
        else => {},
    }

    if (!isRemoteSource(src)) {
        const expanded = try expandHome(a, src, opts.home);
        const up = (try ext.inspectPluginPath(a, expanded, "kephal")) orelse return error.InvalidPlugin;
        return .{
            .id = up.item.id,
            .name = up.item.name,
            .version = up.item.version,
            .description = up.item.description,
            .path = up.item.path,
            .source = src,
            .format = up.item.format,
            .origin = "kephal",
            .enabled = true,
        };
    }

    const store = try storeDir(a, opts.data_dir);
    try runPi(a, opts, store, &.{ "install", src, "--no-approve" });
    const dir = try installedDir(a, store, src);
    if (dir.len == 0) {
        std.log.warn("pi install: package {s} is not in {s}", .{ src, store });
        return error.PiPackageNotFound;
    }
    const pl = try pluginFromDir(a, dir, src);

    // Post-install static check: a git or local package can hide a blocked provider.
    if (try analyzeLocal(a, dir)) |rep| if (rep.hard_blocked) {
        std.log.warn("pi install removed {s}: {s}", .{ src, firstBlockMessage(rep) });
        remove(a, opts, src, dir);
        return error.PiPluginIncompatible;
    };
    return pl;
}

/// Updates an installed remote Pi package in place. Returns the updated record.
pub fn update(a: Allocator, opts: InstallOptions, target: ext.ManagedPlugin) !ext.ManagedPlugin {
    const src = trim(target.source);
    if (src.len == 0 or !isRemoteSource(src)) return error.InvalidParams;
    const store = try storeDir(a, opts.data_dir);
    try runPi(a, opts, store, &.{ "update", src, "--no-approve" });
    var dir = try installedDir(a, store, src);
    if (dir.len == 0) dir = target.path;
    const fresh = try pluginFromDir(a, dir, src);
    var next = target;
    next.name = fresh.name;
    next.version = fresh.version;
    next.description = fresh.description;
    if (fresh.path.len > 0) next.path = fresh.path;
    return next;
}

/// Removes a package from the private store (`pi remove`, then the directory).
pub fn remove(a: Allocator, opts: InstallOptions, source: []const u8, plugin_path: []const u8) void {
    const store = storeDir(a, opts.data_dir) catch return;
    if (!isInside(store, plugin_path)) return;
    if (isRemoteSource(source)) runPi(a, opts, store, &.{ "remove", trim(source), "--no-approve" }) catch {};
    std.Io.Dir.cwd().deleteTree(getIo(), plugin_path) catch {};
}

/// Finds the managed plugin an update request names: `managed-plugin:<id>`, the id,
/// the source, or the name.
pub fn findManaged(a: Allocator, installed: []const ext.ManagedPlugin, ref_raw: []const u8) !?ext.ManagedPlugin {
    const ref = trim(ref_raw);
    if (ref.len == 0) return null;
    const ref_src = try sourceKey(a, ref);
    for (installed) |pl| {
        if (std.ascii.eqlIgnoreCase(try managedKey(a, pl.id), ref)) return pl;
        if (std.ascii.eqlIgnoreCase(pl.id, ref)) return pl;
        if (pl.source.len > 0 and std.mem.eql(u8, try sourceKey(a, pl.source), ref_src)) return pl;
        if (std.ascii.eqlIgnoreCase(trim(pl.name), ref)) return pl;
    }
    return null;
}

test {
    _ = @import("pi_tests.zig");
}
