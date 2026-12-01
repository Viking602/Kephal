package runtime

import (
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"

	"kephal/internal/domain"
)

// Frontmatter holds parsed metadata from a SKILL.md or custom command .md header.
type Frontmatter struct {
	Name         string
	Description  string
	ArgumentHint string
	Body         string
}

// ParseFrontmatter extracts YAML frontmatter (name, description, argument-hint)
// and the remaining markdown body from a SKILL.md or command markdown document.
func ParseFrontmatter(raw string) Frontmatter {
	text := strings.ReplaceAll(raw, "\r\n", "\n")
	trimmed := strings.TrimPrefix(text, "\ufeff")
	if !strings.HasPrefix(trimmed, "---\n") {
		return Frontmatter{Body: strings.TrimSpace(trimmed)}
	}
	rest := trimmed[4:]
	endIdx := strings.Index(rest, "\n---")
	if endIdx < 0 {
		return Frontmatter{Body: strings.TrimSpace(trimmed)}
	}
	header := rest[:endIdx]
	body := rest[endIdx+4:]
	if nl := strings.IndexByte(body, '\n'); nl >= 0 {
		body = body[nl+1:]
	} else {
		body = ""
	}

	var fm Frontmatter
	fm.Body = strings.TrimSpace(body)

	lines := strings.Split(header, "\n")
	for i := 0; i < len(lines); i++ {
		line := lines[i]
		if strings.TrimSpace(line) == "" || strings.HasPrefix(strings.TrimSpace(line), "#") {
			continue
		}
		// Top-level key only (no leading indent)
		if strings.HasPrefix(line, " ") || strings.HasPrefix(line, "\t") {
			continue
		}
		colon := strings.IndexByte(line, ':')
		if colon <= 0 {
			continue
		}
		key := strings.ToLower(strings.TrimSpace(line[:colon]))
		val := strings.TrimSpace(line[colon+1:])
		if val == ">" || val == ">-" || val == "|" || val == "|-" {
			fold := strings.HasPrefix(val, ">")
			var block []string
			for i+1 < len(lines) {
				next := lines[i+1]
				if strings.TrimSpace(next) == "" {
					block = append(block, "")
					i++
					continue
				}
				if !strings.HasPrefix(next, " ") && !strings.HasPrefix(next, "\t") {
					break
				}
				block = append(block, strings.TrimSpace(next))
				i++
			}
			if fold {
				val = strings.TrimSpace(strings.Join(block, " "))
			} else {
				val = strings.TrimSpace(strings.Join(block, "\n"))
			}
		} else {
			val = strings.Trim(val, `"'`)
		}
		switch key {
		case "name":
			fm.Name = val
		case "description":
			fm.Description = collapseSpaces(val)
		case "argument-hint", "argumenthint", "argument_hint":
			fm.ArgumentHint = val
		}
	}
	return fm
}

func collapseSpaces(s string) string {
	return strings.Join(strings.Fields(strings.TrimSpace(s)), " ")
}

// ScanSkillsDir scans immediate subdirectories (and optional nested `.system/*`
// for Codex) under dir for SKILL.md files and returns discovered skills.
func ScanSkillsDir(dir, source, scope string) []domain.AgentCommand {
	if strings.TrimSpace(dir) == "" {
		return nil
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		return nil
	}
	var out []domain.AgentCommand
	readSkill := func(skillDir, fallbackName, itemScope string) {
		skillMD := filepath.Join(skillDir, "SKILL.md")
		raw, err := os.ReadFile(skillMD)
		if err != nil {
			return
		}
		fm := ParseFrontmatter(string(raw))
		name := strings.TrimSpace(fm.Name)
		if name == "" {
			name = fallbackName
		}
		if name == "" || strings.HasPrefix(name, "__") {
			return
		}
		// Skip internal AGY swarm helper skills that explicitly state not to be loaded by users.
		if source == "agy" && itemScope == "builtin" && (name == "swarm_monitor" || name == "swarm_narrator" || name == "swarm_pane") {
			return
		}
		out = append(out, domain.AgentCommand{
			Name:         name,
			Description:  fm.Description,
			ArgumentHint: fm.ArgumentHint,
			Kind:         domain.CommandKindSkill,
			Scope:        itemScope,
			Path:         skillMD,
			Source:       source,
		})
	}

	for _, e := range entries {
		if !e.IsDir() {
			continue
		}
		subName := e.Name()
		subPath := filepath.Join(dir, subName)
		if subName == ".system" {
			if sysEntries, err := os.ReadDir(subPath); err == nil {
				for _, se := range sysEntries {
					if se.IsDir() {
						readSkill(filepath.Join(subPath, se.Name()), se.Name(), "system")
					}
				}
			}
			continue
		}
		if strings.HasPrefix(subName, ".") {
			continue
		}
		readSkill(subPath, subName, scope)
	}
	return out
}

