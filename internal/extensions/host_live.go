package extensions

import (
	"os"
	"path/filepath"
	"sort"
	"strings"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
)

// Host live follow.
//
// Host Import lists what each agent CLI loads natively from $HOME (hooks, MCP
// servers, plugins). Kephal's isolation (--setting-sources=, --strict-mcp-config,
// private CODEX_HOME / DIMCODE_HOME / gemini dir / Pi agent dir) hides that
// config. Each Host Import candidate therefore has one of three states:
//
//   - imported:   a Kephal copy exists (Import button); the copy is what loads.
//   - live:       followed live, read from the host file at every launch and
//                 carried into the isolated profile of the runtime that
//                 declared it (ExtensionSettings.HostLive, default on).
//   - not_loaded: switched off per item (Shared*Overrides keyed by the
//                 candidate key), natively inactive, or already loaded from
//                 another source.
//
// The same scanners feed both the Host Import list and the launch plan, so the
// list always shows what actually loads. Nothing is loaded twice: a live item is
// skipped when an equal item is visible from another source (same event,
// matcher and command for hooks; same id or endpoint for MCP servers; same
// path or id for plugins).

func userHome(home string) string {
	if h := strings.TrimSpace(home); h != "" {
		return h
	}
	h, _ := os.UserHomeDir()
	return h
}

// hostItemDecision is the resolved state of one Host Import candidate.
type hostItemDecision struct {
	State domain.HostItemState
	Note  string
}

// hostLive is the resolved live-follow result for one $HOME.
type hostLive struct {
	Hooks     []domain.HookItem
	MCPs      []domain.MCPItem
	Plugins   []UnpackedPlugin
	Decisions map[string]hostItemDecision // by Host Import candidate key
	// MissingPlugins are Claude plugins enabled in ~/.claude/settings.json that
	// are not installed; they are listed so the user sees why nothing loads.
	MissingPlugins []domain.HostPluginCandidate
}

// kephalCopy marks an owner that is a Kephal-managed item (an imported copy).
const kephalCopy = "\x00kephal-copy"

// ownerOf returns kephalCopy for Kephal-managed items, else a readable source.
func ownerOf(key string, o domain.ExtensionOrigin) string {
	if strings.HasPrefix(key, "managed") {
		return kephalCopy
	}
	return originLabel(o)
}

func originLabel(o domain.ExtensionOrigin) string {
	switch {
	case o == domain.OriginKephal:
		return "Kephal (imported copy)"
	case o == domain.OriginSharedAgents:
		return "~/.agents"
	case o == domain.OriginProjectAgents:
		return "project .agents"
	case domain.RuntimeIDFromProjectOrigin(o) != "":
		return "project " + domain.RuntimeIDFromProjectOrigin(o) + " config"
	default:
		return string(o)
	}
}

func mcpEndpoint(cfg domain.MCPServerConfig) string {
	if u := strings.TrimSpace(cfg.URL); u != "" {
		return "url\x00" + u
	}
	if c := strings.TrimSpace(cfg.Command); c != "" {
		return "cmd\x00" + c + "\x00" + strings.Join(cfg.Args, "\x00")
	}
	return ""
}

// claudeEnabledPlugins returns ~/.claude/settings.json enabledPlugins resolved
// to install paths: enabled (canonical path -> name) and enabled-but-missing.
func claudeEnabledPlugins(h string) (enabled map[string]string, missing []string) {
	enabled = map[string]string{}
	raw, err := os.ReadFile(filepath.Join(h, ".claude", "settings.json"))
	if err != nil {
		return enabled, nil
	}
	var cfg struct {
		EnabledPlugins map[string]bool `json:"enabledPlugins"`
	}
	if json.Unmarshal(raw, &cfg) != nil {
		return enabled, nil
	}
	installed := claudeInstalledPlugins(h)
	names := make([]string, 0, len(cfg.EnabledPlugins))
	for name, on := range cfg.EnabledPlugins {
		if on {
			names = append(names, name)
		}
	}
	sort.Strings(names)
	for _, name := range names {
		path := installed[name]
		if path == "" {
			missing = append(missing, name)
			continue
		}
		if canon := canonicalDirKey(path); canon != "" {
			enabled[canon] = name
		}
	}
	return enabled, missing
}

