package workspace

import (
	"context"
	"fmt"
	"strings"

	"kephal/internal/domain"
)

// GitActionOutcome captures the post-operation Git repository state for UI & SQLite sync.
type GitActionOutcome struct {
	Branch   string `json:"branch"`
	Commit   string `json:"commit"`
	Detached bool   `json:"detached,omitempty"`
	Summary  string `json:"summary,omitempty"`
}

func currentGitHeadState(ctx context.Context, dir string) (branch, commit string, detached bool, err error) {
	// Put HEAD before --abbrev-ref so line 0 is the full 40-char SHA and line 1 is the branch name (or "HEAD" if detached).
	out, err := git(ctx, dir, "rev-parse", "HEAD", "--abbrev-ref", "HEAD")
	if err != nil {
		return "", "", false, err
	}
	lines := strings.Split(strings.TrimRight(string(out), "\r\n"), "\n")
	if len(lines) < 2 {
		return "", "", false, fmt.Errorf("unexpected rev-parse output")
	}
	sha := strings.TrimSpace(lines[0])
	abbr := strings.TrimSpace(lines[1])
	if abbr == "HEAD" {
		detached = true
		if len(sha) >= 7 {
			branch = sha[:7]
		} else {
			branch = sha
		}
		return branch, sha, true, nil
	}
	return abbr, sha, false, nil
}

// GitFetch fetches all remotes and prunes deleted remote-tracking refs (JetBrains git4idea Fetch).
func GitFetch(ctx context.Context, dir string) (GitActionOutcome, error) {
	dir = strings.TrimSpace(dir)
	if dir == "" {
		return GitActionOutcome{}, fmt.Errorf("%w: directory is required", domain.ErrInvalid)
	}
	if _, err := git(ctx, dir, "fetch", "--all", "--prune"); err != nil {
		return GitActionOutcome{}, err
	}
	br, sha, det, _ := currentGitHeadState(ctx, dir)
	return GitActionOutcome{Branch: br, Commit: sha, Detached: det, Summary: "Fetched all remotes"}, nil
}

// GitPull pulls upstream changes into the current branch (JetBrains git4idea Pull).
func GitPull(ctx context.Context, dir string) (GitActionOutcome, error) {
	dir = strings.TrimSpace(dir)
	if dir == "" {
		return GitActionOutcome{}, fmt.Errorf("%w: directory is required", domain.ErrInvalid)
	}
	if _, err := git(ctx, dir, "pull"); err != nil {
		return GitActionOutcome{}, err
	}
	br, sha, det, err := currentGitHeadState(ctx, dir)
	if err != nil {
		return GitActionOutcome{}, err
	}
	return GitActionOutcome{Branch: br, Commit: sha, Detached: det, Summary: "Pulled latest changes"}, nil
}

// GitPush pushes the active branch to its configured upstream, or sets origin upstream automatically.
func GitPush(ctx context.Context, dir string) (GitActionOutcome, error) {
	dir = strings.TrimSpace(dir)
	if dir == "" {
		return GitActionOutcome{}, fmt.Errorf("%w: directory is required", domain.ErrInvalid)
	}
	br, sha, det, err := currentGitHeadState(ctx, dir)
	if err != nil {
		return GitActionOutcome{}, err
	}
	if det {
		return GitActionOutcome{}, fmt.Errorf("%w: cannot push while HEAD is detached", domain.ErrInvalid)
	}
	if _, upErr := git(ctx, dir, "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}"); upErr == nil {
		if _, err := git(ctx, dir, "push"); err != nil {
			return GitActionOutcome{}, err
		}
	} else {
		// No upstream tracking branch yet -> push to origin with -u (or first configured remote).
		remote := "origin"
		if remOut, remErr := git(ctx, dir, "remote"); remErr == nil {
			remotes := strings.Fields(string(remOut))
			if len(remotes) == 0 {
				return GitActionOutcome{}, fmt.Errorf("%w: no Git remote configured", domain.ErrInvalid)
			}
			hasOrigin := false
			for _, r := range remotes {
				if r == "origin" {
					hasOrigin = true
					break
				}
			}
			if !hasOrigin {
				remote = remotes[0]
			}
		}
		if _, err := git(ctx, dir, "push", "-u", remote, br); err != nil {
			return GitActionOutcome{}, err
		}
	}
	return GitActionOutcome{Branch: br, Commit: sha, Detached: det, Summary: "Pushed " + br}, nil
}

