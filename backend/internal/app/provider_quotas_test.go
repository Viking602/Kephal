package app

import (
	"context"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"

	"kephal/internal/domain"
)

func TestFetchCustomProviderQuotaOpenCodeGo(t *testing.T) {
	var hits atomic.Int32
	var gotAuth, gotUA string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/inference/go/v1/usage" {
			http.NotFound(w, r)
			return
		}
		hits.Add(1)
		gotAuth = r.Header.Get("Authorization")
		gotUA = r.Header.Get("User-Agent")
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{
			"usage": {
				"rolling": {"status": "ok", "percent": 32, "resetsAt": "2026-11-21T15:00:00.000Z"},
				"weekly":  {"status": "rate-limited", "percent": 100, "resetsAt": "2026-11-23T00:00:00.000Z"},
				"monthly": {"status": "ok", "percent": 48.5, "resetsAt": "2026-12-01T00:00:00.000Z"}
			}
		}`))
	}))
	defer srv.Close()

	// Also verify canonicalization from a protocol-specific subpath like /inference/go/openai/v1.
	p := domain.CustomModelProvider{
		ID:      "opencode-go",
		Name:    "OpenCode Go",
		API:     domain.ProviderAPIMulti,
		BaseURL: srv.URL + "/inference/go/openai/v1",
		APIKey:  "oc_sk_test123",
		Enabled: true,
	}
	info, ok := FetchCustomProviderQuota(context.Background(), p, nil)
	if !ok {
		t.Fatalf("expected OpenCode Go quota to be detected")
	}
	if hits.Load() != 1 {
		t.Fatalf("expected 1 usage request, got %d", hits.Load())
	}
	if gotAuth != "Bearer oc_sk_test123" {
		t.Fatalf("expected Bearer auth, got %q", gotAuth)
	}
	if gotUA != magpieClientUserAgent {
		t.Fatalf("expected User-Agent %q, got %q", magpieClientUserAgent, gotUA)
	}
	if info.Kind != ProviderQuotaKindBuckets || info.Plan != "Go" || info.Error != "" {
		t.Fatalf("unexpected info header: %+v", info)
	}
	if info.Quota == nil || len(info.Quota.Buckets) != 3 {
		t.Fatalf("expected 3 buckets (rolling/weekly/monthly), got %+v", info.Quota)
	}
	b0, b1, b2 := info.Quota.Buckets[0], info.Quota.Buckets[1], info.Quota.Buckets[2]
	if b0.WindowMinutes != 300 || b0.UsedPercent != 32 || b0.ResetsAt != time.Date(2026, 11, 21, 15, 0, 0, 0, time.UTC).Unix() {
		t.Fatalf("unexpected rolling bucket: %+v", b0)
	}
	if b1.WindowMinutes != 10080 || b1.UsedPercent != 100 || b1.Description != "rate-limited" {
		t.Fatalf("unexpected weekly bucket: %+v", b1)
	}
	if b2.WindowMinutes != 43200 || b2.UsedPercent != 48.5 || b2.ResetsAt != time.Date(2026, 12, 1, 0, 0, 0, 0, time.UTC).Unix() {
		t.Fatalf("unexpected monthly bucket: %+v", b2)
	}
}

func TestFetchCustomProviderQuotaOpenCodeGoAuthErrors(t *testing.T) {
	for _, tc := range []struct {
		code    int
		wantErr string
	}{
		{http.StatusUnauthorized, "Invalid API key"},
		{http.StatusForbidden, "No active Go subscription"},
	} {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.WriteHeader(tc.code)
		}))
		p := domain.CustomModelProvider{
			ID:      "opencode-go",
			Name:    "OpenCode Go",
			API:     domain.ProviderAPIMulti,
			BaseURL: srv.URL + "/inference/go",
			APIKey:  "oc_sk_bad",
			Enabled: true,
		}
		info, ok := FetchCustomProviderQuota(context.Background(), p, nil)
		srv.Close()
		if !ok || info.Error != tc.wantErr {
			t.Fatalf("code=%d: want ok=true err=%q, got ok=%v info=%+v", tc.code, tc.wantErr, ok, info)
		}
	}
}

func TestFetchCustomProviderQuotaOpenRouterAndBalances(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/api/v1/key":
			if r.Header.Get("Authorization") == "Bearer or-limited" {
				_, _ = w.Write([]byte(`{"data":{"limit":50.0,"limit_remaining":17.5,"limit_reset":"monthly","usage":32.5,"is_free_tier":false}}`))
			} else {
				_, _ = w.Write([]byte(`{"data":[{"limit":null,"usage":42.10,"usage_monthly":12.40,"is_free_tier":false}]}`))
			}
		case "/user/balance":
			_, _ = w.Write([]byte(`{"is_available":true,"balance_infos":[{"currency":"CNY","total_balance":"110.50","granted_balance":"10.50","topped_up_balance":"100.00"}]}`))
		case "/v1/user/info":
			_, _ = w.Write([]byte(`{"code":20000,"status":true,"data":{"totalBalance":"88.88","chargeBalance":"80.00","balance":"8.88"}}`))
		case "/v1/users/me/balance":
			_, _ = w.Write([]byte(`{"code":0,"status":true,"data":{"available_balance":49.59,"voucher_balance":40.00,"cash_balance":9.59}}`))
		case "/v1/token_plan/remains":
			_, _ = w.Write([]byte(`{"base_resp":{"status_code":0},"model_remains":[{"model_name":"MiniMax-M2.7","start_time":1763700000000,"end_time":1763718000000,"current_interval_total_count":100,"current_interval_usage_count":35}]}`))
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	// 1. OpenRouter with key limit -> bucket card
	orLimited, ok := FetchCustomProviderQuota(context.Background(), domain.CustomModelProvider{
		ID: "openrouter", Name: "OpenRouter", API: domain.ProviderAPIMulti, BaseURL: srv.URL + "/api/v1", APIKey: "or-limited", Enabled: true,
	}, nil)
	if !ok || orLimited.Kind != ProviderQuotaKindBuckets || orLimited.Quota == nil || len(orLimited.Quota.Buckets) != 1 {
		t.Fatalf("unexpected openrouter limited: ok=%v %+v", ok, orLimited)
	}
	if orLimited.Quota.Buckets[0].UsedPercent != 65 || orLimited.Quota.Buckets[0].WindowMinutes != 43200 || orLimited.Quota.Credits != "$17.50 / $50.00" {
		t.Fatalf("unexpected openrouter limited bucket: %+v", orLimited.Quota)
	}

	// 2. OpenRouter unlimited (array payload) -> balance/spend card
	orUnlim, ok := FetchCustomProviderQuota(context.Background(), domain.CustomModelProvider{
		ID: "openrouter", Name: "OpenRouter", API: domain.ProviderAPIMulti, BaseURL: srv.URL + "/api/v1", APIKey: "or-unlim", Enabled: true,
	}, nil)
	if !ok || orUnlim.Kind != ProviderQuotaKindBalance || orUnlim.Balance != "$12.40" {
		t.Fatalf("unexpected openrouter unlimited: ok=%v %+v", ok, orUnlim)
	}

	// 3. DeepSeek balance
	ds, ok := FetchCustomProviderQuota(context.Background(), domain.CustomModelProvider{
		ID: "deepseek", Name: "DeepSeek", API: domain.ProviderAPIMulti, BaseURL: srv.URL + "/v1", APIKey: "sk-ds", Enabled: true,
	}, nil)
	if !ok || ds.Kind != ProviderQuotaKindBalance || ds.Balance != "¥110.50" || ds.BalanceStatus != "ok" {
		t.Fatalf("unexpected deepseek balance: ok=%v %+v", ok, ds)
	}

	// 4. SiliconFlow balance
	sf, ok := FetchCustomProviderQuota(context.Background(), domain.CustomModelProvider{
		ID: "siliconflow", Name: "SiliconFlow", API: domain.ProviderAPIMulti, BaseURL: srv.URL + "/v1", APIKey: "sk-sf", Enabled: true,
	}, nil)
	if !ok || sf.Kind != ProviderQuotaKindBalance || sf.Balance != "¥88.88" {
		t.Fatalf("unexpected siliconflow balance: ok=%v %+v", ok, sf)
	}

	// 5. Moonshot / Kimi balance
	kimi, ok := FetchCustomProviderQuota(context.Background(), domain.CustomModelProvider{
		ID: "kimi", Name: "Kimi", API: domain.ProviderAPIMulti, BaseURL: srv.URL + "/v1", APIKey: "sk-kimi", Enabled: true,
	}, nil)
	if !ok || kimi.Kind != ProviderQuotaKindBalance || kimi.Balance != "¥49.59" {
		t.Fatalf("unexpected moonshot balance: ok=%v %+v", ok, kimi)
	}

	// 6. MiniMax Coding Plan remains (current_interval_usage_count=35 remaining out of 100 -> 65% used)
	mm, ok := FetchCustomProviderQuota(context.Background(), domain.CustomModelProvider{
		ID: "minimax", Name: "MiniMax", API: domain.ProviderAPIMulti, BaseURL: srv.URL + "/v1", APIKey: "sk-mm", Enabled: true,
	}, nil)
	if !ok || mm.Kind != ProviderQuotaKindBuckets || mm.Quota == nil || len(mm.Quota.Buckets) != 1 {
		t.Fatalf("unexpected minimax quota: ok=%v %+v", ok, mm)
	}
	if mm.Quota.Buckets[0].UsedPercent != 65 || mm.Quota.Buckets[0].WindowMinutes != 300 || mm.Quota.Buckets[0].ResetsAt != 1763718000 {
		t.Fatalf("unexpected minimax bucket: %+v", mm.Quota.Buckets[0])
	}
}

func TestAppFetchProviderQuotasCachingAndForce(t *testing.T) {
	var hits atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"usage":{"rolling":{"status":"ok","percent":25,"resetsAt":"2026-11-21T15:00:00Z"}}}`))
	}))
	defer srv.Close()

	a := &App{
		settings: domain.RuntimeSettings{
			ModelProviders: []domain.CustomModelProvider{{
				ID:      "opencode-go",
				Name:    "OpenCode Go",
				API:     domain.ProviderAPIMulti,
				BaseURL: srv.URL + "/inference/go",
				APIKey:  "oc_sk_cache",
				Enabled: true,
			}},
		},
	}

	r1 := a.fetchProviderQuotas(context.Background(), ProviderQuotasParams{})
	if len(r1.Providers) != 1 || hits.Load() != 1 {
		t.Fatalf("first fetch: len=%d hits=%d", len(r1.Providers), hits.Load())
	}
	r2 := a.fetchProviderQuotas(context.Background(), ProviderQuotasParams{})
	if len(r2.Providers) != 1 || hits.Load() != 1 {
		t.Fatalf("cached fetch should not hit server again: hits=%d", hits.Load())
	}
	r3 := a.fetchProviderQuotas(context.Background(), ProviderQuotasParams{Force: true})
	if len(r3.Providers) != 1 || hits.Load() != 2 {
		t.Fatalf("forced fetch should bypass cache: hits=%d", hits.Load())
	}
}
