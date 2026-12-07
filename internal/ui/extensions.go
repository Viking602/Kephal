package ui

import (
	"context"
	"fmt"
	"strings"
	"time"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/field"
	"github.com/lobehub/lobe-mygo/pkg/motion"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	"kephal/internal/app"
	"kephal/internal/domain"
	agent "kephal/internal/runtime"
	"kephal/internal/ui/kubai"
)

type extSignals struct {
	skillQuery            *ui.Signal[string]
	agentScopeSearch      *ui.Signal[string]
	agentScopePopOpen     *ui.Signal[bool]
	newSkillName          *ui.Signal[string]
	newSkillDesc          *ui.Signal[string]
	newSkillBody          *ui.Signal[string]
	editSkillBody         *ui.Signal[string]
	mcpID                 *ui.Signal[string]
	mcpName               *ui.Signal[string]
	mcpCommand            *ui.Signal[string]
	mcpArgs               *ui.Signal[string]
	mcpCwd                *ui.Signal[string]
	mcpEnvText            *ui.Signal[string]
	mcpURL                *ui.Signal[string]
	mcpHeadersText        *ui.Signal[string]
	mcpBearerEnv          *ui.Signal[string]
	mcpJSONText           *ui.Signal[string]
	importPluginPath      *ui.Signal[string]
	installPiPluginSource *ui.Signal[string]
	newScriptPluginName   *ui.Signal[string]
	newScriptPluginDesc   *ui.Signal[string]
	hookName              *ui.Signal[string]
	hookMatcher           *ui.Signal[string]
	hookCommand           *ui.Signal[string]
	hookTimeout           *ui.Signal[string]
	hostQuery             *ui.Signal[string]
	piMarketQuery         *ui.Signal[string]
}

type extUIState struct {
	rx *extSignals

	loaded     bool
	loading    bool
	saving     bool
	err        string
	info       string
	state      domain.ExtensionsState
	loadCancel context.CancelFunc
	loadGen    uint64

	subTab      int // 0=Skills, 1=MCP, 2=Plugins, 3=Hooks, 4=Host Import
	skillQuery  string
	skillFilter int // 0=All, 1=Enabled, 2=Shared .agents, 3=Managed

	// Scalable Agent Lens filter ("" = All agents, else runtime ID) & single row scope popover
	agentFilterRT     string
	agentScopePopKey  string
	agentScopePopOpen bool
	agentScopeSearch  string

	// Create skill drawer
	createSkillOpen    bool
	newSkillName       string
	newSkillDesc       string
	newSkillBody       string
	newSkillIntoShared bool

	// Skill SKILL.md viewer/editor
	editSkillKey     string
	editSkillName    string
	editSkillPath    string
	editSkillBody    string
	editSkillLoading bool
	editSkillSaving  bool

	// MCP add/edit form
	mcpFormOpen    bool
	mcpFormMode    int // 0=Form, 1=JSON Paste
	mcpEditingID   string
	mcpID          string
	mcpName        string
	mcpTransport   int // 0=Stdio, 1=HTTP
	mcpCommand     string
	mcpArgs        string
	mcpCwd         string
	mcpEnvText     string
	mcpURL         string
	mcpHeadersText string
	mcpBearerEnv   string
	mcpJSONText    string

	// Live MCP probe results
	mcpProbing map[string]bool
	mcpProbes  map[string]domain.MCPProbeResult

	// Plugins UI state
	pluginExpanded         map[string]bool
	importPluginOpen       bool
	importPluginPath       string
	importPluginIntoShared bool
	installPiPluginOpen    bool
	installPiPluginSource  string
	piPluginUpdating       map[string]bool
	createScriptPluginOpen bool
	newScriptPluginName    string
	newScriptPluginDesc    string
	pluginInvoking         map[string]bool
	pluginResults          map[string]domain.PluginInvokeResult
	pluginLogs             map[string][]domain.PluginLogEntry
	pluginLogsOpen         map[string]bool
	pluginBadges           []domain.PluginBadge
	pluginBadgesLoaded     bool
	pluginBadgesLoading    bool

	// Hooks UI state
	hookFormOpen  bool
	hookEditingID string
	hookName      string
	hookEventIdx  int
	hookMatcher   string
	hookCommand   string
	hookTimeout   string
	hookModeIdx   int    // 0=Unified shim, 1=Native
	hookScopeIdx  int    // 0=All projects, 1=One project
	hookScopePath string // Project path for hookScopeIdx=1 (kept when editing a scoped hook)
	hookTesting   map[string]bool
	hookTests     map[string]domain.HookTestResult

	// Project-level override section state (Settings -> Projects)
	projExtExpanded bool
	projExtKind     int // 0=Skills, 1=MCP, 2=Plugins, 3=Hooks

	// Host CLI discovery & selective import
	hostTab              int    // 0=Skills, 1=MCP, 2=Plugins, 3=Hooks
	hostSourceFilter     string // ""=All, else ExtensionOrigin string (e.g. "host-claude")
	hostQuery            string
	hostImportIntoShared bool
	hostImporting        map[string]bool

	// Pi Plugin Marketplace & pre-install compatibility inspection state (hosted under Agent Providers -> Pi)
	piRuntimeSubTab     int // 0=Overview & config, 1=Plugins management, 2=Plugin marketplace
	piMarketLoaded      bool
	piMarketLoading     bool
	piMarketLoadingMore bool
	piMarketErr         string
	piMarketQuery       string
	piMarketCategory    string // "" | "all" | "tools" | "skills" | "workflow" | "ui"
	piMarketSort        string // "popular" | "updated" | "relevance"
	piMarketCompatOnly  bool
	piMarketTotal       int
	piMarketHasMore     bool
	piMarketPackages    []domain.PiMarketplacePackage
	piMarketExpandedPkg string
	piMarketChecking    map[string]bool
	piMarketCompatCache map[string]domain.PiCompatCheckResult
	piMarketCompatErr   map[string]string
	piMarketInstalling  map[string]bool

	// Manual "Install Pi plugin" drawer pre-install compatibility check state
	installPiCheckLoading bool
	installPiCheckSource  string
	installPiCheckResult  *domain.PiCompatCheckResult
	installPiCheckErr     string
}

func (s *desktop) extRx() *extSignals {
	if s.ext.rx != nil {
		return s.ext.rx
	}
	s.ext.rx = &extSignals{
		skillQuery:            ui.NewSignal(s.ext.skillQuery),
		agentScopeSearch:      ui.NewSignal(s.ext.agentScopeSearch),
		agentScopePopOpen:     ui.NewSignal(s.ext.agentScopePopOpen),
		newSkillName:          ui.NewSignal(s.ext.newSkillName),
		newSkillDesc:          ui.NewSignal(s.ext.newSkillDesc),
		newSkillBody:          ui.NewSignal(s.ext.newSkillBody),
		editSkillBody:         ui.NewSignal(s.ext.editSkillBody),
		mcpID:                 ui.NewSignal(s.ext.mcpID),
		mcpName:               ui.NewSignal(s.ext.mcpName),
		mcpCommand:            ui.NewSignal(s.ext.mcpCommand),
		mcpArgs:               ui.NewSignal(s.ext.mcpArgs),
		mcpCwd:                ui.NewSignal(s.ext.mcpCwd),
		mcpEnvText:            ui.NewSignal(s.ext.mcpEnvText),
		mcpURL:                ui.NewSignal(s.ext.mcpURL),
		mcpHeadersText:        ui.NewSignal(s.ext.mcpHeadersText),
		mcpBearerEnv:          ui.NewSignal(s.ext.mcpBearerEnv),
		mcpJSONText:           ui.NewSignal(s.ext.mcpJSONText),
		importPluginPath:      ui.NewSignal(s.ext.importPluginPath),
		installPiPluginSource: ui.NewSignal(s.ext.installPiPluginSource),
		newScriptPluginName:   ui.NewSignal(s.ext.newScriptPluginName),
		newScriptPluginDesc:   ui.NewSignal(s.ext.newScriptPluginDesc),
		hookName:              ui.NewSignal(s.ext.hookName),
		hookMatcher:           ui.NewSignal(s.ext.hookMatcher),
		hookCommand:           ui.NewSignal(s.ext.hookCommand),
		hookTimeout:           ui.NewSignal(s.ext.hookTimeout),
		hostQuery:             ui.NewSignal(s.ext.hostQuery),
		piMarketQuery:         ui.NewSignal(s.ext.piMarketQuery),
	}
	return s.ext.rx
}

func syncExtString(sig *ui.Signal[string], val string) {
	if sig != nil && sig.Peek() != val {
		sig.Set(val)
	}
}

func (s *desktop) setExtAgentScopePop(key string, open bool) {
	ex := s.extRx()
	s.ext.agentScopePopKey = key
	s.ext.agentScopePopOpen = open
	if open {
		s.ext.agentScopeSearch = ""
		syncExtString(ex.agentScopeSearch, "")
	}
	if ex.agentScopePopOpen.Peek() != open {
		ex.agentScopePopOpen.Set(open)
	}
	s.bumpExt()
}

func (s *desktop) ensureExtensionsMaps() {
	if s.ext.mcpProbing == nil {
		s.ext.mcpProbing = make(map[string]bool)
	}
	if s.ext.mcpProbes == nil {
		s.ext.mcpProbes = make(map[string]domain.MCPProbeResult)
	}
	if s.ext.pluginExpanded == nil {
		s.ext.pluginExpanded = make(map[string]bool)
	}
	if s.ext.piPluginUpdating == nil {
		s.ext.piPluginUpdating = make(map[string]bool)
	}
	if s.ext.pluginInvoking == nil {
		s.ext.pluginInvoking = make(map[string]bool)
	}
	if s.ext.pluginResults == nil {
		s.ext.pluginResults = make(map[string]domain.PluginInvokeResult)
	}
	if s.ext.pluginLogs == nil {
		s.ext.pluginLogs = make(map[string][]domain.PluginLogEntry)
	}
	if s.ext.pluginLogsOpen == nil {
		s.ext.pluginLogsOpen = make(map[string]bool)
	}
	if s.ext.hookTesting == nil {
		s.ext.hookTesting = make(map[string]bool)
	}
	if s.ext.hookTests == nil {
		s.ext.hookTests = make(map[string]domain.HookTestResult)
	}
	if s.ext.hostImporting == nil {
		s.ext.hostImporting = make(map[string]bool)
	}
	if s.ext.piMarketChecking == nil {
		s.ext.piMarketChecking = make(map[string]bool)
	}
	if s.ext.piMarketCompatCache == nil {
		s.ext.piMarketCompatCache = make(map[string]domain.PiCompatCheckResult)
	}
	if s.ext.piMarketCompatErr == nil {
		s.ext.piMarketCompatErr = make(map[string]string)
	}
	if s.ext.piMarketInstalling == nil {
		s.ext.piMarketInstalling = make(map[string]bool)
	}
	if s.ext.piMarketCategory == "" {
		s.ext.piMarketCategory = "all"
	}
	if s.ext.piMarketSort == "" {
		s.ext.piMarketSort = "popular"
	}
}

func (s *desktop) ensureExtensionsInit() {
	s.ensureExtensionsMaps()
	if !s.ext.loaded && !s.ext.loading {
		s.ext.newSkillIntoShared = false
		s.ext.hostImportIntoShared = false
		s.ext.importPluginIntoShared = false
		s.loadExtensions(true)
	}
}

func (s *desktop) activeExtensionsProjectPath() string {
	if th, ok := s.thread(s.selected); ok && th.ProjectID != "" {
		if pr := s.projectFor(th.ProjectID); strings.TrimSpace(pr.Path) != "" {
			return pr.Path
		}
	}
	if pr := s.projectFor(s.project); strings.TrimSpace(pr.Path) != "" {
		return pr.Path
	}
	return ""
}

func (s *desktop) loadExtensionsForProject(projectPath string) {
	s.loadExtensionState(app.ExtensionsQueryParams{
		Worktree: projectPath, ProjectPath: projectPath, IncludeHost: true,
	}, false)
}

func (s *desktop) activeExtensionsWorktree() string {
	if th, ok := s.thread(s.selected); ok && strings.TrimSpace(th.Worktree) != "" {
		return th.Worktree
	}
	if pr := s.projectFor(s.project); strings.TrimSpace(pr.Path) != "" {
		return pr.Path
	}
	return ""
}

func (s *desktop) invalidateComposerCommands() {
	s.runtimeCmdProbeGen++
	for _, cancel := range s.runtimeCmdFetching {
		cancel()
	}
	clear(s.runtimeCommands)
	clear(s.runtimeCmdFetching)
	clear(s.runtimeCmdFailedAt)
}

func (s *desktop) loadExtensions(includeHost bool) {
	s.loadExtensionsWithToast(includeHost, false)
}

func (s *desktop) loadExtensionsWithToast(includeHost, notify bool) {
	s.loadExtensionState(app.ExtensionsQueryParams{
		Worktree: s.activeExtensionsWorktree(), ProjectPath: s.activeExtensionsProjectPath(), IncludeHost: includeHost,
	}, notify)
}

func (s *desktop) loadExtensionState(query app.ExtensionsQueryParams, notify bool) {
	if s.ctx == nil {
		return
	}
	if s.ext.loadCancel != nil {
		s.ext.loadCancel()
	}
	ctx, cancel := context.WithTimeout(s.ctx, 20*time.Second)
	s.ext.loadCancel = cancel
	s.ext.loadGen++
	gen := s.ext.loadGen
	s.ext.loading = true
	s.bumpExt()
	go func() {
		defer cancel()
		var st domain.ExtensionsState
		err := s.client.Call(ctx, "extensions.get", "", query, &st)
		s.post(func() {
			if gen != s.ext.loadGen {
				return
			}
			s.ext.loadCancel = nil
			s.ext.loading = false
			if err != nil {
				s.pushErrorToast(err.Error())
				s.bumpExt()
				return
			}
			s.ext.state = st
			s.ext.loaded = true
			s.ext.err = ""
			s.bumpExt()
			s.loadPluginBadges()
			if notify {
				if s.isZH() {
					s.pushSaveToast("已刷新扩展与宿主能力列表")
				} else {
					s.pushSaveToast("Extensions refreshed")
				}
			}
		})
	}()
}

func (s *desktop) saveExtensionSettings(next domain.ExtensionSettings, feedbackMsg string) {
	if s.ext.saving {
		return
	}
	s.ext.err = ""
	s.ext.info = ""
	toastMsg := strings.TrimSpace(feedbackMsg)
	if toastMsg == "" {
		if s.isZH() {
			toastMsg = "已保存扩展配置"
		} else {
			toastMsg = "Extension settings saved"
		}
	}
	if s.writes == nil {
		s.ext.state.Settings = next.Clone()
		s.pushSaveToast(toastMsg)
		s.bumpExt()
		return
	}
	s.ext.saving = true
	s.bumpExt()
	var st domain.ExtensionsState
	s.callQuiet("extensions.save", next, &st, func(err error) {
		s.ext.saving = false
		if err != nil {
			s.pushErrorToast(err.Error())
			s.bumpExt()
			return
		}
		s.ext.state = st
		s.ext.loaded = true
		s.ext.err = ""
		s.pushSaveToast(toastMsg)
		s.invalidateComposerCommands()
		s.bumpExt()
		s.loadPluginBadges()
	})
}

