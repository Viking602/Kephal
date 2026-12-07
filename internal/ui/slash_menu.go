package ui

import (
	"context"
	"fmt"
	"slices"
	"strings"
	"time"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	"kephal/internal/app"
	"kephal/internal/domain"
	agent "kephal/internal/runtime"
	"kephal/internal/ui/kubai"
)

const (
	maxComposerSkills = 10
	slashRowHeight    = float32(44)
	slashListMaxH     = float32(252)
)

type slashTriggerKind uint8

const (
	slashTriggerNone slashTriggerKind = iota
	slashTriggerSlash
	slashTriggerSkill
	slashTriggerManual
)

// slashMenuState holds ephemeral UI state for one composer's command & skill menu.
type slashMenuState struct {
	manualOpen     bool
	manualTab      string // "all", "skill", "command"
	tabOverride    string // non-empty when user explicitly clicks a tab while in inline trigger mode
	query          string // filter text when opened via toolbar button
	queryFocus     bool
	refocusInput   bool
	selected       int
	dismissedDraft string
	lastFilterKey  string
	scroll         *ui.ScrollState
	rev            *ui.Signal[uint64]
	querySig       *ui.Signal[string]
}

func (m *slashMenuState) scrollState() *ui.ScrollState {
	if m.scroll == nil {
		m.scroll = ui.NewScrollState()
	}
	return m.scroll
}

func (m *slashMenuState) revSig() *ui.Signal[uint64] {
	if m.rev == nil {
		m.rev = ui.NewSignal[uint64](0)
	}
	return m.rev
}

func (m *slashMenuState) querySignal() *ui.Signal[string] {
	if m.querySig == nil {
		m.querySig = ui.NewSignal(m.query)
	}
	return m.querySig
}

func (m *slashMenuState) bump() {
	if m == nil {
		return
	}
	r := m.revSig()
	r.Set(r.Peek() + 1)
}

func (s *desktop) bumpSlashMenuTarget(tgt slashMenuTarget) {
	if tgt.menu != nil {
		tgt.menu.bump()
	}
	if !tgt.isNew && tgt.threadID != "" {
		if v := s.sessions[tgt.threadID]; v != nil {
			vrx := v.rxInit()
			vrx.slashMenuRev.Set(vrx.slashMenuRev.Peek() + 1)
		}
	}
}

func (s *desktop) skillsSigFor(dst *[]domain.SkillInvocation) *ui.Signal[[]domain.SkillInvocation] {
	rx := s.rxInit()
	if dst == &s.newSkills {
		return rx.newSkills
	}
	for _, v := range s.sessions {
		if v != nil && &v.skills == dst {
			return v.rxInit().skills
		}
	}
	return nil
}

func (s *desktop) syncSkillsSignal(dst *[]domain.SkillInvocation) {
	if dst == nil {
		return
	}
	if sig := s.skillsSigFor(dst); sig != nil {
		sig.Set(slices.Clone(*dst))
	}
}

func (s *desktop) draftSigForSlash(tgt slashMenuTarget) *ui.Signal[string] {
	rx := s.rxInit()
	if tgt.isNew || tgt.draft == &s.newDraft {
		return rx.newDraft
	}
	if tgt.threadID != "" {
		if v := s.sessions[tgt.threadID]; v != nil {
			return v.rxInit().draft
		}
	}
	return nil
}

func (s *desktop) syncSlashDraftSignal(tgt slashMenuTarget) {
	if tgt.draft == nil {
		return
	}
	if sig := s.draftSigForSlash(tgt); sig != nil {
		sig.Set(*tgt.draft)
	}
}

type slashTrigger struct {
	kind       slashTriggerKind
	query      string
	tokenStart int // byte index in draft where '/' or '$' starts (only for inline triggers)
	tokenEnd   int // byte index in draft where inline token ends
}

// detectInlineSlashTrigger inspects draft text to detect either:
//   - a leading `/query` slash command token (with no whitespace yet), or
//   - a trailing `$query` skill mention (at start or preceded by whitespace).
func detectInlineSlashTrigger(draft string) slashTrigger {
	if draft == "" {
		return slashTrigger{}
	}
	// Leading `/` command/skill trigger (only before whitespace or newline).
	if strings.HasPrefix(draft, "/") && !strings.ContainsAny(draft, " \t\r\n") {
		return slashTrigger{
			kind:       slashTriggerSlash,
			query:      draft[1:],
			tokenStart: 0,
			tokenEnd:   len(draft),
		}
	}
	// Trailing `$skill` mention trigger anywhere in the prompt.
	idx := strings.LastIndexAny(draft, " \t\r\n/\\$")
	if idx >= 0 && draft[idx] == '$' {
		validBoundary := idx == 0
		if !validBoundary {
			prev := draft[idx-1]
			validBoundary = prev == ' ' || prev == '\t' || prev == '\n' || prev == '\r' || prev == '(' || prev == '['
		}
		if validBoundary {
			return slashTrigger{
				kind:       slashTriggerSkill,
				query:      draft[idx+1:],
				tokenStart: idx,
				tokenEnd:   len(draft),
			}
		}
	}
	return slashTrigger{}
}

// commandsFor returns the discovered slash commands & skills strictly for the
// selected agent runtime (and optional project/worktree directory).
func (s *desktop) commandsFor(rt, worktree string) []domain.AgentCommand {
	rt = strings.ToLower(strings.TrimSpace(rt))
	if rt == "" {
		rt = "codex"
	}
	wt := strings.TrimSpace(worktree)
	project := s.activeExtensionsProjectPath()
	key := fmt.Sprintf("%s|%s|%s", rt, wt, project)
	if s.runtimeCommands != nil {
		if cached, ok := s.runtimeCommands[key]; ok {
			return cached
		}
	}
	probed := s.probes[rt].Commands

	// Headless / demo mode (no daemon IPC): stay strictly deterministic when tests
	// inject probed commands, otherwise scan disk directly.
	if s.writes == nil {
		var cmds []domain.AgentCommand
		if len(probed) > 0 {
			var lists [][]domain.AgentCommand
			if wt != "" {
				lists = append(lists, scanProjectCommandsOnly(rt, wt))
			}
			lists = append(lists, probed, agent.BuiltinCommandsForRuntime(rt))
			cmds = domain.MergeAgentCommands(lists...)
		} else {
			cmds = agent.DiscoverRuntimeCommands(rt, wt, nil)
		}
		if s.runtimeCommands == nil {
			s.runtimeCommands = make(map[string][]domain.AgentCommand, 8)
		}
		s.runtimeCommands[key] = cmds
		return cmds
	}

	// Live desktop mode: kick off a fast off-thread daemon scan (deduped by key)
	// and immediately return probed + built-in commands with zero UI-thread disk I/O.
	if s.ctx != nil && s.connected {
		if s.runtimeCmdFetching == nil {
			s.runtimeCmdFetching = make(map[string]context.CancelFunc, 8)
		}
		if s.runtimeCmdFailedAt != nil {
			if failedAt, failed := s.runtimeCmdFailedAt[key]; failed && time.Since(failedAt) < 5*time.Second {
				return domain.MergeAgentCommands(probed, agent.BuiltinCommandsForRuntime(rt))
			}
		}
		if s.runtimeCmdFetching[key] == nil {
			callCtx, cancel := context.WithTimeout(s.ctx, 5*time.Second)
			s.runtimeCmdFetching[key] = cancel
			gen := s.runtimeCmdProbeGen
			go func() {
				defer cancel()
				var fetched []domain.AgentCommand
				err := s.client.Call(callCtx, "runtime.commands", "", app.RuntimeCommandsParams{
					Runtime:     rt,
					Worktree:    wt,
					ProjectPath: project,
				}, &fetched)
				s.post(func() {
					if gen != s.runtimeCmdProbeGen {
						return
					}
					delete(s.runtimeCmdFetching, key)
					if err == nil {
						if s.runtimeCommands == nil {
							s.runtimeCommands = make(map[string][]domain.AgentCommand, 8)
						}
						s.runtimeCommands[key] = fetched
						delete(s.runtimeCmdFailedAt, key)
						s.bumpProbes()
					} else {
						if s.runtimeCmdFailedAt == nil {
							s.runtimeCmdFailedAt = make(map[string]time.Time, 8)
						}
						s.runtimeCmdFailedAt[key] = time.Now()
					}
				})
			}()
		}
	}
	return domain.MergeAgentCommands(probed, agent.BuiltinCommandsForRuntime(rt))
}

