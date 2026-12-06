package extensions

import (
	"errors"
	"fmt"
	"io"
	"io/fs"
	"maps"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/platform"
	agent "kephal/internal/runtime"
)

const (
	maxImportSkillBytes = 20 << 20
	maxImportSkillFiles = 200
)

// SharedAgentsDir returns the primary universal ~/.agents directory for home.
func SharedAgentsDir(home string) string {
	h := strings.TrimSpace(home)
	if h == "" {
		h, _ = os.UserHomeDir()
	}
	if h == "" {
		return ""
	}
	return filepath.Join(h, ".agents")
}

// SharedAgentsRoots returns existing universal user-level .agents / .agent roots
// in priority order (~/.agents first, then ~/.agent if present).
func SharedAgentsRoots(home string) []string {
	h := strings.TrimSpace(home)
	if h == "" {
		h, _ = os.UserHomeDir()
	}
	if h == "" {
		return nil
	}
	var roots []string
	for _, name := range []string{".agents", ".agent"} {
		dir := filepath.Join(h, name)
		if st, err := os.Stat(dir); err == nil && st.IsDir() {
			roots = append(roots, dir)
		}
	}
	return roots
}

// ProjectAgentsRoots returns existing project-level .agents / .agent roots under worktree.
func ProjectAgentsRoots(worktree string) []string {
	wt := strings.TrimSpace(worktree)
	if wt == "" {
		return nil
	}
	var roots []string
	for _, name := range []string{".agents", ".agent"} {
		dir := filepath.Join(wt, name)
		if st, err := os.Stat(dir); err == nil && st.IsDir() {
			roots = append(roots, dir)
		}
	}
	return roots
}

// SharedSkillKey returns the canonical override key for an auto-discovered skill
// inside universal ~/.agents or project .agents directories.
func SharedSkillKey(origin domain.ExtensionOrigin, slug string) string {
	s := strings.ToLower(strings.TrimSpace(slug))
	if origin == domain.OriginProjectAgents {
		return "project:" + s
	}
	return "shared:" + s
}

// ManagedSkillKey returns the canonical key for a Kephal-managed skill.
func ManagedSkillKey(id string) string {
	return "managed:" + strings.ToLower(strings.TrimSpace(id))
}

// SharedMCPKey returns the canonical override key for an auto-discovered MCP server
// inside universal ~/.agents or project .agents directories.
func SharedMCPKey(origin domain.ExtensionOrigin, id string) string {
	s := strings.ToLower(strings.TrimSpace(id))
	if origin == domain.OriginProjectAgents {
		return "project-mcp:" + s
	}
	return "shared-mcp:" + s
}

// ManagedMCPKey returns the canonical key for a Kephal-managed MCP server.
func ManagedMCPKey(id string) string {
	return "managed-mcp:" + strings.ToLower(strings.TrimSpace(id))
}

// rawSkillEntry represents one SKILL.md directory discovered on disk.
type rawSkillEntry struct {
	Slug        string
	Name        string
	Description string
	Dir         string
	SkillFile   string
	Origin      domain.ExtensionOrigin
}

func scanSkillRoot(skillsDir string, origin domain.ExtensionOrigin) []rawSkillEntry {
	entries, err := os.ReadDir(skillsDir)
	if err != nil {
		return nil
	}
	out := make([]rawSkillEntry, 0, len(entries))
	for _, e := range entries {
		subName := e.Name()
		if strings.HasPrefix(subName, ".") {
			continue
		}
		dirPath := filepath.Join(skillsDir, subName)
		st, err := os.Stat(dirPath)
		if err != nil || !st.IsDir() {
			continue
		}
		skillFile := filepath.Join(dirPath, "SKILL.md")
		raw, err := os.ReadFile(skillFile)
		if err != nil {
			continue
		}
		fm := agent.ParseFrontmatter(string(raw))
		name := strings.TrimSpace(fm.Name)
		if name == "" {
			name = subName
		}
		if strings.HasPrefix(name, "__") {
			continue
		}
		out = append(out, rawSkillEntry{
			Slug:        subName,
			Name:        name,
			Description: fm.Description,
			Dir:         dirPath,
			SkillFile:   skillFile,
			Origin:      origin,
		})
	}
	return out
}