// GitMerge merges target branch/ref into the current branch (JetBrains "Merge into Current").
func GitMerge(ctx context.Context, dir, target string) (GitActionOutcome, error) {
	dir, target = strings.TrimSpace(dir), strings.TrimSpace(target)
	if dir == "" || !isSafeGitRevision(target) {
		return GitActionOutcome{}, fmt.Errorf("%w: valid target branch is required", domain.ErrInvalid)
	}
	if _, err := git(ctx, dir, "merge", target); err != nil {
		return GitActionOutcome{}, err
	}
	br, sha, det, err := currentGitHeadState(ctx, dir)
	if err != nil {
		return GitActionOutcome{}, err
	}
	return GitActionOutcome{Branch: br, Commit: sha, Detached: det, Summary: "Merged " + target}, nil
}

// GitRebase rebases the current branch onto target (JetBrains "Rebase Current onto Selected").
func GitRebase(ctx context.Context, dir, target string) (GitActionOutcome, error) {
	dir, target = strings.TrimSpace(dir), strings.TrimSpace(target)
	if dir == "" || !isSafeGitRevision(target) {
		return GitActionOutcome{}, fmt.Errorf("%w: valid target branch is required", domain.ErrInvalid)
	}
	if _, err := git(ctx, dir, "rebase", target); err != nil {
		return GitActionOutcome{}, err
	}
	br, sha, det, err := currentGitHeadState(ctx, dir)
	if err != nil {
		return GitActionOutcome{}, err
	}
	return GitActionOutcome{Branch: br, Commit: sha, Detached: det, Summary: "Rebased onto " + target}, nil
}

// GitRenameBranch renames local branch oldName to newName (JetBrains "Rename Branch").
func GitRenameBranch(ctx context.Context, dir, oldName, newName string) (GitActionOutcome, error) {
	dir = strings.TrimSpace(dir)
	oldName = strings.TrimSpace(oldName)
	newName = strings.TrimSpace(newName)
	if dir == "" || !isSafeGitRevision(oldName) || !isSafeGitRevision(newName) {
		return GitActionOutcome{}, fmt.Errorf("%w: valid old and new branch names are required", domain.ErrInvalid)
	}
	if _, err := git(ctx, dir, "check-ref-format", "--branch", newName); err != nil {
		return GitActionOutcome{}, fmt.Errorf("%w: invalid branch name %q", domain.ErrInvalid, newName)
	}
	if _, err := git(ctx, dir, "branch", "-m", oldName, newName); err != nil {
		return GitActionOutcome{}, err
	}
	br, sha, det, err := currentGitHeadState(ctx, dir)
	if err != nil {
		return GitActionOutcome{}, err
	}
	return GitActionOutcome{Branch: br, Commit: sha, Detached: det, Summary: oldName + " → " + newName}, nil
}

// GitDeleteBranch deletes a local branch (safe -d by default, or -D when force is true).
func GitDeleteBranch(ctx context.Context, dir, branch string, force bool) (GitActionOutcome, error) {
	dir, branch = strings.TrimSpace(dir), strings.TrimSpace(branch)
	if dir == "" || !isSafeGitRevision(branch) {
		return GitActionOutcome{}, fmt.Errorf("%w: valid branch name is required", domain.ErrInvalid)
	}
	flag := "-d"
	if force {
		flag = "-D"
	}
	if _, err := git(ctx, dir, "branch", flag, branch); err != nil {
		return GitActionOutcome{}, err
	}
	br, sha, det, err := currentGitHeadState(ctx, dir)
	if err != nil {
		return GitActionOutcome{}, err
	}
	return GitActionOutcome{Branch: br, Commit: sha, Detached: det, Summary: "Deleted " + branch}, nil
}

