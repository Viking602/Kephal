package app

import (
	"context"
	"fmt"
	"log/slog"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/extensions"
	"kephal/internal/pluginjs"
	agent "kephal/internal/runtime"
	"kephal/internal/runtime/agy"
)

// ExtensionsQueryParams parameterizes extensions.get RPC calls.
type ExtensionsQueryParams struct {
	Worktree    string `json:"worktree,omitempty"`
	ProjectPath string `json:"project_path,omitempty"`
	IncludeHost bool   `json:"include_host,omitempty"`
}

// CreateSkillParams parameterizes extensions.skill.create.
type CreateSkillParams struct {
	Name        string `json:"name"`
	Description string `json:"description,omitempty"`
	Body        string `json:"body,omitempty"`
	IntoShared  bool   `json:"into_shared,omitempty"`
	Worktree    string `json:"worktree,omitempty"`
	ProjectPath string `json:"project_path,omitempty"`
}

// ImportSkillParams parameterizes extensions.skill.import.
type ImportSkillParams struct {
	SourceDir   string                 `json:"source_dir"`
	Origin      domain.ExtensionOrigin `json:"origin,omitempty"`
	IntoShared  bool                   `json:"into_shared,omitempty"`
	Worktree    string                 `json:"worktree,omitempty"`
	ProjectPath string                 `json:"project_path,omitempty"`
}

// DeleteSkillParams parameterizes extensions.skill.delete.
type DeleteSkillParams struct {
	Key         string `json:"key"`
	Worktree    string `json:"worktree,omitempty"`
	ProjectPath string `json:"project_path,omitempty"`
}

// ImportPluginParams parameterizes extensions.plugin.import.
type ImportPluginParams struct {
	SourceDir   string                 `json:"source_dir"`
	Source      string                 `json:"source,omitempty"`
	Origin      domain.ExtensionOrigin `json:"origin,omitempty"`
	IntoShared  bool                   `json:"into_shared,omitempty"`
	Worktree    string                 `json:"worktree,omitempty"`
	ProjectPath string                 `json:"project_path,omitempty"`
}

// InstallPiPluginParams parameterizes extensions.plugin.install_pi (0-intrusion private Pi package install).
type InstallPiPluginParams struct {
	Source      string `json:"source"`
	Worktree    string `json:"worktree,omitempty"`
	ProjectPath string `json:"project_path,omitempty"`
}

// UpdatePiPluginParams parameterizes extensions.plugin.update_pi.
type UpdatePiPluginParams struct {
	Key         string `json:"key"`
	Worktree    string `json:"worktree,omitempty"`
	ProjectPath string `json:"project_path,omitempty"`
}

// PiMarketplaceSearchParams parameterizes extensions.pi_market.search.
type PiMarketplaceSearchParams struct {
	Query    string `json:"query,omitempty"`
	Category string `json:"category,omitempty"`
	Sort     string `json:"sort,omitempty"`
	Offset   int    `json:"offset,omitempty"`
	Limit    int    `json:"limit,omitempty"`
	Force    bool   `json:"force,omitempty"`
}

// PiCompatCheckParams parameterizes extensions.pi_market.check_compat.
type PiCompatCheckParams struct {
	Source string `json:"source"`
}

// DeletePluginParams parameterizes extensions.plugin.delete.
type DeletePluginParams struct {
	Key         string `json:"key"`
	Worktree    string `json:"worktree,omitempty"`
	ProjectPath string `json:"project_path,omitempty"`
}

// CreateScriptPluginParams parameterizes extensions.plugin.create_script.
type CreateScriptPluginParams struct {
	Name        string `json:"name"`
	Description string `json:"description,omitempty"`
	Worktree    string `json:"worktree,omitempty"`
	ProjectPath string `json:"project_path,omitempty"`
}

// InvokePluginParams parameterizes extensions.plugin.invoke.
type InvokePluginParams struct {
	PluginID    string          `json:"plugin_id"`
	Command     string          `json:"command,omitempty"`
	Tool        string          `json:"tool,omitempty"`
	Handler     string          `json:"handler,omitempty"`
	Arg         string          `json:"arg,omitempty"`
	Args        json.RawMessage `json:"args,omitempty"`
	Worktree    string          `json:"worktree,omitempty"`
	ProjectPath string          `json:"project_path,omitempty"`
	ThreadID    string          `json:"thread_id,omitempty"`
	ThreadTitle string          `json:"thread_title,omitempty"`
	Runtime     string          `json:"runtime,omitempty"`
}

// PluginLogsParams parameterizes extensions.plugin.logs.
type PluginLogsParams struct {
	PluginID string `json:"plugin_id"`
	Clear    bool   `json:"clear,omitempty"`
}

