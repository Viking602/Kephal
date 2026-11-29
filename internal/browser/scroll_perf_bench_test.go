package browser

import (
	"context"
	"encoding/json"
	"fmt"
	"image"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	cefentry "vortex-browser-engine/entry"
)

func TestBrowserScrollSmoothnessAndGPUBench(t *testing.T) {
	if os.Getenv("VORTEX_BROWSER_SCROLL_BENCH") != "1" {
		t.Skip("set VORTEX_BROWSER_SCROLL_BENCH=1 to run live CEF 158 RTX 5070 scroll/GPU benchmark")
	}
	if runtime.GOOS != "windows" {
		t.Skip("windows-only live GPU benchmark")
	}

	home, _ := os.UserHomeDir()
	dataDir := filepath.Join(home, ".vortex")
	inst, err := ResolveInstalledEngine(dataDir)
	if err != nil {
		t.Fatalf("ResolveInstalledEngine: %v", err)
	}
	// Allow overriding engine binary via env (supports both merged vortex.exe /
	// vortex-dev.exe and standalone vortex-browser-engine.exe).
	binPath := inst.BinaryPath
	extraArgs := append([]string(nil), inst.ExtraArgs...)
	if override := strings.TrimSpace(os.Getenv("VORTEX_BENCH_ENGINE_BIN")); override != "" {
		binPath = override
		base := strings.ToLower(filepath.Base(override))
		if !strings.Contains(base, "browser-engine") {
			extraArgs = []string{"browser-engine"}
		} else {
			extraArgs = nil
		}
	}
	t.Logf("Engine bin=%s args=%v cefDir=%s", binPath, extraArgs, inst.CEFDir)

	// Serve a rich scrollable page with rAF scrollY + wheel event instrumentation.
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		var b strings.Builder
		b.WriteString(`<!doctype html><html><head><meta charset="utf-8"><style>
			body { margin: 0; font-family: system-ui, sans-serif; background: linear-gradient(180deg, #f7f8fc 0%, #eef2ff 50%, #fdf2f8 100%); color: #111827; }
			.wrap { max-width: 900px; margin: 0 auto; padding: 24px; }
			.card { background: #fff; border: 1px solid #e5e7eb; border-radius: 14px; padding: 18px 20px; margin-bottom: 16px; box-shadow: 0 4px 14px rgba(15,23,42,0.06); }
			.code { background: #0f172a; color: #e2e8f0; border-radius: 8px; padding: 12px; font-family: monospace; font-size: 13px; overflow: hidden; }
		</style></head><body><div class="wrap">`)
		for i := 0; i < 140; i++ {
			fmt.Fprintf(&b, `<div class="card"><h3>Section %d — Browser Scroll Smoothness & GPU Profiling</h3>
				<p>Testing realistic mixed typography, cards, borders, shadows, and code blocks across high-refresh off-screen rendering.</p>
				<pre class="code">func framePacing_%d(dt float64) float64 { return dt * 1000.0 }</pre></div>`, i, i)
		}
		b.WriteString(`</div><script>
			window.__frames = [];
			window.__wheels = [];
			window.__recording = false;
			window.__lastY = -1;
			window.addEventListener('wheel', (e) => {
				if (window.__recording) {
					window.__wheels.push({ t: performance.now(), dy: e.deltaY, mode: e.deltaMode });
				}
			}, { passive: true });
			function tick(now) {
				if (window.__recording) {
					const y = window.scrollY;
					if (y !== window.__lastY) {
						window.__frames.push({ t: now, y });
						window.__lastY = y;
					}
				}
				requestAnimationFrame(tick);
			}
			requestAnimationFrame(tick);
			window.__startRec = () => { window.__frames = []; window.__wheels = []; window.__lastY = window.scrollY; window.__recording = true; return window.scrollY; };
			window.__stopRec = () => { window.__recording = false; return JSON.stringify({ frames: window.__frames, wheels: window.__wheels, endY: window.scrollY }); };
		</script></body></html>`)
		_, _ = w.Write([]byte(b.String()))
	}))
	defer srv.Close()

	tmpDir := t.TempDir()
	sockPath := filepath.Join(tmpDir, "bench.sock")
	profileDir := filepath.Join(tmpDir, "profile")

	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()

	var (
		readyMu   sync.Mutex
		readyPID  uint32
		readyCh   = make(chan struct{}, 1)
		loadDone  = make(chan struct{}, 1)
		cdpMu     sync.Mutex
		cdpWait   = make(map[uint64]chan EngineMsg)
		nextReqID uint64
		frameMu   sync.Mutex
		frameAt   []time.Time
		frameRec  bool
		frameKind string
	)

	ctrl, err := SpawnAndAttachSidecarWithArgs(ctx, binPath, extraArgs, inst.ExtraEnv, sockPath, profileDir, SidecarCallbacks{
		OnReady: func(msg EngineMsg) {
			readyMu.Lock()
			readyPID = msg.PID
			readyMu.Unlock()
			select {
			case readyCh <- struct{}{}:
			default:
			}
		},
		OnMessage: func(msg EngineMsg) {
			switch msg.Type {
			case "tab_update":
				if msg.Tab != nil && !msg.Tab.Loading && strings.HasPrefix(msg.Tab.URL, srv.URL) {
					select {
					case loadDone <- struct{}{}:
					default:
					}
				}
			case "cdp_response":
				cdpMu.Lock()
				ch := cdpWait[msg.RequestID]
				delete(cdpWait, msg.RequestID)
				cdpMu.Unlock()
				if ch != nil {
					ch <- msg
				}
			}
		},
	})
	if err != nil {
		t.Fatalf("SpawnAndAttachSidecarWithArgs: %v", err)
	}
	defer ctrl.Close(true)

	select {
	case <-readyCh:
	case <-time.After(15 * time.Second):
		t.Fatal("timed out waiting for engine ready")
	}

	surf, err := DialSidecar(ctx, sockPath, "surface", SidecarCallbacks{
		OnTexture: func(tabID uint64, scale float32, frame TextureFrame, release func()) {
			now := time.Now()
			frameMu.Lock()
			if frameRec {
				frameAt = append(frameAt, now)
				frameKind = "d3d11-texture"
			}
			frameMu.Unlock()
			// Release immediately on a simulated next-frame tick (2ms) or directly to measure engine output cadence.
			if release != nil {
				release()
			}
		},
		OnFrameScaled: func(tabID, frameID uint64, scale float32, img *image.RGBA, release func()) {
			now := time.Now()
			frameMu.Lock()
			if frameRec {
				frameAt = append(frameAt, now)
				frameKind = "cpu-shm"
			}
			frameMu.Unlock()
			if release != nil {
				release()
			}
		},
	})
	if err != nil {
		t.Fatalf("DialSidecar surface: %v", err)
	}
	defer surf.Close(false)

	evalJS := func(label, expr string) string {
		ch := make(chan EngineMsg, 1)
		cdpMu.Lock()
		nextReqID++
		rid := nextReqID
		cdpWait[rid] = ch
		cdpMu.Unlock()
		_ = ctrl.Send(HostMsg{
			Type:      "cdp_call",
			TabID:     1,
			RequestID: rid,
			Method:    "Runtime.evaluate",
			Params:    map[string]any{"expression": expr, "returnByValue": true},
		})
		select {
		case resp := <-ch:
			var parsed struct {
				Result struct {
					Value any `json:"value"`
				} `json:"result"`
			}
			_ = json.Unmarshal(resp.Result, &parsed)
			if s, ok := parsed.Result.Value.(string); ok {
				return s
			}
			return fmt.Sprintf("%v", parsed.Result.Value)
		case <-time.After(5 * time.Second):
			t.Fatalf("CDP %s timed out", label)
			return ""
		}
	}

	// Open tab at 1080x1300 @ 1x (exact SplitWorkspace browser viewport on 2560x1440).
	_ = ctrl.Send(HostMsg{Type: "set_visible_tabs", TabIDs: []uint64{1}})
	_ = ctrl.Send(HostMsg{
		Type:     "open_tab",
		TabID:    1,
		URL:      srv.URL + "/",
		WidthPt:  1080,
		HeightPt: 1300,
		Scale:    1,
		Focused:  true,
	})

	select {
	case <-loadDone:
	case <-time.After(15 * time.Second):
		t.Fatal("timed out waiting for page load")
	}
	time.Sleep(400 * time.Millisecond)

	readyMu.Lock()
	enginePID := readyPID
	readyMu.Unlock()

	type recPayload struct {
		Frames []struct {
			T float64 `json:"t"`
			Y float64 `json:"y"`
		} `json:"frames"`
		Wheels []struct {
			T    float64 `json:"t"`
			DY   float64 `json:"dy"`
			Mode int     `json:"mode"`
		} `json:"wheels"`
		EndY float64 `json:"endY"`
	}

	runRate := func(fps uint32) {
		_ = surf.Send(HostMsg{Type: "set_frame_rate", FPS: fps})
		_ = evalJS(fmt.Sprintf("reset-%d", fps), "window.scrollTo(0, 0); 'ok'")
		time.Sleep(250 * time.Millisecond)

		// 1. Single notch test (1 Windows mouse wheel notch = -99 DIPs, precise=false).
		_ = evalJS(fmt.Sprintf("start1-%d", fps), "window.__startRec()")
		frameMu.Lock()
		frameAt = nil
		frameRec = true
		frameMu.Unlock()

		_ = surf.Send(HostMsg{Type: "wheel", TabID: 1, X: 540, Y: 650, DX: 0, DY: -99, Precise: false})
		time.Sleep(450 * time.Millisecond)

		frameMu.Lock()
		frameRec = false
		singleTexFrames := len(frameAt)
		singleKind := frameKind
		frameMu.Unlock()

		raw1 := evalJS(fmt.Sprintf("stop1-%d", fps), "window.__stopRec()")
		var rec1 recPayload
		_ = json.Unmarshal([]byte(raw1), &rec1)
		var singleSpanMs float64
		if len(rec1.Frames) >= 2 {
			singleSpanMs = rec1.Frames[len(rec1.Frames)-1].T - rec1.Frames[0].T
		}
		t.Logf("[FPS=%d SingleNotch] transport=%s texFrames=%d rAFScrollFrames=%d span=%.1fms endY=%.1f wheels=%d",
			fps, singleKind, singleTexFrames, len(rec1.Frames), singleSpanMs, rec1.EndY, len(rec1.Wheels))
		if len(rec1.Frames) > 0 {
			limit := min(8, len(rec1.Frames))
			var steps []string
			for i := 0; i < limit; i++ {
				dt := 0.0
				dy := rec1.Frames[i].Y
				if i > 0 {
					dt = rec1.Frames[i].T - rec1.Frames[i-1].T
					dy = rec1.Frames[i].Y - rec1.Frames[i-1].Y
				}
				steps = append(steps, fmt.Sprintf("(dt=%.1fms,+%.1fpx)", dt, dy))
			}
			t.Logf("  first rAF steps: %s", strings.Join(steps, " "))
		}

		// 2. Continuous scroll burst (24 notches over 2.4s = 10 notches/sec) + live GPU 3D utilization!
		_ = evalJS(fmt.Sprintf("reset2-%d", fps), "window.scrollTo(0, 0); 'ok'")
		time.Sleep(200 * time.Millisecond)
		_ = evalJS(fmt.Sprintf("start2-%d", fps), "window.__startRec()")

		gpuDone := make(chan string, 1)
		go func() {
			gpuDone <- sampleProcessTreeGPU3D(enginePID, 3)
		}()

		frameMu.Lock()
		frameAt = nil
		frameRec = true
		frameMu.Unlock()

		burstStart := time.Now()
		for i := 0; i < 24; i++ {
			_ = surf.Send(HostMsg{Type: "wheel", TabID: 1, X: 540, Y: 650, DX: 0, DY: -99, Precise: false})
			time.Sleep(100 * time.Millisecond)
		}
		time.Sleep(450 * time.Millisecond)
		burstDur := time.Since(burstStart)

		frameMu.Lock()
		frameRec = false
		times := append([]time.Time(nil), frameAt...)
		kind := frameKind
		frameMu.Unlock()

		gpuSummary := <-gpuDone
		raw2 := evalJS(fmt.Sprintf("stop2-%d", fps), "window.__stopRec()")
		var rec2 recPayload
		_ = json.Unmarshal([]byte(raw2), &rec2)

		var dts []float64
		var rawDTs []float64
		for i := 1; i < len(times); i++ {
			dt := float64(times[i].Sub(times[i-1]).Microseconds()) / 1000.0
			dts = append(dts, dt)
			rawDTs = append(rawDTs, dt)
		}
		var rafDTs []float64
		for i := 1; i < len(rec2.Frames); i++ {
			rafDTs = append(rafDTs, rec2.Frames[i].T-rec2.Frames[i-1].T)
		}
		slices.Sort(dts)
		sortedRAF := append([]float64(nil), rafDTs...)
		slices.Sort(sortedRAF)
		pctOf := func(arr []float64, p float64) float64 {
			if len(arr) == 0 {
				return 0
			}
			return arr[int(float64(len(arr)-1)*p)]
		}
		targetMs := 1000.0 / float64(fps)
		hitches := 0
		bunched := 0
		for _, dt := range dts {
			if dt > targetMs*1.75 && dt < 50 {
				hitches++
			}
			if dt < targetMs*0.5 {
				bunched++
			}
		}
		actualFPS := float64(len(times)) / burstDur.Seconds()
		t.Logf("[FPS=%d Continuous 2.85s] transport=%s texFrames=%d (%.1f FPS) rAFScrollFrames=%d endY=%.1f | texDT p05=%.2f p25=%.2f p50=%.2f p75=%.2f p95=%.2f p99=%.2f max=%.2f hitches=%d bunched(<0.5x)=%d | %s",
			fps, kind, len(times), actualFPS, len(rec2.Frames), rec2.EndY,
			pctOf(dts, 0.05), pctOf(dts, 0.25), pctOf(dts, 0.50), pctOf(dts, 0.75), pctOf(dts, 0.95), pctOf(dts, 0.99), pctOf(dts, 1.0), hitches, bunched, gpuSummary)
		t.Logf("  rAF DT: p05=%.2f p50=%.2f p95=%.2f p99=%.2f max=%.2f",
			pctOf(sortedRAF, 0.05), pctOf(sortedRAF, 0.50), pctOf(sortedRAF, 0.95), pctOf(sortedRAF, 0.99), pctOf(sortedRAF, 1.0))
		if len(rawDTs) >= 25 {
			var seq []string
			start := min(40, len(rawDTs)-25)
			for i := start; i < min(start+25, len(rawDTs)); i++ {
				seq = append(seq, fmt.Sprintf("%.1f", rawDTs[i]))
			}
			t.Logf("  sample texDTs[40..65] ms: %s", strings.Join(seq, ", "))
		}
		if len(rafDTs) >= 25 {
			var seq []string
			start := min(40, len(rafDTs)-25)
			for i := start; i < min(start+25, len(rafDTs)); i++ {
				seq = append(seq, fmt.Sprintf("%.1f", rafDTs[i]))
			}
			t.Logf("  sample rAFDTs[40..65] ms: %s", strings.Join(seq, ", "))
		}
	}

	for _, fps := range []uint32{250, 160, 120} {
		runRate(fps)
	}
}