// GitCheckoutCommit checks out a specific commit hash in detached HEAD mode (JetBrains "Checkout Revision").
func GitCheckoutCommit(ctx context.Context, dir, hash string) (GitActionOutcome, error) {
	dir, hash = strings.TrimSpace(dir), strings.TrimSpace(hash)
	if dir == "" || !isSafeGitRevision(hash) {
		return GitActionOutcome{}, fmt.Errorf("%w: valid commit revision is required", domain.ErrInvalid)
	}
	if _, err := git(ctx, dir, "checkout", "--detach", hash); err != nil {
		return GitActionOutcome{}, err
	}
	br, sha, det, err := currentGitHeadState(ctx, dir)
	if err != nil {
		return GitActionOutcome{}, err
	}
	return GitActionOutcome{Branch: br, Commit: sha, Detached: det, Summary: "Detached at " + br}, nil
}

// GitCherryPick applies the changes from commit hash onto the current branch (JetBrains "Cherry-Pick").
func GitCherryPick(ctx context.Context, dir, hash string) (GitActionOutcome, error) {
	dir, hash = strings.TrimSpace(dir), strings.TrimSpace(hash)
	if dir == "" || !isSafeGitRevision(hash) {
		return GitActionOutcome{}, fmt.Errorf("%w: valid commit revision is required", domain.ErrInvalid)
	}
	if _, err := git(ctx, dir, "cherry-pick", hash); err != nil {
		return GitActionOutcome{}, err
	}
	br, sha, det, err := currentGitHeadState(ctx, dir)
	if err != nil {
		return GitActionOutcome{}, err
	}
	return GitActionOutcome{Branch: br, Commit: sha, Detached: det, Summary: "Cherry-picked " + shortCommit(hash)}, nil
}

// GitRevertCommit creates a new commit inverting the specified commit (JetBrains "Revert Commit").
func GitRevertCommit(ctx context.Context, dir, hash string) (GitActionOutcome, error) {
	dir, hash = strings.TrimSpace(dir), strings.TrimSpace(hash)
	if dir == "" || !isSafeGitRevision(hash) {
		return GitActionOutcome{}, fmt.Errorf("%w: valid commit revision is required", domain.ErrInvalid)
	}
	// Detect merge commit (requires -m 1 to revert against first parent, matching IntelliJ).
	args := []string{"revert", "--no-edit"}
	if parOut, parErr := git(ctx, dir, "rev-list", "--parents", "-n", "1", hash); parErr == nil {
		if len(strings.Fields(string(parOut))) > 2 {
			args = append(args, "-m", "1")
		}
	}
	args = append(args, hash)
	if _, err := git(ctx, dir, args...); err != nil {
		return GitActionOutcome{}, err
	}
	br, sha, det, err := currentGitHeadState(ctx, dir)
	if err != nil {
		return GitActionOutcome{}, err
	}
	return GitActionOutcome{Branch: br, Commit: sha, Detached: det, Summary: "Reverted " + shortCommit(hash)}, nil
}

// GitReset resets the current branch to target using soft, mixed, or hard mode
// (JetBrains "Reset Current Branch to Here" and "Undo Commit").
func GitReset(ctx context.Context, dir, target, mode string) (GitActionOutcome, error) {
	dir = strings.TrimSpace(dir)
	target = strings.TrimSpace(target)
	mode = strings.ToLower(strings.TrimSpace(mode))
	if dir == "" || !isSafeGitRevision(target) {
		return GitActionOutcome{}, fmt.Errorf("%w: valid reset target is required", domain.ErrInvalid)
	}
	var modeFlag string
	switch mode {
	case "soft":
		modeFlag = "--soft"
	case "", "mixed":
		modeFlag = "--mixed"
		mode = "mixed"
	case "hard":
		modeFlag = "--hard"
	default:
		return GitActionOutcome{}, fmt.Errorf("%w: unsupported reset mode %q", domain.ErrInvalid, mode)
	}
	if _, err := git(ctx, dir, "reset", modeFlag, target); err != nil {
		return GitActionOutcome{}, err
	}
	br, sha, det, err := currentGitHeadState(ctx, dir)
	if err != nil {
		return GitActionOutcome{}, err
	}
	return GitActionOutcome{Branch: br, Commit: sha, Detached: det, Summary: fmt.Sprintf("Reset (%s) to %s", mode, shortCommit(sha))}, nil
}