// PluginReloadParams parameterizes extensions.plugin.reload.
type PluginReloadParams struct {
	PluginID    string `json:"plugin_id,omitempty"`
	Worktree    string `json:"worktree,omitempty"`
	ProjectPath string `json:"project_path,omitempty"`
}

// PluginBadgesParams parameterizes extensions.plugin.badges.
type PluginBadgesParams struct {
	Worktree    string `json:"worktree,omitempty"`
	ProjectPath string `json:"project_path,omitempty"`
}

// TestHookParams parameterizes extensions.test_hook.
type TestHookParams struct {
	Config   domain.HookConfig `json:"config"`
	Worktree string            `json:"worktree,omitempty"`
}

// SkillContentParams reads or updates a skill's SKILL.md document.
type SkillContentParams struct {
	Path    string `json:"path"`
	Content string `json:"content,omitempty"`
}

// ImportMCPJSONParams parses a pasted JSON MCP snippet and adds servers.
type ImportMCPJSONParams struct {
	JSON        string `json:"json"`
	Worktree    string `json:"worktree,omitempty"`
	ProjectPath string `json:"project_path,omitempty"`
}

func (a *App) extensionSettings() domain.ExtensionSettings {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.extensions.Clone()
}

func (a *App) buildExtensionsState(settings domain.ExtensionSettings, worktree, projectPath string, includeHost bool) domain.ExtensionsState {
	home, _ := os.UserHomeDir()
	workRoot := strings.TrimSpace(worktree)
	if workRoot == "" {
		workRoot = strings.TrimSpace(projectPath)
	}
	skills := extensions.DiscoverVisibleSkills(settings, home, workRoot)
	mcps := extensions.DiscoverVisibleMCPs(settings, home, workRoot)
	unpackedPlugins := extensions.DiscoverVisiblePlugins(settings, home, workRoot)
	hooks := extensions.DiscoverVisibleHooks(settings, home, workRoot)
	sysSkills := extensions.DiscoverSystemSkills(home)
	summaries := extensions.SummarizeAll(settings, home, workRoot, projectPath)

	pluginItems := make([]domain.PluginItem, 0, len(unpackedPlugins))
	for _, up := range unpackedPlugins {
		item := up.Item
		if item.Script != nil && item.ScriptError == "" && a.plugins != nil {
			if _, err := a.plugins.Validate(item.Path); err != nil {
				item.ScriptError = err.Error()
			}
		}
		pluginItems = append(pluginItems, item)
	}

	state := domain.ExtensionsState{
		Settings:        settings.Clone(),
		Skills:          skills,
		MCPs:            mcps,
		Plugins:         pluginItems,
		Hooks:           hooks,
		SystemSkills:    sysSkills,
		Summaries:       summaries,
		SharedAgentsDir: extensions.SharedAgentsDir(home),
		DataDir:         a.dataDir,
	}
	if includeHost {
		state.HostSkills, state.HostMCPs = extensions.ScanHostCandidates(home, skills, mcps)
		state.HostPlugins = extensions.ScanHostPlugins(home, unpackedPlugins)
		state.HostHooks = extensions.ScanHostHooks(home, hooks)
		extensions.AnnotateHostCandidates(settings, home, workRoot, &state)
	}
	return state
}

func (a *App) saveExtensionSettings(next domain.ExtensionSettings, worktree, projectPath string, includeHost bool) (domain.ExtensionsState, error) {
	clean, err := extensions.ValidateSettings(next)
	if err != nil {
		return domain.ExtensionsState{}, err
	}
	if err := extensions.SaveSettings(a.dataDir, clean); err != nil {
		return domain.ExtensionsState{}, err
	}
	a.mu.Lock()
	a.extensions = clean
	a.mu.Unlock()
	a.evictPiRuntimePool()
	return a.buildExtensionsState(clean, worktree, projectPath, includeHost), nil
}

func (a *App) evictPiRuntimePool() {
	if a == nil || a.adapters == nil {
		return
	}
	if ad, ok := a.adapters["pi"]; ok && ad != nil {
		if ev, ok := ad.(interface{ EvictAll() }); ok {
			ev.EvictAll()
		}
	}
}

func (a *App) searchPiMarketplace(ctx context.Context, p PiMarketplaceSearchParams) (domain.PiMarketplaceSearchResult, error) {
	installed := a.extensionSettings().ManagedPlugins
	return extensions.SearchPiMarketplace(ctx, extensions.PiMarketplaceSearchOptions{
		Query:     p.Query,
		Category:  p.Category,
		Sort:      p.Sort,
		Offset:    p.Offset,
		Limit:     p.Limit,
		Force:     p.Force,
		Installed: installed,
	})
}

func (a *App) checkPiPluginCompat(ctx context.Context, p PiCompatCheckParams) (domain.PiCompatCheckResult, error) {
	installed := a.extensionSettings().ManagedPlugins
	return extensions.CheckPiPluginCompatibility(ctx, p.Source, "", installed)
}

