package ui

import (
	"fmt"
	"slices"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/egoist/mygo/style"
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
func providerBrandPalette(id string, p palette) (primary, secondary style.Color) {
	switch strings.ToLower(strings.TrimSpace(id)) {
	case "frequent":
		if p.Dark {
			return style.Hex("#D97706"), style.Hex("#FBBF24")
		}
		return style.Hex("#9A4A06"), style.Hex("#B45309")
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
func renderHighlightedLabel(p palette, text, query string, fontSize float32, weight int, fg style.Color) {
	query = strings.TrimSpace(query)
	var lowered string
	idx := -1
	if query != "" {
		lowered = strings.ToLower(text)
		idx = strings.Index(lowered, strings.ToLower(query))
	}
	if idx < 0 {
		ui.Text(text).Style(style.FontSize(fontSize), style.FontWeight(style.Weight(weight)), style.TextColor(fg), style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0))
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

	ui.RichText(func() {
		if start > 0 {
			ui.Text(string(runes[:start]))
		}
		ui.Text(string(runes[start:end])).Style(style.Background(hlBg), style.TextColor(hlFg))
		if end < len(runes) {
			ui.Text(string(runes[end:]))
		}
	}).Style(style.FontSize(fontSize), style.FontWeight(style.Weight(weight)), style.TextColor(fg), style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0))
}

func (s *desktop) setModelPickerConfig(key string) {
	s.modelConfigRowKey = key
	s.rxInit().modelConfigRowKey.Set(key)
}

func (s *desktop) setModelPickerEffortPopup(key string) {
	s.modelEffortPopKey = key
	s.rxInit().modelEffortPopKey.Set(key)
}

func (s *desktop) clearModelPickerMenus() {
	rx := s.rxInit()
	s.quickSpeedMenuOpen = false
	rx.quickSpeedMenuOpen.Set(false)
	s.modelPermMenuOpen = false
	rx.modelPermMenuOpen.Set(false)
	s.modelAgentMenuRT = ""
	rx.modelAgentMenuRT.Set("")
	s.modelManageOpen = false
	rx.modelManageOpen.Set(false)
}

type modelPickerSelection struct {
	id, label, effortLabel string
	effort                 domain.EffortLevel
	isOrch, ultra, quick   bool
	miniFrac               float32
}

func (s *desktop) modelPickerSelection(opts composerPickerOpts) modelPickerSelection {
	id := s.effectiveModelID(opts.RuntimeID, opts.Model, opts.FallbackModel)
	label := cleanBridgedCodexDisplayName(displayModelName(s, opts.RuntimeID, opts.Model, opts.FallbackModel), stripBridgedCodexPrefix(id))
	levels := s.pickerEffortsForModel(opts.RuntimeID, id)
	effort := s.resolvedEffort(opts.RuntimeID, id, opts.Effort)
	isOrch := s.isAGYOrchestrator(opts.RuntimeID, id)
	effLabel := s.tr("Effort default")
	if isOrch {
		orch := s.resolvedOrchestratorConfig(opts.RuntimeID, id, opts.Orchestrator)
		levels = s.pickerEffortsForModel(opts.RuntimeID, orch.PlannerModel)
		effort = orch.PlannerEffort
		planner := s.orchestratorModelShortTag(opts.RuntimeID, orch.PlannerModel)
		executor := s.orchestratorModelShortTag(opts.RuntimeID, orch.ExecutorModel)
		if planner != "" {
			effLabel = planner
			if executor != "" {
				effLabel += " / " + executor
			}
		}
	} else if len(levels) > 0 {
		effLabel = s.effortLabel(effort)
	}
	ultra := !opts.ModelOnly && len(levels) > 0 && effort == domain.EffortUltra
	miniFrac := float32(1)
	if len(levels) > 1 && !ultra {
		miniFrac = clampF32(float32(effortIndex(levels, effort)+1)/float32(len(levels)), 0.26, 1)
	}
	return modelPickerSelection{
		id: id, label: label, effortLabel: effLabel, effort: effort,
		isOrch: isOrch, ultra: ultra, miniFrac: miniFrac,
		quick: !opts.ModelOnly && !opts.ReadOnly && !opts.Disabled &&
			(len(levels) > 1 || isOrch || (opts.AllowSwitchRT && opts.RuntimeID != "")),
	}
}

func orchestratorCardKey(o *domain.OrchestratorConfig) string {
	if o == nil {
		return ""
	}
	return o.PlannerModel + "|" + string(o.PlannerEffort) + "|" + o.ExecutorModel + "|" + string(o.ExecutorEffort)
}

// composerModelPopover renders the composer trigger, full model directory, and quick configuration.
func (s *desktop) composerModelPopover(p palette, opts composerPickerOpts) {
	_ = p
	s.composerModelPopoverReactive(func() composerPickerOpts { return opts })
}

// composerModelPopoverReactive keeps the trigger capsule, focus state, and PopoverBase
// mounted across model/effort/speed/mode updates so selecting a model plays its smooth
// exit transition and dragging the thinking-level slider never remounts mid-drag.
func (s *desktop) composerModelPopoverReactive(getOpts func() composerPickerOpts) {
	if getOpts == nil {
		return
	}
	initOpts := ui.Untrack(getOpts)
	if initOpts.FullOpen == nil {
		return
	}
	key := initOpts.Key
	modelOnly := initOpts.ModelOnly
	window := ui.Current().Size()
	rx := s.rxInit()
	optsMemo := ui.NewMemoFunc(getOpts, nil)
	full := s.bindPickerOpen(initOpts.FullOpen)
	legacyQuick := s.bindPickerOpen(initOpts.QuickOpen)
	canOpen := func() bool {
		return !optsMemo.Get().Disabled || s.debugPreviewDisabledPicker
	}
	selection := ui.NewMemo(func() modelPickerSelection {
		_ = rx.probesRev.Get()
		_ = rx.settingsRev.Get()
		_ = rx.language.Get()
		return s.modelPickerSelection(optsMemo.Get())
	})
	twin := func() bool { return selection.Get().quick }
	quick := func() bool {
		return rx.modelEffortPopKey.Get() == key && !full.Get() && selection.Get().quick
	}
	visible := func() bool {
		isFull := full.Get()
		return canOpen() && (isFull || quick())
	}
	popupOpen := ui.NewSignal(ui.Untrack(visible))
	configRev := ui.NewSignal[uint64](0)
	closeAll := func() {
		s.clearModelPickerMenus()
		s.setModelPickerConfig("")
		if rx.modelEffortPopKey.Peek() == key {
			s.setModelPickerEffortPopup("")
		}
		s.setModelPickerIndex(-1)
		if legacyQuick != nil {
			legacyQuick.Set(false)
		}
		full.Set(false)
	}
	openFull := func() {
		opts := optsMemo.Peek()
		s.setModelPickerConfig("")
		s.setModelPickerIndex(-1)
		s.prepareFullModelPicker(opts.AllowSwitchRT && !opts.ReadOnly, opts.RuntimeID)
		full.Set(true)
		s.setModelPickerEffortPopup("")
	}
	if legacyQuick != nil {
		ui.Watch(legacyQuick.Get, func(open, _ bool) {
			if open {
				legacyQuick.Set(false)
				if ui.Untrack(canOpen) {
					full.Set(true)
				}
			}
		})
	}
	ui.Watch(full.Get, func(open, _ bool) {
		if !open {
			return
		}
		if !ui.Untrack(canOpen) {
			closeAll()
			return
		}
		if rx.modelEffortPopKey.Peek() == key {
			s.setModelPickerEffortPopup("")
		}
		s.modelSearchFocus = false
	})
	ui.Watch(visible, func(open, _ bool) { popupOpen.Set(open) })
	ui.Watch(popupOpen.Get, func(open, wasOpen bool) {
		if wasOpen && !open {
			closeAll()
		}
	})

	// Keep one stable pill anchor across single/twin switches so PopoverBase never
	// tears down mid-close or mid-drag, and paint its keyboard focus ring unclipped
	// via DrawOver instead of letting anchor's Overflow(Clip) slice child button rings.
	var btn, quickBtn ui.Element
	var focus *popoverFocusHandle
	anchor := ui.Row().Key(key+"-pill-wrap").Style(
		style.Height(26), style.Radius(13), style.Align(style.Center),
		style.Shrink(1), style.MinWidth(0), style.Overflow(style.Clip),
	)
	s.drawModelPickerTrigger(anchor, visible, func() bool { return optsMemo.Get().Disabled })
	anchor.Children(func() {
		btn = s.renderModelPickerTrigger(key, modelOnly, optsMemo, selection, full.Get, twin)
		btn.OnClick(func() {
			if !ui.Untrack(canOpen) {
				return
			}
			if full.Peek() {
				closeAll()
			} else {
				openFull()
			}
		})
		ui.Show(twin, func() {
			ui.Box().Style(style.Width(1), style.Height(13), style.NoShrink(true), style.Background(func() style.Color {
				if s.pal().Dark {
					return style.RGBA(255, 255, 255, 0.14)
				}
				return style.RGBA(22, 26, 34, 0.12)
			}))
			qb := s.renderQuickModelTrigger(key, optsMemo, selection, quick, func() {
				if rx.modelEffortPopKey.Peek() == key {
					s.setModelPickerEffortPopup("")
				} else {
					s.setModelPickerConfig("")
					s.setModelPickerEffortPopup(key)
					full.Set(false)
				}
			})
			quickBtn = qb
			if focus != nil {
				focus.TrackTrigger(qb)
			}
			ui.Effect(func() {
				_ = qb.FocusVisible()
				anchor.Repaint()
			})
			ui.OnCleanup(func() {
				if quickBtn == qb {
					quickBtn = ui.Element{}
				}
				anchor.Repaint()
			})
		})
	})
	ui.Effect(func() {
		_ = btn.FocusVisible()
		anchor.Repaint()
	})
	anchor.DrawOver(func(pt *ui.Painter, r ui.Rect) {
		if btn.FocusVisible() || (quickBtn.Valid() && quickBtn.FocusVisible()) {
			pt.FocusRing(r, 13)
		}
	})
	overlay.Tooltip(btn, func() string {
		opts := optsMemo.Get()
		if opts.Disabled {
			return opts.DisabledReason
		}
		return ""
	}, overlay.TooltipProps{})

	focus = syncPopoverFocus(btn, popupOpen.Get)
	if quickBtn.Valid() {
		focus.TrackTrigger(quickBtn)
	}
	ui.PopoverBase(anchor, popupOpen, func(panel ui.Element) {
		panel.Key(key + "-pop").Style(style.TextColor(func() style.Color { return s.pal().Text }))
		focus.TrackPanel(panel)
		// Latch the active popover view mode while closing so panel children remain
		// mounted when popLayer/leaveLayer snapshots them for the 175ms exit transition.
		viewMode := ui.NewSignal("full")
		if !full.Peek() && ui.Untrack(quick) {
			viewMode.Set("quick")
		}
		ui.Watch(func() string {
			if full.Get() {
				return "full"
			}
			if quick() {
				return "quick"
			}
			return ""
		}, func(next, _ string) {
			if next != "" {
				viewMode.Set(next)
			}
		})
		panel.Children(func() {
			// Put upwardPopupTransition on a single content wrapper inside panel rather
			// than on panel (l.root) alone: mygo's leaveLayer calls leaveChildren(l.root)
			// and removes direct children without Exit, whereas startExit(popWrap) keeps
			// popWrap and its entire card subtree intact through the 175ms exit fade/slide.
			ui.Box().Key(key + "-pop-wrap").Style(s.upwardPopupTransition()).PassThrough(true).Children(func() {
				ui.Show(func() bool { return viewMode.Get() == "full" }, func() {
					s.renderModelPickerPanel(key, modelOnly, optsMemo, selection, configRev, closeAll)
				}, func() {
					type quickCardKey struct {
						dark, spring, nebula, mono bool
						lang                       string
						mpRev                      uint64
						rt, id, model, fallback    string
						isOrch, readOnly, disabled bool
						cardW                      float32
						orchKey                    string
					}
					ui.DynamicOn(func() quickCardKey {
						p := s.pal()
						lang := rx.language.Get()
						mpRev := rx.mpRev.Get()
						opts := optsMemo.Get()
						active := selection.Get()
						cardW := float32(276)
						if active.isOrch {
							cardW = 308
						}
						if winW := window.Get().Width; winW > 0 && winW < cardW+24 {
							cardW = max(float32(248), winW-24)
						}
						orchKey := ""
						if active.isOrch {
							orchKey = orchestratorCardKey(opts.Orchestrator)
						}
						return quickCardKey{
							dark: p.Dark, spring: p.Spring, nebula: p.Nebula, mono: p.Mono,
							lang: lang, mpRev: mpRev,
							rt: opts.RuntimeID, id: active.id, model: opts.Model, fallback: opts.FallbackModel,
							isOrch: active.isOrch, readOnly: opts.ReadOnly, disabled: opts.Disabled,
							cardW: cardW, orchKey: orchKey,
						}
					}, func(k quickCardKey) {
						p := s.palPeek()
						opts := optsMemo.Peek()
						active := selection.Peek()
						catalog := s.buildPickerCatalog(opts)
						cm := s.findCanonicalPickerModel(catalog, opts.RuntimeID, active.id, opts.Model, opts.FallbackModel)
						colors := modelPickerColors(p)
						s.renderCindyModelConfigCard(p, opts, cm, cindyConfigCardOpts{
							CardKey: key + "-quick-cfg-card", Width: k.cardW,
							PanelShadow: colors.shadow, DivColor: colors.divider,
							ActiveModel: true, ActiveRT: opts.RuntimeID, ActiveEffort: active.effort,
							IsOrch:            active.isOrch,
							HeaderActionLabel: s.trPair("Switch model", "换模型"), OnHeaderAction: openFull,
							OnClose: closeAll, OnConfigChange: func() { bumpU64(configRev) },
						})
					})
				})
			})
		})
	}, ui.Placement{Side: ui.SideTop, Align: style.End, Offset: 6})
}

func (s *desktop) drawModelPickerTrigger(el ui.Element, isOpen, disabled func() bool) {
	hovered := ui.NewSignal(false)
	el.OnHover(func(in bool) { hovered.Set(in) })
	ui.Effect(func() {
		_ = s.pal()
		_ = hovered.Get()
		_ = isOpen()
		_ = disabled()
		el.Repaint()
	})
	el.Draw(func(pt *ui.Painter, r ui.Rect) {
		p := s.palPeek()
		if ui.Untrack(disabled) {
			pt.Fill(r, p.Surface, 13)
			pt.Border(r, p.Border, 1, 13)
			return
		}
		paintModelPickerTrigger(pt, r, p, ui.Untrack(isOpen), hovered.Peek())
	})
}

func paintModelPickerTrigger(pt *ui.Painter, r ui.Rect, p palette, open, hovered bool) {
	if p.Dark {
		bg0, bg1 := style.RGBA(255, 255, 255, 0.10), style.RGBA(255, 255, 255, 0.05)
		bd := style.RGBA(255, 255, 255, 0.16)
		if open {
			bg0, bg1 = style.RGBA(255, 255, 255, 0.16), style.RGBA(255, 255, 255, 0.09)
			bd = style.RGBA(255, 255, 255, 0.30)
			pt.Shadow(r, 13, 0, 3, 12, 0, style.RGBA(0, 0, 0, 0.36))
		} else if hovered {
			bg0, bg1 = style.RGBA(255, 255, 255, 0.14), style.RGBA(255, 255, 255, 0.07)
			bd = style.RGBA(255, 255, 255, 0.24)
		}
		pt.FillGradient(r, ui.LinearGradient{
			Angle: 100,
			Stops: []ui.GradientStop{{Color: bg0, At: 0}, {Color: bg1, At: 1}},
		}, 13)
		pt.Border(r, bd, 1, 13)
		return
	}
	bg0, bg1 := style.RGBA(255, 255, 255, 0.68), style.RGBA(238, 244, 246, 0.48)
	if p.Spring {
		bg0, bg1 = style.RGBA(255, 255, 255, 0.72), style.RGBA(234, 246, 242, 0.54)
	} else if p.Nebula && !p.Mono {
		bg0, bg1 = style.RGBA(255, 255, 255, 0.72), style.RGBA(238, 234, 255, 0.52)
	}
	bd := style.RGBA(255, 255, 255, 0.84)
	if open {
		bg0 = style.RGBA(255, 255, 255, 0.86)
		bd = style.RGBA(255, 255, 255, 0.96)
		pt.Shadow(r, 13, 0, 3, 12, 0, style.RGBA(18, 24, 34, 0.12))
	} else if hovered {
		bg0 = style.RGBA(255, 255, 255, 0.78)
		bd = style.RGBA(255, 255, 255, 0.92)
		pt.Shadow(r, 13, 0, 2, 8, 0, style.RGBA(18, 24, 34, 0.08))
	} else {
		pt.Shadow(r, 13, 0, 1, 4, 0, style.RGBA(18, 24, 34, 0.06))
	}
	pt.FillGradient(r, ui.LinearGradient{
		Angle: 100,
		Stops: []ui.GradientStop{{Color: bg0, At: 0}, {Color: bg1, At: 1}},
	}, 13)
	pt.Border(r, bd, 1, 13)
}

func (s *desktop) renderModelPickerTrigger(key string, modelOnly bool, optsMemo *ui.Memo[composerPickerOpts], selection *ui.Memo[modelPickerSelection], open, twin func() bool) ui.Element {
	label := func() string {
		opts := optsMemo.Get()
		active := selection.Get()
		if modelOnly {
			return firstNonEmptyUI(opts.TriggerLabel, active.label)
		}
		return active.label + " " + active.effortLabel
	}
	btn := ui.ButtonBase().Key(key).Label(label).Expanded(open).Disabled(func() bool { return optsMemo.Get().Disabled }).FocusRing(false).Style(
		style.Height(26), style.Gap(4.5), style.Align(style.Center),
		style.Shrink(1), style.MinWidth(0), style.Cursor(style.CursorPointer), style.Disabled(style.Opacity(0.55), style.Cursor(style.CursorNotAllowed)),
		s.palStyle(func(p palette) style.Attr { return p.TransitionAttr }),
		style.Dynamic(func() style.Attr {
			if twin() {
				return style.Of(style.Radius(0), style.Padding(0, 5.5, 0, 3.5), s.modelPickerZoneStyle(open, false))
			}
			return style.Of(style.Radius(13), style.Padding(0, 7.5, 0, 3.5), style.Background(style.Transparent))
		}),
	)
	chev := s.animatedDisclosureProgress(open, s.reduceMotion)
	btn.Children(func() {
		s.renderModelPickerLogo(modelOnly, optsMemo, selection)
		ui.Text(func() string {
			if modelOnly {
				if lbl := optsMemo.Get().TriggerLabel; lbl != "" {
					return lbl
				}
			}
			return selection.Get().label
		}).Style(style.FontSize(11.5), style.FontWeight(620), style.TextColor(func() style.Color { return s.pal().Text }),
			style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0))
		ui.Show(func() bool { return !twin() && !modelOnly }, func() {
			ui.DynamicOn(func() string { return optsMemo.Get().RuntimeID }, func(rt string) {
				if rt == "" {
					return
				}
				ui.Box().Key(key+"-cap-agent").Style(style.Width(16), style.Height(16), style.Radius(8), style.Align(style.Center), style.Justify(style.Center),
					style.Background(func() style.Color { return s.pal().Surface.Alpha(0.76) }), style.NoShrink(true), style.BorderWidth(1),
					style.BorderColor(func() style.Color { return s.pal().BorderSubtle })).Children(func() { runtimeLogo(rt, 10.5) })
			})
			s.renderModelPickerEffortMark(key, optsMemo, selection, false)
		})
		ui.Icon(kubai.ChevronDown()).Style(style.FontSize(10), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.NoShrink(true),
			ui.LivePose(func() style.Transform { return style.Transform{Rotate: 180 * chev.Get()} }))
	})
	return btn
}

func (s *desktop) renderModelPickerLogo(modelOnly bool, optsMemo *ui.Memo[composerPickerOpts], selection *ui.Memo[modelPickerSelection]) {
	ui.Show(func() bool { return modelOnly && optsMemo.Get().TriggerLabel != "" }, func() {
		ui.Box().Style(style.Width(18), style.Height(18), style.Radius(5), style.Align(style.Center), style.Justify(style.Center),
			style.Background(func() style.Color { return s.pal().AccentSurface }), style.NoShrink(true)).Children(func() {
			ui.Icon(kubai.Sparkles()).Style(style.FontSize(11), style.TextColor(func() style.Color { return s.pal().Accent }))
		})
	}, func() {
		ui.Box().Style(style.Width(18), style.Height(18), style.Radius(9), style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true), style.BorderWidth(1),
			s.palStyle(func(p palette) style.Attr {
				if p.Dark {
					return style.Of(style.Background(style.RGBA(255, 255, 255, 0.08)), style.BorderColor(style.RGBA(255, 255, 255, 0.14)))
				}
				if modelOnly {
					return style.Of(style.Background(p.SurfaceRaised), style.BorderColor(p.BorderSubtle))
				}
				return style.Of(style.Background(style.RGBA(255, 255, 255, 0.78)), style.BorderColor(style.RGBA(22, 26, 34, 0.10)))
			}),
		).Children(func() {
			ui.DynamicOn(func() [2]string { return [2]string{optsMemo.Get().RuntimeID, selection.Get().id} }, func(k [2]string) { modelLogo(k[0], k[1], 13.5) })
		})
	})
}

