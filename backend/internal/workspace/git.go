package workspace

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"time"

	"kephal/internal/domain"
	"kephal/internal/platform"
)

const gitOutputLimit = 6 << 20

var errGitOutputLimit = errors.New("git output exceeds the display limit")

func git(ctx context.Context, dir string, args ...string) ([]byte, error) {
	exe, err := platform.FindExecutable("git")
	if err != nil {
		return nil, err
	}
	cmd := exec.CommandContext(ctx, exe, append([]string{"-c", "core.quotepath=false", "-C", dir}, args...)...)
	cmd.Env = removeGitOverrides(cmd.Environ())
	cmd.WaitDelay = 2 * time.Second
	platform.Hide(cmd)
	var output, stderr bytes.Buffer
	stdout := &boundedWriter{Writer: &output, remaining: gitOutputLimit}
	cmd.Stdout = stdout
	cmd.Stderr = &boundedWriter{Writer: &stderr, remaining: 8 << 10, discardOverflow: true}
	if err := cmd.Run(); err != nil {
		if stdout.exceeded {
			// When boundedWriter returns errGitOutputLimit, os/exec closes the stdout pipe
			// and git may exit with SIGPIPE ("signal: broken pipe") before Wait() inspects
			// the stdout copy error. Surface errGitOutputLimit deterministically so callers
			// can fall back (e.g. drop --binary or switch to --stat).
			return nil, fmt.Errorf("git %s: %w", args[0], errGitOutputLimit)
		}
		if stderr.Len() != 0 {
			return nil, fmt.Errorf("git %s: %s", args[0], strings.TrimSpace(stderr.String()))
		}
		return nil, fmt.Errorf("git %s: %w", args[0], err)
	}
	return output.Bytes(), nil
}

func removeGitOverrides(env []string) []string {
	out := make([]string, 0, len(env)+2)
	for _, value := range env {
		key, _, _ := strings.Cut(value, "=")
		switch strings.ToUpper(key) {
		case "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_PREFIX",
			"GIT_CONFIG_COUNT", "GIT_CONFIG_PARAMETERS", "GIT_CEILING_DIRECTORIES", "OSC7577_TOKEN":
			continue
		}
		out = append(out, value)
	}
	return append(out, "GIT_OPTIONAL_LOCKS=0", "GIT_TERMINAL_PROMPT=0")
}

type boundedWriter struct {
	io.Writer
	remaining       int
	exceeded        bool
	discardOverflow bool
}

func (b *boundedWriter) Write(p []byte) (int, error) {
	if len(p) <= b.remaining {
		b.remaining -= len(p)
		return b.Writer.Write(p)
	}
	b.exceeded = true
	if b.discardOverflow {
		if b.remaining > 0 {
			_, _ = b.Writer.Write(p[:b.remaining])
			b.remaining = 0
		}
		return len(p), nil
	}
	return 0, errGitOutputLimit
}

func PathKey(path string) string {
	if runtime.GOOS == "windows" {
		return strings.ToLower(path)
	}
	return path
}

func Import(ctx context.Context, path string) (domain.Project, error) {
	var p domain.Project
	if strings.TrimSpace(path) == "" {
		return p, fmt.Errorf("%w: select a project directory", domain.ErrInvalid)
	}
	dir, err := filepath.Abs(path)
	if err != nil {
		return p, err
	}
	dir, err = filepath.EvalSymlinks(dir)
	if err != nil {
		return p, err
	}
	info, err := os.Stat(dir)
	if err != nil {
		return p, err
	}
	if !info.IsDir() {
		return p, fmt.Errorf("%w: project must be a directory", domain.ErrInvalid)
	}
	root, err := git(ctx, dir, "rev-parse", "--show-toplevel")
	if err != nil {
		// Allow importing plain non-Git directories directly without requiring git init.
		return domain.Project{
			ID:   domain.ID(),
			Name: filepath.Base(dir),
			Path: dir,
		}, nil
	}
	gitRoot := filepath.Clean(filepath.FromSlash(strings.TrimRight(string(root), "\r\n")))
	gitRoot, err = filepath.EvalSymlinks(gitRoot)
	if err != nil {
		return p, err
	}
	head, err := git(ctx, gitRoot, "rev-parse", "--verify", "HEAD^{commit}")
	if err != nil {
		// Git repository exists but has no commits yet: allow opening in plain directory mode.
		return domain.Project{
			ID:      domain.ID(),
			Name:    filepath.Base(gitRoot),
			Path:    gitRoot,
			GitRoot: gitRoot,
		}, nil
	}
	branch, err := git(ctx, gitRoot, "rev-parse", "--abbrev-ref", "HEAD")
	if err != nil {
		return p, err
	}
	changes, err := git(ctx, gitRoot, "status", "--porcelain=v2", "-z", "--untracked-files=normal")
	if err != nil {
		return p, err
	}
	return domain.Project{ID: domain.ID(), Name: filepath.Base(gitRoot), Path: gitRoot, GitRoot: gitRoot,
		Branch: strings.TrimSpace(string(branch)), BaseCommit: strings.TrimSpace(string(head)), HasChanges: len(changes) > 0}, nil
}

