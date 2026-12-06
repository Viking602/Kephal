package ui

import (
	"context"
	"fmt"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"github.com/egoist/mygo"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/display"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"

	"kephal/internal/app"
	"kephal/internal/store"
	"kephal/internal/tern"
	"kephal/internal/ui/kubai"
)

const (
	workbenchSessions = ""
	workbenchBoard    = "board"
	workbenchCLI      = "cli"
	workbenchDAG      = "dag"
)

type workbenchUIState struct {
	mode    string // "", "board", "cli", "dag"
	cliMode bool   // false = GUI 模式 (原生对话栏), true = CLI 模式 (多标签 Tern 终端代替 GUI 栏)

	// Tern / Multi-Host CLI state
	ternStatus        app.TernStatus
	ternLoading       bool
	ternLoaded        bool
	ternFetchedAt     time.Time
	ternStatusGen     uint64
	initialCLIRecovered bool
	composingCLI      bool   // true = 右侧主舞台显示「CLI Agent 对话启动台」（对标 GUI 新建会话页）
	cliComposeGen     int    // bumped when intentionally entering CLI Launchpad
	wsOverlayOpen     bool   // true when narrow floating Workspace sheet overlays the stage
	cliAgent          string // "claude", "codex", "agy", "shell"
	cliPromptDraft    string
	cliPromptFocus    bool
	cliProjMenuOpen   bool
	cliAgentMenuOpen  bool
	cliHostMenuOpen   bool
	cliShellMenuOpen  bool
	topBranchMenuOpen bool
	lastSeenSpawnBlk  string
	activeBlockID     string
	activeCaptText    string
	ternInputDraft    string
	ternWebView       *mygo.WebView
	ternWebViewURL    string
	cliPTYs           map[string]*cliPTYClientView
	closingBlocks     map[string]struct{}

	// CLI Mode & Workbench transitions (deterministic, strictly 0-FPS settling)
	stageAnim       settingsRevealAnim
	sidebarModeAnim settingsRevealAnim
	cliSubViewAnim  settingsRevealAnim
	cliAgentAnim    settingsRevealAnim
	cliComposeAnim  cliComposeStaggerState
	cliLiveDotAnim  presenceAnim
	dagNavBadgeAnim presenceAnim
	lastStageOrder  int
	cliTabRects     map[string]ui.Rect
	cliListRect     ui.Rect
	cliGlideActive  bool

	// Task Board state
	boardState          app.BoardState
	boardLoading        bool
	boardLoadProject    string
	boardLoadCancel     context.CancelFunc
	boardLoadGen        uint64
	boardRetryAt        time.Time
	boardLoaded         bool
	boardSyncingGH      bool
	boardLoadedProj     string
	lastSyncErrToast    string
	boardSubTab         int // 0 = 看板 (Kanban), 1 = GitHub Issues
	boardSearch         string
	boardAgentFilter    string // "", "claude", "codex", "agy", "pi", "dim"
	boardSourceFilter   string // "", "github", "agent", "dag", "manual"
	boardIssueSearch    string
	boardProjMenuOpen   bool
	boardSourceMenuOpen bool
	repoSlugDraft       string
	newTaskOpen         bool
	newTaskTitle        string
	newTaskDesc         string
	newTaskAgent        string // "claude", "codex", "agy", "pi", "dim"
	newTaskWorkflow     string // "pr_merge", "bug_fix", "feature", "direct_cli"
	newTaskColumn       string // "backlog", "in_progress"
	aiGenOpen           bool
	aiGenRuntime        string // "claude", "codex", "agy", "pi", "dim"
	aiGenPrompt         string
	aiGenBusy           bool
	selectedTaskID      string
	editTaskID          string
	editTaskTitle       string
	editTaskDesc        string
	editTaskAgent       string
	editTaskWorkflow    string
	editTaskColumn      string
	draggingTaskID      string
	dragHoverCol        string
	boardColRects       map[string]ui.Rect

	// Native GPU DAG Canvas & Lead Agent Kickoff state (Zero WebView)
	dagSubTab        int    // 0 = 模板编辑器 (Template Editor), 1 = 节点编辑器 (Node Plugin Editor)
	dagTemplate      string // "pr_merge", "bug_fix", "feature", or custom_<id>
	dagLeadAgent     string // "claude", "codex", "agy", "pi", "dim"
	dagTplMenuOpen   bool
	dagAgentMenuOpen bool
	dagGoalDraft     string
	dagLaunching     bool
	judgeRunning     bool
	judgeResult      *app.JudgeWorkflowResult
	judgeErr         string
	dag              dagStudioUIState
}

func (s *desktop) closeWorkbenchWebViews() {
	s.closeAllCLIBuiltinPTYs()
	if s.workbench.ternWebView != nil {
		s.workbench.ternWebView.Destroy()
		s.workbench.ternWebView = nil
		s.workbench.ternWebViewURL = ""
	}
}

func (s *desktop) activeBoardProjectID() string {
	if s.project != "" && s.projectFor(s.project).ID != "" {
		return s.project
	}
	if ids := s.activeFilterProjectIDs(); len(ids) > 0 {
		return ids[0]
	}
	if vis := s.sortedVisibleProjects(); len(vis) > 0 {
		return vis[0].ID
	}
	if len(s.snapshot.Projects) > 0 {
		return s.snapshot.Projects[0].ID
	}
	return ""
}

func (s *desktop) selectWorkbenchProject(projectID string) {
	if projectID == "" {
		return
	}
	s.project = projectID
	s.prefs.Project = projectID
	s.persistLayout()
	if s.workbench.mode == workbenchBoard {
		s.workbench.selectedTaskID = ""
		s.ensureBoardLoaded(true)
	} else if s.workbench.mode == workbenchCLI && s.prefs.ShowWorkspace {
		s.refreshPanel()
	}
}

func (s *desktop) setCLIMode(cli bool) {
	s.workbench.cliMode = cli
	s.prefs.CLIMode = cli
	s.persistLayout()
	if cli {
		s.setWorkbenchMode(workbenchCLI)
	} else {
		s.workbench.composingCLI = false
		s.setWorkbenchMode(workbenchSessions)
	}
}

func (s *desktop) openNewCLISession() {
	s.composingNew = false
	s.settings = false
	s.narrowSidebarDrawerOpen = false
	s.workbench.cliMode = true
	s.workbench.mode = workbenchCLI
	s.workbench.composingCLI = true
	s.workbench.cliPromptFocus = true
	if s.workbench.cliAgent == "" {
		s.workbench.cliAgent = "claude"
	}
	if only := s.sidebarSingleFilterProjectID(); only != "" {
		// Exactly one project is selected in the sidebar scope: new terminals start there.
		s.project = only
	} else if s.project == "" {
		if vis := s.sortedVisibleProjects(); len(vis) > 0 {
			s.project = vis[0].ID
		} else if len(s.snapshot.Projects) > 0 {
			s.project = s.snapshot.Projects[0].ID
		}
	}
	s.prefs.CLIMode = true
	s.prefs.Project = s.project
	s.persistLayout()
	s.workbench.cliComposeGen++
	s.refreshTernStatusForce(false)
}

func (s *desktop) activeBaseMode() string {
	if s.workbench.cliMode {
		return workbenchCLI
	}
	return workbenchSessions
}

func (s *desktop) setWorkbenchMode(mode string) {
	s.composingNew = false
	s.settings = false
	s.narrowSidebarDrawerOpen = false
	if mode == workbenchCLI {
		s.workbench.cliMode = true
	} else if mode == workbenchSessions {
		s.workbench.cliMode = false
		s.workbench.composingCLI = false
	}
	s.prefs.CLIMode = s.workbench.cliMode
	s.persistLayout()
	changed := s.workbench.mode != mode
	if changed {
		s.workbench.mode = mode
	}
	switch mode {
	case workbenchBoard:
		s.ensureBoardLoaded(false)
	case workbenchCLI:
		if changed && (s.workbench.composingCLI || len(s.workbench.ternStatus.Tabs) == 0) {
			s.workbench.cliComposeGen++
		}
		s.loadCLITerminalConfig(false)
		s.refreshTernStatusForce(false)
		if s.prefs.ShowWorkspace {
			s.refreshPanel()
		}
	case workbenchDAG:
		s.ensureDAGLoaded()
	case workbenchSessions:
		if changed && s.prefs.ShowWorkspace {
			s.refreshPanel()
		}
	}
}

func (s *desktop) ensureBoardLoaded(force bool) {
	projID := s.activeBoardProjectID()
	b := &s.workbench
	if s.writes == nil || s.ctx == nil || !s.connected {
		return
	}
	if b.boardLoading && b.boardLoadProject == projID {
		return
	}
	if !force && ((b.boardLoaded && b.boardLoadedProj == projID) ||
		(b.boardLoadProject == projID && time.Now().Before(b.boardRetryAt))) {
		return
	}
	if b.boardLoadCancel != nil {
		b.boardLoadCancel()
	}
	ctx, cancel := context.WithTimeout(s.ctx, 15*time.Second)
	b.boardLoadCancel = cancel
	b.boardLoadGen++
	gen := b.boardLoadGen
	b.boardLoadProject = projID
	b.boardLoading = true
	go func() {
		defer cancel()
		var out app.BoardState
		err := s.client.Call(ctx, "board.list", "", app.BoardQueryParams{ProjectID: projID}, &out)
		s.post(func() {
			if gen != b.boardLoadGen {
				return
			}
			b.boardLoadCancel = nil
			b.boardLoading = false
			if s.activeBoardProjectID() != projID {
				return
			}
			if err != nil {
				b.boardRetryAt = time.Now().Add(2 * time.Second)
				s.pushErrorToast(err.Error())
				return
			}
			b.boardRetryAt = time.Time{}
			b.boardState, b.boardLoadedProj, b.boardLoaded = out, projID, true
			if b.repoSlugDraft == "" && out.RepoSlug != "" {
				b.repoSlugDraft = out.RepoSlug
			}
		})
	}()
}

func (s *desktop) syncBoardGitHubIssues() {
	if s.writes == nil || !s.connected || s.workbench.boardSyncingGH {
		return
	}
	projID := s.activeBoardProjectID()
	s.workbench.boardSyncingGH = true
	var out app.BoardState
	s.call("board.sync_github", app.BoardQueryParams{
		ProjectID:    projID,
		RepoOverride: strings.TrimSpace(s.workbench.repoSlugDraft),
	}, &out, func(err error) {
		s.workbench.boardSyncingGH = false
		if err == nil && s.activeBoardProjectID() == projID {
			s.workbench.boardState = out
			s.workbench.boardLoadedProj = projID
			s.workbench.boardLoaded = true
			if out.RepoSlug != "" {
				s.workbench.repoSlugDraft = out.RepoSlug
			}
			if len(out.Issues) > 0 {
				s.workbench.boardSubTab = 1
			}
		}
	})
}

func (s *desktop) submitManualBoardTask() {
	title := strings.TrimSpace(s.workbench.newTaskTitle)
	if title == "" || !s.connected {
		return
	}
	agentKind := s.workbench.newTaskAgent
	if agentKind == "" {
		agentKind = "claude"
	}
	wf := s.workbench.newTaskWorkflow
	if wf == "" {
		wf = "direct_cli"
	}
	col := s.workbench.newTaskColumn
	if col == "" {
		col = "backlog"
	}
	projID := s.activeBoardProjectID()
	req := app.BoardCreateParams{
		ProjectID:     projID,
		Title:         title,
		Description:   strings.TrimSpace(s.workbench.newTaskDesc),
		Source:        "manual",
		Column:        col,
		AssignedAgent: agentKind,
		Workflow:      wf,
	}
	s.workbench.newTaskTitle = ""
	s.workbench.newTaskDesc = ""
	s.workbench.newTaskOpen = false
	if s.writes == nil {
		now := time.Now().UTC()
		s.workbench.boardState.Items = append([]app.BoardItem{{
			ID:            fmt.Sprintf("local-%d", now.UnixNano()),
			ProjectID:     projID,
			Title:         req.Title,
			Description:   req.Description,
			Source:        "manual",
			Column:        col,
			AssignedAgent: agentKind,
			Workflow:      wf,
			CreatedAt:     now,
			UpdatedAt:     now,
		}}, s.workbench.boardState.Items...)
		return
	}
	var out app.BoardState
	s.call("board.create", req, &out, func(err error) {
		if s.activeBoardProjectID() != projID {
			return
		}
		if err == nil {
			s.workbench.boardState = out
		} else if !s.workbench.newTaskOpen {
			s.workbench.newTaskOpen = true
			s.workbench.newTaskTitle = req.Title
			s.workbench.newTaskDesc = req.Description
		}
	})
}

func (s *desktop) submitAIGenerateTasks() {
	prompt := strings.TrimSpace(s.workbench.aiGenPrompt)
	if prompt == "" || !s.connected || s.workbench.aiGenBusy {
		return
	}
	rt := s.workbench.aiGenRuntime
	if rt == "" {
		rt = "claude"
	}
	projID := s.activeBoardProjectID()
	s.workbench.aiGenBusy = true
	var out app.BoardState
	s.call("board.generate", app.BoardGenerateParams{
		ProjectID: projID,
		Runtime:   rt,
		Prompt:    prompt,
	}, &out, func(err error) {
		s.workbench.aiGenBusy = false
		if err == nil && s.activeBoardProjectID() == projID {
			s.workbench.boardState = out
			s.workbench.aiGenPrompt = ""
			s.workbench.aiGenOpen = false
			s.workbench.boardSubTab = 0
		}
	})
}

func (s *desktop) moveBoardTaskColumn(itemID, nextCol string) {
	if itemID == "" || nextCol == "" {
		return
	}
	if s.workbench.selectedTaskID == itemID {
		s.workbench.editTaskColumn = nextCol
	}
	if s.writes == nil {
		for i := range s.workbench.boardState.Items {
			if s.workbench.boardState.Items[i].ID == itemID {
				s.workbench.boardState.Items[i].Column = nextCol
				s.workbench.boardState.Items[i].UpdatedAt = time.Now().UTC()
				break
			}
		}
		return
	}
	var out app.BoardState
	s.callQuiet("board.update", app.BoardUpdateParams{ID: itemID, Column: nextCol}, &out, func(err error) {
		if err == nil {
			s.workbench.boardState = out
		}
	})
}

