package codex

import (
	"context"
	"fmt"
	"math"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/platform"
	agent "kephal/internal/runtime"
)

type collabAgentState struct {
	Status  string  `json:"status"`
	Message *string `json:"message,omitempty"`
}

type subAgentStep struct {
	Tool   string `json:"tool"`
	Target string `json:"target,omitempty"`
	Status string `json:"status,omitempty"`
}

type subAgentState struct {
	AgentThreadID   string
	AgentPath       string
	Kind            string
	Nickname        string
	AgentRole       string
	Model           string
	ReasoningEffort string
	Prompt          string
	Output          string
	Failed          bool
	Steps           []subAgentStep
	StepCount       int
}

type fileUpdateChange struct {
	Path string `json:"path"`
	Diff string `json:"diff"`
}

type asyncUserInputQuestion struct {
	Title   string   `json:"title"`
	Options []string `json:"options,omitempty"`
}

type item struct {
	ID, Type, Text, Status                     string
	Delivery                                   string                   `json:"delivery,omitempty"`
	Phase                                      string                   `json:"phase,omitempty"`
	Questions                                  []asyncUserInputQuestion `json:"questions,omitempty"`
	Command, Cwd, AggregatedOutput, Name, Tool string
	Server, Query, Namespace                   string
	ExitCode                                   *int
	DurationMs                                 *int64 `json:"durationMs,omitempty"`
	Changes                                    []fileUpdateChange
	Summary                                    []string
	// Content and Output are polymorphic across ThreadItem variants
	// (e.g. userMessage.content is []UserInput objects while reasoning.content is []string;
	// functionCallOutput.output is string or []FunctionCallOutputContentItem).
	Content json.RawMessage `json:"content,omitempty"`
	Output  json.RawMessage `json:"output,omitempty"`

	// Image view / generation / review / webSearch fields
	Path          string          `json:"path,omitempty"`
	SavedPath     string          `json:"savedPath,omitempty"`
	RevisedPrompt string          `json:"revisedPrompt,omitempty"`
	Failure       json.RawMessage `json:"failure,omitempty"`
	Review        string          `json:"review,omitempty"`
	Results       json.RawMessage `json:"results,omitempty"`
	Action        json.RawMessage `json:"action,omitempty"`

	// Collab / subagent tool call & subAgentActivity fields
	Kind              string                      `json:"kind,omitempty"`
	AgentThreadID     string                      `json:"agentThreadId,omitempty"`
	AgentPath         string                      `json:"agentPath,omitempty"`
	Prompt            *string                     `json:"prompt,omitempty"`
	Model             *string                     `json:"model,omitempty"`
	ReasoningEffort   *string                     `json:"reasoningEffort,omitempty"`
	SenderThreadID    string                      `json:"senderThreadId,omitempty"`
	ReceiverThreadIDs []string                    `json:"receiverThreadIds,omitempty"`
	AgentsStates      map[string]collabAgentState `json:"agentsStates,omitempty"`

	// MCP & dynamic tool call payloads
	Arguments    json.RawMessage `json:"arguments,omitempty"`
	Result       json.RawMessage `json:"result,omitempty"`
	Error        json.RawMessage `json:"error,omitempty"`
	ContentItems json.RawMessage `json:"contentItems,omitempty"`
	Success      *bool           `json:"success,omitempty"`
}

type tokenUsageBucket struct {
	TotalTokens           int64 `json:"totalTokens"`
	InputTokens           int64 `json:"inputTokens"`
	CachedInputTokens     int64 `json:"cachedInputTokens"`
	CacheWriteInputTokens int64 `json:"cacheWriteInputTokens"`
	OutputTokens          int64 `json:"outputTokens"`
	ReasoningOutputTokens int64 `json:"reasoningOutputTokens"`
}

func (b tokenUsageBucket) toMetrics() domain.UsageMetrics {
	outTok := max(b.OutputTokens, b.ReasoningOutputTokens)
	cacheRead := b.CachedInputTokens
	cacheWrite := b.CacheWriteInputTokens
	// In Codex / OpenAI Responses API, inputTokens includes cachedInputTokens.
	// Subtract cachedInputTokens (and cacheWriteInputTokens unless totalTokens shows it is additive)
	// so InputTokens consistently stores uncached (fresh) input tokens across all providers.
	uncachedIn := b.InputTokens
	if cacheRead > 0 {
		if uncachedIn >= cacheRead {
			uncachedIn -= cacheRead
		} else {
			uncachedIn = 0
		}
	}
	if cacheWrite > 0 {
		additiveWrite := b.TotalTokens > 0 && b.InputTokens+cacheWrite+outTok == b.TotalTokens
		if !additiveWrite {
			if uncachedIn >= cacheWrite {
				uncachedIn -= cacheWrite
			} else {
				uncachedIn = 0
			}
		}
	}
	total := b.TotalTokens
	if total == 0 {
		total = uncachedIn + cacheRead + cacheWrite + outTok
	}
	return domain.UsageMetrics{
		TotalTokens:      total,
		OutputTokens:     outTok,
		InputTokens:      uncachedIn,
		CacheReadTokens:  cacheRead,
		CacheWriteTokens: cacheWrite,
		CacheKnown:       total > 0 || uncachedIn > 0 || cacheRead > 0 || cacheWrite > 0,
	}
}

type turnPlanStep struct {
	Step   string `json:"step"`
	Status string `json:"status"`
}

type hookOutputEntry struct {
	Kind string `json:"kind"`
	Text string `json:"text"`
}

type hookRunSummary struct {
	ID            string            `json:"id"`
	EventName     string            `json:"eventName"`
	HandlerType   string            `json:"handlerType"`
	Status        string            `json:"status"`
	StatusMessage string            `json:"statusMessage,omitempty"`
	DurationMs    *int64            `json:"durationMs,omitempty"`
	Entries       []hookOutputEntry `json:"entries,omitempty"`
}

type guardianReviewInfo struct {
	Status    string `json:"status"`
	RiskLevel string `json:"riskLevel,omitempty"`
	Rationale string `json:"rationale,omitempty"`
}

type rateLimitWindow struct {
	UsedPercent        float64 `json:"usedPercent"`
	ResetsAt           *int64  `json:"resetsAt,omitempty"`
	WindowDurationMins *int64  `json:"windowDurationMins,omitempty"`
}

