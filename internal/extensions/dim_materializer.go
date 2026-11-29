package extensions

import (
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"

	"github.com/MoeForge/moego/json"

	"vortex/internal/domain"
	agent "vortex/internal/runtime"
)

// --- DimAgent Materializer (dim-app-server direct RPC isolation) ---

const dimManagedMarker = ".vortex-managed"

type dimMaterializer struct{}

func (dimMaterializer) RuntimeID() string { return "dim" }

func (dimMaterializer) Materialize(opts MaterializeOptions, plan resolvedPlan) (*agent.RuntimeProfile, domain.RuntimeIsolationSummary, error) {
	summary := domain.RuntimeIsolationSummary{
		Runtime:            "dim",
		CleanStartup:       true,
		ProfileHash:        plan.ProfileHash,
		EnabledSkillCount:  len(plan.EnabledSkills),
		DisabledSkillCount: len(plan.DisabledSkills),
		EnabledMCPCount:    len(plan.EnabledMCPs),
		EnabledPluginCount: len(plan.EnabledPlugins),
		EnabledHookCount:   len(plan.EnabledHooks),
		SystemItemCount:    len(plan.SystemItems),
		IsolatedSources:    isolatedSourcesForRuntime("dim"),
	}
	if strings.TrimSpace(opts.DataDir) == "" {
		return nil, summary, fmt.Errorf("%w: data directory is required for DimAgent isolation", domain.ErrInvalid)
	}

	dimHome, err := ensureDimHome(opts.DataDir, opts.HomeDir)
	if err != nil {
		return nil, summary, err
	}

	// Dim's SkillsCatalog rejects any directory containing symlinks, so enabled skills
	// are materialized strictly as regular files under <dimHome>/.agents/skills/<name>.
	skillsDir := filepath.Join(dimHome, ".agents", "skills")
	if err := syncDimRegularSkillDirs(skillsDir, plan.EnabledSkills); err != nil {
		return nil, summary, fmt.Errorf("sync dim skills: %w", err)
	}

	// Write <dimHome>/hooks.json in Dim's native HooksDocument JSON schema.
	// Managed MCP servers are NOT written to mcp.json; they attach transiently per turn via TemporaryMcp.
	hooksBody, err := buildDimHooksDocumentJSON(plan.EnabledHooks, opts.VortexExe, opts.DataDir)
	if err != nil {
		return nil, summary, fmt.Errorf("build dim hooks.json: %w", err)
	}
	if err := writeFileAtomic(filepath.Join(dimHome, "hooks.json"), hooksBody, 0o600); err != nil {
		return nil, summary, err
	}

	return &agent.RuntimeProfile{
		Hash:         plan.ProfileHash,
		CleanStartup: true,
		Env: []domain.EnvVar{
			{Key: "DIMCODE_HOME", Value: dimHome},
		},
		WorkDir:       dimHome,
		EnabledSkills: toAgentSkillCommands("dim", plan.EnabledSkills),
		EnabledMCPs:   mcpIDs(plan.EnabledMCPs),
		MCPServers:    mcpConfigs(plan.EnabledMCPs),
		DisabledPaths: skillPaths(plan.DisabledSkills),
	}, summary, nil
}

func dimHomePath(dataDir string) string {
	return filepath.Join(dataDir, "runtime-profiles", "dim", "home")
}

// ensureDimHome prepares the single stable isolated Dim product home and
// bootstraps read-only credentials (auth.json, device-id) from host ~/.dimcode
// when missing in Vortex's isolated store.
func ensureDimHome(dataDir, homeDir string) (string, error) {
	if strings.TrimSpace(dataDir) == "" {
		return "", fmt.Errorf("%w: data directory is required for DimAgent isolation", domain.ErrInvalid)
	}
	dimHome := dimHomePath(dataDir)
	for _, dir := range []string{
		dimHome,
		filepath.Join(dimHome, "rust"),
		filepath.Join(dimHome, ".agents", "skills"),
	} {
		if err := os.MkdirAll(dir, 0o700); err != nil {
			return "", err
		}
		_ = os.Chmod(dir, 0o700)
	}
	bootstrapDimCredentials(homeDir, dimHome)
	return dimHome, nil
}

func bootstrapDimCredentials(homeDir, dimHome string) {
	homeDir = strings.TrimSpace(homeDir)
	if homeDir == "" {
		return
	}
	hostRoot := filepath.Join(homeDir, ".dimcode")
	if canonicalDirKey(hostRoot) == canonicalDirKey(dimHome) {
		return
	}
	for _, name := range []string{"auth.json", "device-id"} {
		src := filepath.Join(hostRoot, name)
		dst := filepath.Join(dimHome, name)
		if _, err := os.Lstat(dst); err == nil || !os.IsNotExist(err) {
			continue
		}
		info, err := os.Stat(src)
		if err != nil || info.IsDir() {
			continue
		}
		_ = copyFileAtomic(src, dst, 0o600)
	}
}

