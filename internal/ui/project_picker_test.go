package ui

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"testing"
	"time"

	"akivli/internal/workspace"
)

func TestParseDirQuery(t *testing.T) {
	home := "C:/Users/dev"

	cases := []struct {
		raw        string
		isRoot     bool
		parentSl   string
		prefix     string
		exactPath  string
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
	url, name, err := workspace.NormalizeCloneURL("pingdotgg/t3code")
	if err != nil || url != "https://github.com/pingdotgg/t3code.git" || name != "t3code" {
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
