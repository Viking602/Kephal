package browser_test

import (
	"archive/zip"
	"bufio"
	"bytes"
	"context"
	"crypto/sha1"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"image"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"testing"
	"time"

	"kephal/internal/browser"
	bAgent "kephal/internal/browser/agent"
	"kephal/internal/browser/policy"
)

func TestPolicyResolutionAndSecurity(t *testing.T) {
	if got := policy.ResolveAddress(":3000"); got != "http://localhost:3000" {
		t.Fatalf("ResolveAddress(:3000) = %q", got)
	}
	if got := policy.ResolveAddress("localhost:5173/app"); got != "http://localhost:5173/app" {
		t.Fatalf("ResolveAddress(localhost:5173/app) = %q", got)
	}
	if got := policy.ResolveAddress("example.com/docs"); got != "https://example.com/docs" {
		t.Fatalf("ResolveAddress(example.com/docs) = %q", got)
	}
	if got := policy.ResolveAddress("golang net unix windows"); !strings.HasPrefix(got, "https://www.google.com/search?q=") {
		t.Fatalf("ResolveAddress(search) = %q", got)
	}

	if code := policy.CheckNavigation("file:///etc/passwd", true, false); code == policy.RefusalNone {
		t.Fatal("expected file:// to be blocked")
	}
	if code := policy.CheckNavigation("javascript:alert(1)", true, false); code == policy.RefusalNone {
		t.Fatal("expected javascript: to be blocked")
	}
	if code := policy.CheckNavigation("http://user:secret@example.com/", true, false); code != policy.RefusalCredentials {
		t.Fatalf("expected credentialed HTTP URL to be blocked, got %q", code)
	}
	if code := policy.CheckNavigation("https://example.com/ok", true, false); code != policy.RefusalNone {
		t.Fatalf("unexpected refusal for valid https URL: %q", code)
	}

	// CDP allow-list checks
	if err := policy.CheckCDP("Accessibility.getFullAXTree", nil); err != nil {
		t.Fatalf("expected Accessibility.getFullAXTree allowed: %v", err)
	}
	if err := policy.CheckCDP("Browser.close", nil); err == nil {
		t.Fatal("expected Browser.close denied")
	}
	if err := policy.CheckCDP("Page.navigate", map[string]any{"url": "file:///C:/Windows/win.ini"}); err == nil {
		t.Fatal("expected Page.navigate to file:// denied")
	}
	if err := policy.CheckCDP("Runtime.evaluate", map[string]any{"expression": "1+1"}); err != nil {
		t.Fatalf("expected Runtime.evaluate allowed: %v", err)
	}

	// Left-host elision preserves rightmost eTLD+1
	_, host, _, elided := policy.ElideHostLeft("https://very-long-subdomain-prefix.staging.example.com/path/to/page", 24)
	if !elided || !strings.HasSuffix(host, "example.com") {
		t.Fatalf("expected rightmost domain preserved and elided=true, got host=%q elided=%v", host, elided)
	}

	if !policy.IsWindowsDeviceName("CON.txt") || !policy.IsWindowsDeviceName("nul") || policy.IsWindowsDeviceName("index.html") {
		t.Fatal("IsWindowsDeviceName classification failed")
	}

	// Workspace containment
	ws := t.TempDir()
	okFile := filepath.Join(ws, "index.html")
	_ = os.WriteFile(okFile, []byte("<h1>hi</h1>"), 0644)
	if _, err := policy.VerifyWorkspacePath(ws, "index.html"); err != nil {
		t.Fatalf("expected valid workspace path: %v", err)
	}
	if _, err := policy.VerifyWorkspacePath(ws, ".env"); err == nil {
		t.Fatal("expected dotfile .env rejected")
	}
	if _, err := policy.VerifyWorkspacePath(ws, "../outside.txt"); err == nil {
		t.Fatal("expected path traversal rejected")
	}
}

