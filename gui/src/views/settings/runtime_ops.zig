//! UI lifecycle of a single Agent operation. Never retain RPC slices or login
//! input here. This state outlives the response arena and the settings sheet.
const std = @import("std");
const m = @import("mod.zig");
const g = @import("tabs_general.zig");
const Str = m.Str;
const eq = m.equal;

pub const ids = g.runtime_ids;
pub const names = g.runtime_names;
pub fn index(key: Str) ?usize {
    const canonical = m.fallback(m.protocol.canonicalRuntimeId(key), key);
    for (ids, 0..) |id, i| if (std.ascii.eqlIgnoreCase(id, canonical)) return i;
    return null;
}
pub const Action = enum {
    install,
    upgrade,
    login,
    logout,
    check,

    pub fn installer(action: Action) bool {
        return action == .install or action == .upgrade;
    }
    pub fn auth(action: Action) bool {
        return action == .login or action == .logout;
    }
};
pub const Phase = enum { idle, running, succeeded, failed, cancelled, dismissed };
pub const Request = enum { none, start, cancel, input };

pub const Feedback = struct {
    action: Action = .check,
    phase: Phase = .idle,
    request: Request = .none,
    ticket: u64 = 0,
    provider: ?u64 = null,
    started: f64 = 0,
    submitted: bool = false,
    cancelling: bool = false,
    expanded: bool = false,
    error_buf: [96]u8 = @splat(0),
    error_len: usize = 0,

    pub fn busy(self: *const Feedback) bool {
        return self.phase == .running;
    }

    pub fn begin(self: *Feedback, action: Action, provider: Str, now: f64) void {
        self.* = .{ .action = action, .phase = .running, .started = now, .provider = if (provider.len > 0) m.id(provider) else null };
    }

    pub fn fail(self: *Feedback, raw: Str) void {
        self.phase = .failed;
        self.ticket = 0;
        self.request = .none;
        const value = if (raw.len != 0 and raw.len <= self.error_buf.len and
            std.mem.indexOfAny(u8, raw, " \t\r\n/:?=@") == null) raw else "RequestFailed";
        @memcpy(self.error_buf[0..value.len], value);
        self.error_len = value.len;
    }

    pub fn code(self: *const Feedback) Str {
        return self.error_buf[0..self.error_len];
    }

    // Passive status reads must not replace a newer request, replay completed
    // notifications on opening Settings, or resurrect a dismissed failure.
    pub fn receive(self: *Feedback, action: Action, provider: Str, state: Str, now: f64) bool {
        if (self.ticket != 0) return false;
        if (eq(state, "running")) {
            if (!self.busy()) self.begin(action, provider, now);
            return false;
        }
        const next: Phase = if (eq(state, "succeeded")) .succeeded else if (eq(state, "failed")) .failed else if (eq(state, "cancelled")) .cancelled else return false;
        const notify = self.busy() and self.action == action;
        if (!notify and !(self.phase == .idle and next == .failed)) return false;
        self.action = action;
        self.phase = next;
        self.request = .none;
        self.cancelling = false;
        self.expanded = false;
        return notify;
    }

    pub fn title(self: *const Feedback, s: *const m.SettingsState) Str {
        if (self.busy() and (self.request == .cancel or self.cancelling)) return s.local("Cancelling…", "正在取消…");
        if (self.busy() and self.request == .input) return s.local("Submitting…", "正在提交…");
        if (self.phase == .cancelled) return switch (self.action) {
            .install => s.local("Installation cancelled", "已取消安装"),
            .upgrade => s.local("Update cancelled", "已取消升级"),
            .login => s.local("Sign-in cancelled", "已取消登录"),
            .logout => s.local("Sign-out cancelled", "已取消退出登录"),
            .check => s.local("Check cancelled", "已取消检查"),
        };
        if (self.phase == .failed) return switch (self.action) {
            .install => s.local("Installation failed", "安装失败"),
            .upgrade => s.local("Update failed", "升级失败"),
            .login => s.local("Sign-in failed", "登录失败"),
            .logout => s.local("Sign-out failed", "退出登录失败"),
            .check => s.local("Check failed", "检查失败"),
        };
        if (self.phase == .succeeded) return switch (self.action) {
            .install => s.local("Installed", "安装成功"),
            .upgrade => s.local("Updated", "升级成功"),
            .login => s.local("Signed in", "登录成功"),
            .logout => s.local("Signed out", "已退出登录"),
            .check => s.local("Status refreshed", "状态已刷新"),
        };
        return switch (self.action) {
            .install => s.local("Installing…", "安装中…"),
            .upgrade => s.local("Updating…", "升级中…"),
            .login => s.local("Signing in…", "登录中…"),
            .logout => s.local("Signing out…", "退出登录中…"),
            .check => s.local("Checking…", "检查中…"),
        };
    }
};

