package ui

import (
	"context"
	"fmt"
	"path"
	"strings"
	"time"

	"github.com/egoist/mygo/ui"
	"github.com/egoist/mygo/ui/editor"
	"github.com/lobehub/lobe-mygo/pkg/overlay"

	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"
	"kephal/internal/workspace"
)

const gitLogPageSize = 120

// gitLogInlineMode identifies which inline sub-form is open inside the Commit Details card.
type gitLogInlineMode string

const (
	gitLogInlineNone      gitLogInlineMode = ""
	gitLogInlineNewBranch gitLogInlineMode = "new_branch"
	gitLogInlineNewTag    gitLogInlineMode = "new_tag"
	gitLogInlineAmend     gitLogInlineMode = "amend"
	gitLogInlineReset     gitLogInlineMode = "reset"
)

// gitLogBranchPromptMode identifies an inline input form inside the left Branches pane.
type gitLogBranchPromptMode string

const (
	gitLogBranchPromptNone   gitLogBranchPromptMode = ""
	gitLogBranchPromptCreate gitLogBranchPromptMode = "create"
	gitLogBranchPromptRename gitLogBranchPromptMode = "rename"
)

// gitLogPanelState holds per-session Git Log state for the IntelliJ git4idea-inspired
// bottom drawer (Branches tree + virtualized Commit Graph table + Commit Details & File Diff).
type gitLogPanelState struct {
	initialized     bool
	loaded          bool
	loading         bool
	loadingMore     bool
	isGit           bool
	targetKey       string
	currentBranch   string
	headHash        string
	detached        bool
	upstream        string
	ahead           int
	behind          int
	branchFilter    string // "" = all branches, "HEAD" = current branch, or specific branch/ref name
	search          string
	lastSentSearch  string
	searchTimer     *time.Timer
	firstParent     bool
	showBranches    bool
	showDetails     bool
	localCollapsed  bool
	remoteCollapsed bool
	commits         []workspace.GitCommitInfo
	graphRows       []gitGraphRow
	graphMaxCols    int
	hasMore         bool
	branches        []workspace.GitBranchInfo
	branchesLoaded  bool
	errMsg          string
	gen             uint64
	loadCancel      context.CancelFunc

	// Active mutation / remote sync indicator ("fetch", "pull", "push", "cherry_pick", etc.)
	actionBusy string

	// Branches pane popover & inline create/rename form state
	branchMenuTarget   string
	branchPromptMode   gitLogBranchPromptMode
	branchPromptSource string // base branch/ref for create, or old branch name for rename
	branchPromptDraft  string
	branchPromptFocus  bool

	// Selected commit + CommitDetailsPanel + VcsLogChangesBrowser state
	selectedHash  string
	detail        *workspace.GitCommitDetail
	detailCache   map[string]*workspace.GitCommitDetail
	detailLoading bool
	detailErr     string
	detailGen     uint64
	detailCancel  context.CancelFunc

	// Commit Details popover & inline forms (New Branch / New Tag / Edit Message / Reset Mode)
	commitMenuOpen  bool
	inlineMode      gitLogInlineMode
	inlineDraft     string
	inlineFocus     bool
	inlineResetMode string // "soft" | "mixed" | "hard"

	// Selected changed file diff preview inside Commit Details
	diffFilePath    string
	diffFileOldPath string
	diffState       *editor.DiffState
	diffBinary      bool
	diffLoading     bool
	diffErr         string
	diffGen         uint64
	diffCancel      context.CancelFunc

	// Virtualized list states
	commitList ui.ListState
	filesList  ui.ListState
}

func (gl *gitLogPanelState) ensureDefaults() {
	if gl.initialized {
		return
	}
	gl.initialized = true
	gl.isGit = true
	gl.showBranches = true
	gl.showDetails = true
	gl.inlineResetMode = "mixed"
}

func (gl *gitLogPanelState) rebuildGraph() {
	gl.graphRows = buildGitGraph(gl.commits)
	maxCols := 1
	for _, r := range gl.graphRows {
		if r.MaxCols > maxCols {
			maxCols = r.MaxCols
		}
	}
	gl.graphMaxCols = maxCols
}

func (gl *gitLogPanelState) clearDiff() {
	if gl.diffCancel != nil {
		gl.diffCancel()
		gl.diffCancel = nil
	}
	gl.diffFilePath = ""
	gl.diffFileOldPath = ""
	gl.diffState = nil
	gl.diffBinary = false
	gl.diffLoading = false
	gl.diffErr = ""
}

func (gl *gitLogPanelState) closeInlineForms() {
	gl.inlineMode = gitLogInlineNone
	gl.inlineDraft = ""
	gl.inlineFocus = false
	gl.commitMenuOpen = false
}

func (gl *gitLogPanelState) invalidateCaches() {
	gl.detailCache = nil
}

func (gl *gitLogPanelState) cancelDetailLoad() {
	if gl.detailCancel != nil {
		gl.detailCancel()
		gl.detailCancel = nil
	}
	gl.detailGen++
	gl.detailLoading = false
}

func (s *desktop) ensureGitLogLoaded(t domain.Thread, force bool) {
	if t.ID == "" {
		return
	}
	pv := s.panel(t.ID)
	gl := &pv.gitLog
	gl.ensureDefaults()
	targetKey := "thread:" + t.ID + ":" + strings.TrimSpace(t.Worktree)
	// Never cancel & restart an in-flight load on subsequent animation/spinner frames!
	if !force && (gl.loaded || gl.loading) && gl.targetKey == targetKey {
		return
	}
	if gl.targetKey != targetKey {
		gl.targetKey = targetKey
		gl.loaded = false
		gl.loading = false
		gl.commits = nil
		gl.graphRows = nil
		gl.graphMaxCols = 1
		gl.selectedHash = ""
		gl.cancelDetailLoad()
		gl.detail = nil
		gl.detailCache = nil
		gl.detailErr = ""
		gl.branchMenuTarget = ""
		gl.branchPromptMode = gitLogBranchPromptNone
		gl.closeInlineForms()
		gl.clearDiff()
	}
	if force && gl.loading && gl.targetKey == targetKey && !gl.loaded {
		// Already performing initial load for this exact target; let it finish rather than discarding it.
		return
	}
	s.loadGitLog(t, false)
}

func (s *desktop) loadGitLog(t domain.Thread, appendPage bool) {
	if t.ID == "" {
		return
	}
	pv := s.panel(t.ID)
	gl := &pv.gitLog
	gl.ensureDefaults()
	if s.ctx == nil || !s.connected {
		gl.loading = false
		gl.loadingMore = false
		return
	}
	if appendPage && (gl.loading || gl.loadingMore || !gl.hasMore) {
		return
	}
	skip := 0
	if appendPage {
		skip = len(gl.commits)
		gl.loadingMore = true
	} else {
		gl.loading = true
		gl.loadingMore = false
	}
	gl.errMsg = ""
	gl.gen++
	gen := gl.gen
	if gl.loadCancel != nil {
		gl.loadCancel()
	}
	ctx, cancel := context.WithTimeout(s.ctx, 15*time.Second)
	gl.loadCancel = cancel
	threadID, projectID := t.ID, t.ProjectID
	branchFilter := gl.branchFilter
	query := strings.TrimSpace(gl.search)
	gl.lastSentSearch = query
	firstParent := gl.firstParent
	includeBranches := !appendPage

	go func() {
		defer cancel()
		var res workspace.GitLogResult
		err := s.client.Call(ctx, "git.log", "", app.GitLogParams{
			ThreadID:        threadID,
			ProjectID:       projectID,
			Branch:          branchFilter,
			Query:           query,
			FirstParent:     firstParent,
			IncludeBranches: includeBranches,
			Limit:           gitLogPageSize,
			Skip:            skip,
		}, &res)
		s.post(func() {
			if s.panels[threadID] != pv || gen != gl.gen {
				return
			}
			gl.loadCancel = nil
			gl.loading = false
			gl.loadingMore = false
			gl.loaded = true
			if err != nil {
				gl.errMsg = err.Error()
				return
			}
			gl.isGit = res.IsGit
			gl.currentBranch = res.CurrentBranch
			gl.headHash = res.HeadHash
			gl.detached = res.Detached
			gl.upstream = res.Upstream
			gl.ahead = res.Ahead
			gl.behind = res.Behind
			gl.hasMore = res.HasMore
			if includeBranches {
				gl.branches = res.Branches
				gl.branchesLoaded = true
			}
			if appendPage {
				gl.commits = append(gl.commits, res.Commits...)
			} else {
				gl.commits = res.Commits
			}
			gl.rebuildGraph()

			if !appendPage {
				stillVisible := false
				if gl.selectedHash != "" {
					for _, cm := range gl.commits {
						if cm.Hash == gl.selectedHash {
							stillVisible = true
							break
						}
					}
				}
				if !stillVisible {
					if len(gl.commits) > 0 {
						s.selectGitLogCommit(t, gl.commits[0].Hash)
					} else {
						gl.selectedHash = ""
						gl.cancelDetailLoad()
						gl.detail = nil
						gl.detailErr = ""
						gl.clearDiff()
					}
				} else if gl.selectedHash != "" && (gl.detail == nil || gl.detail.Hash != gl.selectedHash) {
					s.loadGitCommitDetail(t, gl.selectedHash)
				}
			}
		})
	}()
}

func (s *desktop) selectGitLogCommit(t domain.Thread, hash string) {
	if t.ID == "" || hash == "" {
		return
	}
	pv := s.panel(t.ID)
	gl := &pv.gitLog
	if gl.selectedHash == hash && gl.detail != nil && gl.detail.Hash == hash {
		return
	}
	gl.selectedHash = hash
	gl.cancelDetailLoad()
	gl.closeInlineForms()
	gl.clearDiff()
	if cached := gl.detailCache[hash]; cached != nil {
		gl.detail = cached
		gl.detailLoading = false
		gl.detailErr = ""
		return
	}
	s.loadGitCommitDetail(t, hash)
}

func (s *desktop) loadGitCommitDetail(t domain.Thread, hash string) {
	if t.ID == "" || hash == "" {
		return
	}
	pv := s.panel(t.ID)
	gl := &pv.gitLog
	if cached := gl.detailCache[hash]; cached != nil {
		gl.detail = cached
		gl.detailLoading = false
		gl.detailErr = ""
		return
	}
	if s.ctx == nil || !s.connected {
		gl.detailLoading = false
		return
	}
	gl.detailLoading = true
	gl.detailErr = ""
	if gl.detailCancel != nil {
		gl.detailCancel()
	}
	ctx, cancel := context.WithTimeout(s.ctx, 15*time.Second)
	gl.detailCancel = cancel
	gl.detailGen++
	gen := gl.detailGen
	threadID, projectID := t.ID, t.ProjectID
	go func() {
		defer cancel()
		var detail workspace.GitCommitDetail
		err := s.client.Call(ctx, "git.commit.detail", "", app.GitCommitDetailParams{
			ThreadID:  threadID,
			ProjectID: projectID,
			Hash:      hash,
		}, &detail)
		s.post(func() {
			if s.panels[threadID] != pv || gen != gl.detailGen || gl.selectedHash != hash {
				return
			}
			gl.detailCancel = nil
			gl.detailLoading = false
			if err != nil {
				gl.detailErr = err.Error()
				return
			}
			cp := detail
			gl.detail = &cp
			if gl.detailCache == nil {
				gl.detailCache = make(map[string]*workspace.GitCommitDetail, 16)
			}
			if len(gl.detailCache) >= 64 {
				clear(gl.detailCache)
			}
			gl.detailCache[hash] = &cp
		})
	}()
}

