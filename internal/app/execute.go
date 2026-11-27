package app

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"strings"
	"sync"
	"time"

	"github.com/MoeForge/moego/json"

	"vortex/internal/domain"
	agent "vortex/internal/runtime"
	"vortex/internal/store"
	"vortex/internal/workspace"
)

type streamSink struct {
	ctx        context.Context
	db         *store.Store
	r          domain.Run
	source     string
	onQuota    func(agent.QuotaInfo)
	onProgress func(agent.Update)
	mu         sync.Mutex
	batch      []store.Update
	err        error
}

func (s *streamSink) ReportQuota(q agent.QuotaInfo) {
	if s.onQuota != nil {
		s.onQuota(q)
	}
}

func (s *streamSink) Bound(id, model string) error {
	return s.db.Bind(s.ctx, s.r, id, model)
}

func (s *streamSink) Started(id string) error {
	return s.db.Started(s.ctx, s.r, id, s.source)
}

func (s *streamSink) Update(u agent.Update) error {
	if s.onProgress != nil {
		s.onProgress(u)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	u.Text = agent.SafeText(u.Text, store.MaxEntryText)
	last := len(s.batch) - 1
	if u.Append && last >= 0 && s.batch[last].Append && s.batch[last].ID == u.ID &&
		len(s.batch[last].Text)+len(u.Text) < store.MaxEntryText {
		s.batch[last].Text += u.Text
	} else {
		s.batch = append(s.batch, store.Update(u))
	}
	if len(s.batch) >= 16 {
		s.flushLocked()
	}
	return s.err
}

func (s *streamSink) flushLocked() {
	if s.err == nil && len(s.batch) > 0 {
		s.err = s.db.Updates(s.ctx, s.r, s.source, s.batch)
		s.batch = s.batch[:0]
	}
}

func (s *streamSink) flush() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.flushLocked()
	return s.err
}

func (s *streamSink) Approval(u agent.ApprovalRequest) error {
	if err := s.flush(); err != nil {
		return err
	}
	return s.db.OpenApproval(s.ctx, s.r, domain.Approval{
		ID: u.ID, ThreadID: s.r.ThreadID, RunID: s.r.ID, InstanceID: s.r.InstanceID,
		ItemID: u.ItemID, Method: u.Method, Summary: u.Summary, Digest: u.Digest, State: "pending",
		Epoch: s.r.Epoch, ExpiresAt: u.ExpiresAt,
	})
}

func (s *streamSink) ApprovalResolved(id, state string) error {
	return s.db.ResolveApproval(s.ctx, domain.Approval{ID: id}, state)
}

