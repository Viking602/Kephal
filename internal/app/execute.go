package app

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	agent "kephal/internal/runtime"
	"kephal/internal/runtime/agy"
	"kephal/internal/store"
	"kephal/internal/workspace"
)

var defaultAutoRetryBackoffs = []time.Duration{
	2 * time.Second,
	5 * time.Second,
	10 * time.Second,
}

var defaultSilentRetryBackoffs = []time.Duration{
	2 * time.Second,
	4 * time.Second,
}

const autoRetryContinuePrompt = "The previous response was interrupted by a transient network or server error before finishing. Continue directly from where you left off without repeating already-completed work."

func buildMidTurnRetryPrompt(r domain.Run, entries []domain.Entry) (string, bool) {
	var steps []string
	for _, e := range entries {
		if e.RunID != r.ID {
			continue
		}
		if e.Kind != "tool" && e.Kind != "assistant" {
			continue
		}
		summary := strings.TrimSpace(e.Text)
		if e.Kind == "assistant" && summary == "" {
			continue
		}
		if idx := strings.IndexByte(summary, '\n'); idx >= 0 {
			summary = strings.TrimSpace(summary[:idx])
		}
		if runes := []rune(summary); len(runes) > 160 {
			summary = string(runes[:160]) + "…"
		}
		title := strings.TrimSpace(e.Title)
		if title == "" {
			title = e.Kind
		}
		line := fmt.Sprintf("- [%s/%s] %s", e.Kind, strings.TrimSpace(e.Status), title)
		if summary != "" {
			line += ": " + summary
		}
		steps = append(steps, line)
	}
	if len(steps) == 0 {
		return "", false
	}
	if len(steps) > 16 {
		steps = steps[len(steps)-16:]
	}
	var b strings.Builder
	b.WriteString("A transient network or server error interrupted the previous attempt before a session ID was bound.\n")
	if orig := strings.TrimSpace(r.Input); orig != "" {
		b.WriteString("\nOriginal request:\n")
		b.WriteString(orig)
		b.WriteString("\n")
	}
	b.WriteString("\nSteps already executed in the previous attempt:\n")
	for _, st := range steps {
		b.WriteString(st)
		b.WriteByte('\n')
	}
	b.WriteString("\n")
	b.WriteString(autoRetryContinuePrompt)
	b.WriteString(" Inspect the current workspace state first and do NOT repeat already-completed edits or commands.")
	return b.String(), true
}

func (a *App) autoRetryBackoffs() []time.Duration {
	if a != nil && a.retryBackoffs != nil {
		return a.retryBackoffs
	}
	return defaultAutoRetryBackoffs
}

func (a *App) silentRetryBackoffs() []time.Duration {
	if a != nil && a.silentRetryDelays != nil {
		return a.silentRetryDelays
	}
	return defaultSilentRetryBackoffs
}

func isSingletonEntryID(id string) bool {
	switch id {
	case "usage", "turn-changes", "plan", "agy-plan", "codex-plan", "claude-plan", "pi-plan", "dim-plan":
		return true
	default:
		return false
	}
}

type streamSink struct {
	ctx              context.Context
	db               *store.Store
	r                domain.Run
	source           string
	onQuota          func(agent.QuotaInfo)
	onProgress       func(agent.Update)
	onApproval       func(agent.ApprovalRequest) bool
	mu               sync.Mutex
	flushOnce        sync.Once
	flushGate        chan struct{}
	batch            []store.Update
	err              error
	lastFlushErr     error
	boundSessionID   string
	madeProgress     bool
	hadActionOrReply bool
	progressUpdates  int
	attemptPrefix    string
}

func (s *streamSink) ReportQuota(q agent.QuotaInfo) {
	if s.onQuota != nil {
		s.onQuota(q)
	}
}

func (s *streamSink) Bound(id, model string) error {
	if strings.TrimSpace(id) != "" {
		s.mu.Lock()
		s.boundSessionID = strings.TrimSpace(id)
		s.mu.Unlock()
	}
	ctx, cancel := context.WithTimeout(s.ctx, 3*time.Second)
	defer cancel()
	return s.db.Bind(ctx, s.r, id, model)
}

func (s *streamSink) Started(id string) error {
	ctx, cancel := context.WithTimeout(s.ctx, 3*time.Second)
	defer cancel()
	return s.db.Started(ctx, s.r, id, s.source)
}

func (s *streamSink) setAttemptPrefix(prefix string) {
	s.mu.Lock()
	s.attemptPrefix = prefix
	s.mu.Unlock()
}

func (s *streamSink) progressSnapshot() (sessionID string, madeProgress bool, hadActionOrReply bool, progressUpdates int) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.boundSessionID, s.madeProgress, s.hadActionOrReply, s.progressUpdates
}

