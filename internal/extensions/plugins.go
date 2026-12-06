package extensions

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"sort"
	"strings"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/pluginjs"
)

const (
	maxCopyPluginBytes = 64 << 20
	maxCopyPluginFiles = 4000
)

// SharedPluginKey returns the canonical override key for an auto-discovered plugin
// under ~/.agents/plugins or <repo>/.agents/plugins.
func SharedPluginKey(origin domain.ExtensionOrigin, slug string) string {
	s := strings.ToLower(strings.TrimSpace(slug))
	if origin == domain.OriginProjectAgents {
		return "project-plugin:" + s
	}
	return "shared-plugin:" + s
}

// ManagedPluginKey returns the canonical key for a Kephal-managed plugin.
func ManagedPluginKey(id string) string {
	return "managed-plugin:" + strings.ToLower(strings.TrimSpace(id))
}

// UnpackedPlugin holds a plugin's metadata together with its unpacked cross-agent
// Skills, MCP servers, and Hooks so one plugin works seamlessly across Claude, Codex, and AGY.
type UnpackedPlugin struct {
	Item   domain.PluginItem
	Skills []domain.SkillItem
	MCPs   []domain.MCPItem
	Hooks  []domain.HookItem
}

type pluginManifestRaw struct {
	Name         string          `json:"name"`
	Version      string          `json:"version"`
	Description  string          `json:"description"`
	Commands     json.RawMessage `json:"commands"`
	Agents       json.RawMessage `json:"agents"`
	LSPServers   json.RawMessage `json:"lspServers"`
	OutputStyles json.RawMessage `json:"outputStyles"`
	MCPServers   json.RawMessage `json:"mcpServers"` // Claude plugins may declare MCP servers inline (object) or as a path (string).
}

// InspectPluginPath inspects either a plugin directory (Claude, Codex, AGY, Pi, moejs, or generic)
// OR a standalone single-file Pi extension (`.ts`, `.js`, `.mjs`).
func InspectPluginPath(path string, origin domain.ExtensionOrigin) (UnpackedPlugin, bool) {
	clean := filepath.Clean(strings.TrimSpace(path))
	if clean == "" {
		return UnpackedPlugin{}, false
	}
	st, err := os.Stat(clean)
	if err != nil {
		return UnpackedPlugin{}, false
	}
	if !st.IsDir() {
		if !isPiExtensionFile(clean) {
			return UnpackedPlugin{}, false
		}
		base := filepath.Base(clean)
		name := strings.TrimSuffix(base, filepath.Ext(base))
		id := Slugify(name)
		return UnpackedPlugin{
			Item: domain.PluginItem{
				ID:            id,
				Name:          name,
				Path:          clean,
				Format:        domain.PluginFormatPi,
				Origin:        origin,
				Enabled:       true,
				PiNativeExtra: []string{"extensions"},
				PiCompat:      AnalyzeLocalPiPluginCompat(clean),
			},
		}, true
	}
	return InspectPluginDir(clean, origin)
}

