# AGENTS.md

Guidelines for coding agents working in **Kephal** — a pure-Zig, local-first, GPU-accelerated multi-agent engineering workbench.

## 1. Toolchain & Repo Map

- **Compiler**: **Zig `0.18.0-dev.2038+a539e62dd`** (pinned in [`.zigversion`](.zigversion)). Use this exact development build for local builds, CI and packaging. All Go code has been removed; commit `adcd38fc` is kept only as an archival reference for `scripts/parity/`.
- **Packages**:
  - `daemon/` (`kephal`): Persistent background daemon, CLI, and stdio MCP bridges (`mcp`, `browser-mcp`, `computer-mcp`). Single-thread Core Actor hub (`daemon/src/core/actor.zig`, `router.zig`, `core/rpc/`), SQLite WAL + `.karc` store (`store/`), 6 agent runtimes (`runtime/`: Codex `app-server`, Claude `stream-json`, AGY ACP/`stream-json`, OpenCode `opencode serve`, Pi RPC, DimAgent `dim-app-server`), DAG workflow engine (`dag/`), CUA driver pool (`cua/`), PTY host (`pty/`), Git worktree/diff (`workspace/`), provider loopback bridges (`providers/`), OS sandboxing (`sandbox/`), E2EE relay (`relay/`), updater (`updater/`).
  - `gui/` (`kephal-gui`, `kephal-gui-dev`): Native GPU desktop app. Renderers in `gui/src/gpu/` (**AppKit + Core Animation** on macOS, **Direct3D 11** on Windows, **Vulkan 1.3** on Linux); Atelier Liquid Glass UI in `gui/src/ui/`; platform-agnostic views in `gui/src/views/` (`workbench`, `workspace`, `studio`, `settings`); `libghostty-vt` terminal, SVG, Kubai icons and content re-exports in `rich/`; IPC client/protocol in `app/`; window shell, actions & OS `fs_watch` in `desktop/`; OS boundary in `platform/`.
  - `kits/kephal-core/` and `kits/kephal-content/` are standalone Zig packages consumed by `gui/build.zig.zon`. Core uses ZUI and ZUI Kit for layout, UTF-8 boundaries, editing, search, selection, popovers, motion and virtual lists. Content owns streaming Markdown, HTML, syntax and diff models. The GUI uses Kit directly for native dialogs, the Linux tray, controls, charts and static release notes. Both run without a window, GPU, daemon or terminal library.
  - `browser-engine/` (`kephal-browser-engine` + helper): Pure-Zig out-of-process CEF 158 runtime (`dlopen` / `LoadLibraryExW`) streaming zero-copy SHM frames.
  - `shared/`: IPC v1/v2 framing (4-byte BE length + UTF-8 JSON over Unix socket / Named Pipe), protocol structs, model display-name resolver, SHM ring buffer.
  - `installer/`: Pure-Zig single-file Windows installer.
  - `assets/`, `third_party/` (vendored sqlite3/zstd/qrcodegen compiled in `ReleaseFast`), `protocol/` (wire contract + golden fixtures), `packaging/`, `scripts/`.

## 2. Build, Test & Shader Commands

```bash
make build                # Fast hybrid build -> bin/ (ReleaseSmall daemon + fast-build GUI)
make build-release        # Full LLVM -O3 ReleaseFast build -> bin/
make build-daemon         # Daemon only -> bin/kephal
make build-gui            # GUI only -> bin/kephal-gui (+ bundled libs & libghostty-vt)
make dev-macos            # macOS Dev .app bundle (isolated ~/.kephal-dev, no DMG)
make test-kits            # Standalone core and content tests
make test                 # Run shared, daemon, browser-engine, installer, and GUI suites
```

- **Targeted tests**:
  - Daemon (with pass/skip counts): `(cd daemon && zig build test --test-timeout 60s --summary all)`
  - Single GUI module: `(cd gui && zig build test-<mod> -Ddaemon-exe="$(pwd)/../bin/kephal" --search-prefix "$(brew --prefix)")` where `<mod>` is `gpu | core | content | rich | notes | app | platform | workbench | settings | workspace | studio | bot | ui | desktop` (Linux drops `--search-prefix`, Windows uses MSYS2 prefixes).
  - Single GUI view test: `(cd gui && zig build view-test -Dview-test=src/views/workbench/mod.zig --search-prefix "$(brew --prefix)")`
  - Compare Kit list, filter, Markdown and history costs with `(cd gui && zig build kit-bench -Doptimize=ReleaseFast)`.
  - Live GPU smoke test (macOS/Windows): `make smoke-gui`
  - Formatting & syntax: `zig fmt --check <files>` and `zig ast-check <file>`
- **Windows GUI**: `pwsh scripts/build-gui-windows.ps1` (requires MSYS2 FreeType + HarfBuzz).
- **Shaders** (`gui/src/gpu/shaders/`): After editing shared GLSL, regenerate SPIR-V (`scripts/compile-shaders.sh`) and DXBC (`scripts/compile-d3d11-shaders.py` on Windows).

## 3. Architecture & Engineering Invariants