func (s *desktop) openGitCommitFileDiff(t domain.Thread, hash string, f workspace.GitCommitFile) {
	if t.ID == "" || hash == "" || f.Path == "" {
		return
	}
	pv := s.panel(t.ID)
	gl := &pv.gitLog
	gl.clearDiff()
	gl.diffFilePath = f.Path
	gl.diffFileOldPath = f.OldPath
	gl.diffGen++
	gen := gl.diffGen
	if s.ctx == nil || !s.connected {
		return
	}
	gl.diffLoading = true
	ctx, cancel := context.WithCancel(s.ctx)
	gl.diffCancel = cancel
	threadID, projectID := t.ID, t.ProjectID
	go func() {
		defer cancel()
		var fd workspace.FileDiff
		err := s.client.Call(ctx, "git.commit.diff", "", app.GitCommitDiffParams{
			ThreadID:  threadID,
			ProjectID: projectID,
			Hash:      hash,
			Path:      f.Path,
			OldPath:   f.OldPath,
		}, &fd)
		if ctx.Err() != nil {
			return
		}
		var ds *editor.DiffState
		if err == nil && !fd.Binary {
			oldBuf, newBuf := editor.NewBuffer(fd.Before), editor.NewBuffer(fd.After)
			lang := editor.LanguageFor(fd.Path)
			oldBuf.SetLanguage(lang)
			newBuf.SetLanguage(lang)
			ds = &editor.DiffState{Old: oldBuf, New: newBuf, Font: ui.Font{Size: 12.5}, Wrap: true}
		}
		s.post(func() {
			if s.panels[threadID] != pv || gen != gl.diffGen || gl.diffFilePath != f.Path {
				return
			}
			gl.diffCancel = nil
			gl.diffLoading = false
			if err != nil {
				gl.diffErr = err.Error()
				return
			}
			gl.diffBinary = fd.Binary
			gl.diffState = ds
		})
	}()
}

func (s *desktop) scheduleGitLogSearch(t domain.Thread) {
	pv := s.panel(t.ID)
	gl := &pv.gitLog
	if gl.searchTimer != nil {
		gl.searchTimer.Stop()
		gl.searchTimer = nil
	}
	if s.ctx == nil || !s.connected {
		return
	}
	threadCopy := t
	gl.searchTimer = time.AfterFunc(160*time.Millisecond, func() {
		s.post(func() {
			if s.panels[threadCopy.ID] != pv {
				return
			}
			if strings.TrimSpace(gl.search) == gl.lastSentSearch {
				return
			}
			s.loadGitLog(threadCopy, false)
		})
	})
}

// runGitLogAction executes a JetBrains git4idea-style repository, branch, or commit operation.
// Remote sync ops (fetch/push) run outside the backend mutation mutex via git.sync so they
// never block concurrent agent runs; local history/ref ops run through git.action.
func (s *desktop) runGitLogAction(t domain.Thread, params app.GitActionParams, successToast string) {
	if t.ID == "" {
		return
	}
	pv := s.panel(t.ID)
	gl := &pv.gitLog
	if gl.actionBusy != "" {
		return
	}
	params.ThreadID = t.ID
	params.ProjectID = t.ProjectID
	gl.actionBusy = params.Action
	gl.branchMenuTarget = ""
	gl.closeInlineForms()

	finish := func(res app.GitActionResult, err error) {
		gl.actionBusy = ""
		if err != nil {
			s.pushErrorToast(err.Error())
			s.loadChanges(true)
			return
		}
		if res.Branch != "" {
			gl.currentBranch = res.Branch
			gl.detached = res.Detached
			s.applyLocalBranchSync(t.ID, t.ProjectID, res.Branch)
		}
		if successToast != "" {
			s.pushSaveToast(successToast)
		} else if res.Summary != "" {
			s.pushSaveToast(res.Summary)
		}
		gl.invalidateCaches()
		gl.detail = nil
		if params.Action == "delete_branch" && gl.branchFilter == params.Target {
			gl.branchFilter = ""
		} else if params.Action == "rename_branch" && gl.branchFilter == params.Target {
			gl.branchFilter = params.NewName
		}
		s.loadChanges(true)
		s.loadGitLog(t, false)
		if s.topBranch.targetKey != "" {
			s.refreshTopbarBranches(s.topBranch.threadID, s.topBranch.projectID, s.topBranch.targetKey, true)
		}
	}

	// Offline / test mode without IPC write queue
	if s.writes == nil && (s.ctx == nil || !s.connected) {
		finish(app.GitActionResult{Branch: gl.currentBranch, Summary: successToast}, nil)
		return
	}

	if params.Action == "fetch" || params.Action == "push" {
		if s.ctx == nil || !s.connected {
			finish(app.GitActionResult{}, nil)
			return
		}
		go func() {
			var res app.GitActionResult
			err := s.client.Call(s.ctx, "git.sync", "", params, &res)
			s.post(func() {
				if s.panels[t.ID] != pv {
					return
				}
				finish(res, err)
			})
		}()
		return
	}

	var res app.GitActionResult
	s.call("git.action", params, &res, func(err error) {
		if s.panels[t.ID] != pv {
			return
		}
		finish(res, err)
	})
}

// refreshActiveGitLog reloads the Git Log drawer for the current thread if it is open or already loaded.
func (s *desktop) refreshActiveGitLog() {
	t, ok := s.current()
	if !ok || t.ID == "" {
		return
	}
	pv := s.panel(t.ID)
	if !s.prefs.ShowChecks && !pv.gitLog.loaded {
		return
	}
	pv.gitLog.invalidateCaches()
	pv.gitLog.branchesLoaded = false
	s.loadGitLog(t, false)
}

// gitLogGlassSurfaceColors returns design.md §4.1-4.3 compliant surface fills for the bottom
// Git Log drawer: transparent over atelier-main-island's optical glass when transparency is
// active, switching cleanly to PanelOpaque under ReduceTransparency or GlassLevel == 0.
func gitLogGlassSurfaceColors(c *ui.Context, p palette) (rootBg, sideWash, hdrBase ui.Color, useGlass bool) {
	reduceTransp := c.Preferences().ReduceTransparency
	useGlass = p.Nebula && !reduceTransp && p.GlassLevel > 0.01
	if !useGlass {
		return p.PanelOpaque, p.Surface, p.Toolbar, false
	}
	hdrBase = p.Canvas
	switch {
	case p.Mono:
		hdrBase = p.Canvas
	case p.Spring:
		if p.Dark {
			hdrBase = ui.Hex("#171E32")
		} else {
			hdrBase = ui.Hex("#FCFBF8")
		}
	case p.Nebula:
		if p.Dark {
			hdrBase = ui.Hex("#120F28")
		} else {
			hdrBase = ui.Hex("#FFFFFF")
		}
	}
	if p.Dark {
		sideWash = ui.RGBA(255, 255, 255, 0.025)
	} else {
		sideWash = p.Surface.Alpha(0.30)
	}
	return ui.Transparent, sideWash, hdrBase, true
}

func (s *desktop) gitLogBottomDrawer(c *ui.Context, p palette, t domain.Thread, compact bool) {
	pv := s.panel(t.ID)
	gl := &pv.gitLog
	gl.ensureDefaults()
	s.ensureGitLogLoaded(t, false)
	if len(gl.commits) != len(gl.graphRows) {
		gl.rebuildGraph()
	}

	proj := s.projectFor(t.ProjectID)
	threadID, projectID, targetKey, _ := s.topbarGitTarget(t, true, proj)
	reduceMotion := s.reduceMotion(c)

	branches := gl.branches
	if len(branches) == 0 && s.topBranch.targetKey == targetKey && len(s.topBranch.branches) > 0 {
		branches = s.topBranch.branches
	}
	curBranch := strings.TrimSpace(gl.currentBranch)
	if curBranch == "" {
		curBranch = strings.TrimSpace(displayThreadBranch(t, proj))
	}

	rootBg, sideWash, hdrBase, useGlass := gitLogGlassSurfaceColors(c, p)

	container := ui.Column(c.Key("bottom-gitlog-" + t.ID)).FillWidth().MinWidth(0).MinHeight(0).Clip().
		Background(rootBg)
	if !compact {
		container.Fill()
	}

	availW := container.Bounds().W
	if availW <= 1 && s.bottomDrawerAvailW > 1 {
		availW = s.bottomDrawerAvailW
	}
	if availW <= 1 {
		winW, _ := c.Size()
		availW = winW - 280
		if availW < 420 {
			availW = 420
		}
	}

	container.Children(func() {
		// Top 2px etched glass structural divider matching design.md §5.2
		sidebarEtchedDivider(c, p, "gitlog-top-etched-"+t.ID)

		// 1. design.md-aligned Translucent Glass Toolbar with IntelliJ Filter + Remote Sync Actions
		s.renderGitLogToolbar(c, p, t, gl, curBranch, hdrBase, useGlass, availW, compact, reduceMotion)

		if !gl.isGit && gl.loaded {
			ui.Column(c.Key("gitlog-not-git")).Grow(1).FillWidth().MinHeight(120).Center().Gap(8).Padding(16).Children(func() {
				ui.Icon(c, kubai.FolderGit2()).FontSize(22).TextColor(p.TextSubtle)
				ui.Text(c, s.tr("Not a Git repository")).FontSize(13).FontWeight(580).TextColor(p.TextMuted)
				ui.Text(c, s.tr("Initialize or open a Git repository to browse branch commit history.")).
					FontSize(11.5).TextColor(p.TextSubtle).TextAlign(ui.Center)
			})
			return
		}

		// 2. Responsive 3-Pane Body: [Branches Tree] | [Commit Graph Table] | [Commit Details & Files / Diff]
		showLeft := !compact && gl.showBranches && availW >= 680
		showRight := !compact && gl.showDetails && gl.selectedHash != "" && availW >= 540
		leftW := float32(0)
		if showLeft {
			leftW = 166
		}
		rightW := float32(0)
		if showRight {
			if gl.diffFilePath != "" {
				rightW = clampF32(availW*0.45, 310, 500)
			} else {
				rightW = clampF32(availW*0.33, 276, 368)
			}
			if availW-leftW-rightW < 300 {
				if showLeft && availW-rightW >= 300 {
					showLeft = false
					leftW = 0
				} else {
					rightW = max(float32(236), availW-leftW-300)
				}
			}
		}
		centerW := max(float32(240), availW-leftW-rightW)

		body := ui.Row(c.Key("gitlog-body-" + t.ID)).Grow(1).FillWidth().MinWidth(0).MinHeight(0).Clip()
		body.Children(func() {
			if showLeft {
				s.renderGitLogBranchesPane(c, p, t, gl, branches, curBranch, sideWash, threadID, projectID, targetKey, leftW)
			}
			s.renderGitLogGraphTable(c, p, t, gl, centerW, compact, reduceMotion)
			if showRight {
				s.renderGitLogDetailsPane(c, p, t, gl, sideWash, threadID, projectID, targetKey, rightW, reduceMotion)
			}
		})
	})
}

