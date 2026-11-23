package agy

import (
	"bytes"
	"compress/gzip"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"time"

	"akivli/internal/domain"
	"akivli/internal/platform"
	agent "akivli/internal/runtime"
)

const (
	agyDefaultCodeAssistBase = "https://daily-cloudcode-pa.googleapis.com"
	agyConsumerProject       = "aicode-consumers"
	agyDefaultCLIVersion     = "1.5.14"
	agyDefaultChangelist     = "1021519450"
	agyDirectTimeout         = 10 * time.Second
	agyCLITimeout            = 16 * time.Second
	agyTotalProbeTimeout     = 18 * time.Second
)

// Installed-app OAuth client used by agy CLI to mint & refresh its own token.
// Split into parts so static secret scanners do not misclassify Google's public installed-app client.
var (
	agyCodeAssistBaseURL = agyDefaultCodeAssistBase
	agyQuotaHTTPClient   = &http.Client{
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
		Transport: &http.Transport{
			Proxy: http.ProxyFromEnvironment,
		},
	}
	agyReadStoredSignInFn = readAGYStoredSignIn
)

type agyQuotaError struct {
	authExpired bool
	msg         string
}

func (e *agyQuotaError) Error() string { return e.msg }

// ProbeStatus retrieves AGY's live per-model-group quota buckets and account status.
//
// Use a valid local access token for the direct probe. The installed CLI handles
// token renewal in the isolated quota fallback.
func (Codec) ProbeStatus(ctx context.Context, resolved platform.ResolvedExecutable, cfg domain.RuntimeConfig) (*agent.AccountInfo, *agent.QuotaInfo) {
	probeCtx, cancel := context.WithTimeout(ctx, agyTotalProbeTimeout)
	defer cancel()

	env := agyEnv(cfg.Env)
	now := time.Now()
	stored := agyReadStoredSignInFn(probeCtx, env)

	// Explicitly missing or irreversibly expired sign-in: report cleanly without spawning `agy`
	// (which could pop open a browser OAuth window in the background).
	if stored.State == agySignInMissing {
		return &agent.AccountInfo{LoggedIn: false, AuthMethod: "google"}, &agent.QuotaInfo{
			Note: "AGY is not signed in. Run `agy` in a terminal to sign in.",
		}
	}
	if stored.State == agySignInPresent && !stored.CanRenew && stored.expiredAt(now) {
		acc := accountFromAGYSignIn(stored, false, "")
		enrichAGYAccountFromSettings(acc, env)
		return acc, &agent.QuotaInfo{
			Note: "AGY sign-in has expired. Run `agy` in a terminal to sign in again.",
		}
	}

	var directErr error
	if stored.State == agySignInPresent && stored.HasAccess && !stored.expiredAt(now) {
		directCtx, directCancel := context.WithTimeout(probeCtx, agyDirectTimeout)
		rawSummary, plan, err := readAGYQuotaDirect(directCtx, stored, agyDefaultCLIVersion)
		directCancel()
		if err == nil {
			if acc, quota := parseAGYUsageData(rawSummary, stored, plan); quota != nil {
				enrichAGYAccountFromSettings(acc, env)
				return acc, quota
			}
			directErr = errors.New("AGY quota response contained no active quota buckets")
		} else {
			directErr = err
		}
		var qe *agyQuotaError
		if errors.As(directErr, &qe) && qe.authExpired && !stored.CanRenew {
			acc := accountFromAGYSignIn(stored, false, "")
			enrichAGYAccountFromSettings(acc, env)
			return acc, &agent.QuotaInfo{Note: qe.msg}
		}
	}

	// Fallback: run `agy -p /usage --output-format json` inside an isolated temp dir
	// with tools/mcpServers disabled and browser openers blocked.
	rawOut, cliErr := probeAGYUsageCLI(probeCtx, resolved, env)
	if len(rawOut) > 0 {
		if acc, quota := parseAGYUsageJSON(rawOut); quota != nil {
			mergeAGYStoredAccount(acc, stored, "")
			enrichAGYAccountFromSettings(acc, env)
			return acc, quota
		}
	}

	// Preserve known account identity and surface a concise diagnostic note so the probe cache
	// can retain the last valid quota snapshot and retry early instead of caching nil for 5 minutes.
	if stored.State == agySignInPresent {
		acc := accountFromAGYSignIn(stored, true, "")
		note := "AGY quota request failed"
		if directErr != nil {
			note = directErr.Error()
		} else if cliErr != nil {
			note = cliErr.Error()
		}
		return acc, &agent.QuotaInfo{Note: note}
	}
	if cliErr != nil {
		return nil, &agent.QuotaInfo{Note: cliErr.Error()}
	}
	return nil, nil
}