pub fn stageLabel(s: *const m.SettingsState, stage: Str) Str {
    const stages = [_]struct { Str, Str, Str }{
        .{ "preparing", "Check the current installation", "检查当前安装环境" },
        .{ "release", "Check available releases", "查询官方版本" },
        .{ "downloading", "Download package", "下载安装包" },
        .{ "checksum", "Check package integrity", "校验安装包" },
        .{ "extracting", "Extract package", "解压安装包" },
        .{ "verifying", "Verify CLI version", "验证程序版本" },
        .{ "stopping", "Stop the previous service", "停止旧版本服务" },
        .{ "installing", "Run installer", "执行安装命令" },
        .{ "activating", "Activate new version", "启用新版本" },
        .{ "cancelling", "Waiting for the installer to stop", "等待安装程序安全停止" },
    };
    for (stages) |e| if (eq(stage, e[0])) return s.local(e[1], e[2]);
    return "";
}

fn has(raw: Str, key: Str) bool {
    return std.ascii.findIgnoreCase(raw, key) != null;
}

pub fn reason(s: *const m.SettingsState, code: Str, status: u16, output: Str) Str {
    switch (status) {
        401, 403 => return s.local("The server refused access. Check the network or proxy policy.", "服务器拒绝访问，请检查网络或代理策略。"),
        404 => return s.local("This release was not found. Refresh the version list and retry.", "服务器上找不到该版本，请刷新版本列表后重试。"),
        407 => return s.local("The proxy requires authentication. Check its credentials.", "代理需要认证，请检查代理账号和密码。"),
        429 => return s.local("Too many requests. Wait a few minutes before retrying.", "请求过于频繁，请稍后重试。"),
        500...599 => return s.local("The release server is unavailable. Try again later.", "下载服务暂时不可用，请稍后重试。"),
        else => {},
    }
    if (eq(code, "NoSpaceLeft") or eq(code, "DiskQuota") or has(output, "ENOSPC") or has(output, "no space left"))
        return s.local("Free up disk space and retry.", "磁盘空间不足，请释放空间后重试。");
    if (eq(code, "AccessDenied") or eq(code, "PermissionDenied") or has(output, "EACCES") or has(output, "EPERM") or has(output, "permission denied"))
        return s.local("Permission denied. Check access to the program and its data folder.", "权限不足，请检查程序及其数据目录的读写和执行权限。");
    if (eq(code, "InvalidPath") or eq(code, "InvalidCliSlot"))
        return s.local("Check the installation directory and configured CLI path.", "安装目录或版本记录无效，请检查安装目录和程序路径。");
    if (has(code, "Busy") or has(code, "SharingViolation") or has(output, "EBUSY"))
        return s.local("A file is in use. Close other instances of this CLI and retry.", "文件正被占用，请关闭其他正在使用此 CLI 的程序后重试。");
    if (has(code, "Timeout") or has(code, "TimedOut") or has(output, "ETIMEDOUT"))
        return s.local("The request timed out. Check your network and retry.", "操作超时，请检查网络连接后重试。");
    if (has(code, "Proxy")) return s.local("Check the proxy address and credentials.", "代理连接失败，请检查代理地址和认证信息。");
    if (has(code, "Tls") or has(code, "Certificate") or has(output, "certificate"))
        return s.local("Certificate verification failed. Check the system clock and proxy certificate.", "证书验证失败，请检查系统时间和代理证书。");
    if (has(code, "Http") or has(code, "Network") or has(code, "Connection") or has(code, "Host") or has(code, "Dns") or has(output, "ECONN") or has(output, "ENOTFOUND"))
        return s.local("Could not reach the server. Check DNS, network and proxy settings.", "无法连接服务器，请检查 DNS、网络和代理设置。");
    const messages = [_]struct { Str, Str, Str }{
        .{ "VersionUnchanged", "No newer version was activated. Refresh status and check the CLI path.", "没有启用更高版本，请刷新状态并检查程序路径。" },
        .{ "RuntimeNotFound", "CLI not found. Install it or check its path.", "找不到程序，请安装或检查可执行文件路径。" },
        .{ "FileNotFound", "Required file not found. Check the CLI and extraction tools.", "缺少所需文件，请检查程序路径和解压工具。" },
        .{ "VerificationFailed", "Could not verify the CLI version. Check that the executable can run.", "版本验证未通过，请检查程序能否正常运行。" },
        .{ "OpenCode2Required", "Select an OpenCode 2 executable or clear the custom path.", "请选择 OpenCode 2 程序，或清空自定义路径。" },
        .{ "CustomExecutable", "Clear the custom executable path before installing the managed version.", "已指定自定义程序，请清空路径后再安装托管版本。" },
        .{ "InvalidChecksum", "The package failed integrity checks. Download it again.", "安装包完整性校验失败，请重新下载。" },
        .{ "InvalidReleaseUrl", "The release has no secure download URL. Refresh status and retry.", "发布包缺少安全下载地址，请刷新状态后重试。" },
        .{ "NoSupportedInstaller", "No package is available for this platform. Select a local executable.", "当前平台没有可用安装包，请指定本地可执行文件。" },
        .{ "ReleaseUnavailable", "No matching release was found. Refresh status and retry.", "未找到匹配的官方版本，请刷新状态后重试。" },
        .{ "DownloadFailed", "Package download failed. Check your connection and retry.", "下载安装包失败，请检查网络后重试。" },
        .{ "NpmNotFound", "Install Node.js and npm and check PATH.", "未找到 npm，请安装 Node.js 和 npm 并检查 PATH。" },
        .{ "PackageTooLarge", "The package exceeds the 1 GiB size limit.", "安装包超过 1 GiB 大小限制。" },
        .{ "CommandFailed", "The command returned an error. See diagnostics below.", "命令执行失败，请展开查看诊断信息。" },
        .{ "AuthDenied", "Authorization was denied. Start sign-in again to grant access.", "授权被拒绝，请重新登录并完成授权。" },
        .{ "AuthExpired", "Authorization expired. Start a new sign-in.", "授权已过期，请重新登录。" },
        .{ "AddressInUse", "The callback port is busy. Close the other login process and retry.", "回调端口被占用，请关闭其他登录进程后重试。" },
        .{ "Authentication failed.", "The CLI could not verify the account. Check your credentials and try again.", "程序未能验证账号，请检查登录凭据后重试。" },
        .{ "AuthAlreadyRunning", "Finish or cancel the current sign-in first.", "已有认证操作正在进行，请先完成或取消。" },
        .{ "InstallAlreadyRunning", "An installation is already in progress.", "此 Agent 已有安装任务正在进行。" },
        .{ "InstallInterrupted", "The installer stopped reporting progress. Refresh the version before retrying.", "安装任务已中断，请先刷新版本信息再重试。" },
        .{ "DaemonOffline", "Reconnect to the background service and retry.", "后台服务未连接，请重新连接后重试。" },
        .{ "MethodNotFound", "Restart the backend to enable this operation.", "后台服务版本过旧，请重启后台服务。" },
        .{ "Could not sync the Codex login. Check file permissions and retry.", "Could not sync the Codex login. Check file permissions and retry.", "无法同步 Codex 登录状态，请检查文件权限后重试。" },
        .{ "Could not verify Pi sign-out. Check the selected provider's credentials.", "Could not verify Pi sign-out. Check the selected provider's credentials.", "无法确认 Pi 已退出，请检查所选供应商的凭据。" },
    };
    for (messages) |v| if (eq(code, v[0])) return s.local(v[1], v[2]);
    return s.local("The operation did not finish. Check the CLI configuration and try again.", "操作未完成，请检查程序配置后重试。");
}

