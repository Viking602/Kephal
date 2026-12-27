# Agent 目录与登录边界

当前六个 Agent 中，OpenCode 2 的配置、数据、缓存和状态都定向到 Kephal 私有目录。其他五个 Agent 至少有一条路径会使用本机 CLI 的状态或登录信息。**在 Kephal 中退出共享账号，可能同时使本机 CLI 退出登录。**

本文基于默认桌面版的代码路径。下表相对路径以 `<数据目录>/runtime-profiles/` 为起点。发行版默认数据目录为 `~/.kephal`，开发版为 `~/.kephal-dev`。指定数据目录只改变 Kephal 管理的文件位置。外部 CLI 仍能读取继承的环境变量和项目文件，私有目录也不等同于文件系统沙箱。

| Agent | 运行及探测 | 交互登录和退出 |
| --- | --- | --- |
| OpenCode 2 | 运行和探测都使用 `opencode/{config,data,cache,state}` 对应的四个 XDG 目录。macOS 后台探测另用 `opencode/probe` 作为 HOME。 | 同一组 XDG 目录。通过 CLI 列出 OAuth 连接，退出时校验供应商与具体凭据。 |
| Codex | 会话和数据库在 `codex/` 下。POSIX 系统通过符号链接共享文件登录，Windows 通过独立副本和原子同步保持登录一致。 | 与本机 Codex 的 `auth.json` 共享。尊重生效的 `CODEX_HOME`，同账号的新凭据可写回本机。 |
| Claude Code | 路由设置暂存在 `claude/`。可通过 `CLAUDE_CONFIG_DIR` 选择配置，默认可读取 `~/.claude` 和 `~/.claude.json`。 | 调用 CLI 的 `auth login/logout`，与探测使用同一项 `CLAUDE_CONFIG_DIR` 目录设置。 |
| AGY | 探测可用 `agy/probe-home`。非 Windows 的 ACP 会话使用 `agy/acp` 和 `agy/state`，并链接本机的凭据和资源。Windows 跳过这套 ACP 目录准备。 | 调用 CLI 的 `login/logout`，可使用本机 `~/.gemini/antigravity-cli`。 |
| Pi | 普通 RPC 会话从来源目录同步 `auth.json`、`models.json` 和 `settings.json` 到 `pi/state/<来源目录哈希>`。自定义路由使用 `pi/routed/<路由名>`。Kephal 的 MCP 配置写入私有目录。 | 探测、登录和退出使用 `PI_CODING_AGENT_DIR`，默认指向本机 `~/.pi/agent`。 |
| DimAgent | 托管的应用服务使用 `dim/home` 和 `dim/home/rust`。 | 优先采用 Agent 设置或进程环境中的 `DIMCODE_HOME`，其次使用已有登录文件的托管目录。否则探测可回退到本机 `~/.dimcode` 等渠道目录，交互登录交给 CLI 选择。 |

## 安装与更新

未指定外部可执行文件并选择官方安装时，Kephal 将 CLI 放在 `<数据目录>/runtime-cli/<agent>/`，校验后切换版本。手动选择 npm、指定外部 CLI 并调用其自更新时，操作范围可能包括本机安装目录。安装位置和登录位置需要分别判断。

## OpenCode 2 和 Pi 的账号显示

Agent 设置页按连接显示账号。模型页摘要显示一个可用账号及其他可用账号的数量。失效账号保留在对应的供应商卡片中，环境变量和 API 密钥不计入已登录的 OAuth 账号。

OpenCode 2 只使用 `auth list --format json --standalone` 的公开输出。Pi 只读取当前来源目录的 OAuth 记录，可从该记录的身份令牌或访问令牌中提取邮箱提示。显示信息不用于验证身份、判断有效期或选择退出目标。界面优先显示邮箱、用户名或连接标签。仅有可用账号编号时显示末四位。没有可展示信息时显示“已登录 · 未提供账号”，不借用其他 Agent 的登录信息。

## 代码入口

- [交互登录的设置传递](../daemon/src/core/actor.zig) 和 [账号探测、登录、退出](../daemon/src/runtime/auth.zig)
- [各 Agent 进程启动与路由](../daemon/src/runtime/executor.zig)、[模型与账号探测](../daemon/src/runtime/discover.zig)
- [Codex 文件同步](../daemon/src/runtime/codex_profile.zig)、[OpenCode XDG 目录](../daemon/src/runtime/opencode.zig)
- [Pi 会话目录](../daemon/src/runtime/pi_profile.zig)、[Pi 自定义路由](../daemon/src/providers/providers.zig)、[DimAgent 服务目录](../daemon/src/runtime/dim_live.zig)
- [安装方式选择](../daemon/src/runtime/install.zig) 和 [官方 CLI 安装目录](../daemon/src/runtime/native_cli.zig)