func (s *streamSink) Update(u agent.Update) error {
	s.mu.Lock()
	prefix := s.attemptPrefix
	if prefix != "" && u.ID != "" && u.Kind != "steer" && !isSingletonEntryID(u.ID) {
		u.ID = prefix + u.ID
	}
	if (u.Kind == "tool" && (strings.TrimSpace(u.Text) != "" || strings.TrimSpace(u.Title) != "")) ||
		(u.Kind == "assistant" && strings.TrimSpace(u.Text) != "") {
		s.madeProgress = true
		s.hadActionOrReply = true
		s.progressUpdates++
	} else if (u.Kind == "reasoning" || u.Kind == "plan") && strings.TrimSpace(u.Text) != "" {
		s.madeProgress = true
		s.progressUpdates++
	}
	s.mu.Unlock()
	return s.pushUpdate(u)
}

// UpdateRaw records host-emitted timeline events (such as retry diagnostics or turn changes)
// without applying per-retry adapter ID prefixes or altering adapter progress tracking.
func (s *streamSink) UpdateRaw(u agent.Update) error {
	return s.pushUpdate(u)
}

func (s *streamSink) pushUpdate(u agent.Update) error {
	if s.onProgress != nil {
		s.onProgress(u)
	}
	if s.source == "agy" && u.Kind == "tool" && !u.Append {
		u.Text = agy.TimelineWritePreview(u.Title, u.Text, store.MaxEntryText)
	}
	s.mu.Lock()
	if s.err != nil {
		err := s.err
		s.mu.Unlock()
		return err
	}
	u.Text = agent.SafeText(u.Text, store.MaxEntryText)
	last := len(s.batch) - 1
	if u.Append && last >= 0 && s.batch[last].Append && s.batch[last].ID == u.ID &&
		len(s.batch[last].Text)+len(u.Text) < store.MaxEntryText {
		s.batch[last].Text += u.Text
	} else {
		s.batch = append(s.batch, store.Update(u))
	}
	flush := len(s.batch) >= 16
	s.mu.Unlock()
	if flush {
		return s.flush()
	}
	return nil
}

func (s *streamSink) flush() error {
	ctx, cancel := context.WithTimeout(s.ctx, 3*time.Second)
	defer cancel()
	s.flushOnce.Do(func() { s.flushGate = make(chan struct{}, 1) })
	select {
	case s.flushGate <- struct{}{}:
		defer func() { <-s.flushGate }()
	case <-ctx.Done():
		return ctx.Err()
	}
	s.mu.Lock()
	if s.err != nil || len(s.batch) == 0 {
		err := s.err
		s.mu.Unlock()
		return err
	}
	batch := s.batch
	s.batch = nil
	s.mu.Unlock()

	err := s.db.Updates(ctx, s.r, s.source, batch)
	s.mu.Lock()
	defer s.mu.Unlock()
	s.lastFlushErr = err
	if err == nil {
		return nil
	}
	if errors.Is(err, domain.ErrConflict) || errors.Is(err, domain.ErrNotFound) || s.ctx.Err() != nil {
		s.err = err
		s.batch = nil
		return err
	}
	// Keep entries in order when the database writer is busy.
	s.batch = append(batch, s.batch...)
	if len(s.batch) > 256 {
		s.batch = slices.Clone(s.batch[len(s.batch)-256:])
	}
	return s.err
}

func (s *streamSink) Approval(u agent.ApprovalRequest) error {
	if s.onApproval != nil && s.onApproval(u) {
		return nil
	}
	if err := s.flush(); err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(s.ctx, 3*time.Second)
	defer cancel()
	return s.db.OpenApproval(ctx, s.r, domain.Approval{
		ID: u.ID, ThreadID: s.r.ThreadID, RunID: s.r.ID, InstanceID: s.r.InstanceID,
		ItemID: u.ItemID, Method: u.Method, Summary: u.Summary, Digest: u.Digest, State: "pending",
		Epoch: s.r.Epoch, ExpiresAt: u.ExpiresAt,
	})
}

func (s *streamSink) ApprovalResolved(id, state string) error {
	ctx, cancel := context.WithTimeout(s.ctx, 3*time.Second)
	defer cancel()
	return s.db.ResolveApproval(ctx, domain.Approval{ID: id}, state)
}

