package ui

import (
	"context"
	"encoding/json"
	"image"
	"image/color"
	"image/png"
	"os"
	"path/filepath"
	"slices"
	"sync"
	"testing"
	"time"

	"github.com/egoist/mygo/ui"

	"kephal/internal/app"
	"kephal/internal/browser"
	"kephal/internal/ipc"
)

// newTesterWithPost lets tests apply fixture updates in the mounted window on the next frame.
func newTesterWithPost(view func(), width, height float32) (*ui.Tester, func(func())) {
	var post func(func())
	tester := ui.NewTester(func() {
		post = ui.Current().Post
		view()
	}, width, height)
	return tester, post
}

func saveOptionalBrowserShot(t *testing.T, tester *ui.Tester, name string) {
	t.Helper()
	dir := os.Getenv("KEPHAL_BROWSER_SHOT_DIR")
	if dir == "" {
		return
	}
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatalf("mkdir shot dir: %v", err)
	}
	img := tester.Image()
	if img == nil {
		t.Fatalf("tester.Image() returned nil for %s", name)
	}
	f, err := os.Create(filepath.Join(dir, name))
	if err != nil {
		t.Fatalf("create shot %s: %v", name, err)
	}
	defer f.Close()
	if err := png.Encode(f, img); err != nil {
		t.Fatalf("encode shot %s: %v", name, err)
	}
}

func TestBrowserWorkspaceRestoresAfterSwitchingSessions(t *testing.T) {
	s := demoDesktop()
	s.browserSurface = newBrowserSurfaceHub()
	s.prefs.ShowChecks = false
	s.prefs.ReduceMotion = true
	first, second := s.snapshot.Threads[0], s.snapshot.Threads[1]
	s.selectThread(first)
	firstBrowser := &s.panel(first.ID).browser
	firstBrowser.loaded, firstBrowser.lastThreadID = true, first.ID
	firstBrowser.tabs = []browser.TabRecord{
		{Snapshot: browser.TabSnapshot{TabID: 11, URL: "https://example.com/first", Zoom: 1}},
		{Snapshot: browser.TabSnapshot{TabID: 12, URL: "https://example.com/game", Zoom: 0.5}},
	}
	firstBrowser.activeTabID = 12
	s.openWorkspacePage(wsPageBrowser)
	s.setShowWorkspace(true)
	s.setWsExpanded(true)
	view, post := newTesterWithPost(s.view, 1440, 900)
	view.Frame()
	if s.browserVisibleTab != 12 {
		t.Fatalf("expected game tab before switching, got %d", s.browserVisibleTab)
	}
	post(func() { s.setSidebarHidden(true) })
	view.Frame()
	if s.browserVisibleTab != 12 {
		t.Fatalf("hiding the sidebar hid the game tab, got %d", s.browserVisibleTab)
	}

	post(func() {
		s.setSettled(first.ID, true)
		s.selectThread(second)
	})
	view.Frame()
	if s.prefs.ShowWorkspace || s.browserVisibleTab != 0 {
		t.Fatal("the first session's browser pane carried over to an unopened session")
	}

	post(func() {
		secondPanel := s.panel(second.ID)
		secondBrowser := &secondPanel.browser
		secondBrowser.loaded, secondBrowser.lastThreadID = true, second.ID
		secondBrowser.tabs = []browser.TabRecord{
			{Snapshot: browser.TabSnapshot{TabID: 21, URL: "https://example.com/second", Zoom: 1}},
		}
		secondBrowser.activeTabID = 21
		secondPanel.bumpBrowser()
		s.openWorkspacePage(wsPageBrowser)
		s.setShowWorkspace(true)
	})
	view.Frame()

	post(func() { s.selectThread(first) })
	view.Frame()
	if !s.prefs.ShowWorkspace || !s.wsExpanded || s.page != wsPageBrowser || s.browserVisibleTab != 12 {
		t.Fatalf("expected the first session's expanded browser and game tab, got open=%v expanded=%v page=%d tab=%d",
			s.prefs.ShowWorkspace, s.wsExpanded, s.page, s.browserVisibleTab)
	}
	if len(firstBrowser.tabs) != 2 || firstBrowser.tabs[1].Snapshot.Zoom != 0.5 {
		t.Fatalf("the first session lost its browser tabs or zoom: %+v", firstBrowser.tabs)
	}

	post(func() {
		s.toggleWorkspacePanel()
		s.selectThread(second)
	})
	view.Frame()
	if !s.prefs.ShowWorkspace || s.wsExpanded || s.browserVisibleTab != 21 {
		t.Fatalf("expected the second session's own browser layout, got open=%v expanded=%v tab=%d",
			s.prefs.ShowWorkspace, s.wsExpanded, s.browserVisibleTab)
	}
	post(func() {
		s.openNew()
		s.selectThread(second)
	})
	view.Frame()
	if !s.prefs.ShowWorkspace || s.browserVisibleTab != 21 {
		t.Fatal("returning from the new-session composer lost the browser pane")
	}
	post(func() { s.selectThread(first) })
	view.Frame()
	if s.prefs.ShowWorkspace || len(firstBrowser.tabs) != 2 {
		t.Fatal("a manually hidden browser pane must stay hidden with its tabs retained")
	}
}

