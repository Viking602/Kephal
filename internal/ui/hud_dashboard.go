package ui

import (
	"fmt"
	"math"
	"sort"
	"strings"
	"time"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	"kephal/internal/app"
	"kephal/internal/domain"
	agent "kephal/internal/runtime"
	"kephal/internal/ui/kubai"
)

// ============================================================================
// 5. Settings → Usage & Stats: Horizontal Quota Deck + Reset Schedule + Telemetry Bento
// ============================================================================

func animatedFluidFuelBar(c *ui.Context, key string, height, pct float32, enterAt time.Time, delay time.Duration, fillCol, trackCol ui.Color, reduceMotion bool) ui.Element {
	if pct < 0 {
		pct = 0
	}
	if pct > 100 {
		pct = 100
	}
	el := ui.Box(c.Key(key)).FillWidth().Height(height)
	reduceMotion = reduceMotion || c.Preferences().ReduceMotion
	anim := hudBarAnim
	restoring := pct == 100 && !reduceMotion
	if restoring {
		anim = ui.Animation{Duration: 560 * time.Millisecond, Ease: ui.CubicBezier(0.22, 0.78, 0.26, 1)}
	}
	shown := pct
	if reduceMotion {
		el.Jump("bar", pct)
	} else {
		shown = el.AnimateTo("bar", pct, anim)
	}
	const enterDur = 420 * time.Millisecond
	el.Draw(func(pt *ui.Painter, r ui.Rect) {
		val := shown
		glintAlpha := float32(0)
		if !reduceMotion && !enterAt.IsZero() {
			elapsed := pt.Now().Sub(enterAt) - delay
			if elapsed < enterDur {
				t := float64(0)
				if elapsed > 0 {
					t = float64(elapsed) / float64(enterDur)
				}
				inv := 1.0 - t
				eased := 1.0 - inv*inv*inv
				val = shown * float32(eased)
				// Soft specular leading sheen that rises quickly and fades cleanly to 0 at rest.
				glintAlpha = float32(math.Sin(t*math.Pi)) * 0.48
				pt.AnimationFrameRate(60)
			}
		}
		if restoring && shown < 100 {
			glintAlpha = max(glintAlpha, min(0.38, (100-shown)*0.028))
		}
		rad := r.H / 2
		pt.Fill(r, trackCol, rad)
		if val > 0.2 {
			w := min(r.W, max(r.H, r.W*(val/100)))
			fillR := ui.Rect{X: r.X, Y: r.Y, W: w, H: r.H}
			pt.Fill(fillR, fillCol, rad)
			if glintAlpha > 0.02 && w > r.H*2 {
				glintW := min(w*0.35, float32(44))
				pt.FillGradient(ui.Rect{X: r.X + w - glintW, Y: r.Y, W: glintW, H: r.H}, ui.LinearGradient{
					Angle: 90,
					Stops: []ui.GradientStop{
						{Color: ui.RGBA(255, 255, 255, 0), At: 0},
						{Color: ui.RGBA(255, 255, 255, glintAlpha), At: 0.72},
						{Color: ui.RGBA(255, 255, 255, 0), At: 1},
					},
				}, rad)
			}
		}
	})
	return el
}

func agentBrandHue(p palette, rt string) ui.Color {
	switch strings.ToLower(strings.TrimSpace(rt)) {
	case "codex":
		return ui.Hex("#10B981")
	case "claude":
		return ui.Hex("#EA580C")
	case "agy":
		return p.Accent
	case "pi":
		return ui.Hex("#A855F7")
	case "dim":
		return ui.Hex("#22C55E")
	default:
		return p.TextMuted
	}
}

