package ui

import (
	"fmt"
	"slices"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"
)

func formatModelContextBadge(rt string, m domain.ModelInfo) string {
	var tokens int64
	if m.ContextWindow != nil && m.ContextWindow.Default > 0 {
		tokens = m.ContextWindow.Default
	} else {
		probeID := strings.TrimSpace(m.ResolvedID)
		if probeID == "" {
			probeID = strings.TrimSpace(m.ID)
		}
		tokens = domain.InferModelContextWindow(rt, probeID)
	}
	if tokens <= 0 {
		return ""
	}
	if tokens >= 1_000_000 {
		if tokens%1_000_000 == 0 {
			return fmt.Sprintf("%dM", tokens/1_000_000)
		}
		return fmt.Sprintf("%.1fM", float64(tokens)/1_000_000.0)
	}
	return fmt.Sprintf("%dK", tokens/1_000)
}

func cleanModelDescription(name, desc string) string {
	d := strings.TrimSpace(desc)
	if d == "" {
		return ""
	}
	// Strip redundant "<Model Name> · " prefix commonly emitted by Claude Code CLI.
	if lead, rest, ok := strings.Cut(d, " · "); ok {
		lowLead := strings.ToLower(strings.TrimSpace(lead))
		lowName := strings.ToLower(strings.TrimSpace(name))
		if lowLead != "" && (strings.Contains(lowName, lowLead) || strings.Contains(lowLead, lowName)) {
			d = strings.TrimSpace(rest)
		}
	}
	return d
}

// providerBrandPalette returns the Nebula Glass accent pair for an agent or picker tab
// using the unified registry-driven agent color system (Section 3.2, R-09..R-11).
func providerBrandPalette(id string, p palette) (primary, secondary ui.Color) {
	switch strings.ToLower(strings.TrimSpace(id)) {
	case "frequent":
		if p.Dark {
			return ui.Hex("#D97706"), ui.Hex("#FBBF24")
		}
		return ui.Hex("#9A4A06"), ui.Hex("#B45309")
	case "", "recent":
		return p.PrimaryFill, p.AccentFill
	default:
		spec := agentColors(id, p.Dark)
		return spec.Acc2, spec.Acc
	}
}

func (s *desktop) effortShortCaption(e domain.EffortLevel) string {
	en := s.prefs.Language == "en"
	switch domain.NormalizeEffortLevel(e) {
	case domain.EffortLow:
		if en {
			return "Fast replies"
		}
		return "快速响应"
	case domain.EffortMedium:
		if en {
			return "Balanced"
		}
		return "速度与深度均衡"
	case domain.EffortHigh:
		if en {
			return "Deep reasoning"
		}
		return "深度推理分析"
	case domain.EffortXHigh:
		if en {
			return "Extended budget"
		}
		return "高预算复杂推演"
	case domain.EffortMax:
		if en {
			return "Maximum depth"
		}
		return "极限深度思考"
	case domain.EffortUltra:
		if en {
			return "Peak depth"
		}
		return "极致深度思考"
	default:
		return ""
	}
}

func (s *desktop) speedShortCaption(tier domain.ServiceTier) string {
	en := s.prefs.Language == "en"
	switch domain.NormalizeServiceTier(tier) {
	case domain.TierFast:
		if en {
			return "1.5× faster"
		}
		return "1.5× 加速"
	case domain.TierUltrafast:
		if en {
			return "Hyper speed"
		}
		return "极速响应"
	default:
		if en {
			return "Default speed"
		}
		return "默认速度"
	}
}

func absF32(v float32) float32 {
	if v < 0 {
		return -v
	}
	return v
}

// renderHighlightedLabel renders text with case-insensitive query matches highlighted
// in a low-alpha primary pill (Section 3.3, R-25).
func renderHighlightedLabel(c *ui.Context, p palette, text, query string, fontSize float32, weight int, fg ui.Color) {
	query = strings.TrimSpace(query)
	var lowered string
	idx := -1
	if query != "" {
		lowered = strings.ToLower(text)
		idx = strings.Index(lowered, strings.ToLower(query))
	}
	if idx < 0 {
		ui.Text(c, text).FontSize(fontSize).FontWeight(weight).TextColor(fg).SingleLine().Ellipsis("…").MinWidth(0)
		return
	}
	// Lowercasing can change the byte length of a rune.
	runes := []rune(text)
	start := utf8.RuneCountInString(lowered[:idx])
	end := start + utf8.RuneCountInString(query)

	hlBg := p.PrimaryFill.Alpha(0.18)
	hlFg := p.Accent
	if p.Dark {
		hlBg = p.PrimaryFill.Alpha(0.24)
		hlFg = p.Text
	}

	label := ui.RichText(c).FontSize(fontSize).FontWeight(weight).TextColor(fg).SingleLine().Ellipsis("…").MinWidth(0)
	label.Children(func() {
		if start > 0 {
			ui.Text(c, string(runes[:start]))
		}
		ui.Text(c, string(runes[start:end])).Background(hlBg).TextColor(hlFg)
		if end < len(runes) {
			ui.Text(c, string(runes[end:]))
		}
	})
}

