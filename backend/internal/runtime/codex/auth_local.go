package codex

import (
	"encoding/base64"
	"os"
	"path/filepath"
	goruntime "runtime"
	"strings"

	"github.com/MoeForge/moego/json"

	agent "kephal/internal/runtime"
)

var codexReadLocalAccountFn = readCodexLocalAccount

func envLookup(env []string, key string) (string, bool) {
	for i := len(env) - 1; i >= 0; i-- {
		k, v, ok := strings.Cut(env[i], "=")
		if !ok {
			continue
		}
		if goruntime.GOOS == "windows" {
			if strings.EqualFold(k, key) {
				return v, true
			}
		} else if k == key {
			return v, true
		}
	}
	return "", false
}

func codexAuthFilePath(env []string) string {
	if h, ok := envLookup(env, "CODEX_HOME"); ok && strings.TrimSpace(h) != "" {
		return filepath.Join(strings.TrimSpace(h), "auth.json")
	}
	home := ""
	if goruntime.GOOS == "windows" {
		if h, ok := envLookup(env, "USERPROFILE"); ok && strings.TrimSpace(h) != "" {
			home = strings.TrimSpace(h)
		}
	}
	if home == "" {
		if h, ok := envLookup(env, "HOME"); ok && strings.TrimSpace(h) != "" {
			home = strings.TrimSpace(h)
		}
	}
	if home == "" {
		if h, err := os.UserHomeDir(); err == nil {
			home = h
		}
	}
	if home == "" {
		return ""
	}
	return filepath.Join(home, ".codex", "auth.json")
}

// readCodexLocalAccount performs a fast, read-only lookup of Codex's local auth.json
// (or OPENAI_API_KEY) so Kephal still displays account email, plan, and auth method
// even when `account/read` stalls or times out during app-server probing.
func readCodexLocalAccount(env []string) *agent.AccountInfo {
	if p := codexAuthFilePath(env); p != "" {
		if b, err := os.ReadFile(p); err == nil {
			if acc := parseCodexLocalAuthJSON(b); acc != nil {
				return acc
			}
		}
	}
	if key, ok := envLookup(env, "OPENAI_API_KEY"); ok && strings.TrimSpace(key) != "" {
		return &agent.AccountInfo{LoggedIn: true, AuthMethod: "api_key"}
	}
	return nil
}

func parseCodexLocalAuthJSON(raw []byte) *agent.AccountInfo {
	var doc struct {
		AuthMode     string `json:"auth_mode"`
		OpenAIAPIKey string `json:"OPENAI_API_KEY"`
		Tokens       *struct {
			IDToken      string `json:"id_token"`
			AccessToken  string `json:"access_token"`
			RefreshToken string `json:"refresh_token"`
		} `json:"tokens"`
	}
	if json.Unmarshal(raw, &doc) != nil {
		return nil
	}
	mode := strings.ToLower(strings.TrimSpace(doc.AuthMode))
	if doc.Tokens != nil && (strings.TrimSpace(doc.Tokens.IDToken) != "" ||
		strings.TrimSpace(doc.Tokens.AccessToken) != "" ||
		strings.TrimSpace(doc.Tokens.RefreshToken) != "") {
		email, plan, workspace := parseCodexIDTokenClaims(doc.Tokens.IDToken)
		method := mode
		if method == "" {
			method = "chatgpt"
		}
		return &agent.AccountInfo{
			LoggedIn:   true,
			AuthMethod: method,
			Email:      email,
			Plan:       plan,
			Workspace:  workspace,
		}
	}
	if strings.TrimSpace(doc.OpenAIAPIKey) != "" {
		return &agent.AccountInfo{
			LoggedIn:   true,
			AuthMethod: "api_key",
		}
	}
	return nil
}

func parseCodexIDTokenClaims(idToken string) (email, plan, workspace string) {
	parts := strings.Split(strings.TrimSpace(idToken), ".")
	if len(parts) < 2 {
		return "", "", ""
	}
	payload, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		return "", "", ""
	}
	var claims struct {
		Email string `json:"email"`
		Auth  *struct {
			PlanType      string `json:"chatgpt_plan_type"`
			Organizations []struct {
				Title     string `json:"title"`
				IsDefault bool   `json:"is_default"`
			} `json:"organizations"`
		} `json:"https://api.openai.com/auth"`
	}
	if json.Unmarshal(payload, &claims) != nil {
		return "", "", ""
	}
	email = strings.TrimSpace(claims.Email)
	if len(email) > 200 {
		email = email[:200]
	}
	if claims.Auth != nil {
		plan = formatCodexPlan(claims.Auth.PlanType)
		for _, org := range claims.Auth.Organizations {
			title := strings.TrimSpace(org.Title)
			if org.IsDefault && title != "" && !strings.EqualFold(title, "personal") {
				workspace = title
				break
			}
		}
	}
	return email, plan, workspace
}

func mergeCodexAccount(primary, fallback *agent.AccountInfo, planType string, hasLiveQuota bool) *agent.AccountInfo {
	var acc *agent.AccountInfo
	if primary != nil {
		cp := *primary
		acc = &cp
	} else if fallback != nil {
		cp := *fallback
		acc = &cp
	} else if planType != "" || hasLiveQuota {
		acc = &agent.AccountInfo{LoggedIn: true, AuthMethod: "chatgpt"}
	}
	if acc == nil {
		return nil
	}
	if !acc.LoggedIn && hasLiveQuota {
		acc.LoggedIn = true
	}
	if acc.LoggedIn && fallback != nil && fallback.LoggedIn {
		if acc.AuthMethod == "" {
			acc.AuthMethod = fallback.AuthMethod
		}
		if acc.Email == "" {
			acc.Email = fallback.Email
		}
		if acc.Plan == "" {
			acc.Plan = fallback.Plan
		}
		if acc.Workspace == "" {
			acc.Workspace = fallback.Workspace
		}
	}
	if acc.LoggedIn && planType != "" && acc.Plan == "" {
		acc.Plan = formatCodexPlan(planType)
	}
	return acc
}
