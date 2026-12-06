package cua

import (
	"bufio"
	"context"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"time"

	"kephal/internal/domain"
	"kephal/internal/platform"
)

const (
	cuaPublishedVersionURL = "https://raw.githubusercontent.com/trycua/cua/main/.github/release-state/cua-driver-rs-published-version"
	cuaReleaseBaseURL      = "https://github.com/trycua/cua/releases/download"
	cuaUnixInstallURL      = "https://raw.githubusercontent.com/trycua/cua/main/libs/cua-driver/scripts/install.sh"
	cuaWinInstallURL       = "https://raw.githubusercontent.com/trycua/cua/main/libs/cua-driver/scripts/install.ps1"
	updateCacheTTL         = 10 * time.Minute
	maxInstallLogLines     = 200
)

var lockPIDRe = regexp.MustCompile(`(?m)^pid=(\d+)\s*$`)

// Installer manages cua-driver release checks, installation, and upgrades.
type Installer struct {
	mu           sync.Mutex
	httpClient   *http.Client
	updateCache  domain.ComputerUpdateInfo
	updateCached time.Time
	job          domain.ComputerInstallJob
	cancelJob    context.CancelFunc
	jobSeq       int64
}

// NewInstaller returns a ready-to-use Installer.
func NewInstaller() *Installer {
	return &Installer{
		httpClient: &http.Client{Timeout: 10 * time.Second},
		job: domain.ComputerInstallJob{
			Status: "idle",
		},
	}
}

// JobStatus returns a snapshot of the current/last install job.
func (ins *Installer) JobStatus() domain.ComputerInstallJob {
	ins.mu.Lock()
	defer ins.mu.Unlock()
	cp := ins.job
	if len(ins.job.Logs) > 0 {
		cp.Logs = append([]string(nil), ins.job.Logs...)
	}
	return cp
}

// CachedUpdate returns the last cached update info without triggering network requests.
func (ins *Installer) CachedUpdate() domain.ComputerUpdateInfo {
	ins.mu.Lock()
	defer ins.mu.Unlock()
	return ins.updateCache
}

// CheckUpdate queries GitHub for the latest published cua-driver-rs version and verifies
// the platform release asset exists. Cached for 10 minutes unless force is true.
func (ins *Installer) CheckUpdate(ctx context.Context, currentVersion string, force bool) domain.ComputerUpdateInfo {
	ins.mu.Lock()
	if !force && !ins.updateCached.IsZero() && time.Since(ins.updateCached) < updateCacheTTL && ins.updateCache.Error == "" {
		cp := ins.updateCache
		cp.CurrentVersion = currentVersion
		cp.UpdateAvailable = isNewerVersion(cp.LatestVersion, currentVersion)
		ins.mu.Unlock()
		return cp
	}
	ins.mu.Unlock()

	info := domain.ComputerUpdateInfo{
		CurrentVersion: currentVersion,
		CheckedAt:      time.Now().UTC().Format(time.RFC3339),
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodGet, cuaPublishedVersionURL, nil)
	if err != nil {
		info.Error = err.Error()
		return info
	}
	resp, err := ins.httpClient.Do(req)
	if err != nil {
		info.Error = fmt.Sprintf("Failed to check latest cua-driver version: %v", err)
		return info
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		info.Error = fmt.Sprintf("Version check returned HTTP %d", resp.StatusCode)
		return info
	}
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 4096))
	if err != nil {
		info.Error = err.Error()
		return info
	}
	latest := parseDriverVersion(string(raw))
	if latest == "" {
		info.Error = "Published version file was empty"
		return info
	}
	info.LatestVersion = latest

	assetName := platformReleaseAsset(runtime.GOOS, runtime.GOARCH, latest)
	if assetName != "" {
		assetURL := fmt.Sprintf("%s/cua-driver-rs-v%s/%s", cuaReleaseBaseURL, latest, assetName)
		info.AssetName = assetName
		info.AssetURL = assetURL
		headReq, herr := http.NewRequestWithContext(ctx, http.MethodHead, assetURL, nil)
		if herr == nil {
			if hresp, derr := ins.httpClient.Do(headReq); derr == nil {
				_ = hresp.Body.Close()
				if hresp.StatusCode >= 400 {
					info.Error = fmt.Sprintf("Release asset %s not yet available (HTTP %d)", assetName, hresp.StatusCode)
				}
			}
		}
	}

	if info.Error == "" {
		info.UpdateAvailable = isNewerVersion(latest, currentVersion)
	}

	ins.mu.Lock()
	ins.updateCache = info
	ins.updateCached = time.Now()
	ins.mu.Unlock()
	return info
}