func (s *desktop) toggleCleanStartup(on bool) {
	next := s.ext.state.Settings.Clone()
	next.CleanStartup = &on
	msg := s.tr("Clean startup enabled")
	if !on {
		msg = s.tr("Clean startup disabled (using native host CLI configs)")
	}
	s.saveExtensionSettings(next, msg)
}

func (s *desktop) toggleSkillEnabled(item domain.SkillItem, on bool) {
	next := s.ext.state.Settings.Clone()
	if item.Origin == domain.OriginSharedAgents || item.Origin == domain.OriginProjectAgents {
		ov := next.SharedSkillOverrides[item.Key]
		ov.Disabled = !on
		if ov.Disabled || len(ov.Runtimes) > 0 {
			next.SharedSkillOverrides[item.Key] = ov
		} else {
			delete(next.SharedSkillOverrides, item.Key)
		}
	} else {
		for i := range next.ManagedSkills {
			if strings.EqualFold("managed:"+next.ManagedSkills[i].ID, item.Key) {
				next.ManagedSkills[i].Enabled = on
				break
			}
		}
	}
	s.saveExtensionSettings(next, "")
}

func (s *desktop) setSkillRuntimes(item domain.SkillItem, updatedMask []string) {
	next := s.ext.state.Settings.Clone()
	if item.Origin == domain.OriginSharedAgents || item.Origin == domain.OriginProjectAgents {
		ov := next.SharedSkillOverrides[item.Key]
		ov.Runtimes = updatedMask
		if ov.Disabled || len(ov.Runtimes) > 0 {
			next.SharedSkillOverrides[item.Key] = ov
		} else {
			delete(next.SharedSkillOverrides, item.Key)
		}
	} else {
		for i := range next.ManagedSkills {
			if strings.EqualFold("managed:"+next.ManagedSkills[i].ID, item.Key) {
				next.ManagedSkills[i].Runtimes = updatedMask
				break
			}
		}
	}
	s.saveExtensionSettings(next, "")
}

func (s *desktop) toggleSkillRuntime(item domain.SkillItem, rt string) {
	s.setSkillRuntimes(item, toggleRuntimeInMask(item.Runtimes, rt))
}

func (s *desktop) resetSkillRuntimes(item domain.SkillItem) {
	if len(item.Runtimes) == 0 {
		return
	}
	s.setSkillRuntimes(item, nil)
}

func (s *desktop) toggleMCPEnabled(item domain.MCPItem, on bool) {
	next := s.ext.state.Settings.Clone()
	if domain.IsAutoDiscoveredOrigin(item.Config.Origin) {
		ov := next.SharedMCPOverrides[item.Key]
		ov.Disabled = !on
		if ov.Disabled || len(ov.Runtimes) > 0 {
			next.SharedMCPOverrides[item.Key] = ov
		} else {
			delete(next.SharedMCPOverrides, item.Key)
		}
	} else {
		for i := range next.MCPServers {
			if strings.EqualFold(next.MCPServers[i].ID, item.Config.ID) {
				next.MCPServers[i].Enabled = on
				break
			}
		}
	}
	s.saveExtensionSettings(next, "")
}

func (s *desktop) setMCPRuntimes(item domain.MCPItem, updatedMask []string) {
	next := s.ext.state.Settings.Clone()
	if domain.IsAutoDiscoveredOrigin(item.Config.Origin) {
		ov := next.SharedMCPOverrides[item.Key]
		ov.Runtimes = updatedMask
		if ov.Disabled || len(ov.Runtimes) > 0 {
			next.SharedMCPOverrides[item.Key] = ov
		} else {
			delete(next.SharedMCPOverrides, item.Key)
		}
	} else {
		for i := range next.MCPServers {
			if strings.EqualFold(next.MCPServers[i].ID, item.Config.ID) {
				next.MCPServers[i].Runtimes = updatedMask
				break
			}
		}
	}
	s.saveExtensionSettings(next, "")
}

func (s *desktop) toggleMCPRuntime(item domain.MCPItem, rt string) {
	s.setMCPRuntimes(item, toggleRuntimeInMask(item.Config.Runtimes, rt))
}

func (s *desktop) resetMCPRuntimes(item domain.MCPItem) {
	if len(item.Config.Runtimes) == 0 {
		return
	}
	s.setMCPRuntimes(item, nil)
}

func toggleRuntimeInMask(current []string, rt string) []string {
	return toggleRuntimeInMaskFor(current, rt, nil)
}

func toggleRuntimeInMaskFor(current []string, rt string, supportedFn func(string) bool) []string {
	all := domain.RegisteredRuntimeIDs()
	eligible := make([]string, 0, len(all))
	for _, id := range all {
		if supportedFn == nil || supportedFn(id) {
			eligible = append(eligible, id)
		}
	}
	if len(eligible) == 0 {
		return nil
	}
	active := make(map[string]bool, len(eligible))
	for _, id := range eligible {
		active[id] = domain.RuntimeFilterAllows(current, id)
	}
	// Never leave zero eligible runtimes selected; user disables the item via its main toggle.
	if active[rt] {
		count := 0
		for _, on := range active {
			if on {
				count++
			}
		}
		if count <= 1 {
			return domain.NormalizeRuntimeFilter(current)
		}
		active[rt] = false
	} else if _, ok := active[rt]; ok {
		active[rt] = true
	}
	var out []string
	for _, id := range eligible {
		if active[id] {
			out = append(out, id)
		}
	}
	if len(out) == len(eligible) {
		return nil
	}
	return domain.NormalizeRuntimeFilter(out)
}

func (s *desktop) createNewSkill() {
	ex := s.extRx()
	name := strings.TrimSpace(s.ext.newSkillName)
	if name == "" {
		s.pushWarningToast(s.tr("Skill name is required"))
		return
	}
	s.ext.err = ""
	s.ext.saving = true
	s.bumpExt()
	var st domain.ExtensionsState
	s.callQuiet("extensions.skill.create", app.CreateSkillParams{
		Name:        name,
		Description: strings.TrimSpace(s.ext.newSkillDesc),
		Body:        s.ext.newSkillBody,
		IntoShared:  false,
		Worktree:    s.activeExtensionsWorktree(),
	}, &st, func(err error) {
		s.ext.saving = false
		if err != nil {
			s.pushErrorToast(err.Error())
			s.bumpExt()
			return
		}
		s.ext.state = st
		s.ext.createSkillOpen = false
		s.ext.newSkillName = ""
		s.ext.newSkillDesc = ""
		s.ext.newSkillBody = ""
		syncExtString(ex.newSkillName, "")
		syncExtString(ex.newSkillDesc, "")
		syncExtString(ex.newSkillBody, "")
		s.pushSaveToast(s.tr("Skill created and enabled"))
		s.invalidateComposerCommands()
		s.bumpExt()
	})
}

func (s *desktop) openSkillEditor(item domain.SkillItem) {
	ex := s.extRx()
	if s.ext.editSkillKey == item.Key {
		s.ext.editSkillKey = ""
		s.bumpExt()
		return
	}
	s.ext.editSkillKey = item.Key
	s.ext.editSkillName = item.Name
	s.ext.editSkillPath = item.Path
	s.ext.editSkillBody = ""
	syncExtString(ex.editSkillBody, "")
	s.ext.editSkillLoading = true
	s.bumpExt()
	if s.ctx == nil {
		s.ext.editSkillLoading = false
		s.bumpExt()
		return
	}
	target := item.Path
	go func() {
		var body string
		err := s.client.Call(s.ctx, "extensions.skill.read", "", app.SkillContentParams{Path: target}, &body)
		s.post(func() {
			if s.ext.editSkillKey != item.Key {
				return
			}
			s.ext.editSkillLoading = false
			if err != nil {
				s.pushErrorToast(err.Error())
				s.bumpExt()
				return
			}
			s.ext.editSkillBody = body
			syncExtString(ex.editSkillBody, body)
			s.bumpExt()
		})
	}()
}

func (s *desktop) saveSkillEditor() {
	if s.ext.editSkillPath == "" || s.writes == nil {
		return
	}
	s.ext.editSkillSaving = true
	s.ext.err = ""
	s.bumpExt()
	var ok bool
	s.callQuiet("extensions.skill.save_content", app.SkillContentParams{
		Path:    s.ext.editSkillPath,
		Content: s.ext.editSkillBody,
	}, &ok, func(err error) {
		s.ext.editSkillSaving = false
		if err != nil {
			s.pushErrorToast(err.Error())
			s.bumpExt()
			return
		}
		s.pushSaveToast(s.tr("Saved SKILL.md"))
		s.bumpExt()
		s.loadExtensions(true)
		s.invalidateComposerCommands()
	})
}

func (s *desktop) deleteManagedSkill(item domain.SkillItem) {
	if s.writes == nil {
		return
	}
	s.ext.saving = true
	s.bumpExt()
	var st domain.ExtensionsState
	s.callQuiet("extensions.skill.delete", app.DeleteSkillParams{
		Key:      item.Key,
		Worktree: s.activeExtensionsWorktree(),
	}, &st, func(err error) {
		s.ext.saving = false
		if err != nil {
			s.pushErrorToast(err.Error())
			s.bumpExt()
			return
		}
		s.ext.state = st
		if s.ext.editSkillKey == item.Key {
			s.ext.editSkillKey = ""
		}
		s.pushSaveToast(s.tr("Skill removed"))
		s.invalidateComposerCommands()
		s.bumpExt()
	})
}

func (s *desktop) openMCPFormForNew() {
	ex := s.extRx()
	s.ext.mcpFormOpen = true
	s.ext.mcpFormMode = 0
	s.ext.mcpEditingID = ""
	s.ext.mcpID = ""
	s.ext.mcpName = ""
	s.ext.mcpTransport = 0
	s.ext.mcpCommand = ""
	s.ext.mcpArgs = ""
	s.ext.mcpCwd = ""
	s.ext.mcpEnvText = ""
	s.ext.mcpURL = ""
	s.ext.mcpHeadersText = ""
	s.ext.mcpBearerEnv = ""
	s.ext.mcpJSONText = ""
	syncExtString(ex.mcpID, "")
	syncExtString(ex.mcpName, "")
	syncExtString(ex.mcpCommand, "")
	syncExtString(ex.mcpArgs, "")
	syncExtString(ex.mcpCwd, "")
	syncExtString(ex.mcpEnvText, "")
	syncExtString(ex.mcpURL, "")
	syncExtString(ex.mcpHeadersText, "")
	syncExtString(ex.mcpBearerEnv, "")
	syncExtString(ex.mcpJSONText, "")
	s.bumpExt()
}

func (s *desktop) openMCPFormForEdit(cfg domain.MCPServerConfig) {
	ex := s.extRx()
	s.ext.mcpFormOpen = true
	s.ext.mcpFormMode = 0
	s.ext.mcpEditingID = cfg.ID
	s.ext.mcpID = cfg.ID
	s.ext.mcpName = cfg.Name
	if cfg.Transport == domain.MCPTransportHTTP {
		s.ext.mcpTransport = 1
	} else {
		s.ext.mcpTransport = 0
	}
	s.ext.mcpCommand = cfg.Command
	s.ext.mcpArgs = formatArgTokens(cfg.Args)
	s.ext.mcpCwd = cfg.Cwd
	s.ext.mcpEnvText = formatKVMapLines(cfg.Env)
	s.ext.mcpURL = cfg.URL
	s.ext.mcpHeadersText = formatKVMapLines(cfg.Headers)
	s.ext.mcpBearerEnv = cfg.BearerTokenEnv
	syncExtString(ex.mcpID, s.ext.mcpID)
	syncExtString(ex.mcpName, s.ext.mcpName)
	syncExtString(ex.mcpCommand, s.ext.mcpCommand)
	syncExtString(ex.mcpArgs, s.ext.mcpArgs)
	syncExtString(ex.mcpCwd, s.ext.mcpCwd)
	syncExtString(ex.mcpEnvText, s.ext.mcpEnvText)
	syncExtString(ex.mcpURL, s.ext.mcpURL)
	syncExtString(ex.mcpHeadersText, s.ext.mcpHeadersText)
	syncExtString(ex.mcpBearerEnv, s.ext.mcpBearerEnv)
	s.bumpExt()
}

func formatArgTokens(args []string) string {
	parts := make([]string, 0, len(args))
	for _, a := range args {
		if strings.ContainsAny(a, " \t\"'") {
			parts = append(parts, fmt.Sprintf("%q", a))
		} else {
			parts = append(parts, a)
		}
	}
	return strings.Join(parts, " ")
}

func formatKVMapLines(m map[string]string) string {
	if len(m) == 0 {
		return ""
	}
	var vars []domain.EnvVar
	for k, v := range m {
		vars = append(vars, domain.EnvVar{Key: k, Value: v})
	}
	return agent.FormatEnvLines(vars)
}

func parseKVMapLines(raw string) (map[string]string, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return nil, nil
	}
	out := map[string]string{}
	for _, line := range strings.Split(strings.ReplaceAll(trimmed, "\r\n", "\n"), "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		k, v, ok := strings.Cut(line, "=")
		if !ok {
			return nil, fmt.Errorf("expected KEY=VALUE per line, got %q", line)
		}
		k = strings.TrimSpace(k)
		if k == "" {
			return nil, fmt.Errorf("empty key in %q", line)
		}
		out[k] = strings.TrimSpace(v)
	}
	return out, nil
}

func (s *desktop) saveMCPForm() {
	s.ext.err = ""
	if s.ext.mcpFormMode == 1 {
		s.importMCPFromJSON()
		return
	}
	id := strings.TrimSpace(s.ext.mcpID)
	if id == "" {
		s.pushWarningToast(s.tr("MCP server ID is required"))
		return
	}
	cfg := domain.MCPServerConfig{
		ID:      id,
		Name:    strings.TrimSpace(s.ext.mcpName),
		Origin:  domain.OriginKephal,
		Enabled: true,
	}
	if cfg.Name == "" {
		cfg.Name = id
	}
	if s.ext.mcpTransport == 1 {
		cfg.Transport = domain.MCPTransportHTTP
		cfg.URL = strings.TrimSpace(s.ext.mcpURL)
		cfg.BearerTokenEnv = strings.TrimSpace(s.ext.mcpBearerEnv)
		hdrs, err := parseKVMapLines(s.ext.mcpHeadersText)
		if err != nil {
			s.pushWarningToast(err.Error())
			return
		}
		cfg.Headers = hdrs
	} else {
		cfg.Transport = domain.MCPTransportStdio
		cfg.Command = strings.TrimSpace(s.ext.mcpCommand)
		args, err := agent.SplitArgs(s.ext.mcpArgs)
		if err != nil {
			s.pushWarningToast(err.Error())
			return
		}
		cfg.Args = args
		cfg.Cwd = strings.TrimSpace(s.ext.mcpCwd)
		envMap, err := parseKVMapLines(s.ext.mcpEnvText)
		if err != nil {
			s.pushWarningToast(err.Error())
			return
		}
		cfg.Env = envMap
	}

	next := s.ext.state.Settings.Clone()
	replaced := false
	for i := range next.MCPServers {
		if strings.EqualFold(next.MCPServers[i].ID, s.ext.mcpEditingID) || strings.EqualFold(next.MCPServers[i].ID, cfg.ID) {
			cfg.Runtimes = next.MCPServers[i].Runtimes
			cfg.Enabled = next.MCPServers[i].Enabled
			if s.ext.mcpEditingID == "" {
				cfg.Enabled = true
			}
			next.MCPServers[i] = cfg
			replaced = true
			break
		}
	}
	if !replaced {
		next.MCPServers = append(next.MCPServers, cfg)
	}
	s.ext.mcpFormOpen = false
	s.saveExtensionSettings(next, s.tr("MCP server saved"))
}