func (a *App) execute(parent context.Context, t domain.Thread, r domain.Run, controls <-chan agent.Control, runState *activeRunState) {
	// Runs have no artificial wall-clock timeout; they run until completion,
	// explicit user cancellation, or application shutdown. Terminal journal
	// writes use a separate context so shutdown can record what is known before
	// closing the store.
	ctx, cancel := context.WithCancel(parent)
	defer cancel()
	setupCtx, cancelSetup := context.WithCancel(ctx)
	defer cancelSetup()
	if runState != nil {
		runState.setCancelSetup(cancelSetup)
	}
	isRunCancelled := func() bool {
		return (runState != nil && runState.cancelled.Load()) || ctx.Err() != nil || a.isStopping()
	}
	journal, closeJournal := context.WithCancel(context.Background())
	defer closeJournal()
	source := t.Runtime
	if r.Kind == "check" || r.Kind == "browser" {
		source = "host"
	}
	trackQuotaProgress := (r.Kind == "agent" || r.Kind == "review") &&
		(source == "claude" || source == "codex" || source == "agy" || source == "dim")
	var progressTracker *runProgressTracker
	if trackQuotaProgress {
		progressTracker = newRunProgressTracker()
	}
	var (
		outcome   agent.Outcome
		artifact  *domain.Artifact
		follow    store.Followup
		finalized bool
	)
	defer func() {
		if rec := recover(); rec != nil {
			slog.Error("panic in run execution", "run", r.ID, "thread", t.ID, "panic", rec)
			outcome = agent.Result(domain.Failed, fmt.Sprintf("Internal runtime error: %v", rec))
			artifact = nil
			follow = store.Followup{}
		}
		if !finalized {
			a.finishRunResilient(journal, t, r, outcome, source, artifact, follow)
		}
	}()
	if isRunCancelled() {
		outcome = agent.Result(domain.Interrupted, "Run cancelled before dispatch.")
		return
	}
	sink := &streamSink{
		ctx:    journal,
		db:     a.db,
		r:      r,
		source: source,
		onQuota: func(q agent.QuotaInfo) {
			if source == "claude" || source == "codex" || source == "agy" || source == "dim" {
				a.recordLiveQuota(source, q)
			}
		},
		onProgress: func(u agent.Update) {
			if r.Kind == "agent" && a.collab != nil {
				a.collab.ObserveTurnUpdate(r.ID, u)
			}
			if progressTracker == nil {
				return
			}
			if delta := progressTracker.observe(u); delta > 0 {
				a.onTaskProgress(source, delta)
			}
		},
	}
	if domain.IsDAGNodeRole(t.Role) && a.dag != nil {
		sink.onApproval = func(u agent.ApprovalRequest) bool {
			a.dag.recordRejectedApproval(r.ID, u)
			a.mu.Lock()
			ch := a.active[r.ID]
			a.mu.Unlock()
			if ch != nil {
				offer(ch, agent.Control{Kind: "approval", ID: u.ID, Decision: "decline"})
			}
			return true
		}
	}
	drained := make(chan struct{})
	stop := make(chan struct{})
	go func() {
		defer close(drained)
		tick := time.NewTicker(18 * time.Millisecond)
		defer tick.Stop()
		for {
			select {
			case <-tick.C:
				if sink.flush() != nil {
					cancel()
				}
			case <-stop:
				_ = sink.flush()
				return
			}
		}
	}()
	stopFlush := sync.OnceFunc(func() {
		close(stop)
		<-drained
	})
	defer stopFlush()
	if r.Kind == "browser" {
		outcome, artifact = a.browser(ctx, t, r, sink, controls)
	} else if r.Kind == "check" {
		outcome, artifact = a.check(ctx, t, r, sink, controls)
		if outcome.State == domain.Completed && artifact != nil {
			prompt, err := a.reviewPrompt(r, *artifact)
			if err != nil {
				outcome.Detail = "Verification passed, review unavailable: " + agent.SafeText(err.Error(), 400)
			}
			follow.ReviewPrompt = prompt
		}
	} else if adapter := a.adapters[t.Runtime]; adapter != nil {
		var turnBase workspace.TurnBaseline
		if r.Kind == "agent" && t.Worktree != "" {
			if a.collab != nil {
				a.collab.BeginTurnRun(t.Worktree, t.ID, r.ID)
				if domain.IsDAGNodeRole(t.Role) && a.dag != nil {
					if b := a.dag.bindingForAgentRun(r.ID); b != nil && len(b.rwPaths) > 0 {
						_, _ = a.collab.ClaimFiles(t.Worktree, t.ID, t.Title, t.Runtime, b.rwPaths, "dag node rw paths", a.isThreadActive)
					}
				}
				defer a.collab.AbortTurnRun(r.ID)
			}
			baseCtx, cancelBase := context.WithTimeout(setupCtx, 5*time.Second)
			turnBase = workspace.CaptureTurnBaseline(baseCtx, t.Worktree)
			cancelBase()
		}
		rtSettings := a.runtimeSettings()
		rtCfg := rtSettings.ConfigFor(t.Runtime)
		if domain.IsDAGNodeRole(t.Role) && a.dag != nil {
			// DAG identity reaches the agent CLI process env, so hooks it spawns inherit it.
			if env := a.dag.processEnvForAgentRun(r.ID); len(env) > 0 {
				rtCfg.Env = append(append([]domain.EnvVar(nil), rtCfg.Env...), env...)
			}
		}
		t.ServiceTier = a.sessionServiceTier(rtSettings, t.Runtime, t.Model, t.ServiceTier)
		spec := agent.Spec{
			Thread: t,
			Run:    r,
			Config: rtCfg,
		}
		a.prepareRuntimeSpec(&spec, rtSettings)
		hasWorkspaceMCP := false
		if r.Kind == "agent" {
			if bridged, ok := a.prepareSessionInput(t, r); ok {
				spec.Run.Input = bridged
			}
			wsCtx, cancelWS := context.WithTimeout(setupCtx, 5*time.Second)
			spec.Run.Input = a.appendSharedWorkspaceContext(wsCtx, t, spec.Run.Input)
			cancelWS()
		}
		if r.Kind == "agent" {
			var revoke func()
			spec.Tools, revoke = a.issueTools(r)
			defer revoke()
			defer a.cancelHostAsksForRun(r.ID)
			if a.subagents != nil {
				a.subagents.registerRun(r.ID, ctx, sink)
				defer a.subagents.cleanupRun(r.ID)
			}
			hasWorkspaceMCP = spec.Tools != nil && !(strings.EqualFold(t.Runtime, "claude") &&
				domain.EffectiveMode(t.PermissionMode, rtCfg.Mode) == domain.ModeApprovalRequired)
			if !domain.IsDAGNodeRole(t.Role) {
				spec.Run.Input = a.appendInteractiveAskContext(t, hasWorkspaceMCP, spec.Run.Input)
				spec.Run.Input = a.appendSubagentDelegationContext(t, hasWorkspaceMCP, r.Delegations, r.Input, spec.Run.Input)
			}
			if a.collab != nil {
				defer func() {
					a.collab.ReleaseAllForThread(t.ID)
					a.collab.ClearRunWakeBudget(r.ID)
				}()
			}
		}
		runAttempt := func(attemptSpec agent.Spec) agent.Outcome {
			out := adapter.Execute(ctx, attemptSpec, sink, controls)
			if r.Kind == "agent" && out.State == domain.Failed && out.SessionNotFound &&
				attemptSpec.Thread.ProviderID != "" && !isRunCancelled() {
				if sm, ok := adapter.(agent.SessionManager); ok {
					sm.EvictThread(attemptSpec.Thread.ID)
				}
				missingID := attemptSpec.Thread.ProviderID
				if recovered, rerr := a.db.ResetProviderSession(journal, r, missingID); rerr == nil {
					slog.Warn("provider session not found; recovering on a fresh session",
						"runtime", attemptSpec.Thread.Runtime, "thread", attemptSpec.Thread.ID, "missing_session", missingID)
					notice, _ := json.Marshal(map[string]any{
						"message": fmt.Sprintf("Previous %s session %s was not found locally; continuing in a fresh session with prior conversation history.",
							runtimeDisplayName(attemptSpec.Thread.Runtime), missingID),
					})
					_ = sink.UpdateRaw(agent.Update{
						ID:     "session-recover-" + r.ID,
						Kind:   "event",
						Title:  "status",
						Status: "completed",
						Text:   string(notice),
					})
					t = recovered
					recSpec := attemptSpec
					recSpec.Thread = recovered
					recSpec.Run = r
					if bridged, ok := a.prepareSessionInput(recovered, r); ok {
						recSpec.Run.Input = bridged
					}
					recSpec.Run.Input = a.appendSharedWorkspaceContext(ctx, recovered, recSpec.Run.Input)
					recSpec.Run.Input = a.appendInteractiveAskContext(recovered, hasWorkspaceMCP, recSpec.Run.Input)
					recSpec.Run.Input = a.appendSubagentRecoveryOrDelegationContext(recovered, hasWorkspaceMCP, r, recSpec.Run.Input)
					out = adapter.Execute(ctx, recSpec, sink, controls)
				}
			}
			return out
		}

		outcome = runAttempt(spec)

		if r.Kind == "agent" {
			backoffs := a.autoRetryBackoffs()
			silentBackoffs := a.silentRetryBackoffs()
			maxTotalSilent := len(silentBackoffs) * 2
			visibleAttempt := 0
			consecutiveSilent := 0
			totalSilent := 0
			attemptSeq := 0
			openRetryDiags := make(map[string]agent.Update)
			settleOpenRetryDiags := func(status string) {
				if len(openRetryDiags) == 0 {
					return
				}
				for id, u := range openRetryDiags {
					u.Status = status
					_ = sink.UpdateRaw(u)
					delete(openRetryDiags, id)
				}
				_ = sink.flush()
			}
			for {
				if isRunCancelled() {
					break
				}
				visibleRetry := agent.ShouldAutoRetry(outcome)
				silentRetry := !visibleRetry && agent.ShouldSilentRetry(outcome)
				if !visibleRetry && !silentRetry {
					break
				}

				var delay time.Duration
				if visibleRetry {
					if visibleAttempt >= len(backoffs) {
						break
					}
					visibleAttempt++
					consecutiveSilent = 0
					delay = backoffs[visibleAttempt-1]
				} else {
					if len(silentBackoffs) == 0 || consecutiveSilent >= len(silentBackoffs) || totalSilent >= maxTotalSilent {
						break
					}
					delay = silentBackoffs[consecutiveSilent]
					consecutiveSilent++
					totalSilent++
				}
				attemptSeq++

				retryID := fmt.Sprintf("auto-retry-%d", visibleAttempt)
				reason := compactRetryReason(outcome.Detail)
				emitRetryDiag := func(status, msg string, willRetry bool) {
					if silentRetry {
						return
					}
					payload, _ := json.Marshal(map[string]any{
						"message":     msg,
						"attempt":     visibleAttempt,
						"maxAttempts": len(backoffs),
						"willRetry":   willRetry,
						"error":       outcome.Detail,
					})
					u := agent.Update{
						ID:     retryID,
						Kind:   "diagnostic",
						Title:  "retry",
						Status: status,
						Text:   string(payload),
					}
					if status == "warning" || status == "inProgress" {
						// Any earlier visible retry attempt that was still open has been superseded.
						for prevID, prev := range openRetryDiags {
							if prevID != retryID {
								prev.Status = "failed"
								_ = sink.UpdateRaw(prev)
								delete(openRetryDiags, prevID)
							}
						}
						openRetryDiags[retryID] = u
					} else {
						delete(openRetryDiags, retryID)
					}
					_ = sink.UpdateRaw(u)
					_ = sink.flush()
				}

				if silentRetry {
					slog.Warn("transient verification error; scheduling silent retry",
						"runtime", t.Runtime, "thread", t.ID, "run", r.ID,
						"attempt", consecutiveSilent, "max_attempts", len(silentBackoffs),
						"total_attempts", totalSilent, "delay", delay, "detail", outcome.Detail)
				} else {
					slog.Warn("transient agent error; scheduling automatic retry",
						"runtime", t.Runtime, "thread", t.ID, "run", r.ID,
						"attempt", visibleAttempt, "max_attempts", len(backoffs), "delay", delay, "detail", outcome.Detail)
					emitRetryDiag("warning",
						fmt.Sprintf("%s · retrying in %s (%d/%d)", reason, formatRetryDelay(delay), visibleAttempt, len(backoffs)),
						true)
				}

				if waitAutoRetryDelay(ctx, delay, controls, a.isStopping) {
					emitRetryDiag("cancelled", "Stopped during automatic retry.", false)
					outcome = agent.Result(domain.Interrupted, "Stopped during automatic retry.")
					break
				}
				if ctx.Err() != nil || a.isStopping() {
					break
				}

				if !silentRetry {
					emitRetryDiag("warning", fmt.Sprintf("Retrying automatically (%d/%d)…", visibleAttempt, len(backoffs)), true)
				}

				if silentRetry || visibleAttempt >= 2 {
					if sm, ok := adapter.(agent.SessionManager); ok {
						sm.EvictThread(t.ID)
					}
				}
				if latest, lerr := a.db.Thread(t.ID); lerr == nil {
					t = latest
				}
				_ = sink.flush()
				boundSess, madeProgress, hadActionOrReply, progressBefore := sink.progressSnapshot()
				if t.ProviderID == "" && boundSess != "" {
					t.ProviderID = boundSess
				}

				retrySpec := spec
				retrySpec.Thread = t
				if madeProgress && t.ProviderID != "" {
					retrySpec.Run = r
					retrySpec.Run.Input = autoRetryContinuePrompt
					retrySpec.Run.Attachments = nil
					retrySpec.Run.Skills = nil
					retrySpec.Run.Delegations = nil
				} else if hadActionOrReply {
					// Tools/output already ran during the failed attempt without a bound
					// provider session; NEVER resend the raw original prompt (which would
					// repeat side effects). Bridge recorded mid-turn progress instead.
					// (Reasoning/plan-only progress without a bound session has no side
					// effects, so falling through to resend the original spec is safe.)
					entries, terr := a.db.ThreadTimeline(t.ID)
					recoveryPrompt, ok := buildMidTurnRetryPrompt(r, entries)
					if terr != nil || !ok {
						emitRetryDiag("failed", "Cannot safely auto-retry after partial progress without a bound session.", false)
						break
					}
					retrySpec.Run = r
					retrySpec.Run.Input = recoveryPrompt
					retrySpec.Run.Attachments = nil
					retrySpec.Run.Skills = nil
					retrySpec.Run.Delegations = nil
					retrySpec.Run.Input = a.appendSharedWorkspaceContext(ctx, t, retrySpec.Run.Input)
					retrySpec.Run.Input = a.appendInteractiveAskContext(t, hasWorkspaceMCP, retrySpec.Run.Input)
					retrySpec.Run.Input = a.appendSubagentRecoveryOrDelegationContext(t, hasWorkspaceMCP, r, retrySpec.Run.Input)
				}

				sink.setAttemptPrefix(fmt.Sprintf("r%d/", attemptSeq))
				outcome = runAttempt(retrySpec)
				_, _, _, progressAfter := sink.progressSnapshot()
				if silentRetry && progressAfter > progressBefore {
					consecutiveSilent = 0
				}

				if silentRetry {
					if outcome.State == domain.Completed {
						slog.Info("recovered on silent retry",
							"runtime", t.Runtime, "thread", t.ID, "run", r.ID,
							"total_attempts", totalSilent)
					}
				} else {
					switch outcome.State {
					case domain.Completed:
						emitRetryDiag("completed", fmt.Sprintf("Recovered on automatic retry (%d/%d)", visibleAttempt, len(backoffs)), false)
					case domain.Failed:
						hasMoreSilent := agent.ShouldSilentRetry(outcome) && len(silentBackoffs) > 0 && consecutiveSilent < len(silentBackoffs) && totalSilent < maxTotalSilent
						if (!agent.ShouldAutoRetry(outcome) && !hasMoreSilent) || (!hasMoreSilent && visibleAttempt == len(backoffs)) {
							emitRetryDiag("failed", fmt.Sprintf("Automatic retry failed (%d/%d): %s", visibleAttempt, len(backoffs), compactRetryReason(outcome.Detail)), false)
						} else {
							emitRetryDiag("warning", fmt.Sprintf("Retry %d/%d failed: %s", visibleAttempt, len(backoffs), compactRetryReason(outcome.Detail)), true)
						}
					default:
						emitRetryDiag("completed", fmt.Sprintf("Retry %d/%d stopped", visibleAttempt, len(backoffs)), false)
					}
				}
				if outcome.State != domain.Failed {
					break
				}
			}
			if len(openRetryDiags) > 0 {
				finalRetryStatus := "failed"
				switch outcome.State {
				case domain.Completed:
					finalRetryStatus = "completed"
				case domain.Interrupted:
					finalRetryStatus = "cancelled"
				}
				if ctx.Err() != nil || a.isStopping() {
					finalRetryStatus = "cancelled"
				}
				settleOpenRetryDiags(finalRetryStatus)
			}
			sink.setAttemptPrefix("")
		}

		if r.Kind == "agent" && a.subagents != nil {
			// Stop new subagent admissions and wait briefly for in-flight children to finish
			// emitting terminal updates before computing DiffTurn and Snapshot.
			a.subagents.closeRun(r.ID)
			a.subagents.cancelRun(r.ID, 3*time.Second)
		}

		if r.Kind == "agent" && a.collab != nil && domain.IsDAGNodeRole(t.Role) && a.dag != nil {
			if b := a.dag.bindingForAgentRun(r.ID); b != nil {
				b.addObservedWrites(a.collab.ObservedWritePaths(r.ID))
			}
		}
		if r.Kind == "agent" && turnBase.HasGit {
			diffCtx, cancelDiff := context.WithTimeout(journal, 5*time.Second)
			tc, diffErr := workspace.DiffTurn(diffCtx, turnBase)
			cancelDiff()
			hadDirectEdit := false
			if diffErr == nil && a.collab != nil {
				tc, hadDirectEdit = a.collab.FinalizeTurnChanges(r.ID, tc)
			}
			if diffErr == nil && len(tc.Files) > 0 {
				if payload := domain.FormatTurnChanges(tc); payload != "" {
					_ = sink.UpdateRaw(agent.Update{
						ID:     "turn-changes",
						Kind:   "changes",
						Title:  "Changed files",
						Text:   payload,
						Status: string(outcome.State),
					})
				}
			} else if diffErr == nil && hadDirectEdit {
				_ = sink.UpdateRaw(agent.Update{
					ID:     "turn-changes",
					Kind:   "changes",
					Title:  "Changed files",
					Text:   `{"files":[]}`,
					Status: string(outcome.State),
				})
			}
		} else if r.Kind == "agent" && a.collab != nil {
			a.collab.AbortTurnRun(r.ID)
		}
		if outcome.State == domain.Completed && r.Kind == "review" {
			review, err := a.finalizeReview(ctx, r, outcome.Structured)
			if err == nil {
				artifact, err = a.makeArtifact(r.ID, "review", review)
			}
			if err != nil {
				outcome = agent.Result(domain.Failed, err.Error())
			} else {
				follow.Review = review
				outcome.Detail = "Claude review: " + review.Verdict.Decision
			}
		} else if outcome.State == domain.Completed && (r.TaskID != "" || t.TaskID != "") {
			captureCtx, cancelCapture := context.WithTimeout(setupCtx, 15*time.Second)
			snapshot, err := workspace.Capture(captureCtx, t)
			cancelCapture()
			if err == nil {
				artifact, err = a.makeArtifact(r.ID, "snapshot", snapshot)
			}
			if err != nil {
				outcome.Detail = "Turn completed. Snapshot unavailable: " + agent.SafeText(err.Error(), 400)
			}
		}
	} else {
		outcome = agent.Result(domain.Failed, "Runtime adapter is unavailable.")
	}
	if r.Kind == "agent" && a.subagents != nil {
		a.subagents.closeRun(r.ID)
		a.subagents.cancelRun(r.ID, 2*time.Second)
		a.subagents.unregisterRun(r.ID)
	}
	stopFlush()
	if (parent.Err() != nil || a.isStopping()) && outcome.State != domain.Completed && outcome.State != domain.Cancelled {
		outcome = agent.Result(domain.Interrupted, "Stopped when the application closed.")
		follow = store.Followup{}
	}
	err := sink.flush()
	sink.mu.Lock()
	if err == nil && len(sink.batch) > 0 {
		err = sink.lastFlushErr
	}
	sink.mu.Unlock()
	if err != nil && outcome.State != domain.Interrupted {
		outcome = agent.Result(domain.Failed, "Could not persist the runtime stream: "+err.Error())
		follow = store.Followup{}
	}
	if outcome.State != domain.Completed && outcome.State != domain.Failed && outcome.State != domain.Cancelled &&
		outcome.State != domain.Interrupted && outcome.State != domain.NeedsReconcile {
		outcome = agent.Result(domain.Failed, "The provider did not report a known terminal state.")
	}
	a.finishRunResilient(journal, t, r, outcome, source, artifact, follow)
	finalized = true
	if trackQuotaProgress {
		if outcome.State == domain.Failed && agent.IsAuthOrVerificationError(outcome.Detail) {
			a.onTaskAuthFailure(source)
		} else {
			a.onTaskFinished(source, outcome.State)
		}
	}
}

