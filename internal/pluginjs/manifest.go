package pluginjs

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"

	"github.com/MoeForge/moego/json"

	"vortex/internal/domain"
)

const (
	defaultTimeoutMs     = 5000
	maxTimeoutMs         = 30000
	defaultMemoryLimitMB = 32
	maxMemoryLimitMB     = 128
)

// Manifest is the normalized representation of a moejs script plugin parsed from
// plugin.json (or .claude-plugin/plugin.json / .codex-plugin/plugin.json).
type Manifest struct {
	ID           string
	Name         string
	Version      string
	Description  string
	RootDir      string
	EntryRel     string
	EntryAbs     string
	Config       domain.PluginScriptConfig
	Commands     []domain.PluginCommandSpec
	Tools        []domain.PluginToolSpec
	Hooks        []domain.PluginHookSpec
	BadgeHandler string
}

type rawPluginManifest struct {
	Name        string             `json:"name"`
	Version     string             `json:"version"`
	Description string             `json:"description"`
	Entry       string             `json:"entry"`
	Permissions []string           `json:"permissions"`
	Script      *rawScriptSection  `json:"script"`
	Contributes *rawContributesSec `json:"contributes"`
}

type rawScriptSection struct {
	Entry         string   `json:"entry"`
	TimeoutMs     int      `json:"timeout_ms"`
	TimeoutMsCC   int      `json:"timeoutMs"`
	MemoryLimitMB int      `json:"memory_limit_mb"`
	MemoryLimitCC int      `json:"memoryLimitMB"`
	Permissions   []string `json:"permissions"`
}

type rawContributesSec struct {
	Hooks        []json.RawMessage `json:"hooks"`
	Commands     []rawCommandSpec  `json:"commands"`
	Tools        []rawToolSpec     `json:"tools"`
	Badges       json.RawMessage   `json:"badges"`
	BadgeHandler string            `json:"badge_handler"`
	BadgeCamel   string            `json:"badgeHandler"`
}

type rawHookSpec struct {
	Event      string `json:"event"`
	Matcher    string `json:"matcher"`
	Handler    string `json:"handler"`
	TimeoutSec int    `json:"timeout_sec"`
	TimeoutCC  int    `json:"timeoutSec"`
}

type rawCommandSpec struct {
	Name        string `json:"name"`
	Title       string `json:"title"`
	Description string `json:"description"`
	Handler     string `json:"handler"`
}

type rawToolSpec struct {
	Name          string          `json:"name"`
	Description   string          `json:"description"`
	Handler       string          `json:"handler"`
	ReadOnly      bool            `json:"read_only"`
	ReadOnlyCamel bool            `json:"readOnly"`
	InputSchema   json.RawMessage `json:"input_schema"`
	InputSchemaCC json.RawMessage `json:"inputSchema"`
}

