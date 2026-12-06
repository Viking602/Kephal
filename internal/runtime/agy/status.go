package agy

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/platform"
	agent "kephal/internal/runtime"
)

const (
	agyCLITimeout        = 18 * time.Second
	agyTotalProbeTimeout = 20 * time.Second
)

// ProbeQuota refreshes AGY account and quota status directly without
// re-probing CLI version or model catalogs.
func (a *ACPAdapter) ProbeQuota(ctx context.Context, cfg domain.RuntimeConfig) (*agent.AccountInfo, *agent.QuotaInfo) {
	return a.probe.ProbeQuota(ctx, cfg)
}

// ProbeStatus queries live AGY per-model-group quota buckets via
// `agy -p /usage --output-format json` in an isolated probe home and enriches
// account display metadata from local non-secret settings.json.
func (Codec) ProbeStatus(ctx context.Context, resolved platform.ResolvedExecutable, cfg domain.RuntimeConfig) (*agent.AccountInfo, *agent.QuotaInfo) {
	env := agyEnv(cfg.Env)

	probeCtx, cancel := context.WithTimeout(ctx, agyTotalProbeTimeout)
	defer cancel()

	rawOut, rawErr, cliErr := probeAGYUsageCLI(probeCtx, resolved, env)
	if len(rawOut) > 0 {
		if acc, quota := parseAGYUsageJSON(rawOut); quota != nil {
			enrichAGYAccountFromSettings(acc, env)
			enrichAGYAccountFromDisplayCache(ctx, acc)
			return acc, quota
		}
	}

	if looksLikeAGYVerificationRequired(rawOut, rawErr) {
		acc := readAGYSettingsAccount(env)
		if acc == nil {
			acc = &agent.AccountInfo{LoggedIn: true, AuthMethod: "google"}
		}
		enrichAGYAccountFromDisplayCache(ctx, acc)
		return acc, &agent.QuotaInfo{
			Note: "AGY requires account verification (HTTP 403). Run `agy` in a terminal to complete verification in your browser.",
		}
	}

	if looksLikeAGYUnauthenticated(rawOut, rawErr) {
		acc := &agent.AccountInfo{LoggedIn: false, AuthMethod: "google"}
		enrichAGYAccountFromSettings(acc, env)
		return acc, &agent.QuotaInfo{
			Note: "AGY is not signed in. Run `agy` in a terminal to sign in.",
		}
	}

	acc := readAGYSettingsAccount(env)
	if cliErr != nil {
		return acc, &agent.QuotaInfo{Note: cliErr.Error()}
	}
	if acc != nil {
		return acc, &agent.QuotaInfo{Note: "AGY quota response contained no active quota buckets"}
	}
	return nil, nil
}

func envLookup(env []string, key string) (string, bool) {
	want := key
	if runtime.GOOS == "windows" {
		want = strings.ToUpper(key)
	}
	for i := len(env) - 1; i >= 0; i-- {
		k, v, ok := strings.Cut(env[i], "=")
		if !ok {
			continue
		}
		if runtime.GOOS == "windows" {
			if strings.EqualFold(k, want) {
				return v, true
			}
		} else if k == want {
			return v, true
		}
	}
	return "", false
}

func agyHomeDir(env []string) string {
	if runtime.GOOS == "windows" {
		if h, ok := envLookup(env, "USERPROFILE"); ok && strings.TrimSpace(h) != "" {
			return strings.TrimSpace(h)
		}
	}
	if h, ok := envLookup(env, "HOME"); ok && strings.TrimSpace(h) != "" {
		return strings.TrimSpace(h)
	}
	if home, err := os.UserHomeDir(); err == nil {
		return home
	}
	return ""
}

