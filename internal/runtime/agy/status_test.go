package agy

import (
	"math"
	"testing"
)

func TestParseAGYUsageJSON(t *testing.T) {
	raw := []byte(`{
		"conversation_id": "",
		"status": "SUCCESS",
		"command": {
			"name": "usage",
			"data": {
				"groups": [
					{
						"name": "Gemini Models",
						"buckets": [
							{"id":"gemini-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0.4754723608493805,"reset_time":"2026-11-26T00:49:00Z"},
							{"id":"gemini-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":0.8457879424095154,"reset_time":"2026-11-20T15:33:40Z"}
						]
					},
					{
						"name": "Claude and GPT models",
						"buckets": [
							{"id":"3p-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0.9252274632453918,"reset_time":"2026-11-25T07:35:24Z"},
							{"id":"3p-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":1,"reset_time":"2026-11-20T18:25:05Z"}
						]
					}
				]
			}
		}
	}`)
	acc, quota := parseAGYUsageJSON(raw)
	if acc == nil || !acc.LoggedIn || acc.AuthMethod != "google" {
		t.Fatalf("expected logged in google account, got %+v", acc)
	}
	if quota == nil || len(quota.Buckets) != 4 {
		t.Fatalf("expected 4 quota buckets, got %+v", quota)
	}
	// Verify 5h sorted ahead of 7d within each group
	if quota.Buckets[0].Group != "Gemini Models" || quota.Buckets[0].Label != "5h" {
		t.Fatalf("expected Gemini 5h first, got %+v", quota.Buckets[0])
	}
	if math.Abs(quota.Buckets[0].UsedPercent-15.42) > 0.1 {
		t.Fatalf("expected ~15.42%% used for 0.8458 remaining, got %.2f", quota.Buckets[0].UsedPercent)
	}
	if quota.Buckets[1].Label != "7d" || quota.Buckets[1].ResetsAt == 0 {
		t.Fatalf("expected Gemini 7d second with reset time, got %+v", quota.Buckets[1])
	}
	if quota.Buckets[2].Group != "Claude and GPT models" || quota.Buckets[2].Label != "5h" || quota.Buckets[2].UsedPercent != 0 {
		t.Fatalf("expected 3p 5h 0%% used, got %+v", quota.Buckets[2])
	}
}
