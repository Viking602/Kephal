package codex

import (
	"context"
	"errors"
	"time"

	"github.com/MoeForge/moego/json"
	"kephal/internal/domain"
	agent "kephal/internal/runtime"
	"kephal/internal/runtime/stdio"
)

// ResetQuota redeems one credit through the Codex app server and reads the
// resulting usage. A retry uses the same idempotency key, including after a
// timeout that may have happened after redemption.
func (a Adapter) ResetQuota(ctx context.Context, cfg domain.RuntimeConfig, params agent.QuotaResetParams) (agent.QuotaResetResult, error) {
	var result agent.QuotaResetResult
	resolved, err := a.resolve(cfg)
	if err != nil {
		return result, errors.New("could not start the Codex app server")
	}
	args := append(append([]string(nil), resolved.PrefixArgs...), "app-server", "--listen", "stdio://")
	// A one-shot process uses a temporary probe home for the default login.
	overrides, cleanup := prepareCodexProbeHome(context.Background(), cfg.Env)
	defer cleanup()
	env := codexEnv(append(append([]domain.EnvVar(nil), cfg.Env...), overrides...))
	process, err := stdio.Open(ctx, resolved.Path, "", args, env)
	if err != nil {
		return result, errors.New("could not start the Codex app server")
	}
	defer process.Close()
	client := connect(ctx, process)
	statusCtx, statusCancel := context.WithTimeout(ctx, 12*time.Second)
	defer statusCancel()
	if err := initialize(statusCtx, client); err != nil {
		return result, errors.New("could not initialize the Codex app server")
	}
	var accountRaw json.RawMessage
	if err := client.call(statusCtx, "account/read", map[string]bool{"refreshToken": false}, &accountRaw); err != nil {
		return result, errors.New("could not verify the signed-in Codex account")
	}
	statusCancel()
	account, _ := parseCodexAccount(accountRaw)
	if account != nil && account.LoggedIn && account.AuthMethod == "chatgpt" && (account.Email == "" || account.Plan == "") {
		account = mergeCodexAccount(account, codexReadLocalAccountFn(env), "", false)
	}
	if !params.MatchesAccount(account) {
		result.Outcome = agent.QuotaResetAccountChanged
		return result, nil
	}
	if err := ctx.Err(); err != nil {
		return result, err
	}
	consumeCtx, consumeCancel := context.WithTimeout(ctx, 15*time.Second)
	var reply struct {
		Outcome agent.QuotaResetOutcome `json:"outcome"`
	}
	request := map[string]string{
		"idempotencyKey": params.IdempotencyKey,
	}
	if params.CreditID != "" {
		request["creditId"] = params.CreditID
	}
	err = client.call(consumeCtx, "account/rateLimitResetCredit/consume", request, &reply)
	consumeCancel()
	if err != nil {
		var rpcErr *rpcError
		if errors.As(err, &rpcErr) && rpcErr.Code == -32601 {
			result.Outcome = agent.QuotaResetUnsupported
			return result, nil
		}
		return result, errors.New("the Codex quota reset result could not be confirmed")
	}
	switch reply.Outcome {
	case agent.QuotaResetApplied, agent.QuotaResetAlreadyRedeemed, agent.QuotaResetNothingToReset, agent.QuotaResetNoCredit:
		result.Outcome = reply.Outcome
	default:
		return result, errors.New("the Codex quota reset result could not be confirmed")
	}
	readCtx, readCancel := context.WithTimeout(ctx, 7*time.Second)
	defer readCancel()
	var quotaRaw json.RawMessage
	if client.call(readCtx, "account/rateLimits/read", map[string]any{}, &quotaRaw) == nil {
		result.Quota, _ = parseCodexRateLimits(quotaRaw)
	}
	return result, nil
}
