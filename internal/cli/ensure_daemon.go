package cli

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"time"

	"kephal/internal/app"
	"kephal/internal/buildinfo"
	"kephal/internal/ipc"
	"kephal/internal/platform"
	agent "kephal/internal/runtime"
)

const (
	daemonLogMaxBytes  = 10 * 1024 * 1024 // 10 MB
	daemonReadyTimeout = 8 * time.Second
	daemonShutdownWait = 6 * time.Second
	daemonPollInterval = 50 * time.Millisecond
)

var daemonStripEnvVars = []string{
	"CLAUDECODE",
	"CODEX_THREAD_ID",
	agent.ToolTokenEnv,
	agent.ThreadIDEnv,
	"OSC7577_TOKEN",
}

type ensureDaemonConfig struct {
	ExePath       string
	BuildID       string
	Stderr        io.Writer
	ReadyTimeout  time.Duration
	ShutdownWait  time.Duration
	Env           []string
	NoAutoRestart bool
}

// EnsureDaemon guarantees a reachable Kephal Daemon for client.DataDir.
// If online with matching BuildID it is reused; if online with an older BuildID
// from the same executable path and completely idle it is gracefully hot-swapped;
// otherwise a detached background `kephal daemon` is spawned after verifying
// dataDir is writable.
func EnsureDaemon(ctx context.Context, client ipc.Client) error {
	return ensureDaemonWithConfig(ctx, client, ensureDaemonConfig{})
}

// EnsureDaemonForGUI guarantees a reachable Kephal Daemon without silently
// restarting an older running daemon, allowing the GUI to prompt the user when
// no agents are active or let the user trigger an explicit restart.
func EnsureDaemonForGUI(ctx context.Context, client ipc.Client) error {
	return ensureDaemonWithConfig(ctx, client, ensureDaemonConfig{NoAutoRestart: true})
}

// RestartDaemon gracefully shuts down any currently running Kephal Daemon for
// client.DataDir, waits until both its IPC endpoint and daemon.lock are released,
// and spawns a fresh detached daemon from the current executable.
func RestartDaemon(ctx context.Context, client ipc.Client) error {
	return restartDaemonWithConfig(ctx, client, ensureDaemonConfig{})
}

func resolveDaemonConfig(cfg ensureDaemonConfig) (localExe, localBuildID string, stderr io.Writer, readyTimeout, shutdownWait time.Duration) {
	localExe = strings.TrimSpace(cfg.ExePath)
	if localExe == "" {
		localExe = buildinfo.ExecutablePath()
	}
	if localExe == "" {
		if exe, err := os.Executable(); err == nil {
			localExe = exe
		}
	}
	localBuildID = strings.TrimSpace(cfg.BuildID)
	if localBuildID == "" {
		localBuildID = buildinfo.BuildFingerprint()
	}
	stderr = cfg.Stderr
	if stderr == nil {
		stderr = os.Stderr
	}
	readyTimeout = cfg.ReadyTimeout
	if readyTimeout <= 0 {
		readyTimeout = daemonReadyTimeout
	}
	shutdownWait = cfg.ShutdownWait
	if shutdownWait <= 0 {
		shutdownWait = daemonShutdownWait
	}
	return localExe, localBuildID, stderr, readyTimeout, shutdownWait
}

func ensureDaemonWithConfig(ctx context.Context, client ipc.Client, cfg ensureDaemonConfig) error {
	if strings.TrimSpace(client.DataDir) == "" {
		return errors.New("data directory is required to ensure daemon")
	}
	localExe, localBuildID, stderr, readyTimeout, shutdownWait := resolveDaemonConfig(cfg)

	info, err := pingConnectInfo(ctx, client)
	if err == nil {
		if cfg.NoAutoRestart || !buildinfo.IsOlderFingerprint(info.BuildID, localBuildID) {
			return nil
		}
		sameExe := sameCanonicalPath(info.ExePath, localExe)
		idle := info.ActiveRuns == 0 && info.ActiveDAGRuns == 0 && info.ActiveTerminals == 0 && info.Clients == 0
		if sameExe && idle {
			shutCtx, cancel := context.WithTimeout(ctx, 2*time.Second)
			_ = client.Call(shutCtx, "shutdown", "", nil, nil)
			cancel()
			waitForDaemonStop(ctx, client, shutdownWait)
			// Fall through to spawn updated daemon.
		} else {
			if !sameExe {
				fmt.Fprintf(stderr, "kephal: reusing running daemon from different binary %q (current %q)\n", info.ExePath, localExe)
			} else {
				fmt.Fprintf(stderr, "kephal: reusing busy daemon with older build (runs=%d dag_runs=%d terminals=%d clients=%d); run `kephal ctl restart` when idle\n",
					info.ActiveRuns, info.ActiveDAGRuns, info.ActiveTerminals, info.Clients)
			}
			return nil
		}
	}

	return spawnDetachedDaemon(ctx, client, localExe, cfg.Env, readyTimeout)
}

func restartDaemonWithConfig(ctx context.Context, client ipc.Client, cfg ensureDaemonConfig) error {
	if strings.TrimSpace(client.DataDir) == "" {
		return errors.New("data directory is required to restart daemon")
	}
	localExe, _, _, readyTimeout, shutdownWait := resolveDaemonConfig(cfg)

	if _, err := pingConnectInfo(ctx, client); err == nil {
		shutCtx, cancel := context.WithTimeout(ctx, 2*time.Second)
		shutErr := client.Call(shutCtx, "shutdown", "", nil, nil)
		cancel()
		if shutErr != nil {
			// Re-check whether the daemon already went down before surfacing the error.
			if _, perr := pingConnectInfo(ctx, client); perr == nil {
				return fmt.Errorf("request backend shutdown: %w", shutErr)
			}
		}
		waitForDaemonStop(ctx, client, shutdownWait)
		if _, perr := pingConnectInfo(ctx, client); perr == nil {
			return errors.New("previous backend daemon did not stop in time")
		}
	} else {
		// Even if IPC is already gone, briefly wait if the previous daemon is still releasing daemon.lock.
		waitForDaemonLockReleased(ctx, client.DataDir, min(shutdownWait, 2*time.Second))
	}

	return spawnDetachedDaemon(ctx, client, localExe, cfg.Env, readyTimeout)
}

