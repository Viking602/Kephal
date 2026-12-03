package ui

import (
	"fmt"
	"path/filepath"
	"strings"
	"time"

	"kephal/internal/app"
	"github.com/egoist/mygo"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/display"
	"kephal/internal/ui/kubai"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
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
	ternStatus       app.TernStatus
	ternLoading      bool
	ternLoaded       bool
	ternFetchedAt    time.Time
	ternStatusGen    uint64
	composingCLI     bool   // true = 右侧主舞台显示「CLI Agent 对话启动台」（对标 GUI 新建会话页）
	cliComposeGen    int    // bumped when intentionally entering CLI Launchpad
	wsOverlayOpen    bool   // true when narrow floating Workspace sheet overlays the stage
	cliAgent         string // "claude", "codex", "agy", "shell"
	cliPromptDraft   string
	cliPromptFocus   bool
	cliProjMenuOpen  bool
	cliAgentMenuOpen bool
	cliHostMenuOpen  bool
	cliShellMenuOpen bool
	topProjMenuOpen  bool
	lastSeenSpawnBlk string
	activeBlockID    string
	activeCaptText   string
	ternInputDraft   string
	ternWebView      *mygo.WebView
	ternWebViewURL   string
	cliPTYs          map[string]*cliPTYClientView
	closingBlocks    map[string]struct{}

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
	boardState       app.BoardState
	boardLoading     bool
	boardSyncingGH   bool
	boardLoadedProj  string
	lastSyncErrToast string
	boardSubTab     int // 0 = 看板 (Kanban), 1 = GitHub Issues
	repoSlugDraft   string
	newTaskOpen     bool
	newTaskTitle    string
	newTaskDesc     string
	newTaskAgent    string // "claude", "codex", "agy"
	newTaskWorkflow string // "pr_merge", "bug_fix", "direct_cli"
	aiGenOpen       bool
	aiGenRuntime    string // "claude", "codex", "agy"
	aiGenPrompt     string
	aiGenBusy       bool

	// Independent DAG Canvas & Lead Agent Kickoff state
	dagWebView       *mygo.WebView
	dagWebViewURL    string
	dagSubTab        int    // 0 = 模板编辑器 (Template Editor), 1 = 节点编辑器 (Node Plugin Editor)
	dagTemplate      string // "pr_merge", "bug_fix", "feature", or custom_<id>
	dagLeadAgent     string // "claude", "codex", "agy"
	dagTplMenuOpen   bool
	dagAgentMenuOpen bool
	dagGoalDraft     string
	dagLaunching     bool
	judgeRunning     bool
	judgeResult      *app.JudgeWorkflowResult
	judgeErr         string
}

