package app

import (
	"context"
	"fmt"
	"path/filepath"
	"strings"
	"time"

	"kephal/internal/domain"
	"kephal/internal/ipc"
	"kephal/internal/store"
	"kephal/internal/workspace"
)

// GitBranchesParams identifies the thread worktree or project directory to list Git branches for.
type GitBranchesParams struct {
	ThreadID  string `json:"ThreadID,omitempty"`
	ProjectID string `json:"ProjectID,omitempty"`
}

// GitCheckoutParams requests switching (or creating) a Git branch in a thread worktree or project checkout.
type GitCheckoutParams struct {
	ThreadID   string `json:"ThreadID,omitempty"`
	ProjectID  string `json:"ProjectID,omitempty"`
	Branch     string `json:"Branch"`
	StartPoint string `json:"StartPoint,omitempty"`
	Create     bool   `json:"Create,omitempty"`
	Remote     bool   `json:"Remote,omitempty"`
}

// GitLogParams requests structured Git commit history for a thread worktree or project checkout.
type GitLogParams struct {
	ThreadID        string `json:"ThreadID,omitempty"`
	ProjectID       string `json:"ProjectID,omitempty"`
	Branch          string `json:"Branch,omitempty"`
	Query           string `json:"Query,omitempty"`
	FirstParent     bool   `json:"FirstParent,omitempty"`
	IncludeBranches bool   `json:"IncludeBranches,omitempty"`
	Limit           int    `json:"Limit,omitempty"`
	Skip            int    `json:"Skip,omitempty"`
}

// GitActionParams executes a JetBrains git4idea-style repository, branch, or commit action.
type GitActionParams struct {
	ThreadID  string `json:"ThreadID,omitempty"`
	ProjectID string `json:"ProjectID,omitempty"`
	Action    string `json:"Action"` // fetch|pull|push|merge|rebase|rename_branch|delete_branch|checkout_commit|cherry_pick|revert|reset|amend|undo_commit|create_tag|delete_tag|restore_file
	Target    string `json:"Target,omitempty"`
	NewName   string `json:"NewName,omitempty"`
	Mode      string `json:"Mode,omitempty"` // soft|mixed|hard (for reset)
	Message   string `json:"Message,omitempty"`
	Path      string `json:"Path,omitempty"`
	Force     bool   `json:"Force,omitempty"`
}

// GitActionResult summarizes a completed Git action and resulting HEAD state.
type GitActionResult struct {
	Dir      string `json:"dir"`
	Branch   string `json:"branch"`
	Commit   string `json:"commit"`
	Detached bool   `json:"detached,omitempty"`
	Summary  string `json:"summary,omitempty"`
}

// GitCommitDetailParams requests full metadata and changed files for a specific commit hash.
type GitCommitDetailParams struct {
	ThreadID  string `json:"ThreadID,omitempty"`
	ProjectID string `json:"ProjectID,omitempty"`
	Hash      string `json:"Hash"`
}

// GitCommitDiffParams requests the before/after diff of a single file within a specific commit.
type GitCommitDiffParams struct {
	ThreadID  string `json:"ThreadID,omitempty"`
	ProjectID string `json:"ProjectID,omitempty"`
	Hash      string `json:"Hash"`
	Path      string `json:"Path"`
	OldPath   string `json:"OldPath,omitempty"`
}

// GitCheckoutResult summarizes the completed Git branch switch.
type GitCheckoutResult struct {
	Dir    string `json:"dir"`
	Branch string `json:"branch"`
	Commit string `json:"commit"`
}

func (a *App) listGitBranches(ctx context.Context, req ipc.Request) (workspace.GitBranchesResult, error) {
	p, err := params[GitBranchesParams](req)
	if err != nil {
		return workspace.GitBranchesResult{}, err
	}
	t, _, err := a.resolveWorkspaceTarget(p.ThreadID, p.ProjectID)
	if err != nil {
		return workspace.GitBranchesResult{}, err
	}
	ioCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	return workspace.ListBranches(ioCtx, t.Worktree)
}