func TestInProcessCEF158DirectChildren(t *testing.T) {
	if os.Getenv("VORTEX_BROWSER_INPROC_SMOKE") != "1" {
		t.Skip("set VORTEX_BROWSER_INPROC_SMOKE=1 to run live in-process CEF 158 verification")
	}
	if runtime.GOOS != "windows" {
		t.Skip("windows-only live CEF in-process smoke test")
	}

	home, _ := os.UserHomeDir()
	inst, err := ResolveInstalledEngine(filepath.Join(home, ".vortex"))
	if err != nil {
		t.Fatalf("ResolveInstalledEngine: %v", err)
	}
	if inst.CEFDir == "" {
		t.Fatalf("expected installed CEF 158 runtime, got %+v", inst)
	}

	tmpDir, err := os.MkdirTemp("", "vxipcef")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(tmpDir)
	sockPath := filepath.Join(tmpDir, "e.sock")
	profileDir := filepath.Join(tmpDir, "prof")

	ctx, cancel := context.WithTimeout(context.Background(), 45*time.Second)
	defer cancel()

	srv, err := cefentry.StartInProcess(ctx, cefentry.InProcessOptions{
		SocketPath: sockPath,
		ProfileDir: profileDir,
		CEFDir:     inst.CEFDir,
	})
	if err != nil {
		t.Fatalf("StartInProcess: %v", err)
	}

	readyCh := make(chan EngineMsg, 1)
	ctrl, err := DialSidecar(ctx, sockPath, "control", SidecarCallbacks{
		OnReady: func(msg EngineMsg) {
			select {
			case readyCh <- msg:
			default:
			}
		},
	})
	if err != nil {
		srv.Close()
		t.Fatalf("DialSidecar control: %v", err)
	}

	var readyMsg EngineMsg
	select {
	case readyMsg = <-readyCh:
	case <-time.After(10 * time.Second):
		ctrl.Close(false)
		srv.Close()
		t.Fatal("timed out waiting for control ready")
	}
	if int(readyMsg.PID) != os.Getpid() {
		t.Fatalf("expected in-process engine PID %d, got %d", os.Getpid(), readyMsg.PID)
	}

	var texFrames atomic.Int64
	var cpuFrames atomic.Int64
	surfReady := make(chan struct{}, 1)
	surf, err := DialSidecar(ctx, sockPath, "surface", SidecarCallbacks{
		OnReady: func(EngineMsg) {
			select {
			case surfReady <- struct{}{}:
			default:
			}
		},
		OnTexture: func(_ uint64, _ float32, _ TextureFrame, release func()) {
			texFrames.Add(1)
			if release != nil {
				release()
			}
		},
		OnFrame: func(_ uint64, _ uint64, _ *image.RGBA, release func()) {
			cpuFrames.Add(1)
			if release != nil {
				release()
			}
		},
	})
	if err != nil {
		ctrl.Close(false)
		srv.Close()
		t.Fatalf("DialSidecar surface: %v", err)
	}
	select {
	case <-surfReady:
	case <-time.After(10 * time.Second):
		surf.Close(false)
		ctrl.Close(false)
		srv.Close()
		t.Fatal("timed out waiting for surface ready")
	}

	pageSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		fmt.Fprint(w, `<!doctype html><html><body style="height:4000px;background:linear-gradient(#eef,#fee);"><h1>In-Process CEF 158</h1></body></html>`)
	}))
	defer pageSrv.Close()

	_ = ctrl.Send(HostMsg{Type: "set_visible_tabs", TabIDs: []uint64{1}})
	_ = ctrl.Send(HostMsg{
		Type:     "open_tab",
		TabID:    1,
		URL:      pageSrv.URL,
		WidthPt:  900,
		HeightPt: 700,
		Scale:    1,
		Focused:  true,
	})
	_ = ctrl.Send(HostMsg{Type: "focus_tab", TabID: 1})

	deadline := time.Now().Add(12 * time.Second)
	for time.Now().Before(deadline) && texFrames.Load()+cpuFrames.Load() < 2 {
		time.Sleep(50 * time.Millisecond)
	}
	if texFrames.Load()+cpuFrames.Load() == 0 {
		surf.Close(false)
		ctrl.Close(false)
		srv.Close()
		t.Fatal("received 0 frames from in-process CEF 158")
	}

	// Send a short wheel burst to verify smooth scrolling on dedicated non-main thread.
	for i := 0; i < 15; i++ {
		_ = surf.Send(HostMsg{Type: "wheel", TabID: 1, X: 400, Y: 350, DY: -120})
		time.Sleep(16 * time.Millisecond)
	}
	time.Sleep(300 * time.Millisecond)

	// Inspect direct child processes of os.Getpid(): all Chromium subprocesses must be 1-hop direct children!
	myPID := os.Getpid()
	psOut, err := exec.Command("powershell", "-NoProfile", "-Command", fmt.Sprintf(
		`Get-CimInstance Win32_Process -Filter "ParentProcessId=%d" | ForEach-Object { "$($_.ProcessId)|$($_.ParentProcessId)|$($_.Name)|$($_.CommandLine)" }`,
		myPID,
	)).CombinedOutput()
	if err != nil {
		t.Fatalf("inspect children: %v (%s)", err, string(psOut))
	}
	lines := strings.Split(strings.TrimSpace(string(psOut)), "\n")
	var chromiumChildren int
	for _, line := range lines {
		line = strings.TrimSpace(line)
		if line == "" || strings.Contains(strings.ToLower(line), "powershell") {
			continue
		}
		t.Logf("1-hop child of main PID %d: %s", myPID, line)
		if strings.Contains(line, "--type=") {
			chromiumChildren++
		}
		if strings.Contains(line, "browser-engine") && !strings.Contains(line, "--type=") {
			t.Fatalf("unexpected intermediate browser-engine sidecar child: %s", line)
		}
	}
	if chromiumChildren < 3 {
		t.Fatalf("expected >=3 direct 1-hop Chromium children under main PID %d, got %d (raw:\n%s)", myPID, chromiumChildren, string(psOut))
	}
	t.Logf("In-process CEF 158 verified: hostPID=%d directChromiumChildren=%d texFrames=%d cpuFrames=%d",
		myPID, chromiumChildren, texFrames.Load(), cpuFrames.Load())

	surf.Close(false)
	ctrl.Close(true)
	srv.Close()

	// Verify all Chromium children exit cleanly after cef_shutdown().
	cleanDeadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(cleanDeadline) {
		out, _ := exec.Command("powershell", "-NoProfile", "-Command", fmt.Sprintf(
			`(Get-CimInstance Win32_Process -Filter "ParentProcessId=%d" | Where-Object { $_.CommandLine -match '--type=' }).Count`,
			myPID,
		)).CombinedOutput()
		if strings.TrimSpace(string(out)) == "" || strings.TrimSpace(string(out)) == "0" {
			return
		}
		time.Sleep(150 * time.Millisecond)
	}
	t.Fatal("Chromium child processes remained alive after in-process CEF shutdown")
}