// DiscoverVisibleSkills builds the unified list of all skills visible and
// manageable in Kephal: project .agents, global ~/.agents, and Kephal-managed skills.
// Universal .agents items are enabled by default unless overridden in settings.
func DiscoverVisibleSkills(settings domain.ExtensionSettings, home, worktree string) []domain.SkillItem {
	var out []domain.SkillItem
	seenKey := make(map[string]struct{})
	seenCanonPath := make(map[string]struct{})

	addDiscovered := func(e rawSkillEntry) {
		key := SharedSkillKey(e.Origin, e.Slug)
		canon := canonicalDirKey(e.Dir)
		if _, ok := seenKey[key]; ok {
			return
		}
		if canon != "" {
			if _, ok := seenCanonPath[canon]; ok {
				return
			}
			seenCanonPath[canon] = struct{}{}
		}
		seenKey[key] = struct{}{}

		ov := settings.SharedSkillOverrides[key]
		out = append(out, domain.SkillItem{
			Key:         key,
			Name:        e.Name,
			Description: e.Description,
			Path:        e.Dir,
			SkillFile:   e.SkillFile,
			Origin:      e.Origin,
			Enabled:     !ov.Disabled,
			Runtimes:    domain.NormalizeRuntimeFilter(ov.Runtimes),
			Editable:    true,
		})
	}

	// 1. Project universal .agents / .agent (highest precedence)
	for _, root := range ProjectAgentsRoots(worktree) {
		for _, e := range scanSkillRoot(filepath.Join(root, "skills"), domain.OriginProjectAgents) {
			addDiscovered(e)
		}
	}

	// 2. Global universal ~/.agents / ~/.agent (auto-read & manageable)
	for _, root := range SharedAgentsRoots(home) {
		for _, e := range scanSkillRoot(filepath.Join(root, "skills"), domain.OriginSharedAgents) {
			addDiscovered(e)
		}
	}

	// 3. Kephal-managed / imported skills
	for _, sk := range settings.ManagedSkills {
		dir := strings.TrimSpace(sk.Path)
		if dir == "" {
			continue
		}
		skillFile := filepath.Join(dir, "SKILL.md")
		name := strings.TrimSpace(sk.Name)
		desc := strings.TrimSpace(sk.Description)
		if raw, err := os.ReadFile(skillFile); err == nil {
			fm := agent.ParseFrontmatter(string(raw))
			if strings.TrimSpace(fm.Name) != "" {
				name = strings.TrimSpace(fm.Name)
			}
			if fm.Description != "" {
				desc = fm.Description
			}
		}
		if name == "" {
			name = filepath.Base(dir)
		}
		key := ManagedSkillKey(sk.ID)
		canon := canonicalDirKey(dir)
		if _, ok := seenKey[key]; ok {
			continue
		}
		if canon != "" {
			if _, ok := seenCanonPath[canon]; ok {
				continue
			}
			seenCanonPath[canon] = struct{}{}
		}
		seenKey[key] = struct{}{}
		origin := sk.Origin
		if origin == "" {
			origin = domain.OriginKephal
		}
		out = append(out, domain.SkillItem{
			Key:         key,
			Name:        name,
			Description: desc,
			Path:        dir,
			SkillFile:   skillFile,
			Origin:      origin,
			Enabled:     sk.Enabled,
			Runtimes:    domain.NormalizeRuntimeFilter(sk.Runtimes),
			Editable:    true,
		})
	}

	sort.SliceStable(out, func(i, j int) bool {
		pi, pj := originRank(out[i].Origin), originRank(out[j].Origin)
		if pi != pj {
			return pi < pj
		}
		return strings.ToLower(out[i].Name) < strings.ToLower(out[j].Name)
	})
	return out
}

func originRank(o domain.ExtensionOrigin) int {
	switch o {
	case domain.OriginProjectAgents, domain.OriginProjectClaude, domain.OriginProjectCodex, domain.OriginProjectDim:
		return 0
	case domain.OriginKephal:
		return 1
	case domain.OriginHostClaude, domain.OriginHostCodex, domain.OriginHostAGY, domain.OriginHostPi:
		return 2
	case domain.OriginSharedAgents:
		return 3
	default:
		return 4
	}
}

func canonicalDirKey(dir string) string {
	clean := strings.TrimSpace(dir)
	if clean == "" {
		return ""
	}
	return platform.CanonicalPath(clean)
}

// isReservedMCPID protects the built-in names and their legacy spellings.
func isReservedMCPID(id string) bool {
	return domain.CanonicalBuiltinMCPID(id) != ""
}

