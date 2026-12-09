package workspace

import (
	"context"
	"fmt"
	"path/filepath"
	"strings"

	"kephal/internal/domain"
)

// GitBranchInfo describes a local or remote Git branch for a repository or worktree.
type GitBranchInfo struct {
	Name     string `json:"name"`
	Current  bool   `json:"current,omitempty"`
	Remote   bool   `json:"remote,omitempty"`
	Upstream string `json:"upstream,omitempty"`
	Commit   string `json:"commit,omitempty"`
	Worktree string `json:"worktree,omitempty"`
}

// GitBranchesResult holds the inspected Git branch inventory for a working directory.
type GitBranchesResult struct {
	Dir      string          `json:"dir"`
	Current  string          `json:"current"`
	Detached bool            `json:"detached,omitempty"`
	Commit   string          `json:"commit,omitempty"`
	Branches []GitBranchInfo `json:"branches"`
}

// ListBranches inspects local and un-tracked remote Git branches for dir, sorted by most recent commit.
func ListBranches(ctx context.Context, dir string) (GitBranchesResult, error) {
	dir = strings.TrimSpace(dir)
	if dir == "" {
		return GitBranchesResult{}, fmt.Errorf("%w: directory is required", domain.ErrInvalid)
	}
	res := GitBranchesResult{Dir: dir}
	if _, err := git(ctx, dir, "rev-parse", "--show-toplevel"); err != nil {
		return res, fmt.Errorf("%w: directory is not a Git repository", domain.ErrInvalid)
	}

	headOut, err := git(ctx, dir, "rev-parse", "--abbrev-ref", "HEAD")
	if err != nil {
		return res, err
	}
	cur := strings.TrimSpace(string(headOut))
	if cur == "HEAD" {
		res.Detached = true
		if shortSHA, shaErr := git(ctx, dir, "rev-parse", "--short", "HEAD"); shaErr == nil {
			res.Commit = strings.TrimSpace(string(shortSHA))
			res.Current = res.Commit
		}
	} else {
		res.Current = cur
		if shortSHA, shaErr := git(ctx, dir, "rev-parse", "--short", "HEAD"); shaErr == nil {
			res.Commit = strings.TrimSpace(string(shortSHA))
		}
	}

	// Detect branches checked out in other linked worktrees so the UI can surface them clearly.
	dirKey := PathKey(cleanRealPath(dir))
	otherWorktreeBranch := parseOtherWorktreeBranches(ctx, dir, dirKey)

	out, err := git(ctx, dir, "for-each-ref", "--sort=-committerdate",
		"--format=%(refname)\t%(refname:short)\t%(upstream:short)\t%(objectname:short)\t%(HEAD)",
		"refs/heads", "refs/remotes")
	if err != nil {
		return res, err
	}

	var locals []GitBranchInfo
	var remotes []GitBranchInfo
	localSet := make(map[string]bool)

	for _, line := range strings.Split(strings.TrimRight(string(out), "\r\n"), "\n") {
		if line == "" {
			continue
		}
		parts := strings.Split(line, "\t")
		if len(parts) < 2 {
			continue
		}
		fullRef := strings.TrimSpace(parts[0])
		shortName := strings.TrimSpace(parts[1])
		upstream := ""
		if len(parts) > 2 {
			upstream = strings.TrimSpace(parts[2])
		}
		commit := ""
		if len(parts) > 3 {
			commit = strings.TrimSpace(parts[3])
		}
		headMark := ""
		if len(parts) > 4 {
			headMark = strings.TrimSpace(parts[4])
		}
		if shortName == "" {
			continue
		}
		if strings.HasPrefix(fullRef, "refs/heads/") {
			isCur := headMark == "*" || (!res.Detached && shortName == res.Current)
			localSet[shortName] = true
			locals = append(locals, GitBranchInfo{
				Name:     shortName,
				Current:  isCur,
				Remote:   false,
				Upstream: upstream,
				Commit:   commit,
				Worktree: otherWorktreeBranch[shortName],
			})
		} else if strings.HasPrefix(fullRef, "refs/remotes/") {
			// Skip symbolic remote HEAD pointers like "origin/HEAD" or bare remote names without slash.
			if strings.HasSuffix(shortName, "/HEAD") || !strings.Contains(shortName, "/") {
				continue
			}
			remotes = append(remotes, GitBranchInfo{
				Name:   shortName,
				Remote: true,
				Commit: commit,
			})
		}
	}

	// Pin the active local branch to the very top for instant scanning.
	ordered := make([]GitBranchInfo, 0, len(locals)+len(remotes))
	for _, b := range locals {
		if b.Current {
			ordered = append(ordered, b)
		}
	}
	for _, b := range locals {
		if !b.Current {
			ordered = append(ordered, b)
		}
	}
	// Include remote branches that do not already have a matching local branch name.
	for _, b := range remotes {
		_, bare, ok := strings.Cut(b.Name, "/")
		if ok && localSet[bare] {
			continue
		}
		ordered = append(ordered, b)
	}
	res.Branches = ordered
	return res, nil
}

