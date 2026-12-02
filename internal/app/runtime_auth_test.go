package app

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"kephal/internal/domain"
	agent "kephal/internal/runtime"
)

func TestRuntimeNativeOAuthCapabilities(t *testing.T) {
	for _, rt := range []string{"codex", "claude", "agy", "dim"} {
		if !RuntimeSupportsNativeOAuth(rt) {
			t.Fatalf("expected %q to support native OAuth", rt)
		}
	}
	if RuntimeSupportsNativeOAuth("pi") {
		t.Fatalf("expected pi not to claim first-party native OAuth")
	}
	for _, rt := range []string{"codex", "claude", "dim"} {
		if !RuntimeSupportsNativeLogout(rt) {
			t.Fatalf("expected %q to support standalone native logout", rt)
		}
	}
	if RuntimeSupportsNativeLogout("agy") || RuntimeSupportsNativeLogout("pi") {
		t.Fatalf("expected agy and pi not to claim standalone native logout")
	}
}

func TestExtractAuthHints(t *testing.T) {
	sample := `
Opening browser to authenticate...
Visit https://auth.openai.com/oauth/device?user_code=ABCD-1234.
Enter code: ABCD-1234
Successfully logged in as alice@example.com
`
	u, code, email := extractAuthHints(sample)
	if u != "https://auth.openai.com/oauth/device?user_code=ABCD-1234" {
		t.Fatalf("unexpected authURL: %q", u)
	}
	if code != "ABCD-1234" {
		t.Fatalf("unexpected userCode: %q", code)
	}
	if email != "alice@example.com" {
		t.Fatalf("unexpected email: %q", email)
	}
}

// TestRuntimeAuthHelperProcess is invoked as a deterministic mock CLI subprocess
// by TestStartRuntimeAuthLoginLogoutAndCancel.
func TestRuntimeAuthHelperProcess(t *testing.T) {
	mode := os.Getenv("KEPHAL_TEST_AUTH_HELPER")
	if mode == "" {
		return
	}
	switch mode {
	case "login_ok":
		fmt.Println("Visit https://auth.example.com/oauth/device")
		fmt.Println("Enter code: WXYZ-9876")
		fmt.Println("Signed in as alice@example.com")
		os.Exit(0)
	case "logout_ok":
		fmt.Println("Signed out")
		os.Exit(0)
	case "hang":
		fmt.Println("Visit https://auth.example.com/oauth/login")
		time.Sleep(30 * time.Second)
		os.Exit(0)
	default:
		os.Exit(2)
	}
}

type authMockAdapter struct {
	name     string
	probed   atomic.Int32
	loggedIn atomic.Bool
	email    string
}

func (m *authMockAdapter) Probe(context.Context) agent.Info {
	m.probed.Add(1)
	if !m.loggedIn.Load() {
		return agent.Info{
			Name:      m.name,
			Available: true,
			Account:   &agent.AccountInfo{LoggedIn: false},
		}
	}
	return agent.Info{
		Name:      m.name,
		Available: true,
		Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "oauth", Email: m.email},
		Models:    []domain.ModelInfo{{ID: "native-1", Name: "Native 1"}},
	}
}

func (m *authMockAdapter) Execute(context.Context, agent.Spec, agent.Sink, <-chan agent.Control) agent.Outcome {
	return agent.Result(domain.Completed, "")
}

