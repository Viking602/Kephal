package ui

import (
	"fmt"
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
	case "":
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

// composerModelPopover renders the Nebula Glass v10/v11-light single-panel Model Picker
// (Spec Sections 3.3, 3.7, 4.1–4.3, 5.5, R-05, R-15..R-39, R-46..R-50):
//   - Collapsed capsule (H=26, R=13): 18px agent tile · model name · 24×7 mini Flow Capsule · effort · ▾
//     with Smooth 300ms color transition on agent switch.
//   - Opaque 330 × 456 popover attached upward 6px, right-aligned to capsule right edge:
//   - Zone 1 (H=42): Search bar ("搜索 agent 或模型" + Ctrl M badge + full keyboard nav)
//   - Zone 2 (H=308, Grow(1)):
//   - Left 48px narrow rail (All 2×2 grid, Favorites ★, scrollable agents with 18px fades,
//     animated Snappy 240ms left bar, hover tooltips, bottom fixed dashed ＋)
//   - Right 281px model list (scrollable with 14px fades, Smooth 200ms + 14px slide on switch,
//     group header + ⋯ menu, selected gradient row + 2px left bar, uninstalled install card,
//     Task ReadOnly amber lock bar, unified agent + model search with highlighted matches)
//   - Zone 3 (H=106): Fixed bottom thinking deck always bound to the COMMITTED model
//     (Smooth 240ms crossfade on model commit, Flow Capsule slider or full-width "默认" pill)
//   - Floating opaque overlays inside the 330×456 panel for ⋯ agent menu and ＋ Manage Agents.
func (s *desktop) composerModelPopover(c *ui.Context, p palette, opts composerPickerOpts) {
	effModelID := s.effectiveModelID(opts.RuntimeID, opts.Model, opts.FallbackModel)
	shownModel := displayModelName(s, opts.RuntimeID, opts.Model, opts.FallbackModel)
	isOrch := s.isAGYOrchestrator(opts.RuntimeID, effModelID)
	levels := s.pickerEffortsForModel(opts.RuntimeID, effModelID)
	effActive := s.resolvedEffort(opts.RuntimeID, effModelID, opts.Effort)
	defEff := s.defaultEffortForModel(opts.RuntimeID, effModelID)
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

	closeAll := func() {
		s.quickSpeedMenuOpen = false
		s.modelPermMenuOpen = false
		s.modelAgentMenuRT = ""
		s.modelManageOpen = false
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

	// ── Collapsed Capsule Trigger (H=26, R=13, Section 3.3, R-22, R-28) ──
	btn := ui.ButtonBase(c.Key(opts.Key)).Label(triggerLabel).
		Height(26).Padding(0, 9, 0, 4).Gap(5).Radius(13).AlignItems(ui.Center).
		Shrink(1).MinWidth(0).Disabled(opts.Disabled).Transition(p.Transition)

	// Smooth 300ms color transition when switching agents (Section 3.7, R-28).
	capBrand := btn.AnimateColor("cap-brand", committedSpec.Acc2, ui.Animation{Duration: 300 * time.Millisecond, Oklab: true, NonMotion: true})
	capAcc := btn.AnimateColor("cap-acc", committedSpec.Acc, ui.Animation{Duration: 300 * time.Millisecond, Oklab: true, NonMotion: true})
	capGF := btn.AnimateColor("cap-gf", committedSpec.GradFrom, ui.Animation{Duration: 300 * time.Millisecond, Oklab: true, NonMotion: true})
	capGT := btn.AnimateColor("cap-gt", committedSpec.GradTo, ui.Animation{Duration: 300 * time.Millisecond, Oklab: true, NonMotion: true})

	if opts.Disabled {
		btn.Opacity(0.55).Cursor(ui.CursorNotAllowed)
	} else {
		btn.Cursor(ui.CursorPointer)
	}

	btnHovered := btn.Hovered()
	btn.Draw(func(pt *ui.Painter, r ui.Rect) {
		if opts.Disabled {
			pt.Fill(r, p.Surface, 13)
			pt.Stroke(r, p.Border, 13, 1)
			return
		}
		bgA1, bgA2 := float32(0.14), float32(0.05)
		bdA := float32(0.38)
		if popOpen {
			bgA1, bgA2 = 0.22, 0.08
			bdA = 0.80
			pt.Shadow(r, 13, 0, 0, 12, 0, capBrand.Alpha(0.28))
		} else if btnHovered {
			bgA1, bgA2 = 0.18, 0.07
			bdA = 0.58
		}
		pt.FillGradient(r, ui.LinearGradient{
			Angle: 90,
			Stops: []ui.GradientStop{
				{Color: capBrand.Alpha(bgA1), At: 0},
				{Color: capBrand.Alpha(bgA2), At: 1},
			},
		}, 13)
		pt.Stroke(r, capBrand.Alpha(bdA), 13, 1)
	})

	chevTarget := float32(0)
	if popOpen {
		chevTarget = 180
	}
	chevRot := btn.AnimateTo("cap-chev", chevTarget, ui.Animation{Duration: 200 * time.Millisecond})

	// Compute mini capsule fill fraction (full when no-effort or Ultra; R-22, R-28).
	miniFrac := float32(1.0)
	if len(levels) > 1 && !isUltra {
		idx := effortIndex(levels, effActive)
		miniFrac = clampF32(float32(idx+1)/float32(len(levels)), 0.26, 1.0)
	}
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
				agentTileBadge(c, opts.RuntimeID, p.Dark, 18, popOpen)
				ui.Text(c, shownModel).FontSize(11.5).FontWeight(600).TextColor(p.Text).
					SingleLine().Ellipsis("…").MinWidth(0)
			}
			chev := ui.Icon(c, kubai.ChevronDown()).FontSize(10.5).TextColor(p.TextSubtle).Shrink(0)
			if chevRot != 0 {
				chev.Rotate(chevRot)
			}
			return
		}

		// 18×18 distinct agent tile badge (R-14, R-28)
		agentTileBadge(c, opts.RuntimeID, p.Dark, 18, popOpen)

		// Model name
		modelTxt := ui.Text(c, shownModel).FontSize(11.5).FontWeight(600).TextColor(p.Text).
			SingleLine().Ellipsis("…").MinWidth(0)
		if isOrch {
			modelTxt.Shrink(0)
		}

		// 24×7 mini Flow Capsule bar (R-22, R-28)
		ui.Box(c.Key(opts.Key+"-mini-cap")).Size(24, 7).Radius(3.5).Shrink(0).Draw(func(pt *ui.Painter, r ui.Rect) {
			trackBg := ui.RGBA(34, 26, 82, 0.09)
			if p.Dark {
				trackBg = ui.RGBA(255, 255, 255, 0.12)
			}
			pt.Fill(r, trackBg, 3.5)
			fw := clampF32(r.W*animMiniFrac, 6, r.W)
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
				}, 3.5)
				pt.Shadow(fr, 3.5, 0, 0, 6, 0, p.UltraGrad[1].Alpha(0.55))
			} else {
				pt.FillGradient(fr, ui.LinearGradient{
					Angle: 90,
					Oklab: true,
					Stops: []ui.GradientStop{
						{Color: capGF, At: 0},
						{Color: capGT, At: 1},
					},
				}, 3.5)
				pt.Shadow(fr, 3.5, 0, 0, 5, 0, capAcc.Alpha(0.45))
			}
		})

		// Effort label (pink when Ultra, "默认" when no-effort; dual-role tag ellipsizes gracefully in narrow widths)
		effCol := p.Text
		if isUltra {
			effCol = p.Accent2
		}
		effTxt := ui.Text(c, effDisplay).FontSize(11.5).FontWeight(500).TextColor(effCol).SingleLine()
		if isOrch {
			effTxt.Ellipsis("…").MinWidth(0)
		} else {
			effTxt.Shrink(0)
		}

		chev := ui.Icon(c, kubai.ChevronDown()).FontSize(10.5).TextColor(p.TextSubtle).Shrink(0)
		if chevRot != 0 {
			chev.Rotate(chevRot)
		}
	})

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
			*activeOpen = true
			s.modelSelectedIdx = -1
			s.prepareFullModelPicker(opts.AllowSwitchRT && !opts.ReadOnly, opts.RuntimeID)
			s.modelPrevTab = s.modelProviderTab
			s.modelPrevEffort = effActive
		}
	}

	if !*activeOpen {
		s.modelAgentMenuRT = ""
		s.modelManageOpen = false
		if s.modelRailItemRects != nil {
			s.modelRailItemRects = nil
			s.modelRailBarRect = ui.Rect{}
		}
		return
	}

	// ── Popover Panel: Cindy-Style Model-First + Execution Agent Switcher (R-05, R-19, R-39, R-49) ──
	ui.PopoverBase(c.Key(opts.Key+"-pop"), btn, activeOpen, func(panel ui.Element) {
		panel.AttachTo(btn, ui.AnchorTopEnd, ui.AnchorBottomEnd).Margin(0, 0, 6, 0).AttachedOrigin()
		panel.TextColor(p.Text).Transition(s.upwardPopupTransition(c))

		const (
			panelW       float32 = 376
			searchH      float32 = 44
			railW        float32 = 48
			railTopH     float32 = 74
			railBotH     float32 = 34
			listW        float32 = panelW - railW - 1 // 327
			modelTabFreq         = "frequent"
		)
		showAgentOnlyDeck := opts.ModelOnly && !opts.ReadOnly && opts.AllowSwitchRT && opts.RuntimeID != ""
		middleH := float32(294)
		deckH := float32(144)
		if opts.ModelOnly {
			middleH = 308
			if showAgentOnlyDeck {
				deckH = 42
			} else {
				deckH = 0
			}
		} else if isOrch {
			middleH = 256
			deckH = 222
		}
		railScrollH := middleH - railTopH - railBotH
		panelH := searchH + middleH + deckH

		// Build deduplicated Cindy-style provider/model catalog (hides unlogged-in CLIs completely).
		catalog := s.buildPickerCatalog(opts)
		groupByKey := make(map[string]pickerProviderGroup, len(catalog))
		for _, g := range catalog {
			groupByKey[g.Key] = g
		}
		committedCanonical := s.findCanonicalPickerModel(catalog, opts.RuntimeID, effModelID, opts.Model, opts.FallbackModel)

		// Enforce task session read-only view onto the locked runtime.
		if opts.ReadOnly || !opts.AllowSwitchRT {
			s.modelProviderTab = ""
			s.modelSearch = ""
			s.modelAgentMenuRT = ""
			s.modelManageOpen = false
		}

		// Ensure browsed tab is valid; default cleanly to All Models ("") if previous tab disappeared.
		if s.modelProviderTab != "" && s.modelProviderTab != modelTabFreq {
			if _, ok := groupByKey[s.modelProviderTab]; !ok {
				s.modelProviderTab = ""
			}
		}

		// Rail order for Tab / Alt+Up/Down navigation.
		railOrder := make([]string, 0, len(catalog)+2)
		if !opts.ReadOnly && opts.AllowSwitchRT {
			railOrder = append(railOrder, "", modelTabFreq)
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
			if (opts.ReadOnly || !opts.AllowSwitchRT) && nextID != "" {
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

		// Track committed model/agent changes for bottom deck Smooth 240ms crossfade (Section 3.7, R-29, R-47).
		committedDeckKey := opts.RuntimeID + "/" + effModelID
		if s.modelDeckLastKey == "" {
			s.modelDeckLastKey = committedDeckKey
		} else if s.modelDeckLastKey != committedDeckKey {
			s.modelDeckLastKey = committedDeckKey
			s.modelDeckSwitchGen++
		}

		query := strings.ToLower(strings.TrimSpace(s.modelSearch))
		isFrequentTab := s.modelProviderTab == modelTabFreq
		isAllTab := s.modelProviderTab == ""

		type kbItem struct {
			isGroup  bool
			groupKey string
			model    pickerCanonicalModel
		}

		// Compute search matches across ALL connected providers & deduplicated models (R-25).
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
		if isAllTab || isFrequentTab || opts.ReadOnly || !opts.AllowSwitchRT {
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
		}
		if s.modelSelectedIdx >= len(kbItems) {
			s.modelSelectedIdx = len(kbItems) - 1
		}

		// Visual palette constants matching v10 (Dark), v11-light (Light), and Spring Missive v2.
		panelShadow := ui.RGBA(60, 44, 130, 0.213)
		divColor := ui.RGBA(34, 26, 82, 0.060)
		searchDivider := ui.RGBA(34, 26, 82, 0.053)
		deckDivider := ui.RGBA(34, 26, 82, 0.075)
		railBg := ui.RGBA(34, 26, 82, 0.022)
		searchBg := ui.RGBA(34, 26, 82, 0.038)
		searchFocusBg := ui.RGBA(34, 26, 82, 0.060)
		kbdBg := ui.RGBA(34, 26, 82, 0.030)
		kbdBd := ui.RGBA(34, 26, 82, 0.120)
		if p.Spring && !p.Dark {
			panelShadow = ui.RGBA(36, 42, 53, 0.16)
			divColor = ui.RGBA(182, 168, 140, 0.24)
			searchDivider = ui.RGBA(182, 168, 140, 0.24)
			deckDivider = ui.RGBA(182, 168, 140, 0.26)
			railBg = ui.RGBA(182, 168, 140, 0.08)
			searchBg = ui.RGBA(255, 255, 255, 0.45)
			searchFocusBg = ui.RGBA(255, 255, 255, 0.72)
			kbdBg = ui.RGBA(255, 255, 255, 0.52)
			kbdBd = ui.RGBA(182, 168, 140, 0.35)
		} else if p.Dark {
			panelShadow = ui.RGBA(0, 0, 0, 0.62)
			divColor = ui.RGBA(255, 255, 255, 0.08)
			searchDivider = ui.RGBA(255, 255, 255, 0.07)
			deckDivider = ui.RGBA(255, 255, 255, 0.10)
			railBg = ui.RGBA(255, 255, 255, 0.03)
			searchBg = ui.RGBA(255, 255, 255, 0.05)
			searchFocusBg = ui.RGBA(255, 255, 255, 0.08)
			kbdBg = ui.RGBA(255, 255, 255, 0.04)
			kbdBd = ui.RGBA(255, 255, 255, 0.16)
		}

		commitCanonical := func(cm pickerCanonicalModel) {
			if opts.OnSelectModel == nil {
				return
			}
			rt, mid := s.canonicalSelectTarget(cm, opts.RuntimeID)
			opts.OnSelectModel(rt, mid)
		}

		reduceMotion := s.reduceMotion(c)
		panel.Children(func() {
			card := ui.Column(c.Key(opts.Key+"-studio-card")).Width(panelW).Height(panelH).
				Radius(16).Material(liquidPopoverMaterialAlpha(p, 0.30, 0.36, 0.42, s.themeWave.active)).
				Border(1, liquidGlassBorder(p)).
				Shadow(0, 18, 48, 0, panelShadow).Clip()

			card.Children(func() {
				// ─── ZONE 1: Search Bar (Height 44) ───
				searchZone := ui.Box(c).FillWidth().Height(searchH).Padding(6, 6, 5, 6).Shrink(0)
				searchZone.Draw(func(pt *ui.Painter, r ui.Rect) {
					pt.Fill(ui.Rect{X: r.X, Y: r.Y + r.H - 1, W: r.W, H: 1}, searchDivider, 0)
				})
				searchZone.Children(func() {
					searchPill := ui.Row(c.Key(opts.Key+"-search-pill")).FillWidth().Height(30).
						Padding(0, 8).Gap(6).Radius(8).AlignItems(ui.Center).Transition(p.Transition)
					if searchPill.FocusWithin() && !opts.ReadOnly {
						searchPill.Background(searchFocusBg).Border(1, p.Accent.Alpha(0.65))
					} else {
						searchPill.Background(searchBg).Border(1, ui.Transparent)
					}
					if opts.ReadOnly {
						searchPill.Opacity(0.60)
					}
					searchPill.Children(func() {
						ui.Icon(c, kubai.Search()).FontSize(13).TextColor(p.TextSubtle).Shrink(0)
						in := ui.TextInputBase(c.Key(opts.Key+"-search"), &s.modelSearch).
							Placeholder(s.tr("Search model or provider")).PlaceholderColor(p.TextSubtle).
							Label(s.tr("Search model or provider")).Grow(1).MinWidth(0).
							FontSize(12.5).TextColor(p.Text).FocusRing(false).Disabled(opts.ReadOnly || opts.Disabled)
						if s.modelSearchFocus && !opts.ReadOnly && !opts.Disabled {
							s.modelSearchFocus = false
							in.Focus()
						}
						in.OnTextKey(func(tk ui.TextKey) bool {
							switch tk.Key {
							case ui.KeyEscape:
								closeAll()
								return true
							case ui.KeyTab:
								if !opts.ReadOnly {
									if tk.Mods == ui.Shift {
										cycleRail(-1)
									} else {
										cycleRail(1)
									}
								}
								return true
							case ui.KeyDown:
								if tk.Mods == ui.Alt && !opts.ReadOnly {
									cycleRail(1)
									return true
								}
								if len(kbItems) == 0 {
									return false
								}
								s.modelSelectedIdx = (s.modelSelectedIdx + 1) % len(kbItems)
								scrollModelIdxIntoView(&s.modelListScroll, s.modelSelectedIdx, middleH)
								return true
							case ui.KeyUp:
								if tk.Mods == ui.Alt && !opts.ReadOnly {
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
								scrollModelIdxIntoView(&s.modelListScroll, s.modelSelectedIdx, middleH)
								return true
							case ui.KeyLeft:
								if strings.TrimSpace(tk.Text()) == "" && !opts.ReadOnly && !opts.Disabled && len(levels) > 1 && opts.OnSelectEffort != nil {
									cur := effortIndex(levels, effActive)
									if cur > 0 {
										opts.OnSelectEffort(levels[cur-1])
									}
									return true
								}
							case ui.KeyRight:
								if strings.TrimSpace(tk.Text()) == "" && !opts.ReadOnly && !opts.Disabled && len(levels) > 1 && opts.OnSelectEffort != nil {
									cur := effortIndex(levels, effActive)
									if cur < len(levels)-1 {
										opts.OnSelectEffort(levels[cur+1])
									}
									return true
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
									commitCanonical(chosen.model)
									s.modelSearch = ""
									if opts.ModelOnly {
										closeAll()
									}
									return true
								}
								if len(kbItems) > 0 && (strings.TrimSpace(tk.Text()) == "" || exactMatch) {
									chosen := kbItems[0]
									if chosen.isGroup {
										s.modelSearch = ""
										switchRail(chosen.groupKey)
										return true
									}
									commitCanonical(chosen.model)
									s.modelSearch = ""
									if opts.ModelOnly {
										closeAll()
									}
									return true
								}
								if raw := strings.TrimSpace(tk.Text()); raw != "" && opts.OnSelectModel != nil {
									targetRT := opts.RuntimeID
									if g, ok := groupByKey[s.modelProviderTab]; ok && g.LoginRT != "" {
										targetRT = g.LoginRT
									}
									opts.OnSelectModel(targetRT, raw)
									s.modelSearch = ""
									if opts.ModelOnly {
										closeAll()
									}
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
							ui.Row(c).Height(20).Padding(0, 6).Radius(5).Center().
								Background(kbdBg).Border(1, kbdBd).Shrink(0).Children(func() {
								ui.Text(c, "Ctrl M").Font(p.CodeFont).FontSize(10.5).TextColor(p.TextMuted).SingleLine()
							})
						}
					})
				})

				// ─── ZONE 2: Middle Split (48px Provider Rail | 1px | 327px Deduplicated Model List) ───
				ui.Row(c).FillWidth().Grow(1).Height(middleH).Children(func() {
					// ── Left 48px Provider Rail (Connected Accounts & Custom Providers ONLY) ──
					if s.modelRailItemRects == nil {
						s.modelRailItemRects = make(map[string]ui.Rect, len(catalog)+2)
					}
					railRects := s.modelRailItemRects
					railCol := ui.Column(c.Key(opts.Key + "-rail")).Width(railW).Height(middleH).Shrink(0).
						Background(railBg)
					railCol.Draw(func(pt *ui.Painter, r ui.Rect) {
						pt.Fill(ui.Rect{X: r.X + r.W - 1, Y: r.Y, W: 1, H: r.H}, divColor, 0)
					})

					activeRailKey := opts.Key + ":" + s.modelProviderTab
					activeRailRect, hasRailRect := railRects[activeRailKey]
					railIndColorTarget := p.Accent
					switch s.modelProviderTab {
					case "":
						railIndColorTarget = p.Accent
					case modelTabFreq:
						railIndColorTarget = p.Warning
					default:
						if g, ok := groupByKey[s.modelProviderTab]; ok {
							railIndColorTarget, _ = pickerGroupAccent(g, p)
						}
					}
					railIndColor := railCol.AnimateColor("rail-ind-col", railIndColorTarget, ui.Animation{
						Duration:  240 * time.Millisecond,
						Oklab:     true,
						NonMotion: true,
					})
					canGlideRail := hasRailRect && s.modelRailBarRect.H > 40 && activeRailRect.H > 10
					var railIndY float32
					if canGlideRail {
						targetY := activeRailRect.Y - s.modelRailBarRect.Y + (activeRailRect.H-18)/2
						railIndY = railCol.AnimateTo("rail-ind-y", targetY, ui.Animation{
							Spring: ui.SpringOptions{Duration: 240 * time.Millisecond, Bounce: 0.08, Precision: 0.25},
						})
					}

					railCol.DrawOver(func(pt *ui.Painter, r ui.Rect) {
						if *activeOpen {
							s.modelRailBarRect = r
						}
						if canGlideRail {
							iy := r.Y + railIndY
							if iy >= r.Y+4 && iy+18 <= r.Y+r.H-railBotH {
								barR := ui.Rect{X: r.X + 1, Y: iy, W: 3, H: 18}
								pt.Shadow(barR, 2, 0, 0, 8, 0, railIndColor.Alpha(0.80))
								pt.Fill(barR, railIndColor, 1.5)
							}
						}
					})

					railCol.Children(func() {
						// Top fixed section: All (2×2 grid) + Frequent (★)
						railTop := ui.Column(c).FillWidth().Height(railTopH).Padding(6, 6, 3, 6).Gap(4).
							AlignItems(ui.Center).Shrink(0)
						railTop.Draw(func(pt *ui.Painter, r ui.Rect) {
							pt.Fill(ui.Rect{X: r.X + 8, Y: r.Y + r.H - 1, W: max(float32(0), r.W-16), H: 1}, divColor, 0)
						})
						railTop.Children(func() {
							allSelected := s.modelProviderTab == ""
							allBtn := ui.ButtonBase(c.Key(opts.Key+"-rail-all")).Label(s.tr("All models")).
								Size(36, 30).Radius(9).Center().Disabled(opts.ReadOnly || !opts.AllowSwitchRT).
								Transition(p.Transition)
							if opts.ReadOnly || !opts.AllowSwitchRT {
								allBtn.Opacity(0.40)
							} else {
								allBtn.Cursor(ui.CursorPointer)
								if allSelected {
									allBtn.Background(p.Accent.Alpha(0.18)).Border(1, p.Accent.Alpha(0.42))
								} else if allBtn.Hovered() {
									allBtn.Background(p.SurfaceHover)
								}
							}
							allBtn.Draw(func(_ *ui.Painter, br ui.Rect) {
								if br.H > 10 {
									railRects[opts.Key+":"] = br
								}
							})
							allBtn.Children(func() {
								sqCol := ui.Hex("#958CC5")
								if p.Dark {
									sqCol = ui.Hex("#B4AED6")
								}
								if allSelected {
									sqCol = p.Accent
								}
								ui.Column(c).Gap(2).Children(func() {
									for row := 0; row < 2; row++ {
										ui.Row(c).Gap(2).Children(func() {
											ui.Box(c).Size(5, 5).Radius(1.5).Background(sqCol)
											ui.Box(c).Size(5, 5).Radius(1.5).Background(sqCol)
										})
									}
								})
							}).OnClick(func() {
								switchRail("")
							})
							overlay.Tooltip(c, allBtn, s.tr("All models"), overlay.TooltipProps{})

							favSelected := s.modelProviderTab == modelTabFreq
							favBtn := ui.ButtonBase(c.Key(opts.Key+"-rail-fav")).Label(s.tr("Frequent")).
								Size(36, 30).Radius(9).Center().Disabled(opts.ReadOnly || !opts.AllowSwitchRT).
								Transition(p.Transition)
							if opts.ReadOnly || !opts.AllowSwitchRT {
								favBtn.Opacity(0.40)
							} else {
								favBtn.Cursor(ui.CursorPointer)
								if favSelected {
									favBtn.Background(p.Warning.Alpha(0.18)).Border(1, p.Warning.Alpha(0.42))
								} else if favBtn.Hovered() {
									favBtn.Background(p.SurfaceHover)
								}
							}
							favBtn.Draw(func(_ *ui.Painter, br ui.Rect) {
								if br.H > 10 {
									railRects[opts.Key+":"+modelTabFreq] = br
								}
							})
							favBtn.Children(func() {
								ui.Text(c, "★").FontSize(13).TextColor(p.Warning).SingleLine()
							}).OnClick(func() {
								switchRail(modelTabFreq)
							})
							overlay.Tooltip(c, favBtn, s.tr("Frequent"), overlay.TooltipProps{})
						})

						// Scrollable Provider Source Rail (ONLY connected login accounts + configured custom providers)
						railScrollWrap := ui.Box(c).FillWidth().Grow(1).Height(railScrollH).Clip()
						railScrollWrap.Children(func() {
							ui.Scroll(c.Key(opts.Key + "-rail-scroll")).TrackScroll(&s.modelRailScroll).
								FillWidth().Height(railScrollH).Children(func() {
								ui.Column(c).FillWidth().Padding(6, 6, 8, 6).Gap(4).AlignItems(ui.Center).Children(func() {
									hasLoginSection := false
									customDividerDrawn := false
									for _, gItem := range catalog {
										g := gItem
										if g.LoginRT != "" {
											hasLoginSection = true
										} else if hasLoginSection && !customDividerDrawn {
											customDividerDrawn = true
											ui.Box(c).Width(24).Height(1).Background(divColor).Margin(2, 0)
										}

										acc, _ := pickerGroupAccent(g, p)
										isViewed := s.modelProviderTab == g.Key
										lockedOut := opts.ReadOnly || !opts.AllowSwitchRT
										searchDim := query != "" && !matchedGroupSet[g.Key]
										searchHit := query != "" && matchedGroupSet[g.Key]

										pb := ui.ButtonBase(c.Key(opts.Key+"-rail-"+g.Key)).Label(g.Name).
											Size(36, 30).Radius(9).Center().Disabled(lockedOut).Transition(p.Transition)
										if lockedOut {
											pb.Opacity(0.40).Cursor(ui.CursorNotAllowed)
										} else {
											pb.Cursor(ui.CursorPointer)
											if searchDim {
												pb.Opacity(0.40)
											}
										}
										pbHovered := pb.Hovered()
										pb.Draw(func(pt *ui.Painter, br ui.Rect) {
											if br.H > 10 {
												railRects[opts.Key+":"+g.Key] = br
											}
											if isViewed {
												pt.FillGradient(br, ui.LinearGradient{
													Angle: 90,
													Stops: []ui.GradientStop{
														{Color: acc.Alpha(0.22), At: 0},
														{Color: acc.Alpha(0.07), At: 1},
													},
												}, 9)
												pt.Stroke(br, acc.Alpha(0.42), 9, 1)
											} else if !lockedOut && pbHovered {
												pt.Fill(br, p.SurfaceHover, 9)
											}
										})
										pb.Children(func() {
											s.renderPickerGroupBadge(c, p, g, 22, isViewed)
										}).OnClick(func() {
											switchRail(g.Key)
										})
										pb.DrawOver(func(pt *ui.Painter, br ui.Rect) {
											if searchHit {
												dotR := ui.Rect{X: br.X + br.W - 6, Y: br.Y, W: 6, H: 6}
												pt.Shadow(dotR, 3, 0, 0, 5, 0, p.PrimaryFill.Alpha(0.85))
												pt.Fill(dotR, p.PrimaryFill, 3)
											}
											if g.Probing {
												dotR := ui.Rect{X: br.X + br.W - 7, Y: br.Y + br.H - 7, W: 5, H: 5}
												pt.Fill(dotR, p.Warning, 2.5)
											}
										})
										tip := fmt.Sprintf("%s · "+s.tr("%d models"), g.Name, len(g.Models))
										overlay.Tooltip(c, pb, tip, overlay.TooltipProps{})
									}
								})
							})

							if s.modelRailScroll.Y > 2 {
								ui.Box(c).Absolute().Top(0).Left(0).Right(0).Height(18).PassThrough().Draw(func(pt *ui.Painter, r ui.Rect) {
									pt.FillGradient(r, ui.LinearGradient{
										Angle: 180,
										Stops: []ui.GradientStop{
											{Color: p.PanelOpaque.Alpha(0.80), At: 0},
											{Color: p.PanelOpaque.Alpha(0), At: 1},
										},
									}, 0)
								})
							}
							if len(catalog) > 5 {
								ui.Box(c).Absolute().Bottom(0).Left(0).Right(0).Height(18).PassThrough().Draw(func(pt *ui.Painter, r ui.Rect) {
									pt.FillGradient(r, ui.LinearGradient{
										Angle: 180,
										Stops: []ui.GradientStop{
											{Color: p.PanelOpaque.Alpha(0), At: 0},
											{Color: p.PanelOpaque.Alpha(0.80), At: 1},
										},
									}, 0)
								})
							}
						})

						// Bottom fixed ＋ button: opens Settings > Model Providers directly.
						railBot := ui.Box(c).FillWidth().Height(railBotH).Center().Shrink(0)
						railBot.Draw(func(pt *ui.Painter, r ui.Rect) {
							pt.Fill(ui.Rect{X: r.X, Y: r.Y, W: r.W, H: 1}, divColor, 0)
						})
						railBot.Children(func() {
							plusBtn := ui.ButtonBase(c.Key(opts.Key+"-rail-providers")).Label(s.tr("Model Providers")).
								Size(28, 24).Radius(7).Center().Disabled(opts.ReadOnly || !opts.AllowSwitchRT).
								Transition(p.Transition)
							if opts.ReadOnly || !opts.AllowSwitchRT {
								plusBtn.Opacity(0.35)
							} else {
								plusBtn.Cursor(ui.CursorPointer)
							}
							plusCol := p.Accent
							plusHovered := plusBtn.Hovered()
							plusBtn.Draw(func(pt *ui.Painter, r ui.Rect) {
								if plusHovered && !opts.ReadOnly {
									pt.Fill(r, p.SurfaceHover, 7)
								}
								dashCol := ui.RGBA(34, 26, 82, 0.20)
								if p.Dark {
									dashCol = ui.RGBA(255, 255, 255, 0.22)
								}
								pt.StrokeDashed(r, dashCol, 7, 1)
							})
							plusBtn.Children(func() {
								ui.Text(c, "＋").FontSize(13).FontWeight(700).TextColor(plusCol).SingleLine()
							}).OnClick(func() {
								closeAll()
								s.openSettings(10, "")
							})
							overlay.Tooltip(c, plusBtn, s.tr("Add models / providers"), overlay.TooltipProps{})
						})
					})

					// ── Right 327px Deduplicated Model List ──
					listClip := ui.Box(c.Key(opts.Key + "-list-clip")).Width(listW).Grow(1).Height(middleH).Clip()
					listSlide := listClip.AnimateTo("list-switch", float32(s.modelTabSwitchGen), ui.Animation{
						Duration: 200 * time.Millisecond,
					})
					listDelta := clampF32(float32(s.modelTabSwitchGen)-listSlide, -1, 1)
					absListDelta := absF32(listDelta)

					listClip.Children(func() {
						listScroll := ui.Scroll(c.Key(opts.Key + "-models-scroll")).TrackScroll(&s.modelListScroll).
							FillWidth().Height(middleH)
						if !reduceMotion && absListDelta > 0.01 {
							listScroll.Translate(listDelta*14*s.modelTabAnimDir, 0).Opacity(clampF32(1.0-absListDelta*0.65, 0.30, 1.0))
						}

						renderProviderHeader := func(g pickerProviderGroup) {
							acc, _ := pickerGroupAccent(g, p)
							ui.Row(c).FillWidth().Height(31).Padding(0, 10).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
								s.renderPickerGroupBadge(c, p, g, 18, false)
								ui.Text(c, g.Name).FontSize(12.5).FontWeight(640).TextColor(acc).SingleLine().Ellipsis("…").MinWidth(0)
								ui.Text(c, fmt.Sprintf("· "+s.tr("%d models"), len(g.Models))).FontSize(11).TextColor(p.TextSubtle).SingleLine().Shrink(0)
							})
						}

						renderCanonicalRow := func(kbIdx int, cm pickerCanonicalModel, keyPrefix string, showProviderSubtitle bool) {
							selected := s.isCanonicalModelSelected(cm, opts)
							rowRT, rowModelID := s.canonicalSelectTarget(cm, opts.RuntimeID)
							if selected && opts.RuntimeID != "" {
								rowRT = opts.RuntimeID
								if mid := cm.ModelIDByRT[opts.RuntimeID]; mid != "" {
									rowModelID = mid
								}
							}
							spec := agentColors(rowRT, p.Dark)
							kbFocused := kbIdx >= 0 && kbIdx == s.modelSelectedIdx
							fav := s.isCanonicalFavorite(cm)
							starClicked := false

							desc := cm.Description
							if showProviderSubtitle && cm.GroupName != "" {
								if desc != "" {
									desc = cm.GroupName + " · " + desc
								} else {
									desc = cm.GroupName
								}
							}

							mEfforts := s.pickerEffortsForModel(rowRT, rowModelID)
							if len(mEfforts) == 0 && len(cm.PrimaryModel.Efforts) > 0 {
								mEfforts = cm.PrimaryModel.Efforts
							}
							effCountText := s.tr("No thinking")
							if s.isAGYOrchestrator(rowRT, rowModelID) {
								effCountText = s.tr("Dual-model")
								if desc == "" {
									desc = s.tr("Planner · Executor")
								}
							} else if len(mEfforts) > 0 {
								effCountText = fmt.Sprintf(s.tr("%d levels"), len(mEfforts))
							}

							row := ui.ButtonBase(c.Key(fmt.Sprintf("%s-%s-%s", opts.Key, keyPrefix, cm.CanonicalKey))).
								Label(cm.DisplayName).FillWidth().Height(40).Padding(0, 10).Gap(8).Radius(8).
								AlignItems(ui.Center).Justify(ui.Start).Disabled(opts.ReadOnly || opts.Disabled).
								Transition(p.Transition)
							if opts.ReadOnly || opts.Disabled {
								row.Cursor(ui.CursorNotAllowed)
							} else {
								row.Cursor(ui.CursorPointer)
							}

							rowHovered := row.Hovered()
							row.Draw(func(pt *ui.Painter, rr ui.Rect) {
								if selected {
									a1, a2 := float32(0.18), float32(0.04)
									if p.Dark {
										a1, a2 = 0.22, 0.06
									}
									pt.FillGradient(rr, ui.LinearGradient{
										Angle: 90,
										Stops: []ui.GradientStop{
											{Color: spec.Acc2.Alpha(a1), At: 0},
											{Color: spec.Acc2.Alpha(a2), At: 1},
										},
									}, 8)
									pt.Clip(rr, 8, func() {
										pt.Fill(ui.Rect{X: rr.X, Y: rr.Y, W: 2, H: rr.H}, spec.Acc, 0)
									})
								} else if kbFocused || (!opts.ReadOnly && rowHovered) {
									pt.Fill(rr, p.SurfaceHover, 8)
								}
							})

							row.Children(func() {
								modelLogo(c, cm.PrimaryRT, cm.PrimaryModel.ID, 16)

								ui.Column(c).Grow(1).MinWidth(0).Gap(1.5).Children(func() {
									isMagpieGroup := strings.HasPrefix(strings.ToLower(strings.TrimSpace(cm.PrimaryModel.ResolvedID)), "group/") ||
										strings.Contains(strings.ToLower(strings.TrimSpace(cm.PrimaryModel.ID)), "/group/")
									if isMagpieGroup {
										ui.Row(c).FillWidth().Gap(5).AlignItems(ui.Center).MinWidth(0).Children(func() {
											renderHighlightedLabel(c, p, cm.DisplayName, query, 13, 480, p.Text)
											ui.Text(c, s.tr("Group")).FontSize(9).FontWeight(600).TextColor(p.Accent).
												Padding(1, 4).Radius(4).Background(p.AccentSurface).SingleLine().Shrink(0)
										})
									} else {
										renderHighlightedLabel(c, p, cm.DisplayName, query, 13, 480, p.Text)
									}
									if desc != "" {
										ui.Text(c, desc).FontSize(11).TextColor(p.TextSubtle).
											SingleLine().Ellipsis("…").FillWidth()
									}
								})

								ui.Row(c).Gap(4).AlignItems(ui.Center).Shrink(0).Children(func() {
									if !opts.ModelOnly {
										ui.Text(c, effCountText).FontSize(11).TextColor(p.TextSubtle).SingleLine()
									}
									if !opts.ReadOnly && (fav || rowHovered) {
										stTip := s.tr("Add to favorites")
										if fav {
											stTip = s.tr("Remove from favorites")
										}
										stBtn := ui.ButtonBase(c.Key(fmt.Sprintf("%s-star-%s-%s", opts.Key, keyPrefix, cm.CanonicalKey))).
											Label(stTip+": "+cm.DisplayName).Size(18, 18).Radius(5).Center().Cursor(ui.CursorPointer)
										if stBtn.Hovered() {
											stBtn.Background(p.SurfaceHover)
										}
										stCol := p.IconMuted
										if fav {
											stCol = p.Warning
										}
										stBtn.Children(func() {
											ui.Icon(c, kubai.Star()).FontSize(10.5).TextColor(stCol)
										})
										overlay.Tooltip(c, stBtn, stTip, overlay.TooltipProps{})
										if stBtn.Clicked() {
											starClicked = true
											s.toggleCanonicalFavorite(cm)
										}
									}
								})
							})
							if !opts.ReadOnly && !opts.Disabled && row.Clicked() && !starClicked {
								if selected {
									closeAll()
								} else if opts.OnSelectModel != nil {
									commitCanonical(cm)
									if opts.ModelOnly {
										closeAll()
									}
								}
							}
						}

						listScroll.Children(func() {
							ui.Column(c).FillWidth().Padding(0, 0, 10, 0).Gap(0).Children(func() {
								if query != "" {
									// ── Search View (R-25): Matching Providers + Deduplicated Models ──
									ui.Row(c).FillWidth().Height(30).Padding(0, 10).Gap(6).AlignItems(ui.Center).Children(func() {
										ui.Text(c, fmt.Sprintf(s.tr("Search \"%s\""), strings.TrimSpace(s.modelSearch))).
											FontSize(11.5).FontWeight(650).TextColor(p.Text).SingleLine().Ellipsis("…").MinWidth(0)
										ui.Text(c, fmt.Sprintf(s.tr("%d models"), len(searchModelMatches))).
											FontSize(10.5).TextColor(p.TextSubtle).SingleLine().Shrink(0)
									})

									kbIdx := 0
									if len(matchedGroups) > 0 {
										for _, gItem := range matchedGroups {
											g := gItem
											isKb := kbIdx == s.modelSelectedIdx
											kbIdx++
											gRow := ui.ButtonBase(c.Key(opts.Key+"-s-grp-"+g.Key)).Label(g.Name).
												FillWidth().Height(34).Padding(0, 8).Margin(0, 4).Gap(8).Radius(8).
												AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).Transition(p.Transition)
											if isKb || gRow.Hovered() {
												gRow.Background(p.SurfaceHover)
											} else {
												gRow.Background(p.Surface)
											}
											gRow.Children(func() {
												s.renderPickerGroupBadge(c, p, g, 20, false)
												ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
													renderHighlightedLabel(c, p, g.Name, query, 12, 600, p.Text)
													ui.Text(c, fmt.Sprintf(s.tr("%d models"), len(g.Models))).
														FontSize(10).TextColor(p.TextSubtle).SingleLine()
												})
												ui.Text(c, "⏎").Font(p.CodeFont).FontSize(10).TextColor(p.TextMuted).
													Height(18).Padding(0, 5).Radius(5).Background(kbdBg).Border(1, kbdBd).SingleLine().Shrink(0)
											}).OnClick(func() {
												s.modelSearch = ""
												switchRail(g.Key)
											})
										}
									}

									if len(searchModelMatches) > 0 {
										ui.Column(c).FillWidth().Padding(4, 4, 0, 4).Gap(2).Children(func() {
											for _, cm := range searchModelMatches {
												renderCanonicalRow(kbIdx, cm, "srch", true)
												kbIdx++
											}
										})
									}

									if raw := strings.TrimSpace(s.modelSearch); raw != "" && !exactMatch && !opts.ReadOnly {
										targetRT := opts.RuntimeID
										if g, ok := groupByKey[s.modelProviderTab]; ok && g.LoginRT != "" {
											targetRT = g.LoginRT
										}
										ui.Box(c).FillWidth().Padding(6, 6, 0, 6).Children(func() {
											customRow := ui.ButtonBase(c.Key(opts.Key+"-use-custom")).Label(raw).
												FillWidth().Height(32).Padding(0, 8).Gap(6).Radius(8).
												AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).
												Background(p.PrimaryFill.Alpha(0.12)).Border(1, p.Accent.Alpha(0.32))
											customRow.Children(func() {
												ui.Icon(c, kubai.Plus()).FontSize(12).TextColor(p.Accent).Shrink(0)
												ui.Text(c, s.tr("Use custom model")+": "+raw).FontSize(11).FontWeight(560).TextColor(p.Accent).
													SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
											}).OnClick(func() {
												if opts.OnSelectModel != nil {
													opts.OnSelectModel(targetRT, raw)
												}
												s.modelSearch = ""
												if opts.ModelOnly {
													closeAll()
												}
											})
										})
									}
									return
								}

								// ── Frequent View ──
								if isFrequentTab {
									ui.Row(c).FillWidth().Height(30).Padding(0, 10).Gap(6).AlignItems(ui.Center).Children(func() {
										ui.Text(c, "★").FontSize(11.5).TextColor(p.Warning).SingleLine()
										ui.Text(c, s.tr("Frequent")).FontSize(12).FontWeight(650).TextColor(p.Text).SingleLine()
										ui.Text(c, fmt.Sprintf("· "+s.tr("%d models"), len(kbItems))).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
									})
									if len(kbItems) == 0 {
										ui.Column(c).FillWidth().Padding(32, 16).AlignItems(ui.Center).Children(func() {
											ui.Text(c, s.tr("No models available")).FontSize(11.5).TextColor(p.TextSubtle)
										})
										return
									}
									ui.Column(c).FillWidth().Padding(2, 4).Gap(2).Children(func() {
										for idx, item := range kbItems {
											renderCanonicalRow(idx, item.model, "fav", true)
										}
									})
									return
								}

								// ── Task Session Read-Only Amber Lock Bar (R-34) ──
								if opts.ReadOnly {
									ui.Row(c).FillWidth().Margin(6, 8, 4, 8).Padding(5, 8).Radius(7).AlignItems(ui.Center).
										Background(p.WarningFill.Alpha(0.14)).Border(1, p.WarningFill.Alpha(0.35)).Children(func() {
										ui.Text(c, fmt.Sprintf(s.tr("Task session locked to %s · Read-only"), runtimeName(opts.RuntimeID))).
											FontSize(10.5).FontWeight(560).TextColor(p.Warning).SingleLine().Ellipsis("…")
									})
								}

								// ── All Models or Single Provider Group View ──
								kbIdx := 0
								anyRendered := false
								for _, g := range browsedGroups {
									renderProviderHeader(g)

									if len(g.Models) == 0 {
										if g.Probing {
											ui.Row(c).FillWidth().Padding(16, 12).Gap(6).AlignItems(ui.Center).Justify(ui.Center).Children(func() {
												spin := ui.Icon(c, kubai.LoaderCircle()).FontSize(12).TextColor(p.Accent).Shrink(0)
												spin.Rotate(spin.Loop("spin", time.Second, ui.Linear) * 360)
												ui.Text(c, s.tr("Loading models…")).FontSize(11).TextColor(p.TextSubtle)
											})
										} else {
											ui.Column(c).FillWidth().Padding(14, 12).AlignItems(ui.Center).Children(func() {
												ui.Text(c, s.tr("No models available")).FontSize(11).TextColor(p.TextSubtle)
											})
										}
										anyRendered = true
										continue
									}

									listCol := ui.Column(c).FillWidth().Padding(2, 4, 4, 4).Gap(2)
									if opts.ReadOnly {
										listCol.Opacity(0.50)
									}
									listCol.Children(func() {
										for _, cm := range g.Models {
											renderCanonicalRow(kbIdx, cm, "m", false)
											kbIdx++
										}
									})
									anyRendered = true
								}
								if !anyRendered {
									ui.Column(c).FillWidth().Padding(32, 16).Gap(10).AlignItems(ui.Center).Children(func() {
										ui.Icon(c, kubai.KeyRound()).FontSize(20).TextColor(p.TextSubtle)
										ui.Text(c, s.tr("No connected model providers")).FontSize(12.5).FontWeight(600).TextColor(p.Text).TextAlign(ui.Center)
										ui.Text(c, s.tr("Sign in to an official CLI account (Codex, Claude Code, AGY) or add any custom API provider to inspect and use models here.")).
											FontSize(11).TextColor(p.TextSubtle).TextAlign(ui.Center)
										if !opts.ReadOnly {
											ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
												openBtn := ui.ButtonBase(c.Key(opts.Key+"-empty-mp")).Label(s.tr("Model Providers")).
													Height(26).Padding(0, 10).Radius(7).Center().Cursor(ui.CursorPointer).
													Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.35)).Transition(p.Transition)
												if openBtn.Hovered() {
													openBtn.Background(p.Accent.Alpha(0.20))
												}
												openBtn.Children(func() {
													ui.Text(c, s.tr("Model Providers")).FontSize(11).FontWeight(600).TextColor(p.Accent).SingleLine()
												}).OnClick(func() {
													closeAll()
													s.openSettings(10, "")
												})

												refBtn := ui.ButtonBase(c.Key(opts.Key+"-empty-reprobe")).Label(s.tr("Re-detect")).
													Height(26).Padding(0, 10).Gap(4).Radius(7).Center().Cursor(ui.CursorPointer).
													Background(p.Surface).Border(1, p.Border).Transition(p.Transition)
												if refBtn.Hovered() {
													refBtn.Background(p.SurfaceHover)
												}
												refBtn.Children(func() {
													ui.Icon(c, kubai.RefreshCw()).FontSize(10.5).TextColor(p.TextMuted)
													ui.Text(c, s.tr("Re-detect")).FontSize(11).TextColor(p.Text).SingleLine()
												}).OnClick(s.probeForce)
											})
										}
									})
								}
							})
						})

						if s.modelListScroll.Y > 2 {
							ui.Box(c).Absolute().Top(0).Left(0).Right(0).Height(14).PassThrough().Draw(func(pt *ui.Painter, r ui.Rect) {
								pt.FillGradient(r, ui.LinearGradient{
									Angle: 180,
									Stops: []ui.GradientStop{
										{Color: p.PanelOpaque.Alpha(0.80), At: 0},
										{Color: p.PanelOpaque.Alpha(0), At: 1},
									},
								}, 0)
							})
						}
						if len(kbItems) > 6 {
							ui.Box(c).Absolute().Bottom(0).Left(0).Right(0).Height(14).PassThrough().Draw(func(pt *ui.Painter, r ui.Rect) {
								pt.FillGradient(r, ui.LinearGradient{
									Angle: 180,
									Stops: []ui.GradientStop{
										{Color: p.PanelOpaque.Alpha(0), At: 0},
										{Color: p.PanelOpaque.Alpha(0.80), At: 1},
									},
								}, 0)
							})
						}
					})
				})

				// ─── ZONE 3: Fixed Bottom Deck (Execution Agent Switcher + Thinking Level Flow Capsule) ───
				if !opts.ModelOnly || showAgentOnlyDeck {
					deckPadTop := float32(9)
					deckPadBot := float32(10)
					if showAgentOnlyDeck {
						deckPadTop = 8
						deckPadBot = 8
					}
					deck := ui.Column(c.Key(opts.Key+"-thinking-deck")).FillWidth().Height(deckH).
						Padding(deckPadTop, 12, deckPadBot, 12).Gap(5).Shrink(0).Clip()

					deckBrand := deck.AnimateColor("deck-brand", committedSpec.Acc2, ui.Animation{
						Duration:  240 * time.Millisecond,
						Oklab:     true,
						NonMotion: true,
					})
					deckFadeAnim := deck.AnimateTo("deck-fade", float32(s.modelDeckSwitchGen), ui.Animation{
						Duration: 240 * time.Millisecond,
					})
					deckDelta := absF32(float32(s.modelDeckSwitchGen) - deckFadeAnim)

					deck.Draw(func(pt *ui.Painter, r ui.Rect) {
						topA := float32(0.045)
						if p.Dark {
							topA = 0.06
						}
						pt.FillGradient(r, ui.LinearGradient{
							Angle: 180,
							Stops: []ui.GradientStop{
								{Color: deckBrand.Alpha(topA), At: 0},
								{Color: p.Surface.Alpha(0.02), At: 1},
							},
						}, 0)
						pt.Fill(ui.Rect{X: r.X, Y: r.Y, W: r.W, H: 1}, deckDivider, 0)
					})

					deck.Children(func() {
						inner := ui.Column(c).FillWidth().Grow(1).Gap(5)
						if opts.ReadOnly {
							inner.Opacity(0.50)
						} else if !reduceMotion && deckDelta > 0.01 {
							inner.Opacity(clampF32(1.0-deckDelta*0.65, 0.35, 1.0))
						}
						inner.Children(func() {
							// Row 0 (H=26): Cindy-style Execution Agent Switcher (strictly respects AGY / Claude Code client lock)
							s.renderPickerAgentSwitcherRow(c, p, opts, committedCanonical, effModelID)

							if showAgentOnlyDeck {
								return
							}

							ui.Box(c).FillWidth().Height(1).Background(divColor).Shrink(0)

							if isOrch {
								s.orchestratorStudioDeck(c, p, opts.Key+"-orch", opts.RuntimeID, effModelID, opts.Orchestrator, opts.ReadOnly, opts.Disabled, opts.OnSelectOrchestrator)
								return
							}

							// Row 1 (H=22): "思考等级" · model logo · committed model name · Spacer · [🔒 只读] · effort name
							deckModelName := committedCanonical.DisplayName
							if deckModelName == "" {
								deckModelName = shownModel
							}
							ui.Row(c).FillWidth().Height(22).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
								ui.Text(c, s.tr("Thinking level")).FontSize(11.5).FontWeight(520).TextColor(p.TextMuted).SingleLine().Shrink(0)
								modelLogo(c, opts.RuntimeID, effModelID, 15)
								ui.Text(c, deckModelName).FontSize(12.5).FontWeight(640).TextColor(p.Text).
									SingleLine().Ellipsis("…").MinWidth(0)
								ui.Spacer(c)
								if opts.ReadOnly {
									ui.Text(c, s.tr("Read-only badge")).FontSize(11).FontWeight(560).
										TextColor(p.Warning).SingleLine().Shrink(0)
								}
								effLabelCol := committedSpec.Acc
								if isUltra {
									effLabelCol = p.Accent2
								}
								ui.Text(c, effDisplay).FontSize(12).FontWeight(650).TextColor(effLabelCol).SingleLine().Shrink(0)
							})

							// Row 2: Flow Capsule slider (or full-width "默认" pill for no-effort models)
							s.flowCapsuleSlider(c, p, opts.Key+"-flow", opts.RuntimeID, levels, effActive, defEff, opts.ReadOnly, opts.Disabled, func(next domain.EffortLevel) {
								if opts.OnSelectEffort != nil {
									opts.OnSelectEffort(next)
								}
							})
						})
					})
				}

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
					ui.Box(c).Absolute().Fill().Radius(12).Background(scrimBg).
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
}

