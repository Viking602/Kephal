const std = @import("std");
pub const Language = enum {
    en,
    zh_CN,
    pub fn fromPreference(value: []const u8) Language {
        return if (std.mem.eql(u8, value, "en")) .en else .zh_CN;
    }
};

pub fn routineStatus(lang: Language, status: []const u8, approval: bool) []const u8 {
    const zh = lang == .zh_CN;
    const eq = std.mem.eql;
    if (eq(u8, status, "running")) {
        if (approval) return if (zh) "等待确认" else "Waiting for approval";
        return if (zh) "正在执行" else "Running";
    }
    if (eq(u8, status, "queued")) return if (zh) "排队中" else "Queued";
    if (eq(u8, status, "declined")) return if (zh) "已拒绝" else "Declined";
    if (eq(u8, status, "stopped")) return if (zh) "已停止" else "Stopped";
    if (eq(u8, status, "interrupted")) return if (zh) "已中断" else "Interrupted";
    if (eq(u8, status, "partial")) return if (zh) "部分步骤未完成" else "Some steps failed";
    if (eq(u8, status, "failed")) return if (zh) "执行失败" else "Failed";
    if (eq(u8, status, "completed")) return if (zh) "已完成" else "Completed";
    return if (zh) "尚未执行" else "Has not run yet";
}

/// Compact usage totals only. Context limits, rates and chart calculations
/// retain their native units. Round once, using integer hundredths in Chinese.
pub fn compactTokens(a: std.mem.Allocator, n: u64, language: Language, comptime kilo: []const u8) ![]const u8 {
    if (language == .en) {
        const value: f64 = @floatFromInt(n);
        if (n >= 1_000_000) return std.fmt.allocPrint(a, "{d:.1}M", .{value / 1e6});
        if (n >= 1_000) return std.fmt.allocPrint(a, "{d:.1}" ++ kilo, .{value / 1e3});
    } else if (n >= 10_000) {
        // Promote a rounded 10000万 to 1亿, including just below the boundary.
        const large = n >= 100_000_000 - 50;
        const unit: u64 = if (large) 1_000_000 else 100;
        const suffix: []const u8 = if (large) "亿" else "万";
        const hundredths = n / unit + @as(u64, @intFromBool(n % unit >= unit / 2));
        const whole = hundredths / 100;
        const fraction = hundredths % 100;
        if (fraction == 0) return std.fmt.allocPrint(a, "{d}{s}", .{ whole, suffix });
        if (fraction % 10 == 0) return std.fmt.allocPrint(a, "{d}.{d}{s}", .{ whole, fraction / 10, suffix });
        return std.fmt.allocPrint(a, "{d}.{d:0>2}{s}", .{ whole, fraction, suffix });
    }
    return std.fmt.allocPrint(a, "{d}", .{n});
}

test "token totals localize at ten thousand and a hundred million without double rounding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]u64{ 0, 9999, 10_000, 12_345, 478_700, 1_800_000, 99_999_949, 99_999_950, 100_000_000, 4_001_700_000 }, [_][]const u8{ "0", "9999", "1万", "1.23万", "47.87万", "180万", "9999.99万", "1亿", "1亿", "40.02亿" }) |n, expected| {
        try std.testing.expectEqualStrings(expected, try compactTokens(a, n, .zh_CN, "K"));
    }
    try std.testing.expectEqualStrings("12.3K", try compactTokens(a, 12345, .en, "K"));
    try std.testing.expectEqualStrings("1.7k", try compactTokens(a, 1680, .en, "k"));
    try std.testing.expectEqualStrings("4001.7M", try compactTokens(a, 4_001_700_000, .en, "K"));
}

