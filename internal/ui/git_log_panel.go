package ui

import (
	"context"
	"fmt"
	"path"
	"slices"
	"strings"
	"time"

	"github.com/egoist/mygo/style"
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
	searchGen       uint64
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

	commitRows                              *ui.Signal[[]gitLogTableRow]
	commitScroll, filesScroll, branchScroll *ui.ScrollState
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
	gl.commitRows = ui.NewSignalFunc([]gitLogTableRow(nil), nil)
	gl.commitScroll = ui.NewScrollState()
	gl.filesScroll = ui.NewScrollState()
	gl.branchScroll = ui.NewScrollState()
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
	rows := make([]gitLogTableRow, 0, len(gl.commits)+1)
	for i, commit := range gl.commits {
		rows = append(rows, gitLogTableRow{commit: commit, graph: gl.graphRows[i]})
	}
	if gl.hasMore {
		rows = append(rows, gitLogTableRow{more: true})
	}
	gl.commitRows.Set(rows)
}

func (gl *gitLogPanelState) clearDiff() {
	gl.diffGen++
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
	if !gl.initialized {
		gl.ensureDefaults()
		defer pv.bumpGitLog()
	}
	targetKey := "thread:" + t.ID + ":" + strings.TrimSpace(t.Worktree)
	// Never cancel & restart an in-flight load on subsequent animation/spinner frames!
	if !force && (gl.loaded || gl.loading) && gl.targetKey == targetKey {
		return
	}
	if gl.targetKey != targetKey {
		defer pv.bumpGitLog()
		if gl.loadCancel != nil {
			gl.loadCancel()
			gl.loadCancel = nil
		}
		gl.gen++
		gl.targetKey = targetKey
		gl.loaded = false
		gl.loading = false
		gl.commits = nil
		gl.graphRows = nil
		gl.graphMaxCols = 1
		gl.hasMore, gl.branchesLoaded = false, false
		gl.commitRows.Set(nil)
		gl.branches = nil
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
	defer pv.bumpGitLog()
	if !appendPage {
		gl.stopSearchTimer()
	}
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
			defer pv.bumpGitLog()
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
	defer pv.bumpGitLog()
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
	defer pv.bumpGitLog()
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
			defer pv.bumpGitLog()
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
	defer pv.bumpGitLog()
	gl.clearDiff()
	gl.diffFilePath = f.Path
	gl.diffFileOldPath = f.OldPath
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
		var diff *editor.DiffState
		if err == nil && !fd.Binary {
			oldBuf, newBuf := editor.NewBuffer(fd.Before), editor.NewBuffer(fd.After)
			lang := editor.LanguageFor(fd.Path)
			oldBuf.SetLanguage(lang)
			newBuf.SetLanguage(lang)
			diff = &editor.DiffState{Old: oldBuf, New: newBuf, Font: editor.Font{Size: 12.5}, Wrap: true}
		}
		s.post(func() {
			if s.panels[threadID] != pv || gen != gl.diffGen || gl.diffFilePath != f.Path {
				return
			}
			defer pv.bumpGitLog()
			gl.diffCancel = nil
			gl.diffLoading = false
			if err != nil {
				gl.diffErr = err.Error()
				return
			}
			gl.diffBinary = fd.Binary
			if diff != nil {
				diff.Refresh()
			}
			gl.diffState = diff
		})
	}()
}

func (gl *gitLogPanelState) stopSearchTimer() {
	gl.searchGen++
	if gl.searchTimer != nil {
		gl.searchTimer.Stop()
		gl.searchTimer = nil
	}
}

func (s *desktop) scheduleGitLogSearch(t domain.Thread) {
	pv := s.panel(t.ID)
	gl := &pv.gitLog
	defer pv.bumpGitLog()
	gl.stopSearchTimer()
	if s.ctx == nil || !s.connected {
		return
	}
	request := gl.searchGen
	gl.searchTimer = time.AfterFunc(160*time.Millisecond, func() {
		s.post(func() {
			if s.panels[t.ID] != pv || request != gl.searchGen {
				return
			}
			gl.searchTimer = nil
			pv.bumpGitLog()
			if strings.TrimSpace(gl.search) != gl.lastSentSearch {
				s.loadGitLog(t, false)
			}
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
	defer pv.bumpGitLog()
	params.ThreadID = t.ID
	params.ProjectID = t.ProjectID
	gl.actionBusy = params.Action
	gl.branchMenuTarget = ""
	gl.closeInlineForms()

	finish := func(res app.GitActionResult, err error) {
		defer pv.bumpGitLog()
		gl.actionBusy = ""
		if err != nil {
			s.pushErrorToast(err.Error())
			s.loadChangesFor(t.ID, true)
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
		s.loadChangesFor(t.ID, true)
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
	pv.bumpGitLog()
	s.loadGitLog(t, false)
}

// gitLogGlassSurfaceColors returns design.md §4.1-4.3 compliant surface fills for the bottom
// Git Log drawer: transparent over atelier-main-island's optical glass when transparency is
// active, switching cleanly to PanelOpaque under ReduceTransparency or GlassLevel == 0.
func gitLogGlassSurfaceColors(p palette, reduceTransparency bool) (rootBg, sideWash, hdrBase style.Color, useGlass bool) {
	useGlass = p.Nebula && !reduceTransparency && p.GlassLevel > 0.01
	if !useGlass {
		return p.PanelOpaque, p.Surface, p.Toolbar, false
	}
	hdrBase = p.Canvas
	switch {
	case p.Mono:
		hdrBase = p.Canvas
	case p.Spring:
		if p.Dark {
			hdrBase = style.Hex("#171E32")
		} else {
			hdrBase = style.Hex("#FCFBF8")
		}
	case p.Nebula:
		if p.Dark {
			hdrBase = style.Hex("#120F28")
		} else {
			hdrBase = style.Hex("#FFFFFF")
		}
	}
	if p.Dark {
		sideWash = style.RGBA(255, 255, 255, 0.025)
	} else {
		sideWash = p.Surface.Alpha(0.30)
	}
	return style.Transparent, sideWash, hdrBase, true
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

func gitLogValue[T comparable](pv *panelView, read func(*gitLogPanelState) T) func() T {
	return ui.NewMemo(func() T {
		_ = pv.rxInit().gitLogRev.Get()
		return read(&pv.gitLog)
	}).Get
}

type gitLogPaneSizes struct {
	left, center, right float32
}

func gitLogLayout(width float32, compact, branches, details, showingDiff bool) gitLogPaneSizes {
	var size gitLogPaneSizes
	if !compact && branches && width >= 680 {
		size.left = 166
	}
	if !compact && details && width >= 540 {
		if showingDiff {
			size.right = clampF32(width*0.45, 310, 500)
		} else {
			size.right = clampF32(width*0.33, 276, 368)
		}
		if width-size.left-size.right < 300 {
			if size.left != 0 && width-size.right >= 300 {
				size.left = 0
			} else {
				size.right = max(float32(236), width-size.left-300)
			}
		}
	}
	size.center = max(float32(240), width-size.left-size.right)
	return size
}

func (s *desktop) gitLogBottomDrawer(compact bool) {
	ui.For(func() []workspaceThreadContext {
		t, found := s.currentReactive()
		if !found || t.ID == "" {
			return nil
		}
		return []workspaceThreadContext{workspaceThreadContextOf(t)}
	}, func(target workspaceThreadContext) string { return target.id }, func(_ workspaceThreadContext) {
		t := ui.Untrack(func() domain.Thread {
			thread, _ := s.currentReactive()
			return thread
		})
		s.gitLogDrawer(t, compact)
	})
}

func (s *desktop) gitLogDrawer(t domain.Thread, compact bool) {
	c := ui.Current()
	pv := s.panel(t.ID)
	gl, rx := &pv.gitLog, s.rxInit()
	ui.Watch(rx.connected.Get, func(_, _ bool) {
		s.ensureGitLogLoaded(t, false)
		if len(gl.commits) > 0 && len(gl.commitRows.Peek()) == 0 {
			gl.rebuildGraph()
			pv.bumpGitLog()
		}
	})
	target := func() (string, string, string) {
		threadID, projectID, key, _ := s.topbarGitTarget(t, true, s.projectForReactive(t.ProjectID))
		return threadID, projectID, key
	}
	repo := gitLogValue(pv, func(gl *gitLogPanelState) bool { return !gl.loaded || gl.isGit })
	currentBranch := gitLogValue(pv, func(gl *gitLogPanelState) string {
		if branch := strings.TrimSpace(gl.currentBranch); branch != "" {
			return branch
		}
		return strings.TrimSpace(displayThreadBranch(t, s.projectForReactive(t.ProjectID)))
	})
	branches := ui.NewMemoFunc(func() []workspace.GitBranchInfo {
		_ = pv.rxInit().gitLogRev.Get()
		if len(gl.branches) != 0 {
			return gl.branches
		}
		_ = rx.topBranchRev.Get()
		_, _, key := target()
		if s.topBranch.targetKey == key {
			return s.topBranch.branches
		}
		return nil
	}, slices.Equal)

	container := ui.Column().Key("bottom-gitlog-"+t.ID).Style(style.Width(style.Fill), style.MinWidth(0), style.MinHeight(0), style.Overflow(style.Clip),
		style.Background(s.palColor(func(p palette) style.Color {
			root, _, _, _ := gitLogGlassSurfaceColors(p, c.Preferences().ReduceTransparency)
			return root
		})))
	if !compact {
		container.Style(style.Height(style.Fill))
	}
	containerSize := container.Size()
	width := func() float32 {
		if measured := containerSize.Get().Width; measured > 1 {
			return measured
		}
		if s.bottomDrawerAvailW > 1 {
			return s.bottomDrawerAvailW
		}
		return max(float32(420), c.Size().Get().Width-280)
	}
	layout := ui.NewMemo(gitLogValue(pv, func(gl *gitLogPanelState) gitLogPaneSizes {
		return gitLogLayout(width(), compact, gl.showBranches, gl.showDetails && gl.selectedHash != "", gl.diffFilePath != "")
	}))
	container.Children(func() {
		sidebarEtchedDivider(s.pal, "gitlog-top-etched-"+t.ID)
		s.renderGitLogToolbar(t, pv, currentBranch, width, compact)
		ui.Show(repo, func() {
			ui.Row().Key("gitlog-body-"+t.ID).Style(style.Grow(1), style.Width(style.Fill), style.MinWidth(0), style.MinHeight(0), style.Overflow(style.Clip)).Children(func() {
				ui.Show(func() bool { return layout.Get().left != 0 }, func() {
					s.renderGitLogBranchesPane(t, pv, branches.Get, currentBranch, target, func() float32 { return layout.Get().left })
				})
				s.renderGitLogGraphTable(t, pv, func() float32 { return layout.Get().center }, compact)
				ui.Show(func() bool { return layout.Get().right != 0 }, func() {
					s.renderGitLogDetailsPane(t, pv, target, func() float32 { return layout.Get().right })
				})
			})
		}, func() {
			ui.Column().Key("gitlog-not-git").Style(style.Grow(1), style.Width(style.Fill), style.MinHeight(120), style.Align(style.Center),
				style.Justify(style.Center), style.Gap(8), style.Padding(16)).Children(func() {
				ui.Icon(kubai.FolderGit2()).Style(style.FontSize(22), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })))
				ui.Text(s.trSig("Not a Git repository")).Style(style.FontSize(13), style.FontWeight(580), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })))
				ui.Text(s.trSig("Initialize or open a Git repository to browse branch commit history.")).
					Style(style.FontSize(11.5), style.TextAlign(style.Center), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })))
			})
		})
	})
}

