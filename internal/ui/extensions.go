package ui

import (
	"context"
	"fmt"
	"strings"
	"time"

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

type extUIState struct {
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

func (s *desktop) ensureExtensionsInit() {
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
				return
			}
			s.ext.state = st
			s.ext.loaded = true
			s.ext.err = ""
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
		return
	}
	s.ext.saving = true
	var st domain.ExtensionsState
	s.callQuiet("extensions.save", next, &st, func(err error) {
		s.ext.saving = false
		if err != nil {
			s.pushErrorToast(err.Error())
			return
		}
		s.ext.state = st
		s.ext.loaded = true
		s.ext.err = ""
		s.pushSaveToast(toastMsg)
		s.invalidateComposerCommands()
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
	name := strings.TrimSpace(s.ext.newSkillName)
	if name == "" {
		s.pushWarningToast(s.tr("Skill name is required"))
		return
	}
	s.ext.err = ""
	s.ext.saving = true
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
			return
		}
		s.ext.state = st
		s.ext.createSkillOpen = false
		s.ext.newSkillName = ""
		s.ext.newSkillDesc = ""
		s.ext.newSkillBody = ""
		s.pushSaveToast(s.tr("Skill created and enabled"))
		s.invalidateComposerCommands()
	})
}

func (s *desktop) openSkillEditor(item domain.SkillItem) {
	if s.ext.editSkillKey == item.Key {
		s.ext.editSkillKey = ""
		return
	}
	s.ext.editSkillKey = item.Key
	s.ext.editSkillName = item.Name
	s.ext.editSkillPath = item.Path
	s.ext.editSkillBody = ""
	s.ext.editSkillLoading = true
	if s.ctx == nil {
		s.ext.editSkillLoading = false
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
				return
			}
			s.ext.editSkillBody = body
		})
	}()
}

func (s *desktop) saveSkillEditor() {
	if s.ext.editSkillPath == "" || s.writes == nil {
		return
	}
	s.ext.editSkillSaving = true
	s.ext.err = ""
	var ok bool
	s.callQuiet("extensions.skill.save_content", app.SkillContentParams{
		Path:    s.ext.editSkillPath,
		Content: s.ext.editSkillBody,
	}, &ok, func(err error) {
		s.ext.editSkillSaving = false
		if err != nil {
			s.pushErrorToast(err.Error())
			return
		}
		s.pushSaveToast(s.tr("Saved SKILL.md"))
		s.loadExtensions(true)
		s.invalidateComposerCommands()
	})
}

func (s *desktop) deleteManagedSkill(item domain.SkillItem) {
	if s.writes == nil {
		return
	}
	s.ext.saving = true
	var st domain.ExtensionsState
	s.callQuiet("extensions.skill.delete", app.DeleteSkillParams{
		Key:      item.Key,
		Worktree: s.activeExtensionsWorktree(),
	}, &st, func(err error) {
		s.ext.saving = false
		if err != nil {
			s.pushErrorToast(err.Error())
			return
		}
		s.ext.state = st
		if s.ext.editSkillKey == item.Key {
			s.ext.editSkillKey = ""
		}
		s.pushSaveToast(s.tr("Skill removed"))
		s.invalidateComposerCommands()
	})
}

func (s *desktop) openMCPFormForNew() {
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
}

func (s *desktop) openMCPFormForEdit(cfg domain.MCPServerConfig) {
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
	raw := strings.TrimSpace(s.ext.mcpJSONText)
	if raw == "" {
		s.pushWarningToast(s.tr("Paste a valid MCP JSON snippet first"))
		return
	}
	if s.writes == nil {
		return
	}
	s.ext.saving = true
	var st domain.ExtensionsState
	s.callQuiet("extensions.mcp.import_json", app.ImportMCPJSONParams{
		JSON:     raw,
		Worktree: s.activeExtensionsWorktree(),
	}, &st, func(err error) {
		s.ext.saving = false
		if err != nil {
			s.pushErrorToast(err.Error())
			return
		}
		s.ext.state = st
		s.ext.mcpFormOpen = false
		s.ext.mcpJSONText = ""
		s.pushSaveToast(s.tr("Imported MCP servers from JSON"))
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
	key := strings.ToLower(cfg.ID)
	if s.ext.mcpProbing[key] {
		return
	}
	s.ext.mcpProbing[key] = true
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
		})
	}()
}

func (s *desktop) importHostSkillCandidate(cand domain.HostSkillCandidate) {
	if s.writes == nil || s.ext.hostImporting[cand.Key] {
		return
	}
	s.ext.hostImporting[cand.Key] = true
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
			return
		}
		s.ext.state = st
		s.pushSaveToast(fmt.Sprintf(s.tr("Imported skill %s"), cand.Name))
		s.invalidateComposerCommands()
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