func (s *desktop) renderGitLogToolbar(
	c *ui.Context,
	p palette,
	t domain.Thread,
	gl *gitLogPanelState,
	curBranch string,
	hdrBase ui.Color,
	useGlass bool,
	availW float32,
	compact bool,
	reduceMotion bool,
) {
	tb := ui.Row(c.Key("gitlog-toolbar-"+t.ID)).FillWidth().MinWidth(0).Height(38).Padding(0, 12).Gap(6).
		AlignItems(ui.Center).Shrink(0).
		BorderWidth(0, 0, 1, 0).BorderColor(sidebarSectionDividerColor(p))
	if useGlass {
		hdrMat := translucentGlassMaterial(p, hdrBase, 0.22, 0.22)
		hdrMat.SheenTop = ui.Transparent
		hdrMat.SpecEdge = ui.Transparent
		tb.Material(hdrMat)
	} else {
		tb.Background(p.Toolbar)
	}

	tb.Children(func() {
		// Branches tree toggle (IntelliJ Git Log left pane toggle)
		if !compact {
			brToggle := toolbarIconBtn(c, p, "gitlog-toggle-branches", s.tr("Branches panel"), "", kubai.PanelLeft(), gl.showBranches, false)
			brToggle.OnClick(func() {
				gl.showBranches = !gl.showBranches
			})
		}

		// Scope selector: [All branches | Current branch] elastic pill, or dismissible active branch chip.
		isCustomBranch := gl.branchFilter != "" && gl.branchFilter != "--all" && gl.branchFilter != "HEAD"
		if isCustomBranch {
			chip := ui.Row(c.Key("gitlog-branch-chip")).Height(26).Padding(0, 6, 0, 8).Gap(5).Radius(radiusControl).
				AlignItems(ui.Center).Shrink(0).
				Background(p.Primary.Alpha(0.12)).Border(1, p.Primary.Alpha(0.32))
			chip.Children(func() {
				ui.Icon(c, kubai.GitBranch()).FontSize(11).TextColor(p.Primary).Shrink(0)
				ui.Text(c, gl.branchFilter).Font(p.CodeFont).FontSize(11.5).FontWeight(580).
					TextColor(p.Primary).SingleLine().Ellipsis("…").MaxWidth(144)
				clr := ui.ButtonBase(c.Key("gitlog-branch-chip-clr")).Label(s.tr("Show all branches")).
					Size(17, 17).Radius(8.5).Center().Cursor(ui.CursorPointer)
				s.consumeBottomDrawerFocusInside(clr)
				if clr.Hovered() {
					clr.Background(p.Primary.Alpha(0.18))
				}
				clr.Children(func() {
					ui.Icon(c, kubai.X()).FontSize(10).TextColor(p.Primary)
				}).OnClick(func() {
					gl.branchFilter = ""
					s.loadGitLog(t, false)
				})
			})
		} else {
			trackBg, trackBorder := glassChoiceTrackColors(p)
			scopeTrack := ui.Row(c.Key("gitlog-scope-track")).Height(28).Padding(2, 2).Gap(2).Radius(999).
				AlignItems(ui.Center).Shrink(0).Background(trackBg).Border(1, trackBorder)
			var scopeItems []elasticPillItem
			var scopeGlide bool
			paintScopePill := func(pt *ui.Painter, pr ui.Rect, alpha float32) {
				paintLiquidActivePill(pt, pr, pr.H/2, p, alpha)
			}
			isCurrentOnly := gl.branchFilter == "HEAD"
			scopeTrack.Children(func() {
				allBtn := ui.ButtonBase(c.Key("gitlog-scope-all")).Label(s.tr("All branches")).AccessSelected(!isCurrentOnly).
					Height(24).Padding(0, 8.5).Radius(12).AlignItems(ui.Center).Shrink(0).Cursor(ui.CursorPointer)
				scopeItems = append(scopeItems, elasticPillItem{Key: "all", El: allBtn})
				allFg := p.TextMuted
				if !isCurrentOnly {
					paintElasticPillFallback(allBtn, &scopeGlide, 0, paintScopePill)
					allFg = p.Text
					s.consumeBottomDrawerFocusInside(allBtn)
				} else if allBtn.Hovered() {
					allBtn.Background(settingsGlassHoverBg(p))
					allFg = p.Text
				}
				allBtn.Children(func() {
					ui.Text(c, s.tr("All branches")).FontSize(11.5).FontWeight(560).TextColor(allFg).SingleLine()
				}).OnClick(func() {
					if !isCurrentOnly {
						return
					}
					gl.branchFilter = ""
					s.loadGitLog(t, false)
				})

				curLabel := s.tr("Current branch")
				if curBranch != "" && !compact {
					curLabel = curBranch
				}
				curBtn := ui.ButtonBase(c.Key("gitlog-scope-head")).Label(s.tr("Current branch")).AccessSelected(isCurrentOnly).
					Height(24).Padding(0, 8.5).Gap(4).Radius(12).AlignItems(ui.Center).Shrink(0).Cursor(ui.CursorPointer)
				scopeItems = append(scopeItems, elasticPillItem{Key: "head", El: curBtn})
				curFg := p.TextMuted
				if isCurrentOnly {
					paintElasticPillFallback(curBtn, &scopeGlide, 0, paintScopePill)
					curFg = p.Text
					s.consumeBottomDrawerFocusInside(curBtn)
				} else if curBtn.Hovered() {
					curBtn.Background(settingsGlassHoverBg(p))
					curFg = p.Text
				}
				curBtn.Children(func() {
					ui.Icon(c, kubai.GitBranch()).FontSize(11).TextColor(curFg).Shrink(0)
					ui.Text(c, curLabel).FontSize(11.5).FontWeight(560).TextColor(curFg).
						SingleLine().Ellipsis("…").MaxWidth(108)
				}).OnClick(func() {
					if isCurrentOnly {
						return
					}
					gl.branchFilter = "HEAD"
					s.loadGitLog(t, false)
				})
			})
			activeScope := "all"
			if isCurrentOnly {
				activeScope = "head"
			}
			snap := attachElasticPill(scopeTrack, "gitlog-scope-"+t.ID, activeScope, scopeItems, elasticPillOpts{
				Axis:            elasticPillHorizontal,
				MaxCrossSqueeze: 0.14,
				ReduceMotion:    reduceMotion,
				Instant:         p.Transition.Duration < 0 || s.themeWave.active,
			}, paintScopePill)
			scopeGlide = snap.Active
		}

		// Inline Search box (radiusControl = 8, matches design.md §5.1)
		searchW := float32(196)
		if compact || availW < 780 {
			searchW = 142
		}
		searchBox := ui.Row(c.Key("gitlog-search-box")).Width(searchW).Height(28).
			Padding(0, 8).Gap(5).AlignItems(ui.Center).Shrink(1).MinWidth(104)
		styleGlassField(searchBox, p, false)
		searchBox.Children(func() {
			ui.Icon(c, kubai.Search()).FontSize(12).TextColor(p.TextSubtle).Shrink(0)
			prevSearch := gl.search
			in := glassTextInput(c.Key("gitlog-search-in-"+t.ID), p, &gl.search).
				Placeholder(s.tr("Filter commits, author, hash…")).PlaceholderColor(p.TextSubtle).
				Label(s.tr("Filter commits")).Grow(1).MinWidth(0).
				FontSize(11.5).TextColor(p.Text).FocusRing(false)
			in.OnTextKey(func(tk ui.TextKey) bool {
				switch tk.Key {
				case ui.KeyEnter:
					if gl.searchTimer != nil {
						gl.searchTimer.Stop()
						gl.searchTimer = nil
					}
					s.loadGitLog(t, false)
					return true
				case ui.KeyEscape:
					if gl.search != "" {
						gl.search = ""
						s.loadGitLog(t, false)
						return true
					}
				}
				return false
			})
			if gl.search != prevSearch {
				s.scheduleGitLogSearch(t)
			}
			if gl.search != "" {
				clr := ui.ButtonBase(c.Key("gitlog-search-clr")).Label(s.tr("Clear search")).
					Size(16, 16).Radius(8).Center().Shrink(0).Cursor(ui.CursorPointer)
				if clr.Hovered() {
					clr.Background(p.SurfaceHover)
				}
				clr.Children(func() {
					ui.Icon(c, kubai.X()).FontSize(10).TextColor(p.TextMuted)
				}).OnClick(func() {
					gl.search = ""
					if gl.searchTimer != nil {
						gl.searchTimer.Stop()
						gl.searchTimer = nil
					}
					s.loadGitLog(t, false)
				})
			}
		})

		// First-parent filter button (IntelliJ "Show First Parent")
		if !compact {
			fpBtn := toolbarIconBtn(c, p, "gitlog-first-parent", s.tr("First-parent commits only"), "", kubai.ListFilter(), gl.firstParent, false)
			fpBtn.OnClick(func() {
				gl.firstParent = !gl.firstParent
				s.loadGitLog(t, false)
			})
		}

		ui.Spacer(c)

		// JetBrains Remote Sync Action Cluster: Fetch · Pull (↓N) · Push (↑N)
		if !compact && gl.isGit && availW >= 620 {
			busy := gl.actionBusy != ""
			renderSyncBtn := func(key, tip, act string, icon *ui.SVG, count int, prefix string, accent bool) {
				isThisBusy := gl.actionBusy == act
				btn := ui.ButtonBase(c.Key(key)).Label(tip).
					Height(26).Padding(0, 7).Gap(4).Radius(radiusControl).AlignItems(ui.Center).Shrink(0).
					Disabled(busy).Transition(p.Transition)
				if busy && !isThisBusy {
					btn.Opacity(0.55).Cursor(ui.CursorNotAllowed)
				} else {
					btn.Cursor(ui.CursorPointer)
				}
				fg := p.TextMuted
				if accent && count > 0 {
					btn.Background(p.Primary.Alpha(0.12)).Border(1, p.Primary.Alpha(0.30))
					fg = p.Primary
				} else if btn.Hovered() && !busy {
					btn.Background(p.SurfaceHover)
					fg = p.Text
				}
				btn.Children(func() {
					if isThisBusy {
						paintSpinningIcon(c, key+"-spin", kubai.LoaderCircle(), 12.5, 12.5, p.Primary, time.Second, reduceMotion)
					} else {
						ui.Icon(c, icon).FontSize(12.5).TextColor(fg).Shrink(0)
					}
					if count > 0 {
						ui.Text(c, fmt.Sprintf("%s%d", prefix, count)).FontSize(11).FontWeight(600).
							FontFeatures("tnum").TextColor(fg).SingleLine()
					}
				}).OnClick(func() {
					s.runGitLogAction(t, app.GitActionParams{Action: act}, "")
				})
				if !btn.Focused() {
					overlay.Tooltip(c, btn, tip, overlay.TooltipProps{})
				}
			}

			renderSyncBtn("gitlog-fetch", s.tr("Fetch remotes"), "fetch", kubai.RotateCw(), 0, "", false)
			renderSyncBtn("gitlog-pull", s.tr("Pull from upstream"), "pull", kubai.Download(), gl.behind, "↓", true)
			renderSyncBtn("gitlog-push", s.tr("Push to remote"), "push", kubai.Upload(), gl.ahead, "↑", true)

			ui.Box(c).Width(1).Height(14).Background(sidebarSectionDividerColor(p)).Shrink(0)
		}

		// Commit counter badge (tnum)
		if len(gl.commits) > 0 && !compact && availW >= 820 {
			cntTxt := fmt.Sprintf("%d", len(gl.commits))
			if gl.hasMore {
				cntTxt += "+"
			}
			ui.Text(c, fmt.Sprintf(s.tr("%s commits"), cntTxt)).FontSize(11).FontFeatures("tnum").
				TextColor(p.TextSubtle).SingleLine().Shrink(0)
		}

		// Refresh commits & branches
		refBtn := ui.ButtonBase(c.Key("gitlog-refresh")).Label(s.tr("Refresh Git log")).
			Size(26, 26).Radius(radiusControl).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
		if refBtn.Hovered() {
			refBtn.Background(p.SurfaceHover)
		}
		refBtn.Children(func() {
			if gl.loading {
				paintSpinningIcon(c, "gitlog-ref-spin", kubai.RefreshCw(), 13, 13, p.Primary, time.Second, reduceMotion)
			} else {
				ui.Icon(c, kubai.RefreshCw()).FontSize(13).TextColor(p.TextMuted)
			}
		}).OnClick(func() {
			gl.invalidateCaches()
			gl.branchesLoaded = false
			s.loadGitLog(t, false)
		})
		if !refBtn.Focused() {
			overlay.Tooltip(c, refBtn, s.tr("Refresh Git log"), overlay.TooltipProps{})
		}

		// Commit details pane toggle
		if !compact {
			detToggle := toolbarIconBtn(c, p, "gitlog-toggle-details", s.tr("Commit details"), "", kubai.PanelRight(), gl.showDetails, false)
			detToggle.OnClick(func() {
				gl.showDetails = !gl.showDetails
			})
		}

		// Hide bottom drawer (restores keyboard focus to topbar toggle)
		if !compact {
			var closeBtn ui.Element
			closeBtn = toolbarIconBtn(c, p, "toggle-checks", s.tr("Hide"), "mod+j", kubai.X(), false, false)
			closeBtn.OnClick(func() {
				s.markBottomDrawerClosedByKeyboard(closeBtn.FocusVisible())
				s.prefs.ShowChecks = false
			})
		}
	})
}