func (a *App) listGitLog(ctx context.Context, req ipc.Request) (workspace.GitLogResult, error) {
	p, err := params[GitLogParams](req)
	if err != nil {
		return workspace.GitLogResult{}, err
	}
	t, _, err := a.resolveWorkspaceTarget(p.ThreadID, p.ProjectID)
	if err != nil {
		return workspace.GitLogResult{}, err
	}
	ioCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	return workspace.ListLog(ioCtx, t.Worktree, workspace.GitLogOptions{
		Branch:          p.Branch,
		Query:           p.Query,
		FirstParent:     p.FirstParent,
		IncludeBranches: p.IncludeBranches,
		Limit:           p.Limit,
		Skip:            p.Skip,
	})
}

func (a *App) inspectGitCommit(ctx context.Context, req ipc.Request) (workspace.GitCommitDetail, error) {
	p, err := params[GitCommitDetailParams](req)
	if err != nil {
		return workspace.GitCommitDetail{}, err
	}
	t, _, err := a.resolveWorkspaceTarget(p.ThreadID, p.ProjectID)
	if err != nil {
		return workspace.GitCommitDetail{}, err
	}
	ioCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	return workspace.InspectCommit(ioCtx, t.Worktree, p.Hash)
}

func (a *App) gitCommitFileDiff(ctx context.Context, req ipc.Request) (workspace.FileDiff, error) {
	p, err := params[GitCommitDiffParams](req)
	if err != nil {
		return workspace.FileDiff{}, err
	}
	t, _, err := a.resolveWorkspaceTarget(p.ThreadID, p.ProjectID)
	if err != nil {
		return workspace.FileDiff{}, err
	}
	ioCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	return workspace.CommitFileDiff(ioCtx, t.Worktree, p.Hash, p.Path, p.OldPath)
}

func (a *App) checkoutGitBranch(ctx context.Context, p GitCheckoutParams, commit commitCommand) (any, error) {
	t, isThread, err := a.resolveWorkspaceTarget(p.ThreadID, p.ProjectID)
	if err != nil {
		return nil, err
	}
	if isThread {
		locked, err := a.db.IsLeased(t.ID)
		if err != nil {
			return nil, err
		}
		if locked {
			return nil, fmt.Errorf("%w: wait for the active run to finish before switching branches", domain.ErrConflict)
		}
	}
	ioCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	branch, sha, err := workspace.CheckoutBranchAt(ioCtx, t.Worktree, p.Branch, p.StartPoint, p.Create, p.Remote)
	if err != nil {
		return nil, err
	}
	targetKey := canonicalPathKey(t.Worktree)
	matchDir := func(dir string) bool {
		if strings.TrimSpace(dir) == "" {
			return false
		}
		return canonicalPathKey(dir) == targetKey
	}
	targetThreadID := ""
	if isThread {
		targetThreadID = t.ID
	}
	res := GitCheckoutResult{
		Dir:    t.Worktree,
		Branch: branch,
		Commit: sha,
	}
	return commit(func(c *store.Command) (any, error) {
		if err := c.SyncWorkspaceBranch(t.ProjectID, targetThreadID, branch, sha, matchDir); err != nil {
			return nil, err
		}
		return res, nil
	})
}

// runRemoteGitSync executes network-bound fetch/push outside a.mu so slow remotes never block concurrent runs.
func (a *App) runRemoteGitSync(ctx context.Context, req ipc.Request) (GitActionResult, error) {
	p, err := params[GitActionParams](req)
	if err != nil {
		return GitActionResult{}, err
	}
	t, _, err := a.resolveWorkspaceTarget(p.ThreadID, p.ProjectID)
	if err != nil {
		return GitActionResult{}, err
	}
	ioCtx, cancel := context.WithTimeout(ctx, 45*time.Second)
	defer cancel()
	var out workspace.GitActionOutcome
	switch strings.ToLower(strings.TrimSpace(p.Action)) {
	case "fetch":
		out, err = workspace.GitFetch(ioCtx, t.Worktree)
	case "push":
		out, err = workspace.GitPush(ioCtx, t.Worktree)
	default:
		return GitActionResult{}, fmt.Errorf("%w: unsupported sync action %q", domain.ErrInvalid, p.Action)
	}
	if err != nil {
		return GitActionResult{}, err
	}
	return GitActionResult{
		Dir:      t.Worktree,
		Branch:   out.Branch,
		Commit:   out.Commit,
		Detached: out.Detached,
		Summary:  out.Summary,
	}, nil
}

