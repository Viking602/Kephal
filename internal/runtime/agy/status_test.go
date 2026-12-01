package agy

import (
	"math"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"kephal/internal/domain"
	"kephal/internal/platform"
	agent "kephal/internal/runtime"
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

func TestParseAGYUsageEpochResetTimeNormalizedToZero(t *testing.T) {
	raw := []byte(`{
		"status": "SUCCESS",
		"command": {
			"name": "usage",
			"data": {
				"groups": [{
					"name": "Claude and GPT models",
					"buckets": [{
						"id": "3p-5h",
						"name": "Five Hour Limit Remaining",
						"window": "5h",
						"remaining_fraction": 1,
						"reset_time": "1970-01-01T00:00:00Z"
					}]
				}]
			}
		}
	}`)
	_, quota := parseAGYUsageJSON(raw)
	if quota == nil || len(quota.Buckets) != 1 {
		t.Fatalf("expected 1 quota bucket, got %+v", quota)
	}
	if quota.Buckets[0].ResetsAt != 0 {
		t.Fatalf("expected epoch reset_time to normalize to 0, got %d", quota.Buckets[0].ResetsAt)
	}
}

func TestProbeStatusQueriesUsageCLIWithoutManualQuotaContext(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell fixture requires a POSIX shell")
	}
	geminiHome := t.TempDir()
	settingsDir := filepath.Join(geminiHome, "antigravity-cli")
	if err := os.MkdirAll(settingsDir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(settingsDir, "settings.json"),
		[]byte(`{"authType":"google","email":"dev@example.test","tier":"Google AI Pro"}`), 0o600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("GEMINI_HOME", geminiHome)

	cli := filepath.Join(t.TempDir(), "agy")
	script := `#!/bin/sh
printf '%s\n' '{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","name":"Five Hour Limit","window":"5h","remaining_fraction":0.75,"reset_time":"2099-01-01T05:00:00Z"}]}]}}}'
`
	if err := os.WriteFile(cli, []byte(script), 0o700); err != nil {
		t.Fatal(err)
	}

	// Standard/polling probes without WithManualQuota must still invoke `agy -p /usage`.
	acc, quota := (Codec{}).ProbeStatus(t.Context(), platform.ResolvedExecutable{Path: cli}, domain.RuntimeConfig{})
	if acc == nil || !acc.LoggedIn || acc.Email != "dev@example.test" || acc.Plan != "Google AI Pro" {
		t.Fatalf("expected enriched settings account, got account=%+v", acc)
	}
	if quota == nil || len(quota.Buckets) != 1 || math.Abs(quota.Buckets[0].UsedPercent-25.0) > 0.01 {
		t.Fatalf("expected live CLI quota without manual context, got quota=%+v", quota)
	}
}

func TestProbeStatusUsesOfficialCLIIsolatedAndEnrichesSettings(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell fixture requires a POSIX shell")
	}
	geminiHome := t.TempDir()
	settingsDir := filepath.Join(geminiHome, "antigravity-cli")
	if err := os.MkdirAll(settingsDir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(settingsDir, "settings.json"),
		[]byte(`{"authType":"google","email":"dev@example.test","tier":"Google AI Pro"}`), 0o600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("GEMINI_HOME", geminiHome)
	t.Setenv("CLOUD_CODE_URL", "http://127.0.0.1:1")

	cli := filepath.Join(t.TempDir(), "agy")
	script := `#!/bin/sh
test -z "$CLOUD_CODE_URL" || exit 1
test -n "$BROWSER" || exit 2
printf '%s\n' '{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","name":"Five Hour Limit","window":"5h","remaining_fraction":0.6,"reset_time":"2099-01-01T05:00:00Z"}]}]}}}'
`
	if err := os.WriteFile(cli, []byte(script), 0o700); err != nil {
		t.Fatal(err)
	}

	acc, quota := (Codec{}).ProbeStatus(agent.WithQuotaProbe(t.Context()), platform.ResolvedExecutable{Path: cli}, domain.RuntimeConfig{})
	if acc == nil || !acc.LoggedIn || acc.Email != "dev@example.test" || acc.Plan != "Google AI Pro" {
		t.Fatalf("expected CLI probe enriched from settings.json, got account=%+v", acc)
	}
	if quota == nil || len(quota.Buckets) != 1 || math.Abs(quota.Buckets[0].UsedPercent-40.0) > 0.01 {
		t.Fatalf("expected CLI quota buckets, got quota=%+v", quota)
	}
	// Verify ACPAdapter implements agent.QuotaProber for lightweight quota-only refreshes.
	var _ agent.QuotaProber = NewACPAdapter(cli)
}

func TestProbeStatusCLINotSignedIn(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell fixture requires a POSIX shell")
	}
	t.Setenv("GEMINI_HOME", t.TempDir())
	cli := filepath.Join(t.TempDir(), "agy")
	script := `#!/bin/sh
echo "Authentication required: please sign in to continue" >&2
exit 1
`
	if err := os.WriteFile(cli, []byte(script), 0o700); err != nil {
		t.Fatal(err)
	}

	acc, quota := (Codec{}).ProbeStatus(agent.WithManualQuota(t.Context()), platform.ResolvedExecutable{Path: cli}, domain.RuntimeConfig{})
	if acc == nil || acc.LoggedIn || quota == nil || !strings.Contains(quota.Note, "not signed in") {
		t.Fatalf("expected logged-out account with sign-in hint, got account=%+v quota=%+v", acc, quota)
	}
}