func (s *desktop) renderGitLogBranchesPane(
	c *ui.Context,
	p palette,
	t domain.Thread,
	gl *gitLogPanelState,
	branches []workspace.GitBranchInfo,
	curBranch string,
	sideWash ui.Color,
	threadID, projectID, targetKey string,
	width float32,
) {
	var locals, remotes []workspace.GitBranchInfo
	for _, b := range branches {
		if b.Remote {
			remotes = append(remotes, b)
		} else {
			locals = append(locals, b)
		}
	}
	if len(locals) == 0 && curBranch != "" {
		locals = []workspace.GitBranchInfo{{Name: curBranch, Current: true}}
	}

	ui.Column(c.Key("gitlog-branches-pane-"+t.ID)).Width(width).FillHeight().MinWidth(0).MinHeight(0).Shrink(0).Clip().
		Background(sideWash).BorderWidth(0, 1, 0, 0).BorderColor(p.BorderSubtle).Children(func() {
		// Inline Branch Create / Rename prompt (when triggered from '+' or branch '⋯' menu)
		if gl.branchPromptMode != gitLogBranchPromptNone {
			promptTitle := s.tr("New branch")
			placeholder := s.tr("New branch name…")
			if gl.branchPromptMode == gitLogBranchPromptRename {
				promptTitle = s.tr("Rename branch")
				placeholder = s.tr("New branch name…")
			} else if gl.branchPromptSource != "" {
				promptTitle = fmt.Sprintf(s.tr("Branch from %s"), gl.branchPromptSource)
			}
			ui.Column(c.Key("gl-br-prompt")).FillWidth().Padding(8, 8, 6, 8).Gap(5).Shrink(0).
				BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
				ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(4).Children(func() {
					ui.Text(c, promptTitle).FontSize(10.5).FontWeight(620).TextColor(p.Primary).
						SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
					xBtn := ui.ButtonBase(c.Key("gl-br-prompt-x")).Label(s.tr("Cancel")).
						Size(18, 18).Radius(6).Center().Cursor(ui.CursorPointer)
					if xBtn.Hovered() {
						xBtn.Background(p.SurfaceHover)
					}
					xBtn.Children(func() {
						ui.Icon(c, kubai.X()).FontSize(10).TextColor(p.TextMuted)
					}).OnClick(func() {
						gl.branchPromptMode = gitLogBranchPromptNone
						gl.branchPromptDraft = ""
					})
				})
				submit := func() {
					name := strings.TrimSpace(gl.branchPromptDraft)
					if name == "" {
						return
					}
					mode := gl.branchPromptMode
					src := gl.branchPromptSource
					gl.branchPromptMode = gitLogBranchPromptNone
					gl.branchPromptDraft = ""
					if mode == gitLogBranchPromptRename {
						s.runGitLogAction(t, app.GitActionParams{
							Action:  "rename_branch",
							Target:  src,
							NewName: name,
						}, fmt.Sprintf(s.tr("Renamed branch to %s"), name))
					} else {
						s.checkoutBranchAt(threadID, projectID, targetKey, name, src, true, false)
					}
				}
				box := ui.Row(c).FillWidth().Height(26).Padding(0, 6).Gap(4).AlignItems(ui.Center)
				styleGlassField(box, p, false).Children(func() {
					in := glassTextInput(c.Key("gl-br-prompt-in"), p, &gl.branchPromptDraft).
						Placeholder(placeholder).PlaceholderColor(p.TextSubtle).
						Label(promptTitle).Grow(1).MinWidth(0).FontSize(11).TextColor(p.Text).FocusRing(false)
					if gl.branchPromptFocus {
						gl.branchPromptFocus = false
						in.Focus()
					}
					in.OnTextKey(func(tk ui.TextKey) bool {
						switch tk.Key {
						case ui.KeyEnter:
							submit()
							return true
						case ui.KeyEscape:
							gl.branchPromptMode = gitLogBranchPromptNone
							return true
						}
						return false
					})
					okBtn := ui.ButtonBase(c.Key("gl-br-prompt-ok")).Label(s.tr("Confirm")).
						Size(20, 20).Radius(5).Center().Shrink(0).Cursor(ui.CursorPointer).
						Background(p.Primary.Alpha(0.14))
					okBtn.Children(func() {
						ui.Icon(c, kubai.Check()).FontSize(11).TextColor(p.Primary)
					}).OnClick(submit)
				})
			})
		}

		ui.Scroll(c.Key("gitlog-branches-scroll-"+t.ID)).Grow(1).FillWidth().MinHeight(0).
			Padding(6, scrollbarCompactGutter, 8, 6).ScrollbarInsets(2, 0, 2, 0).Children(func() {
			ui.Column(c).FillWidth().MinWidth(0).Gap(1).Children(func() {
				renderFilterRow := func(key, label, sub string, icon *ui.SVG, selected, isHead bool, onSelect func()) {
					row := ui.ButtonBase(c.Key(key)).Label(label).
						FillWidth().Height(26).Padding(0, 7).Gap(6).Radius(radiusControl).
						AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).Transition(p.Transition)
					if selected {
						row.Background(p.SidebarRowSelected)
					} else if row.Hovered() {
						row.Background(p.SurfaceHover)
					}
					row.Children(func() {
						icCol := p.TextSubtle
						if isHead || selected {
							icCol = p.Primary
						}
						ui.Icon(c, icon).FontSize(11.5).TextColor(icCol).Shrink(0)
						w := 480
						fg := p.TextMuted
						if selected || isHead {
							w = 600
							fg = p.Text
						}
						ui.Text(c, label).FontSize(11.5).FontWeight(w).TextColor(fg).
							SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
						if sub != "" {
							ui.Text(c, sub).Font(p.CodeFont).FontSize(10).TextColor(p.TextSubtle).
								SingleLine().Ellipsis("…").MaxWidth(54).Shrink(0)
						}
					}).OnClick(onSelect)
				}

				renderFilterRow("gl-br-all", s.tr("All"), "", kubai.Layers(), gl.branchFilter == "" || gl.branchFilter == "--all", false, func() {
					if gl.branchFilter == "" {
						return
					}
					gl.branchFilter = ""
					s.loadGitLog(t, false)
				})
				renderFilterRow("gl-br-head", "HEAD", curBranch, kubai.GitBranch(), gl.branchFilter == "HEAD", true, func() {
					if gl.branchFilter == "HEAD" {
						return
					}
					gl.branchFilter = "HEAD"
					s.loadGitLog(t, false)
				})

				renderGroupHeader := func(key, title string, count int, collapsed *bool, onPlus func()) {
					ui.Row(c.Key(key+"-row")).FillWidth().Height(24).Margin(6, 0, 1, 0).Gap(2).AlignItems(ui.Center).Children(func() {
						hdr := ui.ButtonBase(c.Key(key)).Label(title).
							Grow(1).MinWidth(0).FillHeight().Padding(0, 5).Gap(4).Radius(radiusBadge).
							AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer)
						if hdr.Hovered() {
							hdr.Background(p.SurfaceHover.Alpha(0.6))
						}
						hdr.Children(func() {
							chev := kubai.ChevronDown()
							if *collapsed {
								chev = kubai.ChevronRight()
							}
							ui.Icon(c, chev).FontSize(11).TextColor(p.TextSubtle).Shrink(0)
							ui.Text(c, title).FontSize(10.5).FontWeight(640).TextColor(p.TextSubtle).SingleLine().Grow(1).MinWidth(0)
							ui.Text(c, fmt.Sprintf("%d", count)).FontSize(10).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Shrink(0)
						}).OnClick(func() {
							*collapsed = !*collapsed
						})
						if onPlus != nil {
							plusBtn := ui.ButtonBase(c.Key(key+"-plus")).Label(s.tr("New branch")).
								Size(20, 20).Radius(radiusBadge).Center().Shrink(0).Cursor(ui.CursorPointer)
							if plusBtn.Hovered() {
								plusBtn.Background(p.SurfaceHover)
							}
							plusBtn.Children(func() {
								ui.Icon(c, kubai.Plus()).FontSize(11.5).TextColor(p.TextMuted)
							}).OnClick(onPlus)
							overlay.Tooltip(c, plusBtn, s.tr("New branch"), overlay.TooltipProps{})
						}
					})
				}

				renderBranchItem := func(b workspace.GitBranchInfo) {
					br := b
					isCur := br.Current || (!br.Remote && curBranch != "" && br.Name == curBranch)
					selected := gl.branchFilter == br.Name
					inOtherWT := !br.Remote && br.Worktree != ""
					menuOpen := gl.branchMenuTarget == br.Name

					wrap := ui.Row(c.Key("gl-br-item-"+br.Name)).FillWidth().Height(26).Padding(0, 3, 0, 6).Gap(3).
						Radius(radiusControl).AlignItems(ui.Center).Transition(p.Transition)
					if selected || menuOpen {
						wrap.Background(p.SidebarRowSelected)
					} else if wrap.Hovered() {
						wrap.Background(p.SurfaceHover)
					}
					wrap.Children(func() {
						selBtn := ui.ButtonBase(c.Key("gl-br-sel-" + br.Name)).Label(br.Name).
							Grow(1).MinWidth(0).FillHeight().Gap(5).AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer)
						selBtn.Children(func() {
							if isCur {
								ui.Box(c).Size(5.5, 5.5).Radius(3).Background(p.Primary).Shrink(0)
							} else {
								ui.Icon(c, kubai.GitBranch()).FontSize(11).TextColor(p.TextSubtle).Shrink(0)
							}
							w := 480
							fg := p.TextMuted
							if isCur || selected {
								w = 600
								fg = p.Text
							}
							ui.Text(c, br.Name).Font(p.CodeFont).FontSize(11).FontWeight(w).TextColor(fg).
								SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
						}).OnClick(func() {
							if gl.branchFilter == br.Name {
								gl.branchFilter = ""
							} else {
								gl.branchFilter = br.Name
							}
							s.loadGitLog(t, false)
						})

						// JetBrains Branch Action Menu trigger ('⋯') on hover or when open
						if wrap.Hovered() || selected || menuOpen {
							moreBtn := ui.ButtonBase(c.Key("gl-br-more-"+br.Name)).Label(s.tr("Branch actions")+": "+br.Name).
								Size(20, 20).Radius(radiusBadge).Center().Shrink(0).Cursor(ui.CursorPointer)
							if moreBtn.Hovered() || menuOpen {
								moreBtn.Background(p.SurfaceRaised)
							}
							moreBtn.Children(func() {
								ui.Icon(c, kubai.Ellipsis()).FontSize(12).TextColor(p.TextMuted)
							})
							isOpen := menuOpen
							liquidPopover(c, "gl-br-pop-"+br.Name, moreBtn, &isOpen, overlay.Right, p, s.themeWave.active, func() {
								ui.Column(c).Width(204).Gap(2).Children(func() {
									ui.Text(c, br.Name).Font(p.CodeFont).FontSize(11).FontWeight(600).TextColor(p.TextMuted).
										Padding(2, 8, 4, 8).SingleLine().Ellipsis("…")
									menuRow := func(mKey, lbl string, ic *ui.SVG, danger, disabled bool, fn func()) {
										mb := ui.ButtonBase(c.Key(mKey)).Label(lbl).
											FillWidth().Height(28).Padding(0, 8).Gap(7).Radius(radiusControl).
											AlignItems(ui.Center).Justify(ui.Start).Disabled(disabled).Transition(p.Transition)
										if disabled {
											mb.Opacity(0.45).Cursor(ui.CursorNotAllowed)
										} else {
											mb.Cursor(ui.CursorPointer)
											if mb.Hovered() {
												if danger {
													mb.Background(p.DangerSurface)
												} else {
													mb.Background(p.SurfaceHover)
												}
											}
										}
										fg := p.Text
										icCol := p.TextMuted
										if danger {
											fg = p.Danger
											icCol = p.Danger
										}
										mb.Children(func() {
											ui.Icon(c, ic).FontSize(12.5).TextColor(icCol).Shrink(0)
											ui.Text(c, lbl).FontSize(12).FontWeight(500).TextColor(fg).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
										}).OnClick(func() {
											gl.branchMenuTarget = ""
											fn()
										})
									}

									if !isCur {
										coLbl := s.tr("Checkout branch")
										if br.Remote {
											coLbl = s.tr("Checkout & track")
										}
										menuRow("gl-bm-co", coLbl, kubai.CornerDownRight(), false, inOtherWT, func() {
											s.checkoutTopbarBranch(threadID, projectID, targetKey, br.Name, false, br.Remote)
										})
									}
									menuRow("gl-bm-new", s.tr("New branch from here"), kubai.GitBranch(), false, false, func() {
										gl.branchPromptMode = gitLogBranchPromptCreate
										gl.branchPromptSource = br.Name
										gl.branchPromptDraft = ""
										gl.branchPromptFocus = true
									})
									if !isCur {
										menuRow("gl-bm-merge", s.tr("Merge into current"), kubai.GitPullRequest(), false, false, func() {
											s.runGitLogAction(t, app.GitActionParams{Action: "merge", Target: br.Name},
												fmt.Sprintf(s.tr("Merged %s"), br.Name))
										})
										menuRow("gl-bm-rebase", s.tr("Rebase current onto this"), kubai.GitCompare(), false, false, func() {
											s.runGitLogAction(t, app.GitActionParams{Action: "rebase", Target: br.Name},
												fmt.Sprintf(s.tr("Rebased onto %s"), br.Name))
										})
									}
									if !br.Remote {
										ui.Box(c).FillWidth().Height(1).Margin(3, 6).Background(p.BorderSubtle)
										menuRow("gl-bm-ren", s.tr("Rename branch"), kubai.Pencil(), false, inOtherWT, func() {
											gl.branchPromptMode = gitLogBranchPromptRename
											gl.branchPromptSource = br.Name
											gl.branchPromptDraft = br.Name
											gl.branchPromptFocus = true
										})
										if !isCur {
											menuRow("gl-bm-del", s.tr("Delete branch"), kubai.Trash2(), true, inOtherWT, func() {
												s.askWithPath(
													s.tr("Delete branch"),
													fmt.Sprintf(s.tr("Delete local branch %s?"), br.Name),
													br.Name,
													s.tr("Delete"),
													func() {
														s.runGitLogAction(t, app.GitActionParams{Action: "delete_branch", Target: br.Name, Force: false},
															fmt.Sprintf(s.tr("Deleted branch %s"), br.Name))
													},
												)
											})
										}
									}
								})
							})
							if isOpen {
								gl.branchMenuTarget = br.Name
							} else if menuOpen {
								gl.branchMenuTarget = ""
							}
						}
					})
				}

				if len(locals) > 0 {
					renderGroupHeader("gl-br-grp-local", s.tr("Local branches"), len(locals), &gl.localCollapsed, func() {
						gl.branchPromptMode = gitLogBranchPromptCreate
						gl.branchPromptSource = ""
						gl.branchPromptDraft = ""
						gl.branchPromptFocus = true
					})
					if !gl.localCollapsed {
						for _, b := range locals {
							renderBranchItem(b)
						}
					}
				}
				if len(remotes) > 0 {
					renderGroupHeader("gl-br-grp-remote", s.tr("Remote branches"), len(remotes), &gl.remoteCollapsed, nil)
					if !gl.remoteCollapsed {
						for _, b := range remotes {
							renderBranchItem(b)
						}
					}
				}
			})
		})
	})
}

