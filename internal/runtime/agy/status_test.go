package agy

import (
	"compress/gzip"
	"context"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"math"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"vortex/internal/domain"
	"vortex/internal/platform"
)

func TestParseAGYUsageJSON(t *testing.T) {
	raw := []byte(`{
		"conversation_id": "",
		"status": "SUCCESS",
		"command": {
			"name": "usage",
			"data": {
				"groups": [
					{
						"name": "Gemini Models",
						"buckets": [
							{"id":"gemini-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0.4754723608493805,"reset_time":"2026-11-26T00:49:00Z"},
							{"id":"gemini-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":0.8457879424095154,"reset_time":"2026-11-20T15:33:40Z"}
						]
					},
					{
						"name": "Claude and GPT models",
						"buckets": [
							{"id":"3p-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0.9252274632453918,"reset_time":"2026-11-25T07:35:24Z"},
							{"id":"3p-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":1,"reset_time":"2026-11-20T18:25:05Z"}
						]
					}
				]
			}
		}
	}`)
	acc, quota := parseAGYUsageJSON(raw)
	if acc == nil || !acc.LoggedIn || acc.AuthMethod != "google" {
		t.Fatalf("expected logged in google account, got %+v", acc)
	}
	if quota == nil || len(quota.Buckets) != 4 {
		t.Fatalf("expected 4 quota buckets, got %+v", quota)
	}
	// Verify 5h sorted ahead of 7d within each group
	if quota.Buckets[0].Group != "Gemini Models" || quota.Buckets[0].Label != "5h" {
		t.Fatalf("expected Gemini 5h first, got %+v", quota.Buckets[0])
	}
	if math.Abs(quota.Buckets[0].UsedPercent-15.42) > 0.1 {
		t.Fatalf("expected ~15.42%% used for 0.8458 remaining, got %.2f", quota.Buckets[0].UsedPercent)
	}
	if quota.Buckets[1].Label != "7d" || quota.Buckets[1].ResetsAt == 0 {
		t.Fatalf("expected Gemini 7d second with reset time, got %+v", quota.Buckets[1])
	}
	if quota.Buckets[2].Group != "Claude and GPT models" || quota.Buckets[2].Label != "5h" || quota.Buckets[2].UsedPercent != 0 {
		t.Fatalf("expected 3p 5h 0%% used, got %+v", quota.Buckets[2])
	}
}

func TestParseAGYUsageCamelCaseNestedDisabledAndGlog(t *testing.T) {
	raw := []byte(strings.Join([]string{
		"I1122 22:27:28.123456 12345 client.go:42] connecting to cloudcode",
		"W1122 22:27:28.234567 12345 retry.go:18] transient warning",
		`{
			"groups": [
				{
					"displayName": "Gemini 3",
					"buckets": [
						{"bucketId":"g-disabled","displayName":"Disabled","remainingFraction":0.5,"disabled":true},
						{"bucketId":"g-weekly","displayName":"Weekly Limit","remaining":{"case":"remainingFraction","value":0.25},"resetTime":1795654140000},
						{"bucketId":"g-5h","displayName":"Five Hour Limit","remaining":{"remainingFraction":0.8},"resetTime":1795100000}
					]
				}
			]
		}`,
	}, "\n"))

	acc, quota := parseAGYUsageJSON(raw)
	if acc == nil || !acc.LoggedIn {
		t.Fatalf("expected logged in account, got %+v", acc)
	}
	if quota == nil || len(quota.Buckets) != 2 {
		t.Fatalf("expected 2 enabled buckets, got %+v", quota)
	}
	if quota.Buckets[0].ID != "g-5h" || quota.Buckets[0].Group != "Gemini 3" || quota.Buckets[0].Label != "5h" {
		t.Fatalf("expected g-5h first, got %+v", quota.Buckets[0])
	}
	if math.Abs(quota.Buckets[0].UsedPercent-20.0) > 0.01 || quota.Buckets[0].ResetsAt != 1795100000 {
		t.Fatalf("unexpected 5h bucket metrics: %+v", quota.Buckets[0])
	}
	if quota.Buckets[1].ID != "g-weekly" || quota.Buckets[1].Label != "7d" || math.Abs(quota.Buckets[1].UsedPercent-75.0) > 0.01 {
		t.Fatalf("unexpected weekly bucket metrics: %+v", quota.Buckets[1])
	}
	if quota.Buckets[1].ResetsAt != 1795654140 {
		t.Fatalf("expected millisecond resetTime normalized to unix seconds, got %d", quota.Buckets[1].ResetsAt)
	}
}