func TestShmPoolRoundTripZeroCopyRGBAAndBGRA(t *testing.T) {
	dir := t.TempDir()
	name := filepath.Join(dir, "test-frame.shm")
	// On Windows, CreateShmPool expects a mapping object name (without drive colon/backslashes except Local\).
	if os.PathSeparator == '\\' {
		name = fmt.Sprintf("Local\\kephal-test-shm-%d", time.Now().UnixNano())
	}

	const (
		w, h      = 4, 2
		stride    = w * 4
		slotBytes = stride * h
		slots     = 3
	)
	writer, err := browser.CreateShmPool(1, name, w, h, stride, slots, slotBytes, "rgba")
	if err != nil {
		t.Fatalf("CreateShmPool: %v", err)
	}
	defer writer.Close()

	// Write RGBA pixel (10, 20, 30, 255) into slot 1, pixel (0,0)
	slot1, err := writer.RawSlotBytes(1)
	if err != nil {
		t.Fatalf("RawSlotBytes: %v", err)
	}
	slot1[0], slot1[1], slot1[2], slot1[3] = 10, 20, 30, 255

	readerRGBA, err := browser.OpenShmPool(1, name, w, h, stride, slots, slotBytes, "rgba")
	if err != nil {
		t.Fatalf("OpenShmPool(rgba): %v", err)
	}
	defer readerRGBA.Close()

	img, err := readerRGBA.SlotImage(1)
	if err != nil {
		t.Fatalf("SlotImage(rgba): %v", err)
	}
	got := img.RGBAAt(0, 0)
	if got.R != 10 || got.G != 20 || got.B != 30 || got.A != 255 {
		t.Fatalf("unexpected RGBA pixel: %+v", got)
	}

	// Verify BGRA swizzle mode
	readerBGRA, err := browser.OpenShmPool(2, name, w, h, stride, slots, slotBytes, "bgra")
	if err != nil {
		t.Fatalf("OpenShmPool(bgra): %v", err)
	}
	defer readerBGRA.Close()
	imgSwiz, err := readerBGRA.SlotImage(1)
	if err != nil {
		t.Fatalf("SlotImage(bgra): %v", err)
	}
	sw := imgSwiz.RGBAAt(0, 0)
	if sw.R != 30 || sw.G != 20 || sw.B != 10 || sw.A != 255 {
		t.Fatalf("unexpected BGRA-swizzled pixel: %+v", sw)
	}

	// Verify CopySlotTo produces a Go-heap-owned image that stays valid & readable
	// even AFTER readerRGBA.Close() unmaps the OS shared memory region (preventing
	// Windows UnmapViewOfFile access violations in async UI/GPU texture uploaders).
	copied, err := readerRGBA.CopySlotTo(1, nil)
	if err != nil {
		t.Fatalf("CopySlotTo: %v", err)
	}
	if err := readerRGBA.Close(); err != nil {
		t.Fatalf("readerRGBA.Close: %v", err)
	}
	// Reading copied pixels AFTER UnmapViewOfFile MUST remain valid and match (10,20,30,255)
	afterClose := copied.RGBAAt(0, 0)
	if afterClose.R != 10 || afterClose.G != 20 || afterClose.B != 30 || afterClose.A != 255 {
		t.Fatalf("copied Go-heap frame corrupted after SHM close: %+v", afterClose)
	}
	if _, err := readerRGBA.CopySlotTo(1, copied); err == nil {
		t.Fatal("expected CopySlotTo on closed pool to return error safely")
	}
}

func TestResidencyThreeTierStateMachine(t *testing.T) {
	t0 := time.Now()
	st := browser.ResidencyState{Phase: browser.PhaseActive, Since: t0}

	// Active -> Hidden (Tier 1)
	browser.StepResidency(&st, browser.ResidencyEvent{Kind: browser.ResBecameHidden, Now: t0})
	if st.Phase != browser.PhaseHidden {
		t.Fatalf("expected PhaseHidden, got %s", st.Phase)
	}

	// Not eligible before 120s or while audible
	if browser.CanFreeze(st, browser.ResidencyBlockers{}, t0.Add(60*time.Second)) {
		t.Fatal("should not freeze before FreezeAfter")
	}
	if browser.CanFreeze(st, browser.ResidencyBlockers{Audible: true}, t0.Add(browser.FreezeAfter+time.Second)) {
		t.Fatal("should not freeze while audible")
	}
	if !browser.CanFreeze(st, browser.ResidencyBlockers{}, t0.Add(browser.FreezeAfter+time.Second)) {
		t.Fatal("expected eligible to freeze after 120s")
	}

	// Hidden -> Frozen (Tier 2)
	eff := browser.StepResidency(&st, browser.ResidencyEvent{Kind: browser.ResSetFrozen, Frozen: true, Now: t0.Add(browser.FreezeAfter + time.Second)})
	if st.Phase != browser.PhaseFrozen || eff.SendFreeze == nil || !*eff.SendFreeze {
		t.Fatalf("expected PhaseFrozen + SendFreeze=true, got phase=%s eff=%+v", st.Phase, eff)
	}

	// Frozen -> Hibernated (Tier 3 after 15m)
	tHib := t0.Add(browser.HibernateAfter + time.Second)
	if !browser.CanHibernate(st, browser.ResidencyBlockers{}, tHib) {
		t.Fatal("expected eligible to hibernate after 15m")
	}
	effH := browser.StepResidency(&st, browser.ResidencyEvent{Kind: browser.ResHibernate, Now: tHib})
	if st.Phase != browser.PhaseHibernated || !effH.SendHibernate {
		t.Fatalf("expected PhaseHibernated + SendHibernate=true, got phase=%s eff=%+v", st.Phase, effH)
	}

	// Wake -> Active
	browser.StepResidency(&st, browser.ResidencyEvent{Kind: browser.ResBeginWake, Now: tHib.Add(time.Second)})
	if st.Phase != browser.PhaseWaking {
		t.Fatalf("expected PhaseWaking, got %s", st.Phase)
	}
	browser.StepResidency(&st, browser.ResidencyEvent{Kind: browser.ResEngineConfirmed, Awake: true, Now: tHib.Add(2 * time.Second)})
	if st.Phase != browser.PhaseActive {
		t.Fatalf("expected PhaseActive, got %s", st.Phase)
	}
}

