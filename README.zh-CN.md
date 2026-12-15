<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/brand/lockup-horizontal-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="assets/brand/lockup-horizontal-light.svg">
  <img alt="Kephal" src="assets/brand/lockup-horizontal-dark.svg" height="56">
</picture>

<p><strong>使用纯 Zig 构建的原生本地多 Agent 开发工作台。</strong></p>

<p>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-38BE9A.svg" alt="License: MIT"></a>
  <img src="https://img.shields.io/badge/Zig-0.17.1-F7A41D.svg?logo=zig&logoColor=white" alt="Zig 0.17.1">
  <img src="https://img.shields.io/badge/Platform-Windows%20%7C%20macOS%20%7C%20Linux-555555.svg" alt="Platform: Windows | macOS | Linux">
</p>

<p>
  <a href="README.md">English</a> · <strong>简体中文</strong>
</p>

</div>

---

**Kephal** 是一个由 GPU 加速的原生桌面多 Agent 工程工作台。桌面前端通过本地 IPC 连接常驻后台 daemon，即使关闭桌面进程，会话、隔离的 Git worktree、验证任务与终端分屏依然可以持续运行并在重新打开后无损续接。

## 核心特性

- **多运行时统一编排** — 在同一工作台中并行调度 **Codex**、**Claude Code**、**Antigravity (AGY)**、**Pi**、**DimAgent** 与 **OpenCode**，支持常驻进程池、零侵入配置隔离、应用内原生 OAuth 登录与运行时安装/升级、按会话选择模型与思考强度、实时执行轨迹、回合中引导（steer）、可拖拽排序的消息队列、配额监控以及按需开启的进程 CPU / 内存 / GPU 监控。
- **跨 Agent 委派与自动化审查** — 支持通过 `@agent` 或内置 MCP 工具（`delegate_task`、`subagent_wait`、`subagent_followup`）跨运行时委派子任务；同项目并行会话可通过文件锁（`session_claim_files`）与双向消息协作；支持跨项目契约交接，以及最多三轮自动修正的 **Claude 审查**闭环。
- **隔离 Git Worktree、多目录工作区与 GitHub 停靠栏** — 每个会话均可运行在独立分支与 Git worktree 中（同时支持纯目录模式与多目录工作区链接）。内置语法高亮读文件卡片、内联富媒体/SVG 预览、单栏 / 并排回合差异对比、Git Log 与分支管理，以及右侧工作区停靠栏中的 PR / Issue / CI 状态视图。
- **原生 VT 终端与 CLI 工作台** — 内置 `libghostty-vt` 终端内核，由 Zig 原生 GPU 渲染器直接绘制，支持分屏、滚动历史、**OSC 7501** 程序状态协议（实时运行/等待审批/进度/完成/异常状态展示）与 daemon 续接；同时提供 **CLI 工作台**模式，内置任务看板、持久化 **Tern** 终端标签页与原生 **DAG 工作流**编排画布。
- **纯 Zig 内嵌浏览器与桌面自动化** — 集成**纯 Zig 实现的 CEF 158** 独立进程浏览器引擎（`browser-engine/`），在运行时加载 CEF C API（`dlopen` / `LoadLibraryExW`）并通过零拷贝共享内存传帧；支持基于 Chrome 的 Web 断言与截图取证，以及带密码框 / 安全输入拦截保护的渐进式 **Computer Use (CUA)**。
- **内置 MCP、自定义模型供应商与扩展体系** — 提供绑定活跃回合权限的三大内置 MCP 服务（`kephal`、`kephal_browser`、`kephal_computer`），支持自定义 OpenAI / Anthropic / Magpie 模型供应商路由（含向 OpenCode 共享自定义模型池），以及生命周期 Hook（`hook-shim`；由 Kephal 统一管理的一套 Hook 会写入每个 Agent 的隔离环境并强制生效，同时沿用项目自带的 `.claude` / `.codex` Hook 文件，详见 [docs/lifecycle-hooks.md](docs/lifecycle-hooks.md)）、**moejs** JS/TS 脚本插件与 Pi 市场兼容。
- **端到端加密远程中继（E2EE Relay）** — 通过二维码或 SPAKE2 配对（`kephal relay`），无需暴露本地端口即可从远端设备加密连接并调用本机 daemon。
- **Atelier 悬浮岛屿原生界面** — 基于项目自研的 Zig GPU 渲染器（`gui/src/gpu/`、`gui/src/ui/` — Windows 原生 **Direct3D 11 + DXGI `Present1`**，macOS 与 Linux Wayland 使用 **Vulkan 1.3** / MoltenVK）打造，具备光学校准的 Liquid Glass 玻璃材质、7 套主题（**FireFly**、**Nebula Glass**、**Graphite** 与四套暗夜地平线主题 **Velvet Eclipse**、**Glacier Violet**、**Wonder Horizon**、**Aurora Slate**）、明暗模式切换、中英双语界面、**ProMotion 120 Hz VRR** 丝滑滚动与零拷贝环形纹理硬件滚动缓存（`scroll_blit`）、底部停靠 Liquid Glass `ask_user` 提问卡片、优先级会话导航条，以及严格的**静息 0 FPS** GPU 性能控制。
- **本地优先 SQLite 存储与自动压缩** — 采用 SQLite WAL 与六域分段缓存，支持真实 `VACUUM` 与空闲自动压缩，以及可随机定位的 `.karc` 会话归档格式。