const ui = @import("ui");
const w = ui.widgets;
const l = m.controls;
const rect = w.rect;

pub fn spinner(c: *w.UiContext, r: w.Rect) !void {
    try l.loadingIcon(c, .loader_circle, r, c.palette.accent);
}

// Interpolate only between measured values. A new transfer, a reset or
// Reduce Motion should immediately reflect the actual counter.
fn downloadBar(c: *w.UiContext, key: Str, track: w.Rect, job: m.protocol.InstallJob) !void {
    if (track.intersect(c.layer.clip).isEmpty()) return;
    const target = @min(1, @as(f64, @floatFromInt(job.downloaded_bytes)) / @as(f64, @floatFromInt(job.total_bytes)));
    const mem = try c.memory(m.keyed(m.id("runtime.download"), key));
    if (mem.tween == null or mem.tween.?.to > target) mem.tween = .init(target, target, 0, .disclosureOpen);
    const tw = &mem.tween.?;
    const changed = tw.to != target;
    if (changed) tw.retarget(target, 0.18, .disclosureOpen);
    if (c.scheduler.reduce_motion or c.instant_transition or target == 1) {
        tw.snap();
    } else if (!c.paused() and tw.step(if (changed) @min(c.dt, 1.0 / 30.0) else c.dt)) c.animateSubtle();
    try w.progressBar(c, track, @floatCast(@min(target, tw.value)), .accent);
}