// InspectPluginDir parses a plugin directory in Claude (.claude-plugin/plugin.json),
// Codex (.codex-plugin/plugin.json), AGY (plugin.json), Pi (package.json / extensions/),
// or generic .agents bundle format and unpacks its Skills, MCP servers, and Hooks.
func InspectPluginDir(dir string, origin domain.ExtensionOrigin) (UnpackedPlugin, bool) {
	root := filepath.Clean(strings.TrimSpace(dir))
	if root == "" {
		return UnpackedPlugin{}, false
	}
	st, err := os.Stat(root)
	if err != nil || !st.IsDir() {
		return UnpackedPlugin{}, false
	}

	var (
		manifest pluginManifestRaw
		format   domain.PluginFormat
		foundMan bool
	)
	manifestCandidates := []struct {
		rel string
		fmt domain.PluginFormat
	}{
		{filepath.Join(".claude-plugin", "plugin.json"), domain.PluginFormatClaude},
		{filepath.Join(".codex-plugin", "plugin.json"), domain.PluginFormatCodex},
		{"plugin.json", domain.PluginFormatAGY},
	}
	for _, cand := range manifestCandidates {
		if raw, err := os.ReadFile(filepath.Join(root, cand.rel)); err == nil {
			if json.Unmarshal(raw, &manifest) == nil {
				format = cand.fmt
				foundMan = true
				break
			}
		}
	}

	// Unpack embedded moejs JS/TS script plugin configuration (if declared).
	scriptMan, hasScript, scriptErr := pluginjs.ParseManifest(root)

	// Inspect Pi package / extension conventions (`package.json` `pi`, `extensions/`, `prompts/`, `themes/`, `index.ts`).
	piMeta := inspectPiPluginMeta(root, foundMan, hasScript)

	// Unpack Skills under <root>/skills/* and any explicit Pi package `pi.skills` roots.
	rawSkills := scanSkillRoot(filepath.Join(root, "skills"), origin)
	if len(piMeta.SkillRoots) > 0 {
		seenSkillDir := make(map[string]bool, len(rawSkills))
		for _, sk := range rawSkills {
			seenSkillDir[canonicalDirKey(sk.Dir)] = true
		}
		for _, sr := range piMeta.SkillRoots {
			for _, sk := range scanSkillRoot(sr, origin) {
				ck := canonicalDirKey(sk.Dir)
				if !seenSkillDir[ck] {
					seenSkillDir[ck] = true
					rawSkills = append(rawSkills, sk)
				}
			}
		}
	}

	// Unpack MCP configs under <root>/.mcp.json, mcp.json, mcp_config.json, plus
	// servers a Claude manifest declares inline ("mcpServers": {...}).
	var rawMCPs []domain.MCPServerConfig
	seenMCP := make(map[string]struct{})
	var manifestMCPs []domain.MCPServerConfig
	if trimmed := bytes.TrimSpace(manifest.MCPServers); len(trimmed) > 0 && trimmed[0] == '{' {
		manifestMCPs, _ = ParseMCPJSONSnippet([]byte(`{"mcpServers":`+string(trimmed)+`}`), origin, filepath.Join(root, ".claude-plugin", "plugin.json"))
	}
	for _, fname := range []string{".mcp.json", "mcp.json", "mcp_config.json", ""} {
		list := manifestMCPs
		if fname != "" {
			list = parseJSONMCPFile(filepath.Join(root, fname), origin)
		}
		for _, srv := range list {
			low := strings.ToLower(strings.TrimSpace(srv.ID))
			if low == "" || isReservedMCPID(low) {
				continue
			}
			if _, dup := seenMCP[low]; dup {
				continue
			}
			seenMCP[low] = struct{}{}
			rawMCPs = append(rawMCPs, expandPluginVarsInMCP(srv, root))
		}
	}

	// Unpack Hooks under <root>/hooks/hooks.json or <root>/hooks.json
	var rawHooks []domain.HookConfig
	for _, rel := range []string{filepath.Join("hooks", "hooks.json"), "hooks.json"} {
		parsed := ParseHooksJSONFile(filepath.Join(root, rel), origin, root)
		if len(parsed) > 0 {
			rawHooks = append(rawHooks, parsed...)
			break
		}
	}

	// Detect Claude-native extra components (commands, agents, lsp, outputStyles)
	var nativeExtras []string
	if format == domain.PluginFormatClaude {
		if dirHasFiles(filepath.Join(root, "commands")) || hasNonEmptyJSON(manifest.Commands) {
			nativeExtras = append(nativeExtras, "commands")
		}
		if dirHasFiles(filepath.Join(root, "agents")) || hasNonEmptyJSON(manifest.Agents) {
			nativeExtras = append(nativeExtras, "agents")
		}
		if _, err := os.Stat(filepath.Join(root, ".lsp.json")); err == nil || hasNonEmptyJSON(manifest.LSPServers) {
			nativeExtras = append(nativeExtras, "lsp")
		}
		if hasNonEmptyJSON(manifest.OutputStyles) {
			nativeExtras = append(nativeExtras, "outputStyles")
		}
	}

	if !foundMan && !hasScript && !piMeta.IsPi && len(rawSkills) == 0 && len(rawMCPs) == 0 && len(rawHooks) == 0 {
		return UnpackedPlugin{}, false
	}
	if format == "" || (hasScript && format == domain.PluginFormatAGY && len(rawSkills) == 0 && len(rawMCPs) == 0 && len(rawHooks) == 0) {
		if hasScript {
			format = domain.PluginFormatScript
		} else if piMeta.IsPi {
			format = domain.PluginFormatPi
		} else {
			format = domain.PluginFormatGeneric
		}
	}

	name := strings.TrimSpace(manifest.Name)
	if name == "" && scriptMan != nil {
		name = scriptMan.Name
	}
	if name == "" && piMeta.Name != "" {
		name = piMeta.Name
	}
	if name == "" {
		name = filepath.Base(root)
	}
	version := strings.TrimSpace(manifest.Version)
	if version == "" {
		version = piMeta.Version
	}
	desc := strings.TrimSpace(manifest.Description)
	if desc == "" {
		desc = piMeta.Description
	}
	id := Slugify(name)

	var skillItems []domain.SkillItem
	var skillNames []string
	for _, sk := range rawSkills {
		skillNames = append(skillNames, sk.Name)
		skillItems = append(skillItems, domain.SkillItem{
			Key:         fmt.Sprintf("plugin:%s:skill:%s", id, strings.ToLower(sk.Slug)),
			Name:        sk.Name,
			Description: sk.Description,
			Path:        sk.Dir,
			SkillFile:   sk.SkillFile,
			Origin:      origin,
			PluginID:    id,
			Enabled:     true,
		})
	}
	sort.Strings(skillNames)

	var mcpItems []domain.MCPItem
	var mcpIDsList []string
	for _, srv := range rawMCPs {
		mcpIDsList = append(mcpIDsList, srv.ID)
		mcpItems = append(mcpItems, domain.MCPItem{
			Key:      fmt.Sprintf("plugin:%s:mcp:%s", id, strings.ToLower(srv.ID)),
			Config:   srv,
			PluginID: id,
		})
	}
	sort.Strings(mcpIDsList)

	var hookItems []domain.HookItem
	seenEv := make(map[domain.HookEvent]bool)
	var hookEvents []domain.HookEvent
	for i, hk := range rawHooks {
		hk.ID = fmt.Sprintf("%s-%s-%d", id, Slugify(string(hk.Event)), i)
		if hk.Name == "" {
			hk.Name = fmt.Sprintf("%s · %s", name, hk.Event)
		}
		hookItems = append(hookItems, domain.HookItem{
			Key:      fmt.Sprintf("plugin:%s:hook:%d", id, i),
			Config:   hk,
			PluginID: id,
		})
		if !seenEv[hk.Event] {
			seenEv[hk.Event] = true
			hookEvents = append(hookEvents, hk.Event)
		}
	}

	var (
		scriptCfg      *domain.PluginScriptConfig
		scriptCommands []domain.PluginCommandSpec
		scriptTools    []domain.PluginToolSpec
		scriptHooks    []domain.PluginHookSpec
		badgeHandler   string
		scriptErrStr   string
	)
	if scriptErr != nil {
		scriptErrStr = scriptErr.Error()
	}
	if scriptMan != nil {
		cfgCopy := scriptMan.Config
		scriptCfg = &cfgCopy
		badgeHandler = scriptMan.BadgeHandler
		for _, c := range scriptMan.Commands {
			c.PluginID = id
			c.PluginName = name
			scriptCommands = append(scriptCommands, c)
		}
		for _, t := range scriptMan.Tools {
			t.PluginID = id
			t.PluginName = name
			t.PluginDir = root
			scriptTools = append(scriptTools, t)
		}
		for idx, sh := range scriptMan.Hooks {
			scriptHooks = append(scriptHooks, sh)
			hk := domain.HookConfig{
				ID:             fmt.Sprintf("%s-script-%s-%d", id, Slugify(string(sh.Event)), idx),
				Name:           fmt.Sprintf("%s · %s", name, sh.Handler),
				Event:          sh.Event,
				Matcher:        sh.Matcher,
				Command:        fmt.Sprintf("moejs://%s/%s", id, sh.Handler),
				ScriptPluginID: id,
				ScriptDir:      root,
				ScriptHandler:  sh.Handler,
				Cwd:            root,
				TimeoutSec:     sh.TimeoutSec,
				Mode:           domain.HookModeUnified,
				Origin:         origin,
				SourcePath:     filepath.Join(root, "plugin.json"),
				Enabled:        true,
			}
			hookItems = append(hookItems, domain.HookItem{
				Key:      fmt.Sprintf("plugin:%s:script-hook:%d", id, idx),
				Config:   hk,
				PluginID: id,
			})
			if !seenEv[sh.Event] {
				seenEv[sh.Event] = true
				hookEvents = append(hookEvents, sh.Event)
			}
		}
	}

	var piCompat *domain.PiCompatReport
	if format == domain.PluginFormatPi || len(piMeta.NativeExtras) > 0 {
		piCompat = AnalyzeLocalPiPluginCompat(root)
	}

	return UnpackedPlugin{
		Item: domain.PluginItem{
			ID:                id,
			Name:              name,
			Version:           version,
			Description:       desc,
			Path:              root,
			Format:            format,
			Origin:            origin,
			Enabled:           true,
			SkillNames:        skillNames,
			MCPIDs:            mcpIDsList,
			HookEvents:        hookEvents,
			ClaudeNativeExtra: nativeExtras,
			PiNativeExtra:     piMeta.NativeExtras,
			PiCompat:          piCompat,
			Script:            scriptCfg,
			ScriptCommands:    scriptCommands,
			ScriptTools:       scriptTools,
			ScriptHooks:       scriptHooks,
			BadgeHandler:      badgeHandler,
			ScriptError:       scriptErrStr,
		},
		Skills: skillItems,
		MCPs:   mcpItems,
		Hooks:  hookItems,
	}, true
}