func (s *desktop) saveSelectedBoardTask() {
	id := s.workbench.selectedTaskID
	title := strings.TrimSpace(s.workbench.editTaskTitle)
	if id == "" || title == "" {
		return
	}
	wf := strings.TrimSpace(s.workbench.editTaskWorkflow)
	desc := strings.TrimSpace(s.workbench.editTaskDesc)
	ag := s.workbench.editTaskAgent
	if ag == "" {
		ag = "claude"
	}
	col := s.workbench.editTaskColumn
	if col == "" {
		col = "backlog"
	}
	if s.writes == nil {
		for i := range s.workbench.boardState.Items {
			if s.workbench.boardState.Items[i].ID == id {
				s.workbench.boardState.Items[i].Title = title
				s.workbench.boardState.Items[i].Description = desc
				s.workbench.boardState.Items[i].AssignedAgent = ag
				s.workbench.boardState.Items[i].Workflow = wf
				s.workbench.boardState.Items[i].Column = col
				s.workbench.boardState.Items[i].UpdatedAt = time.Now().UTC()
				break
			}
		}
		if s.isZH() {
			s.pushSaveToast("已保存任务修改")
		} else {
			s.pushSaveToast("Task updated")
		}
		return
	}
	var out app.BoardState
	s.callQuiet("board.update", app.BoardUpdateParams{
		ID:            id,
		Title:         title,
		Description:   desc,
		DescSet:       true,
		AssignedAgent: ag,
		Workflow:      &wf,
		Column:        col,
	}, &out, func(err error) {
		if err == nil {
			s.workbench.boardState = out
			if s.isZH() {
				s.pushSaveToast("已保存任务修改")
			} else {
				s.pushSaveToast("Task updated")
			}
		}
	})
}

func (s *desktop) deleteBoardTask(itemID string) {
	if itemID == "" {
		return
	}
	if s.workbench.selectedTaskID == itemID {
		s.workbench.selectedTaskID = ""
		s.workbench.editTaskID = ""
	}
	if s.writes == nil {
		kept := make([]app.BoardItem, 0, len(s.workbench.boardState.Items))
		for _, it := range s.workbench.boardState.Items {
			if it.ID != itemID {
				kept = append(kept, it)
			}
		}
		s.workbench.boardState.Items = kept
		return
	}
	var out app.BoardState
	s.callQuiet("board.delete", app.BoardDeleteParams{ID: itemID}, &out, func(err error) {
		if err == nil {
			s.workbench.boardState = out
		}
	})
}

func (s *desktop) selectBoardTask(it app.BoardItem) {
	s.workbench.selectedTaskID = it.ID
	s.workbench.editTaskID = it.ID
	s.workbench.editTaskTitle = it.Title
	s.workbench.editTaskDesc = it.Description
	s.workbench.editTaskAgent = it.AssignedAgent
	if s.workbench.editTaskAgent == "" {
		s.workbench.editTaskAgent = "claude"
	}
	s.workbench.editTaskWorkflow = it.Workflow
	if s.workbench.editTaskWorkflow == "" {
		s.workbench.editTaskWorkflow = "direct_cli"
	}
	s.workbench.editTaskColumn = it.Column
	if s.workbench.editTaskColumn == "" {
		s.workbench.editTaskColumn = "backlog"
	}
}

func (s *desktop) launchBoardTaskInCLI(itemID, runtimeOverride string) {
	if s.writes == nil || !s.connected {
		s.workbench.composingCLI = false
		s.setWorkbenchMode(workbenchCLI)
		return
	}
	var res app.BoardLaunchResult
	s.call("board.launch_tern", app.BoardLaunchParams{
		Colors:  s.prefs.TerminalAppearance.resolve(s.framePalette).defaultColors(),
		ID:      itemID,
		Runtime: runtimeOverride,
	}, &res, func(err error) {
		if err == nil {
			for i := range s.workbench.boardState.Items {
				if s.workbench.boardState.Items[i].ID == res.Item.ID {
					s.workbench.boardState.Items[i] = res.Item
					break
				}
			}
			s.workbench.composingCLI = false
			s.workbench.activeBlockID = res.Tab.BlockID
			s.setWorkbenchMode(workbenchCLI)
		}
	})
}

// sidebarModeNav renders the spacious full-width independent rows for [任务看板] and [DAG 编排]
// in the Left Sidebar (the [GUI | CLI] mode switch lives solely in the top command bar).
func (s *desktop) sidebarModeNav(c *ui.Context, p palette) {
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	openBoardCount := 0
	for _, it := range s.workbench.boardState.Items {
		if it.Column != "done" {
			openBoardCount++
		}
	}
	dagActiveCount := 0
	dagWaitingHuman := false
	for _, r := range s.workbench.dag.runs {
		st := tern.DAGRunExecState(strings.TrimSpace(r.State))
		if st == tern.RunRunning || st == tern.RunWaitingHuman {
			dagActiveCount++
			if st == tern.RunWaitingHuman {
				dagWaitingHuman = true
			}
		}
	}
	dagBadgeCount := dagActiveCount
	dagBadgeProg, dagBadgeVis := s.workbench.dagNavBadgeAnim.eval(
		c,
		dagBadgeCount > 0,
		pr3MotionDur,
		reduceMotion,
		s.themeWave.active || p.Transition.Duration < 0,
	)
	navTr := pr3ElementTransition(p, reduceMotion)

	// Classic Codex App top nav list: calm, flat, full-width borderless macOS rows
	// (34px height, 13.5px legible text, 15.5px line icons, zero heavy outer boxes).
	ui.Column(c.Key("wb-sidebar-mode-nav")).FillWidth().Padding(0, 10, 8, 10).Gap(2).Shrink(0).Children(func() {
		type pageItem struct {
			mode   string
			key    string
			zh     string
			en     string
			icon   *ui.SVG
			count  int
			accent bool
			warn   bool
		}
		pages := []pageItem{
			{workbenchBoard, "wb-nav-board", "任务看板", "Task Board", kubai.Layers(), openBoardCount, false, false},
			{workbenchDAG, "wb-nav-dag", "DAG 编排", "DAG Studio", kubai.GitFork(), dagBadgeCount, dagActiveCount > 0 && !dagWaitingHuman, dagWaitingHuman},
		}
		for _, item := range pages {
			it := item
			lbl := it.en
			if s.isZH() {
				lbl = it.zh
			}
			active := s.workbench.mode == it.mode && !s.composingNew
			btn := ui.ButtonBase(c.Key(it.key)).Label(lbl).
				FillWidth().Height(34).Padding(0, 10).Gap(10).Radius(8.5).
				AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).
				Background(ui.Transparent).Border(1, ui.Transparent).Transition(navTr)
			fg := p.Text.Alpha(0.88)
			icCol := p.IconMuted
			if btn.Hovered() {
				btn.Background(p.SidebarRowHover)
				fg = p.Text
				icCol = p.Text
			}
			btn.Children(func() {
				ui.Icon(c, it.icon).FontSize(15.5).TextColor(icCol).Shrink(0)
				ui.Text(c, lbl).FontSize(13.5).FontWeight(500).TextColor(fg).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
				showBadge := it.count > 0
				badgeProg := float32(1)
				if it.mode == workbenchDAG {
					showBadge = dagBadgeVis
					badgeProg = dagBadgeProg
				}
				if showBadge {
					dispCount := it.count
					if dispCount <= 0 {
						dispCount = 1
					}
					badgeBg := ui.RGBA(255, 255, 255, 0.50)
					badgeFg := p.TextSubtle
					if p.Dark {
						badgeBg = ui.RGBA(255, 255, 255, 0.08)
					}
					if it.warn {
						badgeBg = p.Warning.Alpha(0.18)
						badgeFg = p.Warning
					} else if it.accent {
						badgeBg = p.Accent.Alpha(0.18)
						badgeFg = p.Accent
					}
					badge := ui.Row(c).Height(18).MinWidth(18).Padding(0, 6).Radius(9).Center().Shrink(0).
						Background(badgeBg)
					if badgeProg < 0.999 {
						badge.Scale(0.84+0.16*badgeProg, 0.84+0.16*badgeProg).Opacity(badgeProg)
					}
					badge.Children(func() {
						ui.Text(c.Key(it.key+"-cnt"), fmt.Sprint(dispCount)).FontFeatures("tnum").FontSize(11).FontWeight(600).TextColor(badgeFg).SingleLine()
					})
				}
			}).OnClick(func() {
				if active {
					s.setWorkbenchMode(s.activeBaseMode())
				} else {
					s.setWorkbenchMode(it.mode)
				}
			})
		}
	})
}

// sidebarNewCLIButton renders the flat borderless [✎ 新建终端 ⌘N] top action row on the
// left sidebar, maintaining 1:1 visual and geometric parity with Desktop mode's New session CTA.
func (s *desktop) sidebarNewCLIButton(c *ui.Context, p palette) {
	lbl := "New Terminal"
	if s.isZH() {
		lbl = "新建终端"
	}
	newDisabled := !s.connected
	trigger := ui.ButtonBase(c.Key("sb-new-cli-agent-trigger")).Label(lbl).
		Grow(1).MinWidth(0).Height(34).Padding(0, 10).Gap(10).Radius(8.5).
		AlignItems(ui.Center).Justify(ui.Start).Disabled(newDisabled).Transition(p.Transition)
	ctaFg := p.Text.Alpha(0.90)
	ctaIconFg := p.IconMuted
	switch {
	case newDisabled:
		trigger.Opacity(0.45).Cursor(ui.CursorNotAllowed)
	case trigger.Hovered():
		trigger.Cursor(ui.CursorPointer).Background(p.SidebarRowHover).Border(1, ui.Transparent)
		ctaFg = p.Text
		ctaIconFg = p.Text
	default:
		trigger.Cursor(ui.CursorPointer).Background(ui.Transparent).Border(1, ui.Transparent)
	}
	trigger.Children(func() {
		ui.Icon(c, kubai.SquarePen()).FontSize(15.5).TextColor(ctaIconFg).Shrink(0)
		ui.Text(c, lbl).FontSize(13.5).FontWeight(520).TextColor(ctaFg).
			SingleLine().Ellipsis("…").MinWidth(0).Grow(1)
		ui.Text(c, shortcut("N")).Font(p.CodeFont).FontSize(10.5).FontWeight(500).
			TextColor(p.TextSubtle.Alpha(0.68)).SingleLine().Shrink(0)
	}).OnClick(s.openNewCLISession)
	overlay.Tooltip(c, trigger, lbl, overlay.TooltipProps{Hotkey: "mod+n"})
}

func cliShortDirName(raw string) string {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return ""
	}
	clean := filepath.Clean(raw)
	base := filepath.Base(clean)
	if base == "" || base == "." || base == string(filepath.Separator) {
		return clean
	}
	return base
}

