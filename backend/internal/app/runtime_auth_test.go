package app

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"kephal/internal/domain"
	"kephal/internal/ipc"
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

	// Loopback callback URLs printed after an OAuth authorize URL must not overwrite it.
	both := "Navigate to https://auth.openai.com/oauth/authorize?state=xyz\nListening on http://localhost:1455/auth/callback\n"
	u2, _, _ := extractAuthHints(both)
	if u2 != "https://auth.openai.com/oauth/authorize?state=xyz" {
		t.Fatalf("expected non-loopback auth URL to win over callback URL, got %q", u2)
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

// TestHandleRuntimeAuthRPCNoDeadlock guards against re-entering a.mu when
// runtime.auth.login/logout/cancel/input are dispatched through App.Handle.
func TestHandleRuntimeAuthRPCNoDeadlock(t *testing.T) {
	appCtx, appCancel := context.WithCancel(context.Background())
	defer appCancel()

	a := &App{
		appCtx:   appCtx,
		dataDir:  t.TempDir(),
		settings: domain.DefaultRuntimeSettings(),
		auth:     newRuntimeAuthState(),
		adapters: map[string]agent.Adapter{
			"codex": &authMockAdapter{name: "Codex", email: "codex@example.com"},
		},
	}
	t.Cleanup(func() {
		appCancel()
		a.cancelAuthJobs()
		a.workers.Wait()
	})

	exePath, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	a.auth.buildCmd = func(ctx context.Context, runtimeID, action, providerID string, cfg domain.RuntimeConfig) (*exec.Cmd, error) {
		mode := "hang"
		if action == "logout" {
			mode = "logout_ok"
		}
		cmd := exec.CommandContext(ctx, exePath, "-test.run=^TestRuntimeAuthHelperProcess$")
		cmd.Env = append(os.Environ(), "KEPHAL_TEST_AUTH_HELPER="+mode)
		return cmd, nil
	}

	callRPC := func(method string, payload any) any {
		t.Helper()
		var raw json.RawMessage
		if payload != nil {
			b, err := json.Marshal(payload)
			if err != nil {
				t.Fatalf("marshal %s: %v", method, err)
			}
			raw = b
		}
		type result struct {
			res any
			err error
		}
		ch := make(chan result, 1)
		go func() {
			r, err := a.Handle(context.Background(), ipc.Request{
				Version:   ipc.Version,
				Method:    method,
				CommandID: domain.ID(),
				Params:    raw,
			})
			ch <- result{res: r, err: err}
		}()
		select {
		case out := <-ch:
			if out.err != nil {
				t.Fatalf("Handle(%s) failed: %v", method, out.err)
			}
			return out.res
		case <-time.After(3 * time.Second):
			t.Fatalf("Handle(%s) timed out (possible deadlock on App.mu)", method)
			return nil
		}
	}

	// 1. runtime.auth.login through Handle must not deadlock on a.mu and must not block settings.get.
	res := callRPC("runtime.auth.login", AuthLoginParams{Runtime: "codex"})
	job, ok := res.(AuthJob)
	if !ok || job.State != AuthRunning {
		t.Fatalf("expected running AuthJob, got %#v", res)
	}
	_ = callRPC("settings.get", nil)
	_ = callRPC("runtime.auth.status", nil)

	// 2. runtime.auth.cancel through Handle must stop the hanging job promptly.
	_ = callRPC("runtime.auth.cancel", AuthLoginParams{Runtime: "codex"})
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		st := callRPC("runtime.auth.status", nil).(AuthStatusResponse)
		if st.Jobs["codex"].State == AuthCancelled {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}
	if st := a.authStatus().Jobs["codex"]; st.State != AuthCancelled {
		t.Fatalf("expected AuthCancelled after Handle cancel, got %+v", st)
	}

	// 3. runtime.auth.logout through Handle must also run without deadlock.
	_ = callRPC("runtime.auth.logout", AuthLoginParams{Runtime: "codex"})
	deadline = time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		st := a.authStatus().Jobs["codex"]
		if st.State == AuthSucceeded {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}
	if st := a.authStatus().Jobs["codex"]; st.State != AuthSucceeded {
		t.Fatalf("expected AuthSucceeded after Handle logout, got %+v", st)
	}

	// 4. App shutdown context cancellation must cancel active auth jobs immediately.
	_ = callRPC("runtime.auth.login", AuthLoginParams{Runtime: "codex"})
	time.Sleep(80 * time.Millisecond)
	appCancel()
	done := make(chan struct{})
	go func() {
		a.workers.Wait()
		close(done)
	}()
	select {
	case <-done:
	case <-time.After(3 * time.Second):
		t.Fatalf("active auth worker did not exit promptly after appCtx cancellation")
	}
}
