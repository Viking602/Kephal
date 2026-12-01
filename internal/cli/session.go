package cli

import (
	"context"
	"fmt"
	"sync"
	"sync/atomic"
	"time"

	"vortex/internal/app"
	"vortex/internal/ipc"
	agent "vortex/internal/runtime"
)

// daemonSession hosts the daemon in-process inside the single GUI main
// process so launching Kephal spawns only ONE host process (zero duplicate
// daemon executable), while still serving the standard IPC endpoint for MCP
// tools and `kephal ctl`. If a standalone `kephal daemon` is already running
// for this dataDir, Ensure transparently reuses it.
type daemonSession struct {
	client   ipc.Client
	adapters map[string]agent.Adapter
	localApp atomic.Pointer[app.App]

	mu       sync.Mutex
	cancel   context.CancelFunc
	done     chan struct{}
	err      error
	external bool
	stopped  bool
}

func (d *daemonSession) LocalApp() *app.App {
	return d.localApp.Load()
}

func (d *daemonSession) Ensure(ctx context.Context) error {
	d.mu.Lock()
	if d.stopped {
		d.mu.Unlock()
		return context.Canceled
	}
	if d.done != nil {
		select {
		case <-d.done:
			// Previous in-process daemon exited; fall through to re-check or restart.
			d.done = nil
			d.cancel = nil
		default:
			d.mu.Unlock()
			return nil
		}
	}
	d.mu.Unlock()

	// If a standalone `kephal daemon` is already serving this dataDir, attach to it.
	if err := ping(ctx, d.client); err == nil {
		d.localApp.Store(nil)
		d.mu.Lock()
		d.external = true
		d.mu.Unlock()
		return nil
	}

	d.mu.Lock()
	if d.stopped {
		d.mu.Unlock()
		return context.Canceled
	}
	if d.done != nil {
		d.mu.Unlock()
		return nil
	}
	daemonCtx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	ready := make(chan struct{})
	d.cancel = cancel
	d.done = done
	d.external = false
	d.err = nil
	adapters := d.adapters
	dir := d.client.DataDir
	d.mu.Unlock()

	var readyOnce sync.Once
	markReady := func(a *app.App) {
		d.localApp.Store(a)
		readyOnce.Do(func() { close(ready) })
	}
	go func() {
		err := runDaemonWithReady(daemonCtx, dir, adapters, nil, true, markReady)
		d.localApp.Store(nil)
		d.mu.Lock()
		d.err = err
		d.mu.Unlock()
		close(done)
	}()

	waitCtx, waitCancel := context.WithTimeout(ctx, 8*time.Second)
	defer waitCancel()
	select {
	case <-ready:
		return nil
	case <-done:
		if ping(waitCtx, d.client) == nil {
			d.mu.Lock()
			d.external = true
			d.mu.Unlock()
			return nil
		}
		d.mu.Lock()
		err := d.err
		d.mu.Unlock()
		if err != nil {
			return fmt.Errorf("in-process daemon failed to start: %w", err)
		}
		return fmt.Errorf("in-process daemon exited before ready")
	case <-waitCtx.Done():
		return fmt.Errorf("timed out waiting for in-process daemon: %w", waitCtx.Err())
	}
}

func (d *daemonSession) Stop() {
	d.mu.Lock()
	if d.stopped {
		d.mu.Unlock()
		return
	}
	d.stopped = true
	cancel, done, external := d.cancel, d.done, d.external
	d.cancel, d.done = nil, nil
	d.mu.Unlock()

	if external || done == nil {
		return
	}

	callCtx, callCancel := context.WithTimeout(context.Background(), 2*time.Second)
	_ = d.client.Call(callCtx, "shutdown", "", nil, nil)
	callCancel()

	if cancel != nil {
		cancel()
	}
	select {
	case <-done:
	case <-time.After(5 * time.Second):
	}
}