func TestParseStoredAGYSignInFormats(t *testing.T) {
	payload := `{"auth_method":"consumer","id_token_email":"user@example.test","token":{"access_token":"tok-1","refresh_token":"ref-1","expiry":"2099-01-01T00:00:00Z"}}`

	cases := []struct {
		name string
		raw  string
	}{
		{name: "plain", raw: payload},
		{name: "base64", raw: "go-keyring-base64:" + base64.StdEncoding.EncodeToString([]byte(payload))},
		{name: "hex", raw: "go-keyring-encoded:" + hex.EncodeToString([]byte(payload))},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := parseStoredAGYSignIn(tc.raw)
			if got.State != agySignInPresent || !got.HasAccess || !got.CanRenew {
				t.Fatalf("unexpected sign-in state: %+v", got)
			}
			if got.Email != "user@example.test" || got.AuthMethod != "consumer" || got.ExpiresAt.Year() != 2099 {
				t.Fatalf("unexpected sign-in metadata: %+v", got)
			}
		})
	}

	if got := parseStoredAGYSignIn(`{"api_key":"AIza-test"}`); got.State != agySignInUnknown {
		t.Fatalf("expected api_key payload to return unknown, got %+v", got)
	}
	if got := parseStoredAGYSignIn(`{"token":{"access_token":"","refresh_token":""}}`); got.State != agySignInMissing {
		t.Fatalf("expected empty token payload to return missing, got %+v", got)
	}
	zeroExp := parseStoredAGYSignIn(`{"token":{"access_token":"tok-2","expiry":"0001-01-01T00:00:00Z"}}`)
	if zeroExp.State != agySignInPresent || !zeroExp.ExpiresAt.IsZero() {
		t.Fatalf("expected Go zero expiry to be ignored, got %+v", zeroExp)
	}
}

func TestReadAGYTokenFilesUnderSSHAndGeminiHome(t *testing.T) {
	homeDir := t.TempDir()
	geminiHome := t.TempDir()
	env := []string{
		"HOME=" + homeDir,
		"GEMINI_HOME=" + geminiHome,
		"SSH_CONNECTION=127.0.0.1 0 127.0.0.1 0",
	}
	paths := agyTokenFilePaths(env)
	if len(paths) != 2 {
		t.Fatalf("expected 2 candidate token paths (GEMINI_HOME + HOME), got %v", paths)
	}
	if got := readAGYTokenFiles(paths); got.State != agySignInMissing {
		t.Fatalf("expected missing when no token file exists, got %+v", got)
	}
	if err := os.MkdirAll(paths[0][:strings.LastIndex(paths[0], string(os.PathSeparator))], 0o700); err != nil {
		t.Fatal(err)
	}
	payload := `{"auth_method":"consumer","id_token_email":"ssh@example.test","token":{"access_token":"ssh-tok","refresh_token":"ssh-ref"}}`
	if err := os.WriteFile(paths[0], []byte(payload), 0o600); err != nil {
		t.Fatal(err)
	}
	got := readAGYStoredSignIn(context.Background(), env)
	if got.State != agySignInPresent || got.Email != "ssh@example.test" || got.Token.AccessToken != "ssh-tok" {
		t.Fatalf("expected GEMINI_HOME token file to be read under SSH_CONNECTION, got %+v", got)
	}
}

func withAGYProbeHooks(t *testing.T, codeAssistURL string, client *http.Client, reader func(context.Context, []string) agyStoredSignIn) {
	t.Helper()
	t.Setenv("GEMINI_HOME", t.TempDir())
	origBase := agyCodeAssistBaseURL
	origClient := agyQuotaHTTPClient
	origReader := agyReadStoredSignInFn
	t.Cleanup(func() {
		agyCodeAssistBaseURL = origBase
		agyQuotaHTTPClient = origClient
		agyReadStoredSignInFn = origReader
	})
	if codeAssistURL != "" {
		agyCodeAssistBaseURL = codeAssistURL
	}
	if client != nil {
		agyQuotaHTTPClient = client
	}
	if reader != nil {
		agyReadStoredSignInFn = reader
	}
}