func (s *desktop) importMCPFromJSON() {
	ex := s.extRx()
	raw := strings.TrimSpace(s.ext.mcpJSONText)
	if raw == "" {
		s.pushWarningToast(s.tr("Paste a valid MCP JSON snippet first"))
		return
	}
	if s.writes == nil {
		return
	}
	s.ext.saving = true
	s.bumpExt()
	var st domain.ExtensionsState
	s.callQuiet("extensions.mcp.import_json", app.ImportMCPJSONParams{
		JSON:     raw,
		Worktree: s.activeExtensionsWorktree(),
	}, &st, func(err error) {
		s.ext.saving = false
		if err != nil {
			s.pushErrorToast(err.Error())
			s.bumpExt()
			return
		}
		s.ext.state = st
		s.ext.mcpFormOpen = false
		s.ext.mcpJSONText = ""
		syncExtString(ex.mcpJSONText, "")
		s.pushSaveToast(s.tr("Imported MCP servers from JSON"))
		s.bumpExt()
	})
}

func (s *desktop) deleteManagedMCP(id string) {
	next := s.ext.state.Settings.Clone()
	kept := make([]domain.MCPServerConfig, 0, len(next.MCPServers))
	for _, srv := range next.MCPServers {
		if strings.EqualFold(srv.ID, id) {
			continue
		}
		kept = append(kept, srv)
	}
	next.MCPServers = kept
	delete(s.ext.mcpProbes, strings.ToLower(id))
	s.saveExtensionSettings(next, s.tr("MCP server removed"))
}

func (s *desktop) probeMCPItem(cfg domain.MCPServerConfig) {
	if s.ctx == nil {
		return
	}
	s.ensureExtensionsMaps()
	key := strings.ToLower(cfg.ID)
	if s.ext.mcpProbing[key] {
		return
	}
	s.ext.mcpProbing[key] = true
	s.bumpExt()
	go func() {
		var res domain.MCPProbeResult
		err := s.client.Call(s.ctx, "extensions.probe_mcp", "", cfg, &res)
		s.post(func() {
			delete(s.ext.mcpProbing, key)
			if err != nil {
				res = domain.MCPProbeResult{OK: false, Error: err.Error()}
			}
			s.ext.mcpProbes[key] = res
			if res.OK {
				if s.isZH() {
					s.pushSaveToast(fmt.Sprintf("MCP「%s」测试通过 · %d 个工具 · %dms", cfg.ID, res.ToolCount, res.LatencyMs))
				} else {
					s.pushSaveToast(fmt.Sprintf("MCP %q healthy · %d tools · %dms", cfg.ID, res.ToolCount, res.LatencyMs))
				}
			} else if res.Error != "" {
				s.pushErrorToast(fmt.Sprintf("MCP %s: %s", cfg.ID, res.Error))
			}
			s.bumpExt()
		})
	}()
}

func (s *desktop) importHostSkillCandidate(cand domain.HostSkillCandidate) {
	if s.writes == nil || s.ext.hostImporting[cand.Key] {
		return
	}
	s.ensureExtensionsMaps()
	s.ext.hostImporting[cand.Key] = true
	s.bumpExt()
	var st domain.ExtensionsState
	s.callQuiet("extensions.skill.import", app.ImportSkillParams{
		SourceDir:  cand.Path,
		Origin:     cand.Origin,
		IntoShared: false,
		Worktree:   s.activeExtensionsWorktree(),
	}, &st, func(err error) {
		delete(s.ext.hostImporting, cand.Key)
		if err != nil {
			s.pushErrorToast(err.Error())
			s.bumpExt()
			return
		}
		s.ext.state = st
		s.pushSaveToast(fmt.Sprintf(s.tr("Imported skill %s"), cand.Name))
		s.invalidateComposerCommands()
		s.bumpExt()
	})
}

func (s *desktop) importHostMCPCandidate(cand domain.HostMCPCandidate) {
	if s.writes == nil {
		return
	}
	next := s.ext.state.Settings.Clone()
	cfg := cand.Config.Clone()
	cfg.Enabled = true
	replaced := false
	for i := range next.MCPServers {
		if strings.EqualFold(next.MCPServers[i].ID, cfg.ID) {
			next.MCPServers[i] = cfg
			replaced = true
			break
		}
	}
	if !replaced {
		next.MCPServers = append(next.MCPServers, cfg)
	}
	s.saveExtensionSettings(next, fmt.Sprintf(s.tr("Imported MCP %s"), cfg.ID))
}

func (s *desktop) extensionsEnabledBadge() string {
	if !s.ext.loaded {
		return ""
	}
	n := 0
	for _, sk := range s.ext.state.Skills {
		if sk.Enabled {
			n++
		}
	}
	for _, m := range s.ext.state.MCPs {
		if m.Config.Enabled {
			n++
		}
	}
	for _, pl := range s.ext.state.Plugins {
		if pl.Enabled {
			n++
		}
	}
	for _, hk := range s.ext.state.Hooks {
		if hk.Config.Enabled {
			n++
		}
	}
	if n == 0 {
		return ""
	}
	return fmt.Sprint(n)
}

// --- Settings Tab 6: Unified Extensions (Skills, MCP, Plugins, Hooks + Clean Startup Isolation) ---

func (s *desktop) agentFilterDisplayName() string {
	if s.ext.agentFilterRT == "" {
		return s.tr("All agents")
	}
	return runtimeName(s.ext.agentFilterRT)
}

func (s *desktop) skillMatchesAgentFilter(sk domain.SkillItem) bool {
	if s.ext.agentFilterRT == "" {
		return true
	}
	return sk.Enabled && domain.RuntimeFilterAllows(sk.Runtimes, s.ext.agentFilterRT)
}

func (s *desktop) mcpMatchesAgentFilter(item domain.MCPItem) bool {
	if s.ext.agentFilterRT == "" {
		return true
	}
	return item.Config.Enabled && domain.RuntimeFilterAllows(item.Config.Runtimes, s.ext.agentFilterRT)
}

func (s *desktop) pluginMatchesAgentFilter(pl domain.PluginItem) bool {
	if s.ext.agentFilterRT == "" {
		return true
	}
	return pl.Enabled && domain.RuntimeFilterAllows(pl.Runtimes, s.ext.agentFilterRT)
}

func (s *desktop) hookMatchesAgentFilter(item domain.HookItem) bool {
	if s.ext.agentFilterRT == "" {
		return true
	}
	return item.Config.Enabled &&
		domain.HookEventSupportsRuntime(item.Config.Event, s.ext.agentFilterRT) &&
		domain.RuntimeFilterAllows(item.Config.Runtimes, s.ext.agentFilterRT)
}

func (s *desktop) settingsExtensionsPage(narrow func() bool) {
	rx := s.rxInit()
	isNarrow := func() bool { return narrow != nil && narrow() }
	s.ensureExtensionsMaps()

	// Kick off initial load & drain s.ext.err into error toasts safely outside view body.
	ui.Watch(func() bool {
		_ = rx.extRev.Get()
		return !s.ext.loaded && !s.ext.loading
	}, func(needLoad, _ bool) {
		if needLoad {
			s.ensureExtensionsInit()
		}
	})
	ui.Watch(func() string {
		_ = rx.extRev.Get()
		return s.ext.err
	}, func(errMsg, _ string) {
		if errMsg != "" {
			s.ext.err = ""
			s.pushErrorToast(errMsg)
		}
	})
	ui.Watch(func() string {
		_ = rx.extRev.Get()
		return s.ext.agentFilterRT
	}, func(rt, _ string) {
		if rt != "" && !domain.IsKnownRuntime(rt) {
			s.ext.agentFilterRT = ""
			s.bumpExt()
		}
	})

	ui.Dynamic(func() {
		p := s.pal()
		_ = rx.language.Get()
		_ = rx.extRev.Get()
		s.settingsPageHeader(p, s.tr("Extensions"),
			s.tr("Manage cross-agent skills, MCP servers, plugins, and lifecycle hooks with clean startup isolation."), func() {
				settingsGlassButton(p, "ext-refresh-btn", s.tr("Refresh"), kubai.RefreshCw(), false, s.ext.loading, false, func() {
					s.loadExtensionsWithToast(true, true)
				})
			})
	})

	// Clean Startup Isolation Card + Scalable Agent Lens Filter Bar
	s.settingsCleanStartupCard(isNarrow)

	// Segmented Sub-Tab Switcher (Skills | MCP | Plugins | Hooks | Host Import)
	subTabMemo := ui.NewMemo(func() int {
		_ = rx.extRev.Get()
		t := s.ext.subTab
		if t < 0 || t >= 5 {
			t = 0
		}
		return t
	})

	type tabCounts struct {
		skills, mcps, plugins, hooks, host int
		lang                               string
	}
	tabCountsMemo := ui.NewMemo(func() tabCounts {
		_ = rx.extRev.Get()
		lang := rx.language.Get()
		var out tabCounts
		out.lang = lang
		for _, sk := range s.ext.state.Skills {
			if s.skillMatchesAgentFilter(sk) {
				out.skills++
			}
		}
		for _, item := range s.ext.state.MCPs {
			if s.mcpMatchesAgentFilter(item) {
				out.mcps++
			}
		}
		for _, pl := range s.ext.state.Plugins {
			if s.pluginMatchesAgentFilter(pl) {
				out.plugins++
			}
		}
		for _, hk := range s.ext.state.Hooks {
			if s.hookMatchesAgentFilter(hk) {
				out.hooks++
			}
		}
		out.host = len(s.ext.state.HostSkills) + len(s.ext.state.HostMCPs) + len(s.ext.state.HostPlugins) + len(s.ext.state.HostHooks)
		return out
	})

	ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(12), style.Wrap(true)).Children(func() {
		ui.Dynamic(func() {
			tc := tabCountsMemo.Get()
			tabLabels := []string{
				fmt.Sprintf("%s (%d)", s.tr("Skills"), tc.skills),
				fmt.Sprintf("MCP (%d)", tc.mcps),
				fmt.Sprintf("%s (%d)", s.tr("Plugins"), tc.plugins),
				fmt.Sprintf("%s (%d)", s.tr("Hooks"), tc.hooks),
				fmt.Sprintf("%s (%d)", s.tr("Host import"), tc.host),
			}
			settingsGlassSegmented(s.pal, "ext-subtab", tabLabels, subTabMemo.Get, func(idx int) {
				s.ext.subTab = idx
				s.setExtAgentScopePop("", false)
				if idx == 4 && tc.host == 0 {
					s.loadExtensions(true)
				}
			})
		})
		ui.Spacer()
		ui.Dynamic(func() {
			p := s.pal()
			_ = rx.language.Get()
			tab := subTabMemo.Get()
			switch tab {
			case 0:
				settingsGlassButton(p, "ext-new-skill-btn", s.tr("New skill"), kubai.Plus(), true, false, false, func() {
					s.ext.createSkillOpen = !s.ext.createSkillOpen
					s.bumpExt()
				})
			case 1:
				settingsGlassButton(p, "ext-new-mcp-btn", s.tr("Add MCP server"), kubai.Plus(), true, false, false, func() {
					if s.ext.mcpFormOpen {
						s.ext.mcpFormOpen = false
						s.bumpExt()
					} else {
						s.openMCPFormForNew()
					}
				})
			case 2:
				ui.Row().Style(style.Gap(6), style.Align(style.Center), style.Wrap(true)).Children(func() {
					settingsGlassButton(p, "ext-open-pi-market-btn", s.trPair("Pi Market", "Pi 插件市场"), kubai.Sparkles(), true, false, false, func() {
						s.openPiPluginsPage(2)
					})
					piLbl := s.trPair("Install Pi plugin", "安装 Pi 插件")
					settingsGlassButton(p, "ext-install-pi-plugin-btn", piLbl, kubai.Puzzle(), false, false, false, func() {
						s.ext.installPiPluginOpen = !s.ext.installPiPluginOpen
						if s.ext.installPiPluginOpen {
							s.ext.createScriptPluginOpen = false
							s.ext.importPluginOpen = false
						}
						s.bumpExt()
					})
					settingsGlassButton(p, "ext-new-script-plugin-btn", s.tr("New JS/TS plugin"), kubai.Plus(), false, false, false, func() {
						s.ext.createScriptPluginOpen = !s.ext.createScriptPluginOpen
						if s.ext.createScriptPluginOpen {
							s.ext.importPluginOpen = false
							s.ext.installPiPluginOpen = false
						}
						s.bumpExt()
					})
					settingsGlassButton(p, "ext-imp-plugin-btn", s.tr("Import plugin"), kubai.Download(), false, false, false, func() {
						s.ext.importPluginOpen = !s.ext.importPluginOpen
						if s.ext.importPluginOpen {
							s.ext.createScriptPluginOpen = false
							s.ext.installPiPluginOpen = false
						}
						s.bumpExt()
					})
				})
			case 3:
				settingsGlassButton(p, "ext-new-hook-btn", s.tr("Add hook"), kubai.Plus(), true, false, false, func() {
					if s.ext.hookFormOpen {
						s.ext.hookFormOpen = false
						s.bumpExt()
					} else {
						s.openHookFormForNew()
					}
				})
			}
		})
	})

	subStage := ui.Column().Key("ext-substage").Style(style.Width(style.Fill), style.Gap(14))
	s.applyTabContentReveal(
		subStage,
		"ext-sub-anim",
		func() string { return fmt.Sprintf("ext:%d", subTabMemo.Get()) },
		subTabMemo.Get,
		settingsSubRevealDur,
		16,
		true,
		s.reduceMotion,
	)
	subStage.Children(func() {
		ui.Dynamic(func() {
			switch subTabMemo.Get() {
			case 0:
				s.settingsSkillsSection(isNarrow)
			case 1:
				s.settingsMCPSection(isNarrow)
			case 2:
				s.settingsPluginsSection(isNarrow)
			case 3:
				s.settingsHooksSection(isNarrow)
			case 4:
				s.settingsHostImportSection(isNarrow)
			}
		})
	})
}