func agySettingsFilePaths(env []string) []string {
	var paths []string
	add := func(p string) {
		p = strings.TrimSpace(p)
		if p == "" {
			return
		}
		for _, existing := range paths {
			if existing == p {
				return
			}
		}
		paths = append(paths, p)
	}
	if gh, ok := envLookup(env, "GEMINI_HOME"); ok && strings.TrimSpace(gh) != "" {
		add(filepath.Join(strings.TrimSpace(gh), "antigravity-cli", "settings.json"))
	}
	if home := agyHomeDir(env); home != "" {
		add(filepath.Join(home, ".gemini", "antigravity-cli", "settings.json"))
	}
	return paths
}

// prepareAGYProbeHome isolates `agy models` and `agy -p /usage` under a Kephal-owned
// HOME directory (<dataDir>/runtime-profiles/agy/probe-home or a temporary directory)
// with ONLY login credentials (macOS Keychains, Linux keyrings, gcloud ADC file,
// antigravity-oauth-token, installation_id) and read-only runtime assets (bin, builtin)
// symlinked from the real home so probes write zero logs, conversations, or SQLite
// updates into the user's real ~/.gemini.
func prepareAGYProbeHome(ctx context.Context, baseEnv []string) ([]string, func()) {
	realHome := agyHomeDir(baseEnv)
	if realHome == "" {
		return baseEnv, func() {}
	}
	var (
		probeHome  string
		isTempHome bool
	)
	if dataDir := agent.DataDirFromContext(ctx); dataDir != "" {
		probeHome = filepath.Join(dataDir, "runtime-profiles", "agy", "probe-home")
		if err := os.MkdirAll(probeHome, 0o700); err != nil {
			return baseEnv, func() {}
		}
	} else {
		tmp, err := os.MkdirTemp("", "kephal-agy-probe-*")
		if err != nil {
			return baseEnv, func() {}
		}
		probeHome = tmp
		isTempHome = true
	}
	var linkedPaths []string
	cleanup := func() {
		if !isTempHome {
			return
		}
		// Explicitly unlink every symlink before removing the temp tree.
		for _, p := range linkedPaths {
			_ = os.Remove(p)
		}
		_ = os.RemoveAll(probeHome)
	}
	if filepath.Clean(realHome) == filepath.Clean(probeHome) {
		return baseEnv, cleanup
	}
	cfgDir := filepath.Join(probeHome, ".gemini", "config")
	appDataDir := filepath.Join(probeHome, ".gemini", "antigravity-cli")
	if os.MkdirAll(cfgDir, 0o700) != nil || os.MkdirAll(appDataDir, 0o700) != nil {
		cleanup()
		return baseEnv, func() {}
	}
	linkEntry := func(src, dst string, allowCopyFile bool) {
		info, err := os.Stat(src)
		if err != nil {
			return
		}
		if err := os.MkdirAll(filepath.Dir(dst), 0o700); err != nil {
			return
		}
		if cur, rerr := os.Readlink(dst); rerr == nil && cur == src {
			linkedPaths = append(linkedPaths, dst)
			return
		}
		if err := os.Remove(dst); err != nil && !errors.Is(err, os.ErrNotExist) {
			return
		}
		var linkErr error
		if info.IsDir() {
			linkErr = platform.LinkDirectory(src, dst)
		} else {
			linkErr = os.Symlink(src, dst)
		}
		if linkErr == nil {
			linkedPaths = append(linkedPaths, dst)
		} else if allowCopyFile && !info.IsDir() {
			if raw, rerr := os.ReadFile(src); rerr == nil {
				_ = os.WriteFile(dst, raw, 0o600)
			}
		}
	}
	realAppData := filepath.Join(realHome, ".gemini", "antigravity-cli")
	for _, name := range []string{"antigravity-oauth-token", "installation_id", "bin", "builtin"} {
		linkEntry(filepath.Join(realAppData, name), filepath.Join(appDataDir, name), true)
	}
	switch runtime.GOOS {
	case "darwin":
		// macOS Security.framework resolves the login keychain under $HOME/Library/Keychains.
		// AGY CLI's keyringAuth reads OAuth tokens from macOS Keychain, so overriding HOME
		// without linking Library/Keychains causes silent auth to fail as "not logged in".
		linkEntry(
			filepath.Join(realHome, "Library", "Keychains"),
			filepath.Join(probeHome, "Library", "Keychains"),
			false,
		)
	case "linux":
		if xdgData, ok := envLookup(baseEnv, "XDG_DATA_HOME"); !ok || strings.TrimSpace(xdgData) == "" {
			linkEntry(
				filepath.Join(realHome, ".local", "share", "keyrings"),
				filepath.Join(probeHome, ".local", "share", "keyrings"),
				false,
			)
		}
	}
	if runtime.GOOS != "windows" {
		// Preserve Google Application Default Credentials for Enterprise/Vertex AI users
		// without linking the rest of ~/.config.
		linkEntry(
			filepath.Join(realHome, ".config", "gcloud", "application_default_credentials.json"),
			filepath.Join(probeHome, ".config", "gcloud", "application_default_credentials.json"),
			true,
		)
	}
	overrides := []domain.EnvVar{{Key: "HOME", Value: probeHome}}
	if runtime.GOOS == "windows" {
		overrides = append(overrides, domain.EnvVar{Key: "USERPROFILE", Value: probeHome})
	}
	return agent.BuildEnv(baseEnv, nil, overrides), cleanup
}