func scanProjectCommandsOnly(rt, wt string) []domain.AgentCommand {
	switch rt {
	case "codex":
		return domain.MergeAgentCommands(
			agent.ScanSkillsDir(wt+"/.agents/skills", "codex", "project"),
			agent.ScanSkillsDir(wt+"/.codex/skills", "codex", "project"),
			agent.ScanMarkdownCommandsDir(wt+"/.codex/prompts", "codex", "project"),
		)
	case "claude":
		return domain.MergeAgentCommands(
			agent.ScanSkillsDir(wt+"/.claude/skills", "claude", "project"),
			agent.ScanSkillsDir(wt+"/.agents/skills", "claude", "project"),
			agent.ScanMarkdownCommandsDir(wt+"/.claude/commands", "claude", "project"),
		)
	case "agy":
		return domain.MergeAgentCommands(
			agent.ScanSkillsDir(wt+"/.agents/skills", "agy", "project"),
			agent.ScanSkillsDir(wt+"/.agent/skills", "agy", "project"),
			agent.ScanMarkdownCommandsDir(wt+"/.agents/workflows", "agy", "project"),
			agent.ScanMarkdownCommandsDir(wt+"/.agent/workflows", "agy", "project"),
		)
	case "pi":
		return domain.MergeAgentCommands(
			agent.ScanSkillsDir(wt+"/.pi/skills", "pi", "project"),
			agent.ScanSkillsDir(wt+"/.agents/skills", "pi", "project"),
			agent.ScanMarkdownCommandsDir(wt+"/.pi/prompts", "pi", "project"),
		)
	case "dim":
		return domain.MergeAgentCommands(
			agent.ScanSkillsDir(wt+"/.dimcode/skills", "dim", "project"),
			agent.ScanSkillsDir(wt+"/.agents/skills", "dim", "project"),
		)
	default:
		return nil
	}
}

func filterAgentCommands(all []domain.AgentCommand, tab, query string) []domain.AgentCommand {
	q := strings.ToLower(strings.TrimSpace(strings.TrimLeft(query, "/$")))
	var prefixMatches, nameContains, descContains []domain.AgentCommand
	for _, item := range all {
		if tab == "skill" && item.Kind != domain.CommandKindSkill {
			continue
		}
		if tab == "command" && item.Kind != domain.CommandKindSlash {
			continue
		}
		if q == "" {
			prefixMatches = append(prefixMatches, item)
			continue
		}
		nameLow := strings.ToLower(item.Name)
		dispLow := strings.ToLower(item.DisplayName)
		descLow := strings.ToLower(item.Description)
		switch {
		case strings.HasPrefix(nameLow, q) || (dispLow != "" && strings.HasPrefix(dispLow, q)):
			prefixMatches = append(prefixMatches, item)
		case strings.Contains(nameLow, q) || (dispLow != "" && strings.Contains(dispLow, q)):
			nameContains = append(nameContains, item)
		case strings.Contains(descLow, q):
			descContains = append(descContains, item)
		}
	}
	out := make([]domain.AgentCommand, 0, len(prefixMatches)+len(nameContains)+len(descContains))
	out = append(out, prefixMatches...)
	out = append(out, nameContains...)
	out = append(out, descContains...)
	return out
}

func countCommandsAndSkills(all []domain.AgentCommand) (skills, commands int) {
	for _, item := range all {
		if item.Kind == domain.CommandKindSkill {
			skills++
		} else {
			commands++
		}
	}
	return skills, commands
}

// reconcileSkillsForRuntime drops any attached skill chips that do not belong
// to the newly selected agent runtime and updates paths for shared skills.
func (s *desktop) reconcileSkillsForRuntime(skills *[]domain.SkillInvocation, rt, worktree string) {
	if skills == nil || len(*skills) == 0 {
		return
	}
	catalog := s.commandsFor(rt, worktree)
	byName := make(map[string]domain.AgentCommand, len(catalog))
	for _, item := range catalog {
		if item.Kind == domain.CommandKindSkill {
			byName[strings.ToLower(item.Name)] = item
		}
	}
	kept := (*skills)[:0]
	for _, sk := range *skills {
		if matched, ok := byName[strings.ToLower(sk.Name)]; ok {
			kept = append(kept, domain.SkillInvocation{Name: matched.Name, Path: matched.Path})
		}
	}
	if len(kept) == 0 {
		*skills = nil
	} else {
		*skills = kept
	}
	s.syncSkillsSignal(skills)
}

func (s *desktop) addComposerSkill(dst *[]domain.SkillInvocation, cmd domain.AgentCommand) {
	if dst == nil {
		return
	}
	name := strings.TrimLeft(strings.TrimSpace(cmd.Name), "/$")
	if name == "" {
		return
	}
	for _, existing := range *dst {
		if strings.EqualFold(existing.Name, name) {
			return
		}
	}
	if len(*dst) >= maxComposerSkills {
		s.pushWarningToast(s.tr("Too many skills (max 10)"))
		return
	}
	*dst = append(*dst, domain.SkillInvocation{
		Name: name,
		Path: strings.TrimSpace(cmd.Path),
	})
	s.syncSkillsSignal(dst)
}

type slashMenuTarget struct {
	keyPrefix string
	isNew     bool
	threadID  string
	runtimeID string
	worktree  string
	draft     *string
	skills    *[]domain.SkillInvocation
	menu      *slashMenuState
	onDraft   func()
	onSend    func()
}