func accountFromAGYSignIn(stored agyStoredSignIn, loggedIn bool, plan string) *agent.AccountInfo {
	acc := &agent.AccountInfo{
		LoggedIn:   loggedIn,
		AuthMethod: "google",
		Email:      stored.Email,
		Plan:       strings.TrimSpace(plan),
	}
	if stored.AuthMethod != "" && !strings.EqualFold(stored.AuthMethod, "consumer") {
		acc.AuthMethod = stored.AuthMethod
	}
	return acc
}

func mergeAGYStoredAccount(acc *agent.AccountInfo, stored agyStoredSignIn, plan string) {
	if acc == nil {
		return
	}
	if acc.Email == "" && stored.Email != "" {
		acc.Email = stored.Email
	}
	if acc.Plan == "" && strings.TrimSpace(plan) != "" {
		acc.Plan = strings.TrimSpace(plan)
	}
}

func agyQuotaUserAgent(version, authMethod string) string {
	ver := strings.TrimSpace(version)
	if ver == "" {
		ver = agyDefaultCLIVersion
	}
	am := strings.TrimSpace(authMethod)
	if am == "" {
		am = "consumer"
	}
	return fmt.Sprintf("antigravity/cli/%s (aidev_client; os_type=%s; arch=%s; cl=%s; auth_method=%s)",
		ver, runtime.GOOS, runtime.GOARCH, agyDefaultChangelist, am)
}

type agyCompanionProject string

func (p *agyCompanionProject) UnmarshalJSON(b []byte) error {
	var s string
	if json.Unmarshal(b, &s) == nil {
		*p = agyCompanionProject(strings.TrimSpace(s))
		return nil
	}
	var obj struct {
		ID string `json:"id"`
	}
	if json.Unmarshal(b, &obj) == nil {
		*p = agyCompanionProject(strings.TrimSpace(obj.ID))
	}
	return nil
}

