package domain

import (
	"slices"
	"strings"
)

// CommandKind distinguishes executable slash commands from proactively invocable agent skills.
type CommandKind string

const (
	CommandKindSlash CommandKind = "command"
	CommandKindSkill CommandKind = "skill"
)

// AgentCommand describes one slash command or skill belonging to a specific CLI agent.
type AgentCommand struct {
	Name         string      `json:"name"`
	DisplayName  string      `json:"displayName,omitempty"`
	Description  string      `json:"description,omitempty"`
	ArgumentHint string      `json:"argumentHint,omitempty"`
	Kind         CommandKind `json:"kind"`
	Scope        string      `json:"scope,omitempty"`      // "builtin", "user", "project", "plugin", "system", "host"
	Path         string      `json:"path,omitempty"`       // Full path to SKILL.md or prompt .md when file-backed
	Source       string      `json:"source,omitempty"`     // Runtime ID ("codex", "claude", "agy")
	HostAction   string      `json:"hostAction,omitempty"` // Optional immediate local UI action ("new", "model", "diff", "settings", "effort", "speed")
}

// Label returns the human-friendly label for menus and chips.
func (c AgentCommand) Label() string {
	if s := strings.TrimSpace(c.DisplayName); s != "" {
		return s
	}
	return strings.TrimSpace(c.Name)
}

// SkillInvocation represents an explicitly invoked skill attached to a run / prompt.
type SkillInvocation struct {
	Name string `json:"name"`
	Path string `json:"path,omitempty"`
}

// MergeAgentCommands merges multiple command/skill lists (highest priority first),
// deduplicating by normalized lowercase name and sorting cleanly (skills & commands
// grouped deterministically by priority/name).
func MergeAgentCommands(lists ...[]AgentCommand) []AgentCommand {
	seen := make(map[string]int)
	out := make([]AgentCommand, 0, 32)
	for _, list := range lists {
		for _, item := range list {
			name := strings.TrimSpace(strings.TrimLeft(item.Name, "/$"))
			if name == "" || strings.HasPrefix(name, "__") {
				continue
			}
			item.Name = name
			if item.Kind == "" {
				item.Kind = CommandKindSlash
			}
			key := strings.ToLower(name)
			if idx, ok := seen[key]; ok {
				// Enrich existing entry with missing metadata (e.g. SKILL.md path or kind from disk scan).
				cur := &out[idx]
				if cur.Path == "" && item.Path != "" {
					cur.Path = item.Path
				}
				if cur.Description == "" && item.Description != "" {
					cur.Description = item.Description
				}
				if cur.DisplayName == "" && item.DisplayName != "" {
					cur.DisplayName = item.DisplayName
				}
				if cur.ArgumentHint == "" && item.ArgumentHint != "" {
					cur.ArgumentHint = item.ArgumentHint
				}
				if cur.Kind == CommandKindSlash && item.Kind == CommandKindSkill && item.Path != "" {
					cur.Kind = CommandKindSkill
				}
				if cur.HostAction == "" && item.HostAction != "" {
					cur.HostAction = item.HostAction
				}
				continue
			}
			seen[key] = len(out)
			out = append(out, item)
		}
	}
	slices.SortStableFunc(out, func(a, b AgentCommand) int {
		ra, rb := commandSortRank(a), commandSortRank(b)
		if ra != rb {
			return ra - rb
		}
		return strings.Compare(strings.ToLower(a.Name), strings.ToLower(b.Name))
	})
	return out
}

func commandSortRank(c AgentCommand) int {
	if c.Kind == CommandKindSkill {
		switch c.Scope {
		case "project":
			return 0
		case "user":
			return 1
		case "plugin":
			return 2
		case "system", "builtin":
			return 3
		default:
			return 2
		}
	}
	switch c.Scope {
	case "project":
		return 10
	case "builtin":
		return 11
	case "user":
		return 12
	case "plugin":
		return 13
	case "host":
		return 14
	default:
		return 12
	}
}
