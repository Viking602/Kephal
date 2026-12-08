package updater

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"time"

	"kephal/internal/buildinfo"
	"kephal/internal/domain"
)

const (
	defaultCacheTTL        = 15 * time.Minute
	downloadProgressStride = 64 * 1024
	downloadProgressTick   = 80 * time.Millisecond
)

// Options configures a Manager instance. Zero fields use production buildinfo defaults.
type Options struct {
	DataDir        string
	Repo           string
	APIBase        string
	CurrentVersion string
	Channel        string
	GOOS           string
	GOARCH         string
	ExecutablePath string
	HTTPClient     *http.Client
	DownloadClient *http.Client
	CacheTTL       time.Duration
	OnChange       func()
}

// Manager checks GitHub Releases for newer versions of Kephal, downloads matched
// release assets with SHA-256 verification, and stages platform-native upgrades.
type Manager struct {
	dataDir        string
	repo           string
	releasesURL    string
	apiBase        string
	currentVersion string
	channel        string
	isDev          bool
	goos           string
	goarch         string
	exePath        string
	httpClient     *http.Client
	downloadClient *http.Client
	cacheTTL       time.Duration
	onChange       func()

	mu          sync.Mutex
	check       domain.AppUpdateCheckInfo
	checkedAt   time.Time
	cachedETag  string
	cachedRel   []githubRelease
	checking    bool
	job         domain.AppUpdateJob
	jobSeq      int64
	cancelJob   context.CancelFunc
	checkConfig domain.UpdaterConfig
}

// NewManager creates a ready-to-use GitHub Release updater manager.
func NewManager(opts Options) *Manager {
	repo := strings.TrimSpace(opts.Repo)
	if repo == "" {
		repo = buildinfo.GitHubRepo()
	}
	curVer := strings.TrimSpace(opts.CurrentVersion)
	if curVer == "" {
		curVer = buildinfo.Version()
	}
	if norm := NormalizeVersion(curVer); norm != "" {
		curVer = norm
	}
	ch := strings.TrimSpace(opts.Channel)
	if ch == "" {
		ch = buildinfo.Channel()
	}
	goos := strings.TrimSpace(opts.GOOS)
	if goos == "" {
		goos = runtime.GOOS
	}
	goarch := strings.TrimSpace(opts.GOARCH)
	if goarch == "" {
		goarch = runtime.GOARCH
	}
	exePath := strings.TrimSpace(opts.ExecutablePath)
	if exePath == "" {
		exePath = buildinfo.ExecutablePath()
	}
	httpClient := opts.HTTPClient
	if httpClient == nil {
		httpClient = &http.Client{Timeout: 15 * time.Second}
	}
	downloadClient := opts.DownloadClient
	if downloadClient == nil {
		downloadClient = &http.Client{Timeout: 0} // bounded by job context
	}
	cacheTTL := opts.CacheTTL
	if cacheTTL <= 0 {
		cacheTTL = defaultCacheTTL
	}
	releasesURL := "https://github.com/" + repo + "/releases"
	m := &Manager{
		dataDir:        strings.TrimSpace(opts.DataDir),
		repo:           repo,
		releasesURL:    releasesURL,
		apiBase:        resolveGitHubAPIBase(opts.APIBase),
		currentVersion: curVer,
		channel:        ch,
		isDev:          ch == buildinfo.ChannelDev,
		goos:           goos,
		goarch:         goarch,
		exePath:        exePath,
		httpClient:     httpClient,
		downloadClient: downloadClient,
		cacheTTL:       cacheTTL,
		onChange:       opts.OnChange,
		check: domain.AppUpdateCheckInfo{
			Status:         "idle",
			CurrentVersion: curVer,
			Channel:        ch,
			Platform:       goos + "/" + goarch,
			Repo:           repo,
			ReleasesURL:    releasesURL,
		},
		job: domain.AppUpdateJob{
			Status: "idle",
		},
	}
	return m
}

// SetConfig updates persisted updater preferences (e.g. IncludePrerelease).
func (m *Manager) SetConfig(cfg domain.UpdaterConfig) {
	m.mu.Lock()
	changed := m.checkConfig.IncludePrerelease != cfg.IncludePrerelease
	m.checkConfig = domain.NormalizeUpdaterConfig(cfg)
	if changed {
		m.checkedAt = time.Time{}
	}
	m.mu.Unlock()
}

// Status returns a deep-copied snapshot of the current check info and download/install job.
func (m *Manager) Status() domain.AppUpdateState {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.snapshotLocked()
}

// HasActiveJob reports whether a download/verification/install job is currently in flight.
func (m *Manager) HasActiveJob() bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	switch m.job.Status {
	case "downloading", "verifying", "installing":
		return true
	default:
		return false
	}
}