func (s *desktop) settingsExtensionsPage(c *ui.Context, p palette, narrow bool) {
	s.ensureExtensionsInit()

	// Clear stale agent filter if that runtime is no longer registered.
	if s.ext.agentFilterRT != "" && !domain.IsKnownRuntime(s.ext.agentFilterRT) {
		s.ext.agentFilterRT = ""
	}

	s.settingsPageHeader(c, p, s.tr("Extensions"),
		s.tr("Manage cross-agent skills, MCP servers, plugins, and lifecycle hooks with clean startup isolation."), func() {
			settingsGlassButton(c, p, "ext-refresh-btn", s.tr("Refresh"), kubai.RefreshCw(), false, s.ext.loading, false, func() {
				s.loadExtensionsWithToast(true, true)
			})
		})

	if s.ext.err != "" {
		s.pushErrorToast(s.ext.err)
		s.ext.err = ""
	}

	// Clean Startup Isolation Card + Scalable Agent Lens Filter Bar
	s.settingsCleanStartupCard(c, p, narrow)

	// Segmented Sub-Tab Switcher (Skills | MCP | Plugins | Hooks | Host Import)
	skillTabCount, mcpTabCount, pluginTabCount, hookTabCount := 0, 0, 0, 0
	for _, sk := range s.ext.state.Skills {
		if s.skillMatchesAgentFilter(sk) {
			skillTabCount++
		}
	}
	for _, item := range s.ext.state.MCPs {
		if s.mcpMatchesAgentFilter(item) {
			mcpTabCount++
		}
	}
	for _, pl := range s.ext.state.Plugins {
		if s.pluginMatchesAgentFilter(pl) {
			pluginTabCount++
		}
	}
	for _, hk := range s.ext.state.Hooks {
		if s.hookMatchesAgentFilter(hk) {
			hookTabCount++
		}
	}
	hostCount := len(s.ext.state.HostSkills) + len(s.ext.state.HostMCPs) + len(s.ext.state.HostPlugins) + len(s.ext.state.HostHooks)
	tabLabels := []string{
		fmt.Sprintf("%s (%d)", s.tr("Skills"), skillTabCount),
		fmt.Sprintf("MCP (%d)", mcpTabCount),
		fmt.Sprintf("%s (%d)", s.tr("Plugins"), pluginTabCount),
		fmt.Sprintf("%s (%d)", s.tr("Hooks"), hookTabCount),
		fmt.Sprintf("%s (%d)", s.tr("Host import"), hostCount),
	}
	if s.ext.subTab < 0 || s.ext.subTab >= len(tabLabels) {
		s.ext.subTab = 0
	}
	ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(12).Wrap().Children(func() {
		settingsGlassSegmented(c, p, "ext-subtab", tabLabels, s.ext.subTab, func(idx int) {
			s.ext.subTab = idx
			s.ext.agentScopePopOpen = false
			if idx == 4 && hostCount == 0 {
				s.loadExtensions(true)
			}
		})
		ui.Spacer(c)
		switch s.ext.subTab {
		case 0:
			settingsGlassButton(c, p, "ext-new-skill-btn", s.tr("New skill"), kubai.Plus(), true, false, false, func() {
				s.ext.createSkillOpen = !s.ext.createSkillOpen
			})
		case 1:
			settingsGlassButton(c, p, "ext-new-mcp-btn", s.tr("Add MCP server"), kubai.Plus(), true, false, false, func() {
				if s.ext.mcpFormOpen {
					s.ext.mcpFormOpen = false
				} else {
					s.openMCPFormForNew()
				}
			})
		case 2:
			ui.Row(c).Gap(6).AlignItems(ui.Center).Wrap().Children(func() {
				settingsGlassButton(c, p, "ext-open-pi-market-btn", s.trPair("Pi Market", "Pi 插件市场"), kubai.Sparkles(), true, false, false, func() {
					s.openPiPluginsPage(2)
				})
				piLbl := "Install Pi plugin"
				if s.isZH() {
					piLbl = "安装 Pi 插件"
				}
				settingsGlassButton(c, p, "ext-install-pi-plugin-btn", piLbl, kubai.Puzzle(), false, false, false, func() {
					s.ext.installPiPluginOpen = !s.ext.installPiPluginOpen
					if s.ext.installPiPluginOpen {
						s.ext.createScriptPluginOpen = false
						s.ext.importPluginOpen = false
					}
				})
				settingsGlassButton(c, p, "ext-new-script-plugin-btn", s.tr("New JS/TS plugin"), kubai.Plus(), false, false, false, func() {
					s.ext.createScriptPluginOpen = !s.ext.createScriptPluginOpen
					if s.ext.createScriptPluginOpen {
						s.ext.importPluginOpen = false
						s.ext.installPiPluginOpen = false
					}
				})
				settingsGlassButton(c, p, "ext-imp-plugin-btn", s.tr("Import plugin"), kubai.Download(), false, false, false, func() {
					s.ext.importPluginOpen = !s.ext.importPluginOpen
					if s.ext.importPluginOpen {
						s.ext.createScriptPluginOpen = false
						s.ext.installPiPluginOpen = false
					}
				})
			})
		case 3:
			settingsGlassButton(c, p, "ext-new-hook-btn", s.tr("Add hook"), kubai.Plus(), true, false, false, func() {
				if s.ext.hookFormOpen {
					s.ext.hookFormOpen = false
				} else {
					s.openHookFormForNew()
				}
			})
		}
	})

	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	subProg, subDir, _ := s.settingsSubAnim.eval(c, fmt.Sprintf("ext:%d", s.ext.subTab), s.ext.subTab, settingsSubRevealDur, reduceMotion, s.themeWave.active)
	subStage := ui.Column(c.Key(fmt.Sprintf("ext-substage-%d", s.ext.subTab))).FillWidth().Gap(14)
	if subProg < 0.999 {
		subStage.Translate((1-subProg)*16*subDir, 0).Opacity(0.18 + 0.82*subProg)
	}
	subStage.Children(func() {
		switch s.ext.subTab {
		case 0:
			s.settingsSkillsSection(c, p, subStage, narrow)
		case 1:
			s.settingsMCPSection(c, p, subStage, narrow)
		case 2:
			s.settingsPluginsSection(c, p, subStage, narrow)
		case 3:
			s.settingsHooksSection(c, p, subStage, narrow)
		case 4:
			s.settingsHostImportSection(c, p, narrow)
		}
	})
}

func (s *desktop) settingsCleanStartupCard(c *ui.Context, p palette, narrow bool) {
	cleanOn := s.ext.state.Settings.IsCleanStartupEnabled()
	runtimes := domain.RegisteredRuntimes()
	s.settingsFlatGroup(c, p, "", func() {
		s.settingsFlatRow(c, p,
			s.tr("Clean startup isolation"),
			s.tr("Only load each agent's built-in system capabilities, enabled shared-folder items, and managed extensions. Private host CLI directories stay isolated until imported."),
			true,
			func() {
				nebulaToggleSwitch(c, p, "ext-clean-startup-toggle", s.tr("Clean startup isolation"), cleanOn, s.ext.saving, func(next bool) {
					s.toggleCleanStartup(next)
				})
			})

		// Scalable Agent Lens Bar: compact pills for N registered agents (click to inspect per-agent effective load)
		reduceMotion := s.reduceMotion(c)
		lensWrap := ui.Column(c.Key("ext-lens-wrap")).FillWidth().Padding(10, 16, 12, 16).Gap(8)
		lastLensRT := ui.Local(lensWrap, "ext-lens-last-rt", func() *string { v := ""; return &v })
		if s.ext.agentFilterRT != "" {
			**lastLensRT = s.ext.agentFilterRT
		}
		lensWrap.Children(func() {
			ui.Row(c).FillWidth().Gap(6).Wrap().AlignItems(ui.Center).Children(func() {
				// "All agents" lens reset pill
				allActive := s.ext.agentFilterRT == ""
				allBtn := ui.ButtonBase(c.Key("ext-lens-all")).Label(s.tr("All agents")).
					Height(28).Padding(0, 10).Gap(5).Radius(8).AlignItems(ui.Center).
					Cursor(ui.CursorPointer).Transition(p.Transition)
				if allActive {
					allBtn.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.36))
				} else if allBtn.Hovered() {
					allBtn.Background(settingsGlassHoverBg(p)).Border(1, settingsGlassHoverBorder(p))
				} else {
					allBtn.Background(settingsGlassTint(p, 0.44, 0.34)).Border(1, p.BorderSubtle)
				}
				allCol := p.TextMuted
				if allActive {
					allCol = p.Accent
				}
				allBtn.Children(func() {
					ui.Icon(c, kubai.Globe()).FontSize(12.5).TextColor(allCol).Shrink(0)
					ui.Text(c, s.tr("All agents")).FontSize(12).FontWeight(520).TextColor(allCol).SingleLine()
				}).OnClick(func() {
					s.ext.agentFilterRT = ""
					s.ext.agentScopePopOpen = false
				})

				// Compact per-agent pills (scales smoothly from 3 to 10+ registered runtimes)
				for _, desc := range runtimes {
					rt := desc.ID
					sum := s.ext.state.Summaries[rt]
					total := sum.EnabledSkillCount + sum.EnabledMCPCount + sum.EnabledPluginCount + sum.EnabledHookCount
					active := s.ext.agentFilterRT == rt
					pill := ui.ButtonBase(c.Key("ext-rt-sum-"+rt)).Label(desc.Name).
						Height(28).Padding(0, 9).Gap(6).Radius(8).AlignItems(ui.Center).
						Cursor(ui.CursorPointer).Transition(p.Transition)
					if active {
						pill.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.40))
					} else if pill.Hovered() {
						pill.Background(settingsGlassHoverBg(p)).Border(1, settingsGlassHoverBorder(p))
					} else {
						pill.Background(settingsGlassTint(p, 0.44, 0.34)).Border(1, p.BorderSubtle)
					}
					nameCol := p.Text
					cntCol := p.TextMuted
					if active {
						nameCol = p.Accent
						cntCol = p.Accent
					}
					pill.Children(func() {
						runtimeLogo(c, rt, 14)
						ui.Text(c, runtimeShortName(rt)).FontSize(12).FontWeight(560).TextColor(nameCol).SingleLine()
						ui.Text(c, fmt.Sprintf("%d", total)).Font(p.CodeFont).FontFeatures("tnum").
							FontSize(11).FontWeight(560).TextColor(cntCol).SingleLine()
					}).OnClick(func() {
						if s.ext.agentFilterRT == rt {
							s.ext.agentFilterRT = ""
						} else {
							s.ext.agentFilterRT = rt
						}
						s.ext.agentScopePopOpen = false
					})
				}
			})

			// Per-agent live breakdown strip when inspecting a specific agent (smooth disclosure)
			s.animatedDisclosureOn(c, lensWrap, "ext-lens-detail-fold", s.ext.agentFilterRT != "", reduceMotion, func() {
				rt := s.ext.agentFilterRT
				if rt == "" {
					rt = **lastLensRT
				}
				if rt == "" {
					return
				}
				sum := s.ext.state.Summaries[rt]
				ui.Row(c.Key("ext-lens-detail-"+rt)).FillWidth().Padding(7, 11).Gap(8).Radius(8).
					AlignItems(ui.Center).Wrap().
					Background(p.AccentSurface.Alpha(0.55)).Border(1, p.Accent.Alpha(0.24)).Children(func() {
					runtimeLogo(c, rt, 14)
					ui.Text(c, fmt.Sprintf(s.tr("Active for %s"), runtimeName(rt))).
						FontSize(11.5).FontWeight(600).TextColor(p.Accent).SingleLine()
					ui.Text(c, fmt.Sprintf(s.tr("%d skills · %d MCP · %d plugins · %d hooks"),
						sum.EnabledSkillCount, sum.EnabledMCPCount, sum.EnabledPluginCount, sum.EnabledHookCount)).
						Font(p.CodeFont).FontFeatures("tnum").FontSize(11.5).TextColor(p.TextMuted).SingleLine()
					ui.Spacer(c)
					clr := ui.ButtonBase(c.Key("ext-lens-clear")).Label(s.tr("Show all agents")).
						Height(22).Padding(0, 8).Radius(6).AlignItems(ui.Center).Cursor(ui.CursorPointer)
					if clr.Hovered() {
						clr.Background(settingsGlassHoverBg(p))
					}
					clr.Children(func() {
						ui.Text(c, s.tr("Show all agents")).FontSize(11).FontWeight(560).TextColor(p.Accent).SingleLine()
					}).OnClick(func() {
						s.ext.agentFilterRT = ""
					})
				})
			})
		})
	})
}