// sidebarCLIWorkspaceBody replaces the Left Sidebar's GUI session list when CLI mode is active,
// listing running terminal tabs with borderless-at-rest styling, spring selection glide,
// readable contextual metadata, and hover quick-close controls.
func (s *desktop) sidebarCLIWorkspaceBody(c *ui.Context, p palette) {
	if !s.workbench.ternLoaded && !s.workbench.ternLoading {
		s.refreshTernStatusForce(false)
	}
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	chrome := resolveAtelierChrome(p)
	tabs := make([]app.TernTab, 0, len(s.workbench.ternStatus.Tabs))
	for _, tb := range s.workbench.ternStatus.Tabs {
		if s.cliTabMatchesSidebarFilter(tb) {
			tabs = append(tabs, tb)
		}
	}
	zh := s.isZH()

	// Same project scope control as the session sidebar (全部项目 · N ⌃⌄ + add project).
	s.sidebarProjectScopeRow(c, p)

	ui.Row(c.Key("sb-cli-hdr")).FillWidth().Padding(10, 12, 6, 14).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
		lbl := "Terminals"
		if zh {
			lbl = "终端会话"
		}
		if len(tabs) > 0 {
			liveDotCol := p.RunAccent
			if p.Mono {
				liveDotCol = p.Text.Alpha(0.75)
			} else if p.Nebula {
				liveDotCol = p.Primary
			}
			ui.Box(c).Size(6, 6).Radius(3).Background(liveDotCol).Shrink(0)
		}
		lblCol := p.TextSubtle.Alpha(0.84)
		lblWeight := 540
		if len(tabs) > 0 {
			lblCol = p.Text
			lblWeight = 580
		}
		ui.Text(c.Key("sb-cli-count"), fmt.Sprintf("%s · %d", lbl, len(tabs))).
			FontSize(11.5).FontWeight(lblWeight).FontFeatures("tnum").TextColor(lblCol).Grow(1).SingleLine()

		ui.Row(c).Gap(2).AlignItems(ui.Center).Shrink(0).Children(func() {
			shellTip := "Quick local shell"
			if zh {
				shellTip = "快速打开本地 Shell"
			}
			shellBtn := ui.ButtonBase(c.Key("sb-cli-quick-shell")).Label(shellTip).
				Size(26, 26).Radius(7).Center().Disabled(!s.connected).
				Background(ui.Transparent).Border(1, ui.Transparent).Transition(p.Transition)
			if !s.connected {
				shellBtn.Opacity(0.45).Cursor(ui.CursorNotAllowed)
			} else {
				shellBtn.Cursor(ui.CursorPointer)
				if shellBtn.Hovered() {
					shellBtn.Background(p.SidebarRowHover)
				}
			}
			shellBtn.Children(func() {
				fg := p.IconMuted
				if shellBtn.Hovered() && s.connected {
					fg = p.Text
				}
				ui.Icon(c, kubai.Terminal()).FontSize(13.5).TextColor(fg)
			}).OnClick(func() {
				s.spawnTernAgentTab("shell", "", "")
			})
			overlay.Tooltip(c, shellBtn, shellTip, overlay.TooltipProps{})

			cfgTip := "CLI Terminal & Shell settings"
			if zh {
				cfgTip = "终端与 Shell 设置"
			}
			cfgBtn := ui.ButtonBase(c.Key("sb-cli-settings")).Label(cfgTip).
				Size(26, 26).Radius(7).Center().Cursor(ui.CursorPointer).
				Background(ui.Transparent).Border(1, ui.Transparent).Transition(p.Transition)
			if cfgBtn.Hovered() {
				cfgBtn.Background(p.SidebarRowHover)
			}
			cfgBtn.Children(func() {
				fg := p.IconMuted
				if cfgBtn.Hovered() {
					fg = p.Text
				}
				ui.Icon(c, kubai.SlidersHorizontal()).FontSize(13.5).TextColor(fg)
			}).OnClick(func() {
				s.openSettings(9, "")
			})
			overlay.Tooltip(c, cfgBtn, cfgTip, overlay.TooltipProps{})

			refTip := "Refresh"
			if zh {
				refTip = "刷新终端列表"
			}
			refBtn := ui.ButtonBase(c.Key("sb-cli-refresh")).Label(refTip).
				Size(26, 26).Radius(7).Center().Cursor(ui.CursorPointer).
				Background(ui.Transparent).Border(1, ui.Transparent).Transition(p.Transition)
			if refBtn.Hovered() {
				refBtn.Background(p.SidebarRowHover)
			}
			refBtn.Children(func() {
				fg := p.IconMuted
				if refBtn.Hovered() {
					fg = p.Text
				}
				if s.workbench.ternLoading {
					paintSpinningIcon(c, "sb-cli-ref-spin", kubai.RefreshCw(), 13.5, 13.5, fg, 850*time.Millisecond, reduceMotion)
				} else {
					ui.Icon(c, kubai.RefreshCw()).FontSize(13.5).TextColor(fg)
				}
			}).OnClick(s.refreshTernStatus)
			overlay.Tooltip(c, refBtn, refTip, overlay.TooltipProps{})
		})
	})

	ui.Scroll(c.Key("sb-cli-tabs-scroll")).Grow(1).MinHeight(0).FillWidth().Padding(0, 4, 0, 0).ScrollbarInsets(4, 0, 6, 0).Children(func() {
		listCol := ui.Column(c.Key("sb-cli-tabs-list")).FillWidth().Padding(2, 8, 12, 8).Gap(2)
		s.workbench.cliGlideActive = s.attachCLISidebarSelectionGlide(listCol, p, chrome, tabs, reduceMotion)
		rowTr := sidebarRowTransition(p, reduceMotion)
		listCol.Children(func() {
			if len(tabs) == 0 {
				emptyTitle := "No running terminals"
				quickLbl := "Open local shell"
				if zh {
					emptyTitle = "暂无运行中的终端"
					quickLbl = "打开本地 Shell"
				}
				if len(s.workbench.ternStatus.Tabs) > 0 && (len(s.activeFilterProjectIDs()) > 0 || s.filterActiveOnly) {
					emptyTitle = s.tr("No matching sessions.")
				}
				ui.Column(c.Key("sb-cli-empty")).FillWidth().Padding(14, 6, 6, 6).Gap(8).AlignItems(ui.Start).Transition(rowTr).Children(func() {
					ui.Text(c, emptyTitle).FontSize(11.5).TextColor(p.TextSubtle).Padding(0, 4)
					quickBtn := ui.ButtonBase(c.Key("sb-cli-empty-shell")).Label(quickLbl).
						FillWidth().Height(28).Padding(0, 8).Gap(7).Radius(8).AlignItems(ui.Center).Justify(ui.Start).
						Disabled(!s.connected).Transition(rowTr)
					if !s.connected {
						quickBtn.Opacity(0.45).Cursor(ui.CursorNotAllowed)
					} else {
						quickBtn.Cursor(ui.CursorPointer)
						if quickBtn.Hovered() {
							quickBtn.Background(p.SidebarRowHover)
						}
					}
					quickBtn.Children(func() {
						icCol := p.IconMuted
						txtCol := p.TextMuted
						if quickBtn.Hovered() && s.connected {
							icCol = p.Accent
							txtCol = p.Text
						}
						ui.Icon(c, kubai.Terminal()).FontSize(12.5).TextColor(icCol).Shrink(0)
						ui.Text(c, quickLbl).FontSize(12).FontWeight(500).TextColor(txtCol).SingleLine().Grow(1).MinWidth(0)
					}).OnClick(func() {
						s.spawnTernAgentTab("shell", "", "")
					})
				})
				s.renderCLISidebarDAGRunsSection(c, p, zh, rowTr)
				return
			}
			for _, tab := range tabs {
				tb := tab
				tabTitle := s.cliTabDisplayTitle(tb)
				selected := tb.BlockID == s.workbench.activeBlockID && s.workbench.mode == workbenchCLI && !s.workbench.composingCLI
				actionClicked := false

				mainBtn := ui.ButtonBase(c.Key("sb-tern-sel-"+tb.BlockID)).Label(tabTitle).
					FillWidth().Padding(7, 8, 7, 11).Gap(8).Radius(radiusControl).AlignItems(ui.Center).
					Cursor(ui.CursorPointer).Transition(rowTr)
				if bounds := mainBtn.LayoutBounds(); bounds.H > 10 {
					if s.workbench.cliTabRects == nil {
						s.workbench.cliTabRects = make(map[string]ui.Rect)
					}
					s.workbench.cliTabRects[tb.BlockID] = bounds
				}
				hov := mainBtn.Hovered()
				switch {
				case selected && s.workbench.cliGlideActive:
					mainBtn.Background(ui.Transparent).Border(1, ui.Transparent)
				case selected:
					mainBtn.Background(p.SidebarRowSelected).Border(1, p.AccentFill.Alpha(0.32))
				case hov:
					mainBtn.Background(p.SidebarRowHover).Border(1, ui.Transparent)
				default:
					mainBtn.Background(ui.Transparent).Border(1, ui.Transparent)
				}
				mainBtn.Draw(func(_ *ui.Painter, r ui.Rect) {
					if s.workbench.cliTabRects == nil {
						s.workbench.cliTabRects = make(map[string]ui.Rect)
					}
					s.workbench.cliTabRects[tb.BlockID] = r
				})
				mainBtn.Children(func() {
					tabStatus, _ := s.cliTabProgramStatus(tb)
					dotCol := p.TextSubtle.Alpha(0.55)
					if tabStatus != nil {
						dotCol = resolveProgramStatusVisual(p, *tabStatus).dot
					} else if tb.Live {
						dotCol = p.Success
					}
					ui.Box(c).Size(6, 6).Radius(3).Background(dotCol).Shrink(0)
					if tb.AgentKind != "shell" {
						runtimeLogo(c, cliLogoID(tb.AgentKind), 13.5)
					} else {
						icCol := p.IconMuted
						if selected {
							icCol = p.Text
						}
						ui.Icon(c, kubai.Terminal()).FontSize(13.5).TextColor(icCol).Shrink(0)
					}
					ui.Column(c).Grow(1).MinWidth(0).Gap(1.5).Children(func() {
						wt := 520
						if selected {
							wt = 600
						}
						ui.Text(c, tabTitle).FontSize(12.5).FontWeight(wt).TextColor(p.Text).SingleLine().Ellipsis("…")
						if tabStatus != nil {
							vis := resolveProgramStatusVisual(p, *tabStatus)
							ui.Text(c, programStatusHeadline(*tabStatus, zh)).FontSize(10.5).FontWeight(560).
								FontFeatures("tnum").TextColor(vis.fg).SingleLine().Ellipsis("…")
						} else {
							parts := make([]string, 0, 3)
							if dir := cliShortDirName(tb.Cwd); dir != "" {
								parts = append(parts, dir)
							}
							if sh := strings.TrimSpace(tb.ShellLabel); sh != "" {
								parts = append(parts, sh)
							}
							if s.workbench.cliPTYs != nil {
								if pv := s.workbench.cliPTYs[tb.BlockID]; pv != nil && pv.term != nil {
									if n := pv.term.paneCount(); n > 1 {
										if zh {
											parts = append(parts, fmt.Sprintf("%d 窗格", n))
										} else {
											parts = append(parts, fmt.Sprintf("%d panes", n))
										}
									}
								}
							}
							if len(parts) > 0 {
								ui.Text(c, strings.Join(parts, " · ")).Font(p.CodeFont).FontSize(10).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
							}
						}
					})
					if hov || selected {
						clsTip := "Close terminal"
						if zh {
							clsTip = "关闭终端"
						}
						clsBtn := ui.ButtonBase(c.Key("sb-tern-close-"+tb.BlockID)).Label(clsTip).
							Size(20, 20).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer)
						clsFg := p.TextSubtle
						if clsBtn.Hovered() {
							clsBtn.Background(p.DangerSurface)
							clsFg = p.Danger
						}
						clsBtn.Children(func() {
							ui.Icon(c, kubai.X()).FontSize(11.5).TextColor(clsFg)
						})
						if clsBtn.Clicked() {
							actionClicked = true
							s.closeTernTab(tb.BlockID)
						}
					}
				})
				if mainBtn.Clicked() && !actionClicked {
					s.workbench.composingCLI = false
					s.setCLIMode(true)
					s.selectTernTab(tb)
				}
				s.ternTabContextMenu(c, p, mainBtn, tb)
			}
			s.renderCLISidebarDAGRunsSection(c, p, zh, rowTr)
		})
	})
}

func isDAGRunActiveState(state string) bool {
	st := tern.DAGRunExecState(strings.TrimSpace(state))
	return st == tern.RunRunning || st == tern.RunWaitingHuman
}

func (s *desktop) closeSidebarDAGRun(runID string) {
	runID = strings.TrimSpace(runID)
	if runID == "" {
		return
	}
	d := &s.workbench.dag
	kept := make([]store.DAGRunRecord, 0, len(d.runs))
	for _, r := range d.runs {
		if r.ID != runID {
			kept = append(kept, r)
		}
	}
	d.runs = kept
	if d.activeRunID == runID {
		d.activeRunID = ""
		d.activeRun = nil
	}
	if s.writes == nil || !s.connected {
		return
	}
	var res app.DAGRunListResult
	s.callQuiet("dag.run.delete", app.DAGRunDeleteParams{RunID: runID}, &res, func(err error) {
		if err != nil {
			s.pushErrorToast(err.Error())
			s.refreshDAGRuns(d.activeRunID)
			return
		}
		d.runs = res.Runs
	})
}

func (s *desktop) clearFinishedSidebarDAGRuns() {
	d := &s.workbench.dag
	kept := make([]store.DAGRunRecord, 0, len(d.runs))
	activeRemoved := false
	for _, r := range d.runs {
		if isDAGRunActiveState(r.State) {
			kept = append(kept, r)
		} else if r.ID == d.activeRunID {
			activeRemoved = true
		}
	}
	d.runs = kept
	if activeRemoved {
		d.activeRunID = ""
		d.activeRun = nil
	}
	if s.writes == nil || !s.connected {
		return
	}
	var res app.DAGRunListResult
	s.callQuiet("dag.run.delete", app.DAGRunDeleteParams{ClearFinished: true}, &res, func(err error) {
		if err != nil {
			s.pushErrorToast(err.Error())
			s.refreshDAGRuns(d.activeRunID)
			return
		}
		d.runs = res.Runs
	})
}

func (s *desktop) renderCLISidebarDAGRunsSection(c *ui.Context, p palette, zh bool, rowTr ui.ElementTransition) {
	d := &s.workbench.dag
	reduceMotion := s.reduceMotion(c)
	pr3Tr := pr3ElementTransition(p, reduceMotion)

	wantOpen := len(d.runs) > 0 && !d.dagSidebarHidden
	if wantOpen {
		d.lastSidebarRuns = slices.Clone(d.runs)
	}
	secProg, secVis := d.dagSidebarSectionAnim.eval(
		c,
		wantOpen,
		pr3MotionDur,
		reduceMotion,
		s.themeWave.active || p.Transition.Duration < 0,
	)
	if !secVis {
		return
	}
	runs := d.runs
	if len(runs) == 0 {
		runs = d.lastSidebarRuns
	}
	if len(runs) == 0 {
		return
	}

	finishedCount := 0
	for _, r := range runs {
		if !isDAGRunActiveState(r.State) {
			finishedCount++
		}
	}

	hdr := "DAG Runs"
	hideTip := "Close DAG runs section"
	clearFinLbl := "Clear finished runs"
	hideLbl := "Hide DAG section"
	if zh {
		hdr = "DAG 编排运行"
		hideTip = "关闭 DAG 运行栏"
		clearFinLbl = "清除已结束运行"
		hideLbl = "隐藏 DAG 运行栏"
	}

	secCol := ui.Column(c.Key("sb-cli-dag-section")).FillWidth()
	if secProg < 0.999 {
		secCol.Opacity(secProg).Translate(0, (1-secProg)*8)
	}
	secCol.Children(func() {
		hdrRow := ui.Row(c.Key("sb-cli-dag-hdr")).FillWidth().Padding(10, 6, 4, 8).AlignItems(ui.Center).Gap(6)
		hdrRow.Children(func() {
			ui.Icon(c, kubai.GitBranch()).FontSize(11).TextColor(p.IconMuted).Shrink(0)
			ui.Text(c, fmt.Sprintf("%s · %d", hdr, len(runs))).FontSize(10.5).FontWeight(600).TextColor(p.TextSubtle).SingleLine().Grow(1)

			if finishedCount > 0 {
				clrBtn := ui.ButtonBase(c.Key("sb-cli-dag-clear-fin")).Label(clearFinLbl).
					Size(20, 20).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(pr3Tr)
				clrFg := p.TextSubtle.Alpha(0.75)
				if clrBtn.Hovered() {
					clrBtn.Background(p.SidebarRowHover)
					clrFg = p.Text
				}
				clrBtn.Children(func() {
					ui.Icon(c, kubai.Trash2()).FontSize(10.5).TextColor(clrFg)
				}).OnClick(func() {
					if wantOpen {
						s.clearFinishedSidebarDAGRuns()
					}
				})
				overlay.Tooltip(c, clrBtn, clearFinLbl, overlay.TooltipProps{})
			}

			hideBtn := ui.ButtonBase(c.Key("sb-cli-dag-hide-btn")).Label(hideTip).
				Size(20, 20).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(pr3Tr)
			hideFg := p.TextSubtle.Alpha(0.75)
			if hideBtn.Hovered() {
				hideBtn.Background(p.DangerSurface)
				hideFg = p.Danger
			}
			hideBtn.Children(func() {
				ui.Icon(c, kubai.X()).FontSize(11).TextColor(hideFg)
			}).OnClick(func() {
				if wantOpen {
					d.dagSidebarHidden = true
				}
			})
			overlay.Tooltip(c, hideBtn, hideTip, overlay.TooltipProps{})
		})
		if wantOpen {
			hdrItems := func() []overlay.MenuItem {
				return []overlay.MenuItem{
					{Key: "clear_finished", Label: clearFinLbl, Icon: kubai.Trash2(), Disabled: finishedCount == 0},
					{Key: "hide_section", Label: hideLbl, Icon: kubai.X()},
				}
			}
			switch liquidContextMenu(c, hdrRow, hdrItems, p, s.themeWave.active) {
			case "clear_finished":
				s.clearFinishedSidebarDAGRuns()
			case "hide_section":
				d.dagSidebarHidden = true
			}
		}

		limit := min(len(runs), 5)
		for i := 0; i < limit; i++ {
			r := runs[i]
			activeRun := isDAGRunActiveState(r.State)
			dotCol := dagRunStateColor(r.State, p)
			title := firstNonEmptyUI(r.WorkflowName, r.WorkflowID, r.ID)
			actionClicked := false

			rowBtn := ui.ButtonBase(c.Key("sb-cli-dag-run-"+r.ID)).Label(title).
				FillWidth().Padding(6, 6, 6, 10).Gap(6).Radius(radiusControl).AlignItems(ui.Center).
				Cursor(ui.CursorPointer).Transition(rowTr)
			hov := rowBtn.Hovered()
			if hov {
				rowBtn.Background(p.SidebarRowHover).Border(1, ui.Transparent)
			} else {
				rowBtn.Background(ui.Transparent).Border(1, ui.Transparent)
			}
			rowBtn.Children(func() {
				ui.Box(c).Size(6, 6).Radius(3).Background(dotCol).Shrink(0)
				ui.Icon(c, kubai.Terminal()).FontSize(12).TextColor(p.IconMuted).Shrink(0)
				ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
					ui.Text(c, title).FontSize(12).FontWeight(540).TextColor(p.Text).SingleLine().Ellipsis("…")
					ui.Text(c, fmt.Sprintf("%s · %s", r.ID, r.State)).Font(p.CodeFont).FontSize(9.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
				})
				if hov {
					dagTip := "Open in DAG"
					if zh {
						dagTip = "查看 DAG 画布"
					}
					dagBtn := ui.ButtonBase(c.Key("sb-cli-dag-open-"+r.ID)).Label(dagTip).
						Size(20, 20).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(pr3Tr)
					if dagBtn.Hovered() {
						dagBtn.Background(p.AccentSurface)
					}
					dagBtn.Children(func() {
						ui.Icon(c, kubai.GitBranch()).FontSize(11).TextColor(p.Accent)
					})
					if dagBtn.Clicked() {
						actionClicked = true
						if wantOpen {
							s.workbench.dag.activeRunID = r.ID
							s.loadDAGRunSnapshot(r.ID, true)
							s.setWorkbenchMode(workbenchDAG)
						}
					}
				}
				clsTip := "Close & remove run"
				if zh {
					clsTip = "关闭并移除"
				}
				clsBtn := ui.ButtonBase(c.Key("sb-cli-dag-close-"+r.ID)).Label(clsTip).
					Size(20, 20).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(pr3Tr)
				clsFg := p.TextSubtle.Alpha(0.55)
				if hov {
					clsFg = p.TextSubtle
				}
				if clsBtn.Hovered() {
					clsBtn.Background(p.DangerSurface)
					clsFg = p.Danger
				}
				clsBtn.Children(func() {
					ui.Icon(c, kubai.X()).FontSize(11).TextColor(clsFg)
				})
				if clsBtn.Clicked() {
					actionClicked = true
					if wantOpen {
						s.closeSidebarDAGRun(r.ID)
					}
				}
			})
			if rowBtn.Clicked() && !actionClicked && wantOpen {
				s.openDAGNodeInTerminal(r.ID, "", 0, "logs")
			}
			if wantOpen {
				rowItems := func() []overlay.MenuItem {
					openCanvasLbl := "View DAG Canvas"
					openLogsLbl := "Open Logs in Terminal"
					cancelLbl := "Cancel Run"
					closeRunLbl := "Close & Remove Run"
					if zh {
						openCanvasLbl = "查看 DAG 画布"
						openLogsLbl = "在终端打开日志"
						cancelLbl = "取消运行"
						closeRunLbl = "关闭并移除此记录"
					}
					items := []overlay.MenuItem{
						{Key: "canvas", Label: openCanvasLbl, Icon: kubai.GitBranch()},
						{Key: "logs", Label: openLogsLbl, Icon: kubai.Terminal()},
					}
					if activeRun {
						items = append(items, overlay.MenuItem{Key: "cancel", Label: cancelLbl, Icon: kubai.Square(), Danger: true})
					}
					items = append(items,
						overlay.MenuItem{Divider: true},
						overlay.MenuItem{Key: "close", Label: closeRunLbl, Icon: kubai.X(), Danger: true},
						overlay.MenuItem{Key: "clear_finished", Label: clearFinLbl, Icon: kubai.Trash2(), Disabled: finishedCount == 0},
						overlay.MenuItem{Key: "hide_section", Label: hideLbl, Icon: kubai.X()},
					)
					return items
				}
				switch liquidContextMenu(c, rowBtn, rowItems, p, s.themeWave.active) {
				case "canvas":
					s.workbench.dag.activeRunID = r.ID
					s.loadDAGRunSnapshot(r.ID, true)
					s.setWorkbenchMode(workbenchDAG)
				case "logs":
					s.openDAGNodeInTerminal(r.ID, "", 0, "logs")
				case "cancel":
					if s.writes != nil && s.connected {
						var out app.DAGRunSnapshotResult
						s.call("dag.run.cancel", app.DAGRunCancelParams{RunID: r.ID, Reason: "cancelled from sidebar"}, &out, func(err error) {
							if err == nil {
								if d.activeRunID == r.ID {
									d.activeRun = &out
								}
								s.refreshDAGRuns(d.activeRunID)
							}
						})
					}
				case "close":
					s.closeSidebarDAGRun(r.ID)
				case "clear_finished":
					s.clearFinishedSidebarDAGRuns()
				case "hide_section":
					d.dagSidebarHidden = true
				}
			}
		}
	})
}

