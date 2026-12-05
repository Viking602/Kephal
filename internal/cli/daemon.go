package cli

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"time"

	"kephal/internal/app"
	"kephal/internal/ipc"
	"kephal/internal/platform"
	agent "kephal/internal/runtime"
	"kephal/internal/store"
)

func runDaemon(parent context.Context, dir string, adapters map[string]agent.Adapter, parentPipe io.Reader) error {
	return runDaemonWithReady(parent, dir, adapters, parentPipe, false, nil)
}

func runDaemonWithReady(parent context.Context, dir string, adapters map[string]agent.Adapter, parentPipe io.Reader, inProcessBrowser bool, onReady func(*app.App)) error {
	if err := os.MkdirAll(dir, 0700); err != nil {
		return err
	}
	lock, err := platform.Lock(filepath.Join(dir, "daemon.lock"))
	if err != nil {
		return fmt.Errorf("could not acquire daemon ownership of %s: %w", dir, err)
	}
	defer lock.Close()

	ln, err := ipc.Listen(dir)
	if err != nil {
		return err
	}
	defer ln.Close()

	ctx, cancel := context.WithCancel(parent)
	defer cancel()

	legacy, err := restoreLegacyProfileFiles(dir)
	if err != nil {
		return err
	}
	db, err := store.OpenWithLegacy(ctx, dir, legacy)
	if err != nil {
		return err
	}
	defer db.Close()

	a, err := app.New(ctx, dir, db, adapters, cancel)
	if err != nil {
		return err
	}
	if inProcessBrowser {
		a.EnableInProcessBrowserEngine()
	}
	a.EnableAutoMagpieSync()
	go func() {
		a.WarmProbes(ctx)
		a.RunQuotaPolling(ctx)
	}()
	if parentPipe != nil {
		go func() {
			_, _ = io.Copy(io.Discard, parentPipe)
			a.RequestShutdown()
		}()
	}
	if onReady != nil {
		onReady(a)
	}

	err = ipc.Serve(ctx, ln, a.Handle)
	cancel()
	a.Wait()
	return err
}

func ping(ctx context.Context, client ipc.Client) error {
	ctx, cancel := context.WithTimeout(ctx, 600*time.Millisecond)
	defer cancel()
	var info app.ConnectInfo
	if err := client.Call(ctx, "ping", "", nil, &info); err != nil {
		return err
	}
	if info.Backend != "kephal" {
		return errors.New("unexpected backend on kephal endpoint")
	}
	return nil
}
