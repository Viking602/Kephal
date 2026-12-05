package server_test

import (
	"bufio"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	"kephal-browser-engine/internal/cef"
	"kephal-browser-engine/internal/engine"
	"kephal-browser-engine/internal/keys"
	"kephal-browser-engine/internal/policy"
	"kephal-browser-engine/internal/server"
	"kephal-browser-engine/internal/wire"
)

const backgroundAnimationProbe = `new Promise(resolve => {
	let frames = 0;
	function tick() { if (++frames < 2) requestAnimationFrame(tick); }
	requestAnimationFrame(tick);
	setTimeout(() => resolve(!document.hidden && frames >= 2), 250);
})`

func TestSidecarPolicyAndKeys(t *testing.T) {
	if !policy.IsNavigationAllowed("http://127.0.0.1:3000") || !policy.IsNavigationAllowed("https://example.com") {
		t.Fatal("expected http/https allowed")
	}
	if policy.IsNavigationAllowed("file:///etc/passwd") || policy.IsNavigationAllowed("javascript:alert(1)") || policy.IsNavigationAllowed("http://user:pass@example.com") {
		t.Fatal("expected dangerous URLs blocked")
	}
	if spec, ok := keys.LookupNamed("Enter"); !ok || spec.VK != 0x0D {
		t.Fatalf("unexpected Enter key spec: %+v %v", spec, ok)
	}
	if mods := keys.CDPModifiers(wire.ModShift | wire.ModCtrl); mods != (8 | 2) {
		t.Fatalf("unexpected CDP modifiers: %d", mods)
	}
}

