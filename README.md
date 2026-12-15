<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/brand/lockup-horizontal-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="assets/brand/lockup-horizontal-light.svg">
  <img alt="Kephal" src="assets/brand/lockup-horizontal-dark.svg" height="56">
</picture>

<p><strong>A native, local-first multi-agent engineering workbench written in pure Zig.</strong></p>

<p>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-38BE9A.svg" alt="License: MIT"></a>
  <img src="https://img.shields.io/badge/Zig-0.17.1-F7A41D.svg?logo=zig&logoColor=white" alt="Zig 0.17.1">
  <img src="https://img.shields.io/badge/Platform-Windows%20%7C%20macOS%20%7C%20Linux-555555.svg" alt="Platform: Windows | macOS | Linux">
</p>

<p>
  <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a>
</p>

</div>

---

**Kephal** is a GPU-accelerated desktop workbench for orchestrating multiple AI coding agents side by side on your local machine. Its native desktop UI connects over local IPC to a persistent background daemon, so sessions, isolated Git worktrees, verification runs, and terminal panes survive desktop restarts.

## Highlights

- **Multi-Runtime Agent Orchestration** — Run **Codex**, **Claude Code**, **Antigravity (AGY)**, **Pi**, **DimAgent**, and **OpenCode** in one unified workbench with warm process pooling, zero-intrusion profile isolation, native in-app OAuth sign-in & runtime installation/upgrades, per-session model & thinking-effort selection, live execution traces, mid-turn steering, drag-reorderable message queue, quota tracking, and an on-demand CPU/memory/GPU monitor.
- **Cross-Agent Delegation & Automated Review** — Delegate subtasks across runtimes via `@agent` mentions or built-in MCP tools (`delegate_task`, `subagent_wait`, `subagent_followup`), coordinate sibling sessions with file-claim locks and bilateral messaging, hand off work across projects with frozen contracts, and run structured **Claude Review** loops (up to three revision rounds before delivery acceptance).
- **Isolated Git Worktrees, Multi-Folder Workspaces & GitHub Dock** — Every session can run in its own branch and Git worktree (plain directories and multi-folder workspace links are also supported). Inspect syntax-highlighted read cards, inline rich media/SVG previews, inline and side-by-side per-turn diffs, Git Log & branch workflows, and Pull Requests, Issues, and CI status directly inside the workspace dock.
- **Native VT Terminal & CLI Workbench** — Built-in `libghostty-vt` VT engine rendered natively by the Zig GPU renderer with split panes, scrollback, **OSC 7501** Program Status Protocol (live working/blocked/done/error badges & progress), and daemon-backed reconnection — alongside a **CLI Workbench** featuring a task board, persistent **Tern** terminal tabs, and a visual **DAG workflow** canvas.
- **Pure-Zig Embedded Browser & Computer Use** — Includes a **pure-Zig CEF 158** out-of-process browser engine (`browser-engine/`) that loads the CEF C API at runtime (`dlopen` / `LoadLibraryExW`) and delivers shared-memory zero-copy frames, Chrome-based web verification with DOM assertions and screenshots, and progressive-disclosure **Computer Use (CUA)** with automatic password and secure-input guards.
- **Built-in MCP Servers, Custom Providers & Plugins** — Exposes session-scoped stdio MCP servers (`kephal`, `kephal_browser`, `kephal_computer`), routes custom OpenAI / Anthropic / Magpie model providers (including sharing custom pools with OpenCode), and supports lifecycle hooks (`hook-shim`; one Kephal-managed hook set enforced in every agent's isolated profile, plus the project's own `.claude` / `.codex` hook files — see [docs/lifecycle-hooks.md](docs/lifecycle-hooks.md)), **moejs** JS/TS script plugins, and Pi marketplace extensions.
- **End-to-End Encrypted Remote Relay** — Pair remote machines via QR code or SPAKE2 (`kephal relay`) to send RPCs and proxy sessions over E2EE without opening inbound ports.
- **Atelier Floating Island UI** — Native desktop interface built on the project's own Zig GPU renderer (`gui/src/gpu/`, `gui/src/ui/` — **Direct3D 11 + DXGI `Present1`** on Windows, **Vulkan 1.3** on macOS via MoltenVK and Linux Wayland) with calibrated Liquid Glass materials, 7 themes (**FireFly**, **Nebula Glass**, **Graphite**, and four Dark-Horizon themes: **Velvet Eclipse**, **Glacier Violet**, **Wonder Horizon**, **Aurora Slate**), light/dark modes, bilingual UI (English / Chinese), **ProMotion 120 Hz VRR** smooth scrolling with zero-copy ring-buffered hardware scroll caching (`scroll_blit`), bottom-docked Liquid Glass `ask_user` cards, a priority chat navigator, and strict **0 FPS at rest** GPU efficiency.
- **Local-First SQLite Storage & Compaction** — Persists sessions, turns, and artifacts in SQLite WAL with a six-domain segment cache, real `VACUUM` + idle auto-compaction, and seekable `.karc` session archives.