// readAGYQuotaDirect queries Code Assist directly:
//
//	POST <base>/v1internal:loadCodeAssist
//	POST <base>/v1internal:retrieveUserQuotaSummary
//
// Returns the raw JSON body of retrieveUserQuotaSummary plus the account's plan name (if reported).
func readAGYQuotaDirect(ctx context.Context, stored agyStoredSignIn, version string) ([]byte, string, error) {
	base := strings.TrimRight(agyCodeAssistBaseURL, "/")

	ua := agyQuotaUserAgent(version, stored.AuthMethod)
	post := func(method string, payload any) ([]byte, int, error) {
		rawBody, _ := json.Marshal(payload)
		req, err := http.NewRequestWithContext(ctx, http.MethodPost, base+"/v1internal:"+method, bytes.NewReader(rawBody))
		if err != nil {
			return nil, 0, err
		}
		req.Header.Set("Authorization", "Bearer "+stored.Token.AccessToken)
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("User-Agent", ua)
		req.Header.Set("Accept-Encoding", "gzip")

		res, err := agyQuotaHTTPClient.Do(req)
		if err != nil {
			return nil, 0, err
		}
		defer res.Body.Close()

		var reader io.Reader = res.Body
		if strings.EqualFold(res.Header.Get("Content-Encoding"), "gzip") {
			if gz, gerr := gzip.NewReader(res.Body); gerr == nil {
				defer gz.Close()
				reader = gz
			}
		}
		rb, rerr := io.ReadAll(io.LimitReader(reader, 2<<20))
		if rerr != nil {
			return nil, res.StatusCode, rerr
		}
		return rb, res.StatusCode, nil
	}

	authMethod := strings.TrimSpace(stored.AuthMethod)
	isConsumer := authMethod == "" || strings.EqualFold(authMethod, "consumer")

	loadBody, status, err := post("loadCodeAssist", map[string]any{
		"metadata": map[string]any{"ideType": "ANTIGRAVITY"},
	})
	if err != nil {
		if errors.Is(err, context.DeadlineExceeded) {
			return nil, "", errors.New("Quota request timed out")
		}
		return nil, "", fmt.Errorf("AGY loadCodeAssist failed: %w", err)
	}
	if status == http.StatusUnauthorized {
		return nil, "", &agyQuotaError{authExpired: true, msg: "AGY sign-in rejected (HTTP 401)."}
	}

	var (
		plan    string
		project string
	)
	if status == http.StatusOK {
		var loadResp struct {
			CloudaicompanionProject agyCompanionProject `json:"cloudaicompanionProject"`
			GCPManaged              bool                `json:"gcpManaged"`
			CurrentTier             *struct {
				ID   string `json:"id"`
				Name string `json:"name"`
			} `json:"currentTier"`
			PaidTier *struct {
				ID   string `json:"id"`
				Name string `json:"name"`
			} `json:"paidTier"`
		}
		_ = json.Unmarshal(loadBody, &loadResp)

		if loadResp.PaidTier != nil && strings.TrimSpace(loadResp.PaidTier.Name) != "" {
			plan = strings.TrimSpace(loadResp.PaidTier.Name)
		} else if loadResp.CurrentTier != nil && strings.TrimSpace(loadResp.CurrentTier.Name) != "" {
			plan = strings.TrimSpace(loadResp.CurrentTier.Name)
		} else if loadResp.PaidTier != nil && strings.TrimSpace(loadResp.PaidTier.ID) != "" {
			plan = strings.TrimSpace(loadResp.PaidTier.ID)
		} else if loadResp.CurrentTier != nil && strings.TrimSpace(loadResp.CurrentTier.ID) != "" {
			plan = strings.TrimSpace(loadResp.CurrentTier.ID)
		}

		project = string(loadResp.CloudaicompanionProject)
		if project == "" && !loadResp.GCPManaged && isConsumer {
			// Consumer accounts refused at regional eligibility check may receive no project from
			// loadCodeAssist; querying with aicode-consumers succeeds just as ACP sessions do.
			project = agyConsumerProject
		}
	} else if status == http.StatusForbidden && isConsumer {
		// Some consumer accounts receive HTTP 403 from loadCodeAssist due to regional eligibility
		// checks while retrieveUserQuotaSummary with aicode-consumers still succeeds.
		project = agyConsumerProject
	} else {
		return nil, "", fmt.Errorf("AGY loadCodeAssist returned HTTP %d", status)
	}
	if project == "" {
		return nil, plan, errors.New("AGY returned no project for quota query")
	}

	summaryBody, qStatus, qErr := post("retrieveUserQuotaSummary", map[string]any{
		"project": project,
	})
	if qErr != nil {
		if errors.Is(qErr, context.DeadlineExceeded) {
			return nil, plan, errors.New("Quota request timed out")
		}
		return nil, plan, fmt.Errorf("AGY quota query failed: %w", qErr)
	}
	if qStatus == http.StatusUnauthorized {
		return nil, plan, &agyQuotaError{authExpired: true, msg: "AGY sign-in rejected (HTTP 401)."}
	}
	if qStatus != http.StatusOK {
		return nil, plan, fmt.Errorf("AGY quota endpoint returned HTTP %d", qStatus)
	}
	return summaryBody, plan, nil
}