// CreateScriptPlugin scaffolds a new embedded moejs TypeScript plugin strictly inside
// <dataDir>/extensions/plugins/<slug> (0-intrusion on host CLI directories).
func CreateScriptPlugin(dataDir, name, description string) (domain.ManagedPlugin, error) {
	dir, id, err := pluginjs.ScaffoldStarterPlugin(dataDir, name, description)
	if err != nil {
		return domain.ManagedPlugin{}, err
	}
	desc := strings.TrimSpace(description)
	if desc == "" {
		desc = "Embedded moejs TypeScript plugin with slash command, MCP tool, hook, and status badge."
	}
	return domain.ManagedPlugin{
		ID:          id,
		Name:        strings.TrimSpace(name),
		Version:     "0.1.0",
		Description: desc,
		Path:        dir,
		Format:      domain.PluginFormatScript,
		Origin:      domain.OriginKephal,
		Enabled:     true,
	}, nil
}

func expandPluginVars(s, pluginRoot string) string {
	if s == "" || pluginRoot == "" {
		return s
	}
	r := strings.NewReplacer(
		"${CLAUDE_PLUGIN_ROOT}", pluginRoot,
		"$CLAUDE_PLUGIN_ROOT", pluginRoot,
		"${PLUGIN_ROOT}", pluginRoot,
		"$PLUGIN_ROOT", pluginRoot,
	)
	return r.Replace(s)
}

