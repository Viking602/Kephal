package app

import (
	"context"
	"fmt"
	"log/slog"
	"os"
	"path/filepath"
	"strings"

	"vortex/internal/domain"
	"vortex/internal/extensions"
	agent "vortex/internal/runtime"
	"vortex/internal/runtime/agy"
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
	Origin      domain.ExtensionOrigin `json:"origin,omitempty"`
	IntoShared  bool                   `json:"into_shared,omitempty"`
	Worktree    string                 `json:"worktree,omitempty"`
	ProjectPath string                 `json:"project_path,omitempty"`
}

// DeletePluginParams parameterizes extensions.plugin.delete.
type DeletePluginParams struct {
	Key         string `json:"key"`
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
		pluginItems = append(pluginItems, up.Item)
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
	a.extensions = clean
	return a.buildExtensionsState(clean, worktree, projectPath, includeHost), nil
}

func (a *App) createExtensionSkill(p CreateSkillParams) (domain.ExtensionsState, error) {
	home, _ := os.UserHomeDir()
	// Strict 0-intrusion: Vortex-created skills ALWAYS stay inside <dataDir>/extensions/skills
	// and never write into ~/.agents or host CLI directories.
	sk, err := extensions.CreateSkill(a.dataDir, home, p.Name, p.Description, p.Body, false)
	if err != nil {
		return domain.ExtensionsState{}, err
	}
	next := a.extensions.Clone()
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
	next := a.extensions.Clone()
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
	next := a.extensions.Clone()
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
	pl, err := extensions.ImportPlugin(a.dataDir, home, p.SourceDir, p.Origin, false)
	if err != nil {
		return domain.ExtensionsState{}, err
	}
	next := a.extensions.Clone()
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

func (a *App) deleteExtensionPlugin(p DeletePluginParams) (domain.ExtensionsState, error) {
	key := strings.ToLower(strings.TrimSpace(p.Key))
	if key == "" {
		return domain.ExtensionsState{}, fmt.Errorf("%w: plugin key is required", domain.ErrInvalid)
	}
	next := a.extensions.Clone()
	kept := make([]domain.ManagedPlugin, 0, len(next.ManagedPlugins))
	var removedPath string
	for _, pl := range next.ManagedPlugins {
		if extensions.ManagedPluginKey(pl.ID) == key || strings.EqualFold(pl.ID, key) {
			removedPath = pl.Path
			continue
		}
		kept = append(kept, pl)
	}
	next.ManagedPlugins = kept
	if removedPath != "" {
		_ = extensions.DeleteManagedPluginDir(a.dataDir, removedPath)
	}
	return a.saveExtensionSettings(next, p.Worktree, p.ProjectPath, true)
}

func (a *App) importMCPJSON(p ImportMCPJSONParams) (domain.ExtensionsState, error) {
	parsed, err := extensions.ParseMCPJSONSnippet([]byte(p.JSON), domain.OriginVortex, "")
	if err != nil {
		return domain.ExtensionsState{}, fmt.Errorf("%w: invalid MCP JSON: %v", domain.ErrInvalid, err)
	}
	if len(parsed) == 0 {
		return domain.ExtensionsState{}, fmt.Errorf("%w: no MCP server definitions found in JSON", domain.ErrInvalid)
	}
	next := a.extensions.Clone()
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
		return false, fmt.Errorf("%w: only Vortex-managed skills inside Vortex data directory can be edited (host and ~/.agents skills are read-only)", domain.ErrInvalid)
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

// isWritableSkillPath enforces strict 0-intrusion: Vortex may ONLY edit SKILL.md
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
	return extensions.TestHook(ctx, p.Config, p.Worktree)
}

func (a *App) materializeProfile(t domain.Thread, cfg domain.RuntimeConfig) *agent.RuntimeProfile {
	if t.Role == "title" || t.Role == "reviewer" {
		noPersist := t.Role == "title" || strings.TrimSpace(t.ProviderID) == ""
		profile, err := extensions.MaterializeEphemeral(a.dataDir, "", t.Runtime, cfg.Env, noPersist)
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
	readOnlyPlan := strings.EqualFold(t.Runtime, "claude") &&
		domain.EffectiveMode(t.PermissionMode, cfg.Mode) == domain.ModeApprovalRequired
	rtSettings := a.runtimeSettings()
	profile, _, err := extensions.Materialize(extensions.MaterializeOptions{
		DataDir:            a.dataDir,
		Worktree:           t.Worktree,
		ProjectPath:        projectPath,
		Runtime:            t.Runtime,
		Settings:           extSettings,
		ReadOnlyPlan:       readOnlyPlan,
		EnableWorkspaceMCP: true,
		ComputerUseEnabled: rtSettings.ComputerUse.Enabled,
		EnableDesktopGuard: true,
		CodexExe:           rtSettings.ConfigFor("codex").Executable,
		ConfigEnv:          cfg.Env,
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
