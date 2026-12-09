package browser

import (
	"archive/tar"
	"archive/zip"
	"compress/bzip2"
	"compress/gzip"
	"context"
	"crypto/sha1"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"kephal/internal/browser/policy"
	"kephal/internal/buildinfo"
)

// EngineStatus describes the lifecycle availability of the out-of-process CEF sidecar.
type EngineStatus string

const (
	EngineNotInstalled EngineStatus = "not_installed"
	EngineDownloading  EngineStatus = "downloading"
	EngineVerifying    EngineStatus = "verifying"
	EngineInstalled    EngineStatus = "installed"
	EngineConnecting   EngineStatus = "connecting"
	EngineReady        EngineStatus = "ready"
	EngineFailed       EngineStatus = "failed"
)

// EngineIndex is the published release manifest served at KEPHAL_BROWSER_ENGINE_SOURCE.
type EngineIndex struct {
	Version string                      `json:"version"`
	Targets map[string]EngineTargetSpec `json:"targets"`
}

type EngineTargetSpec struct {
	URL    string `json:"url"`
	SHA256 string `json:"sha256"`
	Size   int64  `json:"size"`
	Format string `json:"format,omitempty"` // "tar.gz" | "zip"
}

// InstallState is exposed to Settings / Browser Pane UI during on-demand installation.
type InstallState struct {
	Status          EngineStatus `json:"status"`
	Version         string       `json:"version,omitempty"`
	BinaryPath      string       `json:"binary_path,omitempty"`
	Bundled         bool         `json:"bundled,omitempty"`
	SourceURL       string       `json:"source_url,omitempty"`
	DownloadedBytes int64        `json:"downloaded_bytes,omitempty"`
	TotalBytes      int64        `json:"total_bytes,omitempty"`
	Error           string       `json:"error,omitempty"`
}

// DefaultSpotifyCEFIndexURL is Spotify's official CEF CDN release manifest used
// for zero-config one-click CEF 158 runtime download when no custom
// KEPHAL_BROWSER_ENGINE_SOURCE CDN is configured. Can be overridden via
// KEPHAL_CEF_INDEX_URL (e.g. corporate mirror or unit test server).
var DefaultSpotifyCEFIndexURL = "https://cef-builds.spotifycdn.com/index.json"

// TargetCEFMajor pins the CEF major version matching sidecar/browser-engine/internal/cef (ABI 15800).
const TargetCEFMajor = "158."

// DefaultChromeForTestingIndexURL is Google's official Chrome for Testing release
// manifest (kept for explicit KEPHAL_CHROMIUM_MANIFEST_URL fallback).
var DefaultChromeForTestingIndexURL = "https://googlechromelabs.github.io/chrome-for-testing/last-known-good-versions-with-downloads.json"

// InstalledEngine identifies a verified pure-Go CEF 158 sidecar executable
// (or legacy built-in CDP engine) on disk.
type InstalledEngine struct {
	Version      string
	BundleDir    string
	BinaryPath   string
	ExtraArgs    []string
	ExtraEnv     []string
	CEFDir       string
	ChromiumPath string
	Bundled      bool
	Override     bool
}

type portableEngineMeta struct {
	Version     string `json:"version"`
	CEFVersion  string `json:"cef_version,omitempty"`
	CEFRel      string `json:"cef_rel,omitempty"`
	ChromiumRel string `json:"chromium_rel,omitempty"`
}

// TargetKey returns the canonical platform key matching EngineIndex.Targets
// (e.g. "windows-amd64", "darwin-arm64", "linux-amd64").
func TargetKey() string {
	return runtime.GOOS + "-" + runtime.GOARCH
}

// EnginesRoot returns <dataDir>/browser-engine.
func EnginesRoot(dataDir string) string {
	return filepath.Join(dataDir, "browser-engine")
}

// isGoTestBinary reports whether exe is a temporary `go test` executable that
// does not expose the `kephal browser-engine` CLI entrypoint.
func isGoTestBinary(exe string) bool {
	base := strings.ToLower(filepath.Base(exe))
	return strings.HasSuffix(base, ".test") || strings.HasSuffix(base, ".test.exe")
}

// engineSearchRoots returns the directories scanned for installed browser engines.
// For the isolated DEV data directory (~/.kephal-dev), it also falls back read-only
// to the Release engine store (~/.kephal/browser-engine) so DEV never has to
// re-download the ~150 MB CEF 158 runtime. Hermetic temp dirs in tests are untouched.
func engineSearchRoots(dataDir string) []string {
	primary := EnginesRoot(dataDir)
	roots := []string{primary}
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		return roots
	}
	devDir := filepath.Clean(filepath.Join(home, ".kephal-dev"))
	if strings.EqualFold(filepath.Clean(dataDir), devDir) {
		if relData, err := buildinfo.SharedReleaseDataDir(); err == nil {
			shared := EnginesRoot(relData)
			if !strings.EqualFold(filepath.Clean(shared), filepath.Clean(primary)) {
				roots = append(roots, shared)
			}
		}
	}
	return roots
}

