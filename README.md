<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/brand/lockup-horizontal-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="assets/brand/lockup-horizontal-light.svg">
  <img alt="Kephal" src="assets/brand/lockup-horizontal-dark.svg" height="56">
</picture>

<p><strong>A native, local-first multi-agent engineering workbench built with Go and MyGo.</strong></p>

<p>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-38BE9A.svg" alt="License: MIT"></a>
  <img src="https://img.shields.io/badge/Go-1.27.4-00ADD8.svg?logo=go&logoColor=white" alt="Go 1.27.4">
  <img src="https://img.shields.io/badge/Platform-Windows%20%7C%20macOS%20%7C%20Linux-555555.svg" alt="Platform: Windows | macOS | Linux">
</p>

<p>
  <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a>
</p>

</div>

---

**Kephal** is a GPU-accelerated desktop workbench for orchestrating multiple AI coding agents side by side on your local machine. Its native desktop UI connects over local IPC to a persistent background daemon, so sessions, isolated Git worktrees, verification runs, and terminal panes survive desktop restarts.

## Highlights

- **Multi-Runtime Agent Orchestration** — Run **Codex**, **Claude Code**, **Antigravity (AGY)**, **Pi**, and **DimAgent** in one unified workbench with warm process pooling, zero-intrusion profile isolation, native in-app OAuth sign-in, per-session model & thinking-effort selection, live execution traces, mid-turn steering, and quota tracking.
- **Cross-Agent Delegation & Automated Review** — Delegate subtasks across runtimes via `@agent` mentions or built-in MCP tools (`delegate_task`, `subagent_wait`, `subagent_followup`), coordinate sibling sessions with file-claim locks and bilateral messaging, hand off work across projects with frozen contracts, and run structured **Claude Review** loops (up to three revision rounds before delivery acceptance).
- **Isolated Git Worktrees & GitHub Dock** — Every session can run in its own branch and Git worktree (plain directories are also supported). Inspect inline and side-by-side per-turn diffs, browse Git Log & branch workflows, and track Pull Requests, Issues, and CI status directly inside the workspace dock.
- **Native VT Terminal & CLI Workbench** — Built-in Go VT terminal engine rendered natively in MyGo with split panes, scrollback, **OSC 7501** Program Status Protocol (live working/blocked/done/error badges & progress), and daemon-backed reconnection — alongside a **CLI Workbench** featuring a task board, persistent **Tern** terminal tabs, and a visual **DAG workflow** canvas.
- **Pure-Go Embedded Browser & Computer Use** — Includes a **100% pure-Go (`CGO_ENABLED=0`) CEF 158** out-of-process browser engine (`sidecar/browser-engine`) powered by `purego` and shared-memory zero-copy frames, Chrome-based web verification with DOM assertions and screenshots, and progressive-disclosure **Computer Use (CUA)** with automatic password and secure-input guards.
- **Built-in MCP Servers, Custom Providers & Plugins** — Exposes session-scoped stdio MCP servers (`kephal`, `kephal_browser`, `kephal_computer`), routes custom OpenAI / Anthropic / Magpie model providers, and supports lifecycle hooks (`hook-shim`), **moejs** JS/TS script plugins, and Pi marketplace extensions.
- **End-to-End Encrypted Remote Relay** — Pair remote machines via QR code or SPAKE2 (`kephal relay`) to send RPCs and proxy sessions over E2EE without opening inbound ports.
- **Atelier Floating Island UI** — Native desktop interface built on [MyGo](https://mygo.run/docs/ui) with calibrated Liquid Glass materials, multiple themes (FireFly, Nebula Glass, Graphite), light/dark modes, bilingual UI (English / Chinese), and strict **0 FPS at rest** GPU efficiency.

## Supported Agent Runtimes

| Runtime | Protocol / Transport | Auth & Isolation | Override Env Var |
| --- | --- | --- | --- |
| **Codex** | App Server JSON-RPC (warm process pool) | Native CLI OAuth / API key; zero-intrusion `CODEX_HOME` probe isolation | `KEPHAL_CODEX` |
| **Claude Code** | Headless `stream-json` + control channel | Native CLI OAuth / API key / custom Anthropic & Magpie routing | `KEPHAL_CLAUDE` |
| **Antigravity (AGY)** | ACP (`agy acp`), fallback `stream-json` | Native CLI OAuth; per-session model, effort & mode control | `KEPHAL_AGY` |
| **Pi** | Headless JSONL RPC (`pi --mode rpc`) | Multi-provider OAuth / API keys; `--agent-dir` isolation | `KEPHAL_PI` |
| **DimAgent** | Multiplexed `dim-app-server` JSON-RPC 2.0 NDJSON | Native CLI OAuth / isolated home daemon | `KEPHAL_DIM` |

## Getting Started

### Prerequisites

- **Go 1.27.4+**
- **Git**
- At least one supported agent CLI installed and authenticated (Codex, Claude Code, AGY, Pi, or DimAgent)
- *(Optional)* Chrome or Chromium for external web verification checks

### Build & Run from Source

#### Windows (PowerShell)

```powershell
git clone https://github.com/Viking602/Kephal.git
cd Kephal
.\scripts\gen-windows-rsrc.ps1
go build -ldflags="-H windowsgui" -o bin/kephal.exe ./cmd/kephal
.\bin\kephal.exe
```

To build a portable Windows archive (including `LICENSE`, `README.md`, and third-party dependency licenses):

```powershell
.\scripts\package-windows.ps1         # -> dist/Kephal-Setup-windows-amd64.exe (all-in-one installer with bundled CEF 158 browser engine)
.\scripts\package-windows.ps1 -Dev    # -> dist/Kephal-Dev-Setup-windows-amd64.exe
```

#### macOS

```bash
git clone https://github.com/Viking602/Kephal.git
cd Kephal
bash scripts/package-macos.sh         # -> bin/Kephal.app + dist/Kephal-darwin-<arch>.dmg (bundled CEF 158 browser engine)
# Pass --dev for Kephal Dev, or --no-dmg to build only the .app bundle
```

You can also launch directly from source without creating an `.app` bundle:

```bash
go run ./cmd/kephal gui
```

> **macOS packaging options:** Set `KEPHAL_SKIP_BROWSER_BUNDLE=1` to skip bundling Spotify CEF 158 into `Contents/Helpers`. For distribution builds, set `KEPHAL_SIGN_IDENTITY` (and optionally `KEPHAL_HARDENED_RUNTIME=1` and `KEPHAL_ENTITLEMENTS`) to sign with a Developer ID certificate.

#### Linux

```bash
git clone https://github.com/Viking602/Kephal.git
cd Kephal
go build -o bin/kephal ./cmd/kephal
./bin/kephal gui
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
| `kephal` / `kephal gui` | Launch the native desktop workbench (single-instance per data directory). |
| `kephal daemon` | Run the persistent background daemon independently of the GUI. |
| `kephal doctor` | Inspect detected runtimes, Git, Chrome, Computer Use driver, and daemon connectivity as JSON. |
| `kephal ctl <METHOD> [JSON]` | Invoke a daemon IPC method directly (supports `--command-id` for idempotent retries). |
| `kephal relay <status\|host\|pair\|connect\|revoke\|ctl>` | Manage E2EE remote relay hosting, QR/SPAKE2 pairing, and remote RPC execution. |
| `kephal mcp` | Stdio MCP server for `kephal` (workspace collaboration, `ask_user`, subagents, plugins). |
| `kephal browser-mcp` | Stdio MCP server for `kephal_browser` (embedded CEF 158 browser control). |
| `kephal computer-mcp` | Stdio MCP server for `kephal_computer` (desktop automation with secure-input guards). |
| `kephal browser-engine` | Out-of-process pure-Go CEF 158 rendering engine entrypoint. |
| `kephal hook-shim` | Execute shell or **moejs** JS/TS lifecycle hooks for agent events. |

```bash
# Diagnostics & IPC inspection
kephal doctor
kephal ctl snapshot
```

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
- **Dev edition** (built with `-tags dev`, or run with `KEPHAL_DEV=1` / `KEPHAL_CHANNEL=dev`) uses `~/.kephal-dev` for full side-by-side isolation while optionally reusing the Release CEF browser runtime read-only.
- Override the data directory at any time with `--data-dir <PATH>` or `KEPHAL_DATA_DIR`.

### Key Environment Variables

| Variable | Description |
| --- | --- |
| `KEPHAL_DATA_DIR` | Custom directory for SQLite DB, worktrees, and artifacts. |
| `KEPHAL_DEV` / `KEPHAL_CHANNEL` | Set `KEPHAL_DEV=1` or `KEPHAL_CHANNEL=dev` to run against the isolated Dev edition data dir. |
| `KEPHAL_CODEX`, `KEPHAL_CLAUDE`, `KEPHAL_AGY`, `KEPHAL_PI`, `KEPHAL_DIM` | Explicit executable paths for each agent runtime CLI. |
| `KEPHAL_AGY_TRANSPORT` | Set to `stream-json` to fall back from `agy acp` to legacy print mode. |
| `KEPHAL_CHROME` | Custom Chrome / Chromium binary path for web verification checks. |
| `KEPHAL_TERN` | Custom `tern` CLI binary path for persistent CLI workbench tabs. |
| `KEPHAL_BROWSER_OUT_OF_PROCESS` | Set to `0` on Windows to load CEF in-process instead of spawning `browser-engine`. |
| `KEPHAL_RELAY_URL` / `KEPHAL_RELAY_KEY` | Relay server endpoint and optional registration key for `kephal relay`. |

## Project Structure

```text
.
├── cmd/kephal/              # Unified desktop, daemon, CLI, MCP & CEF subprocess entrypoint
├── internal/
│   ├── app/                 # Core daemon orchestration, RPC handlers, tasks, reviews, providers, relay
│   ├── ui/                  # Native MyGo desktop UI, Atelier Liquid Glass design system, DAG & board views
│   ├── runtime/             # Agent adapters: codex, claude, agy, pi, dim + shared protocol utilities
│   ├── store/               # SQLite persistence, timeline indexing & embedded SQL migrations
│   ├── terminal/            # Pure-Go VT terminal emulator, reflow, PTY & stream engine
│   ├── browser/             # Embedded browser manager, SHM frame surface, CDP/AXTree agent & policy
│   ├── cua/                 # Computer Use (CUA) driver facade & OS secure-input guards
│   ├── tools/               # Built-in MCP servers (kephal, kephal_browser, kephal_computer)
│   ├── workspace/           # Git worktrees, branch/log workflows, diffs, verification & webcheck
│   ├── extensions/          # Hooks, MCP probing, moejs plugins & Pi marketplace compatibility
│   ├── tern/                # Persistent Tern terminal session manager & visual DAG workflow storage
│   ├── relay/               # SPAKE2 pairing & end-to-end encrypted relay client/host
│   ├── ipc/                 # Local IPC transport between GUI, CLI, MCP servers & daemon
│   └── domain/              # Shared domain models and state definitions
├── sidecar/browser-engine/  # 100% pure-Go (CGO_ENABLED=0) CEF 158 browser engine sidecar
├── assets/brand/            # Brand marks, lockups & platform application icons
├── scripts/                 # Windows & macOS packaging and icon resource generation scripts
├── design.md                # Atelier UI design language & GPU performance specification (zh-CN)
└── docs/acceptance.md       # V1 implementation acceptance notes (zh-CN)
```

## Development & Testing

```bash
go test ./...
go vet ./...
```

Additional technical documentation:
- [UI Design System & Engineering Spec (`design.md`)](design.md)
- [Pure-Go CEF 158 Browser Engine (`sidecar/browser-engine/README.md`)](sidecar/browser-engine/README.md)
- [Acceptance Notes (`docs/acceptance.md`)](docs/acceptance.md)

## License

Released under the [MIT License](LICENSE). Copyright © 2026 Viking602.