// probeAGYUsageCLI executes `agy -p /usage --output-format json` in an isolated temp
// directory with tools/MCP disabled and browser openers blocked so it cannot hang on
// workspace MCP startup or pop open unexpected browser tabs.
func probeAGYUsageCLI(ctx context.Context, resolved platform.ResolvedExecutable, baseEnv []string) ([]byte, error) {
	if strings.TrimSpace(resolved.Path) == "" {
		return nil, errors.New("AGY CLI executable not found")
	}
	cliCtx, cancel := context.WithTimeout(ctx, agyCLITimeout)
	defer cancel()

	tmpDir, err := os.MkdirTemp("", "akivili-agy-usage-*")
	if err != nil {
		return nil, err
	}
	defer os.RemoveAll(tmpDir)

	agentDir := filepath.Join(tmpDir, ".agents", "agents", "akivili-usage")
	if err := os.MkdirAll(agentDir, 0o700); err == nil {
		agentDoc := strings.Join([]string{
			"---",
			"name: akivili-usage",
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

	// Block browser openers in PATH / BROWSER so CLI fallback never pops browser login windows.
	browserShim := filepath.Join(tmpDir, "open")
	if runtime.GOOS == "windows" {
		browserShim = filepath.Join(tmpDir, "open.cmd")
		_ = os.WriteFile(browserShim, []byte("@exit /b 1\r\n"), 0o600)
	} else {
		for _, name := range []string{"open", "xdg-open"} {
			_ = os.WriteFile(filepath.Join(tmpDir, name), []byte("#!/bin/sh\nexit 1\n"), 0o700)
		}
	}

	pathVal, _ := envLookup(baseEnv, "PATH")
	childEnv := agent.BuildEnv(baseEnv, []string{"CLOUD_CODE_URL"}, []domain.EnvVar{
		{Key: "PATH", Value: tmpDir + string(os.PathListSeparator) + pathVal},
		{Key: "BROWSER", Value: browserShim},
	})

	timeoutSec := 14
	if dl, ok := cliCtx.Deadline(); ok {
		if rem := int(time.Until(dl).Seconds()); rem >= 2 && rem < timeoutSec {
			timeoutSec = rem
		}
	}

	args := append(append([]string(nil), resolved.PrefixArgs...),
		"-p", "/usage",
		"--output-format", "json",
		"--agent", "akivili-usage",
		"--print-timeout", fmt.Sprintf("%ds", timeoutSec),
	)
	cmd := exec.CommandContext(cliCtx, resolved.Path, args...)
	cmd.Dir = tmpDir
	cmd.Env = childEnv
	cmd.Stderr = io.Discard
	platform.Hide(cmd)

	stdout, childOut, err := os.Pipe()
	if err != nil {
		return nil, err
	}
	cmd.Stdout = childOut
	proc, err := platform.Start(cmd)
	_ = childOut.Close()
	if err != nil {
		_ = stdout.Close()
		return nil, err
	}
	defer func() {
		proc.Stop()
		_ = stdout.Close()
	}()

	var buf bytes.Buffer
	readDone := make(chan struct{})
	go func() {
		defer close(readDone)
		_, _ = io.Copy(&buf, io.LimitReader(stdout, 1<<20))
	}()

	waitDone := make(chan error, 1)
	go func() {
		waitDone <- proc.Wait()
	}()

	select {
	case werr := <-waitDone:
		select {
		case <-readDone:
		case <-time.After(150 * time.Millisecond):
			_ = stdout.Close()
			<-readDone
		}
		if werr != nil && buf.Len() == 0 {
			return nil, errors.New("AGY usage CLI exited with error")
		}
		return buf.Bytes(), nil
	case <-cliCtx.Done():
		proc.Stop()
		return nil, errors.New("Quota request timed out")
	}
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
				return ts.Unix()
			}
			if ts, err := time.Parse(time.RFC3339, s); err == nil {
				return ts.Unix()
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

// parseAGYUsageData parses a direct `retrieveUserQuotaSummary` JSON response into AccountInfo + QuotaInfo.
func parseAGYUsageData(raw []byte, stored agyStoredSignIn, plan string) (*agent.AccountInfo, *agent.QuotaInfo) {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 {
		return nil, nil
	}
	var data agyUsageDataRaw
	if json.Unmarshal(trimmed, &data) != nil {
		return nil, nil
	}
	quota := buildAGYQuotaFromData(data)
	if quota == nil {
		return nil, nil
	}
	return accountFromAGYSignIn(stored, true, plan), quota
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

func enrichAGYAccountFromSettings(acc *agent.AccountInfo, env []string) {
	paths := agyTokenFilePaths(env)
	if acc == nil || len(paths) == 0 {
		return
	}
	b, err := os.ReadFile(filepath.Join(filepath.Dir(paths[0]), "settings.json"))
	if err != nil {
		return
	}
	var cfg struct {
		AuthType string `json:"authType"`
		Email    string `json:"email"`
		Tier     string `json:"tier"`
	}
	if json.Unmarshal(b, &cfg) != nil {
		return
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
}
