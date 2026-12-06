package ui

import (
	"context"
	"fmt"
	"strings"
	"time"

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
	scroll         ui.ScrollState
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
		menu.scroll.Y = 0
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
	top := float32(idx) * (slashRowHeight + 2)
	bottom := top + slashRowHeight
	if top < menu.scroll.Y {
		menu.scroll.Y = top
	} else if bottom > menu.scroll.Y+slashListMaxH {
		menu.scroll.Y = bottom - slashListMaxH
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
		menu.tabOverride = ""
		if trig.kind == slashTriggerSlash || trig.kind == slashTriggerSkill {
			menu.dismissedDraft = *tgt.draft
		}
		return true
	case ui.KeyDown:
		if len(filtered) == 0 {
			return false
		}
		menu.selected = (menu.selected + 1) % len(filtered)
		scrollSlashSelectionIntoView(menu, menu.selected)
		return true
	case ui.KeyUp:
		if len(filtered) == 0 {
			return false
		}
		menu.selected = (menu.selected - 1 + len(filtered)) % len(filtered)
		scrollSlashSelectionIntoView(menu, menu.selected)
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
	menu.tabOverride = ""
	menu.selected = 0

	// 1. Proactively invoked Skill: attach as a skill chip & clean up trigger token.
	if item.Kind == domain.CommandKindSkill {
		s.addComposerSkill(tgt.skills, item)
		*tgt.draft = stripInlineTriggerToken(*tgt.draft, trig)
		menu.dismissedDraft = *tgt.draft
		menu.refocusInput = true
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
			if tgt.onDraft != nil {
				tgt.onDraft()
			}
			return
		}
		*tgt.draft = stripInlineTriggerToken(*tgt.draft, trig)
		menu.dismissedDraft = *tgt.draft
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
		if tgt.onDraft != nil {
			tgt.onDraft()
		}
		return
	}
	*tgt.draft = "/" + item.Name
	menu.dismissedDraft = *tgt.draft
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
					if tgt.onDraft != nil {
						tgt.onDraft()
					}
					return
				}
				if res.Prompt != "" && tgt.draft != nil {
					*tgt.draft = res.Prompt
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
			s.newEffortPopOpen = false
			s.newModelPopOpen = true
		} else {
			s.effortPopOpen = false
			s.modelPopOpen = true
		}
	case "diff":
		if tgt.isNew {
			s.pushWarningToast(s.tr("Open an active session to inspect file diffs."))
		} else {
			s.prefs.ShowWorkspace = true
			s.page = 1
			s.refreshPanel()
		}
	case "settings":
		s.openSettings(0, "")
	case "effort":
		lvl := domain.NormalizeEffortLevel(domain.EffortLevel(arg))
		if arg != "" && lvl != domain.EffortDefault {
			if tgt.isNew {
				s.newEffort = lvl
			} else if tgt.threadID != "" {
				s.updateThreadConfig(tgt.threadID, nil, nil, &lvl, nil, nil)
			}
			s.pushSaveToast(fmt.Sprintf(s.tr("Thinking effort set to %s"), string(lvl)))
			return
		}
		if tgt.isNew {
			s.newEffortPopOpen = false
			s.newModelPopOpen = true
		} else {
			s.effortPopOpen = false
			s.modelPopOpen = true
		}
	case "speed:fast", "speed:ultrafast", "speed:standard":
		rawTier := strings.TrimPrefix(action, "speed:")
		tier := domain.NormalizeServiceTier(domain.ServiceTier(rawTier))
		if tgt.isNew {
			s.newServiceTier = tier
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
func (s *desktop) composerCommandToolbarButtons(c *ui.Context, p palette, tgt slashMenuTarget, size float32) {
	if tgt.menu == nil {
		return
	}
	menu := tgt.menu
	slashActive := menu.manualOpen && menu.manualTab != "skill"
	skillActive := menu.manualOpen && menu.manualTab == "skill"
	skillCount := 0
	if tgt.skills != nil {
		skillCount = len(*tgt.skills)
	}

	slashBtn := ui.ButtonBase(c.Key(tgt.keyPrefix+"-slash-btn")).Label(s.tr("Commands and skills")).
		Size(size, size).Radius(7).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
	if slashActive {
		slashBtn.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.32))
	} else if slashBtn.Hovered() {
		slashBtn.Background(p.SurfaceHover)
	}
	slashIconCol := p.IconMuted
	if slashActive {
		slashIconCol = p.Accent
	}
	slashBtn.Children(func() {
		ui.Icon(c, kubai.Slash()).FontSize(13.5).TextColor(slashIconCol)
	}).OnClick(func() {
		if menu.manualOpen && menu.manualTab != "skill" {
			menu.manualOpen = false
			menu.query = ""
		} else {
			menu.manualOpen = true
			menu.manualTab = "all"
			menu.query = ""
			menu.queryFocus = true
			menu.selected = 0
			menu.scroll.Y = 0
		}
	})
	overlay.Tooltip(c, slashBtn, fmt.Sprintf(s.tr("%s commands & skills (/)"), runtimeName(tgt.runtimeID)), overlay.TooltipProps{})

	skillBtn := ui.ButtonBase(c.Key(tgt.keyPrefix + "-skill-btn")).Label(s.tr("Invoke skill")).
		Height(size).Radius(7).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
	if skillCount > 0 {
		skillBtn.Padding(0, 7).Gap(4)
	} else {
		skillBtn.Width(size)
	}
	if skillActive || skillCount > 0 {
		skillBtn.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.32))
	} else if skillBtn.Hovered() {
		skillBtn.Background(p.SurfaceHover)
	}
	skillIconCol := p.IconMuted
	if skillActive || skillCount > 0 {
		skillIconCol = p.Accent
	}
	skillBtn.Children(func() {
		ui.Icon(c, kubai.Sparkles()).FontSize(13.5).TextColor(skillIconCol).Shrink(0)
		if skillCount > 0 {
			ui.Text(c, fmt.Sprintf("%d", skillCount)).FontSize(11).FontWeight(620).TextColor(p.Accent).SingleLine()
		}
	}).OnClick(func() {
		if menu.manualOpen && menu.manualTab == "skill" {
			menu.manualOpen = false
			menu.query = ""
		} else {
			menu.manualOpen = true
			menu.manualTab = "skill"
			menu.query = ""
			menu.queryFocus = true
			menu.selected = 0
			menu.scroll.Y = 0
		}
	})
	overlay.Tooltip(c, skillBtn, fmt.Sprintf(s.tr("Invoke %s skills ($)"), runtimeName(tgt.runtimeID)), overlay.TooltipProps{})
}