fn statusLine(f: *m.Frame, op: *const Feedback, job: m.protocol.InstallJob, auth: m.protocol.AuthJob) !Str {
    const s = f.s;
    if (op.cancelling or op.request == .cancel) return s.local("Waiting for the CLI to stop safely…", "正在等待程序安全停止…");
    if (op.request == .start) return s.local("Starting the request…", "正在启动任务…");
    if (op.action == .logout) return s.local("Waiting for the CLI to sign out…", "正在等待程序确认退出登录…");
    if (op.action == .login) {
        if (op.request == .input or op.submitted) return s.local("Waiting for confirmation…", "已提交，等待授权确认…");
        if (auth.user_code.len > 0) return s.local("Enter the device code in the browser.", "请在浏览器里输入设备验证码。");
        if (auth.auth_url.len > 0) return s.local("Authorize in the browser, then return here.", "请在浏览器中完成授权，然后返回这里。");
        return s.local("Follow the sign-in prompt or paste a callback below.", "请按提示完成登录，或在下方粘贴回调地址。");
    }
    if (op.action == .check) return s.local("Refreshing the account and available models…", "正在刷新账号和可用模型…");
    const label = m.fallback(stageLabel(s, job.stage), s.local("Waiting for the installer…", "等待安装程序响应…"));
    if (eq(job.stage, "downloading")) {
        const mb = @as(f64, @floatFromInt(job.downloaded_bytes)) / 1048576;
        if (job.total_bytes != 0) {
            const total = @as(f64, @floatFromInt(job.total_bytes)) / 1048576;
            return f.fmt("{s} · {d:.1} / {d:.1} MiB · {d:.0}%", .{ label, mb, total, @floor(@min(100, mb / total * 100)) });
        }
        if (job.downloaded_bytes != 0) return f.fmt("{s} · {d:.1} MiB", .{ label, mb });
    }
    return label;
}