func (a *App) createExtensionSkill(p CreateSkillParams) (domain.ExtensionsState, error) {
	home, _ := os.UserHomeDir()
	// Strict 0-intrusion: Kephal-created skills ALWAYS stay inside <dataDir>/extensions/skills
	// and never write into ~/.agents or host CLI directories.
	sk, err := extensions.CreateSkill(a.dataDir, home, p.Name, p.Description, p.Body, false)
	if err != nil {
		return domain.ExtensionsState{}, err
	}
	next := a.extensionSettings()
	replaced := false
	for i := range next.ManagedSkills {
		if strings.EqualFold(next.ManagedSkills[i].ID, sk.ID) {
			next.ManagedSkills[i] = sk
			replaced = true
			break
		}
	}
	if !replaced {
		next.ManagedSkills = append(next.ManagedSkills, sk)
	}
	return a.saveExtensionSettings(next, p.Worktree, p.ProjectPath, true)
}

func (a *App) importExtensionSkill(p ImportSkillParams) (domain.ExtensionsState, error) {
	home, _ := os.UserHomeDir()
	// Strict 0-intrusion: imported skills are copied strictly into <dataDir>/extensions/skills.
	sk, _, err := extensions.ImportSkill(a.dataDir, home, p.SourceDir, p.Origin, false)
	if err != nil {
		return domain.ExtensionsState{}, err
	}
	next := a.extensionSettings()
	replaced := false
	for i := range next.ManagedSkills {
		if strings.EqualFold(next.ManagedSkills[i].ID, sk.ID) {
			next.ManagedSkills[i] = sk
			replaced = true
			break
		}
	}
	if !replaced {
		next.ManagedSkills = append(next.ManagedSkills, sk)
	}
	return a.saveExtensionSettings(next, p.Worktree, p.ProjectPath, true)
}

func (a *App) deleteExtensionSkill(p DeleteSkillParams) (domain.ExtensionsState, error) {
	key := strings.ToLower(strings.TrimSpace(p.Key))
	if key == "" {
		return domain.ExtensionsState{}, fmt.Errorf("%w: skill key is required", domain.ErrInvalid)
	}
	next := a.extensionSettings()
	kept := make([]domain.ManagedSkill, 0, len(next.ManagedSkills))
	var removedPath string
	for _, sk := range next.ManagedSkills {
		if extensions.ManagedSkillKey(sk.ID) == key || strings.EqualFold(sk.ID, key) {
			removedPath = sk.Path
			continue
		}
		kept = append(kept, sk)
	}
	next.ManagedSkills = kept
	if removedPath != "" {
		_ = extensions.DeleteManagedSkillDir(a.dataDir, removedPath)
	}
	return a.saveExtensionSettings(next, p.Worktree, p.ProjectPath, true)
}

func (a *App) importExtensionPlugin(p ImportPluginParams) (domain.ExtensionsState, error) {
	home, _ := os.UserHomeDir()
	// Strict 0-intrusion: imported plugins are copied strictly into <dataDir>/extensions/plugins.
	pl, err := extensions.ImportPluginWithSource(a.dataDir, home, p.SourceDir, p.Source, p.Origin, false)
	if err != nil {
		return domain.ExtensionsState{}, err
	}
	next := a.extensionSettings()
	replaced := false
	for i := range next.ManagedPlugins {
		if strings.EqualFold(next.ManagedPlugins[i].ID, pl.ID) {
			next.ManagedPlugins[i] = pl
			replaced = true
			break
		}
	}
	if !replaced {
		next.ManagedPlugins = append(next.ManagedPlugins, pl)
	}
	return a.saveExtensionSettings(next, p.Worktree, p.ProjectPath, true)
}

