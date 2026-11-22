package claude

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"akivli/internal/domain"
	"akivli/internal/platform"
	agent "akivli/internal/runtime"
)

const claudeUsageCacheTTL = 5 * time.Minute

type claudeUsageCacheEntry struct {
	quota     *agent.QuotaInfo
	fetchedAt time.Time
}

var (
	claudeUsageMu     sync.Mutex
	claudeUsageCache  = map[string]claudeUsageCacheEntry{}
	claudeUsageClient = &http.Client{Timeout: 3500 * time.Millisecond}
)

// ProbeStatus queries the local Claude Code CLI and non-secret local metadata for
// logged-in account details and (when authenticated via first-party OAuth) live quota.
func (Codec) ProbeStatus(ctx context.Context, resolved platform.ResolvedExecutable, cfg domain.RuntimeConfig) (*agent.AccountInfo, *agent.QuotaInfo) {
	probeCtx, cancel := context.WithTimeout(ctx, 6*time.Second)
	defer cancel()

	env := claudeEnv(cfg.Env)

	var (
		jsonOut string
		textOut string
		wg      sync.WaitGroup
	)
	wg.Go(func() {
		jsonOut = runQuickCLI(probeCtx, resolved, env, "auth", "status", "--json")
	})
	wg.Go(func() {
		textOut = runQuickCLI(probeCtx, resolved, env, "auth", "status", "--text")
	})
	wg.Wait()

	acc := parseClaudeAuthJSON(jsonOut)
	if acc == nil {
		acc = &agent.AccountInfo{}
	}
	mergeClaudeAuthText(acc, textOut)

	// Enrich custom base URL from config env or ~/.claude/settings.json if CLI didn't emit it.
	if acc.Endpoint == "" {
		acc.Endpoint = detectClaudeBaseURL(cfg.Env)
	}
	if acc.LoggedIn {
		enrichClaudeAccountFromFiles(acc)
	}

	var quota *agent.QuotaInfo
	if acc.LoggedIn && isFirstPartyAnthropicEndpoint(acc.Endpoint) {
		if token, sub, tier := readClaudeOAuthCreds(); sub != "" || tier != "" || token != "" {
			if acc.Plan == "" {
				acc.Plan = formatClaudePlan(sub, tier)
			}
			if token != "" {
				quota = fetchClaudeOAuthUsage(probeCtx, token)
			}
		}
	}

	if !acc.LoggedIn && acc.AuthMethod == "" && acc.Email == "" && acc.Endpoint == "" {
		return nil, quota
	}
	return acc, quota
}

func runQuickCLI(parent context.Context, resolved platform.ResolvedExecutable, env []string, extraArgs ...string) string {
	ctx, cancel := context.WithTimeout(parent, 4*time.Second)
	defer cancel()
	args := append(append([]string(nil), resolved.PrefixArgs...), extraArgs...)
	cmd := exec.CommandContext(ctx, resolved.Path, args...)
	cmd.Env = env
	platform.Hide(cmd)
	var out bytes.Buffer
	cmd.Stdout = &out
	_ = cmd.Run()
	return strings.TrimSpace(out.String())
}

func parseClaudeAuthJSON(raw string) *agent.AccountInfo {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return nil
	}
	if idx := strings.IndexByte(raw, '{'); idx > 0 {
		raw = raw[idx:]
	}
	var status struct {
		LoggedIn         bool   `json:"loggedIn"`
		AuthMethod       string `json:"authMethod"`
		APIProvider      string `json:"apiProvider"`
		Email            string `json:"email"`
		OrgName          string `json:"orgName"`
		SubscriptionType string `json:"subscriptionType"`
		RateLimitTier    string `json:"rateLimitTier"`
	}
	if json.Unmarshal([]byte(raw), &status) != nil {
		return nil
	}
	return &agent.AccountInfo{
		LoggedIn:   status.LoggedIn,
		AuthMethod: strings.TrimSpace(status.AuthMethod),
		Email:      strings.TrimSpace(status.Email),
		Plan:       formatClaudePlan(status.SubscriptionType, status.RateLimitTier),
		Workspace:  strings.TrimSpace(status.OrgName),
	}
}