## 支持的 Agent 运行时

| 运行时 | 接入协议 / 传输方式 | 认证与隔离 | 路径覆盖环境变量 |
| --- | --- | --- | --- |
| **Codex** | App Server JSON-RPC（常驻进程池） | 原生 CLI OAuth / API Key；零侵入 `CODEX_HOME` 探测隔离 | `KEPHAL_CODEX` |
| **Claude Code** | 无头 `stream-json` + 控制通道 | 原生 CLI OAuth / API Key / 自定义 Anthropic 与 Magpie 路由 | `KEPHAL_CLAUDE` |
| **Antigravity (AGY)** | ACP（`agy acp`），可回退 `stream-json` | 原生 CLI OAuth；按会话下发模型、思考强度与模式 | `KEPHAL_AGY` |
| **Pi** | 原生无头 JSONL RPC（`pi --mode rpc`） | 多供应商 OAuth / API Key；`--agent-dir` 零侵入隔离 | `KEPHAL_PI` |
| **DimAgent** | 多路复用 `dim-app-server` JSON-RPC 2.0 NDJSON | 原生 CLI OAuth / 独立主目录 daemon | `KEPHAL_DIM` |
| **OpenCode** | ACP（`opencode acp`） | 使用 `opencode auth login` 登录；XDG 配置、数据与缓存目录位于 Kephal 配置档目录；按会话选择 `provider/model` | `KEPHAL_OPENCODE` |

## 快速开始

### 预构建安装包与预发布版本