func (m *Manager) snapshotLocked() domain.AppUpdateState {
	chk := m.check
	if chk.Latest != nil {
		relCopy := *chk.Latest
		if relCopy.Asset != nil {
			assetCopy := *relCopy.Asset
			relCopy.Asset = &assetCopy
		}
		chk.Latest = &relCopy
	}
	return domain.AppUpdateState{
		Check: chk,
		Job:   m.job,
	}
}

func (m *Manager) notify() {
	if m.onChange != nil {
		m.onChange()
	}
}

// Check queries GitHub Releases for the latest release matching the active channel/prerelease
// policy. Results are cached for cacheTTL unless force is true.
func (m *Manager) Check(ctx context.Context, force bool, includePrerelease *bool) domain.AppUpdateState {
	m.mu.Lock()
	incPre := m.checkConfig.IncludePrerelease || m.isDev
	if includePrerelease != nil {
		incPre = *includePrerelease
	}
	if !force &&
		!m.checkedAt.IsZero() &&
		time.Since(m.checkedAt) < m.cacheTTL &&
		m.check.Error == "" &&
		m.check.IncludePrerelease == incPre &&
		m.check.Status != "idle" {
		snap := m.snapshotLocked()
		m.mu.Unlock()
		return snap
	}
	etag := m.cachedETag
	cachedReleases := append([]githubRelease(nil), m.cachedRel...)
	m.checking = true
	m.mu.Unlock()

	res, err := m.fetchGitHubReleases(ctx, etag)
	now := time.Now().UTC()

	var releases []githubRelease
	if err == nil {
		if res.notModified {
			releases = cachedReleases
		} else {
			releases = res.releases
		}
	}

	next := domain.AppUpdateCheckInfo{
		CurrentVersion:    m.currentVersion,
		Channel:           m.channel,
		Platform:          m.goos + "/" + m.goarch,
		Repo:              m.repo,
		ReleasesURL:       m.releasesURL,
		IncludePrerelease: incPre,
		CheckedAt:         now.Format(time.RFC3339),
	}

	if err != nil {
		next.Status = "error"
		next.Error = err.Error()
		m.mu.Lock()
		// Preserve last known release info if a background refresh fails transiently.
		if m.check.Latest != nil {
			next.Latest = m.check.Latest
			next.UpdateAvailable = m.check.UpdateAvailable
		}
		m.check = next
		m.checking = false
		snap := m.snapshotLocked()
		m.mu.Unlock()
		m.notify()
		return snap
	}

	best, bestVer, found := selectBestRelease(releases, incPre)
	if !found {
		next.Status = "no_releases"
		next.UpdateAvailable = false
	} else {
		relInfo := m.buildReleaseInfo(ctx, best, bestVer)
		next.Latest = relInfo
		if IsNewerVersion(m.currentVersion, bestVer) {
			next.Status = "available"
			next.UpdateAvailable = true
		} else {
			next.Status = "up_to_date"
			next.UpdateAvailable = false
		}
	}

	m.mu.Lock()
	m.check = next
	m.checkedAt = now
	m.cachedETag = res.etag
	m.cachedRel = releases
	m.checking = false
	snap := m.snapshotLocked()
	m.mu.Unlock()
	m.notify()
	return snap
}

// StartDownload launches an asynchronous download, SHA-256 verification, and platform
// installation staging job for the latest parsed GitHub Release.
func (m *Manager) StartDownload(parentCtx context.Context, targetVersion string) (domain.AppUpdateState, error) {
	m.mu.Lock()
	if m.job.Status == "downloading" || m.job.Status == "verifying" || m.job.Status == "installing" {
		snap := m.snapshotLocked()
		m.mu.Unlock()
		return snap, nil
	}
	var rel *domain.AppUpdateRelease
	if m.check.Latest != nil {
		relCopy := *m.check.Latest
		if relCopy.Asset != nil {
			aCopy := *relCopy.Asset
			relCopy.Asset = &aCopy
		}
		rel = &relCopy
	}
	m.mu.Unlock()

	if rel == nil || (targetVersion != "" && NormalizeVersion(targetVersion) != rel.Version) {
		state := m.Check(parentCtx, true, nil)
		if state.Check.Error != "" {
			return state, errors.New(state.Check.Error)
		}
		rel = state.Check.Latest
	}
	if rel == nil {
		return m.Status(), errors.New("no GitHub release is available to download")
	}
	if rel.Asset == nil || strings.TrimSpace(rel.Asset.DownloadURL) == "" {
		return m.Status(), fmt.Errorf("release %s does not include a %s/%s download asset", rel.TagName, m.goos, m.goarch)
	}
	if err := validateDownloadURL(rel.Asset.DownloadURL); err != nil {
		return m.Status(), err
	}

	m.mu.Lock()
	if m.job.Status == "downloading" || m.job.Status == "verifying" || m.job.Status == "installing" {
		snap := m.snapshotLocked()
		m.mu.Unlock()
		return snap, nil
	}
	m.jobSeq++
	jobID := fmt.Sprintf("update-%d", m.jobSeq)
	jobCtx, cancel := context.WithTimeout(parentCtx, 30*time.Minute)
	m.cancelJob = cancel
	m.job = domain.AppUpdateJob{
		ID:            jobID,
		Status:        "downloading",
		TargetVersion: rel.Version,
		AssetName:     rel.Asset.Name,
		TotalBytes:    rel.Asset.Size,
		StartedAt:     time.Now().UTC().Format(time.RFC3339),
		Message:       fmt.Sprintf("Downloading %s…", rel.Asset.Name),
	}
	snap := m.snapshotLocked()
	m.mu.Unlock()
	m.notify()

	go m.runDownloadAndApply(jobCtx, cancel, jobID, *rel)
	return snap, nil
}