func looksLikeAGYVerificationRequired(stdout, stderr []byte) bool {
	combined := strings.ToLower(string(stdout) + "\n" + string(stderr))
	for _, needle := range []string{
		"verification required",
		"verify your account",
		"account verification",
		"validation_required",
	} {
		if strings.Contains(combined, needle) {
			return true
		}
	}
	return false
}

func looksLikeAGYUnauthenticated(stdout, stderr []byte) bool {
	combined := strings.ToLower(string(stdout) + "\n" + string(stderr))
	for _, needle := range []string{
		"not signed in",
		"not logged in",
		"sign in",
		"please log in",
		"unauthenticated",
		"authentication required",
		"no valid credentials",
		"oauth login",
		"opening browser",
	} {
		if strings.Contains(combined, needle) {
			return true
		}
	}
	return false
}

// probeAGYUsageCLI executes `agy -p /usage --output-format json` in an isolated temp
// directory with tools/MCP disabled and browser openers blocked so it cannot hang on
// workspace MCP startup or pop open unexpected browser tabs.
func probeAGYUsageCLI(ctx context.Context, resolved platform.ResolvedExecutable, baseEnv []string) ([]byte, []byte, error) {
	if strings.TrimSpace(resolved.Path) == "" {
		return nil, nil, errors.New("AGY CLI executable not found")
	}
	cliCtx, cancel := context.WithTimeout(ctx, agyCLITimeout)
	defer cancel()

	tmpDir, err := os.MkdirTemp("", "kephal-agy-usage-*")
	if err != nil {
		return nil, nil, err
	}
	defer os.RemoveAll(tmpDir)

	agentDir := filepath.Join(tmpDir, ".agents", "agents", "kephal-usage")
	if err := os.MkdirAll(agentDir, 0o700); err == nil {
		agentDoc := strings.Join([]string{
			"---",
			"name: kephal-usage",
			"description: Read CLI usage only",
			"mainAgent: true",
			"subagent: false",
			"tools: []",
			"mcpServers: []",
			"---",
			"Do not run model prompts or tools.",
			"",
		}, "\n")
		_ = os.WriteFile(filepath.Join(agentDir, "agent.md"), []byte(agentDoc), 0o600)
	}

	// Block browser openers in PATH / BROWSER so CLI probes never pop browser login windows.
	browserShim := filepath.Join(tmpDir, "open")
	if runtime.GOOS == "windows" {
		browserShim = filepath.Join(tmpDir, "open.cmd")
		_ = os.WriteFile(browserShim, []byte("@exit /b 1\r\n"), 0o600)
	} else {
		for _, name := range []string{"open", "xdg-open"} {
			_ = os.WriteFile(filepath.Join(tmpDir, name), []byte("#!/bin/sh\nexit 1\n"), 0o700)
		}
	}

	isolatedEnv, cleanupProbeHome := prepareAGYProbeHome(ctx, baseEnv)
	defer cleanupProbeHome()
	pathVal, _ := envLookup(isolatedEnv, "PATH")
	childEnv := agent.BuildEnv(isolatedEnv, []string{"CLOUD_CODE_URL"}, []domain.EnvVar{
		{Key: "PATH", Value: tmpDir + string(os.PathListSeparator) + pathVal},
		{Key: "BROWSER", Value: browserShim},
	})

	timeoutSec := 16
	if dl, ok := cliCtx.Deadline(); ok {
		if rem := int(time.Until(dl).Seconds()); rem >= 2 && rem < timeoutSec {
			timeoutSec = rem
		}
	}

	args := append(append([]string(nil), resolved.PrefixArgs...),
		"-p", "/usage",
		"--output-format", "json",
		"--agent", "kephal-usage",
		"--print-timeout", fmt.Sprintf("%ds", timeoutSec),
	)
	cmd := exec.CommandContext(cliCtx, resolved.Path, args...)
	cmd.Dir = tmpDir
	cmd.Env = childEnv
	platform.Hide(cmd)

	stdout, childOut, err := platform.OpenChildOutputPipe()
	if err != nil {
		return nil, nil, err
	}
	stderr, childErr, err := platform.OpenChildOutputPipe()
	if err != nil {
		_ = stdout.Close()
		_ = childOut.Close()
		return nil, nil, err
	}
	cmd.Stdout = childOut
	cmd.Stderr = childErr
	proc, err := platform.Start(cmd)
	_ = childOut.Close()
	_ = childErr.Close()
	if err != nil {
		_ = stdout.Close()
		_ = stderr.Close()
		return nil, nil, err
	}
	defer func() {
		proc.Stop()
		_ = stdout.Close()
		_ = stderr.Close()
	}()

	var outBuf, errBuf bytes.Buffer
	read := func(dst *bytes.Buffer, src io.Reader, limit int64) <-chan struct{} {
		done := make(chan struct{})
		go func() {
			defer close(done)
			_, _ = io.CopyN(dst, src, limit)
			_, _ = io.Copy(io.Discard, src)
		}()
		return done
	}
	outDone := read(&outBuf, stdout, 1<<20)
	errDone := read(&errBuf, stderr, 64<<10)
	waitDone := make(chan error, 1)
	go func() { waitDone <- proc.Wait() }()

	var waitErr error
	select {
	case waitErr = <-waitDone:
	case <-cliCtx.Done():
		proc.Stop()
	}
	drainCtx, stopDrain := context.WithTimeout(cliCtx, 250*time.Millisecond)
	defer stopDrain()
	drain := func(done <-chan struct{}, pipe io.Closer) {
		select {
		case <-done:
		case <-drainCtx.Done():
			_ = pipe.Close()
			<-done
		}
	}
	drain(outDone, stdout)
	drain(errDone, stderr)
	if cliCtx.Err() != nil {
		return nil, errBuf.Bytes(), errors.New("Quota request timed out")
	}
	if waitErr != nil && outBuf.Len() == 0 {
		return nil, errBuf.Bytes(), errors.New("AGY usage CLI exited with error")
	}
	return outBuf.Bytes(), errBuf.Bytes(), nil
}

