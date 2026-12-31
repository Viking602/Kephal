<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/brand/lockup-horizontal-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="assets/brand/lockup-horizontal-light.svg">
  <img alt="Kephal" src="assets/brand/lockup-horizontal-dark.svg" height="56">
</picture>

<p><strong>使用纯 Zig 构建的原生本地多 Agent 开发工作台。</strong></p>

<p>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MITNC--1.0-red.svg" alt="License: MITNC-1.0"></a>
  <img src="https://img.shields.io/badge/Zig-0.18--dev-F7A41D.svg?logo=zig&logoColor=white" alt="Zig 0.18-dev">
  <img src="https://img.shields.io/badge/Windows-0078D4.svg?logo=data%3Aimage%2Fsvg%2Bxml%3Bbase64%2CPHN2ZyB4bWxucz0iaHR0cDovL3d3dy53My5vcmcvMjAwMC9zdmciIHZpZXdCb3g9IjAgMCAyNCAyNCIgZmlsbD0iI2ZmZmZmZiI%2BPHBhdGggZD0iTTIgMmg5LjN2OS4zSDJWMnptMTAuNyAwSDIydjkuM2gtOS4zVjJ6TTIgMTIuN2g5LjNWMjJIMnYtOS4zem0xMC43IDBIMjJWMjJoLTkuM3YtOS4zeiIvPjwvc3ZnPg%3D%3D" alt="Windows">
  <img src="https://img.shields.io/badge/macOS-2B2B2B.svg?logo=apple&logoColor=white" alt="macOS">
  <img src="https://img.shields.io/badge/Linux-3B4252.svg?logo=linux&logoColor=FCC624" alt="Linux">
</p>

<p>
  <a href="README.md">English</a> · <strong>简体中文</strong>
</p>

</div>

---

**Kephal** 是一个由 GPU 加速的纯 Zig 原生桌面多 Agent 工程工作台。桌面客户端通过本地 IPC 连接常驻后台 daemon，即使关闭桌面窗口，会话、隔离的 Git worktree、验证任务、DAG 工作流与终端分屏依然可以持续运行，并在重新打开后无损续接。

## 核心特性