func (s *desktop) modelPickerZoneStyle(open func() bool, quick bool) style.Attr {
	return s.palStyle(func(p palette) style.Attr {
		hoverAlpha, activeAlpha := float32(0.36), float32(0.50)
		if quick {
			activeAlpha = 0.54
		}
		if p.Dark {
			hoverAlpha, activeAlpha = 0.06, 0.10
			if quick {
				activeAlpha = 0.11
			}
		}
		if open() {
			return style.Background(style.RGBA(255, 255, 255, activeAlpha))
		}
		return style.Of(style.Background(style.Transparent), style.Hover(style.Background(style.RGBA(255, 255, 255, hoverAlpha))))
	})
}

func (s *desktop) renderQuickModelTrigger(key string, optsMemo *ui.Memo[composerPickerOpts], selection *ui.Memo[modelPickerSelection], open func() bool, toggle func()) ui.Element {
	label := func() string { return s.trSig("Execution agent")() + " · " + selection.Get().effortLabel }
	btn := ui.ButtonBase().Key(key+"-quick-effort").Label(label).Expanded(open).FocusRing(false).Style(
		style.Height(26), style.Padding(0, 7.5, 0, 5.5), style.Gap(4), style.Align(style.Center), style.NoShrink(true),
		style.Cursor(style.CursorPointer), s.modelPickerZoneStyle(open, true), s.palStyle(func(p palette) style.Attr { return p.TransitionAttr }),
	)
	btn.Children(func() {
		ui.DynamicOn(func() string { return optsMemo.Get().RuntimeID }, func(rt string) {
			if rt != "" {
				runtimeLogo(rt, 11.5)
			}
		})
		s.renderModelPickerEffortMark(key, optsMemo, selection, true)
	}).OnClick(toggle)
	overlay.Tooltip(btn, func() string {
		if open() {
			return ""
		}
		return runtimeName(optsMemo.Get().RuntimeID) + " · " + selection.Get().effortLabel
	}, overlay.TooltipProps{})
	return btn
}

