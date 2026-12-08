package updater

import (
	"archive/tar"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"kephal/internal/domain"
)

func TestVersionComparison(t *testing.T) {
	cases := []struct {
		cur, latest string
		wantNewer   bool
	}{
		{"0.1.0", "v0.2.0", true},
		{"0.1.0", "0.1.1", true},
		{"0.1.0", "0.1.0", false},
		{"0.2.0", "0.1.9", false},
		{"0.2.0-beta.1", "0.2.0", true},
		{"0.2.0", "0.2.0-rc.1", false},
		{"0.2.0-beta.2", "0.2.0-beta.10", true},
		{"0.2.0-alpha.1", "0.2.0-beta.1", true},
		{"0.1.0", "kephal-v1.0", true},
		{"0.1.0", "not-a-version", false},
	}
	for _, tc := range cases {
		if got := IsNewerVersion(tc.cur, tc.latest); got != tc.wantNewer {
			t.Errorf("IsNewerVersion(%q, %q) = %v, want %v", tc.cur, tc.latest, got, tc.wantNewer)
		}
	}
}

func TestSelectAssetMatchingAndChecksum(t *testing.T) {
	assets := []githubAsset{
		{Name: "Kephal-darwin-arm64.dmg", BrowserDownloadURL: "https://example.test/Kephal-darwin-arm64.dmg", Size: 200, Digest: "sha256:" + strings.Repeat("a", 64)},
		{Name: "Kephal-darwin-amd64.dmg", BrowserDownloadURL: "https://example.test/Kephal-darwin-amd64.dmg", Size: 201},
		{Name: "Kephal-Dev-darwin-arm64.dmg", BrowserDownloadURL: "https://example.test/Kephal-Dev-darwin-arm64.dmg", Size: 202},
		{Name: "Kephal-Setup-windows-amd64.exe", BrowserDownloadURL: "https://example.test/Kephal-Setup-windows-amd64.exe", Size: 300},
		{Name: "kephal-windows-amd64.zip", BrowserDownloadURL: "https://example.test/kephal-windows-amd64.zip", Size: 301},
		{Name: "Kephal-Dev-Setup-windows-amd64.exe", BrowserDownloadURL: "https://example.test/Kephal-Dev-Setup-windows-amd64.exe", Size: 302},
		{Name: "Kephal-linux-amd64.tar.gz", BrowserDownloadURL: "https://example.test/Kephal-linux-amd64.tar.gz", Size: 400},
		{Name: "SHA256SUMS.txt", BrowserDownloadURL: "https://example.test/SHA256SUMS.txt", Size: 10},
	}

	got, csum := SelectAsset(assets, "darwin", "arm64", false)
	if got == nil || got.Name != "Kephal-darwin-arm64.dmg" {
		t.Fatalf("darwin/arm64 release: got %+v", got)
	}
	if got.SHA256 != strings.Repeat("a", 64) || csum != "" {
		t.Fatalf("expected native asset digest used, sha=%q csum=%q", got.SHA256, csum)
	}

	got, _ = SelectAsset(assets, "darwin", "arm64", true)
	if got == nil || got.Name != "Kephal-Dev-darwin-arm64.dmg" {
		t.Fatalf("darwin/arm64 dev: got %+v", got)
	}

	got, csum = SelectAsset(assets, "windows", "amd64", false)
	if got == nil || got.Name != "Kephal-Setup-windows-amd64.exe" {
		t.Fatalf("windows/amd64 release: got %+v", got)
	}
	if csum != "https://example.test/SHA256SUMS.txt" {
		t.Fatalf("expected SHA256SUMS fallback URL, got %q", csum)
	}

	got, _ = SelectAsset(assets, "linux", "amd64", false)
	if got == nil || got.Name != "Kephal-linux-amd64.tar.gz" {
		t.Fatalf("linux/amd64 release: got %+v", got)
	}

	archAssets := []githubAsset{
		{Name: "Kephal-darwin-arm64.dmg", BrowserDownloadURL: "https://example.test/Kephal-darwin-arm64.dmg", Size: 200},
		{Name: "Kephal-Setup-windows-amd64.exe", BrowserDownloadURL: "https://example.test/Kephal-Setup-windows-amd64.exe", Size: 300},
		{Name: "kephal-1.0.0-1-x86_64.pkg.tar.zst", BrowserDownloadURL: "https://example.test/kephal-1.0.0-1-x86_64.pkg.tar.zst", Size: 400},
		{Name: "kephal-1.0.0-1-aarch64.pkg.tar.zst", BrowserDownloadURL: "https://example.test/kephal-1.0.0-1-aarch64.pkg.tar.zst", Size: 401},
		{Name: "SHA256SUMS.txt", BrowserDownloadURL: "https://example.test/SHA256SUMS.txt", Size: 10},
	}
	got, csum = SelectAsset(archAssets, "linux", "amd64", false)
	if got == nil || got.Name != "kephal-1.0.0-1-x86_64.pkg.tar.zst" || csum != "https://example.test/SHA256SUMS.txt" {
		t.Fatalf("linux/amd64 arch pkg: got=%+v csum=%q", got, csum)
	}
	got, _ = SelectAsset(archAssets, "linux", "arm64", false)
	if got == nil || got.Name != "kephal-1.0.0-1-aarch64.pkg.tar.zst" {
		t.Fatalf("linux/arm64 arch pkg: got=%+v", got)
	}

	parsed := ParseChecksumText(
		strings.Repeat("b", 64)+"  Kephal-Setup-windows-amd64.exe\n"+
			strings.Repeat("c", 64)+" *Kephal-darwin-amd64.dmg\n",
		"Kephal-Setup-windows-amd64.exe",
	)
	if parsed != strings.Repeat("b", 64) {
		t.Fatalf("ParseChecksumText got %q", parsed)
	}
}