// DiscoverVisibleMCPs builds the unified list of all MCP servers visible and
// manageable in Kephal: project .agents, global ~/.agents, and Kephal-managed servers.
func DiscoverVisibleMCPs(settings domain.ExtensionSettings, home, worktree string) []domain.MCPItem {
	var out []domain.MCPItem
	seenID := make(map[string]struct{})

	addDiscovered := func(cfg domain.MCPServerConfig) {
		lowID := strings.ToLower(strings.TrimSpace(cfg.ID))
		if lowID == "" || isReservedMCPID(lowID) {
			return
		}
		if _, dup := seenID[lowID]; dup {
			return
		}
		seenID[lowID] = struct{}{}
		key := SharedMCPKey(cfg.Origin, cfg.ID)
		ov := settings.SharedMCPOverrides[key]
		cfg.Enabled = !ov.Disabled
		cfg.Runtimes = domain.NormalizeRuntimeFilter(ov.Runtimes)
		out = append(out, domain.MCPItem{
			Key:    key,
			Config: cfg.Clone(),
		})
	}

	// 1. Kephal-managed MCP servers take explicit priority if IDs match.
	for _, srv := range settings.MCPServers {
		lowID := strings.ToLower(strings.TrimSpace(srv.ID))
		if lowID == "" || isReservedMCPID(lowID) {
			continue
		}
		if _, dup := seenID[lowID]; dup {
			continue
		}
		seenID[lowID] = struct{}{}
		out = append(out, domain.MCPItem{
			Key:    ManagedMCPKey(srv.ID),
			Config: srv.Clone(),
		})
	}

	// 2. Project universal .agents / .agent MCP configs
	for _, root := range ProjectAgentsRoots(worktree) {
		for _, fname := range []string{"mcp.json", "mcp_config.json"} {
			for _, cfg := range parseJSONMCPFile(filepath.Join(root, fname), domain.OriginProjectAgents) {
				addDiscovered(cfg)
			}
		}
	}

	// 3. Global universal ~/.agents / ~/.agent MCP configs
	for _, root := range SharedAgentsRoots(home) {
		for _, fname := range []string{"mcp.json", "mcp_config.json"} {
			for _, cfg := range parseJSONMCPFile(filepath.Join(root, fname), domain.OriginSharedAgents) {
				addDiscovered(cfg)
			}
		}
	}

	sort.SliceStable(out, func(i, j int) bool {
		pi, pj := originRank(out[i].Config.Origin), originRank(out[j].Config.Origin)
		if pi != pj {
			return pi < pj
		}
		return strings.ToLower(out[i].Config.ID) < strings.ToLower(out[j].Config.ID)
	})
	return out
}

// DiscoverSystemSkills collects each agent's built-in system skills and commands
// that Kephal always preserves under clean startup.
func DiscoverSystemSkills(home string) map[string][]domain.AgentCommand {
	h := strings.TrimSpace(home)
	if h == "" {
		h, _ = os.UserHomeDir()
	}
	out := map[string][]domain.AgentCommand{
		"claude": filterSystemCommands(agent.BuiltinCommandsForRuntime("claude")),
		"codex":  nil,
		"agy":    nil,
		"pi":     filterSystemCommands(agent.BuiltinCommandsForRuntime("pi")),
		"dim":    filterSystemCommands(agent.BuiltinCommandsForRuntime("dim")),
	}

	var codexList [][]domain.AgentCommand
	if h != "" {
		codexList = append(codexList, agent.ScanSkillsDir(filepath.Join(h, ".codex", "skills", ".system"), "codex", "system"))
	}
	codexList = append(codexList, filterSystemCommands(agent.BuiltinCommandsForRuntime("codex")))
	out["codex"] = domain.MergeAgentCommands(codexList...)

	var agyList [][]domain.AgentCommand
	if h != "" {
		agyList = append(agyList, agent.ScanSkillsDir(filepath.Join(h, ".gemini", "antigravity-cli", "builtin", "skills"), "agy", "builtin"))
	}
	agyList = append(agyList, filterSystemCommands(agent.BuiltinCommandsForRuntime("agy")))
	out["agy"] = domain.MergeAgentCommands(agyList...)

	return out
}

func filterSystemCommands(cmds []domain.AgentCommand) []domain.AgentCommand {
	out := make([]domain.AgentCommand, 0, len(cmds))
	for _, c := range cmds {
		if c.Scope == "builtin" || c.Scope == "system" {
			out = append(out, c)
		}
	}
	return out
}