func (s *desktop) gitLogSideWash() style.Attr {
	c := ui.Current()
	return style.Background(s.palColor(func(p palette) style.Color {
		_, wash, _, _ := gitLogGlassSurfaceColors(p, c.Preferences().ReduceTransparency)
		return wash
	}))
}

func (s *desktop) renderGitLogToolbar(t domain.Thread, pv *panelView, branch func() string, width func() float32, compact bool) {
	c := ui.Current()
	gl := &pv.gitLog
	tb := ui.Row().Key("gitlog-toolbar-"+t.ID).Style(style.Width(style.Fill), style.MinWidth(0), style.Height(38), style.Padding(0, 12), style.Gap(6),
		style.Align(style.Center), style.NoShrink(true), style.BorderWidth(0, 0, 1, 0),
		style.BorderColor(s.palColor(sidebarSectionDividerColor)), s.palStyle(func(p palette) style.Attr {
			_, _, _, glass := gitLogGlassSurfaceColors(p, c.Preferences().ReduceTransparency)
			if glass {
				return style.Background(style.Transparent)
			}
			return style.Background(p.Toolbar)
		})).MaterialFunc(func() ui.Material {
		p := s.pal()
		_, _, header, glass := gitLogGlassSurfaceColors(p, c.Preferences().ReduceTransparency)
		if !glass {
			return nil
		}
		mat := translucentGlassMaterial(p, header, 0.22, 0.22)
		mat.SheenTop, mat.SpecEdge = style.Transparent, style.Transparent
		return mat
	})
	tb.Children(func() {
		if !compact {
			toolbarIconBtn(s.pal, "gitlog-toggle-branches", s.trSig("Branches panel"), "", kubai.PanelLeft(),
				gitLogValue(pv, func(gl *gitLogPanelState) bool { return gl.showBranches }), false).OnClick(func() {
				gl.showBranches = !gl.showBranches
				pv.bumpGitLog()
			})
		}
		s.gitLogScope(t, pv, branch, compact)
		s.gitLogSearch(t, pv, func() bool { return compact || width() < 780 })
		if !compact {
			toolbarIconBtn(s.pal, "gitlog-first-parent", s.trSig("First-parent commits only"), "", kubai.ListFilter(),
				gitLogValue(pv, func(gl *gitLogPanelState) bool { return gl.firstParent }), false).OnClick(func() {
				gl.firstParent = !gl.firstParent
				pv.bumpGitLog()
				s.loadGitLog(t, false)
			})
		}
		ui.Spacer()
		if !compact {
			isGit := gitLogValue(pv, func(gl *gitLogPanelState) bool { return gl.isGit })
			ui.Show(func() bool { return isGit() && width() >= 620 }, func() { s.gitLogSyncButtons(t, pv) })
			count := gitLogValue(pv, func(gl *gitLogPanelState) int { return len(gl.commits) })
			ui.Show(func() bool { return count() > 0 && width() >= 820 }, func() {
				ui.Text(gitLogValue(pv, func(gl *gitLogPanelState) string {
					num := fmt.Sprint(len(gl.commits))
					if gl.hasMore {
						num += "+"
					}
					return fmt.Sprintf(s.trSig("%s commits")(), num)
				})).Style(style.FontSize(11), style.FontFeatures("tnum"), style.SingleLine(true), style.NoShrink(true),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })))
			})
		}
		s.ghGhostIconBtn("gitlog-refresh", s.trSig("Refresh Git log"), kubai.RefreshCw(), func() bool { return false },
			gitLogValue(pv, func(gl *gitLogPanelState) bool { return gl.loading })).OnClick(func() {
			gl.invalidateCaches()
			gl.branchesLoaded = false
			pv.bumpGitLog()
			s.loadGitLog(t, false)
		})
		if !compact {
			toolbarIconBtn(s.pal, "gitlog-toggle-details", s.trSig("Commit details"), "", kubai.PanelRight(),
				gitLogValue(pv, func(gl *gitLogPanelState) bool { return gl.showDetails }), false).OnClick(func() {
				gl.showDetails = !gl.showDetails
				pv.bumpGitLog()
			})
			close := toolbarIconBtn(s.pal, "toggle-checks", s.trSig("Hide"), "mod+j", kubai.X(), false, false)
			close.OnClick(func() {
				s.markBottomDrawerClosedByKeyboard(close.FocusVisible())
				s.setShowChecks(false)
			})
		}
	})
}

func (s *desktop) setGitLogFilter(t domain.Thread, pv *panelView, filter string) {
	if filter == pv.gitLog.branchFilter {
		return
	}
	pv.gitLog.branchFilter = filter
	pv.bumpGitLog()
	s.loadGitLog(t, false)
}

func (s *desktop) gitLogScope(t domain.Thread, pv *panelView, branch func() string, compact bool) {
	filter := gitLogValue(pv, func(gl *gitLogPanelState) string { return gl.branchFilter })
	custom := func() bool { f := filter(); return f != "" && f != "--all" && f != "HEAD" }
	ui.Show(custom, func() {
		ui.Row().Key("gitlog-branch-chip").Style(style.Height(26), style.Padding(0, 6, 0, 8), style.Gap(5), style.Radius(radiusControl), style.Align(style.Center),
			style.NoShrink(true), style.BorderWidth(1), s.palStyle(func(p palette) style.Attr {
				return style.Of(style.Background(p.Primary.Alpha(0.12)), style.BorderColor(p.Primary.Alpha(0.32)), style.TextColor(p.Primary), style.Font(p.CodeFont))
			})).Children(func() {
			ui.Icon(kubai.GitBranch()).Style(style.FontSize(11), style.NoShrink(true))
			ui.Text(filter).Style(style.FontSize(11.5), style.FontWeight(580), style.SingleLine(true), style.Ellipsis("…"), style.MaxWidth(144))
			clear := ui.ButtonBase().Key("gitlog-branch-chip-clr").Label(s.trSig("Show all branches")).Style(style.Width(17), style.Height(17), style.Radius(8.5),
				style.Align(style.Center), style.Justify(style.Center), style.Cursor(style.CursorPointer), s.palStyle(func(p palette) style.Attr {
					return style.Hover(style.Background(p.Primary.Alpha(0.18)))
				}))
			s.consumeBottomDrawerFocusInside(clear)
			clear.Children(func() { ui.Icon(kubai.X()).Style(style.FontSize(10)) }).OnClick(func() { s.setGitLogFilter(t, pv, "") })
		})
	}, func() {
		track := ui.Row().Key("gitlog-scope-track").Style(style.Height(28), style.Padding(2), style.Gap(2), style.Radius(radiusPill), style.Align(style.Center),
			style.NoShrink(true), style.BorderWidth(1), s.palStyle(func(p palette) style.Attr {
				bg, border := glassChoiceTrackColors(p)
				return style.Of(style.Background(bg), style.BorderColor(border))
			}))
		glide := ui.NewSignal(false)
		active := func() string {
			if filter() == "HEAD" {
				return "head"
			}
			return "all"
		}
		var items []elasticPillItem
		paint := func(pt *ui.Painter, r ui.Rect, alpha float32) {
			paintLiquidActivePill(pt, r, r.H/2, s.palPeek(), alpha)
		}
		track.Children(func() {
			for _, key := range []string{"all", "head"} {
				label := s.trSig("All branches")
				if key == "head" {
					label = s.trSig("Current branch")
				}
				selected := func() bool { return active() == key }
				btn := ui.ButtonBase().Key("gitlog-scope-"+key).Label(label).AccessSelected(selected).Style(style.Height(24), style.Padding(0, 8.5),
					style.Gap(4), style.Radius(12), style.Align(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer),
					s.palStyle(func(p palette) style.Attr {
						return style.Of(p.TransitionAttr, style.Hover(style.Background(settingsGlassHoverBg(p))))
					}))
				if ui.Untrack(selected) {
					s.consumeBottomDrawerFocusInside(btn)
				}
				items = append(items, elasticPillItem{Key: key, El: btn})
				paintElasticPillFallbackReactive(btn, selected, glide.Get, 0, paint)
				btn.Children(func() {
					fg := s.palColor(func(p palette) style.Color {
						if selected() {
							return p.Text
						}
						return p.TextMuted
					})
					if key == "head" {
						ui.Icon(kubai.GitBranch()).Style(style.FontSize(11), style.TextColor(fg), style.NoShrink(true))
					}
					ui.Text(func() string {
						if key == "head" && !compact && branch() != "" {
							return branch()
						}
						return label()
					}).Style(style.FontSize(11.5), style.FontWeight(560), style.TextColor(fg), style.SingleLine(true), style.Ellipsis("…"), style.MaxWidth(108))
				}).OnClick(func() {
					if key == "head" {
						s.setGitLogFilter(t, pv, "HEAD")
					} else {
						s.setGitLogFilter(t, pv, "")
					}
				})
			}
		})
		attachElasticPillReactive(track, "gitlog-scope-"+t.ID, active, items, func() elasticPillOpts {
			return elasticPillOpts{Axis: elasticPillHorizontal, MaxCrossSqueeze: 0.14, ReduceMotion: s.reduceMotion(), Instant: s.themeWaveActive()}
		}, glide, paint)
	})
}