// claudeInstalledPlugins maps "<name>@<marketplace>" to the newest install path
// from ~/.claude/plugins/installed_plugins.json.
func claudeInstalledPlugins(h string) map[string]string {
	out := map[string]string{}
	raw, err := os.ReadFile(filepath.Join(h, ".claude", "plugins", "installed_plugins.json"))
	if err != nil {
		return out
	}
	var reg struct {
		Plugins map[string][]struct {
			InstallPath string `json:"installPath"`
		} `json:"plugins"`
	}
	if json.Unmarshal(raw, &reg) != nil {
		return out
	}
	for name, entries := range reg.Plugins {
		for i := len(entries) - 1; i >= 0; i-- {
			if p := strings.TrimSpace(entries[i].InstallPath); p != "" {
				out[name] = p
				break
			}
		}
	}
	return out
}

// resolveHostLive decides every Host Import candidate's state and returns the
// items to follow live. others are the visible (managed, project, shared)
// items; an equal live item is never loaded in addition to them.
func resolveHostLive(settings domain.ExtensionSettings, home string, otherHooks []domain.HookItem, otherMCPs []domain.MCPItem, otherPlugins []UnpackedPlugin) hostLive {
	res := hostLive{Decisions: map[string]hostItemDecision{}}
	h := userHome(home)
	if h == "" {
		return res
	}
	on := settings.IsHostLiveEnabled()

	// Hooks.
	hookOwner := make(map[string]string, len(otherHooks))
	for _, it := range otherHooks {
		sig := hookSignature(it.Config)
		if _, ok := hookOwner[sig]; !ok {
			hookOwner[sig] = ownerOf(it.Key, it.Config.Origin)
		}
	}
	hostHooks, disabledFiles := scanHostHookConfigs(h)
	for _, cand := range hostHooks {
		hk := cand.Config
		switch owner, dup := hookOwner[hookSignature(hk)]; {
		case dup && owner == kephalCopy:
			res.Decisions[cand.Key] = hostItemDecision{domain.HostStateImported, "Kephal copy is used"}
		case dup:
			res.Decisions[cand.Key] = hostItemDecision{domain.HostStateNotLoaded, "Same hook already loads from " + owner}
		case !on:
			res.Decisions[cand.Key] = hostItemDecision{domain.HostStateNotLoaded, "Host config follow is off"}
		case settings.SharedHookOverrides[cand.Key].Disabled:
			res.Decisions[cand.Key] = hostItemDecision{domain.HostStateNotLoaded, "Switched off"}
		case disabledFiles[hk.SourcePath]:
			res.Decisions[cand.Key] = hostItemDecision{domain.HostStateNotLoaded, "disableAllHooks is set in " + hk.SourcePath}
		case !hk.Enabled:
			res.Decisions[cand.Key] = hostItemDecision{domain.HostStateNotLoaded, "Disabled in " + hk.SourcePath}
		default:
			res.Decisions[cand.Key] = hostItemDecision{domain.HostStateLive, ""}
			// Through the shim with the declaring runtime's protocol: stdout,
			// stderr and exit codes pass through and the payload gets "extra".
			hk.Mode = domain.HookModeUnified
			hk.Enabled = true
			res.Hooks = append(res.Hooks, domain.HookItem{Key: cand.Key, Config: hk.Clone()})
		}
	}

	// MCP servers. Keys match ScanHostCandidates: "<origin>:<lower id>".
	mcpOwnerByID := make(map[string]string, len(otherMCPs))
	mcpOwnerByEP := make(map[string]string, len(otherMCPs))
	for _, m := range otherMCPs {
		mcpOwnerByID[strings.ToLower(strings.TrimSpace(m.Config.ID))] = ownerOf(m.Key, m.Config.Origin)
		if ep := mcpEndpoint(m.Config); ep != "" {
			mcpOwnerByEP[ep] = ownerOf(m.Key, m.Config.Origin)
		}
	}
	seenMCP := map[string]struct{}{}
	for _, cfg := range scanHostMCPConfigs(h) {
		lowID := strings.ToLower(strings.TrimSpace(cfg.ID))
		if lowID == "" || isReservedMCPID(lowID) {
			continue
		}
		key := string(cfg.Origin) + ":" + lowID
		if _, dup := seenMCP[key]; dup {
			continue
		}
		seenMCP[key] = struct{}{}
		rt := domain.RuntimeIDFromHostOrigin(cfg.Origin)
		owner, dupID := mcpOwnerByID[lowID]
		if !dupID {
			owner, dupID = mcpOwnerByEP[mcpEndpoint(cfg)]
		}
		ov := settings.SharedMCPOverrides[key]
		switch {
		case dupID && owner == kephalCopy:
			res.Decisions[key] = hostItemDecision{domain.HostStateImported, "Kephal copy is used"}
		case dupID:
			res.Decisions[key] = hostItemDecision{domain.HostStateNotLoaded, "Same server already loads from " + owner}
		case rt == "claude" && strings.HasSuffix(filepath.ToSlash(cfg.SourcePath), ".claude/settings.json"):
			res.Decisions[key] = hostItemDecision{domain.HostStateNotLoaded, "Claude Code does not load MCP servers from settings.json"}
		case !on:
			res.Decisions[key] = hostItemDecision{domain.HostStateNotLoaded, "Host config follow is off"}
		case ov.Disabled:
			res.Decisions[key] = hostItemDecision{domain.HostStateNotLoaded, "Switched off"}
		case !cfg.Enabled:
			res.Decisions[key] = hostItemDecision{domain.HostStateNotLoaded, "Disabled in " + cfg.SourcePath}
		default:
			res.Decisions[key] = hostItemDecision{domain.HostStateLive, ""}
			// Bound to the runtime whose config declared it, unless the per-item
			// agent scope widens it. Env values and headers are carried as-is
			// into that runtime's 0600 profile file only.
			cfg.Runtimes = []string{rt}
			if rts := domain.NormalizeRuntimeFilter(ov.Runtimes); len(rts) > 0 {
				cfg.Runtimes = rts
			}
			cfg.Enabled = true
			res.MCPs = append(res.MCPs, domain.MCPItem{Key: key, Config: cfg.Clone()})
		}
	}

	// Plugins: Claude enabledPlugins only (keys match ScanHostPlugins).
	plugOwnerByPath := map[string]string{}
	plugOwnerByID := map[string]string{}
	for _, up := range otherPlugins {
		if c := canonicalDirKey(up.Item.Path); c != "" {
			plugOwnerByPath[c] = ownerOf(up.Item.Key, up.Item.Origin)
		}
		plugOwnerByID[strings.ToLower(up.Item.ID)] = ownerOf(up.Item.Key, up.Item.Origin)
	}
	enabled, missing := claudeEnabledPlugins(h)
	installed := claudeInstalledPlugins(h)
	names := make([]string, 0, len(installed))
	for name := range installed {
		names = append(names, name)
	}
	sort.Strings(names)
	for _, name := range names {
		up, ok := InspectPluginPath(installed[name], domain.OriginHostClaude)
		if !ok {
			continue
		}
		key := string(domain.OriginHostClaude) + ":" + strings.ToLower(up.Item.ID)
		canon := canonicalDirKey(up.Item.Path)
		owner, dup := plugOwnerByPath[canon]
		if !dup {
			owner, dup = plugOwnerByID[strings.ToLower(up.Item.ID)]
		}
		_, isEnabled := enabled[canon]
		switch {
		case dup && owner == kephalCopy:
			res.Decisions[key] = hostItemDecision{domain.HostStateImported, "Kephal copy is used"}
		case dup:
			res.Decisions[key] = hostItemDecision{domain.HostStateNotLoaded, "Same plugin already loads from " + owner}
		case !isEnabled:
			res.Decisions[key] = hostItemDecision{domain.HostStateNotLoaded, "Not enabled in ~/.claude/settings.json"}
		case !on:
			res.Decisions[key] = hostItemDecision{domain.HostStateNotLoaded, "Host config follow is off"}
		case settings.SharedPluginOverrides[key].Disabled:
			res.Decisions[key] = hostItemDecision{domain.HostStateNotLoaded, "Switched off"}
		default:
			res.Decisions[key] = hostItemDecision{domain.HostStateLive, ""}
			up.Item.Key = key
			up.Item.Source = name
			up.Item.Enabled = true
			up.Item.Runtimes = []string{"claude"}
			res.Plugins = append(res.Plugins, up)
		}
	}
	for _, name := range missing {
		key := string(domain.OriginHostClaude) + ":" + strings.ToLower(name)
		res.Decisions[key] = hostItemDecision{domain.HostStateNotLoaded, "Enabled in ~/.claude/settings.json but not installed under ~/.claude/plugins"}
		res.MissingPlugins = append(res.MissingPlugins, domain.HostPluginCandidate{
			Key: key, ID: name, Name: name, Source: name, Format: domain.PluginFormatClaude, Origin: domain.OriginHostClaude,
			State: domain.HostStateNotLoaded, StateNote: res.Decisions[key].Note,
		})
	}
	return res
}