func (s *desktop) settingsQuotaDashboard(c *ui.Context, p palette, narrow bool) {
	allItems := s.collectQuotaOverviews(p)
	balances := s.collectProviderBalances()
	providerErrors := s.collectCustomProviderQuotaErrors()
	now := c.Now()
	reduceMotion := s.reduceMotion(c)
	if !s.quotaCockpitOpen {
		s.quotaCockpitOpen = true
		s.quotaCockpitEntered = now
	}

	hasQuotaRT := make(map[string]bool, len(allItems))
	for _, it := range allItems {
		hasQuotaRT[it.Runtime] = true
	}

	// Collect signed-in subscription runtimes that do not yet have bucket metrics
	// (e.g. Claude Code before rate_limit_event, Dim before manual refresh, or Codex/AGY before initial poll).
	// Runtimes without SubscriptionQuota (like Pi) and signed-out / non-subscription entries are excluded.
	type connectedNoQuota struct {
		rt           string
		endpoint     string
		plan         string
		note         string
		credits      string
		resetCredits int
		unlimited    bool
		models       int
	}
	var connectedAgents []connectedNoQuota
	for _, rtDesc := range domain.RegisteredRuntimes() {
		rt := rtDesc.ID
		if hasQuotaRT[rt] {
			continue
		}
		info, ok := s.probes[rt]
		if !ok || !runtimeHasActiveSubscriptionQuota(rt, info) {
			continue
		}
		ep := ""
		plan := ""
		if info.Account != nil {
			ep = strings.TrimSpace(info.Account.Endpoint)
			plan = strings.TrimSpace(info.Account.Plan)
			if plan == "" {
				plan = s.authMethodDisplay(rt, info.Account.AuthMethod)
			}
		}
		note := ""
		var credits string
		var resetCredits int
		var unlimited bool
		if info.Quota != nil {
			note = info.Quota.Note
			credits = info.Quota.Credits
			resetCredits = info.Quota.ResetCredits
			unlimited = info.Quota.Unlimited
		}
		if note == "" {
			if domain.RuntimeSupportsManualQuotaRefresh(rt) {
				note = "Syncs on startup & during runs"
			} else if info.Account != nil && info.Account.LoggedIn && domain.RuntimeSupportsPeriodicQuotaPoll(rt) &&
				(rt != "codex" || info.Account.AuthMethod == "chatgpt") {
				note = "No live quota reported yet."
			}
		}
		connectedAgents = append(connectedAgents, connectedNoQuota{
			rt:           rt,
			endpoint:     ep,
			plan:         plan,
			note:         note,
			credits:      credits,
			resetCredits: resetCredits,
			unlimited:    unlimited,
			models:       len(info.Models),
		})
	}

	// Determine whether both built-in subscriptions and custom model providers are present
	// so the source filter only appears when it actually adds value.
	hasBuiltin := len(connectedAgents) > 0
	hasCustom := len(providerErrors) > 0 || len(balances) > 0
	for _, it := range allItems {
		if it.IsCustomProvider {
			hasCustom = true
		} else {
			hasBuiltin = true
		}
	}
	if !(hasBuiltin && hasCustom) {
		s.usageQuotaSource = 0
	}

	// Apply active source filter (0 = all, 1 = built-in subscriptions, 2 = custom providers).
	items := make([]providerQuotaOverview, 0, len(allItems))
	for _, it := range allItems {
		if s.usageQuotaSource == 1 && it.IsCustomProvider {
			continue
		}
		if s.usageQuotaSource == 2 && !it.IsCustomProvider {
			continue
		}
		items = append(items, it)
	}
	customProviders := connectedAgents
	if s.usageQuotaSource == 2 {
		customProviders = nil
	}
	shownErrors := providerErrors
	if s.usageQuotaSource == 1 {
		shownErrors = nil
	}
	shownBalances := balances
	if s.usageQuotaSource == 1 {
		shownBalances = nil
	}

	dashHost := ui.Column(c.Key("quota-dashboard-host")).FillWidth().Gap(12)
	dashHost.Children(func() {
		totalAny := len(allItems) + len(connectedAgents) + len(providerErrors) + len(balances)
		if totalAny == 0 {
			emptyCard := ui.Column(c.Key("quota-dashboard-empty")).FillWidth().Radius(14).Clip().
				Material(settingsGlassCardMaterial(p)).Border(1, settingsGlassCardBorder(p)).
				Shadow(0, 2, 10, 0, settingsGlassCardShadow(p))
			emptyCard.Children(func() {
				ui.Row(c).FillWidth().Padding(16, 18).Gap(12).AlignItems(ui.Center).Children(func() {
					ui.Icon(c, kubai.Gauge()).FontSize(18).TextColor(p.IconMuted).Shrink(0)
					ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
						ui.Text(c, s.tr("Quota overview")).FontSize(13.5).FontWeight(600).TextColor(p.Text)
						sub := s.tr("No live quota reported yet.")
						if s.probing || s.providerQuotasLoading {
							sub = s.queryingQuotaLabel()
						}
						ui.Text(c, sub).FontSize(12).TextColor(p.TextMuted)
					})
					settingsGlassButton(c, p, "usage-refresh-quota", s.tr("Refresh quota"), kubai.RefreshCw(), true, s.probing || s.providerQuotasLoading, false, func() {
						s.probeForceQuota()
						s.loadUsageStats()
					})
				})
				s.quotaQueryShimmerBarOn(c, emptyCard, p, "usage-empty-shimmer", s.probing || s.providerQuotasLoading, reduceMotion, 0, 0)
			})
			return
		}

		rtEnterAt := make(map[string]time.Time, len(allItems))
		rtRevProg := make(map[string]float32, len(allItems))
		for _, it := range allItems {
			ea, rp := s.trackQuotaReveal(c, dashHost, "dash-rev-"+it.Runtime, len(it.Buckets) > 0, s.isProbingRuntime(it.Runtime), reduceMotion, s.quotaCockpitEntered)
			rtEnterAt[it.Runtime] = ea
			rtRevProg[it.Runtime] = rp
		}
		for _, cp := range connectedAgents {
			// Seed tracker with hasBuckets=false so transitioning to items later triggers a smooth arrival sweep.
			s.trackQuotaReveal(c, dashHost, "dash-rev-"+cp.rt, false, s.isProbingRuntime(cp.rt), reduceMotion, s.quotaCockpitEntered)
		}

		totalCards := len(items) + len(customProviders) + len(shownErrors)
		totalAllCards := len(allItems) + len(connectedAgents) + len(providerErrors)
		showSourceFilter := hasBuiltin && hasCustom
		showLayoutToggle := p.Nebula && totalAllCards >= 3

		// Compact Quota Section Toolbar (source filter + density toggle for multi-provider setups)
		if showSourceFilter || showLayoutToggle {
			lowCount := 0
			for _, it := range allItems {
				if it.MinRem <= 20 {
					lowCount++
				}
			}
			bar := ui.Row(c.Key("quota-deck-toolbar")).FillWidth().AlignItems(ui.Center).Justify(ui.SpaceBetween).Gap(10).Wrap()
			bar.Children(func() {
				ui.Row(c).AlignItems(ui.Center).Gap(8).Children(func() {
					ui.Text(c, s.tr("Quota overview")).FontSize(14.5).FontWeight(640).TextColor(p.Text).SingleLine()
					countLbl := fmt.Sprintf("%d", totalAllCards)
					if len(balances) > 0 {
						if s.isZH() {
							countLbl = fmt.Sprintf("%d 项配额 · %d 项余额", totalAllCards, len(balances))
						} else {
							countLbl = fmt.Sprintf("%d quotas · %d balances", totalAllCards, len(balances))
						}
					}
					ui.Row(c).Height(21).Padding(0, 8).Radius(999).AlignItems(ui.Center).
						Background(settingsGlassTint(p, 0.44, 0.34)).Border(1, p.BorderSubtle).Children(func() {
						ui.Text(c, countLbl).FontSize(10.5).FontWeight(540).FontFeatures("tnum").TextColor(p.TextMuted).SingleLine()
					})
					if lowCount > 0 {
						lowLbl := fmt.Sprintf("%d %s", lowCount, s.tr("low"))
						if s.isZH() {
							lowLbl = fmt.Sprintf("%d 项偏低", lowCount)
						}
						ui.Row(c).Height(21).Padding(0, 8).Gap(5).Radius(999).AlignItems(ui.Center).
							Background(p.WarningSurface).Border(1, p.Warning.Alpha(0.28)).Children(func() {
							ui.Box(c).Size(5.5, 5.5).Radius(3).Background(p.Warning).Shrink(0)
							ui.Text(c, lowLbl).FontSize(10.5).FontWeight(580).FontFeatures("tnum").TextColor(p.Warning).SingleLine()
						})
					}
				})

				ui.Row(c).AlignItems(ui.Center).Gap(8).Wrap().Children(func() {
					if showSourceFilter {
						src := s.usageQuotaSource
						srcTrack := glassSegmented(c, p, "usage-quota-source", &src, []string{
							s.tr("All"),
							s.tr("Subscriptions"),
							s.tr("Model providers"),
						})
						if srcTrack.Changed() {
							s.usageQuotaSource = src
						}
					}
					if showLayoutToggle {
						lay := s.usageQuotaLayout
						layTrack := glassSegmentedChoices(c, p, "usage-quota-layout", &lay, []glassChoice{
							{id: "gauges", label: s.tr("Gauges"), icon: kubai.Gauge()},
							{id: "compact", label: s.tr("Compact"), icon: kubai.AlignLeft()},
						})
						if layTrack.Changed() {
							s.usageQuotaLayout = lay
						}
					}
				})
			})
		}

		renderProviderBadge := func(item providerQuotaOverview, size float32) {
			if item.IsCustomProvider {
				s.mpBrandTileNamed(c, p, item.LogoSlug, item.Name, size, "")
				return
			}
			agentTileBadge(c, item.Runtime, p.Dark, size, false)
		}

		if p.Nebula && totalCards > 0 && s.usageQuotaLayout == 1 {
			// Compact Multi-Provider Matrix: displays 4-12+ providers cleanly in one unified Liquid Glass panel.
			trackCol := p.Border.Alpha(0.40)
			if p.Dark {
				trackCol = p.BorderStrong.Alpha(0.42)
			}
			ui.Column(c.Key("quota-compact-matrix")).FillWidth().Radius(14).Clip().
				Material(settingsGlassCardMaterial(p)).Border(1, settingsGlassCardBorder(p)).
				Shadow(0, 2, 10, 0, settingsGlassCardShadow(p)).Children(func() {
				rowIdx := 0
				for idx, it := range items {
					if rowIdx > 0 {
						ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)
					}
					rowIdx++
					item := it
					stagger := time.Duration(idx) * 30 * time.Millisecond
					enterAt := rtEnterAt[item.Runtime]
					groups := groupQuotaBuckets(item.Buckets)
					multiGroup := len(groups) > 1
					activeGroupIdx := 0
					activeGroupName := ""
					shownBuckets := item.PrimaryBuckets
					cardStatusText := item.StatusText
					cardStatusFg := item.StatusFg
					if multiGroup {
						if s.quotaCardGroupIdx != nil {
							activeGroupIdx = s.quotaCardGroupIdx[item.Runtime]
						}
						activeGroupIdx = ((activeGroupIdx % len(groups)) + len(groups)) % len(groups)
						grp := groups[activeGroupIdx]
						activeGroupName = grp.Name
						shownBuckets = grp.Buckets
						cardStatusText, cardStatusFg, _ = s.quotaStatusForBuckets(p, grp.Buckets, item.QuotaNote)
					} else if len(shownBuckets) == 0 {
						shownBuckets = item.Buckets
					}

					rowEl := ui.Row(c.Key("quota-compact-row-"+item.Runtime)).FillWidth().Padding(11, 15).Gap(14).
						AlignItems(ui.Center).Transition(p.Transition)
					if narrow {
						rowEl.Column().AlignItems(ui.Stretch).Gap(10)
					}
					if rowEl.Hovered() {
						s.hoveredQuotaRT = item.Runtime
						rowEl.Background(settingsGlassHoverBg(p))
					}
					rowEl.Children(func() {
						// Left: Brand identity + Plan + optional group cycle pill
						leftCol := ui.Column(c).Gap(4).MinWidth(0)
						if !narrow {
							leftCol.Width(176).Shrink(0)
						} else {
							leftCol.FillWidth()
						}
						leftCol.Children(func() {
							ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Children(func() {
								renderProviderBadge(item, 22)
								ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
									ui.Text(c, item.Name).FontSize(13).FontWeight(640).TextColor(p.Text).SingleLine().Ellipsis("…")
									sub := item.Plan
									if sub == "" {
										sub = item.Email
									}
									if sub != "" {
										ui.Text(c, sub).FontSize(10.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
									}
								})
								if narrow {
									nebulaStatusPill(c, cardStatusText, cardStatusFg)
								}
							})
							if multiGroup {
								grpLabel := s.tr(activeGroupName)
								if grpLabel == "" {
									grpLabel = s.tr("Default")
								}
								nextIdx := (activeGroupIdx + 1) % len(groups)
								grpBtn := ui.ButtonBase(c.Key("quota-compact-grp-"+item.Runtime)).
									Label(s.tr("Switch quota group")+" "+item.Name).
									Height(20).Padding(0, 7).Gap(4).Radius(999).AlignItems(ui.Center).
									Background(settingsGlassTint(p, 0.46, 0.34)).Border(1, p.BorderSubtle).
									Cursor(ui.CursorPointer).Transition(p.Transition)
								if grpBtn.Hovered() {
									grpBtn.Background(p.Accent.Alpha(0.12)).BorderColor(p.Accent.Alpha(0.32))
								}
								grpBtn.Children(func() {
									ui.Text(c, fmt.Sprintf("%s %d/%d", grpLabel, activeGroupIdx+1, len(groups))).
										FontSize(10).FontWeight(560).FontFeatures("tnum").TextColor(p.TextMuted).SingleLine().Ellipsis("…")
									ui.Icon(c, kubai.ChevronRight()).FontSize(10).TextColor(p.TextSubtle).Shrink(0)
								}).OnClick(func() {
									if s.quotaCardGroupIdx == nil {
										s.quotaCardGroupIdx = make(map[string]int)
									}
									s.quotaCardGroupIdx[item.Runtime] = nextIdx
								})
							}
						})

						// Middle: All windows side-by-side with crisp micro fuel bars & reset times
						bucketsWrap := ui.Row(c).Grow(1).MinWidth(0).Gap(10).AlignItems(ui.Center)
						if narrow || len(shownBuckets) > 3 {
							bucketsWrap.Wrap()
						}
						bucketsWrap.Children(func() {
							for bi, b := range shownBuckets {
								rem := quotaRemainingPct(b)
								barCol := hudHealthColor(p, rem)
								winLbl := s.formatBucketWindowLabel(b)
								resetStr := s.formatResetCountdown(b.ResetsAt, now)
								cell := ui.Column(c.Key(fmt.Sprintf("cmp-b-%s-%d", item.Runtime, bi))).
									Grow(1).Basis(0).MinWidth(112).Padding(7, 10).Gap(4).Radius(9).
									Background(settingsGlassTint(p, 0.34, 0.28)).Border(1, p.BorderSubtle)
								cell.Children(func() {
									ui.Row(c).FillWidth().AlignItems(ui.Center).Justify(ui.SpaceBetween).Gap(6).Children(func() {
										ui.Text(c, winLbl).FontSize(11).FontWeight(560).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MinWidth(0)
										ui.Text(c, fmt.Sprintf("%.0f%%", math.Round(rem))).Font(p.CodeFont).FontFeatures("tnum").
											FontSize(11.5).FontWeight(680).TextColor(barCol).SingleLine().Shrink(0)
									})
									animatedFluidFuelBar(c, fmt.Sprintf("cmp-bar-%s-%d", item.Runtime, bi), 4.5, float32(rem), enterAt, stagger+time.Duration(bi)*25*time.Millisecond, barCol, trackCol, reduceMotion)
									if resetStr != "" {
										ui.Text(c, resetStr).FontSize(10).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
									}
								})
							}
						})

						// Right: Status pill + optional credits badge (fixed width keeps all bar edges aligned)
						if !narrow {
							ui.Column(c).Width(100).AlignItems(ui.End).Gap(4).Shrink(0).Children(func() {
								nebulaStatusPill(c, cardStatusText, cardStatusFg)
								if item.Credits != "" {
									ui.Text(c, item.Credits).Font(p.CodeFont).FontFeatures("tnum").FontSize(10).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
								} else if item.ResetCredits > 0 {
									rcTxt := fmt.Sprintf("%d resets", item.ResetCredits)
									if s.isZH() {
										rcTxt = fmt.Sprintf("可用 %d 次", item.ResetCredits)
									}
									ui.Text(c, rcTxt).FontSize(10).FontFeatures("tnum").TextColor(p.Accent).SingleLine()
								}
							})
						}
					})
				}

				for _, errItem := range shownErrors {
					if rowIdx > 0 {
						ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)
					}
					rowIdx++
					ei := errItem
					ui.Row(c.Key("quota-compact-err-"+ei.ProviderID)).FillWidth().Padding(10, 15).Gap(10).AlignItems(ui.Center).Children(func() {
						s.mpBrandTileNamed(c, p, ei.ProviderID, ei.ProviderName, 22, "")
						ui.Text(c, ei.ProviderName).FontSize(13).FontWeight(620).TextColor(p.Text).SingleLine()
						if ei.Plan != "" {
							ui.Text(c, ei.Plan).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
						}
						ui.Text(c, s.tr(ei.Error)).FontSize(11.5).TextColor(p.Warning).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
						settingsGlassButton(c, p, "quota-cmp-err-cfg-"+ei.ProviderID, s.tr("Configure"), kubai.SlidersHorizontal(), true, false, false, func() {
							s.selectModelProvider(ei.ProviderID)
							s.openSettings(10, "")
						})
					})
				}

				for _, cp := range customProviders {
					if rowIdx > 0 {
						ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)
					}
					rowIdx++
					prov := cp
					probingRT := s.isProbingRuntime(prov.rt)
					manualRefresh := domain.RuntimeSupportsManualQuotaRefresh(prov.rt)
					ui.Row(c.Key("quota-compact-custom-"+prov.rt)).FillWidth().Padding(10, 15).Gap(10).AlignItems(ui.Center).Children(func() {
						agentTileBadge(c, prov.rt, p.Dark, 22, false)
						ui.Text(c, runtimeName(prov.rt)).FontSize(13).FontWeight(620).TextColor(p.Text).SingleLine()
						sub := prov.plan
						if probingRT {
							sub = s.queryingQuotaLabel()
						} else if sub == "" {
							sub = s.tr("Connected · No quota buckets")
						}
						ui.Text(c, sub).FontSize(11.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
						if manualRefresh {
							settingsGlassButton(c, p, "quota-cmp-check-"+prov.rt, s.tr("Check quota"), kubai.RefreshCw(), true, probingRT, false, func() {
								s.probeManualQuota(prov.rt)
							})
						}
						settingsGlassButton(c, p, "quota-cmp-cfg-"+prov.rt, s.tr("Configure"), kubai.SlidersHorizontal(), true, false, false, func() {
							s.openSettings(1, prov.rt)
						})
					})
				}
			})
		} else if p.Nebula && totalCards > 0 {
			// Uniform equal-width grid of subscription & provider quota cockpit cards
			// (3 cols desktop, 2 cols for 2 or 4 items, 1 col narrow).
			trackCol := p.Border.Alpha(0.40)
			if p.Dark {
				trackCol = p.BorderStrong.Alpha(0.42)
			}
			cols := min(totalCards, 3)
			if narrow || totalCards <= 1 {
				cols = 1
			} else if totalCards == 4 {
				cols = 2
			}
			denseGrid := totalCards >= 4 && cols >= 3
			cardRenderers := make([]func(bool), 0, totalCards)

			for idx, it := range items {
				cardIdx := idx
				item := it
				cardRenderers = append(cardRenderers, func(fullWidth bool) {
					stagger := time.Duration(cardIdx) * 45 * time.Millisecond
					enterAt := rtEnterAt[item.Runtime]
					revProg := rtRevProg[item.Runtime]
					probingRT := s.isProbingRuntime(item.Runtime)

					groups := groupQuotaBuckets(item.Buckets)
					multiGroup := len(groups) > 1
					activeGroupIdx := 0
					activeGroupName := ""
					shownBuckets := item.PrimaryBuckets
					cardStatusText := item.StatusText
					cardStatusFg := item.StatusFg
					if multiGroup {
						if s.quotaCardGroupIdx != nil {
							activeGroupIdx = s.quotaCardGroupIdx[item.Runtime]
						}
						activeGroupIdx = ((activeGroupIdx % len(groups)) + len(groups)) % len(groups)
						grp := groups[activeGroupIdx]
						activeGroupName = grp.Name
						shownBuckets = grp.Buckets
						cardStatusText, cardStatusFg, _ = s.quotaStatusForBuckets(p, grp.Buckets, item.QuotaNote)
					} else if len(shownBuckets) == 0 {
						shownBuckets = item.Buckets
					}
					anyGroupHasReset := false
					if multiGroup {
						for _, g := range groups {
							for bi, gb := range g.Buckets {
								if bi >= 3 {
									break
								}
								if s.formatResetCountdown(gb.ResetsAt, now) != "" {
									anyGroupHasReset = true
									break
								}
							}
							if anyGroupHasReset {
								break
							}
						}
					}

					var card ui.Element
					if multiGroup {
						card = ui.ButtonBase(c.Key("quota-cockpit-card-" + item.Runtime)).
							Label(s.tr("Switch quota group") + " " + item.Name).
							Column().AlignItems(ui.Stretch).Justify(ui.Start).Cursor(ui.CursorPointer)
					} else {
						card = ui.Column(c.Key("quota-cockpit-card-" + item.Runtime))
					}
					cardPadV, cardPadH := float32(14), float32(16)
					if denseGrid {
						cardPadV, cardPadH = 12, 14
					}
					card.Padding(cardPadV, cardPadH).Gap(11).Radius(14).Clip().
						Material(settingsGlassCardMaterial(p)).Border(1, settingsGlassCardBorder(p)).
						Shadow(0, 2, 10, 0, settingsGlassCardShadow(p)).
						Transition(s.withEnterMotion(p.Transition, reduceMotion, ui.Motion{Opacity: 0, Scale: 0.975, Y: 6}))
					if !fullWidth {
						card.Grow(1).Basis(0).MinWidth(0)
					} else {
						card.FillWidth()
					}
					if revProg < 0.999 {
						card.Opacity(0.22+0.78*revProg).Translate(0, (1-revProg)*8)
					}
					cardHovered := card.Hovered()
					if cardHovered {
						s.hoveredQuotaRT = item.Runtime
						if multiGroup {
							card.BorderColor(p.Accent.Alpha(0.56)).Shadow(0, 4, 16, 0, p.Accent.Alpha(0.12))
						} else {
							card.BorderColor(p.Accent.Alpha(0.50)).Shadow(0, 4, 16, 0, p.Accent.Alpha(0.10))
						}
					}
					card.Children(func() {
						hdrCol := ui.Column(c.Key("neb-hdr-" + item.Runtime)).FillWidth()
						hdrCol.Children(func() {
							ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Children(func() {
								renderProviderBadge(item, 22)
								ui.Text(c, item.Name).FontSize(13.5).FontWeight(650).TextColor(p.Text).SingleLine()
								sub := item.Plan
								if sub == "" {
									sub = item.Email
								}
								if sub != "" {
									ui.Text(c, sub).FontSize(11).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
								} else {
									ui.Spacer(c)
								}
								nebulaStatusPill(c, cardStatusText, cardStatusFg)
							})
							s.quotaQueryShimmerBarOn(c, hdrCol, p, "neb-card-shimmer-"+item.Runtime, probingRT, reduceMotion, 8, 0)
						})

						if len(shownBuckets) >= 4 {
							// 4+ ungrouped buckets: 2-column horizontal fuel-bar tiles so nothing is truncated.
							ui.Column(c).FillWidth().Grow(1).Gap(7).Padding(2, 0).Children(func() {
								for start := 0; start < len(shownBuckets); start += 2 {
									ui.Row(c).FillWidth().Gap(7).AlignItems(ui.Stretch).Children(func() {
										for col := 0; col < 2; col++ {
											bi := start + col
											if bi >= len(shownBuckets) {
												ui.Box(c).Grow(1).Basis(0)
												continue
											}
											b := shownBuckets[bi]
											rem := quotaRemainingPct(b)
											barCol := hudHealthColor(p, rem)
											winLbl := s.formatBucketWindowLabel(b)
											resetStr := s.formatResetCountdown(b.ResetsAt, now)
											ui.Column(c).Grow(1).Basis(0).MinWidth(0).Padding(7, 9).Gap(4).Radius(9).
												Background(settingsGlassTint(p, 0.34, 0.28)).Border(1, p.BorderSubtle).Children(func() {
												ui.Row(c).FillWidth().AlignItems(ui.Center).Justify(ui.SpaceBetween).Gap(4).Children(func() {
													ui.Text(c, winLbl).FontSize(10.5).FontWeight(560).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MinWidth(0)
													ui.Text(c, fmt.Sprintf("%.0f%%", math.Round(rem))).Font(p.CodeFont).FontFeatures("tnum").
														FontSize(11).FontWeight(660).TextColor(barCol).SingleLine().Shrink(0)
												})
												animatedFluidFuelBar(c, fmt.Sprintf("neb-bar-%s-%d", item.Runtime, bi), 4.5, float32(rem), enterAt, stagger+time.Duration(bi)*30*time.Millisecond, barCol, trackCol, reduceMotion)
												if resetStr != "" {
													ui.Text(c, resetStr).FontSize(9.5).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
												}
											})
										}
									})
								}
							})
						} else {
							// 1-2 dials (96px / 84px dense) OR 3 dials side-by-side (e.g. OpenCode Go 5h/7d/30d).
							isTriple := len(shownBuckets) == 3
							dialSize := float32(96)
							dialStroke := float32(7)
							pctFont := float32(19)
							winFont := float32(10.5)
							dialGap := float32(10)
							switch {
							case isTriple && cols >= 3:
								dialSize, dialStroke, pctFont, winFont, dialGap = 74, 5.8, 15.5, 9.5, 6
							case isTriple:
								dialSize, dialStroke, pctFont, winFont, dialGap = 80, 6.2, 16.5, 10, 8
							case denseGrid:
								dialSize, dialStroke, pctFont, winFont, dialGap = 84, 6.4, 17, 10, 8
							}

							ui.Row(c).FillWidth().Grow(1).Justify(ui.SpaceEvenly).AlignItems(ui.Center).Gap(dialGap).Padding(4, 0).Children(func() {
								for bi, b := range shownBuckets {
									rem := quotaRemainingPct(b)
									dialCol := hudHealthColor(p, rem)
									winLbl := s.formatBucketWindowLabel(b)
									resetStr := s.formatResetCountdown(b.ResetsAt, now)
									dialDelay := time.Duration(bi) * 35 * time.Millisecond
									if !enterAt.IsZero() && now.Sub(enterAt) < 900*time.Millisecond {
										dialDelay = stagger + time.Duration(bi)*40*time.Millisecond
									}
									colGap := float32(8)
									if isTriple {
										colGap = 5
									}
									dialColWrap := ui.Column(c).AlignItems(ui.Center).Gap(colGap)
									dialColWrap.Children(func() {
										cockpitArcGaugeWithMotion(c, fmt.Sprintf("neb-dial-%s-%d", item.Runtime, bi), dialSize, dialStroke, float32(rem), enterAt, dialDelay, dialCol, trackCol, reduceMotion, func() {
											ui.Column(c).AlignItems(ui.Center).Gap(1).Children(func() {
												applyNumericContentTransition(
													ui.Text(c.Key(fmt.Sprintf("neb-dial-pct-%s-%d", item.Runtime, bi)), fmt.Sprintf("%.0f%%", math.Round(rem))).FontSize(pctFont).FontWeight(700).
														FontFeatures("tnum").TextColor(p.Text).SingleLine(),
													reduceMotion, s.themeWave.active,
												)
												applySummaryTextTransition(
													ui.Text(c.Key(fmt.Sprintf("neb-dial-win-%s-%d", item.Runtime, bi)), winLbl).FontSize(winFont).TextColor(p.TextSubtle).SingleLine(),
													reduceMotion, s.themeWave.active,
												)
											})
										})
										if isTriple {
											// Compact two-tier reset readout under 3-up dials so 5h/7d/30d never clip.
											etaShort := s.formatResetEtaShort(b.ResetsAt, now)
											dateShort := s.formatCompactResetLabel(b.ResetsAt, now)
											if etaShort != "" || dateShort != "" {
												ui.Column(c).AlignItems(ui.Center).Gap(1).Children(func() {
													if dateShort != "" {
														ui.Text(c, dateShort).FontSize(10).FontFeatures("tnum").TextColor(p.TextMuted).SingleLine()
													}
													if etaShort != "" && etaShort != dateShort {
														ui.Text(c, etaShort).FontSize(9.5).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine()
													}
												})
											} else if anyGroupHasReset {
												ui.Box(c).Height(26)
											}
										} else if resetStr != "" {
											ui.Text(c, resetStr).FontSize(10.5).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Ellipsis("…").MaxWidth(148)
										} else if anyGroupHasReset {
											ui.Box(c).Height(15)
										}
									})
									if isTriple && resetStr != "" {
										overlay.Tooltip(c, dialColWrap, winLbl+" · "+resetStr, overlay.TooltipProps{})
									}
								}
							})
						}
						if multiGroup || item.Credits != "" || item.ResetCredits > 0 {
							ui.Row(c).FillWidth().Justify(ui.Center).AlignItems(ui.Center).Gap(6).Wrap().Children(func() {
								if multiGroup {
									grpLabel := s.tr(activeGroupName)
									if grpLabel == "" {
										grpLabel = s.tr("Default")
									}
									pillBg := settingsGlassTint(p, 0.46, 0.34)
									pillBorder := settingsGlassCardBorder(p)
									lblCol := p.TextMuted
									metaCol := p.TextSubtle
									iconCol := p.TextSubtle
									if cardHovered {
										pillBg = p.Accent.Alpha(0.12)
										pillBorder = p.Accent.Alpha(0.32)
										lblCol = p.Accent
										metaCol = p.Accent
										iconCol = p.Accent
									}
									ui.Row(c.Key("quota-group-pill-"+item.Runtime)).Height(22).Padding(0, 9).Gap(6).Radius(999).
										AlignItems(ui.Center).MaxWidth(280).
										Background(pillBg).Border(1, pillBorder).Transition(p.Transition).Children(func() {
										applySummaryTextTransition(
											ui.Text(c.Key("quota-grp-lbl-"+item.Runtime), grpLabel).FontSize(10.5).FontWeight(580).TextColor(lblCol).SingleLine().Ellipsis("…").MinWidth(0),
											reduceMotion, s.themeWave.active,
										)
										const (
											dotActiveW   = float32(12)
											dotInactiveW = float32(4)
											dotGap       = float32(3)
											dotH         = float32(4)
										)
										totalDotsW := dotActiveW + float32(len(groups)-1)*(dotInactiveW+dotGap)
										dotsBox := ui.Box(c.Key("quota-group-dots-" + item.Runtime)).Width(totalDotsW).Height(dotH).Shrink(0)
										dotAnim := ui.Animation{Duration: hudDotAnimDur, Ease: motion.SoftEase}
										dotWidths := make([]float32, len(groups))
										dotActives := make([]float32, len(groups))
										dotsInFlight := false
										for gi := 0; gi < len(groups); gi++ {
											tw, ta := dotInactiveW, float32(0)
											if gi == activeGroupIdx {
												tw, ta = dotActiveW, 1
											}
											wKey := fmt.Sprintf("dw-%d", gi)
											aKey := fmt.Sprintf("da-%d", gi)
											if reduceMotion || s.themeWave.active {
												dotWidths[gi] = dotsBox.Jump(wKey, tw)
												dotActives[gi] = dotsBox.Jump(aKey, ta)
											} else {
												dotWidths[gi] = dotsBox.AnimateTo(wKey, tw, dotAnim)
												dotActives[gi] = dotsBox.AnimateTo(aKey, ta, dotAnim)
												if !dotsBox.Settled(wKey) || !dotsBox.Settled(aKey) {
													dotsInFlight = true
												}
											}
										}
										emitHUDContinuity("quota-group-dots-"+item.Runtime, hudContinuitySnapshot{
											Value:        float32(activeGroupIdx),
											Target:       float32(activeGroupIdx),
											Values:       dotWidths,
											InFlight:     dotsInFlight,
											ReduceMotion: reduceMotion,
										})
										inactiveDotCol := p.TextSubtle.Alpha(0.35)
										activeDotCol := p.Accent
										dotsBox.Draw(func(pt *ui.Painter, r ui.Rect) {
											var sumW float32
											for _, w := range dotWidths {
												sumW += max(float32(0), w)
											}
											availW := max(float32(0), r.W-float32(max(0, len(dotWidths)-1))*dotGap)
											scale := float32(1)
											if sumW > 0.1 {
												scale = availW / sumW
											}
											x := r.X
											for gi := range dotWidths {
												w := max(float32(1), dotWidths[gi]*scale)
												col := inactiveDotCol.Mix(activeDotCol, clamp01(dotActives[gi]))
												pt.Fill(ui.Rect{X: x, Y: r.Y, W: w, H: r.H}, col, r.H/2)
												x += w + dotGap
											}
										})
										applyNumericContentTransition(
											ui.Text(c.Key("quota-grp-idx-"+item.Runtime), fmt.Sprintf("%d/%d", activeGroupIdx+1, len(groups))).FontSize(10).
												FontFeatures("tnum").TextColor(metaCol).SingleLine().Shrink(0),
											reduceMotion, s.themeWave.active,
										)
										if cardHovered {
											ui.Text(c, s.tr("Click to switch")).FontSize(10).FontWeight(580).
												TextColor(p.Accent).SingleLine().Shrink(0)
										}
										ui.Icon(c, kubai.ChevronRight()).FontSize(11).TextColor(iconCol).Shrink(0)
									})
								}
								if item.Credits != "" {
									ui.Row(c).Height(20).Padding(0, 8).Radius(999).AlignItems(ui.Center).
										Background(settingsGlassTint(p, 0.46, 0.34)).Border(1, settingsGlassCardBorder(p)).Children(func() {
										ui.Text(c, s.formatQuotaCreditsLabel(item.Credits)).FontSize(10.5).FontWeight(560).
											FontFeatures("tnum").TextColor(p.TextMuted).SingleLine()
									})
								}
								if item.ResetCredits > 0 {
									rcTxt := fmt.Sprintf("%d resets", item.ResetCredits)
									if s.isZH() {
										rcTxt = fmt.Sprintf("可用 %d 次", item.ResetCredits)
									}
									ui.Row(c).Height(20).Padding(0, 8).Radius(999).AlignItems(ui.Center).
										Background(p.Accent.Alpha(0.10)).Border(1, p.Accent.Alpha(0.22)).Children(func() {
										ui.Text(c, rcTxt).FontSize(10.5).FontWeight(560).
											FontFeatures("tnum").TextColor(p.Accent).SingleLine()
									})
								}
							})
						}
					})
					if multiGroup {
						nextIdx := (activeGroupIdx + 1) % len(groups)
						card.OnClick(func() {
							if s.quotaCardGroupIdx == nil {
								s.quotaCardGroupIdx = make(map[string]int)
							}
							s.quotaCardGroupIdx[item.Runtime] = nextIdx
						})
					}
				})
			}

			// Custom subscription providers with actionable auth/plan errors (e.g. OpenCode Go 401/403)
			for _, errItem := range shownErrors {
				ei := errItem
				cardRenderers = append(cardRenderers, func(fullWidth bool) {
					card := ui.Column(c.Key("quota-prov-err-"+ei.ProviderID)).Padding(14, 16).Gap(10).Radius(14).Clip().
						Material(settingsGlassCardMaterial(p)).Border(1, settingsGlassCardBorder(p)).
						Shadow(0, 2, 10, 0, settingsGlassCardShadow(p)).
						Transition(s.withEnterMotion(p.Transition, reduceMotion, ui.Motion{Opacity: 0, Scale: 0.975, Y: 6}))
					if !fullWidth {
						card.Grow(1).Basis(0).MinWidth(0)
					} else {
						card.FillWidth()
					}
					card.Children(func() {
						ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Children(func() {
							s.mpBrandTileNamed(c, p, ei.ProviderID, ei.ProviderName, 22, "")
							ui.Text(c, ei.ProviderName).FontSize(13.5).FontWeight(650).TextColor(p.Text).SingleLine()
							if ei.Plan != "" {
								ui.Text(c, ei.Plan).FontSize(11).TextColor(p.TextSubtle).SingleLine().Grow(1).MinWidth(0)
							} else {
								ui.Spacer(c)
							}
							nebulaStatusPill(c, s.tr("Attention"), p.Warning)
						})
						ui.Column(c).FillWidth().Grow(1).Center().Gap(10).Padding(12, 8).Children(func() {
							ui.Icon(c, kubai.CircleAlert()).FontSize(18).TextColor(p.Warning)
							ui.Text(c, s.tr(ei.Error)).FontSize(11.5).LineHeight(1.45).TextColor(p.TextMuted).TextAlign(ui.Center)
							settingsGlassButton(c, p, "quota-err-cfg-"+ei.ProviderID, s.tr("Configure"), kubai.SlidersHorizontal(), true, false, false, func() {
								s.selectModelProvider(ei.ProviderID)
								s.openSettings(10, "")
							}).Label(s.tr("Configure") + " " + ei.ProviderName)
						})
					})
				})
			}

			for _, cp := range customProviders {
				prov := cp
				manualRefresh := domain.RuntimeSupportsManualQuotaRefresh(prov.rt)
				cardRenderers = append(cardRenderers, func(fullWidth bool) {
					probingRT := s.isProbingRuntime(prov.rt)
					card := ui.Column(c.Key("quota-custom-"+prov.rt)).Padding(14, 16).Gap(10).Radius(14).Clip().
						Material(settingsGlassCardMaterial(p)).Border(1, settingsGlassCardBorder(p)).
						Shadow(0, 2, 10, 0, settingsGlassCardShadow(p)).
						Transition(s.withEnterMotion(p.Transition, reduceMotion, ui.Motion{Opacity: 0, Scale: 0.975, Y: 6}))
					if !fullWidth {
						card.Grow(1).Basis(0).MinWidth(0)
					} else {
						card.FillWidth()
					}
					if card.Hovered() {
						card.BorderColor(p.BorderStrong)
					}
					card.Children(func() {
						hdrCol := ui.Column(c.Key("neb-custom-hdr-" + prov.rt)).FillWidth()
						hdrCol.Children(func() {
							ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Children(func() {
								agentTileBadge(c, prov.rt, p.Dark, 22, false)
								ui.Text(c, runtimeName(prov.rt)).FontSize(13.5).FontWeight(650).TextColor(p.Text).SingleLine().Grow(1).MinWidth(0)
								badgeLbl := s.tr("Connected · No quota buckets")
								badgeFg := p.TextSubtle
								badgeBg := settingsGlassTint(p, 0.46, 0.36)
								badgeBd := p.BorderSubtle
								if probingRT {
									badgeLbl = s.queryingShortLabel()
									badgeFg = p.Accent
									badgeBg = p.Accent.Alpha(0.10)
									badgeBd = p.Accent.Alpha(0.24)
								}
								ui.Row(c).Height(19).Padding(0, 8).Gap(4).Radius(999).AlignItems(ui.Center).
									Background(badgeBg).Border(1, badgeBd).Children(func() {
									if probingRT {
										s.quotaSpinnerIcon(c, hdrCol, "neb-custom-badge-spin-"+prov.rt, 10, p.Accent, true, kubai.RefreshCw(), reduceMotion)
									}
									ui.Text(c, badgeLbl).FontSize(10).TextColor(badgeFg).SingleLine()
								})
							})
							s.quotaQueryShimmerBarOn(c, hdrCol, p, "neb-custom-shimmer-"+prov.rt, probingRT, reduceMotion, 8, 0)
						})
						ui.Column(c).FillWidth().Grow(1).Center().Gap(10).Padding(12, 8).Children(func() {
							meta := prov.plan
							switch {
							case probingRT:
								meta = s.queryingQuotaLabel()
							case prov.plan != "" && manualRefresh:
								meta = prov.plan + " · " + s.tr("Quota syncs on startup and randomly as tasks progress.")
							case manualRefresh:
								meta = s.tr("Quota syncs on startup and randomly as tasks progress.")
							case prov.plan != "":
								meta = prov.plan
							case prov.endpoint != "":
								meta = s.tr("Custom endpoint") + " · " + prov.endpoint
							case prov.models > 0:
								meta = fmt.Sprintf("%d %s", prov.models, s.tr("models available"))
							default:
								meta = s.tr("Connected without quota")
							}
							ui.Text(c, meta).FontSize(11.5).LineHeight(1.5).TextColor(p.TextMuted).TextAlign(ui.Center)
							if prov.unlimited || prov.credits != "" || prov.resetCredits > 0 {
								ui.Row(c).FillWidth().Justify(ui.Center).AlignItems(ui.Center).Gap(6).Wrap().Children(func() {
									if prov.unlimited {
										ui.Row(c).Height(20).Padding(0, 8).Radius(999).AlignItems(ui.Center).
											Background(p.SuccessSurface).Children(func() {
											ui.Text(c, s.tr("Unlimited")).FontSize(10.5).FontWeight(560).TextColor(p.Success).SingleLine()
										})
									} else if prov.credits != "" {
										ui.Row(c).Height(20).Padding(0, 8).Radius(999).AlignItems(ui.Center).
											Background(settingsGlassTint(p, 0.46, 0.34)).Border(1, settingsGlassCardBorder(p)).Children(func() {
											ui.Text(c, s.formatQuotaCreditsLabel(prov.credits)).FontSize(10.5).FontWeight(560).
												FontFeatures("tnum").TextColor(p.TextMuted).SingleLine()
										})
									}
									if prov.resetCredits > 0 {
										rcTxt := fmt.Sprintf("%d resets", prov.resetCredits)
										if s.isZH() {
											rcTxt = fmt.Sprintf("可用 %d 次", prov.resetCredits)
										}
										ui.Row(c).Height(20).Padding(0, 8).Radius(999).AlignItems(ui.Center).
											Background(p.Accent.Alpha(0.10)).Border(1, p.Accent.Alpha(0.22)).Children(func() {
											ui.Text(c, rcTxt).FontSize(10.5).FontWeight(560).FontFeatures("tnum").TextColor(p.Accent).SingleLine()
										})
									}
								})
							}
							ui.Row(c).Gap(6).AlignItems(ui.Center).Justify(ui.Center).Wrap().Children(func() {
								if manualRefresh {
									chkLbl := s.tr("Check quota")
									if probingRT {
										chkLbl = s.queryingShortLabel()
									}
									settingsGlassButton(c, p, "quota-check-"+prov.rt, chkLbl, kubai.RefreshCw(), true, probingRT, false, func() {
										s.probeManualQuota(prov.rt)
									}).Label(s.tr("Check quota") + " " + runtimeName(prov.rt))
								}
								settingsGlassButton(c, p, "quota-cfg-"+prov.rt, s.tr("Configure"), kubai.SlidersHorizontal(), true, false, false, func() {
									s.openSettings(1, prov.rt)
								}).Label(s.tr("Configure") + " " + runtimeName(prov.rt))
							})
						})
					})
				})
			}

			ui.Column(c.Key("quota-cockpit-grid")).FillWidth().Gap(12).Children(func() {
				for rowStart := 0; rowStart < len(cardRenderers); rowStart += cols {
					rowEnd := min(rowStart+cols, len(cardRenderers))
					ui.Row(c.Key(fmt.Sprintf("quota-cockpit-row-%d", rowStart/cols))).
						FillWidth().Gap(12).AlignItems(ui.Stretch).Children(func() {
						for ci := rowStart; ci < rowEnd; ci++ {
							cardRenderers[ci](cols == 1)
						}
						if cols > 1 {
							for pad := rowEnd - rowStart; pad < cols; pad++ {
								ui.Box(c).Grow(1).Basis(0).MinWidth(0)
							}
						}
					})
				}
			})
		} else if totalCards > 0 {
			ui.Column(c).FillWidth().Gap(10).Children(func() {
				for idx, item := range items {
					s.quotaHorizontalDeckCard(c, p, item, idx, now, narrow, rtEnterAt[item.Runtime], rtRevProg[item.Runtime], reduceMotion)
				}

				for _, errItem := range shownErrors {
					ei := errItem
					ui.Row(c.Key("quota-cls-err-"+ei.ProviderID)).FillWidth().Padding(10, 14).Gap(10).Radius(14).AlignItems(ui.Center).
						Material(settingsGlassCardMaterial(p)).Border(1, settingsGlassCardBorder(p)).
						Shadow(0, 2, 10, 0, settingsGlassCardShadow(p)).Children(func() {
						s.mpBrandTileNamed(c, p, ei.ProviderID, ei.ProviderName, 20, "")
						ui.Text(c, ei.ProviderName).FontSize(13).FontWeight(600).TextColor(p.Text).SingleLine()
						ui.Text(c, s.tr(ei.Error)).FontSize(11.5).TextColor(p.Warning).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
						settingsGlassButton(c, p, "quota-cls-err-cfg-"+ei.ProviderID, s.tr("Configure"), kubai.SlidersHorizontal(), true, false, false, func() {
							s.selectModelProvider(ei.ProviderID)
							s.openSettings(10, "")
						})
					})
				}

				// Compact connected-without-quota strip (e.g. Claude Code via custom API endpoint)
				for _, cp := range customProviders {
					prov := cp
					probingRT := s.isProbingRuntime(prov.rt)
					cardCol := ui.Column(c.Key("quota-custom-"+prov.rt)).FillWidth().Radius(14).Clip().
						Material(settingsGlassCardMaterial(p)).Border(1, settingsGlassCardBorder(p)).
						Shadow(0, 2, 10, 0, settingsGlassCardShadow(p)).
						Transition(s.withEnterMotion(p.Transition, reduceMotion, ui.Motion{Opacity: 0, Scale: 0.985, Y: 6}))
					cardCol.Children(func() {
						row := ui.Row(c).FillWidth().Padding(10, 14).Gap(10).AlignItems(ui.Center)
						if narrow {
							row.Wrap()
						}
						row.Children(func() {
							runtimeLogo(c, prov.rt, 16)
							ui.Text(c, runtimeName(prov.rt)).FontSize(13).FontWeight(600).TextColor(p.Text).SingleLine()
							ui.Row(c).Height(20).Padding(0, 7).Gap(4).Radius(999).AlignItems(ui.Center).Shrink(0).
								Background(p.SuccessSurface).Children(func() {
								ui.Box(c).Size(5.5, 5.5).Radius(3).Background(p.Success)
								ui.Text(c, s.tr("Ready")).FontSize(10.5).FontWeight(580).TextColor(p.Success).SingleLine()
							})
							meta := prov.plan
							if probingRT {
								meta = s.queryingQuotaLabel()
							} else {
								if prov.endpoint != "" {
									meta = s.tr("Custom endpoint") + " · " + prov.endpoint
								} else if meta == "" {
									meta = s.tr("Connected without quota")
								}
								if prov.note != "" {
									meta += " · " + s.tr(prov.note)
								}
							}
							ui.Text(c, meta).FontSize(11.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
							if prov.models > 0 {
								ui.Text(c, fmt.Sprintf("%d %s", prov.models, s.tr("models available"))).
									FontSize(11).FontFeatures("tnum").TextColor(p.TextMuted).SingleLine().Shrink(0)
							}
							if domain.RuntimeSupportsManualQuotaRefresh(prov.rt) {
								chk := ui.ButtonBase(c.Key("quota-check-row-"+prov.rt)).Label(s.tr("Check quota")+" "+runtimeName(prov.rt)).
									Height(24).Padding(0, 8).Gap(4).Radius(7).AlignItems(ui.Center).Shrink(0).
									Cursor(ui.CursorPointer).Background(p.Accent.Alpha(0.10)).Border(1, p.Accent.Alpha(0.24)).Transition(p.Transition)
								if probingRT {
									chk.Opacity(0.84)
								}
								if chk.Hovered() {
									chk.Background(p.Accent.Alpha(0.16)).BorderColor(p.Accent.Alpha(0.40))
								}
								chk.Children(func() {
									s.quotaSpinnerIcon(c, chk, "cls-spin-"+prov.rt, 10.5, p.Accent, probingRT, kubai.RefreshCw(), reduceMotion)
									lbl := s.tr("Check quota")
									if probingRT {
										lbl = s.queryingShortLabel()
									}
									ui.Text(c, lbl).FontSize(11).FontWeight(560).TextColor(p.Accent).SingleLine()
								}).OnClick(func() {
									s.probeManualQuota(prov.rt)
								})
							}
							cfgLink := ui.ButtonBase(c.Key("quota-cfg-"+prov.rt)).Label(s.tr("Configure")+" "+runtimeName(prov.rt)).
								Height(24).Padding(0, 8).Gap(3).Radius(7).AlignItems(ui.Center).Shrink(0).
								Cursor(ui.CursorPointer).Background(p.Surface).Border(1, p.BorderSubtle).Transition(p.Transition)
							if cfgLink.Hovered() {
								cfgLink.Background(p.SurfaceHover).BorderColor(p.Border)
							}
							cfgLink.Children(func() {
								ui.Text(c, s.tr("Configure")).FontSize(11).FontWeight(540).TextColor(p.TextMuted).SingleLine()
								ui.Icon(c, kubai.ChevronRight()).FontSize(11).TextColor(p.TextSubtle).Shrink(0)
							}).OnClick(func() {
								s.openSettings(1, prov.rt)
							})
						})
						s.quotaQueryShimmerBarOn(c, cardCol, p, "cls-custom-shimmer-"+prov.rt, probingRT, reduceMotion, 0, 0)
					})
				}
			})
		}

		// Compact API Account Balances Strip (DeepSeek, SiliconFlow, Moonshot, OpenRouter pay-as-you-go)
		if len(shownBalances) > 0 {
			s.settingsProviderBalancesStrip(c, p, shownBalances, narrow, reduceMotion)
		}

		hasResets := false
		for _, it := range items {
			for _, b := range it.Buckets {
				if b.ResetsAt > now.Unix() {
					hasResets = true
					break
				}
			}
		}
		s.animatedDisclosureOn(c, dashHost, "usage-reset-sched-fold", hasResets, reduceMotion, func() {
			s.settingsResetSchedule(c, p, items, now, narrow, rtEnterAt)
		})
	})
}