func (s *desktop) gitLogSearch(t domain.Thread, pv *panelView, narrow func() bool) {
	gl := &pv.gitLog
	search, onChange := panelDraft(pv.rxInit().gitLogRev, &gl.search, pv.bumpGitLog)
	reload := func() { s.loadGitLog(t, false) }
	clear := func() {
		search.Set("")
		onChange()
		reload()
	}
	box := ui.Row().Key("gitlog-search-box").Style(style.Width(func() float32 {
		if narrow() {
			return 142
		}
		return 196
	}), style.Height(28), style.Padding(0, 8), style.Gap(5), style.Align(style.Center), style.Shrink(1), style.MinWidth(104))
	styleGlassField(box, s.pal, nil).Children(func() {
		ui.Icon(kubai.Search()).Style(style.FontSize(12), style.NoShrink(true), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })))
		in := glassTextInput(s.pal, search)
		in.FocusRing(false)
		in.Placeholder(s.trSig("Filter commits, author, hash…")).OnChange(func() {
			onChange()
			s.scheduleGitLogSearch(t)
		}).OnTextKey(func(key ui.TextKey) bool {
			switch key.Key {
			case ui.KeyEnter:
				reload()
				return true
			case ui.KeyEscape:
				if search.Peek() != "" {
					clear()
					return true
				}
			}
			return false
		}).Label(s.trSig("Filter commits")).Style(style.Grow(1), style.MinWidth(0), style.FontSize(11.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })))
		ui.Show(func() bool { return search.Get() != "" }, func() {
			btn := ui.ButtonBase().Key("gitlog-search-clr").Label(s.trSig("Clear search")).Style(style.Width(16), style.Height(16), style.Radius(8),
				style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer),
				s.palStyle(func(p palette) style.Attr { return style.Hover(style.Background(p.SurfaceHover)) }))
			btn.Children(func() {
				ui.Icon(kubai.X()).Style(style.FontSize(10), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })))
			}).OnClick(clear)
		})
	})
}

func (s *desktop) gitLogSyncButtons(t domain.Thread, pv *panelView) {
	busyAction := gitLogValue(pv, func(gl *gitLogPanelState) string { return gl.actionBusy })
	for _, option := range []struct {
		key, tip, action, prefix string
		icon                     *ui.SVG
		count                    func(*gitLogPanelState) int
	}{
		{"gitlog-fetch", "Fetch remotes", "fetch", "", kubai.RotateCw(), func(*gitLogPanelState) int { return 0 }},
		{"gitlog-pull", "Pull from upstream", "pull", "↓", kubai.Download(), func(gl *gitLogPanelState) int { return gl.behind }},
		{"gitlog-push", "Push to remote", "push", "↑", kubai.Upload(), func(gl *gitLogPanelState) int { return gl.ahead }},
	} {
		count := gitLogValue(pv, option.count)
		busy := func() bool { return busyAction() == option.action }
		tip := s.trSig(option.tip)
		btn := ui.ButtonBase().Key(option.key).Label(tip).Disabled(func() bool { return busyAction() != "" }).
			Style(style.Height(26), style.Padding(0, 7), style.Gap(4), style.Radius(radiusControl), style.Align(style.Center),
				style.NoShrink(true), style.Cursor(style.CursorPointer), style.BorderWidth(1), s.palStyle(func(p palette) style.Attr {
					bg, border, fg := style.Transparent, style.Transparent, p.TextMuted
					if count() > 0 {
						bg, border, fg = p.Primary.Alpha(0.12), p.Primary.Alpha(0.30), p.Primary
					}
					return style.Of(style.Background(bg), style.BorderColor(border), style.TextColor(fg), p.TransitionAttr,
						style.Hover(style.Background(p.SurfaceHover)), style.Disabled(style.Cursor(style.CursorNotAllowed)))
				}))
		btn.Children(func() {
			ui.Show(busy, func() {
				paintSpinningIcon(option.key+"-spin", kubai.LoaderCircle(), 12.5, 12.5, s.palColor(func(p palette) style.Color { return p.Primary }), time.Second, s.reduceMotion)
			}, func() { ui.Icon(option.icon).Style(style.FontSize(12.5), style.NoShrink(true)) })
			ui.Show(func() bool { return count() > 0 }, func() {
				ui.Text(func() string { return fmt.Sprintf("%s%d", option.prefix, count()) }).Style(style.FontSize(11), style.FontWeight(600), style.FontFeatures("tnum"), style.SingleLine(true))
			})
		}).OnClick(func() { s.runGitLogAction(t, app.GitActionParams{Action: option.action}, "") })
		overlay.Tooltip(btn, tip, overlay.TooltipProps{})
	}
	ui.Box().Style(style.Width(1), style.Height(14), style.Background(s.palColor(sidebarSectionDividerColor)), style.NoShrink(true))
}

func (s *desktop) renderGitLogBranchesPane(t domain.Thread, pv *panelView, branches func() []workspace.GitBranchInfo, currentBranch func() string,
	target func() (string, string, string), width func() float32,
) {
	gl := &pv.gitLog
	filter := gitLogValue(pv, func(gl *gitLogPanelState) string { return gl.branchFilter })
	prompt := gitLogValue(pv, func(gl *gitLogPanelState) gitLogBranchPromptMode { return gl.branchPromptMode })
	ui.Column().Key("gitlog-branches-pane-"+t.ID).Style(style.Width(width), style.Height(style.Fill), style.MinWidth(0), style.MinHeight(0),
		style.NoShrink(true), style.Overflow(style.Clip), s.gitLogSideWash(), style.BorderWidth(0, 1, 0, 0),
		style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle }))).Children(func() {
		ui.DynamicOn(prompt, func(mode gitLogBranchPromptMode) {
			if mode != gitLogBranchPromptNone {
				s.gitLogBranchPrompt(t, pv, target, mode)
			}
		})
		ui.ScrollView().Key("gitlog-branches-scroll-"+t.ID).TrackScroll(gl.branchScroll).Style(style.Grow(1), style.Width(style.Fill), style.MinHeight(0),
			style.Padding(6, scrollbarCompactGutter, 8, 6)).ScrollbarInsets(style.Pad(2, 0, 2, 0)).Children(func() {
			ui.Column().Style(style.Width(style.Fill), style.MinWidth(0), style.Gap(1)).Children(func() {
				s.gitLogBranchFilterRow("gl-br-all", s.trSig("All"), func() string { return "" }, kubai.Layers(), func() bool {
					f := filter()
					return f == "" || f == "--all"
				}, func() { s.setGitLogFilter(t, pv, "") })
				s.gitLogBranchFilterRow("gl-br-head", func() string { return "HEAD" }, currentBranch, kubai.GitBranch(), func() bool {
					return filter() == "HEAD"
				}, func() { s.setGitLogFilter(t, pv, "HEAD") })
				for _, remote := range []bool{false, true} {
					rows := func() []workspace.GitBranchInfo {
						var result []workspace.GitBranchInfo
						for _, b := range branches() {
							if b.Remote == remote {
								result = append(result, b)
							}
						}
						if !remote && len(result) == 0 && currentBranch() != "" {
							result = append(result, workspace.GitBranchInfo{Name: currentBranch(), Current: true})
						}
						return result
					}
					ui.Show(func() bool { return len(rows()) > 0 }, func() {
						collapsed, key, label := &gl.localCollapsed, "gl-br-grp-local", "Local branches"
						if remote {
							collapsed, key, label = &gl.remoteCollapsed, "gl-br-grp-remote", "Remote branches"
						}
						expanded := gitLogValue(pv, func(*gitLogPanelState) bool { return !*collapsed })
						s.gitLogBranchGroupHeader(pv, key, label, expanded, func() int { return len(rows()) }, collapsed, !remote)
						s.animatedDisclosure(key+"-disclosure", expanded, s.reduceMotion, func() {
							ui.For(rows, func(b workspace.GitBranchInfo) string { return b.Name }, func(b workspace.GitBranchInfo) {
								s.gitLogBranchRow(t, pv, b, currentBranch, filter, target)
							})
						})
					})
				}
			})
		})
	})
}

func (s *desktop) gitLogBranchFilterRow(key string, label, sub func() string, icon *ui.SVG, selected func() bool, click func()) {
	row := ui.ButtonBase().Key(key).Label(label).AccessSelected(selected).Style(style.Width(style.Fill), style.Height(26), style.Padding(0, 7),
		style.Gap(6), style.Radius(radiusControl), style.Align(style.Center), style.Justify(style.Start), style.Cursor(style.CursorPointer),
		s.palStyle(func(p palette) style.Attr {
			base := style.Transparent
			if selected() {
				base = p.SidebarRowSelected
			}
			return style.Of(style.Background(base), p.TransitionAttr, style.Hover(style.Background(p.SurfaceHover)))
		}))
	row.Children(func() {
		ui.Icon(icon).Style(style.FontSize(11.5), style.NoShrink(true), style.TextColor(s.palColor(func(p palette) style.Color {
			if selected() || key == "gl-br-head" {
				return p.Primary
			}
			return p.TextSubtle
		})))
		ui.Text(label).Style(style.FontSize(11.5), style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0),
			s.palStyle(func(p palette) style.Attr {
				if selected() || key == "gl-br-head" {
					return style.Of(style.FontWeight(600), style.TextColor(p.Text))
				}
				return style.Of(style.FontWeight(480), style.TextColor(p.TextMuted))
			}))
		ui.Show(func() bool { return sub() != "" }, func() {
			ui.Text(sub).Style(style.FontSize(10), style.SingleLine(true), style.Ellipsis("…"), style.MaxWidth(54), style.NoShrink(true), s.workspaceCodeStyle())
		})
	}).OnClick(click)
}

