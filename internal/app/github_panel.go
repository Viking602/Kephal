package app

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"time"

	"kephal/internal/domain"
	"kephal/internal/ipc"
	"kephal/internal/platform"
	agent "kephal/internal/runtime"
)

// GitHub PR & Issue panel DTOs.

type GitHubListParams struct {
	ThreadID  string `json:"ThreadID,omitempty"`
	ProjectID string `json:"ProjectID,omitempty"`
	Repo      string `json:"Repo,omitempty"`
	State     string `json:"State,omitempty"` // open | closed | merged | all
	Limit     int    `json:"Limit,omitempty"`
}

type GitHubDetailParams struct {
	ThreadID  string `json:"ThreadID,omitempty"`
	ProjectID string `json:"ProjectID,omitempty"`
	Repo      string `json:"Repo,omitempty"`
	Number    int    `json:"Number"`
}

type GitHubCommentParams struct {
	ThreadID      string `json:"ThreadID,omitempty"`
	ProjectID     string `json:"ProjectID,omitempty"`
	Repo          string `json:"Repo,omitempty"`
	Number        int    `json:"Number"`
	Body          string `json:"Body"`
	ReplyThreadID string `json:"ReplyThreadID,omitempty"` // GraphQL PullRequestReviewThread ID
}

type GitHubResolveThreadParams struct {
	ThreadID       string `json:"ThreadID,omitempty"`
	ProjectID      string `json:"ProjectID,omitempty"`
	Repo           string `json:"Repo,omitempty"`
	ReviewThreadID string `json:"ReviewThreadID"`
	Resolve        bool   `json:"Resolve"`
}

type GitHubReviewParams struct {
	ThreadID  string `json:"ThreadID,omitempty"`
	ProjectID string `json:"ProjectID,omitempty"`
	Repo      string `json:"Repo,omitempty"`
	Number    int    `json:"Number"`
	Event     string `json:"Event"` // COMMENT | APPROVE | REQUEST_CHANGES
	Body      string `json:"Body,omitempty"`
}

type GitHubMergeParams struct {
	ThreadID     string `json:"ThreadID,omitempty"`
	ProjectID    string `json:"ProjectID,omitempty"`
	Repo         string `json:"Repo,omitempty"`
	Number       int    `json:"Number"`
	Method       string `json:"Method"` // merge | squash | rebase
	DeleteBranch bool   `json:"DeleteBranch,omitempty"`
	Auto         bool   `json:"Auto,omitempty"`
}

type GitHubPRActionParams struct {
	ThreadID  string `json:"ThreadID,omitempty"`
	ProjectID string `json:"ProjectID,omitempty"`
	Repo      string `json:"Repo,omitempty"`
	Number    int    `json:"Number"`
	Action    string `json:"Action"` // ready | draft | close | reopen | update_branch | checkout
}

type GitHubPRCreateParams struct {
	ThreadID  string `json:"ThreadID,omitempty"`
	ProjectID string `json:"ProjectID,omitempty"`
	Repo      string `json:"Repo,omitempty"`
	Title     string `json:"Title"`
	Body      string `json:"Body,omitempty"`
	Base      string `json:"Base,omitempty"`
	Head      string `json:"Head,omitempty"`
	Draft     bool   `json:"Draft,omitempty"`
}

type GitHubPRCreateResult struct {
	Number int    `json:"Number"`
	URL    string `json:"URL"`
}

type GitHubCheckLogParams struct {
	ThreadID   string `json:"ThreadID,omitempty"`
	ProjectID  string `json:"ProjectID,omitempty"`
	Repo       string `json:"Repo,omitempty"`
	RunID      string `json:"RunID,omitempty"`
	DetailsURL string `json:"DetailsURL,omitempty"`
	CheckName  string `json:"CheckName,omitempty"`
}

type GitHubCheckLogResult struct {
	RunID     string `json:"RunID,omitempty"`
	CheckName string `json:"CheckName,omitempty"`
	Log       string `json:"Log"`
	Truncated bool   `json:"Truncated,omitempty"`
}

type GitHubIssueStateParams struct {
	ThreadID  string `json:"ThreadID,omitempty"`
	ProjectID string `json:"ProjectID,omitempty"`
	Repo      string `json:"Repo,omitempty"`
	Number    int    `json:"Number"`
	Action    string `json:"Action"` // close | reopen
}

type GitHubCheck struct {
	Name        string    `json:"Name"`
	Workflow    string    `json:"Workflow,omitempty"`
	Status      string    `json:"Status"`               // COMPLETED | IN_PROGRESS | QUEUED | PENDING
	Conclusion  string    `json:"Conclusion,omitempty"` // SUCCESS | FAILURE | NEUTRAL | CANCELLED | SKIPPED | TIMED_OUT | ACTION_REQUIRED
	DetailsURL  string    `json:"DetailsURL,omitempty"`
	RunID       string    `json:"RunID,omitempty"`
	Summary     string    `json:"Summary,omitempty"`
	StartedAt   time.Time `json:"StartedAt,omitempty"`
	CompletedAt time.Time `json:"CompletedAt,omitempty"`
}

type GitHubLabel struct {
	Name  string `json:"Name"`
	Color string `json:"Color,omitempty"`
}

type GitHubReaction struct {
	Content string `json:"Content"`
	Count   int    `json:"Count"`
}

type GitHubComment struct {
	ID                string           `json:"ID,omitempty"`
	Author            string           `json:"Author"`
	Body              string           `json:"Body"`
	CreatedAt         time.Time        `json:"CreatedAt,omitempty"`
	UpdatedAt         time.Time        `json:"UpdatedAt,omitempty"`
	URL               string           `json:"URL,omitempty"`
	AuthorAssociation string           `json:"AuthorAssociation,omitempty"`
	Reactions         []GitHubReaction `json:"Reactions,omitempty"`
}

type GitHubReview struct {
	ID          string    `json:"ID,omitempty"`
	Author      string    `json:"Author"`
	State       string    `json:"State"` // APPROVED | CHANGES_REQUESTED | COMMENTED | DISMISSED | PENDING
	Body        string    `json:"Body,omitempty"`
	SubmittedAt time.Time `json:"SubmittedAt,omitempty"`
	URL         string    `json:"URL,omitempty"`
}

type GitHubReviewThread struct {
	ID           string          `json:"ID"`
	Path         string          `json:"Path"`
	Line         int             `json:"Line,omitempty"`
	OriginalLine int             `json:"OriginalLine,omitempty"`
	DiffHunk     string          `json:"DiffHunk,omitempty"`
	IsResolved   bool            `json:"IsResolved"`
	IsOutdated   bool            `json:"IsOutdated"`
	Comments     []GitHubComment `json:"Comments"`
}

type GitHubPRFile struct {
	Path      string `json:"Path"`
	Additions int    `json:"Additions"`
	Deletions int    `json:"Deletions"`
	Status    string `json:"Status,omitempty"`
}

type GitHubPRSummary struct {
	Number            int       `json:"Number"`
	Title             string    `json:"Title"`
	State             string    `json:"State"` // OPEN | CLOSED | MERGED
	IsDraft           bool      `json:"IsDraft,omitempty"`
	Author            string    `json:"Author,omitempty"`
	HeadRef           string    `json:"HeadRef,omitempty"`
	BaseRef           string    `json:"BaseRef,omitempty"`
	URL               string    `json:"URL,omitempty"`
	CreatedAt         time.Time `json:"CreatedAt,omitempty"`
	UpdatedAt         time.Time `json:"UpdatedAt,omitempty"`
	Additions         int       `json:"Additions"`
	Deletions         int       `json:"Deletions"`
	ChangedFiles      int       `json:"ChangedFiles"`
	CommentsCount     int       `json:"CommentsCount"`
	ReviewDecision    string    `json:"ReviewDecision,omitempty"`
	Mergeable         string    `json:"Mergeable,omitempty"`
	MergeStateStatus  string    `json:"MergeStateStatus,omitempty"`
	Labels            []string  `json:"Labels,omitempty"`
	CheckSummary      string    `json:"CheckSummary,omitempty"` // pass | fail | pending | none
	CheckPassCount    int       `json:"CheckPassCount"`
	CheckFailCount    int       `json:"CheckFailCount"`
	CheckPendingCount int       `json:"CheckPendingCount"`
	IsCurrentBranch   bool      `json:"IsCurrentBranch,omitempty"`
}

type GitHubPRDetail struct {
	GitHubPRSummary
	RepoSlug      string               `json:"RepoSlug,omitempty"`
	CurrentBranch string               `json:"CurrentBranch,omitempty"`
	Body          string               `json:"Body,omitempty"`
	Reviewers     []string             `json:"Reviewers,omitempty"`
	Checks        []GitHubCheck        `json:"Checks,omitempty"`
	Files         []GitHubPRFile       `json:"Files,omitempty"`
	Comments      []GitHubComment      `json:"Comments,omitempty"`
	Reviews       []GitHubReview       `json:"Reviews,omitempty"`
	ReviewThreads []GitHubReviewThread `json:"ReviewThreads,omitempty"`
}

type GitHubPRListResult struct {
	RepoSlug        string            `json:"RepoSlug,omitempty"`
	CurrentBranch   string            `json:"CurrentBranch,omitempty"`
	GHAvailable     bool              `json:"GHAvailable"`
	GHAuthenticated bool              `json:"GHAuthenticated"`
	AuthError       string            `json:"AuthError,omitempty"`
	PRs             []GitHubPRSummary `json:"PRs,omitempty"`
}

type GitHubIssueSummary struct {
	Number        int           `json:"Number"`
	Title         string        `json:"Title"`
	State         string        `json:"State"` // open | closed
	Author        string        `json:"Author,omitempty"`
	URL           string        `json:"URL,omitempty"`
	CreatedAt     time.Time     `json:"CreatedAt,omitempty"`
	UpdatedAt     time.Time     `json:"UpdatedAt,omitempty"`
	Labels        []string      `json:"Labels,omitempty"`
	LabelDetails  []GitHubLabel `json:"LabelDetails,omitempty"`
	Assignees     []string      `json:"Assignees,omitempty"`
	CommentsCount int           `json:"CommentsCount"`
}