// AnnotateHostCandidates fills State / StateNote on the Host Import lists from
// the same resolution the launch plan uses, and appends enabled-but-missing
// Claude plugins so the list explains why they do not load.
func AnnotateHostCandidates(settings domain.ExtensionSettings, home, worktree string, state *domain.ExtensionsState) {
	if state == nil {
		return
	}
	plugins := DiscoverVisiblePlugins(settings, home, worktree)
	live := resolveHostLive(settings, home, state.Hooks, state.MCPs, plugins)
	decide := func(key string, imported bool, fallback string) (domain.HostItemState, string) {
		if d, ok := live.Decisions[key]; ok {
			return d.State, d.Note
		}
		if imported {
			return domain.HostStateImported, "Kephal copy is used"
		}
		return domain.HostStateNotLoaded, fallback
	}
	for i := range state.HostHooks {
		c := &state.HostHooks[i]
		c.State, c.StateNote = decide(c.Key, c.Imported, "")
	}
	for i := range state.HostMCPs {
		c := &state.HostMCPs[i]
		c.State, c.StateNote = decide(c.Key, c.Imported, "")
	}
	for i := range state.HostPlugins {
		c := &state.HostPlugins[i]
		fallback := ""
		if c.Origin != domain.OriginHostClaude {
			fallback = "Live follow covers Claude enabledPlugins only; use Import"
		}
		c.State, c.StateNote = decide(c.Key, c.Imported, fallback)
	}
	state.HostPlugins = append(state.HostPlugins, live.MissingPlugins...)
}

