package ui

import (
	"fmt"
	"slices"
	"time"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	"kephal/internal/domain"
	agent "kephal/internal/runtime"
	"kephal/internal/ui/kubai"
)

type codexQuotaResetView struct {
	request       agent.QuotaResetParams
	busy          bool
	confirmed     bool
	beforeCredits int
}

func (reset codexQuotaResetView) quotaSynced(quota *agent.QuotaInfo) bool {
	if quota == nil || !quota.ResetCreditsKnown || quota.Note != "" {
		return false
	}
	if reset.request.CreditID == "" {
		return quota.ResetCredits != reset.beforeCredits
	}
	known := 0
	now := time.Now()
	for _, card := range quota.ResetCards {
		if card.AvailableAt(now) {
			if card.ID == reset.request.CreditID {
				return false
			}
			known++
		}
	}
	return quota.ResetCredits != reset.beforeCredits || known >= quota.ResetCredits
}

func (s *desktop) codexQuotaResetButton(c *ui.Context, p palette, account *agent.AccountInfo, quota *agent.QuotaInfo) {
	reset := s.codexQuotaReset
	count := 0
	if quota != nil {
		count = quota.ResetCredits
	}
	label := fmt.Sprintf("%s ×%d", s.tr("Quota resets"), count)
	if !reset.busy && reset.request.MatchesAccount(account) {
		label = s.tr("Retry quota reset")
		if reset.confirmed {
			label = s.tr("Sync reset result")
		}
	}
	canReset := account != nil && account.LoggedIn && account.AuthMethod == "chatgpt" && account.Email != ""
	minWidth := float32(132)
	if s.isZH() {
		minWidth = 108
	}
	button := settingsGlassButton(c, p, "codex-quota-reset", label, kubai.RotateCcw(), false, reset.busy,
		!canReset || !s.connected || s.ctx == nil, s.requestCodexQuotaReset).
		Height(26).MinWidth(minWidth).
		Transition(ui.ElementTransition{Duration: p.Transition.Duration, Ease: p.Transition.Ease, Colors: true})
	overlay.Tooltip(c, button, s.tr("Codex reset cards"), overlay.TooltipProps{})
}

func (s *desktop) requestCodexQuotaReset() {
	if !s.connected || s.ctx == nil || s.codexQuotaReset.busy {
		return
	}
	info := s.probes["codex"]
	if s.codexQuotaReset.request.MatchesAccount(info.Account) {
		// This operation already received confirmation. Reusing the key is
		// required when the backend may have consumed a credit before a timeout.
		s.startCodexQuotaReset(s.codexQuotaReset.request)
		return
	}
	if info.Account == nil || info.Quota == nil || info.Quota.ResetCredits <= 0 {
		return
	}
	account := agent.QuotaResetParams{Email: info.Account.Email, Workspace: info.Account.Workspace}
	if !account.MatchesAccount(info.Account) {
		return
	}
	s.codexQuotaResetPicker = codexQuotaResetPicker{open: true, account: account}
	if len(info.Quota.ResetCards) == 0 {
		s.probeManualQuota("codex")
	}
}

func (s *desktop) confirmCodexQuotaResetCard(card agent.QuotaResetCredit) {
	picker := &s.codexQuotaResetPicker
	request := picker.account
	request.CreditID = card.ID
	request.IdempotencyKey = domain.ID()
	picker.open = false
	identity := request.Email
	if request.Workspace != "" {
		identity += " · " + request.Workspace
	}
	message := s.tr("Use one available reset to restore eligible Codex usage limits.")
	if card.ID != "" {
		message += "\n\n" + s.quotaResetCardTitle(card) + "\n" + s.quotaResetCardExpiry(card)
		if card.GrantedAt > 0 {
			message += "\n" + s.quotaResetCardGranted(card)
		}
	} else {
		message += "\n\n" + s.tr("Codex will choose the card to use.")
	}
	s.askWithPath(s.tr("Reset Codex usage"), message, identity,
		s.tr("Use one reset"), func() { s.startCodexQuotaReset(request) })
	s.confirmIcon = kubai.RotateCcw()
}

func (s *desktop) startCodexQuotaReset(request agent.QuotaResetParams) {
	info := s.probes["codex"]
	if !s.connected || s.ctx == nil || s.codexQuotaReset.busy {
		return
	}
	if !request.MatchesAccount(info.Account) {
		s.pushWarningToast(s.tr("The signed-in Codex account changed. Refresh quota and try again."))
		return
	}
	if s.codexQuotaReset.request != request {
		if info.Quota == nil || info.Quota.ResetCredits <= 0 {
			return
		}
		if request.CreditID != "" {
			now := time.Now()
			if !slices.ContainsFunc(info.Quota.ResetCards, func(card agent.QuotaResetCredit) bool {
				return card.ID == request.CreditID && card.AvailableAt(now)
			}) {
				s.pushWarningToast(s.tr("This reset card is no longer available. Choose another card."))
				s.requestCodexQuotaReset()
				return
			}
		} else if len(info.Quota.ResetCards) > 0 {
			// Details arrived while the count-only confirmation was open.
			s.requestCodexQuotaReset()
			return
		}
		s.codexQuotaReset = codexQuotaResetView{request: request, beforeCredits: info.Quota.ResetCredits}
	}
	s.codexQuotaReset.busy = true
	go func() {
		var result agent.QuotaResetResult
		err := s.client.Call(s.ctx, "codex.quota.reset", "", request, &result)
		s.post(func() { s.finishCodexQuotaReset(result, err) })
	}()
}

func (s *desktop) finishCodexQuotaReset(result agent.QuotaResetResult, err error) {
	reset := &s.codexQuotaReset
	reset.busy = false
	info := s.probes["codex"]
	if !reset.request.MatchesAccount(info.Account) {
		*reset = codexQuotaResetView{}
		return
	}
	if err != nil {
		s.pushWarningToast(s.tr("Could not confirm the reset. Retry to check the same request."))
		return
	}
	if result.Quota != nil {
		info.Quota = result.Quota
		s.probes["codex"] = info
	}
	switch result.Outcome {
	case agent.QuotaResetApplied, agent.QuotaResetAlreadyRedeemed:
		if reset.quotaSynced(result.Quota) {
			*reset = codexQuotaResetView{}
			s.pushSaveToast(s.tr("Codex usage reset"))
			return
		}
		reset.confirmed = true
		s.pushInfoToast(s.tr("Codex usage reset. Syncing the updated quota…"))
		s.probeManualQuota("codex")
	case agent.QuotaResetNothingToReset:
		*reset = codexQuotaResetView{}
		s.pushInfoToast(s.tr("There is no eligible Codex usage to reset."))
	case agent.QuotaResetNoCredit:
		chosenCard := reset.request.CreditID != ""
		*reset = codexQuotaResetView{}
		if chosenCard {
			s.pushInfoToast(s.tr("This reset card is no longer available. Choose another card."))
			if result.Quota == nil || !result.Quota.ResetCreditsKnown {
				s.probeManualQuota("codex")
			}
		} else {
			s.pushInfoToast(s.tr("No Codex quota resets are available."))
		}
	case agent.QuotaResetAccountChanged:
		*reset = codexQuotaResetView{}
		s.pushWarningToast(s.tr("The signed-in Codex account changed. Refresh quota and try again."))
		s.probeManualQuota("codex")
	case agent.QuotaResetUnsupported:
		*reset = codexQuotaResetView{}
		s.pushWarningToast(s.tr("Update Codex to use quota resets."))
	default:
		s.pushWarningToast(s.tr("Could not confirm the reset. Retry to check the same request."))
	}
}
