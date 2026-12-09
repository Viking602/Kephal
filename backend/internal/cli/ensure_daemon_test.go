package cli

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	"kephal/internal/app"
	"kephal/internal/buildinfo"
	"kephal/internal/domain"
	"kephal/internal/ipc"
	"kephal/internal/platform"
)

// Exec the real daemon or mock GUI entry point when the launcher starts this test binary.
func TestMain(m *testing.M) {
	if os.Getenv("KEPHAL_TEST_GUI_CHILD") == "yes" && len(os.Args) == 5 && os.Args[1] == "--data-dir" {
		self, err := os.Executable()
		if err != nil || os.Args[3] != "--daemon-exe" || os.Args[4] != self || os.Args[2] != os.Getenv("KEPHAL_DATA_DIR") {
			os.Exit(88)
		}
		os.Exit(37)
	}
	if os.Getenv("KEPHAL_TEST_DAEMON_CHILD") == "1" && len(os.Args) == 4 && os.Args[1] == "daemon" && os.Args[2] == "--data-dir" {
		if err := runDaemon(context.Background(), os.Args[3], nil, nil); err != nil {
			os.Stderr.WriteString(err.Error())
			os.Exit(1)
		}
		os.Exit(0)
	}
	os.Exit(m.Run())
}

func TestGUIUpgradesLegacyDaemonAfterWorkFinishes(t *testing.T) {
	dir := t.TempDir()
	client := ipc.Client{DataDir: dir}
	owner, err := platform.Lock(filepath.Join(dir, "daemon.lock"))
	if err != nil {
		t.Fatal(err)
	}
	old, stop := context.WithCancel(t.Context())
	t.Cleanup(stop)
	ln, err := ipc.Listen(dir)
	if err != nil {
		t.Fatal(err)
	}
	var busy atomic.Bool
	busy.Store(true)
	var shutdowns atomic.Int32
	released := make(chan struct{})
	go func() {
		defer close(released)
		defer owner.Close()
		_ = ipc.Serve(old, ln, func(_ context.Context, req ipc.Request) (any, error) {
			switch req.Method {
			case "ping":
				info := app.ConnectInfo{Backend: "kephal", BuildID: buildinfo.Channel() + ":1:1", ExePath: filepath.Join(dir, "old", "kephal"), Clients: 2}
				if busy.Load() {
					info.ActiveTerminals = 1
				}
				return info, nil
			case "shutdown":
				shutdowns.Add(1)
				time.AfterFunc(20*time.Millisecond, stop)
				return true, nil
			default:
				return nil, domain.ErrInvalid
			}
		})
		time.Sleep(140 * time.Millisecond) // the old database is still draining after IPC closes
	}()
	defer func() { stop(); <-released }()
	cfg := ensureDaemonConfig{mode: guiClient, Env: append(os.Environ(), "KEPHAL_TEST_DAEMON_CHILD=1")}
	var inUse *app.DaemonBusyError
	if err := ensureDaemonWithConfig(t.Context(), client, cfg); !errors.As(err, &inUse) || inUse.Info.ActiveTerminals != 1 || shutdowns.Load() != 0 {
		t.Fatalf("busy legacy daemon was not preserved: err=%v shutdowns=%d", err, shutdowns.Load())
	}
	busy.Store(false)
	// Simultaneous launchers must converge on one updated instance.
	result := make(chan error, 2)
	for range 2 {
		go func() { result <- ensureDaemonWithConfig(t.Context(), client, cfg) }()
	}
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		_ = client.Call(ctx, "shutdown", "", nil, nil)
		lock, _ := waitForLaunchLock(ctx, filepath.Join(dir, "daemon.lock"))
		if lock != nil {
			lock.Close()
		}
	})
	for range 2 {
		if err := <-result; err != nil {
			t.Fatal(err)
		}
	}
	current, err := pingConnectInfo(t.Context(), client)
	if err != nil || current.PID == 0 || current.BuildID != buildinfo.BuildFingerprint() || shutdowns.Load() != 1 {
		t.Fatalf("updated daemon = %+v, shutdowns=%d, err=%v", current, shutdowns.Load(), err)
	}
	var caps domain.SandboxCapabilities
	if err := client.Call(t.Context(), "sandbox.config.get", "", nil, &caps); err != nil || len(caps.Backends) == 0 {
		t.Fatalf("sandbox after update: %v, backends=%v", err, caps.Backends)
	}
	if err := ensureDaemonWithConfig(t.Context(), client, cfg); err != nil {
		t.Fatal(err)
	}
	same, _ := pingConnectInfo(t.Context(), client)
	if same.PID != current.PID {
		t.Fatal("opening the GUI again restarted the current build")
	}
	cfg.mode = manualRestart
	if err := ensureDaemonWithConfig(t.Context(), client, cfg); err != nil {
		t.Fatal(err)
	}
	restarted, err := pingConnectInfo(t.Context(), client)
	if err != nil || restarted.PID == same.PID || restarted.BuildID != current.BuildID {
		t.Fatalf("manual restart returned wrong process: %+v, err=%v", restarted, err)
	}
}