// GitAmendMessage rewrites the HEAD commit message (JetBrains "Edit Commit Message").
func GitAmendMessage(ctx context.Context, dir, message string) (GitActionOutcome, error) {
	dir = strings.TrimSpace(dir)
	message = strings.TrimSpace(message)
	if dir == "" || message == "" {
		return GitActionOutcome{}, fmt.Errorf("%w: commit message is required", domain.ErrInvalid)
	}
	if _, err := git(ctx, dir, "commit", "--amend", "--only", "-m", message); err != nil {
		return GitActionOutcome{}, err
	}
	br, sha, det, err := currentGitHeadState(ctx, dir)
	if err != nil {
		return GitActionOutcome{}, err
	}
	return GitActionOutcome{Branch: br, Commit: sha, Detached: det, Summary: "Updated commit message"}, nil
}

// GitCreateTag creates a lightweight tag pointing at hash (JetBrains "New Tag").
func GitCreateTag(ctx context.Context, dir, tagName, hash string) (GitActionOutcome, error) {
	dir = strings.TrimSpace(dir)
	tagName = strings.TrimSpace(tagName)
	hash = strings.TrimSpace(hash)
	if dir == "" || !isSafeGitRevision(tagName) || !isSafeGitRevision(hash) {
		return GitActionOutcome{}, fmt.Errorf("%w: valid tag name and commit hash are required", domain.ErrInvalid)
	}
	if _, err := git(ctx, dir, "check-ref-format", "refs/tags/"+tagName); err != nil {
		return GitActionOutcome{}, fmt.Errorf("%w: invalid tag name %q", domain.ErrInvalid, tagName)
	}
	if _, err := git(ctx, dir, "tag", tagName, hash); err != nil {
		return GitActionOutcome{}, err
	}
	br, sha, det, _ := currentGitHeadState(ctx, dir)
	return GitActionOutcome{Branch: br, Commit: sha, Detached: det, Summary: "Created tag " + tagName}, nil
}

// GitDeleteTag removes a local tag (JetBrains "Delete Tag").
func GitDeleteTag(ctx context.Context, dir, tagName string) (GitActionOutcome, error) {
	dir, tagName = strings.TrimSpace(dir), strings.TrimSpace(tagName)
	if dir == "" || !isSafeGitRevision(tagName) {
		return GitActionOutcome{}, fmt.Errorf("%w: valid tag name is required", domain.ErrInvalid)
	}
	if _, err := git(ctx, dir, "tag", "-d", tagName); err != nil {
		return GitActionOutcome{}, err
	}
	br, sha, det, _ := currentGitHeadState(ctx, dir)
	return GitActionOutcome{Branch: br, Commit: sha, Detached: det, Summary: "Deleted tag " + tagName}, nil
}

// GitRestoreFileFromCommit restores a file in the working tree to its content at commit hash
// (JetBrains "Get / Revert File from Commit").
func GitRestoreFileFromCommit(ctx context.Context, dir, hash, relPath string) (GitActionOutcome, error) {
	dir = strings.TrimSpace(dir)
	hash = strings.TrimSpace(hash)
	relPath = strings.TrimSpace(relPath)
	if dir == "" || !isSafeGitRevision(hash) || relPath == "" || strings.HasPrefix(relPath, "-") {
		return GitActionOutcome{}, fmt.Errorf("%w: valid commit and file path are required", domain.ErrInvalid)
	}
	if _, err := git(ctx, dir, "checkout", hash, "--", relPath); err != nil {
		return GitActionOutcome{}, err
	}
	br, sha, det, _ := currentGitHeadState(ctx, dir)
	return GitActionOutcome{Branch: br, Commit: sha, Detached: det, Summary: "Restored " + relPath}, nil
}

func shortCommit(h string) string {
	h = strings.TrimSpace(h)
	if len(h) > 7 {
		return h[:7]
	}
	return h
}
