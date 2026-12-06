package app

import (
	"context"
	"fmt"
	"strings"
	"sync"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
)

const (
	askUserApprovalTTL  = 10 * time.Minute
	askUserMaxWait      = 25 * time.Second
	askUserMaxQuestions = 6
	askUserMaxOptions   = 12
	askUserMethod       = "item/tool/requestUserInput"
)

// AskUserOption represents a single selectable choice in ask_user.
// It accepts either an object {"label":"...", "description":"..."} or a plain JSON string.
type AskUserOption struct {
	Label       string `json:"label"`
	Description string `json:"description,omitempty"`
}

func (o *AskUserOption) UnmarshalJSON(data []byte) error {
	var str string
	if err := json.Unmarshal(data, &str); err == nil {
		o.Label = strings.TrimSpace(str)
		o.Description = ""
		return nil
	}
	var obj struct {
		Label       string `json:"label"`
		Title       string `json:"title"`
		Value       string `json:"value"`
		Description string `json:"description"`
	}
	if err := json.Unmarshal(data, &obj); err != nil {
		return err
	}
	o.Label = strings.TrimSpace(obj.Label)
	if o.Label == "" {
		o.Label = strings.TrimSpace(obj.Title)
	}
	if o.Label == "" {
		o.Label = strings.TrimSpace(obj.Value)
	}
	o.Description = strings.TrimSpace(obj.Description)
	return nil
}

// AskUserQuestion represents one structured question passed to tool.ask_user.
type AskUserQuestion struct {
	ID            string          `json:"id,omitempty"`
	Header        string          `json:"header,omitempty"`
	Question      string          `json:"question"`
	Options       []AskUserOption `json:"options,omitempty"`
	MultiSelect   bool            `json:"multi_select,omitempty"`
	MultiSelectJS bool            `json:"multiSelect,omitempty"`
	IsMultiSelect bool            `json:"is_multi_select,omitempty"`
	IsMultiJS     bool            `json:"isMultiSelect,omitempty"`
	AllowCustom   *bool           `json:"allow_custom,omitempty"`
	IsOther       *bool           `json:"isOther,omitempty"`
	IsOtherSnake  *bool           `json:"is_other,omitempty"`
	Secret        bool            `json:"secret,omitempty"`
	IsSecret      bool            `json:"isSecret,omitempty"`
}

type normalizedAskQuestion struct {
	ID          string          `json:"id"`
	Header      string          `json:"header,omitempty"`
	Question    string          `json:"question"`
	IsOther     bool            `json:"isOther"`
	MultiSelect bool            `json:"multiSelect,omitempty"`
	IsSecret    bool            `json:"isSecret,omitempty"`
	Options     []AskUserOption `json:"options,omitempty"`
}

// AskUserAnswerDetail gives the calling agent both structured selections and readable text.
type AskUserAnswerDetail struct {
	ID       string   `json:"id"`
	Header   string   `json:"header,omitempty"`
	Question string   `json:"question"`
	Selected []string `json:"selected"`
	Answer   string   `json:"answer"`
}

// AskUserResult is returned by tool.ask_user and tool.ask_user_wait.
type AskUserResult struct {
	Status     string                `json:"status"` // "pending", "answered", "declined", "expired", "cancelled"
	ApprovalID string                `json:"approval_id"`
	Declined   bool                  `json:"declined,omitempty"`
	TimedOut   bool                  `json:"timed_out,omitempty"`
	Answers    map[string][]string   `json:"answers,omitempty"`
	Details    []AskUserAnswerDetail `json:"details,omitempty"`
	Summary    string                `json:"summary,omitempty"`
}

type hostAskEntry struct {
	approvalID string
	runID      string
	threadID   string
	questions  []normalizedAskQuestion
	expiresAt  time.Time
	done       chan struct{}

	mu        sync.Mutex
	settled   bool
	decision  string
	cancelled bool
}

func (e *hostAskEntry) resolve(decision string, cancelled bool) bool {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.settled {
		return false
	}
	e.settled = true
	e.decision = decision
	e.cancelled = cancelled
	close(e.done)
	return true
}

func (e *hostAskEntry) state() (settled bool, decision string, cancelled bool) {
	e.mu.Lock()
	defer e.mu.Unlock()
	return e.settled, e.decision, e.cancelled
}

type hostAskState struct {
	mu       sync.Mutex
	waiters  map[string]*hostAskEntry
	hintSent map[string]bool
}

func newHostAskState() *hostAskState {
	return &hostAskState{
		waiters:  make(map[string]*hostAskEntry),
		hintSent: make(map[string]bool),
	}
}