func (s *desktop) settingsCleanStartupCard(narrow func() bool) {
	_ = narrow
	rx := s.rxInit()
	runtimes := domain.RegisteredRuntimes()

	lastLensRT := ui.NewSignal(s.ext.agentFilterRT)
	ui.Watch(func() string {
		_ = rx.extRev.Get()
		return s.ext.agentFilterRT
	}, func(rt, _ string) {
		if rt != "" {
			lastLensRT.Set(rt)
		}
	})

	ui.Dynamic(func() {
		p := s.pal()
		_ = rx.language.Get()
		s.settingsFlatGroup(p, "", func() {
			s.settingsFlatRow(p,
				s.tr("Clean startup isolation"),
				s.tr("Only load each agent's built-in system capabilities, enabled shared-folder items, and managed extensions. Private host CLI directories stay isolated until imported."),
				true,
				func() {
					nebulaToggleSwitch(
						s.pal, "ext-clean-startup-toggle", s.trSig("Clean startup isolation"),
						func() bool { _ = rx.extRev.Get(); return s.ext.state.Settings.IsCleanStartupEnabled() },
						func() bool { _ = rx.extRev.Get(); return s.ext.saving },
						func(next bool) { s.toggleCleanStartup(next) },
					)
				})

			// Scalable Agent Lens Bar: compact pills for N registered agents
			lensWrap := ui.Column().Key("ext-lens-wrap").Style(style.Width(style.Fill), style.Padding(10, 16, 12, 16), style.Gap(8))
			lensWrap.Children(func() {
				ui.Row().Style(style.Width(style.Fill), style.Gap(6), style.Wrap(true), style.Align(style.Center)).Children(func() {
					// "All agents" lens reset pill
					allActive := func() bool { _ = rx.extRev.Get(); return s.ext.agentFilterRT == "" }
					allColFn := func() style.Color {
						pal := s.pal()
						if allActive() {
							return pal.Accent
						}
						return pal.TextMuted
					}
					allBtn := ui.ButtonBase().Key("ext-lens-all").Label(s.trSig("All agents")).Style(
						style.Height(28), style.Padding(0, 10), style.Gap(5), style.Radius(8),
						style.Align(style.Center), style.Cursor(style.CursorPointer), style.BorderWidth(1),
						style.Dynamic(func() style.Attr {
							pal := s.pal()
							if allActive() {
								return style.Of(
									style.Background(pal.AccentSurface),
									style.BorderColor(pal.Accent.Alpha(0.36)),
									pal.TransitionAttr,
								)
							}
							return style.Of(
								style.Background(settingsGlassTint(pal, 0.44, 0.34)),
								style.BorderColor(pal.BorderSubtle),
								style.Hover(
									style.Background(settingsGlassHoverBg(pal)),
									style.BorderColor(settingsGlassHoverBorder(pal)),
								),
								pal.TransitionAttr,
							)
						}),
					)
					allBtn.Children(func() {
						ui.Icon(kubai.Globe()).Style(style.FontSize(12.5), style.TextColor(allColFn), style.NoShrink(true))
						ui.Text(s.trSig("All agents")).Style(style.FontSize(12), style.FontWeight(520), style.TextColor(allColFn), style.SingleLine(true))
					}).OnClick(func() {
						s.ext.agentFilterRT = ""
						s.setExtAgentScopePop("", false)
					})

					// Compact per-agent pills
					for _, desc := range runtimes {
						rt := desc.ID
						descName := desc.Name
						isAct := func() bool { _ = rx.extRev.Get(); return s.ext.agentFilterRT == rt }
						pill := ui.ButtonBase().Key("ext-rt-sum-"+rt).Label(descName).Style(
							style.Height(28), style.Padding(0, 9), style.Gap(6), style.Radius(8),
							style.Align(style.Center), style.Cursor(style.CursorPointer), style.BorderWidth(1),
							style.Dynamic(func() style.Attr {
								pal := s.pal()
								if isAct() {
									return style.Of(
										style.Background(pal.AccentSurface),
										style.BorderColor(pal.Accent.Alpha(0.40)),
										pal.TransitionAttr,
									)
								}
								return style.Of(
									style.Background(settingsGlassTint(pal, 0.44, 0.34)),
									style.BorderColor(pal.BorderSubtle),
									style.Hover(
										style.Background(settingsGlassHoverBg(pal)),
										style.BorderColor(settingsGlassHoverBorder(pal)),
									),
									pal.TransitionAttr,
								)
							}),
						)
						pill.Children(func() {
							runtimeLogo(rt, 14)
							ui.Text(runtimeShortName(rt)).Style(
								style.FontSize(12), style.FontWeight(560),
								style.TextColor(func() style.Color {
									pal := s.pal()
									if isAct() {
										return pal.Accent
									}
									return pal.Text
								}),
								style.SingleLine(true),
							)
							ui.Text(func() string {
								_ = rx.extRev.Get()
								sum := s.ext.state.Summaries[rt]
								return fmt.Sprintf("%d", sum.EnabledSkillCount+sum.EnabledMCPCount+sum.EnabledPluginCount+sum.EnabledHookCount)
							}).Style(
								style.Font(func() string { return s.pal().CodeFont }),
								style.FontFeatures("tnum"), style.FontSize(11), style.FontWeight(560),
								style.TextColor(func() style.Color {
									pal := s.pal()
									if isAct() {
										return pal.Accent
									}
									return pal.TextMuted
								}),
								style.SingleLine(true),
							)
						}).OnClick(func() {
							if s.ext.agentFilterRT == rt {
								s.ext.agentFilterRT = ""
							} else {
								s.ext.agentFilterRT = rt
							}
							s.setExtAgentScopePop("", false)
						})
					}
				})

				// Per-agent live breakdown strip when inspecting a specific agent (smooth disclosure)
				s.animatedDisclosure("ext-lens-detail-fold", func() bool {
					_ = rx.extRev.Get()
					return s.ext.agentFilterRT != ""
				}, s.reduceMotion, func() {
					ui.Dynamic(func() {
						_ = rx.extRev.Get()
						_ = rx.language.Get()
						rt := s.ext.agentFilterRT
						if rt == "" {
							rt = lastLensRT.Get()
						}
						if rt == "" {
							return
						}
						sum := s.ext.state.Summaries[rt]
						ui.Row().Key("ext-lens-detail-"+rt).Style(
							style.Width(style.Fill), style.Padding(7, 11), style.Gap(8), style.Radius(8),
							style.Align(style.Center), style.Wrap(true), style.BorderWidth(1),
							style.Background(s.palColor(func(pal palette) style.Color { return pal.AccentSurface.Alpha(0.55) })),
							style.BorderColor(s.palColor(func(pal palette) style.Color { return pal.Accent.Alpha(0.24) })),
						).Children(func() {
							runtimeLogo(rt, 14)
							ui.Text(fmt.Sprintf(s.tr("Active for %s"), runtimeName(rt))).Style(
								style.FontSize(11.5), style.FontWeight(600),
								style.TextColor(s.palColor(func(pal palette) style.Color { return pal.Accent })),
								style.SingleLine(true),
							)
							ui.Text(fmt.Sprintf(s.tr("%d skills · %d MCP · %d plugins · %d hooks"),
								sum.EnabledSkillCount, sum.EnabledMCPCount, sum.EnabledPluginCount, sum.EnabledHookCount)).Style(
								style.Font(func() string { return s.pal().CodeFont }),
								style.FontFeatures("tnum"), style.FontSize(11.5),
								style.TextColor(s.palColor(func(pal palette) style.Color { return pal.TextMuted })),
								style.SingleLine(true),
							)
							ui.Spacer()
							clr := ui.ButtonBase().Key("ext-lens-clear").Label(s.trSig("Show all agents")).Style(
								style.Height(22), style.Padding(0, 8), style.Radius(6),
								style.Align(style.Center), style.Cursor(style.CursorPointer),
								style.Dynamic(func() style.Attr {
									pal := s.pal()
									return style.Of(
										style.Hover(style.Background(settingsGlassHoverBg(pal))),
										pal.TransitionAttr,
									)
								}),
							)
							clr.Children(func() {
								ui.Text(s.trSig("Show all agents")).Style(
									style.FontSize(11), style.FontWeight(560),
									style.TextColor(s.palColor(func(pal palette) style.Color { return pal.Accent })),
									style.SingleLine(true),
								)
							}).OnClick(func() {
								s.ext.agentFilterRT = ""
								s.bumpExt()
							})
						})
					})
				})
			})
		})
	})
}

func (s *desktop) settingsSkillsSection(narrow func() bool) {
	rx := s.rxInit()
	ex := s.extRx()

	// Optional Create Skill inline frosted card (smooth disclosure)
	s.animatedDisclosure("ext-create-skill-fold", func() bool {
		_ = rx.extRev.Get()
		return s.ext.createSkillOpen
	}, s.reduceMotion, func() {
		s.settingsCreateSkillCard()
	})

	// Optional SKILL.md inline viewer/editor (smooth disclosure)
	s.animatedDisclosure("ext-edit-skill-fold", func() bool {
		_ = rx.extRev.Get()
		return s.ext.editSkillKey != ""
	}, s.reduceMotion, func() {
		s.settingsSkillEditorCard()
	})

	// Search + Origin Filter Bar (kept mounted outside filtered list so typing never loses focus!)
	ui.Row().Style(style.Width(style.Fill), style.Gap(10), style.Align(style.Center), style.Wrap(true)).Children(func() {
		box := ui.Row().Style(style.Grow(1), style.MinWidth(200), style.Height(32), style.Padding(0, 10), style.Gap(7), style.Align(style.Center))
		styleGlassField(box, s.pal, nil).Children(func() {
			ui.Icon(kubai.Search()).Style(
				style.FontSize(13),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted })),
				style.NoShrink(true),
			)
			glassTextInput(s.pal, ex.skillQuery).
				Placeholder(s.trSig("Filter skills…")).
				OnChange(func() {
					s.ext.skillQuery = ex.skillQuery.Peek()
				}).
				Key("ext-skill-search").
				Label(s.trSig("Filter skills…")).
				FocusRing(false).
				Style(
					style.PlaceholderColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
					style.Grow(1), style.MinWidth(0), style.FontSize(12.5),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
				)
			ui.Show(func() bool { return ex.skillQuery.Get() != "" }, func() {
				clr := ui.ButtonBase().Key("ext-skill-search-clr").Label(s.trSig("Clear search")).Style(
					style.Width(18), style.Height(18), style.Radius(9),
					style.Align(style.Center), style.Justify(style.Center), style.Cursor(style.CursorPointer),
				)
				clr.Children(func() {
					ui.Icon(kubai.X()).Style(
						style.FontSize(11),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
					)
				}).OnClick(func() {
					s.ext.skillQuery = ""
					ex.skillQuery.Set("")
				})
			})
		})
		ui.Dynamic(func() {
			_ = rx.language.Get()
			settingsGlassSegmented(s.pal, "ext-skill-filter", []string{
				s.tr("All"), s.tr("Enabled"), s.tr("Shared folder"), s.tr("Managed"),
			}, func() int {
				_ = rx.extRev.Get()
				return s.ext.skillFilter
			}, func(idx int) {
				s.ext.skillFilter = idx
				s.bumpExt()
			})
		})
	})

	// Filtered Skills List
	ui.Dynamic(func() {
		p := s.pal()
		_ = rx.extRev.Get()
		_ = rx.language.Get()
		isN := narrow != nil && narrow()
		q := strings.ToLower(strings.TrimSpace(ex.skillQuery.Get()))

		var filtered []domain.SkillItem
		for _, sk := range s.ext.state.Skills {
			if !s.skillMatchesAgentFilter(sk) {
				continue
			}
			switch s.ext.skillFilter {
			case 1:
				if !sk.Enabled {
					continue
				}
			case 2:
				if sk.Origin != domain.OriginSharedAgents && sk.Origin != domain.OriginProjectAgents {
					continue
				}
			case 3:
				if sk.Origin == domain.OriginSharedAgents || sk.Origin == domain.OriginProjectAgents {
					continue
				}
			}
			if q != "" && !strings.Contains(strings.ToLower(sk.Name), q) &&
				!strings.Contains(strings.ToLower(sk.Description), q) {
				continue
			}
			filtered = append(filtered, sk)
		}

		s.settingsFlatGroup(p, fmt.Sprintf(s.tr("Skills (%d)"), len(filtered)), func() {
			if len(filtered) == 0 {
				ui.Column().Style(style.Width(style.Fill), style.Padding(24, 18), style.Align(style.Center), style.Gap(6)).Children(func() {
					ui.Icon(kubai.Sparkles()).Style(
						style.FontSize(20),
						style.TextColor(s.palColor(func(pal palette) style.Color { return pal.TextSubtle })),
					)
					if s.ext.agentFilterRT != "" && q == "" {
						ui.Text(fmt.Sprintf(s.tr("No items active for %s"), s.agentFilterDisplayName())).Style(
							style.FontSize(13), style.FontWeight(560),
							style.TextColor(s.palColor(func(pal palette) style.Color { return pal.TextMuted })),
						)
						settingsGlassButton(p, "ext-skill-lens-reset", s.tr("Show all agents"), nil, false, false, false, func() {
							s.ext.agentFilterRT = ""
							s.bumpExt()
						})
					} else {
						ui.Text(s.tr("No matching skills")).Style(
							style.FontSize(13), style.FontWeight(560),
							style.TextColor(s.palColor(func(pal palette) style.Color { return pal.TextMuted })),
						)
						ui.Text(s.tr("Create a new skill or import existing skills from your host CLIs.")).Style(
							style.FontSize(12),
							style.TextColor(s.palColor(func(pal palette) style.Color { return pal.TextSubtle })),
						)
					}
				})
				return
			}
			limit := min(len(filtered), 80)
			for idx := 0; idx < limit; idx++ {
				sk := filtered[idx]
				s.settingsSkillRow(p, sk, idx < limit-1 || len(filtered) > limit, isN)
			}
			if len(filtered) > limit {
				ui.Row().Style(style.Width(style.Fill), style.Padding(10, 16), style.Justify(style.Center)).Children(func() {
					ui.Text(fmt.Sprintf(s.tr("%d more items — type to filter"), len(filtered)-limit)).Style(
						style.FontSize(11.5),
						style.TextColor(s.palColor(func(pal palette) style.Color { return pal.TextSubtle })),
					)
				})
			}
		})
	})
}

