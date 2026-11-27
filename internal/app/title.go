package app

import (
	"context"
	"fmt"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/MoeForge/moego/json"

	"vortex/internal/domain"
	agent "vortex/internal/runtime"
	"vortex/internal/store"
)

const (
	titleGenTimeout    = 30 * time.Second
	titlePromptMaxChar = 1200
	titleMaxRunes      = 48
)

// RenameThreadParams updates a thread's display title directly.
type RenameThreadParams struct {
	ThreadID string `json:"ThreadID"`
	Title    string `json:"Title"`
}

// GenerateTitleParams requests an AI-generated concise title for a session.
type GenerateTitleParams struct {
	ThreadID      string `json:"ThreadID"`
	Prompt        string `json:"Prompt,omitempty"`
	ExpectedTitle string `json:"ExpectedTitle,omitempty"`
	Force         bool   `json:"Force,omitempty"`
}

// titleCollectorSink collects plain assistant output from a lightweight title run
// while automatically declining any unexpected approval requests so title generation
// stays non-blocking and strictly side-effect-free.
type titleCollectorSink struct {
	mu       sync.Mutex
	order    []string
	byID     map[string]string
	controls chan agent.Control
}

func (s *titleCollectorSink) Bound(string, string) error { return nil }
func (s *titleCollectorSink) Started(string) error       { return nil }
func (s *titleCollectorSink) ApprovalResolved(string, string) error {
	return nil
}

func (s *titleCollectorSink) Approval(req agent.ApprovalRequest) error {
	if s.controls != nil && req.ID != "" {
		offer(s.controls, agent.Control{Kind: "approval", ID: req.ID, Decision: "decline"})
	}
	return nil
}

func (s *titleCollectorSink) Update(u agent.Update) error {
	if u.Kind != "assistant" || u.Text == "" {
		return nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.byID == nil {
		s.byID = make(map[string]string, 2)
	}
	id := u.ID
	if id == "" {
		id = "_default"
	}
	if _, seen := s.byID[id]; !seen {
		s.order = append(s.order, id)
	}
	if u.Append {
		s.byID[id] += u.Text
	} else {
		s.byID[id] = u.Text
	}
	return nil
}

func (s *titleCollectorSink) Text() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	var parts []string
	for _, id := range s.order {
		if txt := strings.TrimSpace(s.byID[id]); txt != "" {
			parts = append(parts, txt)
		}
	}
	return strings.Join(parts, "\n")
}

// pickFastTitleModel selects a lightweight fast model from models for automatic title generation
// when the user has not pinned a specific title-generation model.
func pickFastTitleModel(models []domain.ModelInfo) string {
	if len(models) == 0 {
		return ""
	}
	score := func(m domain.ModelInfo) int {
		id := strings.ToLower(strings.TrimSpace(m.ID))
		if id == "" || domain.IsOrchestratorModel(id) {
			return -1
		}
		switch {
		case strings.Contains(id, "flash-lite") || strings.Contains(id, "nano"):
			return 100
		case strings.Contains(id, "haiku"):
			return 95
		case strings.Contains(id, "flash"):
			return 90
		case strings.Contains(id, "mini") || strings.Contains(id, "spark"):
			return 85
		case strings.Contains(id, "sonnet"):
			return 60
		case m.IsDefault:
			return 50
		default:
			return 10
		}
	}
	bestID := ""
	bestScore := -1
	for _, m := range models {
		if sc := score(m); sc > bestScore {
			bestScore = sc
			bestID = strings.TrimSpace(m.ID)
		}
	}
	return bestID
}

