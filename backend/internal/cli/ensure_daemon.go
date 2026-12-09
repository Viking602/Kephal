package cli

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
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
	daemonPollInterval = 50 * time.Millisecond
)

var daemonStripEnvVars = []string{
	"CLAUDECODE",
	"CODEX_THREAD_ID",
	agent.ToolTokenEnv,
	agent.ThreadIDEnv,
	"OSC7577_TOKEN",
}

type daemonLaunchMode int

const (
	headlessClient daemonLaunchMode = iota
	guiClient
	manualRestart
)

type ensureDaemonConfig struct {
	mode         daemonLaunchMode
	restart      app.PrepareRestartParams
	ExePath      string
	BuildID      string
	ReadyTimeout time.Duration
	Env          []string
}

// EnsureDaemon attaches a headless client without replacing another installation.
func EnsureDaemon(ctx context.Context, client ipc.Client) error {
	return ensureDaemonWithConfig(ctx, client, ensureDaemonConfig{})
}

func ensureGUIDaemon(ctx context.Context, client ipc.Client) error {
	return ensureDaemonWithConfig(ctx, client, ensureDaemonConfig{mode: guiClient})
}

func restartDaemon(ctx context.Context, client ipc.Client, req app.PrepareRestartParams) error {
	return ensureDaemonWithConfig(ctx, client, ensureDaemonConfig{mode: manualRestart, restart: req})
}

func (cfg ensureDaemonConfig) shouldReplace(info app.ConnectInfo) (bool, error) {
	manual := cfg.mode == manualRestart
	confirmed := cfg.restart
	if (confirmed.PID != 0 && confirmed.PID != info.PID) || (confirmed.BuildID != "" && confirmed.BuildID != info.BuildID) {
		if info.BuildID == cfg.BuildID {
			return false, nil // the confirmed instance has already been updated
		}
		return false, errors.New("the daemon changed while restart confirmation was open; retry to review its work")
	}
	if info.BuildID == "" {
		// These pre-handshake daemons cannot report whether work would be lost.
		if manual && !cfg.restart.Force {
			return false, &app.DaemonBusyError{Info: info}
		}
		return manual && cfg.restart.Force, nil
	}
	if info.BuildID == cfg.BuildID && !manual && info.APILevel >= app.DaemonAPILevel {
		return false, nil
	}
	if info.APILevel > app.DaemonAPILevel {
		if manual {
			return false, errors.New("the daemon is newer than this app; open the newest installed Kephal to restart it")
		}
		return false, nil
	}
	if info.BuildID != cfg.BuildID {
		remoteCh, remoteSize, remoteTime := splitBuildFingerprint(info.BuildID)
		localCh, localSize, localTime := splitBuildFingerprint(cfg.BuildID)
		samePath := sameCanonicalPath(info.ExePath, cfg.ExePath)
		if remoteCh != localCh || (!samePath && cfg.mode == headlessClient) {
			if manual {
				return false, errors.New("open the same edition of Kephal to restart this daemon")
			}
			return false, nil
		}
		if !samePath && info.APILevel == app.DaemonAPILevel {
			// Installing an identical copy can change its mtime. Check bytes only
			// when the running image is still at its reported path and size matches.
			sameImage := remoteSize > 0 && remoteSize == localSize && sameDaemonImage(info, cfg.ExePath, remoteCh)
			if sameImage && !manual {
				return false, nil
			}
			if !sameImage && (remoteTime <= 0 || localTime <= 0 || remoteTime > localTime) {
				if manual {
					return false, errors.New("open the newest installed Kephal to restart this daemon")
				}
				return false, nil
			}
		}
	}
	if !cfg.restart.Force && (info.HasWork() || (cfg.mode == headlessClient && info.Clients > 0)) {
		if cfg.mode == headlessClient {
			return false, nil
		}
		return false, &app.DaemonBusyError{Info: info}
	}
	return true, nil
}

func sameDaemonImage(remote app.ConnectInfo, localPath, channel string) bool {
	id, err := buildinfo.ComputeFingerprintForFile(channel, remote.ExePath)
	if err != nil || id != remote.BuildID {
		return false
	}
	digest := func(path string) ([sha256.Size]byte, error) {
		var out [sha256.Size]byte
		f, err := os.Open(path)
		if err != nil {
			return out, err
		}
		defer f.Close()
		h := sha256.New()
		if _, err := io.Copy(h, f); err != nil {
			return out, err
		}
		copy(out[:], h.Sum(nil))
		return out, nil
	}
	a, err := digest(remote.ExePath)
	if err != nil {
		return false
	}
	b, err := digest(localPath)
	return err == nil && a == b
}

func splitBuildFingerprint(id string) (string, int64, int64) {
	parts := strings.Split(id, ":")
	if len(parts) != 3 {
		return "", 0, 0
	}
	size, _ := strconv.ParseInt(parts[1], 10, 64)
	stamp, _ := strconv.ParseInt(parts[2], 10, 64)
	return parts[0], size, stamp
}

