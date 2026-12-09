package app

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	goruntime "runtime"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/ipc"
	agent "kephal/internal/runtime"
	"kephal/internal/store"
)

func TestInAppInstallerLifecycle(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	root := t.TempDir()
	db, err := store.Open(ctx, root)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	a, err := New(ctx, root, db, map[string]agent.Adapter{
		"codex": scriptedRuntime{}, "claude": scriptedRuntime{}, "agy": scriptedRuntime{},
	}, cancel)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { cancel(); a.Wait() }()

	// Inject fast deterministic command fixture
	a.installer.buildCmd = func(c context.Context, rt, method string) (*exec.Cmd, string, error) {
		if method == "" {
			method = "official"
		}
		if method == "fail" {
			if goruntime.GOOS == "windows" {
				return exec.CommandContext(c, "cmd.exe", "/c", "echo download error & exit /b 1"), method, nil
			}
			return exec.CommandContext(c, "sh", "-c", "echo download error; exit 1"), method, nil
		}
		if goruntime.GOOS == "windows" {
			return exec.CommandContext(c, "cmd.exe", "/c", "echo installing "+rt+" ok"), method, nil
		}
		return exec.CommandContext(c, "sh", "-c", "echo installing "+rt+" ok"), method, nil
	}

	call := func(method, cmdID string, in, out any) error {
		var b []byte
		if in != nil {
			b, _ = json.Marshal(in)
		}
		res, err := a.Handle(ctx, ipc.Request{Method: method, CommandID: cmdID, Params: b})
		if err != nil {
			return err
		}
		if out != nil {
			raw, _ := json.Marshal(res)
			return json.Unmarshal(raw, out)
		}
		return nil
	}

	var status InstallStatusResponse
	if err := call("runtime.install.status", "", nil, &status); err != nil {
		t.Fatalf("runtime.install.status: %v", err)
	}
	if len(status.Options["codex"]) == 0 || len(status.Options["claude"]) == 0 || len(status.Options["agy"]) == 0 || len(status.Options["pi"]) == 0 || len(status.Options["dim"]) == 0 {
		t.Fatalf("missing install options: %+v", status.Options)
	}

	// Start successful install for agy
	var job InstallJob
	if err := call("runtime.install", "inst-agy-1", InstallParams{Runtime: "agy"}, &job); err != nil {
		t.Fatalf("runtime.install: %v", err)
	}
	if job.State != InstallRunning || job.Method != "official" {
		t.Fatalf("unexpected initial job: %+v", job)
	}

	deadline := time.Now().Add(8 * time.Second)
	for time.Now().Before(deadline) {
		if err := call("runtime.install.status", "", nil, &status); err != nil {
			t.Fatal(err)
		}
		if status.Jobs["agy"].State == InstallSucceeded {
			break
		}
		time.Sleep(30 * time.Millisecond)
	}
	got := status.Jobs["agy"]
	if got.State != InstallSucceeded || !strings.Contains(got.Output, "installing agy ok") {
		t.Fatalf("install did not succeed with output: %+v", got)
	}

	// Failed install captures error and output cleanly
	if err := call("runtime.install", "inst-codex-fail", InstallParams{Runtime: "codex", Method: "fail"}, &job); err != nil {
		t.Fatalf("runtime.install fail fixture: %v", err)
	}
	deadline = time.Now().Add(8 * time.Second)
	for time.Now().Before(deadline) {
		_ = call("runtime.install.status", "", nil, &status)
		if status.Jobs["codex"].State == InstallFailed {
			break
		}
		time.Sleep(30 * time.Millisecond)
	}
	if status.Jobs["codex"].State != InstallFailed || !strings.Contains(status.Jobs["codex"].Output, "download error") {
		t.Fatalf("failed install was not captured: %+v", status.Jobs["codex"])
	}
}

type versionedProbeRuntime struct {
	mu      sync.Mutex
	version string
	latest  string
}

func (v *versionedProbeRuntime) Probe(context.Context) agent.Info {
	v.mu.Lock()
	defer v.mu.Unlock()
	return agent.Info{
		Name:            "AGY",
		Path:            "/bin/agy",
		Version:         v.version,
		LatestVersion:   v.latest,
		UpdateAvailable: agent.IsNewerVersion(v.version, v.latest),
		Available:       true,
	}
}

func (v *versionedProbeRuntime) Execute(context.Context, agent.Spec, agent.Sink, <-chan agent.Control) agent.Outcome {
	return agent.Result(domain.Completed, "")
}