func (s *desktop) settingsSkillRow(p palette, sk domain.SkillItem, dividerBelow, narrow bool) {
	rx := s.rxInit()
	isEditing := s.ext.editSkillKey == sk.Key
	ui.Column().Key("ext-skill-row-" + sk.Key).Style(style.Width(style.Fill)).Children(func() {
		rowAttrs := []style.Attr{style.Width(style.Fill), style.Padding(11, 16), style.Gap(12), style.Align(style.Center)}
		if narrow {
			rowAttrs = append(rowAttrs, style.Wrap(true))
		}
		ui.Row().Style(rowAttrs...).Children(func() {
			ui.Column().Style(style.Grow(1), style.MinWidth(180), style.Gap(3)).Children(func() {
				ui.Row().Style(style.Gap(7), style.Align(style.Center), style.Wrap(true)).Children(func() {
					ui.Text(sk.Name).Style(
						style.FontSize(13), style.FontWeight(580),
						style.TextColor(func() style.Color {
							pal := s.pal()
							if !sk.Enabled {
								return pal.TextMuted
							}
							return pal.Text
						}),
						style.SingleLine(true),
					)
					s.extensionOriginBadge(p, sk.Origin)
				})
				if sk.Description != "" {
					ui.Text(sk.Description).Style(
						style.FontSize(11.5), style.LineHeight(1.4),
						style.TextColor(s.palColor(func(pal palette) style.Color { return pal.TextMuted })),
						style.MaxLines(2),
					)
				}
			})

			// Compact Agent Scope selector + actions + main switch
			ui.Row().Style(style.Gap(6), style.Align(style.Center), style.NoShrink(true)).Children(func() {
				if sk.Enabled {
					s.agentScopeSelector(p, "sk-"+sk.Key, sk.Runtimes, nil, func(rt string) {
						s.toggleSkillRuntime(sk, rt)
					}, func() {
						s.resetSkillRuntimes(sk)
					})
				}

				editBtn := ui.ButtonBase().Key("ext-skill-edit-"+sk.Key).Label(s.trSig("Inspect SKILL.md")).Style(
					style.Width(26), style.Height(26), style.Radius(7),
					style.Align(style.Center), style.Justify(style.Center),
					style.Cursor(style.CursorPointer), style.BorderWidth(1),
					style.Dynamic(func() style.Attr {
						pal := s.pal()
						if isEditing {
							return style.Of(
								style.Background(pal.AccentSurface),
								style.BorderColor(pal.Accent.Alpha(0.35)),
								pal.TransitionAttr,
							)
						}
						return style.Of(
							style.Background(style.Transparent),
							style.BorderColor(style.Transparent),
							style.Hover(
								style.Background(settingsGlassHoverBg(pal)),
								style.BorderColor(settingsGlassHoverBorder(pal)),
							),
							pal.TransitionAttr,
						)
					}),
				)
				editBtn.Children(func() {
					ui.Icon(kubai.FileText()).Style(
						style.FontSize(13),
						style.TextColor(func() style.Color {
							pal := s.pal()
							if isEditing {
								return pal.Accent
							}
							return pal.IconMuted
						}),
					)
				}).OnClick(func() {
					s.openSkillEditor(sk)
				})

				if sk.Origin != domain.OriginSharedAgents && sk.Origin != domain.OriginProjectAgents {
					delBtn := ui.ButtonBase().Key("ext-skill-del-"+sk.Key).Label(s.trSig("Remove")).Style(
						style.Width(26), style.Height(26), style.Radius(7),
						style.Align(style.Center), style.Justify(style.Center),
						style.Cursor(style.CursorPointer), style.BorderWidth(1),
						style.Dynamic(func() style.Attr {
							pal := s.pal()
							return style.Of(
								style.Background(style.Transparent),
								style.BorderColor(style.Transparent),
								style.TextColor(pal.IconMuted),
								style.Hover(
									style.Background(pal.DangerSurface),
									style.BorderColor(pal.Danger.Alpha(0.3)),
									style.TextColor(pal.Danger),
								),
								pal.TransitionAttr,
							)
						}),
					)
					delBtn.Children(func() {
						ui.Icon(kubai.Trash2()).Style(style.FontSize(13))
					}).OnClick(func() {
						s.deleteManagedSkill(sk)
					})
				}

				nebulaToggleSwitch(s.pal, "ext-skill-sw-"+sk.Key, sk.Name, sk.Enabled, func() bool {
					_ = rx.extRev.Get()
					return s.ext.saving
				}, func(next bool) {
					s.toggleSkillEnabled(sk, next)
				})
			})
		})
		if dividerBelow {
			ui.Box().Style(
				style.Width(style.Fill), style.Height(1),
				style.Background(s.palColor(func(pal palette) style.Color { return pal.BorderSubtle })),
			)
		}
	})
}

func (s *desktop) settingsCreateSkillCard() {
	rx := s.rxInit()
	ex := s.extRx()
	ui.Dynamic(func() {
		p := s.pal()
		_ = rx.language.Get()
		s.settingsFlatGroup(p, s.tr("Create new skill"), func() {
			ui.Column().Style(style.Width(style.Fill), style.Padding(14, 16), style.Gap(10)).Children(func() {
				ui.Row().Style(style.Width(style.Fill), style.Gap(10), style.Wrap(true)).Children(func() {
					ui.Column().Style(style.Grow(1), style.MinWidth(180), style.Gap(4)).Children(func() {
						ui.Text(s.trSig("Skill name")).Style(
							style.FontSize(11.5), style.FontWeight(580),
							style.TextColor(s.palColor(func(pal palette) style.Color { return pal.TextMuted })),
						)
						glassFieldInput(s.pal, ex.newSkillName, field.InputProps{
							Placeholder: "e.g. go-release-checklist",
							Variant:     field.InputOutlined,
							Size:        ltheme.Small,
						}).OnChange(func() {
							s.ext.newSkillName = ex.newSkillName.Peek()
						}).Key("ext-new-skill-name").Style(style.FontSize(12.5))
					})
					ui.Column().Style(style.Grow(2), style.MinWidth(240), style.Gap(4)).Children(func() {
						ui.Text(s.trSig("Description")).Style(
							style.FontSize(11.5), style.FontWeight(580),
							style.TextColor(s.palColor(func(pal palette) style.Color { return pal.TextMuted })),
						)
						glassFieldInput(s.pal, ex.newSkillDesc, field.InputProps{
							Placeholder: s.tr("Describe when the agent should activate this skill"),
							Variant:     field.InputOutlined,
							Size:        ltheme.Small,
						}).OnChange(func() {
							s.ext.newSkillDesc = ex.newSkillDesc.Peek()
						}).Key("ext-new-skill-desc").Style(style.FontSize(12.5))
					})
				})
				ui.Column().Style(style.Width(style.Fill), style.Gap(4)).Children(func() {
					ui.Text(s.trSig("Instructions (SKILL.md body)")).Style(
						style.FontSize(11.5), style.FontWeight(580),
						style.TextColor(s.palColor(func(pal palette) style.Color { return pal.TextMuted })),
					)
					glassFieldTextArea(s.pal, ex.newSkillBody, field.TextAreaProps{
						Placeholder: s.tr("Step-by-step workflow instructions for the agent…"),
						Variant:     field.InputOutlined,
						MinRows:     4,
						MaxRows:     8,
					}).OnChange(func() {
						s.ext.newSkillBody = ex.newSkillBody.Peek()
					}).Key("ext-new-skill-body").Style(
						style.Font(func() string { return s.pal().CodeFont }),
						style.FontSize(12),
					)
				})
				ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(10), style.Wrap(true)).Children(func() {
					ui.Text(s.trPairSig(
						"Saved strictly inside Kephal's isolated directory (0-intrusion on local standalone CLIs).",
						"仅保存在 Kephal 独立目录内，0 侵入不影响本地独立 CLI。",
					)).Style(
						style.FontSize(11.5),
						style.TextColor(s.palColor(func(pal palette) style.Color { return pal.TextSubtle })),
					)
					ui.Spacer()
					settingsGlassButton(p, "ext-new-skill-cancel", s.tr("Cancel"), nil, false, false, false, func() {
						s.ext.createSkillOpen = false
						s.bumpExt()
					})
					lobeBtn(s.pal, "ext-new-skill-save", s.trSig("Create"), btnOpts{
						Variant:   action.Primary,
						Size:      ltheme.Small,
						Icon:      kubai.Check(),
						LoadingFn: func() bool { _ = rx.extRev.Get(); return s.ext.saving },
					}).OnClick(s.createNewSkill)
				})
			})
		})
	})
}

func (s *desktop) isManagedSkillEditable(path string) bool {
	dataDir := strings.TrimSpace(s.ext.state.DataDir)
	p := strings.TrimSpace(path)
	if dataDir == "" || p == "" {
		return false
	}
	normData := strings.TrimRight(strings.ReplaceAll(dataDir, "\\", "/"), "/") + "/extensions/"
	normPath := strings.ReplaceAll(p, "\\", "/")
	return strings.HasPrefix(strings.ToLower(normPath), strings.ToLower(normData))
}

func (s *desktop) settingsSkillEditorCard() {
	rx := s.rxInit()
	ex := s.extRx()

	// Rebuild wrapper only when selected skill key / loading / theme / language changes (NOT on keystrokes).
	type editorKey struct {
		key     string
		loading bool
		lang    string
	}
	edKeyMemo := ui.NewMemo(func() editorKey {
		_ = rx.extRev.Get()
		return editorKey{key: s.ext.editSkillKey, loading: s.ext.editSkillLoading, lang: rx.language.Get()}
	})

	ui.Dynamic(func() {
		p := s.pal()
		ek := edKeyMemo.Get()
		editable := s.isManagedSkillEditable(s.ext.editSkillPath)
		s.settingsFlatGroup(p, fmt.Sprintf("%s · %s", s.tr("SKILL.md"), s.ext.editSkillName), func() {
			ui.Column().Style(style.Width(style.Fill), style.Padding(12, 16), style.Gap(8)).Children(func() {
				ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(8)).Children(func() {
					ui.Text(s.ext.editSkillPath).Style(
						style.Font(func() string { return s.pal().CodeFont }),
						style.FontSize(11),
						style.TextColor(s.palColor(func(pal palette) style.Color { return pal.TextSubtle })),
						style.SingleLine(true), style.Grow(1), style.MinWidth(0),
					)
					if !editable {
						ui.Text(s.trPairSig("Read-only (external)", "只读（外部目录）")).Style(
							style.FontSize(11), style.FontWeight(550),
							style.TextColor(s.palColor(func(pal palette) style.Color { return pal.TextMuted })),
							style.Padding(2, 7), style.Radius(999), style.BorderWidth(1),
							style.Background(s.palColor(func(pal palette) style.Color { return settingsGlassTint(pal, 0.44, 0.34) })),
							style.BorderColor(s.palColor(func(pal palette) style.Color { return pal.BorderSubtle })),
							style.SingleLine(true),
						)
					}
					settingsGlassButton(p, "ext-edit-skill-close", s.tr("Close"), kubai.X(), false, false, false, func() {
						s.ext.editSkillKey = ""
						s.bumpExt()
					})
					if editable {
						lobeBtn(s.pal, "ext-edit-skill-save", s.trSig("Save"), btnOpts{
							Variant:   action.Primary,
							Size:      ltheme.Small,
							Icon:      kubai.Check(),
							LoadingFn: func() bool { _ = rx.extRev.Get(); return s.ext.editSkillSaving },
						}).OnClick(s.saveSkillEditor)
					}
				})
				if ek.loading {
					ui.Text(s.trSig("Loading…")).Style(
						style.FontSize(12),
						style.TextColor(s.palColor(func(pal palette) style.Color { return pal.TextMuted })),
						style.Padding(8, 0),
					)
				} else {
					glassFieldTextArea(s.pal, ex.editSkillBody, field.TextAreaProps{
						Variant: field.InputOutlined,
						MinRows: 8,
						MaxRows: 16,
					}).OnChange(func() {
						s.ext.editSkillBody = ex.editSkillBody.Peek()
					}).Key("ext-edit-skill-body").Style(
						style.Font(func() string { return s.pal().CodeFont }),
						style.FontSize(12),
					)
				}
			})
		})
	})
}

func (s *desktop) settingsMCPSection(narrow func() bool) {
	rx := s.rxInit()

	s.animatedDisclosure("ext-mcp-form-fold", func() bool {
		_ = rx.extRev.Get()
		return s.ext.mcpFormOpen
	}, s.reduceMotion, func() {
		s.settingsMCPFormCard()
	})

	ui.Dynamic(func() {
		p := s.pal()
		_ = rx.extRev.Get()
		_ = rx.language.Get()
		isN := narrow != nil && narrow()

		var filtered []domain.MCPItem
		for _, item := range s.ext.state.MCPs {
			if !s.mcpMatchesAgentFilter(item) {
				continue
			}
			filtered = append(filtered, item)
		}

		s.settingsFlatGroup(p, fmt.Sprintf(s.tr("Configured MCP servers (%d)"), len(filtered)), func() {
			if len(filtered) == 0 {
				ui.Column().Style(style.Width(style.Fill), style.Padding(26, 18), style.Align(style.Center), style.Gap(6)).Children(func() {
					ui.Icon(kubai.Plug()).Style(
						style.FontSize(20),
						style.TextColor(s.palColor(func(pal palette) style.Color { return pal.TextSubtle })),
					)
					if s.ext.agentFilterRT != "" && len(s.ext.state.MCPs) > 0 {
						ui.Text(fmt.Sprintf(s.tr("No items active for %s"), s.agentFilterDisplayName())).Style(
							style.FontSize(13), style.FontWeight(560),
							style.TextColor(s.palColor(func(pal palette) style.Color { return pal.TextMuted })),
						)
						settingsGlassButton(p, "ext-mcp-lens-reset", s.tr("Show all agents"), nil, false, false, false, func() {
							s.ext.agentFilterRT = ""
							s.bumpExt()
						})
					} else {
						ui.Text(s.tr("No MCP servers configured")).Style(
							style.FontSize(13), style.FontWeight(560),
							style.TextColor(s.palColor(func(pal palette) style.Color { return pal.TextMuted })),
						)
						ui.Text(s.tr("Add a Stdio or HTTP MCP server, paste JSON, or import existing ones from Host Import.")).Style(
							style.FontSize(12),
							style.TextColor(s.palColor(func(pal palette) style.Color { return pal.TextSubtle })),
						)
					}
				})
				return
			}
			for idx, item := range filtered {
				s.settingsMCPRow(p, item, idx < len(filtered)-1, isN)
			}
		})
	})
}