// ScanHostCandidates performs a read-only scan of private host CLI directories
// (~/.claude, ~/.codex, ~/.gemini/config) so users can selectively import items
// without clean startup ever auto-loading unmanaged clutter.
func ScanHostCandidates(home string, visibleSkills []domain.SkillItem, visibleMCPs []domain.MCPItem) ([]domain.HostSkillCandidate, []domain.HostMCPCandidate) {
	h := strings.TrimSpace(home)
	if h == "" {
		h, _ = os.UserHomeDir()
	}
	if h == "" {
		return nil, nil
	}

	knownSkillNames := make(map[string]bool, len(visibleSkills))
	knownSkillPaths := make(map[string]bool, len(visibleSkills))
	for _, sk := range visibleSkills {
		knownSkillNames[strings.ToLower(strings.TrimSpace(sk.Name))] = true
		if c := canonicalDirKey(sk.Path); c != "" {
			knownSkillPaths[c] = true
		}
	}
	knownMCPIDs := make(map[string]bool, len(visibleMCPs))
	for _, m := range visibleMCPs {
		knownMCPIDs[strings.ToLower(strings.TrimSpace(m.Config.ID))] = true
	}

	var hostSkills []domain.HostSkillCandidate
	seenHostSkill := make(map[string]struct{})
	scanSkillSource := func(dir string, origin domain.ExtensionOrigin) {
		for _, e := range scanSkillRoot(dir, origin) {
			canon := canonicalDirKey(e.Dir)
			// Skip symlinks pointing directly into ~/.agents/skills (already visible as shared-agents).
			if canon != "" && knownSkillPaths[canon] {
				continue
			}
			key := string(origin) + ":" + strings.ToLower(e.Slug)
			if _, dup := seenHostSkill[key]; dup {
				continue
			}
			seenHostSkill[key] = struct{}{}
			hostSkills = append(hostSkills, domain.HostSkillCandidate{
				Key:         key,
				Name:        e.Name,
				Description: e.Description,
				Path:        e.Dir,
				Origin:      origin,
				Imported:    knownSkillNames[strings.ToLower(strings.TrimSpace(e.Name))],
			})
		}
	}
	scanSkillSource(filepath.Join(h, ".claude", "skills"), domain.OriginHostClaude)
	scanSkillSource(filepath.Join(h, ".codex", "skills"), domain.OriginHostCodex)
	scanSkillSource(filepath.Join(h, ".gemini", "config", "skills"), domain.OriginHostAGY)
	scanSkillSource(filepath.Join(h, ".gemini", "antigravity-cli", "skills"), domain.OriginHostAGY)
	scanSkillSource(filepath.Join(h, ".pi", "agent", "skills"), domain.OriginHostPi)

	sort.SliceStable(hostSkills, func(i, j int) bool {
		if hostSkills[i].Origin != hostSkills[j].Origin {
			return hostSkills[i].Origin < hostSkills[j].Origin
		}
		return strings.ToLower(hostSkills[i].Name) < strings.ToLower(hostSkills[j].Name)
	})

	var hostMCPs []domain.HostMCPCandidate
	seenHostMCP := make(map[string]struct{})
	addHostMCP := func(cfg domain.MCPServerConfig) {
		lowID := strings.ToLower(strings.TrimSpace(cfg.ID))
		if lowID == "" || isReservedMCPID(lowID) {
			return
		}
		key := string(cfg.Origin) + ":" + lowID
		if _, dup := seenHostMCP[key]; dup {
			return
		}
		seenHostMCP[key] = struct{}{}
		hostMCPs = append(hostMCPs, domain.HostMCPCandidate{
			Key:      key,
			Config:   cfg.Clone(),
			Imported: knownMCPIDs[lowID],
		})
	}

	for _, cfg := range scanHostMCPConfigs(h) {
		addHostMCP(cfg)
	}

	sort.SliceStable(hostMCPs, func(i, j int) bool {
		if hostMCPs[i].Config.Origin != hostMCPs[j].Config.Origin {
			return hostMCPs[i].Config.Origin < hostMCPs[j].Config.Origin
		}
		return strings.ToLower(hostMCPs[i].Config.ID) < strings.ToLower(hostMCPs[j].Config.ID)
	})
	return hostSkills, hostMCPs
}

