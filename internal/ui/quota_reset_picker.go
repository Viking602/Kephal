package ui

import (
	"cmp"
	"fmt"
	"slices"
	"strings"
	"time"

	"github.com/egoist/mygo/ui"
	agent "kephal/internal/runtime"
	"kephal/internal/ui/kubai"
)

type codexQuotaResetPicker struct {
	open    bool
	account agent.QuotaResetParams
}

const resetCardHeight float32 = 58

func (s *desktop) codexQuotaResetPickerModal(c *ui.Context, p palette) {
	picker := &s.codexQuotaResetPicker
	if !picker.open {
		return
	}
	info := s.probes["codex"]
	if !picker.account.MatchesAccount(info.Account) {
		picker.open = false
		return
	}
	now := time.Now()
	var cards []agent.QuotaResetCredit
	count, selectable := 0, 0
	if info.Quota != nil {
		count = info.Quota.ResetCredits
		cards = slices.Clone(info.Quota.ResetCards)
		slices.SortStableFunc(cards, func(a, b agent.QuotaResetCredit) int {
			if a.AvailableAt(now) != b.AvailableAt(now) {
				if a.AvailableAt(now) {
					return -1
				}
				return 1
			}
			if a.ExpiresAt != b.ExpiresAt {
				if a.ExpiresAt == 0 {
					return 1
				}
				if b.ExpiresAt == 0 {
					return -1
				}
				return cmp.Compare(a.ExpiresAt, b.ExpiresAt)
			}
			return cmp.Compare(a.GrantedAt, b.GrantedAt)
		})
		for _, card := range cards {
			if card.AvailableAt(now) {
				selectable++
			}
		}
	}
	loading := s.isProbingRuntime("codex")
	reduceMotion := s.reduceMotion(c)
	dismiss := func() { picker.open = false }
	winW, winH := c.Size()
	backdropColor := ui.RGBA(0, 0, 0, 0.20)
	if p.Nebula {
		backdropColor = nebulaModalBackdropColor(p.Dark)
	} else if p.Dark {
		backdropColor = ui.RGBA(0, 0, 0, 0.54)
	}
	title := s.tr("Codex reset cards")
	ui.DialogBase(c.Key("codex-reset-card-picker"), &picker.open, func(backdrop, panel ui.Element) {
		backdrop.Material(modalScrimGlassMaterial(p, backdropColor, 7)).Padding(16).
			Transition(overlayFadeTransition(p, reduceMotion))
		panel.Column().Label(title).Width(min(480, winW-32)).Padding(18).Gap(12).Radius(16).
			Material(liquidDialogMaterial(p, s.themeWave.active)).
			Border(1, liquidGlassBorder(p)).Shadow(0, 30, 80, 0, liquidGlassShadow(p)).
			Transition(settingsModalTransition(p, reduceMotion)).Children(func() {
			ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
				ui.Icon(c, kubai.RotateCcw()).FontSize(16).TextColor(p.Accent).Shrink(0)
				ui.Text(c, title).FontSize(15).FontWeight(650).TextColor(p.Text).Grow(1).MinWidth(0).SingleLine()
				if count > 0 {
					ui.Text(c, fmt.Sprintf(s.tr("%d available"), count)).FontSize(11.5).FontFeatures("tnum").
						TextColor(p.TextMuted).Shrink(0).SingleLine()
				}
			})
			if len(cards) > 0 {
				listHeight := min(float32(len(cards))*(resetCardHeight+5)-5, min(286, max(resetCardHeight, winH-186)))
				ui.Scroll(c.Key("codex-reset-cards")).FillWidth().Height(listHeight).Padding(0, scrollbarCompactGutter, 0, 0).ScrollbarInsets(2, 0, 2, 0).Children(func() {
					ui.Column(c).FillWidth().Gap(5).Children(func() {
						for _, card := range cards {
							s.quotaResetCardRow(c, p, card, now, count > 0 && s.connected)
						}
					})
				})
			}
			var note string
			switch {
			case loading && len(cards) == 0:
				note = s.tr("Loading reset cards…")
			case count <= 0:
				note = s.tr("No Codex quota resets are available.")
			case len(cards) == 0:
				note = s.tr("Card details are unavailable from Codex.")
			case selectable < count:
				note = fmt.Sprintf(s.tr("Codex returned details for %d of %d available cards."), selectable, count)
			}
			if note != "" {
				ui.Text(c, note).FillWidth().FontSize(12).TextColor(p.TextMuted).LineHeight(1.5)
			}
			ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
				settingsGlassButton(c, p, "refresh-codex-reset-cards", s.tr("Refresh quota"), kubai.RefreshCw(),
					false, loading, !s.connected, func() { s.probeManualQuota("codex") })
				ui.Spacer(c)
				settingsGlassButton(c, p, "close-codex-reset-cards", s.tr("Cancel"), nil, false, false, false, dismiss)
				if count > 0 && len(cards) == 0 && !loading {
					settingsGlassButton(c, p, "use-codex-default-reset-card", s.tr("Let Codex choose"), nil,
						false, false, !s.connected, func() { s.confirmCodexQuotaResetCard(agent.QuotaResetCredit{}) })
				}
			})
		})
	})
}