func (s *desktop) settingsSkillsSection(c *ui.Context, p palette, host ui.Element, narrow bool) {
	reduceMotion := s.reduceMotion(c)
	// Optional Create Skill inline frosted card (smooth disclosure)
	s.animatedDisclosureOn(c, host, "ext-create-skill-fold", s.ext.createSkillOpen, reduceMotion, func() {
		s.settingsCreateSkillCard(c, p)
	})

	// Optional SKILL.md inline viewer/editor (smooth disclosure)
	s.animatedDisclosureOn(c, host, "ext-edit-skill-fold", s.ext.editSkillKey != "", reduceMotion, func() {
		s.settingsSkillEditorCard(c, p)
	})

	// Search + Origin Filter Bar
	ui.Row(c).FillWidth().Gap(10).AlignItems(ui.Center).Wrap().Children(func() {
		box := ui.Row(c).Grow(1).MinWidth(200).Height(32).Padding(0, 10).Gap(7).AlignItems(ui.Center)
		styleGlassField(box, p, false).Children(func() {
			ui.Icon(c, kubai.Search()).FontSize(13).TextColor(p.IconMuted).Shrink(0)
			glassTextInput(c.Key("ext-skill-search"), p, &s.ext.skillQuery).
				Placeholder(s.tr("Filter skills…")).PlaceholderColor(p.TextSubtle).
				Label(s.tr("Filter skills…")).Grow(1).MinWidth(0).FontSize(12.5).TextColor(p.Text).FocusRing(false)
			if s.ext.skillQuery != "" {
				clr := ui.ButtonBase(c.Key("ext-skill-search-clr")).Label(s.tr("Clear search")).
					Size(18, 18).Radius(9).Center().Cursor(ui.CursorPointer)
				clr.Children(func() { ui.Icon(c, kubai.X()).FontSize(11).TextColor(p.TextMuted) }).
					OnClick(func() { s.ext.skillQuery = "" })
			}
		})
		settingsGlassSegmented(c, p, "ext-skill-filter", []string{
			s.tr("All"), s.tr("Enabled"), s.tr("Shared folder"), s.tr("Managed"),
		}, s.ext.skillFilter, func(idx int) {
			s.ext.skillFilter = idx
		})
	})

	// Filtered Skills List
	q := strings.ToLower(strings.TrimSpace(s.ext.skillQuery))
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

	s.settingsFlatGroup(c, p, fmt.Sprintf(s.tr("Skills (%d)"), len(filtered)), func() {
		if len(filtered) == 0 {
			ui.Column(c).FillWidth().Padding(24, 18).AlignItems(ui.Center).Gap(6).Children(func() {
				ui.Icon(c, kubai.Sparkles()).FontSize(20).TextColor(p.TextSubtle)
				if s.ext.agentFilterRT != "" && q == "" {
					ui.Text(c, fmt.Sprintf(s.tr("No items active for %s"), s.agentFilterDisplayName())).FontSize(13).FontWeight(560).TextColor(p.TextMuted)
					settingsGlassButton(c, p, "ext-skill-lens-reset", s.tr("Show all agents"), nil, false, false, false, func() {
						s.ext.agentFilterRT = ""
					})
				} else {
					ui.Text(c, s.tr("No matching skills")).FontSize(13).FontWeight(560).TextColor(p.TextMuted)
					ui.Text(c, s.tr("Create a new skill or import existing skills from your host CLIs.")).FontSize(12).TextColor(p.TextSubtle)
				}
			})
			return
		}
		limit := min(len(filtered), 80)
		for idx := 0; idx < limit; idx++ {
			sk := filtered[idx]
			s.settingsSkillRow(c, p, sk, idx < limit-1 || len(filtered) > limit, narrow)
		}
		if len(filtered) > limit {
			ui.Row(c).FillWidth().Padding(10, 16).Justify(ui.Center).Children(func() {
				ui.Text(c, fmt.Sprintf(s.tr("%d more items — type to filter"), len(filtered)-limit)).
					FontSize(11.5).TextColor(p.TextSubtle)
			})
		}
	})
}

func (s *desktop) settingsSkillRow(c *ui.Context, p palette, sk domain.SkillItem, dividerBelow, narrow bool) {
	ui.Column(c.Key("ext-skill-row-" + sk.Key)).FillWidth().Children(func() {
		row := ui.Row(c).FillWidth().Padding(11, 16).Gap(12).AlignItems(ui.Center)
		if narrow {
			row.Wrap()
		}
		row.Children(func() {
			ui.Column(c).Grow(1).MinWidth(180).Gap(3).Children(func() {
				ui.Row(c).Gap(7).AlignItems(ui.Center).Wrap().Children(func() {
					nameCol := p.Text
					if !sk.Enabled {
						nameCol = p.TextMuted
					}
					ui.Text(c, sk.Name).FontSize(13).FontWeight(580).TextColor(nameCol).SingleLine()
					s.extensionOriginBadge(c, p, sk.Origin)
				})
				if sk.Description != "" {
					ui.Text(c, sk.Description).FontSize(11.5).LineHeight(1.4).TextColor(p.TextMuted).MaxLines(2)
				}
			})

			// Compact Agent Scope selector + actions + main switch
			ui.Row(c).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
				if sk.Enabled {
					s.agentScopeSelector(c, p, "sk-"+sk.Key, sk.Runtimes, nil, func(rt string) {
						s.toggleSkillRuntime(sk, rt)
					}, func() {
						s.resetSkillRuntimes(sk)
					})
				}

				editBtn := ui.ButtonBase(c.Key("ext-skill-edit-"+sk.Key)).Label(s.tr("Inspect SKILL.md")).
					Size(26, 26).Radius(7).Center().Cursor(ui.CursorPointer).Transition(p.Transition)
				if s.ext.editSkillKey == sk.Key {
					editBtn.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.35))
				} else if editBtn.Hovered() {
					editBtn.Background(settingsGlassHoverBg(p)).Border(1, settingsGlassHoverBorder(p))
				} else {
					editBtn.Border(1, ui.Transparent)
				}
				editBtn.Children(func() {
					icCol := p.IconMuted
					if s.ext.editSkillKey == sk.Key {
						icCol = p.Accent
					}
					ui.Icon(c, kubai.FileText()).FontSize(13).TextColor(icCol)
				}).OnClick(func() {
					s.openSkillEditor(sk)
				})

				if sk.Origin != domain.OriginSharedAgents && sk.Origin != domain.OriginProjectAgents {
					delBtn := ui.ButtonBase(c.Key("ext-skill-del-"+sk.Key)).Label(s.tr("Remove")).
						Size(26, 26).Radius(7).Center().Cursor(ui.CursorPointer).Transition(p.Transition)
					if delBtn.Hovered() {
						delBtn.Background(p.DangerSurface).Border(1, p.Danger.Alpha(0.3))
					} else {
						delBtn.Border(1, ui.Transparent)
					}
					delBtn.Children(func() {
						col := p.IconMuted
						if delBtn.Hovered() {
							col = p.Danger
						}
						ui.Icon(c, kubai.Trash2()).FontSize(13).TextColor(col)
					}).OnClick(func() {
						s.deleteManagedSkill(sk)
					})
				}

				nebulaToggleSwitch(c, p, "ext-skill-sw-"+sk.Key, sk.Name, sk.Enabled, s.ext.saving, func(next bool) {
					s.toggleSkillEnabled(sk, next)
				})
			})
		})
		if dividerBelow {
			ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)
		}
	})
}