func TestBrowserReloadIconAnimatesOnlyWhileLoading(t *testing.T) {
	s := demoDesktop()
	s.prefs.ShowWorkspace = true
	s.prefs.ShowChecks = false
	s.snapshot.Runs = nil
	s.snapshot.Approvals = nil
	s.page = wsPageBrowser
	s.wsOpenTabs = []int{wsPageBrowser}
	pv := s.panel(s.selected)
	v := &pv.browser
	v.loaded, v.lastThreadID, v.activeTabID = true, s.selected, 10
	v.engine.Status = browser.EngineReady
	v.tabs = []browser.TabRecord{{Snapshot: browser.TabSnapshot{TabID: 10, URL: "https://www.google.com/", Title: "Google"}}}

	builds := 0
	tt, post := newTesterWithPost(func() {
		builds++
		s.view()
	}, 1440, 820)
	settleFrames(t, tt, 600*time.Millisecond)
	tab, ok := tt.AccessByRole(ui.RoleTab, "Google")
	if !ok {
		t.Fatal("Google workspace tab missing")
	}
	reload, ok := tt.AccessByRole(ui.RoleButton, s.tr("Reload"))
	if !ok {
		t.Fatal("reload button missing")
	}
	x, y := int(reload.Bounds.X), int(reload.Bounds.Y)
	iconDiff := func(a, b *image.RGBA) float64 {
		return avgRegionRGBDiff(a, b, x, y, x+28, y+28, 1)
	}
	loaded := tt.Image()
	post(func() {
		v.tabs[0].Snapshot.Loading = true
		pv.bumpBrowser()
	})
	tt.Frame()
	if stop, ok := tt.AccessByRole(ui.RoleButton, s.tr("Stop")); !ok || stop.Bounds != reload.Bounds {
		t.Fatal("loading must keep the stop action in the reload button's place")
	}
	first, startBuilds := tt.Image(), builds
	tt.Advance(210 * time.Millisecond)
	if diff := iconDiff(first, tt.Image()); diff < 0.5 {
		t.Fatalf("loading icon did not rotate (RGB difference %.2f)", diff)
	}
	if builds != startBuilds {
		t.Fatalf("loading icon rebuilt the view %d times", builds-startBuilds)
	}
	xTab, yTab := int(tab.Bounds.X), int(tab.Bounds.Y)
	if diff := avgRegionRGBDiff(loaded, tt.Image(), xTab, yTab, xTab+15, yTab+26, 1); diff > 0.1 {
		t.Fatalf("site icon changed while loading (RGB difference %.2f)", diff)
	}

	post(func() {
		v.tabs[0].Snapshot.Loading = false
		pv.bumpBrowser()
	})
	settleFrames(t, tt, 600*time.Millisecond)
	if diff := iconDiff(loaded, tt.Image()); diff > 0.1 || tt.FrameRequested() {
		t.Fatalf("expected restored reload icon and idle frames after loading (RGB difference %.2f)", diff)
	}

	post(func() {
		v.tabs[0].Snapshot.Loading = true
		pv.bumpBrowser()
		s.setReduceMotionPref(true)
	})
	settleFrames(t, tt, 200*time.Millisecond)
	if diff := iconDiff(loaded, tt.Image()); diff < 0.5 || tt.FrameRequested() {
		t.Fatalf("expected a static loading indicator under Reduce Motion (RGB difference %.2f)", diff)
	}
}

func TestBrowserFirstTabKeepsWorkspaceRevealPosition(t *testing.T) {
	s := demoDesktop()
	s.prefs.ShowWorkspace = true
	s.wsExpanded = true
	s.prefs.ShowChecks = false
	s.snapshot.Runs = nil
	s.snapshot.Approvals = nil
	s.page = wsPageLauncher
	s.wsOpenTabs = []int{wsPageFiles}
	pv := s.panel(s.selected)
	v := &pv.browser
	v.engine.Status = browser.EngineInstalled

	tt, post := newTesterWithPost(s.view, 1440, 820)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	settleFrames(t, tt, 600*time.Millisecond)
	post(func() { s.openWorkspacePage(wsPageBrowser) })
	tt.Frame()
	tt.Advance(100 * time.Millisecond)

	addressX := func() float32 {
		t.Helper()
		address, ok := tt.AccessByRole(ui.RoleTextField, s.tr("Address bar"))
		if !ok {
			t.Fatal("browser address bar is missing")
		}
		return address.Bounds.X
	}
	before := addressX()

	// The engine gives the visible New Tab placeholder its real ID while the
	// workspace pane is still entering.
	post(func() {
		v.engine.Status = browser.EngineReady
		v.tabs = []browser.TabRecord{{Snapshot: browser.TabSnapshot{TabID: 10, URL: "about:blank"}}}
		v.activeTabID = 10
		pv.bumpBrowser()
	})
	tt.Frame()
	after := addressX()
	tt.Advance(240 * time.Millisecond)
	end := addressX()
	if before >= end-0.5 && before <= end+0.5 {
		t.Fatalf("expected a workspace entry slide before the first tab arrived, got %.1f -> %.1f", before, end)
	}
	if after < min(before, end)-0.5 || after > max(before, end)+0.5 {
		t.Fatalf("first tab restarted the browser slide: before %.1f, after %.1f, settled %.1f", before, after, end)
	}

	// Selecting a different real tab still plays the workspace transition.
	post(func() {
		v.tabs = append(v.tabs, browser.TabRecord{Snapshot: browser.TabSnapshot{TabID: 11, URL: "about:blank"}})
		s.selectBrowserTab(s.selected, v, 11)
	})
	tt.Frame()
	if switched := addressX(); switched <= end+0.5 {
		t.Fatalf("expected a slide when selecting a different browser tab, got %.1f -> %.1f", end, switched)
	}
}

func TestBrowserSiteInformationAndClearControls(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	dir := t.TempDir()
	ln, err := ipc.Listen(dir)
	if err != nil {
		t.Fatal(err)
	}
	cleared := make(chan app.BrowserSiteParams, 1)
	go func() {
		_ = ipc.Serve(ctx, ln, func(_ context.Context, req ipc.Request) (any, error) {
			if req.Method == "browser.site_data" {
				return browser.SiteData{CookieCount: 4, Permissions: map[browser.PermissionKind]bool{browser.PermCamera: false}}, nil
			}
			if req.Method == "browser.clear_site_data" {
				var args app.BrowserSiteParams
				if err := json.Unmarshal(req.Params, &args); err != nil {
					return nil, err
				}
				cleared <- args
			}
			return true, nil
		})
	}()

	s := demoDesktop()
	s.ctx, s.client = ctx, ipc.Client{DataDir: dir}
	s.prefs.ShowWorkspace, s.prefs.ShowChecks, s.prefs.ReduceMotion = true, false, true
	s.page, s.wsOpenTabs = wsPageBrowser, []int{wsPageBrowser}
	pv := s.panel(s.selected)
	v := &pv.browser
	v.loaded, v.lastThreadID, v.activeTabID = true, s.selected, 10
	v.engine.Status = browser.EngineReady
	v.tabs = []browser.TabRecord{{Snapshot: browser.TabSnapshot{TabID: 10, URL: "https://example.com/path", Title: "Example"}}}
	posts := make(chan func(), 2)
	v.postOverride = func(fn func()) { posts <- fn }
	tt, post := newTesterWithPost(s.view, 1440, 850)
	settleFrames(t, tt, 300*time.Millisecond)
	mustClick(t, tt, s.tr("Site information"))
	if !tt.HasText("example.com") || !tt.HasText(s.tr("HTTPS connection")) {
		t.Fatal("expected popover anchored to the site button")
	}
	mustClick(t, tt, s.tr("Site settings"))
	awaitPost := func() {
		t.Helper()
		select {
		case fn := <-posts:
			post(fn)
			tt.Frame()
		case <-time.After(3 * time.Second):
			t.Fatal("site data request did not complete")
		}
	}
	awaitPost()
	if !tt.HasText("正在使用 4 个 Cookie") || !tt.HasText("摄像头 · 已阻止") {
		t.Fatalf("site details did not display cookie count and saved permission: %v", tt.Texts())
	}
	mustClick(t, tt, s.tr("Clear offline cache"))
	if !tt.HasText(s.tr("Clear this site's offline cache?")) {
		t.Fatal("clearing site data should ask for confirmation")
	}
	saveOptionalBrowserShot(t, tt, "site-clear-confirm.png")
	mustClick(t, tt, s.tr("Confirm clear"))
	awaitPost()
	select {
	case args := <-cleared:
		if args.TabID != 10 || args.Origin != "https://example.com" || args.Kind != browser.SiteCache {
			t.Fatalf("unexpected site data request: %+v", args)
		}
	default:
		t.Fatal("site data clear did not reach backend")
	}
	post(func() {
		v.tabs[0].Snapshot.URL = "http://other.example/"
		pv.bumpBrowser()
	})
	tt.Frame()
	if v.site.open {
		t.Fatal("site popover stayed open after navigating to another origin")
	}
	mustClick(t, tt, s.tr("Site information"))
	if !tt.HasText(s.tr("Connection is not encrypted")) {
		t.Fatal("HTTP page must report an unencrypted connection")
	}
	saveOptionalBrowserShot(t, tt, "site-information.png")
}