type notification struct {
	ThreadID, TurnID, ItemID, Delta string
	Item                            item
	Changes                         []fileUpdateChange `json:"changes,omitempty"`
	Turn                            turn
	RequestID                       json.RawMessage
	TokenUsage                      struct {
		Last               tokenUsageBucket `json:"last"`
		Total              tokenUsageBucket `json:"total"`
		ModelContextWindow *int64           `json:"modelContextWindow"`
	} `json:"tokenUsage"`

	// Plan, progress, reasoning separation, terminal interaction
	Explanation  *string        `json:"explanation,omitempty"`
	Plan         []turnPlanStep `json:"plan,omitempty"`
	Message      string         `json:"message,omitempty"`
	SummaryIndex int64          `json:"summaryIndex,omitempty"`
	Stdin        string         `json:"stdin,omitempty"`

	// Model reroute, errors, warnings, hooks, auto-approval review, rate limits
	FromModel string `json:"fromModel,omitempty"`
	ToModel   string `json:"toModel,omitempty"`
	Reason    string `json:"reason,omitempty"`
	WillRetry bool   `json:"willRetry,omitempty"`
	Error     *struct {
		Message        string          `json:"message"`
		CodexErrorInfo json.RawMessage `json:"codexErrorInfo,omitempty"`
	} `json:"error,omitempty"`
	Summary      string              `json:"summary,omitempty"`
	Details      string              `json:"details,omitempty"`
	Path         string              `json:"path,omitempty"`
	SamplePaths  []string            `json:"samplePaths,omitempty"`
	ExtraCount   int                 `json:"extraCount,omitempty"`
	Run          *hookRunSummary     `json:"run,omitempty"`
	ReviewID     string              `json:"reviewId,omitempty"`
	TargetItemID string              `json:"targetItemId,omitempty"`
	Review       *guardianReviewInfo `json:"review,omitempty"`
	RateLimits   *struct {
		LimitName string           `json:"limitName,omitempty"`
		Primary   *rateLimitWindow `json:"primary,omitempty"`
		Secondary *rateLimitWindow `json:"secondary,omitempty"`
		Credits   *struct {
			HasCredits bool    `json:"hasCredits"`
			Unlimited  bool    `json:"unlimited"`
			Balance    *string `json:"balance,omitempty"`
		} `json:"credits,omitempty"`
	} `json:"rateLimits,omitempty"`
}