func sampleProcessTreeGPU3D(rootPID uint32, samples int) string {
	if rootPID == 0 {
		return "gpu=n/a"
	}
	script := fmt.Sprintf(`
		$pids = @(%d)
		$children = Get-CimInstance Win32_Process -Filter "ParentProcessId=%d" -ErrorAction SilentlyContinue | Select-Object -ExpandProperty ProcessId
		if ($children) { $pids += $children }
		$vals = @()
		for ($i = 0; $i -lt %d; $i++) {
			$c = Get-Counter '\GPU Engine(*engtype_3D)\Utilization Percentage' -ErrorAction SilentlyContinue
			$sum = 0.0
			if ($c) {
				foreach ($s in $c.CounterSamples) {
					foreach ($p in $pids) {
						if ($s.InstanceName -match ("pid_" + $p + "_")) {
							$sum += [double]$s.CookedValue
						}
					}
				}
			}
			$vals += $sum
		}
		$avg = ($vals | Measure-Object -Average).Average
		$max = ($vals | Measure-Object -Maximum).Maximum
		Write-Output ("GPU3D_avg={0:N1}%% GPU3D_max={1:N1}%% pids={2}" -f $avg, $max, ($pids -join ','))
	`, rootPID, rootPID, samples)
	out, err := exec.Command("powershell", "-NoProfile", "-Command", script).CombinedOutput()
	if err != nil {
		return fmt.Sprintf("gpuErr=%v", err)
	}
	return strings.TrimSpace(string(out))
}
