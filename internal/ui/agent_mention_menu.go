package ui

import (
	"fmt"
	"slices"
	"strings"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/overlay"

	"kephal/internal/domain"
	"kephal/internal/ui/kubai"
)

const (
	maxComposerDelegations = 6
	agentMentionMaxDisplay = 48
	agentMentionRowHeight  = float32(46)
	agentMentionListMaxH   = float32(252)
)

type agentMentionStage uint8

const (
	agentMentionNone agentMentionStage = iota
	agentMentionAgent
	agentMentionModel
	agentMentionEffort
)

// agentMentionMenuState holds ephemeral UI state for one composer's `@agent` delegation popup
// and interactive delegation chip popovers.
type agentMentionMenuState struct {
	refocusInput   bool
	selected       int
	dismissedDraft string
	lastFilterKey  string
	scroll         ui.ScrollState
	chipPopOpen    map[string]*bool
}

func (m *agentMentionMenuState) chipOpenPtr(key string) *bool {
	if m.chipPopOpen == nil {
		m.chipPopOpen = make(map[string]*bool, 4)
	}
	p := m.chipPopOpen[key]
	if p == nil {
		v := false
		p = &v
		m.chipPopOpen[key] = p
	}
	return p
}

func (m *agentMentionMenuState) closeChipPopovers(exceptKey string) {
	if m == nil || m.chipPopOpen == nil {
		return
	}
	for k, p := range m.chipPopOpen {
		if k != exceptKey && p != nil {
			*p = false
		}
	}
}

func (m *agentMentionMenuState) hasOpenChipPopover() bool {
	if m == nil || m.chipPopOpen == nil {
		return false
	}
	for _, p := range m.chipPopOpen {
		if p != nil && *p {
			return true
		}
	}
	return false
}

type agentMentionTrigger struct {
	stage      agentMentionStage
	agentID    string
	modelID    string
	query      string
	tokenStart int
	tokenEnd   int
}

type agentMentionOption struct {
	stage     agentMentionStage
	agentID   string
	modelID   string
	modelName string
	effort    domain.EffortLevel
	title     string
	subtitle  string
	badge     string
	available bool
	isDefault bool
	isCurrent bool
	canDrill  bool
}

type agentMentionTarget struct {
	keyPrefix   string
	runtimeID   string
	draft       *string
	delegations *[]domain.AgentMention
	menu        *agentMentionMenuState
	onDraft     func()
	onChange    func()
}

var effortOrderForMention = []domain.EffortLevel{
	domain.EffortLow,
	domain.EffortMedium,
	domain.EffortHigh,
	domain.EffortXHigh,
	domain.EffortMax,
	domain.EffortUltra,
}

func matchesAnyEffortQuery(q string) bool {
	low := strings.ToLower(strings.TrimSpace(q))
	if low == "" {
		return true
	}
	if _, ok := domain.ParseAgentMentionEffort(low); ok {
		return true
	}
	for _, lvl := range effortOrderForMention {
		if strings.HasPrefix(string(lvl), low) {
			return true
		}
	}
	for _, pfx := range []string{"低", "轻", "浅", "中", "高", "深", "超", "极", "最"} {
		if strings.HasPrefix(low, pfx) {
			return true
		}
	}
	return false
}

// detectInlineAgentMentionTrigger inspects draft text from its trailing `@` token
// to recognize three progressive autocomplete stages:
//  1. `@query` -> choose target coding agent (`codex`, `claude`, `agy`, `pi`)
//  2. `@agent/modelQuery` -> choose model for that agent
//  3. `@agent:effortQuery` or `@agent/model:effortQuery` -> choose thinking depth
func detectInlineAgentMentionTrigger(draft string) agentMentionTrigger {
	if draft == "" {
		return agentMentionTrigger{}
	}
	idx := strings.LastIndexAny(draft, " \t\r\n()@")
	if idx < 0 || draft[idx] != '@' || !domain.IsValidAgentMentionBoundary(draft, idx) {
		return agentMentionTrigger{}
	}
	tail := draft[idx+1:]
	if slash := strings.IndexByte(tail, '/'); slash > 0 {
		rt := domain.ResolveAgentMentionAlias(tail[:slash])
		if rt == "" {
			return agentMentionTrigger{}
		}
		afterSlash := tail[slash+1:]
		if colon := strings.LastIndexByte(afterSlash, ':'); colon > 0 {
			effQ := afterSlash[colon+1:]
			if matchesAnyEffortQuery(effQ) {
				return agentMentionTrigger{
					stage:      agentMentionEffort,
					agentID:    rt,
					modelID:    afterSlash[:colon],
					query:      effQ,
					tokenStart: idx,
					tokenEnd:   len(draft),
				}
			}
		}
		return agentMentionTrigger{
			stage:      agentMentionModel,
			agentID:    rt,
			query:      afterSlash,
			tokenStart: idx,
			tokenEnd:   len(draft),
		}
	}

	if colon := strings.IndexByte(tail, ':'); colon > 0 {
		rt := domain.ResolveAgentMentionAlias(tail[:colon])
		if rt == "" {
			return agentMentionTrigger{}
		}
		effQ := tail[colon+1:]
		if matchesAnyEffortQuery(effQ) {
			return agentMentionTrigger{
				stage:      agentMentionEffort,
				agentID:    rt,
				query:      effQ,
				tokenStart: idx,
				tokenEnd:   len(draft),
			}
		}
		return agentMentionTrigger{}
	}

	return agentMentionTrigger{
		stage:      agentMentionAgent,
		query:      tail,
		tokenStart: idx,
		tokenEnd:   len(draft),
	}
}

func (s *desktop) mentionAgentAliases(rt string) string {
	switch strings.ToLower(strings.TrimSpace(rt)) {
	case "codex":
		return "codex openai chatgpt"
	case "claude":
		return "claude claudecode claude-code anthropic"
	case "agy":
		return "agy antigravity gemini"
	case "pi":
		return "pi pi-coding-agent"
	case "dim":
		return "dim dimcode dimagent dima"
	default:
		return rt
	}
}