func TestBrowserLibraryEmptyResultsAndReturnToPage(t *testing.T) {
	for _, appearance := range []string{"light", "dark"} {
		t.Run(appearance, func(t *testing.T) {
			s := demoDesktop()
			s.prefs.Theme, s.prefs.Appearance = "spring-missive", appearance
			s.prefs.Language, s.prefs.ReduceMotion, s.prefs.ShowWorkspace = "zh-Hans", true, true
			s.page, s.wsOpenTabs, s.wsExpanded = wsPageBrowser, []int{wsPageBrowser}, true
			s.browserSurface = newBrowserSurfaceHub()
			pv := s.panel(s.selected)
			v := &pv.browser
			v.loaded, v.lastThreadID, v.activeTabID = true, s.selected, 10
			v.engine.Status = browser.EngineReady
			v.tabs = []browser.TabRecord{{Snapshot: browser.TabSnapshot{TabID: 10, URL: "https://example.com", Title: "Example"}}}
			v.library.page = "downloads"

			tt, post := newTesterWithPost(s.view, 1380, 880)
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
			settleFrames(t, tt, 400*time.Millisecond)
			if !tt.HasText(s.tr("No downloads yet")) {
				t.Fatal("the download pane should explain the empty state")
			}
			saveOptionalBrowserShot(t, tt, "downloads-empty-"+appearance+".png")

			post(func() {
				v.library.downloads = []browser.DownloadFile{
					{ID: "1", Name: "workspace-export.zip", State: browser.DownloadPending, Bytes: 400000, Total: 800000},
					{ID: "2", Name: "reference.pdf", State: browser.DownloadCompleted, Bytes: 120000, Path: "reference.pdf"},
				}
				pv.bumpBrowser()
			})
			tt.Frame()
			if !tt.HasText("workspace-export.zip") || !tt.HasText("reference.pdf") {
				t.Fatal("the download pane did not render the live transfers")
			}
			saveOptionalBrowserShot(t, tt, "downloads-active-"+appearance+".png")

			post(func() { v.setLibraryQuery("no such download") })
			tt.Frame()
			if !tt.HasText(s.tr("No matching results")) {
				t.Fatal("a search with no results should have a clear empty state")
			}
			mustClick(t, tt, s.tr("Clear search"))
			if v.library.query != "" || !tt.HasText("reference.pdf") {
				t.Fatal("clearing the filter should restore the download list")
			}
			tt.Key(0, ui.KeyEscape)
			if v.library.page != "" || !s.wsExpanded || v.activeTabID != 10 {
				t.Fatal("Escape should close the list and return to the page in the expanded workspace")
			}
		})
	}
}

func TestBrowserPageContextMenuKeyboardAndViewportEdges(t *testing.T) {
	s := demoDesktop()
	s.prefs.Theme, s.prefs.Appearance = "spring-missive", "light"
	s.prefs.Language, s.prefs.ReduceMotion, s.prefs.ShowWorkspace = "zh-Hans", true, true
	s.browserSurface = newBrowserSurfaceHub()
	s.page, s.wsOpenTabs = wsPageBrowser, []int{wsPageBrowser}
	pv := s.panel(s.selected)
	v := &pv.browser
	v.loaded, v.lastThreadID, v.activeTabID = true, s.selected, 10
	v.engine = browser.ConnectInfo{Status: browser.EngineReady, CEF: true}
	v.tabs = []browser.TabRecord{{Snapshot: browser.TabSnapshot{
		TabID: 10, URL: "https://example.com", Title: "Example", CanGoBack: true,
	}}}

	tt, post := newTesterWithPost(s.view, 1180, 760)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	settleFrames(t, tt, 400*time.Millisecond)
	viewport := s.browserSurface.surfaceRect
	open := func(menu browser.PageContextMenu) {
		t.Helper()
		menu.X, menu.Y = int32(viewport.W-2), int32(viewport.H-2)
		post(func() {
			v.tabs[0].ContextMenu = &menu
			pv.bumpBrowser()
		})
		tt.Frame()
		if node, ok := tt.AccessByRole(ui.RoleMenu, s.tr("Page menu")); !ok ||
			node.Bounds.W == 0 || node.Bounds.H == 0 ||
			node.Bounds.X < viewport.X || node.Bounds.Y < viewport.Y ||
			node.Bounds.X+node.Bounds.W > viewport.X+viewport.W ||
			node.Bounds.Y+node.Bounds.H > viewport.Y+viewport.H {
			t.Fatalf("the page menu should stay inside the viewport near its lower-right edge: menu=%+v viewport=%+v", node.Bounds, viewport)
		}
	}
	open(browser.PageContextMenu{ID: 1})
	for _, label := range []string{"Back", "Forward", "Reload", "Print page", "Inspect element"} {
		if !tt.HasText(s.tr(label)) {
			t.Fatalf("the page menu is missing %q", label)
		}
	}
	saveOptionalBrowserShot(t, tt, "context-menu-page-light.png")
	reload := s.tr("Reload")
	reloadBefore, ok := tt.Find(reload)
	if !ok {
		t.Fatalf("the page menu is missing %q", reload)
	}
	tt.Key(0, ui.KeyHome)
	tt.Key(0, ui.KeyDown)
	tt.Advance(220 * time.Millisecond)
	if reloadAfter, ok := tt.Find(reload); !ok || reloadAfter != reloadBefore {
		t.Fatalf("highlight changed the Reload label bounds: %v -> %v", reloadBefore, reloadAfter)
	}
	saveOptionalBrowserShot(t, tt, "context-menu-page-light-highlighted.png")
	tt.Key(0, ui.KeyEscape)
	if v.contextMenu(v.tabs[0]) != nil {
		t.Fatal("Escape did not close the page menu")
	}

	open(browser.PageContextMenu{ID: 2, Link: "https://example.com/docs"})
	tt.Key(0, ui.KeyHome)
	tt.Key(0, ui.KeyDown)
	tt.Key(0, ui.KeyEnter)
	if v.contextMenu(v.tabs[0]) != nil || tt.Clipboard() != "https://example.com/docs" {
		t.Fatal("the arrow keys and Enter should choose Copy link and close the menu")
	}

	post(func() { s.setAppearancePref("dark") })
	settleFrames(t, tt, 400*time.Millisecond)
	flags := uint32(1<<0 | 1<<3 | 1<<6) // undo, copy, select all
	open(browser.PageContextMenu{ID: 3, Edit: true, EditFlags: &flags, Text: "Selected text"})
	for label, disabled := range map[string]bool{"Undo": false, "Redo": true, "Cut": true, "Copy": false, "Paste": true, "Select all": false} {
		item, ok := tt.AccessByRole(ui.RoleMenuItem, s.tr(label))
		if !ok || item.Disabled != disabled {
			t.Fatalf("edit state for %q: found=%v disabled=%v, want disabled=%v", label, ok, item.Disabled, disabled)
		}
	}
	saveOptionalBrowserShot(t, tt, "context-menu-edit-dark.png")
}