func (s *desktop) settingsMCPRow(p palette, item domain.MCPItem, dividerBelow, narrow bool) {
	rx := s.rxInit()
	srv := item.Config
	probeKey := strings.ToLower(srv.ID)
	probing := s.ext.mcpProbing[probeKey]
	probeRes, hasProbe := s.ext.mcpProbes[probeKey]

	ui.Column().Key("ext-mcp-row-" + item.Key).Style(style.Width(style.Fill)).Children(func() {
		rowAttrs := []style.Attr{style.Width(style.Fill), style.Padding(12, 16), style.Gap(12), style.Align(style.Center)}
		if narrow {
			rowAttrs = append(rowAttrs, style.Wrap(true))
		}
		ui.Row().Style(rowAttrs...).Children(func() {
			ui.Column().Style(style.Grow(1), style.MinWidth(180), style.Gap(4)).Children(func() {
				ui.Row().Style(style.Gap(7), style.Align(style.Center), style.Wrap(true)).Children(func() {
					ic := kubai.Terminal()
					trLabel := "Stdio"
					if srv.Transport == domain.MCPTransportHTTP {
						ic = kubai.Globe()
						trLabel = "HTTP"
					}
					ui.Icon(ic).Style(
						style.FontSize(13.5),
						style.TextColor(s.palColor(func(pal palette) style.Color { return pal.Accent })),
						style.NoShrink(true),
					)
					ui.Text(srv.ID).Style(
						style.FontSize(13), style.FontWeight(600),
						style.TextColor(func() style.Color {
							pal := s.pal()
							if !srv.Enabled {
								return pal.TextMuted
							}
							return pal.Text
						}),
						style.SingleLine(true),
					)
					ui.Row().Style(
						style.Padding(1.5, 6), style.Radius(5), style.BorderWidth(1),
						style.Background(s.palColor(func(pal palette) style.Color { return settingsGlassTint(pal, 0.45, 0.36) })),
						style.BorderColor(s.palColor(func(pal palette) style.Color { return pal.BorderSubtle })),
					).Children(func() {
						ui.Text(trLabel).Style(
							style.FontSize(10.5), style.FontWeight(560),
							style.TextColor(s.palColor(func(pal palette) style.Color { return pal.TextMuted })),
							style.SingleLine(true),
						)
					})
					s.extensionOriginBadge(p, srv.Origin)
				})
				endpoint := srv.URL
				if srv.Transport == domain.MCPTransportStdio {
					endpoint = strings.TrimSpace(srv.Command + " " + strings.Join(srv.Args, " "))
				}
				if endpoint != "" {
					ui.Text(endpoint).Style(
						style.Font(func() string { return s.pal().CodeFont }),
						style.FontSize(11),
						style.TextColor(s.palColor(func(pal palette) style.Color { return pal.TextSubtle })),
						style.SingleLine(true),
					)
				}
				if hasProbe {
					if probeRes.OK {
						ui.Text(fmt.Sprintf(s.tr("Connected · %d tools · %dms"), probeRes.ToolCount, probeRes.LatencyMs)).Style(
							style.FontSize(11), style.FontWeight(540),
							style.TextColor(s.palColor(func(pal palette) style.Color { return pal.Success })),
						)
					} else {
						ui.Text(probeRes.Error).Style(
							style.FontSize(11),
							style.TextColor(s.palColor(func(pal palette) style.Color { return pal.Danger })),
							style.MaxLines(2),
						)
					}
				}
			})

			ui.Row().Style(style.Gap(6), style.Align(style.Center), style.NoShrink(true)).Children(func() {
				if srv.Enabled {
					s.agentScopeSelector(p, "mcp-"+item.Key, srv.Runtimes, nil, func(rt string) {
						s.toggleMCPRuntime(item, rt)
					}, func() {
						s.resetMCPRuntimes(item)
					})
				}

				settingsGlassButton(p, "ext-mcp-test-"+item.Key, s.tr("Test"), kubai.Zap(), false, probing, false, func() {
					s.probeMCPItem(srv)
				})

				if !domain.IsAutoDiscoveredOrigin(srv.Origin) {
					editBtn := ui.ButtonBase().Key("ext-mcp-edit-"+item.Key).Label(s.trSig("Edit")).Style(
						style.Width(26), style.Height(26), style.Radius(7),
						style.Align(style.Center), style.Justify(style.Center),
						style.Cursor(style.CursorPointer), style.BorderWidth(1),
						style.Dynamic(func() style.Attr {
							pal := s.pal()
							return style.Of(
								style.Background(style.Transparent),
								style.BorderColor(style.Transparent),
								style.Hover(
									style.Background(settingsGlassHoverBg(pal)),
									style.BorderColor(settingsGlassHoverBorder(pal)),
								),
								pal.TransitionAttr,
							)
						}),
					)
					editBtn.Children(func() {
						ui.Icon(kubai.Sliders()).Style(
							style.FontSize(13),
							style.TextColor(s.palColor(func(pal palette) style.Color { return pal.IconMuted })),
						)
					}).OnClick(func() {
						s.openMCPFormForEdit(srv)
					})

					delBtn := ui.ButtonBase().Key("ext-mcp-del-"+item.Key).Label(s.trSig("Remove")).Style(
						style.Width(26), style.Height(26), style.Radius(7),
						style.Align(style.Center), style.Justify(style.Center),
						style.Cursor(style.CursorPointer), style.BorderWidth(1),
						style.Dynamic(func() style.Attr {
							pal := s.pal()
							return style.Of(
								style.Background(style.Transparent),
								style.BorderColor(style.Transparent),
								style.TextColor(pal.IconMuted),
								style.Hover(
									style.Background(pal.DangerSurface),
									style.BorderColor(pal.Danger.Alpha(0.3)),
									style.TextColor(pal.Danger),
								),
								pal.TransitionAttr,
							)
						}),
					)
					delBtn.Children(func() {
						ui.Icon(kubai.Trash2()).Style(style.FontSize(13))
					}).OnClick(func() {
						s.deleteManagedMCP(srv.ID)
					})
				}

				nebulaToggleSwitch(s.pal, "ext-mcp-sw-"+item.Key, srv.ID, srv.Enabled, func() bool {
					_ = rx.extRev.Get()
					return s.ext.saving
				}, func(next bool) {
					s.toggleMCPEnabled(item, next)
				})
			})
		})
		if dividerBelow {
			ui.Box().Style(
				style.Width(style.Fill), style.Height(1),
				style.Background(s.palColor(func(pal palette) style.Color { return pal.BorderSubtle })),
			)
		}
	})
}

func (s *desktop) settingsMCPFormCard() {
	rx := s.rxInit()
	ex := s.extRx()

	type mcpFormKey struct {
		editingID string
		mode      int
		transport int
		lang      string
	}
	formKeyMemo := ui.NewMemo(func() mcpFormKey {
		_ = rx.extRev.Get()
		return mcpFormKey{
			editingID: s.ext.mcpEditingID,
			mode:      s.ext.mcpFormMode,
			transport: s.ext.mcpTransport,
			lang:      rx.language.Get(),
		}
	})

	ui.Dynamic(func() {
		p := s.pal()
		fk := formKeyMemo.Get()
		title := s.tr("Add MCP server")
		if fk.editingID != "" {
			title = fmt.Sprintf(s.tr("Edit MCP server · %s"), fk.editingID)
		}
		s.settingsFlatGroup(p, title, func() {
			ui.Column().Style(style.Width(style.Fill), style.Padding(14, 16), style.Gap(10)).Children(func() {
				if fk.editingID == "" {
					ui.Row().Style(style.Width(style.Fill), style.Align(style.Center)).Children(func() {
						settingsGlassSegmented(s.pal, "ext-mcp-form-mode", []string{
							s.tr("Form"), s.tr("Paste JSON"),
						}, func() int {
							_ = rx.extRev.Get()
							return s.ext.mcpFormMode
						}, func(idx int) {
							s.ext.mcpFormMode = idx
							s.bumpExt()
						})
					})
				}

				if fk.mode == 1 {
					ui.Column().Style(style.Width(style.Fill), style.Gap(4)).Children(func() {
						ui.Text(s.trSig("MCP JSON snippet (supports standard mcpServers format)")).Style(
							style.FontSize(11.5),
							style.TextColor(s.palColor(func(pal palette) style.Color { return pal.TextMuted })),
						)
						glassFieldTextArea(s.pal, ex.mcpJSONText, field.TextAreaProps{
							Placeholder: "{\n  \"mcpServers\": {\n    \"context7\": { \"url\": \"https://mcp.context7.com/mcp\" }\n  }\n}",
							Variant:     field.InputOutlined,
							MinRows:     6,
							MaxRows:     12,
						}).OnChange(func() {
							s.ext.mcpJSONText = ex.mcpJSONText.Peek()
						}).Key("ext-mcp-json-input").Style(
							style.Font(func() string { return s.pal().CodeFont }),
							style.FontSize(12),
						)
					})
				} else {
					ui.Row().Style(style.Width(style.Fill), style.Gap(10), style.Wrap(true)).Children(func() {
						ui.Column().Style(style.Grow(1), style.MinWidth(160), style.Gap(4)).Children(func() {
							ui.Text(s.trSig("Server ID")).Style(
								style.FontSize(11.5), style.FontWeight(580),
								style.TextColor(s.palColor(func(pal palette) style.Color { return pal.TextMuted })),
							)
							glassFieldInput(s.pal, ex.mcpID, field.InputProps{
								Placeholder: "e.g. context7",
								Variant:     field.InputOutlined,
								Size:        ltheme.Small,
							}).OnChange(func() {
								s.ext.mcpID = ex.mcpID.Peek()
							}).Key("ext-mcp-id-input").Style(style.FontSize(12.5))
						})
						ui.Column().Style(style.NoShrink(true), style.Gap(4)).Children(func() {
							ui.Text(s.trSig("Transport")).Style(
								style.FontSize(11.5), style.FontWeight(580),
								style.TextColor(s.palColor(func(pal palette) style.Color { return pal.TextMuted })),
							)
							settingsGlassSegmented(s.pal, "ext-mcp-transport", []string{"Stdio", "HTTP"}, func() int {
								_ = rx.extRev.Get()
								return s.ext.mcpTransport
							}, func(idx int) {
								s.ext.mcpTransport = idx
								s.bumpExt()
							})
						})
					})

					if fk.transport == 1 {
						ui.Row().Style(style.Width(style.Fill), style.Gap(10), style.Wrap(true)).Children(func() {
							ui.Column().Style(style.Grow(2), style.MinWidth(240), style.Gap(4)).Children(func() {
								ui.Text(s.trSig("Server URL")).Style(
									style.FontSize(11.5), style.FontWeight(580),
									style.TextColor(s.palColor(func(pal palette) style.Color { return pal.TextMuted })),
								)
								glassFieldInput(s.pal, ex.mcpURL, field.InputProps{
									Placeholder: "https://mcp.example.com/mcp",
									Variant:     field.InputOutlined,
									Size:        ltheme.Small,
								}).OnChange(func() {
									s.ext.mcpURL = ex.mcpURL.Peek()
								}).Key("ext-mcp-url-input").Style(style.FontSize(12.5))
							})
							ui.Column().Style(style.Grow(1), style.MinWidth(160), style.Gap(4)).Children(func() {
								ui.Text(s.trSig("Bearer token env var (optional)")).Style(
									style.FontSize(11.5), style.FontWeight(580),
									style.TextColor(s.palColor(func(pal palette) style.Color { return pal.TextMuted })),
								)
								glassFieldInput(s.pal, ex.mcpBearerEnv, field.InputProps{
									Placeholder: "EXAMPLE_API_KEY",
									Variant:     field.InputOutlined,
									Size:        ltheme.Small,
								}).OnChange(func() {
									s.ext.mcpBearerEnv = ex.mcpBearerEnv.Peek()
								}).Key("ext-mcp-bearer-input").Style(style.FontSize(12.5))
							})
						})
						ui.Column().Style(style.Width(style.Fill), style.Gap(4)).Children(func() {
							ui.Text(s.trSig("HTTP Headers (KEY=VALUE per line, optional)")).Style(
								style.FontSize(11.5), style.FontWeight(580),
								style.TextColor(s.palColor(func(pal palette) style.Color { return pal.TextMuted })),
							)
							glassFieldTextArea(s.pal, ex.mcpHeadersText, field.TextAreaProps{
								Placeholder: "X-API-Key=...",
								Variant:     field.InputOutlined,
								MinRows:     2,
								MaxRows:     4,
							}).OnChange(func() {
								s.ext.mcpHeadersText = ex.mcpHeadersText.Peek()
							}).Key("ext-mcp-headers-input").Style(
								style.Font(func() string { return s.pal().CodeFont }),
								style.FontSize(12),
							)
						})
					} else {
						ui.Row().Style(style.Width(style.Fill), style.Gap(10), style.Wrap(true)).Children(func() {
							ui.Column().Style(style.Grow(1), style.MinWidth(160), style.Gap(4)).Children(func() {
								ui.Text(s.trSig("Command")).Style(
									style.FontSize(11.5), style.FontWeight(580),
									style.TextColor(s.palColor(func(pal palette) style.Color { return pal.TextMuted })),
								)
								glassFieldInput(s.pal, ex.mcpCommand, field.InputProps{
									Placeholder: "npx",
									Variant:     field.InputOutlined,
									Size:        ltheme.Small,
								}).OnChange(func() {
									s.ext.mcpCommand = ex.mcpCommand.Peek()
								}).Key("ext-mcp-cmd-input").Style(style.FontSize(12.5))
							})
							ui.Column().Style(style.Grow(2), style.MinWidth(220), style.Gap(4)).Children(func() {
								ui.Text(s.trSig("Arguments")).Style(
									style.FontSize(11.5), style.FontWeight(580),
									style.TextColor(s.palColor(func(pal palette) style.Color { return pal.TextMuted })),
								)
								glassFieldInput(s.pal, ex.mcpArgs, field.InputProps{
									Placeholder: "-y @modelcontextprotocol/server-filesystem /path",
									Variant:     field.InputOutlined,
									Size:        ltheme.Small,
								}).OnChange(func() {
									s.ext.mcpArgs = ex.mcpArgs.Peek()
								}).Key("ext-mcp-args-input").Style(style.FontSize(12.5))
							})
						})
						ui.Column().Style(style.Width(style.Fill), style.Gap(4)).Children(func() {
							ui.Text(s.trSig("Environment variables (KEY=VALUE per line, optional)")).Style(
								style.FontSize(11.5), style.FontWeight(580),
								style.TextColor(s.palColor(func(pal palette) style.Color { return pal.TextMuted })),
							)
							glassFieldTextArea(s.pal, ex.mcpEnvText, field.TextAreaProps{
								Placeholder: "API_KEY=...",
								Variant:     field.InputOutlined,
								MinRows:     2,
								MaxRows:     4,
							}).OnChange(func() {
								s.ext.mcpEnvText = ex.mcpEnvText.Peek()
							}).Key("ext-mcp-env-input").Style(
								style.Font(func() string { return s.pal().CodeFont }),
								style.FontSize(12),
							)
						})
					}
				}

				ui.Row().Style(style.Width(style.Fill), style.Justify(style.End), style.Gap(8)).Children(func() {
					settingsGlassButton(p, "ext-mcp-cancel", s.tr("Cancel"), nil, false, false, false, func() {
						s.ext.mcpFormOpen = false
						s.bumpExt()
					})
					lobeBtn(s.pal, "ext-mcp-save", s.trSig("Save"), btnOpts{
						Variant:   action.Primary,
						Size:      ltheme.Small,
						Icon:      kubai.Check(),
						LoadingFn: func() bool { _ = rx.extRev.Get(); return s.ext.saving },
					}).OnClick(s.saveMCPForm)
				})
			})
		})
	})
}