func (s *desktop) formatModelEffortsHint(levels []domain.EffortLevel) string {
	if len(levels) == 0 {
		return ""
	}
	parts := make([]string, 0, len(levels))
	for _, lvl := range levels {
		if norm := domain.NormalizeEffortLevel(lvl); norm != domain.EffortDefault {
			parts = append(parts, string(norm))
		}
	}
	return strings.Join(parts, "/")
}

func (s *desktop) resolveAgentMentionMenu(tgt agentMentionTarget) (open bool, trig agentMentionTrigger, options []agentMentionOption) {
	if tgt.menu == nil || tgt.draft == nil {
		return false, agentMentionTrigger{}, nil
	}
	menu := tgt.menu
	draft := *tgt.draft
	if menu.dismissedDraft != "" && draft != menu.dismissedDraft {
		menu.dismissedDraft = ""
	}
	trig = detectInlineAgentMentionTrigger(draft)
	if trig.stage == agentMentionNone || draft == menu.dismissedDraft {
		return false, agentMentionTrigger{}, nil
	}

	q := strings.ToLower(strings.TrimSpace(trig.query))
	switch trig.stage {
	case agentMentionAgent:
		var availOpts, unavailOpts []agentMentionOption
		for _, rt := range s.orderedRuntimes() {
			if q == "" && s.isAgentHidden(rt) {
				continue
			}
			name := runtimeName(rt)
			aliases := s.mentionAgentAliases(rt)
			if q != "" && !strings.Contains(strings.ToLower(rt), q) &&
				!strings.Contains(strings.ToLower(name), q) &&
				!strings.Contains(aliases, q) {
				continue
			}
			avail := s.probes[rt].Available
			sub := s.tr("CLI not detected")
			if avail {
				sub = s.tr("Use this agent's default model")
				if def, ok := domain.DefaultModel(s.selectableRuntimeModels(rt)); ok {
					sub = firstNonEmptyStr(def.Name, def.ID)
				}
			}
			badge := s.tr("Cross-agent")
			isCur := strings.EqualFold(rt, tgt.runtimeID)
			if isCur {
				badge = s.tr("Main")
			}
			opt := agentMentionOption{
				stage:     agentMentionAgent,
				agentID:   rt,
				title:     "@" + rt + " · " + name,
				subtitle:  sub,
				badge:     badge,
				available: avail,
				isCurrent: isCur,
				canDrill:  true,
			}
			if avail {
				availOpts = append(availOpts, opt)
			} else {
				unavailOpts = append(unavailOpts, opt)
			}
		}
		options = append(availOpts, unavailOpts...)

	case agentMentionModel:
		models := s.selectableRuntimeModels(trig.agentID)
		defModel, hasDef := domain.DefaultModel(models)
		var pfxOpts, containsOpts []agentMentionOption
		for _, m := range models {
			idLow := strings.ToLower(m.ID)
			nameLow := strings.ToLower(m.Name)
			matchPfx := q == "" || strings.HasPrefix(idLow, q) || (nameLow != "" && strings.HasPrefix(nameLow, q))
			matchAny := matchPfx || strings.Contains(idLow, q) || (nameLow != "" && strings.Contains(nameLow, q))
			if !matchAny {
				for _, al := range m.Aliases {
					alLow := strings.ToLower(al)
					if strings.HasPrefix(alLow, q) {
						matchPfx = true
						matchAny = true
						break
					}
					if strings.Contains(alLow, q) {
						matchAny = true
					}
				}
			}
			if !matchAny {
				continue
			}
			efforts := s.pickerEffortsForModel(trig.agentID, m.ID)
			effHint := s.formatModelEffortsHint(efforts)
			sub := m.ID
			if effHint != "" && !strings.EqualFold(sub, effHint) {
				sub += " · " + effHint
			}
			isDef := m.IsDefault || (hasDef && strings.EqualFold(m.ID, defModel.ID))
			badge := ""
			if isDef {
				badge = s.tr("Default model")
			}
			opt := agentMentionOption{
				stage:     agentMentionModel,
				agentID:   trig.agentID,
				modelID:   m.ID,
				modelName: firstNonEmptyStr(m.Name, m.ID),
				title:     firstNonEmptyStr(m.Name, m.ID),
				subtitle:  sub,
				badge:     badge,
				available: true,
				isDefault: isDef,
				canDrill:  len(efforts) > 0,
			}
			if matchPfx {
				pfxOpts = append(pfxOpts, opt)
			} else {
				containsOpts = append(containsOpts, opt)
			}
		}
		options = append(pfxOpts, containsOpts...)
		if len(options) == 0 && len(models) == 0 && q == "" {
			options = append(options, agentMentionOption{
				stage:     agentMentionModel,
				agentID:   trig.agentID,
				title:     s.tr("Default model"),
				subtitle:  s.tr("Use this agent's default model"),
				badge:     s.tr("Default model"),
				available: s.probes[trig.agentID].Available,
				isDefault: true,
			})
		}

	case agentMentionEffort:
		levels := s.pickerEffortsForModel(trig.agentID, trig.modelID)
		if len(levels) == 0 {
			for _, lvl := range domain.SupportedEfforts(trig.agentID) {
				if lvl != domain.EffortDefault {
					levels = append(levels, lvl)
				}
			}
		}
		defEff := s.defaultEffortForModel(trig.agentID, trig.modelID)
		exactQueryEff, hasExactQueryEff := domain.ParseAgentMentionEffort(q)
		for _, lvl := range levels {
			lbl := s.effortLabel(lvl)
			if q != "" {
				lvlLow := strings.ToLower(string(lvl))
				lblLow := strings.ToLower(lbl)
				if !(strings.HasPrefix(lvlLow, q) || strings.Contains(lblLow, q) || (hasExactQueryEff && lvl == exactQueryEff)) {
					continue
				}
			}
			isDef := defEff != domain.EffortDefault && lvl == defEff
			badge := ""
			if isDef {
				if s.isZH() {
					badge = "推荐"
				} else {
					badge = "Default"
				}
			}
			options = append(options, agentMentionOption{
				stage:     agentMentionEffort,
				agentID:   trig.agentID,
				modelID:   trig.modelID,
				effort:    lvl,
				title:     string(lvl) + " · " + lbl,
				subtitle:  s.effortDescription(lvl),
				badge:     badge,
				available: true,
				isDefault: isDef,
			})
		}
	}

	if len(options) > agentMentionMaxDisplay {
		options = options[:agentMentionMaxDisplay]
	}

	filterKey := fmt.Sprintf("%d|%s|%s|%s|%d", trig.stage, trig.agentID, trig.modelID, q, len(options))
	if filterKey != menu.lastFilterKey {
		menu.lastFilterKey = filterKey
		menu.selected = 0
		menu.scroll.Y = 0
	}
	if menu.selected >= len(options) {
		menu.selected = max(0, len(options)-1)
	}
	if menu.selected < 0 {
		menu.selected = 0
	}
	return true, trig, options
}