func spawnDetachedDaemon(ctx context.Context, client ipc.Client, localExe string, baseEnv []string, readyTimeout time.Duration) error {
	if err := checkDataDirWritable(client.DataDir); err != nil {
		return fmt.Errorf("data directory %s is not writable (start `kephal daemon --data-dir %s` outside the sandbox first): %w", client.DataDir, client.DataDir, err)
	}
	if localExe == "" {
		return errors.New("cannot locate current kephal executable to spawn daemon")
	}

	logFile, err := openDaemonLogFile(client.DataDir, daemonLogMaxBytes)
	if err != nil {
		return fmt.Errorf("open daemon log: %w", err)
	}

	if baseEnv == nil {
		baseEnv = os.Environ()
	}
	cmd := exec.Command(localExe, "daemon", "--data-dir", client.DataDir)
	cmd.Env = daemonSpawnEnv(baseEnv)
	cmd.Stdin = nil
	cmd.Stdout = logFile
	cmd.Stderr = logFile
	platform.Detach(cmd)

	startErr := cmd.Start()
	_ = logFile.Close()
	if startErr != nil {
		return fmt.Errorf("spawn detached kephal daemon: %w", startErr)
	}
	if cmd.Process != nil {
		_ = cmd.Process.Release()
	}

	deadline := time.Now().Add(readyTimeout)
	var lastErr error
	for {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		if _, perr := pingConnectInfo(ctx, client); perr == nil {
			return nil
		} else {
			lastErr = perr
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("timed out waiting for kephal daemon at %s after %s: %w", client.DataDir, readyTimeout, lastErr)
		}
		timer := time.NewTimer(daemonPollInterval)
		select {
		case <-timer.C:
		case <-ctx.Done():
			timer.Stop()
			return ctx.Err()
		}
	}
}

func pingConnectInfo(ctx context.Context, client ipc.Client) (app.ConnectInfo, error) {
	pctx, cancel := context.WithTimeout(ctx, 600*time.Millisecond)
	defer cancel()
	var info app.ConnectInfo
	if err := client.Call(pctx, "ping", "", nil, &info); err != nil {
		return app.ConnectInfo{}, err
	}
	if info.Backend != "kephal" {
		return app.ConnectInfo{}, errors.New("unexpected backend on kephal endpoint")
	}
	return info, nil
}

func waitForDaemonStop(ctx context.Context, client ipc.Client, timeout time.Duration) {
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		if ctx.Err() != nil {
			return
		}
		if _, err := pingConnectInfo(ctx, client); err != nil {
			if isDaemonLockFree(client.DataDir) {
				return
			}
		}
		timer := time.NewTimer(daemonPollInterval)
		select {
		case <-timer.C:
		case <-ctx.Done():
			timer.Stop()
			return
		}
	}
}

func waitForDaemonLockReleased(ctx context.Context, dataDir string, timeout time.Duration) {
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		if ctx.Err() != nil || isDaemonLockFree(dataDir) {
			return
		}
		timer := time.NewTimer(daemonPollInterval)
		select {
		case <-timer.C:
		case <-ctx.Done():
			timer.Stop()
			return
		}
	}
}

func isDaemonLockFree(dataDir string) bool {
	if strings.TrimSpace(dataDir) == "" {
		return true
	}
	lockPath := filepath.Join(dataDir, "daemon.lock")
	if _, err := os.Stat(lockPath); os.IsNotExist(err) {
		return true
	}
	f, err := platform.Lock(lockPath)
	if err != nil {
		return false
	}
	_ = f.Close()
	return true
}

func daemonSpawnEnv(base []string) []string {
	return agent.BuildEnv(base, daemonStripEnvVars, nil)
}

func checkDataDirWritable(dir string) error {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	f, err := os.CreateTemp(dir, ".kephal-write-probe-*")
	if err != nil {
		return err
	}
	name := f.Name()
	_ = f.Close()
	_ = os.Remove(name)
	return nil
}

func openDaemonLogFile(dataDir string, maxBytes int64) (*os.File, error) {
	logsDir := filepath.Join(dataDir, "logs")
	if err := os.MkdirAll(logsDir, 0o700); err != nil {
		return nil, err
	}
	logPath := filepath.Join(logsDir, "daemon.log")
	if info, err := os.Stat(logPath); err == nil && info.Size() > maxBytes {
		rotated := logPath + ".1"
		_ = os.Remove(rotated)
		_ = os.Rename(logPath, rotated)
	}
	return os.OpenFile(logPath, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
}

func sameCanonicalPath(a, b string) bool {
	a = strings.TrimSpace(a)
	b = strings.TrimSpace(b)
	if a == "" || b == "" {
		return false
	}
	norm := func(p string) string {
		if resolved, err := filepath.EvalSymlinks(p); err == nil && resolved != "" {
			p = resolved
		}
		if abs, err := filepath.Abs(p); err == nil && abs != "" {
			p = abs
		}
		p = filepath.Clean(p)
		if runtime.GOOS == "windows" {
			return strings.ToLower(p)
		}
		return p
	}
	return norm(a) == norm(b)
}