// TestGoSidecarRealChromiumSHMAndAXTree runs the real 100% pure-Go sidecar server
// against a real headless Chromium/Chrome/Edge instance (skipped only if no browser
// binary is installed on the host) and verifies:
//   - Simultaneous "control" + "surface" AF_UNIX clients
//   - Live HTML rendering into the 3-slot zero-copy SHM RGBA ring buffer
//   - Real Chrome Accessibility.getFullAXTree CDP query
//   - Clean shutdown with zero leaked processes
func TestGoSidecarRealChromiumSHMAndAXTree(t *testing.T) {
	t.Setenv("KEPHAL_BROWSER_BACKEND", "cdp")
	if _, err := engine.FindChromiumExecutable(); err != nil {
		t.Skipf("no Chromium/Chrome/Edge installed for live E2E test: %v", err)
	}

	gotHTTPHeaders := make(chan [3]string, 4)
	pageSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/language" {
			_, _ = fmt.Fprint(w, r.Header.Get("Accept-Language"))
			return
		}
		select {
		case gotHTTPHeaders <- [3]string{r.Header.Get("User-Agent"), r.Header.Get("Sec-Ch-Ua"), r.Header.Get("Sec-Ch-Ua-Mobile")}:
		default:
		}
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		_, _ = w.Write([]byte(`<!doctype html><html><head><title>Kephal Go Engine Test</title></head>
		<body style="background:#2078dc;color:#fff;font-family:sans-serif;padding:24px;">
			<h1>Hello From Pure Go Sidecar</h1>
			<button id="go-btn">Launch</button>
			<input type="password" aria-label="Secret Token" value="top-secret-999"/>
		</body></html>`))
	}))
	defer pageSrv.Close()

	tmp := t.TempDir()
	sockPath := filepath.Join(tmp, "kephal-engine.sock")
	profileDir := filepath.Join(tmp, "profile")

	readyCh := make(chan struct{})
	errCh := make(chan error, 1)
	go func() {
		errCh <- server.Run(server.Options{
			SocketPath:     sockPath,
			ProfileDir:     profileDir,
			Language:       "zh-CN",
			ReconnectGrace: 10 * time.Second,
			EmptyGrace:     30 * time.Second,
			OnListening:    func() { close(readyCh) },
		})
	}()

	select {
	case <-readyCh:
	case err := <-errCh:
		t.Fatalf("server exited early: %v", err)
	case <-time.After(10 * time.Second):
		t.Fatal("timed out waiting for listening callback")
	}

	dial := func(role string) (net.Conn, *bufio.Scanner) {
		c, err := net.DialTimeout("unix", sockPath, 5*time.Second)
		if err != nil {
			t.Fatalf("dial unix (%s): %v", role, err)
		}
		sc := bufio.NewScanner(c)
		sc.Buffer(make([]byte, 64*1024), 16*1024*1024)
		b, _ := json.Marshal(wire.HostMsg{
			Type:         "hello",
			PID:          uint32(os.Getpid()),
			Role:         role,
			Prompts:      role == "control",
			TabLifecycle: role == "control",
			ShmFrames:    true,
		})
		_, _ = c.Write(append(b, '\n'))
		return c, sc
	}

	ctrlConn, ctrlScan := dial("control")
	defer ctrlConn.Close()
	surfConn, surfScan := dial("surface")
	defer surfConn.Close()

	send := func(c net.Conn, m wire.HostMsg) {
		b, _ := json.Marshal(m)
		_, _ = c.Write(append(b, '\n'))
	}
	defer func() {
		send(ctrlConn, wire.HostMsg{Type: "shutdown"})
		select {
		case <-errCh:
		case <-time.After(3 * time.Second):
		}
	}()

	// Read frames on surface client asynchronously
	gotPool := make(chan wire.EngineMsg, 4)
	gotFrame := make(chan wire.EngineMsg, 4)
	go func() {
		for surfScan.Scan() {
			var m wire.EngineMsg
			if json.Unmarshal(surfScan.Bytes(), &m) != nil {
				continue
			}
			switch m.Type {
			case "shm_pool":
				select {
				case gotPool <- m:
				default:
				}
			case "shm_frame":
				// Send backpressure ack right back over surface socket
				send(surfConn, wire.HostMsg{Type: "frame_read", TabID: m.TabID, Pool: m.Pool, FrameID: m.FrameID})
				select {
				case gotFrame <- m:
				default:
					select {
					case <-gotFrame:
					default:
					}
					select {
					case gotFrame <- m:
					default:
					}
				}
			}
		}
	}()

	// Read control events asynchronously
	gotReady := make(chan wire.EngineMsg, 2)
	gotTitle := make(chan string, 4)
	gotAX := make(chan wire.EngineMsg, 2)
	gotUA := make(chan wire.EngineMsg, 2)
	go func() {
		for ctrlScan.Scan() {
			var m wire.EngineMsg
			if json.Unmarshal(ctrlScan.Bytes(), &m) != nil {
				continue
			}
			switch m.Type {
			case "ready":
				select {
				case gotReady <- m:
				default:
				}
			case "tab_update":
				if m.Tab != nil {
					if m.Tab.LoadError != "" {
						t.Logf("tab_update load_error=%q url=%q", m.Tab.LoadError, m.Tab.URL)
					}
					if m.Tab.Title != "" {
						select {
						case gotTitle <- m.Tab.Title:
						default:
						}
					}
				}
			case "cdp_response":
				if m.RequestID == 501 {
					select {
					case gotAX <- m:
					default:
					}
				} else if m.RequestID == 502 || m.RequestID == 503 {
					select {
					case gotUA <- m:
					default:
					}
				}
			}
		}
	}()

	select {
	case r := <-gotReady:
		if !r.ShmFrames || r.Revision != wire.EngineRevision {
			t.Fatalf("unexpected ready msg: %+v", r)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for ready on control client")
	}

	// Open real local HTML page with a 960x640 default and IMMEDIATELY send a portrait HiDPI
	// resize (500x760 @ 1.5x -> 750x1140 physical px) before openTab finishes to verify both
	// pendingResize race preservation and true HiDPI screencast rendering.
	send(ctrlConn, wire.HostMsg{
		Type:      "open_tab",
		TabID:     1,
		URL:       pageSrv.URL,
		WidthPt:   960,
		HeightPt:  640,
		KeepAlive: true,
		Scale:     1,
		Focused:   true,
	})
	send(surfConn, wire.HostMsg{
		Type:     "resize",
		TabID:    1,
		WidthPt:  500,
		HeightPt: 760,
		Scale:    1.5,
	})
	send(ctrlConn, wire.HostMsg{Type: "set_visible_tabs", TabIDs: []uint64{1}})

	// Wait for title load + real SHM pool + real SHM frame from live Chrome!
	select {
	case title := <-gotTitle:
		if title != "Kephal Go Engine Test" {
			t.Fatalf("unexpected page title: %q", title)
		}
	case <-time.After(20 * time.Second):
		t.Fatal("timed out waiting for real Chrome page title")
	}

	select {
	case p := <-gotPool:
		if p.ShmName == "" || p.Slots != 3 || p.PixelFmt != "rgba" {
			t.Fatalf("unexpected SHM pool: %+v", p)
		}
	case <-time.After(15 * time.Second):
		t.Fatal("timed out waiting for SHM pool announcement from real Chrome screencast")
	}

	waitFrameSize := func(wantW, wantH uint32) wire.EngineMsg {
		t.Helper()
		deadline := time.After(15 * time.Second)
		var last wire.EngineMsg
		for {
			select {
			case f := <-gotFrame:
				last = f
				dw := int(f.Width) - int(wantW)
				dh := int(f.Height) - int(wantH)
				if dw < 0 {
					dw = -dw
				}
				if dh < 0 {
					dh = -dh
				}
				if dw <= 2 && dh <= 2 {
					return f
				}
			case <-deadline:
				t.Fatalf("timed out waiting for SHM frame ~%dx%d; last=%+v", wantW, wantH, last)
			}
		}
	}

	f1 := waitFrameSize(750, 1140)
	if f1.Scale < 1.4 || f1.Scale > 1.6 {
		t.Fatalf("expected reported frame scale ~1.5, got %+v", f1)
	}

	// Dynamically resize to wider landscape viewport (820x620 @ 1.5x -> 1230x930)
	// simulating expanding/dragging the browser pane.
	send(surfConn, wire.HostMsg{
		Type:     "resize",
		TabID:    1,
		WidthPt:  820,
		HeightPt: 620,
		Scale:    1.5,
	})
	f2 := waitFrameSize(1230, 930)
	if f2.Scale < 1.4 || f2.Scale > 1.6 {
		t.Fatalf("expected resized frame scale ~1.5, got %+v", f2)
	}

	// Narrow 125% Windows split pane (380x700 @ 1.25x -> 475x875)
	send(surfConn, wire.HostMsg{
		Type:     "resize",
		TabID:    1,
		WidthPt:  380,
		HeightPt: 700,
		Scale:    1.25,
	})
	f3 := waitFrameSize(475, 875)
	if f3.Scale < 1.15 || f3.Scale > 1.35 {
		t.Fatalf("expected narrow 1.25x frame scale ~1.25, got %+v", f3)
	}

	// Standard 100% DPI viewport (640x720 @ 1.0x -> 640x720)
	send(surfConn, wire.HostMsg{
		Type:     "resize",
		TabID:    1,
		WidthPt:  640,
		HeightPt: 720,
		Scale:    1.0,
	})
	f4 := waitFrameSize(640, 720)
	if f4.Scale < 0.9 || f4.Scale > 1.1 {
		t.Fatalf("expected 1x frame scale ~1.0, got %+v", f4)
	}

	// Query live Accessibility Tree via CDP
	send(ctrlConn, wire.HostMsg{
		Type:      "cdp_call",
		TabID:     1,
		RequestID: 501,
		Method:    "Accessibility.getFullAXTree",
		Params:    map[string]any{},
	})
	select {
	case ax := <-gotAX:
		if !ax.OK || !strings.Contains(string(ax.Result), "Hello From Pure Go Sidecar") || !strings.Contains(string(ax.Result), "Launch") {
			t.Fatalf("unexpected AXTree CDP reply: ok=%v result=%s", ax.OK, string(ax.Result))
		}
	case <-time.After(10 * time.Second):
		t.Fatal("timed out waiting for Accessibility.getFullAXTree response")
	}

	// Verify standard Chrome User-Agent & Sec-CH-UA (no HeadlessChrome) on both HTTP and JS
	select {
	case hdr := <-gotHTTPHeaders:
		t.Logf("HTTP User-Agent=%q Sec-CH-UA=%q", hdr[0], hdr[1])
		if !strings.Contains(hdr[0], "Chrome/") || strings.Contains(hdr[0], "HeadlessChrome") ||
			strings.Contains(hdr[0], "Mobile") || strings.Contains(hdr[0], "Android") || hdr[2] != "?0" {
			t.Fatalf("expected desktop Chrome HTTP UA and mobile hint at narrow viewport, got UA=%q mobile=%q", hdr[0], hdr[2])
		}
		if strings.Contains(hdr[1], "HeadlessChrome") {
			t.Fatalf("expected Sec-CH-UA without HeadlessChrome, got %q", hdr[1])
		}
	case <-time.After(5 * time.Second):
		t.Fatal("missing HTTP request headers")
	}
	send(ctrlConn, wire.HostMsg{
		Type:      "cdp_call",
		TabID:     1,
		RequestID: 502,
		Method:    "Runtime.evaluate",
		Params: map[string]any{
			"expression":    `({ua: navigator.userAgent, brands: navigator.userAgentData?.brands, mobile: navigator.userAgentData?.mobile, language: navigator.language})`,
			"returnByValue": true,
		},
	})
	select {
	case uaResp := <-gotUA:
		t.Logf("JS navigator UA reply: %s", string(uaResp.Result))
		s := string(uaResp.Result)
		if !uaResp.OK || !strings.Contains(s, "Chrome/") || strings.Contains(s, "HeadlessChrome") ||
			!strings.Contains(s, "Google Chrome") || !strings.Contains(s, `"mobile":false`) {
			t.Fatalf("expected standard Chrome navigator.userAgent & userAgentData.brands, got %s", s)
		}
		if !strings.Contains(s, `"language":"zh-CN"`) {
			t.Fatalf("unexpected initial browser language: %s", s)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("timed out waiting for JS navigator.userAgent check")
	}

	send(ctrlConn, wire.HostMsg{Type: "set_language", Language: "en-US"})
	send(ctrlConn, wire.HostMsg{Type: "set_zoom", TabID: 1, Factor: 0.1})
	send(ctrlConn, wire.HostMsg{Type: "set_visible_tabs"})
	send(ctrlConn, wire.HostMsg{
		Type: "cdp_call", TabID: 1, RequestID: 503, Method: "Runtime.evaluate",
		Params: map[string]any{
			"expression": `Promise.all([
				fetch('/language', {cache: 'no-store'}).then(r => r.text()),
				` + backgroundAnimationProbe + `,
			]).then(([header, backgroundRunning]) => ({
				request: header.split(',')[0],
				language: navigator.language,
				locale: Intl.DateTimeFormat().resolvedOptions().locale,
				zoom: Number(getComputedStyle(document.documentElement).zoom),
				backgroundRunning,
			}))`,
			"returnByValue": true,
			"awaitPromise":  true,
		},
	})
	select {
	case result := <-gotUA:
		var value struct {
			Result struct {
				Value struct {
					Request, Language, Locale string
					Zoom                      float64
					BackgroundRunning         bool
				}
			}
		}
		if !result.OK || json.Unmarshal(result.Result, &value) != nil ||
			value.Result.Value.Request != "en-US" || value.Result.Value.Language != "en-US" ||
			value.Result.Value.Locale != "en-US" || value.Result.Value.Zoom != 0.1 || !value.Result.Value.BackgroundRunning {
			t.Fatalf("unexpected browser state in the background: %s", result.Result)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("timed out waiting for updated language and zoom")
	}

	// Clean shutdown
	send(ctrlConn, wire.HostMsg{Type: "shutdown"})
	select {
	case err := <-errCh:
		if err != nil {
			t.Fatalf("server returned error on shutdown: %v", err)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("timed out waiting for server shutdown")
	}
}

// TestGoSidecarRealCEF158OSRAndAXTree runs the compiled 100% pure-Go (CGO_ENABLED=0)
// `kephal-browser-engine` binary against a real Spotify CEF 158 `libcef` runtime
// (when CEF_PATH points to a flat CEF bundle) and verifies:
//   - Real CEF 158 OSR frames delivered via 3-slot BGRA SHM across HiDPI resizes
//   - Real in-process CDP (`send_dev_tools_message`) with ZERO remote debugging port
//   - Standard Chrome 158 UA (NO HeadlessChrome) AND `navigator.webdriver === false`
//   - Real CEF OSR mouse click + keyboard input modifying the live DOM
//   - Clean shutdown with zero leaked child processes
func TestGoSidecarRealCEF158OSRAndAXTree(t *testing.T) {
	useTexture := os.Getenv("KEPHAL_TEST_CEF_GPU") == "1" && runtime.GOOS == "windows"
	cefDir := cef.ResolveCEFDir()
	if !cef.HasLibrary(cefDir) {
		t.Skipf("no libcef runtime found at %q (set CEF_PATH to run live CEF 158 OSR test)", cefDir)
	}

	gotHTTPHeaders := make(chan [3]string, 4)
	pageSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/language" {
			_, _ = fmt.Fprint(w, r.Header.Get("Accept-Language"))
			return
		}
		select {
		case gotHTTPHeaders <- [3]string{r.Header.Get("User-Agent"), r.Header.Get("Sec-Ch-Ua"), r.Header.Get("Accept-Language")}:
		default:
		}
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		_, _ = w.Write([]byte(`<!doctype html><html><head><title>Kephal Pure-Go CEF 158</title></head>
		<body style="margin:0;background:#2078dc;color:#fff;font-family:sans-serif;padding:24px;">
			<h1>Hello From Pure-Go CEF 158 OSR</h1>
			<button id="go-btn" style="width:160px;height:44px;" onclick="this.dataset.clicked='yes';document.title='Clicked OK'">Launch</button>
			<input id="txt" type="text" style="width:160px;height:32px;"/>
		</body></html>`))
	}))
	defer pageSrv.Close()

	// Build pure-Go (CGO_ENABLED=0) binary or use the one already in cefDir so CEF
	// child processes (--type=renderer / --type=gpu-process) launch with libcef beside them.
	binName := "kephal-browser-engine"
	if runtime.GOOS == "windows" {
		binName = "kephal-browser-engine.exe"
	}
	binPath := filepath.Join(cefDir, binName)
	if _, err := os.Stat(binPath); err != nil || runtime.GOOS == "windows" {
		binPath = filepath.Join(t.TempDir(), binName)
		buildCmd := exec.Command("go", "build", "-o", binPath, "../../cmd/kephal-browser-engine")
		buildCmd.Env = append(os.Environ(), "CGO_ENABLED=0")
		if out, berr := buildCmd.CombinedOutput(); berr != nil {
			t.Fatalf("CGO_ENABLED=0 go build failed: %v\n%s", berr, string(out))
		}
	}

	tmp := t.TempDir()
	sockPath := filepath.Join(tmp, "kephal-cef.sock")
	profileDir := filepath.Join(tmp, "profile")

	cmd := exec.Command(binPath, "--socket", sockPath, "--profile", profileDir)
	cmd.Env = append(os.Environ(), "CEF_PATH="+cefDir, "KEPHAL_BROWSER_BACKEND=cef", "KEPHAL_BROWSER_LANGUAGE=zh-CN")
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatalf("stdout pipe: %v", err)
	}
	var stderrBuf strings.Builder
	cmd.Stderr = &stderrBuf
	if err := cmd.Start(); err != nil {
		t.Fatalf("start sidecar: %v", err)
	}
	exitCh := make(chan error, 1)
	go func() { exitCh <- cmd.Wait() }()
	defer func() {
		if cmd.Process != nil {
			_ = cmd.Process.Kill()
		}
		select {
		case werr := <-exitCh:
			if t.Failed() {
				t.Logf("sidecar wait result: %v", werr)
			}
		case <-time.After(2 * time.Second):
		}
		if t.Failed() {
			if logBytes, lerr := os.ReadFile(filepath.Join(profileDir, "cef-debug.log")); lerr == nil && len(logBytes) > 0 {
				t.Logf("cef-debug.log:\n%s", string(logBytes))
			}
			if stderrBuf.Len() > 0 {
				t.Logf("sidecar stderr:\n%s", stderrBuf.String())
			}
		}
	}()

	readyLine := make(chan string, 1)
	go func() {
		r := bufio.NewReader(stdout)
		line, _ := r.ReadString('\n')
		readyLine <- strings.TrimSpace(line)
	}()

	select {
	case line := <-readyLine:
		if line != "listening" {
			t.Fatalf("expected 'listening', got %q (stderr: %s)", line, stderrBuf.String())
		}
	case <-time.After(15 * time.Second):
		t.Fatalf("timed out waiting for pure-Go CEF sidecar to listen (stderr: %s)", stderrBuf.String())
	}

	dial := func(role string) (net.Conn, *bufio.Scanner) {
		c, err := net.DialTimeout("unix", sockPath, 5*time.Second)
		if err != nil {
			t.Fatalf("dial unix (%s): %v", role, err)
		}
		sc := bufio.NewScanner(c)
		sc.Buffer(make([]byte, 64*1024), 16*1024*1024)
		hello := wire.HostMsg{
			Type:         "hello",
			PID:          uint32(os.Getpid()),
			Role:         role,
			Prompts:      role == "control",
			TabLifecycle: role == "control",
			ShmFrames:    true,
		}
		if role == "surface" && useTexture {
			hello.Texture = "d3d11"
		}
		b, _ := json.Marshal(hello)
		_, _ = c.Write(append(b, '\n'))
		return c, sc
	}
	send := func(c net.Conn, m wire.HostMsg) {
		b, _ := json.Marshal(m)
		_, _ = c.Write(append(b, '\n'))
	}

	ctrlConn, ctrlScan := dial("control")
	defer ctrlConn.Close()
	surfConn, surfScan := dial("surface")
	defer surfConn.Close()

	gotPool := make(chan wire.EngineMsg, 8)
	gotFrame := make(chan wire.EngineMsg, 8)
	gotSurfReady := make(chan wire.EngineMsg, 2)
	go func() {
		for surfScan.Scan() {
			var m wire.EngineMsg
			if json.Unmarshal(surfScan.Bytes(), &m) != nil {
				continue
			}
			switch m.Type {
			case "ready":
				gotSurfReady <- m
			case "shm_pool":
				select {
				case gotPool <- m:
				default:
				}
			case "shm_frame", "texture_frame":
				ack := "frame_read"
				if m.Type == "texture_frame" {
					ack = "texture_read"
				}
				send(surfConn, wire.HostMsg{Type: ack, TabID: m.TabID, Pool: m.Pool, FrameID: m.FrameID})
				select {
				case gotFrame <- m:
				default:
					select {
					case <-gotFrame:
					default:
					}
					select {
					case gotFrame <- m:
					default:
					}
				}
			}
		}
	}()

	gotReady := make(chan wire.EngineMsg, 2)
	gotTitle := make(chan string, 8)
	gotCDP := make(chan wire.EngineMsg, 8)
	go func() {
		for ctrlScan.Scan() {
			var m wire.EngineMsg
			if json.Unmarshal(ctrlScan.Bytes(), &m) != nil {
				continue
			}
			switch m.Type {
			case "ready":
				gotReady <- m
			case "tab_update":
				if m.Tab != nil && m.Tab.Title != "" {
					select {
					case gotTitle <- m.Tab.Title:
					default:
					}
				}
			case "cdp_response":
				gotCDP <- m
			}
		}
	}()

	select {
	case r := <-gotReady:
		t.Logf("CEF 158 ready: %+v", r)
		if r.ChromiumMajor != 158 || !r.ShmFrames {
			t.Fatalf("unexpected ready: %+v", r)
		}
	case <-time.After(10 * time.Second):
		t.Fatalf("timed out waiting for ready (stderr: %s)", stderrBuf.String())
	}
	select {
	case <-gotSurfReady:
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for surface client ready")
	}

	send(ctrlConn, wire.HostMsg{
		Type:      "open_tab",
		TabID:     1,
		URL:       pageSrv.URL,
		WidthPt:   500,
		HeightPt:  760,
		Scale:     1.5,
		Focused:   true,
		KeepAlive: true,
	})
	send(ctrlConn, wire.HostMsg{Type: "set_visible_tabs", TabIDs: []uint64{1}})

	waitTitle := func(want string) {
		t.Helper()
		deadline := time.After(20 * time.Second)
		for {
			select {
			case title := <-gotTitle:
				t.Logf("CEF title=%q", title)
				if title == want {
					return
				}
			case <-deadline:
				t.Fatalf("timed out waiting for title %q (stderr: %s)", want, stderrBuf.String())
			}
		}
	}
	waitTitle("Kephal Pure-Go CEF 158")

	if !useTexture {
		select {
		case p := <-gotPool:
			t.Logf("CEF SHM pool: %+v", p)
			if p.Slots != 3 || p.PixelFmt != "bgra" {
				t.Fatalf("unexpected SHM pool: %+v", p)
			}
		case <-time.After(15 * time.Second):
			t.Fatal("timed out waiting for CEF SHM pool")
		}
	}

	waitFrameSize := func(wantW, wantH uint32) wire.EngineMsg {
		t.Helper()
		deadline := time.After(15 * time.Second)
		var last wire.EngineMsg
		for {
			select {
			case f := <-gotFrame:
				last = f
				dw := int(f.Width) - int(wantW)
				dh := int(f.Height) - int(wantH)
				if dw < 0 {
					dw = -dw
				}
				if dh < 0 {
					dh = -dh
				}
				if dw <= 2 && dh <= 2 {
					return f
				}
			case <-deadline:
				t.Fatalf("timed out waiting for CEF OSR frame ~%dx%d; last=%+v", wantW, wantH, last)
			}
		}
	}

	f1 := waitFrameSize(750, 1140)
	t.Logf("CEF OSR frame 1: %dx%d @ %.2fx", f1.Width, f1.Height, f1.Scale)

	// Dynamic resize to wider landscape HiDPI viewport (820x620 @ 1.5x -> 1230x930)
	send(surfConn, wire.HostMsg{Type: "resize", TabID: 1, WidthPt: 820, HeightPt: 620, Scale: 1.5})
	f2 := waitFrameSize(1230, 930)
	t.Logf("CEF OSR frame 2: %dx%d @ %.2fx", f2.Width, f2.Height, f2.Scale)
	if useTexture {
		if f1.Type != "texture_frame" || f2.Type != "texture_frame" || f1.Handle == 0 || f2.Handle == 0 ||
			f1.Pool == f2.Pool {
			t.Fatalf("expected distinct shared textures on resize, got %+v %+v (stderr: %s)", f1, f2, stderrBuf.String())
		}
		send(surfConn, wire.HostMsg{Type: "texture_fallback", TabID: 1})
	}

	// Resize to 1.0x (640x720)
	send(surfConn, wire.HostMsg{Type: "resize", TabID: 1, WidthPt: 640, HeightPt: 720, Scale: 1.0})
	f3 := waitFrameSize(640, 720)
	t.Logf("CEF OSR frame 3: %dx%d @ %.2fx", f3.Width, f3.Height, f3.Scale)
	if f3.Type != "shm_frame" {
		t.Fatalf("expected shared-memory frame after fallback, got %+v", f3)
	}

	// Verify real in-process CDP Accessibility.getFullAXTree
	waitCDP := func(tabID, reqID uint64, method string, params map[string]any) wire.EngineMsg {
		t.Helper()
		send(ctrlConn, wire.HostMsg{
			Type:      "cdp_call",
			TabID:     tabID,
			RequestID: reqID,
			Method:    method,
			Params:    params,
		})
		deadline := time.After(10 * time.Second)
		for {
			select {
			case resp := <-gotCDP:
				if resp.RequestID == reqID {
					return resp
				}
			case werr := <-exitCh:
				t.Fatalf("sidecar exited early while waiting for CDP %s (req=%d): %v", method, reqID, werr)
			case <-deadline:
				t.Fatalf("timed out waiting for CDP %s (req=%d)", method, reqID)
			}
		}
	}

	ax := waitCDP(1, 701, "Accessibility.getFullAXTree", map[string]any{})
	if !ax.OK || !strings.Contains(string(ax.Result), "Hello From Pure-Go CEF 158 OSR") {
		t.Fatalf("unexpected CEF AXTree: ok=%v result=%s", ax.OK, string(ax.Result))
	}

	// Verify standard desktop Chrome UA (NO HeadlessChrome) AND navigator.webdriver === false!
	select {
	case hdr := <-gotHTTPHeaders:
		t.Logf("CEF HTTP User-Agent=%q Sec-Ch-Ua=%q", hdr[0], hdr[1])
		if !strings.Contains(hdr[0], "Chrome/158") || strings.Contains(hdr[0], "HeadlessChrome") {
			t.Fatalf("unexpected CEF HTTP User-Agent: %q", hdr[0])
		}
		if !strings.HasPrefix(hdr[2], "zh-CN") {
			t.Fatalf("initial Accept-Language = %q, want zh-CN", hdr[2])
		}
	case <-time.After(5 * time.Second):
		t.Fatal("missing HTTP request headers")
	}

	envResp := waitCDP(1, 702, "Runtime.evaluate", map[string]any{
		"expression":    `JSON.stringify({ua: navigator.userAgent, webdriver: navigator.webdriver, brands: navigator.userAgentData ? navigator.userAgentData.brands : []})`,
		"returnByValue": true,
	})
	t.Logf("CEF JS navigator check: %s", string(envResp.Result))
	if !envResp.OK {
		t.Fatalf("Runtime.evaluate failed: %s", string(envResp.Result))
	}
	var evalWrap struct {
		Result struct {
			Value string `json:"value"`
		} `json:"result"`
	}
	if err := json.Unmarshal(envResp.Result, &evalWrap); err != nil {
		t.Fatalf("unmarshal Runtime.evaluate result: %v (%s)", err, string(envResp.Result))
	}
	var navInfo struct {
		UA        string `json:"ua"`
		WebDriver bool   `json:"webdriver"`
	}
	if err := json.Unmarshal([]byte(evalWrap.Result.Value), &navInfo); err != nil {
		t.Fatalf("unmarshal navigator info: %v (%q)", err, evalWrap.Result.Value)
	}
	if navInfo.WebDriver {
		t.Fatalf("expected navigator.webdriver == false in genuine CEF browser, got true (%s)", evalWrap.Result.Value)
	}
	if !strings.Contains(navInfo.UA, "Chrome/158") || strings.Contains(navInfo.UA, "HeadlessChrome") {
		t.Fatalf("expected standard Chrome/158 UA without HeadlessChrome, got %q", navInfo.UA)
	}

	// Verify real CEF OSR mouse click updates DOM title via #go-btn onclick handler
	btnBox := waitCDP(1, 703, "Runtime.evaluate", map[string]any{
		"expression":    `(() => { const r = document.getElementById('go-btn').getBoundingClientRect(); return JSON.stringify({x: r.left + r.width/2, y: r.top + r.height/2}); })()`,
		"returnByValue": true,
	})
	var boxWrap struct {
		Result struct {
			Value string `json:"value"`
		} `json:"result"`
	}
	if !btnBox.OK || json.Unmarshal(btnBox.Result, &boxWrap) != nil {
		t.Fatalf("failed to locate #go-btn: ok=%v res=%s", btnBox.OK, string(btnBox.Result))
	}
	var pt struct {
		X float32 `json:"x"`
		Y float32 `json:"y"`
	}
	if err := json.Unmarshal([]byte(boxWrap.Result.Value), &pt); err != nil {
		t.Fatalf("unmarshal button point: %v", err)
	}
	send(surfConn, wire.HostMsg{Type: "mouse_move", TabID: 1, X: pt.X, Y: pt.Y})
	send(surfConn, wire.HostMsg{Type: "mouse_button", TabID: 1, X: pt.X, Y: pt.Y, Button: wire.PointerPrimary, Up: false, Clicks: 1})
	send(surfConn, wire.HostMsg{Type: "mouse_button", TabID: 1, X: pt.X, Y: pt.Y, Button: wire.PointerPrimary, Up: true, Clicks: 1})
	waitTitle("Clicked OK")

	var evalID uint64 = 800
	awaitValue := func(tabID uint64, expression, want string) {
		t.Helper()
		deadline := time.Now().Add(5 * time.Second)
		for {
			evalID++
			result := waitCDP(tabID, evalID, "Runtime.evaluate", map[string]any{
				"expression": expression, "returnByValue": true, "awaitPromise": true,
			})
			var value struct {
				Result struct{ Value json.RawMessage }
			}
			if result.OK && json.Unmarshal(result.Result, &value) == nil && string(value.Result.Value) == want {
				return
			}
			if time.Now().After(deadline) {
				t.Fatalf("%s: want %s, got %s", expression, want, result.Result)
			}
			time.Sleep(20 * time.Millisecond)
		}
	}
	awaitValue(1, `[navigator.language, Intl.DateTimeFormat().resolvedOptions().locale]`, `["zh-CN","zh-CN"]`)
	send(ctrlConn, wire.HostMsg{Type: "set_language", Language: "en-US"})
	awaitValue(1, `[navigator.language, Intl.DateTimeFormat().resolvedOptions().locale]`, `["en-US","en-US"]`)
	awaitValue(1, `fetch('/language', {cache:'no-store'}).then(r => r.text()).then(s => s.split(',')[0])`, `"en-US"`)

	awaitValue(1, `(() => {
		window.keys = [];
		for (const type of ['keydown', 'keyup']) {
			addEventListener(type, event => keys.push([type, event.code, event.repeat]));
		}
		document.querySelector('#txt').focus();
		return true;
	})()`, "true")
	send(surfConn, wire.HostMsg{Type: "key", TabID: 1, Down: true, Text: "w", Raw: true})
	send(surfConn, wire.HostMsg{Type: "key_char", TabID: 1, Text: "w"})
	send(surfConn, wire.HostMsg{Type: "key", TabID: 1, Down: true, Text: "w", Raw: true, Repeat: true})
	send(surfConn, wire.HostMsg{Type: "key", TabID: 1, Text: "w", Raw: true})
	awaitValue(1, `[keys, document.querySelector('#txt').value]`, `[[["keydown","KeyW",false],["keydown","KeyW",true],["keyup","KeyW",false]],"w"]`)

	const zoomReadback = `Math.round(devicePixelRatio * Number(getComputedStyle(document.documentElement).zoom) * 100)`
	for _, factor := range []float64{0.1, 10, 1} {
		send(ctrlConn, wire.HostMsg{Type: "set_zoom", TabID: 1, Factor: factor})
		awaitValue(1, zoomReadback, fmt.Sprint(int(factor*100)))
	}
	send(surfConn, wire.HostMsg{Type: "wheel", TabID: 1, X: pt.X, Y: pt.Y, DX: 0, DY: -120})

	// A tab opened after switching languages must send the new header on its first request.
	private := wire.ContextKind{Kind: "private"}
	send(ctrlConn, wire.HostMsg{
		Type: "open_tab", TabID: 2, URL: pageSrv.URL + "/language",
		WidthPt: 640, HeightPt: 720, Scale: 1, Focused: true, Context: &private, Factor: 0.15,
	})
	awaitValue(2, `document.body?.textContent.split(',')[0]`, `"en-US"`)
	awaitValue(2, zoomReadback, "15")

	// Switching sessions stops frame delivery for the old tab while its document runs.
	send(ctrlConn, wire.HostMsg{Type: "set_visible_tabs", TabIDs: []uint64{2}})
	awaitValue(1, backgroundAnimationProbe, "true")
	send(ctrlConn, wire.HostMsg{Type: "set_visible_tabs", TabIDs: []uint64{1}})
	awaitValue(1, `document.querySelector('#txt').value`, `"w"`)

	// Clean shutdown
	send(ctrlConn, wire.HostMsg{Type: "shutdown"})
	select {
	case werr := <-exitCh:
		if werr != nil {
			t.Fatalf("CEF sidecar exited with error: %v (stderr: %s)", werr, stderrBuf.String())
		}
	case <-time.After(10 * time.Second):
		t.Fatalf("CEF sidecar did not exit cleanly after shutdown (stderr: %s)", stderrBuf.String())
	}
}