// StartInstall launches an asynchronous install or update job. If a job is already
// running, returns the running job snapshot without starting a duplicate.
func (ins *Installer) StartInstall(parentCtx context.Context, action, targetVersion string, onDone func(err error)) domain.ComputerInstallJob {
	ins.mu.Lock()
	if ins.job.Status == "running" {
		cp := ins.job
		cp.Logs = append([]string(nil), ins.job.Logs...)
		ins.mu.Unlock()
		return cp
	}
	ins.jobSeq++
	jobID := fmt.Sprintf("cua-job-%d", ins.jobSeq)
	if action != "update" {
		action = "install"
	}
	jobCtx, cancel := context.WithTimeout(parentCtx, 5*time.Minute)
	ins.cancelJob = cancel
	ins.job = domain.ComputerInstallJob{
		ID:            jobID,
		Action:        action,
		Status:        "running",
		TargetVersion: strings.TrimSpace(targetVersion),
		StartedAt:     time.Now().UTC().Format(time.RFC3339),
		Logs:          []string{fmt.Sprintf("Starting cua-driver %s...", action)},
	}
	snapshot := ins.job
	snapshot.Logs = append([]string(nil), ins.job.Logs...)
	ins.mu.Unlock()

	go func() {
		defer cancel()
		err := ins.runInstallProcess(jobCtx, jobID, strings.TrimSpace(targetVersion))

		ins.mu.Lock()
		if ins.job.ID == jobID {
			ins.job.FinishedAt = time.Now().UTC().Format(time.RFC3339)
			switch {
			case jobCtx.Err() == context.Canceled:
				ins.job.Status = "cancelled"
				ins.job.Error = "Cancelled by user"
			case err != nil:
				ins.job.Status = "failed"
				ins.job.Error = err.Error()
			default:
				ins.job.Status = "succeeded"
				ins.job.Error = ""
				// Reset update cache so next check reflects installed version.
				ins.updateCached = time.Time{}
			}
			ins.cancelJob = nil
		}
		ins.mu.Unlock()

		if onDone != nil {
			onDone(err)
		}
	}()

	return snapshot
}

// Cancel aborts any running install/update job.
func (ins *Installer) Cancel() domain.ComputerInstallJob {
	ins.mu.Lock()
	cancel := ins.cancelJob
	ins.mu.Unlock()
	if cancel != nil {
		cancel()
	}
	return ins.JobStatus()
}

func (ins *Installer) appendLog(jobID, line string) {
	line = strings.TrimRight(line, "\r\n")
	if strings.TrimSpace(line) == "" {
		return
	}
	ins.mu.Lock()
	defer ins.mu.Unlock()
	if ins.job.ID != jobID {
		return
	}
	ins.job.Logs = append(ins.job.Logs, line)
	if len(ins.job.Logs) > maxInstallLogLines {
		ins.job.Logs = ins.job.Logs[len(ins.job.Logs)-maxInstallLogLines:]
	}
}