// InitAndImport initializes a Git repository with an initial commit in an existing directory
// when needed, then imports it as a Project.
func InitAndImport(ctx context.Context, path string) (domain.Project, error) {
	var p domain.Project
	if strings.TrimSpace(path) == "" {
		return p, fmt.Errorf("%w: select a project directory", domain.ErrInvalid)
	}
	dir, err := filepath.Abs(path)
	if err != nil {
		return p, err
	}
	info, err := os.Stat(dir)
	if err != nil {
		return p, err
	}
	if !info.IsDir() {
		return p, fmt.Errorf("%w: project must be a directory", domain.ErrInvalid)
	}
	if _, err := git(ctx, dir, "rev-parse", "--show-toplevel"); err != nil {
		if _, err := git(ctx, dir, "init", "-b", "main"); err != nil {
			if _, err2 := git(ctx, dir, "init"); err2 != nil {
				return p, err2
			}
		}
	}
	if _, err := git(ctx, dir, "rev-parse", "--verify", "HEAD^{commit}"); err != nil {
		if _, err := git(ctx, dir, "-c", "user.name=Kephal", "-c", "user.email=kephal@local",
			"commit", "--allow-empty", "-m", "Initial commit"); err != nil {
			return p, err
		}
	}
	return Import(ctx, dir)
}

// CreateRepo creates a new directory under parentDir with the given name, writes a README,
// initializes a Git repository with an initial commit, and returns the imported Project.
func CreateRepo(ctx context.Context, parentDir, name string) (domain.Project, error) {
	var p domain.Project
	name = strings.TrimSpace(name)
	if name == "" || name == "." || name == ".." || strings.ContainsAny(name, `/\:*?"<>|`) {
		return p, fmt.Errorf("%w: invalid project name %q", domain.ErrInvalid, name)
	}
	parent, err := resolveParentDir(parentDir)
	if err != nil {
		return p, err
	}
	if err := os.MkdirAll(parent, 0755); err != nil {
		return p, err
	}
	target := filepath.Join(parent, name)
	if entries, err := os.ReadDir(target); err == nil && len(entries) > 0 {
		return p, fmt.Errorf("%w: directory already exists and is not empty: %s", domain.ErrConflict, target)
	}
	if err := os.MkdirAll(target, 0755); err != nil {
		return p, err
	}
	readme := filepath.Join(target, "README.md")
	if _, err := os.Stat(readme); errors.Is(err, os.ErrNotExist) {
		_ = os.WriteFile(readme, []byte("# "+name+"\n"), 0644)
	}
	if _, err := git(ctx, target, "init", "-b", "main"); err != nil {
		if _, err2 := git(ctx, target, "init"); err2 != nil {
			return p, err2
		}
	}
	if _, err := git(ctx, target, "add", "."); err != nil {
		return p, err
	}
	if _, err := git(ctx, target, "-c", "user.name=Kephal", "-c", "user.email=kephal@local",
		"commit", "--allow-empty", "-m", "Initial commit"); err != nil {
		return p, err
	}
	return Import(ctx, target)
}