func (s *desktop) renderModelPickerEffortMark(key string, optsMemo *ui.Memo[composerPickerOpts], selection *ui.Memo[modelPickerSelection], twin bool) {
	progress := ui.NewAnimated(selection.Peek().miniFrac, ui.Smooth)
	ui.Watch(func() float32 { return selection.Get().miniFrac }, func(fraction, _ float32) { progress.Set(fraction) })
	bar := ui.Box().Key(key+"-mini-cap").Style(style.Width(14), style.Height(4.5), style.Radius(2.25), style.NoShrink(true))
	ui.Effect(func() {
		_ = s.pal()
		_ = optsMemo.Get().RuntimeID
		_ = selection.Get()
		_ = progress.Get()
		bar.Repaint()
	})
	bar.Draw(func(pt *ui.Painter, r ui.Rect) {
		p := s.palPeek()
		track := style.RGBA(22, 26, 34, 0.12)
		if p.Dark {
			track = style.RGBA(255, 255, 255, 0.14)
		}
		pt.Fill(r, track, 2.25)
		r.W = min(r.W, max(4.5, r.W*progress.Peek()))
		if twin && selection.Peek().ultra {
			pt.FillGradient(r, ui.LinearGradient{Angle: 90, Oklab: true, Stops: []ui.GradientStop{
				{Color: p.UltraGrad[0], At: 0}, {Color: p.UltraGrad[1], At: 0.52}, {Color: p.UltraGrad[2], At: 1},
			}}, 2.25)
			pt.Shadow(r, 2.25, 0, 0, 5, 0, p.UltraGrad[1].Alpha(0.50))
			return
		}
		from, to := p.SendGrad[0], p.SendGrad[1]
		if !twin {
			spec := agentColors(optsMemo.Peek().RuntimeID, p.Dark)
			from, to = spec.GradFrom, spec.GradTo
			pt.Shadow(r, 2.25, 0, 0, 4, 0, spec.Acc.Alpha(0.38))
		} else if p.Mono {
			from, to = style.Hex("#23262E"), style.Hex("#58606E")
			if p.Dark {
				from, to = style.Hex("#9EA6B4"), style.Hex("#E4E8F0")
			}
		}
		pt.FillGradient(r, ui.LinearGradient{Angle: 90, Oklab: true, Stops: []ui.GradientStop{{Color: from, At: 0}, {Color: to, At: 1}}}, 2.25)
	})
	ui.Text(func() string { return selection.Get().effortLabel }).Style(style.FontSize(11), style.FontWeight(550), style.SingleLine(true),
		style.TextColor(func() style.Color {
			p := s.pal()
			if selection.Get().ultra {
				return p.Accent2
			}
			return p.Text
		}), style.MaxWidth(96), style.Ellipsis("…"))
}

type pickerColors struct {
	shadow, divider, searchDivider, rail, keyboard, keyboardBorder style.Color
}

func modelPickerColors(p palette) pickerColors {
	switch {
	case p.Dark:
		return pickerColors{style.RGBA(0, 0, 0, 0.62), style.RGBA(255, 255, 255, 0.08), style.RGBA(255, 255, 255, 0.07), style.RGBA(255, 255, 255, 0.032), style.RGBA(255, 255, 255, 0.04), style.RGBA(255, 255, 255, 0.16)}
	case p.Mono:
		return pickerColors{style.RGBA(0, 0, 0, 0.14), style.RGBA(0, 0, 0, 0.09), style.RGBA(0, 0, 0, 0.08), style.RGBA(0, 0, 0, 0.045), style.RGBA(0, 0, 0, 0.05), style.RGBA(0, 0, 0, 0.14)}
	case p.Spring:
		return pickerColors{style.RGBA(36, 42, 53, 0.16), style.RGBA(182, 168, 140, 0.24), style.RGBA(182, 168, 140, 0.24), style.RGBA(182, 168, 140, 0.085), style.RGBA(255, 255, 255, 0.52), style.RGBA(182, 168, 140, 0.35)}
	default:
		return pickerColors{style.RGBA(60, 44, 130, 0.213), style.RGBA(34, 26, 82, 0.065), style.RGBA(34, 26, 82, 0.055), style.RGBA(34, 26, 82, 0.025), style.RGBA(34, 26, 82, 0.030), style.RGBA(34, 26, 82, 0.120)}
	}
}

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
	query        string
	count        int
}

