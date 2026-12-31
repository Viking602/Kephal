# kephal 实施验收记录

当前构建使用 [Zig 0.18-dev](../.zigversion) · ZUI v0.1.7 · ZUI Kit v0.1.4 · CEF 158

《纯 Zig 多 Agent 开发工作台》V1 方案中的单会话链路已可在 Windows 使用。协作、审查和浏览器功能已进入同一原生工作台。

下表的验证结果取自已移除的 Go 实现。纯 Zig 实现（`daemon/`、`gui/`）的实机验收尚未重做，本记录只更新对应的测试位置。

| 场景 | 验证结果 |
| --- | --- |
| Codex App Server | Windows 实测。原生 CLI 0.167.2 完成两轮，按实际 ProviderSessionID 续接。临时仓库验证了拒绝与仅允许一次、文件修改、Diff、测试命令与工件。原目录中的既有修改保留。 |
| 协议与故障恢复 | Zig 测试位置：`shared/src/frame.zig` 与 `shared/src/transport.zig`（v1/v2 分帧与双模嗅探）、`daemon/src/core/actor.zig`（审批取消、单写者排队、陈旧轮次隔离、启动时孤儿运行对账）。大于 64 KiB 分片消息的专项用例尚未复测。 |
| 原生窗口 | Windows 原生窗口可启动。设置交互与载入已有会话由 `gui/src/desktop/tests.zig` 的集成用例覆盖（`cd gui && zig build test`；实机 GPU 冒烟为 `zig build smoke-test`，仅 Windows 与 macOS）。 |
| Codex MCP | Windows 真实 Codex 调用 `thread_list` 成功。模型通过本应用的临时会话通行证读到了当前会话名称。 |
| 终端 | Windows 实测打开、调整尺寸、执行命令、同一 Shell 重新连接并恢复输出。 |
| 跨项目协作与审查 | Zig 测试位置：`daemon/src/subagent/subagent.zig`（文件锁冲突与同级消息）、`daemon/src/workspace/workspace.zig`（真实 Git worktree、Diff 与回合归属）、`daemon/src/store/db.zig`（SQLite 迁移与快照）。交接、证据绑定与三次修正上限尚未复测。 |
| Chrome 验证 | Windows 实测独立 Chrome 填表、点击、DOM 断言、Target 对应截图和受管服务端口释放。 |
| Claude Code | Windows 检测到 2.1.292。现有默认模型配置未完成测试请求，使用测试模型时 CLI 返回认证错误。真实两轮和真实审查仍待验证。 |
| AGY | 已接入 stream-json 解析和明确 ID 续接。本机缺少 AGY CLI，真实协议与权限行为待验证。 |
| 跨平台编译 | Windows amd64 构建并运行。macOS arm64、Linux amd64 交叉构建通过，实机运行待验证。 |
| Windows 便携包 | 已生成 `dist/kephal-windows-amd64.zip`，内含应用、通过 SHA-256 校验的终端库、依赖版本和许可。 |

## 待完成的 V1 验收

- Claude 的 MCP 权限回传、AGY 的实机两轮和隔离配置。
- 跨项目的双端联调、契约更新后的依赖失效、AGY 用量差量及浏览器人工接管。
- 纯目录模式、完整备份恢复演练、容量回收、IME 和长历史性能实测。
- macOS 实机启动和终端验收，以及 Windows 和 macOS 的可分发安装包验收。

## 依赖与协议

- zui（Zig GPU UI 库，见 `gui/build.zig.zon`）和 libghostty-vt 终端内核（见 `gui/src/rich/terminal_vt.zig`）
- [Codex App Server](https://learn.chatgpt.com/docs/app-server) 和 [Codex MCP](https://learn.chatgpt.com/docs/extend/mcp?surface=cli)
- [Claude Code 程序化运行](https://code.claude.com/docs/en/headless) 和 [AGY Headless](https://antigravity.google/docs/cli/headless/)
- [Chrome 独立调试配置目录](https://developer.chrome.com/blog/remote-debugging-port)
