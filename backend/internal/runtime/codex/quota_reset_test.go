package codex

import (
	"bufio"
	"fmt"
	"os"
	"testing"

	"github.com/MoeForge/moego/json"
	"kephal/internal/domain"
	agent "kephal/internal/runtime"
)

func TestCodexQuotaResetProtocol(t *testing.T) {
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	for _, tt := range []struct {
		name    string
		email   string
		outcome agent.QuotaResetOutcome
		refresh bool
	}{
		{"reset", "reset@example.test", agent.QuotaResetApplied, true},
		{"alreadyRedeemed", "reset@example.test", agent.QuotaResetAlreadyRedeemed, true},
		{"nothingToReset", "reset@example.test", agent.QuotaResetNothingToReset, true},
		{"noCredit", "reset@example.test", agent.QuotaResetNoCredit, true},
		{"unsupported", "reset@example.test", agent.QuotaResetUnsupported, false},
		{"accountChanged", "other@example.test", agent.QuotaResetAccountChanged, false},
		{"refreshFailed", "reset@example.test", agent.QuotaResetApplied, false},
	} {
		t.Run(tt.name, func(t *testing.T) {
			t.Setenv("CODEX_TEST_RESET_FIXTURE", tt.name)
			cfg := domain.RuntimeConfig{Env: []domain.EnvVar{{Key: "CODEX_HOME", Value: t.TempDir()}}}
			request := agent.QuotaResetParams{Email: tt.email, Workspace: "Personal", IdempotencyKey: "fixture-reset-key"}
			if tt.name == "reset" || tt.name == "alreadyRedeemed" {
				request.CreditID = "chosen-opaque-reset-card"
			}
			t.Setenv("CODEX_TEST_RESET_CARD", request.CreditID)
			result, err := NewAdapter(exe).ResetQuota(t.Context(), cfg, request)
			if err != nil || result.Outcome != tt.outcome || (result.Quota != nil) != tt.refresh {
				t.Fatalf("reset returned %+v, %v", result, err)
			}
			if tt.refresh && (!result.Quota.ResetCreditsKnown || len(result.Quota.Buckets) != 1) {
				t.Fatalf("did not read the reset credit balance and usage: %+v", result.Quota)
			}
			if tt.outcome == agent.QuotaResetApplied && tt.refresh && (result.Quota.ResetCredits != 0 || result.Quota.Buckets[0].UsedPercent != 0) {
				t.Fatalf("expected the final credit to be spent and weekly usage restored: %+v", result.Quota)
			}
		})
	}
}

func serveQuotaResetFixture(outcome string) error {
	scanner := bufio.NewScanner(os.Stdin)
	server := json.NewEncoder(os.Stdout)
	accountRead, attempted := false, false
	for scanner.Scan() {
		var request envelope
		if err := json.Unmarshal(scanner.Bytes(), &request); err != nil {
			return err
		}
		var reply any
		switch request.Method {
		case "initialize":
			reply = map[string]string{"userAgent": "fixture"}
		case "initialized":
			continue
		case "account/read":
			accountRead = true
			reply = map[string]any{"account": map[string]string{
				"type": "chatgpt", "email": "reset@example.test", "planType": "pro", "workspaceName": "Personal",
			}}
		case "account/rateLimitResetCredit/consume":
			var params map[string]string
			if !accountRead || attempted || outcome == "accountChanged" || json.Unmarshal(request.Params, &params) != nil || params["idempotencyKey"] != "fixture-reset-key" {
				return fmt.Errorf("unexpected quota reset request")
			}
			creditID, specified := params["creditId"]
			if expected := os.Getenv("CODEX_TEST_RESET_CARD"); creditID != expected || specified != (expected != "") {
				return fmt.Errorf("quota reset did not send the selected credit ID")
			}
			attempted = true
			if outcome == "unsupported" {
				return server.Encode(map[string]any{"id": request.ID, "error": rpcError{Code: -32601, Message: "Unknown method"}})
			}
			if outcome == "refreshFailed" {
				reply = map[string]string{"outcome": "reset"}
			} else {
				reply = map[string]string{"outcome": outcome}
			}
		case "account/rateLimits/read":
			if !attempted {
				return fmt.Errorf("expected to read usage after the reset RPC")
			}
			if outcome == "refreshFailed" {
				return server.Encode(map[string]any{"id": request.ID, "error": rpcError{Code: -32000, Message: "Read failed"}})
			}
			used, count := 0, 0
			if outcome == "nothingToReset" {
				used, count = 74, 1
			}
			reply = map[string]any{
				"rateLimits":            map[string]any{"limitId": "codex", "secondary": map[string]int{"usedPercent": used, "windowDurationMins": 10080}},
				"rateLimitResetCredits": map[string]int{"availableCount": count},
			}
		default:
			return fmt.Errorf("unexpected app-server method %q", request.Method)
		}
		if err := server.Encode(map[string]any{"id": request.ID, "result": reply}); err != nil {
			return err
		}
	}
	return scanner.Err()
}

func TestParseCodexResetCardDetails(t *testing.T) {
	raw := json.RawMessage(`{"rateLimits":{"limitId":"codex"},"rateLimitResetCredits":{
		"availableCount":3,"credits":[
			{"id":"near-expiry","title":"Early reset","status":"available","grantedAt":1781654400,"expiresAt":1784246400},
			{"id":"no-expiry","title":null,"status":"available","grantedAt":1781654401,"expiresAt":null},
			{"id":"near-expiry","title":"Repeated entry","status":"available"},
			{"id":" ","status":"available"}
		]}}`)
	quota, _ := parseCodexRateLimits(raw)
	if quota == nil || !quota.ResetCreditsKnown || quota.ResetCredits != 3 || len(quota.ResetCards) != 2 {
		t.Fatalf("count and card details should be recorded separately: %+v", quota)
	}
	first, second := quota.ResetCards[0], quota.ResetCards[1]
	if first.ID != "near-expiry" || first.Title != "Early reset" || first.Status != "available" || first.GrantedAt != 1781654400 || first.ExpiresAt != 1784246400 ||
		second.ID != "no-expiry" || second.ExpiresAt != 0 {
		t.Fatalf("unexpected reset cards: %+v", quota.ResetCards)
	}
}