func TestProbeStatusCLIVerificationRequired(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell fixture requires a POSIX shell")
	}
	t.Setenv("GEMINI_HOME", t.TempDir())
	cli := filepath.Join(t.TempDir(), "agy")
	script := `#!/bin/sh
echo "PERMISSION_DENIED (code 403): Verify your account to continue." >&2
exit 1
`
	if err := os.WriteFile(cli, []byte(script), 0o700); err != nil {
		t.Fatal(err)
	}

	acc, quota := (Codec{}).ProbeStatus(agent.WithManualQuota(t.Context()), platform.ResolvedExecutable{Path: cli}, domain.RuntimeConfig{})
	if acc == nil || !acc.LoggedIn {
		t.Fatalf("verification required should preserve logged-in account state, got account=%+v", acc)
	}
	if quota == nil || !strings.Contains(quota.Note, "account verification") {
		t.Fatalf("expected account verification guidance note, got quota=%+v", quota)
	}
}

func TestProbeStatusCLITransientError(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell fixture requires a POSIX shell")
	}
	t.Setenv("GEMINI_HOME", t.TempDir())
	cli := filepath.Join(t.TempDir(), "agy")
	script := `#!/bin/sh
echo "temporary network error" >&2
exit 1
`
	if err := os.WriteFile(cli, []byte(script), 0o700); err != nil {
		t.Fatal(err)
	}

	_, quota := (Codec{}).ProbeStatus(agent.WithManualQuota(t.Context()), platform.ResolvedExecutable{Path: cli}, domain.RuntimeConfig{})
	if quota == nil || quota.Note == "" {
		t.Fatalf("expected diagnostic note on CLI error, got quota=%+v", quota)
	}
}