func TestResolveInstallCommandUsesNativeUpdateForInstalledCLI(t *testing.T) {
	ctx := context.Background()
	fakeDir := t.TempDir()
	fakeName := "fake-agy"
	if goruntime.GOOS == "windows" {
		fakeName = "fake-agy.exe"
	}
	fakePath := filepath.Join(fakeDir, fakeName)
	if err := os.WriteFile(fakePath, []byte("stub"), 0o755); err != nil {
		t.Fatal(err)
	}

	cmd, method, err := resolveInstallCommand(ctx, "agy", "official", true, domain.RuntimeConfig{Executable: fakePath})
	if err != nil {
		t.Fatalf("resolveInstallCommand update: %v", err)
	}
	if method != "official" || !strings.EqualFold(cmd.Path, fakePath) || !slices.Equal(cmd.Args[len(cmd.Args)-1:], []string{"update"}) {
		t.Fatalf("expected `<cli> update` for already-installed AGY, got method=%q path=%q args=%v", method, cmd.Path, cmd.Args)
	}

	cmdCodex, _, err := resolveInstallCommand(ctx, "codex", "official", true, domain.RuntimeConfig{Executable: fakePath})
	if err != nil {
		t.Fatalf("resolveInstallCommand codex update: %v", err)
	}
	if !strings.EqualFold(cmdCodex.Path, fakePath) || !slices.Equal(cmdCodex.Args[len(cmdCodex.Args)-1:], []string{"update"}) {
		t.Fatalf("expected `<codex> update`, got path=%q args=%v", cmdCodex.Path, cmdCodex.Args)
	}

	cmdNPM, _, err := resolveInstallCommand(ctx, "codex", "npm", true, domain.RuntimeConfig{})
	if err != nil {
		t.Fatalf("resolveInstallCommand npm update: %v", err)
	}
	if !slices.Contains(cmdNPM.Args, "@openai/codex@latest") {
		t.Fatalf("expected npm @latest package for codex update, got args=%v", cmdNPM.Args)
	}

	if goruntime.GOOS == "windows" {
		cmdWG, _, err := resolveInstallCommand(ctx, "codex", "winget", true, domain.RuntimeConfig{})
		if err != nil {
			t.Fatalf("resolveInstallCommand winget update: %v", err)
		}
		if len(cmdWG.Args) < 2 || cmdWG.Args[1] != "upgrade" {
			t.Fatalf("expected `winget upgrade` for update action, got args=%v", cmdWG.Args)
		}
	}
}

func TestDimInstallUsesNativeAlphaPackage(t *testing.T) {
	binDir := t.TempDir()
	npm := "npm"
	if goruntime.GOOS == "windows" {
		npm += ".cmd"
	}
	npmPath := filepath.Join(binDir, npm)
	if err := os.WriteFile(npmPath, nil, 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", binDir)

	for _, tc := range []struct {
		name, method string
		update       bool
	}{
		{name: "one-click install"},
		{name: "retry from an older client", method: "official"},
		{name: "update", method: "npm", update: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			cmd, method, err := resolveInstallCommand(context.Background(), "dim", tc.method, tc.update, domain.RuntimeConfig{})
			if err != nil {
				t.Fatal(err)
			}
			want := []string{"install", "-g", "--ignore-scripts", "--include=optional", "dimcode-alpha@alpha"}
			if method != "npm" || !strings.EqualFold(cmd.Path, npmPath) || !slices.Equal(cmd.Args[1:], want) {
				t.Fatalf("got method=%q path=%q args=%v, want npm %v", method, cmd.Path, cmd.Args, want)
			}
		})
	}

	t.Setenv("PATH", t.TempDir())
	if _, method, err := defaultInstallCommand(context.Background(), "dim", ""); method != "npm" || err == nil || !strings.Contains(err.Error(), "requires npm") {
		t.Fatalf("without npm got method=%q error=%v, want a missing npm diagnostic", method, err)
	}
}