func (s *desktop) settingsProviderBalancesStrip(c *ui.Context, p palette, balances []app.ProviderQuotaInfo, narrow, reduceMotion bool) {
	cols := min(len(balances), 3)
	if narrow || len(balances) == 1 {
		cols = 1
	} else if len(balances) == 2 || len(balances) == 4 {
		cols = 2
	}
	cardShadow := settingsGlassCardShadow(p)

	ui.Column(c.Key("api-balances-section")).FillWidth().Gap(8).Padding(2, 0, 0, 0).Children(func() {
		ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(7).Children(func() {
			ui.Icon(c, kubai.Coins()).FontSize(13.5).TextColor(p.Accent).Shrink(0)
			ui.Text(c, s.tr("API balances")).FontSize(13.5).FontWeight(620).TextColor(p.Text).SingleLine()
			ui.Text(c, fmt.Sprintf("%d", len(balances))).Font(p.CodeFont).FontFeatures("tnum").FontSize(11).TextColor(p.TextSubtle).SingleLine()
		})

		ui.Column(c.Key("api-balances-grid")).FillWidth().Gap(10).Children(func() {
			for start := 0; start < len(balances); start += cols {
				end := min(start+cols, len(balances))
				ui.Row(c.Key(fmt.Sprintf("api-bal-row-%d", start/cols))).FillWidth().Gap(10).AlignItems(ui.Stretch).Children(func() {
					for i := start; i < end; i++ {
						bal := balances[i]
						valCol := p.Text
						dotCol := p.Success
						switch bal.BalanceStatus {
						case "empty":
							valCol, dotCol = p.Danger, p.Danger
						case "low":
							valCol, dotCol = p.Warning, p.Warning
						}
						btn := ui.ButtonBase(c.Key("api-bal-card-"+bal.ProviderID)).
							Label(bal.ProviderName+" "+bal.Balance).
							Padding(11, 14).Gap(10).Radius(13).Clip().AlignItems(ui.Center).
							Material(settingsGlassCardMaterial(p)).Border(1, settingsGlassCardBorder(p)).
							Shadow(0, 2, 10, 0, cardShadow).Cursor(ui.CursorPointer).
							Transition(s.withEnterMotion(p.Transition, reduceMotion, ui.Motion{Opacity: 0, Scale: 0.98, Y: 4}))
						if cols == 1 {
							btn.FillWidth()
						} else {
							btn.Grow(1).Basis(0).MinWidth(0)
						}
						if btn.Hovered() {
							btn.BorderColor(p.Accent.Alpha(0.45)).Shadow(0, 3, 14, 0, p.Accent.Alpha(0.10))
						}
						btn.Children(func() {
							s.mpBrandTileNamed(c, p, bal.ProviderID, bal.ProviderName, 26, "")
							ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
								ui.Row(c).AlignItems(ui.Center).Gap(5).Children(func() {
									ui.Text(c, bal.ProviderName).FontSize(12.5).FontWeight(620).TextColor(p.Text).SingleLine().Ellipsis("…").MinWidth(0)
									if bal.Plan != "" && bal.Plan != "CNY" && bal.Plan != "USD" {
										ui.Text(c, s.tr(bal.Plan)).FontSize(10).TextColor(p.TextSubtle).SingleLine().Shrink(0)
									}
								})
								if bal.BalanceSub != "" {
									ui.Text(c, s.tr(bal.BalanceSub)).FontSize(10.5).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
								}
							})
							ui.Row(c).AlignItems(ui.Center).Gap(6).Shrink(0).Children(func() {
								ui.Box(c).Size(6, 6).Radius(3).Background(dotCol).Shrink(0)
								ui.Text(c, bal.Balance).Font(p.CodeFont).FontFeatures("tnum").FontSize(15).FontWeight(700).TextColor(valCol).SingleLine()
							})
						}).OnClick(func() {
							s.selectModelProvider(bal.ProviderID)
							s.openSettings(10, "")
						})
					}
					if cols > 1 {
						for pad := end - start; pad < cols; pad++ {
							ui.Box(c).Grow(1).Basis(0).MinWidth(0)
						}
					}
				})
			}
		})
	})
}

func (s *desktop) formatCompactResetLabel(unixSec int64, now time.Time) string {
	if unixSec <= 0 {
		return ""
	}
	d := time.Unix(unixSec, 0).Sub(now)
	if d <= 0 {
		if s.isZH() {
			return "即将刷新"
		}
		return "Soon"
	}
	loc := now.Location()
	if loc == nil {
		loc = time.Local
	}
	t := time.Unix(unixSec, 0).In(loc)
	localNow := now.In(loc)
	day0 := time.Date(localNow.Year(), localNow.Month(), localNow.Day(), 0, 0, 0, 0, loc)
	dayT := time.Date(t.Year(), t.Month(), t.Day(), 0, 0, 0, 0, loc)
	dayDiff := int(math.Round(dayT.Sub(day0).Hours() / 24.0))
	if dayDiff == 0 {
		return t.Format("15:04")
	}
	if dayDiff == 1 {
		if s.isZH() {
			return "明天 " + t.Format("15:04")
		}
		return "Tom " + t.Format("15:04")
	}
	if dayDiff >= 7 || dayDiff < 0 {
		return t.Format("01/02")
	}
	if s.isZH() {
		weekdays := [...]string{"周日", "周一", "周二", "周三", "周四", "周五", "周六"}
		return weekdays[t.Weekday()] + " " + t.Format("15:04")
	}
	return t.Format("Mon 15:04")
}

