package claude

import "testing"

func TestParseClaudeAuthAndOAuthUsage(t *testing.T) {
	acc := parseClaudeAuthJSON(`{"loggedIn":true,"authMethod":"oauth_token","apiProvider":"firstParty"}`)
	if acc == nil || !acc.LoggedIn {
		t.Fatalf("expected logged in account, got %+v", acc)
	}
	mergeClaudeAuthText(acc, "Auth token: ANTHROPIC_AUTH_TOKEN\nAnthropic base URL: http://127.0.0.1:3425\n")
	if acc.Endpoint != "http://127.0.0.1:3425" || acc.AuthMethod != "auth_token" {
		t.Fatalf("unexpected merged auth text: %+v", acc)
	}

	usageRaw := []byte(`{
		"five_hour": {"utilization": 34.0, "resets_at": "2026-11-20T18:00:00Z"},
		"seven_day": {"utilization": 12.5, "resets_at": "2026-11-26T00:00:00Z"},
		"extra_usage": {"is_enabled": true, "used_credits": 1250, "monthly_limit": 5000}
	}`)
	quota := parseClaudeOAuthUsage(usageRaw)
	if quota == nil || len(quota.Buckets) != 2 {
		t.Fatalf("expected 2 quota buckets, got %+v", quota)
	}
	if quota.Buckets[0].Label != "5h" || quota.Buckets[0].UsedPercent != 34 {
		t.Fatalf("unexpected 5h bucket: %+v", quota.Buckets[0])
	}
	if quota.Buckets[1].Label != "7d" || quota.Buckets[1].UsedPercent != 12.5 {
		t.Fatalf("unexpected 7d bucket: %+v", quota.Buckets[1])
	}
	if quota.Credits != "$12.50 / $50" {
		t.Fatalf("unexpected extra usage credits: %q", quota.Credits)
	}
}