func (s *desktop) resolveSlashMenu(tgt slashMenuTarget) (open bool, trig slashTrigger, activeTab string, all []domain.AgentCommand, filtered []domain.AgentCommand) {
	if tgt.menu == nil || tgt.draft == nil {
		return false, slashTrigger{}, "all", nil, nil
	}
	menu := tgt.menu
	draft := *tgt.draft
	if menu.dismissedDraft != "" && draft != menu.dismissedDraft {
		menu.dismissedDraft = ""
	}
	inline := detectInlineSlashTrigger(draft)
	if menu.manualOpen {
		open = true
		trig = slashTrigger{kind: slashTriggerManual, query: menu.query}
		activeTab = menu.manualTab
		if activeTab == "" {
			activeTab = "all"
		}
	} else if inline.kind != slashTriggerNone && draft != menu.dismissedDraft {
		open = true
		trig = inline
		if menu.tabOverride != "" {
			activeTab = menu.tabOverride
		} else if inline.kind == slashTriggerSkill {
			activeTab = "skill"
		} else {
			activeTab = "all"
		}
	} else {
		menu.tabOverride = ""
		return false, slashTrigger{}, "all", nil, nil
	}

	all = s.commandsFor(tgt.runtimeID, tgt.worktree)
	filtered = filterAgentCommands(all, activeTab, trig.query)
	filterKey := fmt.Sprintf("%s|%s|%s|%d", tgt.runtimeID, activeTab, strings.ToLower(trig.query), len(filtered))
	if filterKey != menu.lastFilterKey {
		menu.lastFilterKey = filterKey
		menu.selected = 0
	}
	if menu.selected >= len(filtered) {
		menu.selected = max(0, len(filtered)-1)
	}
	if menu.selected < 0 {
		menu.selected = 0
	}
	return open, trig, activeTab, all, filtered
}

func scrollSlashSelectionIntoView(menu *slashMenuState, idx int) {
	if menu == nil || idx < 0 {
		return
	}
	st := menu.scrollState()
	curY := st.Y()
	top := float32(idx) * (slashRowHeight + 2)
	bottom := top + slashRowHeight
	if top < curY {
		st.ScrollTo(0, top)
	} else if bottom > curY+slashListMaxH {
		st.ScrollTo(0, bottom-slashListMaxH)
	}
}

func (s *desktop) handleComposerSlashKey(key ui.TextKey, tgt slashMenuTarget) bool {
	if tgt.menu == nil || tgt.draft == nil {
		return false
	}
	open, trig, _, _, filtered := s.resolveSlashMenu(tgt)
	if !open {
		return false
	}
	menu := tgt.menu
	switch key.Key {
	case ui.KeyEscape:
		menu.manualOpen = false
		menu.query = ""
		menu.querySignal().Set("")
		menu.tabOverride = ""
		if trig.kind == slashTriggerSlash || trig.kind == slashTriggerSkill {
			menu.dismissedDraft = *tgt.draft
		}
		s.bumpSlashMenuTarget(tgt)
		return true
	case ui.KeyDown:
		if len(filtered) == 0 {
			return false
		}
		menu.selected = (menu.selected + 1) % len(filtered)
		scrollSlashSelectionIntoView(menu, menu.selected)
		s.bumpSlashMenuTarget(tgt)
		return true
	case ui.KeyUp:
		if len(filtered) == 0 {
			return false
		}
		menu.selected = (menu.selected - 1 + len(filtered)) % len(filtered)
		scrollSlashSelectionIntoView(menu, menu.selected)
		s.bumpSlashMenuTarget(tgt)
		return true
	case ui.KeyTab:
		if len(filtered) == 0 {
			return false
		}
		s.applySlashMenuItem(tgt, trig, filtered[menu.selected], true)
		return true
	case ui.KeyEnter:
		if key.Mods != 0 || len(filtered) == 0 {
			return false
		}
		s.applySlashMenuItem(tgt, trig, filtered[menu.selected], false)
		return true
	}
	return false
}

