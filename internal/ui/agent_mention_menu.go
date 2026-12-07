package ui

import (
	"fmt"
	"slices"
	"strings"

	"github.com/egoist/mygo/style"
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
	scroll         *ui.ScrollState
	chipPopOpen    map[string]*bool
	chipPopOpenSig map[string]*ui.Signal[bool]
	rev            *ui.Signal[uint64]
}

func (m *agentMentionMenuState) scrollState() *ui.ScrollState {
	if m.scroll == nil {
		m.scroll = ui.NewScrollState()
	}
	return m.scroll
}

func (m *agentMentionMenuState) revSig() *ui.Signal[uint64] {
	if m.rev == nil {
		m.rev = ui.NewSignal[uint64](0)
	}
	return m.rev
}

func (m *agentMentionMenuState) bump() {
	if m == nil {
		return
	}
	r := m.revSig()
	r.Set(r.Peek() + 1)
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

func (m *agentMentionMenuState) chipOpenSig(key string) *ui.Signal[bool] {
	ptr := m.chipOpenPtr(key)
	if m.chipPopOpenSig == nil {
		m.chipPopOpenSig = make(map[string]*ui.Signal[bool], 4)
	}
	sig := m.chipPopOpenSig[key]
	if sig == nil {
		sig = ui.NewSignal(*ptr)
		m.chipPopOpenSig[key] = sig
	}
	return sig
}

func (m *agentMentionMenuState) closeChipPopovers(exceptKey string) {
	if m == nil {
		return
	}
	for k, p := range m.chipPopOpen {
		if k != exceptKey && p != nil {
			*p = false
		}
	}
	for k, sig := range m.chipPopOpenSig {
		if k != exceptKey && sig != nil && sig.Peek() {
			sig.Set(false)
		}
	}
}

func (m *agentMentionMenuState) hasOpenChipPopover() bool {
	if m == nil {
		return false
	}
	for _, sig := range m.chipPopOpenSig {
		if sig != nil && sig.Peek() {
			return true
		}
	}
	for _, p := range m.chipPopOpen {
		if p != nil && *p {
			return true
		}
	}
	return false
}

func (s *desktop) bumpAgentMentionTarget(tgt agentMentionTarget) {
	if tgt.menu != nil {
		tgt.menu.bump()
	}
	for _, v := range s.sessions {
		if v != nil && (&v.agentMentionMenu == tgt.menu || &v.draft == tgt.draft) {
			vrx := v.rxInit()
			vrx.mentionMenuRev.Set(vrx.mentionMenuRev.Peek() + 1)
			break
		}
	}
}

func (s *desktop) delegationsSigFor(dst *[]domain.AgentMention) *ui.Signal[[]domain.AgentMention] {
	rx := s.rxInit()
	if dst == &s.newDelegations {
		return rx.newDelegations
	}
	for _, v := range s.sessions {
		if v != nil && &v.delegations == dst {
			return v.rxInit().delegations
		}
	}
	return nil
}

func (s *desktop) syncDelegationsSignal(dst *[]domain.AgentMention) {
	if dst == nil {
		return
	}
	if sig := s.delegationsSigFor(dst); sig != nil {
		sig.Set(slices.Clone(*dst))
	}
}

func (s *desktop) draftSigForMention(tgt agentMentionTarget) *ui.Signal[string] {
	rx := s.rxInit()
	if tgt.draft == &s.newDraft {
		return rx.newDraft
	}
	for _, v := range s.sessions {
		if v != nil && &v.draft == tgt.draft {
			return v.rxInit().draft
		}
	}
	return nil
}

func (s *desktop) syncMentionDraftSignal(tgt agentMentionTarget) {
	if tgt.draft == nil {
		return
	}
	if sig := s.draftSigForMention(tgt); sig != nil {
		sig.Set(*tgt.draft)
	}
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
	st := menu.scrollState()
	curY := st.Y()
	top := float32(idx) * (agentMentionRowHeight + 2)
	bottom := top + agentMentionRowHeight
	if top < curY {
		st.ScrollTo(0, top)
	} else if bottom > curY+agentMentionListMaxH {
		st.ScrollTo(0, bottom-agentMentionListMaxH)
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
			s.syncDelegationsSignal(dst)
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
	s.syncDelegationsSignal(dst)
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
			tgt.menu.scrollState().ScrollTo(0, 0)
			tgt.menu.refocusInput = true
			s.syncMentionDraftSignal(tgt)
			s.bumpAgentMentionTarget(tgt)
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
		s.bumpAgentMentionTarget(tgt)
		return
	}
	*tgt.draft = stripAgentMentionTriggerToken(draft, trig)
	tgt.menu.dismissedDraft = *tgt.draft
	tgt.menu.selected = 0
	tgt.menu.scrollState().ScrollTo(0, 0)
	tgt.menu.refocusInput = true
	s.syncMentionDraftSignal(tgt)
	s.bumpAgentMentionTarget(tgt)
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
		s.bumpAgentMentionTarget(tgt)
		return true
	case ui.KeyDown:
		if len(options) == 0 {
			return false
		}
		menu.selected = (menu.selected + 1) % len(options)
		scrollAgentMentionIntoView(menu, menu.selected)
		s.bumpAgentMentionTarget(tgt)
		return true
	case ui.KeyUp:
		if len(options) == 0 {
			return false
		}
		menu.selected = (menu.selected - 1 + len(options)) % len(options)
		scrollAgentMentionIntoView(menu, menu.selected)
		s.bumpAgentMentionTarget(tgt)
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

func (s *desktop) composerAgentMentionMenu(_ palette, anchor ui.Element, tgt agentMentionTarget) {
	if tgt.menu == nil || tgt.draft == nil {
		return
	}
	menu := tgt.menu
	draftSig := s.draftSigForMention(tgt)

	trackDeps := func() {
		_ = menu.revSig().Get()
		_ = s.rxInit().probesRev.Get()
		if draftSig != nil {
			_ = draftSig.Get()
		}
		for _, v := range s.sessions {
			if v != nil && (&v.agentMentionMenu == menu || &v.draft == tgt.draft) {
				_ = v.rxInit().mentionMenuRev.Get()
				break
			}
		}
	}

	isOpenFn := func() bool {
		trackDeps()
		open, _, _ := s.resolveAgentMentionMenu(tgt)
		return open
	}

	ui.Show(isOpenFn, func() {
		ui.AttachTo(anchor, ui.Placement{Side: ui.SideTop, Align: style.Start, Offset: 8}, func(panel ui.Element) {
			panel.Key(tgt.keyPrefix+"-mention-menu").Style(
				style.Width(520),
				style.Radius(16),
				style.BorderWidth(1),
				style.Overflow(style.Clip),
				s.upwardPopupTransition(),
				s.palStyle(func(p palette) style.Attr {
					return style.Of(
						style.BorderColor(liquidGlassBorder(p)),
						style.Shadow(style.BoxShadow{X: 0, Y: 16, Blur: 38, Spread: 0, Color: liquidGlassShadow(p)}),
					)
				}),
			).MaterialFunc(func() ui.Material {
				return liquidDropdownMaterial(s.pal(), s.themeWaveActive())
			})
			panel.OnPressOutside(func() {
				menu.dismissedDraft = *tgt.draft
				s.bumpAgentMentionTarget(tgt)
			})

			listKeyFn := func() string {
				trackDeps()
				_, trig, options := s.resolveAgentMentionMenu(tgt)
				return fmt.Sprintf("%d|%s|%s|%s|%d", trig.stage, trig.agentID, trig.modelID, strings.ToLower(trig.query), len(options))
			}
			ui.Watch(listKeyFn, func(cur, prev string) {
				if prev != "" && cur != prev {
					menu.scrollState().ScrollTo(0, 0)
				}
			})

			panel.Children(func() {
				// 1. Header: icon + "@ Delegate to subagent" + stage breadcrumb + item count
				ui.Row().Style(style.Width(style.Fill), style.Padding(9, 12, 8, 12), style.Gap(8), style.Align(style.Center)).Children(func() {
					ui.DynamicOn(func() string {
						trackDeps()
						_, trig, _ := s.resolveAgentMentionMenu(tgt)
						if trig.stage == agentMentionAgent {
							return "bot"
						}
						return "rt:" + trig.agentID
					}, func(tag string) {
						if tag == "bot" {
							ui.Icon(kubai.Bot()).Style(
								style.FontSize(15),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
								style.NoShrink(true),
							)
						} else {
							runtimeLogo(strings.TrimPrefix(tag, "rt:"), 15)
						}
					})
					ui.Text(s.trSig("Delegate to subagent")).Style(
						style.FontSize(12.5),
						style.FontWeight(620),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
						style.SingleLine(true),
					)
					ui.Text(func() string {
						trackDeps()
						_ = s.rxInit().language.Get()
						_, trig, _ := s.resolveAgentMentionMenu(tgt)
						switch trig.stage {
						case agentMentionAgent:
							return "Agent"
						case agentMentionModel:
							return "@" + trig.agentID + " · " + s.tr("Models")
						case agentMentionEffort:
							if trig.modelID != "" {
								return "@" + trig.agentID + " · " + displayModelName(s, trig.agentID, trig.modelID, "") + " · " + s.tr("Thinking depth")
							}
							return "@" + trig.agentID + " · " + s.tr("Thinking depth")
						default:
							return runtimeName("codex")
						}
					}).Style(
						style.FontSize(11),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
						style.SingleLine(true),
						style.Ellipsis("…"),
						style.Grow(1),
						style.MinWidth(0),
					)
					ui.Text(func() string {
						trackDeps()
						_, _, options := s.resolveAgentMentionMenu(tgt)
						return fmt.Sprintf("%d", len(options))
					}).Style(
						style.FontSize(11),
						style.FontFeatures("tnum"),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
						style.SingleLine(true),
						style.NoShrink(true),
					)
				})
				ui.Box().Style(
					style.Width(style.Fill),
					style.Height(1),
					style.Background(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
				)

				// 2. Scrollable list
				ui.DynamicOn(listKeyFn, func(_ string) {
					_, trig, options := s.resolveAgentMentionMenu(tgt)
					if len(options) == 0 {
						emptyMsg := s.tr("No matching agents")
						switch trig.stage {
						case agentMentionModel:
							emptyMsg = s.tr("No matching models")
						case agentMentionEffort:
							emptyMsg = s.tr("No matching thinking levels")
						}
						ui.Column().Style(style.Width(style.Fill), style.Padding(22, 16), style.Gap(4), style.Align(style.Center), style.Justify(style.Center)).Children(func() {
							ui.Text(emptyMsg).Style(
								style.FontSize(12.5),
								style.FontWeight(560),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
							)
						})
						return
					}

					ui.ScrollView().Key(tgt.keyPrefix+"-mention-scroll").TrackScroll(menu.scrollState()).Style(style.MaxHeight(agentMentionListMaxH), style.Width(style.Fill)).ScrollbarInsets(style.Pad(4, 0, 4, 0)).Children(func() {
						pNow := s.palPeek()
						rm := s.reduceMotionPeek()
						instant := s.themeWaveActivePeek() || pNow.InstantTransition
						listCol := ui.Column().Key(tgt.keyPrefix+"-mention-list-col").Style(style.Width(style.Fill), style.Padding(6, scrollbarGutter, 6, 6), style.Gap(2))
						stagger := beginMenuStagger(listCol, tgt.keyPrefix+"-mention", len(options), rm, instant)
						rowTr := menuRowReflowTransition(pNow, rm, instant)
						hoveredKeySig := ui.NewSignal("")
						hlGlideSig := ui.NewSignal(false)
						rowKeys := make([]string, len(options))
						hlItems := make([]menuHighlightItem, 0, len(options))

						selectedKeyFn := func() string {
							trackDeps()
							idx := menu.selected
							if idx >= 0 && idx < len(rowKeys) {
								return rowKeys[idx]
							}
							return ""
						}
						hlMemo := resolveMenuActiveHighlight(selectedKeyFn, hoveredKeySig.Get)

						listCol.Children(func() {
							for idx, item := range options {
								i := idx
								opt := item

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
								rowKeys[i] = rowKey
								isSelFn := func() bool {
									trackDeps()
									return menu.selected == i
								}
								isHovFn := func() bool {
									return hoveredKeySig.Get() == rowKey
								}

								outer := ui.Row().Key(rowKey).Style(
									style.Width(style.Fill),
									style.MinHeight(agentMentionRowHeight),
									style.Radius(9),
									style.Align(style.Center),
									style.Gap(4),
									style.Padding(0, 6, 0, 0),
									style.BorderWidth(1),
									style.BorderColor(style.Transparent),
									rowTr,
								).OnHover(func(in bool) {
									if in {
										hoveredKeySig.Set(rowKey)
									} else if hoveredKeySig.Peek() == rowKey {
										hoveredKeySig.Set("")
									}
								})
								paintElasticPillFallbackReactive(outer, func() bool {
									return isSelFn() || isHovFn()
								}, hlGlideSig.Get, 0, func(pt *ui.Painter, pr ui.Rect, alpha float32) {
									paintGlassRowHighlight(pt, s.palPeek(), pr, 9, boolToF32(menu.selected == i), alpha)
								})
								stagger.Apply(outer, i, 1)
								hlItems = append(hlItems, menuHighlightItem{Key: rowKey, El: outer, Selected: menu.selected == i})

								outer.Children(func() {
									mainBtn := ui.ButtonBase().Key(rowKey+"-pick").Label(optAccessLabel).
										Style(style.Grow(1), style.MinWidth(0), style.MinHeight(agentMentionRowHeight), style.Padding(6, 8, 6, 9), style.Gap(9), style.Align(style.Center), style.Justify(style.Start), style.Cursor(style.CursorPointer))
									mainBtn.Children(func() {
										ui.Box().Style(
											style.Width(26),
											style.Height(26),
											style.Radius(7),
											style.Align(style.Center),
											style.Justify(style.Center),
											style.Background(s.palColor(func(p palette) style.Color { return settingsGlassTint(p, 0.50, 0.34) })),
											style.NoShrink(true),
										).Children(func() {
											switch opt.stage {
											case agentMentionAgent:
												runtimeLogo(opt.agentID, 15)
											case agentMentionModel:
												if opt.modelID != "" {
													modelLogo(opt.agentID, opt.modelID, 15)
												} else {
													runtimeLogo(opt.agentID, 15)
												}
											case agentMentionEffort:
												ui.Icon(kubai.Brain()).Style(
													style.FontSize(13),
													style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
												)
											}
										})

										ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(1)).Children(func() {
											ui.Row().Style(style.Width(style.Fill), style.Gap(6), style.Align(style.Center)).Children(func() {
												ui.Text(opt.title).Style(
													style.FontSize(12.5),
													style.FontWeight(600),
													style.TextColor(func() style.Color {
														p := s.pal()
														if opt.stage == agentMentionAgent && !opt.available {
															return p.TextMuted
														}
														return p.Text
													}),
													style.SingleLine(true),
													style.Ellipsis("…"),
												)
											})
											if opt.subtitle != "" {
												ui.Text(opt.subtitle).Style(
													style.FontSize(11),
													style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
													style.SingleLine(true),
													style.Ellipsis("…"),
													style.Width(style.Fill),
												)
											}
										})

										if opt.badge != "" {
											ui.Box().Style(
												style.Padding(2, 6),
												style.Radius(5),
												style.NoShrink(true),
												style.Background(func() style.Color {
													p := s.pal()
													if opt.isDefault || opt.isCurrent {
														return p.AccentSurface
													}
													return settingsGlassTint(p, 0.50, 0.34)
												}),
											).Children(func() {
												ui.Text(opt.badge).Style(
													style.FontSize(10.5),
													style.FontWeight(540),
													style.TextColor(func() style.Color {
														p := s.pal()
														if opt.isDefault || opt.isCurrent {
															return p.Accent
														}
														return p.TextSubtle
													}),
													style.SingleLine(true),
												)
											})
										}
									}).OnClick(func() {
										_, curTrig, _ := s.resolveAgentMentionMenu(tgt)
										s.applyAgentMentionOption(tgt, curTrig, opt, false)
									})

									if opt.canDrill {
										drillLblFn := func() string {
										_ = s.rxInit().language.Get()
											if opt.stage == agentMentionModel {
												return s.tr("Select effort")
											}
											return s.tr("Select model")
										}
										drillHov := ui.NewSignal(false)
										drillBtn := ui.ButtonBase().Key(rowKey+"-drill").
											Label(func() string { return optAccessLabel + " · " + drillLblFn() }).
											Style(
												style.Height(24),
												style.Padding(0, 7),
												style.Gap(3),
												style.Radius(6),
												style.Align(style.Center),
												style.NoShrink(true),
												style.BorderWidth(1),
												style.Cursor(style.CursorPointer),
												s.palStyle(func(p palette) style.Attr {
													bg := settingsGlassTint(p, 0.48, 0.32)
													if drillHov.Get() {
														bg = p.AccentSurface
													}
													return style.Of(p.TransitionAttr, style.Background(bg), style.BorderColor(p.BorderSubtle))
												}),
											).
											OnHover(drillHov.Set)
										drillFgFn := func() style.Color {
											p := s.pal()
											if drillHov.Get() {
												return p.Accent
											}
											return p.TextMuted
										}
										drillBtn.Children(func() {
											ui.Text("Tab").Style(
												style.Font(func() string { return s.pal().CodeFont }),
												style.FontSize(10),
												style.TextColor(drillFgFn),
												style.SingleLine(true),
											)
											ui.Icon(kubai.ChevronRight()).Style(
												style.Width(11),
												style.Height(11),
												style.FontSize(11),
												style.TextColor(drillFgFn),
											)
										}).OnClick(func() {
											_, curTrig, _ := s.resolveAgentMentionMenu(tgt)
											s.applyAgentMentionOption(tgt, curTrig, opt, true)
										})
										overlay.Tooltip(drillBtn, drillLblFn, overlay.TooltipProps{})
									}
								})
							}
						})

						attachSlidingMenuHighlightReactive(
							listCol,
							tgt.keyPrefix+"-mention-hl",
							func() string { return hlMemo.Get().Key },
							func() []menuHighlightItem {
								trackDeps()
								out := make([]menuHighlightItem, len(hlItems))
								for k := range hlItems {
									out[k] = hlItems[k]
									out[k].Selected = k == menu.selected
								}
								return out
							},
							func() menuHighlightOpts {
								p := s.pal()
								return menuHighlightOpts{
									Radius:            9,
									KeyboardTriggered: hlMemo.Get().FromKeyboard,
									ReduceMotion:      s.reduceMotion(),
									Instant:           s.themeWaveActive() || p.InstantTransition,
								}
							},
							hlGlideSig,
							func(pt *ui.Painter, pr ui.Rect, _, selMix, alpha float32) {
								paintGlassRowHighlight(pt, s.palPeek(), pr, 9, selMix, alpha)
							},
						)
					})
				})

				// 3. Footer hint
				ui.Box().Style(
					style.Width(style.Fill),
					style.Height(1),
					style.Background(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
				)
				ui.Row().Style(
					style.Width(style.Fill),
					style.Padding(6, 12),
					style.Gap(10),
					style.Align(style.Center),
					style.Background(s.palColor(func(p palette) style.Color { return settingsGlassTint(p, 0.34, 0.24) })),
				).Children(func() {
					ui.Text(s.trSig("↑↓ Navigate · Enter Select · Tab Model/Effort · Esc Close")).Style(
						style.FontSize(10.5),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
						style.SingleLine(true),
					)
				})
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
func (s *desktop) composerDelegationsStrip(_ palette, keyPrefix string, dst *[]domain.AgentMention, menu *agentMentionMenuState, onChange func()) {
	if dst == nil {
		return
	}
	sig := s.delegationsSigFor(dst)
	if sig == nil {
		sig = ui.NewSignalFunc(slices.Clone(*dst), nil)
	}
	notifyChange := func() {
		s.syncDelegationsSignal(dst)
		if menu != nil {
			menu.bump()
		}
		if onChange != nil {
			onChange()
		}
	}

	ui.Show(func() bool {
		if len(sig.Get()) > 0 {
			return true
		}
		return len(*dst) > 0
	}, func() {
		ui.Row().Key(keyPrefix+"-delegations-strip").Style(style.Width(style.Fill), style.Wrap(true), style.Gap(6), style.Padding(0, 0, 2, 0)).Children(func() {
			ui.Dynamic(func() {
				items := sig.Get()
				if len(items) == 0 && len(*dst) > 0 {
					items = *dst
				}
				for idx, item := range items {
					d := item
					if d.ID == "" {
						d.ID = domain.ID()[:8]
						if idx < len(*dst) {
							(*dst)[idx].ID = d.ID
						}
					}
					chipID := delegationChipID(d)
					chipKey := fmt.Sprintf("%s-del-%s", keyPrefix, chipID)
					var openPtr *bool
					var openSig *ui.Signal[bool]
					if menu != nil {
						openPtr = menu.chipOpenPtr(chipKey)
						openSig = menu.chipOpenSig(chipKey)
						restoreOpen := true
						ui.Watch(openSig.Get, func(open, _ bool) {
							if restoreOpen {
								restoreOpen = false
								open = *openPtr
								openSig.Set(open)
							}
							*openPtr = open
							if open {
								menu.closeChipPopovers(chipKey)
							}
						})
					}
					isOpenFn := func() bool {
						if openSig != nil {
							return openSig.Get()
						}
						return false
					}

					var cfgBtn ui.Element
					chip := ui.Row().Key(chipKey).Style(
						style.Height(26),
						style.Padding(0, 4, 0, 2),
						style.Gap(3),
						style.Radius(999),
						style.Align(style.Center),
						style.BorderWidth(1),
						style.NoShrink(true),
						s.palStyle(func(p palette) style.Attr {
							if isOpenFn() {
								return style.Of(style.Background(p.AccentSurface), style.BorderColor(p.Accent.Alpha(0.55)))
							}
							return style.Of(style.Background(p.Surface), style.BorderColor(p.Accent.Alpha(0.32)))
						}),
					)
					chip.Children(func() {
						cfgBtn = ui.ButtonBase().Key(chipKey + "-cfg").
							Label(func() string {
							_ = s.rxInit().language.Get()
								return fmt.Sprintf("%s · %s", runtimeName(d.Agent), s.tr("Configure subagent"))
							}).
							Style(
								style.Height(22),
								style.Padding(0, 5, 0, 6),
								style.Gap(5),
								style.Radius(999),
								style.Align(style.Center),
								style.Cursor(style.CursorPointer),
								s.palStyle(func(p palette) style.Attr {
									if isOpenFn() {
										return style.Of(p.TransitionAttr, style.Background(p.AccentSurface))
									}
									return style.Of(p.TransitionAttr, style.Hover(style.Background(p.AccentSurface)))
								}),
							)
						cfgBtn.Children(func() {
							runtimeLogoTinted(d.Agent, 13, s.palColor(func(p palette) style.Color { return p.Text }))
							ui.Text(runtimeShortName(d.Agent)).Style(
								style.FontSize(12),
								style.FontWeight(620),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
								style.SingleLine(true),
							)
							ui.Text("·").Style(
								style.FontSize(11),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
								style.SingleLine(true),
							)
							if spec := s.formatDelegationSpecSummary(d); spec != "" {
								ui.Text(spec).Style(
									style.FontSize(11.5),
									style.FontWeight(540),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
									style.SingleLine(true),
									style.Ellipsis("…"),
									style.MaxWidth(160),
								)
							} else {
								ui.Text(s.trSig("Default model")).Style(
									style.FontSize(11),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
									style.SingleLine(true),
								)
							}
							if d.ReadOnly != nil && *d.ReadOnly {
								ui.Box().Style(
									style.Padding(1, 5),
									style.Radius(999),
									style.Background(s.palColor(func(p palette) style.Color { return p.InfoSurface })),
								).Children(func() {
									ui.Text(s.trSig("Read-only")).Style(
										style.FontSize(10),
										style.FontWeight(560),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.Info })),
										style.SingleLine(true),
									)
								})
							}
							ui.Icon(kubai.ChevronDown()).Style(
								style.FontSize(10.5),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted })),
								style.NoShrink(true),
							)
						})

						ui.Box().Style(
							style.Width(1),
							style.Height(12),
							style.Background(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
							style.NoShrink(true),
						)

						rmHov := ui.NewSignal(false)
						rm := ui.ButtonBase().Key(chipKey + "-rm").Label(s.trSig("Remove agent mention")).
							Style(
								style.Width(18),
								style.Height(18),
								style.Radius(9),
								style.Align(style.Center),
								style.Justify(style.Center),
								style.Cursor(style.CursorPointer),
								s.palStyle(func(p palette) style.Attr {
									return style.Of(p.TransitionAttr, style.Hover(style.Background(p.DangerSurface)))
								}),
							).
							OnHover(rmHov.Set)
						rm.Children(func() {
							ui.Icon(kubai.X()).Style(
								style.FontSize(10),
								style.TextColor(func() style.Color {
									p := s.pal()
									if rmHov.Get() {
										return p.Danger
									}
									return p.TextMuted
								}),
							)
						}).OnClick(func() {
							if openPtr != nil {
								*openPtr = false
							}
							if openSig != nil {
								openSig.Set(false)
							}
							if menu != nil {
								delete(menu.chipPopOpen, chipKey)
								delete(menu.chipPopOpenSig, chipKey)
							}
							if curIdx := findDelegationByID(*dst, chipID); curIdx >= 0 {
								*dst = append((*dst)[:curIdx], (*dst)[curIdx+1:]...)
								notifyChange()
							}
						})
					})

					overlay.Tooltip(cfgBtn, func() string {
						_ = s.rxInit().language.Get()
						return fmt.Sprintf(s.tr("Delegates subtask to %s subagent"), runtimeName(d.Agent))
					}, overlay.TooltipProps{})

					if openSig != nil {
						liquidPopover(chipKey+"-pop", cfgBtn, openSig, overlay.Top, s.pal, s.themeWaveActive, func() {
							curFn := func() domain.AgentMention {
								curItems := sig.Get()
								if curIdx := findDelegationByID(curItems, chipID); curIdx >= 0 {
									return curItems[curIdx]
								}
								if curIdx := findDelegationByID(*dst, chipID); curIdx >= 0 {
									return (*dst)[curIdx]
								}
								return d
							}
							curInit := ui.Untrack(curFn)
							ui.Column().Style(style.Width(304), style.Gap(6)).Children(func() {
								// Header: Agent + 3-state mode toggle (Automatic / Read-only / Writable)
								ui.Row().Style(style.Width(style.Fill), style.Padding(2, 4, 4, 4), style.Gap(6), style.Align(style.Center)).Children(func() {
									runtimeLogoTinted(curInit.Agent, 14, s.palColor(func(p palette) style.Color { return p.Text }))
									ui.Text(runtimeName(curInit.Agent)).Style(
										style.FontSize(12.5),
										style.FontWeight(620),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
										style.SingleLine(true),
										style.Grow(1),
										style.MinWidth(0),
									)

									modeChoices := []struct {
										key     string
										labelFn func() string
										val     *bool
									}{
										{"auto", s.trSig("Automatic"), nil},
										{"ro", s.trSig("Read-only"), boolPtrCopy(true)},
										{"rw", s.trSig("Writable"), boolPtrCopy(false)},
									}
									ui.Row().Style(
										style.Gap(2),
										style.Padding(2),
										style.Radius(7),
										style.BorderWidth(1),
										style.NoShrink(true),
										s.palStyle(func(p palette) style.Attr {
											return style.Of(
												style.Background(settingsGlassTint(p, 0.44, 0.30)),
												style.BorderColor(p.BorderSubtle),
											)
										}),
									).Children(func() {
										for _, mc := range modeChoices {
											modeItem := mc
											activeModeFn := func() bool {
												cur := curFn()
												return (cur.ReadOnly == nil && modeItem.val == nil) ||
													(cur.ReadOnly != nil && modeItem.val != nil && *cur.ReadOnly == *modeItem.val)
											}
											mb := ui.ButtonBase().Key(chipKey + "-mode-" + modeItem.key).Label(modeItem.labelFn).
												Style(style.Height(20), style.Padding(0, 6), style.Radius(5), style.Align(style.Center), style.Justify(style.Center), style.Cursor(style.CursorPointer))
											styleGlassOptionRow(mb, s.pal, activeModeFn)
											mb.Children(func() {
												ui.Text(modeItem.labelFn).Style(
													style.FontSize(10.5),
													style.FontWeight(500),
													style.TextColor(func() style.Color {
														p := s.pal()
														if activeModeFn() {
															return p.Accent
														}
														return p.TextMuted
													}),
													style.SingleLine(true),
												)
											}).OnClick(func() {
												if curIdx := findDelegationByID(*dst, chipID); curIdx >= 0 {
													if modeItem.val == nil {
														(*dst)[curIdx].ReadOnly = nil
													} else {
														v := *modeItem.val
														(*dst)[curIdx].ReadOnly = &v
													}
													notifyChange()
												}
											})
										}
									})
								})

								ui.Box().Style(
									style.Width(style.Fill),
									style.Height(1),
									style.Background(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
								)

								// Model selection section
								ui.Text(s.trSig("Select model")).Style(
									style.FontSize(11),
									style.FontWeight(600),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
									style.Padding(0, 4),
								)
								ui.ScrollView().Key(chipKey+"-models-scroll").Style(style.MaxHeight(168), style.Width(style.Fill), style.Padding(0, scrollbarCompactGutter, 0, 0)).ScrollbarInsets(style.Pad(2, 0, 2, 0)).Children(func() {
									pNow := s.palPeek()
									rm := s.reduceMotionPeek()
									instant := s.themeWaveActivePeek() || pNow.InstantTransition
									chipModels := s.selectableRuntimeModels(curInit.Agent)
									listCol := ui.Column().Key(chipKey+"-models-col").Style(style.Width(style.Fill), style.Gap(2))
									stagger := beginMenuStagger(listCol, chipKey+"-models", len(chipModels)+1, rm, instant)
									rowTr := menuRowReflowTransition(pNow, rm, instant)
									hoverKeySig := ui.NewSignal("")
									hlGlideSig := ui.NewSignal(false)
									var hlItems []menuHighlightItem

									listCol.Children(func() {
										defSelFn := func() bool { return strings.TrimSpace(curFn().Model) == "" }
										defKey := chipKey + "-m-default"
										defRow := ui.ButtonBase().Key(defKey).Label(s.trSig("Default model")).
											Style(
												style.Width(style.Fill),
												style.Height(30),
												style.Padding(0, 8),
												style.Gap(8),
												style.Radius(8),
												style.Align(style.Center),
												style.Justify(style.Start),
												style.BorderWidth(1),
												style.BorderColor(style.Transparent),
												style.Cursor(style.CursorPointer),
												rowTr,
												style.Dynamic(func() style.Attr {
													if defSelFn() {
														return glassOptionRowStyle(s.pal, defSelFn)
													}
													return style.Of()
												}),
											).OnHover(func(in bool) {
											if in {
												hoverKeySig.Set(defKey)
											} else if hoverKeySig.Peek() == defKey {
												hoverKeySig.Set("")
											}
										})
										paintElasticPillFallbackReactive(defRow, func() bool {
											return hoverKeySig.Get() == defKey && !defSelFn()
										}, hlGlideSig.Get, 0, func(pt *ui.Painter, pr ui.Rect, alpha float32) {
											paintGlassHoverHighlight(pt, s.palPeek(), pr, 8, alpha)
										})
										stagger.Apply(defRow, 0, 1)
										hlItems = append(hlItems, menuHighlightItem{Key: defKey, El: defRow})
										defRow.Children(func() {
											runtimeLogoTinted(curInit.Agent, 14, s.palColor(func(p palette) style.Color { return p.Text }))
											ui.Text(s.trSig("Default model")).Style(
												style.FontSize(12),
												style.FontWeight(500),
												style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
												style.SingleLine(true),
												style.Grow(1),
												style.MinWidth(0),
											)
											ui.Show(defSelFn, func() {
												ui.Icon(kubai.Check()).Style(
													style.FontSize(12),
													style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
													style.NoShrink(true),
												)
											})
										}).OnClick(func() {
											if curIdx := findDelegationByID(*dst, chipID); curIdx >= 0 {
												(*dst)[curIdx].Model = ""
												notifyChange()
											}
										})

										for i, m := range chipModels {
											info := m
											selFn := func() bool {
												cur := curFn()
												return cur.Model != "" && info.MatchesID(cur.Model)
											}
											mTitle := firstNonEmptyStr(info.Name, info.ID)
											mKey := chipKey + "-m-" + info.ID
											mRow := ui.ButtonBase().Key(mKey).Label(mTitle).
												Style(
													style.Width(style.Fill),
													style.Height(30),
													style.Padding(0, 8),
													style.Gap(8),
													style.Radius(8),
													style.Align(style.Center),
													style.Justify(style.Start),
													style.BorderWidth(1),
													style.BorderColor(style.Transparent),
													style.Cursor(style.CursorPointer),
													rowTr,
													style.Dynamic(func() style.Attr {
														if selFn() {
															return glassOptionRowStyle(s.pal, selFn)
														}
														return style.Of()
													}),
												).OnHover(func(in bool) {
												if in {
													hoverKeySig.Set(mKey)
												} else if hoverKeySig.Peek() == mKey {
													hoverKeySig.Set("")
												}
											})
											paintElasticPillFallbackReactive(mRow, func() bool {
												return hoverKeySig.Get() == mKey && !selFn()
											}, hlGlideSig.Get, 0, func(pt *ui.Painter, pr ui.Rect, alpha float32) {
												paintGlassHoverHighlight(pt, s.palPeek(), pr, 8, alpha)
											})
											stagger.Apply(mRow, i+1, 1)
											hlItems = append(hlItems, menuHighlightItem{Key: mKey, El: mRow})
											mRow.Children(func() {
												modelLogo(curInit.Agent, info.ID, 14)
												ui.Text(mTitle).Style(
													style.FontSize(12),
													style.FontWeight(500),
													style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
													style.SingleLine(true),
													style.Ellipsis("…"),
													style.Grow(1),
													style.MinWidth(0),
												)
												ui.Show(selFn, func() {
													ui.Icon(kubai.Check()).Style(
														style.FontSize(12),
														style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
														style.NoShrink(true),
													)
												})
											}).OnClick(func() {
												if curIdx := findDelegationByID(*dst, chipID); curIdx >= 0 {
													(*dst)[curIdx].Model = info.ID
													if curEff := (*dst)[curIdx].Effort; curEff != "" {
														effs := s.pickerEffortsForModel(curInit.Agent, info.ID)
														if len(effs) > 0 && !slices.Contains(effs, curEff) {
															(*dst)[curIdx].Effort = ""
														}
													}
													notifyChange()
												}
											})
										}
									})

									attachSlidingMenuHighlightReactive(
										listCol,
										chipKey+"-models-hl",
										func() string {
											k := hoverKeySig.Get()
											if k == "" {
												return ""
											}
											cur := curFn()
											if k == chipKey+"-m-default" && strings.TrimSpace(cur.Model) == "" {
												return ""
											}
											for _, m := range chipModels {
												if k == chipKey+"-m-"+m.ID && cur.Model != "" && m.MatchesID(cur.Model) {
													return ""
												}
											}
											return k
										},
										func() []menuHighlightItem { return hlItems },
										func() menuHighlightOpts {
											p := s.pal()
											return menuHighlightOpts{
												Radius:       8,
												ReduceMotion: s.reduceMotion(),
												Instant:      s.themeWaveActive() || p.InstantTransition,
											}
										},
										hlGlideSig,
										func(pt *ui.Painter, pr ui.Rect, _, _, alpha float32) {
											paintGlassHoverHighlight(pt, s.palPeek(), pr, 8, alpha)
										},
									)
								})

								// Thinking depth pills
								ui.Dynamic(func() {
									cur := curFn()
									efforts := s.pickerEffortsForModel(cur.Agent, cur.Model)
									if len(efforts) == 0 {
										for _, lvl := range domain.SupportedEfforts(cur.Agent) {
											if lvl != domain.EffortDefault {
												efforts = append(efforts, lvl)
											}
										}
									}
									if len(efforts) == 0 {
										return
									}
									ui.Box().Style(
										style.Width(style.Fill),
										style.Height(1),
										style.Background(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
									)
									ui.Text(s.trSig("Thinking depth")).Style(
										style.FontSize(11),
										style.FontWeight(600),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
										style.Padding(0, 4),
									)
									ui.Row().Style(style.Width(style.Fill), style.Wrap(true), style.Gap(4), style.Padding(0, 2)).Children(func() {
										defEffSelFn := func() bool { return curFn().Effort == domain.EffortDefault }
										defEffBtn := ui.ButtonBase().Key(chipKey + "-eff-default").Label(s.trSig("Effort default")).
											Style(style.Height(24), style.Padding(0, 8), style.Radius(6), style.Align(style.Center), style.Justify(style.Center), style.Cursor(style.CursorPointer))
										styleGlassOptionRow(defEffBtn, s.pal, defEffSelFn)
										defEffBtn.Children(func() {
											ui.Text(s.trSig("Effort default")).Style(
												style.FontSize(11),
												style.FontWeight(500),
												style.TextColor(func() style.Color {
													p := s.pal()
													if defEffSelFn() {
														return p.Accent
													}
													return p.TextMuted
												}),
												style.SingleLine(true),
											)
										}).OnClick(func() {
											if curIdx := findDelegationByID(*dst, chipID); curIdx >= 0 {
												(*dst)[curIdx].Effort = domain.EffortDefault
												notifyChange()
											}
										})

										for _, lvl := range efforts {
											eLvl := lvl
											eSelFn := func() bool { return curFn().Effort == eLvl }
											eb := ui.ButtonBase().Key(chipKey+"-eff-"+string(eLvl)).Label(string(eLvl)).
												Style(style.Height(24), style.Padding(0, 8), style.Radius(6), style.Align(style.Center), style.Justify(style.Center), style.Cursor(style.CursorPointer))
											styleGlassOptionRow(eb, s.pal, eSelFn)
											eb.Children(func() {
												ui.Text(string(eLvl)).Style(
													style.FontSize(11),
													style.FontWeight(500),
													style.TextColor(func() style.Color {
														p := s.pal()
														if eSelFn() {
															return p.Accent
														}
														return p.TextMuted
													}),
													style.SingleLine(true),
												)
											}).OnClick(func() {
												if curIdx := findDelegationByID(*dst, chipID); curIdx >= 0 {
													(*dst)[curIdx].Effort = eLvl
													notifyChange()
												}
											})
											overlay.Tooltip(eb, func() string {
											_ = s.rxInit().language.Get()
												return s.effortDescription(eLvl)
											}, overlay.TooltipProps{})
										}
									})
								})
							})
						})
					}
				}
			})
		})
	})
}

func boolPtrCopy(v bool) *bool { return &v }

// messageDelegationBadges renders compact structured subagent delegation pills inside a sent or queued user bubble.
func (s *desktop) messageDelegationBadges(_ palette, keyPrefix string, delegations []domain.AgentMention) {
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
	ui.Row().Key(keyPrefix+"-msg-delegations").Style(style.Wrap(true), style.Gap(6)).Children(func() {
		for idx, item := range seen {
			d := item
			pill := ui.Row().Key(fmt.Sprintf("%s-md-%d-%s", keyPrefix, idx, d.Agent)).
				Style(
					style.Height(22),
					style.Padding(0, 8, 0, 6),
					style.Gap(5),
					style.Radius(999),
					style.Align(style.Center),
					style.BorderWidth(1),
					style.NoShrink(true),
					s.palStyle(func(p palette) style.Attr {
						return style.Of(style.Background(p.Surface), style.BorderColor(p.Accent.Alpha(0.30)))
					}),
				)
			pill.Children(func() {
				runtimeLogoTinted(d.Agent, 12, s.palColor(func(p palette) style.Color { return p.Text }))
				ui.Text(func() string {
					_ = s.rxInit().language.Get()
					return s.formatDelegationPillLabel(d)
				}).Style(
					style.FontSize(11.5),
					style.FontWeight(580),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
					style.SingleLine(true),
					style.Ellipsis("…"),
					style.MaxWidth(240),
				)
			})
			overlay.Tooltip(pill, func() string {
				_ = s.rxInit().language.Get()
				return fmt.Sprintf(s.tr("Delegates subtask to %s subagent"), runtimeName(d.Agent))
			}, overlay.TooltipProps{})
		}
	})
}