func TestInteractiveBrowserChromeLayoutAndNoChecks(t *testing.T) {
	s := demoDesktop()
	s.prefs.Language = "en"
	s.prefs.ShowWorkspace = true
	s.page = wsPageBrowser
	s.wsOpenTabs = []int{wsPageBrowser}
	s.browserSurface = newBrowserSurfaceHub()

	th, ok := s.current()
	if !ok {
		t.Fatal("expected demo thread")
	}
	pv := s.panel(th.ID)
	pv.browser.loaded = true
	pv.browser.lastThreadID = th.ID
	pv.browser.engine = browser.ConnectInfo{
		Status: browser.EngineNotInstalled,
	}

	tester, post := newTesterWithPost(s.view, 1360, 860)
	tester.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	settleFrames(t, tester, 600*time.Millisecond)

	// 1. Setup card renders without the deleted Web Checks button or mode toggle
	if !tester.HasText("Built-in Browser") || !tester.HasText("Install Browser Component") {
		t.Fatalf("expected built-in browser fallback card, visible: %v", tester.Texts())
	}
	for _, forbidden := range []string{"Open Web Checks", "Browser check", "Run browser check", "Checks"} {
		if tester.HasText(forbidden) {
			t.Fatalf("expected removed checks UI %q to be absent, visible: %v", forbidden, tester.Texts())
		}
	}

	// 1b. Downloading state renders live MB progress cleanly
	post(func() {
		pv.browser.engine.Status = browser.EngineDownloading
		pv.browser.engine.Install = browser.InstallState{
			Status:          browser.EngineDownloading,
			DownloadedBytes: 50 * 1024 * 1024,
			TotalBytes:      200 * 1024 * 1024,
		}
		pv.bumpBrowser()
	})
	settleFrames(t, tester, 400*time.Millisecond)
	if !tester.HasText("Preparing browser component…") {
		t.Fatalf("expected preparing progress label, visible: %v", tester.Texts())
	}
	saveOptionalBrowserShot(t, tester, "06_setup_downloading.png")

	// 2. The empty browser page uses the workspace strip above its address bar.
	post(func() {
		s.setAppearancePref("light")
		pv.browser.engine.Status = browser.EngineInstalled
		pv.bumpBrowser()
	})
	settleFrames(t, tester, 400*time.Millisecond)
	for _, want := range []string{"New Tab", ":3000", ":5173", ":8080", "Google", "GitHub"} {
		if !tester.HasText(want) {
			t.Fatalf("expected %q on Chrome New Tab Page, visible: %v", want, tester.Texts())
		}
	}
	for _, forbidden := range []string{"Checks", "Browser check", "Open Web Checks", "Run browser check"} {
		if tester.HasText(forbidden) {
			t.Fatalf("expected %q removed from browser chrome, visible: %v", forbidden, tester.Texts())
		}
	}
	if _, ok := tester.AccessNamed("Browse"); ok {
		t.Fatalf("expected Browse mode toggle button to be removed")
	}
	tabRect, okTab := tester.Find("New Tab")
	addrInfo, okAddr := tester.AccessByRole(ui.RoleTextField, "Address bar")
	if !okTab || !okAddr {
		t.Fatalf("expected New Tab (ok=%v) and Address bar (ok=%v) in Chrome layout", okTab, okAddr)
	}
	if gap := addrInfo.Bounds.Y - tabRect.Y; gap <= 0 || gap > 54 {
		t.Fatalf("expected a single tab row directly above the address bar, gap=%.1f", gap)
	}
	saveOptionalBrowserShot(t, tester, "01_ntp_light.png")

	newTabAddress := addrInfo.Bounds
	post(func() {
		pv.browser.engine.Status = browser.EngineReady
		pv.browser.activeTabID = 10
		pv.browser.tabs = []browser.TabRecord{{Snapshot: browser.TabSnapshot{TabID: 10, URL: "https://github.com/", Title: "GitHub"}}}
		pv.bumpBrowser()
	})
	tester.Frame()
	if address, ok := tester.AccessByRole(ui.RoleTextField, "Address bar"); !ok || address.Bounds != newTabAddress {
		t.Fatalf("address bar moved when the new tab navigated: before %+v, after %+v", newTabAddress, address.Bounds)
	}
	saveOptionalBrowserShot(t, tester, "toolbar_light.png")

	// 3. Active multi-tab browsing with Omnibox, floating Find overlay, 3-dot Menu, and live SHM bitmap
	tabs := []browser.TabRecord{
		{
			Snapshot: browser.TabSnapshot{
				TabID:       10,
				URL:         "https://github.com/google/kephal",
				Title:       "Dev Dashboard",
				CanGoBack:   true,
				Loading:     true,
				Zoom:        1.25,
				Cursor:      browser.CursorPointer,
				AgentDriven: true,
			},
			Residency:  browser.ResidencyState{Phase: browser.PhaseActive},
			FindActive: 2,
			FindCount:  5,
		},
		{
			Snapshot: browser.TabSnapshot{
				TabID: 11,
				URL:   "http://127.0.0.1:3000/preview",
				Title: "Local Preview",
			},
			Residency: browser.ResidencyState{Phase: browser.PhaseActive},
		},
		{
			Snapshot: browser.TabSnapshot{
				TabID:   12,
				URL:     "about:blank",
				Title:   "New Tab",
				Loading: true, // Regression: about:blank reporting Loading=true must still render NTP, not blank white
				Context: browser.ContextKind{Kind: "private"},
			},
			Residency: browser.ResidencyState{Phase: browser.PhaseActive},
		},
	}

	// Seed a clean webpage-like surface bitmap for tab 10
	img := image.NewRGBA(image.Rect(0, 0, 64, 64))
	for y := 0; y < 64; y++ {
		for x := 0; x < 64; x++ {
			if y < 10 {
				img.SetRGBA(x, y, color.RGBA{R: 24, G: 28, B: 38, A: 255})
			} else {
				img.SetRGBA(x, y, color.RGBA{R: 248, G: 250, B: 252, A: 255})
			}
		}
	}
	// Open floating Find bar
	post(func() {
		pv.browser.tabs = tabs
		s.browserSurface.updateBitmapMain(10, img)
		pv.browser.setFindOpen(true)
		pv.browser.setFindQuery("kephal")
		pv.bumpBrowser()
	})
	settleFrames(t, tester, 600*time.Millisecond)
	for _, want := range []string{"Dev Dashboard", "Local Preview", "125%", "2 / 5"} {
		if !tester.HasText(want) {
			t.Fatalf("expected %q visible in Chrome browser UI, got: %v", want, tester.Texts())
		}
	}
	activeTabRect, okAct := tester.Find("Dev Dashboard")
	addrInfo, okAddr = tester.AccessByRole(ui.RoleTextField, "Address bar")
	findRect, okFind := tester.Find("2 / 5")
	if !okAct || !okAddr || !okFind {
		t.Fatalf("expected active tab (ok=%v), address bar (ok=%v), and floating find (ok=%v)", okAct, okAddr, okFind)
	}
	if activeTabRect.Y >= addrInfo.Bounds.Y {
		t.Fatalf("expected Chrome tab strip (y=%.1f) ABOVE Omnibox toolbar (y=%.1f)", activeTabRect.Y, addrInfo.Bounds.Y)
	}
	if findRect.Y <= addrInfo.Bounds.Y {
		t.Fatalf("expected floating Find bar (y=%.1f) BELOW toolbar (y=%.1f)", findRect.Y, addrInfo.Bounds.Y)
	}
	saveOptionalBrowserShot(t, tester, "02_tabs_find_light.png")

	mustClick(t, tester, "Local Preview")
	settleFrames(t, tester, 300*time.Millisecond)
	if pv.browser.activeTabID != 11 || pv.browser.addressDraft != pv.browser.tabs[1].Snapshot.URL {
		t.Fatalf("workspace browser tab did not select the matching page and URL")
	}
	mustClick(t, tester, "Dev Dashboard")
	settleFrames(t, tester, 300*time.Millisecond)

	// Open Chrome 3-dot Menu
	post(func() { pv.browser.setFindOpen(false) })
	tester.Frame()
	mustClick(t, tester, "More options")
	settleFrames(t, tester, 300*time.Millisecond)
	for _, want := range []string{"Zoom", "Find in page", "Copy link", "Open in external browser"} {
		if !tester.HasText(want) {
			t.Fatalf("expected %q in Chrome 3-dot menu, visible: %v", want, tester.Texts())
		}
	}
	saveOptionalBrowserShot(t, tester, "03_menu_light.png")

	// Close menu and verify contextual infobars (refusal, popup, JS dialog, permission)
	post(func() {
		pv.browser.setMenuOpen(false)
		pv.browser.tabs[0].Refusal = "blocked_scheme"
		pv.browser.tabs[0].BlockedPopup = "https://auth.example.com/login"
		pv.browser.tabs[0].PendingDialog = &browser.PageDialog{
			ID:      1,
			Kind:    browser.DialogConfirm,
			Origin:  "http://127.0.0.1:3000",
			Message: "Proceed with test?",
		}
		pv.browser.tabs[0].PendingPerm = &browser.PermissionPrompt{
			ID:     2,
			Origin: "http://127.0.0.1:3000",
			Kinds:  []browser.PermissionKind{browser.PermClipboardRead},
		}
		pv.browser.tabs[0].RevealedAt = time.Now().Add(-2 * time.Second)
		pv.bumpBrowser()
	})
	settleFrames(t, tester, 400*time.Millisecond)
	for _, want := range []string{"Proceed with test?", "Open in Tab", "Allow once"} {
		if !tester.HasText(want) {
			t.Fatalf("expected %q visible in context infobars, got: %v", want, tester.Texts())
		}
	}

	// 4. Dark mode snapshot (multi-tab + private New Tab Page)
	post(func() {
		pv.browser.tabs[0].Refusal = ""
		pv.browser.tabs[0].BlockedPopup = ""
		pv.browser.tabs[0].PendingDialog = nil
		pv.browser.tabs[0].PendingPerm = nil
		s.setAppearancePref("dark")
		pv.bumpBrowser()
	})
	settleFrames(t, tester, 400*time.Millisecond)
	saveOptionalBrowserShot(t, tester, "04_tabs_dark.png")

	post(func() { s.selectBrowserTab(th.ID, &pv.browser, 12) })
	settleFrames(t, tester, 400*time.Millisecond)
	if !tester.HasText("Private browsing") || !tester.HasText("Private") {
		t.Fatalf("expected Private browsing Chrome NTP on private about:blank tab, visible: %v", tester.Texts())
	}
	if _, hasStop := tester.AccessNamed("Stop"); hasStop {
		t.Fatalf("expected about:blank New Tab not to show stuck Stop/loading state")
	}
	saveOptionalBrowserShot(t, tester, "05_private_ntp_dark.png")
}