func (r *run) handle(ctx context.Context, msg envelope) (*agent.Outcome, error) {
	if len(msg.ID) != 0 {
		return nil, r.approval(msg)
	}
	switch msg.Method {
	case "item/started", "item/completed", "item/agentMessage/delta",
		"item/reasoning/summaryTextDelta", "item/reasoning/textDelta",
		"item/reasoning/summaryPartAdded",
		"item/plan/delta", "turn/plan/updated",
		"item/commandExecution/outputDelta", "item/commandExecution/terminalInteraction",
		"item/fileChange/outputDelta", "item/fileChange/patchUpdated",
		"item/mcpToolCall/progress",
		"thread/compacted", "model/rerouted",
		"hook/started", "hook/completed",
		"item/autoApprovalReview/started", "item/autoApprovalReview/completed",
		"error", "warning", "guardianWarning", "configWarning",
		"windows/worldWritableWarning", "account/rateLimits/updated",
		"turn/started", "turn/completed", "serverRequest/resolved", "thread/tokenUsage/updated":
	default:
		return nil, nil
	}
	var n notification
	if err := json.Unmarshal(msg.Params, &n); err != nil {
		return nil, fmt.Errorf("decode %s: %w", msg.Method, err)
	}
	// Global notifications (warnings, configWarning, account/rateLimits/updated) may omit threadId.
	if n.ThreadID != "" && n.ThreadID != r.thread {
		return nil, nil
	}
	if r.turn != "" && n.TurnID != "" && n.TurnID != r.turn {
		return nil, nil
	}
	switch msg.Method {
	case "turn/started":
		if r.turn == "" && n.Turn.ID != "" {
			r.turn = n.Turn.ID
		}
		return nil, nil
	case "turn/completed":
		if r.turn != "" && n.Turn.ID != r.turn {
			return nil, nil
		}
		for id, a := range r.pending {
			if a.answered {
				delete(r.pending, id)
				if err := r.sink.ApprovalResolved(id, "resolved"); err != nil {
					return nil, err
				}
				continue
			}
			if a.nonBlocking {
				// Preserve unanswered non-blocking questions on the timeline so the user
				// can still reply after turn/completed while keeping the warm server reusable.
				if len(a.questions) > 0 && string(a.questions) != "null" {
					raw, _ := json.Marshal(map[string]any{
						"itemId":     a.itemID,
						"delivery":   "async",
						"isBlocking": false,
						"questions":  a.questions,
					})
					evID := "async-ask-" + id
					if a.itemID != "" {
						evID = "async-ask-" + a.itemID
					}
					_ = r.sink.Update(agent.Update{
						ID:     evID,
						Kind:   "event",
						Title:  "async_user_input",
						Status: "completed",
						Text:   string(raw),
					})
				}
				delete(r.pending, id)
				if err := r.sink.ApprovalResolved(id, "resolved"); err != nil {
					return nil, err
				}
			}
		}
		if err := r.emitFinalUsage(); err != nil {
			return nil, err
		}
		out := completion(n.Turn)
		retryStatus := "failed"
		switch out.State {
		case domain.Completed:
			retryStatus = "completed"
		case domain.Interrupted:
			retryStatus = "cancelled"
		}
		if err := r.settleOpenRetries(retryStatus); err != nil {
			return nil, err
		}
		return &out, nil
	case "serverRequest/resolved":
		for id, a := range r.pending {
			if string(a.wireID) == string(n.RequestID) {
				delete(r.pending, id)
				return nil, r.sink.ApprovalResolved(id, "resolved")
			}
		}
	case "item/agentMessage/delta", "item/reasoning/summaryTextDelta", "item/reasoning/textDelta",
		"item/commandExecution/outputDelta", "item/fileChange/outputDelta", "item/plan/delta":
		if n.ItemID == "" || n.Delta == "" {
			return nil, nil
		}
		if err := r.settleOpenRetries("completed"); err != nil {
			return nil, err
		}
		u := agent.Update{ID: n.ItemID, Kind: "tool", Text: n.Delta, Append: true}
		now := time.Now()
		switch msg.Method {
		case "item/agentMessage/delta":
			u.Kind, u.Title, u.Status = "assistant", "Codex", "inProgress"
			if r.speed != nil {
				r.speed.RecordDelta(now, n.Delta)
			}
		case "item/reasoning/summaryTextDelta", "item/reasoning/textDelta":
			u.Kind, u.Title, u.Status = "reasoning", "Thinking", "inProgress"
			if r.speed != nil {
				r.speed.RecordDelta(now, n.Delta)
			}
		case "item/plan/delta":
			u.Kind, u.Title, u.Status = "plan", "Plan", "inProgress"
			if r.speed != nil {
				r.speed.RecordDelta(now, n.Delta)
			}
		}
		if err := r.sink.Update(u); err != nil {
			return nil, err
		}
		if (u.Kind == "assistant" || u.Kind == "reasoning" || u.Kind == "plan") && r.speed != nil && r.speed.ShouldEmit(now) {
			if err := r.emitUsage(now); err != nil {
				return nil, err
			}
		}
		return nil, nil
	case "item/reasoning/summaryPartAdded":
		if n.ItemID == "" || n.SummaryIndex <= 0 {
			return nil, nil
		}
		return nil, r.sink.Update(agent.Update{
			ID:     n.ItemID,
			Kind:   "reasoning",
			Title:  "Thinking",
			Text:   "\n\n",
			Status: "inProgress",
			Append: true,
		})
	case "turn/plan/updated":
		steps := make([]agent.PlanStep, 0, len(n.Plan))
		for _, st := range n.Plan {
			steps = append(steps, agent.PlanStep{Step: st.Step, Status: st.Status})
		}
		expl := ""
		if n.Explanation != nil {
			expl = *n.Explanation
		}
		if raw, status, ok := agent.FormatPlanPayload(steps, expl); ok {
			if err := r.settleOpenRetries("completed"); err != nil {
				return nil, err
			}
			return nil, r.sink.Update(agent.Update{
				ID:     "turn-plan",
				Kind:   "plan",
				Title:  "Plan",
				Text:   raw,
				Status: status,
			})
		}
		return nil, nil
	case "item/mcpToolCall/progress":
		if n.ItemID == "" || strings.TrimSpace(n.Message) == "" {
			return nil, nil
		}
		return nil, r.sink.Update(agent.Update{
			ID:     n.ItemID,
			Kind:   "tool",
			Text:   "\n" + strings.TrimSpace(n.Message),
			Status: "inProgress",
			Append: true,
		})
	case "item/commandExecution/terminalInteraction":
		if n.ItemID == "" || strings.TrimSpace(n.Stdin) == "" {
			return nil, nil
		}
		return nil, r.sink.Update(agent.Update{
			ID:     n.ItemID,
			Kind:   "tool",
			Text:   "\n> " + strings.TrimSpace(n.Stdin) + "\n",
			Status: "inProgress",
			Append: true,
		})
	case "item/fileChange/patchUpdated":
		if n.ItemID == "" || len(n.Changes) == 0 {
			return nil, nil
		}
		return nil, r.sink.Update(agent.Update{
			ID:     n.ItemID,
			Kind:   "tool",
			Title:  "File changes",
			Status: "inProgress",
			Text:   formatFileChanges(n.Changes),
		})
	case "thread/compacted":
		trigger := "auto"
		if r.compactOnly {
			trigger = "manual"
		}
		cid := "compact-" + domain.ID()[:8]
		if r.turn != "" {
			cid = "compact-" + r.turn
		}
		err := r.sink.Update(agent.Update{
			ID:     cid,
			Kind:   "event",
			Title:  "compact",
			Status: "completed",
			Text:   `{"trigger":"` + trigger + `"}`,
		})
		if err == nil && r.compactOnly && r.turn == "" {
			done := agent.Result(domain.Completed, "")
			return &done, nil
		}
		return nil, err
	case "model/rerouted":
		if n.FromModel == "" && n.ToModel == "" {
			return nil, nil
		}
		raw, _ := json.Marshal(map[string]any{
			"fromModel": n.FromModel,
			"toModel":   n.ToModel,
			"reason":    n.Reason,
		})
		return nil, r.sink.Update(agent.Update{
			ID:     "reroute-" + domain.ID()[:8],
			Kind:   "event",
			Title:  "reroute",
			Status: "completed",
			Text:   string(raw),
		})
	case "hook/started", "hook/completed":
		if n.Run == nil {
			return nil, nil
		}
		hid := strings.TrimSpace(n.Run.ID)
		if hid == "" {
			hid = domain.ID()[:8]
		}
		st := strings.TrimSpace(n.Run.Status)
		if st == "" {
			if msg.Method == "hook/started" {
				st = "inProgress"
			} else {
				st = "completed"
			}
		} else if strings.EqualFold(st, "running") {
			st = "inProgress"
		}
		var lines []string
		if s := strings.TrimSpace(n.Run.StatusMessage); s != "" {
			lines = append(lines, s)
		}
		for _, ent := range n.Run.Entries {
			if txt := strings.TrimSpace(ent.Text); txt != "" {
				lines = append(lines, txt)
			}
		}
		raw, _ := json.Marshal(map[string]any{
			"eventName":   n.Run.EventName,
			"handlerType": n.Run.HandlerType,
			"status":      n.Run.Status,
			"durationMs":  n.Run.DurationMs,
			"message":     strings.Join(lines, "\n"),
		})
		return nil, r.sink.Update(agent.Update{
			ID:     "hook-" + hid,
			Kind:   "event",
			Title:  "hook",
			Status: st,
			Text:   string(raw),
		})
	case "item/autoApprovalReview/started", "item/autoApprovalReview/completed":
		rid := strings.TrimSpace(n.ReviewID)
		if rid == "" {
			rid = strings.TrimSpace(n.TargetItemID)
		}
		if rid == "" {
			rid = domain.ID()[:8]
		}
		st := "inProgress"
		risk, rationale, rawStatus := "", "", ""
		if n.Review != nil {
			rawStatus = strings.TrimSpace(n.Review.Status)
			risk = strings.TrimSpace(n.Review.RiskLevel)
			rationale = strings.TrimSpace(n.Review.Rationale)
		}
		if msg.Method == "item/autoApprovalReview/completed" {
			switch strings.ToLower(rawStatus) {
			case "denied", "rejected", "blocked":
				st = "failed"
			default:
				st = "completed"
			}
		}
		raw, _ := json.Marshal(map[string]any{
			"targetItemId": n.TargetItemID,
			"status":       rawStatus,
			"riskLevel":    risk,
			"rationale":    rationale,
		})
		return nil, r.sink.Update(agent.Update{
			ID:     "guardian-" + rid,
			Kind:   "event",
			Title:  "guardian",
			Status: st,
			Text:   string(raw),
		})
	case "error":
		if n.Error == nil || strings.TrimSpace(n.Error.Message) == "" {
			return nil, nil
		}
		title := "error"
		status := "failed"
		if n.WillRetry {
			title = "retry"
			status = "warning"
		}
		raw, _ := json.Marshal(map[string]any{
			"message":   strings.TrimSpace(n.Error.Message),
			"willRetry": n.WillRetry,
			"code":      strings.Trim(strings.TrimSpace(string(n.Error.CodexErrorInfo)), `"`),
		})
		u := agent.Update{
			ID:     "err-" + domain.ID()[:8],
			Kind:   "diagnostic",
			Title:  title,
			Status: status,
			Text:   string(raw),
		}
		if n.WillRetry {
			if err := r.settleOpenRetries("failed"); err != nil {
				return nil, err
			}
			r.openRetries = append(r.openRetries, u)
		} else {
			if err := r.settleOpenRetries("failed"); err != nil {
				return nil, err
			}
		}
		err := r.sink.Update(u)
		if err == nil && r.compactOnly && r.turn == "" && !n.WillRetry {
			failed := agent.Result(domain.Failed, strings.TrimSpace(n.Error.Message))
			return &failed, nil
		}
		return nil, err
	case "warning", "guardianWarning", "configWarning", "windows/worldWritableWarning":
		body := strings.TrimSpace(n.Message)
		if body == "" {
			body = strings.TrimSpace(n.Summary)
			if det := strings.TrimSpace(n.Details); det != "" {
				body = strings.TrimSpace(body + "\n" + det)
			}
		}
		if body == "" && len(n.SamplePaths) > 0 {
			body = "World-writable paths detected: " + strings.Join(n.SamplePaths, ", ")
		}
		if body == "" {
			return nil, nil
		}
		raw, _ := json.Marshal(map[string]any{
			"source":  msg.Method,
			"message": body,
			"path":    n.Path,
		})
		return nil, r.sink.Update(agent.Update{
			ID:     "warn-" + domain.ID()[:8],
			Kind:   "diagnostic",
			Title:  "warning",
			Status: "warning",
			Text:   string(raw),
		})
	case "account/rateLimits/updated":
		if quota, _ := parseCodexRateLimits(msg.Params); quota != nil {
			if qr, ok := r.sink.(agent.QuotaReporter); ok {
				qr.ReportQuota(*quota)
			}
		}
		if n.RateLimits == nil {
			return nil, nil
		}
		used := 0.0
		var resetsAt int64
		if n.RateLimits.Primary != nil && n.RateLimits.Primary.UsedPercent > used {
			used = n.RateLimits.Primary.UsedPercent
			if n.RateLimits.Primary.ResetsAt != nil {
				resetsAt = *n.RateLimits.Primary.ResetsAt
			}
		}
		if n.RateLimits.Secondary != nil && n.RateLimits.Secondary.UsedPercent > used {
			used = n.RateLimits.Secondary.UsedPercent
			if n.RateLimits.Secondary.ResetsAt != nil {
				resetsAt = *n.RateLimits.Secondary.ResetsAt
			}
		}
		depleted := n.RateLimits.Credits != nil && !n.RateLimits.Credits.Unlimited && !n.RateLimits.Credits.HasCredits
		if used < 80 && !depleted {
			return nil, nil
		}
		status := "warning"
		if used >= 100 || depleted {
			status = "failed"
		}
		raw, _ := json.Marshal(map[string]any{
			"limitName":   n.RateLimits.LimitName,
			"usedPercent": int(math.Round(used)),
			"resetsAt":    resetsAt,
			"depleted":    depleted,
		})
		return nil, r.sink.Update(agent.Update{
			ID:     "ratelimit",
			Kind:   "event",
			Title:  "ratelimit",
			Status: status,
			Text:   string(raw),
		})
	case "item/started", "item/completed":
		done := msg.Method == "item/completed"
		if n.Item.Type == "subAgentActivity" {
			if r.speed != nil {
				switch strings.ToLower(strings.TrimSpace(n.Item.Kind)) {
				case "started", "interacted":
					r.speed.PauseGeneration(time.Now())
				case "completed", "interrupted":
					r.speed.ResumeGeneration(time.Now())
				}
			}
			if u := r.subAgentUpdate(ctx, n.Item, done); u.Kind != "" {
				if err := r.settleOpenRetries("completed"); err != nil {
					return nil, err
				}
				return nil, r.sink.Update(u)
			}
			return nil, nil
		}
		if isToolItemType(n.Item.Type) && r.speed != nil {
			if done {
				r.speed.ResumeGeneration(time.Now())
			} else {
				r.speed.PauseGeneration(time.Now())
			}
		}
		if n.Item.Type == "agentMessage" && len(n.Item.Questions) > 0 {
			if strings.TrimSpace(n.Item.Text) != "" {
				if u := itemUpdate(n.Item, done); u.Kind != "" {
					if err := r.sink.Update(u); err != nil {
						return nil, err
					}
				}
			}
			if err := r.emitAsyncAgentQuestions(n.Item, done); err != nil {
				return nil, err
			}
			return nil, nil
		}
		if u := itemUpdate(n.Item, done); u.Kind != "" {
			if err := r.settleOpenRetries("completed"); err != nil {
				return nil, err
			}
			return nil, r.sink.Update(u)
		}
	case "thread/tokenUsage/updated":
		last := n.TokenUsage.Last.toMetrics()
		tot := n.TokenUsage.Total.toMetrics()
		if last.TotalTokens > 0 {
			last.ContextTokens = last.TotalTokens
		} else if sum := last.InputTokens + last.CacheReadTokens + last.CacheWriteTokens + last.OutputTokens; sum > 0 {
			last.ContextTokens = sum
		}
		if n.TokenUsage.ModelContextWindow != nil && *n.TokenUsage.ModelContextWindow > 0 {
			last.ContextWindow = *n.TokenUsage.ModelContextWindow
			tot.ContextWindow = *n.TokenUsage.ModelContextWindow
		}
		if last.TotalTokens > 0 || last.OutputTokens > 0 || last.InputTokens > 0 || last.CacheReadTokens > 0 ||
			tot.TotalTokens > 0 || tot.OutputTokens > 0 || tot.InputTokens > 0 || tot.CacheReadTokens > 0 {
			now := time.Now()
			r.speed.RecordExactUsageSample(now, last, tot)
			return nil, r.emitUsage(now)
		}
	}
	return nil, nil
}