// composerModelPopover renders the Cindy-inspired Unified Model Selector (v2):
//   - Cohesive twin-zone composer pill (H=26, R=13; Cindy §1.1):
//     Left zone  ([18px model logo] Model Name ▾)        -> Full-Height Model Picker (1-click select & auto-close)
//     Right zone ([12px agent logo] [mini bar] Effort)   -> Dedicated Quick Agent & Effort Popover
//   - Full-Height Model Picker (408 × 436, clamped to viewport; Cindy §1.2):
//     Left 44px vertical icon rail (All · Recent · Favorites | Scrollable connected provider icons | Pinned ＋)
//     Right 364px column: Top 40px search bar + Full-height ~396px scrollable model directory (9–10 rows visible)
//   - Row-end Quick Config pill ([Agent icon] Effort ⚙) / ←:
//     Opens the 262px Cindy Config Card beside the picker (or inline on narrow screens) to adjust
//     Execution Agent & Thinking Level for ANY model without closing the picker, remembering preferences per model.
func (s *desktop) composerModelPopover(c *ui.Context, p palette, opts composerPickerOpts) {
	effModelID := s.effectiveModelID(opts.RuntimeID, opts.Model, opts.FallbackModel)
	shownModel := cleanBridgedCodexDisplayName(displayModelName(s, opts.RuntimeID, opts.Model, opts.FallbackModel), stripBridgedCodexPrefix(effModelID))
	isOrch := s.isAGYOrchestrator(opts.RuntimeID, effModelID)
	levels := s.pickerEffortsForModel(opts.RuntimeID, effModelID)
	effActive := s.resolvedEffort(opts.RuntimeID, effModelID, opts.Effort)
	var orchResolved domain.OrchestratorConfig
	if isOrch {
		orchResolved = s.resolvedOrchestratorConfig(opts.RuntimeID, effModelID, opts.Orchestrator)
		levels = s.pickerEffortsForModel(opts.RuntimeID, orchResolved.PlannerModel)
		effActive = orchResolved.PlannerEffort
	}
	isUltra := !opts.ModelOnly && len(levels) > 0 && effActive == domain.EffortUltra
	committedSpec := agentColors(opts.RuntimeID, p.Dark)
	if opts.ModelOnly && opts.RuntimeID == "" {
		committedSpec = agentColorSpec{
			Acc:      p.Accent,
			Acc2:     p.PrimaryFill,
			GradFrom: p.PrimaryFill,
			GradTo:   p.AccentFill,
		}
	}

	// Normalize legacy QuickOpen flag straight into the unified FullOpen popover.
	if opts.QuickOpen != nil && *opts.QuickOpen {
		*opts.QuickOpen = false
		if opts.FullOpen != nil {
			*opts.FullOpen = true
		}
	}
	activeOpen := opts.FullOpen
	if activeOpen == nil {
		return
	}
	popOpen := *activeOpen
	quickPopOpen := s.modelEffortPopKey == opts.Key && !opts.Disabled && !opts.ReadOnly && !opts.ModelOnly
	if popOpen && quickPopOpen {
		// Keep Model Picker and Quick Effort Popover strictly mutually exclusive.
		s.modelEffortPopKey = ""
		quickPopOpen = false
	}

	closeAll := func() {
		s.quickSpeedMenuOpen = false
		s.modelPermMenuOpen = false
		s.modelAgentMenuRT = ""
		s.modelManageOpen = false
		s.modelConfigRowKey = ""
		if s.modelEffortPopKey == opts.Key {
			s.modelEffortPopKey = ""
		}
		s.modelSelectedIdx = -1
		if opts.QuickOpen != nil {
			*opts.QuickOpen = false
		}
		if opts.FullOpen != nil {
			*opts.FullOpen = false
		}
	}

	effDisplay := s.tr("Effort default")
	if isOrch {
		pTag := s.orchestratorModelShortTag(opts.RuntimeID, orchResolved.PlannerModel)
		eTag := s.orchestratorModelShortTag(opts.RuntimeID, orchResolved.ExecutorModel)
		if pTag != "" && eTag != "" {
			effDisplay = pTag + " / " + eTag
		} else if pTag != "" {
			effDisplay = pTag
		}
	} else if len(levels) > 0 {
		effDisplay = s.effortLabel(effActive)
	}
	triggerLabel := shownModel + " " + effDisplay
	if opts.ModelOnly {
		if opts.TriggerLabel != "" {
			triggerLabel = opts.TriggerLabel
		} else {
			triggerLabel = shownModel
		}
	}

	showQuickEffortZone := !opts.ModelOnly && !opts.ReadOnly && !opts.Disabled &&
		(len(levels) > 1 || isOrch || (opts.AllowSwitchRT && opts.RuntimeID != ""))

	// Compute mini capsule fill fraction (full when no-effort or Ultra; R-22, R-28).
	miniFrac := float32(1.0)
	if len(levels) > 1 && !isUltra {
		idx := effortIndex(levels, effActive)
		miniFrac = clampF32(float32(idx+1)/float32(len(levels)), 0.26, 1.0)
	}

	var anchorEl ui.Element
	var btn ui.Element
	var quickBtn ui.Element

	if showQuickEffortZone {
		// ── Cohesive Twin-Zone Composer Pill (H=26, R=13; Cindy §1.1) ──
		pillWrap := ui.Row(c.Key(opts.Key+"-pill-wrap")).Height(26).Radius(13).
			AlignItems(ui.Center).Shrink(1).MinWidth(0).Clip()
		anchorEl = pillWrap

		capBrand := pillWrap.AnimateColor("cap-brand", committedSpec.Acc2, ui.Animation{Duration: 300 * time.Millisecond, Oklab: true, NonMotion: true})
		capGF := pillWrap.AnimateColor("cap-gf", committedSpec.GradFrom, ui.Animation{Duration: 300 * time.Millisecond, Oklab: true, NonMotion: true})
		capGT := pillWrap.AnimateColor("cap-gt", committedSpec.GradTo, ui.Animation{Duration: 300 * time.Millisecond, Oklab: true, NonMotion: true})
		chevTarget := float32(0)
		if popOpen {
			chevTarget = 180
		}
		chevRot := pillWrap.AnimateTo("cap-chev", chevTarget, ui.Animation{Duration: 200 * time.Millisecond})
		animMiniFrac := clampF32(pillWrap.AnimateTo("cap-mini", miniFrac, ui.Smooth), 0.22, 1.0)

		_, _, _ = capBrand, capGF, capGT
		anyOpen := popOpen || quickPopOpen
		pillHovered := pillWrap.Hovered()
		pillWrap.Draw(func(pt *ui.Painter, r ui.Rect) {
			if p.Dark {
				bg0, bg1 := ui.RGBA(255, 255, 255, 0.10), ui.RGBA(255, 255, 255, 0.05)
				bd := ui.RGBA(255, 255, 255, 0.16)
				if anyOpen {
					bg0, bg1 = ui.RGBA(255, 255, 255, 0.16), ui.RGBA(255, 255, 255, 0.09)
					bd = ui.RGBA(255, 255, 255, 0.30)
					pt.Shadow(r, 13, 0, 3, 12, 0, ui.RGBA(0, 0, 0, 0.36))
				} else if pillHovered {
					bg0, bg1 = ui.RGBA(255, 255, 255, 0.14), ui.RGBA(255, 255, 255, 0.07)
					bd = ui.RGBA(255, 255, 255, 0.24)
				}
				pt.FillGradient(r, ui.LinearGradient{
					Angle: 100,
					Stops: []ui.GradientStop{{Color: bg0, At: 0}, {Color: bg1, At: 1}},
				}, 13)
				pt.Stroke(r, bd, 13, 1)
				return
			}
			bg0, bg1 := ui.RGBA(255, 255, 255, 0.68), ui.RGBA(238, 244, 246, 0.48)
			if p.Spring {
				bg0, bg1 = ui.RGBA(255, 255, 255, 0.72), ui.RGBA(234, 246, 242, 0.54)
			} else if p.Nebula && !p.Mono {
				bg0, bg1 = ui.RGBA(255, 255, 255, 0.72), ui.RGBA(238, 234, 255, 0.52)
			}
			bd := ui.RGBA(255, 255, 255, 0.84)
			if anyOpen {
				bg0 = ui.RGBA(255, 255, 255, 0.86)
				bd = ui.RGBA(255, 255, 255, 0.96)
				pt.Shadow(r, 13, 0, 3, 12, 0, ui.RGBA(18, 24, 34, 0.12))
			} else if pillHovered {
				bg0 = ui.RGBA(255, 255, 255, 0.78)
				bd = ui.RGBA(255, 255, 255, 0.92)
				pt.Shadow(r, 13, 0, 2, 8, 0, ui.RGBA(18, 24, 34, 0.08))
			} else {
				pt.Shadow(r, 13, 0, 1, 4, 0, ui.RGBA(18, 24, 34, 0.06))
			}
			pt.FillGradient(r, ui.LinearGradient{
				Angle: 100,
				Stops: []ui.GradientStop{{Color: bg0, At: 0}, {Color: bg1, At: 1}},
			}, 13)
			pt.Stroke(r, bd, 13, 1)
		})

		pillWrap.Children(func() {
			zoneHoverBg := ui.RGBA(255, 255, 255, 0.36)
			zoneOpenBg := ui.RGBA(255, 255, 255, 0.50)
			zoneQuickOpenBg := ui.RGBA(255, 255, 255, 0.54)
			zoneDivCol := ui.RGBA(22, 26, 34, 0.12)
			modelTileBd := ui.RGBA(22, 26, 34, 0.10)
			if p.Dark {
				zoneHoverBg = ui.RGBA(255, 255, 255, 0.06)
				zoneOpenBg = ui.RGBA(255, 255, 255, 0.10)
				zoneQuickOpenBg = ui.RGBA(255, 255, 255, 0.11)
				zoneDivCol = ui.RGBA(255, 255, 255, 0.14)
				modelTileBd = ui.RGBA(255, 255, 255, 0.14)
			}

			// Left Zone: Model Picker trigger ([18px model logo] Model Name ▾)
			btn = ui.ButtonBase(c.Key(opts.Key)).Label(triggerLabel).
				Height(26).Padding(0, 5.5, 0, 3.5).Gap(4.5).AlignItems(ui.Center).
				Shrink(1).MinWidth(0).Cursor(ui.CursorPointer).Transition(p.Transition)
			leftHov := btn.Hovered()
			if popOpen {
				btn.Background(zoneOpenBg)
			} else if leftHov {
				btn.Background(zoneHoverBg)
			}
			btn.Children(func() {
				modelTileBg := ui.RGBA(255, 255, 255, 0.78)
				if p.Dark {
					modelTileBg = ui.RGBA(255, 255, 255, 0.08)
				}
				ui.Box(c).Size(18, 18).Radius(9).Center().Background(modelTileBg).Border(1, modelTileBd).Shrink(0).Children(func() {
					modelLogo(c, opts.RuntimeID, effModelID, 13.5)
				})
				modelTxt := ui.Text(c, shownModel).FontSize(11.5).FontWeight(620).TextColor(p.Text).
					SingleLine().Ellipsis("…").MinWidth(0)
				if isOrch {
					modelTxt.Shrink(0)
				}
				chev := ui.Icon(c, kubai.ChevronDown()).FontSize(9.5).TextColor(p.TextSubtle).Shrink(0)
				if chevRot != 0 {
					chev.Rotate(chevRot)
				}
			})

			// Hairline zone separator
			ui.Box(c).Size(1, 13).Background(zoneDivCol).Shrink(0)

			// Right Zone: Instant Quick Config trigger ([12px agent logo] [mini bar] Effort)
			quickBtn = ui.ButtonBase(c.Key(opts.Key+"-quick-effort")).
				Label(s.tr("Execution agent")+" · "+effDisplay).
				Height(26).Padding(0, 7.5, 0, 5.5).Gap(4).AlignItems(ui.Center).
				Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
			rightHov := quickBtn.Hovered()
			if quickPopOpen {
				quickBtn.Background(zoneQuickOpenBg)
			} else if rightHov {
				quickBtn.Background(zoneHoverBg)
			}
			quickBtn.Children(func() {
				if opts.RuntimeID != "" {
					runtimeLogo(c, opts.RuntimeID, 11.5)
				}
				ui.Box(c.Key(opts.Key+"-mini-cap")).Size(14, 4.5).Radius(2.25).Shrink(0).Draw(func(pt *ui.Painter, r ui.Rect) {
					trackBg := ui.RGBA(22, 26, 34, 0.12)
					if p.Dark {
						trackBg = ui.RGBA(255, 255, 255, 0.14)
					}
					pt.Fill(r, trackBg, 2.25)
					fw := clampF32(r.W*animMiniFrac, 4.5, r.W)
					fr := ui.Rect{X: r.X, Y: r.Y, W: fw, H: r.H}
					if isUltra {
						pt.FillGradient(fr, ui.LinearGradient{
							Angle: 90,
							Oklab: true,
							Stops: []ui.GradientStop{
								{Color: p.UltraGrad[0], At: 0},
								{Color: p.UltraGrad[1], At: 0.52},
								{Color: p.UltraGrad[2], At: 1},
							},
						}, 2.25)
						pt.Shadow(fr, 2.25, 0, 0, 5, 0, p.UltraGrad[1].Alpha(0.50))
					} else {
						bar0, bar1 := p.SendGrad[0], p.SendGrad[1]
						if p.Mono {
							bar0, bar1 = ui.Hex("#23262E"), ui.Hex("#58606E")
							if p.Dark {
								bar0, bar1 = ui.Hex("#9EA6B4"), ui.Hex("#E4E8F0")
							}
						}
						pt.FillGradient(fr, ui.LinearGradient{
							Angle: 90,
							Oklab: true,
							Stops: []ui.GradientStop{{Color: bar0, At: 0}, {Color: bar1, At: 1}},
						}, 2.25)
					}
				})
				effCol := p.Text
				if isUltra {
					effCol = p.Accent2
				}
				effTxt := ui.Text(c, effDisplay).FontSize(11).FontWeight(550).TextColor(effCol).SingleLine()
				if isOrch {
					effTxt.Ellipsis("…").MaxWidth(96)
				} else {
					effTxt.Shrink(0)
				}
			})
			if !quickBtn.Focused() && !quickPopOpen {
				overlay.Tooltip(c, quickBtn, runtimeName(opts.RuntimeID)+" · "+effDisplay, overlay.TooltipProps{})
			}
		})
	} else {
		// ── Single Pill (ModelOnly, ReadOnly task lock, or Disabled) ──
		btn = ui.ButtonBase(c.Key(opts.Key)).Label(triggerLabel).
			Height(26).Padding(0, 7.5, 0, 3.5).Gap(4.5).Radius(13).AlignItems(ui.Center).
			Shrink(1).MinWidth(0).Disabled(opts.Disabled).Transition(p.Transition)
		anchorEl = btn

		capBrand := btn.AnimateColor("cap-brand", committedSpec.Acc2, ui.Animation{Duration: 300 * time.Millisecond, Oklab: true, NonMotion: true})
		capAcc := btn.AnimateColor("cap-acc", committedSpec.Acc, ui.Animation{Duration: 300 * time.Millisecond, Oklab: true, NonMotion: true})
		capGF := btn.AnimateColor("cap-gf", committedSpec.GradFrom, ui.Animation{Duration: 300 * time.Millisecond, Oklab: true, NonMotion: true})
		capGT := btn.AnimateColor("cap-gt", committedSpec.GradTo, ui.Animation{Duration: 300 * time.Millisecond, Oklab: true, NonMotion: true})

		if opts.Disabled {
			btn.Opacity(0.55).Cursor(ui.CursorNotAllowed)
		} else {
			btn.Cursor(ui.CursorPointer)
		}

		_, _, _, _ = capBrand, capAcc, capGF, capGT
		btnHovered := btn.Hovered()
		btn.Draw(func(pt *ui.Painter, r ui.Rect) {
			if opts.Disabled {
				pt.Fill(r, p.Surface, 13)
				pt.Stroke(r, p.Border, 13, 1)
				return
			}
			if p.Dark {
				bg0, bg1 := ui.RGBA(255, 255, 255, 0.10), ui.RGBA(255, 255, 255, 0.05)
				bd := ui.RGBA(255, 255, 255, 0.16)
				if popOpen {
					bg0, bg1 = ui.RGBA(255, 255, 255, 0.16), ui.RGBA(255, 255, 255, 0.09)
					bd = ui.RGBA(255, 255, 255, 0.30)
					pt.Shadow(r, 13, 0, 3, 12, 0, ui.RGBA(0, 0, 0, 0.36))
				} else if btnHovered {
					bg0, bg1 = ui.RGBA(255, 255, 255, 0.14), ui.RGBA(255, 255, 255, 0.07)
					bd = ui.RGBA(255, 255, 255, 0.24)
				}
				pt.FillGradient(r, ui.LinearGradient{
					Angle: 100,
					Stops: []ui.GradientStop{{Color: bg0, At: 0}, {Color: bg1, At: 1}},
				}, 13)
				pt.Stroke(r, bd, 13, 1)
				return
			}
			bg0, bg1 := ui.RGBA(255, 255, 255, 0.68), ui.RGBA(238, 244, 246, 0.48)
			if p.Spring {
				bg0, bg1 = ui.RGBA(255, 255, 255, 0.72), ui.RGBA(234, 246, 242, 0.54)
			} else if p.Nebula && !p.Mono {
				bg0, bg1 = ui.RGBA(255, 255, 255, 0.72), ui.RGBA(238, 234, 255, 0.52)
			}
			bd := ui.RGBA(255, 255, 255, 0.84)
			if popOpen {
				bg0 = ui.RGBA(255, 255, 255, 0.86)
				bd = ui.RGBA(255, 255, 255, 0.96)
				pt.Shadow(r, 13, 0, 3, 12, 0, ui.RGBA(18, 24, 34, 0.12))
			} else if btnHovered {
				bg0 = ui.RGBA(255, 255, 255, 0.78)
				bd = ui.RGBA(255, 255, 255, 0.92)
			} else {
				pt.Shadow(r, 13, 0, 1, 4, 0, ui.RGBA(18, 24, 34, 0.06))
			}
			pt.FillGradient(r, ui.LinearGradient{
				Angle: 100,
				Stops: []ui.GradientStop{{Color: bg0, At: 0}, {Color: bg1, At: 1}},
			}, 13)
			pt.Stroke(r, bd, 13, 1)
		})

		chevTarget := float32(0)
		if popOpen {
			chevTarget = 180
		}
		chevRot := btn.AnimateTo("cap-chev", chevTarget, ui.Animation{Duration: 200 * time.Millisecond})
		animMiniFrac := clampF32(btn.AnimateTo("cap-mini", miniFrac, ui.Smooth), 0.22, 1.0)

		btn.Children(func() {
			if opts.ModelOnly {
				if opts.TriggerLabel != "" {
					ui.Box(c).Size(18, 18).Radius(5).Center().Background(p.AccentSurface).Shrink(0).Children(func() {
						ui.Icon(c, kubai.Sparkles()).FontSize(11).TextColor(p.Accent)
					})
					ui.Text(c, opts.TriggerLabel).FontSize(11.5).FontWeight(600).TextColor(p.Text).
						SingleLine().Ellipsis("…").MinWidth(0)
				} else {
					ui.Box(c).Size(18, 18).Radius(9).Center().Background(p.SurfaceRaised).Border(1, p.BorderSubtle).Shrink(0).Children(func() {
						modelLogo(c, opts.RuntimeID, effModelID, 13.5)
					})
					ui.Text(c, shownModel).FontSize(11.5).FontWeight(600).TextColor(p.Text).
						SingleLine().Ellipsis("…").MinWidth(0)
				}
				chev := ui.Icon(c, kubai.ChevronDown()).FontSize(10.5).TextColor(p.TextSubtle).Shrink(0)
				if chevRot != 0 {
					chev.Rotate(chevRot)
				}
				return
			}

			modelTileBg := ui.RGBA(255, 255, 255, 0.78)
			modelTileBd := ui.RGBA(22, 26, 34, 0.10)
			if p.Dark {
				modelTileBg = ui.RGBA(255, 255, 255, 0.08)
				modelTileBd = ui.RGBA(255, 255, 255, 0.14)
			}
			ui.Box(c).Size(18, 18).Radius(9).Center().Background(modelTileBg).Border(1, modelTileBd).Shrink(0).Children(func() {
				modelLogo(c, opts.RuntimeID, effModelID, 13.5)
			})
			modelTxt := ui.Text(c, shownModel).FontSize(11.5).FontWeight(620).TextColor(p.Text).
				SingleLine().Ellipsis("…").MinWidth(0)
			if isOrch {
				modelTxt.Shrink(0)
			}
			if opts.RuntimeID != "" {
				agPillBg := p.Surface.Alpha(0.76)
				if p.Dark {
					agPillBg = ui.RGBA(255, 255, 255, 0.08)
				}
				ui.Box(c.Key(opts.Key+"-cap-agent")).Size(16, 16).Radius(8).Center().Shrink(0).
					Background(agPillBg).Border(1, p.BorderSubtle).Children(func() {
					runtimeLogo(c, opts.RuntimeID, 10.5)
				})
			}
			ui.Box(c.Key(opts.Key+"-mini-cap")).Size(14, 4.5).Radius(2.25).Shrink(0).Draw(func(pt *ui.Painter, r ui.Rect) {
				trackBg := ui.RGBA(34, 26, 82, 0.09)
				if p.Dark {
					trackBg = ui.RGBA(255, 255, 255, 0.12)
				}
				pt.Fill(r, trackBg, 2.25)
				fw := clampF32(r.W*animMiniFrac, 4.5, r.W)
				fr := ui.Rect{X: r.X, Y: r.Y, W: fw, H: r.H}
				pt.FillGradient(fr, ui.LinearGradient{
					Angle: 90,
					Oklab: true,
					Stops: []ui.GradientStop{
						{Color: capGF, At: 0},
						{Color: capGT, At: 1},
					},
				}, 2.25)
				pt.Shadow(fr, 2.25, 0, 0, 4, 0, capAcc.Alpha(0.38))
			})
			effCol := p.Text
			if isUltra {
				effCol = p.Accent2
			}
			ui.Text(c, effDisplay).FontSize(11).FontWeight(540).TextColor(effCol).SingleLine().Shrink(0)
			chev := ui.Icon(c, kubai.ChevronDown()).FontSize(10).TextColor(p.TextSubtle).Shrink(0)
			if chevRot != 0 {
				chev.Rotate(chevRot)
			}
		})
	}

	if opts.Disabled && opts.DisabledReason != "" {
		overlay.Tooltip(c, btn, opts.DisabledReason, overlay.TooltipProps{})
	}
	if opts.Disabled && !s.debugPreviewDisabledPicker {
		closeAll()
		return
	}
	if !opts.Disabled && btn.Clicked() {
		if popOpen {
			closeAll()
		} else {
			s.modelEffortPopKey = ""
			s.modelConfigRowKey = ""
			*activeOpen = true
			s.modelSelectedIdx = -1
			s.prepareFullModelPicker(opts.AllowSwitchRT && !opts.ReadOnly, opts.RuntimeID)
			s.modelPrevTab = s.modelProviderTab
			s.modelPrevEffort = effActive
		}
	}
	if showQuickEffortZone && quickBtn.Clicked() {
		if quickPopOpen {
			s.modelEffortPopKey = ""
			quickPopOpen = false
		} else {
			*activeOpen = false
			s.modelConfigRowKey = ""
			s.modelEffortPopKey = opts.Key
			quickPopOpen = true
		}
	}

	// Visual palette constants shared by both Quick Config Popover and Model Picker.
	panelShadow := ui.RGBA(60, 44, 130, 0.213)
	divColor := ui.RGBA(34, 26, 82, 0.065)
	searchDivider := ui.RGBA(34, 26, 82, 0.055)
	railBg := ui.RGBA(34, 26, 82, 0.025)
	searchBg := ui.RGBA(34, 26, 82, 0.038)
	searchFocusBg := ui.RGBA(34, 26, 82, 0.060)
	kbdBg := ui.RGBA(34, 26, 82, 0.030)
	kbdBd := ui.RGBA(34, 26, 82, 0.120)
	if p.Mono && !p.Dark {
		panelShadow = ui.RGBA(0, 0, 0, 0.14)
		divColor = ui.RGBA(0, 0, 0, 0.09)
		searchDivider = ui.RGBA(0, 0, 0, 0.08)
		railBg = ui.RGBA(0, 0, 0, 0.045)
		searchBg = ui.RGBA(0, 0, 0, 0.055)
		searchFocusBg = ui.RGBA(255, 255, 255, 0.55)
		kbdBg = ui.RGBA(0, 0, 0, 0.05)
		kbdBd = ui.RGBA(0, 0, 0, 0.14)
	} else if p.Spring && !p.Dark {
		panelShadow = ui.RGBA(36, 42, 53, 0.16)
		divColor = ui.RGBA(182, 168, 140, 0.24)
		searchDivider = ui.RGBA(182, 168, 140, 0.24)
		railBg = ui.RGBA(182, 168, 140, 0.085)
		searchBg = ui.RGBA(255, 255, 255, 0.45)
		searchFocusBg = ui.RGBA(255, 255, 255, 0.72)
		kbdBg = ui.RGBA(255, 255, 255, 0.52)
		kbdBd = ui.RGBA(182, 168, 140, 0.35)
	} else if p.Dark {
		panelShadow = ui.RGBA(0, 0, 0, 0.62)
		divColor = ui.RGBA(255, 255, 255, 0.08)
		searchDivider = ui.RGBA(255, 255, 255, 0.07)
		railBg = ui.RGBA(255, 255, 255, 0.032)
		searchBg = ui.RGBA(255, 255, 255, 0.05)
		searchFocusBg = ui.RGBA(255, 255, 255, 0.08)
		kbdBg = ui.RGBA(255, 255, 255, 0.04)
		kbdBd = ui.RGBA(255, 255, 255, 0.16)
	}

	// Keep a single unified PopoverBase key (opts.Key+"-pop") for both Quick Config Popover
	// and Full Model Picker so switching between them ("换模型" or clicking the twin pill zones)
	// NEVER stacks two overlapping exit/enter popovers on top of each other.
	if !quickPopOpen && !*activeOpen {
		s.modelAgentMenuRT = ""
		s.modelManageOpen = false
		s.modelConfigRowKey = ""
		if s.modelRailItemRects != nil {
			s.modelRailItemRects = nil
			s.modelRailBarRect = ui.Rect{}
		}
		return
	}

	if quickPopOpen {
		catalog := s.buildPickerCatalog(opts)
		committedCanonical := s.findCanonicalPickerModel(catalog, opts.RuntimeID, effModelID, opts.Model, opts.FallbackModel)
		openFlag := true
		ui.PopoverBase(c.Key(opts.Key+"-pop"), anchorEl, &openFlag, func(panel ui.Element) {
			panel.AttachTo(anchorEl, ui.AnchorTopEnd, ui.AnchorBottomEnd).Margin(0, 0, 6, 0).AttachedOrigin()
			panel.TextColor(p.Text).Transition(s.upwardPopupTransition(c))

			cardW := float32(276)
			if isOrch {
				cardW = 308
			}
			winW, _ := c.Size()
			if winW > 0 && winW < cardW+24 {
				cardW = max(float32(248), winW-24)
			}
			panel.Children(func() {
				s.renderCindyModelConfigCard(c, p, opts, committedCanonical, cindyConfigCardOpts{
					CardKey:           opts.Key + "-quick-cfg-card",
					Width:             cardW,
					PanelShadow:       panelShadow,
					DivColor:          divColor,
					ActiveModel:       true,
					ActiveRT:          opts.RuntimeID,
					ActiveEffort:      effActive,
					IsOrch:            isOrch,
					OrchResolved:      orchResolved,
					HeaderActionLabel: s.trPair("Switch model", "换模型"),
					OnHeaderAction: func() {
						s.modelEffortPopKey = ""
						*activeOpen = true
						s.modelSelectedIdx = -1
						s.prepareFullModelPicker(opts.AllowSwitchRT && !opts.ReadOnly, opts.RuntimeID)
					},
					OnClose: func() {
						s.modelEffortPopKey = ""
					},
				})
			})
		})
		if !openFlag {
			s.modelEffortPopKey = ""
		}
		return
	}

	// ── Popover 2: Compact Virtualized Model Picker (Left 42px Icon Rail + Right Virtualized Directory) ──
	ui.PopoverBase(c.Key(opts.Key+"-pop"), anchorEl, activeOpen, func(panel ui.Element) {
		panel.AttachTo(anchorEl, ui.AnchorTopEnd, ui.AnchorBottomEnd).Margin(0, 0, 6, 0).AttachedOrigin()
		panel.TextColor(p.Text).Transition(s.upwardPopupTransition(c))

		const (
			railW          float32 = 42
			searchH        float32 = 42
			modelTabRecent         = "recent"
			modelTabFreq           = "frequent"
		)
		showRail := !opts.ReadOnly && opts.AllowSwitchRT
		winW, winH := c.Size()
		panelW := float32(364)
		if !showRail {
			panelW = 320
		}
		if winW > 0 && winW < panelW+28 {
			panelW = max(float32(304), winW-28)
		}
		panelH := float32(356)
		if opts.ModelOnly {
			panelH = 320
		}
		if winH > 0 && winH < panelH+92 {
			panelH = max(float32(280), winH-92)
		}

		// Build deduplicated Cindy-style provider/model catalog (hides unlogged-in CLIs completely).
		catalog := s.buildPickerCatalog(opts)
		groupByKey := make(map[string]pickerProviderGroup, len(catalog))
		canonicalByKey := make(map[string]pickerCanonicalModel, 32)
		for _, g := range catalog {
			groupByKey[g.Key] = g
			for _, cm := range g.Models {
				canonicalByKey[cm.CanonicalKey] = cm
			}
		}
		committedCanonical := s.findCanonicalPickerModel(catalog, opts.RuntimeID, effModelID, opts.Model, opts.FallbackModel)
		if committedCanonical.CanonicalKey != "" {
			canonicalByKey[committedCanonical.CanonicalKey] = committedCanonical
		}

		// Enforce task session read-only view onto the locked runtime.
		if opts.ReadOnly || !opts.AllowSwitchRT {
			s.modelProviderTab = ""
			s.modelSearch = ""
			s.modelAgentMenuRT = ""
			s.modelManageOpen = false
			s.modelConfigRowKey = ""
		}

		// Ensure browsed tab is valid; default cleanly to All Models ("") if previous tab disappeared.
		if s.modelProviderTab != "" && s.modelProviderTab != modelTabRecent && s.modelProviderTab != modelTabFreq {
			if _, ok := groupByKey[s.modelProviderTab]; !ok {
				s.modelProviderTab = ""
			}
		}

		// Resolve active config card target (if user clicked a row-end pill or pressed ←).
		var configTarget *pickerCanonicalModel
		if s.modelConfigRowKey != "" {
			if cm, ok := canonicalByKey[s.modelConfigRowKey]; ok {
				cp := cm
				configTarget = &cp
			} else {
				s.modelConfigRowKey = ""
			}
		}

		// Left rail order for Tab / Alt+Up/Down keyboard cycling.
		railOrder := make([]string, 0, len(catalog)+3)
		if showRail {
			railOrder = append(railOrder, "", modelTabRecent, modelTabFreq)
			for _, g := range catalog {
				railOrder = append(railOrder, g.Key)
			}
		} else {
			railOrder = append(railOrder, "")
		}

		railIndexOf := func(id string) int {
			for i, r := range railOrder {
				if r == id {
					return i
				}
			}
			return 0
		}
		switchRail := func(nextID string) {
			if !showRail && nextID != "" {
				return
			}
			if nextID == s.modelProviderTab {
				return
			}
			prevIdx := railIndexOf(s.modelProviderTab)
			nextIdx := railIndexOf(nextID)
			if nextIdx >= prevIdx {
				s.modelTabAnimDir = 1
			} else {
				s.modelTabAnimDir = -1
			}
			s.modelPrevTab = s.modelProviderTab
			s.modelProviderTab = nextID
			s.modelTabSwitchGen++
			s.modelTabSwitchAt = c.Now()
			s.modelSelectedIdx = -1
			s.modelListScroll.Y = 0
			s.modelList.ScrollTo(0, ui.Start)
			s.modelAgentMenuRT = ""
			s.modelManageOpen = false
		}
		cycleRail := func(delta int) {
			if len(railOrder) <= 1 {
				return
			}
			cur := railIndexOf(s.modelProviderTab)
			next := (cur + delta + len(railOrder)) % len(railOrder)
			switchRail(railOrder[next])
		}

		query := strings.ToLower(strings.TrimSpace(s.modelSearch))
		isRecentTab := s.modelProviderTab == modelTabRecent
		isFrequentTab := s.modelProviderTab == modelTabFreq
		isAllTab := s.modelProviderTab == ""

		type kbItem struct {
			isGroup     bool
			groupKey    string
			model       pickerCanonicalModel
			overrideRT  string
			overrideMID string
			overrideEff domain.EffortLevel
			fromRecent  bool
		}

		// Compute search matches across ALL connected providers & deduplicated models.
		matchedGroupSet := make(map[string]bool)
		var matchedGroups []pickerProviderGroup
		var searchModelMatches []pickerCanonicalModel
		exactMatch := false

		if query != "" {
			for _, g := range catalog {
				gHit := strings.Contains(strings.ToLower(g.Name), query) ||
					strings.Contains(strings.ToLower(g.ShortName), query) ||
					strings.Contains(strings.ToLower(g.Key), query)
				if gHit {
					matchedGroups = append(matchedGroups, g)
					matchedGroupSet[g.Key] = true
				}
				for _, cm := range g.Models {
					agentHit := false
					for _, rt := range cm.EligibleAgents {
						if strings.Contains(strings.ToLower(runtimeName(rt)), query) ||
							strings.Contains(strings.ToLower(runtimeShortName(rt)), query) ||
							strings.Contains(strings.ToLower(rt), query) {
							agentHit = true
							break
						}
					}
					mHit := gHit || agentHit ||
						strings.Contains(strings.ToLower(cm.DisplayName), query) ||
						strings.Contains(strings.ToLower(cm.PrimaryModel.ID), query) ||
						strings.Contains(strings.ToLower(cm.PrimaryModel.ResolvedID), query) ||
						strings.Contains(strings.ToLower(cm.Description), query)
					if mHit {
						matchedGroupSet[g.Key] = true
						searchModelMatches = append(searchModelMatches, cm)
						for _, mid := range cm.ModelIDByRT {
							if strings.EqualFold(strings.TrimSpace(mid), strings.TrimSpace(s.modelSearch)) {
								exactMatch = true
							}
						}
						if cm.PrimaryModel.MatchesID(s.modelSearch) {
							exactMatch = true
						}
					}
				}
			}
		}

		// Build browsed provider groups for non-search views.
		var browsedGroups []pickerProviderGroup
		if isAllTab || isFrequentTab || isRecentTab || !showRail {
			browsedGroups = catalog
		} else if g, ok := groupByKey[s.modelProviderTab]; ok {
			browsedGroups = []pickerProviderGroup{g}
		}

		// Build usage lookup for Frequent tab.
		usedModels := make(map[string]int)
		if isFrequentTab && query == "" {
			if activeModel := strings.TrimSpace(opts.Model); activeModel != "" {
				usedModels[opts.RuntimeID+"\x00"+strings.ToLower(activeModel)] = 1000
			}
			for idx, ms := range s.usageStats.ByModel {
				if ms.Model == "" {
					continue
				}
				k := strings.ToLower(strings.TrimSpace(ms.Runtime)) + "\x00" + strings.ToLower(strings.TrimSpace(ms.Model))
				if score := 500 - idx; score > usedModels[k] {
					usedModels[k] = score
				}
			}
			for _, th := range s.snapshot.Threads {
				if th.Model == "" {
					continue
				}
				k := strings.ToLower(strings.TrimSpace(th.Runtime)) + "\x00" + strings.ToLower(strings.TrimSpace(th.Model))
				if usedModels[k] < 100 {
					usedModels[k] = 100
				}
			}
		}
		isCanonicalUsed := func(cm pickerCanonicalModel) bool {
			for rt, mid := range cm.ModelIDByRT {
				if usedModels[rt+"\x00"+strings.ToLower(strings.TrimSpace(mid))] > 0 {
					return true
				}
				if info, ok := s.findModel(rt, mid); ok && info.ResolvedID != "" {
					if usedModels[rt+"\x00"+strings.ToLower(strings.TrimSpace(info.ResolvedID))] > 0 {
						return true
					}
				}
			}
			return false
		}

		var kbItems []kbItem
		if query != "" {
			for _, g := range matchedGroups {
				kbItems = append(kbItems, kbItem{isGroup: true, groupKey: g.Key})
			}
			for _, cm := range searchModelMatches {
				kbItems = append(kbItems, kbItem{model: cm})
			}
		} else if isRecentTab {
			seenRecent := make(map[string]bool)
			for _, rec := range s.modelRecentPicks {
				cm, ok := canonicalByKey[rec.CanonicalKey]
				if !ok || !slices.Contains(cm.EligibleAgents, rec.RuntimeID) {
					continue
				}
				dedupKey := rec.CanonicalKey + "\x00" + rec.RuntimeID
				if seenRecent[dedupKey] {
					continue
				}
				seenRecent[dedupKey] = true
				kbItems = append(kbItems, kbItem{
					model:       cm,
					overrideRT:  rec.RuntimeID,
					overrideMID: rec.ModelID,
					overrideEff: rec.Effort,
					fromRecent:  true,
				})
			}
			// Seed cleanly from existing threads on cold launch when user hasn't switched yet.
			if len(kbItems) == 0 {
				for _, th := range s.snapshot.Threads {
					if th.Runtime == "" || th.Model == "" {
						continue
					}
					cm := s.findCanonicalPickerModel(catalog, th.Runtime, th.Model, th.Model, "")
					if cm.CanonicalKey == "" {
						continue
					}
					if _, exists := canonicalByKey[cm.CanonicalKey]; !exists {
						continue
					}
					dedupKey := cm.CanonicalKey + "\x00" + th.Runtime
					if seenRecent[dedupKey] {
						continue
					}
					seenRecent[dedupKey] = true
					kbItems = append(kbItems, kbItem{
						model:       cm,
						overrideRT:  th.Runtime,
						overrideMID: th.Model,
						overrideEff: th.Effort,
						fromRecent:  true,
					})
					if len(kbItems) >= 8 {
						break
					}
				}
			}
		} else if isFrequentTab {
			for _, g := range browsedGroups {
				addedDef := false
				for i, cm := range g.Models {
					isFav := s.isCanonicalFavorite(cm)
					isUsed := isCanonicalUsed(cm)
					isActive := s.isCanonicalModelSelected(cm, opts)
					isDef := !addedDef && (cm.PrimaryModel.IsDefault || i == 0)
					if !isFav && !isUsed && !isActive && !isDef {
						continue
					}
					if isDef {
						addedDef = true
					}
					kbItems = append(kbItems, kbItem{model: cm})
				}
			}
		} else {
			for _, g := range browsedGroups {
				for _, cm := range g.Models {
					kbItems = append(kbItems, kbItem{model: cm})
				}
			}
		}

		searchKey := s.modelProviderTab + "|" + query
		if searchKey != s.modelLastSearchKey {
			s.modelLastSearchKey = searchKey
			s.modelSelectedIdx = -1
			s.modelListScroll.Y = 0
			s.modelList.ScrollTo(0, ui.Start)
		}
		if s.modelSelectedIdx >= len(kbItems) {
			s.modelSelectedIdx = len(kbItems) - 1
		}

		// Pre-flatten visible directory rows into a lightweight slice for ui.List virtualization
		// so opening/scrolling only constructs and paints the ~7 visible rows regardless of catalog size.
		type pickerRowKind uint8
		const (
			pkSearchHeader pickerRowKind = iota
			pkSearchGroup
			pkCustomModel
			pkRecentHeader
			pkFrequentHeader
			pkProviderHeader
			pkReadOnlyLock
			pkModel
			pkEmptyRecent
			pkEmptyFrequent
			pkEmptyProvider
			pkEmptyCatalog
		)
		type pickerListRow struct {
			kind         pickerRowKind
			key          string
			kbIdx        int
			group        pickerProviderGroup
			model        pickerCanonicalModel
			keyPrefix    string
			showProvider bool
			overrideRT   string
			overrideMID  string
			overrideEff  domain.EffortLevel
			fromRecent   bool
			firstHeader  bool
			customRaw    string
			customRT     string
		}

		listRows := make([]pickerListRow, 0, len(kbItems)+len(browsedGroups)+4)
		kbToListIdx := make([]int, len(kbItems))
		for i := range kbToListIdx {
			kbToListIdx[i] = -1
		}
		appendKB := func(r pickerListRow) {
			if r.kbIdx >= 0 && r.kbIdx < len(kbToListIdx) {
				kbToListIdx[r.kbIdx] = len(listRows)
			}
			listRows = append(listRows, r)
		}

		switch {
		case query != "":
			listRows = append(listRows, pickerListRow{kind: pkSearchHeader, key: "srch-hdr"})
			kbIdx := 0
			for _, g := range matchedGroups {
				appendKB(pickerListRow{kind: pkSearchGroup, key: "s-grp:" + g.Key, kbIdx: kbIdx, group: g})
				kbIdx++
			}
			for _, cm := range searchModelMatches {
				appendKB(pickerListRow{
					kind: pkModel, key: "srch:" + cm.CanonicalKey, kbIdx: kbIdx,
					model: cm, keyPrefix: "srch", showProvider: true,
				})
				kbIdx++
			}
			if raw := strings.TrimSpace(s.modelSearch); raw != "" && !exactMatch && !opts.ReadOnly {
				targetRT := opts.RuntimeID
				if g, ok := groupByKey[s.modelProviderTab]; ok && g.LoginRT != "" {
					targetRT = g.LoginRT
				}
				listRows = append(listRows, pickerListRow{kind: pkCustomModel, key: "custom:" + raw, customRaw: raw, customRT: targetRT})
			}
		case isRecentTab:
			listRows = append(listRows, pickerListRow{kind: pkRecentHeader, key: "rec-hdr", firstHeader: true})
			if len(kbItems) == 0 {
				listRows = append(listRows, pickerListRow{kind: pkEmptyRecent, key: "rec-empty"})
			} else {
				for idx, item := range kbItems {
					appendKB(pickerListRow{
						kind: pkModel, key: fmt.Sprintf("rec:%d:%s:%s", idx, item.model.CanonicalKey, item.overrideRT),
						kbIdx: idx, model: item.model, keyPrefix: fmt.Sprintf("rec%d", idx),
						showProvider: true, overrideRT: item.overrideRT, overrideMID: item.overrideMID,
						overrideEff: item.overrideEff, fromRecent: true,
					})
				}
			}
		case isFrequentTab:
			listRows = append(listRows, pickerListRow{kind: pkFrequentHeader, key: "fav-hdr", firstHeader: true})
			if len(kbItems) == 0 {
				listRows = append(listRows, pickerListRow{kind: pkEmptyFrequent, key: "fav-empty"})
			} else {
				for idx, item := range kbItems {
					appendKB(pickerListRow{
						kind: pkModel, key: "fav:" + item.model.CanonicalKey,
						kbIdx: idx, model: item.model, keyPrefix: "fav", showProvider: true,
					})
				}
			}
		default:
			if opts.ReadOnly {
				listRows = append(listRows, pickerListRow{kind: pkReadOnlyLock, key: "ro-lock"})
			}
			kbIdx := 0
			anyRendered := false
			for gi, g := range browsedGroups {
				listRows = append(listRows, pickerListRow{
					kind: pkProviderHeader, key: "grp:" + g.Key, group: g, firstHeader: gi == 0 && !opts.ReadOnly,
				})
				if len(g.Models) == 0 {
					listRows = append(listRows, pickerListRow{kind: pkEmptyProvider, key: "grp-empty:" + g.Key, group: g})
					anyRendered = true
					continue
				}
				for _, cm := range g.Models {
					appendKB(pickerListRow{
						kind: pkModel, key: "m:" + cm.CanonicalKey, kbIdx: kbIdx,
						model: cm, keyPrefix: "m", showProvider: false,
					})
					kbIdx++
				}
				anyRendered = true
			}
			if !anyRendered {
				listRows = append(listRows, pickerListRow{kind: pkEmptyCatalog, key: "cat-empty"})
			}
		}

		commitAndClose := func(cm pickerCanonicalModel, overrideRT, overrideMID string, overrideEff domain.EffortLevel) {
			if opts.OnSelectModel == nil {
				return
			}
			rt, mid := overrideRT, overrideMID
			if rt == "" || mid == "" {
				rt, mid = s.canonicalPreferredTarget(cm, opts.RuntimeID)
			}
			s.setCanonicalPreferredAgent(cm, rt)
			opts.OnSelectModel(rt, mid)
			appliedEff := overrideEff
			if appliedEff == "" && s.modelPreferredEffort != nil {
				appliedEff = s.modelPreferredEffort[cm.CanonicalKey]
			}
			if appliedEff != "" && !opts.ModelOnly && opts.OnSelectEffort != nil {
				rowEffs := s.pickerEffortsForModel(rt, mid)
				if slices.Contains(rowEffs, appliedEff) {
					opts.OnSelectEffort(appliedEff)
				}
			}
			if !opts.ModelOnly {
				recEff := appliedEff
				if recEff == "" {
					if s.composingNew {
						recEff = s.resolvedEffort(rt, mid, s.newEffort)
					} else if cur, ok := s.current(); ok {
						recEff = s.resolvedEffort(rt, mid, cur.Effort)
					} else {
						recEff = s.resolvedEffort(rt, mid, domain.EffortDefault)
					}
				}
				s.recordRecentModelPick(cm, rt, mid, recEff)
			}
			s.modelSearch = ""
			closeAll()
		}

		// Side config card floats cleanly to the left of the picker on desktop (>= 708px),
		// falling back to inline row expansion on narrow windows so nothing ever clips off-screen.
		configCardW := float32(262)
		if configTarget != nil {
			cfgRT, cfgMID := s.canonicalPreferredTarget(*configTarget, opts.RuntimeID)
			if s.isCanonicalModelSelected(*configTarget, opts) && opts.RuntimeID != "" {
				cfgRT = opts.RuntimeID
				if mid := configTarget.ModelIDByRT[opts.RuntimeID]; mid != "" {
					cfgMID = mid
				}
			}
			if s.isAGYOrchestrator(cfgRT, cfgMID) {
				configCardW = 300
			}
		}
		canFloatConfigLeft := winW <= 0 || winW >= panelW+configCardW+150

		reduceMotion := s.reduceMotion(c)
		panel.Children(func() {
			ui.Row(c).Gap(8).AlignItems(ui.Start).PassThrough().Children(func() {
				// ── Optional Left Floating Cindy Config Card (Cindy §1.3) ──
				if configTarget != nil && canFloatConfigLeft {
					cm := *configTarget
					isActiveRow := s.isCanonicalModelSelected(cm, opts)
					cfgRT, cfgMID := s.canonicalPreferredTarget(cm, opts.RuntimeID)
					if isActiveRow && opts.RuntimeID != "" {
						cfgRT = opts.RuntimeID
						if mid := cm.ModelIDByRT[opts.RuntimeID]; mid != "" {
							cfgMID = mid
						}
					}
					cfgEff, _ := s.resolvedCanonicalEffort(cm, cfgRT, cfgMID, isActiveRow, effActive)
					cfgIsOrch := s.isAGYOrchestrator(cfgRT, cfgMID)
					var cfgOrch domain.OrchestratorConfig
					if cfgIsOrch {
						cfgOrch = s.resolvedOrchestratorConfig(cfgRT, cfgMID, opts.Orchestrator)
					}
					ui.Box(c).Margin(40, 0, 0, 0).Shrink(0).Children(func() {
						s.renderCindyModelConfigCard(c, p, opts, cm, cindyConfigCardOpts{
							CardKey:      opts.Key + "-side-cfg-" + cm.CanonicalKey,
							Width:        configCardW,
							PanelShadow:  panelShadow,
							DivColor:     divColor,
							ActiveModel:  isActiveRow,
							ActiveRT:     cfgRT,
							ActiveEffort: cfgEff,
							IsOrch:       cfgIsOrch,
							OrchResolved: cfgOrch,
							OnApplyAndClose: func(rt, mid string, eff domain.EffortLevel) {
								commitAndClose(cm, rt, mid, eff)
							},
							OnClose: func() {
								s.modelConfigRowKey = ""
							},
						})
					})
				}

				// ── Main Compact Model Picker Card (364 × 356, zero outer rounded-clip mask collision) ──
				card := ui.Box(c.Key(opts.Key + "-studio-card")).Width(panelW).Height(panelH)

				card.Children(func() {
					// Sibling glass surface avoids wrapping inner ui.List / ui.Scroll inside a
					// rounded ancestor Clip(), eliminating CPU clipMasker rasterization during motion.
					ui.Box(c.Key(opts.Key+"-studio-card-bg")).Absolute().Fill().ZIndex(-1).IgnoreInput(true).
						Radius(radiusShell).Material(liquidPopoverMaterialAlpha(p, 0.30, 0.36, 0.42, s.themeWave.active)).
						Border(1, liquidGlassBorder(p)).
						Shadow(0, 16, 42, 0, panelShadow)

					ui.Row(c.Key(opts.Key+"-studio-card-body")).Absolute().Top(1).Bottom(1).Left(1).Right(1).
						MinWidth(0).MinHeight(0).Children(func() {
					// ─── LEFT 42px VERTICAL ICON RAIL (All · Recent · ★ | All Providers | ＋) ───
					if showRail {
						rail := ui.Column(c.Key(opts.Key+"-left-rail")).Width(railW).FillHeight().Shrink(0).
							AlignItems(ui.Center)
						rail.Draw(func(pt *ui.Painter, r ui.Rect) {
							pt.FillRadii(r, [4]float32{radiusShell - 1, 0, 0, radiusShell - 1}, railBg)
							pt.Fill(ui.Rect{X: r.X + r.W - 1, Y: r.Y, W: 1, H: r.H}, divColor, 0)
						})

						renderRailIconBtn := func(key, label, tooltip string, active bool, acc ui.Color, badgeDot ui.Color, onClick func(), iconBuild func()) {
							rb := ui.ButtonBase(c.Key(key)).Label(label).
								Size(32, 32).Radius(radiusControl).Center().Shrink(0).
								Cursor(ui.CursorPointer).Transition(p.Transition)
							rbHov := rb.Hovered()
							rb.Draw(func(pt *ui.Painter, r ui.Rect) {
								_ = acc
								if active {
									paintLiquidActivePill(pt, r, radiusControl, p, 1)
								} else if rbHov {
									pt.Fill(r, p.SurfaceHover, radiusControl)
								}
								if badgeDot.A > 0 {
									pt.Fill(ui.Rect{X: r.X + r.W - 6, Y: r.Y + 3, W: 4, H: 4}, badgeDot, 2)
								}
							})
							rb.Children(iconBuild).OnClick(onClick)
							if !rb.Focused() && tooltip != "" {
								overlay.Tooltip(c, rb, tooltip, overlay.TooltipProps{})
							}
						}

						rail.Children(func() {
							// Top 3 fixed utility tabs: All, Recent, Favorites
							ui.Column(c).FillWidth().Padding(8, 0, 5, 0).Gap(3).AlignItems(ui.Center).Shrink(0).Children(func() {
								allActive := s.modelProviderTab == ""
								renderRailIconBtn(opts.Key+"-rail-all", s.tr("All models"), s.tr("All models"), allActive, p.Accent, ui.Transparent, func() {
									switchRail("")
								}, func() {
									sqCol := p.IconMuted
									if allActive {
										sqCol = p.Accent
									}
									ui.Column(c).Gap(2).Shrink(0).Children(func() {
										for row := 0; row < 2; row++ {
											ui.Row(c).Gap(2).Children(func() {
												ui.Box(c).Size(4.5, 4.5).Radius(1.2).Background(sqCol)
												ui.Box(c).Size(4.5, 4.5).Radius(1.2).Background(sqCol)
											})
										}
									})
								})

								recActive := s.modelProviderTab == modelTabRecent
								renderRailIconBtn(opts.Key+"-rail-recent", s.tr("Recent"), s.tr("Recent models"), recActive, p.Accent, ui.Transparent, func() {
									switchRail(modelTabRecent)
								}, func() {
									icCol := p.IconMuted
									if recActive {
										icCol = p.Accent
									}
									ui.Icon(c, kubai.History()).FontSize(15).TextColor(icCol)
								})

								favActive := s.modelProviderTab == modelTabFreq
								renderRailIconBtn(opts.Key+"-rail-fav", s.tr("Frequent"), s.tr("Frequent"), favActive, p.Warning, ui.Transparent, func() {
									switchRail(modelTabFreq)
								}, func() {
									stCol := p.IconMuted
									if favActive {
										stCol = p.Warning
									}
									ui.Text(c, "★").FontSize(14).TextColor(stCol).SingleLine()
								})
							})

							if len(catalog) > 0 {
								ui.Box(c).Size(22, 1).Background(divColor).Margin(1, 0, 3, 0).Shrink(0)
							}

							// Middle scrollable provider icons (EVERY connected provider visible cleanly!)
							ui.Scroll(c.Key(opts.Key+"-rail-scroll")).TrackScroll(&s.modelRailScroll).
								Scrollbars(false).Grow(1).FillWidth().MinHeight(0).Children(func() {
								ui.Column(c).FillWidth().Padding(2, 0, 6, 0).Gap(4).AlignItems(ui.Center).Children(func() {
									for _, gItem := range catalog {
										g := gItem
										acc, _ := pickerGroupAccent(g, p)
										isViewed := s.modelProviderTab == g.Key
										dot := ui.Transparent
										if query != "" && matchedGroupSet[g.Key] {
											dot = p.Accent
										} else if g.Probing {
											dot = p.Warning
										}
										tip := fmt.Sprintf("%s · %s", g.Name, fmt.Sprintf(s.tr("%d models"), len(g.Models)))
										rb := ui.ButtonBase(c.Key(opts.Key+"-rail-"+g.Key)).Label(g.Name).
											Size(32, 32).Radius(radiusControl).Center().Shrink(0).
											Cursor(ui.CursorPointer).Transition(p.Transition)
										if query != "" && !matchedGroupSet[g.Key] {
											rb.Opacity(0.42)
										}
										rbHov := rb.Hovered()
										rb.Draw(func(pt *ui.Painter, r ui.Rect) {
											_ = acc
											if isViewed {
												paintLiquidActivePill(pt, r, radiusControl, p, 1)
											} else if rbHov {
												pt.Fill(r, p.SurfaceHover, radiusControl)
											}
											if dot.A > 0 {
												pt.Fill(ui.Rect{X: r.X + r.W - 6, Y: r.Y + 3, W: 4, H: 4}, dot, 2)
											}
										})
										rb.Children(func() {
											s.renderPickerGroupBadge(c, p, g, 19, isViewed)
										}).OnClick(func() {
											switchRail(g.Key)
										})
										if !rb.Focused() {
											overlay.Tooltip(c, rb, tip, overlay.TooltipProps{})
										}
									}
								})
							})

							// Pinned bottom ＋ button -> Settings > Model Providers
							ui.Box(c).FillWidth().Height(38).Center().Shrink(0).
								BorderWidth(1, 0, 0, 0).BorderColor(divColor).Children(func() {
								plusBtn := ui.ButtonBase(c.Key(opts.Key+"-rail-providers")).Label(s.tr("Model Providers")).
									Size(28, 28).Radius(8).Center().Shrink(0).
									Cursor(ui.CursorPointer).Transition(p.Transition)
								plusHovered := plusBtn.Hovered()
								plusBtn.Draw(func(pt *ui.Painter, r ui.Rect) {
									if plusHovered {
										pt.Fill(r, p.SurfaceHover, 8)
									}
									dashCol := ui.RGBA(34, 26, 82, 0.22)
									if p.Dark {
										dashCol = ui.RGBA(255, 255, 255, 0.22)
									}
									pt.StrokeDashed(r, dashCol, 8, 1)
								})
								plusBtn.Children(func() {
									ui.Icon(c, kubai.Plus()).FontSize(13).TextColor(p.Accent)
								}).OnClick(func() {
									closeAll()
									s.openSettings(10, "")
								})
								if !plusBtn.Focused() {
									overlay.Tooltip(c, plusBtn, s.tr("Add models / providers"), overlay.TooltipProps{})
								}
							})
						})
					}

					// ─── RIGHT VIRTUALIZED MODEL DIRECTORY COLUMN ───
					ui.Column(c).Grow(1).FillHeight().MinWidth(0).MinHeight(0).Children(func() {
						// Clean Top Search Bar (Height 42)
						searchZone := ui.Box(c).FillWidth().Height(searchH).Padding(6, 9, 6, 9).Shrink(0)
						searchZone.Draw(func(pt *ui.Painter, r ui.Rect) {
							pt.Fill(ui.Rect{X: r.X, Y: r.Y + r.H - 1, W: r.W, H: 1}, searchDivider, 0)
						})
						searchZone.Children(func() {
							searchPill := ui.Row(c.Key(opts.Key+"-search-pill")).FillWidth().Height(30).
								Padding(0, 9).Gap(7).Radius(radiusControl).AlignItems(ui.Center).Transition(p.Transition)
							if searchPill.FocusWithin() && !opts.ReadOnly {
								searchPill.Background(searchFocusBg).Border(1, p.Accent.Alpha(0.65))
							} else {
								searchPill.Background(searchBg).Border(1, ui.Transparent)
							}
							if opts.ReadOnly {
								searchPill.Opacity(0.60)
							}
							searchPill.Children(func() {
								ui.Icon(c, kubai.Search()).FontSize(13.5).TextColor(p.TextSubtle).Shrink(0)
								in := glassTextInput(c.Key(opts.Key+"-search"), p, &s.modelSearch).
									Placeholder(s.tr("Search model or provider")).PlaceholderColor(p.TextSubtle).
									Label(s.tr("Search model or provider")).Grow(1).MinWidth(0).
									FontSize(13).TextColor(p.Text).FocusRing(false).Disabled(opts.ReadOnly || opts.Disabled)
								if s.modelSearchFocus && !opts.ReadOnly && !opts.Disabled {
									s.modelSearchFocus = false
									in.Focus()
								}
								in.OnTextKey(func(tk ui.TextKey) bool {
									switch tk.Key {
									case ui.KeyEscape:
										if s.modelConfigRowKey != "" {
											s.modelConfigRowKey = ""
											return true
										}
										closeAll()
										return true
									case ui.KeyTab:
										if showRail {
											if tk.Mods == ui.Shift {
												cycleRail(-1)
											} else {
												cycleRail(1)
											}
										}
										return true
									case ui.KeyDown:
										if tk.Mods == ui.Alt && showRail {
											cycleRail(1)
											return true
										}
										if len(kbItems) == 0 {
											return false
										}
										s.modelSelectedIdx = (s.modelSelectedIdx + 1) % len(kbItems)
										if li := kbToListIdx[s.modelSelectedIdx]; li >= 0 {
											s.modelList.ScrollIntoView(li)
										}
										return true
									case ui.KeyUp:
										if tk.Mods == ui.Alt && showRail {
											cycleRail(-1)
											return true
										}
										if len(kbItems) == 0 {
											return false
										}
										if s.modelSelectedIdx <= 0 {
											s.modelSelectedIdx = len(kbItems) - 1
										} else {
											s.modelSelectedIdx--
										}
										if li := kbToListIdx[s.modelSelectedIdx]; li >= 0 {
											s.modelList.ScrollIntoView(li)
										}
										return true
									case ui.KeyLeft:
										// Cindy §1.3: ← toggles Config Card for focused/active model when search is empty.
										if strings.TrimSpace(tk.Text()) == "" && !opts.ReadOnly && !opts.Disabled {
											targetKey := ""
											if s.modelSelectedIdx >= 0 && s.modelSelectedIdx < len(kbItems) && !kbItems[s.modelSelectedIdx].isGroup {
												targetKey = kbItems[s.modelSelectedIdx].model.CanonicalKey
											} else if committedCanonical.CanonicalKey != "" {
												targetKey = committedCanonical.CanonicalKey
											}
											if targetKey != "" {
												if s.modelConfigRowKey == targetKey {
													s.modelConfigRowKey = ""
												} else {
													s.modelConfigRowKey = targetKey
												}
												return true
											}
										}
									case ui.KeyEnter:
										if opts.ReadOnly || opts.Disabled {
											return true
										}
										if s.modelSelectedIdx >= 0 && s.modelSelectedIdx < len(kbItems) {
											chosen := kbItems[s.modelSelectedIdx]
											if chosen.isGroup {
												s.modelSearch = ""
												switchRail(chosen.groupKey)
												return true
											}
											commitAndClose(chosen.model, chosen.overrideRT, chosen.overrideMID, chosen.overrideEff)
											return true
										}
										if len(kbItems) > 0 && (strings.TrimSpace(tk.Text()) == "" || exactMatch) {
											chosen := kbItems[0]
											if chosen.isGroup {
												s.modelSearch = ""
												switchRail(chosen.groupKey)
												return true
											}
											commitAndClose(chosen.model, chosen.overrideRT, chosen.overrideMID, chosen.overrideEff)
											return true
										}
										if raw := strings.TrimSpace(tk.Text()); raw != "" && opts.OnSelectModel != nil {
											targetRT := opts.RuntimeID
											if g, ok := groupByKey[s.modelProviderTab]; ok && g.LoginRT != "" {
												targetRT = g.LoginRT
											}
											opts.OnSelectModel(targetRT, raw)
											s.modelSearch = ""
											closeAll()
											return true
										}
									}
									return false
								})
								if s.modelSearch != "" {
									clr := ui.ButtonBase(c.Key(opts.Key+"-search-clr")).Label(s.tr("Clear search")).
										Size(17, 17).Radius(8.5).Center().Shrink(0).Cursor(ui.CursorPointer)
									if clr.Hovered() {
										clr.Background(p.SurfaceHover)
									}
									clr.Children(func() { ui.Icon(c, kubai.X()).FontSize(10.5).TextColor(p.TextMuted) }).
										OnClick(func() { s.modelSearch = ""; s.modelSearchFocus = true })
								} else if !opts.ModelOnly {
									ui.Row(c).Height(19).Padding(0, 5.5).Radius(5).Center().
										Background(kbdBg).Border(1, kbdBd).Shrink(0).Children(func() {
										ui.Text(c, "Ctrl M").Font(p.CodeFont).FontSize(10).TextColor(p.TextMuted).SingleLine()
									})
								}
							})
						})

						// Virtualized Scrollable Model Directory (builds ONLY visible rows, zero nested outer clip!)
						renderProviderHeader := func(g pickerProviderGroup, isFirst bool) {
							topPad := float32(8)
							if isFirst {
								topPad = 3
							}
							ui.Row(c).FillWidth().Padding(topPad, 6, 3, 6).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
								s.renderPickerGroupBadge(c, p, g, 15, false)
								ui.Text(c, g.Name).FontSize(12).FontWeight(620).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MinWidth(0)
								ui.Text(c, fmt.Sprintf("· %d", len(g.Models))).FontSize(11).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Shrink(0)
							})
						}

						renderCanonicalRow := func(kbIdx int, cm pickerCanonicalModel, keyPrefix string, showProviderSubtitle bool, overrideRT, overrideMID string, overrideEff domain.EffortLevel, fromRecent bool) {
							selected := s.isCanonicalModelSelected(cm, opts)
							if fromRecent && overrideRT != "" {
								selected = selected && opts.RuntimeID == overrideRT
							}
							rowRT, rowModelID := overrideRT, overrideMID
							if rowRT == "" || rowModelID == "" {
								rowRT, rowModelID = s.canonicalPreferredTarget(cm, opts.RuntimeID)
							}
							if selected && opts.RuntimeID != "" && !fromRecent {
								rowRT = opts.RuntimeID
								if mid := cm.ModelIDByRT[opts.RuntimeID]; mid != "" {
									rowModelID = mid
								}
							}
							spec := agentColors(rowRT, p.Dark)
							kbFocused := kbIdx >= 0 && kbIdx == s.modelSelectedIdx
							fav := s.isCanonicalFavorite(cm)
							isConfigOpen := !fromRecent && s.modelConfigRowKey == cm.CanonicalKey
							starClicked := false
							cfgClicked := false

							rowEff, rowEfforts := s.resolvedCanonicalEffort(cm, rowRT, rowModelID, selected, effActive)
							if fromRecent && overrideEff != "" {
								rowEff = overrideEff
							}
							rowIsOrch := s.isAGYOrchestrator(rowRT, rowModelID)
							subLine := s.formatPickerRowSubtitle(cm, rowRT, showProviderSubtitle)

							// Determine if row-end Quick Config pill is interactive (effort tiers or multi-agent switching).
							canConfigRow := !fromRecent && !opts.ReadOnly && !opts.Disabled &&
								((!opts.ModelOnly && (len(rowEfforts) > 1 || rowIsOrch)) ||
									(opts.AllowSwitchRT && len(cm.EligibleAgents) > 1))

							rowEffLabel := ""
							if rowIsOrch {
								rowEffLabel = s.trPair("Dual", "双模")
							} else if !opts.ModelOnly && len(rowEfforts) > 1 {
								rowEffLabel = s.effortLabel(rowEff)
							}

							rowH := float32(38)
							if subLine != "" {
								rowH = 46
							}

							ui.Column(c).FillWidth().Padding(0, 0, 2, 0).Children(func() {
								rowWrap := ui.Row(c.Key(fmt.Sprintf("%s-%s-wrap-%s-%s", opts.Key, keyPrefix, cm.CanonicalKey, rowRT))).
									FillWidth().Height(rowH).Padding(0, 8, 0, 9).Gap(5).Radius(radiusControl).
									AlignItems(ui.Center).Transition(p.Transition)
								if opts.ReadOnly {
									rowWrap.Opacity(0.55)
								}
								rowHovered := rowWrap.Hovered()
								rowWrap.Draw(func(pt *ui.Painter, rr ui.Rect) {
									_ = spec
									if selected {
										paintLiquidActivePill(pt, rr, radiusControl, p, 1)
									} else if isConfigOpen {
										pt.Fill(rr, p.AccentSurface.Alpha(0.55), radiusControl)
										pt.Stroke(rr, p.Accent.Alpha(0.35), radiusControl, 1)
									} else if kbFocused || (!opts.ReadOnly && rowHovered) {
										pt.Fill(rr, p.SurfaceHover, radiusControl)
									}
								})

								var row ui.Element
								rowWrap.Children(func() {
									// Primary model-selection button (sibling to star/config controls — no nested buttons!).
									row = ui.ButtonBase(c.Key(fmt.Sprintf("%s-%s-%s-%s", opts.Key, keyPrefix, cm.CanonicalKey, rowRT))).
										Label(cm.DisplayName).Grow(1).FillHeight().MinWidth(0).Gap(9).
										AlignItems(ui.Center).Justify(ui.Start).Disabled(opts.ReadOnly || opts.Disabled)
									if opts.ReadOnly || opts.Disabled {
										row.Cursor(ui.CursorNotAllowed)
									} else {
										row.Cursor(ui.CursorPointer)
									}
									row.Children(func() {
										modelLogo(c, cm.PrimaryRT, cm.PrimaryModel.ID, 18)

										ui.Column(c).Grow(1).MinWidth(0).Gap(1.5).Children(func() {
											isMagpieGroup := strings.HasPrefix(strings.ToLower(strings.TrimSpace(cm.PrimaryModel.ResolvedID)), "group/") ||
												strings.Contains(strings.ToLower(strings.TrimSpace(cm.PrimaryModel.ID)), "/group/")
											nameWeight := 520
											if selected {
												nameWeight = 620
											}
											ui.Row(c).FillWidth().Gap(5).AlignItems(ui.Center).Children(func() {
												if query != "" {
													renderHighlightedLabel(c, p, cm.DisplayName, query, 13.5, nameWeight, p.Text)
												} else {
													ui.Text(c, cm.DisplayName).FontSize(13.5).FontWeight(nameWeight).TextColor(p.Text).
														SingleLine().Ellipsis("…").MinWidth(0)
												}
												if isMagpieGroup {
													ui.Text(c, s.tr("Route")).FontSize(9.5).FontWeight(620).TextColor(p.Accent).
														Padding(1, 4.5).Radius(4).Background(p.AccentSurface).SingleLine().Shrink(0)
												}
											})
											if subLine != "" {
												ui.Text(c, subLine).FontSize(11).TextColor(p.TextSubtle).
													SingleLine().Ellipsis("…").FillWidth()
											}
										})
									})

									// Right sibling controls: Star (hover/starred) + Row-End Quick Config Pill + Selected Check
									ui.Row(c).Gap(4).AlignItems(ui.Center).Shrink(0).Children(func() {
										if !opts.ReadOnly && (fav || rowHovered || isConfigOpen) {
											stTip := s.tr("Add to favorites")
											if fav {
												stTip = s.tr("Remove from favorites")
											}
											stBtn := ui.ButtonBase(c.Key(fmt.Sprintf("%s-star-%s-%s-%s", opts.Key, keyPrefix, cm.CanonicalKey, rowRT))).
												Label(stTip+": "+cm.DisplayName).Size(22, 22).Radius(6).Center().Cursor(ui.CursorPointer)
											if stBtn.Hovered() {
												stBtn.Background(p.SurfaceHover)
											}
											stCol := p.IconMuted
											if fav {
												stCol = p.Warning
											}
											stBtn.Children(func() {
												ui.Icon(c, kubai.Star()).FontSize(11.5).TextColor(stCol)
											})
											if !stBtn.Focused() {
												overlay.Tooltip(c, stBtn, stTip, overlay.TooltipProps{})
											}
											if stBtn.Clicked() {
												starClicked = true
												s.toggleCanonicalFavorite(cm)
											}
										}

										if canConfigRow {
											cfgBtn := ui.ButtonBase(c.Key(fmt.Sprintf("%s-cfg-%s-%s-%s", opts.Key, keyPrefix, cm.CanonicalKey, rowRT))).
												Label(s.tr("Configure model")+": "+cm.DisplayName).
												Height(24).Padding(0, 7, 0, 6).Gap(4).Radius(6.5).
												AlignItems(ui.Center).Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
											cfgHov := cfgBtn.Hovered()
											cfgBtn.Draw(func(pt *ui.Painter, r ui.Rect) {
												switch {
												case isConfigOpen:
													pt.Fill(r, p.AccentSurface, 6.5)
													pt.Stroke(r, p.Accent.Alpha(0.55), 6.5, 1)
												case cfgHov:
													pt.Fill(r, p.SurfaceRaised, 6.5)
													pt.Stroke(r, p.Border, 6.5, 1)
												case rowHovered || selected:
													pt.Fill(r, p.Surface.Alpha(0.75), 6.5)
													pt.Stroke(r, p.BorderSubtle, 6.5, 1)
												}
											})
											cfgBtn.Children(func() {
												runtimeLogo(c, rowRT, 12)
												if rowEffLabel != "" {
													lblCol := p.TextSubtle
													if isConfigOpen || cfgHov || selected {
														lblCol = p.Text
													}
													ui.Text(c, rowEffLabel).FontSize(11.5).FontWeight(540).TextColor(lblCol).SingleLine()
												}
												if isConfigOpen || cfgHov || rowHovered {
													chevCol := p.TextSubtle
													if isConfigOpen || cfgHov {
														chevCol = p.Accent
													}
													ui.Icon(c, kubai.SlidersHorizontal()).FontSize(10.5).TextColor(chevCol).Shrink(0)
												}
											})
											if !cfgBtn.Focused() && !isConfigOpen {
												tip := runtimeName(rowRT)
												if rowEffLabel != "" {
													tip += " · " + rowEffLabel
												}
												if ctxBadge := formatModelContextBadge(rowRT, cm.PrimaryModel); ctxBadge != "" {
													tip += " · " + ctxBadge
												}
												overlay.Tooltip(c, cfgBtn, tip+" · "+s.tr("Configure model"), overlay.TooltipProps{})
											}
											if cfgBtn.Clicked() {
												cfgClicked = true
												if s.modelConfigRowKey == cm.CanonicalKey {
													s.modelConfigRowKey = ""
												} else {
													s.modelConfigRowKey = cm.CanonicalKey
												}
											}
										} else if !opts.ModelOnly && rowRT != "" {
											ui.Row(c).Gap(3.5).Padding(0, 3).AlignItems(ui.Center).Shrink(0).Children(func() {
												runtimeLogo(c, rowRT, 12)
												if rowEffLabel != "" {
													ui.Text(c, rowEffLabel).FontSize(11.5).TextColor(p.TextSubtle).SingleLine()
												}
											})
										}

										if selected {
											chkCol := p.Accent
											if p.Mono {
												chkCol = p.Text
											}
											ui.Icon(c, kubai.Check()).FontSize(13).TextColor(chkCol).Shrink(0)
										}
									})
								})

								if !opts.ReadOnly && !opts.Disabled && row.Clicked() && !starClicked && !cfgClicked {
									clickEff := domain.EffortLevel("")
									if fromRecent && overrideEff != "" {
										clickEff = overrideEff
									} else if s.modelPreferredEffort != nil {
										clickEff = s.modelPreferredEffort[cm.CanonicalKey]
									}
									commitAndClose(cm, rowRT, rowModelID, clickEff)
								}

								// Narrow screen fallback: render inline Config Card cleanly right under this row.
								if isConfigOpen && !canFloatConfigLeft {
									var cfgOrch domain.OrchestratorConfig
									if rowIsOrch {
										cfgOrch = s.resolvedOrchestratorConfig(rowRT, rowModelID, opts.Orchestrator)
									}
									ui.Box(c).FillWidth().Padding(4, 2, 6, 2).Children(func() {
										s.renderCindyModelConfigCard(c, p, opts, cm, cindyConfigCardOpts{
											CardKey:      opts.Key + "-inline-cfg-" + cm.CanonicalKey,
											Width:        0,
											PanelShadow:  ui.Transparent,
											DivColor:     divColor,
											ActiveModel:  selected,
											ActiveRT:     rowRT,
											ActiveEffort: rowEff,
											IsOrch:       rowIsOrch,
											OrchResolved: cfgOrch,
											Inline:       true,
											OnApplyAndClose: func(rt, mid string, eff domain.EffortLevel) {
												commitAndClose(cm, rt, mid, eff)
											},
											OnClose: func() {
												s.modelConfigRowKey = ""
											},
										})
									})
								}
							})
						}

						s.modelList.Key = func(i int) any {
							if i >= 0 && i < len(listRows) {
								return listRows[i].key
							}
							return i
						}
						listEl := ui.List(c.Key(opts.Key+"-models-list"), &s.modelList, len(listRows), func(i int) {
							item := listRows[i]
							switch item.kind {
							case pkSearchHeader:
								ui.Row(c).FillWidth().Height(28).Padding(2, 6, 0, 6).Gap(6).AlignItems(ui.Center).Children(func() {
									ui.Text(c, fmt.Sprintf(s.tr("Search \"%s\""), strings.TrimSpace(s.modelSearch))).
										FontSize(11.5).FontWeight(640).TextColor(p.Text).SingleLine().Ellipsis("…").MinWidth(0)
									ui.Text(c, fmt.Sprintf(s.tr("%d models"), len(searchModelMatches))).
										FontSize(11).TextColor(p.TextSubtle).SingleLine().Shrink(0)
								})
							case pkSearchGroup:
								g := item.group
								isKb := item.kbIdx == s.modelSelectedIdx
								ui.Box(c).FillWidth().Padding(0, 0, 3, 0).Children(func() {
									gRow := ui.ButtonBase(c.Key(opts.Key+"-s-grp-"+g.Key)).Label(g.Name).
										FillWidth().Height(36).Padding(0, 9).Gap(9).Radius(radiusControl).
										AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).Transition(p.Transition)
									if isKb || gRow.Hovered() {
										gRow.Background(p.SurfaceHover)
									} else {
										gRow.Background(p.Surface)
									}
									gRow.Children(func() {
										s.renderPickerGroupBadge(c, p, g, 18, false)
										ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
											renderHighlightedLabel(c, p, g.Name, query, 12.5, 600, p.Text)
											ui.Text(c, fmt.Sprintf(s.tr("%d models"), len(g.Models))).
												FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
										})
										ui.Text(c, "⏎").Font(p.CodeFont).FontSize(10.5).TextColor(p.TextMuted).
											Height(19).Padding(0, 5.5).Radius(5).Background(kbdBg).Border(1, kbdBd).SingleLine().Shrink(0)
									}).OnClick(func() {
										s.modelSearch = ""
										switchRail(g.Key)
									})
								})
							case pkCustomModel:
								raw, targetRT := item.customRaw, item.customRT
								ui.Box(c).FillWidth().Padding(4, 2, 4, 2).Children(func() {
									customRow := ui.ButtonBase(c.Key(opts.Key+"-use-custom")).Label(raw).
										FillWidth().Height(34).Padding(0, 9).Gap(6).Radius(radiusControl).
										AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).
										Background(p.PrimaryFill.Alpha(0.12)).Border(1, p.Accent.Alpha(0.32))
									customRow.Children(func() {
										ui.Icon(c, kubai.Plus()).FontSize(13).TextColor(p.Accent).Shrink(0)
										ui.Text(c, s.tr("Use custom model")+": "+raw).FontSize(12).FontWeight(560).TextColor(p.Accent).
											SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
									}).OnClick(func() {
										if opts.OnSelectModel != nil {
											opts.OnSelectModel(targetRT, raw)
										}
										s.modelSearch = ""
										closeAll()
									})
								})
							case pkRecentHeader:
								ui.Row(c).FillWidth().Height(28).Padding(2, 6, 0, 6).Gap(6).AlignItems(ui.Center).Children(func() {
									ui.Icon(c, kubai.History()).FontSize(13).TextColor(p.Accent).Shrink(0)
									ui.Text(c, s.tr("Recent models")).FontSize(12).FontWeight(640).TextColor(p.Text).SingleLine()
									ui.Text(c, fmt.Sprintf("· %d", len(kbItems))).FontSize(11).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine()
								})
							case pkEmptyRecent:
								ui.Column(c).FillWidth().Padding(32, 16).Gap(6).AlignItems(ui.Center).Children(func() {
									ui.Icon(c, kubai.History()).FontSize(19).TextColor(p.TextSubtle)
									ui.Text(c, s.tr("No recent models yet")).FontSize(12).TextColor(p.TextSubtle)
								})
							case pkFrequentHeader:
								ui.Row(c).FillWidth().Height(28).Padding(2, 6, 0, 6).Gap(6).AlignItems(ui.Center).Children(func() {
									ui.Text(c, "★").FontSize(12.5).TextColor(p.Warning).SingleLine()
									ui.Text(c, s.tr("Frequent")).FontSize(12).FontWeight(640).TextColor(p.Text).SingleLine()
									ui.Text(c, fmt.Sprintf("· %d", len(kbItems))).FontSize(11).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine()
								})
							case pkEmptyFrequent:
								ui.Column(c).FillWidth().Padding(28, 16).AlignItems(ui.Center).Children(func() {
									ui.Text(c, s.tr("No models available")).FontSize(12).TextColor(p.TextSubtle)
								})
							case pkReadOnlyLock:
								ui.Row(c).FillWidth().Margin(4, 2, 4, 2).Padding(6, 9).Gap(6).Radius(7).AlignItems(ui.Center).
									Background(p.WarningFill.Alpha(0.14)).Border(1, p.WarningFill.Alpha(0.35)).Children(func() {
									ui.Text(c, fmt.Sprintf(s.tr("Task session locked to %s · Read-only"), runtimeName(opts.RuntimeID))).
										FontSize(11).FontWeight(560).TextColor(p.Warning).SingleLine().Ellipsis("…").MinWidth(0)
									ui.Spacer(c)
									ui.Text(c, s.tr("Read-only badge")).FontSize(10.5).FontWeight(600).TextColor(p.Warning).SingleLine().Shrink(0)
								})
							case pkProviderHeader:
								renderProviderHeader(item.group, item.firstHeader)
							case pkEmptyProvider:
								if item.group.Probing {
									ui.Row(c).FillWidth().Padding(14, 10).Gap(6).AlignItems(ui.Center).Justify(ui.Center).Children(func() {
										paintSpinningIcon(c, "ms-models-spin", kubai.LoaderCircle(), 13, 13, p.Accent, time.Second, reduceMotion)
										ui.Text(c, s.tr("Loading models…")).FontSize(11.5).TextColor(p.TextSubtle)
									})
								} else {
									ui.Column(c).FillWidth().Padding(12, 10).AlignItems(ui.Center).Children(func() {
										ui.Text(c, s.tr("No models available")).FontSize(11.5).TextColor(p.TextSubtle)
									})
								}
							case pkModel:
								renderCanonicalRow(item.kbIdx, item.model, item.keyPrefix, item.showProvider, item.overrideRT, item.overrideMID, item.overrideEff, item.fromRecent)
							case pkEmptyCatalog:
								ui.Column(c).FillWidth().Padding(28, 14).Gap(10).AlignItems(ui.Center).Children(func() {
									ui.Icon(c, kubai.KeyRound()).FontSize(20).TextColor(p.TextSubtle)
									ui.Text(c, s.tr("No connected model providers")).FontSize(13).FontWeight(600).TextColor(p.Text).TextAlign(ui.Center)
									ui.Text(c, s.tr("Sign in to an official CLI account (Codex, Claude Code, AGY) or add any custom API provider to inspect and use models here.")).
										FontSize(11.5).TextColor(p.TextSubtle).TextAlign(ui.Center)
									if !opts.ReadOnly {
										ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
											openBtn := ui.ButtonBase(c.Key(opts.Key+"-empty-mp")).Label(s.tr("Model Providers")).
												Height(28).Padding(0, 11).Radius(7).Center().Cursor(ui.CursorPointer).
												Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.35)).Transition(p.Transition)
											if openBtn.Hovered() {
												openBtn.Background(p.Accent.Alpha(0.20))
											}
											openBtn.Children(func() {
												ui.Text(c, s.tr("Model Providers")).FontSize(11.5).FontWeight(600).TextColor(p.Accent).SingleLine()
											}).OnClick(func() {
												closeAll()
												s.openSettings(10, "")
											})
											refBtn := ui.ButtonBase(c.Key(opts.Key+"-empty-ref")).Label(s.tr("Re-detect")).
												Height(28).Padding(0, 11).Gap(4).Radius(7).Center().Cursor(ui.CursorPointer).
												Background(p.Surface).Border(1, p.Border).Transition(p.Transition)
											if refBtn.Hovered() {
												refBtn.Background(p.SurfaceHover)
											}
											refBtn.Children(func() {
												ui.Icon(c, kubai.RefreshCw()).FontSize(11).TextColor(p.TextMuted)
												ui.Text(c, s.tr("Re-detect")).FontSize(11.5).TextColor(p.Text).SingleLine()
											}).OnClick(s.probeForce)
										})
									}
								})
							}
						}).TrackScroll(&s.modelListScroll).
							FillWidth().Grow(1).MinHeight(0).
							Margin(0, 0, 6, 0).
							Padding(4, scrollbarCompactGutter, 4, 6).
							ScrollbarInsets(4, 0, 4, 0)
						listSlide := listEl.AnimateTo("list-switch", float32(s.modelTabSwitchGen), ui.Animation{
							Duration: 180 * time.Millisecond,
						})
						listDelta := clampF32(float32(s.modelTabSwitchGen)-listSlide, -1, 1)
						absListDelta := absF32(listDelta)
						if !reduceMotion && absListDelta > 0.01 {
							listEl.Translate(listDelta*10*s.modelTabAnimDir, 0).Opacity(clampF32(1.0-absListDelta*0.65, 0.35, 1.0))
						}
					})
					})

					// ─── Disabled Scrim Overlay (used when previewing disabled states in tests) ───
					if opts.Disabled && s.debugPreviewDisabledPicker {
						scrimBg := ui.RGBA(244, 241, 255, 0.62)
						if p.Dark {
							scrimBg = ui.RGBA(10, 8, 26, 0.58)
						}
						reason := opts.DisabledReason
						if reason == "" {
							reason = s.tr("Running · switch agent/model/level after finish")
						}
						ui.Box(c).Absolute().Fill().Radius(radiusShell).Background(scrimBg).
							Padding(112, 16, 0, 16).AlignItems(ui.Center).Justify(ui.Start).Children(func() {
							ui.Row(c).Padding(7, 11).Radius(10).Material(liquidPopoverMaterial(p, s.themeWave.active)).
								Border(1, p.WarningFill.Alpha(0.45)).Shadow(0, 10, 24, 0, liquidGlassShadow(p)).Clip().Children(func() {
								ui.Text(c, reason).FontSize(11).FontWeight(560).TextColor(p.Warning).SingleLine()
							})
						})
					}
				})
			})
		})
	})
}