type agyUsageBucketRaw struct {
	ID                     string          `json:"id"`
	BucketID               string          `json:"bucketId"`
	BucketIDSnake          string          `json:"bucket_id"`
	Name                   string          `json:"name"`
	DisplayName            string          `json:"displayName"`
	DisplayNameSnake       string          `json:"display_name"`
	Description            string          `json:"description"`
	Window                 string          `json:"window"`
	Disabled               bool            `json:"disabled"`
	RemainingFraction      *float64        `json:"remainingFraction"`
	RemainingFractionSnake *float64        `json:"remaining_fraction"`
	UsedFraction           *float64        `json:"usedFraction"`
	UsedFractionSnake      *float64        `json:"used_fraction"`
	Remaining              json.RawMessage `json:"remaining"`
	ResetTime              json.RawMessage `json:"resetTime"`
	ResetTimeSnake         json.RawMessage `json:"reset_time"`
}

type agyUsageGroupRaw struct {
	Name             string              `json:"name"`
	DisplayName      string              `json:"displayName"`
	DisplayNameSnake string              `json:"display_name"`
	Description      string              `json:"description"`
	Buckets          []agyUsageBucketRaw `json:"buckets"`
}

type agyUsageDataRaw struct {
	Description string             `json:"description"`
	Credits     string             `json:"credits"`
	Groups      []agyUsageGroupRaw `json:"groups"`
}

