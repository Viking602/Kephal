package cli

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"vortex/internal/ipc"
	"vortex/internal/platform"
)

// daemonSession manages the lifecycle of a GUI-launched background daemon process.
type daemonSession struct {
	client  ipc.Client
	mu      sync.Mutex
	cmd     *exec.Cmd
	done    chan struct{}
	pipeW   *os.File
	stopped bool
}

func (d *daemonSession) Ensure(ctx context.Context) error {
	d.mu.Lock()
	if d.stopped {
		d.mu.Unlock()
		return context.Canceled
	}
	d.mu.Unlock()
	if err := ping(ctx, d.client); err == nil {
		return nil
	}
	if err := os.MkdirAll(d.client.DataDir, 0700); err != nil {
		return err
	}
	exe, err := os.Executable()
	if err != nil {
		return err
	}
	logPath := filepath.Join(d.client.DataDir, "daemon.log")
	logFile, err := os.OpenFile(logPath, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0600)
	if err != nil {
		return err
	}
	pipeR, pipeW, err := os.Pipe()
	if err != nil {
		_ = logFile.Close()
		return err
	}
	d.mu.Lock()
	if d.stopped {
		d.mu.Unlock()
		_ = logFile.Close()
		_ = pipeR.Close()
		_ = pipeW.Close()
		return context.Canceled
	}
	cmd := exec.Command(exe, "daemon", "--data-dir", d.client.DataDir, "--exit-with-parent")
	cmd.Dir, cmd.Stdin, cmd.Stdout, cmd.Stderr = d.client.DataDir, pipeR, logFile, logFile
	for _, entry := range os.Environ() {
		key, _, _ := strings.Cut(entry, "=")
		if !strings.EqualFold(key, "MYGO_AUTOMATION") {
			cmd.Env = append(cmd.Env, entry)
		}
	}
	platform.Detach(cmd)
	err = cmd.Start()
	_ = logFile.Close()
	_ = pipeR.Close()
	if err != nil {
		d.mu.Unlock()
		_ = pipeW.Close()
		return err
	}
	if d.pipeW != nil {
		_ = d.pipeW.Close()
	}
	done := make(chan struct{})
	d.cmd, d.done, d.pipeW = cmd, done, pipeW
	d.mu.Unlock()
	go func() {
		_ = cmd.Wait()
		close(done)
	}()

	wait, cancel := context.WithTimeout(ctx, 8*time.Second)
	defer cancel()
	for {
		if ping(wait, d.client) == nil {
			return nil
		}
		select {
		case <-done:
			if ping(wait, d.client) == nil {
				return nil
			}
			return fmt.Errorf("daemon exited before ready. See %s", logPath)
		case <-wait.Done():
			return fmt.Errorf("could not connect to the daemon. See %s: %w", logPath, wait.Err())
		case <-time.After(120 * time.Millisecond):
		}
	}
}

func (d *daemonSession) Stop() {
	d.mu.Lock()
	if d.stopped {
		d.mu.Unlock()
		return
	}
	d.stopped = true
	cmd, done, pipeW := d.cmd, d.done, d.pipeW
	d.cmd, d.done, d.pipeW = nil, nil, nil
	d.mu.Unlock()

	callCtx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	shutErr := d.client.Call(callCtx, "shutdown", "", nil, nil)
	cancel()

	if pipeW != nil {
		_ = pipeW.Close()
	}

	if done != nil {
		select {
		case <-done:
		case <-time.After(3 * time.Second):
			if cmd != nil && cmd.Process != nil {
				_ = cmd.Process.Kill()
			}
			select {
			case <-done:
			case <-time.After(500 * time.Millisecond):
			}
		}
		return
	}
	if shutErr == nil {
		deadline := time.Now().Add(2500 * time.Millisecond)
		for time.Now().Before(deadline) {
			if ping(context.Background(), d.client) != nil {
				return
			}
			time.Sleep(50 * time.Millisecond)
		}
	}
}