func scrollAgentMentionIntoView(menu *agentMentionMenuState, idx int) {
	if menu == nil || idx < 0 {
		return
	}
	top := float32(idx) * (agentMentionRowHeight + 2)
	bottom := top + agentMentionRowHeight
	if top < menu.scroll.Y {
		menu.scroll.Y = top
	} else if bottom > menu.scroll.Y+agentMentionListMaxH {
		menu.scroll.Y = bottom - agentMentionListMaxH
	}
}

func stripAgentMentionTriggerToken(draft string, trig agentMentionTrigger) string {
	if trig.stage == agentMentionNone {
		return draft
	}
	if trig.tokenStart < 0 || trig.tokenEnd > len(draft) || trig.tokenStart > trig.tokenEnd {
		return draft
	}
	before := draft[:trig.tokenStart]
	after := draft[trig.tokenEnd:]
	if before != "" && after != "" && strings.HasSuffix(before, " ") && strings.HasPrefix(after, " ") {
		return before + after[1:]
	}
	combined := before + after
	if strings.TrimSpace(combined) == "" {
		return ""
	}
	if before == "" {
		return strings.TrimLeft(combined, " \t")
	}
	if strings.TrimSpace(after) == "" {
		return strings.TrimRight(combined, " \t")
	}
	return combined
}

func boolPtrEqual(a, b *bool) bool {
	if a == nil || b == nil {
		return a == nil && b == nil
	}
	return *a == *b
}

func delegationChipID(d domain.AgentMention) string {
	if d.ID != "" {
		return d.ID
	}
	ro := "a"
	if d.ReadOnly != nil {
		if *d.ReadOnly {
			ro = "ro"
		} else {
			ro = "rw"
		}
	}
	return fmt.Sprintf("%s|%s|%s|%s", d.Agent, strings.ToLower(strings.TrimSpace(d.Model)), d.Effort, ro)
}

func findDelegationByID(items []domain.AgentMention, id string) int {
	for i, d := range items {
		if delegationChipID(d) == id {
			return i
		}
	}
	return -1
}

func (s *desktop) addComposerDelegation(dst *[]domain.AgentMention, m domain.AgentMention) bool {
	if dst == nil {
		return false
	}
	ag := domain.ResolveAgentMentionAlias(m.Agent)
	if ag == "" {
		return false
	}
	m.Agent = ag
	m.Model = strings.TrimSpace(m.Model)
	m.Effort = domain.NormalizeEffortLevel(m.Effort)
	m.Raw = ""
	for i, existing := range *dst {
		if existing.Agent == m.Agent && strings.EqualFold(existing.Model, m.Model) && existing.Effort == m.Effort && boolPtrEqual(existing.ReadOnly, m.ReadOnly) {
			return true
		}
		if existing.Agent == m.Agent && existing.Model == "" && existing.Effort == "" && (m.Model != "" || m.Effort != "") {
			if existing.ReadOnly != nil && m.ReadOnly == nil {
				ro := *existing.ReadOnly
				m.ReadOnly = &ro
			}
			if m.ID == "" {
				m.ID = existing.ID
			}
			if m.ID == "" {
				m.ID = domain.ID()[:8]
			}
			(*dst)[i] = m
			return true
		}
	}
	if len(*dst) >= maxComposerDelegations {
		s.pushWarningToast(s.tr("Too many delegated agents (max 6)"))
		return false
	}
	if m.ID == "" {
		m.ID = domain.ID()[:8]
	}
	*dst = append(*dst, m)
	return true
}

func (s *desktop) applyAgentMentionOption(tgt agentMentionTarget, trig agentMentionTrigger, opt agentMentionOption, drill bool) {
	if tgt.menu == nil || tgt.draft == nil {
		return
	}
	draft := *tgt.draft
	if trig.tokenStart < 0 || trig.tokenEnd > len(draft) || trig.tokenStart > trig.tokenEnd {
		return
	}

	if drill {
		var replacement string
		switch trig.stage {
		case agentMentionAgent:
			if opt.canDrill {
				replacement = "@" + opt.agentID + "/"
			}
		case agentMentionModel:
			if opt.modelID != "" && opt.canDrill {
				replacement = "@" + opt.agentID + "/" + opt.modelID + ":"
			}
		}
		if replacement != "" {
			*tgt.draft = draft[:trig.tokenStart] + replacement + draft[trig.tokenEnd:]
			tgt.menu.dismissedDraft = ""
			tgt.menu.selected = 0
			tgt.menu.scroll.Y = 0
			tgt.menu.refocusInput = true
			if tgt.onDraft != nil {
				tgt.onDraft()
			}
			return
		}
	}

	var mention domain.AgentMention
	switch trig.stage {
	case agentMentionAgent:
		mention = domain.AgentMention{Agent: opt.agentID}
	case agentMentionModel:
		mention = domain.AgentMention{Agent: opt.agentID, Model: opt.modelID}
	case agentMentionEffort:
		mention = domain.AgentMention{Agent: opt.agentID, Model: trig.modelID, Effort: opt.effort}
	default:
		return
	}

	if !s.addComposerDelegation(tgt.delegations, mention) {
		tgt.menu.dismissedDraft = draft
		return
	}
	*tgt.draft = stripAgentMentionTriggerToken(draft, trig)
	tgt.menu.dismissedDraft = *tgt.draft
	tgt.menu.selected = 0
	tgt.menu.scroll.Y = 0
	tgt.menu.refocusInput = true
	if tgt.onChange != nil {
		tgt.onChange()
	} else if tgt.onDraft != nil {
		tgt.onDraft()
	}
}