func (s *desktop) quotaHorizontalDeckCard(c *ui.Context, p palette, item providerQuotaOverview, idx int, now time.Time, narrow bool, enterAt time.Time, revProg float32, reduceMotion bool) {
	activeTarget := s.hoveredQuotaRT
	if activeTarget == "" {
		activeTarget = s.usagePinnedQuotaRT
	}
	highlighted := activeTarget != "" && activeTarget == item.Runtime
	borderCol := settingsGlassCardBorder(p)
	if highlighted {
		borderCol = p.Accent.Alpha(0.62)
	}
	cardShadow := settingsGlassCardShadow(p)

	cardAnim := motion.Smooth(260 * time.Millisecond)
	cardAnim.Delay = time.Duration(idx) * 40 * time.Millisecond
	cardTr := ui.ElementTransition{
		Animation: &cardAnim,
		Colors:    true,
		Enter:     &ui.Motion{Opacity: 0, Scale: 0.985, Y: 6},
	}
	if reduceMotion || s.themeWave.active {
		cardTr = ui.ElementTransition{Duration: -1}
	}

	cardWrap := ui.Column(c.Key("quota-card-"+item.Runtime)).FillWidth().Radius(14).Clip().
		Material(settingsGlassCardMaterial(p)).Border(1, borderCol).
		Shadow(0, 2, 10, 0, cardShadow).Transition(cardTr)
	if revProg < 0.999 {
		cardWrap.Opacity(0.22+0.78*revProg).Translate(0, (1-revProg)*8)
	}
	if cardWrap.Hovered() {
		s.hoveredQuotaRT = item.Runtime
	}

	gaugeCol := hudHealthColor(p, item.MinRem)
	trackCol := p.BorderSubtle
	if p.Dark {
		trackCol = p.BorderStrong.Alpha(0.55)
	}
	stagger := time.Duration(idx) * 45 * time.Millisecond

	cardWrap.Children(func() {
		s.quotaQueryShimmerBarOn(c, cardWrap, p, "deck-card-shimmer-"+item.Runtime, s.isProbingRuntime(item.Runtime), reduceMotion, 0, 0)
		card := ui.Row(c).FillWidth().Padding(14, 16).Gap(16).AlignItems(ui.Center)
		if narrow {
			card.Column().AlignItems(ui.Stretch).Gap(12)
		}
		card.Children(func() {
			// Left Wing: Compact 270° Cockpit Mini-Arc + Provider Identity + Plan + Credits
			leftWing := ui.Row(c).AlignItems(ui.Center).Gap(13)
			if !narrow {
				leftWing.Width(226).Shrink(0)
			} else {
				leftWing.FillWidth()
			}
			leftWing.Children(func() {
				cockpitArcGaugeWithMotion(c, "quota-arc-"+item.Runtime, 62, 5.4, float32(item.MinRem), enterAt, stagger, gaugeCol, trackCol, reduceMotion, func() {
					ui.Column(c).AlignItems(ui.Center).Margin(3, 0, 0, 0).Children(func() {
						applyNumericContentTransition(
							ui.Text(c.Key("quota-arc-pct-"+item.Runtime), fmt.Sprintf("%.0f%%", math.Round(item.MinRem))).FontSize(15.5).FontWeight(700).
								FontFeatures("tnum").TextColor(p.Text).SingleLine(),
							reduceMotion, s.themeWave.active,
						)
					})
				})

				ui.Column(c).Grow(1).MinWidth(0).Gap(4).Children(func() {
					ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
						runtimeLogo(c, item.Runtime, 15.5)
						ui.Text(c, item.Name).FontSize(14).FontWeight(650).TextColor(p.Text).SingleLine().Ellipsis("…").MinWidth(0)
					})
					ui.Row(c).AlignItems(ui.Center).Gap(6).Wrap().Children(func() {
						ui.Row(c).Height(19).Padding(0, 7).Radius(999).AlignItems(ui.Center).Shrink(0).
							Background(item.StatusBg).Children(func() {
							ui.Text(c, item.StatusText).FontSize(10).FontWeight(580).TextColor(item.StatusFg).SingleLine()
						})
						sub := item.Plan
						if sub == "" {
							sub = item.Email
						}
						if sub != "" {
							ui.Text(c, sub).FontSize(11).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
						}
					})
					if item.Credits != "" {
						ui.Row(c).AlignItems(ui.Center).Gap(4).Children(func() {
							ui.Icon(c, kubai.Coins()).FontSize(11).TextColor(p.Warning).Shrink(0)
							ui.Text(c, s.formatQuotaCreditsLabel(item.Credits)).FontSize(11).FontWeight(560).
								FontFeatures("tnum").TextColor(p.TextMuted).SingleLine().Ellipsis("…")
						})
					} else {
						ui.Text(c, fmt.Sprintf("%s %.0f%%", s.tr("Available"), math.Round(item.MinRem))).
							FontSize(10.5).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine()
					}
				})
			})

			if !narrow {
				ui.Box(c).Width(1).Height(56).Background(p.BorderSubtle).Shrink(0)
			} else {
				ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)
			}

			// Right Wing: Zero-whitespace bucket matrix (1 hero wide bar OR crisp 2-column micro-tile grid)
			ui.Column(c).Grow(1).MinWidth(0).Gap(8).Children(func() {
				if len(item.Buckets) == 1 {
					b := item.Buckets[0]
					rem := quotaRemainingPct(b)
					barCol := hudHealthColor(p, rem)
					lbl := s.formatBucketWindowLabel(b)
					if b.Group != "" {
						lbl = s.tr(b.Group) + " · " + lbl
					}
					resetCountdown := s.formatResetEtaShort(b.ResetsAt, now)
					resetExact := s.formatResetMilestone(b.ResetsAt, now)

					ui.Column(c).FillWidth().Padding(10, 12).Gap(7).Radius(10).
						Background(settingsGlassTint(p, 0.38, 0.32)).Border(1, p.BorderSubtle).Children(func() {
						ui.Row(c).FillWidth().AlignItems(ui.Center).Justify(ui.SpaceBetween).Gap(8).Children(func() {
							ui.Text(c, lbl).FontSize(12.5).FontWeight(580).TextColor(p.Text).SingleLine().Ellipsis("…").MinWidth(0)
							ui.Row(c).AlignItems(ui.Center).Gap(6).Shrink(0).Children(func() {
								ui.Text(c, s.tr("Available")).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
								ui.Text(c, fmt.Sprintf("%.0f%%", math.Round(rem))).FontSize(13).FontWeight(680).
									FontFeatures("tnum").TextColor(barCol).SingleLine()
							})
						})
						animatedFluidFuelBar(c, fmt.Sprintf("deck-bar-%s-0", item.Runtime), 5.5, float32(rem), enterAt, stagger+30*time.Millisecond, barCol, trackCol, reduceMotion)
						if resetCountdown != "" || resetExact != "" || item.ResetCredits > 0 {
							ui.Row(c).FillWidth().AlignItems(ui.Center).Justify(ui.SpaceBetween).Gap(8).Children(func() {
								ui.Text(c, resetCountdown).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
								ui.Row(c).AlignItems(ui.Center).Gap(8).Shrink(0).Children(func() {
									if item.ResetCredits > 0 {
										rcTxt := fmt.Sprintf("%d resets", item.ResetCredits)
										if s.isZH() {
											rcTxt = fmt.Sprintf("可用 %d 次", item.ResetCredits)
										}
										ui.Row(c).Height(18).Padding(0, 6).Radius(999).AlignItems(ui.Center).
											Background(p.SuccessSurface).Children(func() {
											ui.Text(c, rcTxt).FontSize(10).FontWeight(580).FontFeatures("tnum").TextColor(p.Success).SingleLine()
										})
									}
									if resetExact != "" {
										ui.Text(c, resetExact).FontSize(10.5).FontFeatures("tnum").TextColor(p.TextMuted).SingleLine()
									}
								})
							})
						}
					})
					return
				}

				// 2- or 3-column compact tile grid (1x3 for OpenCode Go 5h/7d/30d, 2x2 for AGY's 4 buckets, 1x2 for 2 buckets)
				cols := 2
				if len(item.Buckets) == 3 && !narrow {
					cols = 3
				} else if narrow {
					cols = 1
				}
				for start := 0; start < len(item.Buckets); start += cols {
					ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Stretch).Children(func() {
						for col := 0; col < cols; col++ {
							bi := start + col
							if bi >= len(item.Buckets) {
								ui.Box(c).Grow(1).Basis(0)
								continue
							}
							b := item.Buckets[bi]
							rem := quotaRemainingPct(b)
							barCol := hudHealthColor(p, rem)
							lbl := s.formatBucketWindowLabel(b)
							if b.Group != "" {
								lbl = s.tr(b.Group) + " · " + lbl
							}
							resetTxt := s.formatResetCountdown(b.ResetsAt, now)
							ui.Column(c).Grow(1).Basis(0).MinWidth(0).Padding(8, 10).Gap(5).Radius(10).
								Background(settingsGlassTint(p, 0.38, 0.32)).Border(1, p.BorderSubtle).Children(func() {
								ui.Row(c).FillWidth().AlignItems(ui.Center).Justify(ui.SpaceBetween).Gap(6).Children(func() {
									ui.Text(c, lbl).FontSize(11.5).FontWeight(560).TextColor(p.Text).SingleLine().Ellipsis("…").MinWidth(0)
									ui.Text(c, fmt.Sprintf("%.0f%%", math.Round(rem))).FontSize(12).FontWeight(650).
										FontFeatures("tnum").TextColor(barCol).SingleLine().Shrink(0)
								})
								animatedFluidFuelBar(c, fmt.Sprintf("deck-bar-%s-%d", item.Runtime, bi), 4.5, float32(rem), enterAt, stagger+time.Duration(bi)*30*time.Millisecond, barCol, trackCol, reduceMotion)
								if resetTxt != "" {
									ui.Text(c, resetTxt).FontSize(10).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
								}
							})
						}
					})
				}
			})
		})
	})
}

func (s *desktop) formatBucketShortTag(b agent.QuotaBucket) string {
	lbl := strings.ToLower(strings.TrimSpace(b.Label))
	switch {
	case b.WindowMinutes == 300 || lbl == "5h" || lbl == "5h window" || lbl == "rolling":
		return "5h"
	case b.WindowMinutes >= 28*24*60 || lbl == "30d" || strings.Contains(lbl, "month"):
		return "30d"
	case b.WindowMinutes == 10080 || lbl == "7d" || strings.Contains(lbl, "week"):
		return "7d"
	case b.WindowMinutes == 1440 || lbl == "24h" || lbl == "1d" || strings.Contains(lbl, "daily"):
		return "24h"
	default:
		if strings.TrimSpace(b.Label) != "" {
			return b.Label
		}
		return "—"
	}
}

func (s *desktop) formatResetEtaShort(unixSec int64, now time.Time) string {
	if unixSec <= 0 {
		return ""
	}
	d := time.Unix(unixSec, 0).Sub(now)
	if d <= 0 {
		if s.isZH() {
			return "即将刷新"
		}
		return "Soon"
	}
	hours := int(d.Hours())
	mins := int(d.Minutes()) % 60
	if hours >= 24 {
		days := hours / 24
		remH := hours % 24
		if remH > 0 {
			return fmt.Sprintf("%dd %dh", days, remH)
		}
		return fmt.Sprintf("%dd", days)
	}
	if hours > 0 {
		if mins > 0 {
			return fmt.Sprintf("%dh %dm", hours, mins)
		}
		return fmt.Sprintf("%dh", hours)
	}
	return fmt.Sprintf("%dm", max(mins, 1))
}

