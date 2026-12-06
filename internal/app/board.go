package app

import (
	"context"
	"fmt"
	"maps"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/MoeForge/moego/json"

	"kephal/internal/domain"
	"kephal/internal/ipc"
	agent "kephal/internal/runtime"
	"kephal/internal/terminal"
	"kephal/internal/tern"
)

type BoardItem struct {
	ID            string    `json:"id"`
	ProjectID     string    `json:"project_id"`
	Title         string    `json:"title"`
	Description   string    `json:"description"`
	Source        string    `json:"source"` // "manual", "github", "agent"
	IssueNumber   int       `json:"issue_number,omitempty"`
	IssueURL      string    `json:"issue_url,omitempty"`
	Labels        []string  `json:"labels,omitempty"`
	Column        string    `json:"column"`         // "backlog", "in_progress", "review", "done"
	AssignedAgent string    `json:"assigned_agent"` // "claude", "codex", "agy"
	Workflow      string    `json:"workflow,omitempty"`
	TernBlockID   string    `json:"tern_block_id,omitempty"`
	CreatedAt     time.Time `json:"created_at"`
	UpdatedAt     time.Time `json:"updated_at"`
}

type GitHubIssue struct {
	Number    int       `json:"number"`
	Title     string    `json:"title"`
	Body      string    `json:"body"`
	State     string    `json:"state"`
	URL       string    `json:"url"`
	Labels    []string  `json:"labels,omitempty"`
	UpdatedAt time.Time `json:"updated_at"`
}

type BoardState struct {
	ProjectID   string        `json:"project_id"`
	RepoSlug    string        `json:"repo_slug"`
	GHAvailable bool          `json:"gh_available"`
	Items       []BoardItem   `json:"items"`
	Issues      []GitHubIssue `json:"issues"`
	DAGURL      string        `json:"dag_url"`
	SyncError   string        `json:"sync_error,omitempty"`
}

type BoardQueryParams struct {
	ProjectID    string `json:"project_id"`
	RepoOverride string `json:"repo_override,omitempty"`
}

type BoardCreateParams struct {
	ProjectID     string   `json:"project_id"`
	Title         string   `json:"title"`
	Description   string   `json:"description"`
	Source        string   `json:"source,omitempty"`
	Column        string   `json:"column,omitempty"`
	IssueNumber   int      `json:"issue_number,omitempty"`
	IssueURL      string   `json:"issue_url,omitempty"`
	Labels        []string `json:"labels,omitempty"`
	AssignedAgent string   `json:"assigned_agent,omitempty"`
	Workflow      string   `json:"workflow,omitempty"`
}

type BoardUpdateParams struct {
	ID            string  `json:"id"`
	Column        string  `json:"column,omitempty"`
	AssignedAgent string  `json:"assigned_agent,omitempty"`
	Workflow      *string `json:"workflow,omitempty"`
	TernBlockID   string  `json:"tern_block_id,omitempty"`
	Title         string  `json:"title,omitempty"`
	Description   string  `json:"description,omitempty"`
	DescSet       bool    `json:"desc_set,omitempty"`
}

type BoardDeleteParams struct {
	ID string `json:"id"`
}

type BoardGenerateParams struct {
	ProjectID string `json:"project_id"`
	Runtime   string `json:"runtime"`
	Prompt    string `json:"prompt"`
}

type BoardLaunchParams struct {
	Colors  terminal.DefaultColors `json:"colors,omitzero"`
	ID      string                 `json:"id"`
	Runtime string                 `json:"runtime,omitempty"`
}

type BoardLaunchDAGParams struct {
	Colors    terminal.DefaultColors `json:"colors,omitzero"`
	ProjectID string                 `json:"project_id"`
	Template  string                 `json:"template"`
	Runtime   string                 `json:"runtime"`
	Goal      string                 `json:"goal"`
}

type BoardLaunchResult struct {
	Item BoardItem `json:"item"`
	Tab  TernTab   `json:"tab"`
}

type boardPersisted struct {
	Items      []BoardItem              `json:"items"`
	IssueCache map[string][]GitHubIssue `json:"issue_cache,omitempty"`
	RepoSlugs  map[string]string        `json:"repo_slugs,omitempty"`
}