// composerSkillsStrip renders removable `✨ skill-name` chips inside the composer card.
func (s *desktop) composerSkillsStrip(c *ui.Context, p palette, keyPrefix string, dst *[]domain.SkillInvocation) {
	if dst == nil || len(*dst) == 0 {
		return
	}
	items := *dst
	ui.Row(c.Key(keyPrefix+"-skills-strip")).FillWidth().Wrap().Gap(6).Padding(0, 0, 2, 0).Children(func() {
		for idx, item := range items {
			i := idx
			sk := item
			chipKey := fmt.Sprintf("%s-skill-%d-%s", keyPrefix, i, sk.Name)
			chip := ui.Row(c.Key(chipKey)).Height(24).Padding(0, 5, 0, 8).Gap(5).Radius(999).
				AlignItems(ui.Center).Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.28)).
				Shrink(0)
			chip.Children(func() {
				ui.Icon(c, kubai.Sparkles()).FontSize(11.5).TextColor(p.Accent).Shrink(0)
				ui.Text(c, sk.Name).FontSize(12).FontWeight(560).TextColor(p.Accent).SingleLine().Ellipsis("…").MaxWidth(180)
				rm := ui.ButtonBase(c.Key(chipKey+"-rm")).Label(s.tr("Remove skill")).
					Size(16, 16).Radius(8).Center().Cursor(ui.CursorPointer).Transition(p.Transition)
				if rm.Hovered() {
					rm.Background(p.Accent.Alpha(0.18))
				}
				rm.Children(func() {
					ui.Icon(c, kubai.X()).FontSize(10).TextColor(p.Accent)
				}).OnClick(func() {
					if i >= 0 && i < len(*dst) {
						*dst = append((*dst)[:i], (*dst)[i+1:]...)
					}
				})
			})
			tip := sk.Name
			if sk.Path != "" {
				tip += "\n" + sk.Path
			}
			overlay.Tooltip(c, chip, tip, overlay.TooltipProps{})
		}
	})
}

