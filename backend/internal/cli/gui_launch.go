package cli

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"runtime"
	"syscall"
	"time"

	"kephal/internal/app"
	"kephal/internal/buildinfo"
	"kephal/internal/platform"
)

const missingNativeGUI = "native Zig GUI binary kephal-gui not found beside kephal; run scripts/build-gui-macos.sh (macOS), scripts/build-gui-windows.ps1 (Windows), or scripts/build-gui-linux.sh (Linux)"

func findNativeGUI(selfExe string) (string, error) {
	suffix := ""
	if runtime.GOOS == "windows" {
		suffix = ".exe"
	}
	dir := filepath.Dir(selfExe)
	candidates := make([]string, 0, 4)
	candidates = append(candidates, os.Getenv("KEPHAL_GUI_EXE"))
	if buildinfo.IsDev() {
		candidates = append(candidates, filepath.Join(dir, "kephal-gui-dev"+suffix))
	}
	candidates = append(candidates, filepath.Join(dir, "kephal-gui"+suffix), filepath.Join(dir, "kephal-zig"+suffix))
	for _, candidate := range candidates {
		if candidate == "" {
			continue
		}
		info, err := os.Stat(candidate)
		if errors.Is(err, os.ErrNotExist) {
			continue
		}
		if err != nil {
			return "", err
		}
		if info.Mode().IsRegular() && (runtime.GOOS == "windows" || info.Mode().Perm()&0111 != 0) {
			return filepath.Abs(candidate)
		}
	}
	return "", errors.New(missingNativeGUI)
}

type guiSignal struct{ os.Signal }

func (s guiSignal) Error() string { return s.String() }

// Keep the original shutdown signal so a Unix GUI can handle SIGINT and SIGTERM itself.
func nativeGUIContext() (context.Context, func()) {
	ctx, cancel := context.WithCancelCause(context.Background())
	signals := make(chan os.Signal, 1)
	signal.Notify(signals, platform.ShutdownSignals()...)
	go func() {
		select {
		case sig := <-signals:
			cancel(guiSignal{sig})
		case <-ctx.Done():
		}
	}()
	return ctx, func() { signal.Stop(signals); cancel(nil) }
}

func nativeGUICommand(ctx context.Context, guiExe, selfExe, dataDir string) *exec.Cmd {
	cmd := exec.CommandContext(ctx, guiExe, "--data-dir", dataDir, "--daemon-exe", selfExe)
	cmd.Env = append(cmd.Environ(), "KEPHAL_DATA_DIR="+dataDir)
	cmd.Stdin, cmd.Stdout, cmd.Stderr = os.Stdin, os.Stdout, os.Stderr
	configureGUIProcess(cmd)
	cmd.Cancel = func() error {
		var sig guiSignal
		if errors.As(context.Cause(ctx), &sig) {
			return requestGUIClose(cmd.Process, sig.Signal)
		}
		return requestGUIClose(cmd.Process, syscall.SIGTERM)
	}
	cmd.WaitDelay = 4 * time.Second
	return cmd
}

func runNativeGUI(ctx context.Context, dataDir string, ds *daemonSession) error {
	guard, acquired, err := platform.AcquireSingleInstance(dataDir)
	if err != nil {
		return err
	}
	if !acquired {
		platform.ActivateExistingInstance(dataDir)
		return nil
	}
	defer guard.Close()
	self, err := os.Executable()
	if err != nil {
		return err
	}
	gui, err := findNativeGUI(self)
	if err != nil {
		return err
	}
	if err := ds.Ensure(ctx); err != nil {
		var busy *app.DaemonBusyError
		if !errors.As(err, &busy) {
			return err
		}
	}
	cmd := nativeGUICommand(ctx, gui, self, dataDir)
	if err := cmd.Start(); err != nil {
		return fmt.Errorf("launch native GUI: %w", err)
	}
	pid := cmd.Process.Pid
	guard.SetWindow(0, func() { activateNativeGUI(pid) })
	defer guard.SetWindow(0, nil)
	err = cmd.Wait()
	if err == nil || (cmd.ProcessState != nil && cmd.ProcessState.Success()) {
		return nil
	}
	var exit *exec.ExitError
	if errors.As(err, &exit) {
		code := exit.ExitCode()
		if status, ok := exit.Sys().(syscall.WaitStatus); ok && status.Signaled() {
			code = 128 + int(status.Signal())
		}
		return &ExitError{Code: code, Err: exit, Silent: true}
	}
	return err
}