fn failureDetails(p: *l.Pane, key: Str, op: *Feedback, job: m.protocol.InstallJob, auth: m.protocol.AuthJob) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const is_install = op.action.installer() and op.error_len == 0;
    const code = if (op.error_len != 0) op.code() else if (is_install) job.message else auth.message;
    const status = if (is_install) job.http_status else 0;
    const output = if (is_install) job.output else "";
    const exit = if (op.error_len != 0) null else if (is_install) job.exit_code else auth.exit_code;
    const cause = reason(s, code, status, output);
    const stage = if (is_install) stageLabel(s, job.stage) else "";
    try l.wrapNote(p, if (stage.len == 0) cause else try f.fmt("{s} · {s}", .{ stage, cause }), c.palette.text);
    // Never display raw terminal output or echoed secrets from a login.
    var diagnostic: Str = if (is_install or op.error_len != 0) code else "";
    if (is_install and job.method.len > 0) diagnostic = try f.fmt("{s} · {s}", .{ job.method, diagnostic });
    if (status != 0) diagnostic = try f.fmt("HTTP {d}  {s}", .{ status, diagnostic });
    if (exit) |n| diagnostic = try f.fmt("{s} {d}  {s}", .{ s.local("Exit code", "退出码"), n, diagnostic });
    if (output.len > 0) diagnostic = try f.fmt("{s}\n{s}", .{ diagnostic, output });
    if (diagnostic.len == 0) return;
    const r = p.row(26);
    if (!r.intersect(p.view).isEmpty()) {
        const label = if (op.expanded) s.local("Hide details", "收起详情") else s.local("Show details", "查看详情");
        const left = rect(r.x, r.y, @min(r.w / 2, try l.buttonWidth(c, label, .chevron_down)), 26);
        if (try l.glassButton(c, m.keyed(m.id("runtime.details"), key), left, label, if (op.expanded) .chevron_up else .chevron_down, true)) {
            op.expanded = !op.expanded;
            c.requestFrame();
        }
        const copy = s.local("Copy details", "复制详情");
        if (try l.glassButton(c, m.keyed(m.id("runtime.details.copy"), key), rect(left.right() + 6, r.y, @min(try l.buttonWidth(c, copy, .copy), r.w - left.w - 6), 26), copy, .copy, true)) try l.copyText(f, diagnostic);
    }
    const slide = try l.PageSlide.beginRise(c, m.keyed(m.id("runtime.diagnostics"), key), @intFromBool(op.expanded), 4, 0.16);
    defer slide.finish(c);
    if (op.expanded) try l.wrapNote(p, diagnostic, c.palette.text_muted);
}

