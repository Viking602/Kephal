# Kephal Browser Engine Sidecar (100% Pure Go — Zero CGO, Zero Rust)

Standalone **100% pure-Go (`CGO_ENABLED=0`)** out-of-process browser rendering sidecar for Kephal. Uses `github.com/ebitengine/purego` to invoke Spotify's official **CEF 158 (`158.0.6+chromium-158.0.8127.89`)** C-API (`libcef.dll` / `Chromium Embedded Framework` / `libcef.so`) directly at runtime with **zero CGO, zero Rust, zero C/C++ compiler, zero `--headless=new`, and zero `--remote-debugging-port`**.

## Architecture

On Windows, the desktop starts a separate `kephal.exe browser-engine` process on demand. Its Chromium subprocesses use the same executable with `--type=...`. Set `VORTEX_BROWSER_OUT_OF_PROCESS=0` to load CEF inside the Windows desktop process for comparison.

- **Pure-Go CEF 158 C-API (`internal/cef/`)**: Exact 64-bit CEF API `15800` struct definitions (`cef_api_hash(15800, 0)`), cross-platform `purego.NewCallback` trampolines, GC-pinned handler blocks with zero Go pointers in C-visible memory, single-binary CEF subprocess dispatch (`cef.MaybeExecuteSubprocess()` at startup).
- **Real Embedded Chromium OSR (`internal/engine/backend_cef.go`)**: Windowless Chromium (`windowless_rendering_enabled = 1`, `external_message_pump = 1`), real `on_paint` BGRA→RGBA directly into a 3-slot zero-copy shared-memory ring buffer (`CreateFileMappingW` on Windows, `0600` file-backed `mmap` on macOS/Linux), genuine desktop Chrome 158 UA (`navigator.webdriver === false`), and in-process CDP via `send_dev_tools_message` + `add_dev_tools_message_observer`.
- **Dual AF_UNIX Planes**:
  - **Control Plane (`role: "control"`)**: Connected by the desktop daemon (`internal/browser/manager.go`) for tab lifecycle, navigation, URL/CDP policy, 3-tier memory residency (Hidden → Frozen → Hibernated), and AI Agent AXTree/CDP calls.
  - **Data Plane (`role: "surface"`)**: Connected directly by the MyGo GUI (`internal/ui/browser_surface.go`) for low-latency pointer/keyboard/wheel/IME input and SHM RGBA frames with `frame_read` backpressure acks.
- **Process Resilience**: Windows `JobObject` (`JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`), `timeBeginPeriod(1)`, 15s reconnect grace window, and 60s empty idle auto-exit.

## Quick Local Build (100% Pure Go, ~1s)

```powershell
cd D:\code\Akivili\sidecar\browser-engine
$env:CGO_ENABLED = "0"
go build -trimpath -ldflags "-s -w" -o .\dist\vortex-browser-engine.exe .\cmd\vortex-browser-engine
```

## Cross-Platform Release Packaging (All `CGO_ENABLED=0`)

- **Windows**: `pwsh sidecar/browser-engine/scripts/package-windows.ps1 -Arch amd64`
- **macOS**: `sidecar/browser-engine/scripts/package-macos.sh --arch arm64`
- **Linux**: `sidecar/browser-engine/scripts/package-linux.sh --arch amd64`
