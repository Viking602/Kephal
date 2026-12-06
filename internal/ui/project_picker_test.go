package ui

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"testing"
	"time"

	"kephal/internal/workspace"

	"github.com/egoist/mygo/ui"
)

func TestParseDirQuery(t *testing.T) {
	home := "C:/Users/dev"

	cases := []struct {
		raw       string
		isRoot    bool
		parentSl  string
		prefix    string
		exactPath string
	}{
		{"", true, "", "", ""},
		{"D:/code", false, "D:/", "code", "D:/code"},
		{`D:\code`, false, "D:/", "code", "D:/code"},
		{"D:/code/", false, "D:/code/", "", "D:/code"},
		{"d:", false, "D:/", "", "D:/"},
		{"D:/", false, "D:/", "", "D:/"},
		{"~", false, "C:/Users/dev/", "", "C:/Users/dev"},
		{"~/proj", false, "C:/Users/dev/", "proj", "C:/Users/dev/proj"},
		{"/var/log", false, "/var/", "log", "/var/log"},
		{"/var/log/", false, "/var/log/", "", "/var/log"},
	}

	for _, tc := range cases {
		got := parseDirQuery(tc.raw, home)
		if got.isRootList != tc.isRoot || got.parentSlash != tc.parentSl || got.prefix != tc.prefix || got.exactPath != tc.exactPath {
			t.Errorf("parseDirQuery(%q) = %+v, want isRoot=%v parentSlash=%q prefix=%q exact=%q",
				tc.raw, got, tc.isRoot, tc.parentSl, tc.prefix, tc.exactPath)
		}
	}
}