func (s *desktop) settingsCreateSkillCard(c *ui.Context, p palette) {
	s.settingsFlatGroup(c, p, s.tr("Create new skill"), func() {
		ui.Column(c).FillWidth().Padding(14, 16).Gap(10).Children(func() {
			ui.Row(c).FillWidth().Gap(10).Wrap().Children(func() {
				ui.Column(c).Grow(1).MinWidth(180).Gap(4).Children(func() {
					ui.Text(c, s.tr("Skill name")).FontSize(11.5).FontWeight(580).TextColor(p.TextMuted)
					glassFieldInput(c.Key("ext-new-skill-name"), p, &s.ext.newSkillName, field.InputProps{
						Placeholder: "e.g. go-release-checklist",
						Variant:     field.InputOutlined,
						Size:        ltheme.Small,
					}).FontSize(12.5)
				})
				ui.Column(c).Grow(2).MinWidth(240).Gap(4).Children(func() {
					ui.Text(c, s.tr("Description")).FontSize(11.5).FontWeight(580).TextColor(p.TextMuted)
					glassFieldInput(c.Key("ext-new-skill-desc"), p, &s.ext.newSkillDesc, field.InputProps{
						Placeholder: s.tr("Describe when the agent should activate this skill"),
						Variant:     field.InputOutlined,
						Size:        ltheme.Small,
					}).FontSize(12.5)
				})
			})
			ui.Column(c).FillWidth().Gap(4).Children(func() {
				ui.Text(c, s.tr("Instructions (SKILL.md body)")).FontSize(11.5).FontWeight(580).TextColor(p.TextMuted)
				glassFieldTextArea(c.Key("ext-new-skill-body"), p, &s.ext.newSkillBody, field.TextAreaProps{
					Placeholder: s.tr("Step-by-step workflow instructions for the agent…"),
					Variant:     field.InputOutlined,
					MinRows:     4,
					MaxRows:     8,
				}).Font(p.CodeFont).FontSize(12)
			})
			ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(10).Wrap().Children(func() {
				isolatedHint := "Saved strictly inside Kephal's isolated directory (0-intrusion on local standalone CLIs)."
				if s.isZH() {
					isolatedHint = "仅保存在 Kephal 独立目录内，0 侵入不影响本地独立 CLI。"
				}
				ui.Text(c, isolatedHint).FontSize(11.5).TextColor(p.TextSubtle)
				ui.Spacer(c)
				settingsGlassButton(c, p, "ext-new-skill-cancel", s.tr("Cancel"), nil, false, false, false, func() {
					s.ext.createSkillOpen = false
				})
				lobeBtn(c, p, "ext-new-skill-save", s.tr("Create"), btnOpts{
					Variant: action.Primary,
					Size:    ltheme.Small,
					Icon:    kubai.Check(),
					Loading: s.ext.saving,
				}).OnClick(s.createNewSkill)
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

func (s *desktop) settingsSkillEditorCard(c *ui.Context, p palette) {
	editable := s.isManagedSkillEditable(s.ext.editSkillPath)
	s.settingsFlatGroup(c, p, fmt.Sprintf("%s · %s", s.tr("SKILL.md"), s.ext.editSkillName), func() {
		ui.Column(c).FillWidth().Padding(12, 16).Gap(8).Children(func() {
			ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Children(func() {
				ui.Text(c, s.ext.editSkillPath).Font(p.CodeFont).FontSize(11).TextColor(p.TextSubtle).SingleLine().Grow(1).MinWidth(0)
				if !editable {
					roLbl := "Read-only (external)"
					if s.isZH() {
						roLbl = "只读（外部目录）"
					}
					ui.Text(c, roLbl).FontSize(11).FontWeight(550).TextColor(p.TextMuted).
						Padding(2, 7).Radius(999).Background(settingsGlassTint(p, 0.44, 0.34)).Border(1, p.BorderSubtle).SingleLine()
				}
				settingsGlassButton(c, p, "ext-edit-skill-close", s.tr("Close"), kubai.X(), false, false, false, func() {
					s.ext.editSkillKey = ""
				})
				if editable {
					lobeBtn(c, p, "ext-edit-skill-save", s.tr("Save"), btnOpts{
						Variant: action.Primary,
						Size:    ltheme.Small,
						Icon:    kubai.Check(),
						Loading: s.ext.editSkillSaving,
					}).OnClick(s.saveSkillEditor)
				}
			})
			if s.ext.editSkillLoading {
				ui.Text(c, s.tr("Loading…")).FontSize(12).TextColor(p.TextMuted).Padding(8, 0)
			} else {
				glassFieldTextArea(c.Key("ext-edit-skill-ta-"+s.ext.editSkillKey), p, &s.ext.editSkillBody, field.TextAreaProps{
					Variant: field.InputOutlined,
					MinRows: 8,
					MaxRows: 16,
				}).Font(p.CodeFont).FontSize(12)
			}
		})
	})
}

func (s *desktop) settingsMCPSection(c *ui.Context, p palette, host ui.Element, narrow bool) {
	reduceMotion := s.reduceMotion(c)
	s.animatedDisclosureOn(c, host, "ext-mcp-form-fold", s.ext.mcpFormOpen, reduceMotion, func() {
		s.settingsMCPFormCard(c, p)
	})

	var filtered []domain.MCPItem
	for _, item := range s.ext.state.MCPs {
		if !s.mcpMatchesAgentFilter(item) {
			continue
		}
		filtered = append(filtered, item)
	}

	s.settingsFlatGroup(c, p, fmt.Sprintf(s.tr("Configured MCP servers (%d)"), len(filtered)), func() {
		if len(filtered) == 0 {
			ui.Column(c).FillWidth().Padding(26, 18).AlignItems(ui.Center).Gap(6).Children(func() {
				ui.Icon(c, kubai.Plug()).FontSize(20).TextColor(p.TextSubtle)
				if s.ext.agentFilterRT != "" && len(s.ext.state.MCPs) > 0 {
					ui.Text(c, fmt.Sprintf(s.tr("No items active for %s"), s.agentFilterDisplayName())).FontSize(13).FontWeight(560).TextColor(p.TextMuted)
					settingsGlassButton(c, p, "ext-mcp-lens-reset", s.tr("Show all agents"), nil, false, false, false, func() {
						s.ext.agentFilterRT = ""
					})
				} else {
					ui.Text(c, s.tr("No MCP servers configured")).FontSize(13).FontWeight(560).TextColor(p.TextMuted)
					ui.Text(c, s.tr("Add a Stdio or HTTP MCP server, paste JSON, or import existing ones from Host Import.")).FontSize(12).TextColor(p.TextSubtle)
				}
			})
			return
		}
		for idx, item := range filtered {
			s.settingsMCPRow(c, p, item, idx < len(filtered)-1, narrow)
		}
	})
}

func (s *desktop) settingsMCPRow(c *ui.Context, p palette, item domain.MCPItem, dividerBelow, narrow bool) {
	srv := item.Config
	probeKey := strings.ToLower(srv.ID)
	probing := s.ext.mcpProbing[probeKey]
	probeRes, hasProbe := s.ext.mcpProbes[probeKey]

	ui.Column(c.Key("ext-mcp-row-" + item.Key)).FillWidth().Children(func() {
		row := ui.Row(c).FillWidth().Padding(12, 16).Gap(12).AlignItems(ui.Center)
		if narrow {
			row.Wrap()
		}
		row.Children(func() {
			ui.Column(c).Grow(1).MinWidth(180).Gap(4).Children(func() {
				ui.Row(c).Gap(7).AlignItems(ui.Center).Wrap().Children(func() {
					ic := kubai.Terminal()
					trLabel := "Stdio"
					if srv.Transport == domain.MCPTransportHTTP {
						ic = kubai.Globe()
						trLabel = "HTTP"
					}
					ui.Icon(c, ic).FontSize(13.5).TextColor(p.Accent).Shrink(0)
					nameCol := p.Text
					if !srv.Enabled {
						nameCol = p.TextMuted
					}
					ui.Text(c, srv.ID).FontSize(13).FontWeight(600).TextColor(nameCol).SingleLine()
					ui.Row(c).Padding(1.5, 6).Radius(5).Background(settingsGlassTint(p, 0.45, 0.36)).Border(1, p.BorderSubtle).Children(func() {
						ui.Text(c, trLabel).FontSize(10.5).FontWeight(560).TextColor(p.TextMuted).SingleLine()
					})
					s.extensionOriginBadge(c, p, srv.Origin)
				})
				endpoint := srv.URL
				if srv.Transport == domain.MCPTransportStdio {
					endpoint = strings.TrimSpace(srv.Command + " " + strings.Join(srv.Args, " "))
				}
				if endpoint != "" {
					ui.Text(c, endpoint).Font(p.CodeFont).FontSize(11).TextColor(p.TextSubtle).SingleLine()
				}
				if hasProbe {
					if probeRes.OK {
						ui.Text(c, fmt.Sprintf(s.tr("Connected · %d tools · %dms"), probeRes.ToolCount, probeRes.LatencyMs)).
							FontSize(11).FontWeight(540).TextColor(p.Success)
					} else {
						ui.Text(c, probeRes.Error).FontSize(11).TextColor(p.Danger).MaxLines(2)
					}
				}
			})

			ui.Row(c).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
				if srv.Enabled {
					s.agentScopeSelector(c, p, "mcp-"+item.Key, srv.Runtimes, nil, func(rt string) {
						s.toggleMCPRuntime(item, rt)
					}, func() {
						s.resetMCPRuntimes(item)
					})
				}

				settingsGlassButton(c, p, "ext-mcp-test-"+item.Key, s.tr("Test"), kubai.Zap(), false, probing, false, func() {
					s.probeMCPItem(srv)
				})

				if !domain.IsAutoDiscoveredOrigin(srv.Origin) {
					editBtn := ui.ButtonBase(c.Key("ext-mcp-edit-"+item.Key)).Label(s.tr("Edit")).
						Size(26, 26).Radius(7).Center().Cursor(ui.CursorPointer).Transition(p.Transition)
					if editBtn.Hovered() {
						editBtn.Background(settingsGlassHoverBg(p)).Border(1, settingsGlassHoverBorder(p))
					} else {
						editBtn.Border(1, ui.Transparent)
					}
					editBtn.Children(func() {
						ui.Icon(c, kubai.Sliders()).FontSize(13).TextColor(p.IconMuted)
					}).OnClick(func() {
						s.openMCPFormForEdit(srv)
					})

					delBtn := ui.ButtonBase(c.Key("ext-mcp-del-"+item.Key)).Label(s.tr("Remove")).
						Size(26, 26).Radius(7).Center().Cursor(ui.CursorPointer).Transition(p.Transition)
					if delBtn.Hovered() {
						delBtn.Background(p.DangerSurface).Border(1, p.Danger.Alpha(0.3))
					} else {
						delBtn.Border(1, ui.Transparent)
					}
					delBtn.Children(func() {
						col := p.IconMuted
						if delBtn.Hovered() {
							col = p.Danger
						}
						ui.Icon(c, kubai.Trash2()).FontSize(13).TextColor(col)
					}).OnClick(func() {
						s.deleteManagedMCP(srv.ID)
					})
				}

				nebulaToggleSwitch(c, p, "ext-mcp-sw-"+item.Key, srv.ID, srv.Enabled, s.ext.saving, func(next bool) {
					s.toggleMCPEnabled(item, next)
				})
			})
		})
		if dividerBelow {
			ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)
		}
	})
}

func (s *desktop) settingsMCPFormCard(c *ui.Context, p palette) {
	title := s.tr("Add MCP server")
	if s.ext.mcpEditingID != "" {
		title = fmt.Sprintf(s.tr("Edit MCP server · %s"), s.ext.mcpEditingID)
	}
	s.settingsFlatGroup(c, p, title, func() {
		ui.Column(c).FillWidth().Padding(14, 16).Gap(10).Children(func() {
			if s.ext.mcpEditingID == "" {
				ui.Row(c).FillWidth().AlignItems(ui.Center).Children(func() {
					settingsGlassSegmented(c, p, "ext-mcp-form-mode", []string{
						s.tr("Form"), s.tr("Paste JSON"),
					}, s.ext.mcpFormMode, func(idx int) {
						s.ext.mcpFormMode = idx
					})
				})
			}

			if s.ext.mcpFormMode == 1 {
				ui.Column(c).FillWidth().Gap(4).Children(func() {
					ui.Text(c, s.tr("MCP JSON snippet (supports standard mcpServers format)")).FontSize(11.5).TextColor(p.TextMuted)
					glassFieldTextArea(c.Key("ext-mcp-json-ta"), p, &s.ext.mcpJSONText, field.TextAreaProps{
						Placeholder: "{\n  \"mcpServers\": {\n    \"context7\": { \"url\": \"https://mcp.context7.com/mcp\" }\n  }\n}",
						Variant:     field.InputOutlined,
						MinRows:     6,
						MaxRows:     12,
					}).Font(p.CodeFont).FontSize(12)
				})
			} else {
				ui.Row(c).FillWidth().Gap(10).Wrap().Children(func() {
					ui.Column(c).Grow(1).MinWidth(160).Gap(4).Children(func() {
						ui.Text(c, s.tr("Server ID")).FontSize(11.5).FontWeight(580).TextColor(p.TextMuted)
						glassFieldInput(c.Key("ext-mcp-id"), p, &s.ext.mcpID, field.InputProps{
							Placeholder: "e.g. context7",
							Variant:     field.InputOutlined,
							Size:        ltheme.Small,
						}).FontSize(12.5)
					})
					ui.Column(c).Shrink(0).Gap(4).Children(func() {
						ui.Text(c, s.tr("Transport")).FontSize(11.5).FontWeight(580).TextColor(p.TextMuted)
						settingsGlassSegmented(c, p, "ext-mcp-transport", []string{"Stdio", "HTTP"}, s.ext.mcpTransport, func(idx int) {
							s.ext.mcpTransport = idx
						})
					})
				})

				if s.ext.mcpTransport == 1 {
					ui.Row(c).FillWidth().Gap(10).Wrap().Children(func() {
						ui.Column(c).Grow(2).MinWidth(240).Gap(4).Children(func() {
							ui.Text(c, s.tr("Server URL")).FontSize(11.5).FontWeight(580).TextColor(p.TextMuted)
							glassFieldInput(c.Key("ext-mcp-url"), p, &s.ext.mcpURL, field.InputProps{
								Placeholder: "https://mcp.example.com/mcp",
								Variant:     field.InputOutlined,
								Size:        ltheme.Small,
							}).FontSize(12.5)
						})
						ui.Column(c).Grow(1).MinWidth(160).Gap(4).Children(func() {
							ui.Text(c, s.tr("Bearer token env var (optional)")).FontSize(11.5).FontWeight(580).TextColor(p.TextMuted)
							glassFieldInput(c.Key("ext-mcp-bearer"), p, &s.ext.mcpBearerEnv, field.InputProps{
								Placeholder: "EXAMPLE_API_KEY",
								Variant:     field.InputOutlined,
								Size:        ltheme.Small,
							}).FontSize(12.5)
						})
					})
					ui.Column(c).FillWidth().Gap(4).Children(func() {
						ui.Text(c, s.tr("HTTP Headers (KEY=VALUE per line, optional)")).FontSize(11.5).FontWeight(580).TextColor(p.TextMuted)
						glassFieldTextArea(c.Key("ext-mcp-headers"), p, &s.ext.mcpHeadersText, field.TextAreaProps{
							Placeholder: "X-API-Key=...",
							Variant:     field.InputOutlined,
							MinRows:     2,
							MaxRows:     4,
						}).Font(p.CodeFont).FontSize(12)
					})
				} else {
					ui.Row(c).FillWidth().Gap(10).Wrap().Children(func() {
						ui.Column(c).Grow(1).MinWidth(160).Gap(4).Children(func() {
							ui.Text(c, s.tr("Command")).FontSize(11.5).FontWeight(580).TextColor(p.TextMuted)
							glassFieldInput(c.Key("ext-mcp-cmd"), p, &s.ext.mcpCommand, field.InputProps{
								Placeholder: "npx",
								Variant:     field.InputOutlined,
								Size:        ltheme.Small,
							}).FontSize(12.5)
						})
						ui.Column(c).Grow(2).MinWidth(220).Gap(4).Children(func() {
							ui.Text(c, s.tr("Arguments")).FontSize(11.5).FontWeight(580).TextColor(p.TextMuted)
							glassFieldInput(c.Key("ext-mcp-args"), p, &s.ext.mcpArgs, field.InputProps{
								Placeholder: "-y @modelcontextprotocol/server-filesystem /path",
								Variant:     field.InputOutlined,
								Size:        ltheme.Small,
							}).FontSize(12.5)
						})
					})
					ui.Column(c).FillWidth().Gap(4).Children(func() {
						ui.Text(c, s.tr("Environment variables (KEY=VALUE per line, optional)")).FontSize(11.5).FontWeight(580).TextColor(p.TextMuted)
						glassFieldTextArea(c.Key("ext-mcp-env"), p, &s.ext.mcpEnvText, field.TextAreaProps{
							Placeholder: "API_KEY=...",
							Variant:     field.InputOutlined,
							MinRows:     2,
							MaxRows:     4,
						}).Font(p.CodeFont).FontSize(12)
					})
				}
			}

			ui.Row(c).FillWidth().Justify(ui.End).Gap(8).Children(func() {
				settingsGlassButton(c, p, "ext-mcp-cancel", s.tr("Cancel"), nil, false, false, false, func() {
					s.ext.mcpFormOpen = false
				})
				lobeBtn(c, p, "ext-mcp-save", s.tr("Save"), btnOpts{
					Variant: action.Primary,
					Size:    ltheme.Small,
					Icon:    kubai.Check(),
					Loading: s.ext.saving,
				}).OnClick(s.saveMCPForm)
			})
		})
	})
}

func (s *desktop) settingsHostImportSection(c *ui.Context, p palette, narrow bool) {
	// Info banner explaining why host items are shown here instead of auto-loaded
	ui.Row(c).FillWidth().Padding(10, 14).Gap(9).Radius(11).AlignItems(ui.Center).
		Background(settingsGlassTint(p, 0.48, 0.40)).Border(1, settingsGlassCardBorder(p)).Children(func() {
		ui.Icon(c, kubai.ShieldCheck()).FontSize(15).TextColor(p.Accent).Shrink(0)
		ui.Text(c, s.tr("Private CLI directories are isolated during clean startup. Import only the items you want visible across all connected agents.")).
			FontSize(12).LineHeight(1.45).TextColor(p.TextMuted).Grow(1).MinWidth(0)
	})

	// Follow host config live: what each CLI loads natively from $HOME reaches the
	// isolated profiles of chat sessions, CLI tabs and DAG nodes alike.
	ui.Row(c.Key("ext-host-live-row")).FillWidth().Padding(10, 14).Gap(12).Radius(11).AlignItems(ui.Center).
		Background(settingsGlassTint(p, 0.44, 0.34)).Border(1, settingsGlassCardBorder(p)).Transition(uiMotionTransition(p, s.reduceMotion(c))).Children(func() {
		ui.Column(c).Grow(1).MinWidth(0).Gap(3).Children(func() {
			ui.Text(c, s.tr("Follow host config live")).FontSize(13).FontWeight(580).TextColor(p.Text)
			ui.Text(c, s.tr("Load the hooks, MCP servers and enabled Claude plugins each CLI loads natively at every launch (Live), without copying them. Switch single items off below, or Import a copy to manage it in Kephal; an item never loads twice. Pi hooks and non-Claude plugins: not supported live.")).
				FontSize(11).LineHeight(1.4).TextColor(p.TextSubtle)
		})
		nebulaToggleSwitch(c, p, "ext-host-live-global", s.tr("Follow host config live"), s.ext.state.Settings.IsHostLiveEnabled(), s.ext.saving, func(next bool) {
			s.setHostLive(next)
		})
	})

	// Build host CLI source filters dynamically from registered runtimes + any discovered host origins.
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
	if s.ext.hostSourceFilter != "" && !seenOrigin[s.ext.hostSourceFilter] {
		s.ext.hostSourceFilter = ""
	}

	ui.Row(c).FillWidth().Gap(10).AlignItems(ui.Center).Wrap().Children(func() {
		settingsGlassSegmented(c, p, "ext-host-kind", []string{
			fmt.Sprintf("%s (%d)", s.tr("Skills"), len(s.ext.state.HostSkills)),
			fmt.Sprintf("MCP (%d)", len(s.ext.state.HostMCPs)),
			fmt.Sprintf("%s (%d)", s.tr("Plugins"), len(s.ext.state.HostPlugins)),
			fmt.Sprintf("%s (%d)", s.tr("Hooks"), len(s.ext.state.HostHooks)),
		}, s.ext.hostTab, func(idx int) {
			s.ext.hostTab = idx
		})
	})

	// Wrap-safe dynamic CLI source filter bar (scales smoothly to any number of agents)
	ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Wrap().Children(func() {
		for _, opt := range sourceOpts {
			cur := opt
			active := s.ext.hostSourceFilter == cur.origin
			btnKey := "ext-host-src-" + cur.origin
			if cur.origin == "" {
				btnKey = "ext-host-src-all"
			}
			btn := ui.ButtonBase(c.Key(btnKey)).Label(cur.label).
				Height(26).Padding(0, 9).Gap(5).Radius(7).AlignItems(ui.Center).
				Cursor(ui.CursorPointer).Transition(p.Transition)
			if active {
				btn.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.35))
			} else if btn.Hovered() {
				btn.Background(settingsGlassHoverBg(p)).Border(1, settingsGlassHoverBorder(p))
			} else {
				btn.Background(settingsGlassTint(p, 0.44, 0.34)).Border(1, p.BorderSubtle)
			}
			fg := p.TextMuted
			if active {
				fg = p.Accent
			}
			btn.Children(func() {
				if cur.rtID != "" {
					runtimeLogo(c, cur.rtID, 12)
				}
				ui.Text(c, cur.label).FontSize(11.5).FontWeight(520).TextColor(fg).SingleLine()
			}).OnClick(func() {
				s.ext.hostSourceFilter = cur.origin
			})
		}
	})

	box := ui.Row(c).FillWidth().Height(32).Padding(0, 10).Gap(7).AlignItems(ui.Center)
	styleGlassField(box, p, false).Children(func() {
		ui.Icon(c, kubai.Search()).FontSize(13).TextColor(p.IconMuted).Shrink(0)
		glassTextInput(c.Key("ext-host-search"), p, &s.ext.hostQuery).
			Placeholder(s.tr("Search host CLI items…")).PlaceholderColor(p.TextSubtle).
			Label(s.tr("Search host CLI items…")).Grow(1).MinWidth(0).FontSize(12.5).TextColor(p.Text).FocusRing(false)
		if s.ext.hostQuery != "" {
			clr := ui.ButtonBase(c.Key("ext-host-search-clr")).Label(s.tr("Clear search")).
				Size(18, 18).Radius(9).Center().Cursor(ui.CursorPointer)
			clr.Children(func() { ui.Icon(c, kubai.X()).FontSize(11).TextColor(p.TextMuted) }).
				OnClick(func() { s.ext.hostQuery = "" })
		}
	})

	q := strings.ToLower(strings.TrimSpace(s.ext.hostQuery))
	matchesSource := func(o domain.ExtensionOrigin) bool {
		if s.ext.hostSourceFilter == "" {
			return true
		}
		return string(o) == s.ext.hostSourceFilter
	}

	reduceMotion := s.reduceMotion(c)
	hostPane := ui.Column(c.Key("ext-host-pane")).FillWidth()
	hostProg, hostDir := s.localRevealAnim(c, hostPane, "ext-host-tab-anim", fmt.Sprintf("host:%d", s.ext.hostTab), s.ext.hostTab, 190*time.Millisecond, reduceMotion)
	hostPane.Children(func() {
		stage := ui.Column(c.Key(fmt.Sprintf("ext-host-stage-%d", s.ext.hostTab))).FillWidth()
		if hostProg < 0.999 {
			stage.Translate((1-hostProg)*14*hostDir, 0).Opacity(0.20 + 0.80*hostProg)
		}
		stage.Children(func() {
			if s.ext.hostTab == 0 {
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
				s.settingsFlatGroup(c, p, fmt.Sprintf(s.tr("Host CLI skills (%d)"), len(list)), func() {
					if len(list) == 0 {
						ui.Row(c).FillWidth().Padding(20, 16).Justify(ui.Center).Children(func() {
							ui.Text(c, s.tr("No host CLI skills found")).FontSize(12.5).TextColor(p.TextSubtle)
						})
						return
					}
					limit := min(len(list), 60)
					for idx := 0; idx < limit; idx++ {
						cand := list[idx]
						ui.Column(c.Key("ext-host-sk-" + cand.Key)).FillWidth().Children(func() {
							ui.Row(c).FillWidth().Padding(10, 16).Gap(12).AlignItems(ui.Center).Children(func() {
								ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
									ui.Row(c).Gap(7).AlignItems(ui.Center).Wrap().Children(func() {
										ui.Text(c, cand.Name).FontSize(13).FontWeight(560).TextColor(p.Text).SingleLine()
										s.extensionOriginBadge(c, p, cand.Origin)
									})
									if cand.Description != "" {
										ui.Text(c, cand.Description).FontSize(11.5).TextColor(p.TextMuted).MaxLines(2)
									}
								})
								if cand.Imported {
									ui.Row(c).Padding(4, 10).Gap(4).Radius(999).Background(p.SuccessSurface).Border(1, p.Success.Alpha(0.25)).Children(func() {
										ui.Icon(c, kubai.Check()).FontSize(11).TextColor(p.Success)
										ui.Text(c, s.tr("Imported")).FontSize(11).FontWeight(560).TextColor(p.Success).SingleLine()
									})
								} else {
									settingsGlassButton(c, p, "ext-imp-sk-"+cand.Key, s.tr("Import"), kubai.Download(), true, s.ext.hostImporting[cand.Key], false, func() {
										s.importHostSkillCandidate(cand)
									})
								}
							})
							if idx < limit-1 || len(list) > limit {
								ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)
							}
						})
					}
					if len(list) > limit {
						ui.Row(c).FillWidth().Padding(10, 16).Justify(ui.Center).Children(func() {
							ui.Text(c, fmt.Sprintf(s.tr("%d more items — type to filter"), len(list)-limit)).FontSize(11.5).TextColor(p.TextSubtle)
						})
					}
				})
				return
			}
			if s.ext.hostTab == 2 {
				s.settingsHostPluginsList(c, p, q, matchesSource)
				return
			}
			if s.ext.hostTab == 3 {
				s.settingsHostHooksList(c, p, q, matchesSource)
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
			s.settingsFlatGroup(c, p, fmt.Sprintf(s.tr("Host CLI MCP servers (%d)"), len(mcps)), func() {
				if len(mcps) == 0 {
					ui.Row(c).FillWidth().Padding(20, 16).Justify(ui.Center).Children(func() {
						ui.Text(c, s.tr("No host CLI MCP servers found")).FontSize(12.5).TextColor(p.TextSubtle)
					})
					return
				}
				for idx, cand := range mcps {
					item := cand
					ui.Column(c.Key("ext-host-mcp-" + item.Key)).FillWidth().Children(func() {
						ui.Row(c).FillWidth().Padding(10, 16).Gap(12).AlignItems(ui.Center).Children(func() {
							ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
								ui.Row(c).Gap(7).AlignItems(ui.Center).Wrap().Children(func() {
									ui.Text(c, item.Config.ID).FontSize(13).FontWeight(580).TextColor(p.Text).SingleLine()
									s.extensionOriginBadge(c, p, item.Config.Origin)
								})
								ep := item.Config.URL
								if item.Config.Transport == domain.MCPTransportStdio {
									ep = strings.TrimSpace(item.Config.Command + " " + strings.Join(item.Config.Args, " "))
								}
								if ep != "" {
									ui.Text(c, ep).Font(p.CodeFont).FontSize(11).TextColor(p.TextSubtle).SingleLine()
								}
							})
							s.hostItemControls(c, p, "mcp", item.Key, item.State, item.StateNote, item.Imported, s.ext.saving, true, func() {
								s.importHostMCPCandidate(item)
							})
						})
						if idx < len(mcps)-1 {
							ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)
						}
					})
				}
			})
		})
	})
}