func (s *desktop) handleComposerAgentMentionKey(key ui.TextKey, tgt agentMentionTarget) bool {
	if tgt.menu == nil || tgt.draft == nil {
		return false
	}
	open, trig, options := s.resolveAgentMentionMenu(tgt)
	if !open {
		return false
	}
	menu := tgt.menu
	switch key.Key {
	case ui.KeyEscape:
		menu.dismissedDraft = *tgt.draft
		return true
	case ui.KeyDown:
		if len(options) == 0 {
			return false
		}
		menu.selected = (menu.selected + 1) % len(options)
		scrollAgentMentionIntoView(menu, menu.selected)
		return true
	case ui.KeyUp:
		if len(options) == 0 {
			return false
		}
		menu.selected = (menu.selected - 1 + len(options)) % len(options)
		scrollAgentMentionIntoView(menu, menu.selected)
		return true
	case ui.KeyTab:
		if len(options) == 0 {
			return false
		}
		s.applyAgentMentionOption(tgt, trig, options[menu.selected], true)
		return true
	case ui.KeyEnter:
		if key.Mods != 0 || len(options) == 0 {
			return false
		}
		s.applyAgentMentionOption(tgt, trig, options[menu.selected], false)
		return true
	}
	return false
}

func (s *desktop) composerAgentMentionMenu(c *ui.Context, p palette, anchor ui.Element, tgt agentMentionTarget) {
	open, trig, options := s.resolveAgentMentionMenu(tgt)
	if !open {
		return
	}
	menu := tgt.menu

	ui.Overlay(c, func() {
		shadow := liquidGlassShadow(p)
		panel := ui.Column(c.Key(tgt.keyPrefix+"-mention-menu")).
			AttachTo(anchor, ui.AnchorTopLeft, ui.AnchorBottomLeft).AttachedOrigin().
			Margin(0, 0, 8, 0).
			Width(520).Radius(16).
			Material(liquidDropdownMaterial(p, false)).Border(1, liquidGlassBorder(p)).
			Shadow(0, 16, 38, 0, shadow).Clip().Transition(s.upwardPopupTransition(c))
		if panel.PressedOutside() {
			menu.dismissedDraft = *tgt.draft
		}

		panel.Children(func() {
			// 1. Header: icon + "@ Delegate to subagent" + stage breadcrumb + item count
			ui.Row(c).FillWidth().Padding(9, 12, 8, 12).Gap(8).AlignItems(ui.Center).Children(func() {
				if trig.stage == agentMentionAgent {
					ui.Icon(c, kubai.Bot()).FontSize(15).TextColor(p.Accent).Shrink(0)
				} else {
					runtimeLogo(c, trig.agentID, 15)
				}
				ui.Text(c, s.tr("Delegate to subagent")).FontSize(12.5).FontWeight(620).TextColor(p.Text).SingleLine()

				stageLabel := runtimeName("codex")
				switch trig.stage {
				case agentMentionAgent:
					stageLabel = "Agent"
				case agentMentionModel:
					stageLabel = "@" + trig.agentID + " · " + s.tr("Models")
				case agentMentionEffort:
					if trig.modelID != "" {
						stageLabel = "@" + trig.agentID + " · " + displayModelName(s, trig.agentID, trig.modelID, "") + " · " + s.tr("Thinking depth")
					} else {
						stageLabel = "@" + trig.agentID + " · " + s.tr("Thinking depth")
					}
				}
				ui.Text(c, stageLabel).FontSize(11).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
				ui.Text(c, fmt.Sprintf("%d", len(options))).FontSize(11).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Shrink(0)
			})
			ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)

			// 2. Scrollable list
			if len(options) == 0 {
				emptyMsg := s.tr("No matching agents")
				switch trig.stage {
				case agentMentionModel:
					emptyMsg = s.tr("No matching models")
				case agentMentionEffort:
					emptyMsg = s.tr("No matching thinking levels")
				}
				ui.Column(c).FillWidth().Padding(22, 16).Gap(4).Center().Children(func() {
					ui.Text(c, emptyMsg).FontSize(12.5).FontWeight(560).TextColor(p.TextMuted)
				})
			} else {
				ui.Scroll(c.Key(tgt.keyPrefix+"-mention-scroll")).TrackScroll(&menu.scroll).MaxHeight(agentMentionListMaxH).FillWidth().ScrollbarInsets(4, 0, 4, 0).Children(func() {
					rm := s.reduceMotion(c)
					instant := s.themeWave.active || p.Transition.Duration < 0
					listCol := ui.Column(c.Key(tgt.keyPrefix + "-mention-list-col")).FillWidth().Padding(6, scrollbarGutter, 6, 6).Gap(2)
					stagger := beginMenuStagger(c, listCol, tgt.keyPrefix+"-mention", len(options), rm, instant)
					rowTr := menuRowReflowTransition(p, rm, instant)
					var hlItems []menuHighlightItem
					var hlOwned bool
					selectedKey := ""
					hoveredKey := ""
					listCol.Children(func() {
						for idx, item := range options {
							opt := item
							isSelected := idx == menu.selected

							var optAccessLabel, rowKey string
							switch opt.stage {
							case agentMentionAgent:
								optAccessLabel = "@" + opt.agentID
								rowKey = fmt.Sprintf("%s-mention-agent-%s", tgt.keyPrefix, opt.agentID)
							case agentMentionModel:
								optAccessLabel = opt.modelID
								if optAccessLabel == "" {
									optAccessLabel = opt.title
								}
								rowKey = fmt.Sprintf("%s-mention-model-%s-%s", tgt.keyPrefix, opt.agentID, opt.modelID)
							case agentMentionEffort:
								optAccessLabel = string(opt.effort)
								rowKey = fmt.Sprintf("%s-mention-eff-%s-%s", tgt.keyPrefix, opt.agentID, string(opt.effort))
							}

							outer := ui.Row(c.Key(rowKey)).FillWidth().MinHeight(agentMentionRowHeight).
								Radius(9).AlignItems(ui.Center).Gap(4).Padding(0, 6, 0, 0).
								Border(1, ui.Transparent).Transition(rowTr)
							hovered := outer.Hovered()
							if isSelected {
								selectedKey = rowKey
							}
							if hovered {
								hoveredKey = rowKey
							}
							if isSelected || hovered {
								selMix := boolToF32(isSelected)
								paintElasticPillFallback(outer, &hlOwned, 0, func(pt *ui.Painter, pr ui.Rect, alpha float32) {
									paintGlassRowHighlight(pt, p, pr, 9, selMix, alpha)
								})
							}
							stagger.Apply(outer, idx, 1)
							hlItems = append(hlItems, menuHighlightItem{Key: rowKey, El: outer, Selected: isSelected})

							outer.Children(func() {
								mainBtn := ui.ButtonBase(c.Key(rowKey+"-pick")).Label(optAccessLabel).
									Grow(1).MinWidth(0).MinHeight(agentMentionRowHeight).Padding(6, 8, 6, 9).
									Gap(9).AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer)
								mainBtn.Children(func() {
									iconBg := settingsGlassTint(p, 0.50, 0.34)
									ui.Box(c).Size(26, 26).Radius(7).Center().Background(iconBg).Shrink(0).Children(func() {
										switch opt.stage {
										case agentMentionAgent:
											runtimeLogo(c, opt.agentID, 15)
										case agentMentionModel:
											if opt.modelID != "" {
												modelLogo(c, opt.agentID, opt.modelID, 15)
											} else {
												runtimeLogo(c, opt.agentID, 15)
											}
										case agentMentionEffort:
											ui.Icon(c, kubai.Brain()).FontSize(13).TextColor(p.Accent)
										}
									})

									ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
										ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
											txtCol := p.Text
											if opt.stage == agentMentionAgent && !opt.available {
												txtCol = p.TextMuted
											}
											ui.Text(c, opt.title).FontSize(12.5).FontWeight(600).
												TextColor(txtCol).SingleLine().Ellipsis("…")
										})
										if opt.subtitle != "" {
											ui.Text(c, opt.subtitle).FontSize(11).TextColor(p.TextMuted).
												SingleLine().Ellipsis("…").FillWidth()
										}
									})

									if opt.badge != "" {
										pillBg := settingsGlassTint(p, 0.50, 0.34)
										pillFg := p.TextSubtle
										if opt.isDefault || opt.isCurrent {
											pillBg = p.AccentSurface
											pillFg = p.Accent
										}
										ui.Box(c).Padding(2, 6).Radius(5).Background(pillBg).Shrink(0).Children(func() {
											ui.Text(c, opt.badge).FontSize(10.5).FontWeight(540).TextColor(pillFg).SingleLine()
										})
									}
								}).OnClick(func() {
									s.applyAgentMentionOption(tgt, trig, opt, false)
								})

								if opt.canDrill {
									drillLbl := s.tr("Select model")
									if opt.stage == agentMentionModel {
										drillLbl = s.tr("Select effort")
									}
									drillBtn := ui.ButtonBase(c.Key(rowKey+"-drill")).Label(optAccessLabel+" · "+drillLbl).
										Height(24).Padding(0, 7).Gap(3).Radius(6).AlignItems(ui.Center).Shrink(0).
										Cursor(ui.CursorPointer).Transition(p.Transition)
									dbg := settingsGlassTint(p, 0.48, 0.32)
									dfg := p.TextMuted
									if drillBtn.Hovered() {
										dbg = p.AccentSurface
										dfg = p.Accent
									}
									drillBtn.Background(dbg).Border(1, p.BorderSubtle)
									drillBtn.Children(func() {
										ui.Text(c, "Tab").Font(p.CodeFont).FontSize(10).TextColor(dfg).SingleLine()
										ui.Icon(c, kubai.ChevronRight()).Size(11, 11).FontSize(11).TextColor(dfg)
									}).OnClick(func() {
										s.applyAgentMentionOption(tgt, trig, opt, true)
									})
									overlay.Tooltip(c, drillBtn, drillLbl, overlay.TooltipProps{})
								}
							})
						}
					})
					activeHLKey, fromKbd := resolveMenuActiveHighlight(listCol, tgt.keyPrefix+"-mention-arb", selectedKey, hoveredKey)
					hlSnap := attachSlidingMenuHighlight(listCol, tgt.keyPrefix+"-mention-hl", activeHLKey, hlItems, menuHighlightOpts{
						Radius:            9,
						KeyboardTriggered: fromKbd,
						ReduceMotion:      rm,
						Instant:           instant,
					}, func(pt *ui.Painter, pr ui.Rect, _, selMix, alpha float32) {
						paintGlassRowHighlight(pt, p, pr, 9, selMix, alpha)
					})
					hlOwned = hlSnap.Active
				})
			}

			// 3. Footer hint
			ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)
			ui.Row(c).FillWidth().Padding(6, 12).Gap(10).AlignItems(ui.Center).
				Background(settingsGlassTint(p, 0.34, 0.24)).Children(func() {
				ui.Text(c, s.tr("↑↓ Navigate · Enter Select · Tab Model/Effort · Esc Close")).
					FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
			})
		})
	})
}