// ScanMarkdownCommandsDir scans a commands/prompts directory for *.md files.
// Nested subdirectories (e.g. `sc/analyze.md`) become colon-namespaced commands (`sc:analyze`).
func ScanMarkdownCommandsDir(dir, source, scope string) []domain.AgentCommand {
	if strings.TrimSpace(dir) == "" {
		return nil
	}
	info, err := os.Stat(dir)
	if err != nil || !info.IsDir() {
		return nil
	}
	var out []domain.AgentCommand
	_ = filepath.WalkDir(dir, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		if d.IsDir() {
			if path != dir && strings.HasPrefix(d.Name(), ".") {
				return filepath.SkipDir
			}
			return nil
		}
		if !strings.EqualFold(filepath.Ext(d.Name()), ".md") {
			return nil
		}
		rel, err := filepath.Rel(dir, path)
		if err != nil {
			return nil
		}
		rel = strings.TrimSuffix(filepath.ToSlash(rel), filepath.Ext(rel))
		slug := strings.ReplaceAll(rel, "/", ":")
		if slug == "" || strings.HasPrefix(slug, "__") {
			return nil
		}
		raw, err := os.ReadFile(path)
		if err != nil {
			return nil
		}
		fm := ParseFrontmatter(string(raw))
		desc := fm.Description
		if desc == "" && fm.Body != "" {
			for _, ln := range strings.Split(fm.Body, "\n") {
				ln = strings.TrimSpace(strings.TrimLeft(ln, "#>-* "))
				if ln != "" {
					desc = SafeText(ln, 120)
					break
				}
			}
		}
		out = append(out, domain.AgentCommand{
			Name:         slug,
			Description:  desc,
			ArgumentHint: fm.ArgumentHint,
			Kind:         domain.CommandKindSlash,
			Scope:        scope,
			Path:         path,
			Source:       source,
		})
		return nil
	})
	return out
}