func TestInstallerResumableDownloadAndSafeExtract(t *testing.T) {
	// Build a valid zip bundle matching this OS's EngineBundleName/EngineBinRel
	var buf bytes.Buffer
	zw := zip.NewWriter(&buf)
	binEntry := filepath.ToSlash(filepath.Join(browser.EngineBundleName, browser.EngineBinRel))
	w, err := zw.Create(binEntry)
	if err != nil {
		t.Fatalf("zip create: %v", err)
	}
	payload := bytes.Repeat([]byte("KEPHAL-CEF-TEST-BINARY-"), 256)
	_, _ = w.Write(payload)
	_ = zw.Close()

	zipBytes := buf.Bytes()
	sum := sha256.Sum256(zipBytes)
	hexSum := hex.EncodeToString(sum[:])

	var rangeSeen bool
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/index.json":
			idx := browser.EngineIndex{
				Version: fmt.Sprintf("156.0.26.%d", browser.EngineRevision),
				Targets: map[string]browser.EngineTargetSpec{
					browser.TargetKey(): {
						URL:    "engine.zip",
						SHA256: hexSum,
						Size:   int64(len(zipBytes)),
						Format: "zip",
					},
				},
			}
			_ = json.NewEncoder(w).Encode(idx)
		case "/engine.zip":
			if r.Header.Get("Range") != "" {
				rangeSeen = true
			}
			http.ServeContent(w, r, "engine.zip", time.Now(), bytes.NewReader(zipBytes))
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	dataDir := t.TempDir()
	// Pre-seed a partial .part file to verify HTTP Range resume!
	partDir := browser.EnginesRoot(dataDir)
	_ = os.MkdirAll(partDir, 0700)
	partFile := filepath.Join(partDir, fmt.Sprintf(".download-156.0.26.%d.part", browser.EngineRevision))
	_ = os.WriteFile(partFile, zipBytes[:128], 0600)

	inst := browser.NewInstaller(dataDir)
	doneCh := make(chan error, 1)
	inst.StartDownload(context.Background(), srv.URL+"/index.json", func(_ *browser.InstalledEngine, err error) {
		doneCh <- err
	})
	select {
	case err := <-doneCh:
		if err != nil {
			t.Fatalf("StartDownload failed: %v", err)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("StartDownload timed out")
	}
	st := inst.State()
	if st.Status != browser.EngineInstalled {
		t.Fatalf("expected EngineInstalled, got %+v", st)
	}
	if !rangeSeen {
		t.Fatal("expected installer to send HTTP Range resume header")
	}

	resolved, err := browser.ResolveInstalledEngine(dataDir)
	if err != nil {
		t.Fatalf("ResolveInstalledEngine: %v", err)
	}
	if resolved.BinaryPath != st.BinaryPath {
		t.Fatalf("binary path mismatch: %q vs %q", resolved.BinaryPath, st.BinaryPath)
	}

	// Verify traversal zip is rejected
	var badBuf bytes.Buffer
	bw := zip.NewWriter(&badBuf)
	f, _ := bw.Create("../evil.txt")
	_, _ = f.Write([]byte("nope"))
	_ = bw.Close()
	badZip := filepath.Join(t.TempDir(), "bad.zip")
	_ = os.WriteFile(badZip, badBuf.Bytes(), 0600)
	if err := browser.SafeExtractZip(badZip, t.TempDir()); err == nil {
		t.Fatal("expected SafeExtractZip to reject path traversal")
	}
}

func TestInstallerOfficialChromiumManifestAndResume(t *testing.T) {
	var plat, binRel string
	switch runtime.GOOS + "-" + runtime.GOARCH {
	case "windows-amd64":
		plat, binRel = "win64", "chrome-win64/chrome.exe"
	case "windows-386":
		plat, binRel = "win32", "chrome-win32/chrome.exe"
	case "darwin-arm64":
		plat, binRel = "mac-arm64", "chrome-mac-arm64/Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing"
	case "darwin-amd64":
		plat, binRel = "mac-x64", "chrome-mac-x64/Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing"
	case "linux-amd64":
		plat, binRel = "linux64", "chrome-linux64/chrome"
	default:
		t.Skipf("unsupported official Chromium target %s-%s", runtime.GOOS, runtime.GOARCH)
	}

	var buf bytes.Buffer
	zw := zip.NewWriter(&buf)
	fw, err := zw.Create(binRel)
	if err != nil {
		t.Fatalf("zip create: %v", err)
	}
	_, _ = fw.Write(bytes.Repeat([]byte("MOCK-CHROME-FOR-TESTING-"), 256))
	_ = zw.Close()
	zipBytes := buf.Bytes()

	var rangeSeen bool
	var srv *httptest.Server
	srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/manifest.json":
			fmt.Fprintf(w, `{"channels":{"Stable":{"version":"158.0.8127.88","downloads":{"chrome":[{"platform":%q,"url":%q}]}}}}`,
				plat, srv.URL+"/chrome.zip")
		case "/chrome.zip":
			if r.Header.Get("Range") != "" {
				rangeSeen = true
			}
			http.ServeContent(w, r, "chrome.zip", time.Now(), bytes.NewReader(zipBytes))
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	t.Setenv("KEPHAL_BROWSER_ENGINE_BIN", "")
	t.Setenv("KEPHAL_BROWSER_ENGINE_SOURCE", "")
	t.Setenv("KEPHAL_CHROMIUM_MANIFEST_URL", srv.URL+"/manifest.json")

	dataDir := t.TempDir()
	engVer := fmt.Sprintf("158.0.8127.88.%d", browser.EngineRevision)
	partDir := browser.EnginesRoot(dataDir)
	_ = os.MkdirAll(partDir, 0o700)
	_ = os.WriteFile(filepath.Join(partDir, ".download-chromium-"+engVer+".zip.part"), zipBytes[:128], 0o600)

	inst := browser.NewInstaller(dataDir)
	doneCh := make(chan error, 1)
	inst.StartDownload(context.Background(), "", func(_ *browser.InstalledEngine, err error) {
		doneCh <- err
	})
	select {
	case err := <-doneCh:
		if err != nil {
			t.Fatalf("official Chromium StartDownload failed: %v", err)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("official Chromium StartDownload timed out")
	}
	if !rangeSeen {
		t.Fatal("expected HTTP Range resume header during official Chromium download")
	}

	resolved, err := browser.ResolveInstalledEngine(dataDir)
	if err != nil {
		t.Fatalf("ResolveInstalledEngine: %v", err)
	}
	if resolved.Version != engVer {
		t.Fatalf("expected version %q, got %q", engVer, resolved.Version)
	}
	if resolved.ChromiumPath == "" || !strings.HasSuffix(filepath.ToSlash(resolved.ChromiumPath), binRel) {
		t.Fatalf("expected resolved ChromiumPath ending with %q, got %q", binRel, resolved.ChromiumPath)
	}
	if len(resolved.ExtraArgs) != 1 || resolved.ExtraArgs[0] != "browser-engine" {
		t.Fatalf("expected built-in browser-engine subcommand args, got %v", resolved.ExtraArgs)
	}
}

func TestInstallerOfficialSpotifyCEFAndPriority(t *testing.T) {
	var plat, libRel string
	switch runtime.GOOS + "-" + runtime.GOARCH {
	case "windows-amd64":
		plat, libRel = "windows64", "Release/libcef.dll"
	case "windows-arm64":
		plat, libRel = "windowsarm64", "Release/libcef.dll"
	case "darwin-arm64":
		plat, libRel = "macosarm64", "Release/Chromium Embedded Framework.framework/Chromium Embedded Framework"
	case "darwin-amd64":
		plat, libRel = "macosx64", "Release/Chromium Embedded Framework.framework/Chromium Embedded Framework"
	case "linux-amd64":
		plat, libRel = "linux64", "Release/libcef.so"
	case "linux-arm64":
		plat, libRel = "linuxarm64", "Release/libcef.so"
	default:
		t.Skipf("unsupported Spotify CEF target %s-%s", runtime.GOOS, runtime.GOARCH)
	}

	tarExe, err := exec.LookPath("tar")
	if err != nil {
		t.Skip("system tar not available to create test .tar.bz2 fixture")
	}

	// Build a minimal synthetic Spotify CEF 158.0.6 .tar.bz2 archive
	srcRoot := t.TempDir()
	topName := "cef_binary_158.0.6+g23f1736+chromium-158.0.8127.89_" + plat + "_minimal"
	libFile := filepath.Join(srcRoot, topName, filepath.FromSlash(libRel))
	if err := os.MkdirAll(filepath.Dir(libFile), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(libFile, bytes.Repeat([]byte("MOCK-LIBCEF-158-"), 128), 0o755); err != nil {
		t.Fatal(err)
	}
	resFile := filepath.Join(srcRoot, topName, "Resources", "resources.pak")
	if err := os.MkdirAll(filepath.Dir(resFile), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(resFile, []byte("mock-resources"), 0o644); err != nil {
		t.Fatal(err)
	}
	archiveName := topName + ".tar.bz2"
	archivePath := filepath.Join(t.TempDir(), archiveName)
	tarCmd := exec.Command(tarExe, "-cjf", archivePath, "-C", srcRoot, topName)
	if out, err := tarCmd.CombinedOutput(); err != nil {
		t.Skipf("tar -cjf unavailable on host (%v): %s", err, string(out))
	}
	bz2Bytes, err := os.ReadFile(archivePath)
	if err != nil {
		t.Fatal(err)
	}
	sum := sha1.Sum(bz2Bytes)
	hexSHA1 := hex.EncodeToString(sum[:])

	var rangeSeen bool
	var srv *httptest.Server
	srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/index.json":
			fmt.Fprintf(w, `{%q:{"versions":[{"cef_version":"158.0.6+g23f1736+chromium-158.0.8127.89","chromium_version":"158.0.8127.89","channel":"stable","files":[{"type":"minimal","name":%q,"size":%d,"sha1":%q}]}]}}`,
				plat, archiveName, len(bz2Bytes), hexSHA1)
		default:
			if r.Header.Get("Range") != "" {
				rangeSeen = true
			}
			http.ServeContent(w, r, archiveName, time.Now(), bytes.NewReader(bz2Bytes))
		}
	}))
	defer srv.Close()

	t.Setenv("KEPHAL_BROWSER_ENGINE_BIN", "")
	t.Setenv("KEPHAL_BROWSER_ENGINE_SOURCE", "")
	t.Setenv("KEPHAL_CHROMIUM_MANIFEST_URL", "")
	t.Setenv("KEPHAL_CEF_INDEX_URL", srv.URL+"/index.json")

	dataDir := t.TempDir()
	root := browser.EnginesRoot(dataDir)
	// Seed a legacy Chrome-for-Testing version AND a companion sidecar binary in an older version
	oldVer := fmt.Sprintf("158.0.8127.88.%d", browser.EngineRevision)
	oldBin := filepath.Join(root, oldVer, browser.EngineBundleName, browser.EngineBinRel)
	_ = os.MkdirAll(filepath.Dir(oldBin), 0o755)
	_ = os.WriteFile(oldBin, []byte("mock-sidecar-bin"), 0o755)

	engVer := fmt.Sprintf("158.0.8127.89.%d", browser.EngineRevision)
	_ = os.WriteFile(filepath.Join(root, ".download-cef-"+engVer+".tar.bz2.part"), bz2Bytes[:64], 0o600)

	inst := browser.NewInstaller(dataDir)
	doneCh := make(chan error, 1)
	inst.StartDownload(context.Background(), "", func(_ *browser.InstalledEngine, err error) {
		doneCh <- err
	})
	select {
	case err := <-doneCh:
		if err != nil {
			t.Fatalf("official Spotify CEF StartDownload failed: %v", err)
		}
	case <-time.After(15 * time.Second):
		t.Fatal("official Spotify CEF StartDownload timed out")
	}
	if !rangeSeen {
		t.Fatal("expected HTTP Range resume header during Spotify CEF download")
	}

	resolved, err := browser.ResolveInstalledEngine(dataDir)
	if err != nil {
		t.Fatalf("ResolveInstalledEngine: %v", err)
	}
	if resolved.Version != engVer {
		t.Fatalf("expected Spotify CEF version %q prioritized, got %q", engVer, resolved.Version)
	}
	if resolved.CEFDir == "" {
		t.Fatalf("expected resolved CEFDir to be set, got %+v", resolved)
	}
	hasCEFEnv := false
	for _, kv := range resolved.ExtraEnv {
		if strings.HasPrefix(kv, "CEF_PATH=") {
			hasCEFEnv = true
		}
	}
	if !hasCEFEnv {
		t.Fatalf("expected CEF_PATH in ExtraEnv, got %v", resolved.ExtraEnv)
	}
}