func (a *App) installPiExtensionPlugin(ctx context.Context, p InstallPiPluginParams) (domain.ExtensionsState, error) {
	piCfg := a.runtimeConfig("pi")
	dataDir := a.dataDir
	installedSnapshot := a.extensionSettings().ManagedPlugins
	a.evictPiRuntimePool()

	opCtx, cancel := context.WithTimeout(ctx, 3*time.Minute)
	defer cancel()

	// Pre-install compatibility guard: reject hard-blocked packages (e.g. Anthropic provider bridges,
	// incompatible OS/CPU) before running `pi install`. Network errors fall through gracefully.
	installSrc := p.Source
	if chk, cerr := extensions.CheckPiPluginCompatibility(opCtx, p.Source, "", installedSnapshot); cerr == nil {
		if chk.Compat.HardBlocked {
			return domain.ExtensionsState{}, fmt.Errorf("%w: %s", domain.ErrInvalid, firstCompatBlockMessage(chk.Compat))
		}
		if strings.TrimSpace(chk.Source) != "" {
			installSrc = chk.Source
		}
	}
	pl, err := extensions.InstallPiPackage(opCtx, dataDir, "", piCfg.Executable, installSrc, piCfg.Env)
	if err != nil {
		return domain.ExtensionsState{}, err
	}
	// Post-install static verification (catches disallowed Anthropic providers inside git/local packages).
	if rep := extensions.AnalyzeLocalPiPluginCompat(pl.Path); rep != nil && rep.HardBlocked {
		_ = extensions.RemovePiPackage(opCtx, dataDir, piCfg.Executable, pl.Source, pl.Path, piCfg.Env)
		_ = extensions.DeleteManagedPluginDir(dataDir, pl.Path)
		return domain.ExtensionsState{}, fmt.Errorf("%w: %s", domain.ErrInvalid, firstCompatBlockMessage(*rep))
	}

	next := a.extensionSettings()
	replaced := false
	for i := range next.ManagedPlugins {
		if strings.EqualFold(next.ManagedPlugins[i].ID, pl.ID) ||
			(pl.Source != "" && strings.EqualFold(strings.TrimSpace(next.ManagedPlugins[i].Source), strings.TrimSpace(pl.Source))) {
			if len(next.ManagedPlugins[i].Runtimes) > 0 {
				pl.Runtimes = next.ManagedPlugins[i].Runtimes
			}
			next.ManagedPlugins[i] = pl
			replaced = true
			break
		}
	}
	if !replaced {
		next.ManagedPlugins = append(next.ManagedPlugins, pl)
	}
	return a.saveExtensionSettings(next, p.Worktree, p.ProjectPath, true)
}

func firstCompatBlockMessage(rep domain.PiCompatReport) string {
	for _, is := range rep.Issues {
		if is.Severity == "error" && strings.TrimSpace(is.Detail) != "" {
			return is.Title + ": " + is.Detail
		}
	}
	if strings.TrimSpace(rep.Summary) != "" {
		return rep.Summary
	}
	return "Pi plugin is incompatible with Kephal"
}

func (a *App) updatePiExtensionPlugin(ctx context.Context, p UpdatePiPluginParams) (domain.ExtensionsState, error) {
	key := strings.ToLower(strings.TrimSpace(p.Key))
	if key == "" {
		return domain.ExtensionsState{}, fmt.Errorf("%w: plugin key is required", domain.ErrInvalid)
	}
	curExt := a.extensionSettings()
	var target *domain.ManagedPlugin
	for i := range curExt.ManagedPlugins {
		pl := &curExt.ManagedPlugins[i]
		if extensions.ManagedPluginKey(pl.ID) == key || strings.EqualFold(pl.ID, key) {
			cp := *pl
			target = &cp
			break
		}
	}
	if target == nil {
		return domain.ExtensionsState{}, fmt.Errorf("%w: plugin %q not found", domain.ErrNotFound, p.Key)
	}
	piCfg := a.runtimeConfig("pi")
	dataDir := a.dataDir
	a.evictPiRuntimePool()
	opCtx, cancel := context.WithTimeout(ctx, 3*time.Minute)
	defer cancel()
	updated, err := extensions.UpdatePiPackage(opCtx, dataDir, piCfg.Executable, target.Source, target.Path, piCfg.Env)
	if err != nil {
		return domain.ExtensionsState{}, err
	}
	next := a.extensionSettings()
	for i := range next.ManagedPlugins {
		if extensions.ManagedPluginKey(next.ManagedPlugins[i].ID) == key || strings.EqualFold(next.ManagedPlugins[i].ID, key) {
			next.ManagedPlugins[i].Name = updated.Name
			next.ManagedPlugins[i].Version = updated.Version
			next.ManagedPlugins[i].Description = updated.Description
			if updated.Path != "" {
				next.ManagedPlugins[i].Path = updated.Path
			}
			break
		}
	}
	return a.saveExtensionSettings(next, p.Worktree, p.ProjectPath, true)
}

