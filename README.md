<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/brand/lockup-horizontal-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="assets/brand/lockup-horizontal-light.svg">
  <img alt="Kephal" src="assets/brand/lockup-horizontal-dark.svg" height="56">
</picture>

<p><strong>A native, local-first multi-agent engineering workbench written in pure Zig.</strong></p>

<p>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MITNC--1.0-red.svg" alt="License: MITNC-1.0"></a>
  <img src="https://img.shields.io/badge/Zig-0.18--dev-F7A41D.svg?logo=zig&logoColor=white" alt="Zig 0.18-dev">
  <img src="https://img.shields.io/badge/Windows-0078D4.svg?logo=data%3Aimage%2Fsvg%2Bxml%3Bbase64%2CPHN2ZyB4bWxucz0iaHR0cDovL3d3dy53My5vcmcvMjAwMC9zdmciIHZpZXdCb3g9IjAgMCAyNCAyNCIgZmlsbD0iI2ZmZmZmZiI%2BPHBhdGggZD0iTTIgMmg5LjN2OS4zSDJWMnptMTAuNyAwSDIydjkuM2gtOS4zVjJ6TTIgMTIuN2g5LjNWMjJIMnYtOS4zem0xMC43IDBIMjJWMjJoLTkuM3YtOS4zeiIvPjwvc3ZnPg%3D%3D" alt="Windows">
  <img src="https://img.shields.io/badge/macOS-2B2B2B.svg?logo=apple&logoColor=white" alt="macOS">
  <img src="https://img.shields.io/badge/Linux-3B4252.svg?logo=linux&logoColor=FCC624" alt="Linux">
</p>

<p>
  <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a>
</p>

</div>

---

**Kephal** is a GPU-accelerated, pure-Zig desktop workbench for orchestrating multiple AI coding agents side by side on your local machine. Its native desktop client connects over local IPC to a persistent background daemon, so sessions, isolated Git worktrees, verification runs, DAG workflows, and terminal panes survive desktop restarts.

## Highlights