func mergeClaudeAuthText(acc *agent.AccountInfo, raw string) {
	if acc == nil || strings.TrimSpace(raw) == "" {
		return
	}
	for _, line := range strings.Split(raw, "\n") {
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		k, v, ok := strings.Cut(line, ":")
		if !ok {
			continue
		}
		key := strings.ToLower(strings.TrimSpace(k))
		val := strings.TrimSpace(v)
		if val == "" {
			continue
		}
		switch {
		case strings.Contains(key, "base url") && acc.Endpoint == "":
			acc.Endpoint = val
		case strings.Contains(key, "email") && acc.Email == "":
			acc.Email = val
		case strings.Contains(key, "organization") && acc.Workspace == "":
			acc.Workspace = val
		case strings.Contains(key, "auth token"):
			if acc.AuthMethod == "" || acc.AuthMethod == "oauth_token" {
				if strings.EqualFold(val, "ANTHROPIC_AUTH_TOKEN") {
					acc.AuthMethod = "auth_token"
				}
			}
			acc.LoggedIn = true
		case strings.Contains(key, "api key"):
			if acc.AuthMethod == "" {
				acc.AuthMethod = "api_key"
			}
			acc.LoggedIn = true
		}
	}
}

func detectClaudeBaseURL(customEnv []domain.EnvVar) string {
	for _, kv := range customEnv {
		if strings.EqualFold(strings.TrimSpace(kv.Key), "ANTHROPIC_BASE_URL") && strings.TrimSpace(kv.Value) != "" {
			return strings.TrimSpace(kv.Value)
		}
	}
	if v := strings.TrimSpace(os.Getenv("ANTHROPIC_BASE_URL")); v != "" {
		return v
	}
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		return ""
	}
	b, err := os.ReadFile(filepath.Join(home, ".claude", "settings.json"))
	if err != nil {
		return ""
	}
	var cfg struct {
		Env map[string]string `json:"env"`
	}
	if json.Unmarshal(b, &cfg) == nil {
		return strings.TrimSpace(cfg.Env["ANTHROPIC_BASE_URL"])
	}
	return ""
}

func isFirstPartyAnthropicEndpoint(endpoint string) bool {
	ep := strings.ToLower(strings.TrimSpace(endpoint))
	return ep == "" || strings.HasPrefix(ep, "https://api.anthropic.com")
}

func enrichClaudeAccountFromFiles(acc *agent.AccountInfo) {
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		return
	}
	b, err := os.ReadFile(filepath.Join(home, ".claude.json"))
	if err != nil {
		return
	}
	var root struct {
		OAuthAccount *struct {
			EmailAddress     string `json:"emailAddress"`
			DisplayName      string `json:"displayName"`
			OrganizationName string `json:"organizationName"`
			BillingType      string `json:"billingType"`
		} `json:"oauthAccount"`
	}
	if json.Unmarshal(b, &root) != nil || root.OAuthAccount == nil {
		return
	}
	if acc.Email == "" {
		if e := strings.TrimSpace(root.OAuthAccount.EmailAddress); e != "" {
			acc.Email = e
		} else if n := strings.TrimSpace(root.OAuthAccount.DisplayName); n != "" {
			acc.Email = n
		}
	}
	if acc.Workspace == "" {
		acc.Workspace = strings.TrimSpace(root.OAuthAccount.OrganizationName)
	}
}

func readClaudeOAuthCreds() (accessToken, subscriptionType, rateLimitTier string) {
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		return "", "", ""
	}
	b, err := os.ReadFile(filepath.Join(home, ".claude", ".credentials.json"))
	if err != nil {
		return "", "", ""
	}
	var creds struct {
		ClaudeAiOAuth *struct {
			AccessToken      string `json:"accessToken"`
			ExpiresAt        int64  `json:"expiresAt"`
			SubscriptionType string `json:"subscriptionType"`
			RateLimitTier    string `json:"rateLimitTier"`
		} `json:"claudeAiOauth"`
	}
	if json.Unmarshal(b, &creds) != nil || creds.ClaudeAiOAuth == nil {
		return "", "", ""
	}
	c := creds.ClaudeAiOAuth
	sub := strings.TrimSpace(c.SubscriptionType)
	tier := strings.TrimSpace(c.RateLimitTier)
	tok := strings.TrimSpace(c.AccessToken)
	if c.ExpiresAt > 0 {
		exp := c.ExpiresAt
		if exp > 1_000_000_000_000 {
			exp /= 1000
		}
		if time.Now().Unix() >= exp-60 {
			tok = ""
		}
	}
	return tok, sub, tier
}