func stripInlineTriggerToken(draft string, trig slashTrigger) string {
	if trig.kind != slashTriggerSlash && trig.kind != slashTriggerSkill {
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
	return strings.TrimRight(combined, " \t")
}

func (s *desktop) applySlashMenuItem(tgt slashMenuTarget, trig slashTrigger, item domain.AgentCommand, insertOnly bool) {
	if tgt.menu == nil || tgt.draft == nil {
		return
	}
	menu := tgt.menu
	menu.manualOpen = false
	menu.query = ""
	menu.querySignal().Set("")
	menu.tabOverride = ""
	menu.selected = 0

	// 1. Proactively invoked Skill: attach as a skill chip & clean up trigger token.
	if item.Kind == domain.CommandKindSkill {
		s.addComposerSkill(tgt.skills, item)
		*tgt.draft = stripInlineTriggerToken(*tgt.draft, trig)
		menu.dismissedDraft = *tgt.draft
		menu.refocusInput = true
		s.syncSlashDraftSignal(tgt)
		s.bumpSlashMenuTarget(tgt)
		if tgt.onDraft != nil {
			tgt.onDraft()
		}
		return
	}

	// 2. Host workbench UI command (/new, /clear, /model, /diff, /settings, /effort, /fast, ...).
	if item.HostAction != "" {
		if insertOnly && item.ArgumentHint != "" {
			*tgt.draft = "/" + item.Name + " "
			menu.dismissedDraft = *tgt.draft
			menu.refocusInput = true
			s.syncSlashDraftSignal(tgt)
			s.bumpSlashMenuTarget(tgt)
			if tgt.onDraft != nil {
				tgt.onDraft()
			}
			return
		}
		*tgt.draft = stripInlineTriggerToken(*tgt.draft, trig)
		menu.dismissedDraft = *tgt.draft
		s.syncSlashDraftSignal(tgt)
		s.bumpSlashMenuTarget(tgt)
		if tgt.onDraft != nil {
			tgt.onDraft()
		}
		s.executeHostAction(tgt, item.HostAction, "")
		return
	}

	// 3. CLI slash command (built-in, user custom .md, or plugin command).
	needsArgs := shouldInsertBeforeSending(item)
	if insertOnly || needsArgs {
		*tgt.draft = "/" + item.Name + " "
		menu.dismissedDraft = *tgt.draft
		menu.refocusInput = true
		s.syncSlashDraftSignal(tgt)
		s.bumpSlashMenuTarget(tgt)
		if tgt.onDraft != nil {
			tgt.onDraft()
		}
		return
	}
	*tgt.draft = "/" + item.Name
	menu.dismissedDraft = *tgt.draft
	s.syncSlashDraftSignal(tgt)
	s.bumpSlashMenuTarget(tgt)
	if tgt.onDraft != nil {
		tgt.onDraft()
	}
	if tgt.onSend != nil {
		tgt.onSend()
	}
}

func shouldInsertBeforeSending(item domain.AgentCommand) bool {
	hint := strings.TrimSpace(item.ArgumentHint)
	if hint == "" {
		return false
	}
	// Commands like /compact can be executed immediately with zero args even though
	// Claude documents an optional `[instructions]` hint.
	switch strings.ToLower(strings.TrimSpace(item.Name)) {
	case "compact", "init", "usage", "recap", "security-review", "reload-skills":
		return false
	}
	return true
}

// tryExecuteHostSlashCommand checks whether a directly-submitted `/command [arg]`
// matches a host UI command belonging to the currently selected agent.
func (s *desktop) tryExecuteHostSlashCommand(tgt slashMenuTarget) bool {
	if tgt.draft == nil {
		return false
	}
	raw := strings.TrimSpace(*tgt.draft)
	if !strings.HasPrefix(raw, "/") || strings.ContainsAny(raw, "\r\n") {
		return false
	}
	if tgt.skills != nil && len(*tgt.skills) > 0 {
		return false
	}
	parts := strings.SplitN(raw[1:], " ", 2)
	cmdName := strings.TrimSpace(parts[0])
	if cmdName == "" {
		return false
	}
	arg := ""
	if len(parts) == 2 {
		arg = strings.TrimSpace(parts[1])
	}
	for _, item := range s.commandsFor(tgt.runtimeID, tgt.worktree) {
		if item.HostAction != "" && strings.EqualFold(item.Name, cmdName) {
			*tgt.draft = ""
			if tgt.menu != nil {
				tgt.menu.manualOpen = false
				tgt.menu.dismissedDraft = ""
			}
			s.syncSlashDraftSignal(tgt)
			s.bumpSlashMenuTarget(tgt)
			if tgt.onDraft != nil {
				tgt.onDraft()
			}
			s.executeHostAction(tgt, item.HostAction, arg)
			return true
		}
	}
	return false
}

func (s *desktop) executeHostAction(tgt slashMenuTarget, action, arg string) {
	if strings.HasPrefix(action, "plugin:") {
		rest := strings.TrimPrefix(action, "plugin:")
		parts := strings.SplitN(rest, ":", 2)
		if len(parts) == 2 && strings.TrimSpace(parts[0]) != "" && strings.TrimSpace(parts[1]) != "" {
			pluginID, cmdName := strings.TrimSpace(parts[0]), strings.TrimSpace(parts[1])
			var threadTitle string
			if !tgt.isNew && tgt.threadID != "" {
				if th, ok := s.thread(tgt.threadID); ok {
					threadTitle = th.Title
				}
			}
			s.invokeScriptPlugin(app.InvokePluginParams{
				PluginID:    pluginID,
				Command:     cmdName,
				Arg:         arg,
				Worktree:    tgt.worktree,
				ProjectPath: s.activeExtensionsProjectPath(),
				ThreadID:    tgt.threadID,
				ThreadTitle: threadTitle,
				Runtime:     tgt.runtimeID,
			}, func(res domain.PluginInvokeResult, _ error) {
				if !res.OK {
					return
				}
				if res.InsertText != "" && tgt.draft != nil {
					*tgt.draft = res.InsertText
					s.syncSlashDraftSignal(tgt)
					if tgt.onDraft != nil {
						tgt.onDraft()
					}
					return
				}
				if res.Prompt != "" && tgt.draft != nil {
					*tgt.draft = res.Prompt
					s.syncSlashDraftSignal(tgt)
					if tgt.onDraft != nil {
						tgt.onDraft()
					}
					return
				}
				if res.Toast == "" {
					if res.Text != "" {
						s.pushSaveToast(res.Text)
					} else if res.ValueJSON != "" && res.ValueJSON != "null" && res.ValueJSON != "{}" {
						s.pushSaveToast(res.ValueJSON)
					}
				}
			})
		}
		return
	}
	switch action {
	case "new":
		s.openNew()
	case "model":
		if tgt.isNew {
			s.setNewEffortPopOpen(false)
			s.setNewModelPopOpen(true)
		} else {
			s.setEffortPopOpen(false)
			s.setModelPopOpen(true)
		}
	case "diff":
		if tgt.isNew {
			s.pushWarningToast(s.tr("Open an active session to inspect file diffs."))
		} else {
			s.setShowWorkspace(true)
			s.setPage(1)
			s.refreshPanel()
		}
	case "settings":
		s.openSettings(0, "")
	case "effort":
		lvl := domain.NormalizeEffortLevel(domain.EffortLevel(arg))
		if arg != "" && lvl != domain.EffortDefault {
			if tgt.isNew {
				s.newEffort = lvl
				s.rxInit().newEffort.Set(lvl)
			} else if tgt.threadID != "" {
				s.updateThreadConfig(tgt.threadID, nil, nil, &lvl, nil, nil)
			}
			s.pushSaveToast(fmt.Sprintf(s.tr("Thinking effort set to %s"), string(lvl)))
			return
		}
		if tgt.isNew {
			s.setNewEffortPopOpen(false)
			s.setNewModelPopOpen(true)
		} else {
			s.setEffortPopOpen(false)
			s.setModelPopOpen(true)
		}
	case "speed:fast", "speed:ultrafast", "speed:standard":
		rawTier := strings.TrimPrefix(action, "speed:")
		tier := domain.NormalizeServiceTier(domain.ServiceTier(rawTier))
		if tgt.isNew {
			s.newServiceTier = tier
			s.rxInit().newServiceTier.Set(tier)
		} else if tgt.threadID != "" {
			s.updateThreadConfig(tgt.threadID, nil, nil, nil, nil, &tier)
		}
		label := "Standard"
		switch tier {
		case domain.TierFast:
			label = "Fast"
		case domain.TierUltrafast:
			label = "Ultrafast"
		}
		if tgt.runtimeID == "codex" {
			s.pushSaveToast(fmt.Sprintf(s.tr("Codex speed set to %s"), label))
		} else {
			s.pushSaveToast(fmt.Sprintf(s.tr("Speed set to %s"), label))
		}
	}
}

// composerCommandToolbarButtons renders the compact `/` (Commands & Skills) and
// `✨` (Skills) trigger buttons right beside the attachment button.
func (s *desktop) composerCommandToolbarButtons(_ palette, tgt slashMenuTarget, size float32) {
	if tgt.menu == nil {
		return
	}
	menu := tgt.menu
	skillsSig := s.skillsSigFor(tgt.skills)
	slashActiveFn := func() bool {
		_ = menu.revSig().Get()
		if !tgt.isNew && tgt.threadID != "" {
			if v := s.sessions[tgt.threadID]; v != nil {
				_ = v.rxInit().slashMenuRev.Get()
			}
		}
		return menu.manualOpen && menu.manualTab != "skill"
	}
	skillActiveFn := func() bool {
		_ = menu.revSig().Get()
		if !tgt.isNew && tgt.threadID != "" {
			if v := s.sessions[tgt.threadID]; v != nil {
				_ = v.rxInit().slashMenuRev.Get()
			}
		}
		return menu.manualOpen && menu.manualTab == "skill"
	}
	skillCountFn := func() int {
		if skillsSig != nil {
			return len(skillsSig.Get())
		}
		if tgt.skills != nil {
			return len(*tgt.skills)
		}
		return 0
	}

	slashBtn := ui.ButtonBase().Key(tgt.keyPrefix + "-slash-btn").Label(s.trSig("Commands and skills")).
		Style(
			style.Width(size),
			style.Height(size),
			style.Radius(7),
			style.Align(style.Center),
			style.Justify(style.Center),
			style.NoShrink(true),
			style.Cursor(style.CursorPointer),
			s.palStyle(func(p palette) style.Attr {
				if slashActiveFn() {
					return style.Of(p.TransitionAttr, style.Background(p.AccentSurface), style.BorderWidth(1), style.BorderColor(p.Accent.Alpha(0.32)))
				}
				return style.Of(p.TransitionAttr, style.Hover(style.Background(p.SurfaceHover)))
			}),
		)
	slashBtn.Children(func() {
		ui.Icon(kubai.Slash()).Style(
			style.FontSize(13.5),
			style.TextColor(func() style.Color {
				p := s.pal()
				if slashActiveFn() {
					return p.Accent
				}
				return p.IconMuted
			}),
		)
	}).OnClick(func() {
		if menu.manualOpen && menu.manualTab != "skill" {
			menu.manualOpen = false
			menu.query = ""
			menu.querySignal().Set("")
		} else {
			menu.manualOpen = true
			menu.manualTab = "all"
			menu.query = ""
			menu.querySignal().Set("")
			menu.queryFocus = true
			menu.selected = 0
			menu.scrollState().ScrollTo(0, 0)
		}
		s.bumpSlashMenuTarget(tgt)
	})
	overlay.Tooltip(slashBtn, func() string {
		_ = s.rxInit().language.Get()
		return fmt.Sprintf(s.tr("%s commands & skills (/)"), runtimeName(tgt.runtimeID))
	}, overlay.TooltipProps{})

	skillBtn := ui.ButtonBase().Key(tgt.keyPrefix + "-skill-btn").Label(s.trSig("Invoke skill")).
		Style(
			style.Height(size),
			style.Radius(7),
			style.Align(style.Center),
			style.Justify(style.Center),
			style.NoShrink(true),
			style.Cursor(style.CursorPointer),
			s.palStyle(func(p palette) style.Attr {
				cnt := skillCountFn()
				active := skillActiveFn() || cnt > 0
				attrs := []style.Attr{p.TransitionAttr}
				if cnt > 0 {
					attrs = append(attrs, style.Padding(0, 7), style.Gap(4))
				} else {
					attrs = append(attrs, style.Width(size))
				}
				if active {
					attrs = append(attrs, style.Background(p.AccentSurface), style.BorderWidth(1), style.BorderColor(p.Accent.Alpha(0.32)))
				} else {
					attrs = append(attrs, style.Hover(style.Background(p.SurfaceHover)))
				}
				return style.Of(attrs...)
			}),
		)
	skillBtn.Children(func() {
		ui.Icon(kubai.Sparkles()).Style(
			style.FontSize(13.5),
			style.TextColor(func() style.Color {
				p := s.pal()
				if skillActiveFn() || skillCountFn() > 0 {
					return p.Accent
				}
				return p.IconMuted
			}),
			style.NoShrink(true),
		)
		ui.Show(func() bool { return skillCountFn() > 0 }, func() {
			ui.Text(func() string {
				return fmt.Sprintf("%d", skillCountFn())
			}).Style(
				style.FontSize(11),
				style.FontWeight(620),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
				style.SingleLine(true),
			)
		})
	}).OnClick(func() {
		if menu.manualOpen && menu.manualTab == "skill" {
			menu.manualOpen = false
			menu.query = ""
			menu.querySignal().Set("")
		} else {
			menu.manualOpen = true
			menu.manualTab = "skill"
			menu.query = ""
			menu.querySignal().Set("")
			menu.queryFocus = true
			menu.selected = 0
			menu.scrollState().ScrollTo(0, 0)
		}
		s.bumpSlashMenuTarget(tgt)
	})
	overlay.Tooltip(skillBtn, func() string {
		_ = s.rxInit().language.Get()
		return fmt.Sprintf(s.tr("Invoke %s skills ($)"), runtimeName(tgt.runtimeID))
	}, overlay.TooltipProps{})
}

// composerSkillsStrip renders removable `✨ skill-name` chips inside the composer card.
func (s *desktop) composerSkillsStrip(_ palette, keyPrefix string, dst *[]domain.SkillInvocation) {
	if dst == nil {
		return
	}
	sig := s.skillsSigFor(dst)
	if sig == nil {
		sig = ui.NewSignalFunc(slices.Clone(*dst), nil)
	}
	ui.Show(func() bool { return len(sig.Get()) > 0 }, func() {
		ui.Row().Key(keyPrefix+"-skills-strip").Style(style.Width(style.Fill), style.Wrap(true), style.Gap(6), style.Padding(0, 0, 2, 0)).Children(func() {
			ui.Dynamic(func() {
				items := sig.Get()
				for idx, item := range items {
					i := idx
					sk := item
					chipKey := fmt.Sprintf("%s-skill-%d-%s", keyPrefix, i, sk.Name)
					chip := ui.Row().Key(chipKey).Style(
						style.Height(24),
						style.Padding(0, 5, 0, 8),
						style.Gap(5),
						style.Radius(999),
						style.Align(style.Center),
						style.BorderWidth(1),
						style.NoShrink(true),
						s.palStyle(func(p palette) style.Attr {
							return style.Of(style.Background(p.AccentSurface), style.BorderColor(p.Accent.Alpha(0.28)))
						}),
					)
					chip.Children(func() {
						ui.Icon(kubai.Sparkles()).Style(
							style.FontSize(11.5),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
							style.NoShrink(true),
						)
						ui.Text(sk.Name).Style(
							style.FontSize(12),
							style.FontWeight(560),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
							style.SingleLine(true),
							style.Ellipsis("…"),
							style.MaxWidth(180),
						)
						rm := ui.ButtonBase().Key(chipKey + "-rm").Label(s.trSig("Remove skill")).
							Style(
								style.Width(16),
								style.Height(16),
								style.Radius(8),
								style.Align(style.Center),
								style.Justify(style.Center),
								style.Cursor(style.CursorPointer),
								s.palStyle(func(p palette) style.Attr {
									return style.Of(p.TransitionAttr, style.Hover(style.Background(p.Accent.Alpha(0.18))))
								}),
							)
						rm.Children(func() {
							ui.Icon(kubai.X()).Style(
								style.FontSize(10),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
							)
						}).OnClick(func() {
							if i >= 0 && i < len(*dst) {
								*dst = append((*dst)[:i], (*dst)[i+1:]...)
								s.syncSkillsSignal(dst)
							}
						})
					})
					tip := sk.Name
					if sk.Path != "" {
						tip += "\n" + sk.Path
					}
					overlay.Tooltip(chip, tip, overlay.TooltipProps{})
				}
			})
		})
	})
}

// messageSkillBadges renders crisp `✨ skill-name` badges inside a sent user message bubble.
func (s *desktop) messageSkillBadges(_ palette, keyPrefix string, skills []domain.SkillInvocation) {
	if len(skills) == 0 {
		return
	}
	ui.Row().Key(keyPrefix+"-msg-skills").Style(style.Wrap(true), style.Gap(6)).Children(func() {
		for idx, sk := range skills {
			sk := sk
			pill := ui.Row().Key(fmt.Sprintf("%s-ms-%d-%s", keyPrefix, idx, sk.Name)).
				Style(
					style.Height(22),
					style.Padding(0, 8),
					style.Gap(4),
					style.Radius(999),
					style.Align(style.Center),
					style.BorderWidth(1),
					style.NoShrink(true),
					s.palStyle(func(p palette) style.Attr {
						return style.Of(style.Background(p.AccentSurface), style.BorderColor(p.Accent.Alpha(0.28)))
					}),
				)
			pill.Children(func() {
				ui.Icon(kubai.Sparkles()).Style(
					style.FontSize(11),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
					style.NoShrink(true),
				)
				ui.Text(sk.Name).Style(
					style.FontSize(11.5),
					style.FontWeight(560),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
					style.SingleLine(true),
				)
			})
			if sk.Path != "" {
				overlay.Tooltip(pill, sk.Path, overlay.TooltipProps{})
			}
		}
	})
}

// composerSlashMenu renders the floating per-agent Command & Skill popover
// anchored cleanly directly above the composer card without stealing focus.
func (s *desktop) composerSlashMenu(_ palette, anchor ui.Element, tgt slashMenuTarget) {
	if tgt.menu == nil || tgt.draft == nil {
		return
	}
	menu := tgt.menu
	draftSig := s.draftSigForSlash(tgt)
	skillsSig := s.skillsSigFor(tgt.skills)

	trackDeps := func() {
		_ = menu.revSig().Get()
		_ = menu.querySignal().Get()
		_ = s.rxInit().probesRev.Get()
		if draftSig != nil {
			_ = draftSig.Get()
		}
		if !tgt.isNew && tgt.threadID != "" {
			if v := s.sessions[tgt.threadID]; v != nil {
				_ = v.rxInit().slashMenuRev.Get()
			}
		}
	}

	isOpenFn := func() bool {
		trackDeps()
		open, _, _, _, _ := s.resolveSlashMenu(tgt)
		return open
	}

	ui.Show(isOpenFn, func() {
		ui.AttachTo(anchor, ui.Placement{Side: ui.SideTop, Align: style.Start, Offset: 8}, func(panel ui.Element) {
			panel.Key(tgt.keyPrefix+"-slash-menu").Style(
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
				_, curTrig, _, _, _ := s.resolveSlashMenu(tgt)
				menu.manualOpen = false
				menu.query = ""
				menu.querySignal().Set("")
				menu.tabOverride = ""
				if curTrig.kind == slashTriggerSlash || curTrig.kind == slashTriggerSkill {
					menu.dismissedDraft = *tgt.draft
				}
				s.bumpSlashMenuTarget(tgt)
			})

			activeTabFn := func() string {
				trackDeps()
				_, _, activeTab, _, _ := s.resolveSlashMenu(tgt)
				return activeTab
			}
			tabOrderFn := func() int {
				switch activeTabFn() {
				case "skill":
					return 1
				case "command":
					return 2
				default:
					return 0
				}
			}

			panel.Children(func() {
				// 1. Header: Active agent brand + live counts + All / Skills / Commands tabs
				ui.Row().Style(style.Width(style.Fill), style.Padding(9, 11, 8, 12), style.Gap(8), style.Align(style.Center)).Children(func() {
					runtimeLogo(tgt.runtimeID, 15)
					ui.Text(runtimeName(tgt.runtimeID)).Style(
						style.FontSize(12.5),
						style.FontWeight(620),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
						style.SingleLine(true),
					)
					ui.Text(func() string {
						trackDeps()
						_ = s.rxInit().language.Get()
						_, _, _, all, _ := s.resolveSlashMenu(tgt)
						skCnt, cmdCnt := countCommandsAndSkills(all)
						return fmt.Sprintf(s.tr("%d skills · %d commands"), skCnt, cmdCnt)
					}).Style(
						style.FontSize(11),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
						style.SingleLine(true),
					)
					ui.Spacer()

					tabs := []struct {
						id      string
						labelFn func() string
					}{
						{"all", s.trSig("All")},
						{"skill", s.trSig("Skills")},
						{"command", func() string {
							_ = s.rxInit().language.Get()
							if s.prefs.Language == "en" {
								return "Commands"
							}
							return "命令"
						}},
					}
					tabTrack := ui.Row().Key(tgt.keyPrefix+"-slash-tab-track").Style(
						style.Gap(2),
						style.Padding(2),
						style.Radius(8),
						style.BorderWidth(1),
						style.NoShrink(true),
						s.palStyle(func(p palette) style.Attr {
							return style.Of(
								style.Background(settingsGlassTint(p, 0.44, 0.30)),
								style.BorderColor(settingsGlassCardBorder(p)),
							)
						}),
					)
					var tabItems []elasticPillItem
					tabGlide := ui.NewSignal(false)
					paintSlashPill := func(pt *ui.Painter, pr ui.Rect, alpha float32) {
						if pr.W <= 0.5 || pr.H <= 0.5 || alpha <= 0.01 {
							return
						}
						p := s.palPeek()
						rad := min(float32(6), min(pr.W, pr.H)*0.5)
						if !glassIsSolid(p.GlassLevel) && !p.Dark {
							pt.Shadow(pr, rad, 0, 1, 5, 0, scaleColorAlpha(p.PrimaryFill.Alpha(0.10), alpha))
						}
						pt.Fill(pr, scaleColorAlpha(settingsGlassActivePillBg(p), alpha), rad)
						pt.Border(pr, scaleColorAlpha(p.Accent.Alpha(0.32), alpha), 1, rad)
					}
					tabTrack.Children(func() {
						for _, tb := range tabs {
							tab := tb
							selFn := func() bool { return activeTabFn() == tab.id }
							b := ui.ButtonBase().Key(tgt.keyPrefix + "-slash-tab-" + tab.id).Label(tab.labelFn).
								Style(
									style.Height(22),
									style.Padding(0, 8),
									style.Radius(6),
									style.Align(style.Center),
									style.Justify(style.Center),
									style.BorderWidth(1),
									style.BorderColor(style.Transparent),
									style.Cursor(style.CursorPointer),
									s.palStyle(func(p palette) style.Attr {
										if selFn() {
											return p.TransitionAttr
										}
										return style.Of(p.TransitionAttr, glassOptionRowStyle(s.pal, selFn))
									}),
								)
							tabItems = append(tabItems, elasticPillItem{Key: tab.id, El: b})
							paintElasticPillFallbackReactive(b, selFn, tabGlide.Get, 0, paintSlashPill)
							b.Children(func() {
								ui.Text(tab.labelFn).Style(
									style.FontSize(11),
									style.FontWeight(500),
									style.TextColor(func() style.Color {
										p := s.pal()
										if selFn() {
											return p.Accent
										}
										return p.TextMuted
									}),
									style.SingleLine(true),
								)
							}).OnClick(func() {
								if menu.manualOpen {
									menu.manualTab = tab.id
								} else {
									menu.tabOverride = tab.id
								}
								menu.selected = 0
								menu.scrollState().ScrollTo(0, 0)
								s.bumpSlashMenuTarget(tgt)
							})
						}
					})
					attachElasticPillReactive(tabTrack, tgt.keyPrefix+"-slash-tab", activeTabFn, tabItems, func() elasticPillOpts {
						p := s.pal()
						return elasticPillOpts{
							Axis:            elasticPillHorizontal,
							MaxCrossSqueeze: 0.15,
							ReduceMotion:    s.reduceMotion(),
							Instant:         p.InstantTransition || s.themeWaveActive(),
						}
					}, tabGlide, paintSlashPill)
				})
				ui.Box().Style(
					style.Width(style.Fill),
					style.Height(1),
					style.Background(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
				)

				// 2. Search input when opened via toolbar button (`/` or `✨`)
				ui.Show(func() bool {
					trackDeps()
					return menu.manualOpen
				}, func() {
					ui.Box().Style(style.Width(style.Fill), style.Padding(8, 10, 4, 10)).Children(func() {
						inFocus := ui.NewSignal(false)
						searchBox := ui.Row().Key(tgt.keyPrefix+"-slash-search-box").Style(
							style.Width(style.Fill),
							style.Height(30),
							style.Padding(0, 9),
							style.Gap(7),
							style.Radius(8),
							style.Align(style.Center),
							style.BorderWidth(1),
							s.palStyle(func(p palette) style.Attr {
								bd := settingsGlassCardBorder(p)
								if inFocus.Get() {
									bd = p.Accent.Alpha(0.55)
								}
								return style.Of(
									p.TransitionAttr,
									style.Background(settingsGlassTint(p, 0.56, 0.36)),
									style.BorderColor(bd),
								)
							}),
						)
						searchBox.Children(func() {
							ui.Icon(kubai.Search()).Style(
								style.FontSize(12.5),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted })),
								style.NoShrink(true),
							)
							phFn := func() string {
								_ = s.rxInit().language.Get()
								if activeTabFn() == "skill" {
									return s.tr("Filter skills…")
								}
								return s.tr("Filter commands or skills…")
							}
							qSig := menu.querySignal()
							in := glassTextInput(s.pal, qSig).
								Placeholder(phFn).
								OnTextKey(func(tk ui.TextKey) bool {
									menu.query = tk.Text()
									_, curTrig, _, _, curFiltered := s.resolveSlashMenu(tgt)
									switch tk.Key {
									case ui.KeyEscape:
										menu.manualOpen = false
										menu.query = ""
										qSig.Set("")
										menu.refocusInput = true
										s.bumpSlashMenuTarget(tgt)
										return true
									case ui.KeyDown:
										if len(curFiltered) == 0 {
											return true
										}
										menu.selected = (menu.selected + 1) % len(curFiltered)
										scrollSlashSelectionIntoView(menu, menu.selected)
										s.bumpSlashMenuTarget(tgt)
										return true
									case ui.KeyUp:
										if len(curFiltered) == 0 {
											return true
										}
										menu.selected = (menu.selected - 1 + len(curFiltered)) % len(curFiltered)
										scrollSlashSelectionIntoView(menu, menu.selected)
										s.bumpSlashMenuTarget(tgt)
										return true
									case ui.KeyTab:
										if len(curFiltered) > 0 {
											s.applySlashMenuItem(tgt, curTrig, curFiltered[menu.selected], true)
										}
										return true
									case ui.KeyEnter:
										if len(curFiltered) > 0 {
											s.applySlashMenuItem(tgt, curTrig, curFiltered[menu.selected], false)
										}
										return true
									}
									return false
								})
							in.Key(tgt.keyPrefix + "-slash-search-input").
								Label(phFn).
								OnFocus(inFocus.Set).
								OnChange(func() {
									menu.query = qSig.Peek()
									s.bumpSlashMenuTarget(tgt)
								}).
								FocusRing(false).
								AutoFocus().
								Style(
									style.PlaceholderColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
									style.Grow(1),
									style.MinWidth(0),
									style.FontSize(12),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
								)
						})
					})
				})

				// 3. Scrollable list of commands & skills
				listHost := ui.Column().Key(tgt.keyPrefix+"-slash-list-host").Style(style.Width(style.Fill), style.Overflow(style.Clip))
				listHost.Children(func() {
					listStage := ui.Column().Key(tgt.keyPrefix + "-slash-list-stage").Style(style.Width(style.Fill))
					s.applyTabContentReveal(listStage, "slash-tab-reveal-"+tgt.keyPrefix, activeTabFn, tabOrderFn, 170*time.Millisecond, 10, true, s.reduceMotion)
					listStage.Children(func() {
						const maxDisplay = 64
						listKeyFn := func() string {
							trackDeps()
							if skillsSig != nil {
								_ = skillsSig.Get()
							}
							_, trig, activeTab, _, filtered := s.resolveSlashMenu(tgt)
							return fmt.Sprintf("%s|%s|%s|%d", tgt.runtimeID, activeTab, strings.ToLower(trig.query), len(filtered))
						}
						ui.Watch(listKeyFn, func(cur, prev string) {
							if prev != "" && cur != prev {
								menu.scrollState().ScrollTo(0, 0)
							}
						})
						ui.DynamicOn(listKeyFn, func(_ string) {
							_, trig, _, _, filtered := s.resolveSlashMenu(tgt)
							shown := filtered
							truncated := 0
							if len(shown) > maxDisplay {
								truncated = len(shown) - maxDisplay
								shown = shown[:maxDisplay]
							}
							if len(shown) == 0 {
								ui.Column().Style(style.Width(style.Fill), style.Padding(22, 16), style.Gap(4), style.Align(style.Center), style.Justify(style.Center)).Children(func() {
									ui.Text(s.trSig("No matching commands or skills")).Style(
										style.FontSize(12.5),
										style.FontWeight(560),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
									)
									if trig.query != "" {
										ui.Text(func() string {
										_ = s.rxInit().language.Get()
											return fmt.Sprintf(s.tr("Try another keyword for %s"), runtimeName(tgt.runtimeID))
										}).Style(
											style.FontSize(11.5),
											style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
										)
									}
								})
								return
							}

							ui.ScrollView().Key(tgt.keyPrefix+"-slash-scroll").TrackScroll(menu.scrollState()).Style(style.MaxHeight(slashListMaxH), style.Width(style.Fill)).ScrollbarInsets(style.Pad(4, 0, 4, 0)).Children(func() {
								pNow := s.palPeek()
								rm := s.reduceMotionPeek()
								instant := s.themeWaveActivePeek() || pNow.InstantTransition
								listCol := ui.Column().Key(tgt.keyPrefix+"-slash-list-col").Style(style.Width(style.Fill), style.Padding(6, scrollbarGutter, 6, 6), style.Gap(2))
								stagger := beginMenuStagger(listCol, tgt.keyPrefix+"-slash", len(shown), rm, instant)
								rowTr := menuRowReflowTransition(pNow, rm, instant)
								hoveredKeySig := ui.NewSignal("")
								hlGlideSig := ui.NewSignal(false)
								rowKeys := make([]string, len(shown))
								hlItems := make([]menuHighlightItem, 0, len(shown))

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
									for idx, entry := range shown {
										i := idx
										item := entry
										isSkill := item.Kind == domain.CommandKindSkill
										rowKey := fmt.Sprintf("%s-slash-row-%s-%s", tgt.keyPrefix, item.Kind, item.Name)
										rowKeys[i] = rowKey
										isSelFn := func() bool {
											trackDeps()
											return menu.selected == i
										}
										isHovFn := func() bool {
											return hoveredKeySig.Get() == rowKey
										}
										attachedFn := func() bool {
											if !isSkill {
												return false
											}
											if skillsSig != nil {
												for _, sk := range skillsSig.Get() {
													if strings.EqualFold(sk.Name, item.Name) {
														return true
													}
												}
												return false
											}
											return hasAttachedSkill(tgt.skills, item.Name)
										}

										row := ui.ButtonBase().Key(rowKey).Label(item.Name).Style(
											style.Width(style.Fill),
											style.MinHeight(slashRowHeight),
											style.Padding(6, 9),
											style.Gap(9),
											style.Radius(9),
											style.Align(style.Center),
											style.Justify(style.Start),
											style.Cursor(style.CursorPointer),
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
										paintElasticPillFallbackReactive(row, func() bool {
											return isSelFn() || isHovFn()
										}, hlGlideSig.Get, 0, func(pt *ui.Painter, pr ui.Rect, alpha float32) {
											paintGlassRowHighlight(pt, s.palPeek(), pr, 9, boolToF32(menu.selected == i), alpha)
										})
										stagger.Apply(row, i, 1)
										hlItems = append(hlItems, menuHighlightItem{Key: rowKey, El: row, Selected: menu.selected == i})

										row.Children(func() {
											iconColFn := func() style.Color {
												p := s.pal()
												if isSkill {
													if p.Nebula {
														return p.Accent2
													}
													return p.Accent
												}
												if p.Nebula {
													return p.Accent
												}
												return p.IconMuted
											}
											ui.Box().Style(
												style.Width(26),
												style.Height(26),
												style.Radius(7),
												style.Align(style.Center),
												style.Justify(style.Center),
												style.NoShrink(true),
												style.Background(func() style.Color {
													p := s.pal()
													if isSkill {
														if p.Nebula {
															return p.Accent2.Alpha(0.14)
														}
														return p.AccentSurface
													}
													if p.Nebula {
														return p.AccentSurface
													}
													return settingsGlassTint(p, 0.50, 0.34)
												}),
											).Children(func() {
												if isSkill {
													ui.Icon(kubai.Sparkles()).Style(style.FontSize(13), style.TextColor(iconColFn))
												} else {
													ui.Icon(kubai.Terminal()).Style(style.FontSize(13), style.TextColor(iconColFn))
												}
											})

											ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(1)).Children(func() {
												ui.Row().Style(style.Width(style.Fill), style.Gap(6), style.Align(style.Center)).Children(func() {
													prefix := "/"
													if isSkill {
														prefix = "$"
													}
													ui.Text(prefix+item.Name).Style(
														style.FontSize(12.5),
														style.FontWeight(600),
														style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
														style.SingleLine(true),
														style.Ellipsis("…"),
													)
													if item.ArgumentHint != "" {
														ui.Text(item.ArgumentHint).Style(
															style.Font(func() string { return s.pal().CodeFont }),
															style.FontSize(10.5),
															style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
															style.SingleLine(true),
															style.Ellipsis("…"),
														)
													}
												})
												if item.Description != "" {
													ui.Text(item.Description).Style(
														style.FontSize(11.5),
														style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
														style.SingleLine(true),
														style.Ellipsis("…"),
														style.Width(style.Fill),
													)
												}
											})

											ui.Show(attachedFn, func() {
												ui.Icon(kubai.Check()).Style(
													style.FontSize(13),
													style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
													style.NoShrink(true),
												)
											})
											s.slashScopePill(s.palPeek(), item)
										}).OnClick(func() {
											_, curTrig, _, _, _ := s.resolveSlashMenu(tgt)
											s.applySlashMenuItem(tgt, curTrig, item, false)
										})
									}
									if truncated > 0 {
										ui.Row().Style(style.Width(style.Fill), style.Padding(6, 10), style.Align(style.Center), style.Justify(style.Center)).Children(func() {
											ui.Text(func() string {
											_ = s.rxInit().language.Get()
												return fmt.Sprintf(s.tr("%d more items — type to filter"), truncated)
											}).Style(
												style.FontSize(11),
												style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
												style.SingleLine(true),
											)
										})
									}
								})

								attachSlidingMenuHighlightReactive(
									listCol,
									tgt.keyPrefix+"-slash-hl",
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
					})
				})

				// 4. Footer keyboard hint strip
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
					ui.Text(s.trSig("↑↓ Navigate · Enter Select · Tab Insert · Esc Close")).Style(
						style.FontSize(10.5),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
						style.SingleLine(true),
					)
				})
			})
		})
	})
}