func (a *App) finishRunResilient(ctx context.Context, t domain.Thread, r domain.Run, outcome agent.Outcome, source string, artifact *domain.Artifact, follow store.Followup) {
	if outcome.State != domain.Completed && outcome.State != domain.Failed && outcome.State != domain.Cancelled &&
		outcome.State != domain.Interrupted && outcome.State != domain.NeedsReconcile {
		outcome = agent.Result(domain.Failed, "The provider did not report a known terminal state.")
	}
	var err error
	for attempt := 0; attempt < 3; attempt++ {
		if attempt > 0 {
			time.Sleep(time.Duration(attempt*75) * time.Millisecond)
		}
		fCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
		err = a.db.Finish(fCtx, r, outcome.State, source, outcome.Detail, artifact, follow)
		cancel()
		if err == nil {
			return
		}
		if errors.Is(err, domain.ErrConflict) || errors.Is(err, domain.ErrNotFound) {
			// A side effect inside Finish can also return a conflict. Check the
			// committed state before assuming the lease is already gone.
			readCtx, stop := context.WithTimeout(ctx, time.Second)
			current, readErr := a.db.RunContext(readCtx, r.ID)
			stop()
			if errors.Is(readErr, domain.ErrNotFound) || (readErr == nil && (current.InstanceID != r.InstanceID || current.Epoch != r.Epoch)) {
				return
			}
			if readErr == nil {
				switch current.State {
				case domain.Completed, domain.Failed, domain.Interrupted, domain.Cancelled, domain.NeedsReconcile:
					return
				}
			}
			break
		}
	}
	slog.Error("persist terminal state failed after retries; forcing lease cleanup", "run", r.ID, "thread", t.ID, "error", err)
	a.forceAbortRun(r, outcome.Detail)
}