func expandPluginVarsInMCP(srv domain.MCPServerConfig, pluginRoot string) domain.MCPServerConfig {
	out := srv.Clone()
	out.Command = expandPluginVars(out.Command, pluginRoot)
	out.Cwd = expandPluginVars(out.Cwd, pluginRoot)
	if out.Cwd == "" && out.Transport == domain.MCPTransportStdio {
		out.Cwd = pluginRoot
	}
	out.URL = expandPluginVars(out.URL, pluginRoot)
	for i := range out.Args {
		out.Args[i] = expandPluginVars(out.Args[i], pluginRoot)
	}
	for k, v := range out.Env {
		out.Env[k] = expandPluginVars(v, pluginRoot)
	}
	for k, v := range out.Headers {
		out.Headers[k] = expandPluginVars(v, pluginRoot)
	}
	return out
}

func dirHasFiles(dir string) bool {
	entries, err := os.ReadDir(dir)
	return err == nil && len(entries) > 0
}

func hasNonEmptyJSON(raw json.RawMessage) bool {
	s := strings.TrimSpace(string(raw))
	return s != "" && s != "null" && s != "{}" && s != "[]" && s != `""`
}

// DiscoverVisiblePlugins discovers all plugins visible and manageable in Kephal:
// project .agents/plugins, global ~/.agents/plugins, and Kephal-managed plugins.
func DiscoverVisiblePlugins(settings domain.ExtensionSettings, home, worktree string) []UnpackedPlugin {
	var out []UnpackedPlugin
	seenKey := make(map[string]struct{})
	seenCanon := make(map[string]struct{})

	addDiscovered := func(dir string, origin domain.ExtensionOrigin) {
		up, ok := InspectPluginDir(dir, origin)
		if !ok {
			return
		}
		key := SharedPluginKey(origin, up.Item.ID)
		canon := canonicalDirKey(up.Item.Path)
		if _, dup := seenKey[key]; dup {
			return
		}
		if canon != "" {
			if _, dup := seenCanon[canon]; dup {
				return
			}
			seenCanon[canon] = struct{}{}
		}
		seenKey[key] = struct{}{}
		ov := settings.SharedPluginOverrides[key]
		up.Item.Key = key
		up.Item.Enabled = !ov.Disabled
		up.Item.Runtimes = domain.NormalizeRuntimeFilter(ov.Runtimes)
		out = append(out, up)
	}

	scanPluginsRoot := func(pluginsDir string, origin domain.ExtensionOrigin) {
		entries, err := os.ReadDir(pluginsDir)
		if err != nil {
			return
		}
		for _, e := range entries {
			if strings.HasPrefix(e.Name(), ".") {
				continue
			}
			full := filepath.Join(pluginsDir, e.Name())
			if st, err := os.Stat(full); err == nil && st.IsDir() {
				addDiscovered(full, origin)
			}
		}
	}

	// 1. Project universal .agents / .agent plugins
	for _, root := range ProjectAgentsRoots(worktree) {
		scanPluginsRoot(filepath.Join(root, "plugins"), domain.OriginProjectAgents)
	}

	// 2. Global universal ~/.agents / ~/.agent plugins
	for _, root := range SharedAgentsRoots(home) {
		scanPluginsRoot(filepath.Join(root, "plugins"), domain.OriginSharedAgents)
	}

	// 3. Kephal-managed / imported plugins
	for _, pl := range settings.ManagedPlugins {
		origin := pl.Origin
		if origin == "" {
			origin = domain.OriginKephal
		}
		up, ok := InspectPluginPath(pl.Path, origin)
		if !ok {
			// Keep visible even if path temporarily unavailable so user can remove it.
			up = UnpackedPlugin{
				Item: domain.PluginItem{
					ID:          pl.ID,
					Name:        pl.Name,
					Version:     pl.Version,
					Description: pl.Description,
					Path:        pl.Path,
					Source:      pl.Source,
					Format:      pl.Format,
					Origin:      origin,
				},
			}
		}
		key := ManagedPluginKey(pl.ID)
		canon := canonicalDirKey(pl.Path)
		if _, dup := seenKey[key]; dup {
			continue
		}
		if canon != "" {
			if _, dup := seenCanon[canon]; dup {
				continue
			}
			seenCanon[canon] = struct{}{}
		}
		seenKey[key] = struct{}{}
		up.Item.Key = key
		up.Item.ID = pl.ID
		up.Item.Source = pl.Source
		if pl.Format != "" && up.Item.Format == "" {
			up.Item.Format = pl.Format
		}
		up.Item.Origin = origin
		up.Item.Enabled = pl.Enabled
		up.Item.Runtimes = domain.NormalizeRuntimeFilter(pl.Runtimes)
		out = append(out, up)
	}

	// 4. Claude plugins enabled in ~/.claude/settings.json (user-level import).
	userPlugins, _ := DiscoverUserPlugins(settings, home)
	for _, up := range userPlugins {
		canon := canonicalDirKey(up.Item.Path)
		if _, dup := seenKey[up.Item.Key]; dup {
			continue
		}
		if canon != "" {
			if _, dup := seenCanon[canon]; dup {
				continue
			}
			seenCanon[canon] = struct{}{}
		}
		seenKey[up.Item.Key] = struct{}{}
		out = append(out, up)
	}

	sort.SliceStable(out, func(i, j int) bool {
		pi, pj := originRank(out[i].Item.Origin), originRank(out[j].Item.Origin)
		if pi != pj {
			return pi < pj
		}
		return strings.ToLower(out[i].Item.Name) < strings.ToLower(out[j].Item.Name)
	})
	return out
}