func (r *run) settleOpenRetries(status string) error {
	if len(r.openRetries) == 0 {
		return nil
	}
	open := r.openRetries
	r.openRetries = nil
	for _, u := range open {
		u.Status = status
		if err := r.sink.Update(u); err != nil {
			return err
		}
	}
	return nil
}

func decodeReasoningContent(raw json.RawMessage) []string {
	trimmed := strings.TrimSpace(string(raw))
	if trimmed == "" || trimmed == "null" {
		return nil
	}
	var strs []string
	if json.Unmarshal(raw, &strs) == nil {
		out := make([]string, 0, len(strs))
		for _, s := range strs {
			if strings.TrimSpace(s) != "" {
				out = append(out, s)
			}
		}
		return out
	}
	var single string
	if json.Unmarshal(raw, &single) == nil && strings.TrimSpace(single) != "" {
		return []string{single}
	}
	var items []struct {
		Text string `json:"text"`
	}
	if json.Unmarshal(raw, &items) == nil {
		out := make([]string, 0, len(items))
		for _, it := range items {
			if strings.TrimSpace(it.Text) != "" {
				out = append(out, it.Text)
			}
		}
		return out
	}
	return nil
}

func decodeFunctionCallOutput(raw json.RawMessage) string {
	trimmed := strings.TrimSpace(string(raw))
	if trimmed == "" || trimmed == "null" {
		return ""
	}
	var s string
	if json.Unmarshal(raw, &s) == nil {
		return s
	}
	return trimmed
}