## Supported Agent Runtimes

| Runtime | Protocol / Transport | Auth & Isolation | Override Env Var |
| --- | --- | --- | --- |
| **Codex** | App Server JSON-RPC (warm process pool) | Native CLI OAuth / API key; zero-intrusion `CODEX_HOME` probe isolation | `KEPHAL_CODEX` |
| **Claude Code** | Headless `stream-json` + control channel | Native CLI OAuth / API key / custom Anthropic & Magpie routing | `KEPHAL_CLAUDE` |
| **Antigravity (AGY)** | ACP (`agy acp`), fallback `stream-json` | Native CLI OAuth; per-session model, effort & mode control | `KEPHAL_AGY` |
| **Pi** | Headless JSONL RPC (`pi --mode rpc`) | Multi-provider OAuth / API keys; `--agent-dir` isolation | `KEPHAL_PI` |
| **DimAgent** | Multiplexed `dim-app-server` JSON-RPC 2.0 NDJSON | Native CLI OAuth / isolated home daemon | `KEPHAL_DIM` |
| **OpenCode** | ACP (`opencode acp`) | `opencode auth login` sign-in; XDG config, data and cache dirs in the Kephal profile; per-session `provider/model` | `KEPHAL_OPENCODE` |

## Getting Started

### Prebuilt Releases & Pre-releases

