package ui

import (
	"context"
	"fmt"
	"path/filepath"
	"strings"
	"time"

	"github.com/egoist/mygo"
	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/display"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"

	"kephal/internal/app"
	"kephal/internal/tern"
	"kephal/internal/ui/kubai"
)

// workbenchMode aliases string so reactive_state.go's *ui.Signal[workbenchMode]
// stays seamlessly compatible with s.workbench.mode constants.
type workbenchMode = string

const (
	workbenchSessions = ""
	workbenchBoard    = "board"
	workbenchCLI      = "cli"
	workbenchDAG      = "dag"
)

type workbenchSignals struct {
	// CLI workspace signals
	composingCLI      *ui.Signal[bool]
	cliComposeGen     *ui.Signal[int]
	cliAgent          *ui.Signal[string]
	cliPromptDraft    *ui.Signal[string]
	cliPromptFocusRev *ui.Signal[uint64]
	cliProjMenuOpen   *ui.Signal[bool]
	cliAgentMenuOpen  *ui.Signal[bool]
	cliHostMenuOpen   *ui.Signal[bool]
	cliShellMenuOpen  *ui.Signal[bool]
	activeBlockID     *ui.Signal[string]
	ternInputDraft    *ui.Signal[string]
	ternLoading       *ui.Signal[bool]
	cliRev            *ui.Signal[uint64]

	// Task Board signals
	boardSubTab         *ui.Signal[int]
	boardSearch         *ui.Signal[string]
	boardAgentFilter    *ui.Signal[string]
	boardSourceFilter   *ui.Signal[string]
	boardIssueSearch    *ui.Signal[string]
	boardProjMenuOpen   *ui.Signal[bool]
	boardSourceMenuOpen *ui.Signal[bool]
	repoSlugDraft       *ui.Signal[string]
	boardSyncingGH      *ui.Signal[bool]
	newTaskOpen         *ui.Signal[bool]
	newTaskTitle        *ui.Signal[string]
	newTaskDesc         *ui.Signal[string]
	newTaskAgent        *ui.Signal[string]
	newTaskWorkflow     *ui.Signal[string]
	newTaskColumn       *ui.Signal[string]
	aiGenOpen           *ui.Signal[bool]
	aiGenRuntime        *ui.Signal[string]
	aiGenPrompt         *ui.Signal[string]
	aiGenBusy           *ui.Signal[bool]
	selectedTaskID      *ui.Signal[string]
	editTaskTitle       *ui.Signal[string]
	editTaskDesc        *ui.Signal[string]
	editTaskAgent       *ui.Signal[string]
	editTaskWorkflow    *ui.Signal[string]
	editTaskColumn      *ui.Signal[string]
	draggingTaskID      *ui.Signal[string]
	dragHoverCol        *ui.Signal[string]
	boardRev            *ui.Signal[uint64]

	// DAG Studio & Node Plugin Studio signals
	dagSubTab             *ui.Signal[int]
	dagTemplate           *ui.Signal[string]
	dagLeadAgent          *ui.Signal[string]
	dagTplMenuOpen        *ui.Signal[bool]
	dagAgentMenuOpen      *ui.Signal[bool]
	dagGoalDraft          *ui.Signal[string]
	dagLaunching          *ui.Signal[bool]
	judgeRunning          *ui.Signal[bool]
	dagAddMenuOpen        *ui.Signal[bool]
	dagInspRunnerMenuOpen *ui.Signal[bool]
	dagCtxMenuOpen        *ui.Signal[bool]
	dagRunsMenuOpen       *ui.Signal[bool]
	dagTrustDialogOpen    *ui.Signal[bool]
	dagDSLMode            *ui.Signal[bool]
	dagHumanNoteDraft     *ui.Signal[string]
	dagInspOutputsDraft   *ui.Signal[string]
	dagInspMaxLoopsDraft  *ui.Signal[string]
	dagInspTimeoutDraft   *ui.Signal[string]
	dagCanvasRev          *ui.Signal[uint64]
	dagRev                *ui.Signal[uint64]
	nsSearch              *ui.Signal[string]
	nsRev                 *ui.Signal[uint64]
}

type workbenchUIState struct {
	rx *workbenchSignals

	mode    string // "", "board", "cli", "dag"
	cliMode bool   // false = GUI 模式 (原生对话栏), true = CLI 模式 (多标签 Tern 终端代替 GUI 栏)

	// Tern / Multi-Host CLI state
	ternStatus        app.TernStatus
	ternLoading       bool
	ternLoaded        bool
	ternFetchedAt     time.Time
	ternStatusGen     uint64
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

func (s *desktop) wbRx() *workbenchSignals {
	w := &s.workbench
	if w.rx != nil {
		return w.rx
	}
	w.rx = &workbenchSignals{
		composingCLI:      ui.NewSignal(w.composingCLI),
		cliComposeGen:     ui.NewSignal(w.cliComposeGen),
		cliAgent:          ui.NewSignal(w.cliAgent),
		cliPromptDraft:    ui.NewSignal(w.cliPromptDraft),
		cliPromptFocusRev: ui.NewSignal[uint64](0),
		cliProjMenuOpen:   ui.NewSignal(w.cliProjMenuOpen),
		cliAgentMenuOpen:  ui.NewSignal(w.cliAgentMenuOpen),
		cliHostMenuOpen:   ui.NewSignal(w.cliHostMenuOpen),
		cliShellMenuOpen:  ui.NewSignal(w.cliShellMenuOpen),
		activeBlockID:     ui.NewSignal(w.activeBlockID),
		ternInputDraft:    ui.NewSignal(w.ternInputDraft),
		ternLoading:       ui.NewSignal(w.ternLoading),
		cliRev:            ui.NewSignal[uint64](0),

		boardSubTab:         ui.NewSignal(w.boardSubTab),
		boardSearch:         ui.NewSignal(w.boardSearch),
		boardAgentFilter:    ui.NewSignal(w.boardAgentFilter),
		boardSourceFilter:   ui.NewSignal(w.boardSourceFilter),
		boardIssueSearch:    ui.NewSignal(w.boardIssueSearch),
		boardProjMenuOpen:   ui.NewSignal(w.boardProjMenuOpen),
		boardSourceMenuOpen: ui.NewSignal(w.boardSourceMenuOpen),
		repoSlugDraft:       ui.NewSignal(w.repoSlugDraft),
		boardSyncingGH:      ui.NewSignal(w.boardSyncingGH),
		newTaskOpen:         ui.NewSignal(w.newTaskOpen),
		newTaskTitle:        ui.NewSignal(w.newTaskTitle),
		newTaskDesc:         ui.NewSignal(w.newTaskDesc),
		newTaskAgent:        ui.NewSignal(w.newTaskAgent),
		newTaskWorkflow:     ui.NewSignal(w.newTaskWorkflow),
		newTaskColumn:       ui.NewSignal(w.newTaskColumn),
		aiGenOpen:           ui.NewSignal(w.aiGenOpen),
		aiGenRuntime:        ui.NewSignal(w.aiGenRuntime),
		aiGenPrompt:         ui.NewSignal(w.aiGenPrompt),
		aiGenBusy:           ui.NewSignal(w.aiGenBusy),
		selectedTaskID:      ui.NewSignal(w.selectedTaskID),
		editTaskTitle:       ui.NewSignal(w.editTaskTitle),
		editTaskDesc:        ui.NewSignal(w.editTaskDesc),
		editTaskAgent:       ui.NewSignal(w.editTaskAgent),
		editTaskWorkflow:    ui.NewSignal(w.editTaskWorkflow),
		editTaskColumn:      ui.NewSignal(w.editTaskColumn),
		draggingTaskID:      ui.NewSignal(w.draggingTaskID),
		dragHoverCol:        ui.NewSignal(w.dragHoverCol),
		boardRev:            ui.NewSignal[uint64](0),

		dagSubTab:             ui.NewSignal(w.dagSubTab),
		dagTemplate:           ui.NewSignal(w.dagTemplate),
		dagLeadAgent:          ui.NewSignal(w.dagLeadAgent),
		dagTplMenuOpen:        ui.NewSignal(w.dagTplMenuOpen),
		dagAgentMenuOpen:      ui.NewSignal(w.dagAgentMenuOpen),
		dagGoalDraft:          ui.NewSignal(w.dagGoalDraft),
		dagLaunching:          ui.NewSignal(w.dagLaunching),
		judgeRunning:          ui.NewSignal(w.judgeRunning),
		dagAddMenuOpen:        ui.NewSignal(w.dag.addMenuOpen),
		dagInspRunnerMenuOpen: ui.NewSignal(w.dag.inspRunnerMenuOpen),
		dagCtxMenuOpen:        ui.NewSignal(w.dag.ctxMenuOpen),
		dagRunsMenuOpen:       ui.NewSignal(w.dag.runsMenuOpen),
		dagTrustDialogOpen:    ui.NewSignal(w.dag.trustDialogPkg != nil),
		dagDSLMode:            ui.NewSignal(w.dag.dslMode),
		dagHumanNoteDraft:     ui.NewSignal(w.dag.humanNoteDraft),
		dagInspOutputsDraft:   ui.NewSignal(w.dag.inspOutputsDraft),
		dagInspMaxLoopsDraft:  ui.NewSignal(w.dag.inspMaxLoopsDraft),
		dagInspTimeoutDraft:   ui.NewSignal(w.dag.inspTimeoutSecDraft),
		dagCanvasRev:          ui.NewSignal[uint64](0),
		dagRev:                ui.NewSignal[uint64](0),
		nsSearch:              ui.NewSignal(w.dag.ns.search),
		nsRev:                 ui.NewSignal[uint64](0),
	}
	return w.rx
}

func (s *desktop) bumpBoard()     { bumpU64(s.wbRx().boardRev); s.bumpWorkbench() }
func (s *desktop) bumpCLI()       { bumpU64(s.wbRx().cliRev); s.bumpWorkbench(); s.bumpCLITerm() }
func (s *desktop) bumpDAG()       { bumpU64(s.wbRx().dagRev); bumpU64(s.wbRx().dagCanvasRev); s.bumpWorkbench() }
func (s *desktop) bumpDAGCanvas() { bumpU64(s.wbRx().dagCanvasRev) }
func (s *desktop) bumpNS()        { bumpU64(s.wbRx().nsRev); bumpU64(s.wbRx().dagRev); s.bumpWorkbench() }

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
	s.setProject(projectID)
	if s.workbench.mode == workbenchBoard {
		s.workbench.selectedTaskID = ""
		s.wbRx().selectedTaskID.Set("")
		s.ensureBoardLoaded(true)
	} else if s.workbench.mode == workbenchCLI && s.prefs.ShowWorkspace {
		s.refreshPanel()
	}
	s.bumpWorkbench()
}

func (s *desktop) setCLIMode(cli bool) {
	s.workbench.cliMode = cli
	s.rxInit().cliMode.Set(cli)
	if cli {
		s.setWorkbenchMode(workbenchCLI)
	} else {
		s.workbench.composingCLI = false
		s.wbRx().composingCLI.Set(false)
		s.setWorkbenchMode(workbenchSessions)
	}
}

func (s *desktop) openNewCLISession() {
	s.setComposingNew(false)
	s.setSettingsOpen(false)
	s.setNarrowSidebarDrawerOpen(false)
	s.workbench.cliMode = true
	s.workbench.mode = workbenchCLI
	s.workbench.composingCLI = true
	s.workbench.cliPromptFocus = true
	if s.workbench.cliAgent == "" {
		s.workbench.cliAgent = "claude"
	}
	if s.project == "" {
		if vis := s.sortedVisibleProjects(); len(vis) > 0 {
			s.setProject(vis[0].ID)
		} else if len(s.snapshot.Projects) > 0 {
			s.setProject(s.snapshot.Projects[0].ID)
		}
	}
	s.workbench.cliComposeGen++

	rx := s.rxInit()
	wrx := s.wbRx()
	rx.cliMode.Set(true)
	rx.workbenchMode.Set(workbenchCLI)
	wrx.composingCLI.Set(true)
	wrx.cliAgent.Set(s.workbench.cliAgent)
	wrx.cliComposeGen.Set(s.workbench.cliComposeGen)
	bumpU64(wrx.cliPromptFocusRev)
	s.bumpCLI()
	s.refreshTernStatusForce(false)
}

func (s *desktop) activeBaseMode() string {
	if s.workbench.cliMode {
		return workbenchCLI
	}
	return workbenchSessions
}

func (s *desktop) setWorkbenchMode(mode string) {
	s.setComposingNew(false)
	s.setSettingsOpen(false)
	s.setNarrowSidebarDrawerOpen(false)
	if mode == workbenchCLI {
		s.workbench.cliMode = true
	} else if mode == workbenchSessions {
		s.workbench.cliMode = false
		s.workbench.composingCLI = false
	}
	changed := s.workbench.mode != mode
	if changed {
		s.workbench.mode = mode
	}

	rx := s.rxInit()
	wrx := s.wbRx()
	rx.cliMode.Set(s.workbench.cliMode)
	rx.workbenchMode.Set(s.workbench.mode)
	wrx.composingCLI.Set(s.workbench.composingCLI)

	switch mode {
	case workbenchBoard:
		s.ensureBoardLoaded(false)
	case workbenchCLI:
		if changed && (s.workbench.composingCLI || len(s.workbench.ternStatus.Tabs) == 0) {
			s.workbench.cliComposeGen++
			wrx.cliComposeGen.Set(s.workbench.cliComposeGen)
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
	s.bumpWorkbench()
	s.bumpCLITerm()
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
				s.bumpBoard()
				return
			}
			if err != nil {
				b.boardRetryAt = time.Now().Add(2 * time.Second)
				s.pushErrorToast(err.Error())
				s.bumpBoard()
				return
			}
			b.boardRetryAt = time.Time{}
			b.boardState, b.boardLoadedProj, b.boardLoaded = out, projID, true
			if b.repoSlugDraft == "" && out.RepoSlug != "" {
				b.repoSlugDraft = out.RepoSlug
				s.wbRx().repoSlugDraft.Set(out.RepoSlug)
			}
			if out.SyncError != "" {
				if out.SyncError != b.lastSyncErrToast {
					b.lastSyncErrToast = out.SyncError
					s.pushWarningToast(out.SyncError)
				}
			} else {
				b.lastSyncErrToast = ""
			}
			s.bumpBoard()
		})
	}()
}

func (s *desktop) syncBoardGitHubIssues() {
	if s.writes == nil || !s.connected || s.workbench.boardSyncingGH {
		return
	}
	projID := s.activeBoardProjectID()
	s.workbench.boardSyncingGH = true
	s.wbRx().boardSyncingGH.Set(true)
	s.bumpBoard()
	var out app.BoardState
	s.call("board.sync_github", app.BoardQueryParams{
		ProjectID:    projID,
		RepoOverride: strings.TrimSpace(s.workbench.repoSlugDraft),
	}, &out, func(err error) {
		s.workbench.boardSyncingGH = false
		s.wbRx().boardSyncingGH.Set(false)
		if err == nil && s.activeBoardProjectID() == projID {
			s.workbench.boardState = out
			s.workbench.boardLoadedProj = projID
			s.workbench.boardLoaded = true
			if out.RepoSlug != "" {
				s.workbench.repoSlugDraft = out.RepoSlug
				s.wbRx().repoSlugDraft.Set(out.RepoSlug)
			}
			if len(out.Issues) > 0 {
				s.workbench.boardSubTab = 1
				s.wbRx().boardSubTab.Set(1)
			}
			if out.SyncError != "" && out.SyncError != s.workbench.lastSyncErrToast {
				s.workbench.lastSyncErrToast = out.SyncError
				s.pushWarningToast(out.SyncError)
			} else if out.SyncError == "" {
				s.workbench.lastSyncErrToast = ""
			}
		}
		s.bumpBoard()
	})
}

func (s *desktop) submitManualBoardTask() {
	wrx := s.wbRx()
	title := strings.TrimSpace(s.workbench.newTaskTitle)
	if title == "" {
		title = strings.TrimSpace(wrx.newTaskTitle.Peek())
	}
	if title == "" || !s.connected {
		return
	}
	agentKind := s.workbench.newTaskAgent
	if agentKind == "" {
		agentKind = "claude"
	}
	wf := s.workbench.newTaskWorkflow
	if wf == "" {
		wf = "pr_merge"
	}
	col := s.workbench.newTaskColumn
	if col == "" {
		col = "backlog"
	}
	desc := strings.TrimSpace(s.workbench.newTaskDesc)
	if desc == "" {
		desc = strings.TrimSpace(wrx.newTaskDesc.Peek())
	}
	projID := s.activeBoardProjectID()
	req := app.BoardCreateParams{
		ProjectID:     projID,
		Title:         title,
		Description:   desc,
		Source:        "manual",
		Column:        col,
		AssignedAgent: agentKind,
		Workflow:      wf,
	}
	s.workbench.newTaskTitle = ""
	s.workbench.newTaskDesc = ""
	s.workbench.newTaskOpen = false
	wrx.newTaskTitle.Set("")
	wrx.newTaskDesc.Set("")
	wrx.newTaskOpen.Set(false)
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
		s.bumpBoard()
		return
	}
	s.bumpBoard()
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
			wrx.newTaskOpen.Set(true)
			wrx.newTaskTitle.Set(req.Title)
			wrx.newTaskDesc.Set(req.Description)
		}
		s.bumpBoard()
	})
}