- **Multi-Runtime Agent Orchestration** — Run **Codex**, **Claude Code**, **Antigravity (AGY)**, **Pi**, **DimAgent**, and **OpenCode** in one unified workbench with warm process pooling, zero-intrusion profile isolation, native in-app OAuth sign-in and CLI installation/upgrades, per-turn runtime isolation (switching agents applies only to future turns without rewriting history), per-session model and thinking-effort selection, live execution traces, mid-turn steering, drag-reorderable message queues, context-usage rise/compaction animations, quota tracking, and an on-demand CPU/memory/GPU monitor.
- **Cross-Agent Delegation & Side-Chat Subagents** — Delegate subtasks across runtimes via `@agent` mentions or built-in MCP tools (`delegate_task`, `subagent_wait`, `subagent_followup`), inspect child conversations in a native **Subagents** right-panel chat tab (with full thinking, tool-call, markdown, and follow-up support), coordinate sibling sessions with file-claim locks and bilateral messaging, hand off work across projects with frozen contracts, and run structured **Claude Review** loops (up to three revision rounds).
- **Isolated Git Worktrees, Live File Watcher & GitHub Dock** — Every session can run in its own branch and Git worktree (plain directories and multi-folder workspace links are also supported). Includes an OS-native file-system watcher (`ReadDirectoryChangesW` / `kqueue` / `inotify`) with incremental tree reconciliation, right-click manual refresh and path-jailed deletion, syntax-highlighted read cards, inline rich media/SVG/Markdown preview, inline and side-by-side per-turn diffs, Git Log & branch workflows, and Pull Requests, Issues, and CI status in the workspace dock.
- **Native VT Terminal & CLI Workbench** — Built-in `libghostty-vt` VT engine rendered directly by the Zig GPU renderer with split panes, scrollback, live terminal agent auto-detection (dynamically showing the active agent icon and unified running-agent / shell counts), **OSC 7501** Program Status Protocol (live working/blocked/done/error badges & progress), and daemon-backed reconnection — alongside a **CLI Workbench** with a task board, terminal tabs, and a visual **DAG workflow** canvas.
- **Pure-Zig Embedded Browser & Computer Use** — Includes a **pure-Zig CEF 158** out-of-process browser engine (`browser-engine/`) that loads the CEF C API at runtime (`dlopen` / `LoadLibraryExW`) and streams shared-memory zero-copy frames, Chrome-based web verification with DOM assertions and screenshots, and progressive-disclosure **Computer Use (CUA)** with automatic password and secure-input guards.
- **Built-in MCP Servers, Custom Providers & Hooks** — Exposes session-scoped stdio MCP servers (`kephal`, `kephal_browser`, `kephal_computer`); routes custom OpenAI Responses, OpenAI Chat Completions, Anthropic Messages, Google Gemini, OpenCode Go (auto-merged into OpenCode when installed), and **Magpie** local gateway providers with unified model display names and local loopback protocol bridging; shares Codex OAuth across Codex, DimAgent, Pi, and OpenCode while keeping other OAuth logins strictly isolated; and supports lifecycle hooks (`hook-shim` — see [docs/lifecycle-hooks.md](docs/lifecycle-hooks.md)), Skills, MCP server discovery, and Pi marketplace extensions.
- **[Remote sessions over LAN and Tailscale](docs/tailnet.md)** — Choose **All projects → Discover** on both computers and confirm the first connection on the host. Expand any computer in the project list to open a chat or use the pen beside a project to start one there.
- **End-to-End Encrypted Remote Relay** — Pair remote machines via QR code or SPAKE2 (`kephal relay`) to issue RPCs and proxy sessions over E2EE without opening inbound ports.
- **Atelier Floating Island UI & Native Notifications** — Native desktop interface built on the project's own Zig rendering backends (`gui/src/gpu/`, `gui/src/ui/` — **Direct3D 11 + DXGI `Present1`** on Windows, **AppKit + Core Animation** on macOS, **Vulkan 1.3** on Linux Wayland) with calibrated Liquid Glass materials, 7 themes (**FireFly**, **Nebula Glass**, **Graphite**, **Velvet Eclipse**, **Glacier Violet**, **Wonder Horizon**, **Aurora Slate**), light/dark modes, bilingual UI (English / Chinese), Kubai layered animated emblems, **ProMotion 120 Hz VRR** smooth scrolling with zero-copy `scroll_blit`, animated bottom-docked `ask_user` and approval cards, native OS desktop notifications (WinRT Toast with AUMID registration on Windows, UserNotifications on macOS, freedesktop on Linux), and strict **0 FPS at rest** GPU efficiency.
- **Local-First SQLite Storage & Compaction** — Persists sessions, turns, and artifacts in SQLite WAL with a six-domain segment cache, real `VACUUM` + idle auto-compaction, and seekable `.karc` session archives.

## Supported Agent Runtimes

| Runtime | Protocol / Transport | Auth & Isolation | Override Env Var |
| --- | --- | --- | --- |
| **Codex** | App Server JSON-RPC 2.0 (`codex app-server --listen stdio://`, warm process pool) | Native CLI OAuth (shareable with DimAgent, Pi & OpenCode) / API key / custom provider bridge; zero-intrusion `CODEX_HOME` isolation | `KEPHAL_CODEX` |
| **Claude Code** | Headless `stream-json` + control channel | Native CLI OAuth / API key / custom Anthropic, OpenAI & Magpie bridging | `KEPHAL_CLAUDE` |
| **Antigravity (AGY)** | ACP (`agy acp`), fallback `stream-json` | Strictly isolated native CLI OAuth; per-session model, effort & mode control | `KEPHAL_AGY` |
| **Pi** | Headless JSONL RPC (`pi --mode rpc`) | Multi-provider OAuth, API keys & shared Codex OAuth; `--agent-dir` isolation | `KEPHAL_PI` |
| **DimAgent** | Multiplexed `dim-app-server` JSON-RPC 2.0 NDJSON | Native CLI OAuth, shared Codex OAuth & custom providers; isolated profile daemon | `KEPHAL_DIM` |
| **OpenCode** | App Server (`opencode serve` loopback HTTP/1.1 + SSE) | `opencode auth login`, built-in free models, merged OpenCode Go & shared Codex OAuth; XDG config/data/cache/state isolated inside the Kephal profile; native `permission.asked` approvals | `KEPHAL_OPENCODE` |