// ══════════════════════════════════════════════════════════════════════════════
// REDESIGNED TASK BOARD (任务看板 · Kanban + GitHub Issues + Task Inspector)
// ══════════════════════════════════════════════════════════════════════════════

func boardWorkflowLabel(wf string, zh bool) string {
	switch strings.ToLower(strings.TrimSpace(wf)) {
	case "pr_merge":
		if zh {
			return "PR 双盲验收"
		}
		return "PR Merge"
	case "bug_fix":
		if zh {
			return "Bug 修复流"
		}
		return "Bug Fix"
	case "feature":
		if zh {
			return "新功能双轨"
		}
		return "Feature"
	case "direct_cli":
		if zh {
			return "直接 CLI"
		}
		return "Direct CLI"
	default:
		return strings.TrimSpace(wf)
	}
}

func (s *desktop) availableBoardWorkflowOptions(current string, zh bool) []app.DAGWorkflowMeta {
	seen := make(map[string]struct{})
	var opts []app.DAGWorkflowMeta
	add := func(id, name string) {
		id = strings.TrimSpace(id)
		if id == "" {
			return
		}
		if _, ok := seen[id]; ok {
			return
		}
		seen[id] = struct{}{}
		if strings.TrimSpace(name) == "" {
			name = boardWorkflowLabel(id, zh)
		}
		opts = append(opts, app.DAGWorkflowMeta{ID: id, Name: name})
	}
	add("direct_cli", boardWorkflowLabel("direct_cli", zh))
	for _, wf := range s.workbench.dag.workflows {
		add(wf.ID, wf.Name)
	}
	for _, wf := range s.workbench.ternStatus.Workflows {
		add(wf.ID, wf.Name)
	}
	if cur := strings.TrimSpace(current); cur != "" {
		add(cur, boardWorkflowLabel(cur, zh))
	}
	return opts
}

func boardSourceLabel(src string, zh bool) string {
	switch strings.ToLower(strings.TrimSpace(src)) {
	case "github":
		return "GitHub"
	case "agent":
		if zh {
			return "AI 拆解"
		}
		return "AI Planned"
	case "dag":
		return "DAG"
	case "manual":
		if zh {
			return "人工创建"
		}
		return "Manual"
	default:
		if zh {
			return "全部来源"
		}
		return "All sources"
	}
}

func (s *desktop) filterBoardItems(items []app.BoardItem) []app.BoardItem {
	q := strings.ToLower(strings.TrimSpace(s.workbench.boardSearch))
	agF := strings.ToLower(strings.TrimSpace(s.workbench.boardAgentFilter))
	srcF := strings.ToLower(strings.TrimSpace(s.workbench.boardSourceFilter))
	if q == "" && agF == "" && srcF == "" {
		return items
	}
	out := make([]app.BoardItem, 0, len(items))
	for _, it := range items {
		if agF != "" {
			ag := strings.ToLower(strings.TrimSpace(it.AssignedAgent))
			if ag == "" {
				ag = "claude"
			}
			if ag != agF {
				continue
			}
		}
		if srcF != "" {
			src := strings.ToLower(strings.TrimSpace(it.Source))
			if src == "" {
				src = "manual"
			}
			if src != srcF {
				continue
			}
		}
		if q != "" {
			match := strings.Contains(strings.ToLower(it.Title), q) ||
				strings.Contains(strings.ToLower(it.Description), q) ||
				strings.Contains(strings.ToLower(it.Workflow), q)
			if !match && it.IssueNumber > 0 && strings.Contains(fmt.Sprintf("#%d", it.IssueNumber), q) {
				match = true
			}
			if !match {
				for _, lb := range it.Labels {
					if strings.Contains(strings.ToLower(lb), q) {
						match = true
						break
					}
				}
			}
			if !match {
				continue
			}
		}
		out = append(out, it)
	}
	return out
}

func (s *desktop) taskBoardStage(c *ui.Context, p palette) {
	s.ensureBoardLoaded(false)
	if s.workbench.newTaskAgent == "" {
		s.workbench.newTaskAgent = "claude"
	}
	if s.workbench.newTaskWorkflow == "" {
		s.workbench.newTaskWorkflow = "direct_cli"
	}
	if s.workbench.newTaskColumn == "" {
		s.workbench.newTaskColumn = "backlog"
	}
	if s.workbench.aiGenRuntime == "" {
		s.workbench.aiGenRuntime = "claude"
	}

	projID := s.activeBoardProjectID()
	proj := s.projectFor(projID)
	st := s.workbench.boardState
	zh := s.isZH()
	reduceMotion := s.reduceMotion(c)

	// Validate selected task still exists in board items.
	var selectedItem *app.BoardItem
	if s.workbench.selectedTaskID != "" {
		for i := range st.Items {
			if st.Items[i].ID == s.workbench.selectedTaskID {
				selectedItem = &st.Items[i]
				break
			}
		}
		if selectedItem == nil {
			s.workbench.selectedTaskID = ""
			s.workbench.editTaskID = ""
		} else if s.workbench.editTaskID != selectedItem.ID {
			s.selectBoardTask(*selectedItem)
		}
	}

	boardRoot := ui.Column(c.Key("wb-task-board-stage")).Fill().MinWidth(0).MinHeight(0)
	boardRoot.Children(func() {
		// ── Tier 1: Calm Atelier Top Header (48px) ──
		ui.Row(c.Key("board-top-header")).FillWidth().Height(48).Padding(0, 16).Gap(10).AlignItems(ui.Center).Shrink(0).
			Background(p.Toolbar).BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
			s.workbenchBackButton(c, p, "board-exit-back")
			ui.Box(c).Width(1).Height(16).Background(p.BorderSubtle).Shrink(0)

			ui.Box(c).Size(24, 24).Radius(7).Center().Shrink(0).
				Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.28)).Children(func() {
				ui.Icon(c, kubai.FolderKanban()).FontSize(13.5).TextColor(p.Accent)
			})
			hdrTitle := "Task Board"
			if zh {
				hdrTitle = "任务看板"
			}
			ui.Text(c, hdrTitle).FontSize(14).FontWeight(650).LetterSpacing(-0.15).TextColor(p.Text).SingleLine().Shrink(0)

			// Interactive Project Switcher Pill
			if proj.Name != "" {
				projBtn := ui.ButtonBase(c.Key("board-proj-switch")).Label(proj.Name).
					Height(26).Padding(0, 8, 0, 6).Gap(5).Radius(7.5).AlignItems(ui.Center).Shrink(0).
					Background(p.Surface).Border(1, p.BorderSubtle).Cursor(ui.CursorPointer)
				if !reduceMotion {
					projBtn.Transition(p.Transition)
				}
				if projBtn.Hovered() || s.workbench.boardProjMenuOpen {
					projBtn.Background(p.SurfaceHover).BorderColor(p.BorderStrong)
				}
				projBtn.Children(func() {
					projectBadge(c, proj, p.Dark, 15)
					ui.Text(c, proj.Name).FontSize(11.5).FontWeight(560).TextColor(p.Text).SingleLine().Ellipsis("…").MaxWidth(130)
					ui.Icon(c, kubai.ChevronDown()).FontSize(11).TextColor(p.TextSubtle).Shrink(0)
				})
				liquidPopover(c, "board-proj-switch-pop", projBtn, &s.workbench.boardProjMenuOpen, overlay.Bottom, p, s.themeWave.active, func() {
					ui.Column(c).Width(268).Gap(2).Children(func() {
						ui.Text(c, s.tr("Projects")).FontSize(11).FontWeight(600).TextColor(p.TextSubtle).Padding(2, 8, 4, 8)
						ui.Scroll(c.Key("board-proj-pop-scroll")).MaxHeight(220).FillWidth().Padding(0, scrollbarCompactGutter, 0, 0).Children(func() {
							ui.Column(c).FillWidth().Gap(2).Children(func() {
								for _, pr := range s.sortedVisibleProjects() {
									item := pr
									sel := item.ID == projID
									row := ui.ButtonBase(c.Key("board-proj-opt-"+item.ID)).Label(item.Name).
										FillWidth().Padding(6, 8).Gap(8).Radius(7.5).AlignItems(ui.Center).Justify(ui.Start).
										Cursor(ui.CursorPointer).Transition(p.Transition)
									if sel {
										row.Background(p.SidebarRowSelected)
									} else if row.Hovered() {
										row.Background(p.SurfaceHover)
									}
									row.Children(func() {
										projectBadge(c, item, p.Dark, 16)
										ui.Text(c, item.Name).FontSize(12).FontWeight(520).TextColor(p.Text).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
										if sel {
											ui.Icon(c, kubai.Check()).FontSize(12.5).TextColor(p.Accent).Shrink(0)
										}
									}).OnClick(func() {
										s.selectWorkbenchProject(item.ID)
										s.workbench.boardProjMenuOpen = false
									})
								}
							})
						})
					})
				})
			}

			// Liquid Glass Elastic Sub-Tab Segmented Switch
			s.renderBoardSubTabSwitch(c, p, len(st.Items), len(st.Issues), zh, reduceMotion)

			ui.Spacer(c)

			// AI Decompose Button
			aiLbl := "AI Plan"
			if zh {
				aiLbl = "AI 拆解"
			}
			s.ghLiquidPillBtn(c, p, "board-toggle-ai-gen", aiLbl, kubai.Sparkles(), s.workbench.aiGenOpen, false, false).
				OnClick(func() {
					s.workbench.aiGenOpen = !s.workbench.aiGenOpen
					if s.workbench.aiGenOpen {
						s.workbench.newTaskOpen = false
					}
				})

			// Primary Add Task CTA
			addLbl := "New Task"
			if zh {
				addLbl = "新建任务"
			}
			addBtn := ui.ButtonBase(c.Key("board-toggle-add-task")).Label(addLbl).
				Height(28).Padding(0, 11).Gap(5).Radius(8).AlignItems(ui.Center).Shrink(0).
				Cursor(ui.CursorPointer).Transition(p.Transition)
			addHov := addBtn.Hovered() || s.workbench.newTaskOpen
			addBtn.Draw(func(pt *ui.Painter, r ui.Rect) {
				drawAtelierPrimaryCTA(pt, r, p, 8, addHov)
			})
			ctaFg := ui.Hex("#FFFFFF")
			if p.Dark {
				ctaFg = p.Text
			}
			addBtn.Children(func() {
				ui.Icon(c, kubai.Plus()).FontSize(13).TextColor(ctaFg).Shrink(0)
				ui.Text(c, addLbl).FontSize(12).FontWeight(600).TextColor(ctaFg).SingleLine()
			}).OnClick(func() {
				s.workbench.newTaskOpen = !s.workbench.newTaskOpen
				if s.workbench.newTaskOpen {
					s.workbench.aiGenOpen = false
				}
			})
		})

		// ── Tier 2: Contextual Filter / GitHub Sync Strip (40px) ──
		s.renderBoardFilterBar(c, p, st, zh, reduceMotion)

		// Route GitHub sync errors through the unified top drop-down toast (deduplicated per message).
		if st.SyncError != "" {
			if st.SyncError != s.workbench.lastSyncErrToast {
				s.workbench.lastSyncErrToast = st.SyncError
				s.pushWarningToast(st.SyncError)
			}
		} else {
			s.workbench.lastSyncErrToast = ""
		}

		// ── Expandable Human Task Composer ──
		s.animatedDisclosureOn(c, boardRoot, "board-new-task-fold", s.workbench.newTaskOpen, reduceMotion, func() {
			s.renderManualTaskComposer(c, p)
		})

		// ── Expandable AI Task Decomposition Drawer ──
		s.animatedDisclosureOn(c, boardRoot, "board-ai-gen-fold", s.workbench.aiGenOpen, reduceMotion, func() {
			s.renderAITaskGenerator(c, p)
		})

		// ── Body: GitHub Issues List OR 4-Column Kanban (+ optional Task Inspector) ──
		subProg, subDir := s.localRevealAnim(c, boardRoot, "board-subtab-anim", fmt.Sprintf("sub:%d", s.workbench.boardSubTab), s.workbench.boardSubTab, 190*time.Millisecond, reduceMotion)
		subHost := ui.Column(c.Key(fmt.Sprintf("board-subtab-stage-%d", s.workbench.boardSubTab))).Grow(1).FillWidth().MinWidth(0).MinHeight(0)
		if subProg < 0.999 {
			subHost.Translate((1-subProg)*14*subDir, 0).Opacity(0.20 + 0.80*subProg)
		}
		subHost.Children(func() {
			if s.workbench.boardSubTab == 1 {
				s.renderGitHubIssuesPane(c, p, st.Issues, st.Items)
				return
			}
			filtered := s.filterBoardItems(st.Items)
			ui.Row(c.Key("board-main-split")).Grow(1).Fill().MinWidth(0).MinHeight(0).Children(func() {
				s.renderKanbanColumns(c, p, filtered)
				if selectedItem != nil {
					s.renderBoardTaskInspector(c, p, *selectedItem, zh, reduceMotion)
				}
			})
		})
	})
}

