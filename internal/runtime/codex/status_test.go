package codex

import (
	"testing"

	"github.com/MoeForge/moego/json"
)

func TestParseCodexAccountAndRateLimits(t *testing.T) {
	accRaw := json.RawMessage(`{"account":{"type":"chatgpt","email":"dev@example.com","planType":"pro","workspaceName":"Acme"},"requiresOpenaiAuth":true}`)
	acc, reqAuth := parseCodexAccount(accRaw)
	if !reqAuth || acc == nil || !acc.LoggedIn {
		t.Fatalf("expected logged in account, got acc=%+v reqAuth=%v", acc, reqAuth)
	}
	if acc.Email != "dev@example.com" || acc.Plan != "Pro" || acc.Workspace != "Acme" || acc.AuthMethod != "chatgpt" {
		t.Fatalf("unexpected account fields: %+v", acc)
	}

	rlRaw := json.RawMessage(`{
		"rateLimits": {
			"limitId": "codex",
			"primary": {"usedPercent": 18, "windowDurationMins": 10080, "resetsAt": 1795780840},
			"secondary": {"usedPercent": 42, "windowDurationMins": 300, "resetsAt": 1795182000},
			"credits": {"hasCredits": true, "unlimited": false, "balance": "47960.0417545000"},
			"planType": "pro"
		},
		"rateLimitsByLimitId": {
			"codex": {"limitId": "codex", "primary": {"usedPercent": 18, "windowDurationMins": 10080, "resetsAt": 1795780840}}
		},
		"rateLimitResetCredits": {"availableCount": 3}
	}`)
	quota, plan := parseCodexRateLimits(rlRaw)
	if plan != "pro" || quota == nil {
		t.Fatalf("expected quota + plan, got quota=%+v plan=%q", quota, plan)
	}
	if len(quota.Buckets) != 2 {
		t.Fatalf("expected 2 deduplicated buckets, got %d: %+v", len(quota.Buckets), quota.Buckets)
	}
	if quota.Buckets[0].Label != "7d" || quota.Buckets[0].UsedPercent != 18 {
		t.Fatalf("unexpected primary bucket: %+v", quota.Buckets[0])
	}
	if quota.Buckets[1].Label != "5h" || quota.Buckets[1].UsedPercent != 42 {
		t.Fatalf("unexpected secondary bucket: %+v", quota.Buckets[1])
	}
	if quota.Credits != "47,960" || quota.ResetCredits != 3 {
		t.Fatalf("unexpected credits/resets: %+v", quota)
	}
}