Kephal stores Codex sessions and SQLite state under `<dataDir>/runtime-profiles/codex/`. Workbench conversations use `home`, dedicated Codex terminals use `cli`, title and board tasks use `ephemeral`, and model and usage checks use `probe`. File-based sign-in can reuse a linked `auth.json`. If an older conversation cannot resume directly, Kephal restores context from the workbench history and leaves the original native Codex record in place. Codex started manually in a regular shell still uses that shell's configuration.

## Getting Started

### Prebuilt Releases & Pre-releases

Download prebuilt installers from [GitHub Releases](https://github.com/Viking602/Kephal/releases):

- **Windows (x64)**: `Kephal-Setup-windows-amd64.exe` (single-file pure-Zig installer with bundled CEF 158 browser engine)
- **macOS (Apple Silicon, ARM64)**: signed and notarized `Kephal-darwin-arm64.dmg`
- **Linux (Wayland / XDG — x86_64 & arm64)**: `kephal-linux-amd64.tar.gz` / `kephal-linux-arm64.tar.gz`
- **Arch Linux / Omarchy (x86_64)**: `kephal-<pkgver>-1-x86_64.pkg.tar.zst`

Pre-release builds (e.g. `v1.0.0-alpha.1`, `beta`, `rc`) are published as GitHub Pre-releases without replacing the stable `Latest` release. To check for pre-releases inside Kephal, enable **Settings → About → Include pre-releases**.

The [Release workflow](.github/workflows/release.yml) checks `main` daily at 00:00 UTC. Each new commit selected at that time gets a GitHub **pre-release** tagged `nightly-<short SHA>`. The version in the build is the short commit ID. A published nightly for the same commit skips all package builds. Download these snapshots from [GitHub Releases](https://github.com/Viking602/Kephal/releases) since the in-app updater compares semantic versions.

Every PR into `main` must pass **Release packages**. Linux and Windows packaging run on every proposed merge. For PRs and merge groups, the [macOS change filter](.github/scripts/macos_changes.py) selects native sources, Mac-specific code in shared files, build inputs and packaging changes. Documentation and ordinary application changes skip the Mac job. If the comparison is unavailable, the Mac checks run. When selected, an Apple Silicon Mac runs the tests and builds one ad hoc signed ARM64 DMG. Release builds use Apple Developer ID signing and notarization.

Linux runners cross-compile the Windows x64 binaries and test suites with Zig. Wine runs the compatible tests and verifies installer extraction and DLL loading. Tests that depend on native Windows networking, services or the installer UI require a Windows host to run.

The owner's nightlies on `main`, version tag pushes and manual Release runs on `main` use [`namespace-profile-vk-mac`](https://namespace.so/docs/solutions/github-actions) immediately, including owner reruns. The runner builds the ARM64 DMG, signs it with a temporary keychain and submits it to Apple for notarization. Cleanup removes the keychain and notarization key.

PR checks and regular CI on `main` request GitHub-hosted `macos-15` first. Main pushes use the same change filter. For the owner's same-repository PRs and regular CI on `main`, the queue watcher checks whether the Mac is still unassigned after five minutes. Two consecutive waiting results release that job from the queue. If the queue expires or GitHub reports an allocation failure, the retry workflow requests `namespace-profile-vk-mac` once the current attempt finishes. It retries the Mac job only once on Namespace.

Manual check reruns, other contributors, merge groups and memory benchmarks stay on GitHub-hosted runners. Build failures, test failures and user cancellations never trigger the fallback.

### Prerequisites

- **Zig `0.18.0-dev.2038+a539e62dd`** — Use the exact [Zig build pinned in this repository](.zigversion). The first GUI build fetches ZUI 0.1.7, ZUI Kit 0.1.4 and the required build tools from the URLs and hashes in the Zig package manifests.
- **GUI build dependencies** — FreeType and HarfBuzz on all platforms (MSYS2 for Windows). Linux also requires fontconfig, Vulkan headers and the Vulkan loader. Use `nix develop` on NixOS.
- **Git**
- At least one supported agent CLI installed and authenticated (Codex, Claude Code, AGY, Pi, DimAgent, or OpenCode)
- *(Optional)* Chrome or Chromium for external web verification checks

### Build & Run from Source

The built-in terminal loads `libghostty-vt` dynamically at run time. The build scripts fetch the pinned artifact from `scripts/ghostty-vt.pin`, verify its SHA-256, and place it beside `kephal-gui`. Set `KEPHAL_GHOSTTY_VT_LIB` to point at a local build instead.

#### Windows (PowerShell)

```powershell
git clone https://github.com/Viking602/Kephal.git
cd Kephal
pwsh scripts\build-gui-windows.ps1                                   # -> bin\kephal-gui.exe
cd daemon; zig build -Doptimize=ReleaseFast -Dwindows-gui=true; cd ..
Copy-Item daemon\zig-out\bin\kephal.exe bin\kephal.exe
.\bin\kephal.exe
```

Build the single-file Windows installer:

```powershell
.\packaging\windows\package-windows.ps1         # -> dist/Kephal-Setup-windows-amd64.exe (bundles CEF 158 browser engine)
.\packaging\windows\package-windows.ps1 -Dev    # -> dist/Kephal-Dev-Setup-windows-amd64.exe
```

Setup detects an existing registered installation automatically. Choose **Yes** to install or upgrade in place while preserving sessions and preferences, **No** to choose another directory, or **Cancel** to exit. New installations default to `%LOCALAPPDATA%\Programs\Kephal` and register cleanly with **Installed apps** and Start Menu shortcuts for Windows Toast notifications.

For unattended installs, close the running app and pass `/S` or `-silent` (optional flags: `-dir <path>`, `-no-launch`, `-no-shortcuts`, or `-extract-only -dir <path>` for a portable copy).

#### macOS (Apple Silicon only)

```bash
git clone https://github.com/Viking602/Kephal.git
cd Kephal
bash packaging/macos/package-macos.sh  # -> bin/Kephal.app + dist/Kephal-darwin-arm64.dmg (bundled CEF 158 browser engine)
# Pass --dev for Kephal Dev, or --no-dmg to build only the .app bundle
```

Or build and run directly from source:

```bash
make build          # fast local hybrid build -> bin/kephal, bin/kephal-gui, bin/kephal-browser-engine
./bin/kephal gui
```

> **macOS packaging options:** Set `KEPHAL_SKIP_BROWSER_BUNDLE=1` to skip bundling Spotify CEF 158 into `Contents/Helpers`. Set `KEPHAL_SIGN_IDENTITY` (and optionally `KEPHAL_HARDENED_RUNTIME=1` and `KEPHAL_ENTITLEMENTS`) to sign with a Developer ID certificate.

#### Linux

```bash
git clone https://github.com/Viking602/Kephal.git
cd Kephal
make build          # fast local hybrid build -> bin/kephal, bin/kephal-gui, bin/kephal-browser-engine
./bin/kephal gui
```

Build Linux release packages:

```bash
bash packaging/linux/package-linux.sh        # -> dist/kephal-linux-<arch>.tar.gz (add --keep-appdir for AppDir layout)
bash packaging/linux/package-linux-arch.sh   # -> dist/kephal-<version>-1-<arch>.pkg.tar.zst (pacman package; needs makepkg or docker)
```

### Basic Workflow

1. Open **Settings → Agents** (and **Model Providers**) to verify detected CLIs, sign in with in-app OAuth, or configure custom providers (OpenAI / Anthropic / Gemini / OpenCode Go / Magpie).
2. Import a Git repository (with at least one commit) or a plain working directory.
3. Start a session and send a prompt. Kephal provisions an isolated branch and worktree, streams thinking and tool traces in real time, and surfaces files, diffs, subagent conversations, verification runs, and browser evidence in the right-hand **Workspace** panel.
4. Open the integrated terminal drawer (or switch to CLI / Terminal mode) to run shells or CLI agents inside the worktree. Start `kephal daemon` first if you want sessions and terminals to remain live after closing the GUI.

## CLI Modes & Persistent Daemon

The single pure-Zig `kephal` binary serves all desktop, daemon, diagnostic, relay, and MCP entrypoints:

| Command | Description |
| --- | --- |
| `kephal` / `kephal gui` | Launch the native desktop workbench (single-instance per data directory, pure IPC client to the detached daemon). |
| `kephal --mode <desktop\|tui\|terminal>` | Open the window in one mode for this launch: Desktop, TUI, or Pure Terminal (also works after `kephal gui`; does not overwrite the saved mode). |
| `kephal daemon [--exit-with-parent]` | Run the persistent background daemon independently of the GUI (`--exit-with-parent` stops when stdin closes). |
| `kephal flow <ls\|inspect\|run\|wait\|status\|resolve\|resume\|cancel\|shim\|trust>` | Run, inspect, and control headless DAG workflows (alias: `kephal dag`); auto-spawns the detached daemon. |
| `kephal node <ls\|inspect\|run>` | Discover and execute single reusable node plugins directly from the CLI. |
| `kephal doctor` | Print JSON diagnostics for the sandbox, Computer Use driver, updater, and detected agent runtimes. |
| `kephal version` / `kephal --version` | Print the version and build fingerprint. |
| `kephal ping` | Ping the running daemon for the current data directory. |
| `kephal ctl <METHOD> [JSON\|-]` | Invoke one daemon IPC method and print its JSON reply (`-` reads params from stdin; `--command-id` ensures idempotent retries). |
| `kephal ctl restart [--force]` | Restart the daemon for the data directory (refuses while work is active unless `--force` is passed). |
| `kephal history [THREAD] [--list] [--limit N] [--markers] [--plain] [--json] [--top]` | Print a thread's conversation as text, marker table, or JSON (`--list` lists threads). |
| `kephal tailnet --help` | Manage LAN and Tailscale connections, share conversations and call a paired Kephal host. See the [setup guide](docs/tailnet.md). |
| `kephal relay <status\|pair\|revoke>` | Inspect relay state, pair this machine (`--qr`, or `--relay` + `--code`), or revoke a paired peer (`--peer`). |
| `kephal mcp` | Stdio MCP server for `kephal` (workspace collaboration, `ask_user`, subagents, DAG flows). |
| `kephal browser-mcp` | Stdio MCP server for `kephal_browser` (embedded CEF 158 browser control). |
| `kephal computer-mcp` | Stdio MCP server for `kephal_computer` (desktop automation with secure-input guards). |

Every command accepts `--data-dir DIR`. MCP bridges also accept `--token` and `--thread-id`. The browser engine runs as a separate pure-Zig binary (`kephal-browser-engine` in `bin/`) spawned by the daemon.

```bash
kephal doctor
kephal ctl snapshot
```

## Headless DAG Orchestration (CLI & External MCP)

Kephal workflows and node plugins can be invoked headlessly from external coding agents or scripts without opening the desktop UI. Every entrypoint auto-spawns the detached `kephal daemon` and uses a unified **two-phase invocation model**:

1. **Immediate receipt**: `kephal flow run` / `kephal node run` immediately prints `status: started` and `run_id: <id>` on stdout (`kephal mcp --external` returns a `CreateTaskResult` when the client supports `io.modelcontextprotocol/tasks`, or `status: started` + `run_id` otherwise). Disconnecting the caller never cancels the daemon run—cancel explicitly with `kephal flow cancel <run_id>`.
2. **Completion delivery**: When finished or handed off, stdout (or `tasks/get` / `flow_wait`) returns a compact summary with `ports`, `summary`, and `artifacts`. Exit codes distinguish outcomes: `0` (all terminal ports in `success_ports`), `3` (completed on a non-success port), `2` (handoff: `waiting_human` or `--wait-timeout` reached while still `running`), `1` (engine failure or invalid arguments).

### Background Command Usage

```bash
# Recommended for background agent execution (no client-side wait cap; notifies on exit)
kephal flow run pr_merge --goal "Verify and merge session archive fix" --wait-timeout 0

# Foreground bounded wait (default: 100s in non-TTY pipes, unlimited in interactive TTY)
kephal flow run bug_fix --goal "Fix race in store" --wait-timeout 100s
kephal flow wait <run_id>           # Re-attach and wait for completion
kephal flow status <run_id> -w      # Live tree progress in an interactive terminal
```

For MCP clients without the Tasks extension, call `flow_run` (returns `run_id` immediately) followed by `flow_wait(run_id)` (defaults to 50s with periodic `notifications/progress` heartbeats).

### Human Gates (Scheme A → Scheme B)

When a workflow hits a `human` gate node:

1. **Scheme A (live wait)**: Kephal dispatches a native desktop notification and pauses the node live in the GUI canvas and `kephal flow status -w`. Resolving within `--human-timeout` (default `5m` non-TTY, unlimited TTY) continues seamlessly.
2. **Scheme B (timeout handoff)**: Once `--human-timeout` expires (or immediately with `--human-timeout 0s`), the CLI exits with code `2` and prints `status: waiting_human`, `blocked_node`, `available_ports`, and the exact `resume_cmd`:

```bash
kephal flow resolve <run_id> [node_id] --port <port> --note "LGTM" --wait
```

Project-level packages under `.kephal/{flows,nodes}/` require interactive local trust confirmation before execution (`kephal flow trust <flow|path>` or the GUI trust prompt).

## Sandboxing

Kephal can launch every agent inside an OS sandbox: chat sessions, CLI terminal tabs, DAG agent/shell nodes, and subagents. Pick a backend in **Settings → Sandbox** (shows detected paths and versions):

- **Linux**: Bubblewrap (`bwrap`), Landlock, Podman, Docker, Firejail, nsjail, `systemd-run`.
- **macOS**: `sandbox-exec`.
- **Windows**: detected, not supported yet.

The default is **None (host)**. Under a sandbox, the agent can write the project, sees the system read-only, and receives a private `/tmp` and empty `$HOME` with only its own CLI, profile, hook shim, MCP config, and Kephal IPC socket mounted in. Network (on by default), SSH agent, GPU, extra paths, and per-project overrides are configurable. A missing backend fails launch rather than silently falling back to the host. See [docs/sandboxing.md](docs/sandboxing.md).

## Built-in MCP Servers

Kephal registers three grant-scoped stdio MCP servers bound to the active turn:

- **`kephal`** — Workspace coordination and cross-agent orchestration:
  - Interactive prompts: `ask_user` (animated native single-select, multi-select, and free-text cards)
  - Cross-agent delegation: `list_agents`, `delegate_task`, `subagent_status`, `subagent_wait`, `subagent_followup`, `subagent_cancel`
  - Sibling session & handoff collaboration: `thread_list`, `session_claim_files`, `session_release_files`, `message_send`, `session_messages`, `task_status`, `artifact_read`, `artifact_publish`
  - Headless DAG workflows: `flow_list`, `flow_run`, `flow_status`, `flow_wait`, `flow_confirm_timeout`, `flow_resolve`, `flow_cancel`
- **[`kephal_browser`](docs/browser-mcp.md)** — Use `list_tools` and `call_tool` to read semantic snapshots, target controls by ref, and verify actions in session tabs. Zig drives CEF 158 through CDP without injecting page scripts or taking screenshots for targeting.
- **`kephal_computer`** — Progressive-disclosure desktop automation tools (`list_tools`, `call_tool`) with OS-level password and secure-input protection. On macOS, window input defaults to strict background delivery. Raising a window, foreground input, desktop clicks or drags, and trajectory replay each require one-time approval within 60 seconds. Conflicting actions wait up to three seconds for input to stop, then cancel if you are still active. Background tasks in other apps can continue.

## Configuration & Data Directories

- **Release edition** stores its SQLite database, worktrees, runtime profiles, logs, browser profiles, and artifacts in `~/.kephal` (`%USERPROFILE%\.kephal` on Windows).
- **Dev edition** (built with `-Ddev=true` or `--dev` / `-Dev`, or launched with `KEPHAL_DEV=1` / `KEPHAL_CHANNEL=dev`) uses `~/.kephal-dev` for side-by-side isolation while reusing the Release CEF browser runtime read-only when available.
- Override at any time with `--data-dir <PATH>` or `KEPHAL_DATA_DIR`.

### Key Environment Variables

| Variable | Description |
| --- | --- |
| `KEPHAL_DATA_DIR` | Custom directory for SQLite DB, worktrees, runtime profiles, and artifacts. |
| `KEPHAL_DEV` / `KEPHAL_CHANNEL` | Set `KEPHAL_DEV=1` or `KEPHAL_CHANNEL=dev` to run against the isolated Dev edition data dir. |
| `KEPHAL_CODEX`, `KEPHAL_CLAUDE`, `KEPHAL_AGY`, `KEPHAL_PI`, `KEPHAL_DIM` | Explicit executable paths for each agent runtime CLI. |
| `KEPHAL_OPENCODE` | Explicit `opencode` executable path (`runtimes.opencode.executable` in settings takes priority). |
| `KEPHAL_AGY_TRANSPORT` | Set to `stream-json` to fall back from `agy acp` to legacy print mode. |
| `KEPHAL_CHROME` | Custom Chrome / Chromium binary path for web verification checks. |
| `KEPHAL_BROWSER_OUT_OF_PROCESS` | Set to `0` on Windows to host CEF in-process inside `kephal-gui` (while `kephal daemon` stays CEF-free). |
| `KEPHAL_WAIT_TIMEOUT` / `KEPHAL_HUMAN_TIMEOUT` | Override default CLI `--wait-timeout` (100s non-TTY) and `--human-timeout` (5m non-TTY) durations. |
| `KEPHAL_DAEMON_IDLE_TIMEOUT` | Override the 10-minute idle auto-exit duration for the detached daemon. |
| `KEPHAL_RELAY_URL` / `KEPHAL_RELAY_KEY` | Relay server endpoint and optional registration key for `kephal relay`. |

## Project Structure

```text
.
├── daemon/src/              # Pure-Zig `kephal` binary: daemon, CLI & MCP stdio bridges
│   ├── core/                # Single-thread Core Actor hub & domain RPC router (IPC v1 + v2)
│   ├── cli/                 # CLI subcommands: flow/dag, node, ctl, doctor, history, hook-shim, ping
│   ├── dag/                 # Workflow DAG compiler, runtime engine, human gates & node plugins
│   ├── runtime/             # Agent adapters: codex (app-server), claude, acp (agy), opencode (serve), pi, dim + discovery, auth & upgrades
│   ├── store/               # SQLite WAL store, 6-domain segment cache, VACUUM/idle compaction, migrations & .karc archives
│   ├── pty/                 # Cross-platform PTY host (openpty / ConPTY) with reconnect ring buffer & live agent detection
│   ├── workspace/           # Git worktrees, diffs, turn attribution & path-jailed file I/O + delete
│   ├── browser/             # Browser engine sidecar coordinator, CDP/AXTree agent & policy
│   ├── cua/                 # Computer Use (CUA) driver discovery, install manager & status probing
│   ├── subagent/            # Subagent coordination, file claims, sibling messages & artifacts
│   ├── ext/                 # Skills, MCP servers, slash commands & lifecycle hooks (read-only host CLI probing)
│   ├── providers/           # Model provider catalog, loopback HTTP/SSE protocol bridges, OAuth & quotas
│   ├── relay/               # SPAKE2 pairing & end-to-end encrypted relay
│   ├── github/              # PR & Issue panels backed by `gh` CLI queries
│   ├── sandbox/             # OS sandbox detection, policy preview & self-test
│   ├── judge/               # System-1 judgment HTTP client
│   ├── net/                 # Outbound HTTP, SSE, WebSocket adapters and proxy detection
│   ├── mcp/                 # MCP stdio <-> IPC bridges (`mcp`, `browser-mcp`, `computer-mcp`)
│   └── updater/             # GitHub release check, SHA-256 verification & atomic self-replace
├── kits/kephal-core/        # Layout, virtual lists, motion, UTF-8 boundaries, search, editing, selection and popovers
├── kits/kephal-content/     # Streaming Markdown, HTML, syntax highlighting and diff models
├── gui/src/                 # Pure-Zig `kephal-gui` desktop app (Direct3D 11 on Windows, AppKit + Core Animation on macOS, Vulkan 1.3 on Linux)
│   ├── gpu/                 # Direct3D 11, Core Animation and Vulkan 1.3 renderers, shaders, scroll-blit & GPU resource management
│   ├── ui/                  # Atelier Liquid Glass widgets, themes, Kubai motion icons, text shaping & scene compiler
│   ├── views/               # workbench, workspace, studio (board & DAG canvas), and settings views
│   ├── rich/                # Content exports, Kubai icons, SVG, images and `libghostty-vt` terminal
│   ├── app/                 # Daemon IPC client, protocol types, preferences & async worker
│   ├── desktop/             # Window shell, actions, OS file watcher (`fs_watch`), wallpapers & notifications
│   └── platform/            # Windows (Win32 + WinRT Toast), macOS & Linux (Wayland) backends
├── browser-engine/src/      # Pure-Zig out-of-process CEF 158 engine (`kephal-browser-engine`)
├── installer/src/           # Pure-Zig single-file self-extracting Windows installer
├── shared/src/              # HTTP/1.1, HTTP/2, HTTP/3 over QUIC, WebSocket, IPC, model names and SHM ring buffer
├── protocol/                # IPC wire contract & RPC golden fixtures
├── assets/                  # Brand marks, icons, provider catalog & CUA tool schemas
├── third_party/             # Vendored C sources: sqlite3, zstd & qrcodegen
├── packaging/               # Linux (tar.gz / AppDir / pacman), macOS (.app / DMG) & Windows Setup
├── scripts/                 # Per-platform GUI build scripts, shader compilers & libghostty-vt fetchers
├── design.md                # Atelier UI design language & GPU performance specification (English)
└── docs/                    # Architecture, DAG, hooks, sandboxing & terminal pane specifications
```

## Development & Testing

```bash
make build          # fast local hybrid build into bin/ (targets: build-daemon, build-gui, build-browser-engine, build-installer)
make build-release  # full LLVM -O3 ReleaseFast build into bin/
make test-kits      # standalone core and content tests
(cd gui && zig build kit-bench -Doptimize=ReleaseFast)  # lists, filters, Markdown and undo history
make test           # all test suites (targets: test-shared, test-daemon, test-browser-engine, test-installer, test-gui)
```

Set `KEPHAL_VERSION=<semver>` (or build on an exact git tag) to stamp the release version; individual Zig components accept `zig build -Dversion=<semver>`.

Additional technical documentation:
- [ZUI integration and standalone Kephal packages (Chinese)](docs/zui-integration.zh-CN.md)
- [UI Design System & Engineering Spec (`design.md`)](design.md)
- [IPC & Wire Protocol Contract (`protocol/README.md`)](protocol/README.md)
- [Headless DAG Orchestration (`docs/headless-dag-orchestration.md`)](docs/headless-dag-orchestration.md)
- [Lifecycle Hooks (`docs/lifecycle-hooks.md`)](docs/lifecycle-hooks.md)
- [OS Sandboxing (`docs/sandboxing.md`)](docs/sandboxing.md)
- [Terminal Panes (`docs/terminal-panes.md`)](docs/terminal-panes.md)
- [Shared HTTP client and benchmarks (Chinese)](docs/http-client.md)
- [Acceptance Notes (`docs/acceptance.md`)](docs/acceptance.md)

## License

Kephal is licensed under the [MIT + NO CLAUDE License (MITNC-1.0)](LICENSE). Copyright © 2026 Viking602.

Section 2 excludes Anthropic, PBC and the other parties defined there. Third-party code and assets retain their respective licenses.
