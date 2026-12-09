package codex

import (
	"context"
	"testing"

	"github.com/MoeForge/moego/json"

	agent "kephal/internal/runtime"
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

type quotaCapturingSink struct {
	updates []agent.Update
	quotas  []agent.QuotaInfo
}

func (s *quotaCapturingSink) Bound(string, string) error               { return nil }
func (s *quotaCapturingSink) Started(string) error                     { return nil }
func (s *quotaCapturingSink) Update(u agent.Update) error              { s.updates = append(s.updates, u); return nil }
func (s *quotaCapturingSink) Approval(agent.ApprovalRequest) error     { return nil }
func (s *quotaCapturingSink) ApprovalResolved(string, string) error    { return nil }
func (s *quotaCapturingSink) ReportQuota(q agent.QuotaInfo)            { s.quotas = append(s.quotas, q) }

func TestCodexRateLimitsUpdatedReportsLiveQuota(t *testing.T) {
	sink := &quotaCapturingSink{}
	r := &run{sink: sink}

	// Low utilization (<80%) must still report live quota via QuotaReporter without
	// emitting a noisy ratelimit warning card on the chat timeline.
	payload := json.RawMessage(`{"rateLimits":{"limitName":"Codex","primary":{"usedPercent":24,"windowDurationMins":10080,"resetsAt":1795780840},"secondary":{"usedPercent":12,"windowDurationMins":300,"resetsAt":1795182000}}}`)
	if _, err := r.handle(context.Background(), envelope{Method: "account/rateLimits/updated", Params: payload}); err != nil {
		t.Fatalf("handle rateLimits/updated failed: %v", err)
	}
	if len(sink.updates) != 0 {
		t.Fatalf("expected no warning timeline card at 24%% usage, got %+v", sink.updates)
	}
	if len(sink.quotas) != 1 || len(sink.quotas[0].Buckets) != 2 {
		t.Fatalf("expected 1 live quota report with 2 buckets, got %+v", sink.quotas)
	}
	// Empty limitId in live notifications must normalize to "codex:*" so bucket IDs
	// align with account/rateLimits/read and never duplicate during mergeLiveQuota.
	if sink.quotas[0].Buckets[0].ID != "codex:primary" || sink.quotas[0].Buckets[1].ID != "codex:secondary" {
		t.Fatalf("expected canonical codex:primary/secondary IDs, got %+v", sink.quotas[0].Buckets)
	}
}
