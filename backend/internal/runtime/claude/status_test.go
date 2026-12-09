package claude

import (
	"math"
	"testing"

	"github.com/MoeForge/moego/json"
)

func TestParseClaudeAuthAndRateLimitEvent(t *testing.T) {
	acc := parseClaudeAuthJSON(`{"loggedIn":true,"authMethod":"oauth_token","apiProvider":"firstParty","subscriptionType":"max","rateLimitTier":"default_claude_max_5x"}`)
	if acc == nil || !acc.LoggedIn || acc.Plan != "Max 5x" {
		t.Fatalf("expected logged in Max 5x account, got %+v", acc)
	}
	mergeClaudeAuthText(acc, "Auth token: ANTHROPIC_AUTH_TOKEN\nAnthropic base URL: http://127.0.0.1:3425\n")
	if acc.Endpoint != "http://127.0.0.1:3425" || acc.AuthMethod != "auth_token" {
		t.Fatalf("unexpected merged auth text: %+v", acc)
	}

	// Normal (low utilization, allowed) rate_limit_event must still populate Quota without
	// emitting a noisy warning card on the chat timeline.
	dec := Codec{}.NewDecoder()
	evLow, err := dec.Decode(json.RawMessage(`{"type":"rate_limit_event","session_id":"s1","rate_limit_info":{"status":"allowed","utilization":0.235,"resetsAt":1795180000,"rateLimitType":"five_hour"}}`))
	if err != nil {
		t.Fatalf("decode low rate_limit_event failed: %v", err)
	}
	if len(evLow.Updates) != 0 {
		t.Fatalf("expected no warning timeline update at 23.5%% utilization, got %+v", evLow.Updates)
	}
	if evLow.Quota == nil || len(evLow.Quota.Buckets) != 1 {
		t.Fatalf("expected live Quota bucket from allowed rate_limit_event, got %+v", evLow.Quota)
	}
	b := evLow.Quota.Buckets[0]
	if b.ID != "five_hour" || b.Group != "Claude" || b.Label != "5h" || b.WindowMinutes != 300 || math.Abs(b.UsedPercent-23.5) > 0.01 || b.ResetsAt != 1795180000 {
		t.Fatalf("unexpected normalized 5h bucket: %+v", b)
	}

	// Warning / snake_case rate_limit_event populates BOTH live Quota and timeline warning card.
	evHigh, err := dec.Decode(json.RawMessage(`{"type":"rate_limit_event","session_id":"s1","rate_limit_info":{"status":"allowed_warning","utilization":87.0,"resets_at":1795654140000,"rate_limit_type":"seven_day"}}`))
	if err != nil {
		t.Fatalf("decode high rate_limit_event failed: %v", err)
	}
	if len(evHigh.Updates) != 1 || evHigh.Updates[0].Title != "ratelimit" {
		t.Fatalf("expected timeline warning update at 87%% utilization, got %+v", evHigh.Updates)
	}
	if evHigh.Quota == nil || len(evHigh.Quota.Buckets) != 1 {
		t.Fatalf("expected live Quota bucket from high rate_limit_event, got %+v", evHigh.Quota)
	}
	b7 := evHigh.Quota.Buckets[0]
	if b7.ID != "seven_day" || b7.Label != "7d" || b7.WindowMinutes != 10080 || math.Abs(b7.UsedPercent-87.0) > 0.01 || b7.ResetsAt != 1795654140 {
		t.Fatalf("unexpected normalized 7d bucket: %+v", b7)
	}
}