func (s *desktop) renderBoardSubTabSwitch(c *ui.Context, p palette, itemCount, issueCount int, zh, reduceMotion bool) {
	type tabOpt struct {
		idx   int
		key   string
		label string
		count int
		icon  *ui.SVG
	}
	tabs := []tabOpt{
		{0, "kanban", "Kanban", itemCount, kubai.Columns2()},
		{1, "issues", "GitHub Issues", issueCount, kubai.GitPullRequest()},
	}
	if zh {
		tabs[0].label = "看板任务"
	}
	bg, border := glassChoiceTrackColors(p)
	track := ui.Row(c.Key("board-sub-tabs")).Role(ui.RoleTabList).FocusGroup(ui.Horizontal).Padding(2.5).Gap(2).Radius(radiusPill).Shrink(0).
		Background(bg).Border(1, border)
	var pillItems []elasticPillItem
	var glide bool
	paintPill := func(pt *ui.Painter, pr ui.Rect, alpha float32) {
		paintLiquidActivePill(pt, pr, pr.H/2, p, alpha)
	}
	track.Children(func() {
		for _, tb := range tabs {
			opt := tb
			active := s.workbench.boardSubTab == opt.idx
			btn := ui.ButtonBase(c.Key("board-subtab-"+opt.key)).Role(ui.RoleTab).Label(opt.label).AccessSelected(active).
				Height(24).Padding(0, 9).Gap(5).Radius(radiusPill).AlignItems(ui.Center).
				Border(1, ui.Transparent).Cursor(ui.CursorPointer)
			applyGlassButtonMotion(btn, p, reduceMotion, false)
			pillItems = append(pillItems, elasticPillItem{Key: opt.key, El: btn})
			fg := p.TextMuted
			fw := 510
			if active {
				paintElasticPillFallback(btn, &glide, 0, paintPill)
				fg = p.Text
				fw = 600
			} else if btn.Hovered() {
				btn.Background(settingsGlassHoverBg(p))
				fg = p.Text
			}
			btn.Children(func() {
				icCol := p.IconMuted
				if active {
					icCol = p.Accent
				}
				ui.Icon(c, opt.icon).FontSize(12).TextColor(icCol).Shrink(0)
				ui.Text(c, opt.label).FontSize(11.5).FontWeight(fw).TextColor(fg).SingleLine()
				cntBg := p.SurfaceHover
				cntFg := p.TextSubtle
				if active {
					cntBg = p.AccentSurface
					cntFg = p.Accent
				}
				ui.Row(c).Height(16).MinWidth(16).Padding(0, 5).Radius(8).Center().Background(cntBg).Children(func() {
					ui.Text(c, fmt.Sprint(opt.count)).FontFeatures("tnum").FontSize(10).FontWeight(620).TextColor(cntFg).SingleLine()
				})
			}).OnClick(func() {
				s.workbench.boardSubTab = opt.idx
			})
		}
	})
	activeKey := "kanban"
	if s.workbench.boardSubTab == 1 {
		activeKey = "issues"
	}
	snap := attachElasticPill(track, "board-sub-tabs-pill", activeKey, pillItems, elasticPillOpts{
		Axis:            elasticPillHorizontal,
		MaxCrossSqueeze: 0.14,
		ReduceMotion:    reduceMotion,
		Instant:         p.Transition.Duration < 0 || s.themeWave.active,
	}, paintPill)
	glide = snap.Active
}

func (s *desktop) renderBoardFilterBar(c *ui.Context, p palette, st app.BoardState, zh, reduceMotion bool) {
	ui.Row(c.Key("board-filter-bar")).FillWidth().Height(40).Padding(0, 16).Gap(8).AlignItems(ui.Center).Shrink(0).
		Background(p.Surface.Alpha(0.32)).BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
		if s.workbench.boardSubTab == 1 {
			// GitHub Issues contextual controls
			repoBox := ui.Row(c).Width(216).Height(27).Padding(0, 8).Gap(6).AlignItems(ui.Center)
			styleGlassField(repoBox, p, false)
			repoBox.Children(func() {
				ui.Icon(c, kubai.Globe()).FontSize(12).TextColor(p.TextSubtle).Shrink(0)
				glassTextInput(c.Key("board-repo-slug"), p, &s.workbench.repoSlugDraft).
					Placeholder("owner/repo").PlaceholderColor(p.TextSubtle).
					Label("GitHub owner/repo").Grow(1).MinWidth(0).Font(p.CodeFont).FontSize(11.5).TextColor(p.Text).FocusRing(false).
					OnSubmit(s.syncBoardGitHubIssues)
			})

			syncLbl := "Sync GitHub"
			if zh {
				syncLbl = "同步 GitHub"
			}
			s.ghLiquidPillBtn(c, p, "board-sync-gh", syncLbl, kubai.RefreshCw(), false, true, false).
				Disabled(!s.connected || s.workbench.boardSyncingGH).
				OnClick(s.syncBoardGitHubIssues)

			searchBox := ui.Row(c).Width(210).Height(27).Padding(0, 8).Gap(6).AlignItems(ui.Center)
			styleGlassField(searchBox, p, false)
			ph := "Filter issues…"
			if zh {
				ph = "筛选 Issue 标题或标签…"
			}
			searchBox.Children(func() {
				ui.Icon(c, kubai.Search()).FontSize(12).TextColor(p.TextSubtle).Shrink(0)
				glassTextInput(c.Key("board-issue-search"), p, &s.workbench.boardIssueSearch).
					Placeholder(ph).PlaceholderColor(p.TextSubtle).
					Label(ph).Grow(1).MinWidth(0).FontSize(11.5).TextColor(p.Text).FocusRing(false)
				if s.workbench.boardIssueSearch != "" {
					clr := ui.ButtonBase(c.Key("board-issue-search-clr")).Label("Clear").Size(16, 16).Radius(4).Center().Cursor(ui.CursorPointer)
					clr.Children(func() { ui.Icon(c, kubai.X()).FontSize(10.5).TextColor(p.TextSubtle) }).
						OnClick(func() { s.workbench.boardIssueSearch = "" })
				}
			})

			ui.Spacer(c)

			imported := 0
			importedMap := make(map[int]bool, len(st.Items))
			for _, it := range st.Items {
				if it.IssueNumber > 0 {
					importedMap[it.IssueNumber] = true
				}
			}
			for _, iss := range st.Issues {
				if importedMap[iss.Number] {
					imported++
				}
			}
			summary := fmt.Sprintf("%d open · %d on board", len(st.Issues), imported)
			if zh {
				summary = fmt.Sprintf("已拉取 %d 条 · 已入板 %d 条", len(st.Issues), imported)
			}
			ui.Text(c, summary).FontFeatures("tnum").FontSize(11.5).TextColor(p.TextSubtle).SingleLine()
			return
		}

		// Kanban search field
		searchBox := ui.Row(c).Width(216).Height(27).Padding(0, 8).Gap(6).AlignItems(ui.Center)
		styleGlassField(searchBox, p, false)
		ph := "Search tasks…"
		if zh {
			ph = "搜索任务、标签或 Issue…"
		}
		searchBox.Children(func() {
			ui.Icon(c, kubai.Search()).FontSize(12).TextColor(p.TextSubtle).Shrink(0)
			glassTextInput(c.Key("board-task-search"), p, &s.workbench.boardSearch).
				Placeholder(ph).PlaceholderColor(p.TextSubtle).
				Label(ph).Grow(1).MinWidth(0).FontSize(11.5).TextColor(p.Text).FocusRing(false)
			if s.workbench.boardSearch != "" {
				clr := ui.ButtonBase(c.Key("board-task-search-clr")).Label("Clear").Size(16, 16).Radius(4).Center().Cursor(ui.CursorPointer)
				clr.Children(func() { ui.Icon(c, kubai.X()).FontSize(10.5).TextColor(p.TextSubtle) }).
					OnClick(func() { s.workbench.boardSearch = "" })
			}
		})

		// Compact Agent Filter Chips
		ui.Row(c.Key("board-agent-filters")).Gap(3).AlignItems(ui.Center).Shrink(0).Children(func() {
			allLbl := "All"
			if zh {
				allLbl = "全部"
			}
			allBtn := ui.ButtonBase(c.Key("board-flt-ag-all")).Label(allLbl).
				Height(24).Padding(0, 8).Radius(7).Center().Cursor(ui.CursorPointer)
			if !reduceMotion {
				allBtn.Transition(p.Transition)
			}
			if s.workbench.boardAgentFilter == "" {
				allBtn.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.38))
			} else if allBtn.Hovered() {
				allBtn.Background(p.SurfaceHover).Border(1, p.BorderSubtle)
			} else {
				allBtn.Background(ui.Transparent).Border(1, ui.Transparent)
			}
			allFg := p.TextMuted
			if s.workbench.boardAgentFilter == "" {
				allFg = p.Accent
			}
			allBtn.Children(func() {
				ui.Text(c, allLbl).FontSize(11).FontWeight(560).TextColor(allFg).SingleLine()
			}).OnClick(func() { s.workbench.boardAgentFilter = "" })

			for _, ag := range []struct {
				id, short string
			}{
				{"claude", "Claude"},
				{"codex", "Codex"},
				{"agy", "AGY"},
				{"pi", "Pi"},
				{"dim", "Dim"},
			} {
				a := ag
				active := s.workbench.boardAgentFilter == a.id
				btn := ui.ButtonBase(c.Key("board-flt-ag-"+a.id)).Label(a.short).
					Height(24).Padding(0, 7).Gap(4).Radius(7).AlignItems(ui.Center).Cursor(ui.CursorPointer)
				if !reduceMotion {
					btn.Transition(p.Transition)
				}
				if active {
					btn.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.42))
				} else if btn.Hovered() {
					btn.Background(p.SurfaceHover).Border(1, p.BorderSubtle)
				} else {
					btn.Background(ui.Transparent).Border(1, ui.Transparent)
				}
				fg := p.TextMuted
				if active {
					fg = p.Text
				}
				btn.Children(func() {
					runtimeLogo(c, cliLogoID(a.id), 11.5)
					ui.Text(c, a.short).FontSize(11).FontWeight(530).TextColor(fg).SingleLine()
				}).OnClick(func() {
					if active {
						s.workbench.boardAgentFilter = ""
					} else {
						s.workbench.boardAgentFilter = a.id
					}
				})
			}
		})

		// Source Filter Popover
		srcLbl := boardSourceLabel(s.workbench.boardSourceFilter, zh)
		srcBtn := ui.ButtonBase(c.Key("board-src-filter-btn")).Label(srcLbl).
			Height(24).Padding(0, 8).Gap(4).Radius(7).AlignItems(ui.Center).Shrink(0).
			Background(p.Surface).Border(1, p.BorderSubtle).Cursor(ui.CursorPointer)
		if s.workbench.boardSourceFilter != "" {
			srcBtn.Background(p.AccentSurface).BorderColor(p.Accent.Alpha(0.4))
		} else if srcBtn.Hovered() || s.workbench.boardSourceMenuOpen {
			srcBtn.Background(p.SurfaceHover).BorderColor(p.Border)
		}
		srcBtn.Children(func() {
			ui.Icon(c, kubai.ListFilter()).FontSize(11.5).TextColor(p.IconMuted).Shrink(0)
			ui.Text(c, srcLbl).FontSize(11).FontWeight(540).TextColor(p.Text).SingleLine()
			ui.Icon(c, kubai.ChevronDown()).FontSize(10.5).TextColor(p.TextSubtle).Shrink(0)
		})
		liquidPopover(c, "board-src-filter-pop", srcBtn, &s.workbench.boardSourceMenuOpen, overlay.Bottom, p, s.themeWave.active, func() {
			ui.Column(c).Width(164).Gap(2).Children(func() {
				for _, opt := range []string{"", "github", "agent", "dag", "manual"} {
					o := opt
					sel := s.workbench.boardSourceFilter == o
					lbl := boardSourceLabel(o, zh)
					row := ui.ButtonBase(c.Key("board-src-opt-"+o)).Label(lbl).
						FillWidth().Padding(6, 8).Gap(6).Radius(7).AlignItems(ui.Center).Justify(ui.Start).
						Cursor(ui.CursorPointer)
					if sel {
						row.Background(p.SidebarRowSelected)
					} else if row.Hovered() {
						row.Background(p.SurfaceHover)
					}
					row.Children(func() {
						ui.Text(c, lbl).FontSize(11.5).FontWeight(520).TextColor(p.Text).Grow(1).SingleLine()
						if sel {
							ui.Icon(c, kubai.Check()).FontSize(12).TextColor(p.Accent).Shrink(0)
						}
					}).OnClick(func() {
						s.workbench.boardSourceFilter = o
						s.workbench.boardSourceMenuOpen = false
					})
				}
			})
		})

		// Active filter clear pill
		if s.workbench.boardSearch != "" || s.workbench.boardAgentFilter != "" || s.workbench.boardSourceFilter != "" {
			rstLbl := "Reset"
			if zh {
				rstLbl = "清除筛选"
			}
			rstBtn := ui.ButtonBase(c.Key("board-flt-reset")).Label(rstLbl).
				Height(22).Padding(0, 7).Radius(6).Center().Cursor(ui.CursorPointer)
			if rstBtn.Hovered() {
				rstBtn.Background(p.SurfaceHover)
			}
			rstBtn.Children(func() {
				ui.Text(c, rstLbl).FontSize(11).TextColor(p.Accent).SingleLine()
			}).OnClick(func() {
				s.workbench.boardSearch = ""
				s.workbench.boardAgentFilter = ""
				s.workbench.boardSourceFilter = ""
			})
		}

		ui.Spacer(c)

		// Progress summary pill
		total := len(st.Items)
		done := 0
		for _, it := range st.Items {
			if it.Column == "done" {
				done++
			}
		}
		if total > 0 {
			frac := float32(done) / float32(total)
			ui.Row(c.Key("board-progress-pill")).Height(24).Padding(0, 9).Gap(7).Radius(999).AlignItems(ui.Center).Shrink(0).
				Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
				ui.Box(c).Size(46, 5).Radius(2.5).Draw(func(pt *ui.Painter, r ui.Rect) {
					pt.Fill(r, p.SurfaceHover, 2.5)
					fw := r.W * clamp01(frac)
					if fw > 1 {
						pt.FillGradient(ui.Rect{X: r.X, Y: r.Y, W: fw, H: r.H}, ui.LinearGradient{
							Angle: 90,
							Stops: []ui.GradientStop{
								{Color: p.SendGrad[0], At: 0},
								{Color: p.SendGrad[1], At: 1},
							},
						}, 2.5)
					}
				})
				ui.Text(c, fmt.Sprintf("%d/%d", done, total)).FontFeatures("tnum").FontSize(11).FontWeight(600).TextColor(p.TextMuted).SingleLine()
			})
		}

		// Quick jump to DAG Studio
		dagLbl := "DAG Studio"
		if zh {
			dagLbl = "DAG 编排"
		}
		s.ghLiquidPillBtn(c, p, "board-jump-dag", dagLbl, kubai.GitFork(), false, false, false).
			OnClick(func() { s.setWorkbenchMode(workbenchDAG) })
	})
}