// ScanHostPlugins performs a read-only scan of private host CLI plugin locations
// (~/.claude/plugins/installed_plugins.json, ~/.codex/plugins, ~/.gemini/config/plugins).
func ScanHostPlugins(home string, visible []UnpackedPlugin) []domain.HostPluginCandidate {
	h := strings.TrimSpace(home)
	if h == "" {
		h, _ = os.UserHomeDir()
	}
	if h == "" {
		return nil
	}

	knownIDs := make(map[string]bool, len(visible))
	knownPaths := make(map[string]bool, len(visible))
	knownSources := make(map[string]bool, len(visible))
	for _, up := range visible {
		knownIDs[strings.ToLower(up.Item.ID)] = true
		if c := canonicalDirKey(up.Item.Path); c != "" {
			knownPaths[c] = true
		}
		if sk := normalizePiSourceKey(up.Item.Source); sk != "" {
			knownSources[sk] = true
		}
	}

	var out []domain.HostPluginCandidate
	seen := make(map[string]struct{})
	addCandidateWithSource := func(path string, origin domain.ExtensionOrigin, source string) {
		up, ok := InspectPluginPath(path, origin)
		if !ok {
			return
		}
		canon := canonicalDirKey(up.Item.Path)
		key := string(origin) + ":" + strings.ToLower(up.Item.ID)
		if _, dup := seen[key]; dup {
			return
		}
		seen[key] = struct{}{}
		srcKey := normalizePiSourceKey(source)
		imported := knownIDs[strings.ToLower(up.Item.ID)] ||
			(canon != "" && knownPaths[canon]) ||
			(srcKey != "" && knownSources[srcKey])
		out = append(out, domain.HostPluginCandidate{
			Key:               key,
			ID:                up.Item.ID,
			Name:              up.Item.Name,
			Version:           up.Item.Version,
			Description:       up.Item.Description,
			Path:              up.Item.Path,
			Source:            strings.TrimSpace(source),
			Format:            up.Item.Format,
			Origin:            origin,
			SkillCount:        len(up.Skills),
			MCPCount:          len(up.MCPs),
			HookCount:         len(up.Hooks),
			ClaudeNativeExtra: up.Item.ClaudeNativeExtra,
			PiNativeExtra:     up.Item.PiNativeExtra,
			Imported:          imported,
		})
	}
	addCandidate := func(dir string, origin domain.ExtensionOrigin) {
		addCandidateWithSource(dir, origin, "")
	}

	// 1. Claude Code installed_plugins.json
	if raw, err := os.ReadFile(filepath.Join(h, ".claude", "plugins", "installed_plugins.json")); err == nil {
		var reg struct {
			Plugins map[string][]struct {
				InstallPath string `json:"installPath"`
			} `json:"plugins"`
		}
		if json.Unmarshal(raw, &reg) == nil {
			keys := make([]string, 0, len(reg.Plugins))
			for k := range reg.Plugins {
				keys = append(keys, k)
			}
			sort.Strings(keys)
			for _, k := range keys {
				entries := reg.Plugins[k]
				for i := len(entries) - 1; i >= 0; i-- {
					if p := strings.TrimSpace(entries[i].InstallPath); p != "" {
						addCandidate(p, domain.OriginHostClaude)
						break
					}
				}
			}
		}
	}

	// 2. Codex ~/.codex/plugins (direct dirs + cache/*/*/* latest version)
	codexPluginsDir := filepath.Join(h, ".codex", "plugins")
	if entries, err := os.ReadDir(codexPluginsDir); err == nil {
		for _, e := range entries {
			name := e.Name()
			if strings.HasPrefix(name, ".") || name == "cache" || name == "data" {
				continue
			}
			addCandidate(filepath.Join(codexPluginsDir, name), domain.OriginHostCodex)
		}
	}
	if matches, err := filepath.Glob(filepath.Join(codexPluginsDir, "cache", "*", "*", "*")); err == nil {
		sort.Sort(sort.Reverse(sort.StringSlice(matches)))
		for _, m := range matches {
			addCandidate(m, domain.OriginHostCodex)
		}
	}

	// 3. AGY ~/.gemini/config/plugins/*
	agyPluginsDir := filepath.Join(h, ".gemini", "config", "plugins")
	if entries, err := os.ReadDir(agyPluginsDir); err == nil {
		for _, e := range entries {
			if strings.HasPrefix(e.Name(), ".") {
				continue
			}
			addCandidate(filepath.Join(agyPluginsDir, e.Name()), domain.OriginHostAGY)
		}
	}

	// 4. Pi ~/.pi/agent/extensions/* and ~/.pi/agent/settings.json packages/extensions (strictly read-only)
	scanHostPiPlugins(h, addCandidateWithSource)

	sort.SliceStable(out, func(i, j int) bool {
		if out[i].Origin != out[j].Origin {
			return out[i].Origin < out[j].Origin
		}
		return strings.ToLower(out[i].Name) < strings.ToLower(out[j].Name)
	})
	return out
}