func extractAGYBucketUsedPercent(b agyUsageBucketRaw) (float64, bool) {
	if frac := firstFloatPtr(b.RemainingFraction, b.RemainingFractionSnake); frac != nil {
		return clampPercent((1.0 - *frac) * 100.0), true
	}
	if len(b.Remaining) > 0 {
		var rem struct {
			RemainingFraction      *float64 `json:"remainingFraction"`
			RemainingFractionSnake *float64 `json:"remaining_fraction"`
			Case                   string   `json:"case"`
			Value                  *float64 `json:"value"`
		}
		if json.Unmarshal(b.Remaining, &rem) == nil {
			if frac := firstFloatPtr(rem.RemainingFraction, rem.RemainingFractionSnake); frac != nil {
				return clampPercent((1.0 - *frac) * 100.0), true
			}
			if rem.Case == "remainingFraction" && rem.Value != nil {
				return clampPercent((1.0 - *rem.Value) * 100.0), true
			}
		}
	}
	if frac := firstFloatPtr(b.UsedFraction, b.UsedFractionSnake); frac != nil {
		return clampPercent((*frac) * 100.0), true
	}
	return 0, false
}

func firstFloatPtr(ptrs ...*float64) *float64 {
	for _, p := range ptrs {
		if p != nil {
			return p
		}
	}
	return nil
}

func clampPercent(v float64) float64 {
	if v < 0 {
		return 0
	}
	if v > 100 {
		return 100
	}
	return v
}

func parseAGYResetTime(raws ...json.RawMessage) int64 {
	for _, raw := range raws {
		trimmed := strings.TrimSpace(string(raw))
		if trimmed == "" || trimmed == "null" {
			continue
		}
		var s string
		if json.Unmarshal(raw, &s) == nil {
			s = strings.TrimSpace(s)
			if s == "" {
				continue
			}
			if ts, err := time.Parse(time.RFC3339Nano, s); err == nil {
				if u := ts.Unix(); u > 0 {
					return u
				}
				return 0
			}
			if ts, err := time.Parse(time.RFC3339, s); err == nil {
				if u := ts.Unix(); u > 0 {
					return u
				}
				return 0
			}
			if n, err := strconv.ParseFloat(s, 64); err == nil && n > 0 {
				if n > 1e11 {
					return int64(n / 1000)
				}
				return int64(n)
			}
			continue
		}
		var n float64
		if json.Unmarshal(raw, &n) == nil && n > 0 {
			if n > 1e11 {
				return int64(n / 1000)
			}
			return int64(n)
		}
	}
	return 0
}