func TestBrowserSurfacePaintHiDPIAndAdaptiveResize(t *testing.T) {
	// 1. Native 1.5x HiDPI frame fills the full logical viewport edge-to-edge.
	src, dst, matched := computeBrowserSurfacePaint(866, 1508, 1.5, 577, 1005, 1.5)
	if !matched || src.W != 866 || src.H != 1508 || dst.W != 577 || dst.H != 1005 {
		t.Fatalf("1.5x HiDPI mismatch: matched=%v src=%+v dst=%+v", matched, src, dst)
	}

	// 2. Native 2.0x Retina frame fills the full logical viewport edge-to-edge.
	src, dst, matched = computeBrowserSurfacePaint(1154, 2010, 2.0, 577, 1005, 2.0)
	if !matched || src.W != 1154 || src.H != 2010 || dst.W != 577 || dst.H != 1005 {
		t.Fatalf("2.0x Retina mismatch: matched=%v src=%+v dst=%+v", matched, src, dst)
	}

	// 3. Legacy 1x CSS-pixel frame (frameScale=0) on a 1.5x monitor MUST NOT shrink to 66.7%.
	src, dst, matched = computeBrowserSurfacePaint(577, 1005, 0, 577, 1005, 1.5)
	if !matched || dst.W != 577 || dst.H != 1005 {
		t.Fatalf("1x fallback on 1.5x display should fill viewport, got matched=%v src=%+v dst=%+v", matched, src, dst)
	}

	// 4. 3.0x display receiving a 2.0x capped frame fills full viewport cleanly.
	src, dst, matched = computeBrowserSurfacePaint(1154, 2010, 2.0, 577, 1005, 3.0)
	if !matched || dst.W != 577 || dst.H != 1005 {
		t.Fatalf("2.0x frame on 3.0x display should fill viewport, got matched=%v src=%+v dst=%+v", matched, src, dst)
	}

	// 5. A stale frame covers the live viewport while still reporting the resize as pending.
	src, dst, matched = computeBrowserSurfacePaint(1120, 740, 1.0, 577, 1005, 1.5)
	if matched {
		t.Fatalf("expected stale 1120x740 frame on 577x1005 viewport to report matched=false")
	}
	if src.W != 1120 || src.H != 740 || dst.W != 577 || dst.H != 1005 {
		t.Fatalf("expected stale frame to fill the resized viewport, got src=%+v dst=%+v", src, dst)
	}

	// 6. browserSurfaceHub records live viewport geometry for openBrowserTab defaults.
	hub := newBrowserSurfaceHub()
	w, h, sc := hub.preferredViewport()
	if w != 960 || h != 640 || sc != 1 {
		t.Fatalf("unexpected default preferredViewport: %.0fx%.0f@%.2f", w, h, sc)
	}
	hub.recordViewport(577.4, 1004.8, 1.5)
	w, h, sc = hub.preferredViewport()
	if w != 577 || h != 1005 || sc != 1.5 {
		t.Fatalf("unexpected recorded preferredViewport: %.0fx%.0f@%.2f", w, h, sc)
	}

	// 7. Latest-wins coalescing & safe Go-heap buffer recycling: superseded pending
	//    frames recycle immediately; the displayed frame is NOT recycled until replaced.
	var queued []func()
	post := func(fn func()) bool {
		queued = append(queued, fn)
		return true
	}
	recycled := make([]int, 0, 3)
	mkImg := func(r uint8) *image.RGBA {
		im := image.NewRGBA(image.Rect(0, 0, 4, 4))
		im.SetRGBA(0, 0, color.RGBA{R: r, A: 255})
		return im
	}
	hub.enqueueFrame(7, 1.5, mkImg(1), func() { recycled = append(recycled, 1) }, post)
	hub.enqueueFrame(7, 1.5, mkImg(2), func() { recycled = append(recycled, 2) }, post)
	if len(queued) != 1 {
		t.Fatalf("expected coalesced single UI flush, got %d queued closures", len(queued))
	}
	if len(recycled) != 1 || recycled[0] != 1 {
		t.Fatalf("expected superseded frame 1 recycled immediately, got %v", recycled)
	}
	// Run UI flush: frame 2 becomes displayed and MUST NOT be recycled yet.
	queued[0]()
	queued = nil
	if len(recycled) != 1 {
		t.Fatalf("displayed frame 2 must stay alive until replaced, recycled=%v", recycled)
	}
	// A new frame is responsible for waking the viewport once the flush ends.
	hub.enqueueFrame(7, 1.5, mkImg(3), func() { recycled = append(recycled, 3) }, post)
	if len(queued) != 1 {
		t.Fatal("a new browser frame must wake the viewport")
	}
	queued[0]()
	queued = nil
	if len(recycled) != 2 || recycled[1] != 2 {
		t.Fatalf("expected previous displayed frame 2 recycled after update to 3, got %v", recycled)
	}
	if hub.flushQueued {
		t.Fatal("flushing a browser frame must not schedule a repaint loop")
	}
	hub.enqueueFrame(7, 1.5, mkImg(4), func() { recycled = append(recycled, 4) }, post)
	if len(queued) != 1 {
		t.Fatal("the next frame after an idle interval must wake up the viewport")
	}
	hub.dropTab(7)
	queued[0]()
	if len(recycled) != 4 || recycled[2] != 3 || recycled[3] != 4 {
		t.Fatalf("expected displayed and pending frames recycled on dropTab, got %v", recycled)
	}
	if hub.bitmap(7) != nil {
		t.Fatal("a queued flush must not restore a closed tab's frame")
	}
}