// messageSkillBadges renders crisp `✨ skill-name` badges inside a sent user message bubble.
func (s *desktop) messageSkillBadges(c *ui.Context, p palette, keyPrefix string, skills []domain.SkillInvocation) {
	if len(skills) == 0 {
		return
	}
	ui.Row(c.Key(keyPrefix + "-msg-skills")).Wrap().Gap(6).Children(func() {
		for idx, sk := range skills {
			pill := ui.Row(c.Key(fmt.Sprintf("%s-ms-%d-%s", keyPrefix, idx, sk.Name))).
				Height(22).Padding(0, 8).Gap(4).Radius(999).AlignItems(ui.Center).
				Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.28)).Shrink(0)
			pill.Children(func() {
				ui.Icon(c, kubai.Sparkles()).FontSize(11).TextColor(p.Accent).Shrink(0)
				ui.Text(c, sk.Name).FontSize(11.5).FontWeight(560).TextColor(p.Accent).SingleLine()
			})
			if sk.Path != "" {
				overlay.Tooltip(c, pill, sk.Path, overlay.TooltipProps{})
			}
		}
	})
}

// composerSlashMenu renders the floating per-agent Command & Skill popover
// anchored cleanly directly above the composer card without stealing focus.
func (s *desktop) composerSlashMenu(c *ui.Context, p palette, anchor ui.Element, tgt slashMenuTarget) {
	open, trig, activeTab, all, filtered := s.resolveSlashMenu(tgt)
	if !open {
		return
	}
	menu := tgt.menu
	skillCount, cmdCount := countCommandsAndSkills(all)

	ui.Overlay(c, func() {
		shadow := liquidGlassShadow(p)
		panel := ui.Column(c.Key(tgt.keyPrefix+"-slash-menu")).
			AttachTo(anchor, ui.AnchorTopLeft, ui.AnchorBottomLeft).AttachedOrigin().
			Margin(0, 0, 8, 0).
			Width(520).Radius(16).
			Material(liquidDropdownMaterial(p, false)).Border(1, liquidGlassBorder(p)).
			Shadow(0, 16, 38, 0, shadow).Clip().Transition(s.upwardPopupTransition(c))
		if panel.PressedOutside() {
			menu.manualOpen = false
			menu.query = ""
			menu.tabOverride = ""
			if trig.kind == slashTriggerSlash || trig.kind == slashTriggerSkill {
				menu.dismissedDraft = *tgt.draft
			}
		}

		panel.Children(func() {
			// 1. Header: Active agent brand + live counts + All / Skills / Commands tabs
			ui.Row(c).FillWidth().Padding(9, 11, 8, 12).Gap(8).AlignItems(ui.Center).Children(func() {
				runtimeLogo(c, tgt.runtimeID, 15)
				ui.Text(c, runtimeName(tgt.runtimeID)).FontSize(12.5).FontWeight(620).TextColor(p.Text).SingleLine()
				countText := fmt.Sprintf(s.tr("%d skills · %d commands"), skillCount, cmdCount)
				ui.Text(c, countText).FontSize(11).TextColor(p.TextSubtle).SingleLine()
				ui.Spacer(c)

				cmdTabLabel := "命令"
				if s.prefs.Language == "en" {
					cmdTabLabel = "Commands"
				}
				tabs := []struct {
					id    string
					label string
				}{
					{"all", s.tr("All")},
					{"skill", s.tr("Skills")},
					{"command", cmdTabLabel},
				}
				tabTrack := ui.Row(c.Key(tgt.keyPrefix+"-slash-tab-track")).Gap(2).Padding(2).Radius(8).
					Background(settingsGlassTint(p, 0.44, 0.30)).Border(1, settingsGlassCardBorder(p)).Shrink(0)
				var tabItems []elasticPillItem
				var tabGlide bool
				paintSlashPill := func(pt *ui.Painter, pr ui.Rect, alpha float32) {
					if pr.W <= 0.5 || pr.H <= 0.5 || alpha <= 0.01 {
						return
					}
					rad := min(float32(6), min(pr.W, pr.H)*0.5)
					if !glassIsSolid(p.GlassLevel) && !p.Dark {
						pt.Shadow(pr, rad, 0, 1, 5, 0, scaleColorAlpha(p.PrimaryFill.Alpha(0.10), alpha))
					}
					pt.Fill(pr, scaleColorAlpha(settingsGlassActivePillBg(p), alpha), rad)
					pt.Stroke(pr, scaleColorAlpha(p.Accent.Alpha(0.32), alpha), rad, 1)
				}
				tabTrack.Children(func() {
					for _, tb := range tabs {
						tab := tb
						selected := activeTab == tab.id
						b := ui.ButtonBase(c.Key(tgt.keyPrefix+"-slash-tab-"+tab.id)).Label(tab.label).
							Height(22).Padding(0, 8).Radius(6).Center().Cursor(ui.CursorPointer)
						tabItems = append(tabItems, elasticPillItem{Key: tab.id, El: b})
						if selected {
							b.Border(1, ui.Transparent).Transition(p.Transition)
							paintElasticPillFallback(b, &tabGlide, 0, paintSlashPill)
						} else {
							styleGlassOptionRow(b, p, false, b.Hovered())
						}
						txtCol := p.TextMuted
						if selected {
							txtCol = p.Accent
						}
						b.Children(func() {
							ui.Text(c, tab.label).FontSize(11).FontWeight(500).TextColor(txtCol).SingleLine()
						}).OnClick(func() {
							if menu.manualOpen {
								menu.manualTab = tab.id
							} else {
								menu.tabOverride = tab.id
							}
							menu.selected = 0
							menu.scroll.Y = 0
						})
					}
				})
				slashSnap := attachElasticPill(tabTrack, tgt.keyPrefix+"-slash-tab", activeTab, tabItems, elasticPillOpts{
					Axis:            elasticPillHorizontal,
					MaxCrossSqueeze: 0.15,
					ReduceMotion:    s.reduceMotion(c),
					Instant:         p.Transition.Duration < 0 || s.themeWave.active,
				}, paintSlashPill)
				tabGlide = slashSnap.Active
			})
			ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)

			// 2. Search input when opened via toolbar button (`/` or `✨`)
			if menu.manualOpen {
				ui.Box(c).FillWidth().Padding(8, 10, 4, 10).Children(func() {
					searchBox := ui.Row(c.Key(tgt.keyPrefix+"-slash-search-box")).FillWidth().Height(30).
						Padding(0, 9).Gap(7).Radius(8).AlignItems(ui.Center).
						Background(settingsGlassTint(p, 0.56, 0.36)).Transition(p.Transition)
					if searchBox.FocusWithin() {
						searchBox.Border(1, p.Accent.Alpha(0.55))
					} else {
						searchBox.Border(1, settingsGlassCardBorder(p))
					}
					searchBox.Children(func() {
						ui.Icon(c, kubai.Search()).FontSize(12.5).TextColor(p.IconMuted).Shrink(0)
						ph := s.tr("Filter commands or skills…")
						if activeTab == "skill" {
							ph = s.tr("Filter skills…")
						}
						in := glassTextInput(c.Key(tgt.keyPrefix+"-slash-search"), p, &menu.query).
							Placeholder(ph).PlaceholderColor(p.TextSubtle).Label(ph).
							Grow(1).MinWidth(0).FontSize(12).TextColor(p.Text).FocusRing(false)
						if menu.queryFocus {
							menu.queryFocus = false
							in.Focus()
						}
						in.OnTextKey(func(tk ui.TextKey) bool {
							menu.query = tk.Text()
							_, curTrig, _, _, curFiltered := s.resolveSlashMenu(tgt)
							switch tk.Key {
							case ui.KeyEscape:
								menu.manualOpen = false
								menu.query = ""
								menu.refocusInput = true
								return true
							case ui.KeyDown:
								if len(curFiltered) == 0 {
									return true
								}
								menu.selected = (menu.selected + 1) % len(curFiltered)
								scrollSlashSelectionIntoView(menu, menu.selected)
								return true
							case ui.KeyUp:
								if len(curFiltered) == 0 {
									return true
								}
								menu.selected = (menu.selected - 1 + len(curFiltered)) % len(curFiltered)
								scrollSlashSelectionIntoView(menu, menu.selected)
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
					})
				})
			}

			// 3. Scrollable list of commands & skills
			const maxDisplay = 64
			shown := filtered
			truncated := 0
			if len(shown) > maxDisplay {
				truncated = len(shown) - maxDisplay
				shown = shown[:maxDisplay]
			}
			tabOrder := 0
			switch activeTab {
			case "skill":
				tabOrder = 1
			case "command":
				tabOrder = 2
			}
			listHost := ui.Column(c.Key(tgt.keyPrefix + "-slash-list-host")).FillWidth().Clip()
			listHost.Children(func() {
				listStage := ui.Column(c.Key(tgt.keyPrefix + "-slash-list-stage")).FillWidth()
				s.applyTabContentReveal(c, listHost, listStage, "slash-tab-reveal", activeTab, tabOrder, 170*time.Millisecond, 10, true, s.reduceMotion(c))
				listStage.Children(func() {
					if len(shown) == 0 {
						ui.Column(c).FillWidth().Padding(22, 16).Gap(4).Center().Children(func() {
							ui.Text(c, s.tr("No matching commands or skills")).FontSize(12.5).FontWeight(560).TextColor(p.TextMuted)
							if trig.query != "" {
								ui.Text(c, fmt.Sprintf(s.tr("Try another keyword for %s"), runtimeName(tgt.runtimeID))).
									FontSize(11.5).TextColor(p.TextSubtle)
							}
						})
					} else {
						ui.Scroll(c.Key(tgt.keyPrefix+"-slash-scroll")).TrackScroll(&menu.scroll).MaxHeight(slashListMaxH).FillWidth().ScrollbarInsets(4, 0, 4, 0).Children(func() {
							rm := s.reduceMotion(c)
							instant := s.themeWave.active || p.Transition.Duration < 0
							listCol := ui.Column(c.Key(tgt.keyPrefix+"-slash-list-col")).FillWidth().Padding(6, scrollbarGutter, 6, 6).Gap(2)
							stagger := beginMenuStagger(c, listCol, tgt.keyPrefix+"-slash", len(shown), rm, instant)
							rowTr := menuRowReflowTransition(p, rm, instant)
							var hlItems []menuHighlightItem
							var hlOwned bool
							selectedKey := ""
							hoveredKey := ""
							listCol.Children(func() {
								for idx, entry := range shown {
									i := idx
									item := entry
									isSelected := i == menu.selected
									isSkill := item.Kind == domain.CommandKindSkill
									attached := isSkill && hasAttachedSkill(tgt.skills, item.Name)
									rowKey := fmt.Sprintf("%s-slash-row-%s-%s", tgt.keyPrefix, item.Kind, item.Name)

									row := ui.ButtonBase(c.Key(rowKey)).
										Label(item.Name).FillWidth().MinHeight(slashRowHeight).Padding(6, 9).Gap(9).
										Radius(9).AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).
										Border(1, ui.Transparent).Transition(rowTr)
									hovered := row.Hovered()
									if isSelected {
										selectedKey = rowKey
									}
									if hovered {
										hoveredKey = rowKey
									}
									if isSelected || hovered {
										selMix := boolToF32(isSelected)
										paintElasticPillFallback(row, &hlOwned, 0, func(pt *ui.Painter, pr ui.Rect, alpha float32) {
											paintGlassRowHighlight(pt, p, pr, 9, selMix, alpha)
										})
									}
									stagger.Apply(row, i, 1)
									hlItems = append(hlItems, menuHighlightItem{Key: rowKey, El: row, Selected: isSelected})
									row.Children(func() {
										iconBg := settingsGlassTint(p, 0.50, 0.34)
										iconCol := p.IconMuted
										if isSkill {
											if p.Nebula {
												iconBg = p.Accent2.Alpha(0.14)
												iconCol = p.Accent2
											} else {
												iconBg = p.AccentSurface
												iconCol = p.Accent
											}
										} else if p.Nebula {
											iconBg = p.AccentSurface
											iconCol = p.Accent
										}
										ui.Box(c).Size(26, 26).Radius(7).Center().Background(iconBg).Shrink(0).Children(func() {
											if isSkill {
												ui.Icon(c, kubai.Sparkles()).FontSize(13).TextColor(iconCol)
											} else {
												ui.Icon(c, kubai.Terminal()).FontSize(13).TextColor(iconCol)
											}
										})

										ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
											ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
												prefix := "/"
												if isSkill {
													prefix = "$"
												}
												ui.Text(c, prefix+item.Name).FontSize(12.5).FontWeight(600).
													TextColor(p.Text).SingleLine().Ellipsis("…")
												if item.ArgumentHint != "" {
													ui.Text(c, item.ArgumentHint).Font(p.CodeFont).FontSize(10.5).
														TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
												}
											})
											if item.Description != "" {
												ui.Text(c, item.Description).FontSize(11.5).TextColor(p.TextMuted).
													SingleLine().Ellipsis("…").FillWidth()
											}
										})

										if attached {
											ui.Icon(c, kubai.Check()).FontSize(13).TextColor(p.Accent).Shrink(0)
										}
										s.slashScopePill(c, p, item)
									}).OnClick(func() {
										s.applySlashMenuItem(tgt, trig, item, false)
									})
								}
								if truncated > 0 {
									ui.Row(c).FillWidth().Padding(6, 10).Center().Children(func() {
										ui.Text(c, fmt.Sprintf(s.tr("%d more items — type to filter"), truncated)).
											FontSize(11).TextColor(p.TextSubtle).SingleLine()
									})
								}
							})
							activeHLKey, fromKbd := resolveMenuActiveHighlight(listCol, tgt.keyPrefix+"-slash-arb", selectedKey, hoveredKey)
							hlSnap := attachSlidingMenuHighlight(listCol, tgt.keyPrefix+"-slash-hl", activeHLKey, hlItems, menuHighlightOpts{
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
				})
			})

			// 4. Footer keyboard hint strip
			ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)
			ui.Row(c).FillWidth().Padding(6, 12).Gap(10).AlignItems(ui.Center).
				Background(settingsGlassTint(p, 0.34, 0.24)).Children(func() {
				ui.Text(c, s.tr("↑↓ Navigate · Enter Select · Tab Insert · Esc Close")).
					FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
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

func (s *desktop) slashScopePill(c *ui.Context, p palette, item domain.AgentCommand) {
	label := ""
	bg := settingsGlassTint(p, 0.50, 0.34)
	fg := p.TextSubtle
	switch item.Scope {
	case "project":
		label = "项目"
		if s.prefs.Language == "en" {
			label = "Project"
		}
		bg = p.SuccessSurface
		fg = p.Success
	case "user":
		label = s.tr("User")
		bg = p.InfoSurface
		fg = p.Info
	case "plugin":
		label = s.tr("Plugin")
		bg = p.AccentSurface
		fg = p.Accent
	case "host":
		label = s.tr("Workbench")
	case "builtin", "system":
		label = s.tr("Built-in")
	default:
		if item.Kind == domain.CommandKindSkill {
			label = s.tr("Skill")
		} else {
			label = s.tr("Command")
		}
	}
	ui.Box(c).Padding(2, 6).Radius(5).Background(bg).Shrink(0).Children(func() {
		ui.Text(c, label).FontSize(10.5).FontWeight(540).TextColor(fg).SingleLine()
	})
}