// scanHostMCPConfigs reads MCP servers from the host CLI config files, in
// order: ~/.claude.json (top-level mcpServers only), ~/.claude/settings.json,
// ~/.codex/config.toml, ~/.gemini/config/mcp_config.json, ~/.pi/agent/mcp.json.
func scanHostMCPConfigs(h string) []domain.MCPServerConfig {
	var out []domain.MCPServerConfig
	out = append(out, readClaudeJSONMCPs(filepath.Join(h, ".claude.json"))...)
	out = append(out, parseJSONMCPFile(filepath.Join(h, ".claude", "settings.json"), domain.OriginHostClaude)...)
	out = append(out, parseCodexTOMLMCPs(filepath.Join(h, ".codex", "config.toml"), domain.OriginHostCodex)...)
	out = append(out, parseJSONMCPFile(filepath.Join(h, ".gemini", "config", "mcp_config.json"), domain.OriginHostAGY)...)
	out = append(out, parseJSONMCPFile(filepath.Join(h, ".pi", "agent", "mcp.json"), domain.OriginHostPi)...)
	return out
}

// readClaudeJSONMCPs parses only the top-level "mcpServers" object of
// ~/.claude.json (the file holds much more than MCP config).
func readClaudeJSONMCPs(path string) []domain.MCPServerConfig {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil
	}
	var top map[string]json.RawMessage
	if json.Unmarshal(raw, &top) != nil {
		return nil
	}
	servers, ok := top["mcpServers"]
	if !ok {
		return nil
	}
	list, err := ParseMCPJSONSnippet([]byte(`{"mcpServers":`+string(servers)+`}`), domain.OriginHostClaude, path)
	if err != nil {
		return nil
	}
	return list
}

// ParseMCPJSONSnippet parses a standard `{"mcpServers": {...}}` (or bare `{ "<id>": {...} }`)
// JSON payload into normalized MCPServerConfig entries.
func ParseMCPJSONSnippet(raw []byte, origin domain.ExtensionOrigin, sourcePath string) ([]domain.MCPServerConfig, error) {
	var top map[string]json.RawMessage
	if err := json.Unmarshal(raw, &top); err != nil {
		return nil, err
	}
	serversMap := top
	if nested, ok := top["mcpServers"]; ok {
		var m map[string]json.RawMessage
		if err := json.Unmarshal(nested, &m); err != nil {
			return nil, err
		}
		serversMap = m
	} else if nested, ok := top["mcp_servers"]; ok {
		var m map[string]json.RawMessage
		if err := json.Unmarshal(nested, &m); err != nil {
			return nil, err
		}
		serversMap = m
	}
	var out []domain.MCPServerConfig
	for id, rawDef := range serversMap {
		var def struct {
			Type              string            `json:"type"`
			Command           string            `json:"command"`
			Args              []string          `json:"args"`
			Cwd               string            `json:"cwd"`
			Env               map[string]string `json:"env"`
			URL               string            `json:"url"`
			ServerURL         string            `json:"serverUrl"`
			HTTPURL           string            `json:"httpUrl"`
			Headers           map[string]string `json:"headers"`
			HTTPHeaders       map[string]string `json:"http_headers"`
			BearerTokenEnv    string            `json:"bearer_token_env_var"`
			Disabled          bool              `json:"disabled"`
			Enabled           *bool             `json:"enabled"`
			StartupTimeoutSec int               `json:"startup_timeout_sec"`
			ToolTimeoutSec    int               `json:"tool_timeout_sec"`
		}
		if err := json.Unmarshal(rawDef, &def); err != nil {
			continue
		}
		urlVal := firstNonEmpty(def.URL, def.ServerURL, def.HTTPURL)
		cmdVal := strings.TrimSpace(def.Command)
		if urlVal == "" && cmdVal == "" {
			continue
		}
		transport := domain.MCPTransportStdio
		if urlVal != "" || strings.EqualFold(def.Type, "http") || strings.EqualFold(def.Type, "streamable-http") || strings.EqualFold(def.Type, "sse") {
			transport = domain.MCPTransportHTTP
		}
		headers := maps.Clone(def.Headers)
		if len(headers) == 0 && len(def.HTTPHeaders) > 0 {
			headers = maps.Clone(def.HTTPHeaders)
		}
		enabled := !def.Disabled
		if def.Enabled != nil {
			enabled = *def.Enabled
		}
		out = append(out, domain.MCPServerConfig{
			ID:                strings.TrimSpace(id),
			Name:              strings.TrimSpace(id),
			Transport:         transport,
			Command:           cmdVal,
			Args:              def.Args,
			Cwd:               strings.TrimSpace(def.Cwd),
			Env:               maps.Clone(def.Env),
			URL:               urlVal,
			Headers:           headers,
			BearerTokenEnv:    strings.TrimSpace(def.BearerTokenEnv),
			StartupTimeoutSec: def.StartupTimeoutSec,
			ToolTimeoutSec:    def.ToolTimeoutSec,
			Origin:            origin,
			SourcePath:        sourcePath,
			Enabled:           enabled,
		})
	}
	sort.Slice(out, func(i, j int) bool { return strings.ToLower(out[i].ID) < strings.ToLower(out[j].ID) })
	return out, nil
}

