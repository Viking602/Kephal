# Zig 重写交接说明（PR #18）

2026-12-11 · 分支 `feat/zui-gui` · 交接时的提交 `e1b5cd6`

本文档写给 PR #18 的原作者。它说明本轮工作做了什么、哪些是未完成的 WIP、还差什么。
本轮工作从作者提交 `9e26132` 开始。到交接时共有 167 个提交（其中非合并提交 127 个）。

文中每个结论都带来源标记：

- **测量**：运行了命令并读取了结果。
- **阅读**：读了代码，没有运行。
- **推断**：根据其他事实推出，没有验证。

## 1. 验收标准

作者说明过：Zig 版本不是 100% 移植，后端逻辑做了优化。
所以本轮工作的标准不是“与 Go 版本逐名对等”。标准是“Zig 代码树自身一致”：

1. Zig GUI 发送的每个 RPC 方法，在 Zig daemon 中有真实的处理器。
2. Zig MCP bridge 展示给 agent 的每个工具，agent 调用时能工作。
3. GUI 依赖的处理器不返回固定常量。
4. 有测试的代码由真实 daemon 启动。

对每个缺口有两种合法修法：实现 daemon 一侧；或者，如果 Zig 代码表明作者有意删除该功能，就删除无用的调用方。

## 2. 构建和验证

- 交接时的提交使用 Zig 0.17.1 构建，当时测试的 0.18-dev 无法编译该提交。当前工具链以 [仓库版本文件](../.zigversion) 为准。
- 验证命令：

```sh
make test-shared test-daemon test-browser-engine test-installer
make test-gui
make build-gui
(cd daemon && zig build test --test-timeout 60s --summary all)
(cd gui && zig build view-test -Dview-test=src/views/workbench/mod.zig)
OUT=<目录> bash scripts/parity/run-all.sh
```

- 交接提交上的结果（测量）：

| 检查 | 结果 |
|---|---|
| daemon 测试 | 172 通过，1 跳过，0 失败（第 1 次运行） |
| `make test-gui` | exit 0，全部 GUI 测试模块通过 |
| `make build-gui` | exit 0 |
| workbench 视图测试 | 135 通过，1 跳过，0 失败 |

- workbench 视图测试在本轮工作开始前有 6 个失败（测量）：5 个 `MissingRenderedGlyph`，1 个 shimmer 的 `ApproxEqAbs`。f1 单元修好了它们。`MissingRenderedGlyph` 的原因是带表格数字的标签被截断，不是字体回退。交接时结果是 135 通过、1 跳过、0 失败（测量）。
- `make test-daemon` 成功时不打印计数。要看计数，请用上面带 `--summary all` 的命令。
- **不要并行运行两份 daemon 测试。** `daemon/src/core/rpc/tool_tests.zig` 使用固定的 `/tmp/kephal-b1-*` 目录并对它加 `flock`。第二份测试会得到 `error.AlreadyRunning`（测量：2 个测试因此失败，单独重跑后通过）。建议改成每个测试使用独立的临时目录。
- `scripts/parity/` 中的检查把 Zig 代码树与 Go 参考做比较。按照第 1 节的标准，`go_only` 行不是必须修的缺陷。`rpc-stubs` 和 `gui-rpc-calls` 两项直接对应标准 1 和 3。

## 3. 本轮工作的状态

### 3.1 已完成并已合并到 `feat/zui-gui`