func (s *desktop) formatDelegationSpecSummary(m domain.AgentMention) string {
	var parts []string
	if m.Model != "" {
		disp := displayModelName(s, m.Agent, m.Model, "")
		if disp == "" {
			disp = m.Model
		}
		parts = append(parts, disp)
	}
	if m.Effort != "" {
		parts = append(parts, string(m.Effort))
	}
	return strings.Join(parts, " · ")
}

func (s *desktop) formatDelegationPillLabel(m domain.AgentMention) string {
	var parts []string
	parts = append(parts, runtimeShortName(m.Agent))
	if spec := s.formatDelegationSpecSummary(m); spec != "" {
		parts = append(parts, spec)
	}
	if m.ReadOnly != nil && *m.ReadOnly {
		parts = append(parts, s.tr("Read-only"))
	}
	return strings.Join(parts, " · ")
}

// composerDelegationsStrip renders compact, click-to-configure delegated subagent chips
// above the composer textarea without duplicating `@agent` text inside the draft.
func (s *desktop) composerDelegationsStrip(c *ui.Context, p palette, keyPrefix string, dst *[]domain.AgentMention, menu *agentMentionMenuState, onChange func()) {
	if dst == nil || len(*dst) == 0 {
		return
	}
	items := *dst
	ui.Row(c.Key(keyPrefix+"-delegations-strip")).FillWidth().Wrap().Gap(6).Padding(0, 0, 2, 0).Children(func() {
		for idx, item := range items {
			d := item
			if d.ID == "" {
				d.ID = domain.ID()[:8]
				(*dst)[idx].ID = d.ID
			}
			chipID := delegationChipID(d)
			chipKey := fmt.Sprintf("%s-del-%s", keyPrefix, chipID)
			var openPtr *bool
			if menu != nil {
				openPtr = menu.chipOpenPtr(chipKey)
			}
			isOpen := openPtr != nil && *openPtr

			chipBg := p.Surface
			chipBd := p.Accent.Alpha(0.32)
			if isOpen {
				chipBg = p.AccentSurface
				chipBd = p.Accent.Alpha(0.55)
			}

			var cfgBtn ui.Element
			chip := ui.Row(c.Key(chipKey)).Height(26).Padding(0, 4, 0, 2).Gap(3).Radius(999).
				AlignItems(ui.Center).Background(chipBg).Border(1, chipBd).Shrink(0)
			chip.Children(func() {
				cfgBtn = ui.ButtonBase(c.Key(chipKey+"-cfg")).
					Label(fmt.Sprintf("%s · %s", runtimeName(d.Agent), s.tr("Configure subagent"))).
					Height(22).Padding(0, 5, 0, 6).Gap(5).Radius(999).
					AlignItems(ui.Center).Cursor(ui.CursorPointer).Transition(p.Transition)
				if cfgBtn.Hovered() || isOpen {
					cfgBtn.Background(p.AccentSurface)
				}
				cfgBtn.Children(func() {
					runtimeLogoTinted(c, d.Agent, 13, p.Text)
					ui.Text(c, runtimeShortName(d.Agent)).FontSize(12).FontWeight(620).TextColor(p.Text).SingleLine()
					ui.Text(c, "·").FontSize(11).TextColor(p.TextSubtle).SingleLine()
					if spec := s.formatDelegationSpecSummary(d); spec != "" {
						ui.Text(c, spec).FontSize(11.5).FontWeight(540).TextColor(p.Accent).SingleLine().Ellipsis("…").MaxWidth(160)
					} else {
						ui.Text(c, s.tr("Default model")).FontSize(11).TextColor(p.TextMuted).SingleLine()
					}
					if d.ReadOnly != nil && *d.ReadOnly {
						ui.Box(c).Padding(1, 5).Radius(999).Background(p.InfoSurface).Children(func() {
							ui.Text(c, s.tr("Read-only")).FontSize(10).FontWeight(560).TextColor(p.Info).SingleLine()
						})
					}
					ui.Icon(c, kubai.ChevronDown()).FontSize(10.5).TextColor(p.IconMuted).Shrink(0)
				})

				ui.Box(c).Width(1).Height(12).Background(p.BorderSubtle).Shrink(0)

				rm := ui.ButtonBase(c.Key(chipKey+"-rm")).Label(s.tr("Remove agent mention")).
					Size(18, 18).Radius(9).Center().Cursor(ui.CursorPointer).Transition(p.Transition)
				if rm.Hovered() {
					rm.Background(p.DangerSurface)
				}
				rm.Children(func() {
					fg := p.TextMuted
					if rm.Hovered() {
						fg = p.Danger
					}
					ui.Icon(c, kubai.X()).FontSize(10).TextColor(fg)
				}).OnClick(func() {
					if openPtr != nil {
						*openPtr = false
					}
					if menu != nil && menu.chipPopOpen != nil {
						delete(menu.chipPopOpen, chipKey)
					}
					if curIdx := findDelegationByID(*dst, chipID); curIdx >= 0 {
						*dst = append((*dst)[:curIdx], (*dst)[curIdx+1:]...)
						if onChange != nil {
							onChange()
						}
					}
				})
			})

			tip := fmt.Sprintf(s.tr("Delegates subtask to %s subagent"), runtimeName(d.Agent))
			overlay.Tooltip(c, cfgBtn, tip, overlay.TooltipProps{})

			if openPtr != nil {
				liquidPopover(c, chipKey+"-pop", cfgBtn, openPtr, overlay.Top, p, s.themeWave.active, func() {
					if menu != nil {
						menu.closeChipPopovers(chipKey)
					}
					cur := d
					if curIdx := findDelegationByID(*dst, chipID); curIdx >= 0 {
						cur = (*dst)[curIdx]
					}
					ui.Column(c).Width(304).Gap(6).Children(func() {
						// Header: Agent + 3-state mode toggle (Automatic / Read-only / Writable)
						ui.Row(c).FillWidth().Padding(2, 4, 4, 4).Gap(6).AlignItems(ui.Center).Children(func() {
							runtimeLogoTinted(c, cur.Agent, 14, p.Text)
							ui.Text(c, runtimeName(cur.Agent)).FontSize(12.5).FontWeight(620).TextColor(p.Text).SingleLine().Grow(1).MinWidth(0)

							modeChoices := []struct {
								key   string
								label string
								val   *bool
							}{
								{"auto", s.tr("Automatic"), nil},
								{"ro", s.tr("Read-only"), boolPtrCopy(true)},
								{"rw", s.tr("Writable"), boolPtrCopy(false)},
							}
							ui.Row(c).Gap(2).Padding(2).Radius(7).Background(settingsGlassTint(p, 0.44, 0.30)).Border(1, p.BorderSubtle).Shrink(0).Children(func() {
								for _, mc := range modeChoices {
									modeItem := mc
									activeMode := (cur.ReadOnly == nil && modeItem.val == nil) ||
										(cur.ReadOnly != nil && modeItem.val != nil && *cur.ReadOnly == *modeItem.val)
									mb := ui.ButtonBase(c.Key(chipKey+"-mode-"+modeItem.key)).Label(modeItem.label).
										Height(20).Padding(0, 6).Radius(5).Center().Cursor(ui.CursorPointer)
									styleGlassOptionRow(mb, p, activeMode, mb.Hovered())
									fg := p.TextMuted
									if activeMode {
										fg = p.Accent
									}
									mb.Children(func() {
										ui.Text(c, modeItem.label).FontSize(10.5).FontWeight(500).TextColor(fg).SingleLine()
									}).OnClick(func() {
										if curIdx := findDelegationByID(*dst, chipID); curIdx >= 0 {
											if modeItem.val == nil {
												(*dst)[curIdx].ReadOnly = nil
											} else {
												v := *modeItem.val
												(*dst)[curIdx].ReadOnly = &v
											}
											if onChange != nil {
												onChange()
											}
										}
									})
								}
							})
						})

						ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)

						// Model selection section
						ui.Text(c, s.tr("Select model")).FontSize(11).FontWeight(600).TextColor(p.TextMuted).Padding(0, 4)
						ui.Scroll(c.Key(chipKey+"-models-scroll")).MaxHeight(168).FillWidth().Padding(0, scrollbarCompactGutter, 0, 0).ScrollbarInsets(2, 0, 2, 0).Children(func() {
							rm := s.reduceMotion(c)
							instant := s.themeWave.active || p.Transition.Duration < 0
							chipModels := s.selectableRuntimeModels(cur.Agent)
							listCol := ui.Column(c.Key(chipKey + "-models-col")).FillWidth().Gap(2)
							stagger := beginMenuStagger(c, listCol, chipKey+"-models", len(chipModels)+1, rm, instant)
							rowTr := menuRowReflowTransition(p, rm, instant)
							var hlItems []menuHighlightItem
							var hlOwned bool
							hoverKey := ""
							listCol.Children(func() {
								defSel := strings.TrimSpace(cur.Model) == ""
								defKey := chipKey + "-m-default"
								defRow := ui.ButtonBase(c.Key(defKey)).Label(s.tr("Default model")).
									FillWidth().Height(30).Padding(0, 8).Gap(8).Radius(8).
									AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer)
								defHov := defRow.Hovered()
								if defSel {
									styleGlassOptionRow(defRow, p, true, false)
								} else {
									defRow.Border(1, ui.Transparent)
									if defHov {
										paintElasticPillFallback(defRow, &hlOwned, 0, func(pt *ui.Painter, pr ui.Rect, alpha float32) {
											paintGlassHoverHighlight(pt, p, pr, 8, alpha)
										})
									}
								}
								defRow.Transition(rowTr)
								stagger.Apply(defRow, 0, 1)
								hlItems = append(hlItems, menuHighlightItem{Key: defKey, El: defRow})
								if defHov && !defSel {
									hoverKey = defKey
								}
								defRow.Children(func() {
									runtimeLogoTinted(c, cur.Agent, 14, p.Text)
									ui.Text(c, s.tr("Default model")).FontSize(12).FontWeight(500).TextColor(p.Text).SingleLine().Grow(1).MinWidth(0)
									if defSel {
										ui.Icon(c, kubai.Check()).FontSize(12).TextColor(p.Accent).Shrink(0)
									}
								}).OnClick(func() {
									if curIdx := findDelegationByID(*dst, chipID); curIdx >= 0 {
										(*dst)[curIdx].Model = ""
										if onChange != nil {
											onChange()
										}
									}
								})

								for i, m := range chipModels {
									info := m
									selected := cur.Model != "" && info.MatchesID(cur.Model)
									mTitle := firstNonEmptyStr(info.Name, info.ID)
									mKey := chipKey + "-m-" + info.ID
									mRow := ui.ButtonBase(c.Key(mKey)).Label(mTitle).
										FillWidth().Height(30).Padding(0, 8).Gap(8).Radius(8).
										AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer)
									mHov := mRow.Hovered()
									if selected {
										styleGlassOptionRow(mRow, p, true, false)
									} else {
										mRow.Border(1, ui.Transparent)
										if mHov {
											paintElasticPillFallback(mRow, &hlOwned, 0, func(pt *ui.Painter, pr ui.Rect, alpha float32) {
												paintGlassHoverHighlight(pt, p, pr, 8, alpha)
											})
										}
									}
									mRow.Transition(rowTr)
									stagger.Apply(mRow, i+1, 1)
									hlItems = append(hlItems, menuHighlightItem{Key: mKey, El: mRow})
									if mHov && !selected {
										hoverKey = mKey
									}
									mRow.Children(func() {
										modelLogo(c, cur.Agent, info.ID, 14)
										ui.Text(c, mTitle).FontSize(12).FontWeight(500).TextColor(p.Text).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
										if selected {
											ui.Icon(c, kubai.Check()).FontSize(12).TextColor(p.Accent).Shrink(0)
										}
									}).OnClick(func() {
										if curIdx := findDelegationByID(*dst, chipID); curIdx >= 0 {
											(*dst)[curIdx].Model = info.ID
											if curEff := (*dst)[curIdx].Effort; curEff != "" {
												effs := s.pickerEffortsForModel(cur.Agent, info.ID)
												if len(effs) > 0 && !slices.Contains(effs, curEff) {
													(*dst)[curIdx].Effort = ""
												}
											}
											if onChange != nil {
												onChange()
											}
										}
									})
								}
							})
							hlSnap := attachSlidingMenuHighlight(listCol, chipKey+"-models-hl", hoverKey, hlItems, menuHighlightOpts{
								Radius:       8,
								ReduceMotion: rm,
								Instant:      instant,
							}, func(pt *ui.Painter, pr ui.Rect, _, _, alpha float32) {
								paintGlassHoverHighlight(pt, p, pr, 8, alpha)
							})
							hlOwned = hlSnap.Active
						})

						// Thinking depth pills
						efforts := s.pickerEffortsForModel(cur.Agent, cur.Model)
						if len(efforts) == 0 {
							for _, lvl := range domain.SupportedEfforts(cur.Agent) {
								if lvl != domain.EffortDefault {
									efforts = append(efforts, lvl)
								}
							}
						}
						if len(efforts) > 0 {
							ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)
							ui.Text(c, s.tr("Thinking depth")).FontSize(11).FontWeight(600).TextColor(p.TextMuted).Padding(0, 4)
							ui.Row(c).FillWidth().Wrap().Gap(4).Padding(0, 2).Children(func() {
								defEffSel := cur.Effort == domain.EffortDefault
								defEffBtn := ui.ButtonBase(c.Key(chipKey+"-eff-default")).Label(s.tr("Effort default")).
									Height(24).Padding(0, 8).Radius(6).Center().Cursor(ui.CursorPointer)
								styleGlassOptionRow(defEffBtn, p, defEffSel, defEffBtn.Hovered())
								fg := p.TextMuted
								if defEffSel {
									fg = p.Accent
								}
								defEffBtn.Children(func() {
									ui.Text(c, s.tr("Effort default")).FontSize(11).FontWeight(500).TextColor(fg).SingleLine()
								}).OnClick(func() {
									if curIdx := findDelegationByID(*dst, chipID); curIdx >= 0 {
										(*dst)[curIdx].Effort = domain.EffortDefault
										if onChange != nil {
											onChange()
										}
									}
								})

								for _, lvl := range efforts {
									eLvl := lvl
									eSel := cur.Effort == eLvl
									eb := ui.ButtonBase(c.Key(chipKey+"-eff-"+string(eLvl))).Label(string(eLvl)).
										Height(24).Padding(0, 8).Radius(6).Center().Cursor(ui.CursorPointer)
									styleGlassOptionRow(eb, p, eSel, eb.Hovered())
									efg := p.TextMuted
									if eSel {
										efg = p.Accent
									}
									eb.Children(func() {
										ui.Text(c, string(eLvl)).FontSize(11).FontWeight(500).TextColor(efg).SingleLine()
									}).OnClick(func() {
										if curIdx := findDelegationByID(*dst, chipID); curIdx >= 0 {
											(*dst)[curIdx].Effort = eLvl
											if onChange != nil {
												onChange()
											}
										}
									})
									overlay.Tooltip(c, eb, s.effortDescription(eLvl), overlay.TooltipProps{})
								}
							})
						}
					})
				})
			}
		}
	})
}