### GUI & GPU (`gui/`)
- **Strict module boundary**: `gui/src/views/*` must stay OS-agnostic (no Win32/AppKit/Wayland imports). Keep OS bindings inside `gui/src/platform/`.
- **Draw-list ABI**: `gui/src/gpu/draw_types.zig` defines the shared draw structs across Core Animation/D3D11/Vulkan (`comptime` size/offset checks enforced).
- **macOS AppKit + Core Animation only**. Keep window content on retained CALayers with IOSurface tiles and cached text. Never link `MoltenVK` or `vulkan` on macOS (`scripts/build-gui-macos.sh` rejects it). **Never** put `/opt/homebrew/lib` in `DYLD_LIBRARY_PATH` on macOS — Homebrew image libs break Apple's `ImageIO`.
- **0 FPS at rest & GPU budgets** (full spec in `design.md`):
  - Strictly `0 FPS` when idle (no persistent timers or spin loops). Running timer `1 Hz`; shimmers/spinners `≤ 30 FPS`; `themeWave` `60 FPS`.
  - Preserve `direct_window = true`, dirty-region tracking and `scroll_blit` on macOS — avoid reintroducing full-screen per-frame blits.
  - L1 static shell islands (titlebar, sidebar, main/right islands) must use zero-split `translucentGlassMaterial` + pre-folded backdrop, never realtime `glass.Glass` blur. Reserve realtime blur for L2 Composer (`MinHeight(115)`) and overlays.
- **Atelier UI & responsiveness** (`design.md`):
  - Support all **7 themes** (`gui/src/ui/theme.zig`: FireFly, Nebula Glass, Graphite, Velvet Eclipse, Glacier Violet, Wonder Horizon, Aurora Slate) × Light/Dark without theme-forked layouts.
  - Keep `10 DIP` gaps, `R=14` shell / `R=13` inner `1px`-inset clips, min window `740×560`, min conversation width `652`, and macOS traffic-light clearance (including Settings modal in narrow windows).
  - Pre-clamp scroll offsets *before* painting to prevent bottom-edge bounce/flicker; keep `layer.wheel` hit-testing active over child rows; ensure unfocused windows still render scroll updates.
  - Guard session-switch state transitions so clearing a thread's timeline cannot flash stale global running/queue cards or apply late deltas to the wrong thread.
  - Use tabular numerals (`tnum`) for live metrics/timers/diffs, bilingual EN/ZH strings (`tr`/`isZH`) for all user-visible text, and honor `ReduceMotion`, `ReduceTransparency`, and `HighContrast`.

### Daemon, IPC, Runtimes & MCP (`daemon/`, `shared/`, `protocol/`)
- **Wire & fixture parity**: Keep `shared/`, daemon RPC handlers (`daemon/src/core/rpc/`), `gui/src/app/protocol.zig`, and `protocol/rpc-fixtures/*.json` in sync (checked by CI `protocol-contract`). Do not leave constant-returning stubs for RPCs invoked by the GUI.
- **Runtime isolation & updates**: Keep each runtime isolated under `<dataDir>/runtime-profiles/<runtime>/` (Codex OAuth is explicitly shared where supported; other OAuth logins stay isolated). Per-runtime install/upgrade/probe state machines must never block other runtimes; CLI/driver updates must download, verify, and atomically swap with rollback so failed updates never break existing binaries.
- **MCP & CUA (`daemon/src/mcp/`, `daemon/src/cua/`, `daemon/src/core/rpc/computer.zig`)**:
  - Maintain progressive disclosure for `kephal_computer` and `kephal_browser` (`list_tools` compact index + `workflow` guidance; full tool-name `enum`s in top-level schemas; `isError: true` on `{"ok":false}`).
  - Reuse per-thread persistent `cua-driver mcp` sessions; auto-reconnect read-only calls once, **never** blindly retry mutating desktop actions on disconnect (`ACTION_OUTCOME_UNKNOWN`).
- **PTY & Terminals**: Preserve daemon-side VT query responses (DA1/DA2/DSR/XTVERSION for `fish`, etc.) and update daemon + GUI together when changing `docs/terminal-panes.md`. Keep `libghostty-vt` pinned in `scripts/ghostty-vt.pin`.
- **Tool classification (`gui/src/views/workbench/tool_classify.zig`)**: Skip both PowerShell and POSIX/Bash/Zsh setup preambles (e.g., `umask`, `set`, `export`) in command previews, and keep `.computer`/`.mcp` classification ahead of heuristic plan detection.

## 4. Operational Hygiene & Collaboration

- **Never corrupt live user state**: Release uses `~/.kephal`; Dev uses `~/.kephal-dev`. Run manual checks and tests against isolated `--data-dir` / temp directories — never alter live OAuth credentials, DBs, or host CLI versions.
- **macOS `.app` packaging**: Build/sign in a staging dir before replacing `bin/*.app` so a live running instance is not disrupted.
- **Concurrent Kephal sessions**: When running inside Kephal, check `thread_list` and claim/release files (`session_claim_files` / `session_release_files`) before editing shared worktree files; use `kephal` MCP `ask_user` for clarifying questions.
- **Commits & PRs**: Use conventional commits (`feat(scope):`, `fix(scope):`, `perf(scope):`, `docs:`, `chore:`), split unrelated fixes cleanly, link issues (`Fixes #N`), and verify affected builds/tests before pushing.

## 5. Key Docs

- [ZUI and Kephal kit responsibilities](docs/zui-integration.zh-CN.md) (Chinese)
- `README.md` / `README.zh-CN.md` — Features, CLI reference, env vars, build/packaging
- `design.md` — Authoritative Atelier UI design language & GPU performance invariants (English)
- `protocol/README.md` — IPC framing, transport & golden fixture contract
- `docs/headless-dag-orchestration.md`, `docs/lifecycle-hooks.md`, `docs/sandboxing.md`, `docs/terminal-panes.md`