func (s *desktop) renderGitLogGraphTable(
	c *ui.Context,
	p palette,
	t domain.Thread,
	gl *gitLogPanelState,
	centerW float32,
	compact bool,
	reduceMotion bool,
) {
	showAuthor := !compact && centerW >= 440
	showDate := centerW >= 320
	showHash := !compact && centerW >= 260
	maxInlineRefs := 2
	if centerW < 510 {
		maxInlineRefs = 1
	}
	graphW := gitGraphColumnWidth(gl.graphMaxCols)

	ui.Column(c.Key("gitlog-table-col-" + t.ID)).Grow(1).FillHeight().MinWidth(0).MinHeight(0).Clip().Children(func() {
		// Subtle column header strip matching design.md hairline dividers
		ui.Row(c.Key("gitlog-table-hdr")).FillWidth().MinWidth(0).Height(24).Padding(0, scrollbarCompactGutter+8, 0, 8).Gap(8).
			AlignItems(ui.Center).Shrink(0).
			Background(p.Surface.Alpha(0.24)).BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
			ui.Text(c, s.tr("Commit")).FontSize(10.5).FontWeight(620).TextColor(p.TextSubtle).
				SingleLine().Grow(1).MinWidth(0)
			if showAuthor {
				ui.Text(c, s.tr("Author")).FontSize(10.5).FontWeight(620).TextColor(p.TextSubtle).
					SingleLine().Width(82).Shrink(0)
			}
			if showDate {
				ui.Text(c, s.tr("Date")).FontSize(10.5).FontWeight(620).TextColor(p.TextSubtle).
					SingleLine().Width(56).TextAlign(ui.End).Shrink(0)
			}
			if showHash {
				ui.Text(c, s.tr("Hash")).FontSize(10.5).FontWeight(620).TextColor(p.TextSubtle).
					SingleLine().Width(54).TextAlign(ui.End).Shrink(0)
			}
		})

		if gl.errMsg != "" {
			ui.Row(c.Key("gitlog-err")).FillWidth().Padding(8, 12).Gap(8).AlignItems(ui.Center).
				Background(p.DangerSurface).BorderWidth(0, 0, 1, 0).BorderColor(p.Danger.Alpha(0.25)).Children(func() {
				ui.Icon(c, kubai.CircleAlert()).FontSize(13).TextColor(p.Danger).Shrink(0)
				ui.Text(c, gl.errMsg).FontSize(11.5).TextColor(p.Danger).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
			})
		}

		if gl.loading && len(gl.commits) == 0 {
			ui.Column(c.Key("gitlog-loading")).Grow(1).FillWidth().MinHeight(100).Center().Gap(8).Padding(16).Children(func() {
				paintSpinningIcon(c, "gitlog-init-spin", kubai.LoaderCircle(), 16, 16, p.Primary, time.Second, reduceMotion)
				ui.Text(c, s.tr("Loading commit history…")).FontSize(12).TextColor(p.TextSubtle)
			})
			return
		}

		if len(gl.commits) == 0 {
			ui.Column(c.Key("gitlog-empty")).Grow(1).FillWidth().MinHeight(100).Center().Gap(8).Padding(16).Children(func() {
				ui.Icon(c, kubai.History()).FontSize(20).TextColor(p.TextSubtle)
				if strings.TrimSpace(gl.search) != "" || gl.branchFilter != "" {
					ui.Text(c, s.tr("No matching commits")).FontSize(12.5).FontWeight(560).TextColor(p.TextMuted)
					clrBtn := ui.ButtonBase(c.Key("gitlog-clear-filters")).Label(s.tr("Clear filters")).
						Height(26).Padding(0, 10).Radius(radiusControl).Center().Cursor(ui.CursorPointer).
						Background(p.Surface).Border(1, p.Border)
					if clrBtn.Hovered() {
						clrBtn.Background(p.SurfaceHover)
					}
					clrBtn.Children(func() {
						ui.Text(c, s.tr("Clear filters")).FontSize(11.5).TextColor(p.Text)
					}).OnClick(func() {
						gl.search = ""
						gl.branchFilter = ""
						gl.firstParent = false
						s.loadGitLog(t, false)
					})
				} else {
					ui.Text(c, s.tr("No commits yet")).FontSize(12.5).FontWeight(560).TextColor(p.TextMuted)
				}
			})
			return
		}

		totalRows := len(gl.commits)
		if gl.hasMore {
			totalRows++
		}
		now := time.Now()
		isZH := strings.HasPrefix(strings.ToLower(s.prefs.Language), "zh")

		ui.List(c.Key("gitlog-list-"+t.ID), &gl.commitList, totalRows, func(i int) {
			if i == len(gl.commits) {
				ui.Row(c.Key("gitlog-load-more-row")).FillWidth().Height(34).Center().Padding(2, 12).Children(func() {
					moreBtn := ui.ButtonBase(c.Key("gitlog-load-more")).Label(s.tr("Load more commits")).
						Height(24).Padding(0, 12).Gap(6).Radius(radiusControl).Center().
						Disabled(gl.loadingMore).Cursor(ui.CursorPointer).
						Background(p.Surface).Border(1, p.BorderSubtle)
					if moreBtn.Hovered() && !gl.loadingMore {
						moreBtn.Background(p.SurfaceHover)
					}
					moreBtn.Children(func() {
						if gl.loadingMore {
							paintSpinningIcon(c, "gitlog-more-spin", kubai.LoaderCircle(), 11.5, 11.5, p.Primary, time.Second, reduceMotion)
						}
						ui.Text(c, s.tr("Load more commits")).FontSize(11.5).TextColor(p.TextMuted).SingleLine()
					}).OnClick(func() {
						s.loadGitLog(t, true)
					})
				})
				return
			}

			cm := gl.commits[i]
			var gRow gitGraphRow
			if i < len(gl.graphRows) {
				gRow = gl.graphRows[i]
			}
			selected := gl.selectedHash == cm.Hash

			row := ui.ButtonBase(c.Key("gl-commit-"+cm.Hash)).Label(cm.Subject).
				FillWidth().Height(30).Padding(0, 8, 0, 4).Gap(6).
				AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer)
			if selected {
				row.Background(p.SidebarRowSelected)
				row.DrawOver(func(pt *ui.Painter, bounds ui.Rect) {
					pt.Fill(ui.Rect{X: bounds.X, Y: bounds.Y + 4, W: 2.5, H: max(0, bounds.H-8)}, p.Primary, 1.25)
				})
			} else if row.Hovered() {
				row.Background(p.SurfaceHover)
			}

			row.Children(func() {
				// Transparent-safe vector commit graph cell (no opaque sticker over glass)
				ui.Box(c.Key("gl-graph-" + cm.Hash)).Width(graphW).FillHeight().Shrink(0).
					Draw(func(pt *ui.Painter, bounds ui.Rect) {
						paintGitGraphCell(pt, bounds, gRow, p)
					})

				// Ref badges + Commit subject
				ui.Row(c).Grow(1).MinWidth(0).Gap(5).AlignItems(ui.Center).Children(func() {
					if len(cm.Refs) > 0 {
						renderGitRefBadges(c, p, cm.Refs, maxInlineRefs, "gl-row-"+cm.ShortHash)
					}
					subjWeight := 480
					subjCol := p.Text
					if cm.IsHead || selected {
						subjWeight = 580
					}
					if len(cm.Parents) > 1 && !selected && !cm.IsHead {
						subjCol = p.TextMuted
					}
					ui.Text(c, cm.Subject).FontSize(12.2).FontWeight(subjWeight).TextColor(subjCol).
						SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
				})

				if showAuthor {
					ui.Text(c, cm.AuthorName).FontSize(11.5).TextColor(p.TextMuted).
						SingleLine().Ellipsis("…").Width(82).Shrink(0)
				}
				if showDate {
					ui.Text(c, formatGitLogTime(cm.AuthorUnix, now, isZH)).
						FontSize(11).FontFeatures("tnum").TextColor(p.TextSubtle).
						SingleLine().Width(56).TextAlign(ui.End).Shrink(0)
				}
				if showHash {
					ui.Text(c, cm.ShortHash).Font(p.CodeFont).FontSize(11).FontFeatures("tnum").
						TextColor(p.TextSubtle).SingleLine().Width(54).TextAlign(ui.End).Shrink(0)
				}
			}).OnClick(func() {
				s.selectGitLogCommit(t, cm.Hash)
				if !gl.showDetails {
					gl.showDetails = true
				}
			})
		}).FillWidth().Grow(1).MinHeight(0).Padding(2, scrollbarCompactGutter, 4, 0).ScrollbarInsets(2, 0, 2, 0)
	})
}