func (s *desktop) gitLogBranchGroupHeader(pv *panelView, key, label string, expanded func() bool, count func() int, collapsed *bool, allowCreate bool) {
	ui.Row().Key(key+"-row").Style(style.Width(style.Fill), style.Height(24), style.Margin(6, 0, 1, 0), style.Gap(2), style.Align(style.Center)).Children(func() {
		fg := s.palColor(func(p palette) style.Color { return p.TextSubtle })
		hdr := ui.ButtonBase().Key(key).Label(s.trSig(label)).Expanded(expanded).Style(style.Grow(1), style.MinWidth(0), style.Height(style.Fill),
			style.Padding(0, 5), style.Gap(4), style.Radius(radiusBadge), style.Align(style.Center), style.Justify(style.Start), style.Cursor(style.CursorPointer),
			s.palStyle(func(p palette) style.Attr { return style.Hover(style.Background(p.SurfaceHover.Alpha(0.6))) }))
		hdr.Children(func() {
			ui.Icon(func() *ui.SVG {
				if expanded() {
					return kubai.ChevronDown()
				}
				return kubai.ChevronRight()
			}).Style(style.FontSize(11), style.TextColor(fg), style.NoShrink(true))
			ui.Text(s.trSig(label)).Style(style.FontSize(10.5), style.FontWeight(640), style.TextColor(fg), style.SingleLine(true), style.Grow(1), style.MinWidth(0))
			ui.Text(func() string { return fmt.Sprintf("%d", count()) }).Style(style.FontSize(10), style.FontFeatures("tnum"), style.TextColor(fg), style.SingleLine(true))
		}).OnClick(func() {
			*collapsed = !*collapsed
			pv.bumpGitLog()
		})
		if allowCreate {
			btn := toolbarIconBtn(s.pal, key+"-plus", s.trSig("New branch"), "", kubai.Plus(), false, false)
			btn.Style(style.Width(20), style.Height(20)).OnClick(func() { s.openGitLogBranchPrompt(pv, gitLogBranchPromptCreate, "", "") })
		}
	})
}

func (s *desktop) openGitLogBranchPrompt(pv *panelView, mode gitLogBranchPromptMode, src, draft string) {
	gl := &pv.gitLog
	gl.branchPromptMode, gl.branchPromptSource, gl.branchPromptDraft, gl.branchPromptFocus = mode, src, draft, true
	pv.bumpGitLog()
}

func (s *desktop) gitLogBranchPrompt(t domain.Thread, pv *panelView, target func() (string, string, string), mode gitLogBranchPromptMode) {
	gl := &pv.gitLog
	input, onChange := panelDraft(pv.rxInit().gitLogRev, &gl.branchPromptDraft, pv.bumpGitLog)
	title := gitLogValue(pv, func(gl *gitLogPanelState) string {
		if mode == gitLogBranchPromptRename {
			return s.trSig("Rename branch")()
		}
		if gl.branchPromptSource != "" {
			return fmt.Sprintf(s.trSig("Branch from %s")(), gl.branchPromptSource)
		}
		return s.trSig("New branch")()
	})
	close := func() {
		gl.branchPromptMode, gl.branchPromptDraft, gl.branchPromptFocus = gitLogBranchPromptNone, "", false
		pv.bumpGitLog()
	}
	submit := func() {
		name := strings.TrimSpace(input.Peek())
		if name == "" {
			return
		}
		source := gl.branchPromptSource
		close()
		if mode == gitLogBranchPromptRename {
			s.runGitLogAction(t, app.GitActionParams{Action: "rename_branch", Target: source, NewName: name}, fmt.Sprintf(s.tr("Renamed branch to %s"), name))
		} else {
			threadID, projectID, key := target()
			s.checkoutBranchAt(threadID, projectID, key, name, source, true, false)
		}
	}
	ui.Column().Key("gl-br-prompt").Style(style.Width(style.Fill), style.Padding(8, 8, 6, 8), style.Gap(5), style.NoShrink(true),
		style.BorderWidth(0, 0, 1, 0), style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle }))).Children(func() {
		ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(4)).Children(func() {
			ui.Text(title).Style(style.FontSize(10.5), style.FontWeight(620), style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.Primary })))
			toolbarIconBtn(s.pal, "gl-br-prompt-x", s.trSig("Cancel"), "", kubai.X(), false, false).Style(style.Width(18), style.Height(18)).OnClick(close)
		})
		box := ui.Row().Style(style.Width(style.Fill), style.Height(26), style.Padding(0, 6), style.Gap(4), style.Align(style.Center))
		styleGlassField(box, s.pal, nil).Children(func() {
			in := glassTextInput(s.pal, input)
			in.FocusRing(false)
			in.Placeholder(s.trSig("New branch name…")).OnChange(onChange).OnTextKey(gitLogFormKeys(submit, close)).Label(title).
				Style(style.Grow(1), style.MinWidth(0), style.FontSize(11), style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })))
			ui.Watch(gitLogValue(pv, func(gl *gitLogPanelState) bool { return gl.branchPromptFocus }), func(focus, _ bool) {
				if focus {
					gl.branchPromptFocus = false
					in.Focus()
					pv.bumpGitLog()
				}
			})
			toolbarIconBtn(s.pal, "gl-br-prompt-ok", s.trSig("Confirm"), "", kubai.Check(), true,
				func() bool { return strings.TrimSpace(input.Get()) == "" }).Style(style.Width(20), style.Height(20)).OnClick(submit)
		})
	})
}

func gitLogFormKeys(submit, close func()) func(ui.TextKey) bool {
	return func(key ui.TextKey) bool {
		switch key.Key {
		case ui.KeyEnter:
			submit()
			return true
		case ui.KeyEscape:
			close()
			return true
		default:
			return false
		}
	}
}

func (s *desktop) gitLogBranchRow(t domain.Thread, pv *panelView, br workspace.GitBranchInfo, currentBranch, filter func() string, target func() (string, string, string)) {
	gl := &pv.gitLog
	selected := func() bool { return filter() == br.Name }
	current := func() bool { return br.Current || !br.Remote && currentBranch() == br.Name }
	open := ui.NewSignal(false)
	menuTarget := gitLogValue(pv, func(gl *gitLogPanelState) string { return gl.branchMenuTarget })
	ui.Watch(menuTarget, func(target, _ string) {
		if target != br.Name && open.Peek() {
			open.Set(false)
		}
	})
	ui.Watch(open.Get, func(value, _ bool) {
		if value {
			gl.branchMenuTarget = br.Name
		} else if gl.branchMenuTarget == br.Name {
			gl.branchMenuTarget = ""
		} else {
			return
		}
		pv.bumpGitLog()
	})
	wrap := ui.Row().Key("gl-br-item-"+br.Name).Style(style.Width(style.Fill), style.Height(26), style.Padding(0, 3, 0, 6), style.Gap(3),
		style.Radius(radiusControl), style.Align(style.Center), s.palStyle(func(p palette) style.Attr {
			base := style.Transparent
			if selected() || open.Get() {
				base = p.SidebarRowSelected
			}
			return style.Of(style.Background(base), p.TransitionAttr, style.Hover(style.Background(p.SurfaceHover)))
		}))
	hover := workspaceHover(wrap)
	wrap.Children(func() {
		ui.ButtonBase().Key("gl-br-sel-"+br.Name).Label(br.Name).AccessSelected(selected).
			Style(style.Grow(1), style.MinWidth(0), style.Height(style.Fill), style.Gap(5), style.Align(style.Center), style.Justify(style.Start), style.Cursor(style.CursorPointer)).
			Children(func() {
				ui.Show(current, func() {
					ui.Box().Style(style.Width(5.5), style.Height(5.5), style.Radius(3), style.NoShrink(true), style.Background(s.palColor(func(p palette) style.Color { return p.Primary })))
				}, func() {
					ui.Icon(kubai.GitBranch()).Style(style.FontSize(11), style.NoShrink(true), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })))
				})
				ui.Text(br.Name).Style(style.FontSize(11), style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0),
					s.palStyle(func(p palette) style.Attr {
						if selected() || current() {
							return style.Of(style.Font(p.CodeFont), style.FontWeight(600), style.TextColor(p.Text))
						}
						return style.Of(style.Font(p.CodeFont), style.FontWeight(480), style.TextColor(p.TextMuted))
					}))
			}).OnClick(func() {
			next := br.Name
			if gl.branchFilter == next {
				next = ""
			}
			s.setGitLogFilter(t, pv, next)
		})
		ui.Show(func() bool { return hover.Get() || wrap.FocusWithin() || selected() || open.Get() }, func() {
			btn := ui.ButtonBase().Key("gl-br-more-"+br.Name).Label(func() string { return s.trSig("Branch actions")() + ": " + br.Name }).
				Style(style.Width(20), style.Height(20), style.Radius(radiusBadge), style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
					style.Cursor(style.CursorPointer), s.palStyle(func(p palette) style.Attr {
						if open.Get() {
							return style.Background(p.SurfaceRaised)
						}
						return style.Hover(style.Background(p.SurfaceRaised))
					}))
			btn.Children(func() {
				ui.Icon(kubai.Ellipsis()).Style(style.FontSize(12), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })))
			})
			liquidPopover("gl-br-pop-"+br.Name, btn, open, overlay.Right, s.pal, s.stageAnimActive, func() {
				s.gitLogBranchMenu(t, pv, br, current, target, open)
			})
		})
	})
}

func (s *desktop) gitLogBranchMenu(t domain.Thread, pv *panelView, br workspace.GitBranchInfo, current func() bool,
	target func() (string, string, string), open *ui.Signal[bool],
) {
	inOtherWorktree := !br.Remote && br.Worktree != ""
	ui.Column().Style(style.Width(204), style.Gap(2)).Children(func() {
		ui.Text(br.Name).Style(style.FontSize(11), style.FontWeight(600), style.Padding(2, 8, 4, 8), style.SingleLine(true), style.Ellipsis("…"), s.workspaceCodeStyle())
		row := func(key, label string, icon *ui.SVG, danger, disabled bool, fn func()) {
			s.gitLogMenuRow(key, label, icon, danger, disabled, func() { open.Set(false); fn() })
		}
		ui.Show(func() bool { return !current() }, func() {
			label := "Checkout branch"
			if br.Remote {
				label = "Checkout & track"
			}
			row("gl-bm-co", label, kubai.CornerDownRight(), false, inOtherWorktree, func() {
				threadID, projectID, key := target()
				s.checkoutTopbarBranch(threadID, projectID, key, br.Name, false, br.Remote)
			})
		})
		row("gl-bm-new", "New branch from here", kubai.GitBranch(), false, false,
			func() { s.openGitLogBranchPrompt(pv, gitLogBranchPromptCreate, br.Name, "") })
		ui.Show(func() bool { return !current() }, func() {
			row("gl-bm-merge", "Merge into current", kubai.GitPullRequest(), false, false, func() {
				s.runGitLogAction(t, app.GitActionParams{Action: "merge", Target: br.Name}, fmt.Sprintf(s.tr("Merged %s"), br.Name))
			})
			row("gl-bm-rebase", "Rebase current onto this", kubai.GitCompare(), false, false, func() {
				s.runGitLogAction(t, app.GitActionParams{Action: "rebase", Target: br.Name}, fmt.Sprintf(s.tr("Rebased onto %s"), br.Name))
			})
		})
		if !br.Remote {
			s.workspaceHairline()
			row("gl-bm-ren", "Rename branch", kubai.Pencil(), false, inOtherWorktree,
				func() { s.openGitLogBranchPrompt(pv, gitLogBranchPromptRename, br.Name, br.Name) })
			ui.Show(func() bool { return !current() }, func() {
				row("gl-bm-del", "Delete branch", kubai.Trash2(), true, inOtherWorktree, func() {
					s.askWithPath(s.tr("Delete branch"), fmt.Sprintf(s.tr("Delete local branch %s?"), br.Name), br.Name, s.tr("Delete"), func() {
						s.runGitLogAction(t, app.GitActionParams{Action: "delete_branch", Target: br.Name}, fmt.Sprintf(s.tr("Deleted branch %s"), br.Name))
					})
				})
			})
		}
	})
}