func hasAttachedSkill(skills *[]domain.SkillInvocation, name string) bool {
	if skills == nil {
		return false
	}
	for _, sk := range *skills {
		if strings.EqualFold(sk.Name, name) {
			return true
		}
	}
	return false
}

func (s *desktop) slashScopePill(_ palette, item domain.AgentCommand) {
	labelFn := func() string {
		_ = s.rxInit().language.Get()
		switch item.Scope {
		case "project":
			if s.prefs.Language == "en" {
				return "Project"
			}
			return "项目"
		case "user":
			return s.tr("User")
		case "plugin":
			return s.tr("Plugin")
		case "host":
			return s.tr("Workbench")
		case "builtin", "system":
			return s.tr("Built-in")
		default:
			if item.Kind == domain.CommandKindSkill {
				return s.tr("Skill")
			}
			return s.tr("Command")
		}
	}
	ui.Box().Style(
		style.Padding(2, 6),
		style.Radius(5),
		style.NoShrink(true),
		style.Background(func() style.Color {
			p := s.pal()
			switch item.Scope {
			case "project":
				return p.SuccessSurface
			case "user":
				return p.InfoSurface
			case "plugin":
				return p.AccentSurface
			default:
				return settingsGlassTint(p, 0.50, 0.34)
			}
		}),
	).Children(func() {
		ui.Text(labelFn).Style(
			style.FontSize(10.5),
			style.FontWeight(540),
			style.TextColor(func() style.Color {
				p := s.pal()
				switch item.Scope {
				case "project":
					return p.Success
				case "user":
					return p.Info
				case "plugin":
					return p.Accent
				default:
					return p.TextSubtle
				}
			}),
			style.SingleLine(true),
		)
	})
}