// ResolveInstalledEngine locates an engine binary in priority order:
//  1. KEPHAL_BROWSER_ENGINE_BIN environment override (local dev / testing)
//  2. Side-by-side bundle in the Kephal executable directory (bundled portable builds)
//  3. Highest accepted version installed under <dataDir>/browser-engine/<version>/
//     (and ~/.kephal/browser-engine read-only fallback when running in ~/.kephal-dev)
//
// On Windows and Linux, CEF 158 runs through the merged `kephal browser-engine`
// subcommand so all Chromium child processes use the desktop executable
// and are grouped with the main application in Task Manager.
func ResolveInstalledEngine(dataDir string) (*InstalledEngine, error) {
	if override := strings.TrimSpace(os.Getenv("KEPHAL_BROWSER_ENGINE_BIN")); override != "" {
		info, err := os.Stat(override)
		if err == nil && !info.IsDir() {
			dir := filepath.Dir(override)
			cefDir := findBundledCEF(dir)
			var extraEnv []string
			if cefDir != "" {
				extraEnv = []string{"CEF_PATH=" + cefDir}
			}
			return &InstalledEngine{
				Version:    "override",
				BundleDir:  dir,
				BinaryPath: override,
				ExtraEnv:   extraEnv,
				CEFDir:     cefDir,
				Override:   true,
			}, nil
		}
		return nil, fmt.Errorf("KEPHAL_BROWSER_ENGINE_BIN %q not found: %w", override, err)
	}
	exe, exeErr := os.Executable()
	useEmbeddedCEF := runtime.GOOS != "darwin" && exeErr == nil && !isGoTestBinary(exe)
	if exeErr == nil {
		if bundled := resolveBundledEngineFromExe(exe, useEmbeddedCEF); bundled != nil {
			return bundled, nil
		}
	}
	type candidate struct {
		ver    string
		dir    string
		bin    string
		args   []string
		env    []string
		cefDir string
		chr    string
	}
	var cands []candidate
	for _, root := range engineSearchRoots(dataDir) {
		entries, err := os.ReadDir(root)
		if err != nil {
			continue
		}
		for _, e := range entries {
			if !e.IsDir() || strings.HasPrefix(e.Name(), ".") || strings.HasPrefix(e.Name(), "stage-") {
				continue
			}
			if !versionAccepted(e.Name()) {
				continue
			}
			bundle := filepath.Join(root, e.Name(), EngineBundleName)
			if _, serr := os.Stat(bundle); errors.Is(serr, os.ErrNotExist) {
				// Read-only fallback for pre-rename legacy installs in <dataDir>/browser-engine.
				legacyName := strings.Replace(EngineBundleName, "Kephal", "Vortex", 1)
				legacyBundle := filepath.Join(root, e.Name(), legacyName)
				if info, lerr := os.Stat(legacyBundle); lerr == nil && info.IsDir() {
					bundle = legacyBundle
				}
			}
			cefDir := findBundledCEF(bundle)
			chrPath := findBundledChromium(bundle)
			if cefDir != "" {
				// On macOS, self-heal extracted CEF frameworks missing Info.plist,
				// sidecar binary, or Helper.app bundles, and keep binaries synced
				// with newer Kephal.app builds without re-downloading CEF.
				_ = prepareInstalledEngineBundle(bundle, e.Name(), root)
			}
			var extraEnv []string
			if cefDir != "" {
				extraEnv = append(extraEnv, "CEF_PATH="+cefDir)
				extraEnv = append(extraEnv, platformExtraEnv(bundle)...)
			}
			if chrPath != "" {
				extraEnv = append(extraEnv, "KEPHAL_CHROMIUM_BIN="+chrPath)
			}
			// On Windows and Linux, run CEF 158 directly through the merged
			// `kephal browser-engine` subcommand so every Chromium subprocess
			// shares the main executable name and process tree.
			if cefDir != "" && useEmbeddedCEF {
				cands = append(cands, candidate{
					ver:    e.Name(),
					dir:    bundle,
					bin:    exe,
					args:   []string{"browser-engine"},
					env:    extraEnv,
					cefDir: cefDir,
					chr:    chrPath,
				})
				continue
			}
			bin := filepath.Join(bundle, EngineBinRel)
			info, err := os.Stat(bin)
			if err == nil && !info.IsDir() {
				if cefDir != "" && runtime.GOOS != "darwin" {
					if comp, compInfo := findExeCompanionBinary(); comp != "" && compInfo.ModTime().After(info.ModTime()) {
						cands = append(cands, candidate{ver: e.Name(), dir: bundle, bin: comp, env: extraEnv, cefDir: cefDir, chr: chrPath})
						continue
					}
				}
				cands = append(cands, candidate{ver: e.Name(), dir: bundle, bin: bin, env: extraEnv, cefDir: cefDir, chr: chrPath})
				continue
			}
			// Pure-Go CEF runtime paired with a companion kephal-browser-engine binary
			// (macOS Helper bundle or `go test` harness), falling back to merged CLI.
			if cefDir != "" {
				if comp := findCompanionEngineBinary(root); comp != "" {
					cands = append(cands, candidate{
						ver:    e.Name(),
						dir:    bundle,
						bin:    comp,
						env:    extraEnv,
						cefDir: cefDir,
					})
					continue
				}
				if runtime.GOOS != "darwin" && exeErr == nil {
					cands = append(cands, candidate{
						ver:    e.Name(),
						dir:    bundle,
						bin:    exe,
						args:   []string{"browser-engine"},
						env:    extraEnv,
						cefDir: cefDir,
					})
					continue
				}
			}
			// Built-in pure-Go CDP browser-engine mode paired with downloaded portable Chromium
			if chrPath != "" && exeErr == nil {
				cands = append(cands, candidate{
					ver:  e.Name(),
					dir:  bundle,
					bin:  exe,
					args: []string{"browser-engine"},
					env:  extraEnv,
					chr:  chrPath,
				})
			}
		}
		if len(cands) > 0 {
			break
		}
	}
	if len(cands) == 0 {
		return nil, os.ErrNotExist
	}
	sort.Slice(cands, func(i, j int) bool {
		// Always prefer genuine CEF OSR bundles over legacy Chrome-for-Testing bundles.
		ci, cj := cands[i].cefDir != "", cands[j].cefDir != ""
		if ci != cj {
			return ci
		}
		return compareEngineVersions(cands[i].ver, cands[j].ver) > 0
	})
	best := cands[0]
	return &InstalledEngine{
		Version:      best.ver,
		BundleDir:    best.dir,
		BinaryPath:   best.bin,
		ExtraArgs:    best.args,
		ExtraEnv:     best.env,
		CEFDir:       best.cefDir,
		ChromiumPath: best.chr,
	}, nil
}

func compareEngineVersions(a, b string) int {
	pa := strings.FieldsFunc(a, func(r rune) bool { return r == '.' || r == '-' })
	pb := strings.FieldsFunc(b, func(r rune) bool { return r == '.' || r == '-' })
	n := len(pa)
	if len(pb) > n {
		n = len(pb)
	}
	for i := 0; i < n; i++ {
		var va, vb int
		if i < len(pa) {
			va, _ = strconv.Atoi(pa[i])
		}
		if i < len(pb) {
			vb, _ = strconv.Atoi(pb[i])
		}
		if va != vb {
			if va > vb {
				return 1
			}
			return -1
		}
	}
	return strings.Compare(a, b)
}

func findBundledCEF(bundleDir string) string {
	metaPath := filepath.Join(bundleDir, "engine.json")
	if b, err := os.ReadFile(metaPath); err == nil {
		var meta portableEngineMeta
		if json.Unmarshal(b, &meta) == nil && strings.TrimSpace(meta.CEFRel) != "" {
			candDir := filepath.Clean(filepath.Join(bundleDir, filepath.FromSlash(meta.CEFRel)))
			if hasCEFLibInDir(candDir) {
				return candDir
			}
		}
	}
	candidates := []string{
		bundleDir,
		filepath.Join(bundleDir, "cef"),
		filepath.Join(bundleDir, "Release"),
	}
	if runtime.GOOS == "darwin" {
		candidates = append([]string{filepath.Join(bundleDir, "Contents", "Frameworks")}, candidates...)
	}
	for _, d := range candidates {
		if hasCEFLibInDir(d) {
			return d
		}
	}
	return ""
}

func hasCEFLibInDir(dir string) bool {
	var rel string
	switch runtime.GOOS {
	case "windows":
		rel = "libcef.dll"
	case "darwin":
		rel = filepath.Join("Chromium Embedded Framework.framework", "Chromium Embedded Framework")
	default:
		rel = "libcef.so"
	}
	info, err := os.Stat(filepath.Join(dir, rel))
	return err == nil && !info.IsDir()
}