func (s *desktop) gitLogMenuRow(key, label string, icon *ui.SVG, danger, disabled bool, fn func()) {
	title := s.trSig(label)
	btn := ui.ButtonBase().Key(key).Label(title).Disabled(disabled).Style(style.Width(style.Fill), style.Height(28), style.Padding(0, 8), style.Gap(7),
		style.Radius(radiusControl), style.Align(style.Center), style.Justify(style.Start), style.Cursor(style.CursorPointer),
		s.palStyle(func(p palette) style.Attr {
			fg, hover := p.Text, p.SurfaceHover
			if danger {
				fg, hover = p.Danger, p.DangerSurface
			}
			return style.Of(style.TextColor(fg), p.TransitionAttr, style.Hover(style.Background(hover)),
				style.Disabled(style.Cursor(style.CursorNotAllowed), style.Opacity(0.45)))
		}))
	btn.Children(func() {
		ui.Icon(icon).Style(style.FontSize(12.5), style.NoShrink(true))
		ui.Text(title).Style(style.FontSize(12), style.FontWeight(500), style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0))
	}).OnClick(fn)
}

type gitLogTableRow struct {
	commit workspace.GitCommitInfo
	graph  gitGraphRow
	more   bool
}

func (s *desktop) renderGitLogGraphTable(t domain.Thread, pv *panelView, width func() float32, compact bool) {
	gl := &pv.gitLog
	showAuthor := func() bool { return !compact && width() >= 440 }
	showDate := func() bool { return width() >= 320 }
	showHash := func() bool { return !compact && width() >= 260 }
	now := time.Now()
	hasCommits := gitLogValue(pv, func(gl *gitLogPanelState) bool { return len(gl.commits) != 0 })
	ui.Column().Key("gitlog-table-col-"+t.ID).Style(style.Grow(1), style.Height(style.Fill), style.MinWidth(0), style.MinHeight(0), style.Overflow(style.Clip)).Children(func() {
		ui.Row().Key("gitlog-table-hdr").Style(style.Width(style.Fill), style.MinWidth(0), style.Height(24), style.Padding(0, scrollbarCompactGutter+8, 0, 8),
			style.Gap(8), style.Align(style.Center), style.NoShrink(true), style.BorderWidth(0, 0, 1, 0), s.palStyle(func(p palette) style.Attr {
				return style.Of(style.Background(p.Surface.Alpha(0.24)), style.BorderColor(p.BorderSubtle), style.TextColor(p.TextSubtle))
			})).Children(func() {
			ui.Text(s.trSig("Commit")).Style(style.FontSize(10.5), style.FontWeight(620), style.SingleLine(true), style.Grow(1), style.MinWidth(0))
			ui.Show(showAuthor, func() {
				ui.Text(s.trSig("Author")).Style(style.FontSize(10.5), style.FontWeight(620), style.SingleLine(true), style.Width(82), style.NoShrink(true))
			})
			ui.Show(showDate, func() {
				ui.Text(s.trSig("Date")).Style(style.FontSize(10.5), style.FontWeight(620), style.SingleLine(true), style.Width(56), style.TextAlign(style.End), style.NoShrink(true))
			})
			ui.Show(showHash, func() {
				ui.Text(s.trSig("Hash")).Style(style.FontSize(10.5), style.FontWeight(620), style.SingleLine(true), style.Width(54), style.TextAlign(style.End), style.NoShrink(true))
			})
		})
		err := gitLogValue(pv, func(gl *gitLogPanelState) string { return gl.errMsg })
		ui.Show(func() bool { return err() != "" }, func() {
			ui.Row().Key("gitlog-err").Style(style.Width(style.Fill), style.Padding(8, 12), style.Gap(8), style.Align(style.Center), style.BorderWidth(0, 0, 1, 0),
				s.palStyle(func(p palette) style.Attr {
					return style.Of(style.Background(p.DangerSurface), style.TextColor(p.Danger), style.BorderColor(p.Danger.Alpha(0.25)))
				})).Children(func() {
				ui.Icon(kubai.CircleAlert()).Style(style.FontSize(13), style.NoShrink(true))
				ui.Text(err).Style(style.FontSize(11.5), style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0))
			})
		})
		ui.Show(hasCommits, func() {
			list := ui.List(gl.commitRows, func(row gitLogTableRow) string { return row.commit.Hash }, func(row gitLogTableRow, _ ui.ListRow) {
				if row.more {
					s.gitLogMore(t, pv)
				} else {
					s.gitLogCommitRow(t, pv, row, now, width, showAuthor, showDate, showHash)
				}
			})
			list.Key("gitlog-list-"+t.ID).TrackScroll(gl.commitScroll).Style(style.Width(style.Fill), style.Grow(1), style.MinHeight(0),
				style.Padding(2, scrollbarCompactGutter, 4, 0)).ScrollbarInsets(style.Pad(2, 0, 2, 0))
		}, func() {
			loading := gitLogValue(pv, func(gl *gitLogPanelState) bool { return gl.loading })
			ui.Show(loading, func() {
				s.gitLogLoading("gitlog-loading", "Loading commit history…")
			}, func() {
				s.gitLogEmptyHistory(t, pv)
			})
		})
	})
}

func (s *desktop) gitLogLoading(key, message string) {
	ui.Column().Key(key).Style(style.Grow(1), style.Width(style.Fill), style.MinHeight(60), style.Align(style.Center), style.Justify(style.Center), style.Gap(8), style.Padding(16)).Children(func() {
		paintSpinningIcon(key+"-spin", kubai.LoaderCircle(), 15, 15, s.palColor(func(p palette) style.Color { return p.Primary }), time.Second, s.reduceMotion)
		ui.Text(s.trSig(message)).Style(style.FontSize(11.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })))
	})
}

func (s *desktop) gitLogEmptyHistory(t domain.Thread, pv *panelView) {
	filtered := gitLogValue(pv, func(gl *gitLogPanelState) bool { return strings.TrimSpace(gl.search) != "" || gl.branchFilter != "" })
	ui.Column().Key("gitlog-empty").Style(style.Grow(1), style.Width(style.Fill), style.MinHeight(100), style.Align(style.Center), style.Justify(style.Center),
		style.Gap(8), style.Padding(16)).Children(func() {
		ui.Icon(kubai.History()).Style(style.FontSize(20), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })))
		ui.Text(func() string {
			if filtered() {
				return s.trSig("No matching commits")()
			}
			return s.trSig("No commits yet")()
		}).Style(style.FontSize(12.5), style.FontWeight(560), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })))
		ui.Show(filtered, func() {
			s.ghPillAction("gitlog-clear-filters", s.trSig("Clear filters"), kubai.X(), false, false, func() {
				gl := &pv.gitLog
				gl.search, gl.branchFilter, gl.firstParent = "", "", false
				pv.bumpGitLog()
				s.loadGitLog(t, false)
			})
		})
	})
}

func (s *desktop) gitLogMore(t domain.Thread, pv *panelView) {
	loading := gitLogValue(pv, func(gl *gitLogPanelState) bool { return gl.loadingMore })
	ui.Row().Key("gitlog-load-more-row").Style(style.Width(style.Fill), style.Height(34), style.Align(style.Center), style.Justify(style.Center), style.Padding(2, 12)).Children(func() {
		btn := ui.ButtonBase().Key("gitlog-load-more").Label(s.trSig("Load more commits")).Disabled(loading).
			Style(style.Height(24), style.Padding(0, 12), style.Gap(6), style.Radius(radiusControl), style.Align(style.Center), style.Justify(style.Center),
				style.Cursor(style.CursorPointer), style.BorderWidth(1), s.palStyle(func(p palette) style.Attr {
					return style.Of(style.Background(p.Surface), style.BorderColor(p.BorderSubtle), style.TextColor(p.TextMuted), style.Hover(style.Background(p.SurfaceHover)))
				}))
		btn.Children(func() {
			ui.Show(loading, func() {
				paintSpinningIcon("gitlog-more-spin", kubai.LoaderCircle(), 11.5, 11.5, s.palColor(func(p palette) style.Color { return p.Primary }), time.Second, s.reduceMotion)
			})
			ui.Text(s.trSig("Load more commits")).Style(style.FontSize(11.5), style.SingleLine(true))
		}).OnClick(func() { s.loadGitLog(t, true) })
	})
}