func TestScanDirectoryBoundedAndCacheFiltering(t *testing.T) {
	root := t.TempDir()
	// Create a mix of directories, hidden directories, and plain files
	for _, name := range []string{"code", "codex-demo", "my-code-app", "alpha", ".hidden"} {
		if err := os.Mkdir(filepath.Join(root, name), 0755); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.WriteFile(filepath.Join(root, "code.txt"), []byte("file"), 0644); err != nil {
		t.Fatal(err)
	}

	listing, err := scanDirectoryBounded(context.Background(), root)
	if err != nil {
		t.Fatalf("scanDirectoryBounded: %v", err)
	}
	if listing.truncated {
		t.Fatal("small temp dir should not be marked truncated")
	}
	// Files must be excluded; 5 directories should be present.
	if len(listing.entries) != 5 {
		t.Fatalf("expected 5 directories, got %d: %+v", len(listing.entries), listing.entries)
	}

	// Verify ranking: exact ("code") > prefix ("codex-demo") > substring ("my-code-app")
	q := parseDirQuery(toSlashPath(root)+"/code", "")
	rows, total, exact := filterCachedEntries(q, listing)
	if !exact || total != 3 || len(rows) != 3 {
		t.Fatalf("unexpected filter result: exact=%v total=%d rows=%+v", exact, total, rows)
	}
	if rows[0].name != "code" || rows[1].name != "codex-demo" || rows[2].name != "my-code-app" {
		t.Fatalf("unexpected rank order: %+v", rows)
	}

	// Hidden dir excluded unless prefix starts with "."
	qAll := parseDirQuery(toSlashPath(root)+"/", "")
	allRows, _, _ := filterCachedEntries(qAll, listing)
	for _, r := range allRows {
		if r.name == ".hidden" {
			t.Fatal("hidden dir should be omitted when prefix does not start with '.'")
		}
	}
	qHidden := parseDirQuery(toSlashPath(root)+"/.", "")
	hiddenRows, _, _ := filterCachedEntries(qHidden, listing)
	if len(hiddenRows) != 1 || hiddenRows[0].name != ".hidden" {
		t.Fatalf("expected .hidden when prefix starts with '.', got %+v", hiddenRows)
	}

	// Verify RAM cache hit avoids async scan completely
	s := demoDesktop()
	s.ensurePickerInit()
	s.putDirCache(cacheKeyForDir(root), listing)
	s.picker.pathInput = toSlashPath(root) + "/code"
	s.refreshDirBrowser(true)
	if s.picker.scanning {
		t.Fatal("RAM cache hit should resolve synchronously without spawning a disk scan")
	}
	if !s.picker.exactDirValid || len(s.picker.visibleDirs) != 3 || s.picker.visibleDirs[0].name != "code" {
		t.Fatalf("unexpected cached refresh result: valid=%v dirs=%+v", s.picker.exactDirValid, s.picker.visibleDirs)
	}
}

func TestScanDirectoryBoundedCapsLargeDirectories(t *testing.T) {
	// Verify filtering caps rendered rows strictly to maxVisibleDirRows even with 200+ folders
	entries := make([]cachedDirEntry, 0, 200)
	for i := 0; i < 200; i++ {
		name := fmt.Sprintf("repo-%03d", i)
		entries = append(entries, cachedDirEntry{name: name, lowerName: name})
	}
	listing := &cachedDirListing{entries: entries, fetchedAt: time.Now()}
	q := parseDirQuery("D:/code/", "")
	rows, total, exact := filterCachedEntries(q, listing)
	if !exact || total != 200 || len(rows) != maxVisibleDirRows {
		t.Fatalf("expected capped visible=%d total=200 exact=true, got visible=%d total=%d exact=%v",
			maxVisibleDirRows, len(rows), total, exact)
	}
}

func TestWorkspaceCreateInitAndNormalizeCloneURL(t *testing.T) {
	url, name, err := workspace.NormalizeCloneURL("akivili-dev/akivili")
	if err != nil || url != "https://github.com/akivili-dev/akivili.git" || name != "akivili" {
		t.Fatalf("NormalizeCloneURL shorthand = (%q, %q, %v)", url, name, err)
	}
	url, name, err = workspace.NormalizeCloneURL("git@github.com:org/my-repo.git")
	if err != nil || url != "git@github.com:org/my-repo.git" || name != "my-repo" {
		t.Fatalf("NormalizeCloneURL ssh = (%q, %q, %v)", url, name, err)
	}
	if _, _, err := workspace.NormalizeCloneURL("--upload-pack=evil"); err == nil {
		t.Fatal("expected flag injection URL to be rejected")
	}

	parent := t.TempDir()
	proj, err := workspace.CreateRepo(context.Background(), parent, "fresh-repo")
	if err != nil {
		t.Fatalf("CreateRepo: %v", err)
	}
	if proj.Name != "fresh-repo" || proj.BaseCommit == "" {
		t.Fatalf("unexpected created project: %+v", proj)
	}

	plainDir := filepath.Join(parent, "plain-folder")
	if err := os.MkdirAll(plainDir, 0755); err != nil {
		t.Fatal(err)
	}
	proj2, err := workspace.InitAndImport(context.Background(), plainDir)
	if err != nil {
		t.Fatalf("InitAndImport: %v", err)
	}
	if proj2.Name != "plain-folder" || proj2.BaseCommit == "" {
		t.Fatalf("unexpected initialized project: %+v", proj2)
	}
}

func TestParentBrowsePathAndTabComplete(t *testing.T) {
	p, ok := parentBrowsePath(parseDirQuery("D:/code/", ""), true)
	if !ok || p != "D:/" {
		t.Fatalf("parentBrowsePath(D:/code/) = (%q, %v), want (D:/, true)", p, ok)
	}
	p, ok = parentBrowsePath(parseDirQuery("D:/", ""), true)
	if !ok || p != "" {
		t.Fatalf("parentBrowsePath(D:/) = (%q, %v), want (\"\", true)", p, ok)
	}
	if _, ok := parentBrowsePath(parseDirQuery("/", ""), false); ok {
		t.Fatal("Unix root / should not browse up")
	}

	rows := []dirRowItem{
		{name: "..", fullPath: "D:/", isUp: true},
		{name: "Akivili", fullPath: "D:/code/Akivili"},
		{name: "akivli-docs", fullPath: "D:/code/akivli-docs"},
		{name: "cindy", fullPath: "D:/code/cindy"},
	}
	// Unique prefix match completes and enters
	if name, full, done := tabCompleteDir(rows, "ci"); name != "cindy" || full != "D:/code/cindy" || !done {
		t.Fatalf("unique tabCompleteDir = (%q, %q, %v)", name, full, done)
	}
	// Multiple matches extend longest common prefix without entering
	if name, full, done := tabCompleteDir(rows, "a"); name != "Akiv" || full != "" || done {
		t.Fatalf("common-prefix tabCompleteDir = (%q, %q, %v)", name, full, done)
	}
}

func TestProjectPickerEnterNavigatesDirectories(t *testing.T) {
	root := t.TempDir()
	codeDir := filepath.Join(root, "code")
	akiviliDir := filepath.Join(codeDir, "Akivili")
	cindyDir := filepath.Join(codeDir, "cindy")
	if err := os.MkdirAll(akiviliDir, 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(cindyDir, 0755); err != nil {
		t.Fatal(err)
	}

	s := demoDesktop()
	s.snapshot.Approvals = nil
	s.prefs.ShowChecks = false
	s.openProjectPicker()
	s.enterPickerMode(pickerModeLocal)

	// Seed RAM cache for deterministic zero-async test
	rootListing, err := scanDirectoryBounded(context.Background(), root)
	if err != nil {
		t.Fatal(err)
	}
	codeListing, err := scanDirectoryBounded(context.Background(), codeDir)
	if err != nil {
		t.Fatal(err)
	}
	akListing, err := scanDirectoryBounded(context.Background(), akiviliDir)
	if err != nil {
		t.Fatal(err)
	}
	s.putDirCache(cacheKeyForDir(root), rootListing)
	s.putDirCache(cacheKeyForDir(codeDir), codeListing)
	s.putDirCache(cacheKeyForDir(akiviliDir), akListing)

	codeSlash := toSlashPath(codeDir) + "/"
	akSlash := toSlashPath(akiviliDir) + "/"
	rootSlash := toSlashPath(root) + "/"

	s.picker.pathInput = codeSlash
	s.picker.dirIndex = -1
	s.picker.needFocus = true
	s.refreshDirBrowser(false)

	tt := ui.NewTester(s.view, 1420, 900)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	// Initial state: no row highlighted -> plain Enter submits (button shows "Enter")
	if s.picker.dirIndex != -1 {
		t.Fatalf("expected dirIndex=-1 initially, got %d", s.picker.dirIndex)
	}
	if len(s.picker.visibleDirs) != 3 || !s.picker.visibleDirs[0].isUp || s.picker.visibleDirs[1].name != "Akivili" {
		t.Fatalf("expected [.., Akivili, cindy], got %+v", s.picker.visibleDirs)
	}
	if tt.HasText("Ctrl Enter") || tt.HasText("⌘ Enter") {
		t.Fatal("submit button should show plain Enter when no row is highlighted")
	}

	// ArrowDown highlights ".." (row 0), switches submit badge to Ctrl/Cmd Enter and shows Enter folder hint
	tt.Key(0, ui.KeyDown)
	if s.picker.dirIndex != 0 {
		t.Fatalf("expected dirIndex=0 after first ArrowDown, got %d", s.picker.dirIndex)
	}
	if !tt.HasText("进入") || (!tt.HasText("Ctrl Enter") && !tt.HasText("⌘ Enter")) {
		t.Fatal("highlighting a directory row should switch submit shortcut to Ctrl/Cmd+Enter and show Enter hint")
	}

	// Save visual snapshot if requested

	// ArrowDown highlights "Akivili" (row 1); pressing Enter ENTERS the folder instead of submitting!
	tt.Key(0, ui.KeyDown)
	if s.picker.dirIndex != 1 {
		t.Fatalf("expected dirIndex=1 (Akivili), got %d", s.picker.dirIndex)
	}
	tt.Key(0, ui.KeyEnter)
	if !s.picker.open {
		t.Fatal("Enter on highlighted folder should enter the folder, not close/submit")
	}
	if s.picker.pathInput != akSlash {
		t.Fatalf("expected pathInput %q after Enter on Akivili, got %q", akSlash, s.picker.pathInput)
	}
	if s.picker.dirIndex != -1 {
		t.Fatalf("expected dirIndex reset to -1 after entering folder, got %d", s.picker.dirIndex)
	}

	// ArrowDown highlights ".." inside Akivili; pressing Enter navigates back up to code/
	tt.Key(0, ui.KeyDown)
	tt.Key(0, ui.KeyEnter)
	if s.picker.pathInput != codeSlash {
		t.Fatalf("expected pathInput %q after Enter on .., got %q", codeSlash, s.picker.pathInput)
	}

	// ArrowDown highlights ".." inside code/; pressing Enter navigates up to root/
	tt.Key(0, ui.KeyDown)
	tt.Key(0, ui.KeyEnter)
	if s.picker.pathInput != rootSlash {
		t.Fatalf("expected pathInput %q after Enter on .., got %q", rootSlash, s.picker.pathInput)
	}

	// ArrowUp from dirIndex=0 returns to dirIndex=-1 (unhighlighted)
	tt.Key(0, ui.KeyDown)
	if s.picker.dirIndex != 0 {
		t.Fatalf("expected dirIndex=0, got %d", s.picker.dirIndex)
	}
	tt.Key(0, ui.KeyUp)
	if s.picker.dirIndex != -1 {
		t.Fatalf("expected ArrowUp from row 0 to clear highlight (-1), got %d", s.picker.dirIndex)
	}
}

func TestProjectPickerCreateViewLayout(t *testing.T) {
	s := demoDesktop()
	s.prefs.Theme = "spring-missive"
	s.prefs.Appearance = "light"
	s.prefs.Language = "zh-Hans"
	s.snapshot.Approvals = nil
	s.snapshot.Runs = nil
	s.openProjectPicker()
	s.enterPickerMode(pickerModeCreate)
	s.picker.nameOrURL = ""
	s.picker.destParent = "/Users/viking/GolandProjects/"

	tt := ui.NewTester(s.view, 1280, 820)
	tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	nameIn, okName := tt.AccessByRole(ui.RoleTextField, s.tr("Project name"))
	if !okName {
		t.Fatalf("missing Project name text input, texts=%v", tt.Texts())
	}
	destIn, okDest := tt.AccessByRole(ui.RoleTextField, s.tr("Create in"))
	if !okDest {
		t.Fatalf("missing Create in text input")
	}
	t.Logf("nameIn bounds=%+v placeholder=%q | destIn bounds=%+v", nameIn.Bounds, nameIn.Placeholder, destIn.Bounds)
	if nameIn.Bounds.W < 340 {
		t.Fatalf("expected Project name input to fill top header width (>=340px), got %.1fpx", nameIn.Bounds.W)
	}
	if nameIn.Bounds.H < 26 {
		t.Fatalf("expected Project name input height >= 26px to prevent CJK/descender clipping, got %.1fpx", nameIn.Bounds.H)
	}
	if destIn.Bounds.H < 20 {
		t.Fatalf("expected Create in input height >= 20px to prevent CJK/descender clipping, got %.1fpx", destIn.Bounds.H)
	}
	if nameIn.Placeholder != "输入新项目名称（如 my-app）" {
		t.Fatalf("expected clean placeholder without misleading ellipsis, got %q", nameIn.Placeholder)
	}
}

func TestProjectPickerDirectoryGesturesAndCaret(t *testing.T) {
	s := newSearchTestDesktop(t, "spring-missive", false)
	root := formatBrowsedDirPath(t.TempDir())
	folder := "项目 📁"
	child := root + folder + "/"
	s.picker.pathInput = root
	s.openProjectPicker()
	seed := func(path string, names ...string) {
		listing := &cachedDirListing{fetchedAt: time.Now()}
		for _, name := range names {
			listing.entries = append(listing.entries, cachedDirEntry{name: name, lowerName: name})
		}
		s.putDirCache(cacheKeyForDir(filepath.FromSlash(path)), listing)
	}
	seed(root, folder)
	seed(child, "nested")
	seed(child+"nested/", "leaf")
	t.Cleanup(s.cancelDirScan)
	s.enterPickerMode(pickerModeLocal)
	tt := ui.NewTester(func(c *ui.Context) {
		s.projectPickerModal(c, resolvePalette("spring-missive", false, c.Preferences()))
	}, 820, 620)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	tt.Key(0, ui.KeyHome)
	row, ok := tt.AccessByRole(ui.RoleButton, folder)
	if !ok {
		t.Fatal("folder row missing")
	}
	x, y := row.Bounds.X+row.Bounds.W/2, row.Bounds.Y+row.Bounds.H/2
	tt.ClickAt(x, y)
	if got := s.picker.pathInput; got != child {
		t.Fatalf("click opened %q, want %q", got, child)
	}
	tt.Type("x")
	if got := s.picker.pathInput; got != child+"x" {
		t.Fatalf("typing after opening a folder inserted at the wrong caret: %q", got)
	}
	tt.Key(0, ui.KeyBackspace)
	tt.Key(0, ui.KeyHome)
	tt.Type("z")
	if got := s.picker.pathInput; got != "z"+child {
		t.Fatalf("manual edit did not respect the caret: %q", got)
	}
	tt.Key(0, ui.KeyBackspace)
	tt.Advance(time.Second)
	tt.ClickAt(x, y)
	tt.ClickAt(x, y)
	if got := s.picker.pathInput; got != child+"nested/" {
		t.Fatalf("double-click navigated more than once: %q", got)
	}
	tt.Key(0, ui.KeyHome)
	tt.Key(0, ui.KeyDown)
	tt.Key(0, ui.KeyEnter)
	tt.Type("n")
	if got := s.picker.pathInput; got != child+"n" {
		t.Fatalf("typing after navigating up inserted at the wrong caret: %q", got)
	}
	tt.Key(0, ui.KeyHome)
	tt.Key(0, ui.KeyTab)
	tt.Type("x")
	if got := s.picker.pathInput; got != child+"nested/x" {
		t.Fatalf("typing after Tab completion inserted at the wrong caret: %q", got)
	}
}

func TestProjectPickerHoverDragAndHeldEnter(t *testing.T) {
	for _, appearance := range []string{"light", "dark"} {
		t.Run(appearance, func(t *testing.T) {
			s := demoDesktop()
			s.prefs.Appearance = appearance
			s.prefs.ShowWorkspace, s.prefs.ShowChecks = false, false
			s.snapshot.Approvals = nil
			root := "D:/Projects/"
			s.picker.pathInput = root
			s.openProjectPicker()
			listing := &cachedDirListing{fetchedAt: time.Now()}
			for _, name := range []string{"design", "docs", "web-app", "web-site"} {
				listing.entries = append(listing.entries, cachedDirEntry{name: name, lowerName: name})
			}
			s.putDirCache(cacheKeyForDir(filepath.FromSlash(root)), listing)
			highlight, _ := observeSearchHighlight(t, "picker-sources-hl")
			tt := ui.NewTester(s.view, 1120, 740)
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
			tt.Frame()
			row, ok := tt.AccessByRole(ui.RoleButton, s.tr("Local folder"))
			if !ok {
				t.Fatal("local folder source missing")
			}
			x, y := row.Bounds.X+32, row.Bounds.Y+row.Bounds.H/2
			tt.Move(x, y)
			tt.Scroll(x, y, 0, 30)
			if highlight.ActiveKey != "src-new" || s.picker.mode != pickerModeSources {
				t.Fatalf("pointer movement changed keyboard target to %q", highlight.ActiveKey)
			}
			tt.Press(x, y)
			tt.Release(x+28, y)
			if s.picker.mode != pickerModeSources {
				t.Fatal("dragging across a source activated it")
			}
			tt.Key(0, ui.KeyDown)
			settleTesterFrames(tt, 450*time.Millisecond)
			saveShotIfRequested(t, "project-sources-"+appearance, tt.Image())
			tt.KeyDown(ui.KeyEnter)
			tt.KeyRepeat(0, ui.KeyEnter)
			tt.KeyUp(ui.KeyEnter)
			if s.picker.mode != pickerModeLocal || s.picker.submitting || s.picker.pathInput != root {
				t.Fatalf("holding Enter repeated the action on the new page: mode=%d submitting=%v", s.picker.mode, s.picker.submitting)
			}
			tt.Key(0, ui.KeyDown)
			tt.Key(0, ui.KeyDown)
			settleTesterFrames(tt, 450*time.Millisecond)
			saveShotIfRequested(t, "project-folders-"+appearance, tt.Image())
			tt.Type("w")
			tt.Key(0, ui.KeyEnter)
			if s.picker.pathInput != root+"w" || s.picker.submitting {
				t.Fatal("Enter acted on an ambiguous match")
			}
			tt.Key(0, ui.KeyHome)
			tt.Key(0, ui.KeyTab)
			tt.Type("x")
			if got := s.picker.pathInput; got != root+"web-x" {
				t.Fatalf("common prefix did not leave the caret at its end: %q", got)
			}
		})
	}
}

func TestProjectPickerNativeDestinationFocus(t *testing.T) {
	for _, mode := range []projectPickerMode{pickerModeCreate, pickerModeGitURL, pickerModeGitHub} {
		s := newSearchTestDesktop(t, "spring-missive", false)
		s.writes = make(chan func(context.Context), 1)
		s.openProjectPicker()
		s.enterPickerMode(mode)
		tt := ui.NewTester(func(c *ui.Context) {
			s.projectPickerModal(c, resolvePalette(s.prefs.Theme, false, c.Preferences()))
		}, 820, 620)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		tt.Type("repo")
		path := filepath.FromSlash("D:/资料/工作 📁")
		s.acceptNativePickerDirectory(path, true)
		tt.Frame()
		tt.Type("/child")
		if s.picker.nameOrURL != "repo" || s.picker.destParent != toSlashPath(path)+"/child" {
			t.Fatalf("mode %d native selection put typing in the wrong place: %q, %q", mode, s.picker.nameOrURL, s.picker.destParent)
		}
		tt.Key(0, ui.KeyEnter)
		if !s.picker.submitting || len(s.writes) != 1 {
			t.Fatalf("mode %d did not submit from the chosen destination", mode)
		}
	}
}

func TestProjectPickerDiscardsPreviousDirectoryScan(t *testing.T) {
	s := demoDesktop()
	s.ctx = context.Background()
	posted := make(chan func(), 1)
	s.postOverride = func(fn func()) { posted <- fn }
	root := t.TempDir()
	s.openProjectPicker()
	s.picker.mode = pickerModeLocal
	s.putDirCache(cacheKeyForDir(root), &cachedDirListing{fetchedAt: time.Now(), entries: []cachedDirEntry{{name: "docs", lowerName: "docs"}}})
	s.browsePickerDirectory(root)
	s.picker.dirIndex = 1
	s.browsePickerDirectory(filepath.Join(root, "missing"))
	if !s.picker.scanning || len(s.picker.visibleDirs) != 0 || s.hasHighlightedDir() || s.picker.exactDirValid {
		t.Fatal("previous folder remained actionable during the next scan")
	}
	select {
	case stale := <-posted:
		s.browsePickerDirectory(root)
		stale()
		if !s.picker.exactDirValid || s.picker.scanning || len(s.picker.visibleDirs) != 2 || s.picker.visibleDirs[1].name != "docs" {
			t.Fatal("completion of an old scan replaced the current cached directory")
		}
	case <-time.After(3 * time.Second):
		t.Fatal("directory scan did not post its result")
	}
}

func TestProjectPickerKeyboardKeepsSelectedFolderVisible(t *testing.T) {
	s := newSearchTestDesktop(t, "spring-missive", false)
	s.openProjectPicker()
	root := t.TempDir()
	listing := &cachedDirListing{fetchedAt: time.Now()}
	for i := range 18 {
		name := fmt.Sprintf("folder-%02d", i)
		listing.entries = append(listing.entries, cachedDirEntry{name: name, lowerName: name})
	}
	s.putDirCache(cacheKeyForDir(root), listing)
	s.picker.pathInput = formatBrowsedDirPath(root)
	s.enterPickerMode(pickerModeLocal)
	tt := ui.NewTester(func(c *ui.Context) {
		s.projectPickerModal(c, resolvePalette(s.prefs.Theme, false, c.Preferences()))
	}, 820, 620)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	for range len(s.picker.visibleDirs) + 2 {
		tt.Key(0, ui.KeyDown)
	}
	settleTesterFrames(tt, 350*time.Millisecond)
	last, ok := tt.AccessByRole(ui.RoleButton, "folder-17")
	if s.picker.dirIndex != len(s.picker.visibleDirs)-1 || !ok || last.Offscreen || last.Bounds.H < 20 {
		t.Fatalf("last keyboard target wrapped or was out of view: index=%d last=%+v", s.picker.dirIndex, last)
	}
}