func (s *desktop) renderPickerAgentSwitcherRow(
	c *ui.Context,
	p palette,
	opts composerPickerOpts,
	canonical pickerCanonicalModel,
	effModelID string,
) {
	ui.Row(c.Key(opts.Key+"-deck-agents")).FillWidth().Height(26).Gap(7).AlignItems(ui.Center).Shrink(0).Children(func() {
		ui.Text(c, s.tr("Execution agent")).FontSize(11.5).FontWeight(520).TextColor(p.TextMuted).SingleLine().Shrink(0)
		ui.Row(c).Grow(1).MinWidth(0).Gap(4).AlignItems(ui.Center).Children(func() {
			canSwitch := !opts.ReadOnly && opts.AllowSwitchRT && !opts.Disabled && len(canonical.EligibleAgents) > 1
			for _, rtID := range canonical.EligibleAgents {
				rt := rtID
				isCur := rt == opts.RuntimeID
				spec := agentColors(rt, p.Dark)
				pill := ui.ButtonBase(c.Key(opts.Key+"-deck-ag-"+rt)).
					Label(s.tr("Execution agent")+" · "+runtimeName(rt)).
					Height(23).Padding(0, 7, 0, 5).Gap(4).Radius(7).
					AlignItems(ui.Center).Shrink(0).
					Disabled(opts.ReadOnly || opts.Disabled || (!isCur && !canSwitch)).
					Transition(p.Transition)
				if isCur {
					bgA := float32(0.16)
					if p.Dark {
						bgA = 0.22
					}
					pill.Background(spec.Acc2.Alpha(bgA)).Border(1, spec.Acc.Alpha(0.55))
				} else if canSwitch {
					pill.Cursor(ui.CursorPointer)
					if pill.Hovered() {
						pill.Background(spec.Acc2.Alpha(0.11)).Border(1, spec.Acc.Alpha(0.36))
					} else {
						pill.Background(p.Surface).Border(1, p.BorderSubtle)
					}
				} else {
					pill.Background(p.Surface).Border(1, p.BorderSubtle).Opacity(0.55)
				}
				pill.Children(func() {
					agentTileBadge(c, rt, p.Dark, 14, isCur)
					fg := p.TextMuted
					fw := 500
					if isCur {
						fg = spec.Acc
						fw = 640
					} else if canSwitch && pill.Hovered() {
						fg = p.Text
					}
					ui.Text(c, runtimeShortName(rt)).FontSize(11).FontWeight(fw).TextColor(fg).SingleLine()
				}).OnClick(func() {
					if !canSwitch || isCur || opts.OnSelectModel == nil {
						return
					}
					targetModel := canonical.ModelIDByRT[rt]
					if targetModel == "" {
						targetModel = effModelID
					}
					opts.OnSelectModel(rt, targetModel)
				})
			}

			if canonical.ClientLocked && len(canonical.EligibleAgents) == 1 {
				onlyRT := canonical.EligibleAgents[0]
				ui.Row(c).Gap(3).Padding(0, 0, 0, 3).AlignItems(ui.Center).Shrink(1).MinWidth(0).Children(func() {
					ui.Icon(c, kubai.Lock()).FontSize(10).TextColor(p.TextSubtle).Shrink(0)
					ui.Text(c, fmt.Sprintf(s.tr("%s client only"), runtimeName(onlyRT))).
						FontSize(10.5).FontWeight(480).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
				})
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

func scrollModelIdxIntoView(sc *ui.ScrollState, idx int, viewportH float32) {
	if sc == nil || idx < 0 {
		return
	}
	const approxRowH = float32(36)
	top := float32(idx) * approxRowH
	bottom := top + approxRowH
	if top < sc.Y {
		sc.Y = top
	} else if bottom > sc.Y+viewportH {
		sc.Y = bottom - viewportH
	}
}