func formatClaudePlan(sub, tier string) string {
	s := strings.ToLower(strings.TrimSpace(sub))
	t := strings.ToLower(strings.TrimSpace(tier))
	switch {
	case strings.Contains(t, "max_20x") || strings.Contains(t, "20x"):
		return "Max 20x"
	case strings.Contains(t, "max_5x") || strings.Contains(t, "5x"):
		return "Max 5x"
	case s == "max" || strings.Contains(t, "max"):
		return "Max"
	case s == "pro" || strings.Contains(t, "pro"):
		return "Pro"
	case s == "team" || strings.Contains(t, "team"):
		return "Team"
	case s == "enterprise" || strings.Contains(t, "enterprise"):
		return "Enterprise"
	case s != "":
		return strings.ToUpper(s[:1]) + s[1:]
	default:
		return ""
	}
}

func fetchClaudeOAuthUsage(ctx context.Context, accessToken string) *agent.QuotaInfo {
	sum := sha256.Sum256([]byte(accessToken))
	cacheKey := hex.EncodeToString(sum[:8])

	claudeUsageMu.Lock()
	if entry, ok := claudeUsageCache[cacheKey]; ok && time.Since(entry.fetchedAt) < claudeUsageCacheTTL {
		claudeUsageMu.Unlock()
		return entry.quota
	}
	claudeUsageMu.Unlock()

	req, err := http.NewRequestWithContext(ctx, http.MethodGet, "https://api.anthropic.com/api/oauth/usage", nil)
	if err != nil {
		return nil
	}
	req.Header.Set("Authorization", "Bearer "+accessToken)
	req.Header.Set("anthropic-beta", "oauth-2025-04-20")
	req.Header.Set("User-Agent", "akivli")

	resp, err := claudeUsageClient.Do(req)
	if err != nil {
		return nil
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, 64<<10))
	if err != nil {
		return nil
	}
	quota := parseClaudeOAuthUsage(body)
	claudeUsageMu.Lock()
	claudeUsageCache[cacheKey] = claudeUsageCacheEntry{quota: quota, fetchedAt: time.Now()}
	claudeUsageMu.Unlock()
	return quota
}

type claudeUsageWindow struct {
	Utilization float64 `json:"utilization"`
	ResetsAt    string  `json:"resets_at"`
}

func parseClaudeOAuthUsage(raw []byte) *agent.QuotaInfo {
	if len(raw) == 0 {
		return nil
	}
	var payload struct {
		FiveHour       *claudeUsageWindow `json:"five_hour"`
		SevenDay       *claudeUsageWindow `json:"seven_day"`
		SevenDaySonnet *claudeUsageWindow `json:"seven_day_sonnet"`
		SevenDayOpus   *claudeUsageWindow `json:"seven_day_opus"`
		ExtraUsage     *struct {
			IsEnabled    bool    `json:"is_enabled"`
			UsedCredits  float64 `json:"used_credits"`
			MonthlyLimit float64 `json:"monthly_limit"`
		} `json:"extra_usage"`
	}
	if json.Unmarshal(raw, &payload) != nil {
		return nil
	}
	q := &agent.QuotaInfo{UpdatedAt: time.Now().Unix()}
	add := func(id, group, label string, mins int, w *claudeUsageWindow) {
		if w == nil {
			return
		}
		used := w.Utilization
		// Some responses report 0..1 fractions instead of 0..100 percentages.
		if used > 0 && used <= 1.0 {
			used *= 100
		}
		if used < 0 {
			used = 0
		}
		if used > 100 {
			used = 100
		}
		var resetsAt int64
		if ts, err := time.Parse(time.RFC3339, strings.TrimSpace(w.ResetsAt)); err == nil {
			resetsAt = ts.Unix()
		}
		q.Buckets = append(q.Buckets, agent.QuotaBucket{
			ID:            id,
			Group:         group,
			Label:         label,
			UsedPercent:   used,
			ResetsAt:      resetsAt,
			WindowMinutes: mins,
		})
	}
	add("five_hour", "Claude", "5h", 300, payload.FiveHour)
	add("seven_day", "Claude", "7d", 10080, payload.SevenDay)
	add("seven_day_sonnet", "Sonnet", "7d", 10080, payload.SevenDaySonnet)
	add("seven_day_opus", "Opus", "7d", 10080, payload.SevenDayOpus)
	if payload.ExtraUsage != nil && payload.ExtraUsage.IsEnabled && payload.ExtraUsage.MonthlyLimit > 0 {
		q.Credits = fmt.Sprintf("$%.2f / $%.0f", payload.ExtraUsage.UsedCredits/100.0, payload.ExtraUsage.MonthlyLimit/100.0)
	}
	if len(q.Buckets) == 0 && q.Credits == "" {
		return nil
	}
	return q
}