// Cancel aborts any active update download/install job.
func (m *Manager) Cancel() domain.AppUpdateState {
	m.mu.Lock()
	cancel := m.cancelJob
	m.mu.Unlock()
	if cancel != nil {
		cancel()
	}
	return m.Status()
}

// Close cancels any in-flight download job cleanly during daemon shutdown.
func (m *Manager) Close() {
	m.Cancel()
}

func validateDownloadURL(raw string) error {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil {
		return fmt.Errorf("invalid asset URL: %w", err)
	}
	scheme := strings.ToLower(u.Scheme)
	if scheme != "https" && scheme != "http" {
		return fmt.Errorf("unsupported download URL scheme %q", u.Scheme)
	}
	if strings.TrimSpace(u.Host) == "" {
		return errors.New("asset URL missing host")
	}
	return nil
}

func safeAssetFileName(name string) (string, error) {
	base := filepath.Base(strings.TrimSpace(name))
	if base == "" || base == "." || base == ".." || strings.ContainsAny(base, `/\`) {
		return "", fmt.Errorf("invalid release asset name %q", name)
	}
	return base, nil
}

func (m *Manager) updatesDir(version string) (string, error) {
	baseDir := m.dataDir
	if baseDir == "" {
		var err error
		baseDir, err = buildinfo.DefaultDataDir()
		if err != nil {
			baseDir = os.TempDir()
		}
	}
	cleanVer := strings.Map(func(r rune) rune {
		if (r >= '0' && r <= '9') || (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || r == '.' || r == '-' || r == '_' {
			return r
		}
		return '_'
	}, version)
	if cleanVer == "" {
		cleanVer = "latest"
	}
	dir := filepath.Join(baseDir, "updates", cleanVer)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return "", err
	}
	return dir, nil
}

func (m *Manager) runDownloadAndApply(ctx context.Context, cancel context.CancelFunc, jobID string, rel domain.AppUpdateRelease) {
	defer cancel()

	finishErr := func(err error) {
		m.mu.Lock()
		if m.job.ID == jobID {
			m.job.FinishedAt = time.Now().UTC().Format(time.RFC3339)
			if errors.Is(ctx.Err(), context.Canceled) {
				m.job.Status = "cancelled"
				m.job.Error = ""
				m.job.Message = "Update cancelled"
			} else {
				m.job.Status = "failed"
				m.job.Error = err.Error()
				m.job.Message = ""
			}
			m.cancelJob = nil
		}
		m.mu.Unlock()
		m.notify()
	}

	asset := rel.Asset
	fileName, err := safeAssetFileName(asset.Name)
	if err != nil {
		finishErr(err)
		return
	}
	destDir, err := m.updatesDir(rel.Version)
	if err != nil {
		finishErr(fmt.Errorf("prepare update directory: %w", err))
		return
	}
	destPath := filepath.Join(destDir, fileName)

	// Reuse a previously downloaded asset if its size & optional SHA-256 already match.
	verified, reuse := verifyCachedFile(destPath, asset.Size, asset.SHA256)
	if !reuse {
		if err := m.downloadAsset(ctx, jobID, asset.DownloadURL, destPath, asset.Size); err != nil {
			finishErr(err)
			return
		}
		m.updateJob(jobID, func(j *domain.AppUpdateJob) {
			j.Status = "verifying"
			j.Progress = 1
			j.Message = "Verifying downloaded package…"
		})
		if asset.SHA256 != "" {
			got, herr := fileSHA256Hex(destPath)
			if herr != nil {
				_ = os.Remove(destPath)
				finishErr(fmt.Errorf("compute SHA-256: %w", herr))
				return
			}
			if !strings.EqualFold(got, asset.SHA256) {
				_ = os.Remove(destPath)
				finishErr(fmt.Errorf("SHA-256 mismatch for %s (got %s, expected %s)", fileName, got[:12], asset.SHA256[:12]))
				return
			}
			verified = true
		}
	}

	m.updateJob(jobID, func(j *domain.AppUpdateJob) {
		j.Status = "installing"
		j.Progress = 1
		j.DownloadedPath = destPath
		j.SHA256Verified = verified
		j.Message = "Preparing update…"
	})

	applied, err := m.applyDownloadedAsset(ctx, destPath, rel)
	if err != nil {
		finishErr(err)
		return
	}

	m.mu.Lock()
	if m.job.ID == jobID {
		m.job.DownloadedPath = destPath
		m.job.InstalledPath = applied.InstalledPath
		m.job.SHA256Verified = verified
		m.job.CanRestart = applied.CanRestart
		m.job.ManualInstallRequired = applied.ManualInstallRequired
		m.job.Message = applied.Message
		m.job.Error = ""
		m.job.Progress = 1
		m.job.FinishedAt = time.Now().UTC().Format(time.RFC3339)
		if applied.CanRestart {
			m.job.Status = "ready_to_restart"
		} else {
			m.job.Status = "downloaded"
		}
		m.cancelJob = nil
	}
	m.mu.Unlock()
	m.notify()
}

func (m *Manager) updateJob(jobID string, mutate func(j *domain.AppUpdateJob)) {
	m.mu.Lock()
	changed := false
	if m.job.ID == jobID {
		mutate(&m.job)
		changed = true
	}
	m.mu.Unlock()
	if changed {
		m.notify()
	}
}

func (m *Manager) downloadAsset(ctx context.Context, jobID, downloadURL, destPath string, expectedSize int64) error {
	req, err := m.newGitHubRequest(ctx, downloadURL, "application/octet-stream")
	if err != nil {
		return err
	}
	resp, err := m.downloadClient.Do(req)
	if err != nil {
		return fmt.Errorf("download failed: %w", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return fmt.Errorf("download returned HTTP %d", resp.StatusCode)
	}

	total := resp.ContentLength
	if total <= 0 {
		total = expectedSize
	}

	partPath := destPath + ".part"
	f, err := os.OpenFile(partPath, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o644)
	if err != nil {
		return fmt.Errorf("create temp download file: %w", err)
	}
	cleanup := true
	defer func() {
		if cleanup {
			_ = f.Close()
			_ = os.Remove(partPath)
		}
	}()

	buf := make([]byte, 32*1024)
	var written int64
	var lastReported int64
	lastTick := time.Now()
	for {
		if err := ctx.Err(); err != nil {
			return err
		}
		n, rerr := resp.Body.Read(buf)
		if n > 0 {
			if _, werr := f.Write(buf[:n]); werr != nil {
				return fmt.Errorf("write download file: %w", werr)
			}
			written += int64(n)
			if written-lastReported >= downloadProgressStride || time.Since(lastTick) >= downloadProgressTick {
				lastReported = written
				lastTick = time.Now()
				var prog float64
				if total > 0 {
					prog = float64(written) / float64(total)
					if prog > 1 {
						prog = 1
					}
				}
				m.updateJob(jobID, func(j *domain.AppUpdateJob) {
					j.DownloadedBytes = written
					j.TotalBytes = total
					j.Progress = prog
				})
			}
		}
		if rerr == io.EOF {
			break
		}
		if rerr != nil {
			return fmt.Errorf("read download stream: %w", rerr)
		}
	}
	if err := f.Sync(); err != nil {
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	if err := os.Rename(partPath, destPath); err != nil {
		return fmt.Errorf("finalize downloaded file: %w", err)
	}
	cleanup = false
	m.updateJob(jobID, func(j *domain.AppUpdateJob) {
		j.DownloadedBytes = written
		if total <= 0 {
			total = written
		}
		j.TotalBytes = total
		j.Progress = 1
	})
	return nil
}

func verifyCachedFile(path string, expectedSize int64, expectedSHA string) (verified bool, ok bool) {
	info, err := os.Stat(path)
	if err != nil || info.IsDir() || info.Size() == 0 {
		return false, false
	}
	if expectedSize > 0 && info.Size() != expectedSize {
		return false, false
	}
	if expectedSHA != "" {
		got, err := fileSHA256Hex(path)
		if err != nil || !strings.EqualFold(got, expectedSHA) {
			return false, false
		}
		return true, true
	}
	return false, expectedSize > 0
}

func fileSHA256Hex(path string) (string, error) {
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

type applyResult struct {
	InstalledPath         string
	CanRestart            bool
	ManualInstallRequired bool
	Message               string
}