func (s *desktop) settingsResetSchedule(c *ui.Context, p palette, items []providerQuotaOverview, now time.Time, narrow bool, rtEnterAt map[string]time.Time) {
	localNow := now.Local()
	dayStart := time.Date(localNow.Year(), localNow.Month(), localNow.Day(), 0, 0, 0, 0, localNow.Location())
	cardShadow := settingsGlassCardShadow(p)

	type resetEvent struct {
		Runtime      string
		ProviderName string
		Bucket       agent.QuotaBucket
		Label        string
		ShortTag     string
		Remaining    float64
		ResetsAt     int64
		DayIdx       int
		ClockStr     string
		MilestoneStr string
		EtaShort     string
		Imminent     bool
		Accent       ui.Color
	}

	// Ensure pinned filter still points to an existing provider (empty = All).
	activeFilterRT := s.usagePinnedQuotaRT
	if activeFilterRT != "" {
		found := false
		for _, it := range items {
			if it.Runtime == activeFilterRT {
				found = true
				break
			}
		}
		if !found {
			activeFilterRT = ""
			s.usagePinnedQuotaRT = ""
		}
	}

	var allEvents []resetEvent
	hasEventRT := make(map[string]bool, len(items))
	for _, it := range items {
		for _, b := range it.Buckets {
			if b.ResetsAt <= now.Unix() {
				continue
			}
			hasEventRT[it.Runtime] = true
			rt := time.Unix(b.ResetsAt, 0).Local()
			rDayStart := time.Date(rt.Year(), rt.Month(), rt.Day(), 0, 0, 0, 0, rt.Location())
			dayIdx := int(math.Round(rDayStart.Sub(dayStart).Hours() / 24.0))
			if dayIdx < 0 {
				dayIdx = 0
			}
			winLbl := s.formatBucketWindowLabel(b)
			lbl := winLbl
			if g := strings.TrimSpace(b.Group); g != "" && !strings.EqualFold(g, it.Name) && !strings.EqualFold(g, it.ShortName) {
				lbl = s.tr(g) + " · " + winLbl
			}
			rem := quotaRemainingPct(b)
			allEvents = append(allEvents, resetEvent{
				Runtime:      it.Runtime,
				ProviderName: it.ShortName,
				Bucket:       b,
				Label:        lbl,
				ShortTag:     s.formatBucketShortTag(b),
				Remaining:    rem,
				ResetsAt:     b.ResetsAt,
				DayIdx:       dayIdx,
				ClockStr:     rt.Format("15:04"),
				MilestoneStr: s.formatResetMilestone(b.ResetsAt, now),
				EtaShort:     s.formatResetEtaShort(b.ResetsAt, now),
				Imminent:     time.Unix(b.ResetsAt, 0).Sub(now) <= 2*time.Hour,
				Accent:       hudHealthColor(p, rem),
			})
		}
	}
	if len(allEvents) == 0 {
		return
	}
	sort.Slice(allEvents, func(i, j int) bool {
		if allEvents[i].ResetsAt != allEvents[j].ResetsAt {
			return allEvents[i].ResetsAt < allEvents[j].ResetsAt
		}
		if allEvents[i].Runtime != allEvents[j].Runtime {
			return allEvents[i].Runtime < allEvents[j].Runtime
		}
		return allEvents[i].Label < allEvents[j].Label
	})

	// Filter by active provider tab ("" = All)
	filteredEvents := make([]resetEvent, 0, len(allEvents))
	for _, ev := range allEvents {
		if activeFilterRT != "" && ev.Runtime != activeFilterRT {
			continue
		}
		filteredEvents = append(filteredEvents, ev)
	}
	if len(filteredEvents) == 0 {
		filteredEvents = allEvents
	}

	// Group filtered events into 7 calendar days (day 0..6)
	var byDay [7][]resetEvent
	for _, ev := range filteredEvents {
		if ev.DayIdx >= 0 && ev.DayIdx < 7 {
			byDay[ev.DayIdx] = append(byDay[ev.DayIdx], ev)
		}
	}

	// Validate pinned day filter still has events under current provider filter.
	if s.usageSchedDayFilter >= 1 && s.usageSchedDayFilter <= 7 && len(byDay[s.usageSchedDayFilter-1]) == 0 {
		s.usageSchedDayFilter = 0
	}

	nextEv := filteredEvents[0]
	weekdaysZH := [...]string{"周日", "周一", "周二", "周三", "周四", "周五", "周六"}
	formatDayTitle := func(d int) (wk, md string) {
		day := dayStart.AddDate(0, 0, d)
		md = day.Format("01/02")
		if d == 0 {
			if s.isZH() {
				return "今天", md
			}
			return "Today", md
		}
		if s.isZH() {
			return weekdaysZH[day.Weekday()], md
		}
		return day.Format("Mon"), md
	}

	trackCol := p.Border.Alpha(0.36)
	if p.Dark {
		trackCol = p.BorderStrong.Alpha(0.42)
	}

	ui.Column(c.Key("reset-schedule-section")).FillWidth().Gap(10).Padding(4, 0, 0, 0).Children(func() {
		// Section Header: Title + Liquid-frosted next-reset badge on left | Frosted capsule provider filter on right
		hdr := ui.Row(c).FillWidth().AlignItems(ui.Center).Justify(ui.SpaceBetween).Gap(10).Wrap()
		hdr.Children(func() {
			ui.Row(c).AlignItems(ui.Center).Gap(10).Wrap().Children(func() {
				ui.Text(c, s.tr("Reset schedule")).FontSize(14.5).FontWeight(640).TextColor(p.Text).SingleLine()
				// Soonest upcoming reset luminous glass capsule
				ui.Row(c).Height(25).Padding(0, 10).Gap(6).Radius(999).Clip().AlignItems(ui.Center).Shrink(0).
					Material(translucentGlassMaterial(p, settingsSurfaceBase(p), 0.62, 0.46)).
					Border(1, liquidGlassBorder(p)).Shadow(0, 1, 5, 0, cardShadow).Children(func() {
					ui.Box(c).Size(5.5, 5.5).Radius(3).Background(nextEv.Accent).Shrink(0)
					runtimeLogo(c, nextEv.Runtime, 12.5)
					summary := fmt.Sprintf("%s · %s (%s)", s.tr("Next reset"), nextEv.EtaShort, nextEv.MilestoneStr)
					ui.Text(c, summary).FontSize(11).FontWeight(540).FontFeatures("tnum").TextColor(p.TextMuted).SingleLine()
				})
			})

			var schedItems []providerQuotaOverview
			for _, it := range items {
				if hasEventRT[it.Runtime] {
					schedItems = append(schedItems, it)
				}
			}
			if len(schedItems) > 1 {
				choices := []glassChoice{{label: s.tr("All"), id: "all"}}
				selected := 0
				for i, it := range schedItems {
					choices = append(choices, glassChoice{id: it.Runtime, name: it.Name, label: it.ShortName, runtime: it.Runtime})
					if it.Runtime == activeFilterRT {
						selected = i + 1
					}
				}
				// Clicking the current provider also clears a pinned day.
				choices[selected].onReselect = func() { s.usageSchedDayFilter = 0 }
				if len(schedItems) <= 5 && !narrow {
					track := glassSegmentedChoices(c, p, "sched-filter", &selected, choices)
					if track.Changed() {
						s.usagePinnedQuotaRT = choices[selected].runtime
						s.usageSchedDayFilter = 0
					}
				} else {
					parts := ui.SegmentedBase(c.Key("sched-filter-wrap"), &selected, len(choices))
					parts.Track.FillWidth().Gap(6).Wrap().AlignItems(ui.Center).Children(func() {
						for i, opt := range choices {
							active := i == selected
							name := opt.name
							if name == "" {
								name = opt.label
							}
							chip := parts.Segment(i).Label(name).Height(26).Padding(0, 10).Gap(5).Radius(999).
								Center().Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
							fg := p.TextMuted
							if active {
								if opt.onReselect != nil && chip.Clicked() {
									opt.onReselect()
								}
								fg = p.Text
								chip.Background(p.AccentSurface.Alpha(0.75)).Border(1, p.Accent.Alpha(0.45))
							} else if chip.Hovered() {
								fg = p.Text
								chip.Background(settingsGlassHoverBg(p)).Border(1, settingsGlassHoverBorder(p))
							} else {
								chip.Background(settingsGlassTint(p, 0.42, 0.32)).Border(1, p.BorderSubtle)
							}
							chip.Children(func() {
								if opt.runtime != "" {
									if active {
										runtimeLogoTinted(c, opt.runtime, 12.5, fg)
									} else {
										runtimeLogo(c, opt.runtime, 12.5)
									}
								}
								ui.Text(c, opt.label).FontSize(11.5).FontWeight(540).TextColor(fg).SingleLine()
							})
						}
					})
					if parts.Track.Changed() {
						s.usagePinnedQuotaRT = choices[selected].runtime
						s.usageSchedDayFilter = 0
					}
				}
			}
		})

		// Main Card: 7-Day Interactive Calendar Strip + Chronological Recovery Queue
		ui.Column(c).FillWidth().Padding(14, 15, 13, 15).Gap(12).Radius(14).Clip().
			Material(settingsGlassCardMaterial(p)).Border(1, settingsGlassCardBorder(p)).
			Shadow(0, 2, 10, 0, cardShadow).Children(func() {
			// Part A: 7-Day Interactive Calendar Strip
			hoveredDayThisFrame := 0
			ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Stretch).Children(func() {
				for d := 0; d < 7; d++ {
					dayIdx := d
					dayEvs := byDay[dayIdx]
					hasEv := len(dayEvs) > 0
					isToday := dayIdx == 0
					isPinned := s.usageSchedDayFilter == dayIdx+1
					wk, md := formatDayTitle(dayIdx)

					dayCard := ui.ButtonBase(c.Key(fmt.Sprintf("sched-day-%d", dayIdx))).
						Label(wk+" "+md).
						Grow(1).Basis(0).MinWidth(0).MinHeight(86).Padding(8, 8, 8, 8).Gap(6).Radius(11).
						Column().AlignItems(ui.Stretch).Justify(ui.Start).Transition(p.Transition)
					if hasEv {
						dayCard.Cursor(ui.CursorPointer)
					}
					isHov := dayCard.Hovered()
					if isHov && hasEv {
						hoveredDayThisFrame = dayIdx + 1
					}

					switch {
					case isPinned:
						dayCard.Background(p.AccentSurface.Alpha(0.70)).Border(1.5, p.Accent.Alpha(0.58))
					case isToday:
						if isHov && hasEv {
							dayCard.Background(p.AccentSurface.Alpha(0.46)).Border(1, p.Accent.Alpha(0.48))
						} else {
							dayCard.Background(p.AccentSurface.Alpha(0.28)).Border(1, p.Accent.Alpha(0.32))
						}
					case hasEv:
						if isHov {
							dayCard.Background(settingsGlassControlBg(p, true)).Border(1, p.BorderStrong)
						} else {
							dayCard.Background(settingsGlassTint(p, 0.44, 0.34)).Border(1, p.BorderSubtle)
						}
					default:
						dayCard.Background(settingsGlassTint(p, 0.22, 0.18)).Border(1, p.BorderSubtle.Alpha(0.50))
					}

					dayCard.Children(func() {
						// Day header: Weekday + MM/DD
						ui.Row(c).FillWidth().AlignItems(ui.Center).Justify(ui.SpaceBetween).Gap(4).Children(func() {
							wkCol := p.TextSubtle
							if isToday || isPinned {
								wkCol = p.Accent
							} else if hasEv {
								wkCol = p.Text
							}
							ui.Text(c, wk).FontSize(11).FontWeight(500).TextColor(wkCol).SingleLine()
							if !narrow {
								ui.Text(c, md).FontSize(10).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine()
							}
						})

						if !hasEv {
							ui.Column(c).FillWidth().Grow(1).Center().Children(func() {
								ui.Text(c, "—").FontSize(11).TextColor(p.TextSubtle.Alpha(0.42)).SingleLine()
							})
						} else {
							ui.Column(c).FillWidth().Gap(4).Children(func() {
								maxChips := 3
								shown := min(len(dayEvs), maxChips)
								for i := 0; i < shown; i++ {
									ev := dayEvs[i]
									ui.Row(c).FillWidth().Height(21).Padding(0, 6).Gap(4).Radius(6).
										AlignItems(ui.Center).Justify(ui.SpaceBetween).
										Background(settingsGlassTint(p, 0.70, 0.48)).Border(1, p.BorderSubtle).Children(func() {
										ui.Row(c).AlignItems(ui.Center).Gap(4).MinWidth(0).Children(func() {
											ui.Box(c).Size(5, 5).Radius(2.5).Background(ev.Accent).Shrink(0)
											ui.Text(c, ev.ClockStr).Font(p.CodeFont).FontFeatures("tnum").
												FontSize(10).FontWeight(600).TextColor(p.Text).SingleLine()
										})
										if !narrow {
											ui.Text(c, ev.ShortTag).Font(p.CodeFont).FontSize(9.5).
												TextColor(p.TextSubtle).SingleLine().Shrink(0)
										}
									})
								}
								if len(dayEvs) > maxChips {
									ui.Text(c, fmt.Sprintf("+%d", len(dayEvs)-maxChips)).
										Font(p.CodeFont).FontSize(9.5).TextColor(p.TextSubtle).Padding(0, 2).SingleLine()
								}
							})
						}
					}).OnClick(func() {
						if !hasEv {
							return
						}
						if s.usageSchedDayFilter == dayIdx+1 {
							s.usageSchedDayFilter = 0
						} else {
							s.usageSchedDayFilter = dayIdx + 1
						}
					})
				}
			})
			s.usageSchedHoveredDay = hoveredDayThisFrame

			ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)

			// Part B: Chronological Upcoming Reset Agenda
			visibleEvents := filteredEvents
			if s.usageSchedDayFilter >= 1 && s.usageSchedDayFilter <= 7 {
				visibleEvents = byDay[s.usageSchedDayFilter-1]
			}

			agendaCol := ui.Column(c.Key("sched-agenda-col")).FillWidth().Gap(3)
			reduceMotion := s.reduceMotion(c)
			dayPinned := s.usageSchedDayFilter >= 1 && s.usageSchedDayFilter <= 7
			lastDay := ui.Local(agendaCol, "sched-last-day", func() *int { v := 1; return &v })
			if dayPinned {
				**lastDay = s.usageSchedDayFilter
			}
			agendaCol.Children(func() {
				// Subtle agenda bar when a day filter is pinned (smooth disclosure)
				s.animatedDisclosureOn(c, agendaCol, "sched-day-pin-fold", dayPinned, reduceMotion, func() {
					dayIdx := **lastDay - 1
					if dayIdx < 0 || dayIdx >= 7 {
						dayIdx = 0
					}
					wk, md := formatDayTitle(dayIdx)
					ui.Row(c).FillWidth().Padding(0, 4, 4, 4).AlignItems(ui.Center).Justify(ui.SpaceBetween).Children(func() {
						ui.Text(c, fmt.Sprintf("%s %s · %d", wk, md, len(byDay[dayIdx]))).
							FontSize(11).FontWeight(580).FontFeatures("tnum").TextColor(p.Accent).SingleLine()
						clr := ui.ButtonBase(c.Key("sched-day-clear")).Label(s.tr("Show all")).
							Height(20).Padding(0, 7).Radius(6).AlignItems(ui.Center).Cursor(ui.CursorPointer).Transition(p.Transition)
						if clr.Hovered() {
							clr.Background(settingsGlassHoverBg(p))
						}
						clr.Children(func() {
							ui.Text(c, s.tr("Show all")).FontSize(11).FontWeight(540).TextColor(p.TextMuted).SingleLine()
						}).OnClick(func() {
							s.usageSchedDayFilter = 0
						})
					})
				})

				const schedCollapseLimit = 6
				shownEvents := visibleEvents
				canCollapse := s.usageSchedDayFilter == 0 && len(visibleEvents) > schedCollapseLimit
				if canCollapse && !s.usageSchedExpanded {
					shownEvents = visibleEvents[:schedCollapseLimit]
				}

				for i, ev := range shownEvents {
					item := ev
					isDaySpotlight := s.usageSchedHoveredDay > 0 && item.DayIdx == s.usageSchedHoveredDay-1
					isFirst := i == 0 && s.usageSchedDayFilter == 0

					row := ui.Row(c.Key(fmt.Sprintf("sched-ev-%s-%s-%d", item.Runtime, item.Bucket.ID, i))).
						FillWidth().Padding(7, 9).Gap(10).Radius(10).AlignItems(ui.Center).
						Border(1, ui.Transparent).Transition(p.Transition)
					rowHovered := row.Hovered()
					if rowHovered {
						s.hoveredQuotaRT = item.Runtime
						row.Background(settingsGlassHoverBg(p)).Border(1, settingsGlassHoverBorder(p))
						if !glassIsSolid(p.GlassLevel) {
							row.Shadow(0, 2, 10, 0, cardShadow)
						}
					} else if isDaySpotlight {
						row.Background(p.AccentSurface.Alpha(0.42)).Border(1, p.Accent.Alpha(0.26))
					} else if isFirst {
						row.Background(settingsGlassTint(p, 0.34, 0.28)).Border(1, p.BorderSubtle.Alpha(0.65))
					}

					row.Children(func() {
						// 1. Exact local timestamp badge (harmonizes cleanly with luminous glass row hover)
						badgeBg := settingsGlassTint(p, 0.44, 0.34)
						badgeBd := p.BorderSubtle.Alpha(0.60)
						badgeTxt := p.TextMuted
						if isFirst || item.Imminent {
							badgeBg = p.AccentSurface.Alpha(0.68)
							badgeBd = p.Accent.Alpha(0.24)
							badgeTxt = p.Accent
						} else if rowHovered {
							badgeBg = item.Accent.Alpha(0.11)
							badgeBd = item.Accent.Alpha(0.24)
							badgeTxt = p.Text
						}
						ui.Row(c).MinWidth(106).Height(24).Padding(0, 9).Gap(6).Radius(7).AlignItems(ui.Center).Shrink(0).
							Background(badgeBg).Border(1, badgeBd).Children(func() {
							ui.Box(c).Size(5.5, 5.5).Radius(3).Background(item.Accent).Shrink(0)
							ui.Text(c, item.MilestoneStr).Font(p.CodeFont).FontFeatures("tnum").
								FontSize(11).FontWeight(580).TextColor(badgeTxt).SingleLine()
						})

						// 2. Provider logo + full bucket name (never dropped or colliding)
						lblCol := p.TextMuted
						if rowHovered {
							lblCol = p.Text.Mix(p.TextMuted, 0.30)
						}
						ui.Row(c).Grow(1).MinWidth(0).AlignItems(ui.Center).Gap(7).Children(func() {
							runtimeLogo(c, item.Runtime, 15)
							ui.Text(c, item.ProviderName).FontSize(12).FontWeight(620).TextColor(p.Text).SingleLine().Shrink(0)
							ui.Text(c, "·").FontSize(12).TextColor(p.TextSubtle).SingleLine().Shrink(0)
							ui.Text(c, item.Label).FontSize(12).FontWeight(500).TextColor(lblCol).SingleLine().Ellipsis("…").MinWidth(0)
						})

						// 3. Capacity recovery preview (aligned micro-bar rail + "32% → 100%" or "100% 已满")
						if !narrow {
							ui.Row(c).AlignItems(ui.Center).Gap(8).Shrink(0).Children(func() {
								ui.Box(c).Width(52).Height(4.5).Shrink(0).Children(func() {
									ea := s.quotaCockpitEntered
									if t, ok := rtEnterAt[item.Runtime]; ok {
										ea = t
									}
									animatedFluidFuelBar(c, fmt.Sprintf("sched-rec-%s-%d", item.Runtime, i), 4.5, float32(item.Remaining), ea, time.Duration(i)*25*time.Millisecond, item.Accent, trackCol, s.reduceMotion(c))
								})
								if item.Remaining < 99.5 {
									ui.Row(c).MinWidth(88).AlignItems(ui.Center).Gap(3).Shrink(0).Children(func() {
										ui.Text(c, fmt.Sprintf("%.0f%%", math.Round(item.Remaining))).Font(p.CodeFont).FontFeatures("tnum").
											FontSize(11.5).FontWeight(650).TextColor(item.Accent).SingleLine()
										ui.Text(c, "→ 100%").Font(p.CodeFont).FontFeatures("tnum").
											FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
									})
								} else {
									ui.Row(c).MinWidth(88).AlignItems(ui.Center).Gap(4).Shrink(0).Children(func() {
										ui.Text(c, "100%").Font(p.CodeFont).FontFeatures("tnum").
											FontSize(11.5).FontWeight(620).TextColor(p.Success).SingleLine()
										ui.Text(c, s.tr("Full")).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
									})
								}
							})
						}

						// 4. Right-aligned countdown
						etaCol := p.TextMuted
						if item.Imminent {
							etaCol = p.Accent
						}
						ui.Text(c, item.EtaShort).FontSize(11.5).FontWeight(520).TextColor(etaCol).MinWidth(98).TextAlign(ui.End).FontFeatures("tnum").SingleLine().Shrink(0)
					})
				}

				if canCollapse {
					toggleLbl := fmt.Sprintf(s.tr("Show all %d resets"), len(visibleEvents))
					toggleIcon := kubai.ChevronDown()
					if s.usageSchedExpanded {
						toggleLbl = s.tr("Show fewer resets")
						toggleIcon = kubai.ChevronUp()
					}
					ui.Row(c).FillWidth().Justify(ui.Center).Padding(4, 0, 0, 0).Children(func() {
						btn := ui.ButtonBase(c.Key("sched-agenda-toggle")).Label(toggleLbl).
							Height(26).Padding(0, 12).Gap(5).Radius(999).AlignItems(ui.Center).
							Background(settingsGlassTint(p, 0.42, 0.32)).Border(1, p.BorderSubtle).
							Cursor(ui.CursorPointer).Transition(p.Transition)
						if btn.Hovered() {
							btn.Background(settingsGlassHoverBg(p)).BorderColor(settingsGlassHoverBorder(p))
						}
						btn.Children(func() {
							ui.Text(c, toggleLbl).FontSize(11).FontWeight(540).TextColor(p.TextMuted).SingleLine()
							ui.Icon(c, toggleIcon).FontSize(11).TextColor(p.TextSubtle).Shrink(0)
						}).OnClick(func() {
							s.usageSchedExpanded = !s.usageSchedExpanded
						})
					})
				}
			})
		})
	})
}

// effectiveUsageStats returns daemon-aggregated full-DB stats when available, or seamlessly
// builds the identical telemetry view from the live in-memory snapshot + open sessions.
func (s *desktop) effectiveUsageStats(now time.Time) domain.UsageStats {
	if s.usageStatsLoaded {
		return s.usageStats
	}
	localNow := now.Local()
	today := time.Date(localNow.Year(), localNow.Month(), localNow.Day(), 0, 0, 0, 0, localNow.Location())
	const fallbackTrendDays = 30
	startDay := today.AddDate(0, 0, -(fallbackTrendDays - 1))

	var out domain.UsageStats
	out.Projects = len(s.snapshot.Projects)
	out.Threads = len(s.snapshot.Threads)
	out.Daily = make([]domain.UsageDayBucket, fallbackTrendDays)
	out.HourlyTurns = make([]int, 24)
	out.WeekdayTurns = make([]int, 7)
	dayIdx := make(map[string]int, fallbackTrendDays)
	for i := 0; i < fallbackTrendDays; i++ {
		d := startDay.AddDate(0, 0, i).Format("2006-01-02")
		out.Daily[i] = domain.UsageDayBucket{Date: d}
		dayIdx[d] = i
	}

	threadMap := make(map[string]domain.Thread, len(s.snapshot.Threads))
	regRTs := domain.RegisteredRuntimes()
	rtMap := make(map[string]*domain.RuntimeUsageStat, len(regRTs))
	for _, rtDesc := range regRTs {
		rtMap[rtDesc.ID] = &domain.RuntimeUsageStat{Runtime: rtDesc.ID}
	}
	projMap := make(map[string]*domain.ProjectUsageStat, len(s.snapshot.Projects))
	modelMap := make(map[string]*domain.ModelUsageStat)

	for _, th := range s.snapshot.Threads {
		threadMap[th.ID] = th
		rt := strings.ToLower(strings.TrimSpace(th.Runtime))
		if _, ok := rtMap[rt]; !ok && rt != "" {
			rtMap[rt] = &domain.RuntimeUsageStat{Runtime: rt}
		}
		if r := rtMap[rt]; r != nil {
			r.Threads++
		}
		if th.ProjectID != "" {
			ps := projMap[th.ProjectID]
			if ps == nil {
				ps = &domain.ProjectUsageStat{ProjectID: th.ProjectID}
				projMap[th.ProjectID] = ps
			}
			ps.Threads++
		}
	}

	runDay := make(map[string]string, len(s.snapshot.Runs))
	for _, r := range s.snapshot.Runs {
		ts := r.CreatedAt
		if ts.IsZero() {
			ts = r.StartedAt
		}
		dk := ""
		if !ts.IsZero() {
			dk = ts.Local().Format("2006-01-02")
		}
		runDay[r.ID] = dk
		switch r.State {
		case domain.Completed:
			out.CompletedRuns++
		case domain.Running, domain.Dispatching, domain.Cancelling:
			out.ActiveRuns++
		case domain.Failed, domain.Interrupted:
			out.FailedRuns++
		}
		if !r.StartedAt.IsZero() && !r.FinishedAt.IsZero() && r.FinishedAt.After(r.StartedAt) {
			out.TotalDuration += r.FinishedAt.Sub(r.StartedAt).Milliseconds()
		}
		if r.State != domain.Queued && r.State != domain.Cancelled {
			if idx, ok := dayIdx[dk]; ok {
				out.Daily[idx].Turns++
			}
			if !ts.IsZero() {
				lt := ts.Local()
				out.HourlyTurns[lt.Hour()]++
				wd := (int(lt.Weekday()) + 6) % 7
				out.WeekdayTurns[wd]++
			}
			if th, ok := threadMap[r.ThreadID]; ok {
				rt := strings.ToLower(strings.TrimSpace(th.Runtime))
				if rs := rtMap[rt]; rs != nil {
					rs.Turns++
				}
				if ps := projMap[th.ProjectID]; ps != nil {
					ps.Turns++
				}
				if mID := strings.TrimSpace(th.Model); mID != "" {
					mk := rt + "\x00" + strings.ToLower(mID)
					ms := modelMap[mk]
					if ms == nil {
						ms = &domain.ModelUsageStat{Runtime: rt, Model: mID}
						modelMap[mk] = ms
					}
					ms.Turns++
				}
			}
		}
	}

	var speedSum float64
	var speedCount int
	var usageDurMs int64
	for tid, sv := range s.sessions {
		if sv == nil {
			continue
		}
		usageByRun := make(map[string]domain.UsageMetrics)
		var orphan []domain.UsageMetrics
		for _, e := range sv.history {
			if e.Kind != "usage" {
				continue
			}
			if m, ok := domain.ParseUsage(e.Text); ok {
				if e.RunID != "" {
					usageByRun[e.RunID] = m
				} else {
					orphan = append(orphan, m)
				}
			}
		}
		th := threadMap[tid]
		rt := strings.ToLower(strings.TrimSpace(th.Runtime))
		apply := func(runID string, m domain.UsageMetrics) {
			tot := m.TotalTokens
			if tot == 0 {
				tot = m.InputTokens + m.CacheReadTokens + m.CacheWriteTokens + m.OutputTokens
			}
			out.TotalTokens += tot
			out.InputTokens += m.InputTokens
			out.OutputTokens += m.OutputTokens
			out.CacheReadTokens += m.CacheReadTokens
			out.CacheWriteTokens += m.CacheWriteTokens
			if m.DurationMs > 0 {
				usageDurMs += m.DurationMs
			}
			if m.TokensPerSec > 0 {
				speedSum += m.TokensPerSec
				speedCount++
			}
			dk := runDay[runID]
			if dk == "" {
				dk = today.Format("2006-01-02")
			}
			if idx, ok := dayIdx[dk]; ok {
				out.Daily[idx].TotalTokens += tot
				out.Daily[idx].InputTokens += m.InputTokens
				out.Daily[idx].OutputTokens += m.OutputTokens
				out.Daily[idx].CacheReadTokens += m.CacheReadTokens
				out.Daily[idx].CacheWriteTokens += m.CacheWriteTokens
			}
			if rs := rtMap[rt]; rs != nil {
				rs.TotalTokens += tot
				rs.InputTokens += m.InputTokens
				rs.OutputTokens += m.OutputTokens
				rs.CacheReadTokens += m.CacheReadTokens
				rs.CacheWriteTokens += m.CacheWriteTokens
			}
			if ps := projMap[th.ProjectID]; ps != nil {
				ps.TotalTokens += tot
			}
			if mID := strings.TrimSpace(th.Model); mID != "" {
				mk := rt + "\x00" + strings.ToLower(mID)
				ms := modelMap[mk]
				if ms == nil {
					ms = &domain.ModelUsageStat{Runtime: rt, Model: mID}
					modelMap[mk] = ms
				}
				ms.TotalTokens += tot
				ms.InputTokens += m.InputTokens
				ms.CacheReadTokens += m.CacheReadTokens
				ms.CacheWriteTokens += m.CacheWriteTokens
				if m.TokensPerSec > 0 && ms.AvgTokPerSec == 0 {
					ms.AvgTokPerSec = m.TokensPerSec
				}
			}
		}
		for rid, m := range usageByRun {
			apply(rid, m)
		}
		for _, m := range orphan {
			apply("", m)
		}
	}
	if usageDurMs > out.TotalDuration {
		out.TotalDuration = usageDurMs
	}
	if speedCount > 0 {
		out.AvgTokPerSec = math.Round((speedSum/float64(speedCount))*10) / 10
	}

	for _, rtDesc := range domain.RegisteredRuntimes() {
		if rs := rtMap[rtDesc.ID]; rs != nil {
			out.ByRuntime = append(out.ByRuntime, *rs)
		}
	}
	for _, ms := range modelMap {
		if ms.Turns > 0 || ms.TotalTokens > 0 {
			out.ByModel = append(out.ByModel, *ms)
		}
	}
	sort.Slice(out.ByModel, func(i, j int) bool {
		if out.ByModel[i].TotalTokens != out.ByModel[j].TotalTokens {
			return out.ByModel[i].TotalTokens > out.ByModel[j].TotalTokens
		}
		return out.ByModel[i].Turns > out.ByModel[j].Turns
	})
	for _, ps := range projMap {
		out.ByProject = append(out.ByProject, *ps)
	}
	sort.Slice(out.ByProject, func(i, j int) bool {
		if out.ByProject[i].TotalTokens != out.ByProject[j].TotalTokens {
			return out.ByProject[i].TotalTokens > out.ByProject[j].TotalTokens
		}
		if out.ByProject[i].Turns != out.ByProject[j].Turns {
			return out.ByProject[i].Turns > out.ByProject[j].Turns
		}
		return out.ByProject[i].Threads > out.ByProject[j].Threads
	})
	return out
}