| 范围 | 内容 |
|---|---|
| 合并 | 把 `main` 合并进 PR 分支，解决冲突。 |
| 依赖 | zui 和 kit 对齐到最新提交。kit 改为用 URL 依赖。 |
| 终端 | 加入 libghostty-vt 构建，替换原来的终端实现。 |
| 后端 | MCP 工具、DAG 引擎、daemon 完整性修复、MCP bridge 路由。 |
| 浏览器 | GUI 的浏览器 RPC 由 daemon 的 `BrowserManager` 处理，去掉了 `browser.*` 的统一兜底。 |
| DAG | `kephal flow`、`dag`、`node` 命令已移植。CLI 能力与 Studio UI 能力的对照表在 `docs/` 中。 |
| CLI | `--mode` 启动参数。 |
| 运行时 | OpenCode 运行时（原生 ACP，#9）。 |
| GUI | 路由接缝、GUI 缺口、富文本泄漏修复、自动折叠（#15）、会话列表永久删除（#16）。 |
| 纯终端模式 | 表面模型、启动器模式参数、终端生命周期、终端外框。启动方式：`--mode terminal`，或者标题栏的模式菜单。 |
| 工具行 | 未分类的工具行显示真实工具名和参数摘要。ACP 适配器保留工具名和参数。Claude 适配器保留工具输入、输出和结束状态。 |
| 打包和 CI | 发布打包、Ubuntu 和 Windows 的 CI 修复。 |
| CLI 其余命令 | c2：把其余 CLI 命令移植到 Zig。`cli-diff` 的 go_only 从 54 降到 29。没有移植的命令见 4.4。 |
| 代理设置 | i14：一个应用级代理设置，同时用于 CEF、daemon HTTP 请求和 agent 子进程（#14）。 |
| 分支会话 | i17：从历史消息创建分支会话，或编辑已发送的消息后在新分支重发（#17）。 |
| 测试健康 | f1：修好已知的 GUI 测试失败，新增 `board.list/create/update/delete` 处理器，CI 中每个 GUI 测试模块单独运行。 |

### 3.2 WIP：已合并、但还有未完成项的单元

交接时没有正在运行的单元。下面的单元已经合并，但还有未完成项：

- **f1**：一个 app 测试偶尔失败（16 次运行中失败 1 次）。测试用的 daemon 在关闭后没有正常退出，原因未知。测试现在会打印 daemon 的退出方式，用于下一次诊断（测量）。
- **f1**：`board.sync_github`、`board.generate`、`board.launch_dag`、`board.launch_tern` 还没有 daemon 处理器（测量）。
- **f1**：CI 的 Linux 任务加入了软件 Vulkan 驱动 `mesa-vulkan-drivers`。它在 GitHub runner 上是否有效还没有验证（推断）。
- **i14**：设置页面的新代理区域没有单元测试。本机没有用真实代理做端到端测试。
- **c2**：没有移植的 CLI 命令见 4.4。

### 3.3 计划了但没有开始的单元

| 单元 | 内容 | 相关缺口 |
|---|---|---|
| MCP 注入和审批 | 把 MCP 配置注入各运行时，并接通审批流程。 | 见 4.3 |
| GitHub 看板 | `board.*` 和 `github.*` 的 daemon 处理器。 | 4.1 中的 15 个方法。`board.list`、`board.create`、`board.update`、`board.delete` 已由 f1 实现，卡片保存在 `board.json` |
| 扩展和任务 | `extensions.*`、`task.*`、`review.get` 的 daemon 处理器。 | 4.1 中的 8 个方法，4.2 中的 5 个 |
| 完整更新器 | 更新资产选择、SHA256SUMS 校验、安装。 | — |
| #13 验证 | 同一线程的并发 turn 写入同一个 rollout。需要先确认 Zig 版本是否有同样的问题。 | — |
| Zig 0.18 迁移 | 把代码树迁移到 Zig 0.18-dev。这一步必须在其他工作合并之后做。 | — |

## 4. 测量到的缺口（提交 `e1b5cd6`）

### 4.1 GUI 调用、但 daemon 没有真实处理器的 RPC 方法：24 个

调用位置都在 `gui/src/desktop/actions.zig`。

- `board.*`（4）：`generate`、`launch_dag`、`launch_tern`、`sync_github`
- `codex.*`（1）：`quota.reset`
- `extensions.*`（5）：`pi_market.check_compat`、`plugin.create_script`、`plugin.install_pi`、`plugin.invoke`、`plugin.update_pi`
- `github.issue.*`（3）：`comment`、`detail`、`state`
- `github.pr.*`（8）：`action`、`check_log`、`comment`、`create`、`detail`、`merge`、`resolve_thread`、`review`
- `review.*`（1）：`get`
- `task.*`（2）：`accept`、`delegate`