// BuiltinCommandsForRuntime returns the built-in CLI slash commands and host
// workbench commands supported when the given runtime agent is selected.
func BuiltinCommandsForRuntime(runtimeID string) []domain.AgentCommand {
	rt := strings.ToLower(strings.TrimSpace(runtimeID))
	hostCommon := []domain.AgentCommand{
		{Name: "new", Description: "Start a fresh session in the current project", Kind: domain.CommandKindSlash, Scope: "host", Source: rt, HostAction: "new"},
		{Name: "model", Description: "Switch model, thinking level, or agent", Kind: domain.CommandKindSlash, Scope: "host", Source: rt, HostAction: "model"},
		{Name: "effort", Description: "Set thinking effort level", ArgumentHint: "<low|medium|high|xhigh|max|ultra>", Kind: domain.CommandKindSlash, Scope: "host", Source: rt, HostAction: "effort"},
		{Name: "diff", Description: "Open workspace file changes and diff review", Kind: domain.CommandKindSlash, Scope: "host", Source: rt, HostAction: "diff"},
		{Name: "settings", Description: "Open Kephal settings", Kind: domain.CommandKindSlash, Scope: "host", Source: rt, HostAction: "settings"},
	}
	switch rt {
	case "codex":
		return append([]domain.AgentCommand{
			{Name: "compact", Description: "Compact conversation context via Codex thread/compact/start", Kind: domain.CommandKindSlash, Scope: "builtin", Source: "codex"},
			{Name: "review", Description: "Review current workspace changes and highlight bugs or regressions", ArgumentHint: "[focus]", Kind: domain.CommandKindSlash, Scope: "builtin", Source: "codex"},
			{Name: "plan", Description: "Draft a step-by-step implementation plan before editing files", ArgumentHint: "<task>", Kind: domain.CommandKindSlash, Scope: "builtin", Source: "codex"},
			{Name: "fast", Description: "Switch Codex speed tier to Fast", Kind: domain.CommandKindSlash, Scope: "host", Source: "codex", HostAction: "speed:fast"},
			{Name: "ultrafast", Description: "Switch Codex speed tier to Ultrafast", Kind: domain.CommandKindSlash, Scope: "host", Source: "codex", HostAction: "speed:ultrafast"},
			{Name: "standard", Description: "Switch Codex speed tier back to Standard", Kind: domain.CommandKindSlash, Scope: "host", Source: "codex", HostAction: "speed:standard"},
		}, hostCommon...)
	case "claude":
		return append([]domain.AgentCommand{
			{Name: "compact", Description: "Compact conversation history to free context window", ArgumentHint: "[instructions]", Kind: domain.CommandKindSlash, Scope: "builtin", Source: "claude"},
			{Name: "clear", Description: "Start a fresh session in the current project", Kind: domain.CommandKindSlash, Scope: "host", Source: "claude", HostAction: "new"},
			{Name: "init", Description: "Initialize a CLAUDE.md file with codebase documentation", Kind: domain.CommandKindSlash, Scope: "builtin", Source: "claude"},
			{Name: "review", Description: "Review current code changes for defects and style", ArgumentHint: "[focus]", Kind: domain.CommandKindSlash, Scope: "builtin", Source: "claude"},
			{Name: "security-review", Description: "Run a security review of pending changes on the current branch", Kind: domain.CommandKindSlash, Scope: "builtin", Source: "claude"},
			{Name: "plan", Description: "Create a structured implementation plan before making edits", ArgumentHint: "<task>", Kind: domain.CommandKindSlash, Scope: "builtin", Source: "claude"},
			{Name: "usage", Description: "Show session cost and plan usage summary", Kind: domain.CommandKindSlash, Scope: "builtin", Source: "claude"},
			{Name: "recap", Description: "Generate a concise recap of the current session", Kind: domain.CommandKindSlash, Scope: "builtin", Source: "claude"},
			{Name: "goal", Description: "Set a goal and work thoroughly until achieved", ArgumentHint: "<goal>", Kind: domain.CommandKindSlash, Scope: "builtin", Source: "claude"},
			{Name: "reload-skills", Description: "Reload skills added or changed on disk", Kind: domain.CommandKindSlash, Scope: "builtin", Source: "claude"},
		}, hostCommon...)
	case "agy":
		return append([]domain.AgentCommand{
			{Name: "goal", Description: "Run an autonomous goal loop until the objective is fully achieved", ArgumentHint: "<goal>", Kind: domain.CommandKindSlash, Scope: "builtin", Source: "agy"},
			{Name: "compact", Description: "Compact and summarize conversation context", Kind: domain.CommandKindSlash, Scope: "builtin", Source: "agy"},
			{Name: "plan", Description: "Build a detailed step-by-step plan before execution", ArgumentHint: "<task>", Kind: domain.CommandKindSlash, Scope: "builtin", Source: "agy"},
			{Name: "boost", Description: "Deep thinking, strategic planning, and rigorous verification mode", ArgumentHint: "<task>", Kind: domain.CommandKindSlash, Scope: "builtin", Source: "agy"},
			{Name: "grill-me", Description: "Interactive interview to resolve design decisions before coding", ArgumentHint: "[topic]", Kind: domain.CommandKindSlash, Scope: "builtin", Source: "agy"},
			{Name: "teamwork", Description: "Coordinate a team of autonomous agents in parallel", ArgumentHint: "<task>", Kind: domain.CommandKindSlash, Scope: "builtin", Source: "agy"},
			{Name: "browser", Description: "Browse, inspect, and interact with web applications", ArgumentHint: "<url or task>", Kind: domain.CommandKindSlash, Scope: "builtin", Source: "agy"},
			{Name: "schedule", Description: "Run an instruction on a recurring schedule or timer", ArgumentHint: "<schedule>", Kind: domain.CommandKindSlash, Scope: "builtin", Source: "agy"},
			{Name: "learn", Description: "Capture and persist learned workflows or setup knowledge", ArgumentHint: "[topic]", Kind: domain.CommandKindSlash, Scope: "builtin", Source: "agy"},
		}, hostCommon...)
	case "pi":
		return append([]domain.AgentCommand{
			{Name: "compact", Description: "Compact conversation history via Pi RPC compaction", ArgumentHint: "[instructions]", Kind: domain.CommandKindSlash, Scope: "builtin", Source: "pi"},
			{Name: "fast", Description: "Switch ChatGPT/Codex speed tier to Fast", Kind: domain.CommandKindSlash, Scope: "host", Source: "pi", HostAction: "speed:fast"},
			{Name: "ultrafast", Description: "Switch ChatGPT/Codex speed tier to Ultrafast", Kind: domain.CommandKindSlash, Scope: "host", Source: "pi", HostAction: "speed:ultrafast"},
			{Name: "standard", Description: "Switch ChatGPT/Codex speed tier back to Standard", Kind: domain.CommandKindSlash, Scope: "host", Source: "pi", HostAction: "speed:standard"},
		}, hostCommon...)
	case "dim":
		return append([]domain.AgentCommand{
			{Name: "compact", Description: "Compact conversation history on the active branch", Kind: domain.CommandKindSlash, Scope: "builtin", Source: "dim"},
			{Name: "usage", Description: "Show provider account subscription and quota usage", Kind: domain.CommandKindSlash, Scope: "builtin", Source: "dim"},
			{Name: "goal", Description: "Inspect or set an autonomous branch goal", ArgumentHint: "[set|edit|pause|resume|clear] [objective]", Kind: domain.CommandKindSlash, Scope: "builtin", Source: "dim"},
			{Name: "loop", Description: "Start or manage scheduled agent loops", ArgumentHint: "[interval] <prompt> | stop [id]", Kind: domain.CommandKindSlash, Scope: "builtin", Source: "dim"},
			{Name: "fast", Description: "Switch speed tier to Fast", Kind: domain.CommandKindSlash, Scope: "host", Source: "dim", HostAction: "speed:fast"},
			{Name: "ultrafast", Description: "Switch speed tier to Ultrafast", Kind: domain.CommandKindSlash, Scope: "host", Source: "dim", HostAction: "speed:ultrafast"},
			{Name: "standard", Description: "Switch speed tier back to Standard", Kind: domain.CommandKindSlash, Scope: "host", Source: "dim", HostAction: "speed:standard"},
		}, hostCommon...)
	default:
		return hostCommon
	}
}