func (s *desktop) settingsHostImportSection(narrow func() bool) {
	rx := s.rxInit()
	ex := s.extRx()

	// Info banner
	ui.Row().Style(
		style.Width(style.Fill), style.Padding(10, 14), style.Gap(9), style.Radius(11),
		style.Align(style.Center), style.BorderWidth(1),
		style.Background(s.palColor(func(p palette) style.Color { return settingsGlassTint(p, 0.48, 0.40) })),
		style.BorderColor(s.palColor(func(p palette) style.Color { return settingsGlassCardBorder(p) })),
	).Children(func() {
		ui.Icon(kubai.ShieldCheck()).Style(
			style.FontSize(15),
			style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
			style.NoShrink(true),
		)
		ui.Text(s.trSig("Private CLI directories are isolated during clean startup. Import only the items you want visible across all connected agents.")).Style(
			style.FontSize(12), style.LineHeight(1.45),
			style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
			style.Grow(1), style.MinWidth(0),
		)
	})

	ui.Row().Key("ext-host-live-row").Style(
		style.Width(style.Fill), style.Padding(10, 14), style.Gap(12), style.Radius(11), style.Align(style.Center), style.Wrap(narrow),
		style.BorderWidth(1), s.palStyle(func(p palette) style.Attr {
			return style.Of(style.Background(settingsGlassTint(p, 0.44, 0.34)), style.BorderColor(settingsGlassCardBorder(p)),
				uiMotionTransition(p, s.reduceMotion()))
		}),
	).Children(func() {
		ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(3)).Children(func() {
			ui.Text(s.trSig("Follow host config live")).Style(style.FontSize(13), style.FontWeight(580), style.TextColor(func() style.Color { return s.pal().Text }))
			ui.Text(s.trSig("Load the hooks, MCP servers and enabled Claude plugins each CLI loads natively at every launch (Live), without copying them. Switch single items off below, or Import a copy to manage it in Kephal; an item never loads twice. Pi hooks and non-Claude plugins: not supported live.")).
				Style(style.FontSize(11), style.LineHeight(1.4), style.TextColor(func() style.Color { return s.pal().TextSubtle }))
		})
		nebulaToggleSwitch(s.pal, "ext-host-live-global", s.trSig("Follow host config live"), s.hostLiveEnabled, s.extSaving, s.setHostLive)
	})

	// Host kind segmented bar
	hostTabMemo := ui.NewMemo(func() int {
		_ = rx.extRev.Get()
		t := s.ext.hostTab
		if t < 0 || t >= 4 {
			t = 0
		}
		return t
	})

	type hostCounts struct {
		sk, mcp, pl, hk int
		lang            string
	}
	hostCountsMemo := ui.NewMemo(func() hostCounts {
		_ = rx.extRev.Get()
		return hostCounts{
			sk:   len(s.ext.state.HostSkills),
			mcp:  len(s.ext.state.HostMCPs),
			pl:   len(s.ext.state.HostPlugins),
			hk:   len(s.ext.state.HostHooks),
			lang: rx.language.Get(),
		}
	})

	ui.Row().Style(style.Width(style.Fill), style.Gap(10), style.Align(style.Center), style.Wrap(true)).Children(func() {
		ui.Dynamic(func() {
			hc := hostCountsMemo.Get()
			settingsGlassSegmented(s.pal, "ext-host-kind", []string{
				fmt.Sprintf("%s (%d)", s.tr("Skills"), hc.sk),
				fmt.Sprintf("MCP (%d)", hc.mcp),
				fmt.Sprintf("%s (%d)", s.tr("Plugins"), hc.pl),
				fmt.Sprintf("%s (%d)", s.tr("Hooks"), hc.hk),
			}, hostTabMemo.Get, func(idx int) {
				s.ext.hostTab = idx
				s.bumpExt()
			})
		})
	})

	// Dynamic CLI source filter bar
	ui.Dynamic(func() {
		_ = rx.extRev.Get()
		_ = rx.language.Get()
		type hostSourceOpt struct {
			origin string
			label  string
			rtID   string
		}
		sourceOpts := []hostSourceOpt{{origin: "", label: s.tr("All")}}
		seenOrigin := map[string]bool{"": true}
		for _, desc := range domain.RegisteredRuntimes() {
			orig := string(domain.HostOriginForRuntime(desc.ID))
			if seenOrigin[orig] {
				continue
			}
			seenOrigin[orig] = true
			sourceOpts = append(sourceOpts, hostSourceOpt{
				origin: orig,
				label:  runtimeShortName(desc.ID),
				rtID:   desc.ID,
			})
		}
		addExtraOrigin := func(o domain.ExtensionOrigin) {
			key := string(o)
			if key == "" || seenOrigin[key] {
				return
			}
			if rt := domain.RuntimeIDFromHostOrigin(o); rt != "" {
				seenOrigin[key] = true
				lbl := strings.ToUpper(rt[:1]) + rt[1:]
				sourceOpts = append(sourceOpts, hostSourceOpt{origin: key, label: lbl, rtID: rt})
			}
		}
		for _, cand := range s.ext.state.HostSkills {
			addExtraOrigin(cand.Origin)
		}
		for _, cand := range s.ext.state.HostMCPs {
			addExtraOrigin(cand.Config.Origin)
		}
		for _, cand := range s.ext.state.HostPlugins {
			addExtraOrigin(cand.Origin)
		}
		for _, cand := range s.ext.state.HostHooks {
			addExtraOrigin(cand.Config.Origin)
		}
		activeFilter := s.ext.hostSourceFilter
		if activeFilter != "" && !seenOrigin[activeFilter] {
			activeFilter = ""
		}

		ui.Row().Style(style.Width(style.Fill), style.Gap(6), style.Align(style.Center), style.Wrap(true)).Children(func() {
			for _, opt := range sourceOpts {
				cur := opt
				active := activeFilter == cur.origin
				btnKey := "ext-host-src-" + cur.origin
				if cur.origin == "" {
					btnKey = "ext-host-src-all"
				}
				btn := ui.ButtonBase().Key(btnKey).Label(cur.label).Style(
					style.Height(26), style.Padding(0, 9), style.Gap(5), style.Radius(7),
					style.Align(style.Center), style.Cursor(style.CursorPointer), style.BorderWidth(1),
					style.Dynamic(func() style.Attr {
						pal := s.pal()
						if active {
							return style.Of(
								style.Background(pal.AccentSurface),
								style.BorderColor(pal.Accent.Alpha(0.35)),
								pal.TransitionAttr,
							)
						}
						return style.Of(
							style.Background(settingsGlassTint(pal, 0.44, 0.34)),
							style.BorderColor(pal.BorderSubtle),
							style.Hover(
								style.Background(settingsGlassHoverBg(pal)),
								style.BorderColor(settingsGlassHoverBorder(pal)),
							),
							pal.TransitionAttr,
						)
					}),
				)
				btn.Children(func() {
					if cur.rtID != "" {
						runtimeLogo(cur.rtID, 12)
					}
					ui.Text(cur.label).Style(
						style.FontSize(11.5), style.FontWeight(520),
						style.TextColor(func() style.Color {
							pal := s.pal()
							if active {
								return pal.Accent
							}
							return pal.TextMuted
						}),
						style.SingleLine(true),
					)
				}).OnClick(func() {
					s.ext.hostSourceFilter = cur.origin
					s.bumpExt()
				})
			}
		})
	})

	// Search bar (kept mounted outside the filtered results so typing never loses focus!)
	box := ui.Row().Style(style.Width(style.Fill), style.Height(32), style.Padding(0, 10), style.Gap(7), style.Align(style.Center))
	styleGlassField(box, s.pal, nil).Children(func() {
		ui.Icon(kubai.Search()).Style(
			style.FontSize(13),
			style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted })),
			style.NoShrink(true),
		)
		glassTextInput(s.pal, ex.hostQuery).
			Placeholder(s.trSig("Search host CLI items…")).
			OnChange(func() {
				s.ext.hostQuery = ex.hostQuery.Peek()
			}).
			Key("ext-host-search").
			Label(s.trSig("Search host CLI items…")).
			FocusRing(false).
			Style(
				style.PlaceholderColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
				style.Grow(1), style.MinWidth(0), style.FontSize(12.5),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
			)
		ui.Show(func() bool { return ex.hostQuery.Get() != "" }, func() {
			clr := ui.ButtonBase().Key("ext-host-search-clr").Label(s.trSig("Clear search")).Style(
				style.Width(18), style.Height(18), style.Radius(9),
				style.Align(style.Center), style.Justify(style.Center), style.Cursor(style.CursorPointer),
			)
			clr.Children(func() {
				ui.Icon(kubai.X()).Style(
					style.FontSize(11),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
				)
			}).OnClick(func() {
				s.ext.hostQuery = ""
				ex.hostQuery.Set("")
			})
		})
	})

	stage := ui.Column().Key("ext-host-stage").Style(style.Width(style.Fill))
	s.applyTabContentReveal(
		stage,
		"ext-host-tab-anim",
		func() string { return fmt.Sprintf("host:%d", hostTabMemo.Get()) },
		hostTabMemo.Get,
		190*time.Millisecond,
		14,
		true,
		s.reduceMotion,
	)
	stage.Children(func() {
		ui.Dynamic(func() {
			p := s.pal()
			_ = rx.extRev.Get()
			_ = rx.language.Get()
			tab := hostTabMemo.Get()
			q := strings.ToLower(strings.TrimSpace(ex.hostQuery.Get()))
			matchesSource := func(o domain.ExtensionOrigin) bool {
				if s.ext.hostSourceFilter == "" {
					return true
				}
				return string(o) == s.ext.hostSourceFilter
			}

			if tab == 0 {
				var list []domain.HostSkillCandidate
				for _, cand := range s.ext.state.HostSkills {
					if !matchesSource(cand.Origin) {
						continue
					}
					if q != "" && !strings.Contains(strings.ToLower(cand.Name), q) &&
						!strings.Contains(strings.ToLower(cand.Description), q) {
						continue
					}
					list = append(list, cand)
				}
				s.settingsFlatGroup(p, fmt.Sprintf(s.tr("Host CLI skills (%d)"), len(list)), func() {
					if len(list) == 0 {
						ui.Row().Style(style.Width(style.Fill), style.Padding(20, 16), style.Justify(style.Center)).Children(func() {
							ui.Text(s.tr("No host CLI skills found")).Style(
								style.FontSize(12.5),
								style.TextColor(s.palColor(func(pal palette) style.Color { return pal.TextSubtle })),
							)
						})
						return
					}
					limit := min(len(list), 60)
					for idx := 0; idx < limit; idx++ {
						cand := list[idx]
						ui.Column().Key("ext-host-sk-" + cand.Key).Style(style.Width(style.Fill)).Children(func() {
							ui.Row().Style(style.Width(style.Fill), style.Padding(10, 16), style.Gap(12), style.Align(style.Center)).Children(func() {
								ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(2)).Children(func() {
									ui.Row().Style(style.Gap(7), style.Align(style.Center), style.Wrap(true)).Children(func() {
										ui.Text(cand.Name).Style(
											style.FontSize(13), style.FontWeight(560),
											style.TextColor(s.palColor(func(pal palette) style.Color { return pal.Text })),
											style.SingleLine(true),
										)
										s.extensionOriginBadge(p, cand.Origin)
									})
									if cand.Description != "" {
										ui.Text(cand.Description).Style(
											style.FontSize(11.5),
											style.TextColor(s.palColor(func(pal palette) style.Color { return pal.TextMuted })),
											style.MaxLines(2),
										)
									}
								})
								if cand.Imported {
									ui.Row().Style(
										style.Padding(4, 10), style.Gap(4), style.Radius(999), style.BorderWidth(1),
										style.Background(s.palColor(func(pal palette) style.Color { return pal.SuccessSurface })),
										style.BorderColor(s.palColor(func(pal palette) style.Color { return pal.Success.Alpha(0.25) })),
									).Children(func() {
										ui.Icon(kubai.Check()).Style(
											style.FontSize(11),
											style.TextColor(s.palColor(func(pal palette) style.Color { return pal.Success })),
										)
										ui.Text(s.tr("Imported")).Style(
											style.FontSize(11), style.FontWeight(560),
											style.TextColor(s.palColor(func(pal palette) style.Color { return pal.Success })),
											style.SingleLine(true),
										)
									})
								} else {
									settingsGlassButton(p, "ext-imp-sk-"+cand.Key, s.tr("Import"), kubai.Download(), true, s.ext.hostImporting[cand.Key], false, func() {
										s.importHostSkillCandidate(cand)
									})
								}
							})
							if idx < limit-1 || len(list) > limit {
								ui.Box().Style(
									style.Width(style.Fill), style.Height(1),
									style.Background(s.palColor(func(pal palette) style.Color { return pal.BorderSubtle })),
								)
							}
						})
					}
					if len(list) > limit {
						ui.Row().Style(style.Width(style.Fill), style.Padding(10, 16), style.Justify(style.Center)).Children(func() {
							ui.Text(fmt.Sprintf(s.tr("%d more items — type to filter"), len(list)-limit)).Style(
								style.FontSize(11.5),
								style.TextColor(s.palColor(func(pal palette) style.Color { return pal.TextSubtle })),
							)
						})
					}
				})
				return
			}
			if tab == 2 {
				s.settingsHostPluginsList(p, q, matchesSource)
				return
			}
			if tab == 3 {
				s.settingsHostHooksList(p, q, matchesSource)
				return
			}

			var mcps []domain.HostMCPCandidate
			for _, cand := range s.ext.state.HostMCPs {
				if !matchesSource(cand.Config.Origin) {
					continue
				}
				if q != "" && !strings.Contains(strings.ToLower(cand.Config.ID), q) &&
					!strings.Contains(strings.ToLower(cand.Config.Command), q) &&
					!strings.Contains(strings.ToLower(cand.Config.URL), q) {
					continue
				}
				mcps = append(mcps, cand)
			}
			s.settingsFlatGroup(p, fmt.Sprintf(s.tr("Host CLI MCP servers (%d)"), len(mcps)), func() {
				if len(mcps) == 0 {
					ui.Row().Style(style.Width(style.Fill), style.Padding(20, 16), style.Justify(style.Center)).Children(func() {
						ui.Text(s.tr("No host CLI MCP servers found")).Style(
							style.FontSize(12.5),
							style.TextColor(s.palColor(func(pal palette) style.Color { return pal.TextSubtle })),
						)
					})
					return
				}
				for idx, cand := range mcps {
					item := cand
					ui.Column().Key("ext-host-mcp-" + item.Key).Style(style.Width(style.Fill)).Children(func() {
						ui.Row().Style(style.Width(style.Fill), style.Padding(10, 16), style.Gap(12), style.Align(style.Center)).Children(func() {
							ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(2)).Children(func() {
								ui.Row().Style(style.Gap(7), style.Align(style.Center), style.Wrap(true)).Children(func() {
									ui.Text(item.Config.ID).Style(
										style.FontSize(13), style.FontWeight(580),
										style.TextColor(s.palColor(func(pal palette) style.Color { return pal.Text })),
										style.SingleLine(true),
									)
									s.extensionOriginBadge(p, item.Config.Origin)
								})
								ep := item.Config.URL
								if item.Config.Transport == domain.MCPTransportStdio {
									ep = strings.TrimSpace(item.Config.Command + " " + strings.Join(item.Config.Args, " "))
								}
								if ep != "" {
									ui.Text(ep).Style(
										style.Font(func() string { return s.pal().CodeFont }),
										style.FontSize(11),
										style.TextColor(s.palColor(func(pal palette) style.Color { return pal.TextSubtle })),
										style.SingleLine(true),
									)
								}
							})
							s.hostItemControls("mcp", item.Key, item.State, item.StateNote, item.Imported, true, s.extSaving, func() {
								s.importHostMCPCandidate(item)
							})
						})
						if idx < len(mcps)-1 {
							ui.Box().Style(
								style.Width(style.Fill), style.Height(1),
								style.Background(s.palColor(func(pal palette) style.Color { return pal.BorderSubtle })),
							)
						}
					})
				}
			})
		})
	})
}