type cindyConfigCardOpts struct {
	CardKey           string
	Width             float32
	PanelShadow       ui.Color
	DivColor          ui.Color
	ActiveModel       bool
	ActiveRT          string
	ActiveEffort      domain.EffortLevel
	IsOrch            bool
	OrchResolved      domain.OrchestratorConfig
	Inline            bool
	HeaderActionLabel string
	OnHeaderAction    func()
	OnApplyAndClose   func(rt, mid string, eff domain.EffortLevel)
	OnClose           func()
}

// renderCindyModelConfigCard renders the shared Cindy §1.3 Quick Config Card used by BOTH:
//  1. The composer pill's right-side Quick Agent & Effort Popover (instant 1-click tweak), and
//  2. Any model row's anchored side-floating (or narrow inline) Config Card inside the Model Picker.
func (s *desktop) renderCindyModelConfigCard(
	c *ui.Context,
	p palette,
	opts composerPickerOpts,
	canonical pickerCanonicalModel,
	cfg cindyConfigCardOpts,
) {
	activeRT := cfg.ActiveRT
	if activeRT == "" {
		activeRT = canonical.PrimaryRT
	}
	activeMID := canonical.ModelIDByRT[activeRT]
	if activeMID == "" {
		activeMID = canonical.PrimaryModel.ID
	}
	spec := agentColors(activeRT, p.Dark)
	levels := s.pickerEffortsForModel(activeRT, activeMID)
	if len(levels) == 0 && len(canonical.PrimaryModel.Efforts) > 0 {
		levels = canonical.PrimaryModel.Efforts
	}
	effVal := cfg.ActiveEffort
	if effVal == "" && len(levels) > 0 {
		effVal = s.resolvedEffort(activeRT, activeMID, domain.EffortDefault)
	}
	defEff := s.defaultEffortForModel(activeRT, activeMID)
	isUltra := len(levels) > 0 && effVal == domain.EffortUltra
	ctxBadge := formatModelContextBadge(activeRT, canonical.PrimaryModel)

	card := ui.Column(c.Key(cfg.CardKey)).Radius(14).Clip()
	if cfg.Width > 0 {
		card.Width(cfg.Width)
	} else {
		card.FillWidth()
	}
	if cfg.Inline {
		card.Background(p.Surface).Border(1, p.Accent.Alpha(0.32))
	} else {
		card.Material(liquidPopoverMaterialAlpha(p, 0.30, 0.36, 0.42, s.themeWave.active)).
			Border(1, liquidGlassBorder(p)).
			Shadow(0, 14, 38, 0, cfg.PanelShadow)
	}

	card.Children(func() {
		ui.Column(c).FillWidth().Padding(10, 11, 10, 11).Gap(9).Children(func() {
			// 1. Header: Model Logo + Name + Source/Context + Action/Close
			ui.Row(c).FillWidth().Gap(7).AlignItems(ui.Center).Children(func() {
				modelLogo(c, canonical.PrimaryRT, canonical.PrimaryModel.ID, 17)
				ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
					ui.Text(c, canonical.DisplayName).FontSize(12).FontWeight(640).TextColor(p.Text).
						SingleLine().Ellipsis("…")
					subParts := make([]string, 0, 2)
					if canonical.GroupName != "" {
						subParts = append(subParts, canonical.GroupName)
					}
					if ctxBadge != "" {
						subParts = append(subParts, ctxBadge)
					}
					if len(subParts) > 0 {
						ui.Text(c, strings.Join(subParts, " · ")).FontSize(10).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
					}
				})
				if cfg.HeaderActionLabel != "" && cfg.OnHeaderAction != nil {
					swBtn := ui.ButtonBase(c.Key(cfg.CardKey+"-hdr-act")).Label(cfg.HeaderActionLabel).
						Height(22).Padding(0, 7).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer).
						Background(p.Surface).Border(1, p.BorderSubtle).Transition(p.Transition)
					if swBtn.Hovered() {
						swBtn.Background(p.SurfaceHover).BorderColor(p.Border)
					}
					swBtn.Children(func() {
						ui.Text(c, cfg.HeaderActionLabel).FontSize(10.5).FontWeight(560).TextColor(p.TextMuted).SingleLine()
					}).OnClick(cfg.OnHeaderAction)
				} else if cfg.OnClose != nil {
					clsBtn := ui.ButtonBase(c.Key(cfg.CardKey+"-close")).Label(s.tr("Close")).
						Size(20, 20).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer)
					if clsBtn.Hovered() {
						clsBtn.Background(p.SurfaceHover)
					}
					clsBtn.Children(func() {
						ui.Icon(c, kubai.X()).FontSize(11).TextColor(p.TextSubtle)
					}).OnClick(cfg.OnClose)
				}
			})

			ui.Box(c).FillWidth().Height(1).Background(cfg.DivColor)

			// 2. Execution Agent Switcher (Model -> Agent)
			s.renderPickerAgentSwitcherForModel(c, p, opts, canonical, activeRT, cfg.CardKey, func(nextRT, nextMID string) {
				s.setCanonicalPreferredAgent(canonical, nextRT)
				if cfg.ActiveModel && opts.OnSelectModel != nil {
					opts.OnSelectModel(nextRT, nextMID)
				}
			})

			// 3. Thinking Level Slider or AGY Orchestrator Dual-Model Deck
			if !opts.ModelOnly {
				if cfg.IsOrch {
					s.orchestratorStudioDeck(c, p, cfg.CardKey+"-orch", activeRT, activeMID, opts.Orchestrator, opts.ReadOnly, opts.Disabled, opts.OnSelectOrchestrator)
				} else if len(levels) > 1 {
					ui.Column(c).FillWidth().Gap(3).Children(func() {
						ui.Row(c).FillWidth().Height(16).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
							ui.Text(c, s.tr("Thinking level")).FontSize(10.5).FontWeight(600).TextColor(p.TextSubtle).SingleLine().Shrink(0)
							ui.Spacer(c)
							effLabelCol := p.Accent
							if p.Mono {
								effLabelCol = p.Text
							} else if isUltra {
								effLabelCol = p.Accent2
							}
							ui.Text(c, s.effortLabel(effVal)).FontSize(11).FontWeight(650).TextColor(effLabelCol).SingleLine().Shrink(0)
						})
						s.flowCapsuleSlider(c, p, cfg.CardKey+"-flow", activeRT, levels, effVal, defEff, opts.ReadOnly, opts.Disabled, func(next domain.EffortLevel) {
							s.setCanonicalPreferredEffort(canonical, next)
							if cfg.ActiveModel && opts.OnSelectEffort != nil {
								opts.OnSelectEffort(next)
							}
						})
					})
				}
			}

			// 4. Footer: "Use this config" button when configuring a non-active model inside the picker
			if cfg.OnApplyAndClose != nil {
				ui.Box(c).FillWidth().Height(1).Background(cfg.DivColor)
				ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
					if cfg.ActiveModel {
						ui.Box(c).Size(6, 6).Radius(3).Background(spec.Acc).Shrink(0)
						ui.Text(c, s.tr("Active now")).FontSize(10.5).FontWeight(560).TextColor(p.TextSubtle).SingleLine()
						ui.Spacer(c)
						if cfg.OnClose != nil {
							doneBtn := ui.ButtonBase(c.Key(cfg.CardKey+"-done")).Label(s.tr("Done")).
								Height(24).Padding(0, 10).Radius(7).Center().Cursor(ui.CursorPointer).
								Background(p.Surface).Border(1, p.BorderSubtle).Transition(p.Transition)
							if doneBtn.Hovered() {
								doneBtn.Background(p.SurfaceHover)
							}
							doneBtn.Children(func() {
								ui.Text(c, s.tr("Done")).FontSize(11).FontWeight(580).TextColor(p.Text).SingleLine()
							}).OnClick(cfg.OnClose)
						}
					} else {
						ui.Spacer(c)
						applyBtn := ui.ButtonBase(c.Key(cfg.CardKey+"-apply")).Label(s.tr("Use this config")).
							Height(25).Padding(0, 11).Gap(4).Radius(7).AlignItems(ui.Center).Cursor(ui.CursorPointer).
							Background(p.PrimaryFill).Transition(p.Transition)
						if applyBtn.Hovered() {
							applyBtn.Background(p.PrimaryHover)
						}
						applyBtn.Children(func() {
							ui.Icon(c, kubai.Check()).FontSize(11).TextColor(p.PrimaryFg).Shrink(0)
							ui.Text(c, s.tr("Use this config")).FontSize(11).FontWeight(600).TextColor(p.PrimaryFg).SingleLine()
						}).OnClick(func() {
							cfg.OnApplyAndClose(activeRT, activeMID, effVal)
						})
					}
				})
			}
		})
	})
}