### 4.2 被脚本判定为返回固定值的处理器：22 个

位置在 `daemon/src/core/router.zig` 和 `daemon/src/core/actor.zig`。

- `extensions.*`（5）：`pi_market.search`、`plugin.badges`、`plugin.logs`、`probe_mcp`、`test_hook`
- `providers.*`（7）：`detect_magpie`、`fetch_models`、`oauth.cancel`、`oauth.logout`、`oauth.start`、`oauth.status`、`test_connection`
- `runtime.*`（3）：`install`、`install.cancel`、`install.status`
- `storage.*`（1）：`maintain`
- `terminal.*`（3）：`closePane`、`focus`、`split`
- `cli.pty.*`（3）：`closePane`、`focus`、`split`

终端和 `cli.pty*` 的 6 个方法可能是有意的空操作。这需要作者确认。

### 4.3 其他检查的数字

| 检查 | 结果 |
|---|---|
| `rpc-diff` | go=252 zig=206 both=190 go_only=62 zig_only=16 |
| `cli-diff` | go=135 zig=146 both=106 go_only=29 zig_only=40 |
| `tools-diff` | go=26 zig=25 go_only=1（`session:dag_node_result`），bridge_unrouted=0 |
| `schema-diff` | 表 22/22，索引 18/18，外键 27/27。Zig 多 3 个 `summary_json` 列。`threads.storage_tier` 的默认值不同：Go 是 `warm`，Zig 是 `hot`。 |
| `runtime-matrix` | Go 的 36 项运行时能力中，Zig 没有 18 项 |

运行时缺少的 18 项：每个适配器（agy、claude、codex、dim、pi）的 `Close`、`EvictThread`、`Preview`；另有 codex 的 `ResetQuota`、dim 的 `Execute`、pi 的 `EvictAll`。

### 4.4 没有移植的 CLI 命令

- `browser-engine`
- `hook-shim` (all flags)
- `guard-desktop-input` (--enabled, --runtime)
- `sandbox-landlock`
- `--external` (mcp --external)
- `relay host` (--key, --name, --no-pair, --relay, --store, --target, --ttl)
- `relay connect` (--cred, --listen, --ping)
- `relay ctl` (--command-id)
- `history interactive viewer` (TTY)

## 5. 已知问题

**daemon**

- `subagent_status` 和 `subagent_wait`：子线程被删除后状态是 `missing`，`subagent_wait` 会一直等到超时（测量）。把 `missing` 当作结束即可修复。
- `daemon.prepare_restart` 忽略 `Force` 参数（阅读）。
- `shutdownIfIdle` 先在客户端检查空闲，再发送普通的 `shutdown`。这两步之间有竞争（阅读）。
- 提供方代理先读完整个上游响应，再一次发出 SSE。没有增量流（阅读）。
- 当 `emitEvent` 失败时，`handleCoreLocked` 有一处泄漏（阅读，由 CI 修复单元报告）。
- SOCKS 代理不支持（`error.UnsupportedProxy`）。
- 一个 daemon-stop 测试在 34 次运行中失败过 1 次。原因未知，没有复现。

**DAG**

- 节点沙箱设置（`node.sandbox`、`sandbox_cfg`）没有生效。shell 节点以 daemon 用户身份在主机上运行（阅读）。
- 人工关卡的超时值被保存，但没有实现超时行为（阅读）。
- agent turn 等待执行器时没有超时，除非节点设置了 `timeout_sec`（阅读）。
- 任何 `dag.*` 回复之后，GUI 用空参数调用 `dag.studio.get`，画布会跳到第一个工作流（阅读）。
- `dag.trust.*` 和 Go 版内置的起步工作流没有移植。Zig 中没有调用方。

**运行时**