func (a *App) deleteExtensionPlugin(ctx context.Context, p DeletePluginParams) (domain.ExtensionsState, error) {
	key := strings.ToLower(strings.TrimSpace(p.Key))
	if key == "" {
		return domain.ExtensionsState{}, fmt.Errorf("%w: plugin key is required", domain.ErrInvalid)
	}
	next := a.extensionSettings()
	kept := make([]domain.ManagedPlugin, 0, len(next.ManagedPlugins))
	var removedPath, removedSource string
	for _, pl := range next.ManagedPlugins {
		if extensions.ManagedPluginKey(pl.ID) == key || strings.EqualFold(pl.ID, key) {
			removedPath = pl.Path
			removedSource = pl.Source
			continue
		}
		kept = append(kept, pl)
	}
	next.ManagedPlugins = kept
	piCfg := a.runtimeConfig("pi")
	dataDir := a.dataDir
	a.evictPiRuntimePool()
	if removedPath != "" {
		if a.plugins != nil {
			a.plugins.Invalidate(removedPath)
		}
		_ = extensions.DeleteManagedPluginDir(dataDir, removedPath)
		if piStore := extensions.PiPackageStoreDir(dataDir); piStore != "" {
			if rel, rerr := filepath.Rel(filepath.Clean(piStore), filepath.Clean(removedPath)); rerr == nil && rel != "." && !strings.HasPrefix(rel, "..") && !filepath.IsAbs(rel) {
				opCtx, cancel := context.WithTimeout(ctx, 45*time.Second)
				_ = extensions.RemovePiPackage(opCtx, dataDir, piCfg.Executable, removedSource, removedPath, piCfg.Env)
				cancel()
			}
		}
	}
	return a.saveExtensionSettings(next, p.Worktree, p.ProjectPath, true)
}

func (a *App) createScriptPlugin(p CreateScriptPluginParams) (domain.ExtensionsState, error) {
	pl, err := extensions.CreateScriptPlugin(a.dataDir, p.Name, p.Description)
	if err != nil {
		return domain.ExtensionsState{}, err
	}
	next := a.extensionSettings()
	replaced := false
	for i := range next.ManagedPlugins {
		if strings.EqualFold(next.ManagedPlugins[i].ID, pl.ID) {
			next.ManagedPlugins[i] = pl
			replaced = true
			break
		}
	}
	if !replaced {
		next.ManagedPlugins = append(next.ManagedPlugins, pl)
	}
	return a.saveExtensionSettings(next, p.Worktree, p.ProjectPath, true)
}

func (a *App) findVisiblePlugin(pluginID, worktree, projectPath string) (domain.PluginItem, bool) {
	home, _ := os.UserHomeDir()
	workRoot := strings.TrimSpace(worktree)
	if workRoot == "" {
		workRoot = strings.TrimSpace(projectPath)
	}
	target := strings.ToLower(strings.TrimSpace(pluginID))
	for _, up := range extensions.DiscoverVisiblePlugins(a.extensionSettings(), home, workRoot) {
		if strings.ToLower(strings.TrimSpace(up.Item.ID)) == target || strings.ToLower(strings.TrimSpace(up.Item.Key)) == target {
			return up.Item, true
		}
	}
	return domain.PluginItem{}, false
}

func (a *App) visiblePluginTools(worktree, projectPath, runtimeID string) []domain.PluginToolSpec {
	home, _ := os.UserHomeDir()
	workRoot := strings.TrimSpace(worktree)
	if workRoot == "" {
		workRoot = strings.TrimSpace(projectPath)
	}
	var out []domain.PluginToolSpec
	for _, up := range extensions.DiscoverVisiblePlugins(a.extensionSettings(), home, workRoot) {
		if !up.Item.Enabled || up.Item.Script == nil {
			continue
		}
		if runtimeID != "" && !domain.RuntimeFilterAllows(up.Item.Runtimes, runtimeID) {
			continue
		}
		out = append(out, up.Item.ScriptTools...)
	}
	return out
}

func (a *App) invokePlugin(ctx context.Context, p InvokePluginParams) (domain.PluginInvokeResult, error) {
	if a.plugins == nil {
		return domain.PluginInvokeResult{}, fmt.Errorf("%w: script plugin runtime is unavailable", domain.ErrInvalid)
	}
	item, ok := a.findVisiblePlugin(p.PluginID, p.Worktree, p.ProjectPath)
	if !ok || item.Script == nil {
		return domain.PluginInvokeResult{}, fmt.Errorf("%w: script plugin %q not found", domain.ErrNotFound, p.PluginID)
	}
	if !item.Enabled {
		return domain.PluginInvokeResult{}, fmt.Errorf("%w: plugin %q is disabled", domain.ErrConflict, item.Name)
	}

	handler := strings.TrimSpace(p.Handler)
	var payload any
	switch {
	case strings.TrimSpace(p.Command) != "":
		cmdName := strings.TrimLeft(strings.TrimSpace(p.Command), "/$")
		for _, c := range item.ScriptCommands {
			if strings.EqualFold(c.Name, cmdName) {
				if handler == "" {
					handler = c.Handler
				}
				break
			}
		}
		if handler == "" {
			handler = "onCommand"
		}
		payload = map[string]any{
			"command":  cmdName,
			"arg":      p.Arg,
			"worktree": p.Worktree,
		}
	case strings.TrimSpace(p.Tool) != "":
		toolName := strings.TrimSpace(p.Tool)
		for _, t := range item.ScriptTools {
			if strings.EqualFold(t.Name, toolName) {
				if handler == "" {
					handler = t.Handler
				}
				break
			}
		}
		if handler == "" {
			handler = "onTool"
		}
		var argsVal any = map[string]any{}
		if len(strings.TrimSpace(string(p.Args))) > 0 {
			_ = json.Unmarshal(p.Args, &argsVal)
		}
		payload = map[string]any{
			"tool": toolName,
			"args": argsVal,
		}
	default:
		if handler == "" {
			if len(item.ScriptCommands) > 0 {
				handler = item.ScriptCommands[0].Handler
				payload = map[string]any{"command": item.ScriptCommands[0].Name, "arg": p.Arg, "worktree": p.Worktree}
			} else {
				handler = "default"
			}
		} else if len(strings.TrimSpace(string(p.Args))) > 0 {
			_ = json.Unmarshal(p.Args, &payload)
		} else if p.Arg != "" {
			payload = map[string]any{"arg": p.Arg, "worktree": p.Worktree}
		}
	}

	res, err := a.plugins.Invoke(ctx, item.Path, handler, payload, pluginjs.InvokeOptions{
		Worktree:    p.Worktree,
		ProjectPath: p.ProjectPath,
		ThreadID:    p.ThreadID,
		ThreadTitle: p.ThreadTitle,
		Runtime:     p.Runtime,
	})
	if err != nil {
		// Return structured PluginInvokeResult (with Error + Logs) alongside nil transport error
		// when invoking interactively from UI? For RPC callers, keep err non-nil only on lookup;
		// wait: returning (res, nil) when res.Error != "" lets UI display exact JS stack + logs cleanly!
		return res, nil
	}
	return res, nil
}