func parseJSONMCPFile(path string, origin domain.ExtensionOrigin) []domain.MCPServerConfig {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil
	}
	list, err := ParseMCPJSONSnippet(raw, origin, path)
	if err != nil {
		return nil
	}
	return list
}

// parseCodexTOMLMCPs parses `[mcp_servers.<id>]` sections (including `.env` and
// `.http_headers` sub-tables) from a Codex config.toml file without external deps.
func parseCodexTOMLMCPs(path string, origin domain.ExtensionOrigin) []domain.MCPServerConfig {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil
	}
	servers := make(map[string]*domain.MCPServerConfig)
	order := []string{}
	ensure := func(id string) *domain.MCPServerConfig {
		if srv, ok := servers[id]; ok {
			return srv
		}
		srv := &domain.MCPServerConfig{
			ID:         id,
			Name:       id,
			Transport:  domain.MCPTransportStdio,
			Origin:     origin,
			SourcePath: path,
			Enabled:    true,
		}
		servers[id] = srv
		order = append(order, id)
		return srv
	}

	var curID, curSub string
	for _, rawLine := range strings.Split(strings.ReplaceAll(string(raw), "\r\n", "\n"), "\n") {
		line := stripTOMLComment(rawLine)
		if line == "" {
			continue
		}
		if strings.HasPrefix(line, "[") && strings.HasSuffix(line, "]") {
			curID, curSub = "", ""
			if strings.HasPrefix(line, "[[") {
				continue
			}
			sec := strings.TrimSpace(line[1 : len(line)-1])
			parts := splitTOMLPath(sec)
			if len(parts) >= 2 && parts[0] == "mcp_servers" {
				curID = parts[1]
				if len(parts) >= 3 {
					curSub = parts[2]
				}
				ensure(curID)
			}
			continue
		}
		if curID == "" {
			continue
		}
		kRaw, vRaw, ok := strings.Cut(line, "=")
		if !ok {
			continue
		}
		key := unquoteTOMLKey(strings.TrimSpace(kRaw))
		val := strings.TrimSpace(vRaw)
		srv := ensure(curID)
		switch curSub {
		case "env":
			if s, ok := parseTOMLString(val); ok {
				if srv.Env == nil {
					srv.Env = map[string]string{}
				}
				srv.Env[key] = s
			}
		case "http_headers":
			if s, ok := parseTOMLString(val); ok {
				if srv.Headers == nil {
					srv.Headers = map[string]string{}
				}
				srv.Headers[key] = s
			}
		case "":
			switch key {
			case "command":
				if s, ok := parseTOMLString(val); ok {
					srv.Command = s
					srv.Transport = domain.MCPTransportStdio
				}
			case "args":
				if arr, ok := parseTOMLStringArray(val); ok {
					srv.Args = arr
				}
			case "cwd":
				if s, ok := parseTOMLString(val); ok {
					srv.Cwd = s
				}
			case "url":
				if s, ok := parseTOMLString(val); ok {
					srv.URL = s
					srv.Transport = domain.MCPTransportHTTP
				}
			case "bearer_token_env_var":
				if s, ok := parseTOMLString(val); ok {
					srv.BearerTokenEnv = s
				}
			case "enabled":
				if b, err := strconv.ParseBool(val); err == nil {
					srv.Enabled = b
				}
			case "startup_timeout_sec":
				if n, err := strconv.Atoi(val); err == nil {
					srv.StartupTimeoutSec = n
				}
			case "tool_timeout_sec":
				if n, err := strconv.Atoi(val); err == nil {
					srv.ToolTimeoutSec = n
				}
			}
		}
	}

	out := make([]domain.MCPServerConfig, 0, len(order))
	for _, id := range order {
		srv := servers[id]
		if srv.Command == "" && srv.URL == "" {
			continue
		}
		out = append(out, srv.Clone())
	}
	return out
}