func (s *desktop) renderManualTaskComposer(c *ui.Context, p palette) {
	zh := s.isZH()
	ui.Column(c.Key("board-manual-composer-wrap")).FillWidth().Padding(10, 16, 4, 16).Shrink(0).Children(func() {
		ui.Column(c.Key("board-manual-composer")).FillWidth().Padding(14, 16).Gap(10).Radius(radiusCard).
			Background(p.SurfaceRaised).Border(1, p.Border).Shadow(0, 6, 18, 0, p.Shadow.Alpha(0.14)).Children(func() {
			// Header row
			ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
				ui.Icon(c, kubai.Plus()).FontSize(13.5).TextColor(p.Accent).Shrink(0)
				hdr := "Create Task"
				if zh {
					hdr = "新建看板任务"
				}
				ui.Text(c, hdr).FontSize(12.5).FontWeight(640).TextColor(p.Text).Grow(1)

				// Target column toggle
				for _, colOpt := range []struct{ id, zh, en string }{
					{"backlog", "待处理", "Backlog"},
					{"in_progress", "进行中", "In Progress"},
				} {
					co := colOpt
					active := s.workbench.newTaskColumn == co.id
					lbl := co.en
					if zh {
						lbl = co.zh
					}
					btn := ui.ButtonBase(c.Key("board-new-col-"+co.id)).Label(lbl).
						Height(22).Padding(0, 8).Radius(6).Center().Cursor(ui.CursorPointer)
					if active {
						btn.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.45))
					} else {
						btn.Background(p.Surface).Border(1, p.BorderSubtle)
					}
					fg := p.TextMuted
					if active {
						fg = p.Accent
					}
					btn.Children(func() {
						ui.Text(c, lbl).FontSize(10.5).FontWeight(580).TextColor(fg).SingleLine()
					}).OnClick(func() { s.workbench.newTaskColumn = co.id })
				}

				cls := ui.ButtonBase(c.Key("board-new-close")).Label("Close").Size(22, 22).Radius(6).Center().Cursor(ui.CursorPointer)
				if cls.Hovered() {
					cls.Background(p.SurfaceHover)
				}
				cls.Children(func() { ui.Icon(c, kubai.X()).FontSize(12).TextColor(p.TextSubtle) }).
					OnClick(func() { s.workbench.newTaskOpen = false })
			})

			// Title + Description row
			ui.Row(c).FillWidth().Gap(10).AlignItems(ui.Center).Children(func() {
				titleBox := ui.Row(c).Grow(1).Height(34).Padding(0, 11).AlignItems(ui.Center)
				styleGlassField(titleBox, p, false)
				ph := "Task title (e.g. Blackbox pixel settle test for player page)"
				if zh {
					ph = "输入任务标题（如：编写播放器切页帧耗时黑盒测试）"
				}
				titleBox.Children(func() {
					glassTextInput(c.Key("board-new-title"), p, &s.workbench.newTaskTitle).
						Placeholder(ph).PlaceholderColor(p.TextSubtle).
						Label(ph).Grow(1).MinWidth(0).FontSize(12.5).TextColor(p.Text).FocusRing(false).
						OnSubmit(s.submitManualBoardTask)
				})

				descBox := ui.Row(c).Grow(1).Height(34).Padding(0, 11).AlignItems(ui.Center)
				styleGlassField(descBox, p, false)
				dph := "Acceptance criteria / sandbox scope (optional)…"
				if zh {
					dph = "验收契约、目录隔离或黑盒说明（可选）…"
				}
				descBox.Children(func() {
					glassTextInput(c.Key("board-new-desc"), p, &s.workbench.newTaskDesc).
						Placeholder(dph).PlaceholderColor(p.TextSubtle).
						Label(dph).Grow(1).MinWidth(0).FontSize(12).TextColor(p.Text).FocusRing(false).
						OnSubmit(s.submitManualBoardTask)
				})
			})

			// Agent + Workflow + Submit row
			ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Wrap().Children(func() {
				agLbl := "Agent:"
				if zh {
					agLbl = "分配:"
				}
				ui.Text(c, agLbl).FontSize(11).FontWeight(580).TextColor(p.TextSubtle).SingleLine()
				for _, rt := range []string{"claude", "codex", "agy", "pi", "dim"} {
					r := rt
					active := s.workbench.newTaskAgent == r
					pill := ui.ButtonBase(c.Key("board-new-rt-"+r)).Label(strings.ToUpper(r)).
						Height(26).Padding(0, 8).Gap(5).Radius(7).AlignItems(ui.Center).Cursor(ui.CursorPointer)
					if active {
						pill.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.45))
					} else {
						pill.Background(p.Surface).Border(1, p.BorderSubtle)
					}
					pill.Children(func() {
						runtimeLogo(c, cliLogoID(r), 11.5)
						ui.Text(c, runtimeName(r)).FontSize(11).FontWeight(550).TextColor(p.Text).SingleLine()
					}).OnClick(func() { s.workbench.newTaskAgent = r })
				}

				ui.Box(c).Width(1).Height(16).Background(p.BorderSubtle).Shrink(0)

				wfLbl := "Flow:"
				if zh {
					wfLbl = "流:"
				}
				ui.Text(c, wfLbl).FontSize(11).FontWeight(580).TextColor(p.TextSubtle).SingleLine()
				for _, wf := range s.availableBoardWorkflowOptions(s.workbench.newTaskWorkflow, zh) {
					w := wf.ID
					active := s.workbench.newTaskWorkflow == w
					lbl := wf.Name
					pill := ui.ButtonBase(c.Key("board-new-wf-"+w)).Label(lbl).
						Height(26).Padding(0, 8).Radius(7).Center().Cursor(ui.CursorPointer)
					if active {
						pill.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.45))
					} else {
						pill.Background(p.Surface).Border(1, p.BorderSubtle)
					}
					fg := p.TextMuted
					if active {
						fg = p.Accent
					}
					pill.Children(func() {
						ui.Text(c, lbl).FontSize(11).FontWeight(540).TextColor(fg).SingleLine()
					}).OnClick(func() { s.workbench.newTaskWorkflow = w })
				}

				ui.Spacer(c)

				saveLbl := "Create Task"
				if zh {
					saveLbl = "确认加入看板"
				}
				lobeBtn(c, p, "board-submit-manual", saveLbl, btnOpts{
					Variant:  action.Primary,
					Size:     ltheme.Small,
					Icon:     kubai.Check(),
					Disabled: strings.TrimSpace(s.workbench.newTaskTitle) == "",
				}).OnClick(s.submitManualBoardTask)
			})
		})
	})
}

func (s *desktop) renderAITaskGenerator(c *ui.Context, p palette) {
	zh := s.isZH()
	ui.Column(c.Key("board-ai-generator-wrap")).FillWidth().Padding(10, 16, 4, 16).Shrink(0).Children(func() {
		ui.Column(c.Key("board-ai-generator")).FillWidth().Padding(14, 16).Gap(10).Radius(radiusCard).
			Background(p.SurfaceRaised).Border(1, p.Accent.Alpha(0.35)).Shadow(0, 6, 18, 0, p.Shadow.Alpha(0.14)).Children(func() {
			ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
				ui.Box(c).Size(22, 22).Radius(6).Center().Background(p.AccentSurface).Shrink(0).Children(func() {
					ui.Icon(c, kubai.Sparkles()).FontSize(12.5).TextColor(p.Accent)
				})
				hdr := "Decompose a high-level goal into verifiable Kanban tasks"
				if zh {
					hdr = "AI 任务拆解 · 自动拆分目标并分配执行 Agent 与验收契约"
				}
				ui.Text(c, hdr).FontSize(12.5).FontWeight(620).TextColor(p.Text).Grow(1).SingleLine().Ellipsis("…")

				for _, rt := range []string{"claude", "codex", "agy", "pi", "dim"} {
					r := rt
					active := s.workbench.aiGenRuntime == r
					pill := ui.ButtonBase(c.Key("board-ai-rt-"+r)).Label(strings.ToUpper(r)).
						Height(25).Padding(0, 8).Gap(4).Radius(6.5).AlignItems(ui.Center).Cursor(ui.CursorPointer)
					if active {
						pill.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.45))
					} else {
						pill.Background(p.Surface).Border(1, p.BorderSubtle)
					}
					pill.Children(func() {
						runtimeLogo(c, cliLogoID(r), 11)
						ui.Text(c, runtimeName(r)).FontSize(11).TextColor(p.Text).SingleLine()
					}).OnClick(func() { s.workbench.aiGenRuntime = r })
				}

				cls := ui.ButtonBase(c.Key("board-ai-close")).Label("Close").Size(22, 22).Radius(6).Center().Cursor(ui.CursorPointer)
				if cls.Hovered() {
					cls.Background(p.SurfaceHover)
				}
				cls.Children(func() { ui.Icon(c, kubai.X()).FontSize(12).TextColor(p.TextSubtle) }).
					OnClick(func() { s.workbench.aiGenOpen = false })
			})

			ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
				inBox := ui.Row(c).Grow(1).Height(34).Padding(0, 11).AlignItems(ui.Center)
				styleGlassField(inBox, p, false)
				ph := "Describe the feature, PR check, or bug to decompose…"
				if zh {
					ph = "例如：排查播放器切页卡顿，拆分为黑盒基准复现、代码修复与强模型审查三个任务…"
				}
				inBox.Children(func() {
					glassTextInput(c.Key("board-ai-prompt"), p, &s.workbench.aiGenPrompt).
						Placeholder(ph).PlaceholderColor(p.TextSubtle).
						Label(ph).Grow(1).MinWidth(0).FontSize(12).TextColor(p.Text).FocusRing(false).
						OnSubmit(s.submitAIGenerateTasks)
				})

				runLbl := "Generate"
				if zh {
					runLbl = "立即生成任务"
				}
				lobeBtn(c, p, "board-submit-ai-gen", runLbl, btnOpts{
					Variant:  action.Primary,
					Size:     ltheme.Small,
					Icon:     kubai.Sparkles(),
					Loading:  s.workbench.aiGenBusy,
					Disabled: strings.TrimSpace(s.workbench.aiGenPrompt) == "" || !s.connected,
				}).OnClick(s.submitAIGenerateTasks)
			})
		})
	})
}