func TestBrowserSurfaceRecyclesTextureFromOldConnectionAndHiddenTab(t *testing.T) {
	hub := newBrowserSurfaceHub()
	hub.updateTextureFn = mockBrowserTextureUpdater
	hub.connectionVersion = 1
	hub.setVisibleTab(7)
	var flush func()
	post := func(fn func()) bool {
		flush = fn
		return true
	}
	released := 0
	frame := pendingSurfaceFrame{
		texture: browser.TextureFrame{Handle: 1},
		recycle: func() { released++ },
	}
	hub.enqueueSurfaceFrame(7, 1, frame, post)
	hub.connectionVersion++
	flush()
	if released != 1 || len(hub.textures) != 0 {
		t.Fatal("a texture queued before reconnect was displayed")
	}
	hub.enqueueSurfaceFrame(7, 2, frame, post)
	hub.setVisibleTab(8)
	flush()
	if released != 2 || len(hub.textures) != 0 {
		t.Fatal("a texture queued for the previous tab was displayed")
	}
}

func TestBrowserRefreshKeepsFaviconUpdateDuringStatusRequest(t *testing.T) {
	dir := t.TempDir()
	ln, err := ipc.Listen(dir)
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	defer ln.Close()

	const icon = "data:image/png;base64,site-icon"
	first := browser.TabSnapshot{TabID: 5, URL: "https://example.test/"}
	second := first
	second.Favicon = icon
	replies := make(chan browser.TabSnapshot, 2)
	replies <- first
	replies <- second
	go func() {
		_ = ipc.Serve(ctx, ln, func(ctx context.Context, _ ipc.Request) (any, error) {
			select {
			case snap := <-replies:
				return app.BrowserStateResponse{
					Engine: browser.ConnectInfo{Status: browser.EngineReady},
					Tabs:   []browser.TabRecord{{Snapshot: snap}},
				}, nil
			case <-ctx.Done():
				return nil, ctx.Err()
			}
		})
	}()

	s := demoDesktop()
	s.ctx, s.connected, s.client = ctx, true, ipc.Client{DataDir: dir}
	posted := make(chan func(), 2)
	v := &browserView{postOverride: func(fn func()) { posted <- fn }}
	reply := func() func() {
		t.Helper()
		select {
		case fn := <-posted:
			return fn
		case <-time.After(3 * time.Second):
			t.Fatal("timed out waiting for browser status")
			return nil
		}
	}
	s.refreshBrowserState("thread", v)
	applyOldStatus := reply()
	s.refreshBrowserState("thread", v)
	applyOldStatus()
	reply()()
	if got := v.tabs[0].Snapshot.Favicon; got != icon {
		t.Fatalf("favicon update was dropped, got %q", got)
	}
}

