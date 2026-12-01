package app

import (
	"context"
	"strings"
	"time"

	"kephal/internal/domain"
	agent "kephal/internal/runtime"
)

func (a *App) resetCodexQuota(ctx context.Context, params agent.QuotaResetParams) (agent.QuotaResetResult, error) {
	const rt = "codex"
	params.Email = strings.TrimSpace(params.Email)
	if params.Email == "" || len(params.IdempotencyKey) < 8 || len(params.IdempotencyKey) > 128 ||
		(params.CreditID != "" && strings.TrimSpace(params.CreditID) == "") {
		return agent.QuotaResetResult{}, domain.ErrInvalid
	}
	adapter, ok := a.adapters[rt].(agent.QuotaResetter)
	if !ok {
		return agent.QuotaResetResult{Outcome: agent.QuotaResetUnsupported}, nil
	}
	ctx, cancel := context.WithTimeout(ctx, 36*time.Second)
	defer cancel()
	cfg := a.runtimeConfig(rt)
	cfgHash := probeConfigHash(rt, cfg)
	reset := &probeCall{done: make(chan struct{}), configHash: cfgHash}
	a.probeMu.Lock()
	if a.codexQuotaReset != nil {
		a.probeMu.Unlock()
		return agent.QuotaResetResult{}, domain.ErrConflict
	}
	priorProbes := [2]*probeCall{a.probeInFlight[rt], a.quotaInFlight[rt]}
	a.codexQuotaReset = reset
	a.probeMu.Unlock()
	defer func() {
		a.probeMu.Lock()
		if entry := a.probeCache[rt]; entry.configHash == cfgHash {
			reset.info = entry.info
		}
		a.codexQuotaReset = nil
		close(reset.done)
		a.probeMu.Unlock()
	}()

	// Finish reads that started before the reset so their snapshots cannot replace
	// the post-reset balance. New Codex probes share this operation's result.
	for _, call := range priorProbes {
		if call != nil {
			select {
			case <-call.done:
			case <-ctx.Done():
				return agent.QuotaResetResult{}, ctx.Err()
			}
		}
	}
	if probeConfigHash(rt, a.runtimeConfig(rt)) != cfgHash {
		return agent.QuotaResetResult{Outcome: agent.QuotaResetAccountChanged}, nil
	}
	result, err := adapter.ResetQuota(ctx, cfg, params)
	if err != nil {
		return result, err
	}
	if probeConfigHash(rt, a.runtimeConfig(rt)) != cfgHash {
		result.Quota = nil
		return result, nil
	}
	if params.CreditID == "" && result.Outcome == agent.QuotaResetNoCredit && (result.Quota == nil || !result.Quota.ResetCreditsKnown) {
		if result.Quota == nil {
			result.Quota = &agent.QuotaInfo{UpdatedAt: time.Now().Unix()}
		}
		result.Quota.ResetCreditsKnown = true
		result.Quota.ResetCredits = 0
		result.Quota.ResetCards = nil
	}
	if result.Quota != nil {
		result.Quota = a.cacheCodexResetQuota(cfgHash, params, result.Quota)
	}
	return result, nil
}

func (a *App) cacheCodexResetQuota(cfgHash string, params agent.QuotaResetParams, quota *agent.QuotaInfo) *agent.QuotaInfo {
	const rt = "codex"
	now := time.Now()
	a.probeMu.Lock()
	entry, exists := a.probeCache[rt]
	if exists && (entry.configHash != cfgHash || (entry.info.Account != nil && !params.MatchesAccount(entry.info.Account))) {
		a.probeMu.Unlock()
		return nil
	}
	if len(quota.Buckets) == 0 {
		quota = mergeLiveQuota(entry.info.Quota, *quota, now)
	}
	entry.info.Name, entry.info.Available = rt, true
	if entry.info.Account == nil {
		entry.info.Account = &agent.AccountInfo{LoggedIn: true, AuthMethod: "chatgpt", Email: params.Email, Workspace: params.Workspace}
	}
	entry.info.Quota, entry.configHash = quota, cfgHash
	if entry.updatedAt.IsZero() {
		entry.updatedAt = now
	}
	if a.probeCache == nil {
		a.probeCache = make(map[string]cachedProbe)
	}
	a.probeCache[rt] = entry
	a.probeMu.Unlock()
	qs := a.ensureQuotaSync()
	qs.recordSync(rt, qs.clock())
	a.persistProbeCache()
	a.notifyQuotaUpdated(rt)
	return quota
}