// ImportPlugin imports a local plugin directory (Claude, Codex, AGY, Pi, or generic bundle)
// or standalone Pi extension file (`.ts`, `.js`, `.mjs`) into Kephal-managed storage or
// universal ~/.agents/plugins/. Oversized plugins (> 64 MiB or > 4000 files) fall back to
// safe read-only in-place referencing when importing to Kephal.
func ImportPlugin(dataDir, home, srcDir string, origin domain.ExtensionOrigin, intoShared bool) (domain.ManagedPlugin, error) {
	return ImportPluginWithSource(dataDir, home, srcDir, "", origin, intoShared)
}

// ImportPluginWithSource extends ImportPlugin with an optional original package source spec.
func ImportPluginWithSource(dataDir, home, srcPath, source string, origin domain.ExtensionOrigin, intoShared bool) (domain.ManagedPlugin, error) {
	up, ok := InspectPluginPath(srcPath, origin)
	if !ok {
		return domain.ManagedPlugin{}, fmt.Errorf("%w: no valid plugin manifest, Pi extension, skills, MCP, or hooks found in %s", domain.ErrInvalid, srcPath)
	}
	slug := Slugify(up.Item.ID)
	srcInfo, err := os.Stat(up.Item.Path)
	if err != nil {
		return domain.ManagedPlugin{}, err
	}

	var destDir string
	if intoShared {
		root := SharedAgentsDir(home)
		if root == "" {
			return domain.ManagedPlugin{}, fmt.Errorf("%w: could not resolve ~/.agents directory", domain.ErrInvalid)
		}
		destDir = filepath.Join(root, "plugins", slug)
		if !srcInfo.IsDir() {
			if err := copySinglePluginFile(up.Item.Path, destDir); err != nil {
				return domain.ManagedPlugin{}, err
			}
		} else if canonicalDirKey(up.Item.Path) != canonicalDirKey(destDir) {
			if err := copyPluginDir(up.Item.Path, destDir); err != nil {
				return domain.ManagedPlugin{}, err
			}
		}
		origin = domain.OriginSharedAgents
	} else {
		if strings.TrimSpace(dataDir) == "" {
			return domain.ManagedPlugin{}, fmt.Errorf("%w: data directory is required", domain.ErrInvalid)
		}
		destDir = filepath.Join(dataDir, "extensions", "plugins", slug)
		if !srcInfo.IsDir() {
			if err := copySinglePluginFile(up.Item.Path, destDir); err != nil {
				return domain.ManagedPlugin{}, err
			}
		} else if canonicalDirKey(up.Item.Path) != canonicalDirKey(destDir) {
			if err := copyPluginDir(up.Item.Path, destDir); err != nil {
				// Very large bundled plugin (>64 MiB): fall back to clean read-only in-place reference.
				_ = os.RemoveAll(destDir)
				destDir = up.Item.Path
			}
		}
		if origin == "" {
			origin = domain.OriginKephal
		}
	}

	var runtimes []string
	if up.Item.Format == domain.PluginFormatPi && len(up.Skills) == 0 && len(up.MCPs) == 0 && len(up.Hooks) == 0 {
		runtimes = []string{"pi"}
	}

	return domain.ManagedPlugin{
		ID:          slug,
		Name:        up.Item.Name,
		Version:     up.Item.Version,
		Description: up.Item.Description,
		Path:        destDir,
		Source:      strings.TrimSpace(source),
		Format:      up.Item.Format,
		Origin:      origin,
		Enabled:     true,
		Runtimes:    runtimes,
	}, nil
}