func (s *desktop) settingsUsageTelemetryDeck(c *ui.Context, p palette, narrow bool) {
	now := c.Now()
	stats := s.effectiveUsageStats(now)
	cardShadow := settingsGlassCardShadow(p)

	// Lookup project names for leaderboards & KPI
	projByID := make(map[string]domain.Project, len(s.snapshot.Projects))
	for _, pr := range s.snapshot.Projects {
		projByID[pr.ID] = pr
	}
	topProjName := ""
	if len(stats.ByProject) > 0 {
		if pr, ok := projByID[stats.ByProject[0].ProjectID]; ok {
			topProjName = pr.Name
		}
	}

	// 1. 4-Card KPI Bento Row (2x2 on narrow) — unified frosted silk glass cards
	renderKPI := func(key, label, value, badge, sub string, icon *ui.SVG, icCol, badgeFg, badgeBg ui.Color, extra func()) {
		ui.Column(c.Key(key)).Grow(1).Basis(0).MinWidth(0).Padding(13, 15).Gap(6).Radius(14).Clip().
			Material(settingsGlassCardMaterial(p)).Border(1, settingsGlassCardBorder(p)).
			Shadow(0, 2, 10, 0, cardShadow).Children(func() {
			ui.Row(c).FillWidth().AlignItems(ui.Center).Justify(ui.SpaceBetween).Gap(6).Children(func() {
				ui.Text(c, label).FontSize(11.5).FontWeight(540).TextColor(p.TextMuted).SingleLine().Ellipsis("…")
				ui.Box(c).Size(26, 26).Radius(8).Center().Shrink(0).
					Background(icCol.Alpha(0.11)).Border(1, icCol.Alpha(0.20)).Children(func() {
					ui.Icon(c, icon).FontSize(12.5).TextColor(icCol)
				})
			})
			ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
				ui.Text(c, value).FontSize(22).FontWeight(680).FontFeatures("tnum").TextColor(p.Text).SingleLine()
				if badge != "" {
					ui.Row(c).Height(19).Padding(0, 6).Radius(999).AlignItems(ui.Center).Shrink(0).
						Background(badgeBg).Children(func() {
						ui.Text(c, badge).FontSize(10).FontWeight(600).FontFeatures("tnum").TextColor(badgeFg).SingleLine()
					})
				}
			})
			if extra != nil {
				extra()
			}
			if sub != "" {
				ui.Text(c, sub).FontSize(11).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
			}
		})
	}

	globalHitPct, hasGlobalCache := domain.CacheHitRate(stats.InputTokens, stats.CacheReadTokens, stats.CacheWriteTokens)
	tokVal := "—"
	if stats.TotalTokens > 0 {
		tokVal = formatTokenCount(stats.TotalTokens)
	}
	tokBadge := ""
	tokBadgeFg, tokBadgeBg := p.TextMuted, p.Surface
	if hasGlobalCache {
		if s.isZH() {
			tokBadge = fmt.Sprintf("命中 %.1f%%", globalHitPct)
		} else {
			tokBadge = fmt.Sprintf("%.1f%% hit", globalHitPct)
		}
		if globalHitPct >= 50 {
			tokBadgeFg, tokBadgeBg = p.Success, p.SuccessSurface
		}
	}
	tokSub := s.tr("No runs recorded yet")
	if hasGlobalCache {
		tokSub = fmt.Sprintf("%s %s · %s %s · %s %s",
			s.tr("Read"), formatTokenCount(stats.CacheReadTokens),
			s.tr("In"), formatTokenCount(stats.InputTokens),
			s.tr("Out"), formatTokenCount(stats.OutputTokens))
	} else if stats.InputTokens > 0 || stats.OutputTokens > 0 {
		tokSub = fmt.Sprintf("%s %s · %s %s", s.tr("In"), formatTokenCount(stats.InputTokens), s.tr("Out"), formatTokenCount(stats.OutputTokens))
	} else if stats.TotalTokens > 0 {
		tokSub = s.tr("Tracked tokens")
	}

	turnsSub := fmt.Sprintf("%d %s", stats.Threads, s.tr("Conversation"))
	if stats.ActiveRuns > 0 {
		turnsSub += fmt.Sprintf(" · %d %s", stats.ActiveRuns, s.tr("Active"))
	}

	speedVal := "—"
	if stats.AvgTokPerSec > 0 {
		speedVal = fmt.Sprintf("%.1f tok/s", stats.AvgTokPerSec)
	}
	speedSub := s.tr("Waiting for timed runs")
	if stats.TotalDuration > 0 {
		speedSub = s.tr("Total runtime") + " " + formatWorkDuration(time.Duration(stats.TotalDuration)*time.Millisecond, s.isZH(), false)
	}

	projSub := fmt.Sprintf("%d %s", stats.Threads, s.tr("Conversation"))
	if topProjName != "" {
		projSub = s.tr("Most active") + " · " + topProjName
	}

	tokRatioBar := func() {
		if hasGlobalCache {
			sum := float32(stats.CacheReadTokens + stats.CacheWriteTokens + stats.InputTokens + stats.OutputTokens)
			if sum <= 0 {
				return
			}
			ui.Row(c).FillWidth().Height(3.5).Radius(2).Gap(1.5).Background(settingsGlassTrackBg(p)).Clip().Children(func() {
				if stats.CacheReadTokens > 0 {
					ui.Box(c).FillHeight().WidthPercent((float32(stats.CacheReadTokens) / sum) * 100).Radius(2).Background(p.Success)
				}
				if stats.CacheWriteTokens > 0 {
					ui.Box(c).FillHeight().WidthPercent((float32(stats.CacheWriteTokens) / sum) * 100).Radius(2).Background(p.Warning)
				}
				if stats.InputTokens > 0 {
					ui.Box(c).FillHeight().WidthPercent((float32(stats.InputTokens) / sum) * 100).Radius(2).Background(p.Accent)
				}
				if stats.OutputTokens > 0 {
					ui.Box(c).FillHeight().Grow(1).Radius(2).Background(p.Info)
				}
			})
			return
		}
		if stats.InputTokens <= 0 || stats.OutputTokens <= 0 {
			return
		}
		sum := float32(stats.InputTokens + stats.OutputTokens)
		inPct := (float32(stats.InputTokens) / sum) * 100
		ui.Row(c).FillWidth().Height(3.5).Radius(2).Gap(1.5).Background(settingsGlassTrackBg(p)).Clip().Children(func() {
			ui.Box(c).FillHeight().WidthPercent(inPct).Radius(2).Background(p.Accent)
			ui.Box(c).FillHeight().Grow(1).Radius(2).Background(ui.Hex("#10B981"))
		})
	}

	if narrow {
		ui.Column(c).FillWidth().Gap(10).Children(func() {
			ui.Row(c).FillWidth().Gap(10).AlignItems(ui.Stretch).Children(func() {
				renderKPI("kpi-tokens", s.tr("Total tokens"), tokVal, tokBadge, tokSub, kubai.Sparkles(), p.Accent, tokBadgeFg, tokBadgeBg, tokRatioBar)
				renderKPI("kpi-turns", s.tr("Completed turns"), fmt.Sprint(stats.CompletedRuns), "", turnsSub, kubai.Layers(), ui.Hex("#10B981"), p.TextMuted, p.Surface, nil)
			})
			ui.Row(c).FillWidth().Gap(10).AlignItems(ui.Stretch).Children(func() {
				renderKPI("kpi-speed", s.tr("Avg speed"), speedVal, "", speedSub, kubai.Zap(), p.Warning, p.TextMuted, p.Surface, nil)
				renderKPI("kpi-proj", s.tr("Active project"), fmt.Sprint(stats.Projects), "", projSub, kubai.FolderKanban(), p.IconMuted, p.TextMuted, p.Surface, nil)
			})
		})
	} else {
		ui.Row(c).FillWidth().Gap(10).AlignItems(ui.Stretch).Children(func() {
			renderKPI("kpi-tokens", s.tr("Total tokens"), tokVal, tokBadge, tokSub, kubai.Sparkles(), p.Accent, tokBadgeFg, tokBadgeBg, tokRatioBar)
			renderKPI("kpi-turns", s.tr("Completed turns"), fmt.Sprint(stats.CompletedRuns), "", turnsSub, kubai.Layers(), ui.Hex("#10B981"), p.TextMuted, p.Surface, nil)
			renderKPI("kpi-speed", s.tr("Avg speed"), speedVal, "", speedSub, kubai.Zap(), p.Warning, p.TextMuted, p.Surface, nil)
			renderKPI("kpi-proj", s.tr("Active project"), fmt.Sprint(stats.Projects), "", projSub, kubai.FolderKanban(), p.IconMuted, p.TextMuted, p.Surface, nil)
		})
	}

	// 2. 2-Column Analytics Bento: Left = Interactive Activity Trend Card | Right = Agent Composition
	analyticsRow := ui.Row(c).FillWidth().Gap(12).AlignItems(ui.Stretch)
	if narrow {
		analyticsRow.Column()
	}
	analyticsRow.Children(func() {
		// Left Card: Interactive 7d/14d/30d Activity Trend + Avg Line + Summary Strip + Token Breakdown + Rhythm
		trendCard := ui.Column(c.Key("usage-trend-card")).Padding(15, 16).Gap(10).Radius(14).Clip().
			Material(settingsGlassCardMaterial(p)).Border(1, settingsGlassCardBorder(p)).Shadow(0, 2, 10, 0, cardShadow)
		if !narrow {
			trendCard.Grow(14).Basis(0).MinWidth(0)
		} else {
			trendCard.FillWidth()
		}
		trendCard.Children(func() {
			windowDays := s.usageTrendDays
			if windowDays != 7 && windowDays != 14 && windowDays != 30 {
				windowDays = 14
			}
			rangeIdx := 1
			switch windowDays {
			case 7:
				rangeIdx = 0
			case 30:
				rangeIdx = 2
			}
			window := usageWindowBuckets(stats.Daily, windowDays, now)
			byTokens := s.usageTrendMetric == 1
			summary := computeUsageTrendSummary(window, stats.Daily, byTokens)
			maxVal := summary.maxVal
			avgVal := summary.avgTurns
			if byTokens {
				avgVal = summary.avgTokens
			}

			trendTitle := s.tr("14-day activity")
			switch windowDays {
			case 7:
				trendTitle = s.tr("7-day activity")
			case 30:
				trendTitle = s.tr("30-day activity")
			}

			if s.usageHoveredDay >= len(window) {
				s.usageHoveredDay = -1
			}

			// Header: Dynamic title + hover readout + [7d|14d|30d] & [Turns|Tokens] segmented controls
			headerRow := ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8)
			if narrow {
				headerRow.Wrap()
			}
			headerRow.Children(func() {
				ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
					ui.Text(c, trendTitle).FontSize(13.5).FontWeight(650).TextColor(p.Text).SingleLine()
					readout := s.tr("Hover bar to inspect")
					if s.usageHoveredDay >= 0 && s.usageHoveredDay < len(window) {
						db := window[s.usageHoveredDay]
						dateLbl := shortUsageDate(db.Date)
						if s.usageHoveredDay == len(window)-1 {
							dateLbl = s.tr("Today") + " " + dateLbl
						}
						if db.TotalTokens > 0 {
							readout = fmt.Sprintf("%s · %d %s · %s tok", dateLbl, db.Turns, s.tr("Turns"), formatTokenCount(db.TotalTokens))
							if dayHit, ok := domain.CacheHitRate(db.InputTokens, db.CacheReadTokens, db.CacheWriteTokens); ok {
								readout += fmt.Sprintf(" · %s %.1f%%", s.tr("Hit"), dayHit)
							}
						} else {
							readout = fmt.Sprintf("%s · %d %s", dateLbl, db.Turns, s.tr("Turns"))
						}
					}
					ui.Text(c, readout).FontSize(11).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
				})

				ui.Row(c).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
					settingsGlassSegmented(c, p, "trend-range", []string{s.tr("7d"), s.tr("14d"), s.tr("30d")}, rangeIdx, func(rIdx int) {
						switch rIdx {
						case 0:
							s.usageTrendDays = 7
						case 2:
							s.usageTrendDays = 30
						default:
							s.usageTrendDays = 14
						}
						s.usageHoveredDay = -1
					})
					settingsGlassSegmented(c, p, "trend-metric", []string{s.tr("Turns"), s.tr("Tokens")}, s.usageTrendMetric, func(mIdx int) {
						s.usageTrendMetric = mIdx
					})
				})
			})

			// Interactive rounded bar chart with dashed Avg reference line & finite staggered entrance (0 FPS at idle)
			reduceMotion := s.reduceMotion(c)
			const barEnterDur = 360 * time.Millisecond
			chartBox := ui.Box(c.Key("usage-trend-chart")).FillWidth().Grow(1).MinHeight(124)
			chartBox.Draw(func(pt *ui.Painter, r ui.Rect) {
				if r.W <= 20 || r.H <= 20 {
					return
				}
				topY := r.Y + 8
				botY := r.Y + r.H - 2
				midY := (topY + botY) / 2
				pt.Line(r.X, topY, r.X+r.W, topY, 1, p.BorderSubtle.Alpha(0.55))
				pt.Line(r.X, midY, r.X+r.W, midY, 1, p.BorderSubtle.Alpha(0.45))
				pt.Line(r.X, botY, r.X+r.W, botY, 1, p.BorderSubtle)
				if maxVal > 0 {
					var maxLbl string
					if byTokens {
						maxLbl = formatTokenCount(int64(maxVal))
					} else {
						maxLbl = fmt.Sprintf("%.0f", maxVal)
					}
					pt.Text(r.X+2, topY+2, maxLbl, 9.5, p.TextSubtle.Alpha(0.85))
				}
				// Subtle dashed average reference line
				if maxVal > 0 && avgVal > 0 {
					avgFrac := clamp01(float32(avgVal / maxVal))
					avgY := botY - (botY-topY)*avgFrac
					const dashW, gapW = float32(4), float32(4)
					dashCol := p.Accent.Alpha(0.48)
					for x := r.X; x < r.X+r.W; x += dashW + gapW {
						endX := min(x+dashW, r.X+r.W)
						pt.Line(x, avgY, endX, avgY, 1, dashCol)
					}
					avgLbl := fmt.Sprintf("%s %s", s.tr("Avg"), formatUsageAvg(avgVal, byTokens))
					lblW := float32(len(avgLbl))*5.4 + 6
					lblX := max(r.X+40, r.X+r.W-lblW)
					lblY := avgY - 12
					if lblY < topY+1 {
						lblY = avgY + 2
					}
					pt.Text(lblX, lblY, avgLbl, 9.5, p.Accent.Alpha(0.88))
				}
			})

			barGap := float32(5)
			maxBarW := float32(22)
			barRad := float32(4)
			switch windowDays {
			case 7:
				barGap = 8
				maxBarW = 30
				barRad = 5
			case 30:
				barGap = 2.5
				maxBarW = 12
				barRad = 2.5
			}

			hoveredThisFrame := -1
			chartBox.Children(func() {
				ui.Row(c).Fill().Padding(10, 4, 2, 4).Gap(barGap).AlignItems(ui.Stretch).Children(func() {
					for i, d := range window {
						dayIdx := i
						dayVal := float64(d.Turns)
						if byTokens {
							dayVal = float64(d.TotalTokens)
						}
						frac := float32(0)
						if maxVal > 0 && dayVal > 0 {
							frac = float32(dayVal / maxVal)
						}
						isToday := dayIdx == len(window)-1
						barSlot := ui.Box(c.Key(fmt.Sprintf("trend-day-%d-%d", windowDays, dayIdx))).Grow(1).Basis(0).FillHeight().Cursor(ui.CursorPointer)
						isHov := barSlot.Hovered()
						if isHov {
							hoveredThisFrame = dayIdx
						}
						shownFrac := barSlot.AnimateTo("h", frac, hudBarAnim)
						delay := time.Duration(min(dayIdx, 14)) * 14 * time.Millisecond
						barSlot.Draw(func(pt *ui.Painter, r ui.Rect) {
							v := shownFrac
							if !reduceMotion && !s.quotaCockpitEntered.IsZero() {
								elapsed := pt.Now().Sub(s.quotaCockpitEntered) - delay
								if elapsed < barEnterDur {
									t := float64(0)
									if elapsed > 0 {
										t = float64(elapsed) / float64(barEnterDur)
									}
									inv := 1.0 - t
									v = shownFrac * float32(1.0-inv*inv*inv)
									pt.AnimationFrameRate(60)
								}
							}
							if isHov {
								pt.Fill(ui.Rect{X: r.X - 1, Y: r.Y, W: r.W + 2, H: r.H}, p.Accent.Alpha(0.08), 5)
							}
							barW := min(r.W, maxBarW)
							bx := r.X + (r.W-barW)/2
							if v <= 0.005 {
								pt.Fill(ui.Rect{X: bx, Y: r.Y + r.H - 3, W: barW, H: 3}, p.BorderSubtle.Alpha(0.75), 1.5)
								return
							}
							bh := max(float32(5), (r.H-4)*v)
							col := p.Accent.Alpha(0.58)
							if isToday || isHov {
								col = p.Accent
							}
							pt.Fill(ui.Rect{X: bx, Y: r.Y + r.H - bh, W: barW, H: bh}, col, barRad)
						})
					}
				})
			})
			s.usageHoveredDay = hoveredThisFrame

			// Clean 3-tick date axis aligned with start, midpoint, and today
			if len(window) >= 3 {
				d0 := shortUsageDate(window[0].Date)
				dMid := shortUsageDate(window[len(window)/2].Date)
				ui.Row(c).FillWidth().Justify(ui.SpaceBetween).Padding(0, 4).Children(func() {
					ui.Text(c, d0).FontSize(10).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine()
					ui.Text(c, dMid).FontSize(10).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine()
					ui.Text(c, s.tr("Today")).FontSize(10).FontWeight(600).TextColor(p.Accent).SingleLine()
				})
			}

			// Module 1: 4-Column Period Summary Strip (Total | Daily Avg + Delta | Peak | Active Days + Streak)
			ui.Row(c.Key("usage-trend-summary")).FillWidth().Padding(9, 2, 0, 2).Gap(10).
				BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle).AlignItems(ui.Start).Children(func() {
				renderMetric := func(key, title, val, pill string, pillFg, pillBg ui.Color, sub string) {
					ui.Column(c.Key(key)).Grow(1).Basis(0).MinWidth(0).Gap(2).Children(func() {
						ui.Text(c, title).FontSize(10.5).FontWeight(520).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
						ui.Row(c).Gap(5).AlignItems(ui.Center).Children(func() {
							ui.Text(c, val).Font(p.CodeFont).FontFeatures("tnum").FontSize(13.5).FontWeight(650).TextColor(p.Text).SingleLine()
							if pill != "" {
								ui.Row(c).Height(16).Padding(0, 5).Radius(999).AlignItems(ui.Center).Shrink(0).Background(pillBg).Children(func() {
									ui.Text(c, pill).Font(p.CodeFont).FontFeatures("tnum").FontSize(9.5).FontWeight(620).TextColor(pillFg).SingleLine()
								})
							}
						})
						if sub != "" {
							ui.Text(c, sub).FontSize(10).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
						}
					})
				}

				totalStr := fmt.Sprintf("%d", summary.totalTurns)
				totalSub := fmt.Sprintf("%s tok", formatTokenCount(summary.totalTokens))
				if byTokens {
					totalStr = formatTokenCount(summary.totalTokens)
					if summary.totalTokens == 0 {
						totalStr = "0"
					}
					totalSub = fmt.Sprintf("%d %s", summary.totalTurns, s.tr("Turns"))
				}
				renderMetric("trend-sum-total", s.tr("Period total"), totalStr, "", p.TextMuted, p.Surface, totalSub)

				avgStr := formatUsageAvg(avgVal, byTokens)
				deltaPill := ""
				deltaFg, deltaBg := p.TextMuted, p.Surface
				if summary.hasDelta {
					pct := int(math.Round(summary.deltaPct))
					if pct > 0 {
						deltaPill = fmt.Sprintf("↑%d%%", pct)
						deltaFg, deltaBg = p.Success, p.SuccessSurface
					} else if pct < 0 {
						deltaPill = fmt.Sprintf("↓%d%%", -pct)
						deltaFg, deltaBg = p.Warning, p.WarningSurface
					} else {
						deltaPill = "0%"
					}
				}
				avgSub := "/" + s.tr("d")
				renderMetric("trend-sum-avg", s.tr("Daily avg"), avgStr, deltaPill, deltaFg, deltaBg, avgSub)

				peakStr := "—"
				peakSub := ""
				if summary.maxVal > 0 {
					if byTokens {
						peakStr = formatTokenCount(int64(summary.maxVal))
					} else {
						peakStr = fmt.Sprintf("%.0f", summary.maxVal)
					}
					if summary.peakIdx == len(window)-1 {
						peakSub = s.tr("Today")
					} else {
						peakSub = shortUsageDate(summary.peakDate)
					}
				}
				renderMetric("trend-sum-peak", s.tr("Peak"), peakStr, "", p.TextMuted, p.Surface, peakSub)

				activeStr := fmt.Sprintf("%d/%d", summary.activeDays, len(window))
				streakPill := ""
				if summary.streakDays >= 2 {
					streakPill = fmt.Sprintf(s.tr("%d-day streak"), summary.streakDays)
				}
				renderMetric("trend-sum-active", s.tr("Active days"), activeStr, streakPill, p.Accent, p.AccentSurface, "")
			})

			// Module 2: Hover-Linked Token Breakdown & Cache Hit Proportion Bar
			var bkRead, bkWrite, bkIn, bkOut, bkTotal int64
			bkTitle := fmt.Sprintf("%s · %s", s.tr("Token breakdown"), s.tr(fmt.Sprintf("%dd", windowDays)))
			if s.usageHoveredDay >= 0 && s.usageHoveredDay < len(window) {
				db := window[s.usageHoveredDay]
				bkRead, bkWrite, bkIn, bkOut, bkTotal = db.CacheReadTokens, db.CacheWriteTokens, db.InputTokens, db.OutputTokens, db.TotalTokens
				dateLbl := shortUsageDate(db.Date)
				if s.usageHoveredDay == len(window)-1 {
					dateLbl = s.tr("Today") + " " + dateLbl
				}
				bkTitle = fmt.Sprintf("%s · %s", s.tr("Day breakdown"), dateLbl)
			} else {
				for _, d := range window {
					bkRead += d.CacheReadTokens
					bkWrite += d.CacheWriteTokens
					bkIn += d.InputTokens
					bkOut += d.OutputTokens
					bkTotal += d.TotalTokens
				}
			}
			bkSum := bkRead + bkWrite + bkIn + bkOut
			bkHit, bkHasCache := domain.CacheHitRate(bkIn, bkRead, bkWrite)

			ui.Column(c.Key("usage-trend-token-breakdown")).FillWidth().Padding(9, 2, 0, 2).Gap(6).
				BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle).Children(func() {
				ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Wrap().Children(func() {
					ui.Text(c, bkTitle).FontSize(11).FontWeight(580).TextColor(p.TextMuted).SingleLine()
					if bkHasCache {
						hitFg, hitBg := p.TextMuted, p.Surface
						if bkHit >= 50 {
							hitFg, hitBg = p.Success, p.SuccessSurface
						}
						ui.Row(c).Height(17).Padding(0, 6).Radius(999).AlignItems(ui.Center).Shrink(0).Background(hitBg).Children(func() {
							ui.Text(c, fmt.Sprintf("%s %.1f%%", s.tr("Cache hit"), bkHit)).
								Font(p.CodeFont).FontFeatures("tnum").FontSize(10).FontWeight(600).TextColor(hitFg).SingleLine()
						})
					}
					ui.Spacer(c)
					if bkSum > 0 {
						legendItem := func(col ui.Color, lbl string, v int64) {
							if v <= 0 {
								return
							}
							ui.Row(c).Gap(4).AlignItems(ui.Center).Shrink(0).Children(func() {
								ui.Box(c).Size(6, 6).Radius(3).Background(col).Shrink(0)
								ui.Text(c, fmt.Sprintf("%s %s", lbl, formatTokenCount(v))).
									Font(p.CodeFont).FontFeatures("tnum").FontSize(10).TextColor(p.TextSubtle).SingleLine()
							})
						}
						ui.Row(c).Gap(8).AlignItems(ui.Center).Wrap().Children(func() {
							legendItem(p.Success, s.tr("Cache read"), bkRead)
							legendItem(p.Warning, s.tr("Cache write"), bkWrite)
							legendItem(p.Accent, s.tr("In"), bkIn)
							legendItem(p.Info, s.tr("Out"), bkOut)
						})
					} else if bkTotal > 0 {
						ui.Text(c, formatTokenCount(bkTotal)+" tok").Font(p.CodeFont).FontFeatures("tnum").FontSize(10).TextColor(p.TextSubtle).SingleLine()
					} else {
						ui.Text(c, s.tr("No token data")).FontSize(10).TextColor(p.TextSubtle).SingleLine()
					}
				})

				ui.Row(c.Key("usage-trend-token-bar")).FillWidth().Height(5).Radius(2.5).Gap(1.5).Background(settingsGlassTrackBg(p)).Clip().Children(func() {
					if bkSum > 0 {
						den := float32(bkSum)
						if bkRead > 0 {
							ui.Box(c).FillHeight().WidthPercent((float32(bkRead) / den) * 100).Radius(2.5).Background(p.Success)
						}
						if bkWrite > 0 {
							ui.Box(c).FillHeight().WidthPercent((float32(bkWrite) / den) * 100).Radius(2.5).Background(p.Warning)
						}
						if bkIn > 0 {
							ui.Box(c).FillHeight().WidthPercent((float32(bkIn) / den) * 100).Radius(2.5).Background(p.Accent)
						}
						if bkOut > 0 {
							ui.Box(c).FillHeight().Grow(1).Radius(2.5).Background(p.Info)
						}
					}
				})
			})

			// Module 3: Activity Rhythm Strip — 24h Hourly Spark-Bars | Mon–Sun Weekday Bars
			s.renderUsageActivityRhythm(c, p, stats, window, narrow)
		})

		// Right Card: Agent Usage Composition (Multi-segment stacked bar + rich per-agent rows)
		agentCard := ui.Column(c.Key("usage-agent-card")).Padding(15, 16).Gap(12).Radius(14).Clip().
			Material(settingsGlassCardMaterial(p)).Border(1, settingsGlassCardBorder(p)).Shadow(0, 2, 10, 0, cardShadow)
		if !narrow {
			agentCard.Grow(10).Basis(0).MinWidth(0)
		} else {
			agentCard.FillWidth()
		}
		agentCard.Children(func() {
			useTokens := s.usageAgentMetric == 0 && stats.TotalTokens > 0
			activeAgentIdx := 1
			if useTokens {
				activeAgentIdx = 0
			}
			ui.Row(c).FillWidth().AlignItems(ui.Center).Justify(ui.SpaceBetween).Gap(8).Children(func() {
				ui.Text(c, s.tr("Agent composition")).FontSize(13.5).FontWeight(650).TextColor(p.Text).SingleLine()
				settingsGlassSegmented(c, p, "agent-metric", []string{s.tr("Tokens"), s.tr("Conversation")}, activeAgentIdx, func(mIdx int) {
					s.usageAgentMetric = mIdx
				})
			})

			var denom float64
			for _, rs := range stats.ByRuntime {
				if useTokens {
					denom += float64(rs.TotalTokens)
				} else {
					denom += float64(rs.Threads)
				}
			}

			// Single crisp multi-segment stacked proportion bar (paint-only continuous GPU interpolation on Threads <-> Tokens)
			reduceMotion := s.reduceMotion(c)
			instant := s.themeWave.active
			stackBar := ui.Box(c.Key("usage-agent-stacked-bar")).FillWidth().Height(9).Radius(5).Background(settingsGlassTrackBg(p)).Clip()
			segAnim := ui.Animation{Duration: hudChartAnimDur, Ease: motion.SoftEase}
			type stackedSeg struct {
				pct float32
				col ui.Color
			}
			segs := make([]stackedSeg, 0, len(stats.ByRuntime))
			segVals := make([]float32, 0, len(stats.ByRuntime))
			segInFlight := false
			for _, rs := range stats.ByRuntime {
				val := float64(rs.Threads)
				if useTokens {
					val = float64(rs.TotalTokens)
				}
				targetPct := float32(0)
				if denom > 0 && val > 0 {
					targetPct = float32((val / denom) * 100)
				}
				segKey := "seg-" + rs.Runtime
				var animPct float32
				if reduceMotion || instant {
					animPct = stackBar.Jump(segKey, targetPct)
				} else {
					animPct = stackBar.AnimateTo(segKey, targetPct, segAnim)
					if !stackBar.Settled(segKey) {
						segInFlight = true
					}
				}
				segs = append(segs, stackedSeg{pct: animPct, col: agentBrandHue(p, rs.Runtime)})
				segVals = append(segVals, animPct)
			}
			emitHUDContinuity("usage-agent-stacked-bar", hudContinuitySnapshot{
				Values:       segVals,
				InFlight:     segInFlight,
				ReduceMotion: reduceMotion,
			})
			stackBar.Draw(func(pt *ui.Painter, r ui.Rect) {
				if r.W <= 1 || r.H <= 1 {
					return
				}
				var visible []stackedSeg
				var sumPct float32
				for _, sg := range segs {
					if sg.pct > 0.05 {
						visible = append(visible, sg)
						sumPct += sg.pct
					}
				}
				if len(visible) == 0 || sumPct <= 0.05 {
					return
				}
				const segGap = float32(2)
				totalGap := segGap * float32(len(visible)-1)
				availW := max(float32(0), r.W-totalGap)
				x := r.X
				for i, sg := range visible {
					w := availW * (sg.pct / sumPct)
					if i == len(visible)-1 {
						w = max(float32(0), r.X+r.W-x)
					}
					if w > 0.5 {
						pt.Fill(ui.Rect{X: x, Y: r.Y, W: w, H: r.H}, sg.col, 3)
					}
					x += w + segGap
				}
			})

			// Clean per-agent detail rows
			ui.Column(c).FillWidth().Gap(2).Children(func() {
				for i, rs := range stats.ByRuntime {
					val := float64(rs.Threads)
					if useTokens {
						val = float64(rs.TotalTokens)
					}
					pct := 0
					if denom > 0 && val > 0 {
						pct = int(math.Round((val / denom) * 100))
					}
					hue := agentBrandHue(p, rs.Runtime)
					row := ui.Row(c).FillWidth().Padding(8, 2).Gap(8).AlignItems(ui.Center)
					if i < len(stats.ByRuntime)-1 {
						row.BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle)
					}
					row.Children(func() {
						ui.Box(c).Size(7, 7).Radius(4).Background(hue).Shrink(0)
						runtimeLogo(c, rs.Runtime, 15)
						ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
							ui.Text(c, runtimeName(rs.Runtime)).FontSize(12.5).FontWeight(580).TextColor(p.Text).SingleLine().Ellipsis("…")
							sub := fmt.Sprintf("%d %s · %d %s", rs.Turns, s.tr("Turns"), rs.Threads, s.tr("Conversation"))
							if rs.AvgTokPerSec > 0 {
								sub += fmt.Sprintf(" · %.0f tok/s", math.Round(rs.AvgTokPerSec))
							}
							if rtHit, ok := domain.CacheHitRate(rs.InputTokens, rs.CacheReadTokens, rs.CacheWriteTokens); ok {
								sub += fmt.Sprintf(" · %s %.0f%%", s.tr("Hit"), math.Round(rtHit))
							}
							ui.Text(c, sub).FontSize(10.5).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
						})
						valTxt := fmt.Sprintf("%d", rs.Threads)
						if useTokens {
							if rs.TotalTokens > 0 {
								valTxt = formatTokenCount(rs.TotalTokens)
							} else {
								valTxt = "0"
							}
						}
						ui.Column(c).AlignItems(ui.End).Gap(1).Shrink(0).Children(func() {
							applyNumericContentTransition(
								ui.Text(c.Key("usage-agent-val-"+rs.Runtime), valTxt).Font(p.CodeFont).FontFeatures("tnum").FontSize(12.5).FontWeight(640).TextColor(p.Text).SingleLine(),
								reduceMotion, instant,
							)
							applyNumericContentTransition(
								ui.Text(c.Key("usage-agent-pct-"+rs.Runtime), fmt.Sprintf("%d%%", pct)).Font(p.CodeFont).FontFeatures("tnum").FontSize(10.5).TextColor(p.TextSubtle).SingleLine(),
								reduceMotion, instant,
							)
						})
					})
				}
			})
		})
	})

	// 3. Bottom Leaderboards: Project Activity + Top Models (2-column when models exist)
	hasProjects := len(s.snapshot.Projects) > 0
	hasModels := len(stats.ByModel) > 0
	if !hasProjects && !hasModels {
		return
	}

	projStatsByID := make(map[string]domain.ProjectUsageStat, len(stats.ByProject))
	var maxProjScore float64
	for _, ps := range stats.ByProject {
		projStatsByID[ps.ProjectID] = ps
		score := float64(ps.TotalTokens)
		if score == 0 {
			score = float64(ps.Turns*100 + ps.Threads)
		}
		if score > maxProjScore {
			maxProjScore = score
		}
	}

	leaderRow := ui.Row(c).FillWidth().Gap(12).AlignItems(ui.Stretch)
	if narrow || !hasProjects || !hasModels {
		leaderRow.Column()
	}
	leaderRow.Children(func() {
		if hasProjects {
			pCard := ui.Column(c.Key("usage-projects-card")).Padding(15, 16).Gap(10).Radius(14).Clip().
				Material(settingsGlassCardMaterial(p)).Border(1, settingsGlassCardBorder(p)).Shadow(0, 2, 10, 0, cardShadow)
			if !narrow && hasModels {
				pCard.Grow(12).Basis(0).MinWidth(0)
			} else {
				pCard.FillWidth()
			}
			pCard.Children(func() {
				ui.Row(c).FillWidth().AlignItems(ui.Center).Justify(ui.SpaceBetween).Children(func() {
					ui.Text(c, s.tr("Project activity")).FontSize(13.5).FontWeight(650).TextColor(p.Text).SingleLine()
					ui.Text(c, fmt.Sprintf("%d", len(s.snapshot.Projects))).Font(p.CodeFont).FontFeatures("tnum").
						FontSize(11).TextColor(p.TextSubtle).SingleLine()
				})

				// Sort projects by activity descending
				orderedProjs := append([]domain.Project(nil), s.snapshot.Projects...)
				sort.SliceStable(orderedProjs, func(i, j int) bool {
					a, b := projStatsByID[orderedProjs[i].ID], projStatsByID[orderedProjs[j].ID]
					if a.TotalTokens != b.TotalTokens {
						return a.TotalTokens > b.TotalTokens
					}
					if a.Turns != b.Turns {
						return a.Turns > b.Turns
					}
					return a.Threads > b.Threads
				})

				ui.Column(c).FillWidth().Gap(2).Children(func() {
					for i, pr := range orderedProjs {
						proj := pr
						ps := projStatsByID[proj.ID]
						score := float64(ps.TotalTokens)
						if score == 0 {
							score = float64(ps.Turns*100 + ps.Threads)
						}
						pct := float32(0)
						if maxProjScore > 0 && score > 0 {
							pct = float32((score / maxProjScore) * 100)
						}
						row := ui.Row(c).FillWidth().Padding(9, 2).Gap(10).AlignItems(ui.Center)
						if i < len(orderedProjs)-1 {
							row.BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle)
						}
						row.Children(func() {
							projectBadge(c, proj, p.Dark, 24)
							ui.Column(c).Grow(1).MinWidth(0).Gap(3).Children(func() {
								ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
									ui.Text(c, proj.Name).FontSize(12.5).FontWeight(580).TextColor(p.Text).SingleLine().Ellipsis("…").MinWidth(0)
									branchLbl := proj.Branch
									if branchLbl == "" {
										branchLbl = s.tr("Local folder")
									}
									ui.Row(c).Height(18).Padding(0, 6).Gap(3).Radius(999).AlignItems(ui.Center).Shrink(0).
										Background(settingsGlassTint(p, 0.50, 0.38)).Border(1, p.BorderSubtle).Children(func() {
										if proj.Branch != "" {
											ui.Icon(c, kubai.GitBranch()).FontSize(10).TextColor(p.TextSubtle).Shrink(0)
										} else {
											ui.Icon(c, kubai.Folder()).FontSize(10).TextColor(p.TextSubtle).Shrink(0)
										}
										ui.Text(c, branchLbl).Font(p.CodeFont).FontSize(10).TextColor(p.TextMuted).SingleLine()
									})
								})
								ui.Row(c).FillWidth().Height(4).Radius(2).Background(settingsGlassTrackBg(p)).Clip().Children(func() {
									if pct > 0 {
										bar := ui.Box(c).FillHeight().WidthPercent(max(float32(4), pct)).Radius(2)
										if p.Nebula {
											bar.Draw(func(pt *ui.Painter, r ui.Rect) {
												pt.FillGradient(r, ui.LinearGradient{
													Angle: 90,
													Stops: []ui.GradientStop{
														{Color: p.SendGrad[0], At: 0},
														{Color: p.SendGrad[1], At: 1},
													},
												}, 2)
											})
										} else {
											bar.Background(p.Accent.Alpha(0.75))
										}
									}
								})
							})
							ui.Column(c).AlignItems(ui.End).Gap(1).Shrink(0).Children(func() {
								topVal := fmt.Sprintf("%d %s", ps.Threads, s.tr("Conversation"))
								if ps.TotalTokens > 0 {
									topVal = formatTokenCount(ps.TotalTokens) + " tok"
								}
								ui.Text(c, topVal).Font(p.CodeFont).FontFeatures("tnum").FontSize(12).FontWeight(620).TextColor(p.Text).SingleLine()
								ui.Text(c, fmt.Sprintf("%d %s · %d %s", ps.Turns, s.tr("Turns"), ps.Threads, s.tr("Conversation"))).
									FontSize(10.5).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine()
							})
						})
					}
				})
			})
		}

		if hasModels {
			mCard := ui.Column(c.Key("usage-models-card")).Padding(15, 16).Gap(10).Radius(14).Clip().
				Material(settingsGlassCardMaterial(p)).Border(1, settingsGlassCardBorder(p)).Shadow(0, 2, 10, 0, cardShadow)
			if !narrow && hasProjects {
				mCard.Grow(10).Basis(0).MinWidth(0)
			} else {
				mCard.FillWidth()
			}
			mCard.Children(func() {
				limit := min(5, len(stats.ByModel))
				ui.Row(c).FillWidth().AlignItems(ui.Center).Justify(ui.SpaceBetween).Children(func() {
					ui.Text(c, s.tr("Top models")).FontSize(13.5).FontWeight(650).TextColor(p.Text).SingleLine()
					ui.Text(c, fmt.Sprintf("%d", len(stats.ByModel))).Font(p.CodeFont).FontFeatures("tnum").
						FontSize(11).TextColor(p.TextSubtle).SingleLine()
				})
				ui.Column(c).FillWidth().Gap(2).Children(func() {
					for i := 0; i < limit; i++ {
						ms := stats.ByModel[i]
						name := displayModelName(s, ms.Runtime, ms.Model, "")
						row := ui.Row(c).FillWidth().Padding(9, 2).Gap(8).AlignItems(ui.Center)
						if i < limit-1 {
							row.BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle)
						}
						row.Children(func() {
							modelLogo(c, ms.Runtime, ms.Model, 15)
							ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
								ui.Text(c, name).FontSize(12.5).FontWeight(580).TextColor(p.Text).SingleLine().Ellipsis("…")
								sub := runtimeName(ms.Runtime)
								if ms.AvgTokPerSec > 0 {
									sub += fmt.Sprintf(" · %.0f tok/s", math.Round(ms.AvgTokPerSec))
								}
								if mHit, ok := domain.CacheHitRate(ms.InputTokens, ms.CacheReadTokens, ms.CacheWriteTokens); ok {
									sub += fmt.Sprintf(" · %s %.0f%%", s.tr("Hit"), math.Round(mHit))
								}
								ui.Text(c, sub).FontSize(10.5).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
							})
							ui.Column(c).AlignItems(ui.End).Gap(1).Shrink(0).Children(func() {
								valTxt := fmt.Sprintf("%d %s", ms.Turns, s.tr("Turns"))
								if ms.TotalTokens > 0 {
									valTxt = formatTokenCount(ms.TotalTokens)
								}
								ui.Text(c, valTxt).Font(p.CodeFont).FontFeatures("tnum").FontSize(12).FontWeight(620).TextColor(p.Text).SingleLine()
								if ms.TotalTokens > 0 {
									ui.Text(c, fmt.Sprintf("%d %s", ms.Turns, s.tr("Turns"))).FontSize(10.5).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine()
								}
							})
						})
					}
				})
			})
		}
	})
}

