package claude

import (
	"bytes"
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/platform"
	agent "kephal/internal/runtime"
)

// ProbeStatus queries the local Claude Code CLI (`claude auth status`) and
// strictly non-secret local display metadata (`~/.claude.json`,
// `~/.claude/settings.json`). It intentionally never reads OAuth credentials
// or calls private HTTP endpoints directly; live Claude rate-limit buckets are
// captured passively from official `rate_limit_event` stream-json messages.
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

	// Enrich custom base URL and explicit API key / auth token from config env or ~/.claude/settings.json.
	if acc.Endpoint == "" {
		acc.Endpoint = detectClaudeBaseURL(cfg.Env)
	}
	if !acc.LoggedIn {
		if keyMethod := detectClaudeAPIKeyAuth(cfg.Env); keyMethod != "" {
			acc.LoggedIn = true
			if acc.AuthMethod == "" || strings.EqualFold(acc.AuthMethod, "none") {
				acc.AuthMethod = keyMethod
			}
		}
	}
	if acc.LoggedIn {
		enrichClaudeAccountFromFiles(acc)
	} else if acc.AuthMethod == "" {
		acc.AuthMethod = "none"
	}

	return acc, nil
}

func detectClaudeAPIKeyAuth(customEnv []domain.EnvVar) string {
	for _, kv := range customEnv {
		k := strings.TrimSpace(kv.Key)
		if strings.TrimSpace(kv.Value) == "" {
			continue
		}
		if strings.EqualFold(k, "ANTHROPIC_AUTH_TOKEN") {
			return "auth_token"
		}
		if strings.EqualFold(k, "ANTHROPIC_API_KEY") {
			return "api_key"
		}
	}
	if strings.TrimSpace(os.Getenv("ANTHROPIC_AUTH_TOKEN")) != "" {
		return "auth_token"
	}
	if strings.TrimSpace(os.Getenv("ANTHROPIC_API_KEY")) != "" {
		return "api_key"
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
		if strings.TrimSpace(cfg.Env["ANTHROPIC_AUTH_TOKEN"]) != "" {
			return "auth_token"
		}
		if strings.TrimSpace(cfg.Env["ANTHROPIC_API_KEY"]) != "" {
			return "api_key"
		}
	}
	return ""
}

func runQuickCLI(parent context.Context, resolved platform.ResolvedExecutable, env []string, extraArgs ...string) string {
	ctx, cancel := context.WithTimeout(parent, 4*time.Second)
	defer cancel()
	args := append(append([]string(nil), resolved.PrefixArgs...), extraArgs...)
	cmd := exec.CommandContext(ctx, resolved.Path, args...)
	cmd.WaitDelay = 2 * time.Second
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

// parseClaudeRateLimitBucket normalizes an official Claude Code stream-json
// `rate_limit_event` payload into a canonical QuotaBucket.
func parseClaudeRateLimitBucket(rateLimitType string, utilization float64, resetsAt int64) (agent.QuotaBucket, bool) {
	rawType := strings.ToLower(strings.TrimSpace(rateLimitType))
	if rawType == "" && utilization <= 0 && resetsAt <= 0 {
		return agent.QuotaBucket{}, false
	}
	used := utilization
	if used > 0 && used <= 1.0 {
		used *= 100
	}
	if used < 0 {
		used = 0
	}
	if used > 100 {
		used = 100
	}
	if resetsAt > 1_000_000_000_000 {
		resetsAt /= 1000
	}
	id, group, label, mins := rawType, "Claude", "Quota", 0
	switch rawType {
	case "five_hour", "5h":
		id, group, label, mins = "five_hour", "Claude", "5h", 300
	case "seven_day", "7d", "weekly":
		id, group, label, mins = "seven_day", "Claude", "7d", 10080
	case "seven_day_sonnet":
		id, group, label, mins = "seven_day_sonnet", "Sonnet", "7d", 10080
	case "seven_day_opus":
		id, group, label, mins = "seven_day_opus", "Opus", "7d", 10080
	case "seven_day_oauth_apps":
		id, group, label, mins = "seven_day_oauth_apps", "OAuth", "7d", 10080
	case "overage", "extra_usage":
		id, group, label, mins = "overage", "Extra", "Quota", 0
	default:
		if id == "" {
			id = "claude"
		}
		if strings.Contains(rawType, "5") || strings.Contains(rawType, "five_hour") {
			label, mins = "5h", 300
		} else if strings.Contains(rawType, "7") || strings.Contains(rawType, "seven_day") || strings.Contains(rawType, "week") {
			label, mins = "7d", 10080
		}
	}
	return agent.QuotaBucket{
		ID:            id,
		Group:         group,
		Label:         label,
		UsedPercent:   used,
		ResetsAt:      resetsAt,
		WindowMinutes: mins,
	}, true
}