func (s *desktop) submitAIGenerateTasks() {
	wrx := s.wbRx()
	prompt := strings.TrimSpace(s.workbench.aiGenPrompt)
	if prompt == "" {
		prompt = strings.TrimSpace(wrx.aiGenPrompt.Peek())
	}
	if prompt == "" || !s.connected || s.workbench.aiGenBusy {
		return
	}
	rt := s.workbench.aiGenRuntime
	if rt == "" {
		rt = "claude"
	}
	projID := s.activeBoardProjectID()
	s.workbench.aiGenBusy = true
	wrx.aiGenBusy.Set(true)
	s.bumpBoard()
	var out app.BoardState
	s.call("board.generate", app.BoardGenerateParams{
		ProjectID: projID,
		Runtime:   rt,
		Prompt:    prompt,
	}, &out, func(err error) {
		s.workbench.aiGenBusy = false
		wrx.aiGenBusy.Set(false)
		if err == nil && s.activeBoardProjectID() == projID {
			s.workbench.boardState = out
			s.workbench.aiGenPrompt = ""
			s.workbench.aiGenOpen = false
			s.workbench.boardSubTab = 0
			wrx.aiGenPrompt.Set("")
			wrx.aiGenOpen.Set(false)
			wrx.boardSubTab.Set(0)
		}
		s.bumpBoard()
	})
}

func (s *desktop) moveBoardTaskColumn(itemID, nextCol string) {
	if itemID == "" || nextCol == "" {
		return
	}
	wrx := s.wbRx()
	if s.workbench.selectedTaskID == itemID {
		s.workbench.editTaskColumn = nextCol
		wrx.editTaskColumn.Set(nextCol)
	}
	if s.writes == nil {
		for i := range s.workbench.boardState.Items {
			if s.workbench.boardState.Items[i].ID == itemID {
				s.workbench.boardState.Items[i].Column = nextCol
				s.workbench.boardState.Items[i].UpdatedAt = time.Now().UTC()
				break
			}
		}
		s.bumpBoard()
		return
	}
	var out app.BoardState
	s.callQuiet("board.update", app.BoardUpdateParams{ID: itemID, Column: nextCol}, &out, func(err error) {
		if err == nil {
			s.workbench.boardState = out
		}
		s.bumpBoard()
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
		s.bumpBoard()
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
		s.bumpBoard()
	})
}

func (s *desktop) deleteBoardTask(itemID string) {
	if itemID == "" {
		return
	}
	wrx := s.wbRx()
	if s.workbench.selectedTaskID == itemID {
		s.workbench.selectedTaskID = ""
		s.workbench.editTaskID = ""
		wrx.selectedTaskID.Set("")
	}
	if s.writes == nil {
		kept := make([]app.BoardItem, 0, len(s.workbench.boardState.Items))
		for _, it := range s.workbench.boardState.Items {
			if it.ID != itemID {
				kept = append(kept, it)
			}
		}
		s.workbench.boardState.Items = kept
		s.bumpBoard()
		return
	}
	var out app.BoardState
	s.callQuiet("board.delete", app.BoardDeleteParams{ID: itemID}, &out, func(err error) {
		if err == nil {
			s.workbench.boardState = out
		}
		s.bumpBoard()
	})
}

func (s *desktop) selectBoardTask(it app.BoardItem) {
	wrx := s.wbRx()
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
		s.workbench.editTaskWorkflow = "pr_merge"
	}
	s.workbench.editTaskColumn = it.Column
	if s.workbench.editTaskColumn == "" {
		s.workbench.editTaskColumn = "backlog"
	}
	wrx.selectedTaskID.Set(it.ID)
	wrx.editTaskTitle.Set(s.workbench.editTaskTitle)
	wrx.editTaskDesc.Set(s.workbench.editTaskDesc)
	wrx.editTaskAgent.Set(s.workbench.editTaskAgent)
	wrx.editTaskWorkflow.Set(s.workbench.editTaskWorkflow)
	wrx.editTaskColumn.Set(s.workbench.editTaskColumn)
	s.bumpBoard()
}

func (s *desktop) launchBoardTaskInCLI(itemID, runtimeOverride string) {
	if s.writes == nil || !s.connected {
		s.workbench.composingCLI = false
		s.wbRx().composingCLI.Set(false)
		s.setWorkbenchMode(workbenchCLI)
		return
	}
	var res app.BoardLaunchResult
	s.call("board.launch_tern", app.BoardLaunchParams{
		Colors:  s.prefs.TerminalAppearance.resolve(s.palPeek()).defaultColors(),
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
			s.wbRx().composingCLI.Set(false)
			s.wbRx().activeBlockID.Set(res.Tab.BlockID)
			s.setWorkbenchMode(workbenchCLI)
		}
		s.bumpBoard()
	})
}

// wbLiquidPillBtn renders a reactive Liquid Glass pill button for Task Board toolbars.
func (s *desktop) wbLiquidPillBtn(key string, label func() string, icon *ui.SVG, active func() bool, accent, danger bool) ui.Element {
	hovered := ui.NewSignal(false)
	isActive := func() bool { return active != nil && active() }

	btn := ui.ButtonBase().Key(key).Label(label).Style(
		style.Height(26),
		style.Padding(0, 9),
		style.Gap(5),
		style.Radius(radiusControl),
		style.Align(style.Center),
		style.NoShrink(true),
		style.BorderWidth(1),
		style.Cursor(style.CursorPointer),
		style.Dynamic(func() style.Attr {
			p := s.pal()
			act := isActive()
			hov := hovered.Get()
			bd := floatingDockGlassBorder(p).Alpha(0.7)
			if danger {
				bd = p.Danger.Alpha(0.32)
			} else if act || accent {
				bd = p.Accent.Alpha(0.35)
			} else if hov {
				bd = floatingDockGlassBorder(p)
			}
			return style.Of(
				style.BorderColor(bd),
				p.TransitionAttr,
			)
		}),
	).MaterialFunc(func() ui.Material {
		p := s.pal()
		act := isActive()
		hov := hovered.Get()
		bypass := s.themeWaveActive()
		if danger {
			return liquidPillMaterial(p, p.Danger.Alpha(0.14), p.SurfaceRaised, true, bypass)
		}
		if act || accent {
			return liquidPillMaterial(p, p.Accent.Alpha(0.14), p.SurfaceRaised, true, bypass)
		}
		if hov {
			return liquidPillMaterial(p, floatingDockGlassTint(p, false), p.SurfaceRaised, true, bypass)
		}
		return liquidPillMaterial(p, floatingDockGlassTint(p, false), p.Surface, true, bypass)
	})
	btn.OnHover(func(in bool) { hovered.Set(in) })
	btn.Children(func() {
		if icon != nil {
			ui.Icon(icon).Style(
				style.FontSize(12),
				style.NoShrink(true),
				style.TextColor(func() style.Color {
					p := s.pal()
					switch {
					case danger:
						return p.Danger
					case isActive() || accent:
						return p.Accent
					case hovered.Get():
						return p.Text
					default:
						return p.IconMuted
					}
				}),
			)
		}
		ui.Text(label).Style(
			style.FontSize(11.5),
			style.FontWeight(530),
			style.SingleLine(true),
			style.TextColor(func() style.Color {
				p := s.pal()
				switch {
				case danger:
					return p.Danger
				case isActive() || accent:
					return p.Accent
				case hovered.Get():
					return p.Text
				default:
					return p.TextMuted
				}
			}),
		)
	})
	return btn
}