func stripTOMLComment(line string) string {
	inDouble := false
	inSingle := false
	escaped := false
	for i := 0; i < len(line); i++ {
		c := line[i]
		if escaped {
			escaped = false
			continue
		}
		if c == '\\' && inDouble {
			escaped = true
			continue
		}
		if c == '"' && !inSingle {
			inDouble = !inDouble
		} else if c == '\'' && !inDouble {
			inSingle = !inSingle
		} else if c == '#' && !inDouble && !inSingle {
			return strings.TrimSpace(line[:i])
		}
	}
	return strings.TrimSpace(line)
}

func splitTOMLPath(sec string) []string {
	var parts []string
	var cur strings.Builder
	inQuote := byte(0)
	escaped := false
	for i := 0; i < len(sec); i++ {
		c := sec[i]
		if escaped {
			cur.WriteByte(c)
			escaped = false
			continue
		}
		if inQuote == '"' && c == '\\' {
			escaped = true
			continue
		}
		if inQuote != 0 {
			if c == inQuote {
				inQuote = 0
			} else {
				cur.WriteByte(c)
			}
			continue
		}
		if c == '"' || c == '\'' {
			inQuote = c
			continue
		}
		if c == '.' {
			if p := strings.TrimSpace(cur.String()); p != "" {
				parts = append(parts, p)
			}
			cur.Reset()
			continue
		}
		cur.WriteByte(c)
	}
	if p := strings.TrimSpace(cur.String()); p != "" {
		parts = append(parts, p)
	}
	return parts
}

func unquoteTOMLKey(k string) string {
	if s, ok := parseTOMLString(k); ok {
		return s
	}
	return k
}

func parseTOMLString(v string) (string, bool) {
	v = strings.TrimSpace(v)
	if len(v) >= 2 && v[0] == '"' && v[len(v)-1] == '"' {
		if s, err := strconv.Unquote(v); err == nil {
			return s, true
		}
		return v[1 : len(v)-1], true
	}
	if len(v) >= 2 && v[0] == '\'' && v[len(v)-1] == '\'' {
		return v[1 : len(v)-1], true
	}
	return "", false
}

func parseTOMLStringArray(v string) ([]string, bool) {
	v = strings.TrimSpace(v)
	if len(v) < 2 || v[0] != '[' || v[len(v)-1] != ']' {
		return nil, false
	}
	inner := strings.TrimSpace(v[1 : len(v)-1])
	if inner == "" {
		return []string{}, true
	}
	var out []string
	var cur strings.Builder
	inQuote := byte(0)
	escaped := false
	flush := func() {
		tok := strings.TrimSpace(cur.String())
		cur.Reset()
		if tok == "" {
			return
		}
		if s, ok := parseTOMLString(tok); ok {
			out = append(out, s)
		}
	}
	for i := 0; i < len(inner); i++ {
		c := inner[i]
		if escaped {
			cur.WriteByte(c)
			escaped = false
			continue
		}
		if inQuote == '"' && c == '\\' {
			cur.WriteByte(c)
			escaped = true
			continue
		}
		if inQuote != 0 {
			cur.WriteByte(c)
			if c == inQuote {
				inQuote = 0
			}
			continue
		}
		if c == '"' || c == '\'' {
			inQuote = c
			cur.WriteByte(c)
			continue
		}
		if c == ',' {
			flush()
			continue
		}
		cur.WriteByte(c)
	}
	flush()
	return out, true
}

func firstNonEmpty(vals ...string) string {
	for _, v := range vals {
		if s := strings.TrimSpace(v); s != "" {
			return s
		}
	}
	return ""
}