func syncDimRegularSkillDirs(skillsDir string, skills []domain.SkillItem) error {
	if err := os.MkdirAll(skillsDir, 0o700); err != nil {
		return err
	}

	desired := make(map[string]domain.SkillItem, len(skills))
	used := make(map[string]bool, len(skills))
	for _, sk := range skills {
		src := filepath.Clean(strings.TrimSpace(sk.Path))
		if src == "" {
			continue
		}
		info, err := os.Stat(src)
		if err != nil || !info.IsDir() {
			continue
		}
		base := sanitizeDimSkillDirName(sk.Key, filepath.Base(src))
		name := base
		for n := 2; used[name]; n++ {
			name = fmt.Sprintf("%s-%d", base, n)
		}
		used[name] = true
		desired[name] = sk
	}

	// Clean up stale Vortex-managed skill directories (or stray symlinks) without touching user dirs.
	if entries, err := os.ReadDir(skillsDir); err == nil {
		for _, entry := range entries {
			p := filepath.Join(skillsDir, entry.Name())
			if entry.Type()&os.ModeSymlink != 0 {
				_ = os.Remove(p)
				continue
			}
			if !entry.IsDir() {
				continue
			}
			marker := filepath.Join(p, dimManagedMarker)
			if _, err := os.Stat(marker); err == nil {
				if err := os.RemoveAll(p); err != nil {
					return err
				}
			}
		}
	}

	for name, sk := range desired {
		dstDir := filepath.Join(skillsDir, name)
		if err := copyDimSkillRegularFiles(sk.Path, dstDir); err != nil {
			return err
		}
	}
	return nil
}

func sanitizeDimSkillDirName(id, fallbackBase string) string {
	cand := strings.TrimSpace(fallbackBase)
	if cand == "" || cand == "." || cand == ".." {
		cand = strings.TrimSpace(id)
	}
	cand = strings.NewReplacer("/", "-", "\\", "-", ":", "-", " ", "-").Replace(cand)
	cand = strings.Trim(cand, ".-")
	if cand == "" {
		return "skill"
	}
	return cand
}

func copyDimSkillRegularFiles(srcDir, dstDir string) error {
	if err := os.MkdirAll(dstDir, 0o700); err != nil {
		return err
	}
	err := filepath.WalkDir(srcDir, func(path string, d fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		// Never copy or preserve symlinks because Dim's SkillsCatalog refuses symlink entries.
		if d.Type()&os.ModeSymlink != 0 {
			if d.IsDir() {
				return filepath.SkipDir
			}
			return nil
		}
		rel, err := filepath.Rel(srcDir, path)
		if err != nil {
			return err
		}
		if rel == "." {
			return nil
		}
		if d.Name() == dimManagedMarker {
			return nil
		}
		target := filepath.Join(dstDir, rel)
		if d.IsDir() {
			return os.MkdirAll(target, 0o700)
		}
		return copyFileAtomic(path, target, 0o600)
	})
	if err != nil {
		return err
	}
	return writeFileAtomic(filepath.Join(dstDir, dimManagedMarker), []byte("managed-by-vortex\n"), 0o600)
}

type dimHookHandlerSetting struct {
	Type    string `json:"type"`
	Command string `json:"command"`
	Timeout int    `json:"timeout,omitempty"`
}

type dimHookGroup struct {
	Matcher string                  `json:"matcher,omitempty"`
	Hooks   []dimHookHandlerSetting `json:"hooks"`
}

type dimHooksDocument struct {
	Hooks           map[string][]dimHookGroup `json:"hooks"`
	DisableAllHooks bool                      `json:"disableAllHooks"`
}

func buildDimHooksDocumentJSON(hooks []domain.HookItem, vortexExe, dataDir string) ([]byte, error) {
	doc := dimHooksDocument{
		Hooks:           make(map[string][]dimHookGroup),
		DisableAllHooks: false,
	}
	for _, it := range hooks {
		hk := it.Config
		if !domain.HookEventSupportsRuntime(hk.Event, "dim") {
			continue
		}
		cmd := buildHookCommand(hk, "dim", vortexExe, dataDir)
		if strings.TrimSpace(cmd) == "" {
			continue
		}
		ev := string(domain.NormalizeHookEvent(hk.Event))
		entry := dimHookHandlerSetting{
			Type:    "command",
			Command: cmd,
		}
		if hk.TimeoutSec > 0 {
			entry.Timeout = hk.TimeoutSec
		}
		group := dimHookGroup{
			Matcher: strings.TrimSpace(hk.Matcher),
			Hooks:   []dimHookHandlerSetting{entry},
		}
		doc.Hooks[ev] = append(doc.Hooks[ev], group)
	}
	b, err := json.MarshalIndent(doc, "", "  ")
	if err != nil {
		return nil, err
	}
	return append(b, '\n'), nil
}