// sidebarModeNav renders the spacious full-width independent rows for [任务看板] and [DAG 编排]
// in the Left Sidebar (the [GUI | CLI] mode switch lives solely in the top command bar).
func (s *desktop) sidebarModeNav() {
	rx := s.rxInit()
	wrx := s.wbRx()

	// Classic Codex App top nav list: calm, flat, full-width borderless macOS rows
	// (34px height, 13.5px legible text, 15.5px line icons, zero heavy outer boxes).
	ui.Column().Key("wb-sidebar-mode-nav").Style(
		style.Width(style.Fill),
		style.Padding(0, 10, 8, 10),
		style.Gap(2),
		style.NoShrink(true),
	).Children(func() {
		type pageItem struct {
			mode string
			key  string
			zh   string
			en   string
			icon *ui.SVG
		}
		pages := []pageItem{
			{workbenchBoard, "wb-nav-board", "任务看板", "Task Board", kubai.Layers()},
			{workbenchDAG, "wb-nav-dag", "DAG 编排", "DAG Studio", kubai.GitFork()},
		}
		for _, item := range pages {
			it := item
			lbl := s.trPairSig(it.en, it.zh)
			hovered := ui.NewSignal(false)

			badgeState := func() (count int, accent, warn bool) {
				_ = rx.workbenchRev.Get()
				if it.mode == workbenchBoard {
					_ = wrx.boardRev.Get()
					for _, b := range s.workbench.boardState.Items {
						if b.Column != "done" {
							count++
						}
					}
					return count, false, false
				}
				_ = wrx.dagRev.Get()
				activeCount := 0
				waitingHuman := false
				for _, r := range s.workbench.dag.runs {
					st := tern.DAGRunExecState(strings.TrimSpace(r.State))
					if st == tern.RunRunning || st == tern.RunWaitingHuman {
						activeCount++
						if st == tern.RunWaitingHuman {
							waitingHuman = true
						}
					}
				}
				count = len(s.workbench.dag.runs)
				if activeCount > 0 {
					count = activeCount
				}
				return count, activeCount > 0 && !waitingHuman, waitingHuman
			}

			btn := ui.ButtonBase().Key(it.key).Label(lbl).Style(
				style.Width(style.Fill),
				style.Height(34),
				style.Padding(0, 10),
				style.Gap(10),
				style.Radius(8.5),
				style.Align(style.Center),
				style.Justify(style.Start),
				style.Cursor(style.CursorPointer),
				style.BorderWidth(1),
				style.BorderColor(style.Transparent),
				style.Dynamic(func() style.Attr {
					p := s.pal()
					bg := style.Transparent
					if hovered.Get() {
						bg = p.SidebarRowHover
					}
					if s.reduceMotion() {
						return style.Background(bg)
					}
					return style.Of(style.Background(bg), p.TransitionAttr)
				}),
			)
			btn.OnHover(func(in bool) { hovered.Set(in) })
			btn.Children(func() {
				ui.Icon(it.icon).Style(
					style.FontSize(15.5),
					style.NoShrink(true),
					style.TextColor(func() style.Color {
						p := s.pal()
						if hovered.Get() {
							return p.Text
						}
						return p.IconMuted
					}),
				)
				ui.Text(lbl).Style(
					style.FontSize(13.5),
					style.FontWeight(500),
					style.SingleLine(true),
					style.Ellipsis("…"),
					style.Grow(1),
					style.MinWidth(0),
					style.TextColor(func() style.Color {
						p := s.pal()
						if hovered.Get() {
							return p.Text
						}
						return p.Text.Alpha(0.88)
					}),
				)
				ui.Show(func() bool {
					cnt, _, _ := badgeState()
					return cnt > 0
				}, func() {
					ui.Row().Style(
						style.Height(18),
						style.MinWidth(18),
						style.Padding(0, 6),
						style.Radius(9),
						style.Align(style.Center),
						style.Justify(style.Center),
						style.NoShrink(true),
						style.Background(func() style.Color {
							p := s.pal()
							_, acc, wrn := badgeState()
							if wrn {
								return p.Warning.Alpha(0.18)
							}
							if acc {
								return p.Accent.Alpha(0.18)
							}
							if p.Dark {
								return style.RGBA(255, 255, 255, 0.08)
							}
							return style.RGBA(255, 255, 255, 0.50)
						}),
					).Children(func() {
						ui.Text(func() string {
							cnt, _, _ := badgeState()
							return fmt.Sprint(cnt)
						}).Key(it.key+"-cnt").Style(
							style.FontFeatures("tnum"),
							style.FontSize(11),
							style.FontWeight(600),
							style.SingleLine(true),
							style.TextColor(func() style.Color {
								p := s.pal()
								_, acc, wrn := badgeState()
								if wrn {
									return p.Warning
								}
								if acc {
									return p.Accent
								}
								return p.TextSubtle
							}),
						)
					})
				})
			}).OnClick(func() {
				active := s.workbench.mode == it.mode && !s.composingNew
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
func (s *desktop) sidebarNewCLIButton() {
	rx := s.rxInit()
	lbl := s.trPairSig("New Terminal", "新建终端")
	newDisabled := func() bool { return !rx.connected.Get() }
	hovered := ui.NewSignal(false)

	trigger := ui.ButtonBase().Key("sb-new-cli-agent-trigger").Label(lbl).Disabled(newDisabled).Style(
		style.Grow(1),
		style.MinWidth(0),
		style.Height(34),
		style.Padding(0, 10),
		style.Gap(10),
		style.Radius(8.5),
		style.Align(style.Center),
		style.Justify(style.Start),
		style.BorderWidth(1),
		style.BorderColor(style.Transparent),
		style.Dynamic(func() style.Attr {
			p := s.pal()
			if newDisabled() {
				return style.Of(
					style.Opacity(0.45),
					style.Cursor(style.CursorNotAllowed),
					style.Background(style.Transparent),
					p.TransitionAttr,
				)
			}
			bg := style.Transparent
			if hovered.Get() {
				bg = p.SidebarRowHover
			}
			return style.Of(
				style.Cursor(style.CursorPointer),
				style.Background(bg),
				p.TransitionAttr,
			)
		}),
	)
	trigger.OnHover(func(in bool) { hovered.Set(in) })
	trigger.Children(func() {
		ui.Icon(kubai.SquarePen()).Style(
			style.FontSize(15.5),
			style.NoShrink(true),
			style.TextColor(func() style.Color {
				p := s.pal()
				if !newDisabled() && hovered.Get() {
					return p.Text
				}
				return p.IconMuted
			}),
		)
		ui.Text(lbl).Style(
			style.FontSize(13.5),
			style.FontWeight(520),
			style.SingleLine(true),
			style.Ellipsis("…"),
			style.MinWidth(0),
			style.Grow(1),
			style.TextColor(func() style.Color {
				p := s.pal()
				if !newDisabled() && hovered.Get() {
					return p.Text
				}
				return p.Text.Alpha(0.90)
			}),
		)
		ui.Text(shortcut("N")).Style(
			style.FontSize(10.5),
			style.FontWeight(500),
			style.SingleLine(true),
			style.NoShrink(true),
			style.Dynamic(func() style.Attr {
				p := s.pal()
				return style.Of(
					style.Font(p.CodeFont),
					style.TextColor(p.TextSubtle.Alpha(0.68)),
				)
			}),
		)
	}).OnClick(s.openNewCLISession)
	overlay.Tooltip(trigger, lbl, overlay.TooltipProps{Hotkey: "mod+n"})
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
func (s *desktop) sidebarCLIWorkspaceBody() {
	rx := s.rxInit()
	wrx := s.wbRx()
	if !s.workbench.ternLoaded && !s.workbench.ternLoading {
		ui.Current().Post(func() { s.refreshTernStatusForce(false) })
	}

	tabsFn := func() []app.TernTab {
		_ = rx.workbenchRev.Get()
		_ = rx.cliTermRev.Get()
		_ = wrx.cliRev.Get()
		return s.workbench.ternStatus.Tabs
	}

	ui.Row().Key("sb-cli-hdr").Style(
		style.Width(style.Fill),
		style.Padding(10, 12, 6, 14),
		style.Gap(6),
		style.Align(style.Center),
		style.NoShrink(true),
	).Children(func() {
		ui.Show(func() bool { return len(tabsFn()) > 0 }, func() {
			ui.Box().Style(
				style.Width(6),
				style.Height(6),
				style.Radius(3),
				style.NoShrink(true),
				style.Background(func() style.Color {
					p := s.pal()
					if p.Mono {
						return p.Text.Alpha(0.75)
					}
					if p.Nebula {
						return p.Primary
					}
					return p.RunAccent
				}),
			)
		})
		ui.Text(func() string {
			_ = rx.language.Get()
			tabs := tabsFn()
			lbl := "Terminals"
			if s.isZH() {
				lbl = "终端会话"
			}
			return fmt.Sprintf("%s · %d", lbl, len(tabs))
		}).Key("sb-cli-count").Style(
			style.FontSize(11.5),
			style.FontFeatures("tnum"),
			style.Grow(1),
			style.SingleLine(true),
			style.Dynamic(func() style.Attr {
				p := s.pal()
				if len(tabsFn()) > 0 {
					return style.Of(
						style.FontWeight(580),
						style.TextColor(p.Text),
					)
				}
				return style.Of(
					style.FontWeight(540),
					style.TextColor(p.TextSubtle.Alpha(0.84)),
				)
			}),
		)

		ui.Row().Style(style.Gap(2), style.Align(style.Center), style.NoShrink(true)).Children(func() {
			shellTip := s.trPairSig("Quick local shell", "快速打开本地 Shell")
			shellHov := ui.NewSignal(false)
			shellDis := func() bool { return !rx.connected.Get() }
			shellBtn := ui.ButtonBase().Key("sb-cli-quick-shell").Label(shellTip).Disabled(shellDis).Style(
				style.Width(26),
				style.Height(26),
				style.Radius(7),
				style.Align(style.Center),
				style.Justify(style.Center),
				style.BorderWidth(1),
				style.BorderColor(style.Transparent),
				style.Dynamic(func() style.Attr {
					p := s.pal()
					if shellDis() {
						return style.Of(style.Opacity(0.45), style.Cursor(style.CursorNotAllowed), style.Background(style.Transparent), p.TransitionAttr)
					}
					bg := style.Transparent
					if shellHov.Get() {
						bg = p.SidebarRowHover
					}
					return style.Of(style.Cursor(style.CursorPointer), style.Background(bg), p.TransitionAttr)
				}),
			)
			shellBtn.OnHover(func(in bool) { shellHov.Set(in) })
			shellBtn.Children(func() {
				ui.Icon(kubai.Terminal()).Style(
					style.FontSize(13.5),
					style.TextColor(func() style.Color {
						p := s.pal()
						if shellHov.Get() && !shellDis() {
							return p.Text
						}
						return p.IconMuted
					}),
				)
			}).OnClick(func() {
				s.spawnTernAgentTab("shell", "", "")
			})
			overlay.Tooltip(shellBtn, shellTip, overlay.TooltipProps{})

			cfgTip := s.trPairSig("CLI Terminal & Shell settings", "终端与 Shell 设置")
			cfgHov := ui.NewSignal(false)
			cfgBtn := ui.ButtonBase().Key("sb-cli-settings").Label(cfgTip).Style(
				style.Width(26),
				style.Height(26),
				style.Radius(7),
				style.Align(style.Center),
				style.Justify(style.Center),
				style.Cursor(style.CursorPointer),
				style.BorderWidth(1),
				style.BorderColor(style.Transparent),
				style.Dynamic(func() style.Attr {
					p := s.pal()
					bg := style.Transparent
					if cfgHov.Get() {
						bg = p.SidebarRowHover
					}
					return style.Of(style.Background(bg), p.TransitionAttr)
				}),
			)
			cfgBtn.OnHover(func(in bool) { cfgHov.Set(in) })
			cfgBtn.Children(func() {
				ui.Icon(kubai.SlidersHorizontal()).Style(
					style.FontSize(13.5),
					style.TextColor(func() style.Color {
						p := s.pal()
						if cfgHov.Get() {
							return p.Text
						}
						return p.IconMuted
					}),
				)
			}).OnClick(func() {
				s.openSettings(9, "")
			})
			overlay.Tooltip(cfgBtn, cfgTip, overlay.TooltipProps{})

			refTip := s.trPairSig("Refresh", "刷新终端列表")
			refHov := ui.NewSignal(false)
			refBtn := ui.ButtonBase().Key("sb-cli-refresh").Label(refTip).Style(
				style.Width(26),
				style.Height(26),
				style.Radius(7),
				style.Align(style.Center),
				style.Justify(style.Center),
				style.Cursor(style.CursorPointer),
				style.BorderWidth(1),
				style.BorderColor(style.Transparent),
				style.Dynamic(func() style.Attr {
					p := s.pal()
					bg := style.Transparent
					if refHov.Get() {
						bg = p.SidebarRowHover
					}
					return style.Of(style.Background(bg), p.TransitionAttr)
				}),
			)
			refBtn.OnHover(func(in bool) { refHov.Set(in) })
			refBtn.Children(func() {
				refFg := func() style.Color {
					p := s.pal()
					if refHov.Get() {
						return p.Text
					}
					return p.IconMuted
				}
				ui.Show(wrx.ternLoading.Get, func() {
					paintSpinningIcon("sb-cli-ref-spin", kubai.RefreshCw(), 13.5, 13.5, refFg, 850*time.Millisecond, s.reduceMotion)
				}, func() {
					ui.Icon(kubai.RefreshCw()).Style(style.FontSize(13.5), style.TextColor(refFg))
				})
			}).OnClick(s.refreshTernStatus)
			overlay.Tooltip(refBtn, refTip, overlay.TooltipProps{})
		})
	})

	ui.ScrollView().Key("sb-cli-tabs-scroll").Style(
		style.Grow(1),
		style.MinHeight(0),
		style.Width(style.Fill),
		style.Padding(0, 4, 0, 0),
	).ScrollbarInsets(style.Pad(4, 0, 6, 0)).Children(func() {
		listCol := ui.Column().Key("sb-cli-tabs-list").Style(
			style.Width(style.Fill),
			style.Padding(2, 8, 12, 8),
			style.Gap(2),
		)
		glideActive := ui.NewSignal(false)
		tabEls := make(map[string]ui.Element)
		s.attachCLISidebarSelectionGlide(
			listCol,
			tabsFn,
			func(id string) (ui.Element, bool) {
				el, ok := tabEls[id]
				return el, ok
			},
			s.reduceMotion,
			glideActive,
		)

		listCol.Children(func() {
			ui.Show(func() bool { return len(tabsFn()) == 0 }, func() {
				emptyTitle := s.trPairSig("No running terminals", "暂无运行中的终端")
				quickLbl := s.trPairSig("Open local shell", "打开本地 Shell")
				qHov := ui.NewSignal(false)
				qDis := func() bool { return !rx.connected.Get() }
				ui.Column().Key("sb-cli-empty").Style(
					style.Width(style.Fill),
					style.Padding(14, 6, 6, 6),
					style.Gap(8),
					style.Align(style.Start),
					style.Dynamic(func() style.Attr { return sidebarRowTransition(s.pal(), s.reduceMotion()) }),
				).Children(func() {
					ui.Text(emptyTitle).Style(
						style.FontSize(11.5),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
						style.Padding(0, 4),
					)
					quickBtn := ui.ButtonBase().Key("sb-cli-empty-shell").Label(quickLbl).Disabled(qDis).Style(
						style.Width(style.Fill),
						style.Height(28),
						style.Padding(0, 8),
						style.Gap(7),
						style.Radius(8),
						style.Align(style.Center),
						style.Justify(style.Start),
						style.Dynamic(func() style.Attr {
							p := s.pal()
							tr := sidebarRowTransition(p, s.reduceMotion())
							if qDis() {
								return style.Of(style.Opacity(0.45), style.Cursor(style.CursorNotAllowed), style.Background(style.Transparent), tr)
							}
							bg := style.Transparent
							if qHov.Get() {
								bg = p.SidebarRowHover
							}
							return style.Of(style.Cursor(style.CursorPointer), style.Background(bg), tr)
						}),
					)
					quickBtn.OnHover(func(in bool) { qHov.Set(in) })
					quickBtn.Children(func() {
						ui.Icon(kubai.Terminal()).Style(
							style.FontSize(12.5),
							style.NoShrink(true),
							style.TextColor(func() style.Color {
								p := s.pal()
								if qHov.Get() && !qDis() {
									return p.Accent
								}
								return p.IconMuted
							}),
						)
						ui.Text(quickLbl).Style(
							style.FontSize(12),
							style.FontWeight(500),
							style.SingleLine(true),
							style.Grow(1),
							style.MinWidth(0),
							style.TextColor(func() style.Color {
								p := s.pal()
								if qHov.Get() && !qDis() {
									return p.Text
								}
								return p.TextMuted
							}),
						)
					}).OnClick(func() {
						s.spawnTernAgentTab("shell", "", "")
					})
				})
			}, func() {
				ui.For(tabsFn, func(tb app.TernTab) string { return tb.BlockID }, func(tb app.TernTab) {
					rowHov := ui.NewSignal(false)
					tabTitleFn := func() string {
						_ = rx.workbenchRev.Get()
						_ = rx.cliTermRev.Get()
						_ = wrx.cliRev.Get()
						return s.cliTabDisplayTitle(tb)
					}
					selectedFn := func() bool {
						return wrx.activeBlockID.Get() == tb.BlockID &&
							rx.workbenchMode.Get() == workbenchCLI &&
							!wrx.composingCLI.Get()
					}
					actionClicked := false

					mainBtn := ui.ButtonBase().Key("sb-tern-sel-"+tb.BlockID).Label(tabTitleFn).Style(
						style.Width(style.Fill),
						style.Padding(7, 8, 7, 11),
						style.Gap(8),
						style.Radius(radiusControl),
						style.Align(style.Center),
						style.BorderWidth(1),
						style.Cursor(style.CursorPointer),
						style.Dynamic(func() style.Attr {
							p := s.pal()
							tr := sidebarRowTransition(p, s.reduceMotion())
							sel := selectedFn()
							switch {
							case sel && glideActive.Get():
								return style.Of(style.Background(style.Transparent), style.BorderColor(style.Transparent), tr)
							case sel:
								return style.Of(style.Background(p.SidebarRowSelected), style.BorderColor(p.AccentFill.Alpha(0.32)), tr)
							case rowHov.Get():
								return style.Of(style.Background(p.SidebarRowHover), style.BorderColor(style.Transparent), tr)
							default:
								return style.Of(style.Background(style.Transparent), style.BorderColor(style.Transparent), tr)
							}
						}),
					)
					tabEls[tb.BlockID] = mainBtn
					ui.OnCleanup(func() {
						if tabEls[tb.BlockID] == mainBtn {
							delete(tabEls, tb.BlockID)
						}
					})
					mainBtn.OnHover(func(in bool) { rowHov.Set(in) })
					mainBtn.Draw(func(_ *ui.Painter, r ui.Rect) {
						if s.workbench.cliTabRects == nil {
							s.workbench.cliTabRects = make(map[string]ui.Rect)
						}
						s.workbench.cliTabRects[tb.BlockID] = r
					})

					mainBtn.Children(func() {
						ui.Box().Style(
							style.Width(6),
							style.Height(6),
							style.Radius(3),
							style.NoShrink(true),
							style.Background(func() style.Color {
								_ = rx.workbenchRev.Get()
								_ = rx.cliTermRev.Get()
								p := s.pal()
								if tabStatus, _ := s.cliTabProgramStatus(tb); tabStatus != nil {
									return resolveProgramStatusVisual(p, *tabStatus).dot
								}
								if tb.Live {
									return p.Success
								}
								return p.TextSubtle.Alpha(0.55)
							}),
						)
						if tb.AgentKind != "shell" {
							runtimeLogo(cliLogoID(tb.AgentKind), 13.5)
						} else {
							ui.Icon(kubai.Terminal()).Style(
								style.FontSize(13.5),
								style.NoShrink(true),
								style.TextColor(func() style.Color {
									p := s.pal()
									if selectedFn() {
										return p.Text
									}
									return p.IconMuted
								}),
							)
						}
						ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(1.5)).Children(func() {
							ui.Text(tabTitleFn).Style(
								style.FontSize(12.5),
								style.SingleLine(true),
								style.Ellipsis("…"),
								style.Dynamic(func() style.Attr {
									p := s.pal()
									wt := style.Weight(520)
									if selectedFn() {
										wt = 600
									}
									return style.Of(style.FontWeight(wt), style.TextColor(p.Text))
								}),
							)
							ui.Dynamic(func() {
								_ = rx.workbenchRev.Get()
								_ = rx.cliTermRev.Get()
								_ = rx.language.Get()
								zh := s.isZH()
								if tabStatus, _ := s.cliTabProgramStatus(tb); tabStatus != nil {
									stVal := *tabStatus
									ui.Text(programStatusHeadline(stVal, zh)).Style(
										style.FontSize(10.5),
										style.FontWeight(560),
										style.FontFeatures("tnum"),
										style.SingleLine(true),
										style.Ellipsis("…"),
										style.TextColor(func() style.Color {
											return resolveProgramStatusVisual(s.pal(), stVal).fg
										}),
									)
									return
								}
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
									ui.Text(strings.Join(parts, " · ")).Style(
										style.FontSize(10),
										style.SingleLine(true),
										style.Ellipsis("…"),
										style.Dynamic(func() style.Attr {
											p := s.pal()
											return style.Of(style.Font(p.CodeFont), style.TextColor(p.TextSubtle))
										}),
									)
								}
							})
						})

						ui.Show(func() bool { return rowHov.Get() || selectedFn() }, func() {
							clsTip := s.trPairSig("Close terminal", "关闭终端")
							clsHov := ui.NewSignal(false)
							clsBtn := ui.ButtonBase().Key("sb-tern-close-"+tb.BlockID).Label(clsTip).Style(
								style.Width(20),
								style.Height(20),
								style.Radius(6),
								style.Align(style.Center),
								style.Justify(style.Center),
								style.NoShrink(true),
								style.Cursor(style.CursorPointer),
								style.Background(func() style.Color {
									if clsHov.Get() {
										return s.pal().DangerSurface
									}
									return style.Transparent
								}),
							)
							clsBtn.OnHover(func(in bool) { clsHov.Set(in) })
							clsBtn.Children(func() {
								ui.Icon(kubai.X()).Style(
									style.FontSize(11.5),
									style.TextColor(func() style.Color {
										p := s.pal()
										if clsHov.Get() {
											return p.Danger
										}
										return p.TextSubtle
									}),
								)
							}).OnClick(func() {
								actionClicked = true
								ui.Current().Post(func() { actionClicked = false })
								s.closeTernTab(tb.BlockID)
							})
						})
					}).OnClick(func() {
						if actionClicked {
							actionClicked = false
							return
						}
						s.workbench.composingCLI = false
						wrx.composingCLI.Set(false)
						s.setCLIMode(true)
						s.selectTernTab(tb)
					})
					s.ternTabContextMenu(mainBtn, tb)
				})
			})
			s.renderCLISidebarDAGRunsSection()
		})
	})
}

func (s *desktop) renderCLISidebarDAGRunsSection() {
	rx := s.rxInit()
	wrx := s.wbRx()
	ui.Dynamic(func() {
		_ = rx.workbenchRev.Get()
		_ = wrx.dagRev.Get()
		_ = rx.language.Get()
		runs := s.workbench.dag.runs
		if len(runs) == 0 {
			return
		}
		zh := s.isZH()
		hdr := "DAG Runs"
		if zh {
			hdr = "DAG 编排运行"
		}
		ui.Row().Key("sb-cli-dag-hdr").Style(
			style.Width(style.Fill),
			style.Padding(10, 8, 4, 8),
			style.Align(style.Center),
			style.Gap(6),
		).Children(func() {
			ui.Icon(kubai.GitBranch()).Style(
				style.FontSize(11),
				style.NoShrink(true),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted })),
			)
			ui.Textf("%s · %d", hdr, len(runs)).Style(
				style.FontSize(10.5),
				style.FontWeight(600),
				style.SingleLine(true),
				style.Grow(1),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
			)
		})
		limit := min(len(runs), 5)
		for i := 0; i < limit; i++ {
			r := runs[i]
			title := firstNonEmptyUI(r.WorkflowName, r.WorkflowID, r.ID)
			actionClicked := false
			hov := ui.NewSignal(false)

			rowBtn := ui.ButtonBase().Key("sb-cli-dag-run-"+r.ID).Label(title).Style(
				style.Width(style.Fill),
				style.Padding(6, 8, 6, 10),
				style.Gap(7),
				style.Radius(radiusControl),
				style.Align(style.Center),
				style.BorderWidth(1),
				style.BorderColor(style.Transparent),
				style.Cursor(style.CursorPointer),
				style.Dynamic(func() style.Attr {
					p := s.pal()
					bg := style.Transparent
					if hov.Get() {
						bg = p.SidebarRowHover
					}
					return style.Of(style.Background(bg), sidebarRowTransition(p, s.reduceMotion()))
				}),
			)
			rowBtn.OnHover(func(in bool) { hov.Set(in) })
			rowBtn.Children(func() {
				ui.Box().Style(
					style.Width(6),
					style.Height(6),
					style.Radius(3),
					style.NoShrink(true),
					style.Background(func() style.Color { return dagRunStateColor(r.State, s.pal()) }),
				)
				ui.Icon(kubai.Terminal()).Style(
					style.FontSize(12),
					style.NoShrink(true),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted })),
				)
				ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(1)).Children(func() {
					ui.Text(title).Style(
						style.FontSize(12),
						style.FontWeight(540),
						style.SingleLine(true),
						style.Ellipsis("…"),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
					)
					ui.Textf("%s · %s", r.ID, r.State).Style(
						style.FontSize(9.5),
						style.SingleLine(true),
						style.Ellipsis("…"),
						style.Dynamic(func() style.Attr {
							p := s.pal()
							return style.Of(style.Font(p.CodeFont), style.TextColor(p.TextSubtle))
						}),
					)
				})
				ui.Show(hov.Get, func() {
					dagTip := s.trPairSig("Open in DAG", "查看 DAG 画布")
					dagHov := ui.NewSignal(false)
					dagBtn := ui.ButtonBase().Key("sb-cli-dag-open-"+r.ID).Label(dagTip).Style(
						style.Width(20),
						style.Height(20),
						style.Radius(6),
						style.Align(style.Center),
						style.Justify(style.Center),
						style.NoShrink(true),
						style.Cursor(style.CursorPointer),
						style.Background(func() style.Color {
							if dagHov.Get() {
								return s.pal().AccentSurface
							}
							return style.Transparent
						}),
					)
					dagBtn.OnHover(func(in bool) { dagHov.Set(in) })
					dagBtn.Children(func() {
						ui.Icon(kubai.GitBranch()).Style(
							style.FontSize(11),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
						)
					}).OnClick(func() {
						actionClicked = true
						ui.Current().Post(func() { actionClicked = false })
						s.workbench.dag.activeRunID = r.ID
						s.loadDAGRunSnapshot(r.ID, true)
						s.setWorkbenchMode(workbenchDAG)
					})
				})
			}).OnClick(func() {
				if actionClicked {
					actionClicked = false
					return
				}
				s.openDAGNodeInTerminal(r.ID, "", 0, "logs")
			})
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

func (s *desktop) taskBoardStage() {
	rx := s.rxInit()
	wrx := s.wbRx()
	if s.workbench.newTaskAgent == "" {
		s.workbench.newTaskAgent = "claude"
	}
	if s.workbench.newTaskWorkflow == "" {
		s.workbench.newTaskWorkflow = "pr_merge"
	}
	if s.workbench.newTaskColumn == "" {
		s.workbench.newTaskColumn = "backlog"
	}
	if s.workbench.aiGenRuntime == "" {
		s.workbench.aiGenRuntime = "claude"
	}
	type boardLoadKey struct {
		project   string
		connected bool
	}
	ui.Watch(func() boardLoadKey {
		_ = rx.project.Get()
		_ = rx.projects.Get()
		_ = rx.filterProject.Get()
		return boardLoadKey{project: s.activeBoardProjectID(), connected: rx.connected.Get()}
	}, func(key, _ boardLoadKey) {
		if key.connected {
			s.ensureBoardLoaded(false)
		}
	})

	ui.Watch(wrx.boardProjMenuOpen.Get, func(cur, _ bool) {
		s.workbench.boardProjMenuOpen = cur
	})
	ui.Watch(wrx.boardSourceMenuOpen.Get, func(cur, _ bool) {
		s.workbench.boardSourceMenuOpen = cur
	})

	boardRoot := ui.Column().Key("wb-task-board-stage").Style(
		style.Width(style.Fill),
		style.Height(style.Fill),
		style.MinWidth(0),
		style.MinHeight(0),
	)
	boardRoot.Children(func() {
		// ── Tier 1: Calm Atelier Top Header (48px) ──
		ui.Row().Key("board-top-header").Style(
			style.Width(style.Fill),
			style.Height(48),
			style.Padding(0, 16),
			style.Gap(10),
			style.Align(style.Center),
			style.NoShrink(true),
			style.BorderWidth(0, 0, 1, 0),
			style.Dynamic(func() style.Attr {
				p := s.pal()
				return style.Of(
					style.Background(p.Toolbar),
					style.BorderColor(p.BorderSubtle),
				)
			}),
		).Children(func() {
			s.workbenchBackButton("board-exit-back")
			ui.Box().Style(
				style.Width(1),
				style.Height(16),
				style.NoShrink(true),
				style.Background(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
			)
			ui.Box().Style(
				style.Width(24),
				style.Height(24),
				style.Radius(7),
				style.Align(style.Center),
				style.Justify(style.Center),
				style.NoShrink(true),
				style.BorderWidth(1),
				style.Dynamic(func() style.Attr {
					p := s.pal()
					return style.Of(
						style.Background(p.AccentSurface),
						style.BorderColor(p.Accent.Alpha(0.28)),
					)
				}),
			).Children(func() {
				ui.Icon(kubai.FolderKanban()).Style(
					style.FontSize(13.5),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
				)
			})
			ui.Text(s.trPairSig("Task Board", "任务看板")).Style(
				style.FontSize(14),
				style.FontWeight(650),
				style.LetterSpacing(-0.15),
				style.SingleLine(true),
				style.NoShrink(true),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
			)

			// Interactive Project Switcher Pill
			ui.Dynamic(func() {
				_ = rx.project.Get()
				_ = rx.projects.Get()
				_ = rx.filterProject.Get()
				projID := s.activeBoardProjectID()
				proj := s.projectForReactive(projID)
				if proj.Name == "" {
					return
				}
				projHov := ui.NewSignal(false)
				projBtn := ui.ButtonBase().Key("board-proj-switch").Label(proj.Name).Style(
					style.Height(26),
					style.Padding(0, 8, 0, 6),
					style.Gap(5),
					style.Radius(7.5),
					style.Align(style.Center),
					style.NoShrink(true),
					style.BorderWidth(1),
					style.Cursor(style.CursorPointer),
					style.Dynamic(func() style.Attr {
						p := s.pal()
						bg := p.Surface
						bd := p.BorderSubtle
						if projHov.Get() || wrx.boardProjMenuOpen.Get() {
							bg = p.SurfaceHover
							bd = p.BorderStrong
						}
						if s.reduceMotion() {
							return style.Of(style.Background(bg), style.BorderColor(bd))
						}
						return style.Of(style.Background(bg), style.BorderColor(bd), p.TransitionAttr)
					}),
				)
				projBtn.OnHover(func(in bool) { projHov.Set(in) })
				projBtn.Children(func() {
					projectBadge(proj, func() bool { return s.pal().Dark }, 15)
					ui.Text(proj.Name).Style(
						style.FontSize(11.5),
						style.FontWeight(560),
						style.SingleLine(true),
						style.Ellipsis("…"),
						style.MaxWidth(130),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
					)
					ui.Icon(kubai.ChevronDown()).Style(
						style.FontSize(11),
						style.NoShrink(true),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
					)
				})
				liquidPopover("board-proj-switch-pop", projBtn, wrx.boardProjMenuOpen, overlay.Bottom, s.pal, s.themeWaveActive, func() {
					ui.Column().Style(style.Width(268), style.Gap(2)).Children(func() {
						ui.Text(s.trSig("Projects")).Style(
							style.FontSize(11),
							style.FontWeight(600),
							style.Padding(2, 8, 4, 8),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
						)
						ui.ScrollView().Key("board-proj-pop-scroll").Style(
							style.MaxHeight(220),
							style.Width(style.Fill),
							style.Padding(0, scrollbarCompactGutter, 0, 0),
						).Children(func() {
							ui.Column().Style(style.Width(style.Fill), style.Gap(2)).Children(func() {
								ui.Dynamic(func() {
									_ = rx.projects.Get()
									curID := s.activeBoardProjectID()
									for _, pr := range s.sortedVisibleProjects() {
										item := pr
										sel := item.ID == curID
										rHov := ui.NewSignal(false)
										row := ui.ButtonBase().Key("board-proj-opt-"+item.ID).Label(item.Name).Style(
											style.Width(style.Fill),
											style.Padding(6, 8),
											style.Gap(8),
											style.Radius(7.5),
											style.Align(style.Center),
											style.Justify(style.Start),
											style.Cursor(style.CursorPointer),
											style.Dynamic(func() style.Attr {
												p := s.pal()
												bg := style.Transparent
												if sel {
													bg = p.SidebarRowSelected
												} else if rHov.Get() {
													bg = p.SurfaceHover
												}
												return style.Of(style.Background(bg), p.TransitionAttr)
											}),
										)
										row.OnHover(func(in bool) { rHov.Set(in) })
										row.Children(func() {
											projectBadge(item, func() bool { return s.pal().Dark }, 16)
											ui.Text(item.Name).Style(
												style.FontSize(12),
												style.FontWeight(520),
												style.SingleLine(true),
												style.Ellipsis("…"),
												style.Grow(1),
												style.MinWidth(0),
												style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
											)
											if sel {
												ui.Icon(kubai.Check()).Style(
													style.FontSize(12.5),
													style.NoShrink(true),
													style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
												)
											}
										}).OnClick(func() {
											s.selectWorkbenchProject(item.ID)
											s.workbench.boardProjMenuOpen = false
											wrx.boardProjMenuOpen.Set(false)
										})
									}
								})
							})
						})
					})
				})
			})

			// Liquid Glass Elastic Sub-Tab Segmented Switch
			s.renderBoardSubTabSwitch()

			ui.Spacer()

			// AI Decompose Button
			s.wbLiquidPillBtn("board-toggle-ai-gen", s.trPairSig("AI Plan", "AI 拆解"), kubai.Sparkles(), wrx.aiGenOpen.Get, false, false).
				OnClick(func() {
					next := !s.workbench.aiGenOpen
					s.workbench.aiGenOpen = next
					wrx.aiGenOpen.Set(next)
					if next {
						s.workbench.newTaskOpen = false
						wrx.newTaskOpen.Set(false)
					}
					s.bumpBoard()
				})

			// Primary Add Task CTA
			addLbl := s.trPairSig("New Task", "新建任务")
			addHov := ui.NewSignal(false)
			addBtn := ui.ButtonBase().Key("board-toggle-add-task").Label(addLbl).Style(
				style.Height(28),
				style.Padding(0, 11),
				style.Gap(5),
				style.Radius(8),
				style.Align(style.Center),
				style.NoShrink(true),
				style.Cursor(style.CursorPointer),
				s.palStyle(func(p palette) style.Attr { return p.TransitionAttr }),
			)
			addBtn.OnHover(func(in bool) { addHov.Set(in) })
			ui.Effect(func() {
				_ = addHov.Get()
				_ = wrx.newTaskOpen.Get()
				_ = s.pal()
				addBtn.Repaint()
			})
			addBtn.Draw(func(pt *ui.Painter, r ui.Rect) {
				drawAtelierPrimaryCTA(pt, r, s.palPeek(), 8, addHov.Peek() || wrx.newTaskOpen.Peek())
			})
			ctaFg := func() style.Color {
				p := s.pal()
				if p.Dark {
					return p.Text
				}
				return style.Hex("#FFFFFF")
			}
			addBtn.Children(func() {
				ui.Icon(kubai.Plus()).Style(style.FontSize(13), style.TextColor(ctaFg), style.NoShrink(true))
				ui.Text(addLbl).Style(style.FontSize(12), style.FontWeight(600), style.TextColor(ctaFg), style.SingleLine(true))
			}).OnClick(func() {
				next := !s.workbench.newTaskOpen
				s.workbench.newTaskOpen = next
				wrx.newTaskOpen.Set(next)
				if next {
					s.workbench.aiGenOpen = false
					wrx.aiGenOpen.Set(false)
				}
				s.bumpBoard()
			})
		})

		// ── Tier 2: Contextual Filter / GitHub Sync Strip (40px) ──
		s.renderBoardFilterBar()

		// ── Expandable Human Task Composer ──
		s.animatedDisclosure("board-new-task-fold", wrx.newTaskOpen.Get, s.reduceMotion, func() {
			s.renderManualTaskComposer()
		})

		// ── Expandable AI Task Decomposition Drawer ──
		s.animatedDisclosure("board-ai-gen-fold", wrx.aiGenOpen.Get, s.reduceMotion, func() {
			s.renderAITaskGenerator()
		})

		// ── Body: GitHub Issues List OR 4-Column Kanban (+ optional Task Inspector) ──
		subHost := ui.Column().Key("board-subtab-stage").Style(
			style.Grow(1),
			style.Width(style.Fill),
			style.MinWidth(0),
			style.MinHeight(0),
		)
		s.applyTabContentReveal(
			subHost,
			"board-subtab-anim",
			func() string { return fmt.Sprintf("sub:%d", wrx.boardSubTab.Get()) },
			wrx.boardSubTab.Get,
			190*time.Millisecond,
			14,
			true,
			s.reduceMotion,
		)
		subHost.Children(func() {
			ui.Show(func() bool { return wrx.boardSubTab.Get() == 1 }, func() {
				s.renderGitHubIssuesPane()
			}, func() {
				ui.Row().Key("board-main-split").Style(
					style.Grow(1),
					style.Width(style.Fill),
					style.Height(style.Fill),
					style.MinWidth(0),
					style.MinHeight(0),
				).Children(func() {
					s.renderKanbanColumns(s.palPeek(), s.workbench.boardState.Items)
					ui.Dynamic(func() {
						_ = wrx.boardRev.Get()
						selID := wrx.selectedTaskID.Get()
						if selID == "" {
							return
						}
						for _, it := range s.workbench.boardState.Items {
							if it.ID == selID {
								s.renderBoardTaskInspector(it)
								return
							}
						}
					})
				})
			})
		})
	})
}

func (s *desktop) renderBoardSubTabSwitch() {
	wrx := s.wbRx()
	type tabOpt struct {
		idx  int
		key  string
		en   string
		zh   string
		icon *ui.SVG
	}
	tabs := []tabOpt{
		{0, "kanban", "Kanban", "看板任务", kubai.Columns2()},
		{1, "issues", "GitHub Issues", "GitHub Issues", kubai.GitPullRequest()},
	}
	track := ui.Row().Key("board-sub-tabs").Role(ui.RoleTabList).FocusGroup(ui.Horizontal).Style(
		style.Padding(2.5),
		style.Gap(2),
		style.Radius(radiusPill),
		style.NoShrink(true),
		style.BorderWidth(1),
		style.Dynamic(func() style.Attr {
			bg, border := glassChoiceTrackColors(s.pal())
			return style.Of(style.Background(bg), style.BorderColor(border))
		}),
	)
	var pillItems []elasticPillItem
	glideActive := ui.NewSignal(false)
	paintPill := func(pt *ui.Painter, pr ui.Rect, alpha float32) {
		paintLiquidActivePill(pt, pr, pr.H/2, s.palPeek(), alpha)
	}
	track.Children(func() {
		for _, tb := range tabs {
			opt := tb
			lbl := s.trPairSig(opt.en, opt.zh)
			activeFn := func() bool { return wrx.boardSubTab.Get() == opt.idx }
			hov := ui.NewSignal(false)

			btn := ui.ButtonBase().Key("board-subtab-"+opt.key).Role(ui.RoleTab).Label(lbl).AccessSelected(activeFn).Style(
				style.Height(24),
				style.Padding(0, 9),
				style.Gap(5),
				style.Radius(radiusPill),
				style.Align(style.Center),
				style.BorderWidth(1),
				style.BorderColor(style.Transparent),
				style.Cursor(style.CursorPointer),
				style.Dynamic(func() style.Attr {
					p := s.pal()
					bg := style.Transparent
					if !activeFn() && hov.Get() {
						bg = settingsGlassHoverBg(p)
					}
					return style.Of(style.Background(bg), p.TransitionAttr)
				}),
			)
			btn.OnHover(func(in bool) { hov.Set(in) })
			paintElasticPillFallbackReactive(btn, activeFn, glideActive.Get, 0, paintPill)
			pillItems = append(pillItems, elasticPillItem{Key: opt.key, El: btn})
			btn.Children(func() {
				ui.Icon(opt.icon).Style(
					style.FontSize(12),
					style.NoShrink(true),
					style.TextColor(func() style.Color {
						p := s.pal()
						if activeFn() {
							return p.Accent
						}
						return p.IconMuted
					}),
				)
				ui.Text(lbl).Style(
					style.FontSize(11.5),
					style.SingleLine(true),
					style.Dynamic(func() style.Attr {
						p := s.pal()
						if activeFn() {
							return style.Of(style.FontWeight(600), style.TextColor(p.Text))
						}
						if hov.Get() {
							return style.Of(style.FontWeight(510), style.TextColor(p.Text))
						}
						return style.Of(style.FontWeight(510), style.TextColor(p.TextMuted))
					}),
				)
				ui.Row().Style(
					style.Height(16),
					style.MinWidth(16),
					style.Padding(0, 5),
					style.Radius(8),
					style.Align(style.Center),
					style.Justify(style.Center),
					style.Background(func() style.Color {
						p := s.pal()
						if activeFn() {
							return p.AccentSurface
						}
						return p.SurfaceHover
					}),
				).Children(func() {
					ui.Text(func() string {
						_ = wrx.boardRev.Get()
						if opt.idx == 0 {
							return fmt.Sprint(len(s.workbench.boardState.Items))
						}
						return fmt.Sprint(len(s.workbench.boardState.Issues))
					}).Style(
						style.FontFeatures("tnum"),
						style.FontSize(10),
						style.FontWeight(620),
						style.SingleLine(true),
						style.TextColor(func() style.Color {
							p := s.pal()
							if activeFn() {
								return p.Accent
							}
							return p.TextSubtle
						}),
					)
				})
			}).OnClick(func() {
				s.workbench.boardSubTab = opt.idx
				wrx.boardSubTab.Set(opt.idx)
				s.bumpBoard()
			})
		}
	})
	attachElasticPillReactive(
		track,
		"board-sub-tabs-pill",
		func() string {
			if wrx.boardSubTab.Get() == 1 {
				return "issues"
			}
			return "kanban"
		},
		pillItems,
		func() elasticPillOpts {
			p := s.pal()
			return elasticPillOpts{
				Axis:            elasticPillHorizontal,
				MaxCrossSqueeze: 0.14,
				ReduceMotion:    s.reduceMotion(),
				Instant:         p.InstantTransition || s.themeWaveActive(),
			}
		},
		glideActive,
		paintPill,
	)
}

func (s *desktop) renderBoardFilterBar() {
	rx := s.rxInit()
	wrx := s.wbRx()
	ui.Row().Key("board-filter-bar").Style(
		style.Width(style.Fill),
		style.Height(40),
		style.Padding(0, 16),
		style.Gap(8),
		style.Align(style.Center),
		style.NoShrink(true),
		style.BorderWidth(0, 0, 1, 0),
		style.Dynamic(func() style.Attr {
			p := s.pal()
			return style.Of(
				style.Background(p.Surface.Alpha(0.32)),
				style.BorderColor(p.BorderSubtle),
			)
		}),
	).Children(func() {
		ui.Show(func() bool { return wrx.boardSubTab.Get() == 1 }, func() {
			// GitHub Issues contextual controls
			repoBox := ui.Row().Style(style.Width(216), style.Height(27), style.Padding(0, 8), style.Gap(6), style.Align(style.Center))
			styleGlassField(repoBox, s.pal, nil)
			repoBox.Children(func() {
				ui.Icon(kubai.Globe()).Style(
					style.FontSize(12),
					style.NoShrink(true),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
				)
				repoIn := glassTextInput(s.pal, wrx.repoSlugDraft)
				repoIn.Placeholder("owner/repo").OnChange(func() {
					s.workbench.repoSlugDraft = wrx.repoSlugDraft.Peek()
				}).OnSubmit(s.syncBoardGitHubIssues)
				repoIn.Key("board-repo-slug").Label("GitHub owner/repo").FocusRing(false).Style(
					style.Grow(1),
					style.MinWidth(0),
					style.FontSize(11.5),
					style.Dynamic(func() style.Attr {
						p := s.pal()
						return style.Of(
							style.PlaceholderColor(p.TextSubtle),
							style.Font(p.CodeFont),
							style.TextColor(p.Text),
						)
					}),
				)
			})

			s.wbLiquidPillBtn("board-sync-gh", s.trPairSig("Sync GitHub", "同步 GitHub"), kubai.RefreshCw(), nil, true, false).
				Disabled(func() bool { return !rx.connected.Get() || wrx.boardSyncingGH.Get() }).
				OnClick(s.syncBoardGitHubIssues)

			searchBox := ui.Row().Style(style.Width(210), style.Height(27), style.Padding(0, 8), style.Gap(6), style.Align(style.Center))
			styleGlassField(searchBox, s.pal, nil)
			ph := s.trPairSig("Filter issues…", "筛选 Issue 标题或标签…")
			searchBox.Children(func() {
				ui.Icon(kubai.Search()).Style(
					style.FontSize(12),
					style.NoShrink(true),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
				)
				in := glassTextInput(s.pal, wrx.boardIssueSearch)
				in.Placeholder(ph).OnChange(func() {
					s.workbench.boardIssueSearch = wrx.boardIssueSearch.Peek()
				})
				in.Key("board-issue-search").Label(ph).FocusRing(false).Style(
					style.Grow(1),
					style.MinWidth(0),
					style.FontSize(11.5),
					style.Dynamic(func() style.Attr {
						p := s.pal()
						return style.Of(style.PlaceholderColor(p.TextSubtle), style.TextColor(p.Text))
					}),
				)
				ui.Show(func() bool { return wrx.boardIssueSearch.Get() != "" }, func() {
					clr := ui.ButtonBase().Key("board-issue-search-clr").Label("Clear").Style(
						style.Width(16),
						style.Height(16),
						style.Radius(4),
						style.Align(style.Center),
						style.Justify(style.Center),
						style.Cursor(style.CursorPointer),
					)
					clr.Children(func() {
						ui.Icon(kubai.X()).Style(
							style.FontSize(10.5),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
						)
					}).OnClick(func() {
						s.workbench.boardIssueSearch = ""
						wrx.boardIssueSearch.Set("")
					})
				})
			})

			ui.Spacer()

			ui.Text(func() string {
				_ = wrx.boardRev.Get()
				_ = rx.language.Get()
				st := s.workbench.boardState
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
				if s.isZH() {
					return fmt.Sprintf("已拉取 %d 条 · 已入板 %d 条", len(st.Issues), imported)
				}
				return fmt.Sprintf("%d open · %d on board", len(st.Issues), imported)
			}).Style(
				style.FontFeatures("tnum"),
				style.FontSize(11.5),
				style.SingleLine(true),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
			)
		}, func() {
			// Kanban search field
			searchBox := ui.Row().Style(style.Width(216), style.Height(27), style.Padding(0, 8), style.Gap(6), style.Align(style.Center))
			styleGlassField(searchBox, s.pal, nil)
			ph := s.trPairSig("Search tasks…", "搜索任务、标签或 Issue…")
			searchBox.Children(func() {
				ui.Icon(kubai.Search()).Style(
					style.FontSize(12),
					style.NoShrink(true),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
				)
				in := glassTextInput(s.pal, wrx.boardSearch)
				in.Placeholder(ph).OnChange(func() {
					s.workbench.boardSearch = wrx.boardSearch.Peek()
					s.bumpBoard()
				})
				in.Key("board-task-search").Label(ph).FocusRing(false).Style(
					style.Grow(1),
					style.MinWidth(0),
					style.FontSize(11.5),
					style.Dynamic(func() style.Attr {
						p := s.pal()
						return style.Of(style.PlaceholderColor(p.TextSubtle), style.TextColor(p.Text))
					}),
				)
				ui.Show(func() bool { return wrx.boardSearch.Get() != "" }, func() {
					clr := ui.ButtonBase().Key("board-task-search-clr").Label("Clear").Style(
						style.Width(16),
						style.Height(16),
						style.Radius(4),
						style.Align(style.Center),
						style.Justify(style.Center),
						style.Cursor(style.CursorPointer),
					)
					clr.Children(func() {
						ui.Icon(kubai.X()).Style(
							style.FontSize(10.5),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
						)
					}).OnClick(func() {
						s.workbench.boardSearch = ""
						wrx.boardSearch.Set("")
						s.bumpBoard()
					})
				})
			})

			// Compact Agent Filter Chips
			ui.Row().Key("board-agent-filters").Style(style.Gap(3), style.Align(style.Center), style.NoShrink(true)).Children(func() {
				allLbl := s.trPairSig("All", "全部")
				allHov := ui.NewSignal(false)
				allActive := func() bool { return wrx.boardAgentFilter.Get() == "" }
				allBtn := ui.ButtonBase().Key("board-flt-ag-all").Label(allLbl).Style(
					style.Height(24),
					style.Padding(0, 8),
					style.Radius(7),
					style.Align(style.Center),
					style.Justify(style.Center),
					style.BorderWidth(1),
					style.Cursor(style.CursorPointer),
					style.Dynamic(func() style.Attr {
						p := s.pal()
						var bg, bd style.Color
						switch {
						case allActive():
							bg, bd = p.AccentSurface, p.Accent.Alpha(0.38)
						case allHov.Get():
							bg, bd = p.SurfaceHover, p.BorderSubtle
						default:
							bg, bd = style.Transparent, style.Transparent
						}
						if s.reduceMotion() {
							return style.Of(style.Background(bg), style.BorderColor(bd))
						}
						return style.Of(style.Background(bg), style.BorderColor(bd), p.TransitionAttr)
					}),
				)
				allBtn.OnHover(func(in bool) { allHov.Set(in) })
				allBtn.Children(func() {
					ui.Text(allLbl).Style(
						style.FontSize(11),
						style.FontWeight(560),
						style.SingleLine(true),
						style.TextColor(func() style.Color {
							p := s.pal()
							if allActive() {
								return p.Accent
							}
							return p.TextMuted
						}),
					)
				}).OnClick(func() {
					s.workbench.boardAgentFilter = ""
					wrx.boardAgentFilter.Set("")
					s.bumpBoard()
				})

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
					activeFn := func() bool { return wrx.boardAgentFilter.Get() == a.id }
					hov := ui.NewSignal(false)
					btn := ui.ButtonBase().Key("board-flt-ag-"+a.id).Label(a.short).Style(
						style.Height(24),
						style.Padding(0, 7),
						style.Gap(4),
						style.Radius(7),
						style.Align(style.Center),
						style.BorderWidth(1),
						style.Cursor(style.CursorPointer),
						style.Dynamic(func() style.Attr {
							p := s.pal()
							var bg, bd style.Color
							switch {
							case activeFn():
								bg, bd = p.AccentSurface, p.Accent.Alpha(0.42)
							case hov.Get():
								bg, bd = p.SurfaceHover, p.BorderSubtle
							default:
								bg, bd = style.Transparent, style.Transparent
							}
							if s.reduceMotion() {
								return style.Of(style.Background(bg), style.BorderColor(bd))
							}
							return style.Of(style.Background(bg), style.BorderColor(bd), p.TransitionAttr)
						}),
					)
					btn.OnHover(func(in bool) { hov.Set(in) })
					btn.Children(func() {
						runtimeLogo(cliLogoID(a.id), 11.5)
						ui.Text(a.short).Style(
							style.FontSize(11),
							style.FontWeight(530),
							style.SingleLine(true),
							style.TextColor(func() style.Color {
								p := s.pal()
								if activeFn() {
									return p.Text
								}
								return p.TextMuted
							}),
						)
					}).OnClick(func() {
						if s.workbench.boardAgentFilter == a.id {
							s.workbench.boardAgentFilter = ""
							wrx.boardAgentFilter.Set("")
						} else {
							s.workbench.boardAgentFilter = a.id
							wrx.boardAgentFilter.Set(a.id)
						}
						s.bumpBoard()
					})
				}
			})

			// Source Filter Popover
			srcLblFn := func() string {
				_ = rx.language.Get()
				return boardSourceLabel(wrx.boardSourceFilter.Get(), s.isZH())
			}
			srcHov := ui.NewSignal(false)
			srcBtn := ui.ButtonBase().Key("board-src-filter-btn").Label(srcLblFn).Style(
				style.Height(24),
				style.Padding(0, 8),
				style.Gap(4),
				style.Radius(7),
				style.Align(style.Center),
				style.NoShrink(true),
				style.BorderWidth(1),
				style.Cursor(style.CursorPointer),
				style.Dynamic(func() style.Attr {
					p := s.pal()
					bg, bd := p.Surface, p.BorderSubtle
					if wrx.boardSourceFilter.Get() != "" {
						bg, bd = p.AccentSurface, p.Accent.Alpha(0.4)
					} else if srcHov.Get() || wrx.boardSourceMenuOpen.Get() {
						bg, bd = p.SurfaceHover, p.Border
					}
					return style.Of(style.Background(bg), style.BorderColor(bd))
				}),
			)
			srcBtn.OnHover(func(in bool) { srcHov.Set(in) })
			srcBtn.Children(func() {
				ui.Icon(kubai.ListFilter()).Style(
					style.FontSize(11.5),
					style.NoShrink(true),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted })),
				)
				ui.Text(srcLblFn).Style(
					style.FontSize(11),
					style.FontWeight(540),
					style.SingleLine(true),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
				)
				ui.Icon(kubai.ChevronDown()).Style(
					style.FontSize(10.5),
					style.NoShrink(true),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
				)
			})
			liquidPopover("board-src-filter-pop", srcBtn, wrx.boardSourceMenuOpen, overlay.Bottom, s.pal, s.themeWaveActive, func() {
				ui.Column().Style(style.Width(164), style.Gap(2)).Children(func() {
					for _, opt := range []string{"", "github", "agent", "dag", "manual"} {
						o := opt
						selFn := func() bool { return wrx.boardSourceFilter.Get() == o }
						lblFn := func() string {
							_ = rx.language.Get()
							return boardSourceLabel(o, s.isZH())
						}
						rHov := ui.NewSignal(false)
						row := ui.ButtonBase().Key("board-src-opt-"+o).Label(lblFn).Style(
							style.Width(style.Fill),
							style.Padding(6, 8),
							style.Gap(6),
							style.Radius(7),
							style.Align(style.Center),
							style.Justify(style.Start),
							style.Cursor(style.CursorPointer),
							style.Background(func() style.Color {
								p := s.pal()
								if selFn() {
									return p.SidebarRowSelected
								}
								if rHov.Get() {
									return p.SurfaceHover
								}
								return style.Transparent
							}),
						)
						row.OnHover(func(in bool) { rHov.Set(in) })
						row.Children(func() {
							ui.Text(lblFn).Style(
								style.FontSize(11.5),
								style.FontWeight(520),
								style.Grow(1),
								style.SingleLine(true),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
							)
							ui.Show(selFn, func() {
								ui.Icon(kubai.Check()).Style(
									style.FontSize(12),
									style.NoShrink(true),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
								)
							})
						}).OnClick(func() {
							s.workbench.boardSourceFilter = o
							s.workbench.boardSourceMenuOpen = false
							wrx.boardSourceFilter.Set(o)
							wrx.boardSourceMenuOpen.Set(false)
							s.bumpBoard()
						})
					}
				})
			})

			// Active filter clear pill
			ui.Show(func() bool {
				return wrx.boardSearch.Get() != "" || wrx.boardAgentFilter.Get() != "" || wrx.boardSourceFilter.Get() != ""
			}, func() {
				rstLbl := s.trPairSig("Reset", "清除筛选")
				rstBtn := ui.ButtonBase().Key("board-flt-reset").Label(rstLbl).Style(
					style.Height(22),
					style.Padding(0, 7),
					style.Radius(6),
					style.Align(style.Center),
					style.Justify(style.Center),
					style.Cursor(style.CursorPointer),
					style.Dynamic(func() style.Attr {
						return style.Hover(style.Background(s.pal().SurfaceHover))
					}),
				)
				rstBtn.Children(func() {
					ui.Text(rstLbl).Style(
						style.FontSize(11),
						style.SingleLine(true),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
					)
				}).OnClick(func() {
					s.workbench.boardSearch = ""
					s.workbench.boardAgentFilter = ""
					s.workbench.boardSourceFilter = ""
					wrx.boardSearch.Set("")
					wrx.boardAgentFilter.Set("")
					wrx.boardSourceFilter.Set("")
					s.bumpBoard()
				})
			})

			ui.Spacer()

			// Progress summary pill
			ui.Show(func() bool {
				_ = wrx.boardRev.Get()
				return len(s.workbench.boardState.Items) > 0
			}, func() {
				ui.Row().Key("board-progress-pill").Style(
					style.Height(24),
					style.Padding(0, 9),
					style.Gap(7),
					style.Radius(999),
					style.Align(style.Center),
					style.NoShrink(true),
					style.BorderWidth(1),
					style.Dynamic(func() style.Attr {
						p := s.pal()
						return style.Of(style.Background(p.Surface), style.BorderColor(p.BorderSubtle))
					}),
				).Children(func() {
					bar := ui.Box().Style(style.Width(46), style.Height(5), style.Radius(2.5))
					ui.Effect(func() {
						_ = wrx.boardRev.Get()
						_ = s.pal()
						bar.Repaint()
					})
					bar.Draw(func(pt *ui.Painter, r ui.Rect) {
						p := s.palPeek()
						items := s.workbench.boardState.Items
						total := len(items)
						done := 0
						for _, it := range items {
							if it.Column == "done" {
								done++
							}
						}
						frac := float32(0)
						if total > 0 {
							frac = float32(done) / float32(total)
						}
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
					ui.Text(func() string {
						_ = wrx.boardRev.Get()
						items := s.workbench.boardState.Items
						done := 0
						for _, it := range items {
							if it.Column == "done" {
								done++
							}
						}
						return fmt.Sprintf("%d/%d", done, len(items))
					}).Style(
						style.FontFeatures("tnum"),
						style.FontSize(11),
						style.FontWeight(600),
						style.SingleLine(true),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
					)
				})
			})

			// Quick jump to DAG Studio
			s.wbLiquidPillBtn("board-jump-dag", s.trPairSig("DAG Studio", "DAG 编排"), kubai.GitFork(), nil, false, false).
				OnClick(func() { s.setWorkbenchMode(workbenchDAG) })
		})
	})
}

func (s *desktop) renderManualTaskComposer() {
	rx := s.rxInit()
	wrx := s.wbRx()
	ui.Column().Key("board-manual-composer-wrap").Style(
		style.Width(style.Fill),
		style.Padding(10, 16, 4, 16),
		style.NoShrink(true),
	).Children(func() {
		ui.Column().Key("board-manual-composer").Style(
			style.Width(style.Fill),
			style.Padding(14, 16),
			style.Gap(10),
			style.Radius(radiusCard),
			style.BorderWidth(1),
			style.Dynamic(func() style.Attr {
				p := s.pal()
				return style.Of(
					style.Background(p.SurfaceRaised),
					style.BorderColor(p.Border),
					style.Shadow(style.BoxShadow{X: 0, Y: 6, Blur: 18, Spread: 0, Color: p.Shadow.Alpha(0.14)}),
				)
			}),
		).Children(func() {
			// Header row
			ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Align(style.Center)).Children(func() {
				ui.Icon(kubai.Plus()).Style(
					style.FontSize(13.5),
					style.NoShrink(true),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
				)
				ui.Text(s.trPairSig("Create Task", "新建看板任务")).Style(
					style.FontSize(12.5),
					style.FontWeight(640),
					style.Grow(1),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
				)

				// Target column toggle
				for _, colOpt := range []struct{ id, zh, en string }{
					{"backlog", "待处理", "Backlog"},
					{"in_progress", "进行中", "In Progress"},
				} {
					co := colOpt
					activeFn := func() bool { return wrx.newTaskColumn.Get() == co.id }
					lbl := s.trPairSig(co.en, co.zh)
					btn := ui.ButtonBase().Key("board-new-col-"+co.id).Label(lbl).Style(
						style.Height(22),
						style.Padding(0, 8),
						style.Radius(6),
						style.Align(style.Center),
						style.Justify(style.Center),
						style.BorderWidth(1),
						style.Cursor(style.CursorPointer),
						style.Dynamic(func() style.Attr {
							p := s.pal()
							if activeFn() {
								return style.Of(style.Background(p.AccentSurface), style.BorderColor(p.Accent.Alpha(0.45)))
							}
							return style.Of(style.Background(p.Surface), style.BorderColor(p.BorderSubtle))
						}),
					)
					btn.Children(func() {
						ui.Text(lbl).Style(
							style.FontSize(10.5),
							style.FontWeight(580),
							style.SingleLine(true),
							style.TextColor(func() style.Color {
								p := s.pal()
								if activeFn() {
									return p.Accent
								}
								return p.TextMuted
							}),
						)
					}).OnClick(func() {
						s.workbench.newTaskColumn = co.id
						wrx.newTaskColumn.Set(co.id)
					})
				}

				cls := ui.ButtonBase().Key("board-new-close").Label("Close").Style(
					style.Width(22),
					style.Height(22),
					style.Radius(6),
					style.Align(style.Center),
					style.Justify(style.Center),
					style.Cursor(style.CursorPointer),
					style.Dynamic(func() style.Attr {
						return style.Hover(style.Background(s.pal().SurfaceHover))
					}),
				)
				cls.Children(func() {
					ui.Icon(kubai.X()).Style(
						style.FontSize(12),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
					)
				}).OnClick(func() {
					s.workbench.newTaskOpen = false
					wrx.newTaskOpen.Set(false)
				})
			})

			// Title + Description row
			ui.Row().Style(style.Width(style.Fill), style.Gap(10), style.Align(style.Center)).Children(func() {
				titleBox := ui.Row().Style(style.Grow(1), style.Height(34), style.Padding(0, 11), style.Align(style.Center))
				styleGlassField(titleBox, s.pal, nil)
				ph := s.trPairSig("Task title (e.g. Blackbox pixel settle test for player page)", "输入任务标题（如：编写播放器切页帧耗时黑盒测试）")
				titleBox.Children(func() {
					in := glassTextInput(s.pal, wrx.newTaskTitle)
					in.Placeholder(ph).OnChange(func() {
						s.workbench.newTaskTitle = wrx.newTaskTitle.Peek()
					}).OnSubmit(s.submitManualBoardTask)
					in.Key("board-new-title").Label(ph).FocusRing(false).Style(
						style.Grow(1),
						style.MinWidth(0),
						style.FontSize(12.5),
						style.Dynamic(func() style.Attr {
							p := s.pal()
							return style.Of(style.PlaceholderColor(p.TextSubtle), style.TextColor(p.Text))
						}),
					)
				})

				descBox := ui.Row().Style(style.Grow(1), style.Height(34), style.Padding(0, 11), style.Align(style.Center))
				styleGlassField(descBox, s.pal, nil)
				dph := s.trPairSig("Acceptance criteria / sandbox scope (optional)…", "验收契约、目录隔离或黑盒说明（可选）…")
				descBox.Children(func() {
					in := glassTextInput(s.pal, wrx.newTaskDesc)
					in.Placeholder(dph).OnChange(func() {
						s.workbench.newTaskDesc = wrx.newTaskDesc.Peek()
					}).OnSubmit(s.submitManualBoardTask)
					in.Key("board-new-desc").Label(dph).FocusRing(false).Style(
						style.Grow(1),
						style.MinWidth(0),
						style.FontSize(12),
						style.Dynamic(func() style.Attr {
							p := s.pal()
							return style.Of(style.PlaceholderColor(p.TextSubtle), style.TextColor(p.Text))
						}),
					)
				})
			})

			// Agent + Workflow + Submit row
			ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Align(style.Center), style.Wrap(true)).Children(func() {
				ui.Text(s.trPairSig("Agent:", "分配:")).Style(
					style.FontSize(11),
					style.FontWeight(580),
					style.SingleLine(true),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
				)
				for _, rt := range []string{"claude", "codex", "agy", "pi", "dim"} {
					r := rt
					activeFn := func() bool { return wrx.newTaskAgent.Get() == r }
					pill := ui.ButtonBase().Key("board-new-rt-"+r).Label(strings.ToUpper(r)).Style(
						style.Height(26),
						style.Padding(0, 8),
						style.Gap(5),
						style.Radius(7),
						style.Align(style.Center),
						style.BorderWidth(1),
						style.Cursor(style.CursorPointer),
						style.Dynamic(func() style.Attr {
							p := s.pal()
							if activeFn() {
								return style.Of(style.Background(p.AccentSurface), style.BorderColor(p.Accent.Alpha(0.45)))
							}
							return style.Of(style.Background(p.Surface), style.BorderColor(p.BorderSubtle))
						}),
					)
					pill.Children(func() {
						runtimeLogo(cliLogoID(r), 11.5)
						ui.Text(runtimeName(r)).Style(
							style.FontSize(11),
							style.FontWeight(550),
							style.SingleLine(true),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
						)
					}).OnClick(func() {
						s.workbench.newTaskAgent = r
						wrx.newTaskAgent.Set(r)
					})
				}

				ui.Box().Style(
					style.Width(1),
					style.Height(16),
					style.NoShrink(true),
					style.Background(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
				)

				ui.Text(s.trPairSig("Flow:", "流:")).Style(
					style.FontSize(11),
					style.FontWeight(580),
					style.SingleLine(true),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
				)
				for _, wf := range []string{"pr_merge", "bug_fix", "feature", "direct_cli"} {
					w := wf
					activeFn := func() bool { return wrx.newTaskWorkflow.Get() == w }
					lblFn := func() string {
						_ = rx.language.Get()
						return boardWorkflowLabel(w, s.isZH())
					}
					pill := ui.ButtonBase().Key("board-new-wf-"+w).Label(lblFn).Style(
						style.Height(26),
						style.Padding(0, 8),
						style.Radius(7),
						style.Align(style.Center),
						style.Justify(style.Center),
						style.BorderWidth(1),
						style.Cursor(style.CursorPointer),
						style.Dynamic(func() style.Attr {
							p := s.pal()
							if activeFn() {
								return style.Of(style.Background(p.AccentSurface), style.BorderColor(p.Accent.Alpha(0.45)))
							}
							return style.Of(style.Background(p.Surface), style.BorderColor(p.BorderSubtle))
						}),
					)
					pill.Children(func() {
						ui.Text(lblFn).Style(
							style.FontSize(11),
							style.FontWeight(540),
							style.SingleLine(true),
							style.TextColor(func() style.Color {
								p := s.pal()
								if activeFn() {
									return p.Accent
								}
								return p.TextMuted
							}),
						)
					}).OnClick(func() {
						s.workbench.newTaskWorkflow = w
						wrx.newTaskWorkflow.Set(w)
					})
				}

				ui.Spacer()

				lobeBtn(s.pal, "board-submit-manual", s.trPairSig("Create Task", "确认加入看板"), btnOpts{
					Variant: action.Primary,
					Size:    ltheme.Small,
					Icon:    kubai.Check(),
					DisabledFn: func() bool {
						return strings.TrimSpace(wrx.newTaskTitle.Get()) == ""
					},
				}).OnClick(s.submitManualBoardTask)
			})
		})
	})
}