func buildAGYQuotaFromData(data agyUsageDataRaw) *agent.QuotaInfo {
	quota := &agent.QuotaInfo{
		Credits:   agent.FormatCredits(data.Credits),
		UpdatedAt: time.Now().Unix(),
	}
	for _, g := range data.Groups {
		groupName := firstNonEmpty(g.DisplayName, g.DisplayNameSnake, g.Name)
		groupBuckets := make([]agent.QuotaBucket, 0, len(g.Buckets))
		for _, b := range g.Buckets {
			if b.Disabled {
				continue
			}
			usedPct, ok := extractAGYBucketUsedPercent(b)
			if !ok {
				continue
			}
			id := firstNonEmpty(b.BucketID, b.BucketIDSnake, b.ID)
			displayName := firstNonEmpty(b.DisplayName, b.DisplayNameSnake, b.Name)
			label, mins := normalizeAGYWindow(b.Window, displayName, id)
			resetsAt := parseAGYResetTime(b.ResetTime, b.ResetTimeSnake)
			groupBuckets = append(groupBuckets, agent.QuotaBucket{
				ID:            id,
				Group:         groupName,
				Label:         label,
				UsedPercent:   usedPct,
				ResetsAt:      resetsAt,
				WindowMinutes: mins,
				Description:   strings.TrimSpace(b.Description),
			})
		}
		// Place shorter rolling windows (5h) ahead of longer windows (weekly) for clean scanning.
		sort.SliceStable(groupBuckets, func(i, j int) bool {
			if groupBuckets[i].WindowMinutes == 0 || groupBuckets[j].WindowMinutes == 0 {
				return false
			}
			return groupBuckets[i].WindowMinutes < groupBuckets[j].WindowMinutes
		})
		quota.Buckets = append(quota.Buckets, groupBuckets...)
	}
	if len(quota.Buckets) == 0 && quota.Credits == "" {
		return nil
	}
	return quota
}

func stripGlogLines(raw []byte) []byte {
	if !bytes.ContainsAny(raw, "IWEF") {
		return raw
	}
	lines := bytes.Split(raw, []byte{'\n'})
	out := make([][]byte, 0, len(lines))
	for _, line := range lines {
		t := bytes.TrimSpace(line)
		// Match glog diagnostic lines such as: I1122 22:27:28.123456 12345 file.go:42] ...
		if len(t) > 20 && (t[0] == 'I' || t[0] == 'W' || t[0] == 'E' || t[0] == 'F') &&
			t[1] >= '0' && t[1] <= '9' && t[5] == ' ' && bytes.Contains(t, []byte{']'}) {
			continue
		}
		out = append(out, line)
	}
	return bytes.Join(out, []byte{'\n'})
}

func parseAGYUsageJSON(raw []byte) (*agent.AccountInfo, *agent.QuotaInfo) {
	trimmed := bytes.TrimSpace(stripGlogLines(raw))
	if len(trimmed) == 0 {
		return nil, nil
	}
	if idx := bytes.IndexByte(trimmed, '{'); idx > 0 {
		trimmed = trimmed[idx:]
	}
	var resp struct {
		Status  string `json:"status"`
		Command *struct {
			Name string          `json:"name"`
			Data agyUsageDataRaw `json:"data"`
		} `json:"command"`
		Groups []agyUsageGroupRaw `json:"groups"`
	}
	if json.Unmarshal(trimmed, &resp) != nil {
		return nil, nil
	}
	var data agyUsageDataRaw
	if resp.Command != nil {
		if !strings.EqualFold(resp.Status, "SUCCESS") && len(resp.Command.Data.Groups) == 0 {
			return nil, nil
		}
		data = resp.Command.Data
	} else if len(resp.Groups) > 0 {
		data.Groups = resp.Groups
	} else {
		return nil, nil
	}

	quota := buildAGYQuotaFromData(data)
	if quota == nil {
		return nil, nil
	}
	acc := &agent.AccountInfo{
		LoggedIn:   true,
		AuthMethod: "google",
	}
	return acc, quota
}