func TestUpdateDetectsNoOpAndRefreshesProbeCacheOnSuccess(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	root := t.TempDir()
	db, err := store.Open(ctx, root)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()

	rtAdapter := &versionedProbeRuntime{version: "1.5.13", latest: "1.5.14"}
	a, err := New(ctx, root, db, map[string]agent.Adapter{
		"codex": scriptedRuntime{}, "claude": scriptedRuntime{}, "agy": rtAdapter,
	}, cancel)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { cancel(); a.Wait() }()

	// Seed probe cache with outdated 1.5.13
	probed := a.probeRuntimes(ctx, ProbeParams{Runtime: "agy", Force: true})
	if !probed["agy"].UpdateAvailable {
		t.Fatalf("expected initial probe to report UpdateAvailable, got %+v", probed["agy"])
	}

	// 1. No-op updater (exits 0 without changing version) MUST fail cleanly with explanation instead of fake success!
	a.installer.buildCmd = func(c context.Context, rt, method string) (*exec.Cmd, string, error) {
		if goruntime.GOOS == "windows" {
			return exec.CommandContext(c, "cmd.exe", "/c", "echo already installed noop"), "official", nil
		}
		return exec.CommandContext(c, "sh", "-c", "echo already installed noop"), "official", nil
	}
	if _, err := a.startInstall(ctx, InstallParams{Runtime: "agy", Update: true}); err != nil {
		t.Fatalf("startInstall noop: %v", err)
	}
	deadline := time.Now().Add(8 * time.Second)
	for time.Now().Before(deadline) {
		if st := a.installStatus().Jobs["agy"]; st.State != InstallRunning {
			if st.State != InstallFailed || st.Action != "update" || !strings.Contains(st.Message, "1.5.13") || !strings.Contains(st.Output, "already installed noop") {
				t.Fatalf("expected no-op update to fail with diagnostic + preserved log, got %+v", st)
			}
			break
		}
		time.Sleep(25 * time.Millisecond)
	}

	// 2. Real updater bumps version to 1.5.14 -> succeeds and refreshes probe cache immediately!
	a.installer.buildCmd = func(c context.Context, rt, method string) (*exec.Cmd, string, error) {
		rtAdapter.mu.Lock()
		rtAdapter.version = "1.5.14"
		rtAdapter.mu.Unlock()
		if goruntime.GOOS == "windows" {
			return exec.CommandContext(c, "cmd.exe", "/c", "echo updated agy to 1.5.14"), "official", nil
		}
		return exec.CommandContext(c, "sh", "-c", "echo updated agy to 1.5.14"), "official", nil
	}
	if _, err := a.startInstall(ctx, InstallParams{Runtime: "agy", Update: true}); err != nil {
		t.Fatalf("startInstall real update: %v", err)
	}
	deadline = time.Now().Add(8 * time.Second)
	for time.Now().Before(deadline) {
		if st := a.installStatus().Jobs["agy"]; st.State != InstallRunning {
			if st.State != InstallSucceeded || st.Action != "update" || st.Version != "1.5.14" {
				t.Fatalf("expected successful update to 1.5.14, got %+v", st)
			}
			break
		}
		time.Sleep(25 * time.Millisecond)
	}
	// Non-forced probe MUST now immediately see the refreshed 1.5.14 (UpdateAvailable == false)!
	after := a.probeRuntimes(ctx, ProbeParams{Runtime: "agy", Force: false})
	if after["agy"].Version != "1.5.14" || after["agy"].UpdateAvailable {
		t.Fatalf("expected refreshed probe cache with 1.5.14 and UpdateAvailable=false, got %+v", after["agy"])
	}
}

func TestConcurrentInstallsDoNotBlockCompletedRuntimeProbe(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	root := t.TempDir()
	db, err := store.Open(ctx, root)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()

	piAdapter := &versionedProbeRuntime{version: "0.63.0", latest: "0.64.0"}
	dimAdapter := &versionedProbeRuntime{version: "0.1.0-alpha.30", latest: "0.1.0-alpha.31"}
	a, err := New(ctx, root, db, map[string]agent.Adapter{
		"codex": scriptedRuntime{}, "claude": scriptedRuntime{}, "agy": scriptedRuntime{},
		"pi": piAdapter, "dim": dimAdapter,
	}, cancel)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { cancel(); a.Wait() }()

	// Seed probe cache with outdated versions for both Pi and DimAgent.
	_ = a.probeRuntimes(ctx, ProbeParams{Runtime: "pi", Force: true})
	_ = a.probeRuntimes(ctx, ProbeParams{Runtime: "dim", Force: true})

	// Pi runs a slow update that stays running; DimAgent updates immediately.
	a.installer.buildCmd = func(c context.Context, rt, method string) (*exec.Cmd, string, error) {
		if rt == "pi" {
			if goruntime.GOOS == "windows" {
				return exec.CommandContext(c, "cmd.exe", "/c", "ping -n 15 127.0.0.1 >nul"), "official", nil
			}
			return exec.CommandContext(c, "sh", "-c", "sleep 15"), "official", nil
		}
		dimAdapter.mu.Lock()
		dimAdapter.version = "0.1.0-alpha.31"
		dimAdapter.mu.Unlock()
		if goruntime.GOOS == "windows" {
			return exec.CommandContext(c, "cmd.exe", "/c", "echo updated dim to 0.1.0-alpha.31"), "npm", nil
		}
		return exec.CommandContext(c, "sh", "-c", "echo updated dim to 0.1.0-alpha.31"), "npm", nil
	}

	if _, err := a.startInstall(ctx, InstallParams{Runtime: "pi", Update: true}); err != nil {
		t.Fatalf("startInstall pi: %v", err)
	}
	if _, err := a.startInstall(ctx, InstallParams{Runtime: "dim", Update: true}); err != nil {
		t.Fatalf("startInstall dim: %v", err)
	}

	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		jobs := a.installStatus().Jobs
		if jobs["dim"].State == InstallSucceeded {
			if jobs["pi"].State != InstallRunning {
				t.Fatalf("expected pi to still be running when dim finishes, got %+v", jobs["pi"])
			}
			// Non-forced probe for dim MUST immediately return the refreshed version while pi is still updating.
			after := a.probeRuntimes(ctx, ProbeParams{Runtime: "dim", Force: false})
			if after["dim"].Version != "0.1.0-alpha.31" || after["dim"].UpdateAvailable {
				t.Fatalf("expected refreshed dim probe while pi is running, got %+v", after["dim"])
			}
			_, _ = a.cancelInstall(InstallParams{Runtime: "pi"})
			return
		}
		time.Sleep(25 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for dim update to complete while pi is running: %+v", a.installStatus().Jobs)
}