func TestBrowserPlusOnDefaultPlaceholderCreatesSecondTab(t *testing.T) {
	dir := t.TempDir()
	ln, err := ipc.Listen(dir)
	if err != nil {
		t.Fatalf("ipc.Listen: %v", err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	var mu sync.Mutex
	var openCalls []app.BrowserOpenParams
	var tabs []browser.TabRecord
	var nextID uint64 = 1

	go func() {
		_ = ipc.Serve(ctx, ln, func(_ context.Context, req ipc.Request) (any, error) {
			switch req.Method {
			case "browser.open":
				var p app.BrowserOpenParams
				_ = json.Unmarshal(req.Params, &p)
				mu.Lock()
				id := nextID
				nextID++
				openCalls = append(openCalls, p)
				rec := browser.TabRecord{
					ThreadID: p.ThreadID,
					Snapshot: browser.TabSnapshot{
						TabID:   id,
						URL:     p.URL,
						Title:   "New tab",
						Loading: false,
						Zoom:    1,
					},
					Residency: browser.ResidencyState{Phase: browser.PhaseActive},
				}
				if p.Private {
					rec.Snapshot.Context = browser.ContextKind{Kind: "private"}
				}
				tabs = append(tabs, rec)
				mu.Unlock()
				return rec, nil
			case "browser.status":
				mu.Lock()
				cp := append([]browser.TabRecord(nil), tabs...)
				mu.Unlock()
				return app.BrowserStateResponse{
					Engine: browser.ConnectInfo{Status: browser.EngineReady},
					Tabs:   cp,
				}, nil
			case "browser.close":
				var p app.BrowserTabIDParams
				_ = json.Unmarshal(req.Params, &p)
				mu.Lock()
				tabs = slices.DeleteFunc(tabs, func(tab browser.TabRecord) bool { return tab.Snapshot.TabID == p.TabID })
				mu.Unlock()
				return nil, nil
			default:
				return map[string]any{"ok": true}, nil
			}
		})
	}()

	s := demoDesktop()
	s.ctx = ctx
	s.connected = true
	s.client = ipc.Client{DataDir: dir}
	s.browserSurface = newBrowserSurfaceHub()
	s.page = wsPageBrowser
	s.wsOpenTabs = []int{wsPageBrowser}
	// Closing tabs persists the workspace layout from a writer goroutine that
	// flushes layout.json into dir when ctx ends; join it before TempDir cleanup.
	defer func() {
		cancel()
		if s.layoutDone != nil {
			<-s.layoutDone
		}
	}()
	posted := make(chan func(), 32)
	th, ok := s.current()
	if !ok {
		t.Fatal("expected demo thread")
	}
	v := &s.panel(th.ID).browser
	v.postOverride = func(fn func()) { posted <- fn }
	v.loaded = true
	v.lastThreadID = th.ID
	v.engine = browser.ConnectInfo{Status: browser.EngineReady}
	drain := func(wantTabs int) {
		t.Helper()
		deadline := time.After(3 * time.Second)
		for {
			select {
			case fn := <-posted:
				fn()
			case <-deadline:
				t.Fatalf("timed out waiting for %d tabs", wantTabs)
			}
			mu.Lock()
			got := len(tabs)
			mu.Unlock()
			if got == wantTabs {
				for i := 0; i < 4; i++ {
					select {
					case fn := <-posted:
						fn()
					case <-time.After(30 * time.Millisecond):
						return
					}
				}
				return
			}
		}
	}

	// 1. Clicking "+" while showing the default 0-tab placeholder creates Tab 1 (default) + Tab 2 (focused).
	s.openBrowserNewTab(th.ID, v, false)
	drain(2)

	mu.Lock()
	if len(openCalls) != 2 {
		mu.Unlock()
		t.Fatalf("expected 2 browser.open calls on first + from placeholder, got %d", len(openCalls))
	}
	if openCalls[0].Focused || !openCalls[1].Focused {
		mu.Unlock()
		t.Fatalf("expected first tab unfocused and second tab focused, got %+v", openCalls)
	}
	mu.Unlock()
	if len(v.tabs) != 2 || v.activeTabID != 2 {
		t.Fatalf("expected 2 tabs with activeTabID=2, got len=%d active=%d", len(v.tabs), v.activeTabID)
	}
	s.workspaceTabKeys(v)
	s.wsOpenTabs = append(s.wsOpenTabs, wsPageTerminal)
	s.workspaceTabKeys(v)

	// 2. Clicking "+" again with 2 real tabs opens exactly 1 more tab (Tab 3, focused).
	s.openBrowserNewTab(th.ID, v, true)
	drain(3)
	mu.Lock()
	totalCalls := len(openCalls)
	lastCall := openCalls[len(openCalls)-1]
	mu.Unlock()
	if totalCalls != 3 || !lastCall.Private || !lastCall.Focused {
		t.Fatalf("expected 3rd open call (private+focused), got total=%d last=%+v", totalCalls, lastCall)
	}
	if len(v.tabs) != 3 || v.activeTabID != 3 {
		t.Fatalf("expected 3 tabs with activeTabID=3, got len=%d active=%d", len(v.tabs), v.activeTabID)
	}
	wantOrder := []workspaceTabKey{
		{page: wsPageBrowser, browserID: 1},
		{page: wsPageBrowser, browserID: 2},
		{page: wsPageTerminal},
		{page: wsPageBrowser, browserID: 3},
	}
	if got := s.workspaceTabKeys(v); !slices.Equal(got, wantOrder) {
		t.Fatalf("browser pages and terminal did not share workspace order: %v", got)
	}
	s.closeBrowserTab(th.ID, v, 3)
	drain(2)
	if s.page != wsPageTerminal || !slices.Equal(s.workspaceTabKeys(v), wantOrder[:3]) {
		t.Fatal("closing the active browser page should select its neighboring terminal")
	}
	s.closeBrowserTab(th.ID, v, 2)
	drain(1)
	s.closeBrowserTab(th.ID, v, 1)
	drain(0)
	if s.page != wsPageTerminal || !slices.Equal(s.workspaceTabKeys(v), wantOrder[2:3]) {
		t.Fatal("closing the last browser page should remove its workspace slot")
	}
}

func TestBrowserSurfaceZeroRebuildRepaintBurstAndCursor(t *testing.T) {
	hub := newBrowserSurfaceHub()
	hub.setVisibleTab(7)

	var queued []func()
	post := func(fn func()) bool {
		queued = append(queued, fn)
		return true
	}
	mkImg := func(r uint8, w, h int) *image.RGBA {
		im := image.NewRGBA(image.Rect(0, 0, w, h))
		im.SetRGBA(0, 0, color.RGBA{R: r, A: 255})
		return im
	}

	// Cursor updates deduplicate repeats and ignore non-visible tabs.
	if !hub.setCursor(7, browser.CursorPointer) {
		t.Fatal("expected first cursor change on visible tab to report visible=true")
	}
	if hub.setCursor(7, browser.CursorPointer) {
		t.Fatal("expected duplicate cursor update to return false")
	}
	if hub.setCursor(8, browser.CursorText) {
		t.Fatal("expected cursor update on hidden tab to return false")
	}
	if got := hub.cursorFor(7, browser.CursorDefault); got != browser.CursorPointer {
		t.Fatalf("expected CursorPointer, got %v", got)
	}
	if got := hub.cursorFor(8, browser.CursorDefault); got != browser.CursorText {
		t.Fatalf("expected cached CursorText for tab 8, got %v", got)
	}

	// Initial frame wakes via postSafe because Draw has not armed repaint yet.
	recycled := make([]int, 0, 4)
	hub.enqueueFrame(7, 1.5, mkImg(1, 10, 10), func() { recycled = append(recycled, 1) }, post)
	if len(queued) != 1 {
		t.Fatalf("expected initial frame to schedule wake, got %d", len(queued))
	}
	queued[0]()
	queued = nil

	// Simulate box.Draw running: arms zero-rebuild repaint window.
	keepAnimating, needRebuild := hub.drainForDraw(7)
	if !keepAnimating || needRebuild {
		t.Fatalf("expected armed animation without rebuild, got keep=%v rebuild=%v", keepAnimating, needRebuild)
	}

	// Frames arriving during active burst must NOT invoke postSafe (zero s.view rebuild).
	hub.enqueueFrame(7, 1.5, mkImg(2, 10, 10), func() { recycled = append(recycled, 2) }, post)
	if len(queued) != 0 {
		t.Fatalf("expected zero postSafe wakeups while repaintParts is armed, got %d", len(queued))
	}
	keepAnimating, needRebuild = hub.drainForDraw(7)
	if !keepAnimating || needRebuild {
		t.Fatalf("expected second burst frame applied in-place, got keep=%v rebuild=%v", keepAnimating, needRebuild)
	}
	if len(recycled) != 1 || recycled[0] != 1 {
		t.Fatalf("expected frame 1 recycled after frame 2 drawn, got %v", recycled)
	}

	// When the burst window expires, drainForDraw disarms animation so idle costs 0 CPU/GPU.
	hub.mu.Lock()
	hub.repaintUntil = time.Now().Add(-time.Millisecond)
	hub.mu.Unlock()
	keepAnimating, _ = hub.drainForDraw(7)
	if keepAnimating || hub.repaintArmed {
		t.Fatal("expected repaintArmed to settle false once idle burst window expires")
	}

	// Next frame after idle wakes via postSafe again.
	hub.enqueueFrame(7, 1.5, mkImg(3, 10, 10), func() { recycled = append(recycled, 3) }, post)
	if len(queued) != 1 {
		t.Fatalf("expected post-idle frame to schedule wakeup, got %d", len(queued))
	}
}

func TestBrowserSurfaceQueuesTextureFramesDuringRepaintBurst(t *testing.T) {
	oldDepth := browserFrameQueueDepth
	browserFrameQueueDepth = 2
	defer func() { browserFrameQueueDepth = oldDepth }()

	hub := newBrowserSurfaceHub()
	hub.updateTextureFn = mockBrowserTextureUpdater
	hub.setVisibleTab(7)
	var queued []func()
	post := func(fn func()) bool {
		queued = append(queued, fn)
		return true
	}
	var released []uint64
	width := 10
	enqueue := func(id uint64) {
		hub.enqueueSurfaceFrame(7, 0, pendingSurfaceFrame{
			texture: browser.TextureFrame{Handle: uintptr(id), ID: id, Width: width, Height: 10},
			recycle: func() { released = append(released, id) },
		}, post)
	}

	// The first frame wakes the viewport; Draw then arms the repaint burst.
	enqueue(1)
	if len(queued) != 1 {
		t.Fatalf("expected the first frame to wake the viewport, got %d", len(queued))
	}
	queued[0]()
	queued = nil
	if keep, _ := hub.drainForDraw(7); !keep {
		t.Fatal("expected Draw to arm the repaint burst")
	}

	// Two frames arriving within one refresh are both shown, oldest first,
	// instead of the first being dropped (latest-wins).
	enqueue(2)
	enqueue(3)
	if len(queued) != 0 || len(released) != 0 {
		t.Fatalf("burst frames must queue without wake-ups or drops, queued=%d released=%v", len(queued), released)
	}
	if keep, _ := hub.drainForDraw(7); !keep || !slices.Equal(released, []uint64{1}) {
		t.Fatalf("expected frame 2 shown (frame 1 released), keep=%v released=%v", keep, released)
	}
	if keep, _ := hub.drainForDraw(7); !keep || !slices.Equal(released, []uint64{1, 2}) {
		t.Fatalf("expected frame 3 shown next (frame 2 released), keep=%v released=%v", keep, released)
	}

	// The queue stays bounded: enqueue keeps depth+1 frames, and Draw trims to
	// depth before showing the oldest.
	released = nil
	for id := uint64(4); id <= 7; id++ {
		enqueue(id)
	}
	if !slices.Equal(released, []uint64{4}) {
		t.Fatalf("expected the oldest frame dropped past the queue bound, released=%v", released)
	}
	hub.drainForDraw(7)
	if !slices.Equal(released, []uint64{4, 5, 3}) {
		t.Fatalf("expected Draw to trim frame 5 and show frame 6, released=%v", released)
	}
	hub.drainForDraw(7)
	if !slices.Equal(released, []uint64{4, 5, 3, 6}) {
		t.Fatalf("expected frame 7 shown last, released=%v", released)
	}
	// A resize supersedes queued frames of the old size while retaining the frame on screen.
	released = nil
	enqueue(8)
	enqueue(9)
	width = 12
	enqueue(10)
	if !slices.Equal(released, []uint64{8, 9}) {
		t.Fatalf("expected queued old-size frames released, got %v", released)
	}
	hub.drainForDraw(7)
	if !slices.Equal(released, []uint64{8, 9, 7}) {
		t.Fatalf("expected the resized frame to replace the displayed frame, got %v", released)
	}
	hub.dropTab(7)
	if !slices.Equal(released, []uint64{8, 9, 7, 10}) {
		t.Fatalf("expected the displayed frame released on dropTab, released=%v", released)
	}
}
