# Kephal

用 Go 和 MyGo 构建的本地多 Agent 开发工作台。桌面界面通过本地 IPC 连接 daemon。独立运行的 daemon 可以在桌面进程退出后继续维护会话、验证和终端。

## 启动

Windows 便携包 `kephal-windows-amd64.zip` 解压后可运行 `kephal.exe`。从源码构建需要 Go 1.27.4 和 Git。

```powershell
.\scripts\gen-windows-rsrc.ps1
go build -ldflags="-H windowsgui" -o bin/kephal.exe ./cmd/vortex
.\bin\kephal.exe
```

在 Windows 上运行 `scripts\package-windows.ps1` 可重新生成便携包，其中包含依赖许可。加上 `-Dev` 会生成 `kephal-dev-windows-amd64.zip`。

在 macOS 上可通过 `bash scripts/package-macos.sh` 构建 `bin/Kephal.app`，加上 `--dev` 可构建 `bin/Kephal Dev.app`。在 macOS / Linux 上也可直接运行 `go run ./cmd/vortex gui`。内置终端使用 Go 实现的 VT 内核和 MyGo 原生控件，支持分屏、滚动历史和会话续接。浏览器验证使用已安装的 Chrome 或 Chromium。

1. 在设置中确认运行时能被检测到，再导入一个已有提交的 Git 目录。
2. 创建会话并发送任务。会话会生成独立分支和 worktree。在「工作区」可打开文件、比较变更、查看协作任务和浏览器证据。
3. 在下方运行验证命令或打开终端。验证记录保留退出码、输出和对应代码快照。关闭终端面板后，重新打开即可接回同一 daemon 中的分屏和历史。

需要退出整个桌面进程后继续运行终端时，先用 `kephal daemon` 启动独立后台，再用同一个数据目录打开 `kephal gui`。

## 协作与审查

在来源会话的「协作」面板选择另一个项目的目标会话。任务使用目标会话的运行时和基线创建独立执行会话。需求、可选契约文本及验证命令随任务保存。验证通过后，结果写入来源会话。勾选「验证通过后继续来源会话」可同时排入一轮后续消息。

Codex 任务可选 Claude 审查，也可从当前 Codex 会话发起独立审查任务。Claude 读取冻结的 patch、需求、契约及测试证据，返回结构化结论。要求修改时最多排入三轮修正，每轮重新冻结并验证。点击「接收交付」时会再次比对工作树快照。

浏览器验证接受本地 HTTP(S) 地址、CSS 选择器和预期文本，可选启动开发服务、填值和点击。Chrome 使用独立配置目录。检查记录保留页面、Target、断言、截图和诊断日志。

## 运行时与数据目录

- Release 和 Dev 分别使用 `~/.vortex` 和 `~/.vortex-dev`（Windows 下位于 `%USERPROFILE%`）。从 Vortex 升级时，Kephal 会从原位置读取会话、设置和浏览器资料。
- 可通过 `VORTEX_DATA_DIR` 或 `--data-dir` 切换数据库、worktree 和工件目录。
- `VORTEX_CODEX`、`VORTEX_CLAUDE`、`VORTEX_AGY`、`VORTEX_PI`、`VORTEX_CHROME` 可指定可执行文件路径。Windows 使用实际的 `.exe`。运行时沿用 CLI 自身的认证方式，模型可在新建会话时指定。
- AGY 通过 ACP 服务（`agy acp`）接入：思考过程、工具调用、权限审批、模型 / 思考强度 / 模式按会话下发。设置 `VORTEX_AGY_TRANSPORT=stream-json` 可回退到旧的 print 模式（该模式不输出思考内容）。
- Pi 通过原生无头 JSONL RPC（`pi --mode rpc`）接入：支持多供应商模型、思考强度切换、实时工具流、回合中引导（steer）、扩展 UI 审批卡片以及 `--agent-dir` 零侵入隔离。
- `kephal doctor` 检查 CLI 和本地后台。支持 `gui`、`daemon`、`mcp`、`hook-shim`、`doctor`、`ctl` 入口。`mcp` 由 Codex 运行时拉起，访问范围绑定到活跃回合和已关联的协作任务。
- 内置 MCP 的注册名分别是 `kephal`（工作区协作）、`kephal_computer`（桌面自动化）和 `kephal_browser`（内置浏览器）。例如，工作区提问工具的完整名称是 `mcp__kephal__ask_user`。

```powershell
.\bin\kephal.exe doctor
.\bin\kephal.exe ctl snapshot
go test ./...
go vet ./...
```

见 [验收记录](docs/acceptance.md)。