// NormalizeCloneURL converts a GitHub owner/repo shorthand or raw remote URL into a safe Git clone URL
// and returns the inferred local directory name.
func NormalizeCloneURL(raw string) (cloneURL, repoName string, err error) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return "", "", fmt.Errorf("%w: enter a repository URL or owner/repo", domain.ErrInvalid)
	}
	if strings.HasPrefix(s, "-") {
		return "", "", fmt.Errorf("%w: invalid repository URL", domain.ErrInvalid)
	}
	// Support GitHub shorthand: owner/repo (no scheme, no colon, single slash)
	if !strings.Contains(s, "://") && !strings.Contains(s, ":") && strings.Count(s, "/") == 1 {
		owner, repo, _ := strings.Cut(s, "/")
		owner, repo = strings.TrimSpace(owner), strings.TrimSuffix(strings.TrimSpace(repo), ".git")
		if owner == "" || repo == "" || strings.ContainsAny(owner+repo, " \t\r\n") {
			return "", "", fmt.Errorf("%w: invalid GitHub repository %q (expected owner/repo)", domain.ErrInvalid, raw)
		}
		return "https://github.com/" + owner + "/" + repo + ".git", repo, nil
	}
	if !strings.HasPrefix(s, "https://") && !strings.HasPrefix(s, "http://") &&
		!strings.HasPrefix(s, "ssh://") && !strings.HasPrefix(s, "git@") && !strings.HasPrefix(s, "file://") {
		return "", "", fmt.Errorf("%w: unsupported repository URL %q", domain.ErrInvalid, raw)
	}
	trimmed := strings.TrimRight(s, "/")
	base := trimmed
	if idx := strings.LastIndexAny(trimmed, "/:"); idx >= 0 {
		base = trimmed[idx+1:]
	}
	base = strings.TrimSuffix(base, ".git")
	if base == "" || base == "." || base == ".." || strings.ContainsAny(base, `/\:*?"<>|`) {
		return "", "", fmt.Errorf("%w: cannot determine folder name from %q", domain.ErrInvalid, raw)
	}
	return s, base, nil
}

// CloneRepo clones a Git URL or GitHub owner/repo into parentDir/<repo> and imports it.
func CloneRepo(ctx context.Context, rawURL, parentDir string) (domain.Project, error) {
	var p domain.Project
	cloneURL, repoName, err := NormalizeCloneURL(rawURL)
	if err != nil {
		return p, err
	}
	parent, err := resolveParentDir(parentDir)
	if err != nil {
		return p, err
	}
	if err := os.MkdirAll(parent, 0755); err != nil {
		return p, err
	}
	target := filepath.Join(parent, repoName)
	if _, err := os.Stat(target); err == nil {
		return p, fmt.Errorf("%w: target directory already exists: %s", domain.ErrConflict, target)
	}
	exe, err := platform.FindExecutable("git")
	if err != nil {
		return p, err
	}
	cmd := exec.CommandContext(ctx, exe, "clone", "--", cloneURL, target)
	cmd.Env = removeGitOverrides(cmd.Environ())
	cmd.WaitDelay = 2 * time.Second
	platform.Hide(cmd)
	var stderr bytes.Buffer
	cmd.Stderr = &boundedWriter{Writer: &stderr, remaining: 16 << 10}
	if err := cmd.Run(); err != nil {
		_ = os.RemoveAll(target)
		if stderr.Len() != 0 {
			return p, fmt.Errorf("git clone: %s", strings.TrimSpace(stderr.String()))
		}
		return p, fmt.Errorf("git clone: %w", err)
	}
	return Import(ctx, target)
}