func (s *desktop) gitLogCommitRow(t domain.Thread, pv *panelView, entry gitLogTableRow, now time.Time, width func() float32,
	showAuthor, showDate, showHash func() bool,
) {
	cm := entry.commit
	selected := gitLogValue(pv, func(gl *gitLogPanelState) bool { return gl.selectedHash == cm.Hash })
	graphWidth := gitLogValue(pv, func(gl *gitLogPanelState) float32 { return gitGraphColumnWidth(gl.graphMaxCols) })
	row := ui.ButtonBase().Key("gl-commit-"+cm.Hash).Label(cm.Subject).AccessSelected(selected).
		Style(style.Width(style.Fill), style.Height(30), style.Padding(0, 8, 0, 4), style.Gap(6), style.Align(style.Center),
			style.Justify(style.Start), style.Cursor(style.CursorPointer), s.palStyle(func(p palette) style.Attr {
				if selected() {
					return style.Background(p.SidebarRowSelected)
				}
				return style.Hover(style.Background(p.SurfaceHover))
			}))
	ui.Effect(func() {
		_ = selected()
		_ = s.pal()
		row.Repaint()
	})
	row.DrawOver(func(pt *ui.Painter, r ui.Rect) {
		if ui.Untrack(selected) {
			pt.Fill(ui.Rect{X: r.X, Y: r.Y + 4, W: 2.5, H: max(0, r.H-8)}, s.palPeek().Primary, 1.25)
		}
	})
	row.Children(func() {
		graph := ui.Box().Key("gl-graph-"+cm.Hash).Style(style.Width(graphWidth), style.Height(style.Fill), style.NoShrink(true))
		ui.Effect(func() {
			_ = s.rxInit().theme.Get()
			_ = s.pal()
			graph.Repaint()
		})
		graph.Draw(func(pt *ui.Painter, r ui.Rect) { paintGitGraphCell(pt, r, entry.graph, s.palPeek()) })
		ui.Row().Style(style.Grow(1), style.MinWidth(0), style.Gap(5), style.Align(style.Center)).Children(func() {
			if len(cm.Refs) > 0 {
				ui.DynamicOn(func() int {
					if width() < 510 {
						return 1
					}
					return 2
				}, func(count int) { renderGitRefBadges(s.pal, cm.Refs, count, "gl-row-"+cm.ShortHash) })
			}
			ui.Text(cm.Subject).Style(style.FontSize(12.2), style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0),
				s.palStyle(func(p palette) style.Attr {
					if cm.IsHead || selected() {
						return style.Of(style.FontWeight(580), style.TextColor(p.Text))
					}
					fg := p.Text
					if len(cm.Parents) > 1 {
						fg = p.TextMuted
					}
					return style.Of(style.FontWeight(480), style.TextColor(fg))
				}))
		})
		ui.Show(showAuthor, func() {
			ui.Text(cm.AuthorName).Style(style.FontSize(11.5), style.SingleLine(true), style.Ellipsis("…"), style.Width(82), style.NoShrink(true),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })))
		})
		ui.Show(showDate, func() {
			ui.Text(func() string {
				_ = s.rxInit().language.Get()
				return formatGitLogTime(cm.AuthorUnix, now, s.isZH())
			}).Style(style.FontSize(11), style.FontFeatures("tnum"), style.SingleLine(true), style.Width(56), style.TextAlign(style.End), style.NoShrink(true),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })))
		})
		ui.Show(showHash, func() {
			ui.Text(cm.ShortHash).Style(style.FontSize(11), style.FontFeatures("tnum"), style.SingleLine(true), style.Width(54), style.TextAlign(style.End), style.NoShrink(true), s.workspaceCodeStyle())
		})
	}).OnClick(func() {
		s.selectGitLogCommit(t, cm.Hash)
		if !pv.gitLog.showDetails {
			pv.gitLog.showDetails = true
			pv.bumpGitLog()
		}
	})
}

func (s *desktop) renderGitLogDetailsPane(t domain.Thread, pv *panelView, target func() (string, string, string), width func() float32) {
	diffPath := gitLogValue(pv, func(gl *gitLogPanelState) string { return gl.diffFilePath })
	ui.Column().Key("gitlog-details-pane-"+t.ID).Style(style.Width(width), style.Height(style.Fill), style.MinWidth(0), style.MinHeight(0),
		style.NoShrink(true), style.Overflow(style.Clip), s.gitLogSideWash(), style.BorderWidth(0, 0, 0, 1),
		style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle }))).Children(func() {
		ui.DynamicOn(diffPath, func(file string) {
			if file != "" {
				s.renderGitLogCommitDiffView(pv, file)
			} else {
				s.gitLogSelectedCommit(t, pv, target)
			}
		})
	})
}

func (s *desktop) gitLogSelectedCommit(t domain.Thread, pv *panelView, target func() (string, string, string)) {
	type selection struct {
		hash, err string
		detail    *workspace.GitCommitDetail
		loading   bool
	}
	current := gitLogValue(pv, func(gl *gitLogPanelState) selection {
		detail := gl.detail
		if detail != nil && detail.Hash != gl.selectedHash {
			detail = nil
		}
		return selection{gl.selectedHash, gl.detailErr, detail, gl.detailLoading && detail == nil}
	})
	ui.DynamicOn(current, func(sel selection) {
		switch {
		case sel.loading:
			s.gitLogLoading("gitlog-det-load", "Loading commit details…")
		case sel.err != "":
			s.gitLogDetailsMessage("gitlog-det-err", kubai.CircleAlert(), sel.err, true)
		case sel.hash != "":
			if detail := sel.detail; detail != nil {
				s.gitLogCommitDetails(t, pv, detail, target, false)
				return
			}
			for _, commit := range pv.gitLog.commits {
				if commit.Hash == sel.hash {
					s.gitLogCommitDetails(t, pv, &workspace.GitCommitDetail{
						Hash: commit.Hash, ShortHash: commit.ShortHash, AuthorName: commit.AuthorName, AuthorEmail: commit.AuthorEmail,
						AuthorUnix: commit.AuthorUnix, Subject: commit.Subject, Parents: commit.Parents, Refs: commit.Refs,
					}, target, commit.IsHead)
					break
				}
			}
		}
	})
}

func (s *desktop) gitLogDetailsMessage(key string, icon *ui.SVG, message string, danger bool) {
	ui.Column().Key(key).Style(style.Grow(1), style.Width(style.Fill), style.Align(style.Center), style.Justify(style.Center), style.Gap(8), style.Padding(16),
		style.TextColor(s.palColor(func(p palette) style.Color {
			if danger {
				return p.Danger
			}
			return p.TextMuted
		}))).Children(func() {
		ui.Icon(icon).Style(style.FontSize(18))
		ui.Text(message).Style(style.FontSize(11.5), style.TextAlign(style.Center))
	})
}

func (s *desktop) gitLogCommitDetails(t domain.Thread, pv *panelView, detail *workspace.GitCommitDetail, target func() (string, string, string), head bool) {
	for _, ref := range detail.Refs {
		head = head || ref.Kind == workspace.GitRefHead
	}
	isHead := gitLogValue(pv, func(gl *gitLogPanelState) bool { return head || gl.headHash == detail.Hash })
	ui.Column().Key("gitlog-det-meta").Style(style.Width(style.Fill), style.Padding(10, 12, 9, 12), style.Gap(6), style.NoShrink(true),
		style.BorderWidth(0, 0, 1, 0), style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle }))).Children(func() {
		ui.Text(detail.Subject).Style(style.FontSize(12.5), style.FontWeight(620), style.LineHeight(1.38), style.TextColor(s.palColor(func(p palette) style.Color { return p.Text }))).Selectable()
		if len(detail.Refs) > 0 {
			ui.Row().Style(style.Width(style.Fill), style.Gap(4), style.Wrap(true), style.Align(style.Center)).Children(func() {
				renderGitRefBadges(s.pal, detail.Refs, 0, "gl-det-"+detail.ShortHash)
			})
		}
		if detail.Body != "" {
			ui.ScrollView().Key("gitlog-det-body-"+detail.ShortHash).Style(style.Width(style.Fill), style.MaxHeight(64), style.Padding(0, scrollbarCompactGutter, 0, 0)).
				ScrollbarInsets(style.Pad(2, 0, 2, 0)).Children(func() {
				ui.Text(detail.Body).Style(style.FontSize(11.5), style.LineHeight(1.42), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted }))).Selectable()
			})
		}
		ui.Row().Style(style.Width(style.Fill), style.Gap(6), style.Align(style.Center)).Children(func() {
			author := detail.AuthorName
			if detail.AuthorEmail != "" {
				author += " <" + detail.AuthorEmail + ">"
			}
			ui.Text(author).Style(style.FontSize(11), style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })))
			if detail.AuthorUnix > 0 {
				ui.Text(time.Unix(detail.AuthorUnix, 0).Format("2006-01-02 15:04")).Style(style.FontSize(10.5), style.FontFeatures("tnum"), style.SingleLine(true),
					style.NoShrink(true), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })))
			}
		})
		s.gitLogCommitActions(t, pv, detail, isHead)
		mode := gitLogValue(pv, func(gl *gitLogPanelState) gitLogInlineMode { return gl.inlineMode })
		ui.DynamicOn(mode, func(form gitLogInlineMode) { s.renderGitLogCommitInlineForm(t, pv, detail, target, form) })
	})
	ui.Row().Key("gitlog-files-hdr").Style(style.Width(style.Fill), style.Height(26), style.Padding(0, 12), style.Gap(6), style.Align(style.Center), style.NoShrink(true),
		style.BorderWidth(0, 0, 1, 0), s.palStyle(func(p palette) style.Attr {
			return style.Of(style.Background(p.Surface.Alpha(0.24)), style.BorderColor(p.BorderSubtle), style.TextColor(p.TextMuted))
		})).Children(func() {
		ui.Text(func() string { return fmt.Sprintf("%d %s", len(detail.Files), s.trSig("changed files")()) }).
			Style(style.FontSize(11), style.FontWeight(580), style.FontFeatures("tnum"), style.SingleLine(true))
		renderDiffDeltaPair(s.pal, detail.TotalAdded, detail.TotalRemoved, 10.5, 560)
	})
	if len(detail.Files) == 0 {
		ui.Column().Key("gitlog-files-empty").Style(style.Grow(1), style.Width(style.Fill), style.Align(style.Center), style.Justify(style.Center), style.Padding(12)).Children(func() {
			ui.Text(s.trSig("No file changes in this commit")).Style(style.FontSize(11.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })))
		})
		return
	}
	list := ui.List(detail.Files, func(f workspace.GitCommitFile) string { return f.Path }, func(f workspace.GitCommitFile, _ ui.ListRow) {
		s.gitLogFileRow(t, detail.Hash, f)
	})
	list.Key("gitlog-files-list-"+detail.Hash).TrackScroll(pv.gitLog.filesScroll).Style(style.Width(style.Fill), style.Grow(1), style.MinHeight(0),
		style.Padding(2, scrollbarCompactGutter, 4, 0)).ScrollbarInsets(style.Pad(2, 0, 2, 0))
}

