# Kephal IPC & Wire Protocol Contract

`protocol/` defines the shared IPC wire contract and golden RPC fixtures verified across the pure-Zig workspace:

- **Pure-Zig Daemon (`daemon/`)**: persistent background daemon, SQLite WAL store, agent runtimes (Codex `app-server`, Claude Code `stream-json`, AGY ACP, OpenCode `opencode serve`, Pi RPC, DimAgent `dim-app-server`), MCP bridges, DAG workflow engine, Git/GitHub, PTY host, and browser sidecar coordinator (`daemon/src/core/`, `shared/src/`).
- **Pure-Zig Desktop GUI (`gui/`)**: native GPU-accelerated frontend (Direct3D 11 on Windows, Vulkan 1.3 on macOS via MoltenVK and Linux Wayland; `gui/src/app/protocol.zig`, `gui/src/app/ipc_client.zig`).
- **Pure-Zig Browser Engine (`browser-engine/`)**: out-of-process Chromium Embedded Framework (CEF 158) headless/SHM frame producer (`shared/src/`, `gui/src/rich/browser_shm.zig`).

## Transport

- **Framing**: 4-byte big-endian unsigned payload length prefix followed by UTF-8 JSON payload (`Request` / `Response`, IPC v1 + v2 delta events).
- **Windows**: Named Pipe (`\\.\pipe\kephal-...`, DACL restricted to the current user SID).
- **macOS**: Unix domain socket (`/tmp/kephal-<uid>/<sha256[:28]>.sock`), peer PID verified via `LOCAL_PEERPID`.
- **Linux**: Unix domain socket (`/tmp/kephal-<uid>/<sha256[:28]>.sock`), peer PID verified via `SO_PEERCRED`.

## Golden Fixtures (`protocol/rpc-fixtures/`)

Golden JSON payloads in `protocol/rpc-fixtures/` serve as contract tests verified by `shared`, `daemon`, and `gui` unit suites so daemon serialization and GUI deserialization structs never drift out of sync.