func isToolItemType(t string) bool {
	switch t {
	case "commandExecution", "fileChange", "mcpToolCall", "webSearch", "dynamicToolCall",
		"collabAgentToolCall", "imageView", "imageGeneration", "sleep", "functionCallOutput":
		return true
	default:
		return false
	}
}

func (r *run) emitUsage(now time.Time) error {
	m := r.speed.Snapshot(now)
	if m.OutputTokens == 0 && m.TotalTokens == 0 {
		return nil
	}
	r.speed.MarkEmitted(now, m)
	return r.sink.Update(agent.Update{
		ID:    "usage",
		Kind:  "usage",
		Title: "Token usage",
		Text:  domain.MarshalUsage(m),
	})
}

func (r *run) emitFinalUsage() error {
	return r.emitUsage(time.Now())
}

func completion(t turn) agent.Outcome {
	switch t.Status {
	case "completed":
		return agent.Result(domain.Completed, "")
	case "interrupted":
		return agent.Result(domain.Interrupted, "Codex confirmed interruption.")
	case "failed":
		detail := "Codex reported a failed turn."
		if t.Error != nil && t.Error.Message != "" {
			detail = t.Error.Message
		}
		return agent.Result(domain.Failed, detail)
	default:
		return agent.Result(domain.Failed, "Unknown Codex turn status: "+t.Status)
	}
}

func itemUpdate(it item, done bool) agent.Update {
	if it.ID == "" {
		return agent.Update{}
	}
	u := agent.Update{ID: it.ID, Kind: "tool", Status: it.Status}
	if done && u.Status == "" {
		u.Status = "completed"
	} else if !done && u.Status == "" {
		u.Status = "inProgress"
	}
	switch it.Type {
	case "agentMessage":
		u.Kind, u.Title, u.Text = "assistant", "Codex", it.Text
	case "reasoning":
		u.Kind, u.Title = "reasoning", "Thinking"
		if len(it.Summary) > 0 {
			u.Text = strings.Join(it.Summary, "\n\n")
		} else if parts := decodeReasoningContent(it.Content); len(parts) > 0 {
			u.Text = strings.Join(parts, "\n\n")
		} else if it.Text != "" {
			u.Text = it.Text
		}
	case "commandExecution":
		u.Title = "Shell · " + it.Command
		u.Text = it.AggregatedOutput
		if done && u.Text != "" {
			u.Text = platform.RepairMojibake(u.Text)
		}
		if it.ExitCode != nil {
			code := *it.ExitCode
			u.ExitCode = &code
			u.Status = fmt.Sprintf("%s (%d)", u.Status, code)
		}
	case "fileChange":
		u.Title = "File changes"
		u.Text = formatFileChanges(it.Changes)
	case "collabAgentToolCall":
		tool := strings.TrimSpace(it.Tool)
		if tool == "" {
			tool = "spawnAgent"
		}
		u.Title = "collab:" + tool
		payload := map[string]any{
			"provider": "codex",
			"tool":     tool,
		}
		if it.Prompt != nil && strings.TrimSpace(*it.Prompt) != "" {
			payload["prompt"] = strings.TrimSpace(*it.Prompt)
		}
		if it.Model != nil && strings.TrimSpace(*it.Model) != "" {
			payload["model"] = strings.TrimSpace(*it.Model)
		}
		if it.ReasoningEffort != nil && strings.TrimSpace(*it.ReasoningEffort) != "" {
			payload["reasoningEffort"] = strings.TrimSpace(*it.ReasoningEffort)
		}
		if it.SenderThreadID != "" {
			payload["senderThreadId"] = it.SenderThreadID
		}
		if len(it.ReceiverThreadIDs) > 0 {
			payload["receiverThreadIds"] = it.ReceiverThreadIDs
		}
		if len(it.AgentsStates) > 0 {
			payload["agentsStates"] = it.AgentsStates
		}
		if raw, err := json.Marshal(payload); err == nil {
			u.Text = string(raw)
		}
	case "mcpToolCall":
		u.Title = it.Server + " / " + it.Tool
		u.Text = joinRawToolParts(it.Arguments, it.Result, it.Error)
	case "plan":
		u.Kind, u.Title, u.Text = "plan", "Plan", it.Text
	case "webSearch":
		u.Title = "Web search · " + it.Query
		u.Text = joinRawToolParts(it.Action, it.Results)
	case "imageView":
		u.Title = "Image · " + it.Path
		if raw, err := json.Marshal(map[string]string{"path": it.Path}); err == nil {
			u.Text = string(raw)
		}
	case "imageGeneration":
		u.Title = "Image generation"
		payload := map[string]any{}
		if it.RevisedPrompt != "" {
			payload["prompt"] = it.RevisedPrompt
		}
		if it.SavedPath != "" {
			payload["path"] = it.SavedPath
		}
		if len(it.Failure) > 0 && string(it.Failure) != "null" {
			payload["error"] = json.RawMessage(it.Failure)
			if u.Status == "completed" {
				u.Status = "failed"
			}
		}
		if raw, err := json.Marshal(payload); err == nil && len(payload) > 0 {
			u.Text = string(raw)
		}
	case "sleep":
		u.Title = "Sleep"
		if it.DurationMs != nil && *it.DurationMs > 0 {
			u.Text = fmt.Sprintf("%dms", *it.DurationMs)
		}
	case "functionCallOutput":
		name := strings.TrimSpace(it.Name)
		if it.Namespace != "" && name != "" {
			name = it.Namespace + " / " + name
		}
		if name == "" {
			name = "Tool output"
		}
		u.Title = name
		u.Text = decodeFunctionCallOutput(it.Output)
	case "enteredReviewMode", "exitedReviewMode":
		u.Kind = "event"
		u.Title = "review_mode"
		mode := "entered"
		if it.Type == "exitedReviewMode" {
			mode = "exited"
		}
		raw, _ := json.Marshal(map[string]string{"mode": mode, "review": strings.TrimSpace(it.Review)})
		u.Text = string(raw)
	case "contextCompaction":
		u.Kind = "event"
		u.Title = "compact"
		u.Text = `{"trigger":"auto"}`
	case "dynamicToolCall":
		u.Title = it.Tool
		if it.Success != nil && !*it.Success && u.Status == "completed" {
			u.Status = "failed"
		}
		u.Text = joinRawToolParts(it.Arguments, it.ContentItems, it.Error)
	default:
		return agent.Update{}
	}
	u.Title = agent.SafeText(u.Title, 600)
	return u
}