const Pair = struct { en: []const u8, zh_CN: []const u8 };
const catalog = .{
    .chat = Pair{ .en = "Chat", .zh_CN = "对话" },
    .sessions = Pair{ .en = "Sessions", .zh_CN = "会话" },
    .projects = Pair{ .en = "Projects", .zh_CN = "项目" },
    .workspace = Pair{ .en = "Workspace", .zh_CN = "工作区" },
    .files = Pair{ .en = "Files", .zh_CN = "文件" },
    .changes = Pair{ .en = "Changes", .zh_CN = "更改" },
    .git = Pair{ .en = "Git branches", .zh_CN = "Git 分支" },
    .terminal = Pair{ .en = "Terminal", .zh_CN = "终端" },
    .browser = Pair{ .en = "Browser", .zh_CN = "浏览器" },
    .board = Pair{ .en = "Task board", .zh_CN = "任务看板" },
    .dag_studio = Pair{ .en = "Workflow studio", .zh_CN = "工作流编辑器" },
    .settings = Pair{ .en = "Settings", .zh_CN = "设置" },
    .general_appearance = Pair{ .en = "General & Appearance", .zh_CN = "常规与外观" },
    .agent_providers = Pair{ .en = "Agent providers", .zh_CN = "Agent 供应商" },
    .shortcuts = Pair{ .en = "Shortcuts", .zh_CN = "快捷键" },
    .data_storage = Pair{ .en = "Data & Storage", .zh_CN = "数据与存储" },
    .usage_stats = Pair{ .en = "Usage & stats", .zh_CN = "用量与统计" },
    .extensions = Pair{ .en = "Extensions", .zh_CN = "扩展能力" },
    .automation = Pair{ .en = "Automation", .zh_CN = "自动化" },
    .remote_access = Pair{ .en = "Remote Access", .zh_CN = "远程连接" },
    .cli_terminal = Pair{ .en = "CLI Terminal", .zh_CN = "CLI 终端" },
    .model_providers = Pair{ .en = "Model providers", .zh_CN = "模型与供应商" },
    .archived_sessions = Pair{ .en = "Archived sessions", .zh_CN = "已归档会话" },
    .sandbox = Pair{ .en = "Sandbox", .zh_CN = "隔离" },
    .language = Pair{ .en = "Language", .zh_CN = "语言" },
    .appearance = Pair{ .en = "Appearance", .zh_CN = "外观" },
    .theme = Pair{ .en = "Theme", .zh_CN = "主题" },
    .light = Pair{ .en = "Light", .zh_CN = "浅色" },
    .dark = Pair{ .en = "Dark", .zh_CN = "深色" },
    .system = Pair{ .en = "Follow system", .zh_CN = "跟随系统" },
    .ui_font = Pair{ .en = "Interface font", .zh_CN = "界面字体" },
    .code_font = Pair{ .en = "Code font", .zh_CN = "代码字体" },
    .chat_font_size = Pair{ .en = "Chat font size", .zh_CN = "对话字号" },
    .auto_fold_steps = Pair{ .en = "Fold finished steps", .zh_CN = "自动折叠已完成步骤" },
    .auto_fold_steps_note = Pair{ .en = "While a turn runs, fold each reasoning or tool step when the next item starts. Steps you open or fold stay as you set them.", .zh_CN = "回合进行中，下一项开始时折叠上一个思考或工具步骤。您手动展开或折叠的步骤保持您的选择。" },
    .reduce_motion = Pair{ .en = "Reduce motion", .zh_CN = "减少动态效果" },
    .glass_transparency = Pair{ .en = "Glass transparency", .zh_CN = "玻璃透明度" },
    .wallpaper = Pair{ .en = "Wallpaper", .zh_CN = "壁纸" },
    .wallpaper_blur = Pair{ .en = "Wallpaper blur", .zh_CN = "壁纸模糊" },
    .wallpaper_text_clarity = Pair{ .en = "Wallpaper text clarity", .zh_CN = "壁纸文字清晰度" },
    .default_agent = Pair{ .en = "Default agent", .zh_CN = "默认智能体" },
    .runtime_path = Pair{ .en = "Executable path", .zh_CN = "可执行文件路径" },
    .shortcut_keys = Pair{ .en = "Key combination", .zh_CN = "组合键" },
    .data_directory = Pair{ .en = "Data directory", .zh_CN = "数据目录" },
    .storage_used = Pair{ .en = "Storage used", .zh_CN = "已用空间" },
    .run_maintenance = Pair{ .en = "Run maintenance", .zh_CN = "执行维护" },
    .total_tokens = Pair{ .en = "Total tokens", .zh_CN = "总词元数" },
    .completed_runs = Pair{ .en = "Completed runs", .zh_CN = "已完成的运行" },
    .project_path = Pair{ .en = "Project path", .zh_CN = "项目路径" },
    .workspace_mode = Pair{ .en = "Workspace mode", .zh_CN = "工作区模式" },
    .skills = Pair{ .en = "Skills", .zh_CN = "技能" },
    .plugins = Pair{ .en = "Plugins", .zh_CN = "插件" },
    .hooks = Pair{ .en = "Hooks", .zh_CN = "钩子" },
    .automation_rules = Pair{ .en = "Automation rules", .zh_CN = "自动化规则" },
    .relay_server = Pair{ .en = "Relay server", .zh_CN = "中继服务器" },
    .pair_device = Pair{ .en = "Pair device", .zh_CN = "配对设备" },
    .terminal_host = Pair{ .en = "Terminal host", .zh_CN = "终端宿主" },
    .default_shell = Pair{ .en = "Default shell", .zh_CN = "默认 Shell" },
    .base_url = Pair{ .en = "Base URL", .zh_CN = "基础地址" },
    .api_key = Pair{ .en = "API key", .zh_CN = "API 密钥" },
    .test_connection = Pair{ .en = "Test connection", .zh_CN = "测试连接" },
    .fetch_models = Pair{ .en = "Fetch models", .zh_CN = "获取模型" },
    .restore_session = Pair{ .en = "Restore session", .zh_CN = "恢复会话" },
    .sandbox_backend = Pair{ .en = "Sandbox backend", .zh_CN = "沙箱后端" },
    .sandbox_test = Pair{ .en = "Test sandbox", .zh_CN = "测试沙箱" },
    .composer_placeholder = Pair{ .en = "Message the agent…", .zh_CN = "给智能体发消息…" },
    .send = Pair{ .en = "Send", .zh_CN = "发送" },
    .stop = Pair{ .en = "Stop", .zh_CN = "停止" },
    .steer = Pair{ .en = "Steer run", .zh_CN = "引导当前运行" },
    .attach_files = Pair{ .en = "Attach files", .zh_CN = "添加附件" },
    .choose_model = Pair{ .en = "Choose model", .zh_CN = "选择模型" },
    .search_models = Pair{ .en = "Search models", .zh_CN = "搜索模型" },
    .favorite_models = Pair{ .en = "Favorite models", .zh_CN = "收藏的模型" },
    .no_models = Pair{ .en = "No matching models", .zh_CN = "没有匹配的模型" },
    .reasoning_effort = Pair{ .en = "Reasoning effort", .zh_CN = "推理强度" },
    .permission_mode = Pair{ .en = "Permission mode", .zh_CN = "权限模式" },
    .service_tier = Pair{ .en = "Service tier", .zh_CN = "服务等级" },
    .new_session = Pair{ .en = "New session", .zh_CN = "新建会话" },
    .new_project = Pair{ .en = "New project", .zh_CN = "新建项目" },
    .search_sessions = Pair{ .en = "Search sessions", .zh_CN = "搜索会话" },
    .show_sidebar = Pair{ .en = "Show sidebar", .zh_CN = "显示侧边栏" },
    .hide_sidebar = Pair{ .en = "Hide sidebar", .zh_CN = "隐藏侧边栏" },
    .pin = Pair{ .en = "Pin", .zh_CN = "置顶" },
    .unpin = Pair{ .en = "Unpin", .zh_CN = "取消置顶" },
    .rename = Pair{ .en = "Rename", .zh_CN = "重命名" },
    .archive = Pair{ .en = "Archive", .zh_CN = "归档" },
    .delete = Pair{ .en = "Delete", .zh_CN = "删除" },
    .connected = Pair{ .en = "Connected", .zh_CN = "已连接" },
    .connecting = Pair{ .en = "Connecting…", .zh_CN = "正在连接…" },
    .disconnected = Pair{ .en = "Disconnected", .zh_CN = "已断开连接" },
    .reconnecting = Pair{ .en = "Reconnecting…", .zh_CN = "正在重新连接…" },
    .idle = Pair{ .en = "Idle", .zh_CN = "空闲" },
    .running = Pair{ .en = "Running", .zh_CN = "运行中" },
    .queued = Pair{ .en = "Queued", .zh_CN = "排队中" },
    .completed = Pair{ .en = "Completed", .zh_CN = "已完成" },
    .failed = Pair{ .en = "Failed", .zh_CN = "失败" },
    .saved = Pair{ .en = "Saved", .zh_CN = "已保存" },
    .save_failed = Pair{ .en = "Could not save changes", .zh_CN = "无法保存更改" },
    .copied = Pair{ .en = "Copied to clipboard", .zh_CN = "已复制到剪贴板" },
    .request_failed = Pair{ .en = "Request failed", .zh_CN = "请求失败" },
    .save = Pair{ .en = "Save", .zh_CN = "保存" },
    .cancel = Pair{ .en = "Cancel", .zh_CN = "取消" },
    .close = Pair{ .en = "Close", .zh_CN = "关闭" },
    .confirm = Pair{ .en = "Confirm", .zh_CN = "确认" },
    .retry = Pair{ .en = "Retry", .zh_CN = "重试" },
    .approve = Pair{ .en = "Approve", .zh_CN = "允许" },
    .decline = Pair{ .en = "Decline", .zh_CN = "拒绝" },
    .ask_user = Pair{ .en = "Question from the agent", .zh_CN = "智能体的提问" },
    .delete_session_title = Pair{ .en = "Permanently delete this session?", .zh_CN = "永久删除此会话？" },
    .delete_session_body = Pair{ .en = "Its messages and history cannot be restored.", .zh_CN = "此会话的消息和历史记录将无法恢复。" },
    .delete_session_running = Pair{ .en = "Stop the run before you delete this session.", .zh_CN = "请先停止运行，再删除此会话。" },
    .archive_session_title = Pair{ .en = "Archive this session?", .zh_CN = "归档此会话？" },
    .backend_outdated = Pair{ .en = "A newer backend is available", .zh_CN = "有新版本后端可用" },
    .restart_backend = Pair{ .en = "Restart backend", .zh_CN = "重启后端" },
    .restart_now = Pair{ .en = "Restart now", .zh_CN = "立即重启" },
    .restart_later = Pair{ .en = "Later", .zh_CN = "稍后" },
    .restart_when_idle = Pair{ .en = "Restart when idle", .zh_CN = "空闲时重启" },
    .restart_busy = Pair{ .en = "Wait for active runs to finish before restarting.", .zh_CN = "请等待运行中的任务完成后再重启。" },
    .restart_confirm = Pair{ .en = "Restart the backend now?", .zh_CN = "现在重启后端？" },
    .restarting = Pair{ .en = "Restarting backend…", .zh_CN = "正在重启后端…" },
    .restart_failed = Pair{ .en = "Could not restart the backend", .zh_CN = "无法重启后端" },
    .restart_complete = Pair{ .en = "Backend restarted", .zh_CN = "后端已重启" },
};
pub const Key = std.meta.FieldEnum(@TypeOf(catalog));
pub fn tr(lang: Language, key: Key) []const u8 {
    return switch (key) {
        inline else => |k| switch (lang) {
            .en => @field(catalog, @tagName(k)).en,
            .zh_CN => @field(catalog, @tagName(k)).zh_CN,
        },
    };
}