func (s *desktop) extensionOriginBadge(c *ui.Context, p palette, origin domain.ExtensionOrigin) {
	label := s.tr("Managed")
	bg := p.AccentSurface
	fg := p.Accent
	switch origin {
	case domain.OriginSharedAgents:
		label = s.tr("Shared")
		bg = p.SuccessSurface
		fg = p.Success
	case domain.OriginProjectAgents:
		label = s.tr("Project shared")
		bg = p.WarningSurface
		fg = p.Warning
	case domain.OriginProjectClaude, domain.OriginProjectCodex, domain.OriginProjectDim:
		label = fmt.Sprintf(s.tr("Project · %s"), runtimeShortName(domain.RuntimeIDFromProjectOrigin(origin)))
		bg = p.WarningSurface
		fg = p.Warning
	default:
		if rt := domain.RuntimeIDFromHostOrigin(origin); rt != "" {
			if _, ok := domain.RuntimeByID(rt); ok {
				label = runtimeShortName(rt) + " CLI"
			} else {
				label = strings.ToUpper(rt[:1]) + rt[1:] + " CLI"
			}
			bg = settingsGlassTint(p, 0.50, 0.38)
			fg = p.TextMuted
		}
	}
	ui.Row(c).Padding(1.5, 6.5).Radius(999).Background(bg).Border(1, fg.Alpha(0.22)).Shrink(0).Children(func() {
		ui.Text(c, label).FontSize(10.5).FontWeight(560).TextColor(fg).SingleLine()
	})
}