func boolPtrCopy(v bool) *bool { return &v }

// messageDelegationBadges renders compact structured subagent delegation pills inside a sent or queued user bubble.
func (s *desktop) messageDelegationBadges(c *ui.Context, p palette, keyPrefix string, delegations []domain.AgentMention) {
	if len(delegations) == 0 {
		return
	}
	seen := make([]domain.AgentMention, 0, len(delegations))
	for _, m := range delegations {
		if !slices.ContainsFunc(seen, func(ex domain.AgentMention) bool {
			return ex.Agent == m.Agent && strings.EqualFold(ex.Model, m.Model) && ex.Effort == m.Effort && boolPtrEqual(ex.ReadOnly, m.ReadOnly)
		}) {
			seen = append(seen, m)
		}
	}
	ui.Row(c.Key(keyPrefix + "-msg-delegations")).Wrap().Gap(6).Children(func() {
		for idx, d := range seen {
			label := s.formatDelegationPillLabel(d)
			pill := ui.Row(c.Key(fmt.Sprintf("%s-md-%d-%s", keyPrefix, idx, d.Agent))).
				Height(22).Padding(0, 8, 0, 6).Gap(5).Radius(999).AlignItems(ui.Center).
				Background(p.Surface).Border(1, p.Accent.Alpha(0.30)).Shrink(0)
			pill.Children(func() {
				runtimeLogoTinted(c, d.Agent, 12, p.Text)
				ui.Text(c, label).FontSize(11.5).FontWeight(580).TextColor(p.Text).SingleLine().Ellipsis("…").MaxWidth(240)
			})
			tip := fmt.Sprintf(s.tr("Delegates subtask to %s subagent"), runtimeName(d.Agent))
			overlay.Tooltip(c, pill, tip, overlay.TooltipProps{})
		}
	})
}