pub fn panel(p: *l.Pane, key: Str, op: *Feedback, install: ?m.protocol.InstallJob, login: ?m.protocol.AuthJob) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const pal = c.palette;
    const slide = try l.PageSlide.beginRise(c, m.keyed(m.id("runtime.operation"), key), @backingInt(op.phase), 6, 0.18);
    defer slide.finish(c);
    if (op.phase == .idle or op.phase == .dismissed) return;

    const job = if (op.request == .start or op.error_len != 0) m.protocol.InstallJob{} else install orelse m.protocol.InstallJob{};
    const auth = login orelse m.protocol.AuthJob{};
    const busy = op.busy();
    var dismiss = false;
    const ink = switch (op.phase) {
        .failed => pal.danger,
        .succeeded => pal.success,
        .running => pal.accent,
        else => pal.text_muted,
    };
    try p.beginSection();
    p.pad(10);
    const r = p.row(28);
    if (!r.intersect(p.view).isEmpty()) {
        var right = r.right();
        if (busy and op.action != .check) {
            const cancel = s.tr(.cancel);
            const width = try l.buttonWidth(c, cancel, .x);
            right -= width;
            if (try l.glassButtonState(c, m.keyed(m.id("runtime.op.cancel"), key), rect(right, r.y, width, 28), cancel, .x, op.request == .none and !op.cancelling, op.cancelling or op.request == .cancel)) {
                try f.emit(if (op.action.installer()) .{ .runtime_install_cancel = key } else .{ .runtime_auth_cancel = key });
            }
        } else if (!busy) {
            right -= 28;
            if ((try w.iconButton(c, m.keyed(m.id("runtime.op.dismiss"), key), rect(right, r.y, 28, 28), .x, .{
                .tooltip = s.local("Dismiss", "关闭"),
            })).clicked) {
                dismiss = true;
            }
            if (op.phase == .failed and op.action.installer()) {
                const retry = s.local("Retry", "重试");
                const width = try l.buttonWidth(c, retry, .refresh_cw);
                right -= width + 6;
                if (try l.glassButton(c, m.keyed(m.id("runtime.op.retry"), key), rect(right, r.y, width, 28), retry, .refresh_cw, true)) {
                    try f.emit(.{ .runtime_install_method = .{ .runtime = key, .method = job.method, .upgrade = op.action == .upgrade } });
                }
            }
        }
        const icon = rect(r.x, r.y + 6, 16, 16);
        if (busy) try spinner(c, icon) else try c.icon(switch (op.phase) {
            .succeeded => .check,
            .failed => .alert_triangle,
            else => .x,
        }, icon, ink);
        if (busy and c.scheduler.reduce_motion) c.scheduleRefresh(1);
        const label = op.title(s);
        const title = if (busy) try f.fmt("{s} · {d}s", .{ label, @as(u64, @intFromFloat(@max(0, c.now - op.started))) }) else if (op.phase == .succeeded and op.action.installer() and job.version.len > 0)
            try f.fmt("{s} · {s}", .{ label, job.version })
        else
            label;
        try c.labelStyled(rect(r.x + 24, r.y, @max(1, right - r.x - 32), 28), title, .{ .px = 13.5, .weight = .semibold, .color = ink, .tnum = true, .ellipsis = true });
    }
    if (busy) {
        try l.wrapNote(p, try statusLine(f, op, job, auth), pal.text_muted);
        const track = p.spacedRow(4, 12);
        if (op.action.installer() and eq(job.stage, "downloading") and job.total_bytes > 0 and !op.cancelling) {
            try downloadBar(c, key, track, job);
        } else try l.indeterminateBar(c, track, pal.accent);
    } else if (op.phase == .failed) {
        try failureDetails(p, key, op, job, auth);
        p.pad(4);
    }
    try p.endSection();
    if (dismiss) {
        op.phase = .dismissed;
        c.requestFrame();
    }
}

test "feedback transitions only once and never replays a dismissed error or old credentials" {
    const t = std.testing;
    var op: Feedback = .{};
    try t.expect(!op.receive(.login, "", "succeeded", 0));
    try t.expectEqual(.idle, op.phase);
    op.begin(.logout, "example", 1);
    try t.expect(!op.receive(.login, "example", "succeeded", 2));
    try t.expect(op.busy());
    try t.expect(op.receive(.logout, "example", "cancelled", 3));
    try t.expect(!op.receive(.logout, "example", "cancelled", 4));
    try t.expectEqual(.cancelled, op.phase);
    op.begin(.upgrade, "", 5);
    try t.expect(op.receive(.upgrade, "", "failed", 6));
    op.phase = .dismissed;
    try t.expect(!op.receive(.upgrade, "", "failed", 7));
    try t.expectEqual(.dismissed, op.phase);
    op.begin(.login, "", 8);
    op.fail("https://example.invalid/?code=one-time");
    try t.expectEqualStrings("RequestFailed", op.code());
}