func resolveParentDir(parentDir string) (string, error) {
	p := strings.TrimSpace(parentDir)
	if p == "" {
		home, err := os.UserHomeDir()
		if err != nil {
			return "", err
		}
		p = filepath.Join(home, "Projects")
	} else if p == "~" || strings.HasPrefix(p, "~/") || strings.HasPrefix(p, `~\`) {
		home, err := os.UserHomeDir()
		if err == nil {
			p = filepath.Join(home, strings.TrimLeft(p[1:], `/\`))
		}
	}
	return filepath.Abs(filepath.FromSlash(p))
}

func Prepare(ctx context.Context, dataDir string, project domain.Project, thread *domain.Thread) error {
	if !project.HasGitBaseline() || project.EffectiveWorkspaceMode() == domain.WorkspaceLocal {
		dir := strings.TrimSpace(project.Path)
		if dir == "" {
			return fmt.Errorf("%w: project directory is empty", domain.ErrInvalid)
		}
		info, err := os.Stat(dir)
		if err != nil {
			return err
		}
		if !info.IsDir() {
			return fmt.Errorf("%w: project path must be a directory", domain.ErrInvalid)
		}
		thread.Worktree = dir
		if project.HasGitBaseline() {
			thread.Branch = project.Branch
			thread.BaseCommit = project.BaseCommit
		} else {
			thread.Branch = ""
			thread.BaseCommit = ""
		}
		return nil
	}
	parent := filepath.Join(dataDir, "worktrees")
	if err := os.MkdirAll(parent, 0700); err != nil {
		return err
	}
	thread.Worktree = filepath.Join(parent, thread.ID)
	thread.Branch = "kephal/" + thread.ID
	thread.BaseCommit = project.BaseCommit
	if _, err := os.Lstat(thread.Worktree); err == nil {
		// Recover a worktree created just before the command receipt was committed.
		head, headErr := git(ctx, thread.Worktree, "rev-parse", "--verify", "HEAD")
		branch, branchErr := git(ctx, thread.Worktree, "symbolic-ref", "--short", "HEAD")
		root, rootErr := git(ctx, thread.Worktree, "rev-parse", "--show-toplevel")
		if headErr == nil && branchErr == nil && rootErr == nil &&
			strings.TrimSpace(string(head)) == thread.BaseCommit && strings.TrimSpace(string(branch)) == thread.Branch &&
			PathKey(filepath.Clean(string(bytes.TrimRight(root, "\r\n")))) == PathKey(thread.Worktree) {
			return nil
		}
		return fmt.Errorf("%w: unexpected existing worktree %s", domain.ErrConflict, thread.Worktree)
	} else if !errors.Is(err, os.ErrNotExist) {
		return err
	}
	_, err := git(ctx, project.GitRoot, "-c", "core.hooksPath="+filepath.Join(dataDir, "no-hooks"),
		"worktree", "add", "-b", thread.Branch, thread.Worktree, thread.BaseCommit)
	return err
}

type Change struct {
	Path, Status   string
	Added, Removed int  `json:",omitempty"`
	Binary         bool `json:",omitempty"`
}

func Changes(ctx context.Context, t domain.Thread) ([]Change, error) {
	if !t.HasGitBaseline() {
		return []Change{}, nil
	}
	out, err := trackedChanges(ctx, t)
	if err != nil {
		return nil, err
	}
	if nsRaw, nsErr := git(ctx, t.Worktree, "diff", "--numstat", "-z", "--no-renames", "--no-ext-diff", t.BaseCommit, "--"); nsErr == nil {
		numstats := parseGitNumstatZ(nsRaw)
		for i := range out {
			ns := numstats[out[i].Path]
			out[i].Added, out[i].Removed, out[i].Binary = ns.added, ns.removed, ns.binary
		}
	}
	raw, err := git(ctx, t.Worktree, "ls-files", "--others", "--exclude-standard", "-z")
	if err != nil {
		return nil, err
	}
	for _, name := range bytes.Split(raw, []byte{0}) {
		p := string(name)
		if visible(p) {
			added, bin := countUntrackedFileLines(t.Worktree, p)
			out = append(out, Change{
				Path:   p,
				Status: "?",
				Added:  added,
				Binary: bin,
			})
		}
	}
	return out, nil
}

func trackedChanges(ctx context.Context, t domain.Thread, pathspecs ...string) ([]Change, error) {
	args := []string{"diff", "--name-status", "-z", "--no-renames", "--no-ext-diff", t.BaseCommit, "--"}
	raw, err := git(ctx, t.Worktree, append(args, pathspecs...)...)
	if err != nil {
		return nil, err
	}
	out := make([]Change, 0)
	items := bytes.Split(raw, []byte{0})
	for i := 0; i+1 < len(items); i += 2 {
		if p := string(items[i+1]); visible(p) {
			out = append(out, Change{Path: p, Status: string(items[i])})
		}
	}
	return out, nil
}

func fileChangeStatus(ctx context.Context, t domain.Thread, path string) (string, error) {
	pathspec := ":(literal)" + path
	tracked, err := trackedChanges(ctx, t, pathspec)
	if err != nil {
		return "", err
	}
	for _, change := range tracked {
		if change.Path == path {
			return change.Status, nil
		}
	}

	untracked, err := git(ctx, t.Worktree, "ls-files", "--others", "--exclude-standard", "-z", "--", pathspec)
	if err != nil {
		return "", err
	}
	for _, name := range bytes.Split(untracked, []byte{0}) {
		if string(name) == path {
			return "?", nil
		}
	}
	return "", domain.ErrNotFound
}