func (s *desktop) extensionOriginBadge(p palette, origin domain.ExtensionOrigin) {
	_ = p
	labelFn := func() string {
		_ = s.rxInit().language.Get()
		switch origin {
		case domain.OriginSharedAgents:
			return s.tr("Shared")
		case domain.OriginProjectAgents:
			return s.tr("Project shared")
		case domain.OriginProjectClaude, domain.OriginProjectCodex, domain.OriginProjectDim:
			return fmt.Sprintf(s.tr("Project · %s"), runtimeShortName(domain.RuntimeIDFromProjectOrigin(origin)))
		default:
			if rt := domain.RuntimeIDFromHostOrigin(origin); rt != "" {
				if _, ok := domain.RuntimeByID(rt); ok {
					return runtimeShortName(rt) + " CLI"
				}
				return strings.ToUpper(rt[:1]) + rt[1:] + " CLI"
			}
			return s.tr("Managed")
		}
	}
	badgeColors := func(pal palette) (bg, fg style.Color) {
		switch origin {
		case domain.OriginSharedAgents:
			return pal.SuccessSurface, pal.Success
		case domain.OriginProjectAgents, domain.OriginProjectClaude, domain.OriginProjectCodex, domain.OriginProjectDim:
			return pal.WarningSurface, pal.Warning
		default:
			if domain.RuntimeIDFromHostOrigin(origin) != "" {
				return settingsGlassTint(pal, 0.50, 0.38), pal.TextMuted
			}
			return pal.AccentSurface, pal.Accent
		}
	}
	ui.Row().Style(
		style.Padding(1.5, 6.5), style.Radius(999), style.BorderWidth(1), style.NoShrink(true),
		style.Dynamic(func() style.Attr {
			bg, fg := badgeColors(s.pal())
			return style.Of(style.Background(bg), style.BorderColor(fg.Alpha(0.22)))
		}),
	).Children(func() {
		ui.Text(labelFn).Style(
			style.FontSize(10.5), style.FontWeight(560),
			style.TextColor(func() style.Color { _, fg := badgeColors(s.pal()); return fg }),
			style.SingleLine(true),
		)
	})
}

// agentScopeSelector renders a compact, fixed-footprint frosted pill button that opens a
// scalable multi-agent checklist popover driven dynamically by domain.RegisteredRuntimes().
func (s *desktop) agentScopeSelector(
	p palette,
	key string,
	mask []string,
	supportedFn func(rt string) bool,
	onToggle func(rt string),
	onSelectAll func(),
) {
	_ = p
	rx := s.rxInit()
	ex := s.extRx()

	allRuntimes := domain.RegisteredRuntimes()
	eligible := make([]domain.RuntimeDescriptor, 0, len(allRuntimes))
	selected := make([]domain.RuntimeDescriptor, 0, len(allRuntimes))
	for _, desc := range allRuntimes {
		if supportedFn != nil && !supportedFn(desc.ID) {
			continue
		}
		eligible = append(eligible, desc)
		if domain.RuntimeFilterAllows(mask, desc.ID) {
			selected = append(selected, desc)
		}
	}
	allEligibleSelected := len(eligible) > 0 && len(selected) == len(eligible)
	allRegisteredSelected := len(allRuntimes) > 0 && len(selected) == len(allRuntimes)
	customSubset := !allEligibleSelected

	isThisOpen := func() bool {
		_ = rx.extRev.Get()
		return ex.agentScopePopOpen.Get() && s.ext.agentScopePopKey == key
	}
	popOpenSig := ui.NewSignal(ui.Untrack(isThisOpen))
	ui.Watch(isThisOpen, func(open, _ bool) {
		if popOpenSig.Peek() != open {
			popOpenSig.Set(open)
		}
	})
	ui.Watch(popOpenSig.Get, func(open, prev bool) {
		if prev && !open && s.ext.agentScopePopKey == key && s.ext.agentScopePopOpen {
			s.setExtAgentScopePop(key, false)
		}
	})

	var triggerLabel string
	switch {
	case allRegisteredSelected:
		triggerLabel = s.tr("All agents")
	case len(selected) == 1:
		triggerLabel = fmt.Sprintf(s.tr("Only %s"), runtimeShortName(selected[0].ID))
	default:
		triggerLabel = fmt.Sprintf(s.tr("%d/%d agents"), len(selected), len(allRuntimes))
	}

	fgFn := func() style.Color {
		pal := s.pal()
		if popOpenSig.Get() || customSubset {
			return pal.Accent
		}
		return pal.TextMuted
	}

	btn := ui.ButtonBase().Key("ext-scope-btn-"+key).Label(triggerLabel).Expanded(popOpenSig).Style(
		style.Height(26), style.Padding(0, 8.5), style.Gap(5), style.Radius(8),
		style.Align(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer),
		style.BorderWidth(1),
		style.Dynamic(func() style.Attr {
			pal := s.pal()
			if popOpenSig.Get() {
				return style.Of(
					style.Background(pal.AccentSurface),
					style.BorderColor(pal.Accent.Alpha(0.42)),
					pal.TransitionAttr,
				)
			}
			if customSubset {
				return style.Of(
					style.Background(pal.AccentSurface),
					style.BorderColor(pal.Accent.Alpha(0.30)),
					pal.TransitionAttr,
				)
			}
			return style.Of(
				style.Background(settingsGlassTint(pal, 0.44, 0.34)),
				style.BorderColor(pal.BorderSubtle),
				style.Hover(
					style.Background(settingsGlassHoverBg(pal)),
					style.BorderColor(settingsGlassHoverBorder(pal)),
				),
				pal.TransitionAttr,
			)
		}),
	)

	btn.Children(func() {
		if allRegisteredSelected {
			ui.Icon(kubai.Globe()).Style(style.FontSize(11.5), style.TextColor(fgFn), style.NoShrink(true))
		} else {
			maxIcons := min(len(selected), 2)
			for i := 0; i < maxIcons; i++ {
				runtimeLogo(selected[i].ID, 12)
			}
		}
		ui.Text(triggerLabel).Style(style.FontSize(11.5), style.FontWeight(520), style.TextColor(fgFn), style.SingleLine(true))
		ui.Icon(kubai.ChevronDown()).Style(
			style.FontSize(11),
			style.TextColor(func() style.Color { return fgFn().Alpha(0.75) }),
			style.NoShrink(true),
		)
	}).OnClick(func() {
		if popOpenSig.Peek() {
			s.setExtAgentScopePop(key, false)
		} else {
			s.setExtAgentScopePop(key, true)
		}
	})

	popFocus := syncPopoverFocus(btn, popOpenSig.Get)

	ui.PopoverBase(btn, popOpenSig, func(panel ui.Element) {
		panel.Key("ext-scope-pop-"+key).Style(
			style.Width(264), style.Padding(10), style.Radius(14),
			style.BorderWidth(1), style.Overflow(style.Clip),
			style.Dynamic(func() style.Attr {
				pal := s.pal()
				rm := s.reduceMotion()
				return style.Of(
					style.BorderColor(liquidGlassBorder(pal)),
					style.Shadow(style.BoxShadow{X: 0, Y: 14, Blur: 34, Spread: 0, Color: liquidGlassShadow(pal)}),
					style.TextColor(pal.Text),
					panelCornerOpenTransition(motion.Bottom, rm, s.themeWaveActive()),
				)
			}),
		).MaterialFunc(func() ui.Material {
			return liquidPopoverMaterial(s.pal(), false)
		})
		popFocus.TrackPanel(panel)

		panel.Children(func() {
			ui.Column().Style(style.Width(style.Fill), style.Gap(8)).Children(func() {
				// Popover header + quick "Apply to all" reset
				ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(8), style.Padding(0, 2)).Children(func() {
					ui.Text(s.trSig("Agent scope")).Style(
						style.FontSize(12), style.FontWeight(620),
						style.TextColor(s.palColor(func(pal palette) style.Color { return pal.Text })),
						style.SingleLine(true),
					)
					ui.Spacer()
					allReset := ui.ButtonBase().Key("ext-scope-all-"+key).Label(s.trSig("Apply to all")).
						Disabled(allEligibleSelected).Style(
						style.Height(22), style.Padding(0, 8), style.Radius(6), style.Align(style.Center),
						style.Dynamic(func() style.Attr {
							pal := s.pal()
							if allEligibleSelected {
								return style.Of(style.Cursor(style.CursorDefault), style.Opacity(0.45), pal.TransitionAttr)
							}
							return style.Of(
								style.Cursor(style.CursorPointer),
								style.Hover(style.Background(pal.AccentSurface)),
								pal.TransitionAttr,
							)
						}),
					)
					allReset.Children(func() {
						ui.Text(s.trSig("Apply to all")).Style(
							style.FontSize(11), style.FontWeight(580),
							style.TextColor(s.palColor(func(pal palette) style.Color { return pal.Accent })),
							style.SingleLine(true),
						)
					}).OnClick(func() {
						if !allEligibleSelected && onSelectAll != nil {
							onSelectAll()
						}
					})
				})

				// Search box appears automatically when > 6 agents are registered
				if len(allRuntimes) > 6 {
					box := ui.Row().Style(style.Width(style.Fill), style.Height(28), style.Padding(0, 8), style.Gap(6), style.Align(style.Center))
					styleGlassField(box, s.pal, nil).Children(func() {
						ui.Icon(kubai.Search()).Style(
							style.FontSize(12),
							style.TextColor(s.palColor(func(pal palette) style.Color { return pal.IconMuted })),
							style.NoShrink(true),
						)
						glassTextInput(s.pal, ex.agentScopeSearch).
							Placeholder(s.trSig("Filter agents…")).
							OnChange(func() {
								s.ext.agentScopeSearch = ex.agentScopeSearch.Peek()
							}).
							Key("ext-scope-search-"+key).
							Label(s.trSig("Filter agents…")).
							FocusRing(false).
							Style(
								style.PlaceholderColor(s.palColor(func(pal palette) style.Color { return pal.TextSubtle })),
								style.Grow(1), style.MinWidth(0), style.FontSize(11.5),
								style.TextColor(s.palColor(func(pal palette) style.Color { return pal.Text })),
							)
					})
				}

				// Vertical checklist of all registered agents
				renderItems := func() {
					ui.Dynamic(func() {
						q := strings.ToLower(strings.TrimSpace(ex.agentScopeSearch.Get()))
						ui.Column().Style(style.Width(style.Fill), style.Gap(2)).Children(func() {
							for _, desc := range allRuntimes {
								rt := desc.ID
								if q != "" && !strings.Contains(strings.ToLower(desc.Name), q) &&
									!strings.Contains(strings.ToLower(desc.Short), q) &&
									!strings.Contains(strings.ToLower(rt), q) {
									continue
								}
								supported := supportedFn == nil || supportedFn(rt)
								checked := supported && domain.RuntimeFilterAllows(mask, rt)
								lastSelected := checked && len(selected) <= 1

								itemBtn := ui.ButtonBase().Key("ext-scope-item-"+key+"-"+rt).Label(desc.Name).
									Disabled(!supported).Style(
									style.Width(style.Fill), style.Padding(7, 8), style.Gap(8),
									style.Radius(8), style.Align(style.Center),
									style.Dynamic(func() style.Attr {
										pal := s.pal()
										if !supported {
											return style.Of(style.Cursor(style.CursorNotAllowed), style.Opacity(0.45), pal.TransitionAttr)
										}
										bg := style.Transparent
										if checked {
											bg = pal.AccentSurface.Alpha(0.35)
										}
										return style.Of(
											style.Cursor(style.CursorPointer),
											style.Background(bg),
											style.Hover(style.Background(settingsGlassHoverBg(pal))),
											pal.TransitionAttr,
										)
									}),
								)
								itemBtn.Children(func() {
									runtimeLogo(rt, 15)
									ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(1)).Children(func() {
										ui.Text(desc.Name).Style(
											style.FontSize(12), style.FontWeight(540),
											style.TextColor(s.palColor(func(pal palette) style.Color { return pal.Text })),
											style.SingleLine(true),
										)
										if !supported {
											ui.Text(s.trSig("Unsupported for this event")).Style(
												style.FontSize(10),
												style.TextColor(s.palColor(func(pal palette) style.Color { return pal.TextSubtle })),
												style.SingleLine(true),
											)
										}
									})
									// Selection indicator
									chkAttrs := []style.Attr{
										style.Width(16), style.Height(16), style.Radius(4.5),
										style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
									}
									if checked {
										chkAttrs = append(chkAttrs, style.Background(s.palColor(func(pal palette) style.Color { return pal.Accent })))
										if lastSelected {
											chkAttrs = append(chkAttrs, style.Opacity(0.72))
										}
									} else {
										chkAttrs = append(chkAttrs,
											style.BorderWidth(1.2),
											style.BorderColor(s.palColor(func(pal palette) style.Color { return pal.BorderStrong })),
										)
									}
									box := ui.Row().Style(chkAttrs...)
									if checked {
										box.Children(func() {
											ui.Icon(kubai.Check()).Style(
												style.FontSize(11),
												style.TextColor(s.palColor(func(pal palette) style.Color { return pal.AccentFg })),
											)
										})
									}
								}).OnClick(func() {
									if supported && !lastSelected && onToggle != nil {
										onToggle(rt)
									}
								})
							}
						})
					})
				}
				if len(allRuntimes) > 7 {
					ui.ScrollView().Key("ext-scope-scroll-"+key).Style(
						style.MaxHeight(260), style.Width(style.Fill), style.Padding(0, scrollbarCompactGutter, 0, 0),
					).ScrollbarInsets(style.Pad(2, 0, 2, 0)).Children(renderItems)
				} else {
					renderItems()
				}

				ui.Box().Style(
					style.Width(style.Fill), style.Height(1),
					style.Background(s.palColor(func(pal palette) style.Color { return pal.BorderSubtle })),
				)
				ui.Text(s.trSig("All agents covers newly added agents automatically.")).Style(
					style.FontSize(10.5), style.LineHeight(1.35),
					style.TextColor(s.palColor(func(pal palette) style.Color { return pal.TextSubtle })),
					style.Padding(0, 2),
				)
			})
		})
	}, ui.Placement{Side: ui.SideBottom, Align: style.End, Offset: 6})
}