可从 [GitHub Releases](https://github.com/Viking602/Kephal/releases) 直接下载各平台预构建安装包：

- **Windows（x64）**：`Kephal-Setup-windows-amd64.exe`（单文件安装包，内置 CEF 158 浏览器引擎）
- **macOS（Apple Silicon & Intel）**：已签名并公证的 `Kephal-darwin-arm64.dmg` / `Kephal-darwin-amd64.dmg`
- **Linux（Wayland / XDG — x86_64 & arm64）**：`kephal-linux-amd64.tar.gz` / `kephal-linux-arm64.tar.gz`
- **Arch Linux / Omarchy（x86_64）**：`kephal-<pkgver>-1-x86_64.pkg.tar.zst`

预发布版本（如 `v1.0.0-alpha.1`、`beta`、`rc`）会标记为 GitHub Pre-release，不会覆盖稳定版 `Latest` 标签。如需在应用内接收预发布更新，请在 **设置 → 关于 → 包含预发布版本** 中开启。

### 环境要求

- **Zig 0.17.1**
- **GUI 构建依赖** — FreeType、HarfBuzz、fontconfig 与 Vulkan 头文件及 loader（macOS / Linux；Windows 运行时使用原生 Direct3D 11，构建期需要 MSYS2 FreeType、HarfBuzz 与 Vulkan 头文件；NixOS 上请在 `nix develop` 中执行全部构建命令）
- **Git**
- 至少安装并登录一个受支持的 Agent CLI（Codex、Claude Code、AGY、Pi、DimAgent 或 OpenCode）
- *（可选）* Chrome 或 Chromium（用于外部 Web 验证任务）

### 从源码构建与运行

内置终端在运行时加载 `libghostty-vt` 库。构建脚本从 `scripts/ghostty-vt.pin` 下载固定版本，校验 SHA-256，并放在 `kephal-gui` 旁边。要使用本地构建的库，请把 `KEPHAL_GHOSTTY_VT_LIB` 设为该库的路径。

#### Windows（PowerShell）

```powershell
git clone https://github.com/Viking602/Kephal.git
cd Kephal
pwsh scripts\build-gui-windows.ps1                                   # -> bin\kephal-gui.exe
cd daemon; zig build -Doptimize=ReleaseFast -Dwindows-gui=true; cd ..
Copy-Item daemon\zig-out\bin\kephal.exe bin\kephal.exe
.\bin\kephal.exe
```

生成 Windows 单文件安装程序

```powershell
.\packaging\windows\package-windows.ps1         # -> dist/Kephal-Setup-windows-amd64.exe（单文件安装包，内含 CEF 158 浏览器引擎）
.\packaging\windows\package-windows.ps1 -Dev    # -> dist/Kephal-Dev-Setup-windows-amd64.exe
```

双击安装包后，安装程序会优先识别已登记的旧版。确认目录后点击「是」即可安装或覆盖旧版，保留会话和设置。点击「否」可选择其他目录，点击「取消」退出。要更新解压使用的旧版，请选择包含 `kephal.exe` 的目录。首次安装默认使用 `%LOCALAPPDATA%\Programs\Kephal`。可从 Windows 的「已安装的应用」中卸载。

静默安装支持 `/S` 或 `-silent`，可搭配 `-dir <目录>`、`-no-launch` 和 `-no-shortcuts`。请先关闭目标目录中正在运行的程序。仅需解压时使用 `-extract-only -dir <目录>`，不会写入注册表或创建快捷方式。

#### macOS

```bash
git clone https://github.com/Viking602/Kephal.git
cd Kephal
bash packaging/macos/package-macos.sh  # -> bin/Kephal.app + dist/Kephal-darwin-<arch>.dmg（内置 CEF 158 浏览器引擎）
# 加上 --dev 可构建 Kephal Dev，加上 --no-dmg 仅生成 .app 包
```

也可直接从源码启动而无需打包 `.app`：

```bash
make build          # -> bin/kephal、bin/kephal-gui、bin/kephal-browser-engine
./bin/kephal gui
```

> **macOS 打包选项：** 设置 `KEPHAL_SKIP_BROWSER_BUNDLE=1` 可跳过将 Spotify CEF 158 打包进 `Contents/Helpers`。如需正式分发签名，可设置 `KEPHAL_SIGN_IDENTITY`（及可选的 `KEPHAL_HARDENED_RUNTIME=1`、`KEPHAL_ENTITLEMENTS`）。

#### Linux

```bash
git clone https://github.com/Viking602/Kephal.git
cd Kephal
make build          # -> bin/kephal、bin/kephal-gui、bin/kephal-browser-engine
./bin/kephal gui
```

构建 Linux 发布产物：

```bash
bash packaging/linux/package-linux.sh        # -> dist/kephal-linux-<arch>.tar.gz（加 --keep-appdir 另存 AppDir 目录）
bash packaging/linux/package-linux-arch.sh   # -> dist/kephal-<version>-1-<arch>.pkg.tar.zst（pacman 软件包，需要 makepkg 或 docker）
```

### 基本使用流程

1. 打开 **设置 → 运行时**，确认本机已安装的 Agent CLI 已被检测（也可在应用内发起 OAuth 登录或配置自定义模型供应商）。
2. 导入一个已有提交的 Git 仓库（或纯本地目录）。
3. 创建会话并发送任务。Kephal 会自动创建独立分支和 worktree，实时展示思考过程与工具轨迹，并在右侧「工作区」面板呈现 Diff、验证记录、协作任务与浏览器证据。
4. 在底部打开集成终端抽屉执行命令。若希望退出桌面窗口后继续保持会话与终端存活，先运行 `kephal daemon` 启动独立后台，再使用同一数据目录打开 `kephal gui`。

## CLI 入口与独立后台

单一 `kephal` 可执行文件涵盖桌面界面、常驻后台、诊断、远程中继与全部内置 MCP 入口：

| 命令 | 说明 |
| --- | --- |
| `kephal` / `kephal gui` | 启动原生桌面工作台（每个数据目录严格单实例，作为独立常驻后台的纯 IPC 客户端）。 |
| `kephal --mode <desktop\|tui\|terminal>` | 本次启动以指定模式打开窗口：桌面、TUI 或纯终端。`kephal gui` 后也可使用该参数。已保存的模式不变。 |
| `kephal daemon [--exit-with-parent]` | 独立运行常驻后台 daemon。使用 `--exit-with-parent` 时，标准输入关闭后 daemon 停止。 |
| `kephal flow <ls\|inspect\|run\|wait\|status\|resolve\|resume\|cancel\|shim\|trust>` | 无头执行、观测与控制 DAG 工作流（别名 `kephal dag`），自动按需脱离拉起后台 daemon。 |
| `kephal node <ls\|inspect\|run>` | 发现并从命令行直接运行单个可复用节点插件（Agents-as-CLI）。 |
| `kephal doctor` | 以 JSON 输出沙箱、Computer Use 驱动、更新器与已检测运行时的诊断结果。 |
| `kephal version` / `kephal --version` | 输出版本号与构建指纹。 |
| `kephal ping` | 向运行中的 daemon 发送 ping 并输出回复。 |
| `kephal ctl <METHOD> [JSON\|-]` | 调用一个 daemon IPC 方法并输出 JSON 回复。`-` 表示从标准输入读取 JSON 参数。`--command-id` 使重试的变更只执行一次。 |
| `kephal ctl restart [--force]` | 重启该数据目录的 daemon。daemon 有进行中的工作时拒绝重启。使用 `--force` 时，daemon 取消进行中的工作并停止，然后启动新的 daemon。 |
| `kephal history [THREAD] [--list] [--limit N] [--markers] [--plain] [--json] [--top]` | 以文本、关键标记表或 JSON 输出会话内容。`--list` 列出全部会话。 |
| `kephal relay <status\|pair\|revoke>` | 显示中继状态；将本机配对为对端客户端（`--qr`，或 `--relay` 与 `--code`；可选 `--name`、`--connect`、`--out FILE`）；撤销已配对的对端（`--peer`）。 |
| `kephal mcp` | `kephal` 工作区协作、提问与子 Agent MCP 服务（stdio）。 |
| `kephal browser-mcp` | `kephal_browser` 内嵌 CEF 158 浏览器控制 MCP 服务（stdio）。 |
| `kephal computer-mcp` | `kephal_computer` 桌面自动化 MCP 服务（stdio，含安全输入防护）。 |

全部命令支持 `--data-dir DIR`。MCP 模式另外读取 `--token` 与 `--thread-id`。浏览器引擎是独立的可执行文件 `kephal-browser-engine`（位于 `bin/`），由 daemon 启动。

```bash
# 运行环境诊断与状态快照
kephal doctor
kephal ctl snapshot
```

## 无头 DAG 编排（CLI 与外部 MCP）

Kephal 的工作流与节点插件支持在不开 GUI 的情况下由外部编程 Agent（如 Claude Code、Codex）或脚本无头调用。全部入口均会按需自动拉起独立后台 `kephal daemon`，并统一采用**两段式调用模型**：

1. **受理回执**：启动后，`kephal flow run` / `kephal node run` 立即在 stdout 首行输出 `status: started` 与 `run_id: <id>`（`kephal mcp --external` 在客户端声明 `io.modelcontextprotocol/tasks` 时返回 `CreateTaskResult`，否则返回 `status: started` 与 `run_id`）。调用方退出或被超时终止不会取消后台运行；只有显式执行 `kephal flow cancel <run_id>` 才会取消。
2. **完成通知**：运行结束或需要交接时，stdout（或 `tasks/get` / `flow_wait`）交付包含 `ports`、`summary`、`artifacts` 的精简摘要块。CLI 退出码语义明确：`0`（全部终态端口属于 `success_ports`）、`3`（完成但含负面/非成功端口）、`2`（交接：`waiting_human` 或 `--wait-timeout` 到时仍 `running`）、`1`（引擎失败或参数错误）。

### 后台命令用法

由于外部 Agent 的单次命令行工具通常有较短的默认超时（例如 Claude Code 默认 2 分钟），推荐将长耗时工作流作为后台命令配合 `--wait-timeout 0` 执行：

```bash
# 推荐用于 Agent 后台命令执行（不设客户端等待上限，进程退出时由宿主通知主 Agent）
kephal flow run pr_merge --goal "验收并合并会话归档修复" --wait-timeout 0

# 前台有限等待（非 TTY 管道默认 100s，交互式 TTY 默认不限）
kephal flow run bug_fix --goal "修复存储层竞态" --wait-timeout 100s
kephal flow wait <run_id>           # 重新挂接并等待完成
kephal flow status <run_id> -w      # 在交互终端实时渲染树状进度
```

对于不支持 MCP Tasks 扩展的客户端（如 Codex），先调用 `flow_run`（立即返回 `run_id`），再调用 `flow_wait(run_id)`（默认最多等 50 秒并周期性推送 `notifications/progress` 保活）。

### 人工门禁（方案 A → 方案 B）

当工作流运行到 `human` 门禁节点时：

1. **方案 A（原地等待）**：Kephal 发送系统桌面通知并暂停节点，同时在 GUI 画布审批卡片与 `kephal flow status -w` 中实时显示。在 `--human-timeout`（非 TTY 默认 `5m`，TTY 默认不限）内审批放行即可无感续跑。
2. **方案 B（超时交接）**：超过 `--human-timeout`（或设置 `--human-timeout 0s` 立即交接）后，CLI 以退出码 `2` 返回 `status: waiting_human`、`blocked_node`、`available_ports` 与精确的 `resume_cmd`（MCP Tasks 同样返回交接报文）。向用户确认决策后执行续跑：

```bash
kephal flow resolve <run_id> [node_id] --port <port> --note "LGTM" --wait
```

仓库内 `.kephal/{flows,nodes}/` 目录下的项目级包在执行前需要本机交互式信任确认（运行 `kephal flow trust <flow|path>` 或在 GUI 弹窗确认）。

## 隔离（沙箱）

Kephal 可以把它启动的所有 Agent 放进系统级沙箱运行，包括对话会话、CLI 终端标签页、DAG
Agent 与 Shell 节点以及子 Agent。在 **设置 → 隔离** 中选择后端；页面会检测已安装的工具，
并显示其路径与版本。

- Linux：Bubblewrap（bwrap）、Landlock、Podman、Docker、Firejail、nsjail、systemd-run。
- macOS：sandbox-exec。
- Windows：可检测，暂不支持。

默认为 **不隔离（宿主机）**。启用后，Agent 可写项目，系统只读，并获得私有的 `/tmp` 与空的
`$HOME`；只有它自己的 CLI、配置目录、hook shim、MCP 配置和 Kephal IPC socket 会被挂载回来。
网络（默认开启）、SSH agent、GPU、额外路径和按项目覆盖都可配置。DAG 节点的 `sandbox_cfg`
由所选后端执行；在“不隔离”下这些节点会在宿主机运行并显示 *降级* 警告。后端缺失时启动会
直接失败，而不会回退到宿主机。后端矩阵、策略映射与各系统限制见
[docs/sandboxing.md](docs/sandboxing.md)。

## 内置 MCP 服务

Kephal 为活跃回合自动签发限定作用域的会话通行证，并注册三个内置 MCP 服务：

- **`kephal`** — 工作区协作与跨 Agent 编排：
  - 交互式提问：`ask_user`（渲染原生单选 / 多选 / 自定义输入卡片）
  - 跨 Agent 子代理：`list_agents`、`delegate_task`、`subagent_status`、`subagent_wait`、`subagent_followup`、`subagent_cancel`
  - 并行会话与跨项目交接：`thread_list`、`session_claim_files`、`session_release_files`、`message_send`、`session_messages`、`task_status`、`artifact_read`、`artifact_publish`
  - 插件扩展工具：自动暴露由 **moejs** 插件贡献的 `plugin_*` 工具
- **`kephal_browser`** — 基于 CEF 158 的渐进式浏览器自动化工具（`list_tools`、`call_tool`），支持带稳定元素引用的无障碍树快照与密码/敏感字段自动脱敏。
- **`kephal_computer`** — 渐进式桌面自动化工具（`list_tools`、`call_tool`），内置操作系统级密码与安全输入模式防护。

## 配置与数据目录

- **Release 版本**默认使用 `~/.kephal`（Windows 下为 `%USERPROFILE%\.kephal`）存放 SQLite 数据库、worktree、日志、浏览器资料与工件。
- **Dev 版本**（在 `daemon/` 中使用 `zig build -Ddev=true` 构建，或给打包脚本传 `--dev` / `-Dev`，或运行时设置 `KEPHAL_DEV=1` / `KEPHAL_CHANNEL=dev`）使用 `~/.kephal-dev` 与正式版完全隔离，同时可只读复用正式版已下载的 CEF 浏览器运行时。
- 随时可通过 `--data-dir <PATH>` 或环境变量 `KEPHAL_DATA_DIR` 指定自定义数据目录。

### 常用环境变量

| 环境变量 | 说明 |
| --- | --- |
| `KEPHAL_DATA_DIR` | 指定 SQLite 数据库、worktree 与工件存储目录。 |
| `KEPHAL_DEV` / `KEPHAL_CHANNEL` | 设置 `KEPHAL_DEV=1` 或 `KEPHAL_CHANNEL=dev` 切换至隔离的 Dev 数据目录。 |
| `KEPHAL_CODEX`、`KEPHAL_CLAUDE`、`KEPHAL_AGY`、`KEPHAL_PI`、`KEPHAL_DIM` | 手动指定各 Agent 运行时 CLI 可执行文件路径。 |
| `KEPHAL_OPENCODE` | 指定 `opencode` 可执行文件路径。设置项 `runtimes.opencode.executable` 优先。 |
| `KEPHAL_AGY_TRANSPORT` | 设为 `stream-json` 可从 `agy acp` 回退到旧版 print 模式。 |
| `KEPHAL_CHROME` | 指定外部 Web 验证使用的 Chrome / Chromium 可执行文件路径。 |
| `KEPHAL_TERN` | 指定 CLI 工作台使用的 `tern` 可执行文件路径。 |
| `KEPHAL_BROWSER_OUT_OF_PROCESS` | 在 Windows 上设为 `0` 时改由 `kephal gui` 进程内托管 CEF 引擎（后台 `kephal daemon` 保持零 CEF 依赖并经同一 socket 自动接入）。 |
| `KEPHAL_WAIT_TIMEOUT` / `KEPHAL_HUMAN_TIMEOUT` | 覆盖 CLI 默认的 `--wait-timeout`（非 TTY 默认 100s）与 `--human-timeout`（非 TTY 默认 5m）。 |
| `KEPHAL_DAEMON_IDLE_TIMEOUT` | 覆盖常驻后台 daemon 默认 10 分钟的空闲自动退出时间。 |
| `KEPHAL_RELAY_URL` / `KEPHAL_RELAY_KEY` | 配置 `kephal relay` 的中继服务地址与可选注册密钥。 |

## 目录结构

```text
.
├── daemon/src/              # 纯 Zig `kephal` 可执行文件：后台 daemon、CLI 与 MCP stdio 桥
│   ├── core/                # 单线程 Core Actor 中枢与领域 RPC 路由（IPC v1 + v2）
│   ├── runtime/             # Agent 适配器：codex、claude、acp（agy、opencode）、pi、dim 及探测、认证与升级
│   ├── store/               # SQLite WAL 存储、六域分段缓存、VACUUM/空闲压缩、迁移与 .karc 归档
│   ├── pty/                 # 跨平台 PTY 宿主（openpty / ConPTY）与续接环形缓冲
│   ├── workspace/           # Git worktree、Diff、回合归属与路径隔离文件读写
│   ├── browser/             # 浏览器引擎 sidecar 协调、CDP/AXTree 代理与策略
│   ├── cua/                 # Computer Use (CUA) 驱动发现与状态探测
│   ├── tern_dag/            # Tern 终端标签、DAG 工作流引擎、看板与 Studio 门户
│   ├── subagent/            # 子 Agent 协调、文件锁、同级消息与工件发布
│   ├── ext/                 # Skills、MCP 服务与生命周期 Hook（只读探测宿主 CLI 目录）
│   ├── providers/           # 模型供应商目录、本地回环代理与 OAuth
│   ├── relay/               # SPAKE2 配对与端到端加密中继
│   ├── github/              # 基于 `gh` CLI 的 PR 与 Issue 面板
│   ├── sandbox/             # 操作系统沙箱探测、策略预览与自检
│   ├── judge/               # System-1 判断 HTTP 客户端
│   ├── net/                 # 出站 HTTP / HTTP2 / SSE 客户端（libcurl / WinHTTP）
│   ├── mcp/                 # MCP stdio 与本地 IPC 之间的桥（`mcp`、`browser-mcp`、`computer-mcp`）
│   └── updater/             # GitHub 发布检查、SHA-256 校验与原子自替换
├── gui/src/                 # 纯 Zig `kephal-gui` 桌面应用（Windows 为 Direct3D 11，macOS/Linux 为 Vulkan 1.3，无 Web 技术栈）
│   ├── gpu/                 # Direct3D 11 与 Vulkan 1.3 渲染器、着色器、滚动缓存与 GPU 资源管理
│   ├── ui/                  # Atelier Liquid Glass 控件、主题、文本排版与场景编译
│   ├── views/               # workbench、workspace、studio（看板与 DAG 画布）与设置页
│   ├── core/                # 布局引擎、几何、动效弹簧与虚拟列表
│   ├── rich/                # Kubai 图标、SVG、Markdown、语法高亮、图像与 `libghostty-vt` 终端
│   ├── app/                 # Daemon IPC 客户端、协议类型、偏好设置与异步工作线程
│   ├── desktop/             # 窗口壳层、动作分发、壁纸与通知
│   └── platform/            # Windows (win32)、macOS 与 Linux (Wayland) 窗口后端
├── browser-engine/src/      # 纯 Zig 独立进程 CEF 158 引擎（`kephal-browser-engine`）
├── installer/src/           # 纯 Zig 单文件自解压 Windows 安装器
├── shared/src/              # 共享 IPC 传输、分帧、协议类型与共享内存环形缓冲
├── protocol/                # IPC 线协议契约与 RPC 黄金样例
├── assets/                  # 品牌标识、图标、供应商目录与 Tern Studio 页面
├── third_party/             # 内置 C 源码：sqlite3、zstd、qrcodegen
├── packaging/               # Linux（tar.gz / AppDir / pacman）、macOS（.app / DMG）与 Windows 安装包
├── scripts/                 # 各平台 GUI 构建脚本、着色器编译与 libghostty-vt 拉取脚本
├── design.md                # Atelier UI 设计语言与 GPU 性能工程规范
└── docs/acceptance.md       # V1 实施验收记录
```

## 开发与测试

```bash
make build          # 全部二进制产物输出到 bin/（可单独执行 build-daemon、build-gui、build-browser-engine、build-installer）
make test           # 全部测试套件（可单独执行 test-shared、test-daemon、test-browser-engine、test-installer、test-gui）
```

设置 `KEPHAL_VERSION=<semver>`（或在精确 git tag 上构建）即可写入发布版本号；单个组件可用 `zig build -Dversion=<semver>`。

更多工程文档：
- [Atelier UI 设计语言与工程规范（`design.md`）](design.md)
- [IPC 与线协议契约（`protocol/README.md`）](protocol/README.md)
- [无头 DAG 编排规范（`docs/headless-dag-orchestration.md`）](docs/headless-dag-orchestration.md)
- [生命周期 Hook 说明（`docs/lifecycle-hooks.md`）](docs/lifecycle-hooks.md)
- [操作系统沙箱说明（`docs/sandboxing.md`）](docs/sandboxing.md)
- [终端分屏规范（`docs/terminal-panes.md`）](docs/terminal-panes.md)
- [V1 实施验收记录（`docs/acceptance.md`）](docs/acceptance.md)

## 开源协议

本项目基于 [MIT License](LICENSE) 开源。Copyright © 2026 Viking602.