func (s *hostAskState) markHintSent(threadID string) bool {
	if s == nil || threadID == "" {
		return true
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.hintSent[threadID] {
		return true
	}
	s.hintSent[threadID] = true
	return false
}

func (s *hostAskState) register(entry *hostAskEntry) {
	s.mu.Lock()
	s.waiters[entry.approvalID] = entry
	s.mu.Unlock()
}

func (s *hostAskState) get(approvalID string) *hostAskEntry {
	if s == nil || approvalID == "" {
		return nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.waiters[approvalID]
}

func (s *hostAskState) remove(approvalID string) *hostAskEntry {
	if s == nil || approvalID == "" {
		return nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	e := s.waiters[approvalID]
	delete(s.waiters, approvalID)
	return e
}

func (s *hostAskState) takeForRun(runID string) []*hostAskEntry {
	if s == nil || runID == "" {
		return nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	var out []*hostAskEntry
	for id, e := range s.waiters {
		if e.runID == runID {
			out = append(out, e)
			delete(s.waiters, id)
		}
	}
	return out
}

func (a *App) isHostAskApproval(approvalID string) bool {
	return a.asks != nil && a.asks.get(approvalID) != nil
}

func (a *App) deliverHostAskDecision(approvalID, decision string) bool {
	if a.asks == nil || approvalID == "" {
		return false
	}
	entry := a.asks.get(approvalID)
	if entry == nil {
		return false
	}
	entry.resolve(decision, false)
	return true
}

func (a *App) cancelHostAsksForRun(runID string) {
	if a.asks == nil || runID == "" {
		return
	}
	entries := a.asks.takeForRun(runID)
	if len(entries) == 0 {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	for _, e := range entries {
		e.resolve("", true)
	}
	for _, e := range entries {
		if a.db != nil {
			_ = a.db.ResolveApproval(ctx, domain.Approval{ID: e.approvalID}, "expired")
		}
	}
}

func (a *App) resolveHostAskApproval(id, state string) {
	if a.db != nil {
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		_ = a.db.ResolveApproval(ctx, domain.Approval{ID: id}, state)
	}
}

func normalizeAskQuestions(raw json.RawMessage) ([]normalizedAskQuestion, error) {
	if len(raw) == 0 {
		return nil, fmt.Errorf("%w: questions array is required", domain.ErrInvalid)
	}
	var in []AskUserQuestion
	if err := json.Unmarshal(raw, &in); err != nil {
		return nil, fmt.Errorf("%w: invalid questions payload: %v", domain.ErrInvalid, err)
	}
	if len(in) == 0 {
		return nil, fmt.Errorf("%w: at least one question is required", domain.ErrInvalid)
	}
	if len(in) > askUserMaxQuestions {
		in = in[:askUserMaxQuestions]
	}
	out := make([]normalizedAskQuestion, 0, len(in))
	seenID := make(map[string]bool, len(in))
	for i, q := range in {
		qText := strings.TrimSpace(q.Question)
		if qText == "" {
			return nil, fmt.Errorf("%w: question %d has empty question text", domain.ErrInvalid, i+1)
		}
		if len(qText) > 1200 {
			qText = qText[:1200]
		}
		qid := strings.TrimSpace(q.ID)
		if qid == "" || seenID[qid] {
			qid = fmt.Sprintf("q%d", i+1)
			for seenID[qid] {
				qid += "_"
			}
		}
		seenID[qid] = true
		header := strings.TrimSpace(q.Header)
		if len(header) > 64 {
			header = header[:64]
		}
		multi := q.MultiSelect || q.MultiSelectJS || q.IsMultiSelect || q.IsMultiJS
		secret := q.Secret || q.IsSecret

		var opts []AskUserOption
		if len(q.Options) > 0 {
			limit := min(len(q.Options), askUserMaxOptions)
			opts = make([]AskUserOption, 0, limit)
			seenOpt := make(map[string]bool, limit)
			for _, o := range q.Options[:limit] {
				lbl := strings.TrimSpace(o.Label)
				if lbl == "" || seenOpt[lbl] {
					continue
				}
				seenOpt[lbl] = true
				if len(lbl) > 240 {
					lbl = lbl[:240]
				}
				desc := strings.TrimSpace(o.Description)
				if len(desc) > 360 {
					desc = desc[:360]
				}
				opts = append(opts, AskUserOption{Label: lbl, Description: desc})
			}
		}

		// Default to allowing a custom text answer unless explicitly disabled, or when no options exist.
		allowCustom := true
		switch {
		case q.AllowCustom != nil:
			allowCustom = *q.AllowCustom
		case q.IsOther != nil:
			allowCustom = *q.IsOther
		case q.IsOtherSnake != nil:
			allowCustom = *q.IsOtherSnake
		}
		if len(opts) == 0 {
			allowCustom = true
		}

		out = append(out, normalizedAskQuestion{
			ID:          qid,
			Header:      header,
			Question:    qText,
			IsOther:     allowCustom,
			MultiSelect: multi,
			IsSecret:    secret,
			Options:     opts,
		})
	}
	return out, nil
}

func clampAskWait(seconds int) time.Duration {
	if seconds <= 0 {
		return askUserMaxWait
	}
	d := time.Duration(seconds) * time.Second
	if d > askUserMaxWait {
		return askUserMaxWait
	}
	return d
}

func (a *App) toolAskUser(ctx context.Context, p ToolParams, r domain.Run) (AskUserResult, error) {
	if a.asks == nil || a.db == nil {
		return AskUserResult{}, domain.ErrInvalid
	}
	questions, err := normalizeAskQuestions(p.Questions)
	if err != nil {
		return AskUserResult{}, err
	}
	summaryBytes, err := json.Marshal(map[string]any{"questions": questions})
	if err != nil {
		return AskUserResult{}, err
	}
	now := time.Now().UTC()
	approvalID := domain.ID()
	expiresAt := now.Add(askUserApprovalTTL)
	entry := &hostAskEntry{
		approvalID: approvalID,
		runID:      r.ID,
		threadID:   r.ThreadID,
		questions:  questions,
		expiresAt:  expiresAt,
		done:       make(chan struct{}),
	}
	a.asks.register(entry)
	itemID := "ask-" + approvalID
	if len(approvalID) >= 8 {
		itemID = "ask-" + approvalID[:8]
	}
	if err := a.db.OpenApproval(ctx, r, domain.Approval{
		ID:         approvalID,
		ThreadID:   r.ThreadID,
		RunID:      r.ID,
		InstanceID: r.InstanceID,
		ItemID:     itemID,
		Method:     askUserMethod,
		Summary:    string(summaryBytes),
		Digest:     domain.Digest(summaryBytes),
		State:      "pending",
		Epoch:      r.Epoch,
		ExpiresAt:  expiresAt,
	}); err != nil {
		a.asks.remove(approvalID)
		return AskUserResult{}, err
	}
	return a.waitHostAskEntry(ctx, entry, clampAskWait(p.WaitSeconds))
}

func (a *App) toolAskUserWait(ctx context.Context, p ToolParams, r domain.Run) (AskUserResult, error) {
	if a.asks == nil || strings.TrimSpace(p.ID) == "" {
		return AskUserResult{}, domain.ErrInvalid
	}
	entry := a.asks.get(strings.TrimSpace(p.ID))
	if entry == nil {
		// If already resolved or expired before this poll, return a clean terminal result.
		if a.db != nil {
			if appr, err := a.db.Approval(strings.TrimSpace(p.ID)); err == nil && appr.RunID == r.ID {
				return formatAskDecision(appr.ID, nil, appr.Decision, appr.State != "resolved" && appr.Decision == "", appr.State == "expired"), nil
			}
		}
		return AskUserResult{}, domain.ErrNotFound
	}
	if entry.runID != r.ID {
		return AskUserResult{}, domain.ErrNotFound
	}
	return a.waitHostAskEntry(ctx, entry, clampAskWait(p.WaitSeconds))
}

func (a *App) toolAskUserCancel(p ToolParams, r domain.Run) (any, error) {
	id := strings.TrimSpace(p.ID)
	if a.asks == nil || id == "" {
		return map[string]bool{"ok": true}, nil
	}
	entry := a.asks.get(id)
	if entry == nil || entry.runID != r.ID {
		return map[string]bool{"ok": true}, nil
	}
	a.asks.remove(id)
	entry.resolve("", true)
	a.resolveHostAskApproval(id, "expired")
	return map[string]bool{"ok": true}, nil
}

func (a *App) waitHostAskEntry(ctx context.Context, entry *hostAskEntry, wait time.Duration) (AskUserResult, error) {
	remaining := time.Until(entry.expiresAt)
	if remaining <= 0 {
		a.asks.remove(entry.approvalID)
		entry.resolve("", false)
		a.resolveHostAskApproval(entry.approvalID, "expired")
		return formatAskDecision(entry.approvalID, entry.questions, "", false, true), nil
	}
	expiredTimer := false
	if wait > remaining {
		wait = remaining
		expiredTimer = true
	}

	timer := time.NewTimer(wait)
	defer timer.Stop()

	select {
	case <-entry.done:
		_, decision, cancelled := entry.state()
		a.asks.remove(entry.approvalID)
		resolveState := "resolved"
		if cancelled {
			resolveState = "expired"
		}
		a.resolveHostAskApproval(entry.approvalID, resolveState)
		return formatAskDecision(entry.approvalID, entry.questions, decision, cancelled, false), nil
	case <-timer.C:
		if expiredTimer || !time.Now().Before(entry.expiresAt) {
			a.asks.remove(entry.approvalID)
			entry.resolve("", false)
			a.resolveHostAskApproval(entry.approvalID, "expired")
			return formatAskDecision(entry.approvalID, entry.questions, "", false, true), nil
		}
		return AskUserResult{Status: "pending", ApprovalID: entry.approvalID}, nil
	case <-ctx.Done():
		return AskUserResult{}, ctx.Err()
	}
}

func formatAskDecision(approvalID string, questions []normalizedAskQuestion, decision string, cancelled, timedOut bool) AskUserResult {
	if cancelled {
		return AskUserResult{
			Status:     "cancelled",
			ApprovalID: approvalID,
			Declined:   true,
			Answers:    map[string][]string{},
			Summary:    "The question was cancelled before the user replied.",
		}
	}
	if timedOut {
		return AskUserResult{
			Status:     "expired",
			ApprovalID: approvalID,
			Declined:   true,
			TimedOut:   true,
			Answers:    map[string][]string{},
			Summary:    "The question timed out waiting for user input.",
		}
	}
	if !strings.HasPrefix(decision, "answer:") {
		return AskUserResult{
			Status:     "declined",
			ApprovalID: approvalID,
			Declined:   true,
			Answers:    map[string][]string{},
			Summary:    "User skipped answering the question(s).",
		}
	}
	raw := strings.TrimPrefix(decision, "answer:")
	parsed := make(map[string][]string)
	_ = json.Unmarshal([]byte(raw), &parsed)

	details := make([]AskUserAnswerDetail, 0, len(questions))
	var summaryParts []string
	for _, q := range questions {
		vals := parsed[q.ID]
		if vals == nil {
			vals = []string{}
		}
		joined := strings.Join(vals, ", ")
		details = append(details, AskUserAnswerDetail{
			ID:       q.ID,
			Header:   q.Header,
			Question: q.Question,
			Selected: vals,
			Answer:   joined,
		})
		if joined != "" {
			label := q.Question
			if q.Header != "" {
				label = q.Header + " — " + q.Question
			}
			summaryParts = append(summaryParts, label+": "+joined)
		}
	}
	return AskUserResult{
		Status:     "answered",
		ApprovalID: approvalID,
		Answers:    parsed,
		Details:    details,
		Summary:    strings.Join(summaryParts, "\n"),
	}
}

// appendInteractiveAskContext prepends a brief one-time note for headless runtimes (AGY ACP
// and Claude stream-json) whose built-in interactive question prompts may be unavailable in
// non-TTY mode, guiding them to call the host-managed `ask_user` tool so Kephal
// renders its native interactive multiple-choice card instead of plain-text numbered lists.
func (a *App) appendInteractiveAskContext(t domain.Thread, hasWorkspaceMCP bool, input string) string {
	if !hasWorkspaceMCP || a.asks == nil || t.Role == "title" || t.Role == "reviewer" {
		return input
	}
	rt := strings.ToLower(strings.TrimSpace(t.Runtime))
	if rt != "agy" && rt != "claude" && rt != "pi" {
		return input
	}
	if a.asks.markHintSent(t.ID + ":" + rt) {
		return input
	}
	var b strings.Builder
	b.WriteString("<kephal_interactive_ask>\n")
	server := domain.BuiltinWorkspaceMCPID
	qualifiedAsk := "mcp__" + server + "__ask_user"
	switch rt {
	case "agy":
		fmt.Fprintf(&b, "When you need to ask the user clarifying questions or present multiple-choice options in Kephal, call the `%[1]s` MCP tool `ask_user` (server `%[1]s`, tool `ask_user`, with `questions: [{id, header, question, options: [{label, description}], multi_select, allow_custom}]`) rather than printing plain-text `[1]/[2]/[3]` option lists (native `ask_question` may be unavailable in headless ACP mode).\n", server)
	case "pi":
		fmt.Fprintf(&b, "When you need to ask the user clarifying questions or present multiple-choice options in Kephal, call the `%s` MCP tool `ask_user` (`%s`, with `questions: [{id, header, question, options: [{label, description}], multi_select, allow_custom}]`) rather than printing plain-text numbered option lists.\n", server, qualifiedAsk)
	default:
		fmt.Fprintf(&b, "When you need to ask the user clarifying questions or present multiple-choice options in Kephal, prefer the `%s` MCP tool `ask_user` (`%s`) if native `AskUserQuestion` is unavailable in headless mode, rather than printing plain-text numbered option lists.\n", server, qualifiedAsk)
	}
	b.WriteString("</kephal_interactive_ask>\n\n")
	b.WriteString(input)
	return b.String()
}
