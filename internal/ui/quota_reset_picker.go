package ui

import (
	"cmp"
	"fmt"
	"slices"
	"strings"
	"time"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	agent "kephal/internal/runtime"
	"kephal/internal/ui/kubai"
)

type codexQuotaResetPicker struct {
	open    bool
	account agent.QuotaResetParams
}

const resetCardHeight float32 = 58

func (s *desktop) codexQuotaResetPickerModal() {
	rx := s.rxInit()
	openSig := ui.NewSignal(s.codexQuotaResetPicker.open)

	ui.Watch(func() uint64 {
		return rx.codexQuotaResetRev.Get() + rx.probesRev.Get()
	}, func(_, _ uint64) {
		picker := &s.codexQuotaResetPicker
		if picker.open {
			info := s.probes["codex"]
			if !picker.account.MatchesAccount(info.Account) {
				picker.open = false
			}
		}
		if openSig.Peek() != picker.open {
			openSig.Set(picker.open)
		}
	})

	ui.Watch(openSig.Get, func(isOpen, prev bool) {
		if prev && !isOpen && s.codexQuotaResetPicker.open {
			s.codexQuotaResetPicker.open = false
			s.bumpCodexQuotaReset()
		}
	})

	ui.DialogBase(openSig, func(backdrop, panel ui.Element) {
		c := ui.Current()
		winSize := c.Size()
		dismiss := func() {
			s.codexQuotaResetPicker.open = false
			openSig.Set(false)
			s.bumpCodexQuotaReset()
		}

		backdrop.MaterialFunc(func() ui.Material {
			p := s.pal()
			backdropColor := style.RGBA(0, 0, 0, 0.20)
			if p.Nebula {
				backdropColor = nebulaModalBackdropColor(p.Dark)
			} else if p.Dark {
				backdropColor = style.RGBA(0, 0, 0, 0.54)
			}
			return modalScrimGlassMaterial(p, backdropColor, 7)
		}).Style(
			style.Padding(16),
			style.Dynamic(func() style.Attr {
				return overlayFadeTransition(s.pal(), s.reduceMotion())
			}),
		)

		panel.Key("codex-reset-card-picker").Label(s.trSig("Codex reset cards")).
			MaterialFunc(func() ui.Material {
				return liquidDialogMaterial(s.pal(), false)
			}).
			Style(
				style.Width(func() float32 { return min(480, max(float32(280), winSize.Get().Width-32)) }),
				style.Radius(16),
				style.BorderWidth(1),
				style.Overflow(style.Clip),
				style.Dynamic(func() style.Attr {
					p := s.pal()
					return style.Of(
						style.BorderColor(liquidGlassBorder(p)),
						style.Shadow(style.BoxShadow{X: 0, Y: 30, Blur: 80, Spread: 0, Color: liquidGlassShadow(p)}),
						liquidModalPanelTransition(p, s.reduceMotion()),
					)
				}),
			).
			Children(func() {
				ui.Column().Style(style.Width(style.Fill), style.Padding(18), style.Gap(12)).Children(func() {
					ui.Dynamic(func() {
						_ = rx.codexQuotaResetRev.Get()
						_ = rx.probesRev.Get()
						connected := rx.connected.Get()
						_ = rx.language.Get()
						p := s.pal()
						info := s.probes["codex"]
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
						title := s.tr("Codex reset cards")

						ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Align(style.Center)).Children(func() {
							ui.Icon(kubai.RotateCcw()).Style(style.FontSize(16), style.TextColor(p.Accent), style.NoShrink(true))
							ui.Text(title).Style(style.FontSize(15), style.FontWeight(650), style.TextColor(p.Text), style.Grow(1), style.MinWidth(0), style.SingleLine(true))
							if count > 0 {
								ui.Textf(s.tr("%d available"), count).Style(style.FontSize(11.5), style.FontFeatures("tnum"), style.TextColor(p.TextMuted), style.NoShrink(true), style.SingleLine(true))
							}
						})
						if len(cards) > 0 {
							cardCount := len(cards)
							ui.ScrollView().Key("codex-reset-cards").Style(
								style.Width(style.Fill),
								style.Height(func() float32 {
									winH := winSize.Get().Height
									return min(float32(cardCount)*(resetCardHeight+5)-5, min(286, max(resetCardHeight, winH-186)))
								}),
								style.Padding(0, scrollbarCompactGutter, 0, 0),
							).ScrollbarInsets(style.Pad(2, 0, 2, 0)).Children(func() {
								ui.Column().Style(style.Width(style.Fill), style.Gap(5)).Children(func() {
									for _, card := range cards {
										s.quotaResetCardRow(p, card, now, count > 0 && connected)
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
							ui.Text(note).Style(style.Width(style.Fill), style.FontSize(12), style.TextColor(p.TextMuted), style.LineHeight(1.5))
						}
						ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Align(style.Center)).Children(func() {
							settingsGlassButton(p, "refresh-codex-reset-cards", s.tr("Refresh quota"), kubai.RefreshCw(),
								false, loading, !connected, func() { s.probeManualQuota("codex") })
							ui.Spacer()
							settingsGlassButton(p, "close-codex-reset-cards", s.tr("Cancel"), nil, false, false, false, dismiss)
							if count > 0 && len(cards) == 0 && !loading {
								settingsGlassButton(p, "use-codex-default-reset-card", s.tr("Let Codex choose"), nil,
									false, false, !connected, func() { s.confirmCodexQuotaResetCard(agent.QuotaResetCredit{}) })
							}
						})
					})
				})
			})
	})
}

func (s *desktop) quotaResetCardRow(p palette, card agent.QuotaResetCredit, now time.Time, canSelect bool) {
	title, expiry := s.quotaResetCardTitle(card), s.quotaResetCardExpiry(card)
	enabled := canSelect && card.AvailableAt(now)
	rowAttrs := []style.Attr{
		style.Width(style.Fill),
		style.Height(resetCardHeight),
		style.Padding(0, 10),
		style.Gap(9),
		style.Radius(8),
		style.Align(style.Center),
		style.BorderWidth(1),
		style.BorderColor(p.BorderSubtle),
		style.Background(settingsGlassControlBg(p, false)),
		p.TransitionAttr,
	}
	if enabled {
		rowAttrs = append(rowAttrs,
			style.Cursor(style.CursorPointer),
			style.Hover(
				style.Background(settingsGlassHoverBg(p)),
				style.BorderColor(settingsGlassHoverBorder(p)),
			),
		)
	}
	row := ui.ButtonBase().Key(card.ID).Label(title+" · "+expiry).Disabled(!enabled).Style(rowAttrs...)
	row.Children(func() {
		ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(2)).Children(func() {
			ui.Text(title).Style(style.FontSize(12.5), style.FontWeight(560), style.TextColor(p.Text), style.SingleLine(true), style.Ellipsis("…"))
			ui.Text(expiry).Style(style.FontSize(11), style.FontFeatures("tnum"), style.TextColor(p.TextMuted), style.SingleLine(true), style.Ellipsis("…"))
			if card.GrantedAt > 0 {
				ui.Text(s.quotaResetCardGranted(card)).Style(style.FontSize(10.5), style.FontFeatures("tnum"), style.TextColor(p.TextSubtle), style.SingleLine(true), style.Ellipsis("…"))
			}
		})
		if enabled {
			ui.Icon(kubai.ChevronRight()).Style(style.FontSize(14), style.TextColor(p.Accent), style.NoShrink(true))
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
		ui.Text(s.tr(status)).Style(style.FontSize(11), style.TextColor(p.TextSubtle), style.SingleLine(true), style.NoShrink(true))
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