func (s *desktop) renderModelPickerPanel(key string, modelOnly bool, optsMemo *ui.Memo[composerPickerOpts], selection *ui.Memo[modelPickerSelection], configRev *ui.Signal[uint64], closeAll func()) {
	rx := s.rxInit()
	window := ui.Current().Size()
	const (
		railW          float32 = 42
		searchH        float32 = 42
		modelTabRecent         = "recent"
		modelTabFreq           = "frequent"
	)
	initOpts := optsMemo.Peek()
	showRail := !initOpts.ReadOnly && initOpts.AllowSwitchRT
	catalog := ui.NewMemoFunc(func() []pickerProviderGroup {
		_ = rx.probesRev.Get()
		_ = rx.settingsRev.Get()
		_ = rx.mpRev.Get()
		return s.buildPickerCatalog(optsMemo.Get())
	}, nil)
	committed := ui.NewMemoFunc(func() pickerCanonicalModel {
		opts := optsMemo.Get()
		return s.findCanonicalPickerModel(catalog.Get(), opts.RuntimeID, selection.Get().id, opts.Model, opts.FallbackModel)
	}, nil)
	tab := ui.NewMemo(func() string {
		key := rx.modelProviderTab.Get()
		if !showRail {
			return ""
		}
		if key == "" || key == modelTabRecent || key == modelTabFreq {
			return key
		}
		for _, g := range catalog.Get() {
			if g.Key == key {
				return key
			}
		}
		return ""
	})
	railOrder := ui.NewMemoFunc(func() []string {
		groups := catalog.Get()
		order := []string{"", modelTabRecent, modelTabFreq}
		for _, g := range groups {
			order = append(order, g.Key)
		}
		return order
	}, slices.Equal)
	railIndexOf := func(id string) int { return max(0, slices.Index(railOrder.Get(), id)) }
	switchRail := func(key string) {
		if !showRail || key == rx.modelProviderTab.Peek() {
			return
		}
		s.modelProviderTab = key
		rx.modelProviderTab.Set(key)
		s.clearModelPickerMenus()
	}
	cycleRail := func(delta int) {
		if !showRail {
			return
		}
		order := railOrder.Peek()
		index := max(0, slices.Index(order, tab.Peek()))
		switchRail(order[(index+delta+len(order))%len(order)])
	}
	if s.modelListScroll == nil {
		s.modelListScroll = ui.NewScrollState()
	}
	if s.modelRailScroll == nil {
		s.modelRailScroll = ui.NewScrollState()
	}
	ui.Watch(func() string {
		return tab.Get() + "|" + strings.ToLower(strings.TrimSpace(rx.modelSearch.Get()))
	}, func(key, _ string) {
		if key != s.modelLastSearchKey {
			s.modelLastSearchKey = key
			s.setModelPickerIndex(-1)
			s.modelListScroll.ScrollTo(0, 0)
		}
	})
	type kbItem struct {
		isGroup     bool
		groupKey    string
		model       pickerCanonicalModel
		overrideRT  string
		overrideMID string
		overrideEff domain.EffortLevel
		fromRecent  bool
	}

	type pickerDirectory struct {
		rows      []pickerListRow
		keyboard  []kbItem
		listIndex []int
		matched   map[string]bool
		exact     bool
	}
	directory := ui.NewMemoFunc(func() pickerDirectory {
		opts := optsMemo.Get()
		groups := catalog.Get()
		groupByKey := make(map[string]pickerProviderGroup, len(groups))
		canonicalByKey := make(map[string]pickerCanonicalModel)
		for _, g := range groups {
			groupByKey[g.Key] = g
			for _, model := range g.Models {
				canonicalByKey[model.CanonicalKey] = model
			}
		}
		if model := committed.Get(); model.CanonicalKey != "" {
			canonicalByKey[model.CanonicalKey] = model
		}
		rawSearch := rx.modelSearch.Get()
		if opts.ReadOnly {
			rawSearch = ""
		}
		query := strings.ToLower(strings.TrimSpace(rawSearch))
		tab := tab.Get()
		isRecentTab := tab == modelTabRecent
		isFrequentTab := tab == modelTabFreq
		isAllTab := tab == ""
		// Compute search matches across ALL connected providers & deduplicated models.
		matchedGroupSet := make(map[string]bool)
		var matchedGroups []pickerProviderGroup
		var searchModelMatches []pickerCanonicalModel
		exactMatch := false

		if query != "" {
			for _, g := range groups {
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
							if strings.EqualFold(strings.TrimSpace(mid), strings.TrimSpace(rawSearch)) {
								exactMatch = true
							}
						}
						if cm.PrimaryModel.MatchesID(rawSearch) {
							exactMatch = true
						}
					}
				}
			}
		}

		// Build browsed provider groups for non-search views.
		var browsedGroups []pickerProviderGroup
		if isAllTab || isFrequentTab || isRecentTab || !showRail {
			browsedGroups = groups
		} else if g, ok := groupByKey[tab]; ok {
			browsedGroups = []pickerProviderGroup{g}
		}

		// Build usage lookup for Frequent tab.
		usedModels := make(map[string]int)
		if isFrequentTab && query == "" {
			_ = rx.usageRev.Get()
			_ = rx.prefsRev.Get()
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
			for _, th := range rx.threads.Get() {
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
				for _, th := range rx.threads.Get() {
					if th.Runtime == "" || th.Model == "" {
						continue
					}
					cm := s.findCanonicalPickerModel(groups, th.Runtime, th.Model, th.Model, "")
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
			listRows = append(listRows, pickerListRow{kind: pkSearchHeader, key: "srch-hdr", query: rawSearch, count: len(searchModelMatches)})
			kbIdx := 0
			for _, g := range matchedGroups {
				appendKB(pickerListRow{kind: pkSearchGroup, key: "s-grp:" + g.Key, query: query, kbIdx: kbIdx, group: g})
				kbIdx++
			}
			for _, cm := range searchModelMatches {
				appendKB(pickerListRow{
					kind: pkModel, key: "srch:" + cm.CanonicalKey, query: query, kbIdx: kbIdx,
					model: cm, keyPrefix: "srch", showProvider: true,
				})
				kbIdx++
			}
			if raw := strings.TrimSpace(rawSearch); raw != "" && !exactMatch && !opts.ReadOnly {
				targetRT := opts.RuntimeID
				if g, ok := groupByKey[tab]; ok && g.LoginRT != "" {
					targetRT = g.LoginRT
				}
				listRows = append(listRows, pickerListRow{kind: pkCustomModel, key: "custom:" + raw, customRaw: raw, customRT: targetRT})
			}
		case isRecentTab:
			listRows = append(listRows, pickerListRow{kind: pkRecentHeader, key: "rec-hdr", firstHeader: true, count: len(kbItems)})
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
			listRows = append(listRows, pickerListRow{kind: pkFrequentHeader, key: "fav-hdr", firstHeader: true, count: len(kbItems)})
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

		return pickerDirectory{rows: listRows, keyboard: kbItems, listIndex: kbToListIdx, matched: matchedGroupSet, exact: exactMatch}
	}, nil)
	ui.Watch(func() int { return len(directory.Get().keyboard) }, func(count, _ int) {
		if rx.modelSelectedIdx.Peek() >= count {
			s.setModelPickerIndex(count - 1)
		}
	})
	commitAndClose := func(cm pickerCanonicalModel, overrideRT, overrideMID string, overrideEff domain.EffortLevel) {
		opts := optsMemo.Peek()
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
		if appliedEff != "" && !modelOnly {
			if onEff := optsMemo.Peek().OnSelectEffort; onEff != nil {
				rowEffs := s.pickerEffortsForModel(rt, mid)
				if slices.Contains(rowEffs, appliedEff) {
					onEff(appliedEff)
				}
			}
		}
		if !modelOnly {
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
		s.setModelPickerSearch("")
		closeAll()
	}

	panelWidth := func() float32 {
		width := float32(364)
		if !showRail {
			width = 320
		}
		if windowWidth := window.Get().Width; windowWidth > 0 && windowWidth < width+28 {
			return max(float32(304), windowWidth-28)
		}
		return width
	}
	panelHeight := func() float32 {
		height := float32(356)
		if modelOnly {
			height = 320
		}
		if windowHeight := window.Get().Height; windowHeight > 0 && windowHeight < height+92 {
			return max(float32(280), windowHeight-92)
		}
		return height
	}
	configTarget := ui.NewMemoFunc(func() pickerCanonicalModel {
		opts := optsMemo.Get()
		key := rx.modelConfigRowKey.Get()
		if key == "" || opts.ReadOnly || opts.Disabled {
			return pickerCanonicalModel{}
		}
		for _, group := range catalog.Get() {
			for _, model := range group.Models {
				if model.CanonicalKey == key {
					return model
				}
			}
		}
		if active := committed.Get(); active.CanonicalKey == key {
			return active
		}
		return pickerCanonicalModel{}
	}, nil)
	type modelTarget struct{ runtime, id string }
	configModel := ui.NewMemo(func() modelTarget {
		_ = configRev.Get()
		opts := optsMemo.Get()
		model := configTarget.Get()
		rt, id := s.modelPickerRowTarget(opts, model, s.isCanonicalModelSelected(model, opts), "", "", false)
		return modelTarget{runtime: rt, id: id}
	})
	configWidth := ui.NewMemo(func() float32 {
		model := configModel.Get()
		if s.isAGYOrchestrator(model.runtime, model.id) {
			return 300
		}
		return 262
	})
	canFloatConfig := func() bool {
		width := window.Get().Width
		return width <= 0 || width >= panelWidth()+configWidth.Get()+150
	}
	var revealRow func(int)
	searchLabel := s.trSig("Search model or provider")
	renderProviderHeader := func(p palette, g pickerProviderGroup, isFirst bool) {
		topPad := float32(8)
		if isFirst {
			topPad = 3
		}
		ui.Row().Style(style.Width(style.Fill), style.Padding(topPad, 6, 3, 6), style.Gap(6), style.Align(style.Center), style.NoShrink(true)).Children(func() {
			s.renderPickerGroupBadge(p, g, 15, false)
			ui.Text(g.Name).Style(style.FontSize(12), style.FontWeight(620), style.TextColor(p.TextMuted), style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0))
			ui.Textf("· %d", len(g.Models)).Style(style.FontSize(11), style.FontFeatures("tnum"), style.TextColor(p.TextSubtle), style.SingleLine(true), style.NoShrink(true))
		})
	}

	ui.Row().Style(style.Gap(8), style.Align(style.Start)).PassThrough(true).Children(func() {
		ui.Show(func() bool { return configTarget.Get().CanonicalKey != "" && canFloatConfig() }, func() {
			type sideCfgKey struct {
				dark, spring, nebula, mono bool
				lang                       string
				canonicalKey, rt, mid      string
				selected, isOrch           bool
				readOnly, disabled         bool
				width                      float32
				orchKey                    string
			}
			ui.DynamicOn(func() sideCfgKey {
				lang := rx.language.Get()
				p := s.pal()
				opts := optsMemo.Get()
				model := configTarget.Get()
				target := configModel.Get()
				rt, mid := target.runtime, target.id
				selected := s.isCanonicalModelSelected(model, opts)
				isOrch := s.isAGYOrchestrator(rt, mid)
				orchKey := ""
				if isOrch {
					orchKey = orchestratorCardKey(opts.Orchestrator)
				}
				return sideCfgKey{
					dark: p.Dark, spring: p.Spring, nebula: p.Nebula, mono: p.Mono,
					lang: lang, canonicalKey: model.CanonicalKey, rt: rt, mid: mid,
					selected: selected, isOrch: isOrch, readOnly: opts.ReadOnly, disabled: opts.Disabled,
					width: configWidth.Get(), orchKey: orchKey,
				}
			}, func(k sideCfgKey) {
				p := s.palPeek()
				opts := optsMemo.Peek()
				model := configTarget.Peek()
				effort, _ := s.resolvedCanonicalEffort(model, k.rt, k.mid, k.selected, selection.Peek().effort)
				colors := modelPickerColors(p)
				ui.Box().Style(style.Margin(40, 0, 0, 0), style.NoShrink(true)).Children(func() {
					s.renderCindyModelConfigCard(p, opts, model, cindyConfigCardOpts{
						CardKey: key + "-side-cfg-" + model.CanonicalKey, Width: k.width,
						PanelShadow: colors.shadow, DivColor: colors.divider, ActiveModel: k.selected,
						ActiveRT: k.rt, ActiveEffort: effort, IsOrch: k.isOrch,
						OnApplyAndClose: func(rt, mid string, eff domain.EffortLevel) { commitAndClose(model, rt, mid, eff) },
						OnClose:         func() { s.setModelPickerConfig("") }, OnConfigChange: func() { bumpU64(configRev) },
					})
				})
			})
		})
		card := ui.Box().Key(key+"-studio-card").Style(style.Width(panelWidth), style.Height(panelHeight))
		card.Children(func() {
			// Keep the rounded glass surface beside the scroll region to avoid a rounded clip on each row.
			ui.Box().Key(key+"-studio-card-bg").Style(
				style.Position(style.Absolute), style.Width(style.Fill), style.Height(style.Fill), style.ZIndex(-1), style.Radius(radiusShell),
				style.BorderWidth(1), style.BorderColor(s.palColor(liquidGlassBorder)),
				style.Shadow(func() style.BoxShadow {
					return style.BoxShadow{Y: 16, Blur: 42, Color: modelPickerColors(s.pal()).shadow}
				}),
			).IgnoreInput(true).MaterialFunc(func() ui.Material { return liquidPopoverMaterialAlpha(s.pal(), 0.30, 0.36, 0.42, false) })
			ui.Row().Key(key+"-studio-card-body").Style(style.Position(style.Absolute), style.Top(1), style.Bottom(1), style.Left(1), style.Right(1), style.MinWidth(0), style.MinHeight(0)).Children(func() {
				if showRail {
					s.renderModelPickerRail(key, railW, catalog, tab.Get, func() string { return strings.TrimSpace(rx.modelSearch.Get()) },
						func(k string) bool { return directory.Get().matched[k] }, switchRail, closeAll)
				}
				ui.Column().Style(style.Grow(1), style.Height(style.Fill), style.MinWidth(0), style.MinHeight(0)).Children(func() {
					ui.Box().Style(style.Width(style.Fill), style.Height(searchH), style.Padding(6, 9), style.NoShrink(true), style.BorderWidth(0, 0, 1, 0),
						style.BorderColor(func() style.Color { return modelPickerColors(s.pal()).searchDivider })).Children(func() {
						searchPill := ui.Row().Key(key+"-search-pill").Style(style.Width(style.Fill), style.Height(30), style.Padding(0, 9), style.Gap(7), style.Align(style.Center))
						styleGlassField(searchPill, s.pal, nil)
						if initOpts.ReadOnly {
							searchPill.Style(style.Opacity(0.6))
						}
						searchPill.Children(func() {
							ui.Icon(kubai.Search()).Style(style.FontSize(13.5), style.TextColor(func() style.Color { return s.pal().TextSubtle }), style.NoShrink(true))
							in := glassTextInput(s.pal, rx.modelSearch)
							in.Placeholder(searchLabel).OnChange(func() { s.modelSearch = rx.modelSearch.Peek() })
							in.OnTextKey(func(tk ui.TextKey) bool {
								opts := optsMemo.Peek()
								dir := directory.Peek()
								kbItems, kbToListIdx := dir.keyboard, dir.listIndex
								exactMatch := dir.exact
								index := rx.modelSelectedIdx.Peek()
								committedCanonical := committed.Peek()
								switch tk.Key {
								case ui.KeyEscape:
									if rx.modelConfigRowKey.Peek() != "" {
										s.setModelPickerConfig("")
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
									index = (max(index, -1) + 1) % len(kbItems)
									s.setModelPickerIndex(index)
									if li := kbToListIdx[index]; li >= 0 && revealRow != nil {
										revealRow(li)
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
									if index <= 0 || index >= len(kbItems) {
										index = len(kbItems) - 1
									} else {
										index--
									}
									s.setModelPickerIndex(index)
									if li := kbToListIdx[index]; li >= 0 && revealRow != nil {
										revealRow(li)
									}
									return true
								case ui.KeyLeft:
									// Cindy §1.3: ← toggles Config Card for focused/active model when search is empty.
									if strings.TrimSpace(tk.Text()) == "" && !opts.ReadOnly && !opts.Disabled {
										targetKey := ""
										if index >= 0 && index < len(kbItems) && !kbItems[index].isGroup {
											targetKey = kbItems[index].model.CanonicalKey
										} else if committedCanonical.CanonicalKey != "" {
											targetKey = committedCanonical.CanonicalKey
										}
										if targetKey != "" {
											if rx.modelConfigRowKey.Peek() == targetKey {
												s.setModelPickerConfig("")
											} else {
												s.setModelPickerConfig(targetKey)
											}
											return true
										}
									}
								case ui.KeyEnter:
									if opts.ReadOnly || opts.Disabled {
										return true
									}
									if index >= 0 && index < len(kbItems) {
										chosen := kbItems[index]
										if chosen.isGroup {
											s.setModelPickerSearch("")
											switchRail(chosen.groupKey)
											return true
										}
										commitAndClose(chosen.model, chosen.overrideRT, chosen.overrideMID, chosen.overrideEff)
										return true
									}
									if len(kbItems) > 0 && (strings.TrimSpace(tk.Text()) == "" || exactMatch) {
										chosen := kbItems[0]
										if chosen.isGroup {
											s.setModelPickerSearch("")
											switchRail(chosen.groupKey)
											return true
										}
										commitAndClose(chosen.model, chosen.overrideRT, chosen.overrideMID, chosen.overrideEff)
										return true
									}
									if raw := strings.TrimSpace(tk.Text()); raw != "" && opts.OnSelectModel != nil {
										targetRT := opts.RuntimeID
										for _, g := range catalog.Peek() {
											if g.Key == tab.Peek() && g.LoginRT != "" {
												targetRT = g.LoginRT
												break
											}
										}
										opts.OnSelectModel(targetRT, raw)
										s.setModelPickerSearch("")
										closeAll()
										return true
									}
								}
								return false
							})
							in.Key(key+"-search").Label(searchLabel).FocusRing(false).Disabled(func() bool {
								o := optsMemo.Get()
								return o.ReadOnly || o.Disabled
							}).Style(
								style.PlaceholderColor(func() style.Color { return s.pal().TextSubtle }), style.Grow(1), style.MinWidth(0),
								style.FontSize(13), style.TextColor(func() style.Color { return s.pal().Text }),
							)
							if !initOpts.ReadOnly && !initOpts.Disabled {
								in.AutoFocus()
							}
							ui.Show(func() bool { return rx.modelSearch.Get() != "" && !optsMemo.Get().ReadOnly }, func() {
								ui.ButtonBase().Key(key+"-search-clr").Label(s.trSig("Clear search")).Disabled(func() bool { return optsMemo.Get().Disabled }).Style(
									style.Width(17), style.Height(17), style.Radius(8.5), style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
									style.Cursor(style.CursorPointer), s.palStyle(func(p palette) style.Attr { return style.Hover(style.Background(p.SurfaceHover)) }),
								).Children(func() {
									ui.Icon(kubai.X()).Style(style.FontSize(10.5), style.TextColor(func() style.Color { return s.pal().TextMuted }))
								}).OnClick(func() {
									s.setModelPickerSearch("")
									in.Focus()
								})
							}, func() {
								if modelOnly {
									return
								}
								ui.Row().Style(style.Height(19), style.Padding(0, 5.5), style.Radius(5), style.Align(style.Center), style.Justify(style.Center), style.BorderWidth(1), style.NoShrink(true),
									s.palStyle(func(p palette) style.Attr {
										colors := modelPickerColors(p)
										return style.Of(style.Background(colors.keyboard), style.BorderColor(colors.keyboardBorder))
									}),
								).Children(func() {
									ui.Text("Ctrl M").Style(style.Font(func() string { return s.pal().CodeFont }), style.FontSize(10), style.TextColor(func() style.Color { return s.pal().TextMuted }), style.SingleLine(true))
								})
							})
						})
					})
					highlight := s.pickerHighlightRows(radiusControl, func() string {
						dir, idx := directory.Get(), rx.modelSelectedIdx.Get()
						if idx >= 0 && idx < len(dir.listIndex) && dir.listIndex[idx] >= 0 {
							return dir.rows[dir.listIndex[idx]].key
						}
						return ""
					})
					stagger := beginMenuStagger(card, key+"-models-list", len(directory.Peek().rows), s.reduceMotionPeek(), s.themeWaveActivePeek())
					list := ui.List(func() []pickerListRow { return directory.Get().rows }, func(item pickerListRow) string { return item.key }, func(item pickerListRow, row ui.ListRow) {
						if idx := row.Index(); idx < menuStaggerMaxItems {
							stagger.Apply(row.Element(), idx, 1)
						}
						ui.Dynamic(func() {
							_ = rx.language.Get()
							p := s.pal()
							opts := optsMemo.Peek()
							colors := modelPickerColors(p)
							kbdBg, kbdBd := colors.keyboard, colors.keyboardBorder
							reduceMotion := s.reduceMotion()
							switch item.kind {
							case pkSearchHeader:
								ui.Row().Style(style.Width(style.Fill), style.Height(28), style.Padding(2, 6, 0, 6), style.Gap(6), style.Align(style.Center)).Children(func() {
									ui.Textf(s.tr("Search \"%s\""), strings.TrimSpace(item.query)).
										Style(style.FontSize(11.5), style.FontWeight(640), style.TextColor(p.Text), style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0))
									ui.Textf(s.tr("%d models"), item.count).
										Style(style.FontSize(11), style.TextColor(p.TextSubtle), style.SingleLine(true), style.NoShrink(true))
								})
							case pkSearchGroup:
								g := item.group
								gSlot := ui.Box().Style(style.Width(style.Fill), style.Padding(0, 0, 3, 0))
								gSlot.Children(func() {
									gRow := ui.ButtonBase().Key(key+"-s-grp-"+g.Key).Label(g.Name).
										Style(style.Width(style.Fill), style.Height(36), style.Padding(0, 9), style.Gap(9), style.Radius(radiusControl), style.Align(style.Center), style.Justify(style.Start), style.Cursor(style.CursorPointer)).Style(p.TransitionAttr)
									highlight.trackSlot(gSlot, gRow, item.key, func() bool { return false }, nil)
									gRow.Style(style.BorderWidth(1), style.Background(style.Transparent), style.BorderColor(style.Transparent),
										style.FocusVisible(style.BorderColor(p.Accent.Alpha(0.50))))
									paintElasticPillFallbackReactive(gRow, func() bool { return highlight.active() == item.key }, highlight.glide.Get, 0, highlight.paint)
									gRow.Children(func() {
										s.renderPickerGroupBadge(p, g, 18, false)
										ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(1)).Children(func() {
											renderHighlightedLabel(p, g.Name, item.query, 12.5, 600, p.Text)
											ui.Textf(s.tr("%d models"), len(g.Models)).
												Style(style.FontSize(10.5), style.TextColor(p.TextSubtle), style.SingleLine(true))
										})
										ui.Text("⏎").Style(style.Font(p.CodeFont), style.FontSize(10.5), style.TextColor(p.TextMuted), style.Height(19), style.Padding(0, 5.5), style.Radius(5), style.Background(kbdBg), style.BorderWidth(1), style.BorderColor(kbdBd), style.SingleLine(true), style.NoShrink(true))
									}).OnClick(func() {
										s.setModelPickerSearch("")
										switchRail(g.Key)
									})
								})
							case pkCustomModel:
								raw, targetRT := item.customRaw, item.customRT
								ui.Box().Style(style.Width(style.Fill), style.Padding(4, 2, 4, 2)).Children(func() {
									customRow := ui.ButtonBase().Key(key+"-use-custom").Label(raw).
										Style(style.Width(style.Fill), style.Height(34), style.Padding(0, 9), style.Gap(6), style.Radius(radiusControl), style.Align(style.Center), style.Justify(style.Start), style.Cursor(style.CursorPointer), style.Background(p.PrimaryFill.Alpha(0.12)), style.BorderWidth(1), style.BorderColor(p.Accent.Alpha(0.32)))
									customRow.Children(func() {
										ui.Icon(kubai.Plus()).Style(style.FontSize(13), style.TextColor(p.Accent), style.NoShrink(true))
										ui.Text(s.tr("Use custom model")+": "+raw).Style(style.FontSize(12), style.FontWeight(560), style.TextColor(p.Accent), style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0))
									}).OnClick(func() {
										if onSel := optsMemo.Peek().OnSelectModel; onSel != nil {
											onSel(targetRT, raw)
										}
										s.setModelPickerSearch("")
										closeAll()
									})
								})
							case pkRecentHeader:
								ui.Row().Style(style.Width(style.Fill), style.Height(28), style.Padding(2, 6, 0, 6), style.Gap(6), style.Align(style.Center)).Children(func() {
									ui.Icon(kubai.History()).Style(style.FontSize(13), style.TextColor(p.Accent), style.NoShrink(true))
									ui.Text(s.tr("Recent models")).Style(style.FontSize(12), style.FontWeight(640), style.TextColor(p.Text), style.SingleLine(true))
									ui.Textf("· %d", item.count).Style(style.FontSize(11), style.FontFeatures("tnum"), style.TextColor(p.TextSubtle), style.SingleLine(true))
								})
							case pkEmptyRecent:
								ui.Column().Style(style.Width(style.Fill), style.Padding(32, 16), style.Gap(6), style.Align(style.Center)).Children(func() {
									ui.Icon(kubai.History()).Style(style.FontSize(19), style.TextColor(p.TextSubtle))
									ui.Text(s.tr("No recent models yet")).Style(style.FontSize(12), style.TextColor(p.TextSubtle))
								})
							case pkFrequentHeader:
								ui.Row().Style(style.Width(style.Fill), style.Height(28), style.Padding(2, 6, 0, 6), style.Gap(6), style.Align(style.Center)).Children(func() {
									ui.Text("★").Style(style.FontSize(12.5), style.TextColor(p.Warning), style.SingleLine(true))
									ui.Text(s.tr("Frequent")).Style(style.FontSize(12), style.FontWeight(640), style.TextColor(p.Text), style.SingleLine(true))
									ui.Textf("· %d", item.count).Style(style.FontSize(11), style.FontFeatures("tnum"), style.TextColor(p.TextSubtle), style.SingleLine(true))
								})
							case pkEmptyFrequent:
								ui.Column().Style(style.Width(style.Fill), style.Padding(28, 16), style.Align(style.Center)).Children(func() {
									ui.Text(s.tr("No models available")).Style(style.FontSize(12), style.TextColor(p.TextSubtle))
								})
							case pkReadOnlyLock:
								ui.Row().Style(style.Width(style.Fill), style.Margin(4, 2, 4, 2), style.Padding(6, 9), style.Gap(6), style.Radius(7), style.Align(style.Center), style.Background(p.WarningFill.Alpha(0.14)), style.BorderWidth(1), style.BorderColor(p.WarningFill.Alpha(0.35))).Children(func() {
									ui.Textf(s.tr("Task session locked to %s · Read-only"), runtimeName(opts.RuntimeID)).
										Style(style.FontSize(11), style.FontWeight(560), style.TextColor(p.Warning), style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0))
									ui.Spacer()
									ui.Text(s.tr("Read-only badge")).Style(style.FontSize(10.5), style.FontWeight(600), style.TextColor(p.Warning), style.SingleLine(true), style.NoShrink(true))
								})
							case pkProviderHeader:
								renderProviderHeader(p, item.group, item.firstHeader)
							case pkEmptyProvider:
								if item.group.Probing {
									ui.Row().Style(style.Width(style.Fill), style.Padding(14, 10), style.Gap(6), style.Align(style.Center), style.Justify(style.Center)).Children(func() {
										paintSpinningIcon("ms-models-spin", kubai.LoaderCircle(), 13, 13, p.Accent, time.Second, reduceMotion)
										ui.Text(s.tr("Loading models…")).Style(style.FontSize(11.5), style.TextColor(p.TextSubtle))
									})
								} else {
									ui.Column().Style(style.Width(style.Fill), style.Padding(12, 10), style.Align(style.Center)).Children(func() {
										ui.Text(s.tr("No models available")).Style(style.FontSize(11.5), style.TextColor(p.TextSubtle))
									})
								}
							case pkModel:
								s.renderModelPickerRow(p, key, modelOnly, optsMemo, item, highlight, selection, configRev, canFloatConfig, commitAndClose)
							case pkEmptyCatalog:
								ui.Column().Style(style.Width(style.Fill), style.Padding(28, 14), style.Gap(10), style.Align(style.Center)).Children(func() {
									ui.Icon(kubai.KeyRound()).Style(style.FontSize(20), style.TextColor(p.TextSubtle))
									ui.Text(s.tr("No connected model providers")).Style(style.FontSize(13), style.FontWeight(600), style.TextColor(p.Text), style.TextAlign(style.Center))
									ui.Text(s.tr("Sign in to an official CLI account (Codex, Claude Code, AGY) or add any custom API provider to inspect and use models here.")).
										Style(style.FontSize(11.5), style.TextColor(p.TextSubtle), style.TextAlign(style.Center))
									if !opts.ReadOnly {
										ui.Row().Style(style.Gap(6), style.Align(style.Center)).Children(func() {
											openBtn := ui.ButtonBase().Key(key+"-empty-mp").Label(s.tr("Model Providers")).
												Style(style.Height(28), style.Padding(0, 11), style.Radius(7), style.Align(style.Center), style.Justify(style.Center), style.Cursor(style.CursorPointer), style.Background(p.AccentSurface), style.BorderWidth(1), style.BorderColor(p.Accent.Alpha(0.35))).Style(p.TransitionAttr)
											openBtn.Style(style.Hover(style.Background(p.Accent.Alpha(0.20))))
											openBtn.Children(func() {
												ui.Text(s.tr("Model Providers")).Style(style.FontSize(11.5), style.FontWeight(600), style.TextColor(p.Accent), style.SingleLine(true))
											}).OnClick(func() {
												closeAll()
												s.openSettings(10, "")
											})
											refBtn := ui.ButtonBase().Key(key+"-empty-ref").Label(s.tr("Re-detect")).
												Style(style.Height(28), style.Padding(0, 11), style.Gap(4), style.Radius(7), style.Align(style.Center), style.Justify(style.Center), style.Cursor(style.CursorPointer), style.Background(p.Surface), style.BorderWidth(1), style.BorderColor(p.Border)).Style(p.TransitionAttr)
											refBtn.Style(style.Hover(style.Background(p.SurfaceHover)))
											refBtn.Children(func() {
												ui.Icon(kubai.RefreshCw()).Style(style.FontSize(11), style.TextColor(p.TextMuted))
												ui.Text(s.tr("Re-detect")).Style(style.FontSize(11.5), style.TextColor(p.Text), style.SingleLine(true))
											}).OnClick(s.probeForce)
										})
									}
								})
							}
						})
					})
					list.Style(style.Width(style.Fill), style.Grow(1), style.MinHeight(0), style.Margin(0, 0, 6, 0), style.Padding(4, scrollbarCompactGutter, 4, 6))
					list.Element.Key(key + "-models-list").TrackScroll(s.modelListScroll).ScrollbarInsets(style.Pad(4, 0, 4, 0))
					s.attachPickerHighlight(highlight, list.Element, key+"-models-highlight", radiusControl, s.modelListScroll)
					s.applyTabContentReveal(list.Element, key+"-list-switch", tab.Get, func() int { return railIndexOf(tab.Get()) }, 180*time.Millisecond, 10, true, s.reduceMotion)
					revealRow = func(i int) { list.ScrollTo(i, 0) }
				})
			})
			// ─── Disabled Scrim Overlay (used when previewing disabled states in tests) ───
			if initOpts.Disabled && s.debugPreviewDisabledPicker {
				p := s.palPeek()
				scrimBg := style.RGBA(244, 241, 255, 0.62)
				if p.Dark {
					scrimBg = style.RGBA(10, 8, 26, 0.58)
				}
				reason := initOpts.DisabledReason
				if reason == "" {
					reason = s.tr("Running · switch agent/model/level after finish")
				}
				ui.Box().Style(style.Position(style.Absolute), style.Width(style.Fill), style.Height(style.Fill), style.Radius(radiusShell), style.Background(scrimBg), style.Padding(112, 16, 0, 16), style.Align(style.Center), style.Justify(style.Start)).Children(func() {
					ui.Row().Style(style.Padding(7, 11), style.Radius(10), style.BorderWidth(1), style.BorderColor(p.WarningFill.Alpha(0.45)), style.Shadow(style.BoxShadow{X: 0, Y: 10, Blur: 24, Spread: 0, Color: liquidGlassShadow(p)}), style.Overflow(style.Clip)).Material(liquidPopoverMaterial(p, false)).
						Children(func() {
							ui.Text(reason).Style(style.FontSize(11), style.FontWeight(560), style.TextColor(p.Warning), style.SingleLine(true))
						})
				})
			}
		})
	})
}

