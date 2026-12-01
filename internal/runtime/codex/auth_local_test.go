package codex

import (
	"encoding/base64"
	"os"
	"path/filepath"
	"testing"

	"github.com/MoeForge/moego/json"

	agent "kephal/internal/runtime"
)

func makeTestJWT(t *testing.T, claims any) string {
	t.Helper()
	hdr := base64.RawURLEncoding.EncodeToString([]byte(`{"alg":"RS256","typ":"JWT"}`))
	b, err := json.Marshal(claims)
	if err != nil {
		t.Fatal(err)
	}
	body := base64.RawURLEncoding.EncodeToString(b)
	return hdr + "." + body + ".sig"
}

func TestReadCodexLocalAccountAndMerge(t *testing.T) {
	dir := t.TempDir()
	idTok := makeTestJWT(t, map[string]any{
		"email": "codex-user@example.test",
		"https://api.openai.com/auth": map[string]any{
			"chatgpt_plan_type": "pro",
			"organizations": []map[string]any{
				{"title": "Personal", "is_default": true},
			},
		},
	})
	authDoc, err := json.Marshal(map[string]any{
		"auth_mode": "chatgpt",
		"tokens": map[string]any{
			"id_token":      idTok,
			"access_token":  "tok",
			"refresh_token": "ref",
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "auth.json"), authDoc, 0o600); err != nil {
		t.Fatal(err)
	}

	got := readCodexLocalAccount([]string{"CODEX_HOME=" + dir})
	if got == nil || !got.LoggedIn || got.AuthMethod != "chatgpt" || got.Email != "codex-user@example.test" || got.Plan != "Pro" || got.Workspace != "" {
		t.Fatalf("unexpected local codex account: %+v", got)
	}

	// Merging when account/read timed out (primary == nil) recovers full account from local auth.json.
	merged := mergeCodexAccount(nil, got, "pro", true)
	if merged == nil || !merged.LoggedIn || merged.Email != "codex-user@example.test" || merged.Plan != "Pro" {
		t.Fatalf("expected fallback account recovery, got %+v", merged)
	}

	// Merging when account/read returned partial account (no email/plan) enriches missing fields.
	enriched := mergeCodexAccount(&agent.AccountInfo{LoggedIn: true, AuthMethod: "chatgpt"}, got, "", true)
	if enriched == nil || enriched.Email != "codex-user@example.test" || enriched.Plan != "Pro" {
		t.Fatalf("expected partial rpc account to be enriched from local auth.json, got %+v", enriched)
	}

	// Merging when neither rpc nor local auth is present still synthesizes account from live rateLimits planType.
	synth := mergeCodexAccount(nil, nil, "plus", true)
	if synth == nil || !synth.LoggedIn || synth.AuthMethod != "chatgpt" || synth.Plan != "Plus" {
		t.Fatalf("expected synthesized account from live quota planType, got %+v", synth)
	}
}

func TestReadCodexLocalAccountTeamWorkspaceAndAPIKey(t *testing.T) {
	dir := t.TempDir()
	idTok := makeTestJWT(t, map[string]any{
		"email": "team@example.test",
		"https://api.openai.com/auth": map[string]any{
			"chatgpt_plan_type": "team",
			"organizations": []map[string]any{
				{"title": "Akivili Labs", "is_default": true},
			},
		},
	})
	authDoc, _ := json.Marshal(map[string]any{
		"auth_mode": "chatgpt",
		"tokens":    map[string]any{"id_token": idTok},
	})
	_ = os.WriteFile(filepath.Join(dir, "auth.json"), authDoc, 0o600)

	got := readCodexLocalAccount([]string{"CODEX_HOME=" + dir})
	if got == nil || got.Plan != "Team" || got.Workspace != "Akivili Labs" {
		t.Fatalf("expected team workspace name, got %+v", got)
	}

	emptyDir := t.TempDir()
	apiAcc := readCodexLocalAccount([]string{"CODEX_HOME=" + emptyDir, "OPENAI_API_KEY=sk-test"})
	if apiAcc == nil || !apiAcc.LoggedIn || apiAcc.AuthMethod != "api_key" {
		t.Fatalf("expected api_key fallback from env, got %+v", apiAcc)
	}
}