func (s *desktop) renderGitLogDetailsPane(
	c *ui.Context,
	p palette,
	t domain.Thread,
	gl *gitLogPanelState,
	sideWash ui.Color,
	threadID, projectID, targetKey string,
	width float32,
	reduceMotion bool,
) {
	ui.Column(c.Key("gitlog-details-pane-"+t.ID)).Width(width).FillHeight().MinWidth(0).MinHeight(0).Shrink(0).Clip().
		Background(sideWash).BorderWidth(0, 0, 0, 1).BorderColor(p.BorderSubtle).Children(func() {
		if gl.diffFilePath != "" {
			s.renderGitLogCommitDiffView(c, p, t, gl, reduceMotion)
			return
		}

		if gl.detailLoading && (gl.detail == nil || gl.detail.Hash != gl.selectedHash) {
			ui.Column(c.Key("gitlog-det-load")).Grow(1).FillWidth().Center().Gap(8).Padding(16).Children(func() {
				paintSpinningIcon(c, "gitlog-det-spin", kubai.LoaderCircle(), 15, 15, p.Primary, time.Second, reduceMotion)
				ui.Text(c, s.tr("Loading commit details…")).FontSize(11.5).TextColor(p.TextSubtle)
			})
			return
		}
		if gl.detailErr != "" {
			ui.Column(c.Key("gitlog-det-err")).Grow(1).FillWidth().Center().Gap(8).Padding(16).Children(func() {
				ui.Icon(c, kubai.CircleAlert()).FontSize(18).TextColor(p.Danger)
				ui.Text(c, gl.detailErr).FontSize(11.5).TextColor(p.Danger).TextAlign(ui.Center)
			})
			return
		}

		var subject, body, author, email, fullHash, shortHash string
		var authorUnix int64
		var parents []string
		var refs []workspace.GitRefInfo
		var files []workspace.GitCommitFile
		var totalAdd, totalRem int
		isHeadCommit := gl.headHash != "" && gl.selectedHash == gl.headHash
		if gl.detail != nil && gl.detail.Hash == gl.selectedHash {
			d := gl.detail
			subject, body = d.Subject, d.Body
			author, email = d.AuthorName, d.AuthorEmail
			authorUnix = d.AuthorUnix
			fullHash, shortHash = d.Hash, d.ShortHash
			parents, refs = d.Parents, d.Refs
			files = d.Files
			totalAdd, totalRem = d.TotalAdded, d.TotalRemoved
		} else {
			for _, cm := range gl.commits {
				if cm.Hash == gl.selectedHash {
					subject = cm.Subject
					author, email = cm.AuthorName, cm.AuthorEmail
					authorUnix = cm.AuthorUnix
					fullHash, shortHash = cm.Hash, cm.ShortHash
					parents, refs = cm.Parents, cm.Refs
					if cm.IsHead {
						isHeadCommit = true
					}
					break
				}
			}
		}
		if !isHeadCommit {
			for _, r := range refs {
				if r.Kind == workspace.GitRefHead {
					isHeadCommit = true
					break
				}
			}
		}

		// Top Metadata & JetBrains Commit Actions Card
		ui.Column(c.Key("gitlog-det-meta")).FillWidth().Padding(10, 12, 9, 12).Gap(6).Shrink(0).
			BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
			ui.Text(c, subject).FontSize(12.5).FontWeight(620).LineHeight(1.38).TextColor(p.Text).Selectable()
			if len(refs) > 0 {
				ui.Row(c).FillWidth().Gap(4).Wrap().AlignItems(ui.Center).Children(func() {
					renderGitRefBadges(c, p, refs, 0, "gl-det-"+shortHash)
				})
			}
			if body != "" {
				ui.Scroll(c.Key("gitlog-det-body-"+shortHash)).FillWidth().MaxHeight(64).
					Padding(0, scrollbarCompactGutter, 0, 0).ScrollbarInsets(2, 0, 2, 0).Children(func() {
					ui.Text(c, body).FontSize(11.5).LineHeight(1.42).TextColor(p.TextMuted).Selectable()
				})
			}

			metaLine := author
			if email != "" {
				metaLine += " <" + email + ">"
			}
			ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
				ui.Text(c, metaLine).FontSize(11).TextColor(p.TextMuted).
					SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
				if authorUnix > 0 {
					ts := time.Unix(authorUnix, 0).Format("2006-01-02 15:04")
					ui.Text(c, ts).FontSize(10.5).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Shrink(0)
				}
			})

			// Commit Action Strip: [Hash+Copy] [New branch] [Edit message / Cherry-Pick] [⋯ More] ... [↑ parent]
			actionBusy := gl.actionBusy != ""
			ui.Row(c).FillWidth().Gap(5).AlignItems(ui.Center).Wrap().Children(func() {
				hashBtn := ui.ButtonBase(c.Key("gitlog-copy-hash-"+shortHash)).Label(s.tr("Copy commit hash")).
					Height(23).Padding(0, 7).Gap(4).Radius(radiusBadge).AlignItems(ui.Center).Shrink(0).
					Cursor(ui.CursorPointer).Background(p.Surface.Alpha(0.75)).Border(1, p.BorderSubtle).Transition(p.Transition)
				if hashBtn.Hovered() {
					hashBtn.Background(p.SurfaceHover).BorderColor(p.Border)
				}
				hashBtn.Children(func() {
					ui.Text(c, shortHash).Font(p.CodeFont).FontSize(11).FontFeatures("tnum").TextColor(p.Text).SingleLine()
					ui.Icon(c, kubai.Copy()).FontSize(10.5).TextColor(p.TextMuted).Shrink(0)
				}).OnClick(func() {
					c.WriteClipboard(fullHash)
					s.pushInfoToast(fmt.Sprintf(s.tr("Copied %s"), shortHash))
				})
				overlay.Tooltip(c, hashBtn, s.tr("Copy commit hash"), overlay.TooltipProps{})

				actionPill := func(key, label, tip string, icon *ui.SVG, active bool, fn func()) ui.Element {
					btn := ui.ButtonBase(c.Key(key)).Label(tip).
						Height(23).Padding(0, 7).Gap(4).Radius(radiusBadge).AlignItems(ui.Center).Shrink(0).
						Disabled(actionBusy).Cursor(ui.CursorPointer).
						Background(p.Surface.Alpha(0.75)).Border(1, p.BorderSubtle).Transition(p.Transition)
					if active {
						btn.Background(p.Primary.Alpha(0.14)).BorderColor(p.Primary.Alpha(0.38))
					} else if btn.Hovered() && !actionBusy {
						btn.Background(p.SurfaceHover).BorderColor(p.Border)
					}
					fg := p.TextMuted
					if active {
						fg = p.Primary
					}
					btn.Children(func() {
						ui.Icon(c, icon).FontSize(10.5).TextColor(fg).Shrink(0)
						if label != "" {
							ui.Text(c, label).FontSize(11).FontWeight(540).TextColor(fg).SingleLine()
						}
					}).OnClick(fn)
					if tip != "" && !btn.Focused() {
						overlay.Tooltip(c, btn, tip, overlay.TooltipProps{})
					}
					return btn
				}

				actionPill("gitlog-new-branch-btn", s.tr("New branch"), s.tr("New branch from commit"), kubai.GitBranch(), gl.inlineMode == gitLogInlineNewBranch, func() {
					if gl.inlineMode == gitLogInlineNewBranch {
						gl.inlineMode = gitLogInlineNone
						return
					}
					gl.inlineMode = gitLogInlineNewBranch
					gl.inlineDraft = ""
					gl.inlineFocus = true
				})

				if isHeadCommit {
					actionPill("gitlog-amend-btn", s.tr("Edit message"), s.tr("Edit commit message"), kubai.Pencil(), gl.inlineMode == gitLogInlineAmend, func() {
						if gl.inlineMode == gitLogInlineAmend {
							gl.inlineMode = gitLogInlineNone
							return
						}
						gl.inlineMode = gitLogInlineAmend
						gl.inlineDraft = subject
						if body != "" {
							gl.inlineDraft = subject + "\n\n" + body
						}
						gl.inlineFocus = true
					})
				} else {
					actionPill("gitlog-cherrypick-btn", s.tr("Cherry-Pick"), s.tr("Cherry-pick commit onto current branch"), kubai.GitFork(), false, func() {
						s.runGitLogAction(t, app.GitActionParams{Action: "cherry_pick", Target: fullHash},
							fmt.Sprintf(s.tr("Cherry-picked %s"), shortHash))
					})
				}

				// JetBrains '⋯' Commit Action Popover
				moreBtn := ui.ButtonBase(c.Key("gitlog-commit-more")).Label(s.tr("More commit actions")).
					Size(23, 23).Radius(radiusBadge).Center().Shrink(0).Disabled(actionBusy).
					Cursor(ui.CursorPointer).Background(p.Surface.Alpha(0.75)).Border(1, p.BorderSubtle).Transition(p.Transition)
				if gl.commitMenuOpen {
					moreBtn.Background(p.Primary.Alpha(0.14)).BorderColor(p.Primary.Alpha(0.38))
				} else if moreBtn.Hovered() {
					moreBtn.Background(p.SurfaceHover).BorderColor(p.Border)
				}
				moreBtn.Children(func() {
					ui.Icon(c, kubai.Ellipsis()).FontSize(12).TextColor(p.TextMuted)
				})
				liquidPopover(c, "gitlog-commit-pop-"+shortHash, moreBtn, &gl.commitMenuOpen, overlay.Bottom, p, s.themeWave.active, func() {
					ui.Column(c).Width(218).Gap(2).Children(func() {
						cmRow := func(mKey, lbl string, ic *ui.SVG, danger bool, fn func()) {
							mb := ui.ButtonBase(c.Key(mKey)).Label(lbl).
								FillWidth().Height(28).Padding(0, 8).Gap(7).Radius(radiusControl).
								AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).Transition(p.Transition)
							if mb.Hovered() {
								if danger {
									mb.Background(p.DangerSurface)
								} else {
									mb.Background(p.SurfaceHover)
								}
							}
							fg := p.Text
							icCol := p.TextMuted
							if danger {
								fg = p.Danger
								icCol = p.Danger
							}
							mb.Children(func() {
								ui.Icon(c, ic).FontSize(12.5).TextColor(icCol).Shrink(0)
								ui.Text(c, lbl).FontSize(12).FontWeight(500).TextColor(fg).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
							}).OnClick(func() {
								gl.commitMenuOpen = false
								fn()
							})
						}

						if !isHeadCommit {
							cmRow("gl-cm-cp", s.tr("Cherry-Pick"), kubai.GitFork(), false, func() {
								s.runGitLogAction(t, app.GitActionParams{Action: "cherry_pick", Target: fullHash},
									fmt.Sprintf(s.tr("Cherry-picked %s"), shortHash))
							})
						}
						cmRow("gl-cm-tag", s.tr("New tag"), kubai.Plus(), false, func() {
							gl.inlineMode = gitLogInlineNewTag
							gl.inlineDraft = ""
							gl.inlineFocus = true
						})
						cmRow("gl-cm-co", s.tr("Checkout revision"), kubai.CornerDownRight(), false, func() {
							s.runGitLogAction(t, app.GitActionParams{Action: "checkout_commit", Target: fullHash},
								fmt.Sprintf(s.tr("Checked out %s"), shortHash))
						})
						cmRow("gl-cm-rev", s.tr("Revert commit"), kubai.Undo2(), false, func() {
							s.runGitLogAction(t, app.GitActionParams{Action: "revert", Target: fullHash},
								fmt.Sprintf(s.tr("Reverted %s"), shortHash))
						})
						if isHeadCommit && len(parents) > 0 {
							cmRow("gl-cm-undo", s.tr("Undo commit (keep changes)"), kubai.RotateCcw(), false, func() {
								s.runGitLogAction(t, app.GitActionParams{Action: "undo_commit"}, s.tr("Undid latest commit"))
							})
						}
						for _, r := range refs {
							if r.Kind == workspace.GitRefTag {
								tagName := r.Name
								cmRow("gl-cm-deltag-"+tagName, fmt.Sprintf(s.tr("Delete tag %s"), tagName), kubai.Trash2(), true, func() {
									s.runGitLogAction(t, app.GitActionParams{Action: "delete_tag", Target: tagName},
										fmt.Sprintf(s.tr("Deleted tag %s"), tagName))
								})
							}
						}
						ui.Box(c).FillWidth().Height(1).Margin(3, 6).Background(p.BorderSubtle)
						cmRow("gl-cm-reset", s.tr("Reset current branch to here…"), kubai.History(), true, func() {
							gl.inlineMode = gitLogInlineReset
							if gl.inlineResetMode == "" {
								gl.inlineResetMode = "mixed"
							}
						})
					})
				})

				if len(parents) > 0 {
					ui.Spacer(c)
					for idx, par := range parents {
						parSHA := par
						parShort := parSHA
						if len(parShort) > 7 {
							parShort = parShort[:7]
						}
						parBtn := ui.ButtonBase(c.Key(fmt.Sprintf("gl-par-%d-%s", idx, parShort))).
							Label(s.tr("Jump to parent commit")+": "+parShort).
							Height(20).Padding(0, 5.5).Radius(radiusBadge).Center().Shrink(0).Cursor(ui.CursorPointer).
							Background(p.Surface.Alpha(0.65)).Border(1, p.BorderSubtle)
						if parBtn.Hovered() {
							parBtn.Background(p.SurfaceHover).BorderColor(p.Border)
						}
						parBtn.Children(func() {
							ui.Text(c, "↑ "+parShort).Font(p.CodeFont).FontSize(10).FontFeatures("tnum").
								TextColor(p.TextSubtle).SingleLine()
						}).OnClick(func() {
							s.selectGitLogCommit(t, parSHA)
						})
						overlay.Tooltip(c, parBtn, s.tr("Jump to parent commit"), overlay.TooltipProps{})
					}
				}
			})

			// Inline Forms inside Commit Details (New Branch / New Tag / Edit Message / Reset Soft-Mixed-Hard)
			s.renderGitLogCommitInlineForm(c, p, t, gl, fullHash, shortHash, threadID, projectID, targetKey)
		})

		// Changed Files Header (IntelliJ VcsLogChangesBrowser)
		ui.Row(c.Key("gitlog-files-hdr")).FillWidth().Height(26).Padding(0, 12).Gap(6).
			AlignItems(ui.Center).Shrink(0).
			Background(p.Surface.Alpha(0.24)).BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
			ui.Text(c, fmt.Sprintf("%d %s", len(files), s.tr("changed files"))).
				FontSize(11).FontWeight(580).FontFeatures("tnum").TextColor(p.TextMuted).SingleLine()
			renderDiffDeltaPair(c, p, totalAdd, totalRem, 10.5, 560)
			ui.Spacer(c)
		})

		if len(files) == 0 {
			ui.Column(c.Key("gitlog-files-empty")).Grow(1).FillWidth().Center().Padding(12).Children(func() {
				ui.Text(c, s.tr("No file changes in this commit")).FontSize(11.5).TextColor(p.TextSubtle)
			})
			return
		}

		// Virtualized Changed Files List (click -> syntax-highlighted Diff, hover icon -> Restore File from Commit)
		ui.List(c.Key("gitlog-files-list-"+fullHash), &gl.filesList, len(files), func(i int) {
			f := files[i]
			base := path.Base(f.Path)
			dir := path.Dir(f.Path)
			if dir == "." {
				dir = ""
			}
			stBg, stFg := gitStatusPalette(p, f.Status)

			wrap := ui.Row(c.Key("gl-file-wrap-"+f.Path)).FillWidth().Height(28).Padding(0, 6, 0, 8).Gap(4).
				AlignItems(ui.Center)
			if wrap.Hovered() {
				wrap.Background(p.SurfaceHover)
			}
			wrap.Children(func() {
				row := ui.ButtonBase(c.Key("gl-file-" + f.Path)).Label(f.Path).
					Grow(1).MinWidth(0).FillHeight().Gap(6).AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer)
				row.Children(func() {
					ui.Box(c).Size(17, 17).Radius(4).Center().Background(stBg).Shrink(0).Children(func() {
						ui.Text(c, f.Status).Font(p.CodeFont).FontSize(10).FontWeight(650).TextColor(stFg).SingleLine()
					})
					fileIconView(c.Key("gl-fic-"+f.Path), f.Path, 13)
					ui.Text(c, base).FontSize(11.5).FontWeight(520).TextColor(p.Text).SingleLine().Ellipsis("…").Shrink(0)
					subPath := dir
					if f.OldPath != "" && f.OldPath != f.Path {
						oldBase := path.Base(f.OldPath)
						if subPath != "" {
							subPath = "← " + oldBase + " · " + subPath
						} else {
							subPath = "← " + oldBase
						}
					}
					if subPath != "" {
						ui.Text(c, subPath).FontSize(10.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
					} else {
						ui.Spacer(c)
					}
					if f.Binary {
						ui.Text(c, s.tr("Binary")).FontSize(10).TextColor(p.TextSubtle).SingleLine().Shrink(0)
					} else if f.Added > 0 || f.Removed > 0 {
						renderDiffDeltaPair(c, p, f.Added, f.Removed, 10.5, 540)
					}
				}).OnClick(func() {
					s.openGitCommitFileDiff(t, fullHash, f)
				})

				if wrap.Hovered() && f.Status != "D" {
					restBtn := ui.ButtonBase(c.Key("gl-file-restore-"+f.Path)).Label(s.tr("Restore file from commit")+": "+f.Path).
						Size(20, 20).Radius(radiusBadge).Center().Shrink(0).Cursor(ui.CursorPointer)
					if restBtn.Hovered() {
						restBtn.Background(p.SurfaceRaised)
					}
					restBtn.Children(func() {
						ui.Icon(c, kubai.RotateCcw()).FontSize(11).TextColor(p.Primary)
					}).OnClick(func() {
						s.runGitLogAction(t, app.GitActionParams{Action: "restore_file", Target: fullHash, Path: f.Path},
							fmt.Sprintf(s.tr("Restored %s"), base))
					})
					overlay.Tooltip(c, restBtn, s.tr("Restore file from commit"), overlay.TooltipProps{})
				}
			})
		}).FillWidth().Grow(1).MinHeight(0).Padding(2, scrollbarCompactGutter, 4, 0).ScrollbarInsets(2, 0, 2, 0)
	})
}