Download prebuilt installers from [GitHub Releases](https://github.com/Viking602/Kephal/releases):

- **Windows (x64)**: `Kephal-Setup-windows-amd64.exe` (single-file installer with bundled CEF 158 browser engine)
- **macOS (Apple Silicon & Intel)**: signed & notarized `Kephal-darwin-arm64.dmg` / `Kephal-darwin-amd64.dmg`
- **Linux (Wayland / XDG — x86_64 & arm64)**: `kephal-linux-amd64.tar.gz` / `kephal-linux-arm64.tar.gz`
- **Arch Linux / Omarchy (x86_64)**: `kephal-<pkgver>-1-x86_64.pkg.tar.zst`

Pre-release builds (e.g. `v1.0.0-alpha.1`, `beta`, `rc`) are published as GitHub Pre-releases without replacing the stable `Latest` release. To receive pre-release update checks inside Kephal, enable **Settings → About → Include pre-releases**.

### Prerequisites

- **Zig 0.17.1**
- **GUI build dependencies** — FreeType, HarfBuzz, fontconfig, and Vulkan headers/loader (macOS/Linux; Windows uses native Direct3D 11 at runtime and MSYS2 FreeType, HarfBuzz & Vulkan headers at build time; on NixOS run every build command inside `nix develop`)
- **Git**
- At least one supported agent CLI installed and authenticated (Codex, Claude Code, AGY, Pi, DimAgent, or OpenCode)
- *(Optional)* Chrome or Chromium for external web verification checks

### Build & Run from Source

The built-in terminal loads the `libghostty-vt` library at run time. The build scripts download the pinned build from `scripts/ghostty-vt.pin`, check its SHA-256, and put it beside `kephal-gui`. To use a local build of the library, set `KEPHAL_GHOSTTY_VT_LIB` to its path.

#### Windows (PowerShell)

```powershell
git clone https://github.com/Viking602/Kephal.git
cd Kephal
pwsh scripts\build-gui-windows.ps1                                   # -> bin\kephal-gui.exe
cd daemon; zig build -Doptimize=ReleaseFast -Dwindows-gui=true; cd ..
Copy-Item daemon\zig-out\bin\kephal.exe bin\kephal.exe
.\bin\kephal.exe
```

Build the single-file Windows installer

```powershell
.\packaging\windows\package-windows.ps1         # -> dist/Kephal-Setup-windows-amd64.exe (all-in-one installer with bundled CEF 158 browser engine)
.\packaging\windows\package-windows.ps1 -Dev    # -> dist/Kephal-Dev-Setup-windows-amd64.exe
```

Setup reuses the registered installation directory by default. Choose **Yes** to install or upgrade in place and keep your sessions and preferences, **No** to select another directory, or **Cancel** to exit. For a portable copy, select the folder containing `kephal.exe`. New installations default to `%LOCALAPPDATA%\Programs\Kephal`. Uninstall from **Installed apps** in Windows Settings.

For unattended installs, close the target copy first and pass `/S` or `-silent`. Optional flags include `-dir <path>`, `-no-launch` and `-no-shortcuts`. Use `-extract-only -dir <path>` for a portable copy without shortcuts or registry changes.

#### macOS

```bash
git clone https://github.com/Viking602/Kephal.git
cd Kephal
bash packaging/macos/package-macos.sh  # -> bin/Kephal.app + dist/Kephal-darwin-<arch>.dmg (bundled CEF 158 browser engine)
# Pass --dev for Kephal Dev, or --no-dmg to build only the .app bundle
```

You can also launch directly from source without creating an `.app` bundle:

```bash
make build          # -> bin/kephal, bin/kephal-gui, bin/kephal-browser-engine
./bin/kephal gui
```

> **macOS packaging options:** Set `KEPHAL_SKIP_BROWSER_BUNDLE=1` to skip bundling Spotify CEF 158 into `Contents/Helpers`. For distribution builds, set `KEPHAL_SIGN_IDENTITY` (and optionally `KEPHAL_HARDENED_RUNTIME=1` and `KEPHAL_ENTITLEMENTS`) to sign with a Developer ID certificate.

#### Linux

```bash
git clone https://github.com/Viking602/Kephal.git
cd Kephal
make build          # -> bin/kephal, bin/kephal-gui, bin/kephal-browser-engine
./bin/kephal gui
```

To build the Linux release artifacts:

```bash
bash packaging/linux/package-linux.sh        # -> dist/kephal-linux-<arch>.tar.gz (add --keep-appdir for the AppDir layout)
bash packaging/linux/package-linux-arch.sh   # -> dist/kephal-<version>-1-<arch>.pkg.tar.zst (pacman package; needs makepkg or docker)
```

### Basic Workflow

1. Open **Settings → Runtimes** to confirm your installed agent CLIs are detected (or sign in via in-app OAuth / configure custom model providers).
2. Import a Git repository (with at least one commit) or a plain working directory.
3. Start a new session and send a task. Kephal provisions an isolated branch and worktree, streams thinking and tool traces in real time, and surfaces diffs, verification runs, collaboration handoffs, and browser evidence in the **Workspace** panel.
4. Open the integrated terminal drawer to run commands inside the worktree. To keep sessions and terminals alive even after closing the desktop window, start `kephal daemon` first and connect `kephal gui` to the same data directory.

## CLI Modes & Persistent Daemon

The single `kephal` binary serves all desktop, daemon, diagnostic, relay, and MCP entrypoints:

| Command | Description |
| --- | --- |
| `kephal` / `kephal gui` | Launch the native desktop workbench (single-instance per data directory, pure IPC client to the detached daemon). |
| `kephal --mode <desktop\|tui\|terminal>` | Open the window in one mode for this launch: Desktop, TUI, or Pure Terminal. The flag also works after `kephal gui`. The saved mode does not change. |
| `kephal daemon [--exit-with-parent]` | Run the persistent background daemon independently of the GUI. With `--exit-with-parent`, the daemon stops when its standard input closes. |
| `kephal flow <ls\|inspect\|run\|wait\|status\|resolve\|resume\|cancel\|shim\|trust>` | Run, observe, and control headless DAG workflows (alias: `kephal dag`); auto-spawns the detached daemon. |
| `kephal node <ls\|inspect\|run>` | Discover and execute single reusable node plugins directly from the CLI (Agents-as-CLI). |
| `kephal doctor` | Inspect the sandbox, the Computer Use driver, the updater and the detected runtimes as JSON. |
| `kephal version` / `kephal --version` | Print the version and the build fingerprint. |
| `kephal ping` | Ask the running daemon for its ping reply. |
| `kephal ctl <METHOD> [JSON\|-]` | Call one daemon IPC method and print the JSON reply. `-` reads the JSON parameters from standard input. `--command-id` makes a retried mutation run once. |
| `kephal ctl restart [--force]` | Restart the daemon of the data directory. A daemon with active work refuses. With `--force`, the daemon cancels its work and stops, and a new daemon starts. |
| `kephal history [THREAD] [--list] [--limit N] [--markers] [--plain] [--json] [--top]` | Print the conversation of a thread as text, as a key-marker table or as JSON. `--list` lists the threads. |
| `kephal relay <status\|pair\|revoke>` | Show the relay state. Pair this machine as a peer client (`--qr`, or `--relay` and `--code`; `--name`, `--connect`, `--out FILE`). Revoke a paired peer (`--peer`). |
| `kephal mcp` | Stdio MCP server for `kephal` (workspace collaboration, `ask_user`, subagents). |
| `kephal browser-mcp` | Stdio MCP server for `kephal_browser` (embedded CEF 158 browser control). |
| `kephal computer-mcp` | Stdio MCP server for `kephal_computer` (desktop automation with secure-input guards). |

Every command accepts `--data-dir DIR`. The MCP modes also read `--token` and `--thread-id`. The browser engine is a separate binary, `kephal-browser-engine` in `bin/`, that the daemon starts.

```bash
# Diagnostics & IPC inspection
kephal doctor
kephal ctl snapshot
```

## Headless DAG Orchestration (CLI & External MCP)

Kephal workflows and node plugins can be invoked headlessly from external coding agents (such as Claude Code or Codex) or scripts without opening the desktop UI. All entrypoints auto-spawn the detached `kephal daemon` on demand and share a unified **two-phase invocation model**:

1. **Immediate receipt**: As soon as a run starts, `kephal flow run` / `kephal node run` immediately prints `status: started` and `run_id: <id>` on stdout (and `kephal mcp --external` returns a `CreateTaskResult` when the client supports `io.modelcontextprotocol/tasks`, or `status: started` + `run_id` otherwise). Killing or disconnecting the caller never cancels the daemon run—use `kephal flow cancel <run_id>` to cancel explicitly.
2. **Completion delivery**: When the run finishes or hands off, stdout (or `tasks/get` / `flow_wait`) returns a compact summary block with `ports`, `summary`, and `artifacts`. CLI exit codes distinguish outcomes: `0` (all terminal ports in `success_ports`), `3` (completed with a non-success/negative port), `2` (handoff: `waiting_human` or `--wait-timeout` reached while still `running`), `1` (engine failure or invalid arguments).

### Background Command Usage

Because external agent harnesses enforce per-command tool timeouts (e.g. 2 minutes in Claude Code), prefer running long workflows as a background shell command with `--wait-timeout 0`:

```bash
# Recommended for background agent execution (no client-side wait cap; notifies on exit)
kephal flow run pr_merge --goal "Verify and merge session archive fix" --wait-timeout 0

# Foreground bounded wait (default: 100s in non-TTY pipes, unlimited in interactive TTY)
kephal flow run bug_fix --goal "Fix race in store" --wait-timeout 100s
kephal flow wait <run_id>           # Re-attach and wait for completion
kephal flow status <run_id> -w      # Live tree progress in an interactive terminal
```

For MCP clients without the Tasks extension (such as Codex), call `flow_run` (returns immediately with `run_id`) followed by `flow_wait(run_id)` (defaults to 50s with periodic `notifications/progress` heartbeats).

### Human Gates (Scheme A → Scheme B)

When a workflow reaches a `human` gate node:

1. **Scheme A (live wait)**: Kephal dispatches an OS desktop notification and pauses the node while keeping the run live in the GUI canvas and `kephal flow status -w`. If resolved within `--human-timeout` (default `5m` in non-TTY, unlimited in TTY), the run continues seamlessly.
2. **Scheme B (timeout handoff)**: Once `--human-timeout` elapses (or immediately with `--human-timeout 0s`), the CLI exits with code `2` and prints `status: waiting_human`, `blocked_node`, `available_ports`, and the exact `resume_cmd` (MCP Tasks similarly completes with the same handoff block). After confirming with the user, resume the run:

```bash
kephal flow resolve <run_id> [node_id] --port <port> --note "LGTM" --wait
```

Project-level packages under `.kephal/{flows,nodes}/` require interactive local trust confirmation before execution (`kephal flow trust <flow|path>` or the GUI confirmation dialog).

## Sandboxing

Kephal can run every agent it launches inside an OS sandbox: chat sessions, CLI terminal
tabs, DAG agent and shell nodes, and subagents. Pick a backend in **Settings → Sandbox**.
The page detects what is installed and shows its path and version.

- Linux: Bubblewrap (bwrap), Landlock, Podman, Docker, Firejail, nsjail, systemd-run.
- macOS: sandbox-exec.
- Windows: detected, not supported yet.

The default is **None (host)**. A sandboxed agent can write the project, sees the system
read-only and gets a private `/tmp` and an empty `$HOME` with only its own CLI, profile,
hook shim, MCP config and the Kephal IPC socket bound back in. Network (on by default),
SSH agent, GPU, extra paths and per-project overrides are configurable. DAG nodes keep
their `sandbox_cfg`, which is enforced by the selected backend; under None they run on
the host with a *degraded* warning. A missing backend fails the launch instead of falling
back to the host. See [docs/sandboxing.md](docs/sandboxing.md) for the backend matrix,
policy mapping and per-OS limitations.

## Built-in MCP Servers

Kephal registers three grant-scoped MCP servers bound to the active session turn:

- **`kephal`** — Workspace coordination and cross-agent orchestration:
  - Interactive prompts: `ask_user` (native single-select, multi-select, and free-text cards)
  - Cross-agent delegation: `list_agents`, `delegate_task`, `subagent_status`, `subagent_wait`, `subagent_followup`, `subagent_cancel`
  - Sibling session & handoff collaboration: `thread_list`, `session_claim_files`, `session_release_files`, `message_send`, `session_messages`, `task_status`, `artifact_read`, `artifact_publish`
  - Plugin tools: dynamically registered `plugin_*` tools contributed by **moejs** extensions
- **`kephal_browser`** — Progressive-disclosure embedded browser tools (`list_tools`, `call_tool`) backed by the CEF 158 sidecar with accessibility tree refs and automatic secret/password redaction.
- **`kephal_computer`** — Progressive-disclosure desktop automation tools (`list_tools`, `call_tool`) with OS-level password and secure-input protection.

## Configuration & Data Directories

- **Release edition** stores its SQLite database, worktrees, logs, browser profiles, and artifacts in `~/.kephal` (`%USERPROFILE%\.kephal` on Windows).
- **Dev edition** (built with `zig build -Ddev=true` in `daemon/` or the packaging scripts' `--dev` / `-Dev` flag, or run with `KEPHAL_DEV=1` / `KEPHAL_CHANNEL=dev`) uses `~/.kephal-dev` for full side-by-side isolation while optionally reusing the Release CEF browser runtime read-only.
- Override the data directory at any time with `--data-dir <PATH>` or `KEPHAL_DATA_DIR`.

### Key Environment Variables

| Variable | Description |
| --- | --- |
| `KEPHAL_DATA_DIR` | Custom directory for SQLite DB, worktrees, and artifacts. |
| `KEPHAL_DEV` / `KEPHAL_CHANNEL` | Set `KEPHAL_DEV=1` or `KEPHAL_CHANNEL=dev` to run against the isolated Dev edition data dir. |
| `KEPHAL_CODEX`, `KEPHAL_CLAUDE`, `KEPHAL_AGY`, `KEPHAL_PI`, `KEPHAL_DIM` | Explicit executable paths for each agent runtime CLI. |
| `KEPHAL_OPENCODE` | Explicit `opencode` executable path. A `runtimes.opencode.executable` setting takes priority. |
| `KEPHAL_AGY_TRANSPORT` | Set to `stream-json` to fall back from `agy acp` to legacy print mode. |
| `KEPHAL_CHROME` | Custom Chrome / Chromium binary path for web verification checks. |
| `KEPHAL_TERN` | Custom `tern` CLI binary path for persistent CLI workbench tabs. |
| `KEPHAL_BROWSER_OUT_OF_PROCESS` | Set to `0` on Windows to host CEF in-process inside `kephal gui` (while `kephal daemon` remains CEF-free and attaches over the shared socket). |
| `KEPHAL_WAIT_TIMEOUT` / `KEPHAL_HUMAN_TIMEOUT` | Override default CLI `--wait-timeout` (100s non-TTY) and `--human-timeout` (5m non-TTY) durations. |
| `KEPHAL_DAEMON_IDLE_TIMEOUT` | Override the 10-minute idle auto-exit duration for the detached daemon. |
| `KEPHAL_RELAY_URL` / `KEPHAL_RELAY_KEY` | Relay server endpoint and optional registration key for `kephal relay`. |

## Project Structure

```text
.
├── daemon/src/              # Pure-Zig `kephal` binary: daemon, CLI & MCP stdio bridges
│   ├── core/                # Single-thread Core Actor hub & domain RPC router (IPC v1 + v2)
│   ├── runtime/             # Agent adapters: codex, claude, acp (agy, opencode), pi, dim + discovery, auth & upgrades
│   ├── store/               # SQLite WAL store, 6-domain segment cache, VACUUM/idle compaction, migrations & .karc archives
│   ├── pty/                 # Cross-platform PTY host (openpty / ConPTY) with reconnect ring buffer
│   ├── workspace/           # Git worktrees, diffs, turn attribution & path-jailed file I/O
│   ├── browser/             # Browser engine sidecar coordinator, CDP/AXTree agent & policy
│   ├── cua/                 # Computer Use (CUA) driver discovery & status probing
│   ├── tern_dag/            # Tern terminal tabs, DAG workflow engine, board & studio portal
│   ├── subagent/            # Subagent coordination, file claims, sibling messages & artifacts
│   ├── ext/                 # Skills, MCP servers & lifecycle hooks (read-only host CLI probing)
│   ├── providers/           # Model provider catalog, loopback proxy & OAuth
│   ├── relay/               # SPAKE2 pairing & end-to-end encrypted relay
│   ├── github/              # PR & Issue panels backed by `gh` CLI queries
│   ├── sandbox/             # OS sandbox detection, policy preview & self-test
│   ├── judge/               # System-1 judgment HTTP client
│   ├── net/                 # Outbound HTTP/HTTP2/SSE client (libcurl / WinHTTP)
│   ├── mcp/                 # MCP stdio <-> IPC bridge (`mcp`, `browser-mcp`, `computer-mcp`)
│   └── updater/             # GitHub release check, SHA-256 verification & atomic self-replace
├── gui/src/                 # Pure-Zig `kephal-gui` desktop app (Direct3D 11 on Windows, Vulkan 1.3 on macOS/Linux)
│   ├── gpu/                 # Direct3D 11 & Vulkan 1.3 renderers, shaders, scroll-blit & GPU resource management
│   ├── ui/                  # Atelier Liquid Glass widgets, themes, text shaping & scene compiler
│   ├── views/               # workbench, workspace, studio (board & DAG canvas) and settings views
│   ├── core/                # Layout engine, geometry, motion springs & virtual lists
│   ├── rich/                # Kubai icons, SVG, Markdown, syntax, images & `libghostty-vt` terminal
│   ├── app/                 # Daemon IPC client, protocol types, preferences & async worker
│   ├── desktop/             # Window shell, actions, wallpapers & notifications
│   └── platform/            # Windows (win32), macOS & Linux (Wayland) window backends
├── browser-engine/src/      # Pure-Zig out-of-process CEF 158 engine (`kephal-browser-engine`)
├── installer/src/           # Pure-Zig single-file self-extracting Windows installer
├── shared/src/              # Shared IPC transport, framing, protocol types & SHM ring buffer
├── protocol/                # IPC wire contract & RPC golden fixtures
├── assets/                  # Brand marks, icons, provider catalog & Tern studio page
├── third_party/             # Vendored C sources: sqlite3, zstd & qrcodegen
├── packaging/               # Linux (tar.gz / AppDir / pacman), macOS (.app / DMG) & Windows Setup
├── scripts/                 # Per-platform GUI build scripts, shader compilers & libghostty-vt fetchers
├── design.md                # Atelier UI design language & GPU performance specification (zh-CN)
└── docs/acceptance.md       # V1 implementation acceptance notes (zh-CN)
```

## Development & Testing

```bash
make build          # all binaries into bin/ (targets: build-daemon, build-gui, build-browser-engine, build-installer)
make test           # all test suites (targets: test-shared, test-daemon, test-browser-engine, test-installer, test-gui)
```

Set `KEPHAL_VERSION=<semver>` (or build an exact git tag) to stamp the release version; a single component takes `zig build -Dversion=<semver>`.

Additional technical documentation:
- [UI Design System & Engineering Spec (`design.md`)](design.md)
- [IPC & Wire Protocol Contract (`protocol/README.md`)](protocol/README.md)
- [Headless DAG Orchestration (`docs/headless-dag-orchestration.md`)](docs/headless-dag-orchestration.md)
- [Lifecycle Hooks (`docs/lifecycle-hooks.md`)](docs/lifecycle-hooks.md)
- [OS Sandboxing (`docs/sandboxing.md`)](docs/sandboxing.md)
- [Terminal Panes (`docs/terminal-panes.md`)](docs/terminal-panes.md)
- [Acceptance Notes (`docs/acceptance.md`)](docs/acceptance.md)

## License

Released under the [MIT License](LICENSE). Copyright © 2026 Viking602.