// DiscoverRuntimeCommands builds the complete, deduplicated command & skill catalog
// for the specified agent runtime and optional project/worktree directory.
func DiscoverRuntimeCommands(runtimeID, worktree string, probed []domain.AgentCommand) []domain.AgentCommand {
	rt := strings.ToLower(strings.TrimSpace(runtimeID))
	home, _ := os.UserHomeDir()
	wt := strings.TrimSpace(worktree)

	var lists [][]domain.AgentCommand
	switch rt {
	case "codex":
		if wt != "" {
			lists = append(lists,
				ScanSkillsDir(filepath.Join(wt, ".agents", "skills"), "codex", "project"),
				ScanSkillsDir(filepath.Join(wt, ".codex", "skills"), "codex", "project"),
				ScanMarkdownCommandsDir(filepath.Join(wt, ".codex", "prompts"), "codex", "project"),
			)
		}
		if len(probed) > 0 {
			lists = append(lists, probed)
		}
		if home != "" {
			lists = append(lists,
				ScanSkillsDir(filepath.Join(home, ".agents", "skills"), "codex", "user"),
				ScanSkillsDir(filepath.Join(home, ".codex", "skills"), "codex", "user"),
				ScanSkillsDir(filepath.Join(home, ".cua-driver", "skills"), "codex", "user"),
				ScanMarkdownCommandsDir(filepath.Join(home, ".codex", "prompts"), "codex", "user"),
			)
		}
		lists = append(lists, BuiltinCommandsForRuntime("codex"))

	case "claude":
		if wt != "" {
			lists = append(lists,
				ScanSkillsDir(filepath.Join(wt, ".claude", "skills"), "claude", "project"),
				ScanSkillsDir(filepath.Join(wt, ".agents", "skills"), "claude", "project"),
				ScanMarkdownCommandsDir(filepath.Join(wt, ".claude", "commands"), "claude", "project"),
			)
		}
		if home != "" {
			// Scan user skill directories BEFORE probed initialize.commands so known skills get Kind=skill + exact SKILL.md path!
			lists = append(lists,
				ScanSkillsDir(filepath.Join(home, ".claude", "skills"), "claude", "user"),
				ScanSkillsDir(filepath.Join(home, ".agents", "skills"), "claude", "user"),
				ScanMarkdownCommandsDir(filepath.Join(home, ".claude", "commands"), "claude", "user"),
			)
		}
		if len(probed) > 0 {
			lists = append(lists, probed)
		}
		lists = append(lists, BuiltinCommandsForRuntime("claude"))

	case "agy":
		if wt != "" {
			lists = append(lists,
				ScanSkillsDir(filepath.Join(wt, ".agents", "skills"), "agy", "project"),
				ScanSkillsDir(filepath.Join(wt, ".agent", "skills"), "agy", "project"),
				ScanMarkdownCommandsDir(filepath.Join(wt, ".agents", "workflows"), "agy", "project"),
				ScanMarkdownCommandsDir(filepath.Join(wt, ".agent", "workflows"), "agy", "project"),
			)
		}
		if len(probed) > 0 {
			lists = append(lists, probed)
		}
		if home != "" {
			lists = append(lists,
				ScanSkillsDir(filepath.Join(home, ".gemini", "config", "skills"), "agy", "user"),
				ScanSkillsDir(filepath.Join(home, ".gemini", "antigravity-cli", "skills"), "agy", "user"),
				ScanSkillsDir(filepath.Join(home, ".gemini", "antigravity", "skills"), "agy", "user"),
				ScanSkillsDir(filepath.Join(home, ".agents", "skills"), "agy", "user"),
				ScanMarkdownCommandsDir(filepath.Join(home, ".gemini", "config", "workflows"), "agy", "user"),
				ScanSkillsDir(filepath.Join(home, ".gemini", "antigravity-cli", "builtin", "skills"), "agy", "builtin"),
			)
		}
		lists = append(lists, BuiltinCommandsForRuntime("agy"))

	case "pi":
		if wt != "" {
			lists = append(lists,
				ScanSkillsDir(filepath.Join(wt, ".pi", "skills"), "pi", "project"),
				ScanSkillsDir(filepath.Join(wt, ".agents", "skills"), "pi", "project"),
				ScanMarkdownCommandsDir(filepath.Join(wt, ".pi", "prompts"), "pi", "project"),
			)
		}
		if len(probed) > 0 {
			lists = append(lists, probed)
		}
		if home != "" {
			lists = append(lists,
				ScanSkillsDir(filepath.Join(home, ".pi", "agent", "skills"), "pi", "user"),
				ScanSkillsDir(filepath.Join(home, ".agents", "skills"), "pi", "user"),
				ScanMarkdownCommandsDir(filepath.Join(home, ".pi", "agent", "prompts"), "pi", "user"),
			)
		}
		lists = append(lists, BuiltinCommandsForRuntime("pi"))

	case "dim":
		if wt != "" {
			lists = append(lists,
				ScanSkillsDir(filepath.Join(wt, ".agents", "skills"), "dim", "project"),
				ScanSkillsDir(filepath.Join(wt, ".dimcode", "skills"), "dim", "project"),
			)
		}
		if len(probed) > 0 {
			lists = append(lists, probed)
		}
		if home != "" {
			lists = append(lists,
				ScanSkillsDir(filepath.Join(home, ".agents", "skills"), "dim", "user"),
				ScanSkillsDir(filepath.Join(home, ".dimcode", "skills"), "dim", "user"),
			)
		}
		lists = append(lists, BuiltinCommandsForRuntime("dim"))
	}
	return domain.MergeAgentCommands(lists...)
}