// ImportSkill copies a valid skill directory (containing SKILL.md) into either
// universal ~/.agents/skills/<slug> or Kephal's managed <dataDir>/extensions/skills/<slug>.
func ImportSkill(dataDir, home, srcDir string, origin domain.ExtensionOrigin, intoShared bool) (domain.ManagedSkill, string, error) {
	src := strings.TrimSpace(srcDir)
	if src == "" {
		return domain.ManagedSkill{}, "", fmt.Errorf("%w: source skill directory is required", domain.ErrInvalid)
	}
	skillMD := filepath.Join(src, "SKILL.md")
	raw, err := os.ReadFile(skillMD)
	if err != nil {
		return domain.ManagedSkill{}, "", fmt.Errorf("%w: SKILL.md not found in %s", domain.ErrInvalid, src)
	}
	fm := agent.ParseFrontmatter(string(raw))
	name := strings.TrimSpace(fm.Name)
	if name == "" {
		name = filepath.Base(src)
	}
	slug := Slugify(name)

	var destParent string
	if intoShared {
		root := SharedAgentsDir(home)
		if root == "" {
			return domain.ManagedSkill{}, "", fmt.Errorf("%w: could not resolve ~/.agents directory", domain.ErrInvalid)
		}
		destParent = filepath.Join(root, "skills")
	} else {
		if strings.TrimSpace(dataDir) == "" {
			return domain.ManagedSkill{}, "", fmt.Errorf("%w: data directory is required", domain.ErrInvalid)
		}
		destParent = filepath.Join(dataDir, "extensions", "skills")
	}
	if err := os.MkdirAll(destParent, 0o700); err != nil {
		return domain.ManagedSkill{}, "", err
	}

	destDir := filepath.Join(destParent, slug)
	if canonicalDirKey(src) != canonicalDirKey(destDir) {
		if err := copySkillDir(src, destDir); err != nil {
			return domain.ManagedSkill{}, "", err
		}
	}

	if origin == "" {
		origin = domain.OriginKephal
	}
	if intoShared {
		origin = domain.OriginSharedAgents
	}
	return domain.ManagedSkill{
		ID:          slug,
		Name:        name,
		Description: fm.Description,
		Path:        destDir,
		Origin:      origin,
		Enabled:     true,
	}, destDir, nil
}

// CreateSkill creates a new SKILL.md directory in universal ~/.agents/skills/<slug>
// or Kephal's managed <dataDir>/extensions/skills/<slug>.
func CreateSkill(dataDir, home, name, description, body string, intoShared bool) (domain.ManagedSkill, error) {
	cleanName := strings.TrimSpace(name)
	if cleanName == "" {
		return domain.ManagedSkill{}, fmt.Errorf("%w: skill name is required", domain.ErrInvalid)
	}
	slug := Slugify(cleanName)
	desc := strings.TrimSpace(description)
	if desc == "" {
		desc = "Custom skill for " + cleanName
	}
	body = strings.TrimSpace(body)
	if body == "" {
		body = "# " + cleanName + "\n\nProvide clear instructions for the agent to follow when this skill is activated.\n"
	}

	var destParent string
	var origin domain.ExtensionOrigin
	if intoShared {
		root := SharedAgentsDir(home)
		if root == "" {
			return domain.ManagedSkill{}, fmt.Errorf("%w: could not resolve ~/.agents directory", domain.ErrInvalid)
		}
		destParent = filepath.Join(root, "skills")
		origin = domain.OriginSharedAgents
	} else {
		destParent = filepath.Join(dataDir, "extensions", "skills")
		origin = domain.OriginKephal
	}
	destDir := filepath.Join(destParent, slug)
	if err := os.MkdirAll(destDir, 0o700); err != nil {
		return domain.ManagedSkill{}, err
	}
	doc := fmt.Sprintf("---\nname: %s\ndescription: %s\n---\n\n%s\n", slug, strconv.Quote(desc), body)
	if err := os.WriteFile(filepath.Join(destDir, "SKILL.md"), []byte(doc), 0o600); err != nil {
		return domain.ManagedSkill{}, err
	}
	return domain.ManagedSkill{
		ID:          slug,
		Name:        slug,
		Description: desc,
		Path:        destDir,
		Origin:      origin,
		Enabled:     true,
	}, nil
}

// DeleteManagedSkillDir safely removes a skill directory only if it resides
// strictly inside <dataDir>/extensions/skills/.
func DeleteManagedSkillDir(dataDir, skillDir string) error {
	if strings.TrimSpace(dataDir) == "" || strings.TrimSpace(skillDir) == "" {
		return nil
	}
	root := filepath.Clean(filepath.Join(dataDir, "extensions", "skills"))
	target := filepath.Clean(skillDir)
	rel, err := filepath.Rel(root, target)
	if err != nil || rel == "." || strings.HasPrefix(rel, "..") || filepath.IsAbs(rel) {
		return nil
	}
	return os.RemoveAll(target)
}

func copySkillDir(srcDir, dstDir string) error {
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
		if err != nil {
			return err
		}
		if rel == "." {
			return nil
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
		if totalFiles > maxImportSkillFiles {
			return errors.New("skill directory exceeds file count limit")
		}
		totalBytes += info.Size()
		if totalBytes > maxImportSkillBytes {
			return errors.New("skill directory exceeds 20 MiB size limit")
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
