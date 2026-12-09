package app

import (
	"fmt"
	"strings"

	"kephal/internal/domain"
	agent "kephal/internal/runtime"
)

const (
	handoffRecentCount      = 8
	handoffRecentItemRunes  = 2400
	handoffEarlierItemRunes = 340
	handoffMaxBudgetRunes   = 24000
	handoffMaxToolsPerBlock = 6
)

func (a *App) prepareSessionInput(t domain.Thread, r domain.Run) (string, bool) {
	// Legacy single-runtime sessions that already hold a native ProviderID and have
	// never switched runtimes already possess their full native conversation state.
	if t.ProviderID != "" && len(t.RuntimeSessionSeqs) == 0 && t.PendingHandoffFrom == "" {
		return r.Input, false
	}
	entries, err := a.db.ThreadTimeline(t.ID)
	if err != nil {
		if strings.TrimSpace(t.HandoffSummary) == "" {
			return r.Input, false
		}
		entries = nil
	}
	if len(entries) == 0 && strings.TrimSpace(t.HandoffSummary) == "" {
		return r.Input, false
	}
	return BuildSessionHandoffPrompt(t, r, entries)
}

type handoffItem struct {
	role  string // "User", "Assistant (Codex)", "Task", etc.
	text  string
	tools []string
	note  string // e.g. interrupted/failed turn status
}