func TestStartRuntimeAuthLoginLogoutAndCancel(t *testing.T) {
	a := &App{
		dataDir: t.TempDir(),
		auth:    newRuntimeAuthState(),
	}
	t.Cleanup(func() {
		a.cancelAuthJobs()
		a.workers.Wait()
	})

	codexAd := &authMockAdapter{name: "Codex", email: "codex@example.com"}
	dimAd := &authMockAdapter{name: "DimAgent", email: "dim@example.com"}
	piAd := &authMockAdapter{name: "Pi"}
	agyAd := &authMockAdapter{name: "AGY"}
	a.adapters = map[string]agent.Adapter{
		"codex": codexAd,
		"dim":   dimAd,
		"pi":    piAd,
		"agy":   agyAd,
	}

	exePath, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	helperCmd := func(ctx context.Context, mode string) *exec.Cmd {
		cmd := exec.CommandContext(ctx, exePath, "-test.run=^TestRuntimeAuthHelperProcess$")
		cmd.Env = append(os.Environ(), "KEPHAL_TEST_AUTH_HELPER="+mode)
		return cmd
	}

	waitDone := func(rt string) AuthJob {
		t.Helper()
		deadline := time.Now().Add(8 * time.Second)
		for time.Now().Before(deadline) {
			j := a.authStatus().Jobs[rt]
			if j.State != "" && j.State != AuthRunning {
				return j
			}
			time.Sleep(25 * time.Millisecond)
		}
		t.Fatalf("timed out waiting for auth job %s, last=%+v", rt, a.authStatus().Jobs[rt])
		return AuthJob{}
	}

	// 1. Login on Codex streams URL/code, triggers re-probe on Codex AND synced runtimes (Pi & Dim).
	a.auth.buildCmd = func(ctx context.Context, runtimeID, action, providerID string, cfg domain.RuntimeConfig) (*exec.Cmd, error) {
		codexAd.loggedIn.Store(true)
		return helperCmd(ctx, "login_ok"), nil
	}
	job, err := a.startRuntimeAuth(t.Context(), "login", AuthLoginParams{Runtime: "codex"})
	if err != nil {
		t.Fatalf("startRuntimeAuth(codex) failed: %v", err)
	}
	if job.State != AuthRunning {
		t.Fatalf("expected AuthRunning, got %+v", job)
	}
	done := waitDone("codex")
	if done.State != AuthSucceeded {
		t.Fatalf("expected AuthSucceeded, got %+v", done)
	}
	if done.AuthURL != "https://auth.example.com/oauth/device" || done.UserCode != "WXYZ-9876" {
		t.Fatalf("expected extracted URL and device code, got url=%q code=%q", done.AuthURL, done.UserCode)
	}
	if done.Account == nil || !done.Account.LoggedIn || done.Account.Email != "codex@example.com" {
		t.Fatalf("expected refreshed account on completed job, got %+v", done.Account)
	}
	if codexAd.probed.Load() < 1 || piAd.probed.Load() < 1 || dimAd.probed.Load() < 1 {
		t.Fatalf("expected codex login to re-probe codex, pi, and dim; counts=%d/%d/%d",
			codexAd.probed.Load(), piAd.probed.Load(), dimAd.probed.Load())
	}

	// 2. Logout on DimAgent succeeds cleanly; logout on AGY returns domain.ErrInvalid.
	dimAd.loggedIn.Store(true)
	a.auth.buildCmd = func(ctx context.Context, runtimeID, action, providerID string, cfg domain.RuntimeConfig) (*exec.Cmd, error) {
		dimAd.loggedIn.Store(false)
		return helperCmd(ctx, "logout_ok"), nil
	}
	if _, err := a.startRuntimeAuth(t.Context(), "logout", AuthLoginParams{Runtime: "agy"}); !errors.Is(err, domain.ErrInvalid) {
		t.Fatalf("expected ErrInvalid for AGY standalone logout, got %v", err)
	}
	if _, err := a.startRuntimeAuth(t.Context(), "logout", AuthLoginParams{Runtime: "dim"}); err != nil {
		t.Fatalf("startRuntimeAuth(dim logout) failed: %v", err)
	}
	dimOut := waitDone("dim")
	if dimOut.State != AuthSucceeded || !strings.Contains(dimOut.Message, "Signed out") {
		t.Fatalf("expected Dim logout succeeded, got %+v", dimOut)
	}

	// 3. Cancel stops an in-flight OAuth process cleanly and marks AuthCancelled.
	a.auth.buildCmd = func(ctx context.Context, runtimeID, action, providerID string, cfg domain.RuntimeConfig) (*exec.Cmd, error) {
		return helperCmd(ctx, "hang"), nil
	}
	if _, err := a.startRuntimeAuth(t.Context(), "login", AuthLoginParams{Runtime: "agy"}); err != nil {
		t.Fatalf("startRuntimeAuth(agy hang) failed: %v", err)
	}
	time.Sleep(120 * time.Millisecond)
	if _, err := a.cancelRuntimeAuth(AuthLoginParams{Runtime: "agy"}); err != nil {
		t.Fatalf("cancelRuntimeAuth(agy) failed: %v", err)
	}
	agyDone := waitDone("agy")
	if agyDone.State != AuthCancelled {
		t.Fatalf("expected AuthCancelled after cancel, got %+v", agyDone)
	}
}