func (a *App) execute(parent context.Context, t domain.Thread, r domain.Run, controls <-chan agent.Control) {
	// Runs have no artificial wall-clock timeout; they run until completion,
	// explicit user cancellation, or application shutdown. Terminal journal
	// writes use a separate context so shutdown can record what is known before
	// closing the store.
	ctx, cancel := context.WithCancel(parent)
	defer cancel()
	journal, closeJournal := context.WithCancel(context.Background())
	defer closeJournal()
	source := t.Runtime
	if r.Kind == "check" || r.Kind == "browser" {
		source = "host"
	}
	trackQuotaProgress := (r.Kind == "agent" || r.Kind == "review") &&
		(source == "claude" || source == "codex" || source == "agy")
	var progressTracker *runProgressTracker
	if trackQuotaProgress {
		progressTracker = newRunProgressTracker()
	}
	sink := &streamSink{
		ctx:    journal,
		db:     a.db,
		r:      r,
		source: source,
		onQuota: func(q agent.QuotaInfo) {
			if source == "claude" || source == "codex" || source == "agy" {
				a.recordLiveQuota(source, q)
			}
		},
		onProgress: func(u agent.Update) {
			if progressTracker == nil {
				return
			}
			if delta := progressTracker.observe(u); delta > 0 {
				a.onTaskProgress(source, delta)
			}
		},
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
	var outcome agent.Outcome
	var artifact *domain.Artifact
	var follow store.Followup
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
			baseCtx, cancelBase := context.WithTimeout(ctx, 5*time.Second)
			turnBase = workspace.CaptureTurnBaseline(baseCtx, t.Worktree)
			cancelBase()
		}
		rtCfg := a.runtimeConfig(t.Runtime)
		spec := agent.Spec{Thread: t, Run: r, Config: rtCfg}
		hasWorkspaceMCP := false
		if r.Kind == "agent" || r.Kind == "review" {
			spec.Profile = a.materializeProfile(t, rtCfg)
		}
		if r.Kind == "agent" {
			if bridged, ok := a.prepareSessionInput(t, r); ok {
				spec.Run.Input = bridged
			}
			spec.Run.Input = a.appendSharedWorkspaceContext(ctx, t, spec.Run.Input)
		}
		if r.Kind == "agent" {
			var revoke func()
			spec.Tools, revoke = a.issueTools(r)
			defer revoke()
			defer a.cancelHostAsksForRun(r.ID)
			hasWorkspaceMCP = spec.Tools != nil && !(strings.EqualFold(t.Runtime, "claude") &&
				domain.EffectiveMode(t.PermissionMode, rtCfg.Mode) == domain.ModeApprovalRequired)
			spec.Run.Input = a.appendInteractiveAskContext(t, hasWorkspaceMCP, spec.Run.Input)
			if a.collab != nil {
				defer func() {
					a.collab.ReleaseAllForThread(t.ID)
					a.collab.ClearRunWakeBudget(r.ID)
				}()
			}
		}
		outcome = adapter.Execute(ctx, spec, sink, controls)
		if r.Kind == "agent" && outcome.State == domain.Failed && outcome.SessionNotFound &&
			t.ProviderID != "" && ctx.Err() == nil && !a.isStopping() {
			if sm, ok := adapter.(agent.SessionManager); ok {
				sm.EvictThread(t.ID)
			}
			missingID := t.ProviderID
			if recovered, rerr := a.db.ResetProviderSession(journal, r, missingID); rerr == nil {
				slog.Warn("provider session not found; recovering on a fresh session",
					"runtime", t.Runtime, "thread", t.ID, "missing_session", missingID)
				notice, _ := json.Marshal(map[string]any{
					"message": fmt.Sprintf("Previous %s session %s was not found locally; continuing in a fresh session with prior conversation history.",
						runtimeDisplayName(t.Runtime), missingID),
				})
				_ = sink.Update(agent.Update{
					ID:     "session-recover-" + r.ID,
					Kind:   "event",
					Title:  "status",
					Status: "completed",
					Text:   string(notice),
				})
				t = recovered
				spec.Thread = recovered
				spec.Run = r
				if bridged, ok := a.prepareSessionInput(recovered, r); ok {
					spec.Run.Input = bridged
				}
				spec.Run.Input = a.appendSharedWorkspaceContext(ctx, recovered, spec.Run.Input)
				spec.Run.Input = a.appendInteractiveAskContext(recovered, hasWorkspaceMCP, spec.Run.Input)
				outcome = adapter.Execute(ctx, spec, sink, controls)
			}
		}
		if r.Kind == "agent" && turnBase.HasGit {
			diffCtx, cancelDiff := context.WithTimeout(journal, 5*time.Second)
			if tc, err := workspace.DiffTurn(diffCtx, turnBase); err == nil && len(tc.Files) > 0 {
				if payload := domain.FormatTurnChanges(tc); payload != "" {
					_ = sink.Update(agent.Update{
						ID:     "turn-changes",
						Kind:   "changes",
						Title:  "Changed files",
						Text:   payload,
						Status: string(outcome.State),
					})
				}
			}
			cancelDiff()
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
		} else if outcome.State == domain.Completed {
			captureCtx, cancelCapture := context.WithTimeout(ctx, 15*time.Second)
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
	close(stop)
	<-drained
	if (parent.Err() != nil || a.isStopping()) && outcome.State != domain.Completed && outcome.State != domain.Cancelled {
		outcome = agent.Result(domain.Interrupted, "Stopped when the application closed.")
		follow = store.Followup{}
	}
	if err := sink.flush(); err != nil && outcome.State != domain.Interrupted {
		outcome = agent.Result(domain.Failed, "Could not persist the runtime stream: "+err.Error())
		follow = store.Followup{}
	}
	if outcome.State != domain.Completed && outcome.State != domain.Failed && outcome.State != domain.Cancelled &&
		outcome.State != domain.Interrupted && outcome.State != domain.NeedsReconcile {
		outcome = agent.Result(domain.Failed, "The provider did not report a known terminal state.")
	}
	if err := a.db.Finish(journal, r, outcome.State, source, outcome.Detail, artifact, follow); err != nil {
		slog.Error("persist terminal state", "run", r.ID, "error", err)
	}
	if trackQuotaProgress {
		a.onTaskFinished(source, outcome.State)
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