func (s *desktop) renderGitLogCommitInlineForm(
	c *ui.Context,
	p palette,
	t domain.Thread,
	gl *gitLogPanelState,
	fullHash, shortHash string,
	threadID, projectID, targetKey string,
) {
	switch gl.inlineMode {
	case gitLogInlineNewBranch, gitLogInlineNewTag, gitLogInlineAmend:
		var placeholder, submitLbl string
		var icon *ui.SVG
		switch gl.inlineMode {
		case gitLogInlineNewBranch:
			placeholder = s.tr("New branch name…")
			submitLbl = s.tr("Create")
			icon = kubai.GitBranch()
		case gitLogInlineNewTag:
			placeholder = s.tr("Tag name (e.g. v1.0.0)…")
			submitLbl = s.tr("Create")
			icon = kubai.Plus()
		case gitLogInlineAmend:
			placeholder = s.tr("Updated commit message…")
			submitLbl = s.tr("Save")
			icon = kubai.Pencil()
		}
		submit := func() {
			val := strings.TrimSpace(gl.inlineDraft)
			if val == "" {
				return
			}
			mode := gl.inlineMode
			gl.closeInlineForms()
			switch mode {
			case gitLogInlineNewBranch:
				s.checkoutBranchAt(threadID, projectID, targetKey, val, fullHash, true, false)
			case gitLogInlineNewTag:
				s.runGitLogAction(t, app.GitActionParams{Action: "create_tag", Target: fullHash, NewName: val},
					fmt.Sprintf(s.tr("Created tag %s"), val))
			case gitLogInlineAmend:
				s.runGitLogAction(t, app.GitActionParams{Action: "amend", Message: val},
					s.tr("Updated commit message"))
			}
		}
		box := ui.Row(c.Key("gitlog-inline-form")).FillWidth().Height(28).Padding(0, 6).Gap(5).AlignItems(ui.Center)
		styleGlassField(box, p, false).Children(func() {
			ui.Icon(c, icon).FontSize(11.5).TextColor(p.Primary).Shrink(0)
			in := glassTextInput(c.Key("gitlog-inline-in"), p, &gl.inlineDraft).
				Placeholder(placeholder).PlaceholderColor(p.TextSubtle).
				Label(placeholder).Grow(1).MinWidth(0).FontSize(11.5).TextColor(p.Text).FocusRing(false)
			if gl.inlineFocus {
				gl.inlineFocus = false
				in.Focus()
			}
			in.OnTextKey(func(tk ui.TextKey) bool {
				switch tk.Key {
				case ui.KeyEnter:
					submit()
					return true
				case ui.KeyEscape:
					gl.closeInlineForms()
					return true
				}
				return false
			})
			okBtn := ui.ButtonBase(c.Key("gitlog-inline-ok")).Label(submitLbl).
				Height(20).Padding(0, 8).Radius(radiusBadge).Center().Shrink(0).Cursor(ui.CursorPointer).
				Background(p.Primary.Alpha(0.14)).Border(1, p.Primary.Alpha(0.32))
			if okBtn.Hovered() {
				okBtn.Background(p.Primary.Alpha(0.22))
			}
			okBtn.Children(func() {
				ui.Text(c, submitLbl).FontSize(11).FontWeight(580).TextColor(p.Primary).SingleLine()
			}).OnClick(submit)
		})

	case gitLogInlineReset:
		// JetBrains iconic Soft / Mixed / Hard Reset selector card
		ui.Column(c.Key("gitlog-reset-card")).FillWidth().Padding(8, 10).Gap(6).Radius(radiusControl).
			Background(p.SurfaceRaised).Border(1, p.Warning.Alpha(0.45)).Children(func() {
			ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
				ui.Text(c, fmt.Sprintf(s.tr("Reset branch to %s"), shortHash)).
					FontSize(11.5).FontWeight(600).TextColor(p.Text).Grow(1).MinWidth(0).SingleLine()
				xBtn := ui.ButtonBase(c.Key("gitlog-reset-x")).Label(s.tr("Cancel")).
					Size(18, 18).Radius(6).Center().Cursor(ui.CursorPointer)
				if xBtn.Hovered() {
					xBtn.Background(p.SurfaceHover)
				}
				xBtn.Children(func() { ui.Icon(c, kubai.X()).FontSize(10).TextColor(p.TextMuted) }).
					OnClick(func() { gl.closeInlineForms() })
			})
			ui.Row(c).FillWidth().Gap(4).Children(func() {
				for _, m := range []struct {
					id    string
					label string
				}{
					{"soft", "Soft"},
					{"mixed", "Mixed"},
					{"hard", "Hard"},
				} {
					mode := m
					active := gl.inlineResetMode == mode.id
					btn := ui.ButtonBase(c.Key("gl-rst-"+mode.id)).Label(mode.label).
						Grow(1).Height(24).Radius(radiusBadge).Center().Cursor(ui.CursorPointer).
						Background(p.Surface).Border(1, p.BorderSubtle)
					fg := p.TextMuted
					if active {
						if mode.id == "hard" {
							btn.Background(p.DangerSurface).BorderColor(p.Danger.Alpha(0.5))
							fg = p.Danger
						} else {
							btn.Background(p.Primary.Alpha(0.14)).BorderColor(p.Primary.Alpha(0.42))
							fg = p.Primary
						}
					}
					btn.Children(func() {
						ui.Text(c, mode.label).FontSize(11).FontWeight(580).TextColor(fg).SingleLine()
					}).OnClick(func() {
						gl.inlineResetMode = mode.id
					})
				}
			})
			hint := s.tr("Mixed: keep changes in working tree, unstage index.")
			hintCol := p.TextMuted
			if gl.inlineResetMode == "soft" {
				hint = s.tr("Soft: keep all changes staged in index.")
			} else if gl.inlineResetMode == "hard" {
				hint = s.tr("Hard: discard all uncommitted changes permanently.")
				hintCol = p.Danger
			}
			ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
				ui.Text(c, hint).FontSize(10.5).TextColor(hintCol).Grow(1).MinWidth(0)
				runBtn := ui.ButtonBase(c.Key("gitlog-reset-apply")).Label(s.tr("Apply reset")).
					Height(22).Padding(0, 10).Radius(radiusBadge).Center().Shrink(0).Cursor(ui.CursorPointer)
				if gl.inlineResetMode == "hard" {
					runBtn.Background(p.DangerSurface).Border(1, p.Danger.Alpha(0.55))
				} else {
					runBtn.Background(p.Primary.Alpha(0.16)).Border(1, p.Primary.Alpha(0.38))
				}
				runFg := p.Primary
				if gl.inlineResetMode == "hard" {
					runFg = p.Danger
				}
				runBtn.Children(func() {
					ui.Text(c, s.tr("Apply reset")).FontSize(11).FontWeight(600).TextColor(runFg).SingleLine()
				}).OnClick(func() {
					chosenMode := gl.inlineResetMode
					doReset := func() {
						s.runGitLogAction(t, app.GitActionParams{Action: "reset", Target: fullHash, Mode: chosenMode},
							fmt.Sprintf(s.tr("Reset (%s) to %s"), chosenMode, shortHash))
					}
					if chosenMode == "hard" {
						s.askWithPath(
							s.tr("Hard Reset"),
							fmt.Sprintf(s.tr("Discard all local changes and hard reset to %s?"), shortHash),
							shortHash,
							s.tr("Hard Reset"),
							doReset,
						)
						return
					}
					doReset()
				})
			})
		})
	}
}