func (s *desktop) closeWorkbenchWebViews() {
	s.closeAllCLIBuiltinPTYs()
	if s.workbench.ternWebView != nil {
		s.workbench.ternWebView.Destroy()
		s.workbench.ternWebView = nil
		s.workbench.ternWebViewURL = ""
	}
	if s.workbench.dagWebView != nil {
		s.workbench.dagWebView.Destroy()
		s.workbench.dagWebView = nil
		s.workbench.dagWebViewURL = ""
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
	if s.workbench.mode == workbenchBoard {
		s.ensureBoardLoaded(true)
	} else if s.workbench.mode == workbenchCLI && s.prefs.ShowWorkspace {
		s.refreshPanel()
	}
}

func (s *desktop) setCLIMode(cli bool) {
	s.workbench.cliMode = cli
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
	if s.project == "" {
		if vis := s.sortedVisibleProjects(); len(vis) > 0 {
			s.project = vis[0].ID
		} else if len(s.snapshot.Projects) > 0 {
			s.project = s.snapshot.Projects[0].ID
		}
	}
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
	if s.writes == nil || !s.connected {
		return
	}
	if s.workbench.boardLoading {
		return
	}
	if !force && s.workbench.boardLoadedProj == projID && (len(s.workbench.boardState.Items) > 0 || s.workbench.boardState.DAGURL != "") {
		return
	}
	s.workbench.boardLoading = true
	var out app.BoardState
	s.callQuiet("board.list", app.BoardQueryParams{ProjectID: projID}, &out, func(err error) {
		s.workbench.boardLoading = false
		if err == nil {
			s.workbench.boardState = out
			s.workbench.boardLoadedProj = projID
			if s.workbench.repoSlugDraft == "" && out.RepoSlug != "" {
				s.workbench.repoSlugDraft = out.RepoSlug
			}
		}
	})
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
		if err == nil {
			s.workbench.boardState = out
			s.workbench.boardLoadedProj = projID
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
		wf = "pr_merge"
	}
	projID := s.activeBoardProjectID()
	req := app.BoardCreateParams{
		ProjectID:     projID,
		Title:         title,
		Description:   strings.TrimSpace(s.workbench.newTaskDesc),
		Source:        "manual",
		AssignedAgent: agentKind,
		Workflow:      wf,
	}
	s.workbench.newTaskTitle = ""
	s.workbench.newTaskDesc = ""
	s.workbench.newTaskOpen = false
	if s.writes == nil {
		s.workbench.boardState.Items = append([]app.BoardItem{{
			ID:            fmt.Sprintf("local-%d", time.Now().UnixNano()),
			ProjectID:     projID,
			Title:         req.Title,
			Description:   req.Description,
			Source:        "manual",
			Column:        "backlog",
			AssignedAgent: agentKind,
			Workflow:      wf,
		}}, s.workbench.boardState.Items...)
		return
	}
	var out app.BoardState
	s.call("board.create", req, &out, func(err error) {
		if err == nil {
			s.workbench.boardState = out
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
		if err == nil {
			s.workbench.boardState = out
			s.workbench.aiGenPrompt = ""
			s.workbench.aiGenOpen = false
			s.workbench.boardSubTab = 0
		}
	})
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

	ui.Column(c.Key("wb-sidebar-mode-nav")).FillWidth().Padding(4, 10, 8, 10).Gap(2).Shrink(0).
		BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
		type pageItem struct {
			mode  string
			key   string
			zh    string
			en    string
			icon  *ui.SVG
			count int
		}
		pages := []pageItem{
			{workbenchBoard, "wb-nav-board", "任务看板", "Task Board", kubai.Layers(), openBoardCount},
			{workbenchDAG, "wb-nav-dag", "DAG 编排", "DAG Studio", kubai.GitFork(), 0},
		}
		for _, item := range pages {
			it := item
			lbl := it.en
			if s.isZH() {
				lbl = it.zh
			}
			active := s.workbench.mode == it.mode && !s.composingNew
			btn := ui.ButtonBase(c.Key(it.key)).Label(lbl).
				FillWidth().Height(30).Padding(0, 10).Gap(9).Radius(8).
				AlignItems(ui.Center).Cursor(ui.CursorPointer)
			if !reduceMotion {
				btn.Transition(p.Transition)
			}
			fg := p.TextMuted
			icCol := p.IconMuted
			switch {
			case active:
				btn.Background(p.SurfaceRaised).Border(1, p.Accent.Alpha(0.36))
				fg = p.Text
				icCol = p.Accent
			case btn.Hovered():
				btn.Background(p.SidebarRowHover).Border(1, ui.Transparent)
				fg = p.Text
				icCol = p.Text
			default:
				btn.Border(1, ui.Transparent)
			}
			btn.Children(func() {
				ui.Icon(c, it.icon).FontSize(13.5).TextColor(icCol).Shrink(0)
				ui.Text(c, lbl).FontSize(12.5).FontWeight(520).TextColor(fg).SingleLine().Grow(1).MinWidth(0)
				if it.count > 0 {
					badgeBg := p.Surface
					badgeFg := p.TextSubtle
					if active {
						badgeBg = p.AccentSurface
						badgeFg = p.Accent
					}
					ui.Row(c).Height(18).Padding(0, 6).Radius(9).AlignItems(ui.Center).Shrink(0).
						Background(badgeBg).Border(1, p.BorderSubtle).Children(func() {
						ui.Text(c.Key(it.key+"-cnt"), fmt.Sprint(it.count)).FontFeatures("tnum").FontSize(10.5).FontWeight(600).TextColor(badgeFg).SingleLine()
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

// sidebarNewCLIButton renders the primary [+ 新建终端 ⌘N] CTA button on the left sidebar.
func (s *desktop) sidebarNewCLIButton(c *ui.Context, p palette) {
	lbl := "New Terminal"
	if s.isZH() {
		lbl = "新建终端"
	}
	ctaFg := ui.Hex("#FFFFFF")
	ctaIconFg := ui.Hex("#FFFFFF")
	kbdFg := ui.Hex("#FFFFFF")
	kbdBd := ui.Hex("#FFFFFF").Alpha(0.32)
	if p.Dark {
		ctaFg = p.Text
		ctaIconFg = p.Primary
		kbdFg = p.TextMuted
		kbdBd = p.SendGrad[0].Alpha(0.30)
	}
	trigger := ui.ButtonBase(c.Key("sb-new-cli-agent-trigger")).Label(lbl).
		Grow(1).MinWidth(0).Height(32).Padding(0, 8, 0, 10).Gap(7).Radius(9).
		AlignItems(ui.Center).Disabled(!s.connected).Transition(p.Transition)
	if !s.connected {
		trigger.Opacity(0.48).Cursor(ui.CursorNotAllowed)
	} else {
		trigger.Cursor(ui.CursorPointer)
	}
	hov := trigger.Hovered() || (s.workbench.cliMode && s.workbench.composingCLI)
	trigger.Draw(func(pt *ui.Painter, r ui.Rect) {
		drawAtelierPrimaryCTA(pt, r, p, 9, hov)
	})
	trigger.Children(func() {
		ui.Icon(c, kubai.Plus()).FontSize(14.5).TextColor(ctaIconFg).Shrink(0)
		ui.Text(c, lbl).FontSize(12.5).FontWeight(600).TextColor(ctaFg).
			SingleLine().Ellipsis("…").MinWidth(0).Grow(1)
		nebulaKbd(c, shortcut("N"), kbdFg, kbdBd)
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
	tabs := s.workbench.ternStatus.Tabs
	zh := s.isZH()

	ui.Row(c.Key("sb-cli-hdr")).FillWidth().Padding(8, 10, 4, 12).Gap(3).AlignItems(ui.Center).Shrink(0).Children(func() {
		lbl := "Terminals"
		if zh {
			lbl = "终端会话"
		}
		ui.Text(c.Key("sb-cli-count"), fmt.Sprintf("%s · %d", lbl, len(tabs))).
			FontSize(11).FontWeight(620).FontFeatures("tnum").TextColor(p.TextSubtle).Grow(1).SingleLine()

		shellTip := "Quick local shell"
		if zh {
			shellTip = "快速打开本地 Shell"
		}
		shellBtn := ui.ButtonBase(c.Key("sb-cli-quick-shell")).Label(shellTip).
			Size(22, 22).Radius(6).Center().Disabled(!s.connected).Transition(p.Transition)
		if !s.connected {
			shellBtn.Opacity(0.45).Cursor(ui.CursorNotAllowed)
		} else {
			shellBtn.Cursor(ui.CursorPointer)
			if shellBtn.Hovered() {
				shellBtn.Background(p.SurfaceHover)
			}
		}
		shellBtn.Children(func() {
			fg := p.TextSubtle
			if shellBtn.Hovered() && s.connected {
				fg = p.Text
			}
			ui.Icon(c, kubai.Terminal()).FontSize(11.5).TextColor(fg)
		}).OnClick(func() {
			s.spawnTernAgentTab("shell", "", "")
		})
		overlay.Tooltip(c, shellBtn, shellTip, overlay.TooltipProps{})

		cfgTip := "CLI Terminal & Shell settings"
		if zh {
			cfgTip = "终端与 Shell 设置"
		}
		cfgBtn := ui.ButtonBase(c.Key("sb-cli-settings")).Label(cfgTip).
			Size(22, 22).Radius(6).Center().Cursor(ui.CursorPointer).Transition(p.Transition)
		if cfgBtn.Hovered() {
			cfgBtn.Background(p.SurfaceHover)
		}
		cfgBtn.Children(func() {
			fg := p.TextSubtle
			if cfgBtn.Hovered() {
				fg = p.Text
			}
			ui.Icon(c, kubai.SlidersHorizontal()).FontSize(11.5).TextColor(fg)
		}).OnClick(func() {
			s.openSettings(9, "")
		})
		overlay.Tooltip(c, cfgBtn, cfgTip, overlay.TooltipProps{})

		refTip := "Refresh"
		if zh {
			refTip = "刷新终端列表"
		}
		refBtn := ui.ButtonBase(c.Key("sb-cli-refresh")).Label(refTip).
			Size(22, 22).Radius(6).Center().Cursor(ui.CursorPointer).Transition(p.Transition)
		if refBtn.Hovered() {
			refBtn.Background(p.SurfaceHover)
		}
		refBtn.Children(func() {
			fg := p.TextSubtle
			if refBtn.Hovered() {
				fg = p.Text
			}
			ic := ui.Icon(c, kubai.RefreshCw()).FontSize(11.5).TextColor(fg)
			if s.workbench.ternLoading && !reduceMotion {
				ic.Rotate(ic.Loop("sb-cli-ref-spin", 850*time.Millisecond, ui.Linear) * 360)
			}
		}).OnClick(s.refreshTernStatus)
		overlay.Tooltip(c, refBtn, refTip, overlay.TooltipProps{})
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
				return
			}
			for _, tab := range tabs {
				tb := tab
				tabTitle := s.cliTabDisplayTitle(tb)
				selected := tb.BlockID == s.workbench.activeBlockID && s.workbench.mode == workbenchCLI && !s.workbench.composingCLI
				actionClicked := false

				mainBtn := ui.ButtonBase(c.Key("sb-tern-sel-" + tb.BlockID)).Label(tabTitle).
					FillWidth().Padding(7, 8, 7, 11).Gap(8).Radius(10).AlignItems(ui.Center).
					Cursor(ui.CursorPointer).Transition(rowTr)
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
					dotCol := p.TextSubtle.Alpha(0.55)
					if tb.Live {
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
		})
	})
}

func (s *desktop) taskBoardStage(c *ui.Context, p palette) {
	if s.workbench.boardLoadedProj != s.activeBoardProjectID() && !s.workbench.boardLoading {
		s.ensureBoardLoaded(false)
	}
	if s.workbench.newTaskAgent == "" {
		s.workbench.newTaskAgent = "claude"
	}
	if s.workbench.newTaskWorkflow == "" {
		s.workbench.newTaskWorkflow = "pr_merge"
	}
	if s.workbench.aiGenRuntime == "" {
		s.workbench.aiGenRuntime = "claude"
	}

	proj := s.projectFor(s.activeBoardProjectID())
	st := s.workbench.boardState

	reduceMotion := s.reduceMotion(c)
	boardRoot := ui.Column(c.Key("wb-task-board-stage")).Fill().MinWidth(0).MinHeight(0)
	boardRoot.Children(func() {
		// ── Header Bar (includes explicit ← Back button so user can always exit in 1 click) ──
		ui.Row(c).FillWidth().Height(48).Padding(0, 16).Gap(10).AlignItems(ui.Center).Shrink(0).
			BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
			s.workbenchBackButton(c, p, "board-exit-back")
			ui.Icon(c, kubai.Layers()).FontSize(16).TextColor(p.Accent).Shrink(0)
			hdrTitle := "Task Board"
			if s.isZH() {
				hdrTitle = "任务看板 (Task Board)"
			}
			ui.Text(c, hdrTitle).FontSize(14).FontWeight(650).TextColor(p.Text).SingleLine()
			if proj.Name != "" {
				display.Tag(c, proj.Name, display.TagProps{
					Icon:    kubai.GitBranch(),
					Variant: display.TagOutlined,
					Size:    ltheme.Small,
				})
			}

			subTabs := []string{"Kanban", fmt.Sprintf("GitHub Issues (%d)", len(st.Issues))}
			if s.isZH() {
				subTabs = []string{
					fmt.Sprintf("看板任务 (%d)", len(st.Items)),
					fmt.Sprintf("GitHub Issues (%d)", len(st.Issues)),
				}
			}
			action.Segmented(c.Key("board-sub-tabs"), &s.workbench.boardSubTab, subTabs, action.SegmentedProps{
				Size: ltheme.Small,
			})

			ui.Spacer(c)

			// Repo slug quick input + Sync GitHub Issues
			repoBox := ui.Row(c).Width(176).Height(28).Padding(0, 8).Gap(5).Radius(7).
				AlignItems(ui.Center).Background(p.Surface).Border(1, p.Border)
			repoBox.Children(func() {
				ui.Icon(c, kubai.Globe()).FontSize(12).TextColor(p.TextSubtle).Shrink(0)
				ui.TextInputBase(c.Key("board-repo-slug"), &s.workbench.repoSlugDraft).
					Placeholder("owner/repo").PlaceholderColor(p.TextSubtle).
					Label("GitHub owner/repo").Grow(1).MinWidth(0).FontSize(11.5).TextColor(p.Text).FocusRing(false)
			})

			syncLbl := "Sync Issues"
			if s.isZH() {
				syncLbl = "同步 GitHub"
			}
			lobeBtn(c, p, "board-sync-gh", syncLbl, btnOpts{
				Variant:  action.Default,
				Size:     ltheme.Small,
				Icon:     kubai.RefreshCw(),
				Loading:  s.workbench.boardSyncingGH,
				Disabled: !s.connected,
			}).OnClick(s.syncBoardGitHubIssues)

			aiLbl := "AI Generate"
			if s.isZH() {
				aiLbl = "调用 Agent 生成任务"
			}
			lobeBtn(c, p, "board-toggle-ai-gen", aiLbl, btnOpts{
				Variant: action.Default,
				Size:    ltheme.Small,
				Icon:    kubai.Sparkles(),
			}).OnClick(func() {
				s.workbench.aiGenOpen = !s.workbench.aiGenOpen
				if s.workbench.aiGenOpen {
					s.workbench.newTaskOpen = false
				}
			})

			addLbl := "Add Task"
			if s.isZH() {
				addLbl = "添加任务"
			}
			lobeBtn(c, p, "board-toggle-add-task", addLbl, btnOpts{
				Variant: action.Primary,
				Size:    ltheme.Small,
				Icon:    kubai.Plus(),
			}).OnClick(func() {
				s.workbench.newTaskOpen = !s.workbench.newTaskOpen
				if s.workbench.newTaskOpen {
					s.workbench.aiGenOpen = false
				}
			})
		})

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

		// ── Body: GitHub Issues List OR 4-Column Kanban (smooth directional reveal) ──
		subProg, subDir := s.localRevealAnim(c, boardRoot, "board-subtab-anim", fmt.Sprintf("sub:%d", s.workbench.boardSubTab), s.workbench.boardSubTab, 200*time.Millisecond, reduceMotion)
		subHost := ui.Column(c.Key(fmt.Sprintf("board-subtab-stage-%d", s.workbench.boardSubTab))).Grow(1).FillWidth().MinWidth(0).MinHeight(0)
		if subProg < 0.999 {
			subHost.Translate((1-subProg)*14*subDir, 0).Opacity(0.20 + 0.80*subProg)
		}
		subHost.Children(func() {
			if s.workbench.boardSubTab == 1 {
				s.renderGitHubIssuesPane(c, p, st.Issues)
				return
			}
			s.renderKanbanColumns(c, p, st.Items)
		})
	})
}

func (s *desktop) renderManualTaskComposer(c *ui.Context, p palette) {
	ui.Column(c.Key("board-manual-composer")).FillWidth().Padding(12, 16).Gap(8).Shrink(0).
		Background(p.SurfaceRaised).BorderWidth(0, 0, 1, 0).BorderColor(p.Border).Children(func() {
		ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
			titleBox := ui.Row(c).Grow(1).Height(32).Padding(0, 10).Radius(8).
				AlignItems(ui.Center).Background(p.Surface).Border(1, p.Border)
			ph := "Task title (e.g. Blackbox pixel settle test for player page)"
			if s.isZH() {
				ph = "输入任务标题（如：编写播放器切页帧耗时黑盒测试）"
			}
			titleBox.Children(func() {
				ui.TextInputBase(c.Key("board-new-title"), &s.workbench.newTaskTitle).
					Placeholder(ph).PlaceholderColor(p.TextSubtle).
					Label(ph).Grow(1).MinWidth(0).FontSize(12.5).TextColor(p.Text).FocusRing(false)
			})

			for _, rt := range []string{"claude", "codex", "agy", "pi", "dim"} {
				r := rt
				active := s.workbench.newTaskAgent == r
				pill := ui.ButtonBase(c.Key("board-new-rt-" + r)).Label(strings.ToUpper(r)).
					Height(28).Padding(0, 9).Gap(5).Radius(7).AlignItems(ui.Center).Cursor(ui.CursorPointer)
				if active {
					pill.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.45))
				} else {
					pill.Background(p.Surface).Border(1, p.BorderSubtle)
				}
				pill.Children(func() {
					runtimeLogo(c, r, 12)
					ui.Text(c, runtimeName(r)).FontSize(11.5).FontWeight(550).TextColor(p.Text).SingleLine()
				}).OnClick(func() { s.workbench.newTaskAgent = r })
			}
		})

		ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
			descBox := ui.Row(c).Grow(1).Height(32).Padding(0, 10).Radius(8).
				AlignItems(ui.Center).Background(p.Surface).Border(1, p.Border)
			dph := "Acceptance criteria / allowed files / blackbox constraints…"
			if s.isZH() {
				dph = "补充验收契约、允许访问目录或黑盒隔离说明（可选）…"
			}
			descBox.Children(func() {
				ui.TextInputBase(c.Key("board-new-desc"), &s.workbench.newTaskDesc).
					Placeholder(dph).PlaceholderColor(p.TextSubtle).
					Label(dph).Grow(1).MinWidth(0).FontSize(12).TextColor(p.Text).FocusRing(false)
			})

			saveLbl := "Create Task"
			if s.isZH() {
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
}

func (s *desktop) renderAITaskGenerator(c *ui.Context, p palette) {
	ui.Column(c.Key("board-ai-generator")).FillWidth().Padding(12, 16).Gap(8).Shrink(0).
		Background(p.SurfaceRaised).BorderWidth(0, 0, 1, 0).BorderColor(p.Border).Children(func() {
		ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
			ui.Icon(c, kubai.Sparkles()).FontSize(14).TextColor(p.Accent).Shrink(0)
			hdr := "Invoke an Agent to decompose a high-level goal into board tasks:"
			if s.isZH() {
				hdr = "调用 Agent 自动拆解生成看板任务（自动分配角色与验收条件）："
			}
			ui.Text(c, hdr).FontSize(12).FontWeight(580).TextColor(p.Text).Grow(1)

			for _, rt := range []string{"claude", "codex", "agy", "pi", "dim"} {
				r := rt
				active := s.workbench.aiGenRuntime == r
				pill := ui.ButtonBase(c.Key("board-ai-rt-" + r)).Label(strings.ToUpper(r)).
					Height(26).Padding(0, 8).Gap(4).Radius(6).AlignItems(ui.Center).Cursor(ui.CursorPointer)
				if active {
					pill.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.45))
				} else {
					pill.Background(p.Surface).Border(1, p.BorderSubtle)
				}
				pill.Children(func() {
					runtimeLogo(c, r, 11)
					ui.Text(c, runtimeName(r)).FontSize(11).TextColor(p.Text).SingleLine()
				}).OnClick(func() { s.workbench.aiGenRuntime = r })
			}
		})

		ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
			inBox := ui.Row(c).Grow(1).Height(32).Padding(0, 10).Radius(8).
				AlignItems(ui.Center).Background(p.Surface).Border(1, p.Border)
			ph := "Describe the feature, PR check, or bug to decompose…"
			if s.isZH() {
				ph = "例如：排查播放器切页卡顿，拆分为黑盒基准复现、代码修复与强模型审查三个任务…"
			}
			inBox.Children(func() {
				ui.TextInputBase(c.Key("board-ai-prompt"), &s.workbench.aiGenPrompt).
					Placeholder(ph).PlaceholderColor(p.TextSubtle).
					Label(ph).Grow(1).MinWidth(0).FontSize(12).TextColor(p.Text).FocusRing(false)
			})

			runLbl := "Generate"
			if s.isZH() {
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
}

func (s *desktop) renderGitHubIssuesPane(c *ui.Context, p palette, issues []app.GitHubIssue) {
	ui.Scroll(c.Key("board-gh-issues-scroll")).Grow(1).MinHeight(0).FillWidth().Padding(14, 16).Children(func() {
		ui.Column(c).FillWidth().Gap(8).Children(func() {
			if len(issues) == 0 {
				emptyTitle := "No GitHub Issues synced yet"
				emptyDesc := "Enter owner/repo or open a GitHub repository project and click Sync Issues."
				if s.isZH() {
					emptyTitle = "暂无已同步的 GitHub Issues"
					emptyDesc = "自动识别项目 Git 远端或手动输入 owner/repo 后，点击右上角「同步 GitHub」拉取线上 Issue。"
				}
				display.Empty(c, display.EmptyProps{
					Icon:        kubai.GitPullRequest(),
					Title:       emptyTitle,
					Description: emptyDesc,
				})
				return
			}
			for _, issue := range issues {
				iss := issue
				ui.Column(c.Key(fmt.Sprintf("gh-issue-%d", iss.Number))).FillWidth().Padding(12, 14).Gap(6).Radius(11).
					Background(p.SurfaceRaised).Border(1, p.BorderSubtle).Children(func() {
					ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
						display.Tag(c, fmt.Sprintf("#%d", iss.Number), display.TagProps{
							Color: display.TagInfo,
							Size:  ltheme.Small,
							Round: true,
						})
						ui.Text(c, iss.Title).FontSize(13).FontWeight(620).TextColor(p.Text).Grow(1).MinWidth(0).SingleLine().Ellipsis("…")
						for _, lb := range iss.Labels {
							display.Tag(c, lb, display.TagProps{Size: ltheme.Small})
						}
					})
					if body := strings.TrimSpace(iss.Body); body != "" {
						if len([]rune(body)) > 180 {
							r := []rune(body)
							body = string(r[:180]) + "…"
						}
						ui.Text(c, body).FontSize(12).LineHeight(1.42).TextColor(p.TextMuted).Selectable()
					}
					ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
						impLbl := "Import to Board"
						if s.isZH() {
							impLbl = "导入到任务看板"
						}
						lobeBtn(c, p, fmt.Sprintf("gh-import-%d", iss.Number), impLbl, btnOpts{
							Variant: action.Primary,
							Size:    ltheme.Small,
							Icon:    kubai.Plus(),
						}).OnClick(func() {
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

						if iss.URL != "" {
							openLbl := "Open on GitHub"
							if s.isZH() {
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
		{"backlog", "待处理 / Issue 池", "Backlog", p.TextMuted, "in_progress", "移入进行中"},
		{"in_progress", "进行中 (Agent CLI)", "In Progress", p.Accent, "review", "提交人工确认"},
		{"review", "待确认 / 审查", "Human Review", p.Warning, "done", "确认完成"},
		{"done", "已完成", "Done", p.Success, "", ""},
	}

	boardRow := ui.Row(c.Key("board-kanban-columns")).Grow(1).MinHeight(0).FillWidth().Padding(12, 14).Gap(10)
	boardResized := detectHostBoundsResized(boardRow, "board-kanban-columns")
	reduceMotion := s.reduceMotion(c)
	staticExempt := s.themeWave.active || boardResized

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

			ui.Column(c.Key("board-col-" + cs.id)).Grow(1).MinWidth(0).FillHeight().MinHeight(0).Radius(12).
				Background(p.Surface.Alpha(0.72)).Border(1, p.BorderSubtle).Children(func() {
				// Column Header
				ui.Row(c).FillWidth().Height(36).Padding(0, 11).Gap(6).AlignItems(ui.Center).Shrink(0).
					BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
					ui.Box(c).Size(7, 7).Radius(3.5).Background(cs.accent).Shrink(0)
					title := cs.en
					if s.isZH() {
						title = cs.zh
					}
					ui.Text(c, title).FontSize(12).FontWeight(630).TextColor(p.Text).Grow(1).SingleLine().Ellipsis("…")
					applyNumericContentTransition(
						ui.Text(c.Key("board-col-count-"+cs.id), fmt.Sprint(len(colItems))).
							FontSize(11).FontFeatures("tnum").TextColor(p.TextSubtle),
						reduceMotion, staticExempt,
					)
				})

				ui.Scroll(c.Key("board-col-scroll-" + cs.id)).Grow(1).MinHeight(0).FillWidth().Padding(8, scrollbarGutter, 8, 8).ScrollbarInsets(4, 0, 6, 0).Children(func() {
					ui.Column(c).FillWidth().Gap(8).Children(func() {
						for _, item := range colItems {
							it := item
							s.renderBoardCard(c, p, cs.id, it, len(colItems), cs.nextID, cs.nextZH, reduceMotion, staticExempt)
						}
					})
				})
			})
		}
	})
}

func (s *desktop) renderBoardCard(c *ui.Context, p palette, colID string, it app.BoardItem, colCount int, nextCol, nextLabelZH string, reduceMotion, staticExempt bool) {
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
	ui.Column(c.Key("board-card-" + colID + "-" + it.ID)).FillWidth().Padding(10, 11).Gap(6).Radius(10).
		Background(p.SurfaceRaised).Border(1, p.BorderSubtle).Transition(tr).Children(func() {
		ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
			switch it.Source {
			case "github":
				display.Tag(c, fmt.Sprintf("GH #%d", it.IssueNumber), display.TagProps{Color: display.TagInfo, Size: ltheme.Small})
			case "agent":
				display.Tag(c, "AI 拆解", display.TagProps{Color: display.TagPurple, Size: ltheme.Small})
			default:
				display.Tag(c, "人工", display.TagProps{Size: ltheme.Small})
			}
			ui.Spacer(c)
			ag := it.AssignedAgent
			if ag == "" {
				ag = "claude"
			}
			ui.Row(c).Height(20).Padding(0, 6).Gap(4).Radius(5).AlignItems(ui.Center).
				Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
				runtimeLogo(c, ag, 11)
				ui.Text(c, runtimeName(ag)).FontSize(10.5).TextColor(p.TextMuted).SingleLine()
			})
		})

		ui.Text(c, it.Title).FontSize(12.5).FontWeight(600).LineHeight(1.35).TextColor(p.Text).Selectable()
		if it.Description != "" {
			desc := it.Description
			if len([]rune(desc)) > 110 {
				r := []rune(desc)
				desc = string(r[:110]) + "…"
			}
			ui.Text(c, desc).FontSize(11.5).LineHeight(1.4).TextColor(p.TextMuted)
		}

		ui.Row(c).FillWidth().Wrap().Gap(5).AlignItems(ui.Center).Children(func() {
			if it.TernBlockID != "" {
				openCLI := "Open CLI Tab"
				if s.isZH() {
					openCLI = "去 CLI 标签确认"
				}
				lobeBtn(c, p, "card-jump-cli-"+it.ID, openCLI, btnOpts{
					Variant: action.Primary,
					Size:    ltheme.Small,
					Icon:    kubai.Terminal(),
				}).OnClick(func() {
					s.workbench.activeBlockID = it.TernBlockID
					s.setWorkbenchMode(workbenchCLI)
				})
			} else if it.Column != "done" {
				startCLI := "Start in CLI"
				if s.isZH() {
					startCLI = "启动 Agent 标签"
				}
				lobeBtn(c, p, "card-launch-cli-"+it.ID, startCLI, btnOpts{
					Variant: action.Primary,
					Size:    ltheme.Small,
					Icon:    kubai.Play(),
				}).OnClick(func() {
					s.launchBoardTaskInCLI(it.ID, it.AssignedAgent)
				})
			}

			if nextCol != "" {
				mvLbl := "Advance"
				if s.isZH() && nextLabelZH != "" {
					mvLbl = nextLabelZH
				}
				lobeBtn(c, p, "card-next-"+it.ID, mvLbl, btnOpts{
					Variant: action.Default,
					Size:    ltheme.Small,
					Icon:    kubai.ArrowRight(),
				}).OnClick(func() {
					if s.writes == nil {
						for i := range s.workbench.boardState.Items {
							if s.workbench.boardState.Items[i].ID == it.ID {
								s.workbench.boardState.Items[i].Column = nextCol
							}
						}
						return
					}
					var out app.BoardState
					s.callQuiet("board.update", app.BoardUpdateParams{ID: it.ID, Column: nextCol}, &out, func(err error) {
						if err == nil {
							s.workbench.boardState = out
						}
					})
				})
			}

			ui.Spacer(c)
			delBtn := ui.ButtonBase(c.Key("card-del-" + it.ID)).Label("Delete").Size(22, 22).Radius(6).Center().Cursor(ui.CursorPointer)
			if delBtn.Hovered() {
				delBtn.Background(p.SurfaceHover)
			}
			delBtn.Children(func() {
				ui.Icon(c, kubai.Trash2()).FontSize(12).TextColor(p.TextSubtle)
			}).OnClick(func() {
				if s.writes == nil {
					return
				}
				var out app.BoardState
				s.callQuiet("board.delete", app.BoardDeleteParams{ID: it.ID}, &out, func(err error) {
					if err == nil {
						s.workbench.boardState = out
					}
				})
			})
		})
	})
}