// ExtractInlineSkillMentions extracts `$skill-name` tokens appearing at the start of input
// or after whitespace (e.g. "$frontend-design" or "use $playwright to test").
func ExtractInlineSkillMentions(input string) []string {
	var out []string
	seen := make(map[string]struct{})
	n := len(input)
	for i := 0; i < n; i++ {
		if input[i] != '$' {
			continue
		}
		if i > 0 {
			prev := input[i-1]
			if prev != ' ' && prev != '\t' && prev != '\n' && prev != '\r' && prev != '(' && prev != '[' {
				continue
			}
		}
		j := i + 1
		for j < n {
			c := input[j]
			isWord := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.' || c == ':'
			if !isWord {
				break
			}
			j++
		}
		if j > i+1 {
			name := input[i+1 : j]
			low := strings.ToLower(name)
			if _, ok := seen[low]; !ok {
				seen[low] = struct{}{}
				out = append(out, name)
			}
		}
		i = j
	}
	return out
}

// FormatSkillsForStreamPrompt adapts explicit skill invocations for stream-json CLIs
// (Claude Code and AGY) so proactively selected skills are deterministically activated.
func FormatSkillsForStreamPrompt(runtimeID, input string, skills []domain.SkillInvocation) string {
	if len(skills) == 0 {
		return input
	}
	trimmed := strings.TrimSpace(input)
	rt := strings.ToLower(strings.TrimSpace(runtimeID))
	if rt == "claude" && len(skills) == 1 && !strings.HasPrefix(trimmed, "/") {
		name := strings.TrimLeft(strings.TrimSpace(skills[0].Name), "/$")
		if name != "" {
			if trimmed == "" {
				return "/" + name
			}
			return "/" + name + " " + trimmed
		}
	}
	var lines []string
	for _, sk := range skills {
		name := strings.TrimLeft(strings.TrimSpace(sk.Name), "/$")
		if name == "" {
			continue
		}
		if p := strings.TrimSpace(sk.Path); p != "" {
			lines = append(lines, fmt.Sprintf("- Skill `%s` (read `%s` first and follow its instructions)", name, p))
		} else if rt == "claude" {
			lines = append(lines, fmt.Sprintf("- Invoke skill `/%s` and follow its instructions", name))
		} else {
			lines = append(lines, fmt.Sprintf("- Activate and follow skill `%s`", name))
		}
	}
	if len(lines) == 0 {
		return input
	}
	header := "Explicitly use the following skill(s) for this request:\n" + strings.Join(lines, "\n")
	if trimmed == "" {
		return header
	}
	return header + "\n\n" + trimmed
}

