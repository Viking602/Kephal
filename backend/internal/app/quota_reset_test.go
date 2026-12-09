package app

import (
	"context"
	"errors"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"
	"kephal/internal/domain"
	"kephal/internal/ipc"
	agent "kephal/internal/runtime"
)

type testCodexQuotaResetter struct {
	agent.Adapter
	reset func(context.Context, agent.QuotaResetParams) (agent.QuotaResetResult, error)
}

func (r testCodexQuotaResetter) ResetQuota(ctx context.Context, _ domain.RuntimeConfig, params agent.QuotaResetParams) (agent.QuotaResetResult, error) {
	return r.reset(ctx, params)
}

func TestCodexQuotaResetUpdatesCacheAndSerializes(t *testing.T) {
	const runtimeID = "codex"
	account := &agent.AccountInfo{LoggedIn: true, AuthMethod: "chatgpt", Email: "owner@example.test", Plan: "Pro"}
	request := agent.QuotaResetParams{Email: account.Email, IdempotencyKey: "one-reset-key", CreditID: "chosen-reset-card"}
	settings := domain.DefaultRuntimeSettings()
	cfgHash := probeConfigHash(runtimeID, settings.ConfigFor(runtimeID))
	before := &agent.QuotaInfo{ResetCredits: 1, ResetCreditsKnown: true, Buckets: []agent.QuotaBucket{{ID: "codex:secondary", UsedPercent: 74}}}
	started, release := make(chan agent.QuotaResetParams, 1), make(chan struct{})
	adapter := testCodexQuotaResetter{reset: func(ctx context.Context, params agent.QuotaResetParams) (agent.QuotaResetResult, error) {
		started <- params
		select {
		case <-release:
		case <-ctx.Done():
			return agent.QuotaResetResult{}, ctx.Err()
		}
		return agent.QuotaResetResult{Outcome: agent.QuotaResetApplied, Quota: &agent.QuotaInfo{
			ResetCreditsKnown: true, UpdatedAt: time.Now().Unix(), Buckets: []agent.QuotaBucket{{ID: "codex:secondary", UsedPercent: 0}},
		}}, nil
	}}
	a := &App{settings: settings, adapters: map[string]agent.Adapter{runtimeID: adapter}, probeCache: map[string]cachedProbe{
		runtimeID: {configHash: cfgHash, info: agent.Info{Account: account, Quota: before}},
	}}
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	payload, err := json.Marshal(request)
	if err != nil {
		t.Fatal(err)
	}
	result := make(chan error, 1)
	go func() {
		_, err := a.Handle(ctx, ipc.Request{Method: "codex.quota.reset", Params: payload})
		result <- err
	}()
	select {
	case params := <-started:
		if params != request {
			t.Fatalf("adapter received unexpected reset parameters: %+v", params)
		}
	case <-ctx.Done():
		t.Fatal("reset did not start")
	}
	if _, err := a.resetCodexQuota(ctx, request); !errors.Is(err, domain.ErrConflict) {
		t.Fatalf("concurrent reset was allowed: %v", err)
	}
	a.recordLiveQuota(runtimeID, *before)
	close(release)
	if err := <-result; err != nil {
		t.Fatal(err)
	}
	got := a.cachedRuntimes(settings, runtimeID)[runtimeID].Quota
	if got == nil || !got.ResetCreditsKnown || got.ResetCredits != 0 || len(got.Buckets) != 1 || got.Buckets[0].UsedPercent != 0 {
		t.Fatalf("reset did not replace the cached usage and last credit: %+v", got)
	}
	// Notifications that omit the balance must preserve the known zero.
	a.recordLiveQuota(runtimeID, agent.QuotaInfo{Buckets: []agent.QuotaBucket{{ID: "codex:secondary", UsedPercent: 3}}})
	if got := a.cachedRuntimes(settings, runtimeID)[runtimeID].Quota; !got.ResetCreditsKnown || got.ResetCredits != 0 {
		t.Fatalf("partial quota update lost the depleted balance: %+v", got)
	}
}

func TestCodexQuotaResetRejectsCardWithoutClearingBalance(t *testing.T) {
	settings := domain.DefaultRuntimeSettings()
	account := &agent.AccountInfo{LoggedIn: true, AuthMethod: "chatgpt", Email: "owner@example.test"}
	other := agent.QuotaResetCredit{ID: "other-card", Status: "available"}
	before := &agent.QuotaInfo{ResetCredits: 1, ResetCreditsKnown: true, ResetCards: []agent.QuotaResetCredit{other}}
	adapter := testCodexQuotaResetter{reset: func(context.Context, agent.QuotaResetParams) (agent.QuotaResetResult, error) {
		return agent.QuotaResetResult{Outcome: agent.QuotaResetNoCredit}, nil
	}}
	a := &App{settings: settings, adapters: map[string]agent.Adapter{"codex": adapter}, probeCache: map[string]cachedProbe{
		"codex": {configHash: probeConfigHash("codex", settings.ConfigFor("codex")), info: agent.Info{Available: true, Account: account, Quota: before}},
	}}
	result, err := a.resetCodexQuota(t.Context(), agent.QuotaResetParams{
		Email: account.Email, IdempotencyKey: "expired-card-request", CreditID: "expired-card",
	})
	if err != nil || result.Outcome != agent.QuotaResetNoCredit || result.Quota != nil {
		t.Fatalf("a rejected card should not synthesize an empty quota: %+v, %v", result, err)
	}
	a.recordLiveQuota("codex", agent.QuotaInfo{Buckets: []agent.QuotaBucket{{ID: "codex:secondary", UsedPercent: 72}}})
	got := a.cachedRuntimes(settings, "codex")["codex"].Quota
	if got == nil || got.ResetCredits != 1 || len(got.ResetCards) != 1 || got.ResetCards[0] != other {
		t.Fatalf("unrelated available card was lost: %+v", got)
	}
}