func findExeCompanionBinary() (string, os.FileInfo) {
	exe, err := os.Executable()
	if err != nil {
		return "", nil
	}
	exeDir := filepath.Dir(exe)
	cand := filepath.Join(exeDir, filepath.Base(EngineBinRel))
	if info, serr := os.Stat(cand); serr == nil && !info.IsDir() {
		return cand, info
	}
	return "", nil
}

func findCompanionEngineBinary(enginesRoot string) string {
	binName := filepath.Base(EngineBinRel)
	if exe, err := os.Executable(); err == nil {
		exeDir := filepath.Dir(exe)
		cands := []string{
			filepath.Join(exeDir, binName),
			filepath.Join(exeDir, "..", "Helpers", binName),
			filepath.Join(exeDir, "..", "Resources", binName),
			filepath.Join(exeDir, "..", "Helpers", EngineBundleName, EngineBinRel),
			filepath.Join(exeDir, EngineBundleName, EngineBinRel),
		}
		for _, cand := range cands {
			if info, serr := os.Stat(cand); serr == nil && !info.IsDir() {
				return cand
			}
		}
	}
	if entries, err := os.ReadDir(enginesRoot); err == nil {
		for _, e := range entries {
			if !e.IsDir() || strings.HasPrefix(e.Name(), ".") || strings.HasPrefix(e.Name(), "stage-") {
				continue
			}
			cand := filepath.Join(enginesRoot, e.Name(), EngineBundleName, EngineBinRel)
			if info, serr := os.Stat(cand); serr == nil && !info.IsDir() {
				return cand
			}
		}
	}
	return ""
}

func findBundledChromium(bundleDir string) string {
	metaPath := filepath.Join(bundleDir, "engine.json")
	if b, err := os.ReadFile(metaPath); err == nil {
		var meta portableEngineMeta
		if json.Unmarshal(b, &meta) == nil && strings.TrimSpace(meta.ChromiumRel) != "" {
			cand := filepath.Join(bundleDir, filepath.FromSlash(meta.ChromiumRel))
			if info, err := os.Stat(cand); err == nil && !info.IsDir() {
				return cand
			}
		}
	}
	var rels []string
	switch runtime.GOOS {
	case "windows":
		rels = []string{
			"chromium/chrome-win64/chrome.exe",
			"chromium/chrome-win32/chrome.exe",
			"chromium/chrome.exe",
		}
	case "darwin":
		rels = []string{
			"chromium/chrome-mac-arm64/Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing",
			"chromium/chrome-mac-x64/Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing",
			"chromium/Chromium.app/Contents/MacOS/Chromium",
		}
	default:
		rels = []string{
			"chromium/chrome-linux64/chrome",
			"chromium/chrome",
		}
	}
	for _, rel := range rels {
		p := filepath.Join(bundleDir, filepath.FromSlash(rel))
		if info, err := os.Stat(p); err == nil && !info.IsDir() {
			return p
		}
	}
	return ""
}

func versionAccepted(ver string) bool {
	parts := strings.FieldsFunc(ver, func(r rune) bool { return r == '.' || r == '-' })
	if len(parts) < 4 || len(parts) > 5 {
		return false
	}
	rev, err := strconv.Atoi(parts[len(parts)-1])
	return err == nil && rev == EngineRevision
}

// Installer manages resumable download, SHA-256 verification, safe unpacking, and
// OS code-signature trust verification of the CEF sidecar.
type Installer struct {
	dataDir    string
	sourceURL  string
	trustRule  string
	httpClient *http.Client

	mu     sync.Mutex
	state  InstallState
	cancel context.CancelFunc
}

func NewInstaller(dataDir string) *Installer {
	src := strings.TrimSpace(os.Getenv("KEPHAL_BROWSER_ENGINE_SOURCE"))
	trust := strings.TrimSpace(os.Getenv("KEPHAL_BROWSER_ENGINE_TRUST"))
	ins := &Installer{
		dataDir:    dataDir,
		sourceURL:  src,
		trustRule:  trust,
		httpClient: &http.Client{Timeout: 30 * time.Minute},
		state:      InstallState{Status: EngineNotInstalled, SourceURL: src},
	}
	if installed, err := ResolveInstalledEngine(dataDir); err == nil {
		ins.state.Status = EngineInstalled
		ins.state.Version = installed.Version
		ins.state.BinaryPath = installed.BinaryPath
		ins.state.Bundled = installed.Bundled
	}
	return ins
}

func bundledVersionOrDefault(bundleDir string) string {
	for _, rel := range []string{
		filepath.Join("Contents", "Resources", "engine.json"),
		"engine.json",
	} {
		if b, err := os.ReadFile(filepath.Join(bundleDir, rel)); err == nil {
			var meta portableEngineMeta
			if json.Unmarshal(b, &meta) == nil && strings.TrimSpace(meta.Version) != "" {
				return strings.TrimSpace(meta.Version)
			}
		}
	}
	return "bundled"
}

// resolveBundledEngineFromExe searches for a CEF browser engine packaged directly
// alongside the Kephal installation (inside Kephal.app/Contents/Helpers on macOS, or
// in <installDir>/Kephal Browser Engine, <installDir>/browser-engine, or <installDir>
// on Windows/Linux). Bundled runtimes always take precedence over <dataDir>/browser-engine.
func resolveBundledEngineFromExe(exe string, useEmbeddedCEF bool) *InstalledEngine {
	exeDirs := []string{filepath.Dir(exe)}
	if resolved, err := filepath.EvalSymlinks(exe); err == nil {
		rdir := filepath.Dir(resolved)
		if !strings.EqualFold(filepath.Clean(rdir), filepath.Clean(exeDirs[0])) {
			exeDirs = append(exeDirs, rdir)
		}
	}
	seen := make(map[string]bool)
	var bundledCandidates []string
	addCand := func(p string) {
		p = filepath.Clean(p)
		key := strings.ToLower(p)
		if seen[key] {
			return
		}
		seen[key] = true
		bundledCandidates = append(bundledCandidates, p)
	}
	for _, exeDir := range exeDirs {
		addCand(filepath.Join(exeDir, "..", "Helpers", EngineBundleName))
		addCand(filepath.Join(exeDir, EngineBundleName))
		addCand(filepath.Join(exeDir, "browser-engine"))
		if runtime.GOOS != "darwin" {
			addCand(exeDir)
		}
	}
	for _, bundle := range bundledCandidates {
		cefDir := findBundledCEF(bundle)
		ver := bundledVersionOrDefault(bundle)
		if cefDir != "" && useEmbeddedCEF {
			return &InstalledEngine{
				Version:    ver,
				BundleDir:  bundle,
				BinaryPath: exe,
				ExtraArgs:  []string{"browser-engine"},
				ExtraEnv:   append([]string{"CEF_PATH=" + cefDir}, platformExtraEnv(bundle)...),
				CEFDir:     cefDir,
				Bundled:    true,
			}
		}
		adjacent := filepath.Join(bundle, EngineBinRel)
		if info, err := os.Stat(adjacent); err == nil && !info.IsDir() {
			var extraEnv []string
			if cefDir != "" {
				extraEnv = append(extraEnv, "CEF_PATH="+cefDir)
				extraEnv = append(extraEnv, platformExtraEnv(bundle)...)
			}
			return &InstalledEngine{
				Version:    ver,
				BundleDir:  bundle,
				BinaryPath: adjacent,
				ExtraEnv:   extraEnv,
				CEFDir:     cefDir,
				Bundled:    true,
			}
		}
	}
	return nil
}