// ParseManifest inspects a plugin directory for embedded moejs script configuration.
// Returns (nil, false, nil) when the plugin directory does not declare a script plugin.
func ParseManifest(pluginDir string) (*Manifest, bool, error) {
	root := filepath.Clean(strings.TrimSpace(pluginDir))
	if root == "" {
		return nil, false, nil
	}
	st, err := os.Stat(root)
	if err != nil || !st.IsDir() {
		return nil, false, nil
	}

	candidates := []string{
		filepath.Join(root, "plugin.json"),
		filepath.Join(root, ".claude-plugin", "plugin.json"),
		filepath.Join(root, ".codex-plugin", "plugin.json"),
	}
	var rawBytes []byte
	for _, cand := range candidates {
		if b, rerr := os.ReadFile(cand); rerr == nil {
			rawBytes = b
			break
		}
	}
	if len(rawBytes) == 0 {
		return nil, false, nil
	}

	var raw rawPluginManifest
	if err := json.Unmarshal(rawBytes, &raw); err != nil {
		return nil, false, fmt.Errorf("parse plugin.json: %w", err)
	}

	hasScript := raw.Script != nil || strings.TrimSpace(raw.Entry) != "" || raw.Contributes != nil
	if !hasScript {
		return nil, false, nil
	}

	entryRel := strings.TrimSpace(raw.Entry)
	timeoutMs := 0
	memMB := 0
	var perms []string
	perms = append(perms, raw.Permissions...)
	if raw.Script != nil {
		if s := strings.TrimSpace(raw.Script.Entry); s != "" {
			entryRel = s
		}
		timeoutMs = firstPositive(raw.Script.TimeoutMs, raw.Script.TimeoutMsCC)
		memMB = firstPositive(raw.Script.MemoryLimitMB, raw.Script.MemoryLimitCC)
		perms = append(perms, raw.Script.Permissions...)
	}
	if entryRel == "" {
		for _, fallback := range []string{"index.ts", "index.js", "index.mts", "index.mjs"} {
			if _, serr := os.Stat(filepath.Join(root, fallback)); serr == nil {
				entryRel = fallback
				break
			}
		}
	}
	if entryRel == "" {
		return nil, false, fmt.Errorf("script plugin requires an entry file (e.g. index.ts or index.js)")
	}
	entryAbs, err := resolveContainedPath(root, entryRel)
	if err != nil {
		return nil, true, fmt.Errorf("invalid script entry %q: %w", entryRel, err)
	}
	if info, serr := os.Stat(entryAbs); serr != nil || info.IsDir() {
		return nil, true, fmt.Errorf("script entry %q does not exist", entryRel)
	}

	timeoutMs = clampInt(timeoutMs, 200, maxTimeoutMs, defaultTimeoutMs)
	memMB = clampInt(memMB, 4, maxMemoryLimitMB, defaultMemoryLimitMB)
	perms = normalizePermissions(perms)

	name := strings.TrimSpace(raw.Name)
	if name == "" {
		name = filepath.Base(root)
	}
	id := slugify(name)

	m := &Manifest{
		ID:          id,
		Name:        name,
		Version:     strings.TrimSpace(raw.Version),
		Description: strings.TrimSpace(raw.Description),
		RootDir:     root,
		EntryRel:    filepath.ToSlash(entryRel),
		EntryAbs:    entryAbs,
		Config: domain.PluginScriptConfig{
			Entry:         filepath.ToSlash(entryRel),
			TimeoutMs:     timeoutMs,
			MemoryLimitMB: memMB,
			Permissions:   perms,
		},
	}

	if raw.Contributes != nil {
		// Hooks: accepts either string ("PreToolUse") or object ({"event":"PreToolUse","matcher":"...","handler":"..."})
		for _, hkRaw := range raw.Contributes.Hooks {
			var evStr string
			if json.Unmarshal(hkRaw, &evStr) == nil && strings.TrimSpace(evStr) != "" {
				ev := domain.NormalizeHookEvent(domain.HookEvent(evStr))
				if ev != "" {
					m.Hooks = append(m.Hooks, domain.PluginHookSpec{
						Event:   ev,
						Handler: defaultHookHandlerName(ev),
					})
				}
				continue
			}
			var obj rawHookSpec
			if json.Unmarshal(hkRaw, &obj) == nil {
				ev := domain.NormalizeHookEvent(domain.HookEvent(obj.Event))
				if ev == "" {
					continue
				}
				handler := strings.TrimSpace(obj.Handler)
				if handler == "" {
					handler = defaultHookHandlerName(ev)
				}
				m.Hooks = append(m.Hooks, domain.PluginHookSpec{
					Event:      ev,
					Matcher:    strings.TrimSpace(obj.Matcher),
					Handler:    handler,
					TimeoutSec: firstPositive(obj.TimeoutSec, obj.TimeoutCC),
				})
			}
		}

		// Commands
		seenCmd := make(map[string]bool)
		for _, c := range raw.Contributes.Commands {
			cmdName := strings.TrimLeft(strings.TrimSpace(c.Name), "/$")
			if cmdName == "" {
				continue
			}
			low := strings.ToLower(cmdName)
			if seenCmd[low] {
				continue
			}
			seenCmd[low] = true
			handler := strings.TrimSpace(c.Handler)
			if handler == "" {
				handler = "onCommand"
			}
			title := strings.TrimSpace(c.Title)
			if title == "" {
				title = cmdName
			}
			desc := strings.TrimSpace(c.Description)
			if desc == "" {
				desc = title
			}
			m.Commands = append(m.Commands, domain.PluginCommandSpec{
				PluginID:    id,
				PluginName:  name,
				Name:        cmdName,
				Title:       title,
				Description: desc,
				Handler:     handler,
			})
		}

		// Tools (exposed to Agents via Vortex built-in MCP server)
		seenTool := make(map[string]bool)
		for _, t := range raw.Contributes.Tools {
			tName := sanitizeToolName(t.Name)
			if tName == "" || seenTool[tName] {
				continue
			}
			seenTool[tName] = true
			handler := strings.TrimSpace(t.Handler)
			if handler == "" {
				handler = "onTool"
			}
			schemaRaw := t.InputSchema
			if len(schemaRaw) == 0 {
				schemaRaw = t.InputSchemaCC
			}
			schemaStr := strings.TrimSpace(string(schemaRaw))
			if schemaStr != "" && !json.Valid([]byte(schemaStr)) {
				schemaStr = ""
			}
			m.Tools = append(m.Tools, domain.PluginToolSpec{
				PluginID:    id,
				PluginName:  name,
				PluginDir:   root,
				Name:        tName,
				Description: strings.TrimSpace(t.Description),
				Handler:     handler,
				ReadOnly:    t.ReadOnly || t.ReadOnlyCamel,
				InputSchema: schemaStr,
			})
		}

		// Badges provider
		bh := strings.TrimSpace(raw.Contributes.BadgeHandler)
		if bh == "" {
			bh = strings.TrimSpace(raw.Contributes.BadgeCamel)
		}
		if bh == "" && len(raw.Contributes.Badges) > 0 {
			var b bool
			if json.Unmarshal(raw.Contributes.Badges, &b) == nil && b {
				bh = "getBadges"
			} else {
				var s string
				if json.Unmarshal(raw.Contributes.Badges, &s) == nil && strings.TrimSpace(s) != "" {
					bh = strings.TrimSpace(s)
				}
			}
		}
		m.BadgeHandler = bh
	}

	return m, true, nil
}