func TestDaemonUpdatePolicy(t *testing.T) {
	cfg := ensureDaemonConfig{mode: guiClient, ExePath: "/current/kephal", BuildID: "release:2:200"}
	base := app.ConnectInfo{ExePath: "/old/kephal", BuildID: "release:1:100", APILevel: app.DaemonAPILevel, Clients: 2}
	for _, tc := range []struct {
		name          string
		change        func(*app.ConnectInfo)
		replace, busy bool
	}{
		{"passive clients", func(*app.ConnectInfo) {}, true, false},
		{"running task", func(i *app.ConnectInfo) { i.ActiveRuns = 1 }, false, true},
		{"running DAG", func(i *app.ConnectInfo) { i.ActiveDAGRuns = 1 }, false, true},
		{"open terminal", func(i *app.ConnectInfo) { i.ActiveTerminals = 1 }, false, true},
		{"installation", func(i *app.ConnectInfo) { i.ActiveJobs = 1 }, false, true},
		{"other channel", func(i *app.ConnectInfo) { i.BuildID = "dev:1:100" }, false, false},
		{"newer build", func(i *app.ConnectInfo) { i.BuildID = "release:1:210" }, false, false},
		{"future API", func(i *app.ConnectInfo) { i.APILevel++ }, false, false},
		{"legacy copied later", func(i *app.ConnectInfo) { i.BuildID = "release:1:210"; i.APILevel = 0 }, true, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			info := base
			tc.change(&info)
			got, err := cfg.shouldReplace(info)
			var busy *app.DaemonBusyError
			if got != tc.replace || errors.As(err, &busy) != tc.busy || (err != nil && busy == nil) {
				t.Fatalf("replace=%t err=%v", got, err)
			}
		})
	}
	headless := cfg
	headless.mode = headlessClient
	if replace, err := headless.shouldReplace(base); replace || err != nil {
		t.Fatalf("headless client attempted cross-install upgrade: %v", err)
	}
}

func TestIdenticalInstallAndStaleConfirmation(t *testing.T) {
	dir := t.TempDir()
	fingerprint := func(name string, stamp int64) (string, string) {
		t.Helper()
		path := filepath.Join(dir, name)
		if err := os.WriteFile(path, []byte("same installed executable"), 0700); err != nil {
			t.Fatal(err)
		}
		at := time.Unix(stamp, 0)
		if err := os.Chtimes(path, at, at); err != nil {
			t.Fatal(err)
		}
		id, err := buildinfo.ComputeFingerprintForFile("release", path)
		if err != nil {
			t.Fatal(err)
		}
		return path, id
	}
	current, currentID := fingerprint("kephal", 20)
	other, otherID := fingerprint("another-install", 10)
	cfg := ensureDaemonConfig{mode: guiClient, ExePath: current, BuildID: currentID}
	remote := app.ConnectInfo{PID: 42, APILevel: app.DaemonAPILevel, ExePath: other, BuildID: otherID}
	if replace, err := cfg.shouldReplace(remote); replace || err != nil {
		t.Fatalf("identical copy restarted: %t %v", replace, err)
	}
	cfg.mode = manualRestart
	cfg.restart = app.PrepareRestartParams{Force: true, PID: remote.PID, BuildID: otherID}
	remote.PID++
	remote.BuildID = currentID
	remote.ActiveRuns = 1
	if replace, err := cfg.shouldReplace(remote); replace || err != nil {
		t.Fatalf("stale confirmation interrupted the replacement daemon: %t %v", replace, err)
	}
}