// nebulaTightestWindow returns the short window label ("5h" / "周" / "日") and
// remaining percent of the provider's most constrained quota bucket within its
// prioritized bucket set (for AGY: active model group, or Gemini Models by default).
func nebulaTightestWindow(s *desktop, it providerQuotaOverview) (string, float64) {
	buckets := it.PrimaryBuckets
	if len(buckets) == 0 {
		buckets = it.Buckets
	}
	label, best := "", 101.0
	for _, b := range buckets {
		rem := quotaRemainingPct(b)
		if rem >= best {
			continue
		}
		best = rem
		l := strings.ToLower(strings.TrimSpace(b.Label))
		switch {
		case b.WindowMinutes >= 7*24*60 || l == "7d" || l == "weekly" || strings.Contains(l, "week"):
			label = s.tr("Week short")
		case b.WindowMinutes >= 24*60 || l == "24h" || l == "daily":
			label = s.tr("Day short")
		case b.WindowMinutes > 0 && b.WindowMinutes%60 == 0:
			label = fmt.Sprintf("%dh", b.WindowMinutes/60)
		default:
			label = strings.TrimSpace(b.Label)
		}
	}
	if best > 100 {
		best = it.MinRem
	}
	return label, best
}

type usageTrendSummary struct {
	totalTurns  int
	totalTokens int64
	avgTurns    float64
	avgTokens   float64
	maxVal      float64
	peakIdx     int
	peakDate    string
	activeDays  int
	streakDays  int
	deltaPct    float64
	hasDelta    bool
}

