# kephal 实施验收记录

2026-11-19 · Go 1.27.4 · MyGo v0.7.4 · Astryx v0.1.0

《Go 与 MyGo 多 Agent 开发工作台》V1 方案中的单会话链路已可在 Windows 使用。协作、审查和浏览器功能已进入同一原生工作台。

| 场景 | 验证结果 |
| --- | --- |
| Codex App Server | Windows 实测。原生 CLI 0.167.2 完成两轮，按实际 ProviderSessionID 续接。临时仓库验证了拒绝与仅允许一次、文件修改、Diff、测试命令与工件。原目录中的既有修改保留。 |
| 协议与故障恢复 | Go 测试覆盖大于 64 KiB 的分片消息、审批取消、重复事件、幂等命令和 daemon 中断后的结果对账。 |
| 原生窗口 | Windows 原生窗口可启动。设置交互及载入已有会话通过 MyGo 的 `e2e` 构建验证。 |
| Codex MCP | Windows 真实 Codex 调用 `thread_list` 成功。模型通过本应用的临时会话通行证读到了当前会话名称。 |
| 终端 | Windows 实测打开、调整尺寸、执行命令、同一 Shell 重新连接并恢复输出。 |
| 跨项目协作与审查 | Go 集成测试使用替身运行时及真实 Git worktree、SQLite 和本地验证命令，覆盖交接、证据绑定、审查和唤醒来源。存储测试覆盖三次修正上限。 |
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

- [MyGo 原生界面](https://mygo.run/docs/ui) 和 [MyGo 终端](https://mygo.run/docs/plugins/terminal)
- [Codex App Server](https://learn.chatgpt.com/docs/app-server) 和 [Codex MCP](https://learn.chatgpt.com/docs/extend/mcp?surface=cli)
- [Claude Code 程序化运行](https://code.claude.com/docs/en/headless) 和 [AGY Headless](https://antigravity.google/docs/cli/headless/)
- [Chrome 独立调试配置目录](https://developer.chrome.com/blog/remote-debugging-port)