func (s *desktop) renderGitHubIssuesPane(c *ui.Context, p palette, issues []app.GitHubIssue, items []app.BoardItem) {
	zh := s.isZH()
	importedByNum := make(map[int]app.BoardItem, len(items))
	for _, it := range items {
		if it.IssueNumber > 0 {
			importedByNum[it.IssueNumber] = it
		}
	}
	q := strings.ToLower(strings.TrimSpace(s.workbench.boardIssueSearch))
	filtered := make([]app.GitHubIssue, 0, len(issues))
	for _, iss := range issues {
		if q == "" {
			filtered = append(filtered, iss)
			continue
		}
		match := strings.Contains(strings.ToLower(iss.Title), q) ||
			strings.Contains(strings.ToLower(iss.Body), q) ||
			strings.Contains(fmt.Sprintf("#%d", iss.Number), q)
		if !match {
			for _, lb := range iss.Labels {
				if strings.Contains(strings.ToLower(lb), q) {
					match = true
					break
				}
			}
		}
		if match {
			filtered = append(filtered, iss)
		}
	}

	ui.Scroll(c.Key("board-gh-issues-scroll")).Grow(1).MinHeight(0).FillWidth().Padding(16, 20).Children(func() {
		ui.Column(c).FillWidth().AlignItems(ui.Center).Children(func() {
			ui.Column(c).MaxWidth(920).FillWidth().Gap(10).Children(func() {
				if len(issues) == 0 {
					emptyTitle := "No GitHub Issues synced yet"
					emptyDesc := "Enter owner/repo above and click Sync GitHub to fetch open issues."
					if zh {
						emptyTitle = "暂无已同步的 GitHub Issues"
						emptyDesc = "在上方输入 owner/repo 或自动识别项目远端，点击「同步 GitHub」拉取线上 Issue。"
					}
					ui.Column(c).FillWidth().Padding(40, 20).Center().Children(func() {
						display.Empty(c, display.EmptyProps{
							Icon:        kubai.GitPullRequest(),
							Title:       emptyTitle,
							Description: emptyDesc,
						})
					})
					return
				}
				if len(filtered) == 0 {
					noMatch := "No matching issues"
					if zh {
						noMatch = "没有匹配的 Issue"
					}
					ui.Column(c).FillWidth().Padding(32, 20).Center().Children(func() {
						ui.Text(c, noMatch).FontSize(12.5).TextColor(p.TextSubtle)
					})
					return
				}
				for _, issue := range filtered {
					iss := issue
					existing, alreadyImported := importedByNum[iss.Number]
					card := ui.Column(c.Key(fmt.Sprintf("gh-issue-%d", iss.Number))).FillWidth().Padding(13, 16).Gap(8).Radius(radiusCard).
						Background(p.SurfaceRaised).Border(1, p.BorderSubtle).Transition(p.Transition)
					if card.Hovered() {
						card.BorderColor(p.BorderStrong)
					}
					card.Children(func() {
						ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
							nebulaStatusPill(c, fmt.Sprintf("#%d", iss.Number), p.Info)
							ui.Text(c, iss.Title).FontSize(13.5).FontWeight(620).TextColor(p.Text).Grow(1).MinWidth(0).SingleLine().Ellipsis("…")
							for i, lb := range iss.Labels {
								if i >= 4 {
									break
								}
								display.Tag(c, lb, display.TagProps{Size: ltheme.Small})
							}
							if alreadyImported {
								impBadge := "On Board"
								if zh {
									impBadge = "已在看板"
								}
								nebulaStatusPill(c, impBadge, p.Success)
							}
						})
						if body := strings.TrimSpace(iss.Body); body != "" {
							r := []rune(body)
							if len(r) > 200 {
								body = string(r[:200]) + "…"
							}
							ui.Text(c, body).FontSize(12).LineHeight(1.48).TextColor(p.TextMuted).Selectable()
						}
						ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
							if alreadyImported {
								viewLbl := "View on Board"
								if zh {
									viewLbl = "在看板查看"
								}
								lobeBtn(c, p, fmt.Sprintf("gh-view-%d", iss.Number), viewLbl, btnOpts{
									Variant: action.Default,
									Size:    ltheme.Small,
									Icon:    kubai.ArrowRight(),
								}).OnClick(func() {
									s.workbench.boardSubTab = 0
									s.selectBoardTask(existing)
								})
							} else {
								impLbl := "Import to Board"
								if zh {
									impLbl = "导入到任务看板"
								}
								lobeBtn(c, p, fmt.Sprintf("gh-import-%d", iss.Number), impLbl, btnOpts{
									Variant: action.Primary,
									Size:    ltheme.Small,
									Icon:    kubai.Plus(),
								}).OnClick(func() {
									if s.writes == nil {
										now := time.Now().UTC()
										s.workbench.boardState.Items = append([]app.BoardItem{{
											ID:            fmt.Sprintf("gh-local-%d", iss.Number),
											ProjectID:     s.activeBoardProjectID(),
											Title:         iss.Title,
											Description:   iss.Body,
											Source:        "github",
											IssueNumber:   iss.Number,
											IssueURL:      iss.URL,
											Labels:        iss.Labels,
											Column:        "backlog",
											AssignedAgent: "claude",
											Workflow:      "bug_fix",
											CreatedAt:     now,
											UpdatedAt:     now,
										}}, s.workbench.boardState.Items...)
										s.workbench.boardSubTab = 0
										return
									}
									var out app.BoardState
									s.call("board.create", app.BoardCreateParams{
										ProjectID:     s.activeBoardProjectID(),
										Title:         iss.Title,
										Description:   iss.Body,
										Source:        "github",
										IssueNumber:   iss.Number,
										IssueURL:      iss.URL,
										Labels:        iss.Labels,
										AssignedAgent: "claude",
										Workflow:      "bug_fix",
									}, &out, func(err error) {
										if err == nil {
											s.workbench.boardState = out
											s.workbench.boardSubTab = 0
										}
									})
								})
							}

							if iss.URL != "" {
								openLbl := "Open on GitHub"
								if zh {
									openLbl = "在浏览器打开"
								}
								lobeBtn(c, p, fmt.Sprintf("gh-open-%d", iss.Number), openLbl, btnOpts{
									Variant: action.Default,
									Size:    ltheme.Small,
									Icon:    kubai.ExternalLink(),
								}).OnClick(func() { openExternalURL(iss.URL) })
							}
						})
					})
				}
			})
		})
	})
}

func (s *desktop) renderKanbanColumns(c *ui.Context, p palette, items []app.BoardItem) {
	type colSpec struct {
		id     string
		zh     string
		en     string
		accent ui.Color
		nextID string
		nextZH string
	}
	cols := []colSpec{
		{"backlog", "待处理", "Backlog", p.TextMuted, "in_progress", "移入进行中"},
		{"in_progress", "进行中", "In Progress", p.Accent, "review", "提交人工确认"},
		{"review", "待审查", "Review", p.Warning, "done", "确认完成"},
		{"done", "已完成", "Done", p.Success, "", ""},
	}

	if s.workbench.boardColRects == nil {
		s.workbench.boardColRects = make(map[string]ui.Rect, 4)
	}

	boardRow := ui.Row(c.Key("board-kanban-columns")).Grow(1).MinWidth(0).MinHeight(0).FillHeight().Padding(12, 14).Gap(10)
	boardResized := detectHostBoundsResized(boardRow, "board-kanban-columns")
	themeFlipped := detectBreakpointChanged(boardRow, "board-kanban-dark", p.Dark)
	reduceMotion := s.reduceMotion(c)
	staticExempt := s.themeWave.active || boardResized || themeFlipped
	zh := s.isZH()

	// Track live pointer position for cross-column drag highlight.
	if s.workbench.draggingTaskID != "" {
		if px, py, ok := boardRow.PointerPosition(); ok {
			bRect := boardRow.Bounds()
			winX, winY := bRect.X+px, bRect.Y+py
			hovered := ""
			for colID, r := range s.workbench.boardColRects {
				if winX >= r.X && winX <= r.X+r.W && winY >= r.Y && winY <= r.Y+r.H {
					hovered = colID
					break
				}
			}
			s.workbench.dragHoverCol = hovered
		}
	}

	boardRow.Children(func() {
		for _, col := range cols {
			cs := col
			var colItems []app.BoardItem
			for _, it := range items {
				cName := it.Column
				if cName == "" {
					cName = "backlog"
				}
				if cName == cs.id {
					colItems = append(colItems, it)
				}
			}

			isDropTarget := s.workbench.draggingTaskID != "" && s.workbench.dragHoverCol == cs.id
			colBg := p.Surface.Alpha(0.56)
			colBd := p.BorderSubtle
			if p.Dark {
				colBg = p.Surface.Alpha(0.62)
			}
			if isDropTarget {
				colBg = p.AccentSurface.Alpha(0.55)
				colBd = p.Accent.Alpha(0.75)
			}

			colEl := ui.Column(c.Key("board-col-"+cs.id)).Grow(1).Basis(0).MinWidth(0).FillHeight().MinHeight(0).
				Radius(13).Background(colBg).Border(1, colBd).Clip()
			colEl.Draw(func(pt *ui.Painter, r ui.Rect) {
				s.workbench.boardColRects[cs.id] = r
				// Subtle semantic top accent hairline
				accentW := max(float32(0), r.W-26)
				if accentW > 12 {
					a := float32(0.45)
					if isDropTarget {
						a = 0.90
					}
					pt.Fill(ui.Rect{X: r.X + 13, Y: r.Y + 0.5, W: accentW, H: 2}, cs.accent.Alpha(a), 1)
				}
			})
			colEl.Children(func() {
				// Column Header (38px)
				ui.Row(c).FillWidth().Height(38).Padding(0, 11).Gap(7).AlignItems(ui.Center).Shrink(0).
					BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle.Alpha(0.75)).Children(func() {
					ui.Box(c).Size(8, 8).Radius(4).Shrink(0).Draw(func(pt *ui.Painter, r ui.Rect) {
						cx, cy := r.X+r.W*0.5, r.Y+r.H*0.5
						var outer, inner ui.Path
						pt.FillPath(outer.Circle(cx, cy, 4.2), cs.accent.Alpha(0.22))
						pt.FillPath(inner.Circle(cx, cy, 2.5), cs.accent)
					})
					title := cs.en
					if zh {
						title = cs.zh
					}
					ui.Text(c, title).FontSize(12.5).FontWeight(630).TextColor(p.Text).Grow(1).SingleLine().Ellipsis("…")

					// Tabular count pill
					ui.Row(c).Height(18).MinWidth(20).Padding(0, 6).Radius(9).Center().Shrink(0).
						Background(p.SurfaceRaised.Alpha(0.85)).Border(1, p.BorderSubtle).Children(func() {
						applyNumericContentTransition(
							ui.Text(c.Key("board-col-count-"+cs.id), fmt.Sprint(len(colItems))).
								FontSize(10.5).FontWeight(620).FontFeatures("tnum").TextColor(p.TextMuted),
							reduceMotion, staticExempt,
						)
					})

					if cs.id == "backlog" || cs.id == "in_progress" {
						qAddTip := "Add task to " + title
						if zh {
							qAddTip = "添加到「" + title + "」"
						}
						qAdd := ui.ButtonBase(c.Key("board-col-add-"+cs.id)).Label(qAddTip).
							Size(22, 22).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer)
						if qAdd.Hovered() {
							qAdd.Background(p.SurfaceHover)
						}
						qAdd.Children(func() {
							ui.Icon(c, kubai.Plus()).FontSize(12).TextColor(p.TextSubtle)
						}).OnClick(func() {
							s.workbench.newTaskColumn = cs.id
							s.workbench.newTaskOpen = true
							s.workbench.aiGenOpen = false
						})
					}
				})

				ui.Scroll(c.Key("board-col-scroll-"+cs.id)).Grow(1).MinHeight(0).FillWidth().Padding(9, scrollbarGutter, 10, 9).ScrollbarInsets(4, 0, 6, 0).Children(func() {
					ui.Column(c).FillWidth().Gap(9).Children(func() {
						if len(colItems) == 0 {
							emptyHint := "No tasks"
							if zh {
								emptyHint = "暂无任务"
							}
							ui.Column(c.Key("board-col-empty-"+cs.id)).FillWidth().Padding(18, 12).Radius(10).Center().
								Draw(func(pt *ui.Painter, r ui.Rect) {
									pt.StrokeDashed(r, p.BorderSubtle, 10, 1)
								}).Children(func() {
								ui.Text(c, emptyHint).FontSize(11.5).TextColor(p.TextSubtle)
							})
							return
						}
						for _, item := range colItems {
							it := item
							compactCard := colEl.Bounds().W > 0 && colEl.Bounds().W < 236
							s.renderBoardCard(c, p, cs.id, cs.accent, it, len(colItems), cs.nextID, cs.nextZH, reduceMotion, staticExempt, compactCard)
						}
					})
				})
			})
		}
	})
}

func (s *desktop) renderBoardCard(c *ui.Context, p palette, colID string, colAccent ui.Color, it app.BoardItem, colCount int, nextCol, nextLabelZH string, reduceMotion, staticExempt, compact bool) {
	tr := kanbanCardTransition(wsBoardCardMatch{id: it.ID}, reduceMotion, staticExempt)
	emitKanbanCardReflow(it.ID, kanbanCardReflowSnapshot{
		ItemID:         it.ID,
		Column:         colID,
		ColumnCount:    colCount,
		MatchActive:    tr.Match != nil,
		PositionActive: tr.Position,
		Duration:       tr.Duration,
		ReduceMotion:   reduceMotion,
		StaticExempt:   staticExempt,
	})

	zh := s.isZH()
	selected := s.workbench.selectedTaskID == it.ID
	dragging := s.workbench.draggingTaskID == it.ID

	padV, padH := float32(11), float32(12)
	if compact {
		padV, padH = 9.5, 10
	}
	card := ui.Column(c.Key("board-card-"+colID+"-"+it.ID)).FillWidth().Padding(padV, padH).Gap(7).Radius(11).
		Background(p.SurfaceRaised).Transition(tr)
	if dragging {
		card.Opacity(0.55).Border(1.5, p.Accent)
	} else if selected {
		card.Border(1.5, p.Accent.Alpha(0.75)).Shadow(0, 4, 14, 0, p.Accent.Alpha(0.14))
	} else if card.Hovered() {
		card.Border(1, p.BorderStrong).Shadow(0, 4, 14, 0, p.Shadow.Alpha(0.10))
	} else {
		card.Border(1, p.BorderSubtle)
	}

	// Drag-to-move gesture on the card container (threshold ensures normal clicks remain snappy).
	if dx, dy, held := card.Dragged(); held {
		if dx*dx+dy*dy > 36 {
			s.workbench.draggingTaskID = it.ID
		}
	}
	if _, _, ended := card.DragEnded(); ended && s.workbench.draggingTaskID == it.ID {
		target := s.workbench.dragHoverCol
		s.workbench.draggingTaskID = ""
		s.workbench.dragHoverCol = ""
		if target != "" && target != colID {
			s.moveBoardTaskColumn(it.ID, target)
		}
	}

	actionClicked := false
	card.Children(func() {
		// Row 1: Source badge + workflow chip + Agent pill
		ui.Row(c).FillWidth().Gap(5).AlignItems(ui.Center).Children(func() {
			switch it.Source {
			case "github":
				nebulaStatusPill(c, fmt.Sprintf("GH #%d", it.IssueNumber), p.Info)
			case "agent":
				lbl := "AI"
				if zh {
					lbl = "AI 拆解"
				}
				nebulaStatusPill(c, lbl, p.Primary)
			case "dag":
				nebulaStatusPill(c, "DAG", p.Accent)
			default:
				lbl := "Manual"
				if zh {
					lbl = "人工"
				}
				ui.Row(c).Height(18).Padding(0, 6).Radius(9).AlignItems(ui.Center).Shrink(0).
					Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
					ui.Text(c, lbl).FontSize(10).FontWeight(580).TextColor(p.TextSubtle).SingleLine()
				})
			}
			if !compact && it.Workflow != "" && it.Workflow != "direct_cli" {
				ui.Row(c).Height(18).Padding(0, 5.5).Radius(5).AlignItems(ui.Center).Shrink(0).
					Background(p.Surface).Children(func() {
					ui.Text(c, it.Workflow).Font(p.CodeFont).FontSize(9.5).TextColor(p.TextSubtle).SingleLine()
				})
			}
			ui.Spacer(c)
			ag := it.AssignedAgent
			if ag == "" {
				ag = "claude"
			}
			ui.Row(c).Height(20).Padding(0, 5.5).Gap(4).Radius(6).AlignItems(ui.Center).Shrink(0).
				Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
				runtimeLogo(c, cliLogoID(ag), 11)
				if !compact {
					ui.Text(c, dagLeadShortName(ag)).FontSize(10.5).FontWeight(550).TextColor(p.TextMuted).SingleLine()
				}
			})
		})

		// Row 2: Clickable Title & Summary (opens Task Detail Inspector)
		titleBtn := ui.ButtonBase(c.Key("card-open-" + it.ID)).Label(it.Title).
			FillWidth().Column().AlignItems(ui.Start).Gap(4).Cursor(ui.CursorPointer)
		titleBtn.Children(func() {
			ui.Text(c, it.Title).FontSize(12.5).FontWeight(620).LineHeight(1.38).TextColor(p.Text)
			if it.Description != "" {
				desc := it.Description
				if r := []rune(desc); len(r) > 96 {
					desc = string(r[:96]) + "…"
				}
				ui.Text(c, desc).FontSize(11.5).LineHeight(1.42).TextColor(p.TextMuted)
			}
		})
		if titleBtn.Clicked() {
			actionClicked = true
			if selected {
				s.workbench.selectedTaskID = ""
			} else {
				s.selectBoardTask(it)
			}
		}

		// Optional Labels Row
		if len(it.Labels) > 0 {
			ui.Row(c).FillWidth().Wrap().Gap(4).Children(func() {
				for i, lb := range it.Labels {
					if i >= 3 {
						break
					}
					ui.Row(c).Height(17).Padding(0, 5).Radius(4.5).AlignItems(ui.Center).
						Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
						ui.Text(c, lb).FontSize(9.5).TextColor(p.TextSubtle).SingleLine()
					})
				}
			})
		}

		// Row 3: Sleek Action Bar (wraps cleanly on compact columns so buttons never clip)
		ui.Row(c).FillWidth().Wrap().Gap(4).Padding(4, 0, 0, 0).AlignItems(ui.Center).
			BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle.Alpha(0.55)).Children(func() {
			if it.TernBlockID != "" {
				openCLI := "Terminal"
				if zh {
					openCLI = "打开终端"
				}
				cliBtn := ui.ButtonBase(c.Key("card-jump-cli-"+it.ID)).Label(openCLI).
					Height(22).Padding(0, 6.5).Gap(4).Radius(6).AlignItems(ui.Center).Shrink(0).
					Background(p.SuccessSurface).Border(1, p.Success.Alpha(0.35)).Cursor(ui.CursorPointer)
				if cliBtn.Hovered() {
					cliBtn.Background(p.Success.Alpha(0.22))
				}
				cliBtn.Children(func() {
					ui.Box(c).Size(5.5, 5.5).Radius(3).Background(p.Success).Shrink(0)
					ui.Text(c, openCLI).FontSize(10.5).FontWeight(600).TextColor(p.Success).SingleLine()
				})
				if cliBtn.Clicked() {
					actionClicked = true
					s.workbench.activeBlockID = it.TernBlockID
					s.setWorkbenchMode(workbenchCLI)
				}
			} else if it.Column != "done" {
				startCLI := "Run"
				if zh {
					startCLI = "启动 Agent"
				}
				runBtn := ui.ButtonBase(c.Key("card-launch-cli-"+it.ID)).Label(startCLI).
					Height(22).Padding(0, 6.5).Gap(3.5).Radius(6).AlignItems(ui.Center).Shrink(0).
					Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.35)).Cursor(ui.CursorPointer)
				if runBtn.Hovered() {
					runBtn.Background(p.Accent.Alpha(0.22))
				}
				runBtn.Children(func() {
					ui.Icon(c, kubai.Play()).FontSize(10).TextColor(p.Accent).Shrink(0)
					ui.Text(c, startCLI).FontSize(10.5).FontWeight(600).TextColor(p.Accent).SingleLine()
				})
				if runBtn.Clicked() {
					actionClicked = true
					s.launchBoardTaskInCLI(it.ID, it.AssignedAgent)
				}
			}

			ui.Spacer(c)

			if nextCol != "" {
				mvLbl := "Advance"
				if zh && nextLabelZH != "" {
					mvLbl = nextLabelZH
				}
				advBtn := ui.ButtonBase(c.Key("card-next-"+it.ID)).Label(mvLbl).
					Height(22).Padding(0, 6.5).Gap(3).Radius(6).AlignItems(ui.Center).Shrink(0).
					Background(p.Surface).Border(1, p.BorderSubtle).Cursor(ui.CursorPointer)
				if advBtn.Hovered() {
					advBtn.Background(p.SurfaceHover).BorderColor(colAccent.Alpha(0.5))
				}
				advBtn.Children(func() {
					ui.Text(c, mvLbl).FontSize(10.5).FontWeight(560).TextColor(p.TextMuted).SingleLine()
					ui.Icon(c, kubai.ArrowRight()).FontSize(10).TextColor(p.IconMuted).Shrink(0)
				})
				if advBtn.Clicked() {
					actionClicked = true
					s.moveBoardTaskColumn(it.ID, nextCol)
				}
			}

			if card.Hovered() || selected {
				delBtn := ui.ButtonBase(c.Key("card-del-"+it.ID)).Label("Delete").
					Size(22, 22).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer)
				delFg := p.TextSubtle
				if delBtn.Hovered() {
					delBtn.Background(p.DangerSurface)
					delFg = p.Danger
				}
				delBtn.Children(func() {
					ui.Icon(c, kubai.Trash2()).FontSize(11.5).TextColor(delFg)
				})
				if delBtn.Clicked() {
					actionClicked = true
					s.deleteBoardTask(it.ID)
				}
			}
		})
	})
	_ = actionClicked
}