// resolveTitleTarget picks the (runtime, model) pair for generating a session title.
func (a *App) resolveTitleTarget(settings domain.RuntimeSettings, thread domain.Thread) (rt string, model string) {
	cfg := domain.NormalizeTitleGeneratorConfig(settings.TitleGenerator)
	rt = cfg.Runtime
	if rt != "" {
		if _, ok := a.adapters[rt]; !ok {
			rt = ""
		}
	}
	if rt == "" {
		cand := strings.ToLower(strings.TrimSpace(thread.Runtime))
		if _, ok := a.adapters[cand]; ok {
			rt = cand
		}
	}
	if rt == "" {
		for _, desc := range domain.RegisteredRuntimes() {
			if _, ok := a.adapters[desc.ID]; ok {
				rt = desc.ID
				break
			}
		}
	}
	if rt == "" {
		return "", ""
	}

	if cfg.Model != "" && (cfg.Runtime == "" || cfg.Runtime == rt) {
		return rt, cfg.Model
	}
	if cached := a.cachedRuntimes(settings, rt); len(cached[rt].Models) > 0 {
		if fast := pickFastTitleModel(cached[rt].Models); fast != "" {
			return rt, fast
		}
	}
	if m := strings.TrimSpace(settings.ConfigFor(rt).Model); m != "" && !domain.IsOrchestratorModel(m) {
		return rt, m
	}
	if rt == thread.Runtime {
		if m := strings.TrimSpace(thread.Model); m != "" && !domain.IsOrchestratorModel(m) {
			return rt, m
		}
	}
	return rt, ""
}

func buildTitlePrompt(userPrompt string) string {
	excerpt := strings.TrimSpace(userPrompt)
	if runes := []rune(excerpt); len(runes) > titlePromptMaxChar {
		excerpt = string(runes[:titlePromptMaxChar]) + "…"
	}
	return strings.Join([]string{
		"Generate a concise, descriptive title summarizing this user request.",
		"Rules:",
		"- Reply with ONLY the plain title text on a single line (no quotes, no markdown, no prefixes like \"Title:\", no trailing period, and no explanation).",
		"- Match the language of the user's request (Simplified Chinese if Chinese, English if English).",
		"- Keep it short and easy to scan in a sidebar: 6-18 Chinese characters or 3-7 English words.",
		"- Do NOT run commands, read files, or invoke any tools.",
		"",
		"User request:",
		excerpt,
	}, "\n")
}

// sanitizeGeneratedTitle extracts a crisp single-line title from raw LLM output.
func sanitizeGeneratedTitle(raw string) string {
	raw = strings.ReplaceAll(raw, "\r\n", "\n")
	raw = strings.ReplaceAll(raw, "\r", "\n")
	var candidate string
	for _, line := range strings.Split(raw, "\n") {
		s := strings.TrimSpace(line)
		if s == "" || strings.HasPrefix(s, "```") {
			continue
		}
		candidate = s
		break
	}
	if candidate == "" {
		return ""
	}
	unwrapPairs := func(s string) string {
		for i := 0; i < 3; i++ {
			prev := s
			s = strings.TrimSpace(s)
			for _, pair := range [][2]string{
				{"**", "**"}, {"__", "__"}, {"`", "`"},
				{"\"", "\""}, {"'", "'"}, {"“", "”"}, {"「", "」"}, {"『", "』"}, {"《", "》"},
			} {
				if strings.HasPrefix(s, pair[0]) && strings.HasSuffix(s, pair[1]) && len(s) > len(pair[0])+len(pair[1]) {
					s = strings.TrimSpace(s[len(pair[0]) : len(s)-len(pair[1])])
				}
			}
			if s == prev {
				break
			}
		}
		return s
	}

	// Unwrap outer formatting first, then strip markdown headings/bullets and common label prefixes.
	candidate = unwrapPairs(candidate)
	candidate = strings.TrimLeft(candidate, "#>•- ")
	if strings.HasPrefix(candidate, "* ") {
		candidate = strings.TrimSpace(candidate[2:])
	}
	candidate = strings.TrimSpace(candidate)
	lower := strings.ToLower(candidate)
	for _, pref := range []string{"title:", "session title:", "task title:", "标题：", "标题:", "会话标题：", "会话标题:", "任务标题：", "任务标题:"} {
		if strings.HasPrefix(lower, pref) {
			candidate = strings.TrimSpace(candidate[len(pref):])
			lower = strings.ToLower(candidate)
		}
	}
	candidate = unwrapPairs(candidate)
	candidate = strings.Join(strings.Fields(candidate), " ")
	candidate = strings.TrimRight(candidate, "。.!！;；:：")
	candidate = strings.TrimSpace(candidate)
	if candidate == "" {
		return ""
	}
	if utf8.RuneCountInString(candidate) > titleMaxRunes {
		runes := []rune(candidate)
		candidate = strings.TrimSpace(string(runes[:titleMaxRunes])) + "…"
	}
	return candidate
}