func shortUsageDate(date string) string {
	if len(date) >= 10 {
		return date[5:10]
	}
	return date
}

func formatUsageAvg(v float64, byTokens bool) string {
	if v <= 0 {
		return "0"
	}
	if byTokens {
		return formatTokenCount(int64(math.Round(v)))
	}
	if v >= 100 {
		return fmt.Sprintf("%.0f", math.Round(v))
	}
	return fmt.Sprintf("%.1f", v)
}

// usageWindowBuckets returns exactly wantDays trailing local-day buckets ending at the
// latest day in daily (or now.Local() if daily is empty), left-padding older dates with zeros
// when a fixture or legacy daemon returned fewer days.
func usageWindowBuckets(daily []domain.UsageDayBucket, wantDays int, now time.Time) []domain.UsageDayBucket {
	if wantDays <= 0 {
		wantDays = 14
	}
	if len(daily) >= wantDays {
		return daily[len(daily)-wantDays:]
	}
	out := make([]domain.UsageDayBucket, wantDays)
	loc := now.Local().Location()
	if len(daily) == 0 {
		localNow := now.Local()
		today := time.Date(localNow.Year(), localNow.Month(), localNow.Day(), 0, 0, 0, 0, loc)
		start := today.AddDate(0, 0, -(wantDays - 1))
		for i := 0; i < wantDays; i++ {
			out[i] = domain.UsageDayBucket{Date: start.AddDate(0, 0, i).Format("2006-01-02")}
		}
		return out
	}
	pad := wantDays - len(daily)
	firstDay, err := time.ParseInLocation("2006-01-02", daily[0].Date, loc)
	if err != nil {
		localNow := now.Local()
		today := time.Date(localNow.Year(), localNow.Month(), localNow.Day(), 0, 0, 0, 0, loc)
		firstDay = today.AddDate(0, 0, -(len(daily) - 1))
	}
	for i := 0; i < pad; i++ {
		d := firstDay.AddDate(0, 0, -(pad - i))
		out[i] = domain.UsageDayBucket{Date: d.Format("2006-01-02")}
	}
	copy(out[pad:], daily)
	return out
}

func computeUsageTrendSummary(window, fullDaily []domain.UsageDayBucket, byTokens bool) usageTrendSummary {
	var out usageTrendSummary
	out.peakIdx = -1
	if len(window) == 0 {
		return out
	}
	for i, d := range window {
		out.totalTurns += d.Turns
		out.totalTokens += d.TotalTokens
		if d.Turns > 0 || d.TotalTokens > 0 {
			out.activeDays++
		}
		v := float64(d.Turns)
		if byTokens {
			v = float64(d.TotalTokens)
		}
		if v > out.maxVal {
			out.maxVal = v
			out.peakIdx = i
			out.peakDate = d.Date
		}
	}
	n := float64(len(window))
	out.avgTurns = float64(out.totalTurns) / n
	out.avgTokens = float64(out.totalTokens) / n

	// Compute trailing active streak across fullDaily (allowing today to be 0 if yesterday was active).
	streakSrc := fullDaily
	if len(streakSrc) < len(window) {
		streakSrc = window
	}
	end := len(streakSrc) - 1
	if end >= 0 && streakSrc[end].Turns == 0 && streakSrc[end].TotalTokens == 0 {
		end--
	}
	for i := end; i >= 0; i-- {
		if streakSrc[i].Turns > 0 || streakSrc[i].TotalTokens > 0 {
			out.streakDays++
		} else {
			break
		}
	}

	// Period-over-period delta:
	// - 7d window: compare last 7d vs previous 7d when 14+ days exist
	// - 14d / 30d window: compare second half vs first half of the window
	sumSlice := func(sl []domain.UsageDayBucket) float64 {
		var tot float64
		for _, d := range sl {
			if byTokens {
				tot += float64(d.TotalTokens)
			} else {
				tot += float64(d.Turns)
			}
		}
		return tot
	}
	var curHalf, prevHalf float64
	if len(window) == 7 && len(fullDaily) >= 14 {
		curHalf = sumSlice(fullDaily[len(fullDaily)-7:])
		prevHalf = sumSlice(fullDaily[len(fullDaily)-14 : len(fullDaily)-7])
	} else if half := len(window) / 2; half > 0 {
		curHalf = sumSlice(window[len(window)-half:])
		prevHalf = sumSlice(window[:half])
	}
	if prevHalf > 0 {
		out.deltaPct = ((curHalf - prevHalf) / prevHalf) * 100
		out.hasDelta = true
	}
	return out
}

func (s *desktop) renderUsageActivityRhythm(c *ui.Context, p palette, stats domain.UsageStats, window []domain.UsageDayBucket, narrow bool) {
	// Resolve 24h hourly buckets
	var hourly [24]int
	maxHourVal, peakHour := 0, -1
	if len(stats.HourlyTurns) == 24 {
		for h := 0; h < 24; h++ {
			hourly[h] = stats.HourlyTurns[h]
			if hourly[h] > maxHourVal {
				maxHourVal = hourly[h]
				peakHour = h
			}
		}
	}

	// Resolve Mon..Sun weekday buckets (prefer daemon WeekdayTurns; fallback to deriving from window dates)
	var weekdays [7]int
	hasWeekdayData := false
	if len(stats.WeekdayTurns) == 7 {
		for i := 0; i < 7; i++ {
			weekdays[i] = stats.WeekdayTurns[i]
			if weekdays[i] > 0 {
				hasWeekdayData = true
			}
		}
	}
	if !hasWeekdayData {
		for _, d := range window {
			if d.Turns <= 0 {
				continue
			}
			if tm, err := time.Parse("2006-01-02", d.Date); err == nil {
				wd := (int(tm.Weekday()) + 6) % 7
				weekdays[wd] += d.Turns
				hasWeekdayData = true
			}
		}
	}
	maxWDVal, peakWD := 0, -1
	for i := 0; i < 7; i++ {
		if weekdays[i] > maxWDVal {
			maxWDVal = weekdays[i]
			peakWD = i
		}
	}

	wdShortKeys := [7]string{"Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"}
	wdDisplayName := func(idx int) string {
		if idx < 0 || idx >= 7 {
			return ""
		}
		lbl := s.tr(wdShortKeys[idx])
		if s.isZH() {
			return "周" + lbl
		}
		return lbl
	}

	type rhythmHoverState struct {
		hour int
		wd   int
	}
	rhythmHost := ui.Row(c.Key("usage-trend-rhythm")).FillWidth().Padding(9, 2, 0, 2).Gap(16).
		BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle).AlignItems(ui.Start)
	if narrow {
		rhythmHost.Column().Gap(10)
	}
	hovSt := ui.Local(rhythmHost, "rhythm-hov", func() rhythmHoverState {
		return rhythmHoverState{hour: -1, wd: -1}
	})

	rhythmHost.Children(func() {
		// Left: 24-Hour Active Rhythm
		hourCol := ui.Column(c.Key("usage-rhythm-hours")).Gap(5)
		if narrow {
			hourCol.FillWidth()
		} else {
			hourCol.Grow(13).Basis(0).MinWidth(0)
		}
		hourCol.Children(func() {
			hourMeta := s.tr("No hourly data yet")
			if hovSt.hour >= 0 && hovSt.hour < 24 {
				hourMeta = fmt.Sprintf("%02d:00 · %d %s", hovSt.hour, hourly[hovSt.hour], s.tr("Turns"))
			} else if peakHour >= 0 {
				hourMeta = fmt.Sprintf("%s %02d:00", s.tr("Peak hour"), peakHour)
			}
			ui.Row(c).FillWidth().AlignItems(ui.Center).Justify(ui.SpaceBetween).Gap(6).Children(func() {
				ui.Text(c, s.tr("Hourly rhythm")).FontSize(10.5).FontWeight(560).TextColor(p.TextMuted).SingleLine()
				ui.Text(c, hourMeta).Font(p.CodeFont).FontFeatures("tnum").FontSize(10).TextColor(p.TextSubtle).SingleLine()
			})

			nextHovHour := -1
			ui.Row(c.Key("usage-rhythm-hour-bars")).FillWidth().Height(26).Gap(2).AlignItems(ui.End).Children(func() {
				for h := 0; h < 24; h++ {
					hr := h
					cnt := hourly[hr]
					slot := ui.Box(c.Key(fmt.Sprintf("rhythm-h-%d", hr))).Grow(1).Basis(0).FillHeight().Cursor(ui.CursorPointer)
					isHov := slot.Hovered()
					if isHov {
						nextHovHour = hr
					}
					isPeak := peakHour == hr && maxHourVal > 0
					slot.Draw(func(pt *ui.Painter, r ui.Rect) {
						if r.W <= 0.5 || r.H <= 2 {
							return
						}
						if isHov {
							pt.Fill(r, p.Accent.Alpha(0.10), 2)
						}
						if maxHourVal == 0 || cnt == 0 {
							pt.Fill(ui.Rect{X: r.X, Y: r.Y + r.H - 2.5, W: r.W, H: 2.5}, p.BorderSubtle.Alpha(0.75), 1.2)
							return
						}
						frac := float32(cnt) / float32(maxHourVal)
						bh := max(float32(4), (r.H-2)*frac)
						col := p.Accent.Alpha(0.28 + 0.45*frac)
						if isPeak || isHov {
							col = p.Accent
						}
						pt.Fill(ui.Rect{X: r.X, Y: r.Y + r.H - bh, W: r.W, H: bh}, col, min(2, r.W/2))
					})
				}
			})
			hovSt.hour = nextHovHour

			ui.Row(c).FillWidth().Justify(ui.SpaceBetween).Children(func() {
				for _, tick := range []string{"00", "06", "12", "18", "23"} {
					ui.Text(c, tick).Font(p.CodeFont).FontFeatures("tnum").FontSize(9).TextColor(p.TextSubtle.Alpha(0.85)).SingleLine()
				}
			})
		})

		// Right: Mon–Sun Weekday Distribution
		wdCol := ui.Column(c.Key("usage-rhythm-weekdays")).Gap(5)
		if narrow {
			wdCol.FillWidth()
		} else {
			wdCol.Grow(9).Basis(0).MinWidth(0)
		}
		wdCol.Children(func() {
			wdMeta := "—"
			if hovSt.wd >= 0 && hovSt.wd < 7 {
				wdMeta = fmt.Sprintf("%s · %d %s", wdDisplayName(hovSt.wd), weekdays[hovSt.wd], s.tr("Turns"))
			} else if peakWD >= 0 {
				wdMeta = fmt.Sprintf("%s %s", s.tr("Busiest"), wdDisplayName(peakWD))
			}
			ui.Row(c).FillWidth().AlignItems(ui.Center).Justify(ui.SpaceBetween).Gap(6).Children(func() {
				ui.Text(c, s.tr("Weekday rhythm")).FontSize(10.5).FontWeight(560).TextColor(p.TextMuted).SingleLine()
				ui.Text(c, wdMeta).Font(p.CodeFont).FontFeatures("tnum").FontSize(10).TextColor(p.TextSubtle).SingleLine()
			})

			nextHovWD := -1
			ui.Row(c.Key("usage-rhythm-wd-bars")).FillWidth().Height(26).Gap(4).AlignItems(ui.End).Children(func() {
				for i := 0; i < 7; i++ {
					wd := i
					cnt := weekdays[wd]
					slot := ui.Box(c.Key(fmt.Sprintf("rhythm-wd-%d", wd))).Grow(1).Basis(0).FillHeight().Cursor(ui.CursorPointer)
					isHov := slot.Hovered()
					if isHov {
						nextHovWD = wd
					}
					isPeak := peakWD == wd && maxWDVal > 0
					slot.Draw(func(pt *ui.Painter, r ui.Rect) {
						if r.W <= 0.5 || r.H <= 2 {
							return
						}
						if isHov {
							pt.Fill(r, p.Accent.Alpha(0.10), 3)
						}
						barW := min(r.W, float32(16))
						bx := r.X + (r.W-barW)/2
						if maxWDVal == 0 || cnt == 0 {
							pt.Fill(ui.Rect{X: bx, Y: r.Y + r.H - 2.5, W: barW, H: 2.5}, p.BorderSubtle.Alpha(0.75), 1.2)
							return
						}
						frac := float32(cnt) / float32(maxWDVal)
						bh := max(float32(4), (r.H-2)*frac)
						col := p.Accent.Alpha(0.32 + 0.42*frac)
						if isPeak || isHov {
							col = p.Accent
						}
						pt.Fill(ui.Rect{X: bx, Y: r.Y + r.H - bh, W: barW, H: bh}, col, 2.5)
					})
				}
			})
			hovSt.wd = nextHovWD

			ui.Row(c).FillWidth().Gap(4).Children(func() {
				for i := 0; i < 7; i++ {
					lblCol := p.TextSubtle.Alpha(0.85)
					weight := 450
					if peakWD == i && maxWDVal > 0 {
						lblCol = p.Accent
						weight = 620
					}
					ui.Box(c).Grow(1).Basis(0).Center().Children(func() {
						ui.Text(c, s.tr(wdShortKeys[i])).FontSize(9.5).FontWeight(weight).TextColor(lblCol).SingleLine()
					})
				}
			})
		})
	})
}