// MCPSourceOf classifies where a resolved MCP item came from.
func MCPSourceOf(item domain.MCPItem) domain.HookSource {
	switch {
	case item.PluginID != "" || strings.HasPrefix(item.Key, "plugin:"):
		return domain.HookSourcePlugin
	case strings.HasPrefix(item.Key, "builtin-mcp:"):
		return domain.HookSourceBuiltin
	case domain.RuntimeIDFromHostOrigin(item.Config.Origin) != "":
		return domain.HookSourceHost
	case item.Config.Origin == domain.OriginSharedAgents:
		return domain.HookSourceShared
	case item.Config.Origin == domain.OriginProjectAgents:
		return domain.HookSourceProject
	default:
		return domain.HookSourceKephal
	}
}

// ActiveMCPsSummary converts resolved MCP items into the per-runtime summary
// (IDs and sources only; never env values or headers).
func ActiveMCPsSummary(items []domain.MCPItem) []domain.ActiveMCP {
	if len(items) == 0 {
		return nil
	}
	out := make([]domain.ActiveMCP, 0, len(items))
	for _, it := range items {
		out = append(out, domain.ActiveMCP{
			Key:      it.Key,
			ID:       it.Config.ID,
			Source:   MCPSourceOf(it),
			Origin:   it.Config.Origin,
			PluginID: it.PluginID,
		})
	}
	return out
}