func formatFileChanges(changes []fileUpdateChange) string {
	names := make([]string, 0, len(changes))
	for _, change := range changes {
		diff := strings.TrimRight(change.Diff, "\r\n")
		if diff == "" {
			if change.Path != "" {
				names = append(names, change.Path)
			}
		} else if change.Path == "" {
			names = append(names, diff)
		} else {
			names = append(names, change.Path+"\n"+diff)
		}
	}
	return strings.Join(names, "\n\n")
}

func joinRawToolParts(parts ...json.RawMessage) string {
	var out []string
	for _, raw := range parts {
		s := strings.TrimSpace(string(raw))
		if s == "" || s == "null" {
			continue
		}
		out = append(out, s)
	}
	return strings.Join(out, "\n")
}

func leafAgentRole(agentPath string) string {
	p := strings.TrimSpace(agentPath)
	p = strings.TrimPrefix(p, "/root/")
	p = strings.TrimPrefix(p, "/")
	return strings.TrimSpace(p)
}

func (r *run) subAgentUpdate(ctx context.Context, it item, done bool) agent.Update {
	threadID := strings.TrimSpace(it.AgentThreadID)
	key := threadID
	entryID := ""
	if threadID != "" {
		entryID = "subagent-" + threadID
	} else {
		key = strings.TrimSpace(it.ID)
		entryID = key
	}
	if key == "" {
		return agent.Update{}
	}
	if r.subagents == nil {
		r.subagents = make(map[string]*subAgentState)
	}
	st, ok := r.subagents[key]
	if !ok {
		st = &subAgentState{AgentThreadID: threadID}
		r.subagents[key] = st
	}
	if threadID != "" {
		st.AgentThreadID = threadID
	}
	if p := strings.TrimSpace(it.AgentPath); p != "" {
		st.AgentPath = p
	}
	if k := strings.TrimSpace(it.Kind); k != "" {
		st.Kind = k
	}
	if it.Model != nil && strings.TrimSpace(*it.Model) != "" {
		st.Model = strings.TrimSpace(*it.Model)
	}
	if it.ReasoningEffort != nil && strings.TrimSpace(*it.ReasoningEffort) != "" {
		st.ReasoningEffort = strings.TrimSpace(*it.ReasoningEffort)
	}

	status := "inProgress"
	switch strings.ToLower(st.Kind) {
	case "started", "interacted", "":
		status = "inProgress"
	case "interrupted":
		status = "interrupted"
	case "completed":
		status = "completed"
	default:
		if done {
			status = "completed"
		}
	}

	if done && (status == "completed" || status == "interrupted") && r.rpc != nil && st.AgentThreadID != "" {
		r.hydrateSubAgent(ctx, st)
		if st.Failed && status == "completed" {
			status = "failed"
		}
	}

	payload := map[string]any{
		"provider": "codex",
		"tool":     "subAgent",
	}
	if st.Kind != "" {
		payload["kind"] = st.Kind
	}
	if st.AgentThreadID != "" {
		payload["agentThreadId"] = st.AgentThreadID
	}
	if st.AgentPath != "" {
		payload["agentPath"] = st.AgentPath
		if role := leafAgentRole(st.AgentPath); role != "" {
			payload["role"] = role
		}
	}
	if st.Nickname != "" {
		payload["nickname"] = st.Nickname
	}
	if st.AgentRole != "" {
		payload["agentType"] = st.AgentRole
	}
	if st.Model != "" {
		payload["model"] = st.Model
	}
	if st.ReasoningEffort != "" {
		payload["reasoningEffort"] = st.ReasoningEffort
	}
	if st.Prompt != "" {
		payload["prompt"] = st.Prompt
	}
	if st.Output != "" {
		payload["output"] = st.Output
	}
	if len(st.Steps) > 0 {
		payload["_steps"] = st.Steps
	}
	if st.StepCount > 0 {
		payload["_stepCount"] = st.StepCount
	}

	text := ""
	if raw, err := json.Marshal(payload); err == nil {
		text = string(raw)
	}
	return agent.Update{
		ID:     entryID,
		Kind:   "tool",
		Title:  "collab:subAgent",
		Status: status,
		Text:   text,
	}
}