func (s *desktop) pickerAgentRoleSubtitle(canonical pickerCanonicalModel, rt string) string {
	zh := s.isZH()
	if canonical.ClientLocked && len(canonical.EligibleAgents) == 1 {
		return fmt.Sprintf(s.tr("%s client only"), runtimeName(rt))
	}
	if canonical.GroupKey == "codex" {
		if rt == "codex" {
			if zh {
				return "原生订阅 · 主力执行"
			}
			return "Native subscription"
		}
		if zh {
			return "OpenAI Responses 桥接"
		}
		return "OpenAI Responses bridge"
	}
	if strings.HasPrefix(canonical.GroupKey, "prov:") {
		if zh {
			return "兼容此自定义供应商"
		}
		return "Compatible custom provider"
	}
	if zh {
		return "兼容此模型"
	}
	return "Compatible runtime"
}

func (s *desktop) renderPickerAgentSwitcherForModel(
	c *ui.Context,
	p palette,
	opts composerPickerOpts,
	canonical pickerCanonicalModel,
	selectedRT string,
	keyPrefix string,
	onChoose func(rt, modelID string),
) {
	canSwitch := !opts.ReadOnly && opts.AllowSwitchRT && !opts.Disabled && len(canonical.EligibleAgents) > 1
	useShortLabel := len(canonical.EligibleAgents) >= 3

	ui.Column(c.Key(keyPrefix+"-agents")).FillWidth().Gap(5).Shrink(0).Children(func() {
		ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
			ui.Text(c, s.tr("Execution agent")).FontSize(10.5).FontWeight(600).TextColor(p.TextSubtle).SingleLine().Shrink(0)
			ui.Spacer(c)
			if len(canonical.EligibleAgents) == 1 && canonical.ClientLocked {
				rt := canonical.EligibleAgents[0]
				ui.Row(c).Gap(3).AlignItems(ui.Center).Shrink(0).Children(func() {
					ui.Icon(c, kubai.Lock()).FontSize(9).TextColor(p.TextSubtle).Shrink(0)
					ui.Text(c, fmt.Sprintf(s.tr("%s client only"), runtimeName(rt))).FontSize(10).TextColor(p.TextSubtle).SingleLine()
				})
			}
		})

		if len(canonical.EligibleAgents) == 1 && canonical.ClientLocked {
			rt := canonical.EligibleAgents[0]
			spec := agentColors(rt, p.Dark)
			bgA := float32(0.13)
			if p.Dark {
				bgA = 0.21
			}
			pill := ui.ButtonBase(c.Key(keyPrefix+"-ag-"+rt)).
				Label(s.tr("Execution agent")+" · "+runtimeName(rt)).
				Height(23).Padding(0, 8, 0, 6).Gap(4.5).Radius(7).
				AlignItems(ui.Center).Cursor(ui.CursorDefault).Shrink(0)
			pill.Draw(func(pt *ui.Painter, r ui.Rect) {
				_, _ = spec, bgA
				paintLiquidActivePill(pt, r, 7, p, 1)
			})
			pill.Children(func() {
				runtimeLogo(c, rt, 11.5)
				ui.Text(c, runtimeName(rt)).FontSize(10.5).FontWeight(620).TextColor(p.Text).SingleLine()
				chkCol := p.Accent
				if p.Mono {
					chkCol = p.Text
				}
				ui.Icon(c, kubai.Check()).FontSize(10).TextColor(chkCol).Shrink(0)
			})
			return
		}

		ui.Row(c).FillWidth().Gap(4).Wrap().AlignItems(ui.Center).Children(func() {
			for _, rtID := range canonical.EligibleAgents {
				rt := rtID
				isCur := rt == selectedRT
				spec := agentColors(rt, p.Dark)
				pillText := runtimeName(rt)
				if useShortLabel {
					pillText = runtimeShortName(rt)
				}
				pill := ui.ButtonBase(c.Key(keyPrefix+"-ag-"+rt)).
					Label(s.tr("Execution agent")+" · "+runtimeName(rt)).
					Height(23).Padding(0, 7, 0, 5).Gap(4).Radius(7).
					AlignItems(ui.Center).Shrink(0).
					Disabled(opts.ReadOnly || opts.Disabled || (!isCur && !canSwitch))
				hov := pill.Hovered() && canSwitch && !isCur
				if canSwitch && !isCur {
					pill.Cursor(ui.CursorPointer)
				} else if !isCur {
					pill.Opacity(0.55)
				}
				pill.Draw(func(pt *ui.Painter, r ui.Rect) {
					_ = spec
					switch {
					case isCur:
						paintLiquidActivePill(pt, r, 7, p, 1)
					case hov:
						pt.Fill(r, p.SurfaceHover, 7)
						pt.Stroke(r, p.BorderStrong, 7, 1)
					default:
						pt.Fill(r, p.Surface, 7)
						pt.Stroke(r, p.BorderSubtle, 7, 1)
					}
				})
				pill.Children(func() {
					runtimeLogo(c, rt, 11.5)
					fg := p.TextMuted
					fw := 520
					if isCur {
						fg = p.Text
						fw = 630
					} else if hov {
						fg = p.Text
					}
					ui.Text(c, pillText).FontSize(10.5).FontWeight(fw).TextColor(fg).SingleLine()
					if isCur {
						chkCol := p.Accent
						if p.Mono {
							chkCol = p.Text
						}
						ui.Icon(c, kubai.Check()).FontSize(10).TextColor(chkCol).Shrink(0)
					}
				}).OnClick(func() {
					if !canSwitch || isCur || onChoose == nil {
						return
					}
					targetModel := canonical.ModelIDByRT[rt]
					if targetModel == "" {
						targetModel = canonical.PrimaryModel.ID
					}
					onChoose(rt, targetModel)
				})
				if !pill.Focused() {
					overlay.Tooltip(c, pill, runtimeName(rt)+" · "+s.pickerAgentRoleSubtitle(canonical, rt), overlay.TooltipProps{})
				}
			}
		})
	})
}

