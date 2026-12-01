package app

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/store"
	"kephal/internal/workspace"
)

type DelegateParams struct {
	SourceThreadID, TargetThreadID  string
	Title, Request, Contract, Check string
	WakeSource                      bool
	Review                          bool
	ReviewerModel                   string
}

type TaskParams struct{ ID string }

func (a *App) delegate(ctx context.Context, commandID string, p DelegateParams, commit commitCommand) (any, error) {
	p.Title = strings.TrimSpace(p.Title)
	p.Request = strings.TrimSpace(p.Request)
	p.Check = strings.TrimSpace(p.Check)
	if len(p.Title) == 0 || len(p.Title) > 240 || len(p.Request) == 0 || len(p.Request) > 10<<10 ||
		len(p.Contract) > 12<<10 || len(p.Check) == 0 || len(p.Check) > 4<<10 || len(p.ReviewerModel) > 128 {
		return nil, fmt.Errorf("%w: supply a title, requirements, and a verification command", domain.ErrInvalid)
	}
	source, err := a.db.Thread(p.SourceThreadID)
	if err != nil {
		return nil, err
	}
	target, err := a.db.Thread(p.TargetThreadID)
	if err != nil {
		return nil, err
	}
	localReview := p.Review && source.ID == target.ID && source.Runtime == "codex"
	if (source.ProjectID == target.ProjectID && !localReview) || source.TaskID != "" || target.TaskID != "" {
		return nil, fmt.Errorf("%w: choose ordinary sessions in two different projects", domain.ErrInvalid)
	}
	project, err := a.db.Project(target.ProjectID)
	if err != nil {
		return nil, err
	}
	if !project.HasGitBaseline() || !target.HasGitBaseline() {
		return nil, fmt.Errorf("%w: cross-project delegation requires a Git repository with an initial commit", domain.ErrInvalid)
	}
	project.BaseCommit = target.BaseCommit
	project.WorkspaceMode = domain.WorkspaceWorktree
	id := domain.Digest([]byte("task/" + commandID))[:24]
	worker := domain.Thread{ID: domain.Digest([]byte("worker/" + commandID))[:24], ProjectID: target.ProjectID,
		Title: p.Title, Runtime: target.Runtime, Model: target.Model, TaskID: id, PermissionMode: target.PermissionMode, Effort: target.Effort}
	var reviewer domain.Thread
	if p.Review {
		if target.Runtime != "codex" || a.adapters["claude"] == nil {
			return nil, fmt.Errorf("%w: Claude supervision requires a Codex worker", domain.ErrInvalid)
		}
		dir := filepath.Join(a.dataDir, "reviewers", id)
		if err := os.MkdirAll(dir, 0700); err != nil {
			return nil, err
		}
		reviewer = domain.Thread{ID: domain.Digest([]byte("reviewer/" + commandID))[:24], ProjectID: target.ProjectID,
			Title: p.Title + " / Review", Runtime: "claude", Model: strings.TrimSpace(p.ReviewerModel),
			TaskID: id, Worktree: dir, Role: "reviewer"}
	}
	setup, stop := context.WithTimeout(ctx, 30*time.Second)
	defer stop()
	if err := workspace.Prepare(setup, a.dataDir, project, &worker); err != nil {
		return nil, err
	}
	task := domain.Task{ID: id, Title: p.Title, Request: p.Request, Contract: p.Contract, Check: p.Check,
		SourceThreadID: source.ID, TargetThreadID: target.ID, WorkerThreadID: worker.ID, WakeSource: p.WakeSource}
	prompt := "Implement the following project handoff in this isolated worktree. Keep changes uncommitted for review.\n\n" +
		p.Title + "\n\n" + p.Request
	if p.Contract != "" {
		task.ContractDigest = domain.Digest([]byte(p.Contract))
		prompt += "\n\nFrozen contract, revision 1. SHA-256 " + task.ContractDigest + "\n\n" + p.Contract
	}
	prompt += "\n\nVerification command requested by the user: " + p.Check
	return commit(func(c *store.Command) (any, error) { return c.CreateTask(task, worker, reviewer, prompt) })
}

func (a *App) acceptTask(ctx context.Context, id string, commit commitCommand) (any, error) {
	task, err := a.db.Task(id)
	if err != nil {
		return nil, err
	}
	if task.State != domain.TaskReady {
		return nil, domain.ErrConflict
	}
	if task.ReviewerThreadID != "" {
		review, err := a.db.Review(task.ReviewID)
		if err != nil || review.Verdict.Decision != "accepted" || review.Attempt != task.Attempt ||
			review.SnapshotID != task.SnapshotID || review.EvidenceID != task.EvidenceID {
			return nil, fmt.Errorf("%w: the current snapshot has no accepted review", domain.ErrConflict)
		}
	}
	t, err := a.db.Thread(task.WorkerThreadID)
	if err != nil {
		return nil, err
	}
	if locked, err := a.db.IsLeased(t.ID); err != nil || locked {
		if err != nil {
			return nil, err
		}
		return nil, domain.ErrConflict
	}
	artifact, err := a.db.Artifact(task.EvidenceID)
	if err != nil {
		return nil, err
	}
	b, err := workspace.LoadArtifact(a.dataDir, artifact)
	if err != nil {
		return nil, err
	}
	var evidence verification
	if artifact.Kind != "verification" || json.Unmarshal(b, &evidence) != nil || !evidence.Passed || evidence.FinalDigest == "" {
		return nil, fmt.Errorf("the task has no valid verification evidence")
	}
	ctx, stop := context.WithTimeout(ctx, 15*time.Second)
	defer stop()
	snapshot, err := workspace.Capture(ctx, t)
	if err != nil {
		return nil, err
	}
	stale := fingerprint(snapshot) != evidence.FinalDigest
	return commit(func(c *store.Command) (any, error) { return c.AcceptTask(task.ID, task.EvidenceID, stale) })
}