func (s *desktop) quotaResetCardRow(c *ui.Context, p palette, card agent.QuotaResetCredit, now time.Time, canSelect bool) {
	title, expiry := s.quotaResetCardTitle(card), s.quotaResetCardExpiry(card)
	enabled := canSelect && card.AvailableAt(now)
	row := ui.ButtonBase(c.Key(card.ID)).Label(title+" · "+expiry).Disabled(!enabled).
		FillWidth().Height(resetCardHeight).Padding(0, 10).Gap(9).Radius(8).
		AlignItems(ui.Center).Border(1, p.BorderSubtle).Background(settingsGlassControlBg(p, false))
	if enabled {
		row.Cursor(ui.CursorPointer)
		if row.Hovered() {
			row.Background(settingsGlassHoverBg(p)).BorderColor(settingsGlassHoverBorder(p))
		}
	}
	row.Children(func() {
		ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
			ui.Text(c, title).FontSize(12.5).FontWeight(560).TextColor(p.Text).SingleLine().Ellipsis("…")
			ui.Text(c, expiry).FontSize(11).FontFeatures("tnum").TextColor(p.TextMuted).SingleLine().Ellipsis("…")
			if card.GrantedAt > 0 {
				ui.Text(c, s.quotaResetCardGranted(card)).FontSize(10.5).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
			}
		})
		if enabled {
			ui.Icon(c, kubai.ChevronRight()).FontSize(14).TextColor(p.Accent).Shrink(0)
			return
		}
		status := "Unavailable"
		switch {
		case card.Status == "redeemed":
			status = "Reset card used"
		case card.ExpiresAt != 0 && card.ExpiresAt <= now.Unix():
			status = "Reset card expired"
		case card.Status == "redeeming":
			status = "Reset in progress"
		}
		ui.Text(c, s.tr(status)).FontSize(11).TextColor(p.TextSubtle).SingleLine().Shrink(0)
	}).OnClick(func() { s.confirmCodexQuotaResetCard(card) })
}

func (s *desktop) quotaResetCardTitle(card agent.QuotaResetCredit) string {
	if title := strings.TrimSpace(card.Title); title != "" {
		return agent.SafeText(s.tr(title), 120)
	}
	return s.tr("Reset card")
}

func (s *desktop) quotaResetCardExpiry(card agent.QuotaResetCredit) string {
	if card.ExpiresAt == 0 {
		return s.tr("No expiration date")
	}
	return fmt.Sprintf(s.tr("Expires %s"), time.Unix(card.ExpiresAt, 0).Local().Format("2006-01-02 15:04"))
}

func (s *desktop) quotaResetCardGranted(card agent.QuotaResetCredit) string {
	return fmt.Sprintf(s.tr("Issued %s"), time.Unix(card.GrantedAt, 0).Local().Format("2006-01-02 15:04"))
}