func compactRetryReason(detail string) string {
	s := strings.TrimSpace(detail)
	if idx := strings.IndexByte(s, '\n'); idx >= 0 {
		s = strings.TrimSpace(s[:idx])
	}
	if s == "" {
		return "transient network error"
	}
	if len(s) > 120 {
		return strings.TrimSpace(s[:117]) + "…"
	}
	return s
}

func formatRetryDelay(d time.Duration) string {
	if d < time.Second {
		return fmt.Sprintf("%dms", max(1, d.Milliseconds()))
	}
	return fmt.Sprintf("%ds", int(d.Round(time.Second)/time.Second))
}

func waitAutoRetryDelay(ctx context.Context, delay time.Duration, controls <-chan agent.Control, isStopping func() bool) bool {
	if controls != nil {
		for {
			select {
			case c, ok := <-controls:
				if !ok {
					controls = nil
					goto waitTimer
				}
				if c.Kind == "cancel" {
					return true
				}
			default:
				goto waitTimer
			}
		}
	}
waitTimer:
	if delay <= 0 {
		return false
	}
	if ctx.Err() != nil || (isStopping != nil && isStopping()) {
		return false
	}
	timer := time.NewTimer(delay)
	defer timer.Stop()
	for {
		select {
		case <-timer.C:
			return false
		case <-ctx.Done():
			return false
		case c, ok := <-controls:
			if !ok {
				controls = nil
				continue
			}
			if c.Kind == "cancel" {
				return true
			}
		}
	}
}