func (a *App) pluginLogs(p PluginLogsParams) []domain.PluginLogEntry {
	if a.plugins == nil {
		return nil
	}
	if p.Clear {
		a.plugins.ClearLogs(p.PluginID)
		return nil
	}
	return a.plugins.Logs(p.PluginID)
}

func (a *App) reloadPlugin(p PluginReloadParams) domain.ExtensionsState {
	if a.plugins != nil {
		if strings.TrimSpace(p.PluginID) != "" {
			if item, ok := a.findVisiblePlugin(p.PluginID, p.Worktree, p.ProjectPath); ok {
				a.plugins.Invalidate(item.Path)
			} else {
				a.plugins.Invalidate("")
			}
		} else {
			a.plugins.Invalidate("")
		}
	}
	return a.buildExtensionsState(a.extensionSettings(), p.Worktree, p.ProjectPath, false)
}

func (a *App) evaluatePluginBadges(ctx context.Context, p PluginBadgesParams) []domain.PluginBadge {
	if a.plugins == nil {
		return nil
	}
	home, _ := os.UserHomeDir()
	workRoot := strings.TrimSpace(p.Worktree)
	if workRoot == "" {
		workRoot = strings.TrimSpace(p.ProjectPath)
	}
	unpacked := extensions.DiscoverVisiblePlugins(a.extensionSettings(), home, workRoot)
	items := make([]domain.PluginItem, 0, len(unpacked))
	for _, up := range unpacked {
		items = append(items, up.Item)
	}
	return a.plugins.EvaluateBadges(ctx, items, p.Worktree, p.ProjectPath)
}

func (a *App) importMCPJSON(p ImportMCPJSONParams) (domain.ExtensionsState, error) {
	parsed, err := extensions.ParseMCPJSONSnippet([]byte(p.JSON), domain.OriginKephal, "")
	if err != nil {
		return domain.ExtensionsState{}, fmt.Errorf("%w: invalid MCP JSON: %v", domain.ErrInvalid, err)
	}
	if len(parsed) == 0 {
		return domain.ExtensionsState{}, fmt.Errorf("%w: no MCP server definitions found in JSON", domain.ErrInvalid)
	}
	next := a.extensionSettings()
	for _, srv := range parsed {
		srv.Enabled = true
		if srv.ID == "" {
			srv.ID = extensions.Slugify(srv.Name)
		}
		replaced := false
		for i := range next.MCPServers {
			if strings.EqualFold(next.MCPServers[i].ID, srv.ID) {
				next.MCPServers[i] = srv.Clone()
				replaced = true
				break
			}
		}
		if !replaced {
			next.MCPServers = append(next.MCPServers, srv.Clone())
		}
	}
	return a.saveExtensionSettings(next, p.Worktree, p.ProjectPath, true)
}

func (a *App) readSkillContent(p SkillContentParams) (string, error) {
	target := resolveSkillMDPath(p.Path)
	if target == "" {
		return "", fmt.Errorf("%w: skill path is required", domain.ErrInvalid)
	}
	if !a.isReadableSkillPath(target) {
		return "", fmt.Errorf("%w: path is outside managed or .agents skill roots", domain.ErrInvalid)
	}
	raw, err := os.ReadFile(target)
	if err != nil {
		return "", err
	}
	return string(raw), nil
}