func (a *App) runGitAction(ctx context.Context, p GitActionParams, commit commitCommand) (any, error) {
	t, isThread, err := a.resolveWorkspaceTarget(p.ThreadID, p.ProjectID)
	if err != nil {
		return nil, err
	}
	action := strings.ToLower(strings.TrimSpace(p.Action))
	// Guard mutations that modify HEAD, refs, or working tree while an agent run holds the thread lease.
	if isThread && action != "fetch" && action != "push" && action != "create_tag" && action != "delete_tag" {
		locked, err := a.db.IsLeased(t.ID)
		if err != nil {
			return nil, err
		}
		if locked {
			return nil, fmt.Errorf("%w: wait for the active run to finish before running Git operations", domain.ErrConflict)
		}
	}

	timeout := 20 * time.Second
	if action == "fetch" || action == "pull" || action == "push" {
		timeout = 45 * time.Second
	}
	ioCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	var out workspace.GitActionOutcome
	switch action {
	case "fetch":
		out, err = workspace.GitFetch(ioCtx, t.Worktree)
	case "pull":
		out, err = workspace.GitPull(ioCtx, t.Worktree)
	case "push":
		out, err = workspace.GitPush(ioCtx, t.Worktree)
	case "merge":
		out, err = workspace.GitMerge(ioCtx, t.Worktree, p.Target)
	case "rebase":
		out, err = workspace.GitRebase(ioCtx, t.Worktree, p.Target)
	case "rename_branch":
		out, err = workspace.GitRenameBranch(ioCtx, t.Worktree, p.Target, p.NewName)
	case "delete_branch":
		out, err = workspace.GitDeleteBranch(ioCtx, t.Worktree, p.Target, p.Force)
	case "checkout_commit":
		out, err = workspace.GitCheckoutCommit(ioCtx, t.Worktree, p.Target)
	case "cherry_pick":
		out, err = workspace.GitCherryPick(ioCtx, t.Worktree, p.Target)
	case "revert":
		out, err = workspace.GitRevertCommit(ioCtx, t.Worktree, p.Target)
	case "reset":
		out, err = workspace.GitReset(ioCtx, t.Worktree, p.Target, p.Mode)
	case "amend":
		out, err = workspace.GitAmendMessage(ioCtx, t.Worktree, p.Message)
	case "undo_commit":
		out, err = workspace.GitReset(ioCtx, t.Worktree, "HEAD~1", "soft")
	case "create_tag":
		out, err = workspace.GitCreateTag(ioCtx, t.Worktree, p.NewName, p.Target)
	case "delete_tag":
		out, err = workspace.GitDeleteTag(ioCtx, t.Worktree, p.Target)
	case "restore_file":
		out, err = workspace.GitRestoreFileFromCommit(ioCtx, t.Worktree, p.Target, p.Path)
	default:
		return nil, fmt.Errorf("%w: unsupported git action %q", domain.ErrInvalid, p.Action)
	}
	if err != nil {
		return nil, err
	}

	targetKey := canonicalPathKey(t.Worktree)
	matchDir := func(dir string) bool {
		if strings.TrimSpace(dir) == "" {
			return false
		}
		return canonicalPathKey(dir) == targetKey
	}
	targetThreadID := ""
	if isThread {
		targetThreadID = t.ID
	}
	res := GitActionResult{
		Dir:      t.Worktree,
		Branch:   out.Branch,
		Commit:   out.Commit,
		Detached: out.Detached,
		Summary:  out.Summary,
	}
	return commit(func(c *store.Command) (any, error) {
		if out.Branch != "" && out.Commit != "" {
			if err := c.SyncWorkspaceBranch(t.ProjectID, targetThreadID, out.Branch, out.Commit, matchDir); err != nil {
				return nil, err
			}
		}
		return res, nil
	})
}

func canonicalPathKey(dir string) string {
	clean := filepath.Clean(strings.TrimSpace(dir))
	if eval, err := filepath.EvalSymlinks(clean); err == nil {
		clean = filepath.Clean(eval)
	}
	return workspace.PathKey(clean)
}