func (s *desktop) renderModelPickerRail(key string, width float32, catalog *ui.Memo[[]pickerProviderGroup], tab, query func() string, matches func(string) bool, choose func(string), closeAll func()) {
	rail := ui.Column().Key(key+"-left-rail").Style(style.Width(width), style.Height(style.Fill), style.NoShrink(true), style.Align(style.Center))
	ui.Effect(func() {
		_ = s.pal()
		rail.Repaint()
	})
	rail.Draw(func(pt *ui.Painter, r ui.Rect) {
		colors := modelPickerColors(s.palPeek())
		pt.FillRadii(r, [4]float32{radiusShell - 1, 0, 0, radiusShell - 1}, colors.rail)
		pt.Fill(ui.Rect{X: r.X + r.W - 1, Y: r.Y, W: 1, H: r.H}, colors.divider, 0)
	})
	divider := func() style.Color { return modelPickerColors(s.pal()).divider }
	rail.Children(func() {
		ui.Column().Style(style.Width(style.Fill), style.Padding(8, 0, 5, 0), style.Gap(3), style.Align(style.Center), style.NoShrink(true)).Children(func() {
			all := func() bool { return tab() == "" }
			s.modelPickerRailButton(key+"-rail-all", s.trSig("All models"), s.trSig("All models"), all, nil, func() { choose("") }, func() {
				color := func() style.Color {
					p := s.pal()
					if all() {
						return p.Accent
					}
					return p.IconMuted
				}
				ui.Column().Style(style.Gap(2), style.NoShrink(true)).Children(func() {
					for range 2 {
						ui.Row().Style(style.Gap(2)).Children(func() {
							for range 2 {
								ui.Box().Style(style.Width(4.5), style.Height(4.5), style.Radius(1.2), style.Background(color))
							}
						})
					}
				})
			})
			recent := func() bool { return tab() == "recent" }
			s.modelPickerRailButton(key+"-rail-recent", s.trSig("Recent"), s.trSig("Recent models"), recent, nil, func() { choose("recent") }, func() {
				ui.Icon(kubai.History()).Style(style.FontSize(15), style.TextColor(func() style.Color {
					p := s.pal()
					if recent() {
						return p.Accent
					}
					return p.IconMuted
				}))
			})
			frequent := func() bool { return tab() == "frequent" }
			s.modelPickerRailButton(key+"-rail-fav", s.trSig("Frequent"), s.trSig("Frequent"), frequent, nil, func() { choose("frequent") }, func() {
				ui.Text("★").Style(style.FontSize(14), style.SingleLine(true), style.TextColor(func() style.Color {
					p := s.pal()
					if frequent() {
						return p.Warning
					}
					return p.IconMuted
				}))
			})
		})
		ui.Show(func() bool { return len(catalog.Get()) > 0 }, func() {
			ui.Box().Style(style.Width(22), style.Height(1), style.Background(divider), style.Margin(1, 0, 3, 0), style.NoShrink(true))
		})
		ui.ScrollView().Key(key+"-rail-scroll").TrackScroll(s.modelRailScroll).Scrollbars(false).
			Style(style.Grow(1), style.Width(style.Fill), style.MinHeight(0)).Children(func() {
			ui.Column().Style(style.Width(style.Fill), style.Padding(2, 0, 6, 0), style.Gap(4), style.Align(style.Center)).Children(func() {
				ui.For(catalog.Get, func(g pickerProviderGroup) string { return g.Key }, func(g pickerProviderGroup) {
					viewed := func() bool { return tab() == g.Key }
					dot := func() style.Color {
						p := s.pal()
						if query() != "" && matches(g.Key) {
							return p.Accent
						}
						if g.Probing {
							return p.Warning
						}
						return style.Transparent
					}
					label := func() string { return g.Name }
					tip := func() string {
						_ = s.rxInit().language.Get()
						return fmt.Sprintf("%s · %s", g.Name, fmt.Sprintf(s.tr("%d models"), len(g.Models)))
					}
					btn := s.modelPickerRailButton(key+"-rail-"+g.Key, label, tip, viewed, dot, func() { choose(g.Key) }, func() {
						ui.Dynamic(func() { s.renderPickerGroupBadge(s.pal(), g, 19, viewed()) })
					})
					btn.Style(ui.LiveOpacity(func() float32 {
						if query() != "" && !matches(g.Key) {
							return 0.42
						}
						return 1
					}))
				})
			})
		})
		ui.Box().Style(style.Width(style.Fill), style.Height(38), style.Align(style.Center), style.Justify(style.Center),
			style.NoShrink(true), style.BorderColor(divider), style.BorderWidth(1, 0, 0, 0)).Children(func() {
			btn := ui.ButtonBase().Key(key+"-rail-providers").Label(s.trSig("Model Providers")).Style(
				style.Width(28), style.Height(28), style.Radius(8), style.Align(style.Center), style.Justify(style.Center),
				style.NoShrink(true), style.Cursor(style.CursorPointer),
				s.palStyle(func(p palette) style.Attr {
					return style.Of(style.Hover(style.Background(settingsGlassHoverBg(p))), p.TransitionAttr)
				}),
			)
			ui.Effect(func() {
				_ = s.pal()
				btn.Repaint()
			})
			btn.Draw(func(pt *ui.Painter, r ui.Rect) {
				color := style.RGBA(34, 26, 82, 0.22)
				if s.palPeek().Dark {
					color = style.RGBA(255, 255, 255, 0.22)
				}
				pt.StrokeDashed(r, color, 8, 1)
			})
			btn.Children(func() {
				ui.Icon(kubai.Plus()).Style(style.FontSize(13), style.TextColor(func() style.Color { return s.pal().Accent }))
			}).OnClick(func() {
				closeAll()
				s.openSettings(10, "")
			})
			overlay.Tooltip(btn, s.trSig("Add models / providers"), overlay.TooltipProps{})
		})
	})
}