// agentScopeSelector renders a compact, fixed-footprint frosted pill button that opens a
// scalable multi-agent checklist popover driven dynamically by domain.RegisteredRuntimes().
// It replaces per-row inline agent chip walls so rows stay calm and never overflow as new agents are added.
func (s *desktop) agentScopeSelector(
	c *ui.Context,
	p palette,
	key string,
	mask []string,
	supportedFn func(rt string) bool,
	onToggle func(rt string),
	onSelectAll func(),
) {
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
	isOpen := s.ext.agentScopePopOpen && s.ext.agentScopePopKey == key

	var triggerLabel string
	switch {
	case allRegisteredSelected:
		triggerLabel = s.tr("All agents")
	case len(selected) == 1:
		triggerLabel = fmt.Sprintf(s.tr("Only %s"), runtimeShortName(selected[0].ID))
	default:
		triggerLabel = fmt.Sprintf(s.tr("%d/%d agents"), len(selected), len(allRuntimes))
	}

	btn := ui.ButtonBase(c.Key("ext-scope-btn-"+key)).Label(triggerLabel).
		Height(26).Padding(0, 8.5).Gap(5).Radius(8).AlignItems(ui.Center).Shrink(0).
		Cursor(ui.CursorPointer).Transition(p.Transition)

	customSubset := !allEligibleSelected
	switch {
	case isOpen:
		btn.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.42))
	case customSubset:
		btn.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.30))
	case btn.Hovered():
		btn.Background(settingsGlassHoverBg(p)).Border(1, settingsGlassHoverBorder(p))
	default:
		btn.Background(settingsGlassTint(p, 0.44, 0.34)).Border(1, p.BorderSubtle)
	}

	fg := p.TextMuted
	if isOpen || customSubset {
		fg = p.Accent
	}

	btn.Children(func() {
		if allRegisteredSelected {
			ui.Icon(c, kubai.Globe()).FontSize(11.5).TextColor(fg).Shrink(0)
		} else {
			maxIcons := min(len(selected), 2)
			for i := 0; i < maxIcons; i++ {
				runtimeLogo(c, selected[i].ID, 12)
			}
		}
		ui.Text(c, triggerLabel).FontSize(11.5).FontWeight(520).TextColor(fg).SingleLine()
		ui.Icon(c, kubai.ChevronDown()).FontSize(11).TextColor(fg.Alpha(0.75)).Shrink(0)
	})

	if btn.Clicked() {
		if isOpen {
			s.ext.agentScopePopOpen = false
		} else {
			s.ext.agentScopePopKey = key
			s.ext.agentScopePopOpen = true
			s.ext.agentScopeSearch = ""
		}
	}

	if s.ext.agentScopePopKey != key {
		return
	}

	ui.PopoverBase(c.Key("ext-scope-pop-"+key), btn, &s.ext.agentScopePopOpen, func(panel ui.Element) {
		panel.AttachTo(btn, ui.AnchorBottomEnd, ui.AnchorTopEnd).Margin(6, 0, 0, 0).AttachedOrigin()
		panel.Width(264).Padding(10).Radius(14).Material(liquidPopoverMaterial(p, false)).
			Border(1, liquidGlassBorder(p)).Shadow(0, 14, 34, 0, liquidGlassShadow(p)).
			Clip().TextColor(p.Text).Transition(motion.Popup())

		panel.Children(func() {
			ui.Column(c).FillWidth().Gap(8).Children(func() {
				// Popover header + quick "Apply to all" reset
				ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Padding(0, 2).Children(func() {
					ui.Text(c, s.tr("Agent scope")).FontSize(12).FontWeight(620).TextColor(p.Text).SingleLine()
					ui.Spacer(c)
					allReset := ui.ButtonBase(c.Key("ext-scope-all-"+key)).Label(s.tr("Apply to all")).
						Height(22).Padding(0, 8).Radius(6).AlignItems(ui.Center).
						Disabled(allEligibleSelected).Cursor(ui.CursorPointer).Transition(p.Transition)
					if allEligibleSelected {
						allReset.Opacity(0.45).Cursor(ui.CursorDefault)
					} else if allReset.Hovered() {
						allReset.Background(p.AccentSurface)
					}
					allReset.Children(func() {
						ui.Text(c, s.tr("Apply to all")).FontSize(11).FontWeight(580).TextColor(p.Accent).SingleLine()
					}).OnClick(func() {
						if !allEligibleSelected && onSelectAll != nil {
							onSelectAll()
						}
					})
				})

				// Search box appears automatically when > 6 agents are registered
				if len(allRuntimes) > 6 {
					box := ui.Row(c).FillWidth().Height(28).Padding(0, 8).Gap(6).AlignItems(ui.Center)
					styleGlassField(box, p, false).Children(func() {
						ui.Icon(c, kubai.Search()).FontSize(12).TextColor(p.IconMuted).Shrink(0)
						glassTextInput(c.Key("ext-scope-q-"+key), p, &s.ext.agentScopeSearch).
							Placeholder(s.tr("Filter agents…")).PlaceholderColor(p.TextSubtle).
							Label(s.tr("Filter agents…")).Grow(1).MinWidth(0).FontSize(11.5).TextColor(p.Text).FocusRing(false)
					})
				}

				// Vertical checklist of all registered agents (scrollable when many agents exist)
				q := strings.ToLower(strings.TrimSpace(s.ext.agentScopeSearch))
				renderItems := func() {
					ui.Column(c).FillWidth().Gap(2).Children(func() {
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

							itemBtn := ui.ButtonBase(c.Key("ext-scope-item-"+key+"-"+rt)).Label(desc.Name).
								FillWidth().Padding(7, 8).Gap(8).Radius(8).AlignItems(ui.Center).
								Disabled(!supported).Transition(p.Transition)
							switch {
							case !supported:
								itemBtn.Opacity(0.45).Cursor(ui.CursorNotAllowed)
							case itemBtn.Hovered():
								itemBtn.Cursor(ui.CursorPointer).Background(settingsGlassHoverBg(p))
							case checked:
								itemBtn.Cursor(ui.CursorPointer).Background(p.AccentSurface.Alpha(0.35))
							default:
								itemBtn.Cursor(ui.CursorPointer)
							}
							itemBtn.Children(func() {
								runtimeLogo(c, rt, 15)
								ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
									ui.Text(c, desc.Name).FontSize(12).FontWeight(540).TextColor(p.Text).SingleLine()
									if !supported {
										ui.Text(c, s.tr("Unsupported for this event")).FontSize(10).TextColor(p.TextSubtle).SingleLine()
									}
								})
								// Selection indicator
								box := ui.Row(c).Size(16, 16).Radius(4.5).Center().Shrink(0)
								if checked {
									box.Background(p.Accent)
									if lastSelected {
										box.Opacity(0.72)
									}
									box.Children(func() {
										ui.Icon(c, kubai.Check()).FontSize(11).TextColor(p.AccentFg)
									})
								} else {
									box.Border(1.2, p.BorderStrong)
								}
							}).OnClick(func() {
								if supported && !lastSelected && onToggle != nil {
									onToggle(rt)
								}
							})
						}
					})
				}
				if len(allRuntimes) > 7 {
					ui.Scroll(c.Key("ext-scope-scroll-"+key)).MaxHeight(260).FillWidth().Padding(0, scrollbarCompactGutter, 0, 0).ScrollbarInsets(2, 0, 2, 0).Children(renderItems)
				} else {
					renderItems()
				}

				ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle)
				ui.Text(c, s.tr("All agents covers newly added agents automatically.")).
					FontSize(10.5).LineHeight(1.35).TextColor(p.TextSubtle).Padding(0, 2)
			})
		})
	})
}