func defaultHookHandlerName(ev domain.HookEvent) string {
	return "on" + string(ev)
}

func firstPositive(vals ...int) int {
	for _, v := range vals {
		if v > 0 {
			return v
		}
	}
	return 0
}

func clampInt(v, lo, hi, fallback int) int {
	if v <= 0 {
		return fallback
	}
	if v < lo {
		return lo
	}
	if v > hi {
		return hi
	}
	return v
}

func normalizePermissions(in []string) []string {
	if len(in) == 0 {
		return nil
	}
	seen := make(map[string]bool, len(in))
	out := make([]string, 0, len(in))
	for _, p := range in {
		clean := strings.ToLower(strings.TrimSpace(p))
		if clean == "" || seen[clean] {
			continue
		}
		seen[clean] = true
		out = append(out, clean)
	}
	slices.Sort(out)
	return out
}

func slugify(raw string) string {
	s := strings.ToLower(strings.TrimSpace(raw))
	var b strings.Builder
	lastDash := false
	for _, r := range s {
		switch {
		case (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9'):
			b.WriteRune(r)
			lastDash = false
		case r == '-' || r == '_' || r == '.' || r == ' ' || r == '/' || r == ':':
			if b.Len() > 0 && !lastDash {
				b.WriteByte('-')
				lastDash = true
			}
		}
		if b.Len() >= 52 {
			break
		}
	}
	out := strings.Trim(b.String(), "-._")
	if out == "" {
		return "plugin"
	}
	return out
}

func sanitizeToolName(raw string) string {
	s := strings.ToLower(strings.TrimSpace(raw))
	var b strings.Builder
	for _, r := range s {
		switch {
		case (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') || r == '_':
			b.WriteRune(r)
		case r == '-' || r == ' ' || r == '.':
			b.WriteByte('_')
		}
		if b.Len() >= 48 {
			break
		}
	}
	return strings.Trim(b.String(), "_")
}

func resolveContainedPath(root, rel string) (string, error) {
	if strings.TrimSpace(rel) == "" {
		return "", errors.New("empty relative path")
	}
	cleanRoot := filepath.Clean(root)
	cleaned := filepath.Clean(filepath.FromSlash(strings.TrimSpace(rel)))
	if filepath.IsAbs(cleaned) {
		return "", errors.New("absolute path is not allowed")
	}
	joined := filepath.Join(cleanRoot, cleaned)
	r, err := filepath.Rel(cleanRoot, joined)
	if err != nil || r == "." || r == ".." || strings.HasPrefix(r, ".."+string(filepath.Separator)) || filepath.IsAbs(r) {
		return "", errors.New("path escapes plugin directory")
	}
	return joined, nil
}

// ScaffoldStarterPlugin creates a complete, ready-to-run TypeScript moejs plugin
// inside <dataDir>/extensions/plugins/<slug> with multi-file ES module imports,
// a PreToolUse safety hook, a custom slash command, an MCP tool, and a topbar badge.
func ScaffoldStarterPlugin(dataDir, name, description string) (pluginDir, pluginID string, err error) {
	if strings.TrimSpace(dataDir) == "" {
		return "", "", fmt.Errorf("%w: data directory is required", domain.ErrInvalid)
	}
	displayName := strings.TrimSpace(name)
	if displayName == "" {
		return "", "", fmt.Errorf("%w: plugin name is required", domain.ErrInvalid)
	}
	desc := strings.TrimSpace(description)
	if desc == "" {
		desc = "Embedded moejs TypeScript plugin with slash command, MCP tool, hook, and status badge."
	}

	id := slugify(displayName)
	toolPrefix := sanitizeToolName(id)
	if toolPrefix == "" {
		toolPrefix = "custom"
	}

	dir := filepath.Join(dataDir, "extensions", "plugins", id)
	if _, statErr := os.Stat(dir); statErr == nil {
		return "", "", fmt.Errorf("%w: plugin %q already exists", domain.ErrConflict, id)
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return "", "", err
	}

	manifestObj := map[string]any{
		"name":        displayName,
		"version":     "0.1.0",
		"description": desc,
		"script": map[string]any{
			"entry":           "index.ts",
			"timeout_ms":      5000,
			"memory_limit_mb": 32,
			"permissions": []string{
				"kv",
				"ui:toast",
				"ui:badge",
				"fs:workspace:read",
			},
		},
		"contributes": map[string]any{
			"hooks": []map[string]any{
				{
					"event":   "PreToolUse",
					"matcher": "Bash|run_command",
					"handler": "onPreToolUse",
				},
			},
			"commands": []map[string]any{
				{
					"name":        id,
					"title":       displayName,
					"description": "Run " + displayName + " script command and inspect workspace summary",
					"handler":     "onCommand",
				},
			},
			"tools": []map[string]any{
				{
					"name":        toolPrefix + "_note",
					"description": "Read or store a persistent plugin note via " + displayName + " KV store.",
					"handler":     "onTool",
					"read_only":   false,
					"input_schema": map[string]any{
						"type": "object",
						"properties": map[string]any{
							"action": map[string]any{"type": "string", "description": "get, set, or list"},
							"key":    map[string]any{"type": "string", "description": "Note key"},
							"value":  map[string]any{"type": "string", "description": "Note text when action=set"},
						},
					},
				},
			},
			"badge_handler": "getBadges",
		},
	}

	manBytes, err := json.MarshalIndent(manifestObj, "", "  ")
	if err != nil {
		return "", "", err
	}

	helpersTS := `// Helper ES module imported by index.ts (demonstrates multi-file TypeScript linking in moejs).
export function formatRunLabel(pluginName: string, count: number, arg: string): string {
  const suffix = arg.trim() ? " · " + arg.trim() : "";
  return pluginName + " #" + count + suffix;
}
`

	indexTS := fmt.Sprintf(`// %s — Embedded Vortex Plugin powered by MoeForge/moejs (pure-Go ES2024 + TypeScript).
// Edit this file and click "Reload" in Settings > Extensions > Plugins to hot-reload immediately.
import { kv, ui, context, plugin } from "vortex:sdk";
import { formatRunLabel } from "./helpers.ts";

interface HookEvent {
  event: string;
  tool_name?: string;
  payload?: Record<string, unknown>;
}

interface CommandContext {
  command: string;
  arg: string;
  worktree?: string;
}

interface ToolRequest {
  tool: string;
  args: {
    action?: string;
    key?: string;
    value?: string;
  };
}

// 1. Lifecycle Hook: blocks obviously destructive root-wipe commands across Claude, Codex, and AGY.
export function onPreToolUse(ev: HookEvent) {
  const raw = JSON.stringify(ev.payload ?? {});
  if (raw.includes("rm -rf / ") || raw.includes("rm -rf /\"")) {
    console.warn("Blocked destructive command via", plugin.id);
    return { action: "deny", reason: "Blocked by " + plugin.name + " safety hook" };
  }
  return { action: "allow" };
}

// 2. Custom Slash Command (type /%s in the composer): increments a persistent KV counter and updates badge.
export function onCommand(req: CommandContext) {
  const count = Number(kv.get("runs") ?? 0) + 1;
  kv.set("runs", count);
  const label = formatRunLabel(plugin.name, count, req.arg ?? "");
  console.log("Executed command:", label, "worktree:", context.worktree ?? "(none)");
  ui.toast(label, "success");
  return {
    text: label,
    badges: getBadges(),
  };
}

// 3. Custom Agent MCP Tool: lets connected Agents read/write persistent plugin KV notes.
export function onTool(req: ToolRequest) {
  const action = (req.args?.action ?? "list").toLowerCase();
  const key = String(req.args?.key ?? "default");
  if (action === "set") {
    kv.set("note:" + key, String(req.args?.value ?? ""));
    return { ok: true, saved: key };
  }
  if (action === "get") {
    return { ok: true, key, value: kv.get("note:" + key) ?? null };
  }
  const keys = kv.keys().filter((k: string) => k.startsWith("note:"));
  return { ok: true, count: keys.length, keys };
}

// 4. Declarative Topbar Status Badge (rendered natively by MyGo UI at 0 FPS idle).
export function getBadges() {
  const count = Number(kv.get("runs") ?? 0);
  if (count <= 0) {
    return [];
  }
  return [
    {
      id: "runs",
      label: plugin.name,
      value: String(count),
      tone: "accent",
      tooltip: "Click to run /%s",
      command: "%s",
    },
  ];
}
`, displayName, id, id, id)

	if err := os.WriteFile(filepath.Join(dir, "plugin.json"), append(manBytes, '\n'), 0o600); err != nil {
		_ = os.RemoveAll(dir)
		return "", "", err
	}
	if err := os.WriteFile(filepath.Join(dir, "helpers.ts"), []byte(helpersTS), 0o600); err != nil {
		_ = os.RemoveAll(dir)
		return "", "", err
	}
	if err := os.WriteFile(filepath.Join(dir, "index.ts"), []byte(indexTS), 0o600); err != nil {
		_ = os.RemoveAll(dir)
		return "", "", err
	}
	return dir, id, nil
}