func (s *desktop) modelPickerRailButton(key string, label, tip func() string, active func() bool, dot func() style.Color, onClick, drawIcon func()) ui.Element {
	hovered := ui.NewSignal(false)
	btn := ui.ButtonBase().Key(key).Label(label).AccessSelected(active).Style(
		style.Width(32), style.Height(32), style.Radius(radiusControl), style.Align(style.Center), style.Justify(style.Center),
		style.NoShrink(true), style.Cursor(style.CursorPointer),
	).OnHover(hovered.Set)
	ui.Effect(func() {
		_ = s.pal()
		_ = active()
		_ = hovered.Get()
		if dot != nil {
			_ = dot()
		}
		btn.Repaint()
	})
	btn.Draw(func(pt *ui.Painter, r ui.Rect) {
		if ui.Untrack(active) {
			paintLiquidActivePill(pt, r, radiusControl, s.palPeek(), 1)
		} else if hovered.Peek() {
			paintGlassHoverHighlight(pt, s.palPeek(), r, radiusControl, 1)
		}
		if dot != nil {
			if color := ui.Untrack(dot); color.A > 0 {
				pt.Fill(ui.Rect{X: r.X + r.W - 6, Y: r.Y + 3, W: 4, H: 4}, color, 2)
			}
		}
	})
	btn.Children(drawIcon).OnClick(onClick)
	overlay.Tooltip(btn, tip, overlay.TooltipProps{})
	return btn
}

func (s *desktop) modelPickerRowTarget(opts composerPickerOpts, model pickerCanonicalModel, selected bool, rt, mid string, recent bool) (string, string) {
	if rt == "" || mid == "" {
		rt, mid = s.canonicalPreferredTarget(model, opts.RuntimeID)
	}
	if selected && opts.RuntimeID != "" && !recent {
		rt = opts.RuntimeID
		if id := model.ModelIDByRT[rt]; id != "" {
			mid = id
		}
	}
	return rt, mid
}