// alternatePiCodexTarget resolves whether model m on runtime rt also has a live
// runnable counterpart on another custom-provider-eligible runtime, enabling 1-click
// inline engine switching directly on the model row.
func (s *desktop) alternatePiCodexTarget(rt string, m domain.ModelInfo) (altRT, altModelID string, ok bool) {
	if !domain.IsCustomProviderEligibleRuntime(rt) || s.probes == nil {
		return "", "", false
	}
	id := strings.TrimSpace(m.ID)
	if id == "" {
		return "", "", false
	}
	eligible := domain.CustomProviderRuntimeIDs()
	findInRuntime := func(targetRT string, candidates ...string) (string, bool) {
		otherInfo, avail := s.probes[targetRT]
		if !avail || !otherInfo.Available || len(otherInfo.Models) == 0 {
			return "", false
		}
		for _, cand := range candidates {
			for _, om := range otherInfo.Models {
				if strings.EqualFold(strings.TrimSpace(om.ID), cand) {
					return om.ID, true
				}
			}
		}
		return "", false
	}

	low := strings.ToLower(id)
	// 1. Bridged Codex model on a Codex-synced (OpenAI Responses) runtime -> native Codex.
	if domain.RuntimeSupportsCodexSync(rt) && strings.HasPrefix(low, "openai-codex/") {
		bare := id[len("openai-codex/"):]
		if match, found := findInRuntime("codex", bare); found {
			return "codex", match, true
		}
		return "", "", false
	}

	// 2. Native Codex model -> synced OpenAI Responses runtime.
	if rt == "codex" && !strings.Contains(id, "/") {
		for _, candRT := range eligible {
			if candRT == rt {
				continue
			}
			if domain.RuntimeSupportsCodexSync(candRT) {
				if match, found := findInRuntime(candRT, "openai-codex/"+id, "openai/"+id); found {
					return candRT, match, true
				}
			}
		}
		return "", "", false
	}

	// 3. Exact custom `<provider>/<model>` shared across eligible runtimes.
	if strings.Contains(id, "/") {
		for _, candRT := range eligible {
			if strings.EqualFold(candRT, rt) {
				continue
			}
			if match, found := findInRuntime(candRT, id); found {
				return candRT, match, true
			}
		}
	}
	return "", "", false
}