func TestProbeStatusDirectHappyPathAndGzip(t *testing.T) {
	t.Setenv("CLOUD_CODE_URL", "http://127.0.0.1:1")
	var loadCalls, summaryCalls atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer live-access" {
			t.Errorf("unexpected auth header: %q", r.Header.Get("Authorization"))
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		if !strings.HasPrefix(r.Header.Get("User-Agent"), "antigravity/cli/") {
			t.Errorf("expected antigravity CLI User-Agent, got %q", r.Header.Get("User-Agent"))
		}
		switch r.URL.Path {
		case "/v1internal:loadCodeAssist":
			loadCalls.Add(1)
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"cloudaicompanionProject":{"id":"proj-123"},"paidTier":{"id":"pro","name":"Google AI Pro"}}`))
		case "/v1internal:retrieveUserQuotaSummary":
			summaryCalls.Add(1)
			var body struct {
				Project string `json:"project"`
			}
			_ = json.NewDecoder(r.Body).Decode(&body)
			if body.Project != "proj-123" {
				t.Errorf("expected project proj-123, got %q", body.Project)
			}
			w.Header().Set("Content-Type", "application/json")
			w.Header().Set("Content-Encoding", "gzip")
			gz := gzip.NewWriter(w)
			_, _ = gz.Write([]byte(`{"groups":[{"displayName":"Gemini","buckets":[{"bucketId":"g-5h","displayName":"Five Hour","remainingFraction":0.6,"resetTime":"2099-01-01T05:00:00Z"}]}]}`))
			_ = gz.Close()
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer srv.Close()

	withAGYProbeHooks(t, srv.URL, srv.Client(), func(context.Context, []string) agyStoredSignIn {
		return agyStoredSignIn{
			State:      agySignInPresent,
			AuthMethod: "consumer",
			Email:      "dev@example.test",
			ExpiresAt:  time.Now().Add(time.Minute),
			HasAccess:  true,
			Token:      agyStoredToken{AccessToken: "live-access"},
		}
	})

	acc, quota := (Codec{}).ProbeStatus(context.Background(), platform.ResolvedExecutable{}, domain.RuntimeConfig{})
	if loadCalls.Load() != 1 || summaryCalls.Load() != 1 {
		t.Fatalf("expected 1 load + 1 summary call, got load=%d summary=%d", loadCalls.Load(), summaryCalls.Load())
	}
	if acc == nil || !acc.LoggedIn || acc.Email != "dev@example.test" || acc.Plan != "Google AI Pro" {
		t.Fatalf("unexpected account info: %+v", acc)
	}
	if quota == nil || len(quota.Buckets) != 1 || math.Abs(quota.Buckets[0].UsedPercent-40.0) > 0.01 {
		t.Fatalf("unexpected quota info: %+v", quota)
	}
}

func TestProbeStatusDirectConsumerFallbackOnEmptyProjectAnd403(t *testing.T) {
	for _, tc := range []struct {
		name       string
		loadStatus int
		loadBody   string
	}{
		{name: "empty_project", loadStatus: http.StatusOK, loadBody: `{"gcpManaged":false}`},
		{name: "regional_403", loadStatus: http.StatusForbidden, loadBody: `{"error":{"code":403,"message":"Eligibility check failed"}}`},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var gotProject string
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				switch r.URL.Path {
				case "/v1internal:loadCodeAssist":
					w.WriteHeader(tc.loadStatus)
					_, _ = w.Write([]byte(tc.loadBody))
				case "/v1internal:retrieveUserQuotaSummary":
					var body struct {
						Project string `json:"project"`
					}
					_ = json.NewDecoder(r.Body).Decode(&body)
					gotProject = body.Project
					_, _ = w.Write([]byte(`{"groups":[{"displayName":"Gemini","buckets":[{"bucketId":"g-5h","displayName":"5h","remainingFraction":0.9}]}]}`))
				default:
					w.WriteHeader(http.StatusNotFound)
				}
			}))
			defer srv.Close()

			withAGYProbeHooks(t, srv.URL, srv.Client(), func(context.Context, []string) agyStoredSignIn {
				return agyStoredSignIn{
					State:      agySignInPresent,
					AuthMethod: "consumer",
					ExpiresAt:  time.Now().Add(time.Hour),
					HasAccess:  true,
					Token:      agyStoredToken{AccessToken: "live-access"},
				}
			})

			acc, quota := (Codec{}).ProbeStatus(context.Background(), platform.ResolvedExecutable{}, domain.RuntimeConfig{})
			if gotProject != agyConsumerProject {
				t.Fatalf("expected fallback project %q, got %q", agyConsumerProject, gotProject)
			}
			if acc == nil || !acc.LoggedIn || quota == nil || len(quota.Buckets) != 1 {
				t.Fatalf("expected consumer fallback to succeed, got acc=%+v quota=%+v", acc, quota)
			}
		})
	}
}

func TestProbeStatusUsesCLIForTokenRenewal(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell fixture requires a POSIX shell")
	}
	t.Setenv("CLOUD_CODE_URL", "http://127.0.0.1:1")
	cli := filepath.Join(t.TempDir(), "agy")
	script := `#!/bin/sh
test -z "$CLOUD_CODE_URL" || exit 1
printf '%s\n' '{"groups":[{"displayName":"Gemini","buckets":[{"bucketId":"g-5h","displayName":"5h","remainingFraction":0.5}]}]}'
`
	if err := os.WriteFile(cli, []byte(script), 0o700); err != nil {
		t.Fatal(err)
	}
	withAGYProbeHooks(t, "", nil, func(context.Context, []string) agyStoredSignIn {
		return agyStoredSignIn{
			State: agySignInPresent, AuthMethod: "consumer", Email: "dev@example.test",
			ExpiresAt: time.Now().Add(-time.Minute), HasAccess: true, CanRenew: true,
			Token: agyStoredToken{AccessToken: "expired-token"},
		}
	})
	acc, quota := (Codec{}).ProbeStatus(t.Context(), platform.ResolvedExecutable{Path: cli}, domain.RuntimeConfig{})
	if acc == nil || !acc.LoggedIn || acc.Email != "dev@example.test" || quota == nil ||
		len(quota.Buckets) != 1 || quota.Buckets[0].UsedPercent != 50 {
		t.Fatalf("expected CLI renewal fallback to return quota, got account=%+v quota=%+v", acc, quota)
	}
}

func TestProbeStatusMissingSignIn(t *testing.T) {
	withAGYProbeHooks(t, "", nil, func(context.Context, []string) agyStoredSignIn {
		return agyStoredSignIn{State: agySignInMissing}
	})
	acc, quota := (Codec{}).ProbeStatus(t.Context(), platform.ResolvedExecutable{Path: "/nonexistent/agy"}, domain.RuntimeConfig{})
	if acc == nil || acc.LoggedIn || quota == nil || !strings.Contains(quota.Note, "not signed in") {
		t.Fatalf("expected sign-in hint without CLI fallback, got account=%+v quota=%+v", acc, quota)
	}
}

func TestAGYQuotaHTTPDoesNotFollowRedirects(t *testing.T) {
	calls := atomic.Int32{}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		http.Redirect(w, r, "/another-path", http.StatusTemporaryRedirect)
	}))
	defer server.Close()
	req, err := http.NewRequestWithContext(t.Context(), http.MethodGet, server.URL, nil)
	if err != nil {
		t.Fatal(err)
	}
	res, err := agyQuotaHTTPClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	res.Body.Close()
	if res.StatusCode != http.StatusTemporaryRedirect || calls.Load() != 1 {
		t.Fatalf("expected exactly one request with a redirect response, status=%d requests=%d", res.StatusCode, calls.Load())
	}
}

func TestProbeStatusLiveOptIn(t *testing.T) {
	if testing.Short() || strings.TrimSpace(os.Getenv("AKIVLI_LIVE_AGY_PROBE")) != "1" {
		t.Skip("set AKIVLI_LIVE_AGY_PROBE=1 to run live AGY quota verification")
	}
	start := time.Now()
	env := agyEnv(nil)
	stored := readAGYStoredSignIn(context.Background(), env)
	t.Logf("stored state=%s authMethod=%q hasAccess=%v canRenew=%v expired=%v",
		stored.State, stored.AuthMethod, stored.HasAccess, stored.CanRenew, stored.expiredAt(time.Now()))
	agyPath, err := exec.LookPath("agy")
	if err != nil {
		t.Logf("lookpath agy err: %v", err)
	}
	resolved := platform.ResolvedExecutable{Path: agyPath}
	acc, quota := (Codec{}).ProbeStatus(context.Background(), resolved, domain.RuntimeConfig{})
	elapsed := time.Since(start)
	if acc != nil {
		t.Logf("elapsed=%s loggedIn=%v authMethod=%q plan=%q hasEmail=%v",
			elapsed.Round(time.Millisecond), acc.LoggedIn, acc.AuthMethod, acc.Plan, acc.Email != "")
	} else {
		t.Logf("elapsed=%s acc=nil", elapsed.Round(time.Millisecond))
	}
	if quota != nil {
		t.Logf("buckets=%d credits=%q note=%q", len(quota.Buckets), quota.Credits, quota.Note)
		for _, b := range quota.Buckets {
			t.Logf("  bucket group=%q label=%q id=%q used=%.1f%% resets=%v", b.Group, b.Label, b.ID, b.UsedPercent, b.ResetsAt > 0)
		}
	} else {
		t.Logf("quota=nil")
	}
}