func (s *desktop) renderBoardTaskInspector(c *ui.Context, p palette, it app.BoardItem, zh, reduceMotion bool) {
	ui.Column(c.Key("board-task-inspector")).Width(304).FillHeight().MinHeight(0).Shrink(0).
		Background(p.PanelOpaque).BorderWidth(0, 0, 0, 1).BorderColor(p.Border).Children(func() {
		// Inspector Header
		ui.Row(c).FillWidth().Height(42).Padding(0, 14).Gap(8).AlignItems(ui.Center).Shrink(0).
			BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
			hdr := "Task Details"
			if zh {
				hdr = "任务详情"
			}
			ui.Text(c, hdr).FontSize(13).FontWeight(640).TextColor(p.Text).Grow(1).SingleLine()
			if it.IssueNumber > 0 {
				nebulaStatusPill(c, fmt.Sprintf("GH #%d", it.IssueNumber), p.Info)
			}
			cls := ui.ButtonBase(c.Key("board-insp-close")).Label("Close").Size(24, 24).Radius(6).Center().Cursor(ui.CursorPointer)
			if cls.Hovered() {
				cls.Background(p.SurfaceHover)
			}
			cls.Children(func() { ui.Icon(c, kubai.X()).FontSize(13).TextColor(p.TextMuted) }).
				OnClick(func() { s.workbench.selectedTaskID = "" })
		})

		ui.Scroll(c.Key("board-insp-scroll")).Grow(1).MinHeight(0).FillWidth().Padding(14, 14).Children(func() {
			ui.Column(c).FillWidth().Gap(12).Children(func() {
				// Title
				ui.Column(c).FillWidth().Gap(4).Children(func() {
					lbl := "Title"
					if zh {
						lbl = "任务标题"
					}
					ui.Text(c, lbl).FontSize(11).FontWeight(600).TextColor(p.TextSubtle)
					box := ui.Row(c).FillWidth().Height(32).Padding(0, 9).AlignItems(ui.Center)
					styleGlassField(box, p, false)
					box.Children(func() {
						glassTextInput(c.Key("board-insp-title"), p, &s.workbench.editTaskTitle).
							Label(lbl).Grow(1).MinWidth(0).FontSize(12.5).TextColor(p.Text).FocusRing(false)
					})
				})

				// Status 4-column selector
				ui.Column(c).FillWidth().Gap(5).Children(func() {
					lbl := "Status"
					if zh {
						lbl = "流转状态"
					}
					ui.Text(c, lbl).FontSize(11).FontWeight(600).TextColor(p.TextSubtle)
					ui.Row(c).FillWidth().Gap(4).Children(func() {
						for _, stOpt := range []struct {
							id, zh, en string
							col        ui.Color
						}{
							{"backlog", "待处理", "Backlog", p.TextMuted},
							{"in_progress", "进行中", "Active", p.Accent},
							{"review", "待审查", "Review", p.Warning},
							{"done", "已完成", "Done", p.Success},
						} {
							so := stOpt
							active := s.workbench.editTaskColumn == so.id
							t := so.en
							if zh {
								t = so.zh
							}
							btn := ui.ButtonBase(c.Key("board-insp-col-" + so.id)).Label(t).
								Grow(1).Basis(0).Height(26).Radius(7).Center().Cursor(ui.CursorPointer)
							if !reduceMotion {
								btn.Transition(p.Transition)
							}
							if active {
								btn.Background(so.col.Alpha(0.16)).Border(1, so.col.Alpha(0.50))
							} else {
								btn.Background(p.Surface).Border(1, p.BorderSubtle)
							}
							fg := p.TextMuted
							if active {
								fg = so.col
							}
							btn.Children(func() {
								ui.Text(c, t).FontSize(11).FontWeight(590).TextColor(fg).SingleLine()
							}).OnClick(func() {
								s.workbench.editTaskColumn = so.id
								s.moveBoardTaskColumn(it.ID, so.id)
							})
						}
					})
				})

				// Assigned Agent selector
				ui.Column(c).FillWidth().Gap(5).Children(func() {
					lbl := "Assigned Agent"
					if zh {
						lbl = "执行 Agent"
					}
					ui.Text(c, lbl).FontSize(11).FontWeight(600).TextColor(p.TextSubtle)
					ui.Row(c).FillWidth().Wrap().Gap(5).Children(func() {
						for _, rt := range []string{"claude", "codex", "agy", "pi", "dim"} {
							r := rt
							active := s.workbench.editTaskAgent == r
							pill := ui.ButtonBase(c.Key("board-insp-rt-"+r)).Label(r).
								Height(26).Padding(0, 8).Gap(5).Radius(7).AlignItems(ui.Center).Cursor(ui.CursorPointer)
							if active {
								pill.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.5))
							} else {
								pill.Background(p.Surface).Border(1, p.BorderSubtle)
							}
							pill.Children(func() {
								runtimeLogo(c, cliLogoID(r), 11.5)
								ui.Text(c, dagLeadShortName(r)).FontSize(11).FontWeight(560).TextColor(p.Text).SingleLine()
							}).OnClick(func() { s.workbench.editTaskAgent = r })
						}
					})
				})

				// Workflow template selector + Jump to DAG button
				ui.Column(c).FillWidth().Gap(5).Children(func() {
					ui.Row(c).FillWidth().AlignItems(ui.Center).Children(func() {
						lbl := "Workflow Template"
						if zh {
							lbl = "关联编排模板"
						}
						ui.Text(c, lbl).FontSize(11).FontWeight(600).TextColor(p.TextSubtle).Grow(1)
						if s.workbench.editTaskWorkflow != "" && s.workbench.editTaskWorkflow != "direct_cli" {
							openDAGLbl := "Open in DAG →"
							if zh {
								openDAGLbl = "去 DAG 编辑 →"
							}
							jb := ui.ButtonBase(c.Key("board-insp-open-dag")).Label(openDAGLbl).
								Height(20).Padding(0, 6).Radius(5).Center().Cursor(ui.CursorPointer)
							if jb.Hovered() {
								jb.Background(p.AccentSurface)
							}
							jb.Children(func() {
								ui.Text(c, openDAGLbl).FontSize(10.5).FontWeight(580).TextColor(p.Accent).SingleLine()
							}).OnClick(func() {
								s.workbench.dagTemplate = s.workbench.editTaskWorkflow
								s.workbench.dagSubTab = 0
								s.setWorkbenchMode(workbenchDAG)
								s.loadDAGStudioTemplate(s.workbench.editTaskWorkflow)
							})
						}
					})
					ui.Row(c).FillWidth().Wrap().Gap(5).Children(func() {
						for _, wf := range s.availableBoardWorkflowOptions(s.workbench.editTaskWorkflow, zh) {
							w := wf.ID
							active := s.workbench.editTaskWorkflow == w
							lbl := wf.Name
							pill := ui.ButtonBase(c.Key("board-insp-wf-"+w)).Label(lbl).
								Height(25).Padding(0, 8).Radius(6.5).Center().Cursor(ui.CursorPointer)
							if active {
								pill.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.45))
							} else {
								pill.Background(p.Surface).Border(1, p.BorderSubtle)
							}
							fg := p.TextMuted
							if active {
								fg = p.Accent
							}
							pill.Children(func() {
								ui.Text(c, lbl).FontSize(11).FontWeight(540).TextColor(fg).SingleLine()
							}).OnClick(func() { s.workbench.editTaskWorkflow = w })
						}
					})
				})

				// Description / Acceptance criteria multi-line editor
				ui.Column(c).FillWidth().Gap(4).Children(func() {
					lbl := "Description & Acceptance Criteria"
					if zh {
						lbl = "描述与验收契约"
					}
					ui.Text(c, lbl).FontSize(11).FontWeight(600).TextColor(p.TextSubtle)
					box := ui.Column(c).FillWidth().MinHeight(110).Padding(8, 10)
					styleGlassField(box, p, false)
					box.Children(func() {
						glassTextArea(c.Key("board-insp-desc"), p, &s.workbench.editTaskDesc).Label(lbl).
							FillWidth().MinHeight(94).FontSize(12).LineHeight(1.48).TextColor(p.Text).FocusRing(false)
					})
				})

				// Optional GitHub Issue Link
				if it.IssueURL != "" {
					ghLbl := fmt.Sprintf("GitHub Issue #%d", it.IssueNumber)
					lobeBtn(c, p, "board-insp-gh-url", ghLbl, btnOpts{
						Variant: action.Default,
						Size:    ltheme.Small,
						Icon:    kubai.ExternalLink(),
					}).OnClick(func() { openExternalURL(it.IssueURL) })
				}
			})
		})

		// Inspector Footer
		ui.Row(c).FillWidth().Padding(10, 14).Gap(6).AlignItems(ui.Center).Shrink(0).
			BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle).Children(func() {
			saveLbl := "Save"
			if zh {
				saveLbl = "保存修改"
			}
			lobeBtn(c, p, "board-insp-save", saveLbl, btnOpts{
				Variant:  action.Primary,
				Size:     ltheme.Small,
				Icon:     kubai.Save(),
				Disabled: strings.TrimSpace(s.workbench.editTaskTitle) == "",
			}).OnClick(s.saveSelectedBoardTask)

			if it.TernBlockID != "" {
				cliLbl := "Terminal"
				if zh {
					cliLbl = "打开终端"
				}
				lobeBtn(c, p, "board-insp-open-cli", cliLbl, btnOpts{
					Variant: action.Default,
					Size:    ltheme.Small,
					Icon:    kubai.Terminal(),
				}).OnClick(func() {
					s.workbench.activeBlockID = it.TernBlockID
					s.setWorkbenchMode(workbenchCLI)
				})
			} else {
				runLbl := "Run CLI"
				if zh {
					runLbl = "启动终端"
				}
				lobeBtn(c, p, "board-insp-run-cli", runLbl, btnOpts{
					Variant: action.Default,
					Size:    ltheme.Small,
					Icon:    kubai.Play(),
				}).OnClick(func() {
					s.launchBoardTaskInCLI(it.ID, s.workbench.editTaskAgent)
				})
			}

			ui.Spacer(c)

			delBtn := ui.ButtonBase(c.Key("board-insp-del")).Label("Delete").
				Size(26, 26).Radius(7).Center().Shrink(0).Cursor(ui.CursorPointer).
				Background(p.DangerSurface).Border(1, p.Danger.Alpha(0.32))
			if delBtn.Hovered() {
				delBtn.Background(p.Danger.Alpha(0.24))
			}
			delBtn.Children(func() {
				ui.Icon(c, kubai.Trash2()).FontSize(12.5).TextColor(p.Danger)
			}).OnClick(func() {
				s.deleteBoardTask(it.ID)
			})
		})
	})
}