- **多运行时统一编排** — 在同一工作台中并行调度 **Codex**、**Claude Code**、**Antigravity (AGY)**、**Pi**、**DimAgent** 与 **OpenCode**，支持常驻进程池、零侵入配置隔离、应用内原生 OAuth 登录与 CLI 安装/升级、按回合隔离执行运行时（切换会话 Agent 仅作用于后续新回合，不改写历史执行记录）、按会话选择模型与思考强度、实时执行轨迹、回合中引导（steer）、可拖拽排序的消息队列、上下文用量上涨与压缩动效、配额监控，以及按需开启的进程 CPU / 内存 / GPU 监控。
- **跨 Agent 委派与侧边栏子智能体对话** — 支持通过 `@agent` 或内置 MCP 工具（`delegate_task`、`subagent_wait`、`subagent_followup`）跨运行时委派子任务；右侧工作区内置独立的 **子智能体** 标签页，以类侧边聊天体验完整呈现子会话的思考过程、工具卡片、Markdown 与追问交互；同项目并行会话可通过文件锁（`session_claim_files`）与双向消息协作，并支持跨项目契约交接与最多三轮自动修正的 **Claude 审查**闭环。
- **隔离 Git Worktree、实时文件监听与 GitHub 停靠栏** — 每个会话均可运行在独立分支与 Git worktree 中（同时支持纯目录模式与多目录工作区链接）。内置原生操作系统文件系统监听器（`ReadDirectoryChangesW` / `kqueue` / `inotify`），自动增量更新文件树并保持已展开目录状态，支持右键手动刷新与路径隔离的危险删除（`file.delete`）；提供语法高亮读文件卡片、内联富媒体/SVG/Markdown 预览、单栏 / 并排回合差异对比、Git Log 与分支管理，以及右侧停靠栏中的 PR / Issue / CI 状态视图。
- **原生 VT 终端与 CLI 工作台** — 内置 `libghostty-vt` 终端内核，由 Zig 原生 GPU 渲染器直接绘制，支持分屏、滚动历史、终端内活跃 Agent 自动识别（动态切换 Agent 图标并在侧栏单行汇总进行中 Agent 与普通终端会话）、**OSC 7501** 程序状态协议（实时运行/等待审批/进度/完成/异常状态展示）与 daemon 断线续接；同时提供 **CLI 工作台**模式，内置任务看板、终端标签页与原生 **DAG 工作流**编排画布。
- **纯 Zig 内嵌浏览器与桌面自动化** — 集成**纯 Zig 实现的 CEF 158** 独立进程浏览器引擎（`browser-engine/`），在运行时加载 CEF C API（`dlopen` / `LoadLibraryExW`）并通过零拷贝共享内存传帧；支持基于 Chrome 的 Web 断言与截图取证，以及带密码框 / 安全输入拦截保护的渐进式 **Computer Use (CUA)**。
- **内置 MCP、自定义模型供应商与生命周期 Hook** — 提供绑定活跃回合权限的三大内置 MCP 服务（`kephal`、`kephal_browser`、`kephal_computer`）；支持自定义 OpenAI Responses、OpenAI Chat Completions、Anthropic Messages、Google Gemini、OpenCode Go（本机已安装 OpenCode 时自动合并归类）与 **Magpie** 本地网关供应商，内置统一模型显示名解析与本地回环协议桥接；默认在 Codex、DimAgent、Pi 与 OpenCode 间共享 Codex OAuth（其余 OAuth 严格隔离）；支持生命周期 Hook（`hook-shim`，详见 [docs/lifecycle-hooks.md](docs/lifecycle-hooks.md)）、Skills、宿主 MCP 探测与 Pi 扩展市场兼容。
- **[局域网和 Tailscale 远程会话](docs/tailnet.md)** — 在两台电脑上点侧栏的 **全部项目 → 自动发现**。首次连接由目标电脑确认。项目列表中的 **本机** 和其他电脑可分别展开，点会话继续聊天，点项目右侧的笔新建对话。
- **端到端加密远程中继（E2EE Relay）** — 通过二维码或 SPAKE2 配对（`kephal relay`），无需暴露本地端口即可从远端设备加密连接并调用本机 daemon。
- **Atelier 悬浮岛屿原生界面与系统通知** — 基于项目自研的 Zig 渲染后端（`gui/src/gpu/`、`gui/src/ui/` — Windows 原生 **Direct3D 11 + DXGI `Present1`**，macOS 使用 **AppKit + Core Animation**，Linux Wayland 使用 **Vulkan 1.3**）打造，具备光学校准的 Liquid Glass 玻璃材质、7 套主题（**FireFly**、**Nebula Glass**、**Graphite**、**Velvet Eclipse**、**Glacier Violet**、**Wonder Horizon**、**Aurora Slate**）、明暗模式切换、中英双语界面、Kubai 分层动态图标、**ProMotion 120 Hz VRR** 丝滑滚动与零拷贝 `scroll_blit`、带流畅入场/选中/提交动画的底部 `ask_user` 与审批卡片、系统原生桌面通知（Windows 原生 WinRT Toast + AUMID 注册、macOS UserNotifications、Linux freedesktop），以及严格的**静息 0 FPS** GPU 性能控制。
- **本地优先 SQLite 存储与自动压缩** — 采用 SQLite WAL 与六域分段缓存，支持真实 `VACUUM` 与空闲自动压缩，以及可随机定位的 `.karc` 会话归档格式。

## 支持的 Agent 运行时

| 运行时 | 接入协议 / 传输方式 | 认证与隔离 | 路径覆盖环境变量 |
| --- | --- | --- | --- |
| **Codex** | App Server JSON-RPC 2.0（`codex app-server --listen stdio://`，常驻进程池） | 原生 CLI OAuth（可共享给 DimAgent、Pi 与 OpenCode）/ API Key / 自定义供应商协议桥接；零侵入 `CODEX_HOME` 隔离 | `KEPHAL_CODEX` |
| **Claude Code** | 无头 `stream-json` + 控制通道 | 原生 CLI OAuth / API Key / 自定义 Anthropic、OpenAI 与 Magpie 协议桥接 | `KEPHAL_CLAUDE` |
| **Antigravity (AGY)** | ACP（`agy acp`），可回退 `stream-json` | 严格隔离的原生 CLI OAuth；按会话下发模型、思考强度与模式 | `KEPHAL_AGY` |
| **Pi** | 原生无头 JSONL RPC（`pi --mode rpc`） | 多供应商 OAuth、API Key 与共享 Codex OAuth；`--agent-dir` 零侵入隔离 | `KEPHAL_PI` |
| **DimAgent** | 多路复用 `dim-app-server` JSON-RPC 2.0 NDJSON | 原生 CLI OAuth、共享 Codex OAuth 与自定义供应商；独立配置档 daemon | `KEPHAL_DIM` |
| **OpenCode** | App Server（`opencode serve` 本地回环 HTTP/1.1 + SSE） | `opencode auth login`、内置免费模型、自动合并 OpenCode Go 与共享 Codex OAuth；XDG 配置/数据/缓存/状态目录隔离在 Kephal 配置档内；原生 `permission.asked` 审批 | `KEPHAL_OPENCODE` |