func (a *App) generateThreadTitle(parent context.Context, p GenerateTitleParams) (domain.Thread, error) {
	if strings.TrimSpace(p.ThreadID) == "" {
		return domain.Thread{}, domain.ErrInvalid
	}
	thread, err := a.db.Thread(p.ThreadID)
	if err != nil {
		return domain.Thread{}, err
	}
	settings := a.runtimeSettings()
	if !p.Force && !settings.TitleGenerator.IsEnabled() {
		return thread, nil
	}
	promptSource := strings.TrimSpace(p.Prompt)
	if promptSource == "" {
		// Fall back to the first user message(s) recorded in the thread's timeline.
		if snap, serr := a.db.Snapshot(parent, thread.ID); serr == nil {
			var parts []string
			for _, e := range snap.Timeline {
				if e.Kind == "input" && strings.TrimSpace(e.Text) != "" {
					parts = append(parts, strings.TrimSpace(e.Text))
					if len(parts) >= 2 {
						break
					}
				}
			}
			promptSource = strings.Join(parts, "\n")
		}
	}
	if promptSource == "" {
		promptSource = strings.TrimSpace(thread.Title)
	}
	if promptSource == "" {
		return thread, nil
	}

	rt, model := a.resolveTitleTarget(settings, thread)
	adapter := a.adapters[rt]
	if adapter == nil {
		return thread, fmt.Errorf("%w: no runtime available for title generation", domain.ErrInvalid)
	}

	ctx, cancel := context.WithTimeout(parent, titleGenTimeout)
	defer cancel()

	controls := make(chan agent.Control, 4)
	sink := &titleCollectorSink{controls: controls}
	ephemeral := domain.Thread{
		ID:             "", // empty ID keeps title generation out of warm session pools
		Runtime:        rt,
		Model:          model,
		Role:           "title",
		Worktree:       thread.Worktree,
		PermissionMode: domain.ModeApprovalRequired,
		Effort:         domain.EffortLow,
	}
	titleCfg := settings.ConfigFor(rt)
	spec := agent.Spec{
		Thread: ephemeral,
		Run: domain.Run{
			ID:        "title-" + domain.ID()[:12],
			Kind:      "title",
			Input:     buildTitlePrompt(promptSource),
			CreatedAt: time.Now().UTC(),
		},
		Config:  titleCfg,
		Profile: a.materializeProfile(ephemeral, titleCfg),
	}
	outcome := adapter.Execute(ctx, spec, sink, controls)
	generated := sanitizeGeneratedTitle(sink.Text())
	if generated == "" {
		if outcome.State != domain.Completed && outcome.Detail != "" {
			return thread, fmt.Errorf("title generation failed: %s", outcome.Detail)
		}
		return thread, nil
	}

	out, err := a.db.Command(parent, domain.ID(), "thread.title", func(c *store.Command) (any, error) {
		return c.SetThreadTitle(thread.ID, generated, p.ExpectedTitle)
	})
	if err != nil {
		return thread, err
	}
	var updated domain.Thread
	if len(out) > 0 && json.Unmarshal(out, &updated) == nil && updated.ID != "" {
		return updated, nil
	}
	return thread, nil
}