// BuildSessionHandoffPrompt converts unsynced prior conversation entries into a
// structured, budget-bounded continuity prompt so a target agent (Codex, Claude
// Code, or AGY) can seamlessly take over an existing session and continue.
func BuildSessionHandoffPrompt(t domain.Thread, run domain.Run, entries []domain.Entry) (string, bool) {
	syncedSeq := int64(0)
	if t.RuntimeSessionSeqs != nil {
		syncedSeq = t.RuntimeSessionSeqs[t.Runtime]
	}
	isDelta := t.ProviderID != "" && syncedSeq > 0

	var (
		items        []handoffItem
		pendingTools []string
		lastAgent    string
	)
	flushToolsTo := func(idx int) {
		if len(pendingTools) == 0 || idx < 0 || idx >= len(items) {
			return
		}
		items[idx].tools = append(items[idx].tools, pendingTools...)
		pendingTools = pendingTools[:0]
	}

	for _, e := range entries {
		if e.RunID == run.ID || e.Seq <= syncedSeq {
			continue
		}
		switch e.Kind {
		case "input":
			if pm, ok := domain.ParsePeerMessage(e.Text); ok {
				body := normalizeHandoffText(pm.Body)
				if body == "" {
					continue
				}
				sender := strings.TrimSpace(pm.SenderTitle)
				if sender == "" {
					sender = pm.SenderThreadID
				}
				items = append(items, handoffItem{role: "Peer session (" + sender + ")", text: body})
				pendingTools = pendingTools[:0]
				continue
			}
			txt := agent.AppendAttachmentPaths(normalizeHandoffText(e.Text), e.Attachments)
			if txt == "" {
				continue
			}
			role := "User"
			if e.Title != "" && e.Title != "User" {
				role = "User (" + e.Title + ")"
			}
			items = append(items, handoffItem{role: role, text: txt})
			pendingTools = pendingTools[:0]

		case "steer":
			if e.Status == "declined" || e.Status == "not_delivered" {
				continue
			}
			if pm, ok := domain.ParsePeerMessage(e.Text); ok {
				body := normalizeHandoffText(pm.Body)
				if body == "" {
					continue
				}
				sender := strings.TrimSpace(pm.SenderTitle)
				if sender == "" {
					sender = pm.SenderThreadID
				}
				items = append(items, handoffItem{role: "Peer session (" + sender + ", steering)", text: body})
				continue
			}
			txt := normalizeHandoffText(e.Text)
			if txt == "" {
				continue
			}
			items = append(items, handoffItem{role: "User (steering)", text: txt})

		case "tool":
			if summary := summarizeHandoffTool(e); summary != "" {
				pendingTools = append(pendingTools, summary)
			}

		case "assistant":
			txt := normalizeHandoffText(e.Text)
			if txt == "" {
				continue
			}
			agentLabel := strings.TrimSpace(e.Title)
			if agentLabel == "" {
				agentLabel = "Assistant"
			} else {
				lastAgent = agentLabel
			}
			role := "Assistant"
			if agentLabel != "Assistant" {
				role = "Assistant (" + agentLabel + ")"
			}
			items = append(items, handoffItem{role: role, text: txt})
			flushToolsTo(len(items) - 1)

		case "task":
			txt := normalizeHandoffText(e.Text)
			if txt == "" && strings.TrimSpace(e.Title) == "" {
				continue
			}
			body := strings.TrimSpace(e.Title)
			if txt != "" {
				if body != "" {
					body += "\n" + txt
				} else {
					body = txt
				}
			}
			items = append(items, handoffItem{role: "Delegated task", text: body})

		case "result":
			st := domain.State(e.Status)
			if st == domain.Interrupted || st == domain.Failed {
				if len(pendingTools) > 0 {
					if len(items) > 0 && strings.HasPrefix(items[len(items)-1].role, "Assistant") {
						flushToolsTo(len(items) - 1)
					} else {
						role := "Assistant"
						if lastAgent != "" {
							role = "Assistant (" + lastAgent + ")"
						}
						items = append(items, handoffItem{role: role, text: "(performed tool actions before stopping)"})
						flushToolsTo(len(items) - 1)
					}
				}
				if len(items) > 0 {
					note := string(st)
					if d := strings.TrimSpace(e.Text); d != "" {
						note += ": " + truncateRunes(d, 160)
					}
					items[len(items)-1].note = note
				}
			}
		}
	}
	if len(pendingTools) > 0 && len(items) > 0 {
		flushToolsTo(len(items) - 1)
	}
	checkpointSummary := strings.TrimSpace(t.HandoffSummary)
	if len(items) == 0 && checkpointSummary == "" {
		return run.Input, false
	}

	targetName := runtimeDisplayName(t.Runtime)
	if targetName == "" {
		targetName = t.Runtime
	}
	sourceName := runtimeDisplayName(t.PendingHandoffFrom)
	if sourceName == "" {
		sourceName = lastAgent
	}
	if sourceName == "" {
		if t.PendingHandoffFrom == "" && targetName != "" {
			sourceName = targetName
		} else {
			sourceName = "the previous agent"
		}
	}

	var sections []string
	if isDelta {
		sections = append(sections, fmt.Sprintf(
			"While your native session was paused, the user temporarily switched to %s in this same workspace. "+
				"Your earlier turns before that switch are already in your native memory. "+
				"Below are the intervening turns from %s — absorb them and directly answer the latest user message.",
			sourceName, sourceName,
		))
	} else if strings.EqualFold(sourceName, targetName) {
		if t.NativeEvicted {
			sections = append(sections, fmt.Sprintf(
				"You are seamlessly continuing an existing %s coding session in the same workspace whose local native runtime cache was archived or reclaimed to save disk space. "+
					"Treat the checkpoint summary and prior conversation history below as your own session context: do NOT ask the user to repeat it and do NOT restart from scratch; directly continue the work.",
				targetName,
			))
		} else {
			sections = append(sections, fmt.Sprintf(
				"You are seamlessly continuing an existing %s coding session in the same workspace whose previous native session could not be resumed. "+
					"Treat the prior conversation history below as your own session context: do NOT ask the user to repeat it and do NOT restart from scratch; directly continue the work.",
				targetName,
			))
		}
	} else {
		sections = append(sections, fmt.Sprintf(
			"You are seamlessly continuing an existing coding session that was converted from %s to %s in the same workspace. "+
				"Treat the prior conversation history below as your own session context: do NOT ask the user to repeat it and do NOT restart from scratch; directly continue the work.",
			sourceName, targetName,
		))
	}

	var meta []string
	if strings.TrimSpace(t.Title) != "" {
		meta = append(meta, "Session title: "+strings.TrimSpace(t.Title))
	}
	if strings.TrimSpace(t.Worktree) != "" {
		meta = append(meta, "Workspace: "+strings.TrimSpace(t.Worktree))
	}
	if strings.TrimSpace(t.Branch) != "" {
		meta = append(meta, "Git branch: "+strings.TrimSpace(t.Branch))
	}
	if len(meta) > 0 {
		sections = append(sections, strings.Join(meta, "\n"))
	}
	if !isDelta && checkpointSummary != "" {
		sections = append(sections, "Archived session checkpoint summary:\n"+truncateRunes(checkpointSummary, 3600))
	}

	split := len(items) - handoffRecentCount
	if split < 0 {
		split = 0
	}
	earlier := items[:split]
	recent := items[split:]

	var recentBlocks []string
	for _, it := range recent {
		recentBlocks = append(recentBlocks, formatHandoffRecent(it))
	}
	recentSection := ""
	if len(recentBlocks) > 0 {
		recentHeading := "Recent conversation history:"
		if isDelta {
			recentHeading = "Intervening conversation turns:"
		}
		recentSection = recentHeading + "\n" + strings.Join(recentBlocks, "\n\n")
	}

	if len(earlier) > 0 {
		used := 0
		for _, s := range sections {
			used += len([]rune(s)) + 2
		}
		if recentSection != "" {
			used += len([]rune(recentSection)) + 2
		}
		worstHeader := earlierSummaryHeader(len(earlier))
		remaining := handoffMaxBudgetRunes - used - len([]rune(worstHeader)) - 1

		var summaryLines []string
		for i := len(earlier) - 1; i >= 0; i-- {
			line := formatHandoffEarlier(earlier[i])
			lineLen := len([]rune(line)) + 1
			if remaining < lineLen {
				break
			}
			remaining -= lineLen
			summaryLines = append(summaryLines, line)
		}
		for i, j := 0, len(summaryLines)-1; i < j; i, j = i+1, j-1 {
			summaryLines[i], summaryLines[j] = summaryLines[j], summaryLines[i]
		}
		omitted := len(earlier) - len(summaryLines)
		header := earlierSummaryHeader(omitted)
		if len(summaryLines) > 0 {
			sections = append(sections, header+"\n"+strings.Join(summaryLines, "\n"))
		} else {
			sections = append(sections, header)
		}
	}

	if recentSection != "" {
		sections = append(sections, recentSection)
	}
	contextBody := truncateRunes(strings.TrimSpace(strings.Join(sections, "\n\n")), handoffMaxBudgetRunes)

	tag := "session_handoff"
	if isDelta {
		tag = "session_handoff_update"
	}
	prompt := fmt.Sprintf(
		"<%s source_agent=%q target_agent=%q>\n%s\n</%s>\n\n<latest_user_message>\n%s\n</latest_user_message>",
		tag, sourceName, targetName, contextBody, tag, strings.TrimSpace(run.Input),
	)
	return prompt, true
}