func TestCheckGitHubReleasesSelectionCacheAndEmpty(t *testing.T) {
	var hits atomic.Int32
	var payload []githubRelease
	var curETag = `"etag-empty"`
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		switch r.URL.Path {
		case "/repos/Viking602/Kephal/releases":
			if r.Header.Get("If-None-Match") == curETag {
				w.WriteHeader(http.StatusNotModified)
				return
			}
			w.Header().Set("Content-Type", "application/json")
			w.Header().Set("ETag", curETag)
			_ = json.NewEncoder(w).Encode(payload)
		case "/checksums.txt":
			_, _ = w.Write([]byte(strings.Repeat("d", 64) + "  Kephal-darwin-arm64.dmg\n"))
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	// 1. Empty releases -> "no_releases" (not an error)
	mgr := NewManager(Options{
		DataDir:        t.TempDir(),
		Repo:           "Viking602/Kephal",
		APIBase:        srv.URL,
		CurrentVersion: "0.1.0",
		Channel:        "release",
		GOOS:           "darwin",
		GOARCH:         "arm64",
		CacheTTL:       time.Minute,
	})
	st := mgr.Check(context.Background(), true, nil)
	if st.Check.Status != "no_releases" || st.Check.Error != "" || st.Check.UpdateAvailable {
		t.Fatalf("empty releases: got %+v", st.Check)
	}

	// 2. Multiple releases: skips draft, skips prerelease by default, picks highest semver
	curETag = `"etag-v2"`
	payload = []githubRelease{
		{TagName: "v0.3.0-beta.1", Name: "Beta", Prerelease: true, HTMLURL: "https://github.com/Viking602/Kephal/releases/tag/v0.3.0-beta.1"},
		{TagName: "v0.4.0", Name: "Draft", Draft: true},
		{TagName: "v0.1.5", Name: "Patch"},
		{
			TagName:     "v0.2.0",
			Name:        "Kephal v0.2.0",
			Body:        "## Highlights\n- GitHub Release updater",
			HTMLURL:     "https://github.com/Viking602/Kephal/releases/tag/v0.2.0",
			PublishedAt: "2026-12-07T12:00:00Z",
			Assets: []githubAsset{
				{Name: "Kephal-darwin-arm64.dmg", BrowserDownloadURL: srv.URL + "/Kephal-darwin-arm64.dmg", Size: 1234},
				{Name: "SHA256SUMS.txt", BrowserDownloadURL: srv.URL + "/checksums.txt", Size: 90},
			},
		},
	}
	st = mgr.Check(context.Background(), true, nil)
	if st.Check.Status != "available" || !st.Check.UpdateAvailable {
		t.Fatalf("expected update available, got %+v", st.Check)
	}
	if st.Check.Latest == nil || st.Check.Latest.Version != "0.2.0" {
		t.Fatalf("expected v0.2.0 selected, got %+v", st.Check.Latest)
	}
	if st.Check.Latest.Asset == nil || st.Check.Latest.Asset.SHA256 != strings.Repeat("d", 64) {
		t.Fatalf("expected checksum parsed from SHA256SUMS.txt, got %+v", st.Check.Latest.Asset)
	}

	// 3. Cached check does not hit network
	before := hits.Load()
	st2 := mgr.Check(context.Background(), false, nil)
	if hits.Load() != before || st2.Check.Latest.Version != "0.2.0" {
		t.Fatalf("expected cached check without extra HTTP hit (before=%d after=%d)", before, hits.Load())
	}

	// 4. Forced re-check with matching ETag (304 Not Modified) reuses parsed releases
	st304 := mgr.Check(context.Background(), true, nil)
	if st304.Check.Status != "available" || st304.Check.Latest == nil || st304.Check.Latest.Version != "0.2.0" {
		t.Fatalf("expected 304 Not Modified to preserve v0.2.0, got %+v", st304.Check)
	}

	// 5. Opting into prereleases selects v0.3.0-beta.1
	incPre := true
	stPre := mgr.Check(context.Background(), true, &incPre)
	if stPre.Check.Latest == nil || stPre.Check.Latest.Version != "0.3.0-beta.1" || !stPre.Check.Latest.Prerelease {
		t.Fatalf("expected prerelease v0.3.0-beta.1, got %+v", stPre.Check.Latest)
	}
}

func TestDownloadVerifySHA256AndMismatch(t *testing.T) {
	goodBytes := []byte("kephal-installer-payload-bytes-for-testing")
	sum := sha256.Sum256(goodBytes)
	goodHex := hex.EncodeToString(sum[:])

	var serveCorrupt atomic.Bool
	var srv *httptest.Server
	srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/repos/Viking602/Kephal/releases":
			rels := []githubRelease{{
				TagName: "v0.2.0",
				Name:    "v0.2.0",
				Assets: []githubAsset{{
					Name:               "Kephal-linux-amd64.tar.gz",
					BrowserDownloadURL: srv.URL + "/asset",
					Size:               int64(len(goodBytes)),
					Digest:             "sha256:" + goodHex,
				}},
			}}
			_ = json.NewEncoder(w).Encode(rels)
		case "/asset":
			if serveCorrupt.Load() {
				_, _ = w.Write([]byte("corrupted-payload-bytes-with-wrong-hash!!"))
				return
			}
			_, _ = w.Write(goodBytes)
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	waitJob := func(mgr *Manager) string {
		deadline := time.Now().Add(5 * time.Second)
		for time.Now().Before(deadline) {
			st := mgr.Status()
			switch st.Job.Status {
			case "downloading", "verifying", "installing":
				time.Sleep(15 * time.Millisecond)
			default:
				return st.Job.Status
			}
		}
		t.Fatal("timed out waiting for update job")
		return ""
	}

	// 1. Corrupt download must fail SHA-256 verification and remove file
	serveCorrupt.Store(true)
	mgr := NewManager(Options{
		DataDir:        t.TempDir(),
		Repo:           "Viking602/Kephal",
		APIBase:        srv.URL,
		CurrentVersion: "0.1.0",
		GOOS:           "linux",
		GOARCH:         "amd64",
		ExecutablePath: "/usr/local/bin/kephal",
	})
	mgr.Check(context.Background(), true, nil)
	if _, err := mgr.StartDownload(context.Background(), "0.2.0"); err != nil {
		t.Fatalf("StartDownload: %v", err)
	}
	if status := waitJob(mgr); status != "failed" || !strings.Contains(mgr.Status().Job.Error, "SHA-256 mismatch") {
		t.Fatalf("expected SHA-256 mismatch failure, got %+v", mgr.Status().Job)
	}

	// 2. Valid download passes verification and lands in updates dir
	serveCorrupt.Store(false)
	if _, err := mgr.StartDownload(context.Background(), "0.2.0"); err != nil {
		t.Fatalf("StartDownload valid: %v", err)
	}
	status := waitJob(mgr)
	job := mgr.Status().Job
	if status != "downloaded" || !job.SHA256Verified || job.DownloadedPath == "" {
		t.Fatalf("expected verified downloaded job, got %+v", job)
	}
	if _, err := os.Stat(job.DownloadedPath); err != nil {
		t.Fatalf("downloaded file missing: %v", err)
	}
}

func TestMacOSTarGzBundleAtomicSwap(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("macOS bundle swap test runs on darwin")
	}
	tmp := t.TempDir()
	// Create fake installed Kephal.app
	appDir := filepath.Join(tmp, "Kephal.app")
	binDir := filepath.Join(appDir, "Contents", "MacOS")
	if err := os.MkdirAll(binDir, 0o755); err != nil {
		t.Fatal(err)
	}
	exePath := filepath.Join(binDir, "kephal")
	if err := os.WriteFile(exePath, []byte("#!/bin/sh\necho old\n"), 0o755); err != nil {
		t.Fatal(err)
	}

	// Build a tar.gz containing an updated Kephal.app
	archivePath := filepath.Join(tmp, "Kephal-darwin-arm64.tar.gz")
	f, err := os.Create(archivePath)
	if err != nil {
		t.Fatal(err)
	}
	gw := gzip.NewWriter(f)
	tw := tar.NewWriter(gw)
	newContent := []byte("#!/bin/sh\necho new-v0.2.0\n")
	if err := tw.WriteHeader(&tar.Header{
		Name: "Kephal.app/Contents/MacOS/kephal",
		Mode: 0o755,
		Size: int64(len(newContent)),
	}); err != nil {
		t.Fatal(err)
	}
	if _, err := tw.Write(newContent); err != nil {
		t.Fatal(err)
	}
	_ = tw.Close()
	_ = gw.Close()
	_ = f.Close()

	mgr := NewManager(Options{
		DataDir:        filepath.Join(tmp, "data"),
		CurrentVersion: "0.1.0",
		GOOS:           "darwin",
		GOARCH:         "arm64",
		ExecutablePath: exePath,
	})
	res, err := mgr.applyDownloadedAsset(context.Background(), archivePath, domain.AppUpdateRelease{Version: "0.2.0"})
	if err != nil {
		t.Fatalf("applyDownloadedAsset: %v", err)
	}
	wantAppDir, _ := filepath.EvalSymlinks(appDir)
	if !res.CanRestart || res.InstalledPath != wantAppDir {
		t.Fatalf("expected atomic swap ready_to_restart at %q, got %+v", wantAppDir, res)
	}
	got, err := os.ReadFile(exePath)
	if err != nil {
		t.Fatal(err)
	}
	if string(got) != string(newContent) {
		t.Fatalf("expected swapped binary content %q, got %q", string(newContent), string(got))
	}
}