func (s *desktop) gitLogFileRow(t domain.Thread, hash string, f workspace.GitCommitFile) {
	base := path.Base(f.Path)
	dir := path.Dir(f.Path)
	if dir == "." {
		dir = ""
	}
	subPath := dir
	if f.OldPath != "" && f.OldPath != f.Path {
		subPath = "← " + path.Base(f.OldPath)
		if dir != "" {
			subPath += " · " + dir
		}
	}
	wrap := ui.Row().Key("gl-file-wrap-"+f.Path).Style(style.Width(style.Fill), style.Height(28), style.Padding(0, 6, 0, 8), style.Gap(4),
		style.Align(style.Center), s.palStyle(func(p palette) style.Attr { return style.Hover(style.Background(p.SurfaceHover)) }))
	hover := workspaceHover(wrap)
	wrap.Children(func() {
		row := ui.ButtonBase().Key("gl-file-"+f.Path).Label(f.Path).Style(style.Grow(1), style.MinWidth(0), style.Height(style.Fill), style.Gap(6), style.Align(style.Center),
			style.Justify(style.Start), style.Cursor(style.CursorPointer))
		row.Children(func() {
			s.workspaceStatusChip(func() string { return f.Status }, func(p palette) (style.Color, style.Color) { return gitStatusPalette(p, f.Status) })
			fileIconView(f.Path, 13)
			ui.Text(base).Style(style.FontSize(11.5), style.FontWeight(520), style.SingleLine(true), style.Ellipsis("…"),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })))
			if subPath != "" {
				ui.Text(subPath).Style(style.FontSize(10.5), style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })))
			} else {
				ui.Spacer()
			}
			if f.Binary {
				ui.Text(s.trSig("Binary")).Style(style.FontSize(10), style.SingleLine(true), style.NoShrink(true), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })))
			} else {
				renderDiffDeltaPair(s.pal, f.Added, f.Removed, 10.5, 540)
			}
		}).OnClick(func() { s.openGitCommitFileDiff(t, hash, f) })
		if f.Status != "D" {
			ui.Show(func() bool { return hover.Get() || wrap.FocusWithin() }, func() {
				toolbarIconBtn(s.pal, "gl-file-restore-"+f.Path, func() string { return s.trSig("Restore file from commit")() + ": " + f.Path },
					"", kubai.RotateCcw(), false, false).Style(style.Width(20), style.Height(20)).OnClick(func() {
					s.runGitLogAction(t, app.GitActionParams{Action: "restore_file", Target: hash, Path: f.Path}, fmt.Sprintf(s.tr("Restored %s"), base))
				})
			})
		}
	})
}

func (s *desktop) gitLogCommitActions(t domain.Thread, pv *panelView, d *workspace.GitCommitDetail, isHead func() bool) {
	gl := &pv.gitLog
	busy := gitLogValue(pv, func(gl *gitLogPanelState) bool { return gl.actionBusy != "" })
	mode := gitLogValue(pv, func(gl *gitLogPanelState) gitLogInlineMode { return gl.inlineMode })
	more := ui.NewSignal(gl.commitMenuOpen)
	ui.Watch(gitLogValue(pv, func(gl *gitLogPanelState) bool { return gl.commitMenuOpen }), func(open, _ bool) {
		more.Set(open)
	})
	ui.Watch(more.Get, func(open, _ bool) {
		if open != gl.commitMenuOpen {
			gl.commitMenuOpen = open
			pv.bumpGitLog()
		}
	})
	ui.Row().Style(style.Width(style.Fill), style.Gap(5), style.Align(style.Center), style.Wrap(true)).Children(func() {
		s.gitLogActionPill("gitlog-copy-hash-"+d.ShortHash, func() string { return d.ShortHash }, s.trSig("Copy commit hash"), kubai.Copy(),
			func() bool { return false }, func() bool { return false }, func() {
				ui.Current().Clipboard().SetText(d.Hash)
				s.pushInfoToast(fmt.Sprintf(s.tr("Copied %s"), d.ShortHash))
			})
		s.gitLogActionPill("gitlog-new-branch-btn", s.trSig("New branch"), s.trSig("New branch from commit"), kubai.GitBranch(),
			func() bool { return mode() == gitLogInlineNewBranch }, busy, func() { s.toggleGitLogInlineForm(pv, gitLogInlineNewBranch, "") })
		ui.Show(isHead, func() {
			s.gitLogActionPill("gitlog-amend-btn", s.trSig("Edit message"), s.trSig("Edit commit message"), kubai.Pencil(),
				func() bool { return mode() == gitLogInlineAmend }, busy, func() {
					message := d.Subject
					if d.Body != "" {
						message += "\n\n" + d.Body
					}
					s.toggleGitLogInlineForm(pv, gitLogInlineAmend, message)
				})
		}, func() {
			s.gitLogActionPill("gitlog-cherrypick-btn", s.trSig("Cherry-Pick"), s.trSig("Cherry-pick commit onto current branch"),
				kubai.GitFork(), func() bool { return false }, busy, func() {
					s.runGitLogAction(t, app.GitActionParams{Action: "cherry_pick", Target: d.Hash}, fmt.Sprintf(s.tr("Cherry-picked %s"), d.ShortHash))
				})
		})
		moreBtn := s.gitLogActionPill("gitlog-commit-more", nil, s.trSig("More commit actions"), kubai.Ellipsis(), more.Get, busy, nil)
		liquidPopover("gitlog-commit-pop-"+d.ShortHash, moreBtn, more, overlay.Bottom, s.pal, s.stageAnimActive, func() {
			s.gitLogCommitMenu(t, pv, d, isHead, more)
		})
		if len(d.Parents) > 0 {
			ui.Spacer()
		}
		for index, parent := range d.Parents {
			short := parent[:min(7, len(parent))]
			label := func() string { return s.trSig("Jump to parent commit")() + ": " + short }
			btn := ui.ButtonBase().Key(fmt.Sprintf("gl-par-%d-%s", index, short)).Label(label).Style(style.Height(20), style.Padding(0, 5.5),
				style.Radius(radiusBadge), style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer),
				style.BorderWidth(1), s.palStyle(func(p palette) style.Attr {
					return style.Of(style.Background(p.Surface.Alpha(0.65)), style.BorderColor(p.BorderSubtle),
						style.Hover(style.Background(p.SurfaceHover), style.BorderColor(p.Border)))
				}))
			btn.Children(func() {
				ui.Text("↑ "+short).Style(style.FontSize(10), style.FontFeatures("tnum"), style.SingleLine(true), s.workspaceCodeStyle())
			}).OnClick(func() { s.selectGitLogCommit(t, parent) })
			overlay.Tooltip(btn, s.trSig("Jump to parent commit"), overlay.TooltipProps{})
		}
	})
}

func (s *desktop) gitLogActionPill(key string, label, tip func() string, icon *ui.SVG, active, disabled func() bool, click func()) ui.Element {
	btn := ui.ButtonBase().Key(key).Label(tip).Disabled(disabled).Style(style.Height(23), style.Padding(0, 7), style.Gap(4), style.Radius(radiusBadge),
		style.Align(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer), style.BorderWidth(1), s.palStyle(func(p palette) style.Attr {
			bg, border, fg := p.Surface.Alpha(0.75), p.BorderSubtle, p.TextMuted
			if active() {
				bg, border, fg = p.Primary.Alpha(0.14), p.Primary.Alpha(0.38), p.Primary
			}
			return style.Of(style.Background(bg), style.BorderColor(border), style.TextColor(fg), p.TransitionAttr,
				style.Hover(style.Background(p.SurfaceHover), style.BorderColor(p.Border)), style.Disabled(style.Opacity(0.55)))
		}))
	btn.Children(func() {
		ui.Icon(icon).Style(style.FontSize(10.5), style.NoShrink(true))
		if label != nil {
			ui.Text(label).Style(style.FontSize(11), style.FontWeight(540), style.SingleLine(true))
		}
	})
	if click != nil {
		btn.OnClick(click)
	}
	overlay.Tooltip(btn, tip, overlay.TooltipProps{})
	return btn
}

func (s *desktop) gitLogCommitMenu(t domain.Thread, pv *panelView, d *workspace.GitCommitDetail, isHead func() bool, open *ui.Signal[bool]) {
	ui.Column().Style(style.Width(218), style.Gap(2)).Children(func() {
		row := func(key, label string, icon *ui.SVG, danger bool, run func()) {
			s.gitLogMenuRow(key, label, icon, danger, false, func() { open.Set(false); run() })
		}
		ui.Show(func() bool { return !isHead() }, func() {
			row("gl-cm-cp", "Cherry-Pick", kubai.GitFork(), false, func() {
				s.runGitLogAction(t, app.GitActionParams{Action: "cherry_pick", Target: d.Hash}, fmt.Sprintf(s.tr("Cherry-picked %s"), d.ShortHash))
			})
		})
		row("gl-cm-tag", "New tag", kubai.Plus(), false, func() { s.toggleGitLogInlineForm(pv, gitLogInlineNewTag, "") })
		row("gl-cm-co", "Checkout revision", kubai.CornerDownRight(), false, func() {
			s.runGitLogAction(t, app.GitActionParams{Action: "checkout_commit", Target: d.Hash}, fmt.Sprintf(s.tr("Checked out %s"), d.ShortHash))
		})
		row("gl-cm-rev", "Revert commit", kubai.Undo2(), false, func() {
			s.runGitLogAction(t, app.GitActionParams{Action: "revert", Target: d.Hash}, fmt.Sprintf(s.tr("Reverted %s"), d.ShortHash))
		})
		if len(d.Parents) > 0 {
			ui.Show(isHead, func() {
				row("gl-cm-undo", "Undo commit (keep changes)", kubai.RotateCcw(), false, func() {
					s.runGitLogAction(t, app.GitActionParams{Action: "undo_commit"}, s.tr("Undid latest commit"))
				})
			})
		}
		for _, ref := range d.Refs {
			if ref.Kind == workspace.GitRefTag {
				row("gl-cm-deltag-"+ref.Name, fmt.Sprintf(s.tr("Delete tag %s"), ref.Name), kubai.Trash2(), true, func() {
					s.runGitLogAction(t, app.GitActionParams{Action: "delete_tag", Target: ref.Name}, fmt.Sprintf(s.tr("Deleted tag %s"), ref.Name))
				})
			}
		}
		s.workspaceHairline()
		row("gl-cm-reset", "Reset current branch to here…", kubai.History(), true, func() {
			pv.gitLog.inlineMode = gitLogInlineReset
			if pv.gitLog.inlineResetMode == "" {
				pv.gitLog.inlineResetMode = "mixed"
			}
			pv.bumpGitLog()
		})
	})
}

