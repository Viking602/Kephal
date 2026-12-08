package cli

import (
	"context"
	"fmt"
	"sync"
	"time"

	"kephal/internal/app"
	"kephal/internal/ipc"
	agent "kephal/internal/runtime"
)

// daemonSession manages the GUI client's connection lifecycle to the standalone
// detached `kephal daemon`. Closing the GUI calls Stop(), which detaches the
// client without shutting down the shared Daemon.
type daemonSession struct {
	client   ipc.Client
	ensure   func(context.Context, ipc.Client) error
	adapters map[string]agent.Adapter // optional test-only in-process daemon override

	mu       sync.Mutex
	cancel   context.CancelFunc
	done     chan struct{}
	err      error
	external bool
	stopped  bool
}

func (d *daemonSession) Ensure(ctx context.Context) error {
	d.mu.Lock()
	if d.stopped {
		d.mu.Unlock()
		return context.Canceled
	}
	ensureFn := d.ensure
	adapters := d.adapters
	if adapters != nil && ensureFn == nil {
		if d.done != nil {
			select {
			case <-d.done:
				d.done = nil
				d.cancel = nil
			default:
				d.mu.Unlock()
				return nil
			}
		}
		d.mu.Unlock()

		if err := ping(ctx, d.client); err == nil {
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
		dir := d.client.DataDir
		d.mu.Unlock()

		var readyOnce sync.Once
		markReady := func(*app.App) { readyOnce.Do(func() { close(ready) }) }
		go func() {
			err := runDaemonWithReady(daemonCtx, dir, adapters, nil, markReady)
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
	d.mu.Unlock()

	if ensureFn == nil {
		ensureFn = ensureGUIDaemon
	}
	return ensureFn(ctx, d.client)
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