Kephal 启动的 Codex 将会话和 SQLite 状态保存在 `<dataDir>/runtime-profiles/codex/`。工作台对话使用 `home`，专用 Codex 终端使用 `cli`，标题与看板任务使用 `ephemeral`，模型与用量探测使用 `probe`。文件登录可通过 `auth.json` 链接复用。旧对话若无法直接恢复，Kephal 会从工作台历史补回上下文，保留原生 Codex 中的既有记录。普通 Shell 中手动启动的 Codex 仍沿用 Shell 自身的配置。

## 快速开始

### 预构建安装包与预发布版本

可从 [GitHub Releases](https://github.com/Viking602/Kephal/releases) 直接下载各平台预构建安装包：

- **Windows（x64）**：`Kephal-Setup-windows-amd64.exe`（纯 Zig 单文件安装包，内置 CEF 158 浏览器引擎）
- **macOS（Apple Silicon，ARM64）**：已签名并公证的 `Kephal-darwin-arm64.dmg`
- **Linux（Wayland / XDG — x86_64 & arm64）**：`kephal-linux-amd64.tar.gz` / `kephal-linux-arm64.tar.gz`
- **Arch Linux / Omarchy（x86_64）**：`kephal-<pkgver>-1-x86_64.pkg.tar.zst`

预发布版本（如 `v1.0.0-alpha.1`、`beta`、`rc`）会标记为 GitHub Pre-release，不会覆盖稳定版 `Latest` 标签。如需在应用内接收预发布更新，请在 **设置 → 关于 → 包含预发布版本** 中开启。

[发布工作流](.github/workflows/release.yml) 每天 UTC 00:00 检查 `main`。若当前提交尚未发布过夜间版，就以短提交 ID 作为版本号，按 `nightly-<短提交 ID>` 标签发布 GitHub 预发布版。相同提交已发布时，跳过全部打包任务。应用内更新器按语义版本比较，请在 [GitHub Releases](https://github.com/Viking602/Kephal/releases) 下载夜间版。

合入 `main` 的每个 PR 都必须通过 **Release packages** 检查。每次预合并都会构建并验证 Linux 和 Windows 安装包。PR 和合并队列通过 [macOS 改动检测](.github/scripts/macos_changes.py) 识别原生代码、共享文件中的 Mac 专用逻辑、构建配置和打包改动。文档和普通业务改动跳过 Mac。无法比较代码时会保留 Mac 检查。需要时由 Apple Silicon Mac 完成测试，并构建一个临时签名的 ARM64 DMG。正式发布使用 Apple Developer ID 签名并公证。

Linux 运行器用 Zig 交叉编译 Windows x64 程序和测试，在 Wine 下运行兼容的测试，并验证安装包解压和 DLL 加载。依赖 Windows 原生网络、系统服务或安装界面的测试需要在 Windows 上运行。

仓库所有者的 `main` 夜间构建、版本标签推送和在 `main` 上手动触发的 Release 都直接使用 [`namespace-profile-vk-mac`](https://namespace.so/docs/solutions/github-actions)，所有者重跑时也使用同一配置。运行器构建 ARM64 DMG，使用临时钥匙串签名并提交 Apple 公证。任务结束时清理钥匙串和公证密钥。

PR 和 `main` 常规 CI 优先申请 GitHub 托管的 `macos-15`，推送到 `main` 时沿用相同的改动检测。对于仓库所有者本人提交并触发的同仓库 PR，以及本人触发的 `main` 常规 CI，Mac 任务排队满 5 分钟后，监控任务连续两次确认仍未分配机器才会取消排队。若排队超时或 GitHub 明确报告分配失败，本轮工作流结束后会自动使用 `namespace-profile-vk-mac` 重试一次。

手动重跑检查、其他贡献者、合并队列和内存基准测试只用 GitHub 托管机器。编译失败、测试失败和手动取消都不会触发回退。

### 环境要求

- **Zig `0.18.0-dev.2038+a539e62dd`** — 请使用 [仓库锁定的 Zig 版本](.zigversion)。首次构建 GUI 时，Zig 会按包清单中的地址和哈希下载 ZUI 0.1.7、ZUI Kit 0.1.4 和构建工具。
- **GUI 构建依赖** — 三个平台均需 FreeType 和 HarfBuzz（Windows 使用 MSYS2）。Linux 还需要 fontconfig、Vulkan 头文件及加载器。NixOS 上请在 `nix develop` 中执行构建命令。
- **Git**
- 至少安装并登录一个受支持的 Agent CLI（Codex、Claude Code、AGY、Pi、DimAgent 或 OpenCode）
- *（可选）* Chrome 或 Chromium（用于外部 Web 验证任务）

### 从源码构建与运行

内置终端在运行时动态加载 `libghostty-vt`。构建脚本会从 `scripts/ghostty-vt.pin` 下载固定版本、校验 SHA-256 并放到 `kephal-gui` 同级目录；如需使用本地编译产物，可设置环境变量 `KEPHAL_GHOSTTY_VT_LIB`。

#### Windows（PowerShell）

```powershell
git clone https://github.com/Viking602/Kephal.git
cd Kephal
pwsh scripts\build-gui-windows.ps1                                   # -> bin\kephal-gui.exe
cd daemon; zig build -Doptimize=ReleaseFast -Dwindows-gui=true; cd ..
Copy-Item daemon\zig-out\bin\kephal.exe bin\kephal.exe
.\bin\kephal.exe
```

生成 Windows 单文件安装程序：

```powershell
.\packaging\windows\package-windows.ps1         # -> dist/Kephal-Setup-windows-amd64.exe（内含 CEF 158 浏览器引擎）
.\packaging\windows\package-windows.ps1 -Dev    # -> dist/Kephal-Dev-Setup-windows-amd64.exe
```

安装包会自动识别已登记的旧版目录。点击「是」即可原位安装或升级并保留会话与配置；点击「否」可另选目录；点击「取消」退出。首次安装默认写入 `%LOCALAPPDATA%\Programs\Kephal`，并自动登记 Windows「已安装的应用」与开始菜单快捷方式以支持原生桌面通知。

静默安装支持 `/S` 或 `-silent`（可选 `-dir <目录>`、`-no-launch`、`-no-shortcuts`，或使用 `-extract-only -dir <目录>` 生成便携版，执行前请先关闭运行中的旧版进程）。

#### macOS（仅支持 Apple Silicon）

```bash
git clone https://github.com/Viking602/Kephal.git
cd Kephal
bash packaging/macos/package-macos.sh  # -> bin/Kephal.app + dist/Kephal-darwin-arm64.dmg（内置 CEF 158 浏览器引擎）
# 加上 --dev 可构建 Kephal Dev，加上 --no-dmg 仅生成 .app 包
```

也可直接从源码启动：

```bash
make build          # 本地快速混合构建 -> bin/kephal、bin/kephal-gui、bin/kephal-browser-engine
./bin/kephal gui
```

> **macOS 打包选项：** 设置 `KEPHAL_SKIP_BROWSER_BUNDLE=1` 可跳过将 Spotify CEF 158 打包进 `Contents/Helpers`。正式分发可设置 `KEPHAL_SIGN_IDENTITY`（及可选 `KEPHAL_HARDENED_RUNTIME=1`、`KEPHAL_ENTITLEMENTS`）进行 Developer ID 签名。

#### Linux

```bash
git clone https://github.com/Viking602/Kephal.git
cd Kephal
make build          # 本地快速混合构建 -> bin/kephal、bin/kephal-gui、bin/kephal-browser-engine
./bin/kephal gui
```

构建 Linux 发布产物：

```bash
bash packaging/linux/package-linux.sh        # -> dist/kephal-linux-<arch>.tar.gz（加 --keep-appdir 保留 AppDir 目录）
bash packaging/linux/package-linux-arch.sh   # -> dist/kephal-<version>-1-<arch>.pkg.tar.zst（pacman 软件包，需 makepkg 或 docker）
```

### 基本使用流程

1. 打开 **设置 → Agent**（及 **模型供应商**），确认本机已安装的 Agent CLI 已被识别，或在应用内发起 OAuth 登录、配置自定义模型供应商（OpenAI / Anthropic / Gemini / OpenCode Go / Magpie）。
2. 导入一个已有提交的 Git 仓库（或纯本地目录）。
3. 创建会话并发送任务。Kephal 会自动创建独立分支和 worktree，实时流式呈现思考过程与工具轨迹，并在右侧「工作区」面板展示实时文件树、Diff、子智能体会话、验证记录与浏览器取证。
4. 打开集成终端抽屉（或切换到 CLI / 纯终端模式）在 worktree 内直接运行 Shell 或 CLI Agent。若希望关闭桌面窗口后会话和终端继续存活，先运行 `kephal daemon`，再用同一数据目录启动 `kephal gui`。

## CLI 入口与独立后台

单一纯 Zig `kephal` 可执行文件涵盖桌面界面、常驻后台、诊断、远程中继与全部内置 MCP 入口：

| 命令 | 说明 |
| --- | --- |
| `kephal` / `kephal gui` | 启动原生桌面工作台（每个数据目录严格单实例，作为独立常驻后台的纯 IPC 客户端）。 |
| `kephal --mode <desktop\|tui\|terminal>` | 本次启动以指定模式打开窗口：桌面、TUI 或纯终端（`kephal gui` 后同样生效，不修改已保存的默认模式）。 |
| `kephal daemon [--exit-with-parent]` | 独立运行常驻后台 daemon（`--exit-with-parent` 在标准输入关闭时自动退出）。 |
| `kephal flow <ls\|inspect\|run\|wait\|status\|resolve\|resume\|cancel\|shim\|trust>` | 无头执行、观测与控制 DAG 工作流（别名 `kephal dag`），自动按需拉起独立后台 daemon。 |
| `kephal node <ls\|inspect\|run>` | 发现并从命令行直接运行单个可复用节点插件。 |
| `kephal doctor` | 以 JSON 输出沙箱、Computer Use 驱动、更新器与已检测运行时的诊断结果。 |
| `kephal version` / `kephal --version` | 输出版本号与构建指纹。 |
| `kephal ping` | 向运行中的 daemon 发送 ping 并输出回复。 |
| `kephal ctl <METHOD> [JSON\|-]` | 调用单个 daemon IPC 方法并输出 JSON 回复（`-` 从 stdin 读取参数，`--command-id` 保证重试幂等）。 |
| `kephal ctl restart [--force]` | 重启该数据目录对应的 daemon（有进行中任务时默认拒绝，加 `--force` 强制取消并重启）。 |
| `kephal history [THREAD] [--list] [--limit N] [--markers] [--plain] [--json] [--top]` | 以文本、关键标记表或 JSON 输出会话内容（`--list` 列出全部会话）。 |
| `kephal tailnet --help` | 管理局域网和 Tailscale 连接、授权会话、调用已配对的主机。参见[使用说明](docs/tailnet.md)。 |
| `kephal relay <status\|pair\|revoke>` | 查看中继状态、配对本机（`--qr` 或 `--relay` + `--code`），或撤销已配对端（`--peer`）。 |
| `kephal mcp` | `kephal` 工作区协作、提问、子 Agent 与 DAG MCP 服务（stdio）。 |
| `kephal browser-mcp` | `kephal_browser` 内嵌 CEF 158 浏览器控制 MCP 服务（stdio）。 |
| `kephal computer-mcp` | `kephal_computer` 桌面自动化 MCP 服务（stdio，含安全输入防护）。 |

全部命令均支持 `--data-dir DIR`；MCP 桥另读取 `--token` 与 `--thread-id`。浏览器引擎为独立纯 Zig 可执行文件 `kephal-browser-engine`（位于 `bin/`），由 daemon 自动拉起。

```bash
kephal doctor
kephal ctl snapshot
```

## 无头 DAG 编排（CLI 与外部 MCP）

Kephal 的工作流与节点插件支持在不开 GUI 的情况下由外部编程 Agent 或脚本无头调用。全部入口均会按需自动拉起独立后台 `kephal daemon`，并统一采用**两段式调用模型**：

1. **受理回执**：启动后，`kephal flow run` / `kephal node run` 立即在 stdout 首行输出 `status: started` 与 `run_id: <id>`（`kephal mcp --external` 在客户端声明 `io.modelcontextprotocol/tasks` 时返回 `CreateTaskResult`，否则返回 `status: started` 与 `run_id`）。调用方退出或超时不会取消后台运行，只有显式执行 `kephal flow cancel <run_id>` 才会取消。
2. **完成通知**：运行结束或交接时，stdout（或 `tasks/get` / `flow_wait`）交付包含 `ports`、`summary`、`artifacts` 的精简摘要块。退出码含义明确：`0`（全部终态端口属于 `success_ports`）、`3`（完成但落在非成功端口）、`2`（交接：`waiting_human` 或 `--wait-timeout` 到时仍 `running`）、`1`（引擎失败或参数错误）。

### 后台命令用法

```bash
# 推荐用于外部 Agent 后台执行（不设客户端等待上限，进程退出时通知主 Agent）
kephal flow run pr_merge --goal "验收并合并会话归档修复" --wait-timeout 0

# 前台有限等待（非 TTY 管道默认 100s，交互式 TTY 默认不限）
kephal flow run bug_fix --goal "修复存储层竞态" --wait-timeout 100s
kephal flow wait <run_id>           # 重新挂接并等待完成
kephal flow status <run_id> -w      # 在交互终端实时渲染树状进度
```

对于不支持 MCP Tasks 扩展的客户端，先调用 `flow_run`（立即返回 `run_id`），再调用 `flow_wait(run_id)`（默认最多等待 50 秒并周期性发送 `notifications/progress` 保活）。

### 人工门禁（方案 A → 方案 B）

当工作流运行到 `human` 门禁节点时：

1. **方案 A（原地等待）**：Kephal 发送系统桌面通知并暂停节点，同时在 GUI 画布审批卡片与 `kephal flow status -w` 中实时显示；在 `--human-timeout`（非 TTY 默认 `5m`，TTY 默认不限）内放行即可无感续跑。
2. **方案 B（超时交接）**：超过 `--human-timeout`（或设置 `--human-timeout 0s` 立即交接）后，CLI 以退出码 `2` 返回 `status: waiting_human`、`blocked_node`、`available_ports` 与精确的 `resume_cmd`：

```bash
kephal flow resolve <run_id> [node_id] --port <port> --note "LGTM" --wait
```

仓库内 `.kephal/{flows,nodes}/` 目录下的项目级包执行前需先完成本机信任确认（`kephal flow trust <flow|path>` 或 GUI 确认弹窗）。

## 隔离（沙箱）

Kephal 可将启动的全部 Agent 放入系统级沙箱运行（含对话会话、CLI 终端标签页、DAG 节点及子 Agent）。可在 **设置 → 隔离** 中查看已安装后端路径与版本并选择后端：

- **Linux**：Bubblewrap（`bwrap`）、Landlock、Podman、Docker、Firejail、nsjail、`systemd-run`。
- **macOS**：`sandbox-exec`。
- **Windows**：可检测，暂不支持。

默认为 **不隔离（宿主机）**。启用后，Agent 仅可写项目目录，系统只读，并获得独立 `/tmp` 与空 `$HOME`，仅挂载自身 CLI、隔离配置档、hook shim、MCP 配置及 Kephal IPC socket；网络（默认开启）、SSH agent、GPU、额外路径与按项目覆盖均可配置。后端缺失时直接失败而不静默回退到宿主机。详见 [docs/sandboxing.md](docs/sandboxing.md)。

## 内置 MCP 服务

Kephal 为活跃回合自动签发限定作用域的会话通行证，并注册三个内置 stdio MCP 服务：

- **`kephal`** — 工作区协作与跨 Agent 编排：
  - 交互式提问：`ask_user`（原生单选 / 多选 / 自定义输入动画卡片）
  - 跨 Agent 子代理：`list_agents`、`delegate_task`、`subagent_status`、`subagent_wait`、`subagent_followup`、`subagent_cancel`
  - 并行会话与跨项目交接：`thread_list`、`session_claim_files`、`session_release_files`、`message_send`、`session_messages`、`task_status`、`artifact_read`、`artifact_publish`
  - 无头 DAG 工作流：`flow_list`、`flow_run`、`flow_status`、`flow_wait`、`flow_confirm_timeout`、`flow_resolve`、`flow_cancel`
- **[`kephal_browser`](docs/browser-mcp.md)** — 通过 `list_tools`、`call_tool` 读取会话标签页的语义快照、按元素引用操作并验证结果。Zig 直接通过 CDP 驱动 CEF 158，定位控件无需截图或注入页面脚本。
- **`kephal_computer`** — 渐进式桌面自动化工具（`list_tools`、`call_tool`），内置操作系统级密码与安全输入模式防护。在 macOS 上，窗口输入默认严格后台执行。窗口置前、前台输入、桌面点击或拖动、轨迹回放都需要单次授权，60 秒内未确认即取消。用户正在操作目标应用时，冲突动作最多等待 3 秒，仍有输入就停止。其他应用的后台任务可以继续。

## 配置与数据目录

- **Release 版本**默认使用 `~/.kephal`（Windows 为 `%USERPROFILE%\.kephal`）存放 SQLite 数据库、worktree、运行时配置档、日志、浏览器资料与工件。
- **Dev 版本**（使用 `-Ddev=true` / `--dev` / `-Dev` 构建，或设置 `KEPHAL_DEV=1` / `KEPHAL_CHANNEL=dev`）使用 `~/.kephal-dev` 独立运行，同时可只读复用正式版已下载的 CEF 浏览器运行时。
- 随时可通过 `--data-dir <PATH>` 或 `KEPHAL_DATA_DIR` 指定自定义数据目录。

### 常用环境变量

| 环境变量 | 说明 |
| --- | --- |
| `KEPHAL_DATA_DIR` | 指定 SQLite 数据库、worktree、运行时配置档与工件目录。 |
| `KEPHAL_DEV` / `KEPHAL_CHANNEL` | 设置 `KEPHAL_DEV=1` 或 `KEPHAL_CHANNEL=dev` 切换至隔离的 Dev 数据目录。 |
| `KEPHAL_CODEX`、`KEPHAL_CLAUDE`、`KEPHAL_AGY`、`KEPHAL_PI`、`KEPHAL_DIM` | 手动指定各 Agent 运行时 CLI 可执行文件路径。 |
| `KEPHAL_OPENCODE` | 指定 `opencode` 可执行文件路径（设置项 `runtimes.opencode.executable` 优先）。 |
| `KEPHAL_AGY_TRANSPORT` | 设为 `stream-json` 可从 `agy acp` 回退到旧版 print 模式。 |
| `KEPHAL_CHROME` | 指定外部 Web 验证使用的 Chrome / Chromium 可执行文件路径。 |
| `KEPHAL_BROWSER_OUT_OF_PROCESS` | 在 Windows 上设为 `0` 时改由 `kephal-gui` 进程内托管 CEF 引擎（后台 `kephal daemon` 保持零 CEF 依赖）。 |
| `KEPHAL_WAIT_TIMEOUT` / `KEPHAL_HUMAN_TIMEOUT` | 覆盖 CLI 默认 `--wait-timeout`（非 TTY 默认 100s）与 `--human-timeout`（非 TTY 默认 5m）。 |
| `KEPHAL_DAEMON_IDLE_TIMEOUT` | 覆盖常驻后台 daemon 默认 10 分钟的空闲自动退出时间。 |
| `KEPHAL_RELAY_URL` / `KEPHAL_RELAY_KEY` | 配置 `kephal relay` 的中继服务地址与可选注册密钥。 |

## 目录结构

```text
.
├── daemon/src/              # 纯 Zig `kephal` 可执行文件：后台 daemon、CLI 与 MCP stdio 桥
│   ├── core/                # 单线程 Core Actor 中枢与领域 RPC 路由（IPC v1 + v2）
│   ├── cli/                 # CLI 子命令：flow/dag、node、ctl、doctor、history、hook-shim、ping
│   ├── dag/                 # DAG 工作流编译器、执行引擎、人工门禁与节点插件
│   ├── runtime/             # Agent 适配器：codex (app-server)、claude、acp (agy)、opencode (serve)、pi、dim 及探测、认证与升级
│   ├── store/               # SQLite WAL 存储、六域分段缓存、VACUUM/空闲压缩、迁移与 .karc 归档
│   ├── pty/                 # 跨平台 PTY 宿主（openpty / ConPTY）、续接环形缓冲与终端 Agent 检测
│   ├── workspace/           # Git worktree、Diff、回合归属与路径隔离文件读写/删除
│   ├── browser/             # 浏览器引擎 sidecar 协调、CDP/AXTree 代理与策略
│   ├── cua/                 # Computer Use (CUA) 驱动发现、安装管理与状态探测
│   ├── subagent/            # 子 Agent 协调、文件锁、同级消息与工件发布
│   ├── ext/                 # Skills、MCP 服务、斜杠命令与生命周期 Hook（只读探测宿主 CLI 目录）
│   ├── providers/           # 模型供应商目录、本地回环 HTTP/SSE 协议桥接、OAuth 与配额
│   ├── relay/               # SPAKE2 配对与端到端加密中继
│   ├── github/              # 基于 `gh` CLI 的 PR 与 Issue 面板
│   ├── sandbox/             # 操作系统沙箱探测、策略预览与自检
│   ├── judge/               # System-1 判断 HTTP 客户端
│   ├── net/                 # HTTP、SSE、WebSocket 业务适配与代理检测
│   ├── mcp/                 # MCP stdio 与本地 IPC 之间的桥（`mcp`、`browser-mcp`、`computer-mcp`）
│   └── updater/             # GitHub 发布检查、SHA-256 校验与原子自替换
├── kits/kephal-core/        # 布局、虚拟列表、动效、UTF-8 字符边界、搜索、编辑、跨块选择与浮层定位
├── kits/kephal-content/     # 流式 Markdown、HTML、语法高亮与 Diff 模型
├── gui/src/                 # 纯 Zig `kephal-gui` 桌面应用（Windows 为 Direct3D 11，macOS 为 AppKit + Core Animation，Linux 为 Vulkan 1.3）
│   ├── gpu/                 # Direct3D 11、Core Animation 与 Vulkan 1.3 渲染器、着色器、滚动缓存与 GPU 资源管理
│   ├── ui/                  # Atelier Liquid Glass 控件、主题、Kubai 动态图标、文本排版与场景编译
│   ├── views/               # workbench、workspace、studio（看板与 DAG 画布）与设置页
│   ├── rich/                # 内容包入口、Kubai 图标、SVG、图像与 `libghostty-vt` 终端
│   ├── app/                 # Daemon IPC 客户端、协议类型、偏好设置与异步工作线程
│   ├── desktop/             # 窗口壳层、动作分发、原生文件监听器（`fs_watch`）、壁纸与通知
│   └── platform/            # Windows（Win32 + WinRT Toast）、macOS 与 Linux（Wayland）后端
├── browser-engine/src/      # 纯 Zig 独立进程 CEF 158 引擎（`kephal-browser-engine`）
├── installer/src/           # 纯 Zig 单文件自解压 Windows 安装器
├── shared/src/              # HTTP/1.1、HTTP/2、HTTP/3（QUIC）、WebSocket、IPC、模型显示名与共享内存环形缓冲
├── protocol/                # IPC 线协议契约与 RPC 黄金样例
├── assets/                  # 品牌标识、图标、供应商目录与 CUA 工具 Schema
├── third_party/             # 内置 C 源码：sqlite3、zstd 与 qrcodegen
├── packaging/               # Linux（tar.gz / AppDir / pacman）、macOS（.app / DMG）与 Windows 安装包
├── scripts/                 # 各平台 GUI 构建脚本、着色器编译与 libghostty-vt 拉取脚本
├── design.md                # Atelier UI 设计语言与 GPU 性能工程规范
└── docs/                    # 架构、DAG、Hook、沙箱与终端分屏等技术规范文档
```

## 开发与测试

```bash
make build          # 本地快速混合构建到 bin/（支持单独执行 build-daemon、build-gui、build-browser-engine、build-installer）
make build-release  # 完整 LLVM -O3 ReleaseFast 发布构建到 bin/
make test-kits      # 独立运行核心包与内容包测试
(cd gui && zig build kit-bench -Doptimize=ReleaseFast)  # 列表、搜索、Markdown 与撤销历史基准
make test           # 全部测试套件（支持单独执行 test-shared、test-daemon、test-browser-engine、test-installer、test-gui）
```

设置 `KEPHAL_VERSION=<semver>`（或在精确 git tag 上构建）即可写入发布版本号；单个组件可使用 `zig build -Dversion=<semver>`。

更多工程文档：
- [ZUI 接入范围与 Kephal 独立包](docs/zui-integration.zh-CN.md)
- [Atelier UI 设计语言与工程规范（`design.md`）](design.md)
- [IPC 与线协议契约（`protocol/README.md`）](protocol/README.md)
- [无头 DAG 编排规范（`docs/headless-dag-orchestration.md`）](docs/headless-dag-orchestration.md)
- [生命周期 Hook 说明（`docs/lifecycle-hooks.md`）](docs/lifecycle-hooks.md)
- [操作系统沙箱说明（`docs/sandboxing.md`）](docs/sandboxing.md)
- [终端分屏规范（`docs/terminal-panes.md`）](docs/terminal-panes.md)
- [共享 HTTP 客户端与性能对比](docs/http-client.md)
- [V1 实施验收记录（`docs/acceptance.md`）](docs/acceptance.md)

## 许可协议

Kephal 采用 [MIT + NO CLAUDE License (MITNC-1.0)](LICENSE)。Copyright © 2026 Viking602.

协议第 2 条将 Anthropic, PBC 及该条定义的其他主体排除在授权范围之外。第三方代码和资源保留各自的许可协议。