func (s *desktop) renderModelPickerRow(p palette, pickerKey string, modelOnly bool, optsMemo *ui.Memo[composerPickerOpts], item pickerListRow, highlight *pickerMenuHighlight, selection *ui.Memo[modelPickerSelection], configRev *ui.Signal[uint64], canFloatConfig func() bool, commit func(pickerCanonicalModel, string, string, domain.EffortLevel)) {
	rx := s.rxInit()
	model := item.model
	isSelected := ui.NewMemo(func() bool {
		opts := optsMemo.Get()
		sel := s.isCanonicalModelSelected(model, opts)
		if item.fromRecent && item.overrideRT != "" {
			sel = sel && opts.RuntimeID == item.overrideRT
		}
		return sel
	})
	configOpen := func() bool {
		opts := optsMemo.Get()
		return !opts.ReadOnly && !opts.Disabled && !item.fromRecent && rx.modelConfigRowKey.Get() == model.CanonicalKey
	}
	favorite := ui.NewMemo(func() bool {
		_ = rx.prefsRev.Get()
		return s.isCanonicalFavorite(model)
	})
	type target struct {
		runtime, modelID   string
		selected           bool
		readOnly, disabled bool
		allowSwitchRT      bool
	}
	ui.DynamicOn(func() target {
		_ = configRev.Get()
		opts := optsMemo.Get()
		sel := isSelected.Get()
		rt, mid := s.modelPickerRowTarget(opts, model, sel, item.overrideRT, item.overrideMID, item.fromRecent)
		return target{
			runtime: rt, modelID: mid, selected: sel,
			readOnly: opts.ReadOnly, disabled: opts.Disabled, allowSwitchRT: opts.AllowSwitchRT,
		}
	}, func(target target) {
		rt, mid, selected := target.runtime, target.modelID, target.selected
		_, efforts := s.resolvedCanonicalEffort(model, rt, mid, selected, selection.Peek().effort)
		isOrch := s.isAGYOrchestrator(rt, mid)
		canConfig := !item.fromRecent && !target.readOnly && !target.disabled &&
			((!modelOnly && (len(efforts) > 1 || isOrch)) || (target.allowSwitchRT && len(model.EligibleAgents) > 1))
		effortLabel := func() string {
			_ = rx.language.Get()
			if isOrch {
				return s.trPair("Dual", "双模")
			}
			if modelOnly || len(efforts) <= 1 {
				return ""
			}
			if item.fromRecent && item.overrideEff != "" {
				return s.effortLabel(item.overrideEff)
			}
			_ = configRev.Get()
			effort, _ := s.resolvedCanonicalEffort(model, rt, mid, selected, selection.Get().effort)
			return s.effortLabel(effort)
		}
		subtitle := s.formatPickerRowSubtitle(model, rt, item.showProvider)
		height := float32(38)
		if subtitle != "" {
			height = 46
		}
		key := fmt.Sprintf("%s-%s-%s-%s", pickerKey, item.keyPrefix, model.CanonicalKey, rt)
		hovered := ui.NewSignal(false)
		ui.Column().Style(style.Width(style.Fill)).Children(func() {
			// Track hover on the gapless outer slot (which absorbs the 2px row spacing)
			// while measuring the highlight capsule from row so sweeping across model
			// rows never hits an inter-row dead-zone or flickers off.
			rowSlot := ui.Box().Style(style.Width(style.Fill), style.Padding(0, 0, 2, 0))
			rowSlot.Children(func() {
				row := ui.Row().Key(key+"-wrap").Style(style.Width(style.Fill), style.Height(height), style.Padding(0, 8, 0, 0),
					style.Gap(5), style.Radius(radiusControl), style.Align(style.Center), p.TransitionAttr)
				if target.readOnly {
					row.Style(style.Opacity(0.55))
				}
				highlight.trackSlot(rowSlot, row, item.key, func() bool {
					return selected || target.readOnly || target.disabled || configOpen()
				}, hovered.Set)
				var fallback bool
				ui.Effect(func() {
					_ = configOpen()
					fallback = !highlight.glide.Get() && highlight.active() == item.key
					row.Repaint()
				})
				row.Draw(func(pt *ui.Painter, r ui.Rect) {
					switch {
					case selected:
						paintLiquidActivePill(pt, r, radiusControl, p, 1)
					case ui.Untrack(configOpen):
						pt.Fill(r, p.AccentSurface.Alpha(0.55), radiusControl)
						pt.Border(r, p.Accent.Alpha(0.35), 1, radiusControl)
					case fallback:
						highlight.paint(pt, r, 1)
					}
				})
				row.Children(func() {
					ui.ButtonBase().Key(key).Label(model.DisplayName).AccessSelected(selected).Disabled(target.readOnly || target.disabled).Style(
						style.Grow(1), style.Height(style.Fill), style.MinWidth(0), style.Padding(0, 0, 0, 9), style.Gap(9), style.Align(style.Center), style.Justify(style.Start),
						style.Cursor(style.CursorPointer), style.Disabled(style.Cursor(style.CursorNotAllowed)),
					).Children(func() {
						modelLogo(model.PrimaryRT, model.PrimaryModel.ID, 18)
						ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(1.5)).Children(func() {
							weight := 520
							if selected {
								weight = 620
							}
							ui.Row().Style(style.Width(style.Fill), style.Gap(5), style.Align(style.Center)).Children(func() {
								renderHighlightedLabel(p, model.DisplayName, item.query, 13.5, weight, p.Text)
								if strings.HasPrefix(strings.ToLower(strings.TrimSpace(model.PrimaryModel.ResolvedID)), "group/") ||
									strings.Contains(strings.ToLower(strings.TrimSpace(model.PrimaryModel.ID)), "/group/") {
									ui.Text(s.trSig("Route")).Style(style.FontSize(9.5), style.FontWeight(620), style.TextColor(p.Accent),
										style.Padding(1, 4.5), style.Radius(4), style.Background(p.AccentSurface), style.SingleLine(true), style.NoShrink(true))
								}
							})
							if subtitle != "" {
								ui.Text(subtitle).Style(style.FontSize(11), style.TextColor(p.TextSubtle), style.SingleLine(true), style.Ellipsis("…"), style.Width(style.Fill))
							}
						})
					}).OnClick(func() {
						effort := item.overrideEff
						if effort == "" {
							effort = s.modelPreferredEffort[model.CanonicalKey]
						}
						commit(model, rt, mid, effort)
					})

					ui.Row().Style(style.Gap(4), style.Align(style.Center), style.NoShrink(true)).Children(func() {
						if !target.readOnly && !target.disabled {
							ui.Show(func() bool { return favorite.Get() || hovered.Get() || configOpen() }, func() {
								tip := func() string {
									_ = rx.language.Get()
									if favorite.Get() {
										return s.tr("Remove from favorites")
									}
									return s.tr("Add to favorites")
								}
								star := ui.ButtonBase().Key(fmt.Sprintf("%s-star-%s-%s-%s", pickerKey, item.keyPrefix, model.CanonicalKey, rt)).
									Label(func() string { return tip() + ": " + model.DisplayName }).Style(
									style.Width(22), style.Height(22), style.Radius(6), style.Align(style.Center), style.Justify(style.Center),
									style.Cursor(style.CursorPointer), style.Hover(style.Background(settingsGlassHoverBg(p))),
								).Children(func() {
									ui.Icon(kubai.Star()).Style(style.FontSize(11.5), style.TextColor(func() style.Color {
										if favorite.Get() {
											return p.Warning
										}
										return p.IconMuted
									}))
								}).OnClick(func() { s.toggleCanonicalFavorite(model) })
								overlay.Tooltip(star, tip, overlay.TooltipProps{})
							})
						}
						if canConfig {
							s.renderModelPickerRowConfigButton(p, pickerKey+"-cfg-"+item.keyPrefix+"-"+model.CanonicalKey+"-"+rt,
								model, rt, configOpen, selected, hovered, effortLabel)
						} else if !modelOnly && rt != "" {
							ui.Row().Style(style.Gap(3.5), style.Padding(0, 3), style.Align(style.Center), style.NoShrink(true)).Children(func() {
								runtimeLogo(rt, 12)
								if isOrch || len(efforts) > 1 {
									ui.Text(effortLabel).Style(style.FontSize(11.5), style.TextColor(p.TextSubtle), style.SingleLine(true))
								}
							})
						}
						if selected {
							color := p.Accent
							if p.Mono {
								color = p.Text
							}
							ui.Icon(kubai.Check()).Style(style.FontSize(13), style.TextColor(color), style.NoShrink(true))
						}
					})
				})
			})
			ui.Show(func() bool { return configOpen() && !canFloatConfig() }, func() {
				opts := optsMemo.Peek()
				effort, _ := s.resolvedCanonicalEffort(model, rt, mid, selected, selection.Peek().effort)
				ui.Box().Style(style.Width(style.Fill), style.Padding(4, 2, 6, 2)).Children(func() {
					s.renderCindyModelConfigCard(p, opts, model, cindyConfigCardOpts{
						CardKey: pickerKey + "-inline-cfg-" + model.CanonicalKey, DivColor: modelPickerColors(p).divider,
						ActiveModel: selected, ActiveRT: rt, ActiveEffort: effort, IsOrch: isOrch, Inline: true,
						OnApplyAndClose: func(rt, mid string, eff domain.EffortLevel) { commit(model, rt, mid, eff) },
						OnClose:         func() { s.setModelPickerConfig("") }, OnConfigChange: func() { bumpU64(configRev) },
					})
				})
			})
		})
	})
}

func (s *desktop) renderModelPickerRowConfigButton(p palette, key string, model pickerCanonicalModel, rt string, open func() bool, selected bool, rowHovered *ui.Signal[bool], effortLabel func() string) {
	hovered := ui.NewSignal(false)
	label := s.trSig("Configure model")
	button := ui.ButtonBase().Key(key).Label(func() string { return label() + ": " + model.DisplayName }).Expanded(open).Style(
		style.Height(24), style.Padding(0, 7, 0, 6), style.Gap(4), style.Radius(6.5), style.Align(style.Center),
		style.NoShrink(true), style.Cursor(style.CursorPointer), style.BorderWidth(1), p.TransitionAttr,
		style.Dynamic(func() style.Attr {
			if open() {
				return style.Of(style.Background(p.AccentSurface), style.BorderColor(p.Accent.Alpha(0.55)))
			}
			bg, border := style.Transparent, style.Transparent
			if rowHovered.Get() || selected {
				bg, border = p.Surface.Alpha(0.75), p.BorderSubtle
			}
			return style.Of(style.Background(bg), style.BorderColor(border),
				style.Hover(style.Background(p.SurfaceRaised), style.BorderColor(p.Border)))
		}),
	)
	button.OnHover(func(in bool) { hovered.Set(in) })
	button.Children(func() {
		runtimeLogo(rt, 12)
		ui.Show(func() bool { return effortLabel() != "" }, func() {
			ui.Text(effortLabel).Style(style.FontSize(11.5), style.FontWeight(540), style.SingleLine(true), style.TextColor(func() style.Color {
				if open() || hovered.Get() || selected {
					return p.Text
				}
				return p.TextSubtle
			}))
		})
		ui.Show(func() bool { return open() || hovered.Get() || rowHovered.Get() }, func() {
			ui.Icon(kubai.SlidersHorizontal()).Style(style.FontSize(10.5), style.NoShrink(true), style.TextColor(func() style.Color {
				if open() || hovered.Get() {
					return p.Accent
				}
				return p.TextSubtle
			}))
		})
	}).OnClick(func() {
		if ui.Untrack(open) {
			s.setModelPickerConfig("")
		} else {
			s.setModelPickerConfig(model.CanonicalKey)
		}
	})
	overlay.Tooltip(button, func() string {
		if open() {
			return ""
		}
		tip := runtimeName(rt)
		if effort := effortLabel(); effort != "" {
			tip += " · " + effort
		}
		if context := formatModelContextBadge(rt, model.PrimaryModel); context != "" {
			tip += " · " + context
		}
		return tip + " · " + label()
	}, overlay.TooltipProps{})
}

type cindyConfigCardOpts struct {
	CardKey           string
	Width             float32
	PanelShadow       style.Color
	DivColor          style.Color
	ActiveModel       bool
	ActiveRT          string
	ActiveEffort      domain.EffortLevel
	IsOrch            bool
	Inline            bool
	HeaderActionLabel string
	OnHeaderAction    func()
	OnApplyAndClose   func(rt, mid string, eff domain.EffortLevel)
	OnClose           func()
	OnConfigChange    func()
}