func ensureDaemonWithConfig(ctx context.Context, client ipc.Client, cfg ensureDaemonConfig) error {
	if strings.TrimSpace(client.DataDir) == "" {
		return errors.New("data directory is required to ensure daemon")
	}
	if cfg.ExePath == "" {
		cfg.ExePath = buildinfo.ExecutablePath()
	}
	if cfg.BuildID == "" {
		// An installed bundle can be replaced while this GUI remains open.
		id, err := buildinfo.ComputeFingerprintForFile(buildinfo.Channel(), cfg.ExePath)
		if err != nil {
			return fmt.Errorf("read installed Kephal executable: %w", err)
		}
		cfg.BuildID = id
	}
	if cfg.ReadyTimeout <= 0 {
		cfg.ReadyTimeout = daemonReadyTimeout
	}
	first, err := pingConnectInfo(ctx, client)
	if err == nil {
		if replace, err := cfg.shouldReplace(first); !replace {
			return err
		}
	}
	if err := checkDataDirWritable(client.DataDir); err != nil {
		return fmt.Errorf("data directory %s is not writable (start `kephal daemon --data-dir %s` outside the sandbox first): %w", client.DataDir, client.DataDir, err)
	}
	// Only one launcher may stop, spawn and verify an instance for this store.
	lockCtx, cancel := context.WithTimeout(ctx, 3*cfg.ReadyTimeout)
	defer cancel()
	launchLock, err := waitForLaunchLock(lockCtx, filepath.Join(client.DataDir, "daemon-launch.lock"))
	if err != nil {
		return fmt.Errorf("acquire daemon launch lock: %w", err)
	}
	defer launchLock.Close()

	stopCtx, cancelStop := context.WithTimeout(ctx, cfg.ReadyTimeout)
	defer cancelStop()
	stopping := false
	for {
		info, pingErr := pingConnectInfo(stopCtx, client)
		if pingErr == nil && !stopping {
			if first.PID != 0 && first.PID != info.PID && info.BuildID == cfg.BuildID {
				return nil // another launcher already completed the requested restart
			}
			if replace, err := cfg.shouldReplace(info); !replace {
				return err
			}
			if err := stopForReplacement(stopCtx, client, info, cfg.restart.Force); err != nil {
				var busy *app.DaemonBusyError
				if cfg.mode == headlessClient && errors.As(err, &busy) {
					return nil
				}
				return err
			}
			stopping = true
		}
		if pingErr != nil {
			// The IPC listener closes before workers and the database have drained.
			lock, err := platform.Lock(filepath.Join(client.DataDir, "daemon.lock"))
			if err == nil {
				lock.Close()
				break
			}
			if !platform.IsLockHeldError(err) {
				return err
			}
		}
		if err := waitDaemonPoll(stopCtx); err != nil {
			return fmt.Errorf("wait for daemon ownership to change: %w", err)
		}
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	return spawnDaemon(ctx, client, cfg)
}

func stopForReplacement(ctx context.Context, client ipc.Client, info app.ConnectInfo, force bool) error {
	if info.APILevel < 1 {
		// Legacy releases only expose shutdown. The ping immediately preceding
		// this call checked the workload while we held the launcher lock.
		return client.Call(ctx, "shutdown", "", nil, nil)
	}
	params := app.PrepareRestartParams{PID: info.PID, BuildID: info.BuildID, Force: force}
	retryUntil := time.Now().Add(time.Second)
	for {
		var accepted bool
		if err := client.Call(ctx, "daemon.prepare_restart", "", params, &accepted); err != nil {
			return err
		}
		if accepted {
			return nil
		}
		// A short concurrent admission (e.g. a run claim) may have won the
		// lock. Read the actual workload before asking to interrupt anything.
		current, err := pingConnectInfo(ctx, client)
		if err != nil {
			return err
		}
		if current.HasWork() || time.Now().After(retryUntil) {
			return &app.DaemonBusyError{Info: current}
		}
		if err := waitDaemonPoll(ctx); err != nil {
			return err
		}
	}
}

func waitForLaunchLock(ctx context.Context, path string) (*os.File, error) {
	for {
		lock, err := platform.Lock(path)
		if err == nil || !platform.IsLockHeldError(err) {
			return lock, err
		}
		if err := waitDaemonPoll(ctx); err != nil {
			return nil, err
		}
	}
}

func waitDaemonPoll(ctx context.Context) error {
	timer := time.NewTimer(daemonPollInterval)
	defer timer.Stop()
	select {
	case <-timer.C:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

func spawnDaemon(ctx context.Context, client ipc.Client, cfg ensureDaemonConfig) error {
	logFile, err := openDaemonLogFile(client.DataDir, daemonLogMaxBytes)
	if err != nil {
		return fmt.Errorf("open daemon log: %w", err)
	}
	baseEnv := cfg.Env
	if baseEnv == nil {
		baseEnv = os.Environ()
	}
	cmd := exec.Command(cfg.ExePath, "daemon", "--data-dir", client.DataDir)
	cmd.Env = daemonSpawnEnv(baseEnv)
	cmd.Stdout, cmd.Stderr = logFile, logFile
	platform.Detach(cmd)
	err = cmd.Start()
	logFile.Close()
	if err != nil {
		return fmt.Errorf("spawn detached kephal daemon: %w", err)
	}
	// Reap a daemon that exits while this launcher is still alive. Detach lets
	// it continue normally when the GUI exits first.
	go func() { _ = cmd.Wait() }()

	ready, cancel := context.WithTimeout(ctx, cfg.ReadyTimeout)
	defer cancel()
	for {
		info, err := pingConnectInfo(ready, client)
		if err == nil {
			if info.BuildID != cfg.BuildID || info.APILevel < app.DaemonAPILevel {
				return fmt.Errorf("unexpected daemon after startup: build %q, API %d (expected installed build %q, API >= %d)", info.BuildID, info.APILevel, cfg.BuildID, app.DaemonAPILevel)
			}
			return nil
		}
		if err := waitDaemonPoll(ready); err != nil {
			return fmt.Errorf("wait for updated daemon at %s: %w", client.DataDir, err)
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