test "agent diagnostics distinguish server, filesystem, version and authorization failures in both languages" {
    const t = std.testing;
    var s = m.SettingsState.init(t.allocator);
    defer s.deinit();
    s.prefs.Language = "zh-CN";
    try t.expect(std.mem.indexOf(u8, reason(&s, "DownloadFailed", 407, ""), "代理") != null);
    try t.expect(std.mem.indexOf(u8, reason(&s, "CommandFailed", 0, "npm ENOSPC"), "磁盘空间") != null);
    try t.expect(std.mem.indexOf(u8, reason(&s, "InvalidChecksum", 0, ""), "校验") != null);
    try t.expect(std.mem.indexOf(u8, reason(&s, "VersionUnchanged", 0, ""), "版本") != null);
    s.prefs.Language = "en";
    try t.expect(std.mem.indexOf(u8, reason(&s, "AuthExpired", 0, ""), "expired") != null);
    try t.expect(std.mem.indexOf(u8, reason(&s, "DownloadFailed", 429, ""), "Too many") != null);
    try t.expect(std.mem.indexOf(u8, reason(&s, "CommandFailed", 0, "EPERM"), "Permission") != null);
}

test "agent activity animates only while busy, login exposes controls and logout does not" {
    const t = std.testing;
    const Tester = ui.tester.Tester;
    const Fixture = struct {
        fn draw(c: *w.UiContext, view: w.Rect) !void {
            const s: *m.SettingsState = @ptrCast(@alignCast(c.user_data.?));
            _ = try m.paintSettingsModal(c, view, s);
        }
        fn hasControl(tester: *Tester, key: Str) bool {
            for (tester.ctx.layout.regions.items) |region| if (region.id == m.keyed(m.id(key), "codex")) return true;
            return false;
        }
    };
    const tester = try Tester.init(t.allocator, 1280, 900, false);
    defer tester.deinit();
    var s = m.SettingsState.init(t.allocator);
    defer s.deinit();
    s.show(.agents);
    s.runtime_index = index("codex").?;
    s.data.runtimes = &.{.{ .ID = "codex", .Available = true, .Version = "1.2.3" }};
    var jobs = [_]m.protocol.AuthJob{.{ .runtime = "codex", .action = "login", .state = "running", .auth_url = "https://example.invalid/", .user_code = "TEST" }};
    s.data.auth_jobs = &jobs;
    tester.setView(Fixture.draw, &s);
    const op = &s.runtime_feedback[s.runtime_index];
    try tester.frame();
    try tester.advance(400);
    op.begin(.login, "", 1);
    for (0..20) |_| try tester.advance(20);
    try t.expect(tester.ctx.animationRate() > 0 and tester.ctx.animationRate() <= 30);
    tester.ctx.scheduler.reduce_motion = true;
    try tester.advance(100);
    try t.expectEqual(0, tester.ctx.animationRate());
    tester.ctx.scheduler.reduce_motion = false;
    try t.expect(Fixture.hasControl(tester, "runtime.auth.copy_url"));
    try t.expect(Fixture.hasControl(tester, "runtime.auth.copy_code"));
    try t.expect(Fixture.hasControl(tester, "runtime.op.cancel"));
    op.begin(.logout, "", 2);
    jobs[0].action = "logout";
    try tester.advance(20);
    try t.expect(!Fixture.hasControl(tester, "runtime.auth.copy_url"));
    try t.expect(!Fixture.hasControl(tester, "runtime.auth.input"));
    try t.expect(Fixture.hasControl(tester, "runtime.op.cancel"));
    try t.expect(op.receive(.logout, "", "succeeded", 3));
    for (0..36) |_| try tester.advance(30);
    try t.expect(Fixture.hasControl(tester, "runtime.op.dismiss"));
    try t.expectEqual(0, tester.ctx.animationRate());
    op.begin(.install, "", 4);
    op.request = .start;
    op.ticket = 1;
    try tester.advance(20);
    try t.expect(!Fixture.hasControl(tester, "runtime.op.cancel"));
    op.fail("NoSpaceLeft");
    try tester.advance(20);
    try t.expect(Fixture.hasControl(tester, "runtime.op.retry"));
    try t.expect(Fixture.hasControl(tester, "runtime.details.copy"));
}