func (ins *Installer) State() InstallState {
	ins.mu.Lock()
	defer ins.mu.Unlock()
	return ins.state
}

func (ins *Installer) Cancel() {
	ins.mu.Lock()
	cancel := ins.cancel
	ins.cancel = nil
	ins.mu.Unlock()
	if cancel != nil {
		cancel()
	}
}

// StartDownload begins an asynchronous resumable engine install from sourceURL (or
// KEPHAL_BROWSER_ENGINE_SOURCE). Calls onDone when complete.
func (ins *Installer) StartDownload(ctx context.Context, sourceOverride string, onDone func(*InstalledEngine, error)) InstallState {
	src := strings.TrimSpace(sourceOverride)
	if src == "" {
		src = ins.sourceURL
	}
	// Probe the disk before taking the lock used by status polling.
	var installed *InstalledEngine
	if src == "" {
		installed, _ = ResolveInstalledEngine(ins.dataDir)
	}
	ins.mu.Lock()
	if ins.state.Status == EngineDownloading || ins.state.Status == EngineVerifying {
		st := ins.state
		ins.mu.Unlock()
		return st
	}
	// When a browser engine is already bundled alongside the app installation,
	// do not download a duplicate runtime into <dataDir>/browser-engine unless
	// an explicit custom source override was supplied.
	if installed != nil && installed.Bundled {
		ins.state = InstallState{
			Status:     EngineInstalled,
			Version:    installed.Version,
			BinaryPath: installed.BinaryPath,
			Bundled:    true,
		}
		st := ins.state
		ins.mu.Unlock()
		if onDone != nil {
			go onDone(installed, nil)
		}
		return st
	}
	dlCtx, cancel := context.WithCancel(ctx)
	ins.cancel = cancel
	chromiumManifest := strings.TrimSpace(os.Getenv("KEPHAL_CHROMIUM_MANIFEST_URL"))
	cefIndexURL := strings.TrimSpace(os.Getenv("KEPHAL_CEF_INDEX_URL"))
	if cefIndexURL == "" {
		cefIndexURL = DefaultSpotifyCEFIndexURL
	}
	displaySrc := src
	if displaySrc == "" {
		if chromiumManifest != "" {
			displaySrc = chromiumManifest
		} else {
			displaySrc = cefIndexURL
		}
	}
	ins.state = InstallState{Status: EngineDownloading, SourceURL: displaySrc}
	st := ins.state
	ins.mu.Unlock()

	go func() {
		defer cancel()
		var eng *InstalledEngine
		var err error
		if src != "" {
			eng, err = ins.installSync(dlCtx, src)
		} else if chromiumManifest != "" {
			eng, err = ins.installOfficialChromium(dlCtx, chromiumManifest)
		} else {
			eng, err = ins.installOfficialCEF(dlCtx, cefIndexURL)
		}
		ins.mu.Lock()
		ins.cancel = nil
		if err != nil {
			ins.state.Status = EngineFailed
			ins.state.Error = err.Error()
		} else {
			ins.state = InstallState{
				Status:     EngineInstalled,
				Version:    eng.Version,
				BinaryPath: eng.BinaryPath,
				SourceURL:  displaySrc,
			}
		}
		ins.mu.Unlock()
		if onDone != nil {
			onDone(eng, err)
		}
	}()
	return st
}

func spotifyCEFPlatform() (string, error) {
	switch TargetKey() {
	case "windows-amd64":
		return "windows64", nil
	case "windows-arm64":
		return "windowsarm64", nil
	case "darwin-arm64":
		return "macosarm64", nil
	case "darwin-amd64":
		return "macosx64", nil
	case "linux-amd64":
		return "linux64", nil
	case "linux-arm64":
		return "linuxarm64", nil
	default:
		return "", fmt.Errorf("official Spotify CEF is not published for %s", TargetKey())
	}
}