func (a *App) saveSkillContent(p SkillContentParams) (bool, error) {
	target := resolveSkillMDPath(p.Path)
	if target == "" {
		return false, fmt.Errorf("%w: skill path is required", domain.ErrInvalid)
	}
	if !a.isWritableSkillPath(target) {
		return false, fmt.Errorf("%w: only Kephal-managed skills inside Kephal data directory can be edited (host and ~/.agents skills are read-only)", domain.ErrInvalid)
	}
	if len(p.Content) > 512<<10 {
		return false, fmt.Errorf("%w: SKILL.md exceeds 512 KiB limit", domain.ErrInvalid)
	}
	if err := os.WriteFile(target, []byte(p.Content), 0o600); err != nil {
		return false, err
	}
	return true, nil
}

func resolveSkillMDPath(raw string) string {
	p := strings.TrimSpace(raw)
	if p == "" {
		return ""
	}
	if strings.EqualFold(filepath.Base(p), "SKILL.md") {
		return filepath.Clean(p)
	}
	return filepath.Join(filepath.Clean(p), "SKILL.md")
}

// isWritableSkillPath enforces strict 0-intrusion: Kephal may ONLY edit SKILL.md
// files residing strictly inside <a.dataDir>/extensions/ (never host or ~/.agents).
func (a *App) isWritableSkillPath(skillMD string) bool {
	if !strings.EqualFold(filepath.Base(skillMD), "SKILL.md") || strings.TrimSpace(a.dataDir) == "" {
		return false
	}
	cleanTarget := filepath.Clean(skillMD)
	writableRoots := []string{
		filepath.Join(a.dataDir, "extensions", "skills"),
		filepath.Join(a.dataDir, "extensions", "plugins"),
	}
	for _, root := range writableRoots {
		rel, err := filepath.Rel(filepath.Clean(root), cleanTarget)
		if err == nil && rel != "." && !strings.HasPrefix(rel, "..") && !filepath.IsAbs(rel) {
			return true
		}
	}
	return false
}

func (a *App) isReadableSkillPath(skillMD string) bool {
	if !strings.EqualFold(filepath.Base(skillMD), "SKILL.md") {
		return false
	}
	if a.isWritableSkillPath(skillMD) {
		return true
	}
	home, _ := os.UserHomeDir()
	var allowedRoots []string
	for _, r := range extensions.SharedAgentsRoots(home) {
		allowedRoots = append(allowedRoots, filepath.Join(r, "skills"), filepath.Join(r, "plugins"))
	}
	for _, sk := range a.extensionSettings().ManagedSkills {
		if sk.Path != "" {
			allowedRoots = append(allowedRoots, sk.Path)
		}
	}
	if home != "" {
		allowedRoots = append(allowedRoots,
			filepath.Join(home, ".claude", "skills"),
			filepath.Join(home, ".codex", "skills"),
			filepath.Join(home, ".gemini", "config", "skills"),
			filepath.Join(home, ".gemini", "antigravity-cli", "skills"),
			filepath.Join(home, ".pi", "agent", "skills"),
		)
	}
	cleanTarget := filepath.Clean(skillMD)
	slashed := filepath.ToSlash(cleanTarget)
	if strings.Contains(slashed, "/.agents/skills/") || strings.Contains(slashed, "/.agent/skills/") {
		return true
	}
	for _, root := range allowedRoots {
		if strings.TrimSpace(root) == "" {
			continue
		}
		rel, err := filepath.Rel(filepath.Clean(root), cleanTarget)
		if err == nil && rel != "." && !strings.HasPrefix(rel, "..") && !filepath.IsAbs(rel) {
			return true
		}
	}
	return false
}

func (a *App) probeMCPServer(ctx context.Context, cfg domain.MCPServerConfig) domain.MCPProbeResult {
	return extensions.ProbeMCP(ctx, cfg)
}

func (a *App) testExtensionHook(ctx context.Context, p TestHookParams) domain.HookTestResult {
	return extensions.TestHookWithManager(ctx, a.plugins, p.Config, p.Worktree)
}