// ExpandCodexPromptCommand checks if input starts with `/<name>` matching a user or
// project custom prompt markdown file under `.codex/prompts/`, expanding `$ARGUMENTS`.
func ExpandCodexPromptCommand(worktree, input string) (string, bool) {
	trimmed := strings.TrimSpace(input)
	if !strings.HasPrefix(trimmed, "/") {
		return input, false
	}
	fields := strings.SplitN(trimmed[1:], " ", 2)
	cmdName := strings.TrimSpace(fields[0])
	if cmdName == "" || strings.ContainsAny(cmdName, `/\`) {
		return input, false
	}
	args := ""
	if len(fields) == 2 {
		args = strings.TrimSpace(fields[1])
	}
	home, _ := os.UserHomeDir()
	var dirs []string
	if strings.TrimSpace(worktree) != "" {
		dirs = append(dirs, filepath.Join(worktree, ".codex", "prompts"))
	}
	if home != "" {
		dirs = append(dirs, filepath.Join(home, ".codex", "prompts"))
	}
	for _, dir := range dirs {
		for _, c := range ScanMarkdownCommandsDir(dir, "codex", "user") {
			if !strings.EqualFold(c.Name, cmdName) || c.Path == "" {
				continue
			}
			raw, err := os.ReadFile(c.Path)
			if err != nil {
				continue
			}
			body := ParseFrontmatter(string(raw)).Body
			if body == "" {
				continue
			}
			if strings.Contains(body, "$ARGUMENTS") {
				return strings.ReplaceAll(body, "$ARGUMENTS", args), true
			}
			if args != "" {
				return body + "\n\n" + args, true
			}
			return body, true
		}
	}
	return input, false
}

// ExpandCodexBuiltinCommand handles Codex built-in slash commands that do not have
// a dedicated RPC (such as `/review` and `/plan`) by translating them into structured instructions.
func ExpandCodexBuiltinCommand(input string) (string, bool) {
	trimmed := strings.TrimSpace(input)
	if !strings.HasPrefix(trimmed, "/") {
		return input, false
	}
	fields := strings.SplitN(trimmed[1:], " ", 2)
	cmd := strings.ToLower(strings.TrimSpace(fields[0]))
	args := ""
	if len(fields) == 2 {
		args = strings.TrimSpace(fields[1])
	}
	switch cmd {
	case "review":
		base := "Review the current workspace changes (git diff and modified files) carefully. Report concrete bugs, edge cases, regressions, and security or performance issues with file and line references."
		if args != "" {
			return base + "\n\nFocus: " + args, true
		}
		return base, true
	case "plan":
		base := "Create a clear, step-by-step implementation plan before making any code edits. Identify affected files, key trade-offs, and verification steps."
		if args != "" {
			return base + "\n\nTask: " + args, true
		}
		return base, true
	}
	return input, false
}