func normalizeAGYWindow(window, name, id string) (string, int) {
	w := strings.ToLower(strings.TrimSpace(window))
	n := strings.ToLower(strings.TrimSpace(name))
	i := strings.ToLower(strings.TrimSpace(id))
	combined := n + " " + i
	switch {
	case w == "5h" || w == "five_hour" || w == "five_hours" || w == "session" ||
		(w == "" && (strings.Contains(combined, "five hour") || strings.Contains(combined, "5-hour") || strings.Contains(combined, "5h"))):
		return "5h", 300
	case w == "weekly" || w == "week" || w == "7d" || w == "seven_days" ||
		(w == "" && (strings.Contains(combined, "weekly") || strings.Contains(combined, "7d"))):
		return "7d", 10080
	case w == "daily" || w == "24h" ||
		(w == "" && (strings.Contains(combined, "daily") || strings.Contains(combined, "24h"))):
		return "24h", 1440
	case w != "":
		return w, 0
	case name != "":
		return strings.TrimSpace(name), 0
	case id != "":
		return strings.TrimSpace(id), 0
	default:
		return "Quota", 0
	}
}

// readAGYSettingsAccount reads strictly non-secret account display metadata
// (authType, email, tier) from AGY's local settings.json if present.
func readAGYSettingsAccount(env []string) *agent.AccountInfo {
	acc := &agent.AccountInfo{LoggedIn: true, AuthMethod: "google"}
	enrichAGYAccountFromSettings(acc, env)
	if acc.Email == "" && acc.Plan == "" {
		return nil
	}
	return acc
}

func enrichAGYAccountFromSettings(acc *agent.AccountInfo, env []string) {
	if acc == nil {
		return
	}
	for _, p := range agySettingsFilePaths(env) {
		b, err := os.ReadFile(p)
		if err != nil {
			continue
		}
		var cfg struct {
			AuthType string `json:"authType"`
			Email    string `json:"email"`
			Tier     string `json:"tier"`
		}
		if json.Unmarshal(b, &cfg) != nil {
			continue
		}
		if strings.TrimSpace(cfg.AuthType) != "" {
			acc.AuthMethod = strings.TrimSpace(cfg.AuthType)
		}
		if strings.TrimSpace(cfg.Email) != "" && acc.Email == "" {
			acc.Email = strings.TrimSpace(cfg.Email)
		}
		if strings.TrimSpace(cfg.Tier) != "" && acc.Plan == "" {
			acc.Plan = strings.TrimSpace(cfg.Tier)
		}
		return
	}
}

// SaveDisplayAccountEmail persists only the non-secret Google display email
// observed during `agy acp --login` so Kephal can display the signed-in account
// cleanly when AGY's local settings.json omits the email field.
func SaveDisplayAccountEmail(dataDir, email string) {
	dataDir = strings.TrimSpace(dataDir)
	email = strings.TrimSpace(email)
	if dataDir == "" || email == "" || !strings.Contains(email, "@") {
		return
	}
	dir := filepath.Join(dataDir, "runtime-profiles", "agy")
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return
	}
	payload, err := json.Marshal(struct {
		Email string `json:"email"`
	}{Email: email})
	if err != nil {
		return
	}
	_ = os.WriteFile(filepath.Join(dir, "display_account.json"), payload, 0o600)
}

func enrichAGYAccountFromDisplayCache(ctx context.Context, acc *agent.AccountInfo) {
	if acc == nil || !acc.LoggedIn || acc.Email != "" {
		return
	}
	dataDir := strings.TrimSpace(agent.DataDirFromContext(ctx))
	if dataDir == "" {
		return
	}
	raw, err := os.ReadFile(filepath.Join(dataDir, "runtime-profiles", "agy", "display_account.json"))
	if err != nil {
		return
	}
	var doc struct {
		Email string `json:"email"`
	}
	if json.Unmarshal(raw, &doc) == nil && strings.Contains(strings.TrimSpace(doc.Email), "@") {
		acc.Email = strings.TrimSpace(doc.Email)
	}
}
