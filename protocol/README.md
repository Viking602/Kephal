# Kephal IPC & Wire Protocol Contract

`protocol/` defines the shared wire boundary between:

- **Go Backend (`backend/`)**: daemon, SQLite store, agent runtimes, MCP, DAG engine, Git/GitHub, PTY, browser sidecar coordinator (`backend/internal/ipc/`, `backend/internal/domain/`).
- **Zig Desktop GUI (`gui/`)**: pure-Zig Vulkan 1.3 frontend (`gui/src/app/protocol.zig`, `gui/src/app/ipc_client.zig`).
- **Browser Sidecar (`sidecar/browser-engine/`)**: Chromium Embedded Framework (CEF 158) headless/SHM frame producer (`gui/src/rich/browser_shm.zig`).

## Transport

- **Framing**: 4-byte big-endian unsigned payload length prefix followed by UTF-8 JSON payload (`Request` / `Response`).
- **Windows**: Named Pipe (`\\.\pipe\kephal-...`, DACL restricted to current user SID).
- **macOS**: Unix domain socket (`/tmp/kephal-<uid>/<sha256[:28]>.sock`), peer PID verified via `LOCAL_PEERPID`.
- **Linux**: Unix domain socket (`/tmp/kephal-<uid>/<sha256[:28]>.sock`), peer PID verified via `SO_PEERCRED`.

## Golden Fixtures (`protocol/rpc-fixtures/`)

Golden JSON payloads in `protocol/rpc-fixtures/` serve as cross-language contract checks so Go serialization changes and Zig deserialization structs never drift out of sync.