// TestMockSidecarEndToEndSHMAndAgentAXTree runs a real AF_UNIX multi-client mock
// CEF sidecar exercising:
// 1. Daemon control-plane + GUI direct surface-plane simultaneous attachment
// 2. Real 3-slot SHM frame ring delivery + frame_read backpressure ack
// 3. Full AI Agent AXTree snapshot with automatic password redaction, click, type, screenshot, diagnostics
func TestMockSidecarEndToEndSHMAndAgentAXTree(t *testing.T) {
	dataDir := t.TempDir()
	sockPath := browser.EngineSocketPath(dataDir)
	_ = os.MkdirAll(filepath.Dir(sockPath), 0700)
	_ = os.Remove(sockPath)

	ln, err := net.Listen("unix", sockPath)
	if err != nil {
		t.Fatalf("net.Listen unix: %v", err)
	}
	defer func() {
		_ = ln.Close()
		_ = os.Remove(sockPath)
	}()

	// Real SHM pool written by mock sidecar
	shmName := filepath.Join(dataDir, "mock-sidecar.shm")
	if os.PathSeparator == '\\' {
		shmName = fmt.Sprintf("Local\\kephal-mock-sidecar-%d", time.Now().UnixNano())
	}
	shmWriter, err := browser.CreateShmPool(42, shmName, 2, 2, 8, 3, 16, "rgba")
	if err != nil {
		t.Fatalf("CreateShmPool: %v", err)
	}
	defer shmWriter.Close()
	slot0, _ := shmWriter.RawSlotBytes(0)
	// Paint bright green pixel (0, 255, 128, 255)
	for i := 0; i < len(slot0); i += 4 {
		slot0[i], slot0[i+1], slot0[i+2], slot0[i+3] = 0, 255, 128, 255
	}

	var (
		mu             sync.Mutex
		frameReadAcked = make(chan uint64, 4)
		mouseClicks    int
		typedTexts     []string
		surfaceConns   []net.Conn
		controlConns   []net.Conn
	)

	sendMsg := func(c net.Conn, m browser.EngineMsg) {
		b, _ := json.Marshal(m)
		_, _ = c.Write(append(b, '\n'))
	}

	go func() {
		for {
			c, aerr := ln.Accept()
			if aerr != nil {
				return
			}
			go func(conn net.Conn) {
				defer conn.Close()
				sc := bufio.NewScanner(conn)
				sc.Buffer(make([]byte, 64*1024), 4*1024*1024)
				for sc.Scan() {
					var msg browser.HostMsg
					if err := json.Unmarshal(sc.Bytes(), &msg); err != nil {
						continue
					}
					switch msg.Type {
					case "hello":
						if !msg.ShmFrames || msg.Texture != "" || msg.TexturePort != "" {
							t.Errorf("unexpected frame negotiation for %s: shm=%t texture=%q port=%q",
								msg.Role, msg.ShmFrames, msg.Texture, msg.TexturePort)
						}
						mu.Lock()
						if msg.Role == "surface" {
							surfaceConns = append(surfaceConns, conn)
						} else {
							controlConns = append(controlConns, conn)
						}
						mu.Unlock()
						sendMsg(conn, browser.EngineMsg{
							Type:          "ready",
							ChromiumMajor: 156,
							PID:           uint32(os.Getpid()),
							Revision:      browser.EngineRevision,
							ShmFrames:     true,
							TabLifecycle:  true,
							Hibernation:   true,
						})
					case "open_tab":
						sendMsg(conn, browser.EngineMsg{
							Type: "tab_update",
							Tab: &browser.TabSnapshot{
								TabID:   msg.TabID,
								URL:     msg.URL,
								Title:   "Mock Login Page",
								Loading: false,
								Zoom:    1.0,
								Cursor:  browser.CursorDefault,
							},
						})
						// Push a diagnostic console error event
						sendMsg(conn, browser.EngineMsg{
							Type:   "cdp_event",
							TabID:  msg.TabID,
							Method: "Runtime.consoleAPICalled",
							Params: json.RawMessage(`{"type":"error","args":[{"value":"mock console boom"}]}`),
						})
						// Deliver SHM pool + frame to surface clients
						mu.Lock()
						surfs := append([]net.Conn(nil), surfaceConns...)
						mu.Unlock()
						for _, sconn := range surfs {
							sendMsg(sconn, browser.EngineMsg{
								Type:      "shm_pool",
								TabID:     msg.TabID,
								Pool:      42,
								ShmName:   shmName,
								Slots:     3,
								Width:     2,
								Height:    2,
								Stride:    8,
								SlotBytes: 16,
								PixelFmt:  "rgba",
							})
							sendMsg(sconn, browser.EngineMsg{
								Type:    "shm_frame",
								TabID:   msg.TabID,
								Pool:    42,
								Slot:    0,
								FrameID: 7,
								Width:   2,
								Height:  2,
							})
						}
					case "frame_read":
						select {
						case frameReadAcked <- msg.FrameID:
						default:
						}
					case "cdp_call":
						switch msg.Method {
						case "Accessibility.getFullAXTree":
							ax := `{"nodes":[
								{"nodeId":"1","role":{"value":"RootWebArea"},"name":{"value":"Login"},"childIds":["2","3","4"]},
								{"nodeId":"2","role":{"value":"heading"},"name":{"value":"Welcome"}},
								{"nodeId":"3","role":{"value":"button"},"name":{"value":"Sign In"},"backendDOMNodeId":101},
								{"nodeId":"4","role":{"value":"textbox"},"name":{"value":"Password"},"value":{"value":"super-secret-123"},"backendDOMNodeId":102,"properties":[{"name":"focused","value":{"value":false}}]}
							]}`
							sendMsg(conn, browser.EngineMsg{Type: "cdp_response", TabID: msg.TabID, RequestID: msg.RequestID, OK: true, Result: json.RawMessage(ax)})
						case "DOM.getBoxModel":
							box := `{"model":{"content":[10,20,110,20,110,60,10,60]}}`
							sendMsg(conn, browser.EngineMsg{Type: "cdp_response", TabID: msg.TabID, RequestID: msg.RequestID, OK: true, Result: json.RawMessage(box)})
						case "Input.dispatchMouseEvent":
							mu.Lock()
							mouseClicks++
							mu.Unlock()
							sendMsg(conn, browser.EngineMsg{Type: "cdp_response", TabID: msg.TabID, RequestID: msg.RequestID, OK: true, Result: json.RawMessage(`{}`)})
						case "Input.insertText":
							if txt, ok := msg.Params["text"].(string); ok {
								mu.Lock()
								typedTexts = append(typedTexts, txt)
								mu.Unlock()
							}
							sendMsg(conn, browser.EngineMsg{Type: "cdp_response", TabID: msg.TabID, RequestID: msg.RequestID, OK: true, Result: json.RawMessage(`{}`)})
						case "Page.captureScreenshot":
							tinyPNG := base64.StdEncoding.EncodeToString([]byte("fakepng"))
							sendMsg(conn, browser.EngineMsg{Type: "cdp_response", TabID: msg.TabID, RequestID: msg.RequestID, OK: true, Result: json.RawMessage(fmt.Sprintf(`{"data":%q}`, tinyPNG))})
						default:
							sendMsg(conn, browser.EngineMsg{Type: "cdp_response", TabID: msg.TabID, RequestID: msg.RequestID, OK: true, Result: json.RawMessage(`{}`)})
						}
					case "close_tab":
						sendMsg(conn, browser.EngineMsg{Type: "tab_closed", TabID: msg.TabID})
					}
				}
			}(c)
		}
	}()

	// 1. Attach direct GUI surface connection first
	frameGot := make(chan [4]uint8, 1)
	surfConn, err := browser.DialSidecar(context.Background(), sockPath, "surface", browser.SidecarCallbacks{
		OnFrame: func(tabID, frameID uint64, img *image.RGBA, release func()) {
			px := img.RGBAAt(0, 0)
			if release != nil {
				release()
			}
			select {
			case frameGot <- [4]uint8{px.R, px.G, px.B, px.A}:
			default:
			}
		},
	})
	if err != nil {
		t.Fatalf("DialSidecar(surface): %v", err)
	}
	defer surfConn.Close(false)

	// 2. Attach Daemon Manager (reconnects to existing socket!)
	mgr := browser.NewManager(dataDir, nil)
	defer mgr.Shutdown()

	if err := mgr.EnsureEngine(context.Background()); err != nil {
		t.Fatalf("Manager.EnsureEngine: %v", err)
	}

	facade := bAgent.NewFacade(mgr)
	callCtx := bAgent.CallContext{ThreadID: "thread-alpha"}

	// 3. Open tab via Agent tool
	openRes := facade.CallTool(context.Background(), callCtx, "browser_open", map[string]any{
		"url": ":3000",
	})
	if openRes.IsError {
		t.Fatalf("browser_open error: %+v", openRes.Payload)
	}
	tabID := openRes.Payload["tab_id"]

	// Verify direct surface received zero-copy SHM frame AND sent frame_read ack!
	select {
	case px := <-frameGot:
		if px != [4]uint8{0, 255, 128, 255} {
			t.Fatalf("unexpected SHM frame pixel: %v", px)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for direct SHM frame on surface client")
	}
	select {
	case fid := <-frameReadAcked:
		if fid != 7 {
			t.Fatalf("expected frame_read ack for frame 7, got %d", fid)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for frame_read backpressure ack")
	}

	// 4. Snapshot AXTree & verify password redaction + interactive refs
	snapRes := facade.CallTool(context.Background(), callCtx, "browser_snapshot", map[string]any{"tab_id": tabID})
	if snapRes.IsError {
		t.Fatalf("browser_snapshot error: %+v", snapRes.Payload)
	}
	snapJSON, _ := json.Marshal(snapRes.Payload)
	snapStr := string(snapJSON)
	if strings.Contains(snapStr, "super-secret-123") {
		t.Fatalf("password value leaked in AXTree snapshot: %s", snapStr)
	}
	if !strings.Contains(snapStr, "[ref=e1]") || !strings.Contains(snapStr, "[REDACTED]") {
		t.Fatalf("expected [ref=e1] ref and [REDACTED] marker in snapshot:\n%s", snapStr)
	}

	// 5. Click e1 (Sign In button) and Type into e2 (Password textbox)
	clickRes := facade.CallTool(context.Background(), callCtx, "browser_click", map[string]any{"tab_id": tabID, "ref": "e1"})
	if clickRes.IsError {
		t.Fatalf("browser_click error: %+v", clickRes.Payload)
	}
	typeRes := facade.CallTool(context.Background(), callCtx, "browser_type", map[string]any{"tab_id": tabID, "ref": "e2", "text": "hello"})
	if typeRes.IsError {
		t.Fatalf("browser_type error: %+v", typeRes.Payload)
	}

	mu.Lock()
	gotClicks := mouseClicks
	gotTyped := append([]string(nil), typedTexts...)
	mu.Unlock()
	if gotClicks < 2 {
		t.Fatalf("expected mousePressed+mouseReleased events, got %d", gotClicks)
	}
	if len(gotTyped) != 1 || gotTyped[0] != "hello" {
		t.Fatalf("expected typed text 'hello', got %v", gotTyped)
	}

	// 6. Screenshot & diagnostics
	shotRes := facade.CallTool(context.Background(), callCtx, "browser_screenshot", map[string]any{"tab_id": tabID})
	shotJSON, _ := json.Marshal(shotRes.Payload)
	if shotRes.IsError || !strings.Contains(string(shotJSON), base64.StdEncoding.EncodeToString([]byte("fakepng"))) {
		t.Fatalf("browser_screenshot failed: %+v", shotRes)
	}
	diagRes := facade.CallTool(context.Background(), callCtx, "browser_diagnostics", map[string]any{"tab_id": tabID})
	diagJSON, _ := json.Marshal(diagRes.Payload)
	if diagRes.IsError || !strings.Contains(string(diagJSON), "mock console boom") {
		t.Fatalf("expected console error in diagnostics: %s", string(diagJSON))
	}

	// 7. Thread isolation check: another thread cannot access thread-alpha's tab
	otherTabs := mgr.ListTabs("thread-beta")
	if len(otherTabs) != 0 {
		t.Fatalf("expected thread isolation, got %d tabs for thread-beta", len(otherTabs))
	}

	owned := mgr.ListTabs(callCtx.ThreadID)
	if len(owned) != 1 {
		t.Fatalf("expected one open tab for thread-alpha, got %d", len(owned))
	}
	if err := mgr.SetVisibleTabs(nil); err != nil {
		t.Fatal(err)
	}
	mgr.StepResidencyTick(time.Now().Add(2 * browser.HibernateAfter))
	if hidden, ok := mgr.GetTab(owned[0].Snapshot.TabID); !ok || hidden.Residency.Phase != browser.PhaseHidden {
		t.Fatalf("session tab must survive the idle timeout, got %+v", hidden)
	}

	// 8. Close tab
	closeRes := facade.CallTool(context.Background(), callCtx, "browser_close", map[string]any{"tab_id": tabID})
	if closeRes.IsError {
		t.Fatalf("browser_close error: %+v", closeRes.Payload)
	}
}

func TestDarwinResolveRepairsIncompleteSpotifyCEFBundle(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("macOS bundle repair test")
	}
	t.Setenv("KEPHAL_BROWSER_ENGINE_BIN", "")

	dataDir := t.TempDir()
	root := browser.EnginesRoot(dataDir)

	// Seed an older version holding the sidecar binary (simulating companion binary availability),
	// and a newer version holding only the extracted Spotify CEF framework (missing Info.plist,
	// Contents/MacOS/kephal-browser-engine, and Contents/Frameworks/Kephal Browser Engine Helper*.app).
	oldVer := fmt.Sprintf("158.0.8127.88.%d", browser.EngineRevision)
	oldBin := filepath.Join(root, oldVer, browser.EngineBundleName, browser.EngineBinRel)
	if err := os.MkdirAll(filepath.Dir(oldBin), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(oldBin, []byte("mock-sidecar-v1"), 0o755); err != nil {
		t.Fatal(err)
	}

	engVer := fmt.Sprintf("158.0.8127.89.%d", browser.EngineRevision)
	bundle := filepath.Join(root, engVer, browser.EngineBundleName)
	cefBin := filepath.Join(bundle, "Contents", "Frameworks", "Chromium Embedded Framework.framework", "Chromium Embedded Framework")
	if err := os.MkdirAll(filepath.Dir(cefBin), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(cefBin, []byte("mock-cef-framework"), 0o755); err != nil {
		t.Fatal(err)
	}

	resolved, err := browser.ResolveInstalledEngine(dataDir)
	if err != nil {
		t.Fatalf("ResolveInstalledEngine should repair incomplete macOS CEF bundle: %v", err)
	}
	if resolved.Version != engVer {
		t.Fatalf("expected repaired version %q, got %q", engVer, resolved.Version)
	}
	wantBin := filepath.Join(bundle, browser.EngineBinRel)
	if resolved.BinaryPath != wantBin {
		t.Fatalf("expected bundle binary %q, got %q", wantBin, resolved.BinaryPath)
	}
	if _, err := os.Stat(filepath.Join(bundle, "Contents", "Info.plist")); err != nil {
		t.Fatalf("expected main Info.plist created: %v", err)
	}
	for _, suffix := range []string{"", " (GPU)", " (Renderer)", " (Plugin)", " (Alerts)"} {
		hName := "Kephal Browser Engine Helper" + suffix
		hApp := filepath.Join(bundle, "Contents", "Frameworks", hName+".app")
		if _, err := os.Stat(filepath.Join(hApp, "Contents", "MacOS", hName)); err != nil {
			t.Fatalf("expected helper binary for %s: %v", hName, err)
		}
		if _, err := os.Stat(filepath.Join(hApp, "Contents", "Info.plist")); err != nil {
			t.Fatalf("expected helper Info.plist for %s: %v", hName, err)
		}
	}
	hasSubprocessEnv := false
	for _, kv := range resolved.ExtraEnv {
		if strings.HasPrefix(kv, "KEPHAL_CEF_SUBPROCESS=") && strings.HasSuffix(kv, "Kephal Browser Engine Helper") {
			hasSubprocessEnv = true
		}
	}
	if !hasSubprocessEnv {
		t.Fatalf("expected KEPHAL_CEF_SUBPROCESS in ExtraEnv, got %v", resolved.ExtraEnv)
	}
}