func (r *run) hydrateSubAgent(ctx context.Context, st *subAgentState) {
	if ctx == nil {
		ctx = context.Background()
	}
	readCtx, cancel := context.WithTimeout(ctx, 1500*time.Millisecond)
	defer cancel()

	var resp struct {
		Thread struct {
			Model           string          `json:"model"`
			ReasoningEffort string          `json:"reasoningEffort"`
			Preview         string          `json:"preview"`
			AgentNickname   string          `json:"agentNickname"`
			AgentRole       string          `json:"agentRole"`
			Source          json.RawMessage `json:"source"`
			Turns           []struct {
				Status string `json:"status"`
				Error  *struct {
					Message string `json:"message"`
				} `json:"error"`
				Items []struct {
					Type    string `json:"type"`
					Text    string `json:"text"`
					Command string `json:"command"`
					Tool    string `json:"tool"`
					Server  string `json:"server"`
					Query   string `json:"query"`
					Status  string `json:"status"`
					Changes []struct {
						Path string `json:"path"`
					} `json:"changes"`
					Content json.RawMessage `json:"content"`
				} `json:"items"`
			} `json:"turns"`
		} `json:"thread"`
	}
	if err := r.call(readCtx, "thread/read", map[string]any{
		"threadId":     st.AgentThreadID,
		"includeTurns": true,
	}, &resp); err != nil {
		return
	}

	th := resp.Thread
	if st.Model == "" && strings.TrimSpace(th.Model) != "" {
		st.Model = strings.TrimSpace(th.Model)
	}
	if st.ReasoningEffort == "" && strings.TrimSpace(th.ReasoningEffort) != "" {
		st.ReasoningEffort = strings.TrimSpace(th.ReasoningEffort)
	}
	if nick := strings.TrimSpace(th.AgentNickname); nick != "" {
		st.Nickname = nick
	}
	if role := strings.TrimSpace(th.AgentRole); role != "" {
		st.AgentRole = role
	}
	if len(th.Source) > 0 && th.Source[0] == '{' {
		var src struct {
			SubAgent *struct {
				ThreadSpawn *struct {
					AgentPath     string `json:"agent_path"`
					AgentNickname string `json:"agent_nickname"`
					AgentRole     string `json:"agent_role"`
				} `json:"thread_spawn"`
			} `json:"subAgent"`
		}
		if json.Unmarshal(th.Source, &src) == nil && src.SubAgent != nil && src.SubAgent.ThreadSpawn != nil {
			sp := src.SubAgent.ThreadSpawn
			if st.AgentPath == "" && strings.TrimSpace(sp.AgentPath) != "" {
				st.AgentPath = strings.TrimSpace(sp.AgentPath)
			}
			if st.Nickname == "" && strings.TrimSpace(sp.AgentNickname) != "" {
				st.Nickname = strings.TrimSpace(sp.AgentNickname)
			}
			if st.AgentRole == "" && strings.TrimSpace(sp.AgentRole) != "" {
				st.AgentRole = strings.TrimSpace(sp.AgentRole)
			}
		}
	}

	var steps []subAgentStep
	totalSteps := 0
	lastOutput := ""
	firstPrompt := ""
	failed := false
	lastErr := ""

	for _, t := range th.Turns {
		if strings.EqualFold(t.Status, "failed") {
			failed = true
			if t.Error != nil && strings.TrimSpace(t.Error.Message) != "" {
				lastErr = strings.TrimSpace(t.Error.Message)
			}
		} else if strings.EqualFold(t.Status, "completed") {
			failed = false
		}
		for _, it := range t.Items {
			switch it.Type {
			case "userMessage":
				if firstPrompt == "" {
					if txt := strings.TrimSpace(it.Text); txt != "" {
						firstPrompt = txt
					} else if parts := decodeReasoningContent(it.Content); len(parts) > 0 {
						firstPrompt = strings.Join(parts, "\n")
					}
				}
			case "agentMessage":
				if txt := strings.TrimSpace(it.Text); txt != "" {
					lastOutput = txt
				}
			case "commandExecution":
				totalSteps++
				if len(steps) < 24 {
					steps = append(steps, subAgentStep{
						Tool:   "shell",
						Target: agent.SafeText(strings.TrimSpace(it.Command), 140),
						Status: it.Status,
					})
				}
			case "fileChange":
				totalSteps++
				if len(steps) < 24 {
					target := ""
					if len(it.Changes) > 0 {
						target = it.Changes[0].Path
					}
					steps = append(steps, subAgentStep{
						Tool:   "edit",
						Target: target,
						Status: it.Status,
					})
				}
			case "webSearch":
				totalSteps++
				if len(steps) < 24 {
					steps = append(steps, subAgentStep{
						Tool:   "web_search",
						Target: agent.SafeText(strings.TrimSpace(it.Query), 120),
						Status: it.Status,
					})
				}
			case "mcpToolCall", "dynamicToolCall":
				totalSteps++
				if len(steps) < 24 {
					name := strings.TrimSpace(it.Tool)
					if it.Server != "" && name != "" {
						name = it.Server + " / " + name
					}
					if name == "" {
						name = it.Type
					}
					steps = append(steps, subAgentStep{
						Tool:   name,
						Status: it.Status,
					})
				}
			}
		}
	}

	if firstPrompt == "" && strings.TrimSpace(th.Preview) != "" {
		firstPrompt = strings.TrimSpace(th.Preview)
	}
	if firstPrompt != "" {
		st.Prompt = agent.SafeText(firstPrompt, 2000)
	}
	if lastOutput != "" {
		st.Output = agent.SafeText(lastOutput, 8000)
	} else if failed && lastErr != "" {
		st.Output = agent.SafeText(lastErr, 2000)
	}
	st.Failed = failed
	st.Steps = steps
	st.StepCount = totalSteps
}

func (r *run) respondApproval(p pendingApproval, decision string) error {
	switch p.method {
	case "item/tool/requestUserInput":
		answers := map[string]any{}
		if strings.HasPrefix(decision, "answer:") {
			raw := strings.TrimPrefix(decision, "answer:")
			var parsed map[string][]string
			if err := json.Unmarshal([]byte(raw), &parsed); err == nil {
				for qid, vals := range parsed {
					if vals == nil {
						vals = []string{}
					}
					answers[qid] = map[string]any{"answers": vals}
				}
			}
		}
		return r.respond(p.wireID, map[string]any{"answers": answers})

	case "item/permissions/requestApproval":
		if decision == "accept" || decision == "acceptForSession" {
			scope := "turn"
			if decision == "acceptForSession" {
				scope = "session"
			}
			var granted any = map[string]any{}
			if len(p.permissions) > 0 && string(p.permissions) != "null" {
				granted = json.RawMessage(p.permissions)
			}
			return r.respond(p.wireID, map[string]any{
				"permissions": granted,
				"scope":       scope,
			})
		}
		return r.respond(p.wireID, map[string]any{
			"permissions": map[string]any{},
			"scope":       "turn",
		})

	default:
		if decision == "acceptForSession" && !p.canAcceptSession {
			if p.canAccept {
				decision = "accept"
			} else {
				decision = "decline"
			}
		} else if decision == "accept" && !p.canAccept {
			decision = "decline"
		}
		return r.answer(p.wireID, decision)
	}
}