func (s *desktop) renderAITaskGenerator() {
	rx := s.rxInit()
	wrx := s.wbRx()
	ui.Column().Key("board-ai-generator-wrap").Style(
		style.Width(style.Fill),
		style.Padding(10, 16, 4, 16),
		style.NoShrink(true),
	).Children(func() {
		ui.Column().Key("board-ai-generator").Style(
			style.Width(style.Fill),
			style.Padding(14, 16),
			style.Gap(10),
			style.Radius(radiusCard),
			style.BorderWidth(1),
			style.Dynamic(func() style.Attr {
				p := s.pal()
				return style.Of(
					style.Background(p.SurfaceRaised),
					style.BorderColor(p.Accent.Alpha(0.35)),
					style.Shadow(style.BoxShadow{X: 0, Y: 6, Blur: 18, Spread: 0, Color: p.Shadow.Alpha(0.14)}),
				)
			}),
		).Children(func() {
			ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Align(style.Center)).Children(func() {
				ui.Box().Style(
					style.Width(22),
					style.Height(22),
					style.Radius(6),
					style.Align(style.Center),
					style.Justify(style.Center),
					style.NoShrink(true),
					style.Background(s.palColor(func(p palette) style.Color { return p.AccentSurface })),
				).Children(func() {
					ui.Icon(kubai.Sparkles()).Style(
						style.FontSize(12.5),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
					)
				})
				ui.Text(s.trPairSig(
					"Decompose a high-level goal into verifiable Kanban tasks",
					"AI 任务拆解 · 自动拆分目标并分配执行 Agent 与验收契约",
				)).Style(
					style.FontSize(12.5),
					style.FontWeight(620),
					style.Grow(1),
					style.SingleLine(true),
					style.Ellipsis("…"),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
				)

				for _, rt := range []string{"claude", "codex", "agy", "pi", "dim"} {
					r := rt
					activeFn := func() bool { return wrx.aiGenRuntime.Get() == r }
					pill := ui.ButtonBase().Key("board-ai-rt-"+r).Label(strings.ToUpper(r)).Style(
						style.Height(25),
						style.Padding(0, 8),
						style.Gap(4),
						style.Radius(6.5),
						style.Align(style.Center),
						style.BorderWidth(1),
						style.Cursor(style.CursorPointer),
						style.Dynamic(func() style.Attr {
							p := s.pal()
							if activeFn() {
								return style.Of(style.Background(p.AccentSurface), style.BorderColor(p.Accent.Alpha(0.45)))
							}
							return style.Of(style.Background(p.Surface), style.BorderColor(p.BorderSubtle))
						}),
					)
					pill.Children(func() {
						runtimeLogo(cliLogoID(r), 11)
						ui.Text(runtimeName(r)).Style(
							style.FontSize(11),
							style.SingleLine(true),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
						)
					}).OnClick(func() {
						s.workbench.aiGenRuntime = r
						wrx.aiGenRuntime.Set(r)
					})
				}

				cls := ui.ButtonBase().Key("board-ai-close").Label("Close").Style(
					style.Width(22),
					style.Height(22),
					style.Radius(6),
					style.Align(style.Center),
					style.Justify(style.Center),
					style.Cursor(style.CursorPointer),
					style.Dynamic(func() style.Attr {
						return style.Hover(style.Background(s.pal().SurfaceHover))
					}),
				)
				cls.Children(func() {
					ui.Icon(kubai.X()).Style(
						style.FontSize(12),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
					)
				}).OnClick(func() {
					s.workbench.aiGenOpen = false
					wrx.aiGenOpen.Set(false)
				})
			})

			ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Align(style.Center)).Children(func() {
				inBox := ui.Row().Style(style.Grow(1), style.Height(34), style.Padding(0, 11), style.Align(style.Center))
				styleGlassField(inBox, s.pal, nil)
				ph := s.trPairSig(
					"Describe the feature, PR check, or bug to decompose…",
					"例如：排查播放器切页卡顿，拆分为黑盒基准复现、代码修复与强模型审查三个任务…",
				)
				inBox.Children(func() {
					in := glassTextInput(s.pal, wrx.aiGenPrompt)
					in.Placeholder(ph).OnChange(func() {
						s.workbench.aiGenPrompt = wrx.aiGenPrompt.Peek()
					}).OnSubmit(s.submitAIGenerateTasks)
					in.Key("board-ai-prompt").Label(ph).FocusRing(false).Style(
						style.Grow(1),
						style.MinWidth(0),
						style.FontSize(12),
						style.Dynamic(func() style.Attr {
							p := s.pal()
							return style.Of(style.PlaceholderColor(p.TextSubtle), style.TextColor(p.Text))
						}),
					)
				})

				lobeBtn(s.pal, "board-submit-ai-gen", s.trPairSig("Generate", "立即生成任务"), btnOpts{
					Variant:   action.Primary,
					Size:      ltheme.Small,
					Icon:      kubai.Sparkles(),
					LoadingFn: wrx.aiGenBusy.Get,
					DisabledFn: func() bool {
						return strings.TrimSpace(wrx.aiGenPrompt.Get()) == "" || !rx.connected.Get()
					},
				}).OnClick(s.submitAIGenerateTasks)
			})
		})
	})
}