// installOfficialCEF downloads Spotify's official CEF 158 minimal distribution
// (.tar.bz2) with HTTP Range resume and SHA-1 verification, extracts runtime
// binaries/resources using pure-Go compress/bzip2 + archive/tar, and pairs them
// with Kephal's pure-Go CEF sidecar binary.
func (ins *Installer) installOfficialCEF(ctx context.Context, indexURL string) (*InstalledEngine, error) {
	plat, err := spotifyCEFPlatform()
	if err != nil {
		return nil, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, indexURL, nil)
	if err != nil {
		return nil, err
	}
	resp, err := ins.httpClient.Do(req)
	if err != nil {
		return nil, fmt.Errorf("fetch Spotify CEF index: %w", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return nil, fmt.Errorf("Spotify CEF index returned HTTP %d", resp.StatusCode)
	}

	type cefFile struct {
		Type string `json:"type"`
		Name string `json:"name"`
		Size int64  `json:"size"`
		SHA1 string `json:"sha1"`
	}
	type cefVersion struct {
		CEFVersion      string    `json:"cef_version"`
		ChromiumVersion string    `json:"chromium_version"`
		Channel         string    `json:"channel"`
		Files           []cefFile `json:"files"`
	}
	type cefPlat struct {
		Versions []cefVersion `json:"versions"`
	}
	var all map[string]cefPlat
	if err := json.NewDecoder(io.LimitReader(resp.Body, 32<<20)).Decode(&all); err != nil {
		return nil, fmt.Errorf("decode Spotify CEF index: %w", err)
	}
	platData, ok := all[plat]
	if !ok || len(platData.Versions) == 0 {
		return nil, fmt.Errorf("no Spotify CEF versions published for platform %s", plat)
	}

	var chosenVer cefVersion
	var chosenFile cefFile
	pick := func(wantStable bool) bool {
		for _, v := range platData.Versions {
			if !strings.HasPrefix(v.CEFVersion, TargetCEFMajor) {
				continue
			}
			if wantStable && v.Channel != "stable" {
				continue
			}
			for _, f := range v.Files {
				if f.Type == "minimal" && strings.TrimSpace(f.Name) != "" {
					chosenVer = v
					chosenFile = f
					return true
				}
			}
		}
		return false
	}
	if !pick(true) && !pick(false) {
		return nil, fmt.Errorf("no Spotify CEF %sx minimal build found for %s", strings.TrimSuffix(TargetCEFMajor, "."), plat)
	}

	chrVer := strings.TrimSpace(chosenVer.ChromiumVersion)
	if chrVer == "" {
		// Fall back to CEF build triple before '+' (e.g. "158.0.6")
		chrVer = strings.SplitN(chosenVer.CEFVersion, "+", 2)[0]
	}
	engVer := fmt.Sprintf("%s.%d", chrVer, EngineRevision)
	if current, err := ResolveInstalledEngine(ins.dataDir); err == nil &&
		current.CEFDir != "" && strings.HasPrefix(current.Version, TargetCEFMajor) &&
		compareEngineVersions(current.Version, engVer) >= 0 {
		return current, nil
	}

	archiveURL := url.PathEscape(strings.TrimSpace(chosenFile.Name))
	if base, berr := url.Parse(indexURL); berr == nil {
		if ref, rerr := url.Parse(archiveURL); rerr == nil {
			archiveURL = base.ResolveReference(ref).String()
		}
	}

	root := EnginesRoot(ins.dataDir)
	if err := os.MkdirAll(root, 0o700); err != nil {
		return nil, err
	}
	partPath := filepath.Join(root, ".download-cef-"+engVer+".tar.bz2.part")
	if err := ins.downloadResumable(ctx, archiveURL, partPath, chosenFile.Size); err != nil {
		return nil, err
	}

	ins.mu.Lock()
	ins.state.Status = EngineVerifying
	ins.mu.Unlock()

	if expectedSHA1 := strings.ToLower(strings.TrimSpace(chosenFile.SHA1)); expectedSHA1 != "" {
		gotSHA1, err := sha1File(partPath)
		if err != nil {
			return nil, err
		}
		if gotSHA1 != expectedSHA1 {
			_ = os.Remove(partPath)
			return nil, fmt.Errorf("Spotify CEF archive SHA-1 mismatch: got %s, want %s", gotSHA1, expectedSHA1)
		}
	}

	stageDir := filepath.Join(root, fmt.Sprintf("stage-cef-%s-%d", engVer, time.Now().UnixNano()))
	bundleStage := filepath.Join(stageDir, EngineBundleName)
	if err := os.MkdirAll(bundleStage, 0o700); err != nil {
		return nil, err
	}
	defer os.RemoveAll(stageDir)

	if err := safeExtractSpotifyCEFTarBz2(partPath, bundleStage); err != nil {
		return nil, fmt.Errorf("extract Spotify CEF archive: %w", err)
	}
	cefDir := findBundledCEF(bundleStage)
	if cefDir == "" {
		return nil, errors.New("extracted Spotify CEF archive missing libcef runtime")
	}

	// Assemble platform bundle metadata & helper apps (on macOS, populates Info.plist,
	// Contents/MacOS/kephal-browser-engine, and the 5 Helper.app bundles).
	if err := prepareInstalledEngineBundle(bundleStage, engVer, root); err != nil {
		return nil, err
	}
	if runtime.GOOS != "darwin" {
		// Copy companion pure-Go kephal-browser-engine sidecar into the bundle if present.
		stagedBin := filepath.Join(bundleStage, EngineBinRel)
		if comp := findCompanionEngineBinary(root); comp != "" {
			if err := copyExecutableFile(comp, stagedBin); err != nil {
				return nil, fmt.Errorf("copy sidecar binary: %w", err)
			}
		}
	}

	cefRel := "."
	if r, rerr := filepath.Rel(bundleStage, cefDir); rerr == nil && r != "" {
		cefRel = filepath.ToSlash(r)
	}
	metaBytes, _ := json.MarshalIndent(portableEngineMeta{
		Version:    engVer,
		CEFVersion: chosenVer.CEFVersion,
		CEFRel:     cefRel,
	}, "", "  ")
	if err := os.WriteFile(filepath.Join(bundleStage, "engine.json"), metaBytes, 0o600); err != nil {
		return nil, err
	}

	finalDir := filepath.Join(root, engVer)
	_ = os.RemoveAll(finalDir)
	if err := os.Rename(stageDir, finalDir); err != nil {
		return nil, fmt.Errorf("install CEF engine into %s: %w", finalDir, err)
	}
	_ = os.Remove(partPath)

	finalBundle := filepath.Join(finalDir, EngineBundleName)
	finalCEFDir := filepath.Clean(filepath.Join(finalBundle, filepath.FromSlash(cefRel)))
	var extraArgs []string
	extraEnv := append([]string{"CEF_PATH=" + finalCEFDir}, platformExtraEnv(finalBundle)...)
	binPath := filepath.Join(finalBundle, EngineBinRel)
	if exe, eerr := os.Executable(); runtime.GOOS != "darwin" && eerr == nil && !isGoTestBinary(exe) {
		binPath = exe
		extraArgs = []string{"browser-engine"}
	} else if _, serr := os.Stat(binPath); serr != nil {
		if comp := findCompanionEngineBinary(root); comp != "" {
			binPath = comp
		} else if eerr == nil && runtime.GOOS != "darwin" {
			binPath = exe
			extraArgs = []string{"browser-engine"}
		} else {
			return nil, fmt.Errorf("browser engine executable missing after install: %w", serr)
		}
	}
	return &InstalledEngine{
		Version:    engVer,
		BundleDir:  finalBundle,
		BinaryPath: binPath,
		ExtraArgs:  extraArgs,
		ExtraEnv:   extraEnv,
		CEFDir:     finalCEFDir,
	}, nil
}

func sha1File(path string) (string, error) {
	f, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer f.Close()
	h := sha1.New()
	if _, err := io.Copy(h, f); err != nil {
		return "", err
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

func copyExecutableFile(src, dst string) error {
	if err := os.MkdirAll(filepath.Dir(dst), 0o755); err != nil {
		return err
	}
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer in.Close()
	out, err := os.OpenFile(dst, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o755)
	if err != nil {
		return err
	}
	_, copyErr := io.Copy(out, in)
	closeErr := out.Close()
	if copyErr != nil {
		return copyErr
	}
	return closeErr
}

// safeExtractSpotifyCEFTarBz2 extracts runtime Release/* and Resources/* files
// from an official Spotify CEF minimal .tar.bz2 archive using pure-Go stdlib
// compress/bzip2 + archive/tar, rejecting path traversal and unsafe links.
func safeExtractSpotifyCEFTarBz2(archivePath, bundleDir string) error {
	f, err := os.Open(archivePath)
	if err != nil {
		return err
	}
	defer f.Close()
	absDest, err := filepath.Abs(bundleDir)
	if err != nil {
		return err
	}
	tr := tar.NewReader(bzip2.NewReader(f))
	allowSymlinks := runtime.GOOS != "windows"
	for {
		hdr, err := tr.Next()
		if err == io.EOF {
			return nil
		}
		if err != nil {
			return err
		}
		norm := strings.TrimPrefix(strings.ReplaceAll(hdr.Name, "\\", "/"), "./")
		slash := strings.IndexByte(norm, '/')
		if slash < 0 || slash == len(norm)-1 {
			continue
		}
		inner := norm[slash+1:]
		var relDest string
		switch {
		case runtime.GOOS == "darwin" && strings.HasPrefix(inner, "Release/Chromium Embedded Framework.framework/"):
			relDest = "Contents/Frameworks/" + strings.TrimPrefix(inner, "Release/")
		case strings.HasPrefix(inner, "Release/"):
			sub := strings.TrimPrefix(inner, "Release/")
			lower := strings.ToLower(filepath.Base(sub))
			if strings.HasSuffix(lower, ".lib") || lower == "bootstrap.exe" || lower == "bootstrapc.exe" {
				continue
			}
			relDest = sub
		case strings.HasPrefix(inner, "Resources/"):
			relDest = strings.TrimPrefix(inner, "Resources/")
		case inner == "CREDITS.html" || inner == "LICENSE.txt":
			relDest = inner
		default:
			continue
		}
		if relDest == "" || strings.HasSuffix(relDest, "/") {
			if hdr.Typeflag == tar.TypeDir && relDest != "" {
				target, perr := safeJoinArchivePath(absDest, relDest)
				if perr != nil {
					return perr
				}
				if err := os.MkdirAll(target, 0o755); err != nil {
					return err
				}
			}
			continue
		}
		target, err := safeJoinArchivePath(absDest, relDest)
		if err != nil {
			return err
		}
		switch hdr.Typeflag {
		case tar.TypeDir:
			if err := os.MkdirAll(target, 0o755); err != nil {
				return err
			}
		case tar.TypeSymlink:
			if !allowSymlinks {
				return fmt.Errorf("symlinks are forbidden in CEF archive on Windows: %q", hdr.Name)
			}
			linkTarget := strings.TrimSpace(hdr.Linkname)
			if linkTarget == "" || filepath.IsAbs(linkTarget) || strings.HasPrefix(linkTarget, "/") || strings.ContainsRune(linkTarget, 0) {
				return fmt.Errorf("illegal symlink target %q in CEF archive %q", linkTarget, hdr.Name)
			}
			resolved := filepath.Clean(filepath.Join(filepath.Dir(target), filepath.FromSlash(linkTarget)))
			rel, rerr := filepath.Rel(absDest, resolved)
			if rerr != nil || rel == ".." || strings.HasPrefix(rel, ".."+string(os.PathSeparator)) {
				return fmt.Errorf("symlink escapes destination: %q -> %q", hdr.Name, linkTarget)
			}
			if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
				return err
			}
			_ = os.Remove(target)
			if err := os.Symlink(linkTarget, target); err != nil {
				return err
			}
		case tar.TypeReg:
			if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
				return err
			}
			mode := os.FileMode(0o644)
			if hdr.Mode&0o111 != 0 {
				mode = 0o755
			}
			out, err := os.OpenFile(target, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, mode)
			if err != nil {
				return err
			}
			_, copyErr := io.Copy(out, tr)
			closeErr := out.Close()
			if copyErr != nil {
				return copyErr
			}
			if closeErr != nil {
				return closeErr
			}
		case tar.TypeXHeader, tar.TypeXGlobalHeader:
			continue
		default:
			return fmt.Errorf("unsupported tar entry type %d (%q)", hdr.Typeflag, hdr.Name)
		}
	}
}

func chromeForTestingPlatform() (string, error) {
	switch TargetKey() {
	case "windows-amd64":
		return "win64", nil
	case "windows-386":
		return "win32", nil
	case "darwin-arm64":
		return "mac-arm64", nil
	case "darwin-amd64":
		return "mac-x64", nil
	case "linux-amd64":
		return "linux64", nil
	default:
		return "", fmt.Errorf("official portable Chromium is not published for %s", TargetKey())
	}
}

// installOfficialChromium downloads Google's official Chrome for Testing portable
// Chromium build with HTTP Range resume, safely extracts it into the Kephal dataDir,
// and wires it to Kephal's built-in pure-Go browser-engine sidecar.
func (ins *Installer) installOfficialChromium(ctx context.Context, manifestURL string) (*InstalledEngine, error) {
	plat, err := chromeForTestingPlatform()
	if err != nil {
		return nil, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, manifestURL, nil)
	if err != nil {
		return nil, err
	}
	resp, err := ins.httpClient.Do(req)
	if err != nil {
		return nil, fmt.Errorf("fetch Chromium release manifest: %w", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return nil, fmt.Errorf("Chromium release manifest returned HTTP %d", resp.StatusCode)
	}
	var manifest struct {
		Channels struct {
			Stable struct {
				Version   string `json:"version"`
				Downloads struct {
					Chrome []struct {
						Platform string `json:"platform"`
						URL      string `json:"url"`
					} `json:"chrome"`
				} `json:"downloads"`
			} `json:"Stable"`
		} `json:"channels"`
	}
	if err := json.NewDecoder(io.LimitReader(resp.Body, 4<<20)).Decode(&manifest); err != nil {
		return nil, fmt.Errorf("decode Chromium release manifest: %w", err)
	}
	chromeVer := strings.TrimSpace(manifest.Channels.Stable.Version)
	var zipURL string
	for _, d := range manifest.Channels.Stable.Downloads.Chrome {
		if d.Platform == plat {
			zipURL = strings.TrimSpace(d.URL)
			break
		}
	}
	if chromeVer == "" || zipURL == "" {
		return nil, fmt.Errorf("no official Chromium download found for platform %s", plat)
	}

	engVer := fmt.Sprintf("%s.%d", chromeVer, EngineRevision)
	root := EnginesRoot(ins.dataDir)
	if err := os.MkdirAll(root, 0o700); err != nil {
		return nil, err
	}
	partPath := filepath.Join(root, ".download-chromium-"+engVer+".zip.part")
	if err := ins.downloadResumable(ctx, zipURL, partPath, 0); err != nil {
		return nil, err
	}

	ins.mu.Lock()
	ins.state.Status = EngineVerifying
	ins.mu.Unlock()

	stageDir := filepath.Join(root, fmt.Sprintf("stage-%s-%d", engVer, time.Now().UnixNano()))
	bundleStage := filepath.Join(stageDir, EngineBundleName)
	chromiumDir := filepath.Join(bundleStage, "chromium")
	if err := os.MkdirAll(chromiumDir, 0o700); err != nil {
		return nil, err
	}
	defer os.RemoveAll(stageDir)

	if err := safeExtractChromiumZip(partPath, chromiumDir); err != nil {
		return nil, fmt.Errorf("extract Chromium archive: %w", err)
	}
	chrPath := findBundledChromium(bundleStage)
	if chrPath == "" {
		return nil, errors.New("extracted Chromium archive missing browser executable")
	}
	rel, err := filepath.Rel(bundleStage, chrPath)
	if err != nil {
		return nil, err
	}
	metaBytes, _ := json.MarshalIndent(portableEngineMeta{
		Version:     engVer,
		ChromiumRel: filepath.ToSlash(rel),
	}, "", "  ")
	if err := os.WriteFile(filepath.Join(bundleStage, "engine.json"), metaBytes, 0o600); err != nil {
		return nil, err
	}

	finalDir := filepath.Join(root, engVer)
	_ = os.RemoveAll(finalDir)
	if err := os.Rename(stageDir, finalDir); err != nil {
		return nil, fmt.Errorf("install Chromium engine into %s: %w", finalDir, err)
	}
	_ = os.Remove(partPath)

	finalBundle := filepath.Join(finalDir, EngineBundleName)
	finalChr := filepath.Join(finalBundle, filepath.FromSlash(rel))
	exe, _ := os.Executable()
	return &InstalledEngine{
		Version:      engVer,
		BundleDir:    finalBundle,
		BinaryPath:   exe,
		ExtraArgs:    []string{"browser-engine"},
		ExtraEnv:     []string{"KEPHAL_CHROMIUM_BIN=" + finalChr},
		ChromiumPath: finalChr,
	}, nil
}

func (ins *Installer) installSync(ctx context.Context, indexURL string) (*InstalledEngine, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, indexURL, nil)
	if err != nil {
		return nil, err
	}
	resp, err := ins.httpClient.Do(req)
	if err != nil {
		return nil, fmt.Errorf("fetch engine index: %w", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return nil, fmt.Errorf("engine index returned HTTP %d", resp.StatusCode)
	}
	var idx EngineIndex
	if err := json.NewDecoder(io.LimitReader(resp.Body, 1<<20)).Decode(&idx); err != nil {
		return nil, fmt.Errorf("decode engine index: %w", err)
	}
	if !versionAccepted(idx.Version) {
		return nil, fmt.Errorf("engine version %q does not match expected revision %d", idx.Version, EngineRevision)
	}
	target, ok := idx.Targets[TargetKey()]
	if !ok || strings.TrimSpace(target.URL) == "" {
		return nil, fmt.Errorf("no browser engine published for %s", TargetKey())
	}
	expectedHash := strings.ToLower(strings.TrimSpace(target.SHA256))
	if len(expectedHash) != 64 {
		return nil, errors.New("engine index missing valid 64-hex SHA-256")
	}

	archiveURL := strings.TrimSpace(target.URL)
	if base, berr := url.Parse(indexURL); berr == nil {
		if ref, rerr := url.Parse(archiveURL); rerr == nil {
			archiveURL = base.ResolveReference(ref).String()
		}
	}

	root := EnginesRoot(ins.dataDir)
	if err := os.MkdirAll(root, 0700); err != nil {
		return nil, err
	}
	partPath := filepath.Join(root, ".download-"+idx.Version+".part")
	if err := ins.downloadResumable(ctx, archiveURL, partPath, target.Size); err != nil {
		return nil, err
	}

	ins.mu.Lock()
	ins.state.Status = EngineVerifying
	ins.mu.Unlock()

	gotHash, err := sha256File(partPath)
	if err != nil {
		return nil, err
	}
	if gotHash != expectedHash {
		_ = os.Remove(partPath)
		return nil, fmt.Errorf("engine archive SHA-256 mismatch: got %s, want %s", gotHash, expectedHash)
	}

	stageDir := filepath.Join(root, fmt.Sprintf("stage-%s-%d", idx.Version, time.Now().UnixNano()))
	if err := os.MkdirAll(stageDir, 0700); err != nil {
		return nil, err
	}
	defer os.RemoveAll(stageDir)

	format := strings.ToLower(strings.TrimSpace(target.Format))
	if format == "" {
		if strings.HasSuffix(strings.ToLower(target.URL), ".zip") {
			format = "zip"
		} else {
			format = "tar.gz"
		}
	}
	switch format {
	case "zip":
		if err := SafeExtractZip(partPath, stageDir); err != nil {
			return nil, fmt.Errorf("extract zip: %w", err)
		}
	case "tar.gz", "tgz":
		if err := SafeExtractTarGz(partPath, stageDir); err != nil {
			return nil, fmt.Errorf("extract tar.gz: %w", err)
		}
	default:
		return nil, fmt.Errorf("unsupported engine archive format %q", format)
	}

	stagedBundle := filepath.Join(stageDir, EngineBundleName)
	if err := VerifyEngineTrust(stagedBundle, ins.trustRule); err != nil {
		return nil, fmt.Errorf("engine trust check failed: %w", err)
	}
	stagedBin := filepath.Join(stagedBundle, EngineBinRel)
	if info, err := os.Stat(stagedBin); err != nil || info.IsDir() {
		return nil, fmt.Errorf("unpacked engine missing executable %s", EngineBinRel)
	}

	finalDir := filepath.Join(root, idx.Version)
	_ = os.RemoveAll(finalDir)
	if err := os.Rename(stageDir, finalDir); err != nil {
		return nil, fmt.Errorf("install engine into %s: %w", finalDir, err)
	}
	_ = os.Remove(partPath)

	return &InstalledEngine{
		Version:    idx.Version,
		BundleDir:  filepath.Join(finalDir, EngineBundleName),
		BinaryPath: filepath.Join(finalDir, EngineBundleName, EngineBinRel),
	}, nil
}

func (ins *Installer) downloadResumable(ctx context.Context, rawURL, partPath string, total int64) error {
	var offset int64
	if info, err := os.Stat(partPath); err == nil {
		offset = info.Size()
		if total > 0 && offset > total {
			_ = os.Remove(partPath)
			offset = 0
		}
		if total > 0 && offset == total {
			ins.mu.Lock()
			ins.state.DownloadedBytes = offset
			ins.state.TotalBytes = total
			ins.mu.Unlock()
			return nil
		}
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, rawURL, nil)
	if err != nil {
		return err
	}
	if offset > 0 {
		req.Header.Set("Range", fmt.Sprintf("bytes=%d-", offset))
	}
	resp, err := ins.httpClient.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()

	flags := os.O_CREATE | os.O_WRONLY
	switch resp.StatusCode {
	case http.StatusPartialContent:
		flags |= os.O_APPEND
		if total <= 0 {
			if cr := resp.Header.Get("Content-Range"); cr != "" {
				if slash := strings.LastIndexByte(cr, '/'); slash >= 0 {
					if n, perr := strconv.ParseInt(strings.TrimSpace(cr[slash+1:]), 10, 64); perr == nil && n > 0 {
						total = n
					}
				}
			} else if resp.ContentLength > 0 {
				total = offset + resp.ContentLength
			}
		}
	case http.StatusOK:
		offset = 0
		flags |= os.O_TRUNC
		if resp.ContentLength > 0 {
			total = resp.ContentLength
		}
	case http.StatusRequestedRangeNotSatisfiable:
		if cr := resp.Header.Get("Content-Range"); cr != "" {
			if slash := strings.LastIndexByte(cr, '/'); slash >= 0 {
				if n, perr := strconv.ParseInt(strings.TrimSpace(cr[slash+1:]), 10, 64); perr == nil && n > 0 && offset == n {
					ins.mu.Lock()
					ins.state.DownloadedBytes = offset
					ins.state.TotalBytes = n
					ins.mu.Unlock()
					return nil
				}
			}
		}
		_ = os.Remove(partPath)
		return fmt.Errorf("engine download returned HTTP %d", resp.StatusCode)
	default:
		return fmt.Errorf("engine download returned HTTP %d", resp.StatusCode)
	}
	f, err := os.OpenFile(partPath, flags, 0600)
	if err != nil {
		return err
	}
	defer f.Close()

	buf := make([]byte, 256*1024)
	downloaded := offset
	for {
		n, rerr := resp.Body.Read(buf)
		if n > 0 {
			if _, werr := f.Write(buf[:n]); werr != nil {
				return werr
			}
			downloaded += int64(n)
			ins.mu.Lock()
			ins.state.DownloadedBytes = downloaded
			ins.state.TotalBytes = total
			ins.mu.Unlock()
		}
		if rerr == io.EOF {
			return nil
		}
		if rerr != nil {
			return rerr
		}
	}
}

func sha256File(path string) (string, error) {
	f, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer f.Close()
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return "", err
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

// safeJoinArchivePath rejects absolute paths, "..", NUL bytes, and Windows device names.
func safeJoinArchivePath(destDir, entryName string) (string, error) {
	norm := strings.ReplaceAll(entryName, "\\", "/")
	norm = strings.TrimPrefix(norm, "./")
	if norm == "" || strings.HasPrefix(norm, "/") || strings.ContainsRune(norm, 0) {
		return "", fmt.Errorf("illegal archive path %q", entryName)
	}
	for _, seg := range strings.Split(strings.TrimSuffix(norm, "/"), "/") {
		if seg == "" || seg == "." || seg == ".." || strings.Contains(seg, ":") {
			return "", fmt.Errorf("illegal archive path segment %q in %q", seg, entryName)
		}
		stem := seg
		if dot := strings.IndexByte(seg, '.'); dot >= 0 {
			stem = seg[:dot]
		}
		if policy.IsWindowsDeviceName(stem) {
			return "", fmt.Errorf("reserved Windows device name %q in archive", seg)
		}
	}
	target := filepath.Join(destDir, filepath.FromSlash(norm))
	rel, err := filepath.Rel(destDir, target)
	if err != nil || rel == ".." || strings.HasPrefix(rel, ".."+string(os.PathSeparator)) {
		return "", fmt.Errorf("archive path escapes destination: %q", entryName)
	}
	return target, nil
}

// SafeExtractTarGz extracts plain files & directories from a .tar.gz archive,
// refusing symlinks, hardlinks, device nodes, and path traversal.
func SafeExtractTarGz(archivePath, destDir string) error {
	f, err := os.Open(archivePath)
	if err != nil {
		return err
	}
	defer f.Close()
	gz, err := gzip.NewReader(f)
	if err != nil {
		return err
	}
	defer gz.Close()
	tr := tar.NewReader(gz)
	for {
		hdr, err := tr.Next()
		if err == io.EOF {
			return nil
		}
		if err != nil {
			return err
		}
		target, err := safeJoinArchivePath(destDir, hdr.Name)
		if err != nil {
			return err
		}
		switch hdr.Typeflag {
		case tar.TypeDir:
			if err := os.MkdirAll(target, 0755); err != nil {
				return err
			}
		case tar.TypeReg:
			if err := os.MkdirAll(filepath.Dir(target), 0755); err != nil {
				return err
			}
			mode := os.FileMode(0644)
			if hdr.Mode&0111 != 0 {
				mode = 0755
			}
			out, err := os.OpenFile(target, os.O_CREATE|os.O_WRONLY|os.O_EXCL, mode)
			if err != nil {
				return err
			}
			_, copyErr := io.Copy(out, tr)
			closeErr := out.Close()
			if copyErr != nil {
				return copyErr
			}
			if closeErr != nil {
				return closeErr
			}
		default:
			return fmt.Errorf("unsupported tar entry type %d (%q)", hdr.Typeflag, hdr.Name)
		}
	}
}

// SafeExtractZip extracts plain files & directories from a .zip archive,
// refusing symlinks and path traversal.
func SafeExtractZip(archivePath, destDir string) error {
	return extractZip(archivePath, destDir, false)
}

// safeExtractChromiumZip extracts official Chrome for Testing archives. On macOS,
// Chromium .app bundles legitimately rely on relative intra-bundle symlinks
// (e.g. Frameworks/.../Versions/Current); absolute targets or any target resolving
// outside destDir are still strictly rejected.
func safeExtractChromiumZip(archivePath, destDir string) error {
	return extractZip(archivePath, destDir, runtime.GOOS != "windows")
}

func extractZip(archivePath, destDir string, allowInternalSymlinks bool) error {
	zr, err := zip.OpenReader(archivePath)
	if err != nil {
		return err
	}
	defer zr.Close()
	absDest, err := filepath.Abs(destDir)
	if err != nil {
		return err
	}
	for _, zf := range zr.File {
		target, err := safeJoinArchivePath(absDest, zf.Name)
		if err != nil {
			return err
		}
		if zf.Mode()&os.ModeSymlink != 0 {
			if !allowInternalSymlinks {
				return fmt.Errorf("symlinks are forbidden in engine archive: %q", zf.Name)
			}
			rc, err := zf.Open()
			if err != nil {
				return err
			}
			linkBytes, rerr := io.ReadAll(io.LimitReader(rc, 4096))
			_ = rc.Close()
			if rerr != nil {
				return rerr
			}
			linkTarget := strings.TrimSpace(string(linkBytes))
			if linkTarget == "" || filepath.IsAbs(linkTarget) || strings.HasPrefix(linkTarget, "/") || strings.ContainsRune(linkTarget, 0) {
				return fmt.Errorf("illegal symlink target %q in archive %q", linkTarget, zf.Name)
			}
			resolved := filepath.Clean(filepath.Join(filepath.Dir(target), filepath.FromSlash(linkTarget)))
			rel, rerr := filepath.Rel(absDest, resolved)
			if rerr != nil || rel == ".." || strings.HasPrefix(rel, ".."+string(os.PathSeparator)) {
				return fmt.Errorf("symlink escapes destination: %q -> %q", zf.Name, linkTarget)
			}
			if err := os.MkdirAll(filepath.Dir(target), 0755); err != nil {
				return err
			}
			if err := os.Symlink(linkTarget, target); err != nil {
				return err
			}
			continue
		}
		if zf.FileInfo().IsDir() {
			if err := os.MkdirAll(target, 0755); err != nil {
				return err
			}
			continue
		}
		if err := os.MkdirAll(filepath.Dir(target), 0755); err != nil {
			return err
		}
		rc, err := zf.Open()
		if err != nil {
			return err
		}
		mode := os.FileMode(0644)
		if zf.Mode()&0111 != 0 {
			mode = 0755
		}
		out, err := os.OpenFile(target, os.O_CREATE|os.O_WRONLY|os.O_EXCL, mode)
		if err != nil {
			_ = rc.Close()
			return err
		}
		_, copyErr := io.Copy(out, rc)
		closeErr := out.Close()
		_ = rc.Close()
		if copyErr != nil {
			return copyErr
		}
		if closeErr != nil {
			return closeErr
		}
	}
	return nil
}
