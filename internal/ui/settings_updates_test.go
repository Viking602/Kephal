package ui

import (
	"context"
	"encoding/json"
	"image/png"
	"math"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/egoist/mygo/ui"
	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/ipc"
)

func TestAboutPageLayoutRealIconAndTopbarQuickUpgrade(t *testing.T) {
	s := demoDesktop()
	s.prefs.Language = "zh-CN"
	s.prefs.Appearance = "light"
	s.prefs.SidebarHidden = false
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil

	// Wire an in-process mock IPC server so clicking the home topbar quick-upgrade pill
	// exercises the real updater.download RPC path.
	sockDir := t.TempDir()
	var downloadCalls atomic.Int32
	var lastDownloadVer atomic.Value
	srvCtx, cancelSrv := context.WithCancel(context.Background())
	defer cancelSrv()
	ln, err := ipc.Listen(sockDir)
	if err != nil {
		t.Fatalf("ipc.Listen: %v", err)
	}
	defer ln.Close()

	downloadingState := domain.AppUpdateState{
		Check: domain.AppUpdateCheckInfo{
			Status:          "available",
			CurrentVersion:  "0.1.0",
			Channel:         "release",
			Platform:        "darwin/arm64",
			Repo:            "Viking602/Kephal",
			ReleasesURL:     "https://github.com/Viking602/Kephal/releases",
			UpdateAvailable: true,
			CheckedAt:       time.Now().UTC().Format(time.RFC3339),
			Latest: &domain.AppUpdateRelease{
				TagName:     "v0.2.0",
				Version:     "0.2.0",
				Name:        "Kephal v0.2.0",
				Body:        "### 本次更新\n- 新增 GitHub Releases 自动更新器，支持校验 SHA-256 并一键升级。\n- 恢复思考流式输出逐字浮现动画与模型选择顺滑体验。",
				HTMLURL:     "https://github.com/Viking602/Kephal/releases/tag/v0.2.0",
				PublishedAt: "2026-12-07T18:00:00Z",
				Asset: &domain.AppUpdateAsset{
					Name:        "Kephal-darwin-arm64.dmg",
					DownloadURL: "https://github.com/Viking602/Kephal/releases/download/v0.2.0/Kephal-darwin-arm64.dmg",
					Size:        209715200,
					SHA256:      "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
				},
			},
		},
		Job: domain.AppUpdateJob{
			ID:              "update-1",
			Status:          "downloading",
			TargetVersion:   "0.2.0",
			AssetName:       "Kephal-darwin-arm64.dmg",
			DownloadedBytes: 88 * 1024 * 1024,
			TotalBytes:      200 * 1024 * 1024,
			Progress:        0.44,
		},
	}

	go func() {
		_ = ipc.Serve(srvCtx, ln, func(_ context.Context, req ipc.Request) (any, error) {
			switch req.Method {
			case "updater.download":
				var p app.UpdaterDownloadParams
				_ = json.Unmarshal(req.Params, &p)
				downloadCalls.Add(1)
				lastDownloadVer.Store(p.Version)
				return downloadingState, nil
			case "updater.status":
				return downloadingState, nil
			default:
				return map[string]any{"ok": true}, nil
			}
		})
	}()

	posted := make(chan func(), 16)
	drainPosted := func() {
		for {
			select {
			case fn := <-posted:
				fn()
			default:
				return
			}
		}
	}

	s.client = ipc.Client{DataDir: sockDir}
	s.ctx = srvCtx
	s.connected = true
	s.writes = make(chan func(context.Context), 4)
	s.postOverride = func(fn func()) {
		select {
		case posted <- fn:
		default:
		}
	}

	tt := ui.NewTester(s.view, 1280, 820)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})

	// 0. When no update is available, the home topbar quick-upgrade pill must be hidden.
	tt.Frame()
	if _, ok := tt.Find("升级 v0.2.0"); ok {
		t.Fatal("expected topbar quick-upgrade pill to be hidden when no update is available")
	}

	// 1. Seed an available GitHub Release from Viking602/Kephal.
	s.updater.loaded = true
	s.updater.state = downloadingState
	s.updater.state.Job = domain.AppUpdateJob{Status: "idle"}
	s.bumpUpdater()
	tt.Frame()

	shotDir := os.Getenv("KEPHAL_WALLPAPER_SHOT_DIR")
	saveShot := func(name string) {
		if shotDir == "" {
			return
		}
		_ = os.MkdirAll(shotDir, 0o755)
		img := tt.Image()
		f, err := os.Create(filepath.Join(shotDir, name))
		if err != nil {
			t.Fatalf("create shot %s: %v", name, err)
		}
		defer f.Close()
		if err := png.Encode(f, img); err != nil {
			t.Fatalf("encode shot %s: %v", name, err)
		}
	}

	// Verify the home topbar quick-upgrade pill appears immediately to the left of [桌面 | 终端].
	pillRect, ok := tt.Find("升级 v0.2.0")
	if !ok {
		t.Fatalf("expected topbar quick-upgrade pill '升级 v0.2.0' to be visible; texts=%v", tt.Texts())
	}
	desktopRect, ok := tt.Find("桌面")
	if !ok {
		t.Fatal("expected Desktop toggle button in topbar")
	}
	if pillRect.Y >= 60 {
		t.Fatalf("expected quick-upgrade pill in topbar (Y<60), got rect=%+v", pillRect)
	}
	if pillRect.X+pillRect.W > desktopRect.X {
		t.Fatalf("expected quick-upgrade pill to the left of Desktop toggle: pill=%+v desktop=%+v", pillRect, desktopRect)
	}
	if gap := desktopRect.X - (pillRect.X + pillRect.W); gap > 30 {
		t.Fatalf("expected quick-upgrade pill immediately left of Desktop toggle (gap<=30px), got gap=%.1f pill=%+v desktop=%+v", gap, pillRect, desktopRect)
	}
	if _, ok := tt.Find("v0.2.0"); ok {
		t.Fatal("expected legacy sidebar footer pill 'v0.2.0' to be removed in favor of topbar quick-upgrade pill")
	}
	saveShot("home-topbar-update-pill-light.png")

	// 2. Clicking the topbar quick-upgrade pill directly triggers updater.download without opening Settings.
	if err := tt.Click("升级 v0.2.0"); err != nil {
		t.Fatalf("click topbar quick-upgrade pill: %v", err)
	}
	deadline := time.Now().Add(2 * time.Second)
	for s.updaterState().Job.Status != "downloading" && time.Now().Before(deadline) {
		drainPosted()
		time.Sleep(10 * time.Millisecond)
	}
	drainPosted()
	if downloadCalls.Load() != 1 {
		t.Fatalf("expected clicking topbar pill to call updater.download once, got %d", downloadCalls.Load())
	}
	if ver, _ := lastDownloadVer.Load().(string); ver != "0.2.0" {
		t.Fatalf("expected updater.download version '0.2.0', got %q", ver)
	}
	if s.settings {
		t.Fatal("expected clicking topbar quick-upgrade pill to start upgrade directly without opening Settings")
	}
	// Stop the mock polling loop cleanly before mutating updater state for later assertions.
	cancelSrv()
	s.connected = false
	tt.Frame()
	if _, ok := tt.Find("升级中 44%"); !ok {
		t.Fatalf("expected topbar pill to show live progress '升级中 44%%', texts=%v", tt.Texts())
	}

	// Clicking the topbar pill while downloading opens Settings -> About so the user can inspect or cancel.
	if err := tt.Click("升级中 44%"); err != nil {
		t.Fatalf("click downloading topbar pill: %v", err)
	}
	tt.Frame()
	if !s.settings || s.settingsTab != settingsTabUpdates {
		t.Fatalf("expected Settings -> About open, got open=%v tab=%d", s.settings, s.settingsTab)
	}

	// 3. Verify Settings -> About rename, placement at the very end of the nav rail,
	// removal of all 4 circled description strings, and square real app icon (no overflow).
	if settingsTabNavOrder(settingsTabUpdates) != 13 {
		t.Fatalf("expected About nav order to be last (13), got %d", settingsTabNavOrder(settingsTabUpdates))
	}
	if s.settingsTabTitle() != "关于" {
		t.Fatalf("expected Settings tab title '关于', got %q", s.settingsTabTitle())
	}
	storageRect, ok := tt.Find("数据与存储")
	if !ok {
		t.Fatal("expected '数据与存储' nav item in Settings rail")
	}
	var aboutNavRect ui.Rect
	foundAboutNav := false
	for _, n := range tt.AccessAll() {
		if n.Role == ui.RoleButton && n.Name == "关于" {
			aboutNavRect = n.Bounds
			foundAboutNav = true
			break
		}
	}
	if !foundAboutNav {
		t.Fatalf("expected '关于' nav button in Settings rail")
	}
	if aboutNavRect.Y <= storageRect.Y {
		t.Fatalf("expected '关于' placed last below '数据与存储': about=%+v storage=%+v", aboutNavRect, storageRect)
	}
	if tt.HasText("软件更新") {
		t.Fatal("expected '软件更新' to be renamed to '关于'")
	}

	removedDescriptions := []string{
		"解析 Viking602/Kephal 的 GitHub Releases",
		"启动 Kephal 时静默检查 GitHub Releases",
		"同时检测 GitHub Releases 中的 beta / rc",
		"直接解析当前项目的 GitHub Releases 接口",
	}
	allTexts := strings.Join(tt.Texts(), "\n")
	for _, forbidden := range removedDescriptions {
		if strings.Contains(allTexts, forbidden) {
			t.Fatalf("expected circled description %q to be removed from About page", forbidden)
		}
	}

	// Verify the real app icon in the Application card has exact 1:1 square bounds (46x46) — no 2:1 overflow.
	foundAppIcon := false
	for _, n := range tt.AccessAll() {
		if n.Role == ui.RoleImage && math.Abs(float64(n.Bounds.W-46)) < 1 && math.Abs(float64(n.Bounds.H-46)) < 1 {
			foundAppIcon = true
			break
		}
	}
	if !foundAppIcon {
		t.Fatal("expected square 46x46 real Kephal app icon in About page Application card")
	}

	if _, ok := tt.Find("取消"); !ok {
		t.Fatal("expected Cancel button while downloading")
	}
	if !tt.HasText("88.0 MB / 200.0 MB · 44%") {
		t.Fatal("expected live byte/percent progress readout while downloading")
	}

	// Save light screenshot of the clean About page in available state.
	s.updater.state.Job = domain.AppUpdateJob{Status: "idle"}
	s.bumpUpdater()
	tt.Frame()
	if _, ok := tt.Find("下载并安装 v0.2.0"); !ok {
		t.Fatal("expected primary download button when update asset is available")
	}
	if !tt.HasText("Kephal v0.2.0") || !tt.HasText("github.com/Viking602/Kephal") {
		t.Fatal("expected parsed GitHub release title and repo source rendered")
	}
	saveShot("about-available-light.png")

	// 4. Toggle automatic check preference and verify runtimeSettings updates cleanly.
	s.writes = nil // local toggle path without RPC roundtrip
	if err := tt.Click("启动时自动检查更新"); err != nil {
		t.Fatalf("click auto-check toggle: %v", err)
	}
	tt.Frame()
	if s.runtimeSettings.Updater.IsAutoCheckEnabled() {
		t.Fatal("expected auto-check switch to toggle DisableAutoCheck=true")
	}

	// Switch to dark mode for visual check of downloading & ready states.
	s.updater.state.Job = downloadingState.Job
	s.bumpUpdater()
	s.setAppearancePref("dark")
	tt.Frame()
	saveShot("about-downloading-dark.png")

	// 5. Ready-to-restart state shows primary Restart CTA in About AND in home topbar.
	s.updater.state.Job = domain.AppUpdateJob{
		ID:            "update-1",
		Status:        "ready_to_restart",
		TargetVersion: "0.2.0",
		AssetName:     "Kephal-darwin-arm64.dmg",
		InstalledPath: "/Applications/Kephal.app",
		CanRestart:    true,
		Progress:      1,
	}
	s.bumpUpdater()
	tt.Frame()
	if _, ok := tt.Find("重启并应用"); !ok {
		t.Fatal("expected Restart to apply button when ready_to_restart")
	}
	saveShot("about-ready-dark.png")

	// Close Settings and verify topbar quick-upgrade pill switches to '重启升级'.
	s.setSettingsOpen(false)
	tt.Frame()
	if _, ok := tt.Find("重启升级"); !ok {
		t.Fatalf("expected topbar quick-upgrade pill '重启升级' when ready_to_restart; texts=%v", tt.Texts())
	}
	saveShot("home-topbar-ready-dark.png")
}