func (s *desktop) renderGitHubIssuesPane() {
	rx := s.rxInit()
	wrx := s.wbRx()

	ui.ScrollView().Key("board-gh-issues-scroll").Style(
		style.Grow(1),
		style.MinHeight(0),
		style.Width(style.Fill),
		style.Padding(16, 20),
	).Children(func() {
		ui.Column().Style(style.Width(style.Fill), style.Align(style.Center)).Children(func() {
			ui.Column().Style(style.MaxWidth(920), style.Width(style.Fill), style.Gap(10)).Children(func() {
				ui.Dynamic(func() {
					_ = wrx.boardRev.Get()
					_ = rx.language.Get()
					q := strings.ToLower(strings.TrimSpace(wrx.boardIssueSearch.Get()))
					zh := s.isZH()
					issues := s.workbench.boardState.Issues
					items := s.workbench.boardState.Items

					if len(issues) == 0 {
						emptyTitle := "No GitHub Issues synced yet"
						emptyDesc := "Enter owner/repo above and click Sync GitHub to fetch open issues."
						if zh {
							emptyTitle = "暂无已同步的 GitHub Issues"
							emptyDesc = "在上方输入 owner/repo 或自动识别项目远端，点击「同步 GitHub」拉取线上 Issue。"
						}
						ui.Column().Style(
							style.Width(style.Fill),
							style.Padding(40, 20),
							style.Align(style.Center),
							style.Justify(style.Center),
						).Children(func() {
							display.Empty(display.EmptyProps{
								Icon:        kubai.GitPullRequest(),
								Title:       emptyTitle,
								Description: emptyDesc,
							})
						})
						return
					}

					importedByNum := make(map[int]app.BoardItem, len(items))
					for _, it := range items {
						if it.IssueNumber > 0 {
							importedByNum[it.IssueNumber] = it
						}
					}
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

					if len(filtered) == 0 {
						noMatch := "No matching issues"
						if zh {
							noMatch = "没有匹配的 Issue"
						}
						ui.Column().Style(
							style.Width(style.Fill),
							style.Padding(32, 20),
							style.Align(style.Center),
							style.Justify(style.Center),
						).Children(func() {
							ui.Text(noMatch).Style(
								style.FontSize(12.5),
								style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
							)
						})
						return
					}

					for _, issue := range filtered {
						iss := issue
						existing, alreadyImported := importedByNum[iss.Number]
						card := ui.Column().Key(fmt.Sprintf("gh-issue-%d", iss.Number)).Style(
							style.Width(style.Fill),
							style.Padding(13, 16),
							style.Gap(8),
							style.Radius(radiusCard),
							style.BorderWidth(1),
							style.Dynamic(func() style.Attr {
								p := s.pal()
								return style.Of(
									style.Background(p.SurfaceRaised),
									style.BorderColor(p.BorderSubtle),
									style.Hover(style.BorderColor(p.BorderStrong)),
									p.TransitionAttr,
								)
							}),
						)
						card.Children(func() {
							ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Align(style.Center)).Children(func() {
								p := s.palPeek()
								nebulaStatusPill(fmt.Sprintf("#%d", iss.Number), p.Info)
								ui.Text(iss.Title).Style(
									style.FontSize(13.5),
									style.FontWeight(620),
									style.Grow(1),
									style.MinWidth(0),
									style.SingleLine(true),
									style.Ellipsis("…"),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
								)
								for i, lb := range iss.Labels {
									if i >= 4 {
										break
									}
									display.Tag(lb, display.TagProps{Size: ltheme.Small})
								}
								if alreadyImported {
									impBadge := "On Board"
									if zh {
										impBadge = "已在看板"
									}
									nebulaStatusPill(impBadge, p.Success)
								}
							})
							if body := strings.TrimSpace(iss.Body); body != "" {
								r := []rune(body)
								if len(r) > 200 {
									body = string(r[:200]) + "…"
								}
								ui.Text(body).Style(
									style.FontSize(12),
									style.LineHeight(1.48),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
								).Selectable()
							}
							ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Align(style.Center)).Children(func() {
								if alreadyImported {
									viewLbl := "View on Board"
									if zh {
										viewLbl = "在看板查看"
									}
									lobeBtn(s.pal, fmt.Sprintf("gh-view-%d", iss.Number), viewLbl, btnOpts{
										Variant: action.Default,
										Size:    ltheme.Small,
										Icon:    kubai.ArrowRight(),
									}).OnClick(func() {
										s.workbench.boardSubTab = 0
										wrx.boardSubTab.Set(0)
										s.selectBoardTask(existing)
									})
								} else {
									impLbl := "Import to Board"
									if zh {
										impLbl = "导入到任务看板"
									}
									lobeBtn(s.pal, fmt.Sprintf("gh-import-%d", iss.Number), impLbl, btnOpts{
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
											wrx.boardSubTab.Set(0)
											s.bumpBoard()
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
												wrx.boardSubTab.Set(0)
											}
											s.bumpBoard()
										})
									})
								}

								if iss.URL != "" {
									openLbl := "Open on GitHub"
									if zh {
										openLbl = "在浏览器打开"
									}
									lobeBtn(s.pal, fmt.Sprintf("gh-open-%d", iss.Number), openLbl, btnOpts{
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
	})
}

func (s *desktop) renderKanbanColumns(p palette, _ []app.BoardItem) {
	rx := s.rxInit()
	wrx := s.wbRx()
	_ = p

	type colSpec struct {
		id     string
		zh     string
		en     string
		accent func(palette) style.Color
		nextID string
		nextZH string
	}
	cols := []colSpec{
		{"backlog", "待处理", "Backlog", func(pl palette) style.Color { return pl.TextMuted }, "in_progress", "移入进行中"},
		{"in_progress", "进行中", "In Progress", func(pl palette) style.Color { return pl.Accent }, "review", "提交人工确认"},
		{"review", "待审查", "Review", func(pl palette) style.Color { return pl.Warning }, "done", "确认完成"},
		{"done", "已完成", "Done", func(pl palette) style.Color { return pl.Success }, "", ""},
	}

	if s.workbench.boardColRects == nil {
		s.workbench.boardColRects = make(map[string]ui.Rect, 4)
	}

	boardRow := ui.Row().Key("board-kanban-columns").Style(
		style.Grow(1),
		style.MinWidth(0),
		style.MinHeight(0),
		style.Height(style.Fill),
		style.Padding(12, 14),
		style.Gap(10),
	)
	resizeTracker := newHostResizeTracker(boardRow)
	themeTracker := newBreakpointTracker(func() bool { return s.pal().Dark })
	resizeExempt := ui.NewSignal(false)
	ui.Watch(func() [2]uint64 {
		return [2]uint64{resizeTracker.ResizeSeq.Get(), themeTracker.ChangeSeq.Get()}
	}, func(cur, prev [2]uint64) {
		if cur == prev || (cur[0] == 0 && cur[1] == 0) {
			return
		}
		resizeExempt.Set(true)
		ui.Current().Post(func() {
			resizeExempt.Set(false)
		})
	})
	staticExemptFn := func() bool {
		return s.themeWaveActive() || resizeExempt.Get()
	}

	liveItemsFn := func() []app.BoardItem {
		_ = wrx.boardRev.Get()
		_ = wrx.boardSearch.Get()
		_ = wrx.boardAgentFilter.Get()
		_ = wrx.boardSourceFilter.Get()
		return s.filterBoardItems(s.workbench.boardState.Items)
	}

	boardRow.Children(func() {
		for _, col := range cols {
			cs := col
			colItemsFn := func() []app.BoardItem {
				var colItems []app.BoardItem
				for _, it := range liveItemsFn() {
					cName := it.Column
					if cName == "" {
						cName = "backlog"
					}
					if cName == cs.id {
						colItems = append(colItems, it)
					}
				}
				return colItems
			}
			isDropTargetFn := func() bool {
				return wrx.draggingTaskID.Get() != "" && wrx.dragHoverCol.Get() == cs.id
			}

			colEl := ui.Column().Key("board-col-"+cs.id).Style(
				style.Grow(1),
				style.Basis(0),
				style.MinWidth(0),
				style.Height(style.Fill),
				style.MinHeight(0),
				style.Radius(13),
				style.BorderWidth(1),
				style.Overflow(style.Clip),
				style.Dynamic(func() style.Attr {
					pl := s.pal()
					colBg := pl.Surface.Alpha(0.56)
					colBd := pl.BorderSubtle
					if pl.Dark {
						colBg = pl.Surface.Alpha(0.62)
					}
					if isDropTargetFn() {
						colBg = pl.AccentSurface.Alpha(0.55)
						colBd = pl.Accent.Alpha(0.75)
					}
					return style.Of(style.Background(colBg), style.BorderColor(colBd))
				}),
			)
			colSize := colEl.Size()
			ui.Effect(func() {
				_ = isDropTargetFn()
				_ = s.pal()
				colEl.Repaint()
			})
			colEl.Draw(func(pt *ui.Painter, r ui.Rect) {
				s.workbench.boardColRects[cs.id] = r
				pl := s.palPeek()
				accentW := max(float32(0), r.W-26)
				if accentW > 12 {
					a := float32(0.45)
					if wrx.draggingTaskID.Peek() != "" && wrx.dragHoverCol.Peek() == cs.id {
						a = 0.90
					}
					pt.Fill(ui.Rect{X: r.X + 13, Y: r.Y + 0.5, W: accentW, H: 2}, cs.accent(pl).Alpha(a), 1)
				}
			})

			colEl.Children(func() {
				// Column Header (38px)
				ui.Row().Style(
					style.Width(style.Fill),
					style.Height(38),
					style.Padding(0, 11),
					style.Gap(7),
					style.Align(style.Center),
					style.NoShrink(true),
					style.BorderWidth(0, 0, 1, 0),
					style.BorderColor(s.palColor(func(pl palette) style.Color { return pl.BorderSubtle.Alpha(0.75) })),
				).Children(func() {
					dot := ui.Box().Style(style.Width(8), style.Height(8), style.Radius(4), style.NoShrink(true))
					ui.Effect(func() {
						_ = s.pal()
						dot.Repaint()
					})
					dot.Draw(func(pt *ui.Painter, r ui.Rect) {
						acc := cs.accent(s.palPeek())
						cx, cy := r.X+r.W*0.5, r.Y+r.H*0.5
						var outer, inner ui.Path
						pt.FillPath(outer.Circle(cx, cy, 4.2), acc.Alpha(0.22))
						pt.FillPath(inner.Circle(cx, cy, 2.5), acc)
					})
					titleFn := s.trPairSig(cs.en, cs.zh)
					ui.Text(titleFn).Style(
						style.FontSize(12.5),
						style.FontWeight(630),
						style.Grow(1),
						style.SingleLine(true),
						style.Ellipsis("…"),
						style.TextColor(s.palColor(func(pl palette) style.Color { return pl.Text })),
					)

					// Tabular count pill
					ui.Row().Style(
						style.Height(18),
						style.MinWidth(20),
						style.Padding(0, 6),
						style.Radius(9),
						style.Align(style.Center),
						style.Justify(style.Center),
						style.NoShrink(true),
						style.BorderWidth(1),
						style.Dynamic(func() style.Attr {
							pl := s.pal()
							return style.Of(
								style.Background(pl.SurfaceRaised.Alpha(0.85)),
								style.BorderColor(pl.BorderSubtle),
							)
						}),
					).Children(func() {
						cntEl := ui.Text(func() string {
							return fmt.Sprint(len(colItemsFn()))
						}).Key("board-col-count-"+cs.id).Style(
							style.FontSize(10.5),
							style.FontWeight(620),
							style.FontFeatures("tnum"),
							style.TextColor(s.palColor(func(pl palette) style.Color { return pl.TextMuted })),
						)
						applyNumericContentTransition(cntEl, s.reduceMotionPeek(), false)
					})

					if cs.id == "backlog" || cs.id == "in_progress" {
						qAddTip := func() string {
							_ = rx.language.Get()
							if s.isZH() {
								return "添加到「" + cs.zh + "」"
							}
							return "Add task to " + cs.en
						}
						qAdd := ui.ButtonBase().Key("board-col-add-"+cs.id).Label(qAddTip).Style(
							style.Width(22),
							style.Height(22),
							style.Radius(6),
							style.Align(style.Center),
							style.Justify(style.Center),
							style.NoShrink(true),
							style.Cursor(style.CursorPointer),
							style.Dynamic(func() style.Attr {
								return style.Hover(style.Background(s.pal().SurfaceHover))
							}),
						)
						qAdd.Children(func() {
							ui.Icon(kubai.Plus()).Style(
								style.FontSize(12),
								style.TextColor(s.palColor(func(pl palette) style.Color { return pl.TextSubtle })),
							)
						}).OnClick(func() {
							s.workbench.newTaskColumn = cs.id
							s.workbench.newTaskOpen = true
							s.workbench.aiGenOpen = false
							wrx.newTaskColumn.Set(cs.id)
							wrx.newTaskOpen.Set(true)
							wrx.aiGenOpen.Set(false)
							s.bumpBoard()
						})
					}
				})

				ui.ScrollView().Key("board-col-scroll-"+cs.id).Style(
					style.Grow(1),
					style.MinHeight(0),
					style.Width(style.Fill),
					style.Padding(9, scrollbarGutter, 10, 9),
				).ScrollbarInsets(style.Pad(4, 0, 6, 0)).Children(func() {
					ui.Column().Style(style.Width(style.Fill), style.Gap(9)).Children(func() {
						ui.Show(func() bool { return len(colItemsFn()) == 0 }, func() {
							emptyBox := ui.Column().Key("board-col-empty-"+cs.id).Style(
								style.Width(style.Fill),
								style.Padding(18, 12),
								style.Radius(10),
								style.Align(style.Center),
								style.Justify(style.Center),
							)
							ui.Effect(func() {
								_ = s.pal()
								emptyBox.Repaint()
							})
							emptyBox.Draw(func(pt *ui.Painter, r ui.Rect) {
								pt.StrokeDashed(r, s.palPeek().BorderSubtle, 10, 1)
							}).Children(func() {
								ui.Text(s.trPairSig("No tasks", "暂无任务")).Style(
									style.FontSize(11.5),
									style.TextColor(s.palColor(func(pl palette) style.Color { return pl.TextSubtle })),
								)
							})
						}, func() {
							ui.For(colItemsFn, func(it app.BoardItem) string { return it.ID }, func(it app.BoardItem) {
								compactFn := func() bool {
									w := colSize.Get().Width
									return w > 0 && w < 236
								}
								s.renderBoardCard(
									cs.id,
									cs.accent,
									it,
									func() int { return len(colItemsFn()) },
									cs.nextID,
									cs.nextZH,
									staticExemptFn,
									compactFn,
								)
							})
						})
					})
				})
			})
		}
	})
}

func (s *desktop) renderBoardCard(
	colID string,
	colAccentFn func(palette) style.Color,
	it app.BoardItem,
	colCountFn func() int,
	nextCol, nextLabelZH string,
	staticExemptFn func() bool,
	compactFn func() bool,
) {
	rx := s.rxInit()
	wrx := s.wbRx()

	selectedFn := func() bool { return wrx.selectedTaskID.Get() == it.ID }
	draggingFn := func() bool { return wrx.draggingTaskID.Get() == it.ID }
	cardHov := ui.NewSignal(false)

	ui.Effect(func() {
		rm := s.reduceMotion()
		exempt := staticExemptFn != nil && staticExemptFn()
		cnt := colCountFn()
		dur := kanbanCardMoveDur
		if exempt {
			dur = -1
		} else if rm {
			dur = reduceMotionFadeDur
		}
		emitKanbanCardReflow(it.ID, kanbanCardReflowSnapshot{
			ItemID:         it.ID,
			Column:         colID,
			ColumnCount:    cnt,
			MatchActive:    !rm && !exempt,
			PositionActive: !rm && !exempt,
			Duration:       dur,
			ReduceMotion:   rm,
			StaticExempt:   exempt,
		})
	})

	card := ui.Column().Key("board-card-"+colID+"-"+it.ID).Style(
		style.Width(style.Fill),
		style.Gap(7),
		style.Radius(11),
		style.Dynamic(func() style.Attr {
			pl := s.pal()
			rm := s.reduceMotion()
			exempt := staticExemptFn != nil && staticExemptFn()
			tr := kanbanCardTransition(wsBoardCardMatch{id: it.ID}, rm, exempt)

			padV, padH := float32(11), float32(12)
			if compactFn != nil && compactFn() {
				padV, padH = 9.5, 10
			}
			base := style.Of(
				style.Padding(padV, padH),
				style.Background(pl.SurfaceRaised),
				tr,
			)
			switch {
			case draggingFn():
				return style.Of(
					base,
					style.Opacity(0.55),
					style.BorderWidth(1.5),
					style.BorderColor(pl.Accent),
				)
			case selectedFn():
				return style.Of(
					base,
					style.BorderWidth(1.5),
					style.BorderColor(pl.Accent.Alpha(0.75)),
					style.Shadow(style.BoxShadow{X: 0, Y: 4, Blur: 14, Spread: 0, Color: pl.Accent.Alpha(0.14)}),
				)
			case cardHov.Get():
				return style.Of(
					base,
					style.BorderWidth(1),
					style.BorderColor(pl.BorderStrong),
					style.Shadow(style.BoxShadow{X: 0, Y: 4, Blur: 14, Spread: 0, Color: pl.Shadow.Alpha(0.10)}),
				)
			default:
				return style.Of(
					base,
					style.BorderWidth(1),
					style.BorderColor(pl.BorderSubtle),
				)
			}
		}),
	)
	card.OnHover(func(in bool) { cardHov.Set(in) })

	// Drag-to-move gesture on the card container (threshold ensures normal clicks remain snappy).
	var dragPressed bool
	var pressWinX, pressWinY float32
	card.OnPointer(func(ev ui.PointerEvent) {
		switch ev.Kind {
		case ui.PointerPress:
			if ev.Button == 0 {
				dragPressed = true
				pressWinX, pressWinY = ev.Window.X, ev.Window.Y
			}
		case ui.PointerMove:
			if !dragPressed {
				return
			}
			dx := ev.Window.X - pressWinX
			dy := ev.Window.Y - pressWinY
			if s.workbench.draggingTaskID != it.ID && dx*dx+dy*dy > 36 {
				s.workbench.draggingTaskID = it.ID
				wrx.draggingTaskID.Set(it.ID)
			}
			if s.workbench.draggingTaskID == it.ID {
				hovered := ""
				for cid, r := range s.workbench.boardColRects {
					if ev.Window.X >= r.X && ev.Window.X <= r.X+r.W && ev.Window.Y >= r.Y && ev.Window.Y <= r.Y+r.H {
						hovered = cid
						break
					}
				}
				if s.workbench.dragHoverCol != hovered {
					s.workbench.dragHoverCol = hovered
					wrx.dragHoverCol.Set(hovered)
				}
			}
		case ui.PointerRelease, ui.PointerCancel:
			dragPressed = false
			if s.workbench.draggingTaskID == it.ID {
				target := s.workbench.dragHoverCol
				s.workbench.draggingTaskID = ""
				s.workbench.dragHoverCol = ""
				wrx.draggingTaskID.Set("")
				wrx.dragHoverCol.Set("")
				if ev.Kind == ui.PointerRelease && target != "" && target != colID {
					s.moveBoardTaskColumn(it.ID, target)
				}
			}
		}
	})

	card.Children(func() {
		// Row 1: Source badge + workflow chip + Agent pill
		ui.Row().Style(style.Width(style.Fill), style.Gap(5), style.Align(style.Center)).Children(func() {
			p := s.palPeek()
			switch it.Source {
			case "github":
				nebulaStatusPill(fmt.Sprintf("GH #%d", it.IssueNumber), p.Info)
			case "agent":
				nebulaStatusPill(s.trPairSig("AI", "AI 拆解"), p.Primary)
			case "dag":
				nebulaStatusPill("DAG", p.Accent)
			default:
				ui.Row().Style(
					style.Height(18),
					style.Padding(0, 6),
					style.Radius(9),
					style.Align(style.Center),
					style.NoShrink(true),
					style.BorderWidth(1),
					style.Dynamic(func() style.Attr {
						pl := s.pal()
						return style.Of(style.Background(pl.Surface), style.BorderColor(pl.BorderSubtle))
					}),
				).Children(func() {
					ui.Text(s.trPairSig("Manual", "人工")).Style(
						style.FontSize(10),
						style.FontWeight(580),
						style.SingleLine(true),
						style.TextColor(s.palColor(func(pl palette) style.Color { return pl.TextSubtle })),
					)
				})
			}
			if it.Workflow != "" && it.Workflow != "direct_cli" {
				ui.Show(func() bool { return compactFn == nil || !compactFn() }, func() {
					ui.Row().Style(
						style.Height(18),
						style.Padding(0, 5.5),
						style.Radius(5),
						style.Align(style.Center),
						style.NoShrink(true),
						style.Background(s.palColor(func(pl palette) style.Color { return pl.Surface })),
					).Children(func() {
						ui.Text(it.Workflow).Style(
							style.FontSize(9.5),
							style.SingleLine(true),
							style.Dynamic(func() style.Attr {
								pl := s.pal()
								return style.Of(style.Font(pl.CodeFont), style.TextColor(pl.TextSubtle))
							}),
						)
					})
				})
			}
			ui.Spacer()
			ag := it.AssignedAgent
			if ag == "" {
				ag = "claude"
			}
			ui.Row().Style(
				style.Height(20),
				style.Padding(0, 5.5),
				style.Gap(4),
				style.Radius(6),
				style.Align(style.Center),
				style.NoShrink(true),
				style.BorderWidth(1),
				style.Dynamic(func() style.Attr {
					pl := s.pal()
					return style.Of(style.Background(pl.Surface), style.BorderColor(pl.BorderSubtle))
				}),
			).Children(func() {
				runtimeLogo(cliLogoID(ag), 11)
				ui.Show(func() bool { return compactFn == nil || !compactFn() }, func() {
					ui.Text(dagLeadShortName(ag)).Style(
						style.FontSize(10.5),
						style.FontWeight(550),
						style.SingleLine(true),
						style.TextColor(s.palColor(func(pl palette) style.Color { return pl.TextMuted })),
					)
				})
			})
		})

		// Row 2: Clickable Title & Summary (opens Task Detail Inspector)
		titleBtn := ui.ButtonBase().Key("card-open-"+it.ID).Label(it.Title).Style(
			style.Width(style.Fill),
			style.Direction(style.Vertical),
			style.Align(style.Start),
			style.Gap(4),
			style.Cursor(style.CursorPointer),
		)
		titleBtn.Children(func() {
			ui.Text(it.Title).Style(
				style.FontSize(12.5),
				style.FontWeight(620),
				style.LineHeight(1.38),
				style.TextColor(s.palColor(func(pl palette) style.Color { return pl.Text })),
			)
			if it.Description != "" {
				desc := it.Description
				if r := []rune(desc); len(r) > 96 {
					desc = string(r[:96]) + "…"
				}
				ui.Text(desc).Style(
					style.FontSize(11.5),
					style.LineHeight(1.42),
					style.TextColor(s.palColor(func(pl palette) style.Color { return pl.TextMuted })),
				)
			}
		}).OnClick(func() {
			if s.workbench.selectedTaskID == it.ID {
				s.workbench.selectedTaskID = ""
				wrx.selectedTaskID.Set("")
				s.bumpBoard()
			} else {
				s.selectBoardTask(it)
			}
		})

		// Optional Labels Row
		if len(it.Labels) > 0 {
			ui.Row().Style(style.Width(style.Fill), style.Wrap(true), style.Gap(4)).Children(func() {
				for i, lb := range it.Labels {
					if i >= 3 {
						break
					}
					ui.Row().Style(
						style.Height(17),
						style.Padding(0, 5),
						style.Radius(4.5),
						style.Align(style.Center),
						style.BorderWidth(1),
						style.Dynamic(func() style.Attr {
							pl := s.pal()
							return style.Of(style.Background(pl.Surface), style.BorderColor(pl.BorderSubtle))
						}),
					).Children(func() {
						ui.Text(lb).Style(
							style.FontSize(9.5),
							style.SingleLine(true),
							style.TextColor(s.palColor(func(pl palette) style.Color { return pl.TextSubtle })),
						)
					})
				}
			})
		}

		// Row 3: Sleek Action Bar (wraps cleanly on compact columns so buttons never clip)
		ui.Row().Style(
			style.Width(style.Fill),
			style.Wrap(true),
			style.Gap(4),
			style.Padding(4, 0, 0, 0),
			style.Align(style.Center),
			style.BorderWidth(1, 0, 0, 0),
			style.BorderColor(s.palColor(func(pl palette) style.Color { return pl.BorderSubtle.Alpha(0.55) })),
		).Children(func() {
			if it.TernBlockID != "" {
				openCLI := s.trPairSig("Terminal", "打开终端")
				cliBtn := ui.ButtonBase().Key("card-jump-cli-"+it.ID).Label(openCLI).Style(
					style.Height(22),
					style.Padding(0, 6.5),
					style.Gap(4),
					style.Radius(6),
					style.Align(style.Center),
					style.NoShrink(true),
					style.BorderWidth(1),
					style.Cursor(style.CursorPointer),
					style.Dynamic(func() style.Attr {
						pl := s.pal()
						return style.Of(
							style.Background(pl.SuccessSurface),
							style.BorderColor(pl.Success.Alpha(0.35)),
							style.Hover(style.Background(pl.Success.Alpha(0.22))),
						)
					}),
				)
				cliBtn.Children(func() {
					ui.Box().Style(
						style.Width(5.5),
						style.Height(5.5),
						style.Radius(3),
						style.NoShrink(true),
						style.Background(s.palColor(func(pl palette) style.Color { return pl.Success })),
					)
					ui.Text(openCLI).Style(
						style.FontSize(10.5),
						style.FontWeight(600),
						style.SingleLine(true),
						style.TextColor(s.palColor(func(pl palette) style.Color { return pl.Success })),
					)
				}).OnClick(func() {
					s.workbench.activeBlockID = it.TernBlockID
					wrx.activeBlockID.Set(it.TernBlockID)
					s.setWorkbenchMode(workbenchCLI)
				})
			} else if it.Column != "done" {
				startCLI := s.trPairSig("Run", "启动 Agent")
				runBtn := ui.ButtonBase().Key("card-launch-cli-"+it.ID).Label(startCLI).Style(
					style.Height(22),
					style.Padding(0, 6.5),
					style.Gap(3.5),
					style.Radius(6),
					style.Align(style.Center),
					style.NoShrink(true),
					style.BorderWidth(1),
					style.Cursor(style.CursorPointer),
					style.Dynamic(func() style.Attr {
						pl := s.pal()
						return style.Of(
							style.Background(pl.AccentSurface),
							style.BorderColor(pl.Accent.Alpha(0.35)),
							style.Hover(style.Background(pl.Accent.Alpha(0.22))),
						)
					}),
				)
				runBtn.Children(func() {
					ui.Icon(kubai.Play()).Style(
						style.FontSize(10),
						style.NoShrink(true),
						style.TextColor(s.palColor(func(pl palette) style.Color { return pl.Accent })),
					)
					ui.Text(startCLI).Style(
						style.FontSize(10.5),
						style.FontWeight(600),
						style.SingleLine(true),
						style.TextColor(s.palColor(func(pl palette) style.Color { return pl.Accent })),
					)
				}).OnClick(func() {
					s.launchBoardTaskInCLI(it.ID, it.AssignedAgent)
				})
			}

			ui.Spacer()

			if nextCol != "" {
				mvLbl := func() string {
					_ = rx.language.Get()
					if s.isZH() && nextLabelZH != "" {
						return nextLabelZH
					}
					return "Advance"
				}
				advBtn := ui.ButtonBase().Key("card-next-"+it.ID).Label(mvLbl).Style(
					style.Height(22),
					style.Padding(0, 6.5),
					style.Gap(3),
					style.Radius(6),
					style.Align(style.Center),
					style.NoShrink(true),
					style.BorderWidth(1),
					style.Cursor(style.CursorPointer),
					style.Dynamic(func() style.Attr {
						pl := s.pal()
						return style.Of(
							style.Background(pl.Surface),
							style.BorderColor(pl.BorderSubtle),
							style.Hover(style.Of(
								style.Background(pl.SurfaceHover),
								style.BorderColor(colAccentFn(pl).Alpha(0.5)),
							)),
						)
					}),
				)
				advBtn.Children(func() {
					ui.Text(mvLbl).Style(
						style.FontSize(10.5),
						style.FontWeight(560),
						style.SingleLine(true),
						style.TextColor(s.palColor(func(pl palette) style.Color { return pl.TextMuted })),
					)
					ui.Icon(kubai.ArrowRight()).Style(
						style.FontSize(10),
						style.NoShrink(true),
						style.TextColor(s.palColor(func(pl palette) style.Color { return pl.IconMuted })),
					)
				}).OnClick(func() {
					s.moveBoardTaskColumn(it.ID, nextCol)
				})
			}

			ui.Show(func() bool { return cardHov.Get() || selectedFn() }, func() {
				delHov := ui.NewSignal(false)
				delBtn := ui.ButtonBase().Key("card-del-"+it.ID).Label("Delete").Style(
					style.Width(22),
					style.Height(22),
					style.Radius(6),
					style.Align(style.Center),
					style.Justify(style.Center),
					style.NoShrink(true),
					style.Cursor(style.CursorPointer),
					style.Background(func() style.Color {
						if delHov.Get() {
							return s.pal().DangerSurface
						}
						return style.Transparent
					}),
				)
				delBtn.OnHover(func(in bool) { delHov.Set(in) })
				delBtn.Children(func() {
					ui.Icon(kubai.Trash2()).Style(
						style.FontSize(11.5),
						style.TextColor(func() style.Color {
							pl := s.pal()
							if delHov.Get() {
								return pl.Danger
							}
							return pl.TextSubtle
						}),
					)
				}).OnClick(func() {
					s.deleteBoardTask(it.ID)
				})
			})
		})
	})
}

func (s *desktop) renderBoardTaskInspector(it app.BoardItem) {
	rx := s.rxInit()
	wrx := s.wbRx()

	ui.Column().Key("board-task-inspector").Style(
		style.Width(304),
		style.Height(style.Fill),
		style.MinHeight(0),
		style.NoShrink(true),
		style.BorderWidth(0, 0, 0, 1),
		style.Dynamic(func() style.Attr {
			p := s.pal()
			return style.Of(style.Background(p.PanelOpaque), style.BorderColor(p.Border))
		}),
	).Children(func() {
		// Inspector Header
		ui.Row().Style(
			style.Width(style.Fill),
			style.Height(42),
			style.Padding(0, 14),
			style.Gap(8),
			style.Align(style.Center),
			style.NoShrink(true),
			style.BorderWidth(0, 0, 1, 0),
			style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
		).Children(func() {
			ui.Text(s.trPairSig("Task Details", "任务详情")).Style(
				style.FontSize(13),
				style.FontWeight(640),
				style.Grow(1),
				style.SingleLine(true),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
			)
			if it.IssueNumber > 0 {
				nebulaStatusPill(fmt.Sprintf("GH #%d", it.IssueNumber), s.palPeek().Info)
			}
			cls := ui.ButtonBase().Key("board-insp-close").Label("Close").Style(
				style.Width(24),
				style.Height(24),
				style.Radius(6),
				style.Align(style.Center),
				style.Justify(style.Center),
				style.Cursor(style.CursorPointer),
				style.Dynamic(func() style.Attr {
					return style.Hover(style.Background(s.pal().SurfaceHover))
				}),
			)
			cls.Children(func() {
				ui.Icon(kubai.X()).Style(
					style.FontSize(13),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
				)
			}).OnClick(func() {
				s.workbench.selectedTaskID = ""
				wrx.selectedTaskID.Set("")
				s.bumpBoard()
			})
		})

		ui.ScrollView().Key("board-insp-scroll").Style(
			style.Grow(1),
			style.MinHeight(0),
			style.Width(style.Fill),
			style.Padding(14, 14),
		).Children(func() {
			ui.Column().Style(style.Width(style.Fill), style.Gap(12)).Children(func() {
				// Title
				ui.Column().Style(style.Width(style.Fill), style.Gap(4)).Children(func() {
					lbl := s.trPairSig("Title", "任务标题")
					ui.Text(lbl).Style(
						style.FontSize(11),
						style.FontWeight(600),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
					)
					box := ui.Row().Style(style.Width(style.Fill), style.Height(32), style.Padding(0, 9), style.Align(style.Center))
					styleGlassField(box, s.pal, nil)
					box.Children(func() {
						in := glassTextInput(s.pal, wrx.editTaskTitle)
						in.OnChange(func() {
							s.workbench.editTaskTitle = wrx.editTaskTitle.Peek()
						})
						in.Key("board-insp-title-"+it.ID).Label(lbl).FocusRing(false).Style(
							style.Grow(1),
							style.MinWidth(0),
							style.FontSize(12.5),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
						)
					})
				})

				// Status 4-column selector
				ui.Column().Style(style.Width(style.Fill), style.Gap(5)).Children(func() {
					ui.Text(s.trPairSig("Status", "流转状态")).Style(
						style.FontSize(11),
						style.FontWeight(600),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
					)
					ui.Row().Style(style.Width(style.Fill), style.Gap(4)).Children(func() {
						for _, stOpt := range []struct {
							id, zh, en string
							col        func(palette) style.Color
						}{
							{"backlog", "待处理", "Backlog", func(p palette) style.Color { return p.TextMuted }},
							{"in_progress", "进行中", "Active", func(p palette) style.Color { return p.Accent }},
							{"review", "待审查", "Review", func(p palette) style.Color { return p.Warning }},
							{"done", "已完成", "Done", func(p palette) style.Color { return p.Success }},
						} {
							so := stOpt
							activeFn := func() bool { return wrx.editTaskColumn.Get() == so.id }
							tLbl := s.trPairSig(so.en, so.zh)
							btn := ui.ButtonBase().Key("board-insp-col-"+so.id).Label(tLbl).Style(
								style.Grow(1),
								style.Basis(0),
								style.Height(26),
								style.Radius(7),
								style.Align(style.Center),
								style.Justify(style.Center),
								style.BorderWidth(1),
								style.Cursor(style.CursorPointer),
								style.Dynamic(func() style.Attr {
									p := s.pal()
									col := so.col(p)
									var bg, bd style.Color
									if activeFn() {
										bg, bd = col.Alpha(0.16), col.Alpha(0.50)
									} else {
										bg, bd = p.Surface, p.BorderSubtle
									}
									if s.reduceMotion() {
										return style.Of(style.Background(bg), style.BorderColor(bd))
									}
									return style.Of(style.Background(bg), style.BorderColor(bd), p.TransitionAttr)
								}),
							)
							btn.Children(func() {
								ui.Text(tLbl).Style(
									style.FontSize(11),
									style.FontWeight(590),
									style.SingleLine(true),
									style.TextColor(func() style.Color {
										p := s.pal()
										if activeFn() {
											return so.col(p)
										}
										return p.TextMuted
									}),
								)
							}).OnClick(func() {
								s.workbench.editTaskColumn = so.id
								wrx.editTaskColumn.Set(so.id)
								s.moveBoardTaskColumn(it.ID, so.id)
							})
						}
					})
				})

				// Assigned Agent selector
				ui.Column().Style(style.Width(style.Fill), style.Gap(5)).Children(func() {
					ui.Text(s.trPairSig("Assigned Agent", "执行 Agent")).Style(
						style.FontSize(11),
						style.FontWeight(600),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
					)
					ui.Row().Style(style.Width(style.Fill), style.Wrap(true), style.Gap(5)).Children(func() {
						for _, rt := range []string{"claude", "codex", "agy", "pi", "dim"} {
							r := rt
							activeFn := func() bool { return wrx.editTaskAgent.Get() == r }
							pill := ui.ButtonBase().Key("board-insp-rt-"+r).Label(r).Style(
								style.Height(26),
								style.Padding(0, 8),
								style.Gap(5),
								style.Radius(7),
								style.Align(style.Center),
								style.BorderWidth(1),
								style.Cursor(style.CursorPointer),
								style.Dynamic(func() style.Attr {
									p := s.pal()
									if activeFn() {
										return style.Of(style.Background(p.AccentSurface), style.BorderColor(p.Accent.Alpha(0.5)))
									}
									return style.Of(style.Background(p.Surface), style.BorderColor(p.BorderSubtle))
								}),
							)
							pill.Children(func() {
								runtimeLogo(cliLogoID(r), 11.5)
								ui.Text(dagLeadShortName(r)).Style(
									style.FontSize(11),
									style.FontWeight(560),
									style.SingleLine(true),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
								)
							}).OnClick(func() {
								s.workbench.editTaskAgent = r
								wrx.editTaskAgent.Set(r)
							})
						}
					})
				})

				// Workflow template selector + Jump to DAG button
				ui.Column().Style(style.Width(style.Fill), style.Gap(5)).Children(func() {
					ui.Row().Style(style.Width(style.Fill), style.Align(style.Center)).Children(func() {
						ui.Text(s.trPairSig("Workflow Template", "关联编排模板")).Style(
							style.FontSize(11),
							style.FontWeight(600),
							style.Grow(1),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
						)
						ui.Show(func() bool {
							w := wrx.editTaskWorkflow.Get()
							return w != "" && w != "direct_cli"
						}, func() {
							openDAGLbl := s.trPairSig("Open in DAG →", "去 DAG 编辑 →")
							jb := ui.ButtonBase().Key("board-insp-open-dag").Label(openDAGLbl).Style(
								style.Height(20),
								style.Padding(0, 6),
								style.Radius(5),
								style.Align(style.Center),
								style.Justify(style.Center),
								style.Cursor(style.CursorPointer),
								style.Dynamic(func() style.Attr {
									return style.Hover(style.Background(s.pal().AccentSurface))
								}),
							)
							jb.Children(func() {
								ui.Text(openDAGLbl).Style(
									style.FontSize(10.5),
									style.FontWeight(580),
									style.SingleLine(true),
									style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
								)
							}).OnClick(func() {
								wf := s.workbench.editTaskWorkflow
								s.workbench.dagTemplate = wf
								s.workbench.dagSubTab = 0
								wrx.dagTemplate.Set(wf)
								wrx.dagSubTab.Set(0)
								s.setWorkbenchMode(workbenchDAG)
								s.loadDAGStudioTemplate(wf)
							})
						})
					})
					ui.Row().Style(style.Width(style.Fill), style.Wrap(true), style.Gap(5)).Children(func() {
						for _, wf := range []string{"pr_merge", "bug_fix", "feature", "direct_cli"} {
							w := wf
							activeFn := func() bool { return wrx.editTaskWorkflow.Get() == w }
							lblFn := func() string {
								_ = rx.language.Get()
								return boardWorkflowLabel(w, s.isZH())
							}
							pill := ui.ButtonBase().Key("board-insp-wf-"+w).Label(lblFn).Style(
								style.Height(25),
								style.Padding(0, 8),
								style.Radius(6.5),
								style.Align(style.Center),
								style.Justify(style.Center),
								style.BorderWidth(1),
								style.Cursor(style.CursorPointer),
								style.Dynamic(func() style.Attr {
									p := s.pal()
									if activeFn() {
										return style.Of(style.Background(p.AccentSurface), style.BorderColor(p.Accent.Alpha(0.45)))
									}
									return style.Of(style.Background(p.Surface), style.BorderColor(p.BorderSubtle))
								}),
							)
							pill.Children(func() {
								ui.Text(lblFn).Style(
									style.FontSize(11),
									style.FontWeight(540),
									style.SingleLine(true),
									style.TextColor(func() style.Color {
										p := s.pal()
										if activeFn() {
											return p.Accent
										}
										return p.TextMuted
									}),
								)
							}).OnClick(func() {
								s.workbench.editTaskWorkflow = w
								wrx.editTaskWorkflow.Set(w)
							})
						}
					})
				})

				// Description / Acceptance criteria multi-line editor
				ui.Column().Style(style.Width(style.Fill), style.Gap(4)).Children(func() {
					lbl := s.trPairSig("Description & Acceptance Criteria", "描述与验收契约")
					ui.Text(lbl).Style(
						style.FontSize(11),
						style.FontWeight(600),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
					)
					box := ui.Column().Style(style.Width(style.Fill), style.MinHeight(110), style.Padding(8, 10))
					styleGlassField(box, s.pal, nil)
					box.Children(func() {
						ta := glassTextArea(s.pal, wrx.editTaskDesc)
						ta.OnChange(func() {
							s.workbench.editTaskDesc = wrx.editTaskDesc.Peek()
						})
						ta.Key("board-insp-desc-"+it.ID).Label(lbl).FocusRing(false).Style(
							style.Width(style.Fill),
							style.MinHeight(94),
							style.FontSize(12),
							style.LineHeight(1.48),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
						)
					})
				})

				// Optional GitHub Issue Link
				if it.IssueURL != "" {
					ghLbl := fmt.Sprintf("GitHub Issue #%d", it.IssueNumber)
					lobeBtn(s.pal, "board-insp-gh-url", ghLbl, btnOpts{
						Variant: action.Default,
						Size:    ltheme.Small,
						Icon:    kubai.ExternalLink(),
					}).OnClick(func() { openExternalURL(it.IssueURL) })
				}
			})
		})

		// Inspector Footer
		ui.Row().Style(
			style.Width(style.Fill),
			style.Padding(10, 14),
			style.Gap(6),
			style.Align(style.Center),
			style.NoShrink(true),
			style.BorderWidth(1, 0, 0, 0),
			style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
		).Children(func() {
			lobeBtn(s.pal, "board-insp-save", s.trPairSig("Save", "保存修改"), btnOpts{
				Variant: action.Primary,
				Size:    ltheme.Small,
				Icon:    kubai.Save(),
				DisabledFn: func() bool {
					return strings.TrimSpace(wrx.editTaskTitle.Get()) == ""
				},
			}).OnClick(s.saveSelectedBoardTask)

			if it.TernBlockID != "" {
				lobeBtn(s.pal, "board-insp-open-cli", s.trPairSig("Terminal", "打开终端"), btnOpts{
					Variant: action.Default,
					Size:    ltheme.Small,
					Icon:    kubai.Terminal(),
				}).OnClick(func() {
					s.workbench.activeBlockID = it.TernBlockID
					wrx.activeBlockID.Set(it.TernBlockID)
					s.setWorkbenchMode(workbenchCLI)
				})
			} else {
				lobeBtn(s.pal, "board-insp-run-cli", s.trPairSig("Run CLI", "启动终端"), btnOpts{
					Variant: action.Default,
					Size:    ltheme.Small,
					Icon:    kubai.Play(),
				}).OnClick(func() {
					s.launchBoardTaskInCLI(it.ID, s.workbench.editTaskAgent)
				})
			}

			ui.Spacer()

			delBtn := ui.ButtonBase().Key("board-insp-del").Label("Delete").Style(
				style.Width(26),
				style.Height(26),
				style.Radius(7),
				style.Align(style.Center),
				style.Justify(style.Center),
				style.NoShrink(true),
				style.BorderWidth(1),
				style.Cursor(style.CursorPointer),
				style.Dynamic(func() style.Attr {
					p := s.pal()
					return style.Of(
						style.Background(p.DangerSurface),
						style.BorderColor(p.Danger.Alpha(0.32)),
						style.Hover(style.Background(p.Danger.Alpha(0.24))),
					)
				}),
			)
			delBtn.Children(func() {
				ui.Icon(kubai.Trash2()).Style(
					style.FontSize(12.5),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.Danger })),
				)
			}).OnClick(func() {
				s.deleteBoardTask(it.ID)
			})
		})
	})
}