func (s *desktop) renderGitLogCommitDiffView(
	c *ui.Context,
	p palette,
	t domain.Thread,
	gl *gitLogPanelState,
	reduceMotion bool,
) {
	ui.Row(c.Key("gitlog-diff-hdr")).FillWidth().Height(30).Padding(0, 8).Gap(6).
		AlignItems(ui.Center).Shrink(0).
		Background(p.Surface.Alpha(0.28)).BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
		backBtn := toolbarIconBtn(c, p, "gitlog-diff-back", s.tr("Back to commit files"), "", kubai.ChevronLeft(), false, false)
		backBtn.OnClick(func() {
			gl.clearDiff()
		})
		fileIconView(c.Key("gl-diff-ic-"+gl.diffFilePath), gl.diffFilePath, 13)
		ui.Text(c, gl.diffFilePath).Font(p.CodeFont).FontSize(11.5).FontWeight(560).TextColor(p.Text).
			SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
		modeIcon := kubai.Columns2()
		modeTip := s.tr("Split diff")
		if s.prefs.DiffSplit {
			modeIcon = kubai.AlignLeft()
			modeTip = s.tr("Unified diff")
		}
		toolbarIconBtn(c, p, "gitlog-diff-mode", modeTip, "", modeIcon, s.prefs.DiffSplit, false).OnClick(func() {
			s.prefs.DiffSplit = !s.prefs.DiffSplit
		})
	})

	if gl.diffLoading {
		ui.Column(c.Key("gitlog-diff-loading")).Grow(1).FillWidth().Center().Gap(8).Padding(16).Children(func() {
			paintSpinningIcon(c, "gitlog-diff-spin", kubai.LoaderCircle(), 15, 15, p.Primary, time.Second, reduceMotion)
			ui.Text(c, s.tr("Loading file diff…")).FontSize(11.5).TextColor(p.TextSubtle)
		})
		return
	}
	if gl.diffErr != "" {
		ui.Column(c.Key("gitlog-diff-err")).Grow(1).FillWidth().Center().Gap(8).Padding(16).Children(func() {
			ui.Icon(c, kubai.FileDiff()).FontSize(18).TextColor(p.Danger)
			ui.Text(c, gl.diffErr).FontSize(11.5).TextColor(p.Danger).TextAlign(ui.Center)
		})
		return
	}
	if gl.diffBinary {
		ui.Column(c.Key("gitlog-diff-bin")).Grow(1).FillWidth().Center().Gap(6).Padding(16).Children(func() {
			ui.Icon(c, kubai.FileDiff()).FontSize(18).TextColor(p.TextSubtle)
			ui.Text(c, s.tr("Binary file changed.")).FontSize(12).TextColor(p.TextMuted)
		})
		return
	}
	if gl.diffState != nil {
		if s.prefs.DiffSplit {
			gl.diffState.Layout = editor.DiffSplit
		} else {
			gl.diffState.Layout = editor.DiffUnified
		}
		gl.diffState.Font.Family = p.CodeFont
		gl.diffState.Theme = p.editorTheme(c.Theme())
		editor.DiffView(c.Key("gl-diff-view-"+gl.selectedHash+"-"+gl.diffFilePath), gl.diffState).
			Grow(1).FillWidth().MinHeight(0)
	}
}

func formatGitLogTime(unixSec int64, now time.Time, zh bool) string {
	if unixSec <= 0 {
		return ""
	}
	ts := time.Unix(unixSec, 0)
	diff := now.Sub(ts)
	if diff < 0 {
		return ts.Format("01-02")
	}
	switch {
	case diff < time.Minute:
		if zh {
			return "刚刚"
		}
		return "now"
	case diff < time.Hour:
		m := int(diff.Minutes())
		if zh {
			return fmt.Sprintf("%d分钟前", m)
		}
		return fmt.Sprintf("%dm", m)
	case diff < 24*time.Hour:
		h := int(diff.Hours())
		if zh {
			return fmt.Sprintf("%d小时前", h)
		}
		return fmt.Sprintf("%dh", h)
	case diff < 7*24*time.Hour:
		d := int(diff.Hours() / 24)
		if zh {
			return fmt.Sprintf("%d天前", d)
		}
		return fmt.Sprintf("%dd", d)
	case ts.Year() == now.Year():
		return ts.Format("01-02")
	default:
		return ts.Format("2006-01")
	}
}