type GitHubIssueDetail struct {
	GitHubIssueSummary
	RepoSlug    string           `json:"RepoSlug,omitempty"`
	Body        string           `json:"Body,omitempty"`
	Milestone   string           `json:"Milestone,omitempty"`
	StateReason string           `json:"StateReason,omitempty"`
	ClosedAt    time.Time        `json:"ClosedAt,omitempty"`
	Reactions   []GitHubReaction `json:"Reactions,omitempty"`
	ViewerLogin string           `json:"ViewerLogin,omitempty"`
	Comments    []GitHubComment  `json:"Comments,omitempty"`
}

type GitHubIssueListResult struct {
	RepoSlug        string               `json:"RepoSlug,omitempty"`
	ViewerLogin     string               `json:"ViewerLogin,omitempty"`
	GHAvailable     bool                 `json:"GHAvailable"`
	GHAuthenticated bool                 `json:"GHAuthenticated"`
	AuthError       string               `json:"AuthError,omitempty"`
	Issues          []GitHubIssueSummary `json:"Issues,omitempty"`
}

type GitHubActionResult struct {
	OK      bool   `json:"OK"`
	Message string `json:"Message,omitempty"`
}

// Package-level test seams for deterministic gh / git mocking.
var (
	ghResolveBinFn      = defaultResolveGHBinary
	ghRunCmdFn          = defaultRunGHCommand
	ghRunCmdWithStdinFn = defaultRunGHCommandWithStdin
	gitDetectFn         = defaultGitDetectRepoAndBranch
)

func defaultResolveGHBinary() string {
	if resolved, err := platform.ResolveExecutable("gh"); err == nil && resolved.Path != "" && len(resolved.PrefixArgs) == 0 {
		return resolved.Path
	}
	home, _ := os.UserHomeDir()
	var cands []string
	if runtime.GOOS == "windows" {
		if pf := os.Getenv("ProgramFiles"); pf != "" {
			cands = append(cands, filepath.Join(pf, "GitHub CLI", "gh.exe"))
		}
		if pf86 := os.Getenv("ProgramFiles(x86)"); pf86 != "" {
			cands = append(cands, filepath.Join(pf86, "GitHub CLI", "gh.exe"))
		}
		if lad := os.Getenv("LocalAppData"); lad != "" {
			cands = append(cands, filepath.Join(lad, "Programs", "GitHub CLI", "gh.exe"))
		}
	} else {
		cands = append(cands,
			"/opt/homebrew/bin/gh",
			"/usr/local/bin/gh",
			"/usr/bin/gh",
		)
		if home != "" {
			cands = append(cands,
				filepath.Join(home, ".local", "bin", "gh"),
				filepath.Join(home, "bin", "gh"),
			)
		}
	}
	for _, p := range cands {
		if st, err := os.Stat(p); err == nil && !st.IsDir() {
			return platform.CanonicalPath(p)
		}
	}
	if p, err := exec.LookPath("gh"); err == nil && p != "" {
		return platform.CanonicalPath(p)
	}
	return ""
}

func enrichUnixPATH(base []string) []string {
	env := append([]string(nil), base...)
	if runtime.GOOS == "windows" {
		return env
	}
	extra := "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
	for i, kv := range env {
		if strings.HasPrefix(kv, "PATH=") {
			cur := strings.TrimPrefix(kv, "PATH=")
			if cur == "" {
				env[i] = "PATH=" + extra
			} else {
				env[i] = "PATH=" + extra + ":" + cur
			}
			return env
		}
	}
	return append(env, "PATH="+extra)
}

func buildSilentGHEnv(base []string) []string {
	env := enrichUnixPATH(base)
	return agent.BuildEnv(env, nil, []domain.EnvVar{
		{Key: "GH_PROMPT_DISABLED", Value: "1"},
		{Key: "GH_NO_UPDATE_NOTIFIER", Value: "1"},
		{Key: "GH_SPINNER_DISABLED", Value: "1"},
		{Key: "GH_PAGER", Value: ""},
		{Key: "PAGER", Value: ""},
		{Key: "NO_COLOR", Value: "1"},
		{Key: "CLICOLOR", Value: "0"},
		{Key: "TERM", Value: "dumb"},
		{Key: "GIT_TERMINAL_PROMPT", Value: "0"},
		{Key: "GIT_OPTIONAL_LOCKS", Value: "0"},
		{Key: "GCM_INTERACTIVE", Value: "never"},
		{Key: "GIT_ASKPASS", Value: ""},
		{Key: "SSH_ASKPASS", Value: ""},
		{Key: "SSH_ASKPASS_REQUIRE", Value: "never"},
	})
}

func buildSilentGHCommand(ctx context.Context, ghBin, cwd string, stdin []byte, args ...string) *exec.Cmd {
	exePath := ghBin
	finalArgs := args
	if runtime.GOOS == "windows" {
		ext := strings.ToLower(filepath.Ext(exePath))
		if ext == ".cmd" || ext == ".bat" {
			if resolved, err := platform.ResolveExecutable(exePath); err == nil && resolved.Path != "" {
				exePath = resolved.Path
				if len(resolved.PrefixArgs) > 0 {
					finalArgs = append(append([]string(nil), resolved.PrefixArgs...), args...)
				}
			}
		}
	}
	cmd := exec.CommandContext(ctx, exePath, finalArgs...)
	if cwd != "" {
		cmd.Dir = cwd
	}
	if len(stdin) > 0 {
		cmd.Stdin = bytes.NewReader(stdin)
	}
	cmd.Env = buildSilentGHEnv(os.Environ())
	cmd.WaitDelay = 2 * time.Second
	platform.Silent(cmd)
	return cmd
}

func defaultRunGHCommand(ctx context.Context, ghBin, cwd string, args ...string) ([]byte, string, error) {
	return defaultRunGHCommandWithStdin(ctx, ghBin, cwd, nil, args...)
}

func defaultRunGHCommandWithStdin(ctx context.Context, ghBin, cwd string, stdin []byte, args ...string) ([]byte, string, error) {
	cmd := buildSilentGHCommand(ctx, ghBin, cwd, stdin, args...)
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	err := cmd.Run()
	return stdout.Bytes(), strings.TrimSpace(stderr.String()), err
}

func buildSilentGitEnv(base []string) []string {
	env := enrichUnixPATH(base)
	return agent.BuildEnv(env, []string{
		"GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR",
		"GIT_PREFIX", "GIT_CONFIG_COUNT", "GIT_CONFIG_PARAMETERS", "GIT_CEILING_DIRECTORIES",
	}, []domain.EnvVar{
		{Key: "GIT_OPTIONAL_LOCKS", Value: "0"},
		{Key: "GIT_TERMINAL_PROMPT", Value: "0"},
		{Key: "GCM_INTERACTIVE", Value: "never"},
		{Key: "GIT_ASKPASS", Value: ""},
		{Key: "SSH_ASKPASS", Value: ""},
		{Key: "SSH_ASKPASS_REQUIRE", Value: "never"},
	})
}

func buildSilentGitCommand(ctx context.Context, dir string, args ...string) *exec.Cmd {
	gitBin := "git"
	if resolved, err := platform.FindExecutable("git"); err == nil && resolved != "" {
		gitBin = resolved
	}
	fullArgs := make([]string, 0, len(args)+2)
	fullArgs = append(fullArgs, "-C", dir)
	fullArgs = append(fullArgs, args...)
	cmd := exec.CommandContext(ctx, gitBin, fullArgs...)
	cmd.Env = buildSilentGitEnv(os.Environ())
	cmd.WaitDelay = 2 * time.Second
	platform.Silent(cmd)
	return cmd
}

func runSilentGitOutput(ctx context.Context, dir string, args ...string) ([]byte, error) {
	cmd := buildSilentGitCommand(ctx, dir, args...)
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		return nil, err
	}
	return stdout.Bytes(), nil
}