func formatHandoffRecent(it handoffItem) string {
	var b strings.Builder
	b.WriteString(it.role)
	b.WriteString(":\n")
	b.WriteString(truncateRunes(it.text, handoffRecentItemRunes))
	if len(it.tools) > 0 {
		shown := it.tools
		extra := 0
		if len(shown) > handoffMaxToolsPerBlock {
			extra = len(shown) - handoffMaxToolsPerBlock
			shown = shown[:handoffMaxToolsPerBlock]
		}
		b.WriteString("\n[Tools: ")
		b.WriteString(strings.Join(shown, "; "))
		if extra > 0 {
			fmt.Fprintf(&b, "; +%d more", extra)
		}
		b.WriteString("]")
	}
	if it.note != "" {
		b.WriteString("\n[Turn status: ")
		b.WriteString(it.note)
		b.WriteString("]")
	}
	return b.String()
}

func formatHandoffEarlier(it handoffItem) string {
	flat := strings.Join(strings.Fields(it.text), " ")
	line := "- " + it.role + ": " + truncateRunes(flat, handoffEarlierItemRunes)
	if len(it.tools) > 0 {
		line += fmt.Sprintf(" [%d tool actions]", len(it.tools))
	}
	return line
}

func earlierSummaryHeader(omitted int) string {
	if omitted > 0 {
		unit := "messages"
		if omitted == 1 {
			unit = "message"
		}
		return fmt.Sprintf("Earlier conversation summary (%d older %s omitted to fit context budget):", omitted, unit)
	}
	return "Earlier conversation summary:"
}

func summarizeHandoffTool(e domain.Entry) string {
	title := strings.TrimSpace(strings.Join(strings.Fields(e.Title), " "))
	if title == "" {
		title = "tool"
	}
	title = truncateRunes(title, 96)
	if e.Status == "failed" {
		return title + " (failed)"
	}
	return title
}

func normalizeHandoffText(s string) string {
	s = strings.ReplaceAll(s, "\r\n", "\n")
	s = strings.TrimSpace(s)
	for strings.Contains(s, "\n\n\n") {
		s = strings.ReplaceAll(s, "\n\n\n", "\n\n")
	}
	return s
}

func truncateRunes(s string, maxRunes int) string {
	if maxRunes <= 0 {
		return ""
	}
	r := []rune(s)
	if len(r) <= maxRunes {
		return s
	}
	if maxRunes <= 3 {
		return string(r[:maxRunes])
	}
	return strings.TrimSpace(string(r[:maxRunes-3])) + "..."
}

func runtimeDisplayName(rt string) string {
	switch strings.ToLower(strings.TrimSpace(rt)) {
	case "codex":
		return "Codex"
	case "claude":
		return "Claude Code"
	case "agy":
		return "AGY"
	case "pi":
		return "Pi"
	case "dim":
		return "DimAgent"
	default:
		if desc, ok := domain.RuntimeByID(rt); ok && desc.Name != "" {
			return desc.Name
		}
		return strings.TrimSpace(rt)
	}
}