func copySinglePluginFile(srcFile, dstDir string) error {
	if err := os.RemoveAll(dstDir); err != nil {
		return err
	}
	if err := os.MkdirAll(dstDir, 0o700); err != nil {
		return err
	}
	in, err := os.Open(srcFile)
	if err != nil {
		return err
	}
	defer in.Close()
	outPath := filepath.Join(dstDir, filepath.Base(srcFile))
	out, err := os.OpenFile(outPath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if err != nil {
		return err
	}
	_, copyErr := io.Copy(out, io.LimitReader(in, maxCopyPluginBytes))
	closeErr := out.Close()
	return errors.Join(copyErr, closeErr)
}

// DeleteManagedPluginDir removes a copied plugin directory only if it resides
// strictly inside <dataDir>/extensions/plugins/.
func DeleteManagedPluginDir(dataDir, pluginDir string) error {
	if strings.TrimSpace(dataDir) == "" || strings.TrimSpace(pluginDir) == "" {
		return nil
	}
	root := filepath.Clean(filepath.Join(dataDir, "extensions", "plugins"))
	target := filepath.Clean(pluginDir)
	rel, err := filepath.Rel(root, target)
	if err != nil || rel == "." || strings.HasPrefix(rel, "..") || filepath.IsAbs(rel) {
		return nil
	}
	return os.RemoveAll(target)
}

func copyPluginDir(srcDir, dstDir string) error {
	if err := os.RemoveAll(dstDir); err != nil {
		return err
	}
	if err := os.MkdirAll(dstDir, 0o700); err != nil {
		return err
	}
	var totalBytes int64
	var totalFiles int
	return filepath.WalkDir(srcDir, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() && d.Name() == ".git" {
			return filepath.SkipDir
		}
		rel, err := filepath.Rel(srcDir, path)
		if err != nil || rel == "." {
			return err
		}
		target := filepath.Join(dstDir, rel)
		info, err := os.Stat(path)
		if err != nil {
			return nil
		}
		if info.IsDir() {
			return os.MkdirAll(target, 0o700)
		}
		if !info.Mode().IsRegular() {
			return nil
		}
		totalFiles++
		if totalFiles > maxCopyPluginFiles {
			return errors.New("plugin exceeds file copy limit")
		}
		totalBytes += info.Size()
		if totalBytes > maxCopyPluginBytes {
			return errors.New("plugin exceeds size copy limit")
		}
		in, err := os.Open(path)
		if err != nil {
			return err
		}
		defer in.Close()
		out, err := os.OpenFile(target, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, info.Mode()&0o755)
		if err != nil {
			return err
		}
		_, copyErr := io.Copy(out, in)
		closeErr := out.Close()
		return errors.Join(copyErr, closeErr)
	})
}