// CheckoutBranch switches dir to the requested local, remote-tracking, or newly created branch,
// returning the resolved active branch name and full HEAD commit SHA.
func CheckoutBranch(ctx context.Context, dir, branch string, create, remote bool) (branchName, commit string, err error) {
	return CheckoutBranchAt(ctx, dir, branch, "", create, remote)
}

// CheckoutBranchAt switches dir to branch, optionally creating it at startPoint (e.g. a commit hash).
func CheckoutBranchAt(ctx context.Context, dir, branch, startPoint string, create, remote bool) (branchName, commit string, err error) {
	dir = strings.TrimSpace(dir)
	branch = strings.TrimSpace(branch)
	startPoint = strings.TrimSpace(startPoint)
	if dir == "" {
		return "", "", fmt.Errorf("%w: directory is required", domain.ErrInvalid)
	}
	if branch == "" || strings.HasPrefix(branch, "-") {
		return "", "", fmt.Errorf("%w: invalid branch name %q", domain.ErrInvalid, branch)
	}
	if startPoint != "" && !isSafeGitRevision(startPoint) {
		return "", "", fmt.Errorf("%w: invalid start point %q", domain.ErrInvalid, startPoint)
	}
	if create {
		if _, err := git(ctx, dir, "check-ref-format", "--branch", branch); err != nil {
			return "", "", fmt.Errorf("%w: invalid branch name %q", domain.ErrInvalid, branch)
		}
		args := []string{"checkout", "-b", branch}
		if startPoint != "" {
			args = append(args, startPoint)
		}
		if _, err := git(ctx, dir, args...); err != nil {
			return "", "", err
		}
	} else if remote {
		_, bare, hasSlash := strings.Cut(branch, "/")
		if !hasSlash || bare == "" {
			return "", "", fmt.Errorf("%w: invalid remote branch %q", domain.ErrInvalid, branch)
		}
		// If a local branch with the short name already exists, switch to it directly;
		// otherwise create a tracking local branch from the remote ref.
		if _, refErr := git(ctx, dir, "show-ref", "--verify", "--quiet", "refs/heads/"+bare); refErr == nil {
			if _, err := git(ctx, dir, "checkout", bare); err != nil {
				return "", "", err
			}
		} else {
			if _, err := git(ctx, dir, "checkout", "--track", branch); err != nil {
				return "", "", err
			}
		}
	} else {
		if _, err := git(ctx, dir, "checkout", branch); err != nil {
			return "", "", err
		}
	}

	curOut, err := git(ctx, dir, "rev-parse", "--abbrev-ref", "HEAD")
	if err != nil {
		return "", "", err
	}
	headOut, err := git(ctx, dir, "rev-parse", "HEAD")
	if err != nil {
		return "", "", err
	}
	return strings.TrimSpace(string(curOut)), strings.TrimSpace(string(headOut)), nil
}

func cleanRealPath(dir string) string {
	clean := filepath.Clean(dir)
	if eval, err := filepath.EvalSymlinks(clean); err == nil {
		return filepath.Clean(eval)
	}
	return clean
}

func parseOtherWorktreeBranches(ctx context.Context, dir, curDirKey string) map[string]string {
	out, err := git(ctx, dir, "worktree", "list", "--porcelain")
	if err != nil {
		return nil
	}
	res := make(map[string]string)
	var wtPath string
	for _, rawLine := range strings.Split(string(out), "\n") {
		line := strings.TrimSpace(rawLine)
		switch {
		case strings.HasPrefix(line, "worktree "):
			wtPath = strings.TrimSpace(strings.TrimPrefix(line, "worktree "))
		case strings.HasPrefix(line, "branch refs/heads/"):
			br := strings.TrimSpace(strings.TrimPrefix(line, "branch refs/heads/"))
			if br != "" && wtPath != "" && PathKey(cleanRealPath(wtPath)) != curDirKey {
				res[br] = wtPath
			}
		case line == "":
			wtPath = ""
		}
	}
	return res
}