func (s *desktop) toggleGitLogInlineForm(pv *panelView, mode gitLogInlineMode, draft string) {
	gl := &pv.gitLog
	if gl.inlineMode == mode {
		gl.closeInlineForms()
	} else {
		gl.inlineMode, gl.inlineDraft, gl.inlineFocus = mode, draft, true
	}
	pv.bumpGitLog()
}

func (s *desktop) renderGitLogCommitInlineForm(t domain.Thread, pv *panelView, detail *workspace.GitCommitDetail, target func() (string, string, string), mode gitLogInlineMode) {
	if mode == gitLogInlineNone {
		return
	}
	close := func() {
		pv.gitLog.closeInlineForms()
		pv.bumpGitLog()
	}
	if mode == gitLogInlineReset {
		s.gitLogResetForm(t, pv, detail, close)
		return
	}
	draft, onChange := panelDraft(pv.rxInit().gitLogRev, &pv.gitLog.inlineDraft, pv.bumpGitLog)
	placeholder, label, icon := "New branch name…", "Create", kubai.GitBranch()
	switch mode {
	case gitLogInlineNewTag:
		placeholder, icon = "Tag name (e.g. v1.0.0)…", kubai.Plus()
	case gitLogInlineAmend:
		placeholder, label, icon = "Updated commit message…", "Save", kubai.Pencil()
	}
	submit := func() {
		text := strings.TrimSpace(draft.Peek())
		if text == "" {
			return
		}
		close()
		switch mode {
		case gitLogInlineNewBranch:
			threadID, projectID, key := target()
			s.checkoutBranchAt(threadID, projectID, key, text, detail.Hash, true, false)
		case gitLogInlineNewTag:
			s.runGitLogAction(t, app.GitActionParams{Action: "create_tag", Target: detail.Hash, NewName: text}, fmt.Sprintf(s.tr("Created tag %s"), text))
		case gitLogInlineAmend:
			s.runGitLogAction(t, app.GitActionParams{Action: "amend", Message: text}, s.tr("Updated commit message"))
		}
	}
	form := ui.Row().Key("gitlog-inline-form").Style(style.Width(style.Fill), style.MinHeight(28), style.Padding(0, 6), style.Gap(5), style.Align(style.Center))
	styleGlassField(form, s.pal, nil).Children(func() {
		ui.Icon(icon).Style(style.FontSize(11.5), style.NoShrink(true), style.TextColor(s.palColor(func(p palette) style.Color { return p.Primary })))
		input := glassTextInput(s.pal, draft)
		input.FocusRing(false)
		input.Placeholder(s.trSig(placeholder)).OnChange(onChange).OnTextKey(gitLogFormKeys(submit, close)).Label(s.trSig(placeholder)).
			Style(style.Grow(1), style.MinWidth(0), style.FontSize(11.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })))
		ui.Watch(gitLogValue(pv, func(gl *gitLogPanelState) bool { return gl.inlineFocus }), func(focus, _ bool) {
			if focus {
				pv.gitLog.inlineFocus = false
				input.Focus()
				pv.bumpGitLog()
			}
		})
		s.gitLogActionPill("gitlog-inline-ok", s.trSig(label), s.trSig(label), kubai.Check(), func() bool { return true },
			func() bool { return strings.TrimSpace(draft.Get()) == "" }, submit)
	})
}

func (s *desktop) gitLogResetForm(t domain.Thread, pv *panelView, d *workspace.GitCommitDetail, close func()) {
	selected := gitLogValue(pv, func(gl *gitLogPanelState) string { return gl.inlineResetMode })
	ui.Column().Key("gitlog-reset-card").Style(style.Width(style.Fill), style.Padding(8, 10), style.Gap(6), style.Radius(radiusControl),
		style.BorderWidth(1), s.palStyle(func(p palette) style.Attr {
			return style.Of(style.Background(p.SurfaceRaised), style.BorderColor(p.Warning.Alpha(0.45)))
		})).Children(func() {
		ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(6)).Children(func() {
			ui.Text(func() string { return fmt.Sprintf(s.trSig("Reset branch to %s")(), d.ShortHash) }).Style(style.FontSize(11.5), style.FontWeight(600),
				style.Grow(1), style.MinWidth(0), style.SingleLine(true), style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })))
			toolbarIconBtn(s.pal, "gitlog-reset-x", s.trSig("Cancel"), "", kubai.X(), false, false).Style(style.Width(18), style.Height(18)).OnClick(close)
		})
		ui.Row().Style(style.Width(style.Fill), style.Gap(4)).Children(func() {
			for _, mode := range []struct{ id, label string }{{"soft", "Soft"}, {"mixed", "Mixed"}, {"hard", "Hard"}} {
				active := func() bool { return selected() == mode.id }
				btn := ui.ButtonBase().Key("gl-rst-"+mode.id).Label(mode.label).AccessSelected(active).Style(style.Grow(1), style.Height(24),
					style.Radius(radiusBadge), style.Align(style.Center), style.Justify(style.Center), style.Cursor(style.CursorPointer), style.BorderWidth(1),
					s.palStyle(func(p palette) style.Attr {
						bg, border, fg := p.Surface, p.BorderSubtle, p.TextMuted
						if active() && mode.id == "hard" {
							bg, border, fg = p.DangerSurface, p.Danger.Alpha(0.5), p.Danger
						} else if active() {
							bg, border, fg = p.Primary.Alpha(0.14), p.Primary.Alpha(0.42), p.Primary
						}
						return style.Of(style.Background(bg), style.BorderColor(border), style.TextColor(fg), style.Hover(style.Background(p.SurfaceHover)))
					}))
				btn.Children(func() { ui.Text(mode.label).Style(style.FontSize(11), style.FontWeight(580), style.SingleLine(true)) }).OnClick(func() {
					pv.gitLog.inlineResetMode = mode.id
					pv.bumpGitLog()
				})
			}
		})
		ui.Row().Style(style.Width(style.Fill), style.Gap(6), style.Align(style.Center)).Children(func() {
			ui.Text(func() string {
				switch selected() {
				case "soft":
					return s.trSig("Soft: keep all changes staged in index.")()
				case "hard":
					return s.trSig("Hard: discard all uncommitted changes permanently.")()
				default:
					return s.trSig("Mixed: keep changes in working tree, unstage index.")()
				}
			}).Style(style.FontSize(10.5), style.Grow(1), style.MinWidth(0), style.TextColor(s.palColor(func(p palette) style.Color {
				if selected() == "hard" {
					return p.Danger
				}
				return p.TextMuted
			})))
			btn := ui.ButtonBase().Key("gitlog-reset-apply").Label(s.trSig("Apply reset")).Style(style.Height(22), style.Padding(0, 10), style.Radius(radiusBadge),
				style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer), style.BorderWidth(1),
				s.palStyle(func(p palette) style.Attr {
					if selected() == "hard" {
						return style.Of(style.Background(p.DangerSurface), style.BorderColor(p.Danger.Alpha(0.55)), style.TextColor(p.Danger))
					}
					return style.Of(style.Background(p.Primary.Alpha(0.16)), style.BorderColor(p.Primary.Alpha(0.38)), style.TextColor(p.Primary))
				}))
			btn.Children(func() {
				ui.Text(s.trSig("Apply reset")).Style(style.FontSize(11), style.FontWeight(600), style.SingleLine(true))
			}).OnClick(func() {
				mode := pv.gitLog.inlineResetMode
				run := func() {
					s.runGitLogAction(t, app.GitActionParams{Action: "reset", Target: d.Hash, Mode: mode}, fmt.Sprintf(s.tr("Reset (%s) to %s"), mode, d.ShortHash))
				}
				if mode == "hard" {
					s.askWithPath(s.tr("Hard Reset"), fmt.Sprintf(s.tr("Discard all local changes and hard reset to %s?"), d.ShortHash), d.ShortHash, s.tr("Hard Reset"), run)
				} else {
					run()
				}
			})
		})
	})
}

func (s *desktop) renderGitLogCommitDiffView(pv *panelView, file string) {
	ui.Row().Key("gitlog-diff-hdr").Style(style.Width(style.Fill), style.Height(30), style.Padding(0, 8), style.Gap(6), style.Align(style.Center),
		style.NoShrink(true), style.BorderWidth(0, 0, 1, 0), s.palStyle(func(p palette) style.Attr {
			return style.Of(style.Background(p.Surface.Alpha(0.28)), style.BorderColor(p.BorderSubtle))
		})).Children(func() {
		toolbarIconBtn(s.pal, "gitlog-diff-back", s.trSig("Back to commit files"), "", kubai.ChevronLeft(), false, false).OnClick(func() {
			pv.gitLog.clearDiff()
			pv.bumpGitLog()
		})
		fileIconView(file, 13)
		ui.Text(file).Style(style.FontSize(11.5), style.FontWeight(560), style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0), s.workspaceCodeStyle())
		s.workspaceDiffToggle("gitlog-diff-mode", pv.bumpGitLog)
	})
	type status struct {
		diff            *editor.DiffState
		hash, err       string
		loading, binary bool
	}
	ui.DynamicOn(gitLogValue(pv, func(gl *gitLogPanelState) status {
		return status{gl.diffState, gl.selectedHash, gl.diffErr, gl.diffLoading, gl.diffBinary}
	}), func(st status) {
		switch {
		case st.loading:
			s.gitLogLoading("gitlog-diff-loading", "Loading file diff…")
		case st.err != "":
			s.gitLogDetailsMessage("gitlog-diff-err", kubai.FileDiff(), st.err, true)
		case st.binary:
			s.gitLogDetailsMessage("gitlog-diff-bin", kubai.FileDiff(), s.tr("Binary file changed."), false)
		case st.diff != nil:
			s.workspaceDiffView("gl-diff-view-"+st.hash+"-"+file, st.diff)
		}
	})
}