func (r *run) approval(msg envelope) error {
	switch msg.Method {
	case "item/commandExecution/requestApproval", "item/fileChange/requestApproval":
		var p struct {
			ThreadID, TurnID, ItemID, Reason, Command, Cwd, GrantRoot string
			AvailableDecisions                                        []json.RawMessage
			NetworkApprovalContext                                    *struct{ Host, Protocol string }
		}
		if err := json.Unmarshal(msg.Params, &p); err != nil {
			return r.reject(msg.ID)
		}
		if r.cancelling || p.ThreadID != r.thread || p.TurnID != r.turn || p.ItemID == "" || len(r.pending) >= 8 {
			return r.answer(msg.ID, "decline")
		}
		summary := strings.TrimSpace(strings.Join([]string{p.Command, p.Cwd, p.GrantRoot, p.Reason}, "\n"))
		if p.NetworkApprovalContext != nil {
			summary = p.NetworkApprovalContext.Host + " (" + p.NetworkApprovalContext.Protocol + ")\n" + p.Reason
		}
		if summary == "" {
			summary = "Inspect the corresponding tool item before deciding."
		}
		canAccept := len(p.AvailableDecisions) == 0
		canAcceptSession := len(p.AvailableDecisions) == 0
		for _, d := range p.AvailableDecisions {
			switch string(d) {
			case `"accept"`:
				canAccept = true
			case `"acceptForSession"`:
				canAcceptSession = true
			}
		}
		if !canAccept && !canAcceptSession {
			return r.answer(msg.ID, "decline")
		}
		for _, a := range r.pending {
			if string(a.wireID) == string(msg.ID) {
				return nil
			}
		}
		a := agent.ApprovalRequest{
			ID: domain.ID(), ItemID: p.ItemID, Method: msg.Method,
			Summary: agent.SafeText(summary, 3000), Digest: domain.Digest(msg.Params), ExpiresAt: time.Now().UTC().Add(2 * time.Minute),
		}
		if err := r.sink.Approval(a); err != nil {
			return r.answer(msg.ID, "decline")
		}
		r.pending[a.ID] = pendingApproval{
			wireID: msg.ID, method: msg.Method, expires: a.ExpiresAt,
			canAccept: canAccept, canAcceptSession: canAcceptSession,
		}
		return nil

	case "item/permissions/requestApproval":
		var p struct {
			ThreadID    string          `json:"threadId"`
			TurnID      string          `json:"turnId"`
			ItemID      string          `json:"itemId"`
			Reason      string          `json:"reason"`
			Cwd         string          `json:"cwd"`
			Permissions json.RawMessage `json:"permissions"`
		}
		if err := json.Unmarshal(msg.Params, &p); err != nil {
			return r.reject(msg.ID)
		}
		if r.cancelling || p.ThreadID != r.thread || (p.TurnID != "" && p.TurnID != r.turn) || len(r.pending) >= 8 {
			return r.respond(msg.ID, map[string]any{"permissions": map[string]any{}, "scope": "turn"})
		}
		for _, a := range r.pending {
			if string(a.wireID) == string(msg.ID) {
				return nil
			}
		}
		payload, _ := json.Marshal(map[string]any{
			"reason":      strings.TrimSpace(p.Reason),
			"cwd":         strings.TrimSpace(p.Cwd),
			"permissions": p.Permissions,
		})
		a := agent.ApprovalRequest{
			ID: domain.ID(), ItemID: p.ItemID, Method: msg.Method,
			Summary: agent.SafeText(string(payload), 4000), Digest: domain.Digest(msg.Params), ExpiresAt: time.Now().UTC().Add(2 * time.Minute),
		}
		if err := r.sink.Approval(a); err != nil {
			return r.respond(msg.ID, map[string]any{"permissions": map[string]any{}, "scope": "turn"})
		}
		r.pending[a.ID] = pendingApproval{
			wireID: msg.ID, method: msg.Method, expires: a.ExpiresAt,
			canAccept: true, canAcceptSession: true, permissions: p.Permissions,
		}
		return nil

	case "item/tool/requestUserInput":
		var p struct {
			ThreadID         string          `json:"threadId"`
			TurnID           string          `json:"turnId"`
			ItemID           string          `json:"itemId"`
			Questions        json.RawMessage `json:"questions"`
			IsBlocking       *bool           `json:"isBlocking,omitempty"`
			AutoResolutionMs *uint64         `json:"autoResolutionMs,omitempty"`
		}
		if err := json.Unmarshal(msg.Params, &p); err != nil {
			return r.reject(msg.ID)
		}
		if r.cancelling || p.ThreadID != r.thread || (p.TurnID != "" && p.TurnID != r.turn) || len(r.pending) >= 8 {
			return r.respond(msg.ID, map[string]any{"answers": map[string]any{}})
		}
		for _, a := range r.pending {
			if string(a.wireID) == string(msg.ID) {
				return nil
			}
		}
		isBlocking := p.IsBlocking == nil || *p.IsBlocking
		payloadMap := map[string]any{
			"questions":  p.Questions,
			"isBlocking": isBlocking,
		}
		ttl := 5 * time.Minute
		if !isBlocking {
			ttl = 15 * time.Minute
		}
		if p.AutoResolutionMs != nil && *p.AutoResolutionMs > 0 {
			payloadMap["autoResolutionMs"] = *p.AutoResolutionMs
			autoDur := time.Duration(*p.AutoResolutionMs) * time.Millisecond
			if autoDur < 5*time.Second {
				autoDur = 5 * time.Second
			} else if autoDur > 30*time.Minute {
				autoDur = 30 * time.Minute
			}
			ttl = autoDur
		}
		payload, _ := json.Marshal(payloadMap)
		a := agent.ApprovalRequest{
			ID: domain.ID(), ItemID: p.ItemID, Method: msg.Method,
			Summary: agent.SafeText(string(payload), 8000), Digest: domain.Digest(msg.Params), ExpiresAt: time.Now().UTC().Add(ttl),
		}
		if err := r.sink.Approval(a); err != nil {
			return r.respond(msg.ID, map[string]any{"answers": map[string]any{}})
		}
		r.pending[a.ID] = pendingApproval{
			wireID: msg.ID, method: msg.Method, itemID: p.ItemID, expires: a.ExpiresAt,
			canAccept: true, nonBlocking: !isBlocking, questions: p.Questions,
		}
		return nil

	default:
		return r.reject(msg.ID)
	}
}

func (r *run) emitAsyncAgentQuestions(it item, done bool) error {
	questions := make([]map[string]any, 0, len(it.Questions))
	for qi, q := range it.Questions {
		title := strings.TrimSpace(q.Title)
		if title == "" {
			continue
		}
		opts := make([]map[string]string, 0, len(q.Options))
		for _, opt := range q.Options {
			if lbl := strings.TrimSpace(opt); lbl != "" {
				opts = append(opts, map[string]string{"label": lbl})
			}
		}
		questions = append(questions, map[string]any{
			"id":       fmt.Sprintf("q%d", qi+1),
			"question": title,
			"isOther":  true,
			"options":  opts,
		})
	}
	if len(questions) == 0 {
		return nil
	}
	delivery := strings.TrimSpace(it.Delivery)
	if delivery == "" {
		delivery = "async"
	}
	status := "inProgress"
	if done {
		status = "completed"
	}
	raw, err := json.Marshal(map[string]any{
		"itemId":     it.ID,
		"delivery":   delivery,
		"isBlocking": false,
		"text":       strings.TrimSpace(it.Text),
		"questions":  questions,
	})
	if err != nil {
		return err
	}
	evID := "async-ask-" + it.ID
	if it.ID == "" {
		evID = "async-ask-" + domain.ID()[:8]
	}
	return r.sink.Update(agent.Update{
		ID:     evID,
		Kind:   "event",
		Title:  "async_user_input",
		Status: status,
		Text:   string(raw),
	})
}
