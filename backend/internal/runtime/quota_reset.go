package runtime

import (
	"context"
	"strings"
	"time"

	"kephal/internal/domain"
)

type QuotaResetCredit struct {
	ID        string `json:"id"`
	Title     string `json:"title,omitempty"`
	Status    string `json:"status"`
	GrantedAt int64  `json:"granted_at,omitempty"`
	ExpiresAt int64  `json:"expires_at,omitempty"`
}

func (c QuotaResetCredit) AvailableAt(now time.Time) bool {
	return c.ID != "" && c.Status == "available" && (c.ExpiresAt == 0 || c.ExpiresAt > now.Unix())
}

type QuotaResetParams struct {
	Email          string `json:"email"`
	Workspace      string `json:"workspace,omitempty"`
	CreditID       string `json:"credit_id,omitempty"`
	IdempotencyKey string `json:"idempotency_key"`
}

func (p QuotaResetParams) MatchesAccount(account *AccountInfo) bool {
	return account != nil && account.LoggedIn && account.AuthMethod == "chatgpt" &&
		p.Email != "" && strings.EqualFold(p.Email, account.Email) && p.Workspace == account.Workspace
}

type QuotaResetOutcome string

const (
	QuotaResetApplied         QuotaResetOutcome = "reset"
	QuotaResetAlreadyRedeemed QuotaResetOutcome = "alreadyRedeemed"
	QuotaResetNothingToReset  QuotaResetOutcome = "nothingToReset"
	QuotaResetNoCredit        QuotaResetOutcome = "noCredit"
	QuotaResetUnsupported     QuotaResetOutcome = "unsupported"
	QuotaResetAccountChanged  QuotaResetOutcome = "accountChanged"
)

type QuotaResetResult struct {
	Outcome QuotaResetOutcome `json:"outcome"`
	Quota   *QuotaInfo        `json:"quota,omitempty"`
}

type QuotaResetter interface {
	ResetQuota(context.Context, domain.RuntimeConfig, QuotaResetParams) (QuotaResetResult, error)
}