func TestPrepareAGYProbeHomeZeroIntrusion(t *testing.T) {
	realHome := t.TempDir()
	realAppData := filepath.Join(realHome, ".gemini", "antigravity-cli")
	if err := os.MkdirAll(filepath.Join(realAppData, "conversations"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(realAppData, "brain"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(realAppData, "bin"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(realAppData, "builtin"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(realAppData, "antigravity-oauth-token"), []byte("tok"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(realAppData, "installation_id"), []byte("inst-1"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(realAppData, "conversation_summaries.db"), []byte("host-db"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(realAppData, "settings.json"), []byte(`{"trustedWorkspaces":[]}`), 0o600); err != nil {
		t.Fatal(err)
	}
	if runtime.GOOS == "darwin" {
		keychainsDir := filepath.Join(realHome, "Library", "Keychains")
		prefsDir := filepath.Join(realHome, "Library", "Preferences")
		if err := os.MkdirAll(keychainsDir, 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.MkdirAll(prefsDir, 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(keychainsDir, "login.keychain-db"), []byte("sentinel"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	if runtime.GOOS != "windows" {
		gcloudDir := filepath.Join(realHome, ".config", "gcloud")
		if err := os.MkdirAll(gcloudDir, 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(gcloudDir, "application_default_credentials.json"), []byte(`{"type":"authorized_user"}`), 0o600); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(gcloudDir, "configurations"), []byte("host-only"), 0o600); err != nil {
			t.Fatal(err)
		}
	}

	dataDir := t.TempDir()
	baseEnv := []string{"HOME=" + realHome}
	if runtime.GOOS == "windows" {
		baseEnv = append(baseEnv, "USERPROFILE="+realHome)
	}
	probeEnv, cleanup := prepareAGYProbeHome(agent.WithDataDir(t.Context(), dataDir), baseEnv)
	defer cleanup()

	wantProbeHome := filepath.Join(dataDir, "runtime-profiles", "agy", "probe-home")
	gotHome, ok := envLookup(probeEnv, "HOME")
	if !ok || gotHome != wantProbeHome {
		t.Fatalf("expected HOME=%q, got %q (ok=%v)", wantProbeHome, gotHome, ok)
	}
	probeAppData := filepath.Join(wantProbeHome, ".gemini", "antigravity-cli")
	for _, linked := range []string{"antigravity-oauth-token", "installation_id", "bin", "builtin"} {
		if _, err := os.Lstat(filepath.Join(probeAppData, linked)); err != nil {
			t.Fatalf("expected login/runtime asset %q inside probe home: %v", linked, err)
		}
	}
	for _, forbidden := range []string{"conversations", "brain", "conversation_summaries.db", "settings.json"} {
		if _, err := os.Lstat(filepath.Join(probeAppData, forbidden)); !os.IsNotExist(err) {
			t.Fatalf("probe home must NOT link host state %q (err=%v)", forbidden, err)
		}
	}
	if runtime.GOOS == "darwin" {
		kcDst := filepath.Join(wantProbeHome, "Library", "Keychains")
		target, err := os.Readlink(kcDst)
		if err != nil || target != filepath.Join(realHome, "Library", "Keychains") {
			t.Fatalf("expected macOS Library/Keychains symlink -> %q, got target=%q err=%v",
				filepath.Join(realHome, "Library", "Keychains"), target, err)
		}
		if _, err := os.Lstat(filepath.Join(wantProbeHome, "Library", "Preferences")); !os.IsNotExist(err) {
			t.Fatalf("probe home must NOT link Library/Preferences (err=%v)", err)
		}
	}
	if runtime.GOOS != "windows" {
		adcDst := filepath.Join(wantProbeHome, ".config", "gcloud", "application_default_credentials.json")
		if _, err := os.Lstat(adcDst); err != nil {
			t.Fatalf("expected gcloud ADC credential link inside probe home: %v", err)
		}
		if _, err := os.Lstat(filepath.Join(wantProbeHome, ".config", "gcloud", "configurations")); !os.IsNotExist(err) {
			t.Fatalf("probe home must NOT link unrelated gcloud files (err=%v)", err)
		}
	}

	// Verify temp-home cleanup unlinks symlinks safely without touching host Keychains.
	tmpEnv, tmpCleanup := prepareAGYProbeHome(t.Context(), baseEnv)
	tmpHome, _ := envLookup(tmpEnv, "HOME")
	tmpCleanup()
	if _, err := os.Lstat(tmpHome); !os.IsNotExist(err) {
		t.Fatalf("expected temp probe home %q to be removed on cleanup (err=%v)", tmpHome, err)
	}
	if runtime.GOOS == "darwin" {
		sentinel := filepath.Join(realHome, "Library", "Keychains", "login.keychain-db")
		if b, err := os.ReadFile(sentinel); err != nil || string(b) != "sentinel" {
			t.Fatalf("temp cleanup must never modify host Keychains: data=%q err=%v", string(b), err)
		}
	}
}