func (ins *Installer) runInstallProcess(ctx context.Context, jobID, targetVersion string) error {
	if cleared := ClearStaleInstallLock(); cleared {
		ins.appendLog(jobID, "Cleared stale ~/.cua-driver/packages/.install.lock.d")
	}

	var cmd *exec.Cmd
	if runtime.GOOS == "windows" {
		psCmd := fmt.Sprintf("irm %s | iex", cuaWinInstallURL)
		cmd = exec.CommandContext(ctx, "powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", psCmd)
	} else {
		shCmd := fmt.Sprintf("curl -fsSL %s | /bin/bash", cuaUnixInstallURL)
		cmd = exec.CommandContext(ctx, "/bin/bash", "-c", shCmd)
	}
	hideCmdWindow(cmd)
	cmd.WaitDelay = 2 * time.Second

	env := append([]string(nil), os.Environ()...)
	env = append(env,
		"CUA_DRIVER_NO_MODIFY_PATH=1",
		"CUA_DRIVER_RS_NO_MODIFY_PATH=1",
	)
	if targetVersion != "" {
		env = append(env, "CUA_DRIVER_RS_VERSION="+targetVersion)
	}
	cmd.Env = env

	pr, pw := io.Pipe()
	cmd.Stdout = pw
	cmd.Stderr = pw

	proc, err := platform.Start(cmd)
	if err != nil {
		_ = pw.Close()
		_ = pr.Close()
		return fmt.Errorf("failed to launch installer: %w", err)
	}
	stop := context.AfterFunc(ctx, func() {
		proc.Stop()
		_ = pr.Close()
	})
	defer stop()

	readDone := make(chan struct{})
	go func() {
		defer close(readDone)
		sc := bufio.NewScanner(pr)
		sc.Buffer(make([]byte, 0, 16*1024), 256*1024)
		for sc.Scan() {
			ins.appendLog(jobID, sc.Text())
		}
		if sc.Err() != nil {
			_, _ = io.Copy(io.Discard, pr)
		}
	}()

	waitErr := proc.Wait()
	_ = pw.Close()
	<-readDone
	_ = pr.Close()

	if waitErr != nil {
		return fmt.Errorf("installer failed: %w", waitErr)
	}
	ins.appendLog(jobID, "cua-driver installation completed.")
	return nil
}

// ClearStaleInstallLock removes ~/.cua-driver/packages/.install.lock.d if the
// recording PID inside its `info` file is no longer alive.
func ClearStaleInstallLock() bool {
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		return false
	}
	return clearStaleInstallLockAt(filepath.Join(home, ".cua-driver", "packages", ".install.lock.d"))
}

func clearStaleInstallLockAt(lockDir string) bool {
	st, err := os.Stat(lockDir)
	if err != nil || !st.IsDir() {
		return false
	}
	infoBytes, err := os.ReadFile(filepath.Join(lockDir, "info"))
	if err != nil {
		// Lock dir without info older than 10 minutes is stale.
		if time.Since(st.ModTime()) > 10*time.Minute {
			return os.RemoveAll(lockDir) == nil
		}
		return false
	}
	m := lockPIDRe.FindSubmatch(infoBytes)
	if len(m) != 2 {
		return false
	}
	pid, err := strconv.Atoi(string(m[1]))
	if err != nil || pid <= 0 {
		return false
	}
	if processAlive(pid) {
		return false
	}
	return os.RemoveAll(lockDir) == nil
}

func platformReleaseAsset(goos, goarch, version string) string {
	switch goos {
	case "darwin":
		return fmt.Sprintf("cua-driver-rs-%s-darwin-universal.tar.gz", version)
	case "linux":
		switch goarch {
		case "arm64":
			return fmt.Sprintf("cua-driver-rs-%s-linux-arm64-binary.tar.gz", version)
		default:
			return fmt.Sprintf("cua-driver-rs-%s-linux-x86_64-binary.tar.gz", version)
		}
	case "windows":
		switch goarch {
		case "arm64":
			return fmt.Sprintf("cua-driver-rs-%s-windows-arm64.zip", version)
		default:
			return fmt.Sprintf("cua-driver-rs-%s-windows-x86_64.zip", version)
		}
	default:
		return ""
	}
}

func isNewerVersion(latest, current string) bool {
	lv := parseSemverTuple(latest)
	cv := parseSemverTuple(current)
	if lv == nil {
		return false
	}
	if cv == nil {
		return latest != "" && current != "" && latest != current
	}
	for i := 0; i < 3; i++ {
		if lv[i] != cv[i] {
			return lv[i] > cv[i]
		}
	}
	return false
}

func parseSemverTuple(v string) []int {
	m := semverExtractRe.FindStringSubmatch(strings.TrimSpace(v))
	if len(m) < 2 {
		return nil
	}
	core := strings.SplitN(m[1], "-", 2)[0]
	core = strings.SplitN(core, "+", 2)[0]
	parts := strings.Split(core, ".")
	if len(parts) < 3 {
		return nil
	}
	out := make([]int, 3)
	for i := 0; i < 3; i++ {
		n, err := strconv.Atoi(parts[i])
		if err != nil {
			return nil
		}
		out[i] = n
	}
	return out
}