// renderCindyModelConfigCard renders the shared Cindy §1.3 Quick Config Card used by BOTH:
//  1. The composer pill's right-side Quick Agent & Effort Popover (instant 1-click tweak), and
//  2. Any model row's anchored side-floating (or narrow inline) Config Card inside the Model Picker.
func (s *desktop) renderCindyModelConfigCard(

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
	effort := ui.NewSignal(effVal)
	ctxBadge := formatModelContextBadge(activeRT, canonical.PrimaryModel)

	card := ui.Column().Key(cfg.CardKey).Style(style.Radius(14), style.Overflow(style.Clip), style.BorderWidth(1))
	if cfg.Width > 0 {
		card.Style(style.Width(cfg.Width))
	} else {
		card.Style(style.Width(style.Fill))
	}
	if cfg.Inline {
		card.Style(style.Background(p.Surface), style.BorderColor(p.Accent.Alpha(0.32)))
	} else {
		card.MaterialFunc(func() ui.Material { return liquidPopoverMaterialAlpha(s.pal(), 0.30, 0.36, 0.42, false) }).Style(
			style.BorderColor(s.palColor(liquidGlassBorder)), style.Shadow(style.BoxShadow{Y: 14, Blur: 38, Color: cfg.PanelShadow}),
		)
	}

	card.Children(func() {
		ui.Column().Style(style.Width(style.Fill), style.Padding(10, 11, 10, 11), style.Gap(9)).Children(func() {
			// 1. Header: Model Logo + Name + Source/Context + Action/Close
			ui.Row().Style(style.Width(style.Fill), style.Gap(7), style.Align(style.Center)).Children(func() {
				modelLogo(canonical.PrimaryRT, canonical.PrimaryModel.ID, 17)
				ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(1)).Children(func() {
					ui.Text(canonical.DisplayName).Style(style.FontSize(12), style.FontWeight(640), style.TextColor(p.Text), style.SingleLine(true), style.Ellipsis("…"))
					subParts := make([]string, 0, 2)
					if canonical.GroupName != "" {
						subParts = append(subParts, canonical.GroupName)
					}
					if ctxBadge != "" {
						subParts = append(subParts, ctxBadge)
					}
					if len(subParts) > 0 {
						ui.Text(strings.Join(subParts, " · ")).Style(style.FontSize(10), style.TextColor(p.TextSubtle), style.SingleLine(true), style.Ellipsis("…"))
					}
				})
				if cfg.HeaderActionLabel != "" && cfg.OnHeaderAction != nil {
					swBtn := ui.ButtonBase().Key(cfg.CardKey+"-hdr-act").Label(cfg.HeaderActionLabel).
						Style(style.Height(22), style.Padding(0, 7), style.Radius(6), style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer), style.Background(p.Surface), style.BorderWidth(1), style.BorderColor(p.BorderSubtle)).Style(p.TransitionAttr)
					swBtn.Style(style.Hover(style.Background(p.SurfaceHover), style.BorderColor(p.Border)))
					swBtn.Children(func() {
						ui.Text(cfg.HeaderActionLabel).Style(style.FontSize(10.5), style.FontWeight(560), style.TextColor(p.TextMuted), style.SingleLine(true))
					}).OnClick(cfg.OnHeaderAction)
				} else if cfg.OnClose != nil {
					clsBtn := ui.ButtonBase().Key(cfg.CardKey+"-close").Label(s.tr("Close")).
						Style(style.Width(20), style.Height(20)).Style(style.Radius(6), style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer))
					clsBtn.Style(style.Hover(style.Background(p.SurfaceHover)))
					clsBtn.Children(func() {
						ui.Icon(kubai.X()).Style(style.FontSize(11), style.TextColor(p.TextSubtle))
					}).OnClick(cfg.OnClose)
				}
			})
			ui.Box().Style(style.Width(style.Fill), style.Height(1), style.Background(cfg.DivColor))

			// 2. Execution Agent Switcher (Model -> Agent)
			s.renderPickerAgentSwitcherForModel(p, opts, canonical, activeRT, cfg.CardKey, func(nextRT, nextMID string) {
				s.setCanonicalPreferredAgent(canonical, nextRT)
				if cfg.OnConfigChange != nil {
					cfg.OnConfigChange()
				}
				if cfg.ActiveModel && opts.OnSelectModel != nil {
					opts.OnSelectModel(nextRT, nextMID)
				}
			})

			// 3. Thinking Level Slider or AGY Orchestrator Dual-Model Deck
			if !opts.ModelOnly {
				if cfg.IsOrch {
					s.orchestratorStudioDeck(p, cfg.CardKey+"-orch", activeRT, activeMID, opts.Orchestrator, opts.ReadOnly, opts.Disabled, opts.OnSelectOrchestrator)
				} else if len(levels) > 1 {
					ui.Column().Style(style.Width(style.Fill), style.Gap(3)).Children(func() {
						ui.Row().Style(style.Width(style.Fill), style.Height(16), style.Gap(6), style.Align(style.Center), style.NoShrink(true)).Children(func() {
							ui.Text(s.tr("Thinking level")).Style(style.FontSize(10.5), style.FontWeight(600), style.TextColor(p.TextSubtle), style.SingleLine(true), style.NoShrink(true))
							ui.Spacer()
							ui.Text(func() string { return s.effortLabel(effort.Get()) }).Style(
								style.FontSize(11), style.FontWeight(650), style.SingleLine(true), style.NoShrink(true),
								style.TextColor(func() style.Color {
									if p.Mono {
										return p.Text
									}
									if effort.Get() == domain.EffortUltra {
										return p.Accent2
									}
									return p.Accent
								}),
							)
						})
						s.flowCapsuleSlider(p, cfg.CardKey+"-flow", activeRT, levels, effVal, defEff, opts.ReadOnly, opts.Disabled, func(next domain.EffortLevel) {
							s.setCanonicalPreferredEffort(canonical, next)
							effort.Set(next)
							if cfg.OnConfigChange != nil {
								cfg.OnConfigChange()
							}
							if cfg.ActiveModel && opts.OnSelectEffort != nil {
								opts.OnSelectEffort(next)
							}
						})
					})
				}
			}

			// 4. Footer: "Use this config" button when configuring a non-active model inside the picker
			if cfg.OnApplyAndClose != nil {
				ui.Box().Style(style.Width(style.Fill), style.Height(1), style.Background(cfg.DivColor))
				ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(6)).Children(func() {
					if cfg.ActiveModel {
						ui.Box().Style(style.Width(6), style.Height(6)).Style(style.Radius(3), style.Background(spec.Acc), style.NoShrink(true))
						ui.Text(s.tr("Active now")).Style(style.FontSize(10.5), style.FontWeight(560), style.TextColor(p.TextSubtle), style.SingleLine(true))
						ui.Spacer()
						if cfg.OnClose != nil {
							doneBtn := ui.ButtonBase().Key(cfg.CardKey+"-done").Label(s.tr("Done")).
								Style(style.Height(24), style.Padding(0, 10), style.Radius(7), style.Align(style.Center), style.Justify(style.Center), style.Cursor(style.CursorPointer), style.Background(p.Surface), style.BorderWidth(1), style.BorderColor(p.BorderSubtle)).Style(p.TransitionAttr)
							doneBtn.Style(style.Hover(style.Background(p.SurfaceHover)))
							doneBtn.Children(func() {
								ui.Text(s.tr("Done")).Style(style.FontSize(11), style.FontWeight(580), style.TextColor(p.Text), style.SingleLine(true))
							}).OnClick(cfg.OnClose)
						}
					} else {
						ui.Spacer()
						applyBtn := ui.ButtonBase().Key(cfg.CardKey+"-apply").Label(s.tr("Use this config")).
							Style(style.Height(25), style.Padding(0, 11), style.Gap(4), style.Radius(7), style.Align(style.Center), style.Cursor(style.CursorPointer), style.Background(p.PrimaryFill)).Style(p.TransitionAttr)
						applyBtn.Style(style.Hover(style.Background(p.PrimaryHover)))
						applyBtn.Children(func() {
							ui.Icon(kubai.Check()).Style(style.FontSize(11), style.TextColor(p.PrimaryFg), style.NoShrink(true))
							ui.Text(s.tr("Use this config")).Style(style.FontSize(11), style.FontWeight(600), style.TextColor(p.PrimaryFg), style.SingleLine(true))
						}).OnClick(func() {
							cfg.OnApplyAndClose(activeRT, activeMID, effort.Peek())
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

	p palette,
	opts composerPickerOpts,
	canonical pickerCanonicalModel,
	selectedRT string,
	keyPrefix string,
	onChoose func(rt, modelID string),
) {
	canSwitch := !opts.ReadOnly && opts.AllowSwitchRT && !opts.Disabled && len(canonical.EligibleAgents) > 1
	useShortLabel := len(canonical.EligibleAgents) >= 3

	ui.Column().Key(keyPrefix+"-agents").Style(style.Width(style.Fill), style.Gap(5), style.NoShrink(true)).Children(func() {
		ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(6)).Children(func() {
			ui.Text(s.tr("Execution agent")).Style(style.FontSize(10.5), style.FontWeight(600), style.TextColor(p.TextSubtle), style.SingleLine(true), style.NoShrink(true))
			ui.Spacer()
			if len(canonical.EligibleAgents) == 1 && canonical.ClientLocked {
				rt := canonical.EligibleAgents[0]
				ui.Row().Style(style.Gap(3), style.Align(style.Center), style.NoShrink(true)).Children(func() {
					ui.Icon(kubai.Lock()).Style(style.FontSize(9), style.TextColor(p.TextSubtle), style.NoShrink(true))
					ui.Textf(s.tr("%s client only"), runtimeName(rt)).Style(style.FontSize(10), style.TextColor(p.TextSubtle), style.SingleLine(true))
				})
			}
		})

		if len(canonical.EligibleAgents) == 1 && canonical.ClientLocked {
			rt := canonical.EligibleAgents[0]
			pill := ui.ButtonBase().Key(keyPrefix+"-ag-"+rt).
				Label(s.tr("Execution agent")+" · "+runtimeName(rt)).
				Style(style.Height(23), style.Padding(0, 8, 0, 6), style.Gap(4.5), style.Radius(7), style.Align(style.Center), style.Cursor(style.CursorDefault), style.NoShrink(true))
			pill.Draw(func(pt *ui.Painter, r ui.Rect) {
				paintLiquidActivePill(pt, r, 7, p, 1)
			})
			pill.Children(func() {
				runtimeLogo(rt, 11.5)
				ui.Text(runtimeName(rt)).Style(style.FontSize(10.5), style.FontWeight(620), style.TextColor(p.Text), style.SingleLine(true))
				chkCol := p.Accent
				if p.Mono {
					chkCol = p.Text
				}
				ui.Icon(kubai.Check()).Style(style.FontSize(10), style.TextColor(chkCol), style.NoShrink(true))
			})
			return
		}

		ui.Row().Style(style.Width(style.Fill), style.Gap(4), style.Wrap(true), style.Align(style.Center)).Children(func() {
			for _, rtID := range canonical.EligibleAgents {
				rt := rtID
				isCur := rt == selectedRT
				pillText := runtimeName(rt)
				if useShortLabel {
					pillText = runtimeShortName(rt)
				}
				pill := ui.ButtonBase().Key(keyPrefix+"-ag-"+rt).
					Label(s.tr("Execution agent")+" · "+runtimeName(rt)).
					Style(style.Height(23), style.Padding(0, 7, 0, 5), style.Gap(4), style.Radius(7), style.Align(style.Center), style.NoShrink(true)).
					Disabled(opts.ReadOnly || opts.Disabled || (!isCur && !canSwitch))
				if isCur {
					pill.Draw(func(pt *ui.Painter, r ui.Rect) { paintLiquidActivePill(pt, r, 7, p, 1) })
				} else {
					pill.Style(style.Background(p.Surface), style.BorderWidth(1), style.BorderColor(p.BorderSubtle))
					if canSwitch {
						pill.Style(style.Cursor(style.CursorPointer), style.Hover(style.Background(p.SurfaceHover), style.BorderColor(p.BorderStrong)))
					} else {
						pill.Style(style.Opacity(0.55))
					}
				}
				pill.Children(func() {
					runtimeLogo(rt, 11.5)
					fg := p.TextMuted
					fw := 520
					if isCur {
						fg = p.Text
						fw = 630
					}
					ui.Text(pillText).Style(style.FontSize(10.5), style.FontWeight(style.Weight(fw)), style.TextColor(fg), style.SingleLine(true))
					if isCur {
						chkCol := p.Accent
						if p.Mono {
							chkCol = p.Text
						}
						ui.Icon(kubai.Check()).Style(style.FontSize(10), style.TextColor(chkCol), style.NoShrink(true))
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
				overlay.Tooltip(pill, runtimeName(rt)+" · "+s.pickerAgentRoleSubtitle(canonical, rt), overlay.TooltipProps{})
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