func defaultGitDetectRepoAndBranch(dir string) (slug string, branch string) {
	if strings.TrimSpace(dir) == "" {
		return "", ""
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()

	// Try origin first, then upstream, then any remote matching GitHub.
	for _, remote := range []string{"origin", "upstream"} {
		if out, err := runSilentGitOutput(ctx, dir, "remote", "get-url", remote); err == nil {
			if s := parseGitHubSlugFromRemote(string(out)); s != "" {
				slug = s
				break
			}
		}
	}
	if slug == "" {
		if out, err := runSilentGitOutput(ctx, dir, "remote", "-v"); err == nil {
			for _, line := range strings.Split(string(out), "\n") {
				fields := strings.Fields(line)
				if len(fields) >= 2 {
					if s := parseGitHubSlugFromRemote(fields[1]); s != "" {
						slug = s
						break
					}
				}
			}
		}
	}
	if out, err := runSilentGitOutput(ctx, dir, "rev-parse", "--abbrev-ref", "HEAD"); err == nil {
		b := strings.TrimSpace(string(out))
		if b != "" && b != "HEAD" {
			branch = b
		}
	}
	return slug, branch
}

type ghRepoCtx struct {
	Dir       string
	ProjectID string
	RepoSlug  string
	Branch    string
}

func (a *App) resolveGitHubContext(ctx context.Context, threadID, projectID, repoOverride string) ghRepoCtx {
	var res ghRepoCtx
	res.ProjectID = strings.TrimSpace(projectID)
	if threadID != "" || projectID != "" {
		if t, _, err := a.resolveWorkspaceTarget(threadID, projectID); err == nil {
			res.Dir = t.Worktree
			if res.ProjectID == "" {
				res.ProjectID = t.ProjectID
			}
			res.Branch = strings.TrimSpace(t.Branch)
		}
	}
	if res.Dir == "" && res.ProjectID != "" {
		if proj, err := a.projectByID(ctx, res.ProjectID); err == nil {
			res.Dir = proj.Path
			if res.Branch == "" {
				res.Branch = strings.TrimSpace(proj.Branch)
			}
		}
	}
	detectedSlug, detectedBranch := gitDetectFn(res.Dir)
	if detectedBranch != "" {
		res.Branch = detectedBranch
	}

	if parsed := parseGitHubSlugFromRemote(repoOverride); parsed != "" {
		res.RepoSlug = parsed
		if res.ProjectID != "" && a.board != nil {
			_ = a.board.mutate(ctx, func(data *boardPersisted) bool {
				if data.RepoSlugs[res.ProjectID] == parsed {
					return false
				}
				data.RepoSlugs[res.ProjectID] = parsed
				return true
			})
		}
		return res
	}
	if res.ProjectID != "" && a.board != nil {
		a.board.mu.RLock()
		res.RepoSlug = a.board.data.RepoSlugs[res.ProjectID]
		a.board.mu.RUnlock()
	}
	if res.RepoSlug == "" {
		res.RepoSlug = detectedSlug
	}
	return res
}

func (a *App) githubRPC(ctx context.Context, req ipc.Request) (any, error) {
	switch req.Method {
	case "github.pr.list":
		p, err := params[GitHubListParams](req)
		if err != nil {
			return nil, err
		}
		return a.githubPRList(ctx, p)
	case "github.pr.detail":
		p, err := params[GitHubDetailParams](req)
		if err != nil {
			return nil, err
		}
		return a.githubPRDetail(ctx, p)
	case "github.pr.comment":
		p, err := params[GitHubCommentParams](req)
		if err != nil {
			return nil, err
		}
		return a.githubPRComment(ctx, p)
	case "github.pr.resolve_thread":
		p, err := params[GitHubResolveThreadParams](req)
		if err != nil {
			return nil, err
		}
		return a.githubPRResolveThread(ctx, p)
	case "github.pr.review":
		p, err := params[GitHubReviewParams](req)
		if err != nil {
			return nil, err
		}
		return a.githubPRReview(ctx, p)
	case "github.pr.merge":
		p, err := params[GitHubMergeParams](req)
		if err != nil {
			return nil, err
		}
		return a.githubPRMerge(ctx, p)
	case "github.pr.action":
		p, err := params[GitHubPRActionParams](req)
		if err != nil {
			return nil, err
		}
		return a.githubPRAction(ctx, p)
	case "github.pr.create":
		p, err := params[GitHubPRCreateParams](req)
		if err != nil {
			return nil, err
		}
		return a.githubPRCreate(ctx, p)
	case "github.pr.check_log":
		p, err := params[GitHubCheckLogParams](req)
		if err != nil {
			return nil, err
		}
		return a.githubPRCheckLog(ctx, p)
	case "github.issue.list":
		p, err := params[GitHubListParams](req)
		if err != nil {
			return nil, err
		}
		return a.githubIssueList(ctx, p)
	case "github.issue.detail":
		p, err := params[GitHubDetailParams](req)
		if err != nil {
			return nil, err
		}
		return a.githubIssueDetail(ctx, p)
	case "github.issue.comment":
		p, err := params[GitHubCommentParams](req)
		if err != nil {
			return nil, err
		}
		return a.githubIssueComment(ctx, p)
	case "github.issue.state":
		p, err := params[GitHubIssueStateParams](req)
		if err != nil {
			return nil, err
		}
		return a.githubIssueState(ctx, p)
	default:
		return nil, domain.ErrInvalid
	}
}

func isGHAuthError(stderr string) bool {
	s := strings.ToLower(stderr)
	return strings.Contains(s, "gh auth login") ||
		strings.Contains(s, "not logged into") ||
		strings.Contains(s, "authentication") ||
		strings.Contains(s, "bad credentials") ||
		strings.Contains(s, "http 401")
}

func normalizePRStateFilter(s string) string {
	switch strings.ToLower(strings.TrimSpace(s)) {
	case "closed":
		return "closed"
	case "merged":
		return "merged"
	case "all":
		return "all"
	default:
		return "open"
	}
}

func normalizeIssueStateFilter(s string) string {
	switch strings.ToLower(strings.TrimSpace(s)) {
	case "closed":
		return "closed"
	case "all":
		return "all"
	default:
		return "open"
	}
}

var ghRunURLRe = regexp.MustCompile(`/actions/runs/(\d+)`)

func extractRunIDFromURL(rawURL string) string {
	m := ghRunURLRe.FindStringSubmatch(rawURL)
	if len(m) == 2 {
		return m[1]
	}
	return ""
}

func classifyCheckBucket(status, conclusion string) string {
	st := strings.ToUpper(strings.TrimSpace(status))
	conc := strings.ToUpper(strings.TrimSpace(conclusion))
	if st != "" && st != "COMPLETED" {
		switch st {
		case "SUCCESS":
			return "pass"
		case "FAILURE", "ERROR":
			return "fail"
		default:
			return "pending"
		}
	}
	switch conc {
	case "SUCCESS", "NEUTRAL", "SKIPPED":
		return "pass"
	case "FAILURE", "TIMED_OUT", "CANCELLED", "ACTION_REQUIRED", "STARTUP_FAILURE", "STALE", "ERROR":
		return "fail"
	case "":
		return "pending"
	default:
		return "pending"
	}
}

func summarizeChecks(checks []GitHubCheck) (summary string, pass, fail, pending int) {
	if len(checks) == 0 {
		return "none", 0, 0, 0
	}
	for _, ch := range checks {
		switch classifyCheckBucket(ch.Status, ch.Conclusion) {
		case "pass":
			pass++
		case "fail":
			fail++
		default:
			pending++
		}
	}
	switch {
	case fail > 0:
		return "fail", pass, fail, pending
	case pending > 0:
		return "pending", pass, fail, pending
	case pass > 0:
		return "pass", pass, fail, pending
	default:
		return "none", pass, fail, pending
	}
}

func (a *App) githubPRList(ctx context.Context, p GitHubListParams) (GitHubPRListResult, error) {
	rc := a.resolveGitHubContext(ctx, p.ThreadID, p.ProjectID, p.Repo)
	ghBin := ghResolveBinFn()
	res := GitHubPRListResult{
		RepoSlug:        rc.RepoSlug,
		CurrentBranch:   rc.Branch,
		GHAvailable:     ghBin != "",
		GHAuthenticated: ghBin != "",
	}
	if ghBin == "" {
		res.AuthError = "未检测到 GitHub CLI (gh)，请先安装 gh 并执行 gh auth login"
		return res, nil
	}
	if rc.RepoSlug == "" {
		return res, nil
	}

	limit := p.Limit
	if limit <= 0 || limit > 60 {
		limit = 30
	}
	state := normalizePRStateFilter(p.State)
	ghCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()

	fields := "number,title,state,isDraft,author,headRefName,baseRefName,url,updatedAt,createdAt,additions,deletions,changedFiles,comments,reviewDecision,mergeable,mergeStateStatus,labels,statusCheckRollup"
	out, stderr, err := ghRunCmdFn(ghCtx, ghBin, rc.Dir,
		"pr", "list", "-R", rc.RepoSlug, "--state", state, "--limit", strconv.Itoa(limit), "--json", fields)
	if err != nil {
		if isGHAuthError(stderr) {
			res.GHAuthenticated = false
			res.AuthError = stderr
			return res, nil
		}
		if stderr == "" {
			stderr = err.Error()
		}
		return res, fmt.Errorf("拉取 PR 列表失败: %s", stderr)
	}

	var raw []struct {
		Number           int       `json:"number"`
		Title            string    `json:"title"`
		State            string    `json:"state"`
		IsDraft          bool      `json:"isDraft"`
		HeadRefName      string    `json:"headRefName"`
		BaseRefName      string    `json:"baseRefName"`
		URL              string    `json:"url"`
		CreatedAt        time.Time `json:"createdAt"`
		UpdatedAt        time.Time `json:"updatedAt"`
		Additions        int       `json:"additions"`
		Deletions        int       `json:"deletions"`
		ChangedFiles     int       `json:"changedFiles"`
		ReviewDecision   string    `json:"reviewDecision"`
		Mergeable        string    `json:"mergeable"`
		MergeStateStatus string    `json:"mergeStateStatus"`
		Author           struct {
			Login string `json:"login"`
		} `json:"author"`
		Comments []json.RawMessage `json:"comments"`
		Labels   []struct {
			Name string `json:"name"`
		} `json:"labels"`
		StatusCheckRollup []struct {
			Typename   string `json:"__typename"`
			Name       string `json:"name"`
			Context    string `json:"context"`
			Status     string `json:"status"`
			Conclusion string `json:"conclusion"`
			State      string `json:"state"`
		} `json:"statusCheckRollup"`
	}
	if err := json.Unmarshal(out, &raw); err != nil {
		return res, fmt.Errorf("解析 PR 列表失败: %w", err)
	}

	prs := make([]GitHubPRSummary, 0, len(raw))
	for _, item := range raw {
		lbls := make([]string, 0, len(item.Labels))
		for _, l := range item.Labels {
			if l.Name != "" {
				lbls = append(lbls, l.Name)
			}
		}
		checks := make([]GitHubCheck, 0, len(item.StatusCheckRollup))
		for _, sc := range item.StatusCheckRollup {
			st := sc.Status
			conc := sc.Conclusion
			if strings.EqualFold(sc.Typename, "StatusContext") || (st == "" && sc.State != "") {
				st = sc.State
				conc = sc.State
			}
			checks = append(checks, GitHubCheck{
				Name:       firstNonEmpty(sc.Name, sc.Context),
				Status:     st,
				Conclusion: conc,
			})
		}
		chkSum, chkPass, chkFail, chkPend := summarizeChecks(checks)
		isCur := rc.Branch != "" && strings.EqualFold(strings.TrimSpace(item.HeadRefName), strings.TrimSpace(rc.Branch))
		prs = append(prs, GitHubPRSummary{
			Number:            item.Number,
			Title:             item.Title,
			State:             strings.ToUpper(item.State),
			IsDraft:           item.IsDraft,
			Author:            item.Author.Login,
			HeadRef:           item.HeadRefName,
			BaseRef:           item.BaseRefName,
			URL:               item.URL,
			CreatedAt:         item.CreatedAt,
			UpdatedAt:         item.UpdatedAt,
			Additions:         item.Additions,
			Deletions:         item.Deletions,
			ChangedFiles:      item.ChangedFiles,
			CommentsCount:     len(item.Comments),
			ReviewDecision:    item.ReviewDecision,
			Mergeable:         item.Mergeable,
			MergeStateStatus:  item.MergeStateStatus,
			Labels:            lbls,
			CheckSummary:      chkSum,
			CheckPassCount:    chkPass,
			CheckFailCount:    chkFail,
			CheckPendingCount: chkPend,
			IsCurrentBranch:   isCur,
		})
	}
	// Pin current-branch PR at the top while preserving GitHub updated order for the rest.
	sort.SliceStable(prs, func(i, j int) bool {
		if prs[i].IsCurrentBranch != prs[j].IsCurrentBranch {
			return prs[i].IsCurrentBranch
		}
		return false
	})
	res.PRs = prs
	return res, nil
}

const prDetailGraphQLQuery = `
query($owner: String!, $name: String!, $number: Int!) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $number) {
      number
      title
      body
      state
      isDraft
      url
      createdAt
      updatedAt
      additions
      deletions
      changedFiles
      headRefName
      baseRefName
      mergeable
      mergeStateStatus
      reviewDecision
      author { login }
      labels(first: 20) { nodes { name } }
      reviewRequests(first: 20) {
        nodes {
          requestedReviewer {
            __typename
            ... on User { login }
            ... on Team { name }
          }
        }
      }
      files(first: 100) {
        nodes { path additions deletions changeType }
      }
      comments(first: 100) {
        nodes {
          id
          author { login }
          body
          createdAt
          updatedAt
          url
          authorAssociation
        }
      }
      reviews(first: 50) {
        nodes {
          id
          author { login }
          state
          body
          submittedAt
          url
        }
      }
      reviewThreads(first: 50) {
        nodes {
          id
          path
          line
          originalLine
          isResolved
          isOutdated
          comments(first: 30) {
            nodes {
              id
              author { login }
              body
              diffHunk
              createdAt
              updatedAt
              url
              authorAssociation
            }
          }
        }
      }
      commits(last: 1) {
        nodes {
          commit {
            statusCheckRollup {
              contexts(first: 80) {
                nodes {
                  __typename
                  ... on CheckRun {
                    name
                    status
                    conclusion
                    detailsUrl
                    startedAt
                    completedAt
                    title
                    summary
                    checkSuite {
                      workflowRun {
                        databaseId
                        workflow { name }
                      }
                    }
                  }
                  ... on StatusContext {
                    context
                    state
                    targetUrl
                    description
                    createdAt
                  }
                }
              }
            }
          }
        }
      }
    }
  }
}
`

func splitRepoSlug(slug string) (owner, name string, ok bool) {
	parts := strings.Split(strings.TrimSpace(slug), "/")
	if len(parts) != 2 || parts[0] == "" || parts[1] == "" {
		return "", "", false
	}
	return parts[0], parts[1], true
}

func (a *App) githubPRDetail(ctx context.Context, p GitHubDetailParams) (GitHubPRDetail, error) {
	if p.Number <= 0 {
		return GitHubPRDetail{}, fmt.Errorf("%w: PR number is required", domain.ErrInvalid)
	}
	rc := a.resolveGitHubContext(ctx, p.ThreadID, p.ProjectID, p.Repo)
	owner, name, ok := splitRepoSlug(rc.RepoSlug)
	if !ok {
		return GitHubPRDetail{}, fmt.Errorf("未检测到有效的 GitHub 仓库（owner/repo）")
	}
	ghBin := ghResolveBinFn()
	if ghBin == "" {
		return GitHubPRDetail{}, fmt.Errorf("未检测到 GitHub CLI (gh)，请先安装 gh 并执行 gh auth login")
	}

	ghCtx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	out, stderr, err := ghRunCmdFn(ghCtx, ghBin, rc.Dir,
		"api", "graphql",
		"-f", "query="+prDetailGraphQLQuery,
		"-f", "owner="+owner,
		"-f", "name="+name,
		"-F", fmt.Sprintf("number=%d", p.Number),
	)
	if err != nil {
		if stderr == "" {
			stderr = err.Error()
		}
		return GitHubPRDetail{}, fmt.Errorf("获取 PR #%d 详情失败: %s", p.Number, stderr)
	}

	var resp struct {
		Data struct {
			Repository struct {
				PullRequest *struct {
					Number           int       `json:"number"`
					Title            string    `json:"title"`
					Body             string    `json:"body"`
					State            string    `json:"state"`
					IsDraft          bool      `json:"isDraft"`
					URL              string    `json:"url"`
					CreatedAt        time.Time `json:"createdAt"`
					UpdatedAt        time.Time `json:"updatedAt"`
					Additions        int       `json:"additions"`
					Deletions        int       `json:"deletions"`
					ChangedFiles     int       `json:"changedFiles"`
					HeadRefName      string    `json:"headRefName"`
					BaseRefName      string    `json:"baseRefName"`
					Mergeable        string    `json:"mergeable"`
					MergeStateStatus string    `json:"mergeStateStatus"`
					ReviewDecision   string    `json:"reviewDecision"`
					Author           *struct {
						Login string `json:"login"`
					} `json:"author"`
					Labels struct {
						Nodes []struct {
							Name string `json:"name"`
						} `json:"nodes"`
					} `json:"labels"`
					ReviewRequests struct {
						Nodes []struct {
							RequestedReviewer struct {
								Login string `json:"login"`
								Name  string `json:"name"`
							} `json:"requestedReviewer"`
						} `json:"nodes"`
					} `json:"reviewRequests"`
					Files struct {
						Nodes []struct {
							Path       string `json:"path"`
							Additions  int    `json:"additions"`
							Deletions  int    `json:"deletions"`
							ChangeType string `json:"changeType"`
						} `json:"nodes"`
					} `json:"files"`
					Comments struct {
						Nodes []struct {
							ID     string `json:"id"`
							Author *struct {
								Login string `json:"login"`
							} `json:"author"`
							Body              string    `json:"body"`
							CreatedAt         time.Time `json:"createdAt"`
							UpdatedAt         time.Time `json:"updatedAt"`
							URL               string    `json:"url"`
							AuthorAssociation string    `json:"authorAssociation"`
						} `json:"nodes"`
					} `json:"comments"`
					Reviews struct {
						Nodes []struct {
							ID     string `json:"id"`
							Author *struct {
								Login string `json:"login"`
							} `json:"author"`
							State       string    `json:"state"`
							Body        string    `json:"body"`
							SubmittedAt time.Time `json:"submittedAt"`
							URL         string    `json:"url"`
						} `json:"nodes"`
					} `json:"reviews"`
					ReviewThreads struct {
						Nodes []struct {
							ID           string `json:"id"`
							Path         string `json:"path"`
							Line         int    `json:"line"`
							OriginalLine int    `json:"originalLine"`
							IsResolved   bool   `json:"isResolved"`
							IsOutdated   bool   `json:"isOutdated"`
							Comments     struct {
								Nodes []struct {
									ID     string `json:"id"`
									Author *struct {
										Login string `json:"login"`
									} `json:"author"`
									Body              string    `json:"body"`
									DiffHunk          string    `json:"diffHunk"`
									CreatedAt         time.Time `json:"createdAt"`
									UpdatedAt         time.Time `json:"updatedAt"`
									URL               string    `json:"url"`
									AuthorAssociation string    `json:"authorAssociation"`
								} `json:"nodes"`
							} `json:"comments"`
						} `json:"nodes"`
					} `json:"reviewThreads"`
					Commits struct {
						Nodes []struct {
							Commit struct {
								StatusCheckRollup *struct {
									Contexts struct {
										Nodes []struct {
											Typename    string    `json:"__typename"`
											Name        string    `json:"name"`
											Status      string    `json:"status"`
											Conclusion  string    `json:"conclusion"`
											DetailsURL  string    `json:"detailsUrl"`
											StartedAt   time.Time `json:"startedAt"`
											CompletedAt time.Time `json:"completedAt"`
											Title       string    `json:"title"`
											Summary     string    `json:"summary"`
											CheckSuite  *struct {
												WorkflowRun *struct {
													DatabaseID int64 `json:"databaseId"`
													Workflow   *struct {
														Name string `json:"name"`
													} `json:"workflow"`
												} `json:"workflowRun"`
											} `json:"checkSuite"`
											Context     string    `json:"context"`
											State       string    `json:"state"`
											TargetURL   string    `json:"targetUrl"`
											Description string    `json:"description"`
											CreatedAt   time.Time `json:"createdAt"`
										} `json:"nodes"`
									} `json:"contexts"`
								} `json:"statusCheckRollup"`
							} `json:"commit"`
						} `json:"nodes"`
					} `json:"commits"`
				} `json:"pullRequest"`
			} `json:"repository"`
		} `json:"data"`
		Errors []struct {
			Message string `json:"message"`
		} `json:"errors"`
	}
	if err := json.Unmarshal(out, &resp); err != nil {
		return GitHubPRDetail{}, fmt.Errorf("解析 PR 详情失败: %w", err)
	}
	pr := resp.Data.Repository.PullRequest
	if pr == nil {
		if len(resp.Errors) > 0 {
			return GitHubPRDetail{}, fmt.Errorf("GitHub API: %s", resp.Errors[0].Message)
		}
		return GitHubPRDetail{}, domain.ErrNotFound
	}

	author := "ghost"
	if pr.Author != nil && pr.Author.Login != "" {
		author = pr.Author.Login
	}
	lbls := make([]string, 0, len(pr.Labels.Nodes))
	for _, l := range pr.Labels.Nodes {
		if l.Name != "" {
			lbls = append(lbls, l.Name)
		}
	}
	reviewers := make([]string, 0, len(pr.ReviewRequests.Nodes))
	for _, rr := range pr.ReviewRequests.Nodes {
		if who := firstNonEmpty(rr.RequestedReviewer.Login, rr.RequestedReviewer.Name); who != "" {
			reviewers = append(reviewers, who)
		}
	}
	files := make([]GitHubPRFile, 0, len(pr.Files.Nodes))
	for _, f := range pr.Files.Nodes {
		files = append(files, GitHubPRFile{
			Path:      f.Path,
			Additions: f.Additions,
			Deletions: f.Deletions,
			Status:    strings.ToLower(f.ChangeType),
		})
	}
	comments := make([]GitHubComment, 0, len(pr.Comments.Nodes))
	for _, cm := range pr.Comments.Nodes {
		who := "ghost"
		if cm.Author != nil && cm.Author.Login != "" {
			who = cm.Author.Login
		}
		comments = append(comments, GitHubComment{
			ID:                cm.ID,
			Author:            who,
			Body:              cm.Body,
			CreatedAt:         cm.CreatedAt,
			UpdatedAt:         cm.UpdatedAt,
			URL:               cm.URL,
			AuthorAssociation: cm.AuthorAssociation,
		})
	}
	reviews := make([]GitHubReview, 0, len(pr.Reviews.Nodes))
	for _, rv := range pr.Reviews.Nodes {
		who := "ghost"
		if rv.Author != nil && rv.Author.Login != "" {
			who = rv.Author.Login
		}
		// Skip empty COMMENTED wrapper reviews that only carry inline reviewThreads.
		if strings.EqualFold(rv.State, "COMMENTED") && strings.TrimSpace(rv.Body) == "" {
			continue
		}
		reviews = append(reviews, GitHubReview{
			ID:          rv.ID,
			Author:      who,
			State:       strings.ToUpper(rv.State),
			Body:        rv.Body,
			SubmittedAt: rv.SubmittedAt,
			URL:         rv.URL,
		})
	}
	threads := make([]GitHubReviewThread, 0, len(pr.ReviewThreads.Nodes))
	for _, th := range pr.ReviewThreads.Nodes {
		tComments := make([]GitHubComment, 0, len(th.Comments.Nodes))
		diffHunk := ""
		for _, tc := range th.Comments.Nodes {
			who := "ghost"
			if tc.Author != nil && tc.Author.Login != "" {
				who = tc.Author.Login
			}
			if diffHunk == "" && tc.DiffHunk != "" {
				diffHunk = trimDiffHunkTail(tc.DiffHunk, 8)
			}
			tComments = append(tComments, GitHubComment{
				ID:                tc.ID,
				Author:            who,
				Body:              tc.Body,
				CreatedAt:         tc.CreatedAt,
				UpdatedAt:         tc.UpdatedAt,
				URL:               tc.URL,
				AuthorAssociation: tc.AuthorAssociation,
			})
		}
		threads = append(threads, GitHubReviewThread{
			ID:           th.ID,
			Path:         th.Path,
			Line:         th.Line,
			OriginalLine: th.OriginalLine,
			DiffHunk:     diffHunk,
			IsResolved:   th.IsResolved,
			IsOutdated:   th.IsOutdated,
			Comments:     tComments,
		})
	}

	var checks []GitHubCheck
	if len(pr.Commits.Nodes) > 0 && pr.Commits.Nodes[0].Commit.StatusCheckRollup != nil {
		for _, n := range pr.Commits.Nodes[0].Commit.StatusCheckRollup.Contexts.Nodes {
			if strings.EqualFold(n.Typename, "StatusContext") {
				checks = append(checks, GitHubCheck{
					Name:       n.Context,
					Status:     strings.ToUpper(n.State),
					Conclusion: strings.ToUpper(n.State),
					DetailsURL: n.TargetURL,
					RunID:      extractRunIDFromURL(n.TargetURL),
					Summary:    n.Description,
					StartedAt:  n.CreatedAt,
				})
				continue
			}
			wfName := ""
			runID := ""
			if n.CheckSuite != nil && n.CheckSuite.WorkflowRun != nil {
				if n.CheckSuite.WorkflowRun.DatabaseID > 0 {
					runID = strconv.FormatInt(n.CheckSuite.WorkflowRun.DatabaseID, 10)
				}
				if n.CheckSuite.WorkflowRun.Workflow != nil {
					wfName = n.CheckSuite.WorkflowRun.Workflow.Name
				}
			}
			if runID == "" {
				runID = extractRunIDFromURL(n.DetailsURL)
			}
			summary := strings.TrimSpace(n.Title)
			if s := strings.TrimSpace(n.Summary); s != "" && s != summary {
				if summary != "" {
					summary += "\n" + s
				} else {
					summary = s
				}
			}
			checks = append(checks, GitHubCheck{
				Name:        n.Name,
				Workflow:    wfName,
				Status:      strings.ToUpper(n.Status),
				Conclusion:  strings.ToUpper(n.Conclusion),
				DetailsURL:  n.DetailsURL,
				RunID:       runID,
				Summary:     summary,
				StartedAt:   n.StartedAt,
				CompletedAt: n.CompletedAt,
			})
		}
	}
	// Sort failing checks first, then pending, then passing.
	sort.SliceStable(checks, func(i, j int) bool {
		rank := func(c GitHubCheck) int {
			switch classifyCheckBucket(c.Status, c.Conclusion) {
			case "fail":
				return 0
			case "pending":
				return 1
			default:
				return 2
			}
		}
		return rank(checks[i]) < rank(checks[j])
	})
	chkSum, chkPass, chkFail, chkPend := summarizeChecks(checks)

	return GitHubPRDetail{
		GitHubPRSummary: GitHubPRSummary{
			Number:            pr.Number,
			Title:             pr.Title,
			State:             strings.ToUpper(pr.State),
			IsDraft:           pr.IsDraft,
			Author:            author,
			HeadRef:           pr.HeadRefName,
			BaseRef:           pr.BaseRefName,
			URL:               pr.URL,
			CreatedAt:         pr.CreatedAt,
			UpdatedAt:         pr.UpdatedAt,
			Additions:         pr.Additions,
			Deletions:         pr.Deletions,
			ChangedFiles:      pr.ChangedFiles,
			CommentsCount:     len(comments) + len(threads),
			ReviewDecision:    pr.ReviewDecision,
			Mergeable:         pr.Mergeable,
			MergeStateStatus:  pr.MergeStateStatus,
			Labels:            lbls,
			CheckSummary:      chkSum,
			CheckPassCount:    chkPass,
			CheckFailCount:    chkFail,
			CheckPendingCount: chkPend,
			IsCurrentBranch:   rc.Branch != "" && strings.EqualFold(strings.TrimSpace(pr.HeadRefName), strings.TrimSpace(rc.Branch)),
		},
		RepoSlug:      rc.RepoSlug,
		CurrentBranch: rc.Branch,
		Body:          pr.Body,
		Reviewers:     reviewers,
		Checks:        checks,
		Files:         files,
		Comments:      comments,
		Reviews:       reviews,
		ReviewThreads: threads,
	}, nil
}

func trimDiffHunkTail(hunk string, maxLines int) string {
	lines := strings.Split(strings.ReplaceAll(hunk, "\r\n", "\n"), "\n")
	if len(lines) <= maxLines {
		return hunk
	}
	header := ""
	if strings.HasPrefix(lines[0], "@@") {
		header = lines[0] + "\n"
		lines = lines[1:]
		maxLines--
	}
	if maxLines < 1 {
		maxLines = 1
	}
	if len(lines) > maxLines {
		lines = lines[len(lines)-maxLines:]
	}
	return header + strings.Join(lines, "\n")
}

func (a *App) githubPRComment(ctx context.Context, p GitHubCommentParams) (GitHubActionResult, error) {
	body := strings.TrimSpace(p.Body)
	if body == "" {
		return GitHubActionResult{}, fmt.Errorf("%w: comment body is required", domain.ErrInvalid)
	}
	rc := a.resolveGitHubContext(ctx, p.ThreadID, p.ProjectID, p.Repo)
	ghBin := ghResolveBinFn()
	if ghBin == "" {
		return GitHubActionResult{}, fmt.Errorf("未检测到 GitHub CLI (gh)")
	}
	ghCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()

	if strings.TrimSpace(p.ReplyThreadID) != "" {
		mutation := `mutation($threadId: ID!, $body: String!) { addPullRequestReviewThreadReply(input: {pullRequestReviewThreadId: $threadId, body: $body}) { comment { id } } }`
		payload, merr := json.Marshal(map[string]any{
			"query": mutation,
			"variables": map[string]any{
				"threadId": strings.TrimSpace(p.ReplyThreadID),
				"body":     body,
			},
		})
		if merr != nil {
			return GitHubActionResult{}, fmt.Errorf("构造评审回复请求失败: %w", merr)
		}
		_, stderr, err := ghRunCmdWithStdinFn(ghCtx, ghBin, rc.Dir, payload, "api", "graphql", "--input", "-")
		if err != nil {
			if stderr == "" {
				stderr = err.Error()
			}
			return GitHubActionResult{}, fmt.Errorf("回复评审线程失败: %s", stderr)
		}
		return GitHubActionResult{OK: true, Message: "已发送评审回复"}, nil
	}

	if p.Number <= 0 || rc.RepoSlug == "" {
		return GitHubActionResult{}, fmt.Errorf("%w: PR number and repo are required", domain.ErrInvalid)
	}
	_, stderr, err := ghRunCmdFn(ghCtx, ghBin, rc.Dir,
		"pr", "comment", strconv.Itoa(p.Number), "-R", rc.RepoSlug, "--body", body)
	if err != nil {
		if stderr == "" {
			stderr = err.Error()
		}
		return GitHubActionResult{}, fmt.Errorf("发送 PR 评论失败: %s", stderr)
	}
	return GitHubActionResult{OK: true, Message: fmt.Sprintf("已在 PR #%d 发表评论", p.Number)}, nil
}

func (a *App) githubPRResolveThread(ctx context.Context, p GitHubResolveThreadParams) (GitHubActionResult, error) {
	tid := strings.TrimSpace(p.ReviewThreadID)
	if tid == "" {
		return GitHubActionResult{}, fmt.Errorf("%w: review thread ID is required", domain.ErrInvalid)
	}
	rc := a.resolveGitHubContext(ctx, p.ThreadID, p.ProjectID, p.Repo)
	ghBin := ghResolveBinFn()
	if ghBin == "" {
		return GitHubActionResult{}, fmt.Errorf("未检测到 GitHub CLI (gh)")
	}
	ghCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()

	mutation := `mutation($threadId: ID!) { resolveReviewThread(input: {threadId: $threadId}) { thread { isResolved } } }`
	if !p.Resolve {
		mutation = `mutation($threadId: ID!) { unresolveReviewThread(input: {threadId: $threadId}) { thread { isResolved } } }`
	}
	payload, merr := json.Marshal(map[string]any{
		"query": mutation,
		"variables": map[string]any{
			"threadId": tid,
		},
	})
	if merr != nil {
		return GitHubActionResult{}, fmt.Errorf("构造评审状态请求失败: %w", merr)
	}
	_, stderr, err := ghRunCmdWithStdinFn(ghCtx, ghBin, rc.Dir, payload, "api", "graphql", "--input", "-")
	if err != nil {
		if stderr == "" {
			stderr = err.Error()
		}
		return GitHubActionResult{}, fmt.Errorf("更新评审状态失败: %s", stderr)
	}
	return GitHubActionResult{OK: true}, nil
}

func (a *App) githubPRReview(ctx context.Context, p GitHubReviewParams) (GitHubActionResult, error) {
	if p.Number <= 0 {
		return GitHubActionResult{}, fmt.Errorf("%w: PR number is required", domain.ErrInvalid)
	}
	rc := a.resolveGitHubContext(ctx, p.ThreadID, p.ProjectID, p.Repo)
	if rc.RepoSlug == "" {
		return GitHubActionResult{}, fmt.Errorf("未检测到 GitHub 仓库")
	}
	ghBin := ghResolveBinFn()
	if ghBin == "" {
		return GitHubActionResult{}, fmt.Errorf("未检测到 GitHub CLI (gh)")
	}
	event := strings.ToUpper(strings.TrimSpace(p.Event))
	body := strings.TrimSpace(p.Body)
	args := []string{"pr", "review", strconv.Itoa(p.Number), "-R", rc.RepoSlug}
	switch event {
	case "APPROVE":
		args = append(args, "--approve")
	case "REQUEST_CHANGES":
		if body == "" {
			return GitHubActionResult{}, fmt.Errorf("请求修改时请填写评审说明")
		}
		args = append(args, "--request-changes")
	default:
		if body == "" {
			return GitHubActionResult{}, fmt.Errorf("评论内容不能为空")
		}
		args = append(args, "--comment")
	}
	if body != "" {
		args = append(args, "--body", body)
	}

	ghCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	_, stderr, err := ghRunCmdFn(ghCtx, ghBin, rc.Dir, args...)
	if err != nil {
		if stderr == "" {
			stderr = err.Error()
		}
		return GitHubActionResult{}, fmt.Errorf("提交评审失败: %s", stderr)
	}
	return GitHubActionResult{OK: true, Message: fmt.Sprintf("已提交 PR #%d 评审", p.Number)}, nil
}

func (a *App) githubPRMerge(ctx context.Context, p GitHubMergeParams) (GitHubActionResult, error) {
	if p.Number <= 0 {
		return GitHubActionResult{}, fmt.Errorf("%w: PR number is required", domain.ErrInvalid)
	}
	rc := a.resolveGitHubContext(ctx, p.ThreadID, p.ProjectID, p.Repo)
	if rc.RepoSlug == "" {
		return GitHubActionResult{}, fmt.Errorf("未检测到 GitHub 仓库")
	}
	ghBin := ghResolveBinFn()
	if ghBin == "" {
		return GitHubActionResult{}, fmt.Errorf("未检测到 GitHub CLI (gh)")
	}

	args := []string{"pr", "merge", strconv.Itoa(p.Number), "-R", rc.RepoSlug}
	switch strings.ToLower(strings.TrimSpace(p.Method)) {
	case "squash":
		args = append(args, "--squash")
	case "rebase":
		args = append(args, "--rebase")
	default:
		args = append(args, "--merge")
	}
	if p.DeleteBranch {
		args = append(args, "--delete-branch")
	}
	if p.Auto {
		args = append(args, "--auto")
	}

	ghCtx, cancel := context.WithTimeout(ctx, 25*time.Second)
	defer cancel()
	_, stderr, err := ghRunCmdFn(ghCtx, ghBin, rc.Dir, args...)
	if err != nil {
		if stderr == "" {
			stderr = err.Error()
		}
		return GitHubActionResult{}, fmt.Errorf("合并 PR #%d 失败: %s", p.Number, stderr)
	}
	msg := fmt.Sprintf("PR #%d 已合并", p.Number)
	if p.Auto {
		msg = fmt.Sprintf("PR #%d 已启用自动合并", p.Number)
	}
	return GitHubActionResult{OK: true, Message: msg}, nil
}

func (a *App) githubPRAction(ctx context.Context, p GitHubPRActionParams) (GitHubActionResult, error) {
	if p.Number <= 0 {
		return GitHubActionResult{}, fmt.Errorf("%w: PR number is required", domain.ErrInvalid)
	}
	rc := a.resolveGitHubContext(ctx, p.ThreadID, p.ProjectID, p.Repo)
	if rc.RepoSlug == "" {
		return GitHubActionResult{}, fmt.Errorf("未检测到 GitHub 仓库")
	}
	ghBin := ghResolveBinFn()
	if ghBin == "" {
		return GitHubActionResult{}, fmt.Errorf("未检测到 GitHub CLI (gh)")
	}

	num := strconv.Itoa(p.Number)
	var args []string
	var okMsg string
	switch strings.ToLower(strings.TrimSpace(p.Action)) {
	case "ready":
		args = []string{"pr", "ready", num, "-R", rc.RepoSlug}
		okMsg = fmt.Sprintf("PR #%d 已转为可评审状态", p.Number)
	case "draft":
		args = []string{"pr", "ready", "--undo", num, "-R", rc.RepoSlug}
		okMsg = fmt.Sprintf("PR #%d 已转为草稿", p.Number)
	case "close":
		args = []string{"pr", "close", num, "-R", rc.RepoSlug}
		okMsg = fmt.Sprintf("PR #%d 已关闭", p.Number)
	case "reopen":
		args = []string{"pr", "reopen", num, "-R", rc.RepoSlug}
		okMsg = fmt.Sprintf("PR #%d 已重新打开", p.Number)
	case "update_branch":
		args = []string{"pr", "update-branch", num, "-R", rc.RepoSlug}
		okMsg = fmt.Sprintf("PR #%d 已同步基线分支", p.Number)
	case "checkout":
		args = []string{"pr", "checkout", num, "-R", rc.RepoSlug}
		okMsg = fmt.Sprintf("已检出 PR #%d 分支", p.Number)
	default:
		return GitHubActionResult{}, fmt.Errorf("%w: unsupported PR action %q", domain.ErrInvalid, p.Action)
	}

	ghCtx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	_, stderr, err := ghRunCmdFn(ghCtx, ghBin, rc.Dir, args...)
	if err != nil {
		if stderr == "" {
			stderr = err.Error()
		}
		return GitHubActionResult{}, fmt.Errorf("执行 PR 操作失败: %s", stderr)
	}
	return GitHubActionResult{OK: true, Message: okMsg}, nil
}

var ghPRURLNumRe = regexp.MustCompile(`/pull/(\d+)`)

func (a *App) githubPRCreate(ctx context.Context, p GitHubPRCreateParams) (GitHubPRCreateResult, error) {
	title := strings.TrimSpace(p.Title)
	if title == "" {
		return GitHubPRCreateResult{}, fmt.Errorf("%w: PR title is required", domain.ErrInvalid)
	}
	rc := a.resolveGitHubContext(ctx, p.ThreadID, p.ProjectID, p.Repo)
	if rc.RepoSlug == "" {
		return GitHubPRCreateResult{}, fmt.Errorf("未检测到 GitHub 仓库")
	}
	ghBin := ghResolveBinFn()
	if ghBin == "" {
		return GitHubPRCreateResult{}, fmt.Errorf("未检测到 GitHub CLI (gh)")
	}
	args := []string{"pr", "create", "-R", rc.RepoSlug, "--title", title, "--body", p.Body}
	if base := strings.TrimSpace(p.Base); base != "" {
		args = append(args, "--base", base)
	}
	if head := strings.TrimSpace(p.Head); head != "" {
		args = append(args, "--head", head)
	}
	if p.Draft {
		args = append(args, "--draft")
	}

	ghCtx, cancel := context.WithTimeout(ctx, 25*time.Second)
	defer cancel()
	out, stderr, err := ghRunCmdFn(ghCtx, ghBin, rc.Dir, args...)
	if err != nil {
		if stderr == "" {
			stderr = err.Error()
		}
		return GitHubPRCreateResult{}, fmt.Errorf("创建 PR 失败: %s", stderr)
	}
	urlStr := strings.TrimSpace(string(out))
	// Sometimes gh prints multiple lines; find the line containing /pull/
	for _, line := range strings.Split(urlStr, "\n") {
		l := strings.TrimSpace(line)
		if strings.Contains(l, "/pull/") {
			urlStr = l
			break
		}
	}
	num := 0
	if m := ghPRURLNumRe.FindStringSubmatch(urlStr); len(m) == 2 {
		num, _ = strconv.Atoi(m[1])
	}
	return GitHubPRCreateResult{Number: num, URL: urlStr}, nil
}

func (a *App) githubPRCheckLog(ctx context.Context, p GitHubCheckLogParams) (GitHubCheckLogResult, error) {
	rc := a.resolveGitHubContext(ctx, p.ThreadID, p.ProjectID, p.Repo)
	runID := strings.TrimSpace(p.RunID)
	if runID == "" {
		runID = extractRunIDFromURL(p.DetailsURL)
	}
	if runID == "" {
		msg := fmt.Sprintf("检查 %q 属于外部 CI，无法通过 GitHub Actions 拉取原始日志。", p.CheckName)
		if p.DetailsURL != "" {
			msg += "\n详情链接: " + p.DetailsURL
		}
		return GitHubCheckLogResult{CheckName: p.CheckName, Log: msg}, nil
	}
	ghBin := ghResolveBinFn()
	if ghBin == "" {
		return GitHubCheckLogResult{}, fmt.Errorf("未检测到 GitHub CLI (gh)")
	}
	args := []string{"run", "view", runID, "--log-failed"}
	if rc.RepoSlug != "" {
		args = append(args, "-R", rc.RepoSlug)
	}
	ghCtx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	out, stderr, err := ghRunCmdFn(ghCtx, ghBin, rc.Dir, args...)
	if err != nil {
		if stderr == "" {
			stderr = err.Error()
		}
		return GitHubCheckLogResult{}, fmt.Errorf("获取检查日志失败: %s", stderr)
	}
	text := strings.TrimSpace(string(out))
	const maxLogBytes = 10000
	truncated := false
	if len(text) > maxLogBytes {
		text = text[len(text)-maxLogBytes:]
		if nl := strings.IndexByte(text, '\n'); nl >= 0 && nl < 200 {
			text = text[nl+1:]
		}
		truncated = true
	}
	return GitHubCheckLogResult{
		RunID:     runID,
		CheckName: p.CheckName,
		Log:       text,
		Truncated: truncated,
	}, nil
}

func (a *App) githubIssueList(ctx context.Context, p GitHubListParams) (GitHubIssueListResult, error) {
	rc := a.resolveGitHubContext(ctx, p.ThreadID, p.ProjectID, p.Repo)
	ghBin := ghResolveBinFn()
	res := GitHubIssueListResult{
		RepoSlug:        rc.RepoSlug,
		GHAvailable:     ghBin != "",
		GHAuthenticated: ghBin != "",
	}
	if rc.RepoSlug == "" {
		return res, nil
	}
	limit := p.Limit
	if limit <= 0 || limit > 60 {
		limit = 30
	}
	state := normalizeIssueStateFilter(p.State)

	if ghBin != "" {
		ghCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
		defer cancel()
		runCmd := ghRunCmdFn
		viewerCh := make(chan string, 1)
		go func() {
			viewerCh <- a.cachedGitHubViewerLoginWithRunner(ghCtx, ghBin, rc.Dir, runCmd)
		}()
		out, stderr, err := runCmd(ghCtx, ghBin, rc.Dir,
			"issue", "list", "-R", rc.RepoSlug, "--state", state, "--limit", strconv.Itoa(limit),
			"--json", "number,title,state,author,url,updatedAt,createdAt,labels,assignees,comments")
		if err == nil {
			var raw []struct {
				Number    int       `json:"number"`
				Title     string    `json:"title"`
				State     string    `json:"state"`
				URL       string    `json:"url"`
				CreatedAt time.Time `json:"createdAt"`
				UpdatedAt time.Time `json:"updatedAt"`
				Author    struct {
					Login string `json:"login"`
				} `json:"author"`
				Labels []struct {
					Name  string `json:"name"`
					Color string `json:"color"`
				} `json:"labels"`
				Assignees []struct {
					Login string `json:"login"`
				} `json:"assignees"`
				Comments []json.RawMessage `json:"comments"`
			}
			if err := json.Unmarshal(out, &raw); err != nil {
				return res, fmt.Errorf("解析 Issues 失败: %w", err)
			}
			issues := make([]GitHubIssueSummary, 0, len(raw))
			for _, it := range raw {
				lbls := make([]string, 0, len(it.Labels))
				lblDetails := make([]GitHubLabel, 0, len(it.Labels))
				for _, l := range it.Labels {
					if l.Name != "" {
						lbls = append(lbls, l.Name)
						lblDetails = append(lblDetails, GitHubLabel{Name: l.Name, Color: strings.TrimPrefix(strings.TrimSpace(l.Color), "#")})
					}
				}
				asgn := make([]string, 0, len(it.Assignees))
				for _, a := range it.Assignees {
					if a.Login != "" {
						asgn = append(asgn, a.Login)
					}
				}
				issues = append(issues, GitHubIssueSummary{
					Number:        it.Number,
					Title:         it.Title,
					State:         strings.ToLower(it.State),
					Author:        it.Author.Login,
					URL:           it.URL,
					CreatedAt:     it.CreatedAt,
					UpdatedAt:     it.UpdatedAt,
					Labels:        lbls,
					LabelDetails:  lblDetails,
					Assignees:     asgn,
					CommentsCount: len(it.Comments),
				})
			}
			res.ViewerLogin = <-viewerCh
			res.Issues = issues
			return res, nil
		}
		if isGHAuthError(stderr) {
			res.GHAuthenticated = false
			res.AuthError = stderr
			return res, nil
		}
		if stderr == "" {
			stderr = err.Error()
		}
		return res, fmt.Errorf("拉取 Issues 失败: %s", stderr)
	}

	// Public REST API fallback when gh is unavailable.
	reqCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	apiURL := fmt.Sprintf("https://api.github.com/repos/%s/issues?state=%s&per_page=%d", rc.RepoSlug, state, limit)
	req, err := http.NewRequestWithContext(reqCtx, http.MethodGet, apiURL, nil)
	if err != nil {
		return res, err
	}
	req.Header.Set("Accept", "application/vnd.github+json")
	req.Header.Set("User-Agent", "Kephal-Workbench")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return res, fmt.Errorf("连接 GitHub 失败: %w", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return res, fmt.Errorf("GitHub Issues 拉取失败 (%s): HTTP %d（私有仓库请先执行 gh auth login）", rc.RepoSlug, resp.StatusCode)
	}
	var restItems []struct {
		Number      int             `json:"number"`
		Title       string          `json:"title"`
		State       string          `json:"state"`
		HTMLURL     string          `json:"html_url"`
		CreatedAt   time.Time       `json:"created_at"`
		UpdatedAt   time.Time       `json:"updated_at"`
		Comments    int             `json:"comments"`
		PullRequest json.RawMessage `json:"pull_request"`
		User        struct {
			Login string `json:"login"`
		} `json:"user"`
		Labels []struct {
			Name  string `json:"name"`
			Color string `json:"color"`
		} `json:"labels"`
		Assignees []struct {
			Login string `json:"login"`
		} `json:"assignees"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&restItems); err != nil {
		return res, err
	}
	issues := make([]GitHubIssueSummary, 0, len(restItems))
	for _, it := range restItems {
		if len(it.PullRequest) > 0 && string(it.PullRequest) != "null" {
			continue
		}
		lbls := make([]string, 0, len(it.Labels))
		lblDetails := make([]GitHubLabel, 0, len(it.Labels))
		for _, l := range it.Labels {
			if l.Name != "" {
				lbls = append(lbls, l.Name)
				lblDetails = append(lblDetails, GitHubLabel{Name: l.Name, Color: strings.TrimPrefix(strings.TrimSpace(l.Color), "#")})
			}
		}
		asgn := make([]string, 0, len(it.Assignees))
		for _, a := range it.Assignees {
			if a.Login != "" {
				asgn = append(asgn, a.Login)
			}
		}
		issues = append(issues, GitHubIssueSummary{
			Number:        it.Number,
			Title:         it.Title,
			State:         strings.ToLower(it.State),
			Author:        it.User.Login,
			URL:           it.HTMLURL,
			CreatedAt:     it.CreatedAt,
			UpdatedAt:     it.UpdatedAt,
			Labels:        lbls,
			LabelDetails:  lblDetails,
			Assignees:     asgn,
			CommentsCount: it.Comments,
		})
	}
	res.ViewerLogin = a.cachedGitHubViewerLogin(reqCtx, ghBin, rc.Dir)
	res.Issues = issues
	return res, nil
}

func (a *App) githubIssueDetail(ctx context.Context, p GitHubDetailParams) (GitHubIssueDetail, error) {
	if p.Number <= 0 {
		return GitHubIssueDetail{}, fmt.Errorf("%w: issue number is required", domain.ErrInvalid)
	}
	rc := a.resolveGitHubContext(ctx, p.ThreadID, p.ProjectID, p.Repo)
	if rc.RepoSlug == "" {
		return GitHubIssueDetail{}, fmt.Errorf("未检测到 GitHub 仓库")
	}
	ghBin := ghResolveBinFn()
	if ghBin == "" {
		return GitHubIssueDetail{}, fmt.Errorf("未检测到 GitHub CLI (gh)，请先安装 gh 并执行 gh auth login")
	}

	ghCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	runCmd := ghRunCmdFn
	viewerCh := make(chan string, 1)
	go func() {
		viewerCh <- a.cachedGitHubViewerLoginWithRunner(ghCtx, ghBin, rc.Dir, runCmd)
	}()
	out, stderr, err := runCmd(ghCtx, ghBin, rc.Dir,
		"issue", "view", strconv.Itoa(p.Number), "-R", rc.RepoSlug,
		"--json", "number,title,body,state,stateReason,closedAt,author,url,createdAt,updatedAt,labels,assignees,milestone,comments,reactionGroups")
	if err != nil {
		if stderr == "" {
			stderr = err.Error()
		}
		return GitHubIssueDetail{}, fmt.Errorf("获取 Issue #%d 详情失败: %s", p.Number, stderr)
	}

	type rawReactionGroup struct {
		Content string `json:"content"`
		Users   struct {
			TotalCount int `json:"totalCount"`
		} `json:"users"`
	}
	var raw struct {
		Number      int       `json:"number"`
		Title       string    `json:"title"`
		Body        string    `json:"body"`
		State       string    `json:"state"`
		StateReason string    `json:"stateReason"`
		URL         string    `json:"url"`
		CreatedAt   time.Time `json:"createdAt"`
		UpdatedAt   time.Time `json:"updatedAt"`
		ClosedAt    time.Time `json:"closedAt"`
		Author      struct {
			Login string `json:"login"`
		} `json:"author"`
		Milestone *struct {
			Title string `json:"title"`
		} `json:"milestone"`
		Labels []struct {
			Name  string `json:"name"`
			Color string `json:"color"`
		} `json:"labels"`
		Assignees []struct {
			Login string `json:"login"`
		} `json:"assignees"`
		ReactionGroups []rawReactionGroup `json:"reactionGroups"`
		Comments       []struct {
			ID     string `json:"id"`
			Author struct {
				Login string `json:"login"`
			} `json:"author"`
			Body              string             `json:"body"`
			CreatedAt         time.Time          `json:"createdAt"`
			UpdatedAt         time.Time          `json:"updatedAt"`
			URL               string             `json:"url"`
			AuthorAssociation string             `json:"authorAssociation"`
			ReactionGroups    []rawReactionGroup `json:"reactionGroups"`
		} `json:"comments"`
	}
	if err := json.Unmarshal(out, &raw); err != nil {
		return GitHubIssueDetail{}, fmt.Errorf("解析 Issue 详情失败: %w", err)
	}

	extractReactions := func(groups []rawReactionGroup) []GitHubReaction {
		var out []GitHubReaction
		for _, g := range groups {
			if g.Content != "" && g.Users.TotalCount > 0 {
				out = append(out, GitHubReaction{Content: g.Content, Count: g.Users.TotalCount})
			}
		}
		return out
	}

	lbls := make([]string, 0, len(raw.Labels))
	lblDetails := make([]GitHubLabel, 0, len(raw.Labels))
	for _, l := range raw.Labels {
		if l.Name != "" {
			lbls = append(lbls, l.Name)
			lblDetails = append(lblDetails, GitHubLabel{Name: l.Name, Color: strings.TrimPrefix(strings.TrimSpace(l.Color), "#")})
		}
	}
	asgn := make([]string, 0, len(raw.Assignees))
	for _, a := range raw.Assignees {
		if a.Login != "" {
			asgn = append(asgn, a.Login)
		}
	}
	comments := make([]GitHubComment, 0, len(raw.Comments))
	for _, cm := range raw.Comments {
		comments = append(comments, GitHubComment{
			ID:                cm.ID,
			Author:            firstNonEmpty(cm.Author.Login, "ghost"),
			Body:              cm.Body,
			CreatedAt:         cm.CreatedAt,
			UpdatedAt:         cm.UpdatedAt,
			URL:               cm.URL,
			AuthorAssociation: cm.AuthorAssociation,
			Reactions:         extractReactions(cm.ReactionGroups),
		})
	}
	ms := ""
	if raw.Milestone != nil {
		ms = raw.Milestone.Title
	}
	return GitHubIssueDetail{
		GitHubIssueSummary: GitHubIssueSummary{
			Number:        raw.Number,
			Title:         raw.Title,
			State:         strings.ToLower(raw.State),
			Author:        firstNonEmpty(raw.Author.Login, "ghost"),
			URL:           raw.URL,
			CreatedAt:     raw.CreatedAt,
			UpdatedAt:     raw.UpdatedAt,
			Labels:        lbls,
			LabelDetails:  lblDetails,
			Assignees:     asgn,
			CommentsCount: len(comments),
		},
		RepoSlug:    rc.RepoSlug,
		Body:        raw.Body,
		Milestone:   ms,
		StateReason: strings.ToUpper(strings.TrimSpace(raw.StateReason)),
		ClosedAt:    raw.ClosedAt,
		Reactions:   extractReactions(raw.ReactionGroups),
		ViewerLogin: <-viewerCh,
		Comments:    comments,
	}, nil
}

func (a *App) cachedGitHubViewerLogin(ctx context.Context, ghBin, dir string) string {
	return a.cachedGitHubViewerLoginWithRunner(ctx, ghBin, dir, ghRunCmdFn)
}

func (a *App) cachedGitHubViewerLoginWithRunner(ctx context.Context, ghBin, dir string, runCmd func(context.Context, string, string, ...string) ([]byte, string, error)) string {
	if a == nil {
		return ""
	}
	const (
		viewerSuccessTTL = 10 * time.Minute
		viewerFailureTTL = time.Minute
	)
	a.ghViewerMu.Lock()
	login := a.ghViewerLogin
	if ghBin == "" || runCmd == nil {
		a.ghViewerMu.Unlock()
		return login
	}
	ttl := viewerSuccessTTL
	if login == "" {
		ttl = viewerFailureTTL
	}
	if !a.ghViewerAt.IsZero() && time.Since(a.ghViewerAt) <= ttl {
		a.ghViewerMu.Unlock()
		return login
	}
	waitCh := a.ghViewerDone
	if waitCh == nil {
		waitCh = make(chan struct{})
		a.ghViewerDone = waitCh
		go func() {
			fetchCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			out, _, err := runCmd(fetchCtx, ghBin, dir, "api", "user", "--jq", ".login")
			fetched := strings.TrimSpace(string(out))
			a.ghViewerMu.Lock()
			a.ghViewerAt = time.Now()
			if err == nil && fetched != "" && !strings.ContainsAny(fetched, " \t\r\n") {
				a.ghViewerLogin = fetched
			}
			done := a.ghViewerDone
			a.ghViewerDone = nil
			a.ghViewerMu.Unlock()
			if done != nil {
				close(done)
			}
		}()
	}
	a.ghViewerMu.Unlock()

	if ctx == nil {
		ctx = context.Background()
	}
	select {
	case <-waitCh:
	case <-ctx.Done():
	}
	a.ghViewerMu.Lock()
	login = a.ghViewerLogin
	a.ghViewerMu.Unlock()
	return login
}

func (a *App) githubIssueComment(ctx context.Context, p GitHubCommentParams) (GitHubActionResult, error) {
	body := strings.TrimSpace(p.Body)
	if p.Number <= 0 || body == "" {
		return GitHubActionResult{}, fmt.Errorf("%w: issue number and body are required", domain.ErrInvalid)
	}
	rc := a.resolveGitHubContext(ctx, p.ThreadID, p.ProjectID, p.Repo)
	if rc.RepoSlug == "" {
		return GitHubActionResult{}, fmt.Errorf("未检测到 GitHub 仓库")
	}
	ghBin := ghResolveBinFn()
	if ghBin == "" {
		return GitHubActionResult{}, fmt.Errorf("未检测到 GitHub CLI (gh)")
	}
	ghCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	_, stderr, err := ghRunCmdFn(ghCtx, ghBin, rc.Dir,
		"issue", "comment", strconv.Itoa(p.Number), "-R", rc.RepoSlug, "--body", body)
	if err != nil {
		if stderr == "" {
			stderr = err.Error()
		}
		return GitHubActionResult{}, fmt.Errorf("发送 Issue 评论失败: %s", stderr)
	}
	return GitHubActionResult{OK: true, Message: fmt.Sprintf("已在 Issue #%d 发表评论", p.Number)}, nil
}

func (a *App) githubIssueState(ctx context.Context, p GitHubIssueStateParams) (GitHubActionResult, error) {
	if p.Number <= 0 {
		return GitHubActionResult{}, fmt.Errorf("%w: issue number is required", domain.ErrInvalid)
	}
	rc := a.resolveGitHubContext(ctx, p.ThreadID, p.ProjectID, p.Repo)
	if rc.RepoSlug == "" {
		return GitHubActionResult{}, fmt.Errorf("未检测到 GitHub 仓库")
	}
	ghBin := ghResolveBinFn()
	if ghBin == "" {
		return GitHubActionResult{}, fmt.Errorf("未检测到 GitHub CLI (gh)")
	}
	sub := "close"
	msg := fmt.Sprintf("Issue #%d 已关闭", p.Number)
	if strings.EqualFold(strings.TrimSpace(p.Action), "reopen") {
		sub = "reopen"
		msg = fmt.Sprintf("Issue #%d 已重新打开", p.Number)
	}
	ghCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	_, stderr, err := ghRunCmdFn(ghCtx, ghBin, rc.Dir,
		"issue", sub, strconv.Itoa(p.Number), "-R", rc.RepoSlug)
	if err != nil {
		if stderr == "" {
			stderr = err.Error()
		}
		return GitHubActionResult{}, fmt.Errorf("更新 Issue 状态失败: %s", stderr)
	}
	return GitHubActionResult{OK: true, Message: msg}, nil
}

func firstNonEmpty(vals ...string) string {
	for _, v := range vals {
		if s := strings.TrimSpace(v); s != "" {
			return s
		}
	}
	return ""
}