- Dim：Zig 使用 `turn/toolStarted`，只带 id 和名称，没有参数。Go 参考使用 `step/tool-call`。本机没有 `dim` 程序，所以协议没有对照真实输出（推断）。
- Claude：注册表里共享的那个 Claude 适配器实例现在按工具保存状态。如果两个 Claude 运行同时使用它，工具数据可能混在一起。主路径为每次运行新建适配器，不受影响（阅读）。
- Claude 的 `TodoWrite` 行现在带输入，应该显示为计划行。没有在 GUI 中确认（推断）。
- OpenCode：真实的 2.4.5 版本拒绝 `model#variant` 和 `thought_level`（测量）。只有当会话提供 `thought_level` 类别的配置项时才设置推理强度；这个字段名是猜的。
- OpenCode 线程的标题生成指向 opencode，而它没有标题运行器，所以标题不变（阅读）。
- OpenCode 的带附件 steer 没有验证，目前退回为排队。

**Windows**

- `daemon/src/dag` 的 6 个 DAG 引擎测试在 Windows 上预计失败。它们没有负责人。
- Windows 的 CI 修复没有在真实 Windows 上运行过。在 wine 下，daemon 测试是 87 通过、13 跳过、29 失败、7 崩溃；wine 不支持 Zig 0.17.1 的 `std.Io.net` 套接字请求，所以这个结果不能证明修复有效或无效（测量）。
- `installer/src/main.zig:190` 在 Windows 交叉编译时不通过：`expected type '*anyopaque', found 'comptime_int'`（测量）。在它修好之前，发布流程的 Windows 安装器构建会失败。
- Windows 应用清单（DPI PerMonitorV2、Common-Controls v6、supportedOS）没有移植（阅读）。
- shell 节点在 Windows 上没有进程组。取消通过 `taskkill` 结束进程树；这段代码只编译过，没有运行过。

**GUI**

- 设置页测试“interactive OAuth flow card clears on completion”在本轮工作开始前失败（测量）。f1 合并后，`make test-gui` 的 settings 模块通过。没有单独确认这个测试（推断它已修好）。
- 模型工作室向导第 3 步在矮窗口（1360×400）、25 个模型时，保存按钮滚不进可见区域（测量）。
- `gui/src/ui` 的视图测试有 2 个失败，不是本轮引入的（测量）。f1 合并后没有单独重测。
- 一个 app 测试偶尔失败（16 次中 1 次）：测试用的 daemon 关闭后没有正常退出。原因未知（见 3.2）。
- 3 个 Ghostty 测试只有在设置 `KEPHAL_GHOSTTY_VT_LIB` 后才运行。3 个媒体测试只在 Windows 或 macOS 上运行。
- 代码树中没有生成 libghostty-vt 的步骤。它由 `KEPHAL_GHOSTTY_VT_LIB` 或 `bin/` 提供。

**打包**

- Arch/Omarchy 的 pacman 包和它的 CI 任务没有移植。
- 二进制没有版本注入选项；版本号是写死的（阅读）。
- 更新器的资产选择和 SHA256SUMS 校验没有移植（见 3.3）。

## 6. 需要作者决定的事项

1. 4.4 中没有移植的 CLI 命令：移植，还是正式删除。
2. 4.2 中终端和 `cli.pty` 的 6 个方法：是有意的空操作，还是缺口。
3. `scripts/parity/allow/` 目前是空的。哪些 `go_only` 行是有意不做的，需要作者写进允许清单。本轮没有代作者做这个决定。
4. `threads.storage_tier` 的默认值（`hot` 或 `warm`）。
5. Windows 浏览器引擎和无障碍支持不在本轮范围内。
6. Zig 0.18 迁移的时间。

## 7. Issue 状态

| Issue | 状态 |
|---|---|
| #9 OpenCode 运行时 | 已实现并合并。遗留问题见第 5 节。 |
| #13 并发 turn 写入 rollout | 没有开始。 |
| #14 应用级代理设置 | 已实现并合并（`2d6e245`，提交说明含 "Fixes #14"） |
| #15 自动折叠已完成的思考与工具步骤 | 已实现并合并。 |
| #16 会话列表永久删除会话 | 已实现并合并。 |
| #17 从历史对话创建分支会话 | 已实现并合并（`29f78ec`、`5a44dc5`，提交说明含 "Fixes #17"） |