func (a *App) makeArtifact(id, kind string, v any) (*domain.Artifact, error) {
	out, err := workspace.SaveArtifact(a.dataDir, id, kind, v)
	if err != nil {
		return nil, err
	}
	out.CreatedAt = time.Now().UTC()
	return &out, nil
}

func fingerprint(s workspace.Snapshot) string {
	b, _ := json.Marshal(s)
	return domain.Digest(b)
}

type verification struct {
	Command, BaselineDigest, FinalDigest string
	ExitCode                             int
	Passed                               bool
	Output                               string
	Snapshot                             workspace.Snapshot
}

func (a *App) check(ctx context.Context, t domain.Thread, r domain.Run, sink *streamSink, controls <-chan agent.Control) (agent.Outcome, *domain.Artifact) {
	before, err := workspace.Capture(ctx, t)
	if err != nil {
		return agent.Result(domain.Failed, "Could not capture the workspace before verification: "+err.Error()), nil
	}
	if r.TaskID != "" {
		task, err := a.db.Task(r.TaskID)
		if err != nil {
			return agent.Result(domain.Failed, err.Error()), nil
		}
		artifact, err := a.db.Artifact(task.SnapshotID)
		if err != nil || artifact.Digest != fingerprint(before) {
			return agent.Result(domain.Failed, "The worktree changed before task verification began."), nil
		}
	}
	if err := sink.Started(""); err != nil {
		return agent.Result(domain.Failed, err.Error()), nil
	}
	out, code, interrupted, err := workspace.Verify(ctx, t.Worktree, r.Input, controls, func(chunk string) {
		_ = sink.Update(agent.Update{ID: "verification", Kind: "tool", Title: "Verification output", Text: chunk, Append: true})
	})
	if interrupted {
		return agent.Result(domain.Interrupted, "The verification process was stopped."), nil
	}
	if err != nil {
		return agent.Result(domain.Failed, err.Error()), nil
	}
	after, err := workspace.Capture(ctx, t)
	if err != nil {
		return agent.Result(domain.Failed, "Could not capture the workspace after verification: "+err.Error()), nil
	}
	v := verification{Command: r.Input, ExitCode: code, BaselineDigest: fingerprint(before), FinalDigest: fingerprint(after), Output: out, Snapshot: after}
	v.Passed = code == 0 && v.BaselineDigest == v.FinalDigest
	artifact, err := a.makeArtifact(r.ID, "verification", v)
	if err != nil {
		return agent.Result(domain.Failed, err.Error()), nil
	}
	if !v.Passed {
		if code == 0 {
			err = errors.New("The verification command changed the snapshot. Rerun against the final changes.")
		} else {
			err = fmt.Errorf("Verification exited with code %d.", code)
		}
		return agent.Result(domain.Failed, err.Error()), artifact
	}
	return agent.Result(domain.Completed, "Verification passed against this snapshot."), artifact
}