type boardStore struct {
	path  string
	mu    sync.RWMutex
	write chan struct{}
	data  boardPersisted
}

func newBoardStore(dataDir string) *boardStore {
	bs := &boardStore{
		path:  filepath.Join(dataDir, "board.json"),
		write: make(chan struct{}, 1),
		data: boardPersisted{
			IssueCache: make(map[string][]GitHubIssue),
			RepoSlugs:  make(map[string]string),
		},
	}
	if raw, err := os.ReadFile(bs.path); err == nil {
		_ = json.Unmarshal(raw, &bs.data)
	}
	if bs.data.IssueCache == nil {
		bs.data.IssueCache = make(map[string][]GitHubIssue)
	}
	if bs.data.RepoSlugs == nil {
		bs.data.RepoSlugs = make(map[string]string)
	}
	return bs
}

func (bs *boardStore) mutate(ctx context.Context, edit func(*boardPersisted) bool) error {
	select {
	case bs.write <- struct{}{}:
		defer func() { <-bs.write }()
	case <-ctx.Done():
		return ctx.Err()
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	bs.mu.RLock()
	data := boardPersisted{
		Items:      append([]BoardItem(nil), bs.data.Items...),
		IssueCache: maps.Clone(bs.data.IssueCache),
		RepoSlugs:  maps.Clone(bs.data.RepoSlugs),
	}
	bs.mu.RUnlock()
	if !edit(&data) {
		return nil
	}
	if err := bs.save(data); err != nil {
		return err
	}
	bs.mu.Lock()
	bs.data = data
	bs.mu.Unlock()
	return nil
}

func (bs *boardStore) save(data boardPersisted) error {
	if err := os.MkdirAll(filepath.Dir(bs.path), 0o700); err != nil {
		return err
	}
	b, err := json.MarshalIndent(data, "", "  ")
	if err != nil {
		return err
	}
	tmp := bs.path + ".tmp"
	defer os.Remove(tmp)
	if err := os.WriteFile(tmp, b, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, bs.path)
}

func normalizeBoardColumn(col string) string {
	switch strings.ToLower(strings.TrimSpace(col)) {
	case "backlog", "in_progress", "review", "done":
		return strings.ToLower(strings.TrimSpace(col))
	default:
		return "backlog"
	}
}

func normalizeAssignedAgent(rt string) string {
	switch strings.ToLower(strings.TrimSpace(rt)) {
	case "claude", "codex", "agy", "pi", "dim":
		return strings.ToLower(strings.TrimSpace(rt))
	default:
		return "claude"
	}
}

func (a *App) boardRPC(ctx context.Context, req ipc.Request) (any, error) {
	if a.board == nil {
		return nil, domain.ErrInvalid
	}
	switch req.Method {
	case "board.list":
		p, err := params[BoardQueryParams](req)
		if err != nil {
			return nil, err
		}
		return a.boardSnapshot(ctx, p.ProjectID, ""), nil

	case "board.sync_github":
		p, err := params[BoardQueryParams](req)
		if err != nil {
			return nil, err
		}
		return a.syncBoardGitHub(ctx, p)

	case "board.create":
		p, err := params[BoardCreateParams](req)
		if err != nil {
			return nil, err
		}
		title := strings.TrimSpace(p.Title)
		if title == "" {
			return nil, fmt.Errorf("%w: task title is required", domain.ErrInvalid)
		}
		now := time.Now().UTC()
		src := strings.TrimSpace(p.Source)
		if src == "" {
			src = "manual"
		}

		item := BoardItem{
			ID:            "tsk-" + domain.ID()[:12],
			ProjectID:     p.ProjectID,
			Title:         title,
			Description:   strings.TrimSpace(p.Description),
			Source:        src,
			IssueNumber:   p.IssueNumber,
			IssueURL:      strings.TrimSpace(p.IssueURL),
			Labels:        p.Labels,
			Column:        normalizeBoardColumn(p.Column),
			AssignedAgent: normalizeAssignedAgent(p.AssignedAgent),
			Workflow:      strings.TrimSpace(p.Workflow),
			CreatedAt:     now,
			UpdatedAt:     now,
		}
		if err := a.board.mutate(ctx, func(data *boardPersisted) bool {
			if p.IssueNumber > 0 {
				for _, existing := range data.Items {
					if existing.ProjectID == p.ProjectID && existing.IssueNumber == p.IssueNumber {
						return false
					}
				}
			}
			data.Items = append([]BoardItem{item}, data.Items...)
			return true
		}); err != nil {
			return nil, err
		}
		return a.boardSnapshot(ctx, p.ProjectID, ""), nil

	case "board.update":
		p, err := params[BoardUpdateParams](req)
		if err != nil || strings.TrimSpace(p.ID) == "" {
			return nil, domain.ErrInvalid
		}
		var projID string
		if err := a.board.mutate(ctx, func(data *boardPersisted) bool {
			for i := range data.Items {
				it := &data.Items[i]
				if it.ID != p.ID {
					continue
				}
				projID = it.ProjectID
				if p.Column != "" {
					it.Column = normalizeBoardColumn(p.Column)
				}
				if p.AssignedAgent != "" {
					it.AssignedAgent = normalizeAssignedAgent(p.AssignedAgent)
				}
				if p.Workflow != nil {
					it.Workflow = strings.TrimSpace(*p.Workflow)
				}
				if p.TernBlockID != "" {
					it.TernBlockID = strings.TrimSpace(p.TernBlockID)
				}
				if strings.TrimSpace(p.Title) != "" {
					it.Title = strings.TrimSpace(p.Title)
				}
				if p.Description != "" || p.DescSet {
					it.Description = strings.TrimSpace(p.Description)
				}
				it.UpdatedAt = time.Now().UTC()
				return true
			}
			return false
		}); err != nil {
			return nil, err
		}
		return a.boardSnapshot(ctx, projID, ""), nil

	case "board.delete":
		p, err := params[BoardDeleteParams](req)
		if err != nil || strings.TrimSpace(p.ID) == "" {
			return nil, domain.ErrInvalid
		}
		var projID string
		if err := a.board.mutate(ctx, func(data *boardPersisted) bool {
			kept := make([]BoardItem, 0, len(data.Items))
			for _, it := range data.Items {
				if it.ID == p.ID {
					projID = it.ProjectID
					continue
				}
				kept = append(kept, it)
			}
			changed := len(kept) != len(data.Items)
			data.Items = kept
			return changed
		}); err != nil {
			return nil, err
		}
		return a.boardSnapshot(ctx, projID, ""), nil

	case "board.generate":
		p, err := params[BoardGenerateParams](req)
		if err != nil {
			return nil, err
		}
		return a.generateBoardTasks(ctx, p)

	case "board.launch_tern":
		p, err := params[BoardLaunchParams](req)
		if err != nil {
			return nil, err
		}
		return a.launchBoardItemInTern(ctx, p)

	case "board.launch_dag":
		p, err := params[BoardLaunchDAGParams](req)
		if err != nil {
			return nil, err
		}
		return a.launchDAGWorkflowInTern(ctx, p)

	default:
		return nil, domain.ErrInvalid
	}
}

func (a *App) boardSnapshot(ctx context.Context, projectID, syncErr string) BoardState {
	if a.tern != nil {
		_ = a.tern.EnsureStarted(ctx)
	}
	ghAvailable := ghResolveBinFn() != ""
	var projPath string
	if projectID != "" {
		if proj, err := a.projectByID(ctx, projectID); err == nil {
			projPath = proj.Path
		}
	}
	detectedSlug := detectGitHubSlug(projPath)

	a.board.mu.RLock()
	var items []BoardItem
	for _, it := range a.board.data.Items {
		if projectID == "" || it.ProjectID == projectID || it.ProjectID == "" {
			items = append(items, it)
		}
	}
	slug := a.board.data.RepoSlugs[projectID]
	if slug == "" {
		slug = detectedSlug
	}
	issues := append([]GitHubIssue(nil), a.board.data.IssueCache[projectID]...)
	a.board.mu.RUnlock()

	var dagURL string
	if a.tern != nil {
		dagURL = a.tern.DAGURL()
	}
	return BoardState{
		ProjectID:   projectID,
		RepoSlug:    slug,
		GHAvailable: ghAvailable,
		Items:       items,
		Issues:      issues,
		DAGURL:      dagURL,
		SyncError:   syncErr,
	}
}

func parseGitHubSlugFromRemote(remote string) string {
	r := strings.TrimSpace(remote)
	r = strings.TrimSuffix(r, ".git")
	for _, prefix := range []string{
		"https://github.com/",
		"http://github.com/",
		"ssh://git@github.com/",
		"git@github.com:",
	} {
		if strings.HasPrefix(r, prefix) {
			rest := strings.TrimPrefix(r, prefix)
			parts := strings.Split(strings.Trim(rest, "/"), "/")
			if len(parts) >= 2 && parts[0] != "" && parts[1] != "" {
				return parts[0] + "/" + parts[1]
			}
		}
	}
	if parts := strings.Split(strings.Trim(r, "/"), "/"); len(parts) == 2 && !strings.Contains(r, ":") && !strings.Contains(r, " ") {
		return parts[0] + "/" + parts[1]
	}
	return ""
}

func detectGitHubSlug(projectPath string) string {
	if strings.TrimSpace(projectPath) == "" {
		return ""
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	out, err := runSilentGitOutput(ctx, projectPath, "remote", "get-url", "origin")
	if err != nil {
		return ""
	}
	return parseGitHubSlugFromRemote(string(out))
}

func (a *App) syncBoardGitHub(ctx context.Context, p BoardQueryParams) (BoardState, error) {
	var projPath string
	if p.ProjectID != "" {
		if proj, err := a.projectByID(ctx, p.ProjectID); err == nil {
			projPath = proj.Path
		}
	}
	slug := parseGitHubSlugFromRemote(p.RepoOverride)
	if slug == "" {
		a.board.mu.RLock()
		slug = a.board.data.RepoSlugs[p.ProjectID]
		a.board.mu.RUnlock()
	}
	if slug == "" {
		slug = detectGitHubSlug(projPath)
	}
	if slug == "" {
		return a.boardSnapshot(ctx, p.ProjectID, "未检测到 GitHub 远端仓库（请输入 owner/repo 后同步）"), nil
	}

	issues, err := fetchGitHubIssues(ctx, slug, projPath)
	if err != nil {
		return a.boardSnapshot(ctx, p.ProjectID, err.Error()), nil
	}

	if err := a.board.mutate(ctx, func(data *boardPersisted) bool {
		data.RepoSlugs[p.ProjectID] = slug
		data.IssueCache[p.ProjectID] = issues
		return true
	}); err != nil {
		return BoardState{}, err
	}

	return a.boardSnapshot(ctx, p.ProjectID, ""), nil
}

func fetchGitHubIssues(ctx context.Context, slug, cwd string) ([]GitHubIssue, error) {
	if ghBin := ghResolveBinFn(); ghBin != "" {
		ghCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
		stdout, _, runErr := ghRunCmdFn(ghCtx, ghBin, cwd,
			"issue", "list", "-R", slug, "--state", "open", "--limit", "30",
			"--json", "number,title,body,state,url,labels,updatedAt")
		cancel()
		if runErr == nil {
			var raw []struct {
				Number    int       `json:"number"`
				Title     string    `json:"title"`
				Body      string    `json:"body"`
				State     string    `json:"state"`
				URL       string    `json:"url"`
				UpdatedAt time.Time `json:"updatedAt"`
				Labels    []struct {
					Name string `json:"name"`
				} `json:"labels"`
			}
			if json.Unmarshal(stdout, &raw) == nil {
				out := make([]GitHubIssue, 0, len(raw))
				for _, it := range raw {
					lbls := make([]string, 0, len(it.Labels))
					for _, l := range it.Labels {
						if l.Name != "" {
							lbls = append(lbls, l.Name)
						}
					}
					out = append(out, GitHubIssue{
						Number:    it.Number,
						Title:     it.Title,
						Body:      it.Body,
						State:     strings.ToLower(it.State),
						URL:       it.URL,
						Labels:    lbls,
						UpdatedAt: it.UpdatedAt,
					})
				}
				return out, nil
			}
		}
	}

	// Fallback to public GitHub REST API for public repositories.
	reqCtx, cancel := context.WithTimeout(ctx, 8*time.Second)
	defer cancel()
	apiURL := fmt.Sprintf("https://api.github.com/repos/%s/issues?state=open&per_page=30", slug)
	req, err := http.NewRequestWithContext(reqCtx, http.MethodGet, apiURL, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Accept", "application/vnd.github+json")
	req.Header.Set("User-Agent", "Kephal-Workbench")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return nil, fmt.Errorf("连接 GitHub 失败: %w", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("GitHub Issues 拉取失败 (%s): HTTP %d（私有仓库请先执行 gh auth login）", slug, resp.StatusCode)
	}
	var restItems []struct {
		Number      int             `json:"number"`
		Title       string          `json:"title"`
		Body        string          `json:"body"`
		State       string          `json:"state"`
		HTMLURL     string          `json:"html_url"`
		UpdatedAt   time.Time       `json:"updated_at"`
		PullRequest json.RawMessage `json:"pull_request"`
		Labels      []struct {
			Name string `json:"name"`
		} `json:"labels"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&restItems); err != nil {
		return nil, err
	}
	out := make([]GitHubIssue, 0, len(restItems))
	for _, it := range restItems {
		if len(it.PullRequest) > 0 && string(it.PullRequest) != "null" {
			continue
		}
		lbls := make([]string, 0, len(it.Labels))
		for _, l := range it.Labels {
			if l.Name != "" {
				lbls = append(lbls, l.Name)
			}
		}
		out = append(out, GitHubIssue{
			Number:    it.Number,
			Title:     it.Title,
			Body:      it.Body,
			State:     strings.ToLower(it.State),
			URL:       it.HTMLURL,
			Labels:    lbls,
			UpdatedAt: it.UpdatedAt,
		})
	}
	return out, nil
}

func (a *App) generateBoardTasks(parent context.Context, p BoardGenerateParams) (BoardState, error) {
	goal := strings.TrimSpace(p.Prompt)
	if goal == "" {
		return BoardState{}, fmt.Errorf("%w: prompt is required", domain.ErrInvalid)
	}
	rt := normalizeAssignedAgent(p.Runtime)
	adapter := a.adapters[rt]
	if adapter == nil {
		for _, cand := range []string{"claude", "codex", "agy", "pi", "dim"} {
			if a.adapters[cand] != nil {
				rt = cand
				adapter = a.adapters[cand]
				break
			}
		}
	}
	if adapter == nil {
		return BoardState{}, fmt.Errorf("%w: no runtime adapter available", domain.ErrInvalid)
	}

	var workdir string
	if p.ProjectID != "" {
		if proj, err := a.projectByID(parent, p.ProjectID); err == nil {
			workdir = proj.Path
		}
	}
	settings := a.runtimeSettings()
	cfg := settings.ConfigFor(rt)
	model := strings.TrimSpace(cfg.Model)
	if domain.IsOrchestratorModel(model) {
		model = ""
	}

	ctx, cancel := context.WithTimeout(parent, 45*time.Second)
	defer cancel()
	controls := make(chan agent.Control, 4)
	sink := &titleCollectorSink{controls: controls}
	prompt := strings.Join([]string{
		"You are decomposing a software engineering goal into 2 to 5 concrete, independently verifiable board tasks.",
		"Reply with ONLY a valid JSON array (no markdown prose outside JSON). Each element must have:",
		`{"title": "short task title", "description": "clear scope, files/blackbox checks, and acceptance criteria", "agent": "claude|codex|agy|pi|dim", "workflow": "pr_merge|bug_fix|direct_cli"}`,
		"Match the user's language (Simplified Chinese if Chinese).",
		"",
		"Goal:",
		goal,
	}, "\n")

	outcome := adapter.Execute(ctx, agent.Spec{
		Thread: domain.Thread{
			ID:             "",
			Runtime:        rt,
			Model:          model,
			Role:           "planner",
			Worktree:       workdir,
			PermissionMode: domain.ModeApprovalRequired,
			Effort:         domain.EffortMedium,
		},
		Run: domain.Run{
			ID:        "boardgen-" + domain.ID()[:10],
			Kind:      "title",
			Input:     prompt,
			CreatedAt: time.Now().UTC(),
		},
		Config: cfg,
	}, sink, controls)

	parsed := parseGeneratedBoardTasks(sink.Text())
	if len(parsed) == 0 {
		detail := strings.TrimSpace(outcome.Detail)
		if detail == "" {
			detail = "Agent 未返回可解析的 JSON 任务数组"
		}
		return a.boardSnapshot(parent, p.ProjectID, detail), fmt.Errorf("AI 生成任务失败: %s", detail)
	}

	now := time.Now().UTC()
	newItems := make([]BoardItem, 0, len(parsed))
	for _, g := range parsed {
		t := strings.TrimSpace(g.Title)
		if t == "" {
			continue
		}
		ag := g.Agent
		if ag == "" {
			ag = rt
		}
		newItems = append(newItems, BoardItem{
			ID:            "tsk-" + domain.ID()[:12],
			ProjectID:     p.ProjectID,
			Title:         t,
			Description:   strings.TrimSpace(g.Description),
			Source:        "agent",
			Column:        "backlog",
			AssignedAgent: normalizeAssignedAgent(ag),
			Workflow:      strings.TrimSpace(g.Workflow),
			CreatedAt:     now,
			UpdatedAt:     now,
		})
	}

	if err := a.board.mutate(parent, func(data *boardPersisted) bool {
		data.Items = append(newItems, data.Items...)
		return true
	}); err != nil {
		return BoardState{}, err
	}
	return a.boardSnapshot(parent, p.ProjectID, ""), nil
}

type generatedTaskSpec struct {
	Title       string `json:"title"`
	Description string `json:"description"`
	Agent       string `json:"agent"`
	Workflow    string `json:"workflow"`
}

func parseGeneratedBoardTasks(raw string) []generatedTaskSpec {
	s := strings.TrimSpace(raw)
	if s == "" {
		return nil
	}
	start := strings.IndexByte(s, '[')
	end := strings.LastIndexByte(s, ']')
	if start >= 0 && end > start {
		s = s[start : end+1]
	}
	var out []generatedTaskSpec
	if json.Unmarshal([]byte(s), &out) == nil && len(out) > 0 {
		return out
	}
	return nil
}

func (a *App) launchBoardItemInTern(ctx context.Context, p BoardLaunchParams) (BoardLaunchResult, error) {
	if a.tern == nil {
		return BoardLaunchResult{}, domain.ErrInvalid
	}
	a.board.mu.RLock()
	var item BoardItem
	found := false
	for _, it := range a.board.data.Items {
		if it.ID == p.ID {
			item = it
			found = true
			break
		}
	}
	a.board.mu.RUnlock()
	if !found {
		return BoardLaunchResult{}, domain.ErrNotFound
	}

	rt := item.AssignedAgent
	if strings.TrimSpace(p.Runtime) != "" {
		rt = normalizeAssignedAgent(p.Runtime)
	}
	var cwd string
	if item.ProjectID != "" {
		if proj, err := a.projectByID(ctx, item.ProjectID); err == nil {
			cwd = proj.Path
		}
	}

	tasksDir := filepath.Join(a.dataDir, "tern", "tasks")
	_ = os.MkdirAll(tasksDir, 0o700)
	taskFile := filepath.Join(tasksDir, item.ID+".md")
	var contract strings.Builder
	fmt.Fprintf(&contract, "# Task: %s\n", item.Title)
	fmt.Fprintf(&contract, "- Task ID: `%s`\n- Assigned Agent: `%s`\n", item.ID, rt)
	if item.IssueNumber > 0 {
		fmt.Fprintf(&contract, "- GitHub Issue: #%d (%s)\n", item.IssueNumber, item.IssueURL)
	}
	if item.Workflow != "" {
		fmt.Fprintf(&contract, "- Workflow: `%s`\n", item.Workflow)
	}
	if item.Description != "" {
		fmt.Fprintf(&contract, "\n## Description & Acceptance Criteria\n%s\n", item.Description)
	}
	_ = os.WriteFile(taskFile, []byte(contract.String()), 0o600)

	shortTitle := item.Title
	if utf8.RuneCountInString(shortTitle) > 18 {
		r := []rune(shortTitle)
		shortTitle = string(r[:18]) + "…"
	}
	tabName := fmt.Sprintf("%s · %s", strings.ToUpper(rt), shortTitle)
	if item.IssueNumber > 0 {
		tabName = fmt.Sprintf("%s · #%d %s", strings.ToUpper(rt), item.IssueNumber, shortTitle)
	}

	tab, err := a.spawnCLITab(ctx, tern.SpawnParams{
		Name:      tabName,
		AgentKind: rt,
		Cwd:       cwd,
		TaskFile:  taskFile,
		Colors:    p.Colors,
	})
	if err != nil {
		return BoardLaunchResult{}, err
	}

	if err := a.board.mutate(ctx, func(data *boardPersisted) bool {
		for i := range data.Items {
			if data.Items[i].ID == item.ID {
				data.Items[i].Column = "in_progress"
				data.Items[i].AssignedAgent = rt
				data.Items[i].TernBlockID = tab.BlockID
				data.Items[i].UpdatedAt = time.Now().UTC()
				item = data.Items[i]
				break
			}
		}
		return true
	}); err != nil {
		return BoardLaunchResult{}, err
	}

	return BoardLaunchResult{Item: item, Tab: tab}, nil
}

func dagTemplateSpec(tpl string) (key, label, defaultGoal, stages string) {
	switch strings.ToLower(strings.TrimSpace(tpl)) {
	case "bug_fix":
		return "bug_fix",
			"Bug 复现与修复闭环流",
			"排查并复现当前仓库中的缺陷，先补齐可失败的复现用例，再完成最小化源码修复并通过回归验证",
			"1. [Trigger] 冻结复现条件与故障现象\n2. [Blackbox Container · deny src / rw tests] 编写复现测试捕获真实失败日志\n3. [System-1 Judge · mude-1.0] 校验失败特征是否命中缺陷描述 (POST http://127.0.0.1:8790/v1/systemone)\n4. [Whitebox Fix · rw src / ro tests] 在只读测试约束下修复业务源码并通过全部回归测试"
	case "feature":
		return "feature",
			"新功能双轨契约流",
			"按双轨契约模式立项开发：先冻结接口与交互契约，再同步推进源码实现与独立黑盒验收测试",
			"1. [Contract Freeze] 先产出接口/UI 行为契约并写入共享文档\n2. [Track A · 白盒实现 (rw src / ro tests)] 按契约实现核心代码\n3. [Track B · 黑盒测试 (deny src / rw tests)] 仅凭契约独立编写验收测试\n4. [System-1 Judge · mude-1.0 / OpenJev] 双轨合流门禁校验"
	default:
		return "pr_merge",
			"PR Merge 双盲验收流",
			"对当前分支改动执行 PR Merge 双盲验收流：运行测试与架构审查，并汇总门禁合入结论",
			"1. [Supervisor Trigger] 梳理当前分支 git diff 与变更边界\n2. [Blackbox Verification · deny src / rw tests] 运行黑盒行为与回归测试\n3. [Readonly Code Review · ro all] 审查并发安全、错误处理与架构边界\n4. [System-1 Judge · mude-1.0] 汇总证据进行 accepted / retry_fix 门禁判定 (POST http://127.0.0.1:8790/v1/systemone)"
	}
}

func (a *App) launchDAGWorkflowInTern(ctx context.Context, p BoardLaunchDAGParams) (BoardLaunchResult, error) {
	if a.tern == nil {
		return BoardLaunchResult{}, domain.ErrInvalid
	}
	rt := normalizeAssignedAgent(p.Runtime)
	tplKey, tplLabel, defaultGoal, stages := dagTemplateSpec(p.Template)
	if strings.TrimSpace(p.Template) != "" {
		tplKey = strings.TrimSpace(p.Template)
	}
	if savedRaw := a.tern.LoadWorkflowJSON(tplKey); len(savedRaw) > 2 {
		var savedDoc struct {
			Name  string `json:"name"`
			Nodes []struct {
				ID      string `json:"id"`
				Title   string `json:"title"`
				Kind    string `json:"kind"`
				Runner  string `json:"runner"`
				Sandbox string `json:"sandbox"`
				Desc    string `json:"desc"`
				Prompt  string `json:"prompt"`
				Choices string `json:"choices"`
			} `json:"nodes"`
		}
		if json.Unmarshal(savedRaw, &savedDoc) == nil && len(savedDoc.Nodes) > 0 {
			if strings.TrimSpace(savedDoc.Name) != "" {
				tplLabel = strings.TrimSpace(savedDoc.Name)
			}
			var sb strings.Builder
			for i, nd := range savedDoc.Nodes {
				fmt.Fprintf(&sb, "%d. [%s · runner=%s · %s] %s\n", i+1, nd.Title, nd.Runner, nd.Sandbox, nd.Desc)
				if strings.TrimSpace(nd.Prompt) != "" {
					fmt.Fprintf(&sb, "   - 指令/脚本: %s\n", strings.TrimSpace(nd.Prompt))
				}
				if strings.TrimSpace(nd.Choices) != "" {
					fmt.Fprintf(&sb, "   - 路由分支: %s\n", strings.TrimSpace(nd.Choices))
				}
			}
			stages = sb.String()
		}
	}
	goal := strings.TrimSpace(p.Goal)
	if goal == "" {
		goal = defaultGoal
	}

	var cwd string
	if p.ProjectID != "" {
		if proj, err := a.projectByID(ctx, p.ProjectID); err == nil {
			cwd = proj.Path
		}
	}

	now := time.Now().UTC()
	itemID := "dag-" + domain.ID()[:10]
	title := fmt.Sprintf("[%s] %s", tplLabel, goal)
	if utf8.RuneCountInString(title) > 56 {
		r := []rune(title)
		title = string(r[:56]) + "…"
	}

	tasksDir := filepath.Join(a.dataDir, "tern", "tasks")
	_ = os.MkdirAll(tasksDir, 0o700)
	taskFile := filepath.Join(tasksDir, itemID+".md")

	var contract strings.Builder
	fmt.Fprintf(&contract, "# Kephal DAG 编排执行契约 · %s\n\n", tplLabel)
	fmt.Fprintf(&contract, "- Run ID: `%s`\n- 主管 Agent (Lead Orchestrator): `%s`\n- 模板标识: `%s`\n\n", itemID, rt, tplKey)
	fmt.Fprintf(&contract, "## 任务目标\n%s\n\n", goal)
	fmt.Fprintf(&contract, "## 有界状态图拓扑 (Bounded DAG Stages)\n%s\n", stages)
	if rawDAG := a.tern.DAGStateJSON(); len(rawDAG) > 2 {
		fmt.Fprintf(&contract, "\n## 当前画布自定义节点快照 (DAG JSON)\n```json\n%s\n```\n", string(rawDAG))
	}

	_ = os.WriteFile(taskFile, []byte(contract.String()), 0o600)

	shortGoal := goal
	if utf8.RuneCountInString(shortGoal) > 14 {
		r := []rune(shortGoal)
		shortGoal = string(r[:14]) + "…"
	}
	tabName := fmt.Sprintf("DAG主管 · %s · %s", strings.ToUpper(rt), shortGoal)
	kickoffPrompt := fmt.Sprintf("你是本次「%s」的主管 Agent。任务目标：%s。请先阅读编排契约文件 %s ，按其中的 DAG 阶段依次推进并向我汇报关键门禁结果。", tplLabel, goal, taskFile)

	tab, err := a.spawnCLITab(ctx, tern.SpawnParams{
		Name:          tabName,
		AgentKind:     rt,
		Cwd:           cwd,
		TaskFile:      taskFile,
		InitialPrompt: kickoffPrompt,
		Colors:        p.Colors,
	})
	if err != nil {
		return BoardLaunchResult{}, err
	}

	item := BoardItem{
		ID:            itemID,
		ProjectID:     p.ProjectID,
		Title:         title,
		Description:   goal,
		Source:        "dag",
		Column:        "in_progress",
		AssignedAgent: rt,
		Workflow:      tplKey,
		TernBlockID:   tab.BlockID,
		CreatedAt:     now,
		UpdatedAt:     now,
	}
	if err := a.board.mutate(ctx, func(data *boardPersisted) bool {
		data.Items = append([]BoardItem{item}, data.Items...)
		return true
	}); err != nil {
		return BoardLaunchResult{}, err
	}

	return BoardLaunchResult{Item: item, Tab: tab}, nil
}