func (a *App) proxyForRuntime(rt string, rtSettings domain.RuntimeSettings) (string, string) {
	norm := strings.ToLower(strings.TrimSpace(rt))
	if domain.RuntimeSupportsCodexSync(norm) && rtSettings.IsCodexPiBridgeEnabled() {
		return a.ensureProviderProxy()
	}
	for _, p := range rtSettings.ModelProviders {
		if domain.IsUnsupportedProviderAPI(p.API) {
			continue
		}
		normProv := p.Clone()
		if normProv.UsesOAuth() && normProv.SupportsRuntime(norm) && len(normProv.EnabledModelsForRuntime(norm)) > 0 {
			return a.ensureProviderProxy()
		}
	}
	switch norm {
	case "codex":
		for _, p := range rtSettings.ModelProviders {
			if domain.IsUnsupportedProviderAPI(p.API) {
				continue
			}
			normProv := p.Clone()
			if normProv.SupportsRuntime("codex") &&
				len(normProv.EnabledModelsForRuntime("codex")) > 0 &&
				(domain.RuntimeNeedsProviderBridge("codex", normProv.API) || domain.CodexProviderNeedsResponsesCompatProxy(normProv)) {
				return a.ensureProviderProxy()
			}
		}
	case "dim":
		for _, p := range rtSettings.ModelProviders {
			if domain.IsUnsupportedProviderAPI(p.API) {
				continue
			}
			normProv := p.Clone()
			if normProv.SupportsRuntime("dim") && len(normProv.EnabledModelsForRuntime("dim")) > 0 {
				return a.ensureProviderProxy()
			}
		}
	}
	return "", ""
}

// prepareRuntimeSpec gives the adapter and its isolated profile the same model
// connection. Dim uses the spec itself even for a tool-free title session.
func (a *App) prepareRuntimeSpec(spec *agent.Spec, settings domain.RuntimeSettings) {
	spec.ModelProviders = settings.ModelProviders
	spec.ProxyBaseURL, spec.ProxyToken = a.proxyForRuntime(spec.Thread.Runtime, settings)
	if spec.Run.Kind == "agent" || spec.Run.Kind == "review" || spec.Thread.Role == "title" {
		spec.Profile = a.materializeProfile(spec, settings)
	}
	a.applySandboxToSpec(spec)
}

func (a *App) materializeProfile(spec *agent.Spec, rtSettings domain.RuntimeSettings) *agent.RuntimeProfile {
	t, cfg := spec.Thread, spec.Config
	var codexModels []domain.ModelInfo
	if strings.EqualFold(t.Runtime, "pi") {
		codexModels = a.cachedNativeCodexModels()
	}
	if t.Role == "title" || t.Role == "reviewer" {
		noPersist := t.Role == "title" || strings.TrimSpace(t.ProviderID) == ""
		profile, err := extensions.MaterializeEphemeralWithProviders(
			a.dataDir, "", t.Runtime, cfg.Env, noPersist,
			spec.ModelProviders, rtSettings.BridgeCodexToPi, codexModels,
			spec.ProxyBaseURL, spec.ProxyToken,
		)
		if err != nil {
			slog.Warn("materialize ephemeral runtime isolation profile failed", "runtime", t.Runtime, "role", t.Role, "error", err)
			return nil
		}
		return profile
	}
	extSettings := a.extensionSettings()
	projectPath := t.Worktree
	if t.ProjectID != "" && a.db != nil {
		if proj, err := a.db.Project(t.ProjectID); err == nil && strings.TrimSpace(proj.Path) != "" {
			projectPath = proj.Path
		}
	}
	isSubagent := t.Role == "subagent" || t.Role == "subagent-readonly"
	isDAGNode := domain.IsDAGNodeRole(t.Role)
	readOnlyPlan := t.Role == "subagent-readonly" || (!isSubagent && !isDAGNode && strings.EqualFold(t.Runtime, "claude") &&
		domain.EffectiveMode(t.PermissionMode, cfg.Mode) == domain.ModeApprovalRequired)
	subagentRole := ""
	if isSubagent || isDAGNode {
		subagentRole = t.Role
	}
	profile, _, err := extensions.Materialize(extensions.MaterializeOptions{
		DataDir:            a.dataDir,
		Worktree:           t.Worktree,
		ProjectPath:        projectPath,
		Runtime:            t.Runtime,
		Settings:           extSettings,
		SubagentRole:       subagentRole,
		ReadOnlyPlan:       readOnlyPlan,
		EnableWorkspaceMCP: !isSubagent,
		ComputerUseEnabled: !isSubagent && !isDAGNode && rtSettings.ComputerUse.Enabled,
		BrowserMCPEnabled:  false,
		EnableDesktopGuard: true,
		CodexExe:           rtSettings.ConfigFor("codex").Executable,
		ConfigEnv:          cfg.Env,
		ModelProviders:     spec.ModelProviders,
		BridgeCodexToPi:    rtSettings.BridgeCodexToPi,
		CodexModels:        codexModels,
		ProxyBaseURL:       spec.ProxyBaseURL,
		ProxyToken:         spec.ProxyToken,
	})
	if err != nil {
		slog.Warn("materialize runtime isolation profile failed, falling back", "runtime", t.Runtime, "error", err)
		return nil
	}
	if strings.EqualFold(t.Runtime, "agy") && strings.TrimSpace(a.dataDir) != "" {
		agy.RegisterIsolatedBrainRoot(filepath.Join(a.dataDir, "runtime-profiles", "agy", "state", "brain"))
	}
	return profile
}
