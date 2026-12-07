package ui

import (
	"context"
	"fmt"
	"math"
	"os"
	"path"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/egoist/mygo/ui/editor"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/display"
	"github.com/lobehub/lobe-mygo/pkg/feedback"
	"github.com/lobehub/lobe-mygo/pkg/field"
	lmarkdown "github.com/lobehub/lobe-mygo/pkg/markdown"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	"kephal/internal/app"
	"kephal/internal/browser"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"
	"kephal/internal/workspace"
)

const (
	wsPageFiles    = 0
	wsPageChanges  = 1
	wsPageRuns     = 2
	wsPageHandoffs = 3
	wsPageBrowser  = 4
	wsPagePR       = 5
	wsPageIssues   = 6
	wsPageLauncher = 7
	wsPageTerminal = 8
)

type wsTabMeta struct {
	page     int
	labelKey string
	shortKey string
	descKey  string
	hotkey   string
	icon     func() *ui.SVG
}

var workspacePanelCatalog = []wsTabMeta{
	{page: wsPageFiles, labelKey: "File explorer", shortKey: "Files", descKey: "Browse files, edit code, and preview Markdown", hotkey: "F", icon: kubai.Folder},
	{page: wsPageChanges, labelKey: "Review & diff", shortKey: "Changes", descKey: "Inspect working tree diffs and review changes", hotkey: "D", icon: kubai.FileDiff},
	{page: wsPagePR, labelKey: "Pull Requests", shortKey: "PR", descKey: "Review PRs, replies, CI monitor & repair, and merge", hotkey: "P", icon: kubai.GitPullRequest},
	{page: wsPageIssues, labelKey: "Issues", shortKey: "Issues", descKey: "Browse, reply to, and dispatch GitHub Issues to Agent", hotkey: "I", icon: kubai.CircleAlert},
	{page: wsPageBrowser, labelKey: "Browser", shortKey: "Browser", descKey: "Preview local dev servers and web pages", hotkey: "B", icon: kubai.Globe},
	{page: wsPageRuns, labelKey: "Background runs", shortKey: "Runs short", descKey: "Inspect agent turns and verification checks", hotkey: "R", icon: kubai.Activity},
	{page: wsPageHandoffs, labelKey: "Handoffs", shortKey: "Handoffs", descKey: "Inspect delegated tasks and handoffs", hotkey: "H", icon: kubai.GitFork},
	{page: wsPageTerminal, labelKey: "Terminal", shortKey: "Terminal", descKey: "Open integrated session terminal in right panel", hotkey: "T", icon: kubai.SquareTerminal},
}

func workspaceTabMetaFor(page int) (wsTabMeta, bool) {
	for _, m := range workspacePanelCatalog {
		if m.page == page {
			return m, true
		}
	}
	return wsTabMeta{}, false
}

type workspaceTabKey struct {
	page      int
	browserID uint64
}

func (t workspaceTabKey) visualSuffix(placeholderTabID uint64) string {
	if t.browserID != 0 && t.browserID != placeholderTabID {
		return fmt.Sprintf("browser-%d", t.browserID)
	}
	return fmt.Sprint(t.page)
}

// Browser pages share the strip with the other workspace panels. Keep the
// order per session so a new browser page can follow an already open terminal.
func (s *desktop) workspaceTabKeys(v *browserView) []workspaceTabKey {
	var open []workspaceTabKey
	hasBrowser := false
	for _, page := range s.wsOpenTabs {
		if page == wsPageBrowser {
			hasBrowser = true
			if len(v.tabs) > 0 {
				for _, tab := range v.tabs {
					open = append(open, workspaceTabKey{page: page, browserID: tab.Snapshot.TabID})
				}
				continue
			}
		}
		open = append(open, workspaceTabKey{page: page})
	}
	if !hasBrowser {
		for _, tab := range v.tabs {
			open = append(open, workspaceTabKey{page: wsPageBrowser, browserID: tab.Snapshot.TabID})
		}
	}

	placeholder := workspaceTabKey{page: wsPageBrowser}
	if len(v.tabs) > 0 {
		if i := slices.Index(v.workspaceOrder, placeholder); i >= 0 {
			// The first real tab inherits the visible placeholder's UI identity
			// so its arrival does not restart the pane's entrance animation.
			v.placeholderTabID = v.tabs[0].Snapshot.TabID
			v.workspaceOrder[i].browserID = v.placeholderTabID
		}
	}
	v.workspaceOrder = slices.DeleteFunc(v.workspaceOrder, func(tab workspaceTabKey) bool {
		return !slices.Contains(open, tab)
	})
	for _, tab := range open {
		if !slices.Contains(v.workspaceOrder, tab) {
			v.workspaceOrder = append(v.workspaceOrder, tab)
		}
	}
	var pinned, normal []workspaceTabKey
	for _, key := range v.workspaceOrder {
		if key.page != wsPageBrowser {
			continue
		}
		if tab, ok := v.tab(key.browserID); ok && tab.Pinned {
			pinned = append(pinned, key)
		} else {
			normal = append(normal, key)
		}
	}
	if len(pinned) > 0 {
		browserTabs := append(pinned, normal...)
		i := 0
		for slot, key := range v.workspaceOrder {
			if key.page == wsPageBrowser {
				v.workspaceOrder[slot] = browserTabs[i]
				i++
			}
		}
	}
	return v.workspaceOrder
}

func (s *desktop) selectWorkspaceTab(t domain.Thread, v *browserView, tab workspaceTabKey) {
	if tab.page == wsPageBrowser && !slices.Contains(s.wsOpenTabs, wsPageBrowser) {
		s.wsOpenTabs = append(s.wsOpenTabs, wsPageBrowser)
		s.bumpWorkbench()
	}
	s.setPage(tab.page)
	s.syncWorkspacePrefs()
	if tab.browserID != 0 {
		s.selectBrowserTab(t.ID, v, tab.browserID)
	}
	s.refreshPanel()
}

func (s *desktop) openWorkspaceBrowser(t domain.Thread, v *browserView) {
	alreadyOpen := len(v.tabs)+v.openingTabs > 0
	s.openWorkspacePage(wsPageBrowser)
	if alreadyOpen {
		s.openBrowserNewTab(t.ID, v, false)
	}
}

func isMarkdownPath(p string) bool {
	switch strings.ToLower(path.Ext(strings.TrimSpace(p))) {
	case ".md", ".markdown", ".mdx":
		return true
	default:
		return false
	}
}

func (s *desktop) ensureWorkspaceTabsInit() {
	if _, ok := workspaceTabMetaFor(s.page); ok && !slices.Contains(s.wsOpenTabs, s.page) {
		s.wsOpenTabs = append(s.wsOpenTabs, s.page)
		s.bumpWorkbench()
		s.syncWorkspacePrefs()
	}
}

func (s *desktop) syncWorkspacePrefs() {
	s.prefs.WorkspaceTabs = slices.Clone(s.wsOpenTabs)
	s.prefs.WorkspacePage = s.page
	s.persistLayout()
}

func (s *desktop) workspaceTabScroll() *ui.ScrollState {
	if s.wsTabScroll == nil {
		s.wsTabScroll = ui.NewScrollState()
	}
	return s.wsTabScroll
}

// toggleWorkspacePanel opens the launcher when there are no workspace tabs.
func (s *desktop) toggleWorkspacePanel() {
	if s.prefs.ShowWorkspace {
		s.setShowWorkspace(false)
		s.setWsExpanded(false)
		s.syncWorkspacePrefs()
		return
	}
	if len(s.wsOpenTabs) == 0 {
		s.setPage(wsPageLauncher)
	}
	s.setShowWorkspace(true)
	s.syncWorkspacePrefs()
	s.refreshPanel()
}

func (s *desktop) openWorkspacePage(page int) {
	s.ensureWorkspaceTabsInit()
	if !s.rxInit().showWorkspace.Peek() {
		s.setShowWorkspace(true)
	}
	if page == wsPageLauncher {
		if s.page != wsPageLauncher {
			s.wsPrevPage = s.page
		}
		s.setPage(wsPageLauncher)
		s.syncWorkspacePrefs()
		return
	}
	if !slices.Contains(s.wsOpenTabs, page) {
		s.wsOpenTabs = append(s.wsOpenTabs, page)
		s.bumpWorkbench()
		s.workspaceTabScroll().ScrollTo(math.MaxFloat32, 0)
	}
	s.setPage(page)
	s.syncWorkspacePrefs()
	if page == wsPageTerminal {
		if t, ok := s.current(); ok && t.ID != "" && s.connected && s.ctx != nil {
			s.openTerminal(t.ID)
		}
	}
	s.refreshPanel()
}

func (s *desktop) toggleWorkspaceLauncher() {
	s.ensureWorkspaceTabsInit()
	if s.page != wsPageLauncher {
		s.wsPrevPage = s.page
		s.setPage(wsPageLauncher)
		s.syncWorkspacePrefs()
		return
	}
	if len(s.wsOpenTabs) == 0 {
		return
	}
	target := s.wsPrevPage
	if !slices.Contains(s.wsOpenTabs, target) {
		target = s.wsOpenTabs[0]
	}
	s.setPage(target)
	s.syncWorkspacePrefs()
	s.refreshPanel()
}

func (s *desktop) closeWorkspaceTab(threadID string, page int) {
	if page == wsPageTerminal {
		s.closeTerminal(threadID)
	}
	s.removeWorkspaceTab(page)
}

func (s *desktop) removeWorkspaceTab(page int) {
	s.ensureWorkspaceTabsInit()
	idx := slices.Index(s.wsOpenTabs, page)
	if idx < 0 {
		return
	}
	s.wsOpenTabs = slices.Delete(s.wsOpenTabs, idx, idx+1)
	s.bumpWorkbench()
	if s.page != page {
		s.syncWorkspacePrefs()
		return
	}
	if len(s.wsOpenTabs) == 0 {
		s.setPage(wsPageLauncher)
		s.syncWorkspacePrefs()
		return
	}
	s.setPage(s.wsOpenTabs[min(idx, len(s.wsOpenTabs)-1)])
	s.syncWorkspacePrefs()
	s.refreshPanel()
}

func shortWorkspaceLabel(branch, projName, fallback string) string {
	b := strings.TrimSpace(branch)
	if b == "" {
		if strings.TrimSpace(projName) != "" {
			return projName
		}
		return fallback
	}
	if pfx, suffix, ok := splitAutoWorktreeBranch(b); ok && len(suffix) > 12 {
		isHex := true
		for i := 0; i < len(suffix); i++ {
			ch := suffix[i]
			if !((ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'f') || (ch >= 'A' && ch <= 'F')) {
				isHex = false
				break
			}
		}
		if isHex {
			return pfx + suffix[:8]
		}
	}
	return b
}

func applyGlassButtonMotion(el ui.Element, p palette, reduceMotion, iconOnly bool) ui.Element {
	if reduceMotion {
		return el
	}
	el.Style(p.TransitionAttr)
	if iconOnly {
		el.Style(style.Pressed(style.Pose(style.Transform{ScaleX: 0.92, ScaleY: 0.92})))
	}
	return el
}

func workspaceHover(el ui.Element) *ui.Signal[bool] {
	hover := ui.NewSignal(false)
	el.OnHover(hover.Set)
	return hover
}

func (s *desktop) workspaceToolbar() ui.Element {
	bar := ui.Row().Style(style.Width(style.Fill), style.Height(36), style.Padding(0, 10), style.Gap(8),
		style.Align(style.Center), style.NoShrink(true), style.BorderWidth(0, 0, 1, 0),
		style.BorderColor(s.palColor(func(p palette) style.Color { return liquidGlassBorder(p).Alpha(0.6) })))
	bar.MaterialFunc(func() ui.Material {
		p := s.pal()
		return translucentGlassMaterial(p, resolveAtelierChrome(p).TopbarBg, 0.44, 0.44)
	})
	return bar
}

func (s *desktop) workspaceToolbarActions() ui.Element {
	return ui.Row().Style(style.Height(28), style.Padding(0, 2), style.Gap(1), style.Radius(8),
		style.Align(style.Center), style.NoShrink(true), style.BorderWidth(1),
		s.palStyle(func(p palette) style.Attr {
			return style.Of(style.Background(settingsGlassTrackBg(p)), style.BorderColor(p.BorderSubtle))
		}))
}

func (s *desktop) wsSpinnerRing(key string, size float32) {
	c := ui.Current()
	reduceMotion := s.rxInit().reduceMotion
	strokeW := max(float32(1.6), size*0.13)
	ring := ui.Box().Key(key).Style(style.Width(size), style.Height(size), style.NoShrink(true))
	ui.Effect(func() {
		_ = s.pal()
		_ = s.reduceMotionIn(c)
		ring.Repaint()
	})
	ring.Draw(func(pt *ui.Painter, r ui.Rect) {
		cx, cy := r.X+r.W*0.5, r.Y+r.H*0.5
		rad := min(r.W, r.H)*0.5 - strokeW*0.65
		if rad <= 1 {
			return
		}
		col := s.palPeek().Accent
		angle, span := float64(0), math.Pi*1.1
		if !reduceMotion.Peek() && !pt.ReduceMotion() {
			pt.RepaintNext()
			angle = float64(pt.Now().UnixMilli()%850) / 850 * 2 * math.Pi
			span = math.Pi * 0.78
		}
		pt.Border(ui.Rect{X: cx - rad, Y: cy - rad, W: rad * 2, H: rad * 2}, col.Alpha(0.20), strokeW, rad)
		const segments = 18
		var pts [segments + 1][2]float32
		for i := range pts {
			a := angle - math.Pi*0.5 + span*float64(i)/segments
			pts[i] = [2]float32{cx + float32(math.Cos(a))*rad, cy + float32(math.Sin(a))*rad}
		}
		pt.StrokePolyline(pts[:], strokeW, col)
	})
}

func wsShimmerBar(p palette, key string, reduceMotion bool) ui.Element {
	return ui.Box().Key(key).Style(style.Width(style.Fill), style.Height(2), style.NoShrink(true)).Draw(func(pt *ui.Painter, r ui.Rect) {
		if r.W <= 2 || r.H <= 0.5 {
			return
		}
		accent, rad := p.Accent, r.H*0.5
		trackAlpha := float32(0.08)
		if p.Dark {
			trackAlpha = 0.14
		}
		pt.Fill(r, accent.Alpha(trackAlpha), rad)
		if reduceMotion || pt.Preferences().ReduceMotion {
			bw := r.W * 0.34
			pt.Fill(ui.Rect{X: r.X + (r.W-bw)*0.5, Y: r.Y, W: bw, H: r.H}, accent.Alpha(0.45), rad)
			return
		}
		pt.RepaintNext()
		t := float32(pt.Now().UnixMilli()%1400) / 1400
		phase := t * t * (3 - 2*t)
		bw := max(float32(48), r.W*0.30)
		x := r.X - bw*0.6 + phase*(r.W+bw*1.2)
		x0, x1 := max(r.X, x), min(r.X+r.W, x+bw)
		if x1 <= x0+0.5 {
			return
		}
		pt.FillGradient(ui.Rect{X: x0, Y: r.Y, W: x1 - x0, H: r.H}, ui.LinearGradient{
			Angle: 90,
			Stops: []ui.GradientStop{{Color: accent.Alpha(0), At: 0}, {Color: accent.Alpha(0.55), At: 0.5}, {Color: accent.Alpha(0), At: 1}},
		}, rad)
	})
}

func wsBreathAt(now time.Time, reduceMotion bool, offset float64) float32 {
	if reduceMotion {
		return 0.62
	}
	phase := (float64(now.UnixMilli()%1500)/1500 + offset) * 2 * math.Pi
	return float32(0.42 + 0.42*(0.5+0.5*math.Sin(phase)))
}

func (s *desktop) wsSkeleton(width style.Length, height, radius, opacity float32, offset float64) {
	bar := ui.Box().Style(style.Width(width), style.Height(height), style.NoShrink(true))
	ui.Effect(func() {
		_ = s.rxInit().theme.Get()
		_ = s.pal()
		_ = s.reduceMotion()
		bar.Repaint()
	})
	bar.Draw(func(pt *ui.Painter, r ui.Rect) {
		p, rm := s.palPeek(), s.reduceMotionPeek()
		color := p.TextSubtle
		if p.Dark {
			color = style.Hex("#CBD5E1")
		}
		if !rm {
			pt.AnimationFrameRate(30)
		}
		pt.Fill(r, color.Alpha(opacity*wsBreathAt(pt.Now(), rm, offset)), radius)
	})
}

func (s *desktop) wsLoadingPill(key, label string) {
	ui.Row().Style(style.Width(style.Fill), style.Justify(style.Center)).Children(func() {
		pill := ui.Row().Key(key+"-pill").Style(style.Height(26), style.Padding(0, 11, 0, 9), style.Gap(6.5),
			style.Radius(999), style.Align(style.Center), style.BorderWidth(1),
			style.BorderColor(s.palColor(func(p palette) style.Color { return floatingDockGlassBorder(p).Alpha(0.85) })))
		pill.MaterialFunc(func() ui.Material {
			p := s.pal()
			return liquidPillMaterial(p, floatingDockGlassTint(p, false), p.SurfaceRaised, false, s.stageAnimActive())
		})
		pill.Children(func() {
			s.wsSpinnerRing(key+"-ring", 12.5)
			liveText(key+"-lbl", label, true, s.reduceMotion).Style(style.FontSize(11.5), style.FontWeight(530),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })), style.SingleLine(true))
		})
	})
}

func (s *desktop) wsLoadingView(_ palette, key, label string, skeletonRows int) {
	if skeletonRows <= 0 {
		skeletonRows = 3
	}
	ui.Column().Key(key).Style(style.Grow(1), style.Width(style.Fill), style.MinHeight(0), style.Padding(16, 16, 20, 16), style.Gap(14)).Children(func() {
		s.wsLoadingPill(key, label)
		for i := range min(skeletonRows, 4) {
			offset := float64(i) * 0.16
			ui.Column().Style(style.Padding(8), style.Gap(8)).Children(func() {
				ui.Row().Style(style.Gap(9), style.Align(style.Center)).Children(func() {
					s.wsSkeleton(13, 13, 6.5, 0.15, offset)
					s.wsSkeleton(style.Length(195-(i%3)*28), 10, 5, 0.17, offset)
				})
				s.wsSkeleton(style.Length(130+(i%2)*42), 8, 4, 0.11, offset)
			})
		}
	})
}

func (s *desktop) wsDetailLoadingView(_ palette, key, label string) {
	ui.Column().Key(key).Style(style.Grow(1), style.Width(style.Fill), style.MinHeight(0), style.Padding(18, 20, 24, 20), style.Gap(16)).Children(func() {
		s.wsLoadingPill(key, label)
		s.wsSkeleton(style.Percent(85), 14, 7, 0.19, 0)
		ui.Row().Style(style.Gap(8), style.Align(style.Center)).Children(func() {
			s.wsSkeleton(62, 9, 4.5, 0.13, 0)
			s.wsSkeleton(116, 9, 4.5, 0.10, 0)
		})
		sidebarEtchedDivider(s.pal, key+"-divider")
		s.wsSkeleton(style.Fill, 10, 5, 0.14, 0.22)
		s.wsSkeleton(style.Percent(85), 10, 5, 0.13, 0.22)
		s.wsSkeleton(style.Percent(70), 10, 5, 0.11, 0.44)
		s.wsSkeleton(style.Percent(50), 10, 5, 0.10, 0.44)
	})
}

func (s *desktop) wsEmptyState(_ palette, key string, icon *ui.SVG, title, desc, actionLabel string, onAction func()) {
	ui.Column().Key(key).Style(style.Grow(1), style.Width(style.Fill), style.MinHeight(0), style.Padding(32, 24),
		style.Gap(10), style.Align(style.Center), style.Justify(style.Center)).Children(func() {
		medallion := ui.Box().Style(style.Width(46), style.Height(46), style.Radius(14), style.Align(style.Center), style.Justify(style.Center),
			style.BorderWidth(1), s.palStyle(func(p palette) style.Attr {
				return style.Of(style.BorderColor(floatingDockGlassBorder(p)), style.Shadow(style.BoxShadow{Y: 4, Blur: 16, Color: floatingDockGlassShadow(p)}))
			}))
		medallion.MaterialFunc(func() ui.Material {
			_ = s.rxInit().theme.Get()
			p := s.pal()
			base := p.SurfaceRaised
			if p.Dark {
				base = style.RGB(32, 39, 64)
			}
			return translucentGlassMaterial(p, base, 0.56, 0.46)
		})
		medallion.Children(func() {
			ui.Icon(icon).Style(style.FontSize(20), style.TextColor(s.palColor(func(p palette) style.Color { return p.IconMuted })))
		})
		ui.Text(title).Style(style.FontSize(13.5), style.FontWeight(600), style.TextAlign(style.Center), style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })))
		if strings.TrimSpace(desc) != "" {
			ui.Text(desc).Style(style.FontSize(11.5), style.LineHeight(1.5), style.TextAlign(style.Center), style.MaxWidth(280), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })))
		}
		if actionLabel != "" && onAction != nil {
			lobeBtn(s.pal, key+"-act", actionLabel, btnOpts{Variant: action.Default, Size: ltheme.Small}).
				Style(style.Margin(4, 0, 0, 0)).OnClick(onAction)
		}
	})
}

// Use only context needed by the workspace when deciding whether to rebind its panes.
type workspaceThreadContext struct {
	id, project, root, branch, baseline, runtime, task string
	mode                                               domain.WorkspaceMode
}

func workspaceThreadContextOf(t domain.Thread) workspaceThreadContext {
	return workspaceThreadContext{t.ID, t.ProjectID, t.Worktree, t.Branch, t.BaseCommit, t.Runtime, t.TaskID, t.WorkspaceMode}
}

func (s *desktop) workspace(moving func() bool) {
	rx := s.rxInit()
	ui.For(func() []workspaceThreadContext {
		_ = rx.projects.Get()
		t, found := s.workspaceTargetReactive()
		if !found || t.ID == "" {
			return nil
		}
		return []workspaceThreadContext{workspaceThreadContextOf(t)}
	}, func(target workspaceThreadContext) string { return target.id }, func(_ workspaceThreadContext) {
		t := ui.Untrack(func() domain.Thread {
			t, _ := s.workspaceTargetReactive()
			return t
		})
		pv := s.panel(t.ID)
		prx := pv.rxInit()
		ui.Watch(prx.issue.Get, func(issue, _ string) {
			if issue != "" {
				s.pushErrorToast(issue)
				pv.setFileIssue("")
			}
		})
		ui.Watch(rx.page.Get, func(_, _ int) { s.ensureWorkspaceTabsInit() })
		tabs := ui.NewSignalFunc([]workspaceTabKey(nil), slices.Equal)
		browserKey := ui.NewSignal("")
		ui.Watch(func() [2]uint64 {
			return [2]uint64{rx.workbenchRev.Get(), prx.browserRev.Get()}
		}, func(_, _ [2]uint64) {
			tabs.Set(slices.Clone(s.workspaceTabKeys(&pv.browser)))
			key := workspaceTabKey{page: wsPageBrowser, browserID: pv.browser.activeTabID}
			browserKey.Set(key.visualSuffix(pv.browser.placeholderTabID))
		})

		ui.Box().Key(t.ID+"/workspace").Style(style.Width(style.Fill), style.Height(style.Fill), style.Grow(1),
			style.MinWidth(0), style.MinHeight(0)).Children(func() {
			stage := ui.Column().Key("workspace-pane-host").Style(style.Width(style.Fill), style.Height(style.Fill),
				style.MinWidth(0), style.MinHeight(0), style.Overflow(style.Clip),
				style.Dynamic(func() style.Attr {
					if rx.page.Get() == wsPageLauncher {
						return style.Padding(0)
					}
					return style.Padding(42, 0, 0, 0)
				}))
			revealKey := func() string {
				page := rx.page.Get()
				if page == wsPageBrowser {
					return "ws:" + browserKey.Get()
				}
				return fmt.Sprintf("ws:%d", page)
			}
			s.applyTabContentReveal(stage, "ws-page-anim", revealKey, rx.page.Get, 210*time.Millisecond, 16, true, s.reduceMotion)
			stage.Children(func() {
				ui.DynamicOn(rx.page.Get, func(page int) {
					p := s.palPeek()
					switch page {
					case wsPageFiles:
						s.filePanel(p, t, pv)
					case wsPageChanges:
						s.diffPanel(p, t, pv)
					case wsPageRuns:
						s.runPanel(p, t)
					case wsPageHandoffs:
						s.tasks(p, t)
					case wsPageBrowser:
						s.browser(t, &pv.browser)
					case wsPagePR:
						s.prPanel(p, t, pv)
					case wsPageIssues:
						s.issuePanel(p, t, pv)
					case wsPageTerminal:
						s.terminalPanel(p, t, pv)
					default:
						s.workspaceLauncher(t, pv)
					}
				})
			})
			s.workspaceDock(t, pv, tabs, moving)
		})
	})
}

func (s *desktop) workspaceDock(t domain.Thread, pv *panelView, tabs *ui.Signal[[]workspaceTabKey], moving func() bool) {
	rx := s.rxInit()
	dock := ui.Row().Key("workspace-dock-bar").Style(style.Position(style.Absolute), style.Top(0), style.Left(0), style.Right(0),
		style.Height(42), style.Padding(0, 10), style.Gap(6), style.Align(style.Center), style.BorderWidth(0, 0, 1, 0),
		style.BorderColor(s.palColor(func(p palette) style.Color { return liquidGlassBorder(p).Alpha(0.6) })))
	dock.MaterialFunc(func() ui.Material {
		p := s.pal()
		bg := resolveAtelierChrome(p).TopbarBg
		if rx.page.Get() == wsPageLauncher && !moving() {
			return shellGlassMaterial(p, bg, 0.44, 0.44, 18, s.stageAnimActive())
		}
		return translucentGlassMaterial(p, bg, 0.44, 0.44)
	})

	dock.Children(func() {
		ui.ScrollView().Key("workspace-tabs-scroll").Style(style.Direction(style.Horizontal), style.Overflow(style.ScrollX),
			style.Shrink(1), style.MinWidth(0), style.Height(32)).TrackScroll(s.workspaceTabScroll()).Scrollbars(false).Children(func() {
			ui.Row().Key("workspace-tabs").Role(ui.RoleTabList).Style(style.Height(32), style.Gap(4), style.Align(style.Center), style.NoShrink(true)).Children(func() {
				ui.For(tabs, func(tab workspaceTabKey) string { return tab.visualSuffix(pv.browser.placeholderTabID) }, func(tab workspaceTabKey) {
					s.workspaceDockTab(t, pv, tab, moving)
				})
			})
		})

		s.workspaceDockButton("ws-open-launcher", s.trSig("Open panel"), func() *ui.SVG { return kubai.Plus() },
			func() bool { return rx.page.Get() == wsPageLauncher }, s.toggleWorkspaceLauncher)
		ui.Spacer()
		expandLabel := func() string {
			if rx.wsExpanded.Get() {
				return s.trSig("Restore split")()
			}
			return s.trSig("Expand panel")()
		}
		s.workspaceDockButton("ws-toggle-expand", expandLabel, func() *ui.SVG {
			if rx.wsExpanded.Get() {
				return kubai.Minimize2()
			}
			return kubai.Maximize2()
		}, rx.wsExpanded.Get, func() {
			s.setWsExpanded(!rx.wsExpanded.Peek())
			if !s.wsExpanded && len(s.wsOpenTabs) > 1 && s.page == s.wsOpenTabs[len(s.wsOpenTabs)-1] {
				s.workspaceTabScroll().ScrollTo(math.MaxFloat32, 0)
			}
		})
		closeLabel := func() string {
			if rx.page.Get() == wsPageTerminal {
				return s.trPairSig("Close terminal and workspace", "关闭终端和工作区")()
			}
			return s.trSig("Hide workspace")()
		}
		s.workspaceDockButton("close-workspace", closeLabel, func() *ui.SVG { return kubai.X() }, func() bool { return false }, func() {
			if s.page == wsPageTerminal {
				s.closeWorkspaceTab(t.ID, wsPageTerminal)
			}
			s.setShowWorkspace(false)
			s.setWsExpanded(false)
		})
	})
}

func (s *desktop) workspaceDockButton(key string, label func() string, icon func() *ui.SVG, active func() bool, click func()) {
	btn := ui.ButtonBase().Key(key).Label(label).Style(style.Width(26), style.Height(26), style.Radius(7.5),
		style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer), style.BorderWidth(1))
	hover := workspaceHover(btn)
	btn.Style(s.palStyle(func(p palette) style.Attr {
		border := style.Transparent
		if active() || hover.Get() {
			border = floatingDockGlassBorder(p)
		}
		return style.Of(style.BorderColor(border), p.TransitionAttr)
	}))
	btn.MaterialFunc(func() ui.Material {
		p, selected := s.pal(), active()
		if !selected && !hover.Get() {
			return nil
		}
		bypass := s.stageAnimActive() || s.rxInit().page.Get() == wsPageBrowser
		return liquidPillMaterial(p, floatingDockGlassTint(p, selected), p.SurfaceRaised, true, bypass)
	})
	btn.Children(func() {
		ui.Icon(icon).Style(style.FontSize(13.5), style.TextColor(s.palColor(func(p palette) style.Color {
			if active() {
				return p.Accent
			}
			if hover.Get() {
				return p.Text
			}
			return p.IconMuted
		})))
	}).OnClick(click)
	overlay.Tooltip(btn, label, overlay.TooltipProps{})
}

func (s *desktop) workspaceDockTab(t domain.Thread, pv *panelView, tab workspaceTabKey, moving func() bool) {
	meta, ok := workspaceTabMetaFor(tab.page)
	if !ok {
		return
	}
	rx, prx := s.rxInit(), pv.rxInit()
	key := tab.visualSuffix(pv.browser.placeholderTabID)
	active := func() bool {
		if rx.page.Get() != tab.page {
			return false
		}
		if tab.page == wsPageBrowser {
			_ = prx.browserRev.Get()
			return tab.browserID == pv.browser.activeTabID
		}
		return true
	}
	tabRecord := func() browser.TabRecord {
		_ = prx.browserRev.Get()
		record, _ := pv.browser.tab(tab.browserID)
		return record
	}
	label := s.trSig(meta.shortKey)
	if tab.page == wsPageBrowser {
		label = func() string {
			_ = rx.language.Get()
			return s.browserTabTitle(tabRecord())
		}
	}
	pill := ui.Row().Key("ws-tab-item-"+key).Style(style.Height(28), style.Padding(0, 4, 0, 7),
		style.Gap(3), style.Radius(7), style.Align(style.Center), style.NoShrink(true), style.Overflow(style.Clip))
	hover := workspaceHover(pill)
	pill.Style(s.palStyle(func(p palette) style.Attr {
		selection := style.Hover(style.Background(p.SurfaceHover))
		if active() {
			selection = style.Of(style.Background(p.SidebarRowSelected), style.BorderWidth(0, 0, 1, 0), style.BorderColor(p.Accent.Alpha(0.65)))
		}
		if moving() || s.reduceMotion() || p.InstantTransition {
			return selection
		}
		return style.Of(selection, ui.Animate(&ui.Transition{
			Animation: ui.Animation{Duration: 220 * time.Millisecond, Ease: cubicEaseOut},
			Position:  true, Width: true, Colors: true,
		}))
	}))
	if tab.browserID != 0 {
		ui.Watch(func() uint64 {
			_ = prx.browserRev.Get()
			return pv.browser.revealTabID
		}, func(id, _ uint64) {
			if id == tab.browserID {
				pill.ScrollIntoView(ui.ScrollIntoViewOptions{})
				pv.browser.revealTabID = 0
			}
		})
	}
	pill.Children(func() {
		selectTab := ui.ButtonBase().Key("ws-tab-"+key).Role(ui.RoleTab).Label(label).AccessSelected(active).
			Style(style.Grow(1), style.MinWidth(0), style.Height(26), style.Gap(6), style.Align(style.Center), style.Justify(style.Start), style.Overflow(style.Clip), style.Cursor(style.CursorPointer))
		selectTab.Children(func() {
			iconColor := s.palColor(func(p palette) style.Color {
				if active() {
					return p.Accent
				}
				return p.IconMuted
			})
			if tab.page == wsPageBrowser {
				ui.Dynamic(func() {
					p := s.pal()
					record := tabRecord()
					renderBrowserTabIcon(p, record, iconColor(), s.reduceMotion())
					if record.Pinned {
						ui.Icon(kubai.Pin()).Style(style.FontSize(10), style.TextColor(iconColor), style.NoShrink(true))
					}
				})
			} else {
				ui.Icon(meta.icon()).Style(style.FontSize(12.5), style.TextColor(iconColor), style.NoShrink(true))
			}
			title := ui.Text(label).Key("ws-tab-title-"+key).Style(style.FontSize(12), style.FontWeight(500), style.SingleLine(true),
				style.MinWidth(0), style.Shrink(1), style.Ellipsis("…"), style.TextColor(s.palColor(func(p palette) style.Color {
					if active() || hover.Get() {
						return p.Text
					}
					return p.TextMuted
				})))
			if tab.page == wsPageBrowser {
				title.Style(style.MaxWidth(128))
			}
			s.workspaceTabIndicator(tab.page, pv, false)
		}).OnClick(func() { s.selectWorkspaceTab(t, &pv.browser, tab) })
		if tab.page == wsPageBrowser {
			overlay.Tooltip(selectTab, label, overlay.TooltipProps{})
		}
		closeTab := ui.ButtonBase().Key("ws-tab-close-"+key).Label(s.trSig("Close tab")).
			Style(style.Width(20), style.Height(20), style.Radius(5), style.Align(style.Center), style.Justify(style.Center),
				style.NoShrink(true), style.Cursor(style.CursorPointer), s.palStyle(func(p palette) style.Attr {
					return style.Hover(style.Background(p.SurfaceHover))
				}))
		closeTab.Children(func() {
			ui.Icon(kubai.X()).Style(style.FontSize(10), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
				ui.LiveOpacity(func() float32 {
					if active() || hover.Get() || pill.FocusWithin() {
						return 1
					}
					return 0
				}))
		}).OnClick(func() {
			if tab.browserID != 0 {
				s.closeBrowserTab(t.ID, &pv.browser, tab.browserID)
				return
			}
			if tab.page == wsPageBrowser {
				for _, preview := range pv.browser.previewQueue {
					preview.close()
				}
				pv.browser.previewQueue = nil
				pv.bumpBrowser()
			}
			s.closeWorkspaceTab(t.ID, tab.page)
		})
	})
}

func (s *desktop) workspaceTabIndicator(page int, pv *panelView, launcher bool) {
	prx := pv.rxInit()
	count := func() string {
		switch page {
		case wsPageChanges:
			return countBadge(len(prx.changes.Get()))
		case wsPageHandoffs:
			return countBadge(len(s.rxInit().tasks.Get()))
		case wsPageIssues:
			_ = prx.ghRev.Get()
			return countBadge(len(pv.gh.issueList))
		case wsPagePR:
			_ = prx.ghRev.Get()
			if launcher {
				return countBadge(len(pv.gh.prList))
			}
		}
		return ""
	}
	switch page {
	case wsPagePR:
		if !launcher {
			status := func() string {
				_ = prx.ghRev.Get()
				if pv.gh.prDetail != nil {
					return pv.gh.prDetail.CheckSummary
				}
				for _, pr := range pv.gh.prList {
					if pr.IsCurrentBranch && pr.CheckSummary != "" && pr.CheckSummary != "none" {
						return pr.CheckSummary
					}
				}
				if pv.gh.prWatchEnabled {
					return "watch"
				}
				return ""
			}
			ui.Show(func() bool { return status() != "" && status() != "none" }, func() {
				ui.Box().Style(style.Width(5), style.Height(5), style.Radius(2.5), style.NoShrink(true),
					style.Background(s.palColor(func(p palette) style.Color {
						switch status() {
						case "fail":
							return p.Danger
						case "pending":
							return p.Warning
						case "pass":
							return p.Success
						default:
							return p.Accent
						}
					})))
			})
			return
		}
	case wsPageTerminal:
		if !launcher {
			ui.Show(func() bool {
				_ = prx.terminalRev.Get()
				return pv.terminal != nil && !pv.terminal.allExited()
			}, func() {
				ui.Box().Style(style.Width(5), style.Height(5), style.Radius(2.5), style.NoShrink(true),
					style.Background(s.palColor(func(p palette) style.Color { return p.Success })))
			})
		}
		return
	case wsPageChanges, wsPageHandoffs, wsPageIssues:
	default:
		return
	}
	ui.Show(func() bool { return count() != "" }, func() {
		ui.Text(count).Style(style.FontSize(10.5), style.SingleLine(true), style.NoShrink(true), style.FontFeatures("tnum"),
			s.palStyle(func(p palette) style.Attr {
				if launcher {
					return style.Of(style.FontWeight(600), style.TextColor(p.Accent), style.Padding(0.5, 5.5), style.Radius(999), style.Background(p.AccentSurface.Alpha(0.85)))
				}
				return style.TextColor(p.TextSubtle)
			}))
	})
}

func (s *desktop) workspaceLauncher(t domain.Thread, pv *panelView) {
	rx := s.rxInit()
	launcher := ui.ScrollView().Key("ws-launcher-scroll").Focusable().Style(style.Grow(1), style.Width(style.Fill), style.MinHeight(0))
	showTerminal := func() bool { return !rx.cliMode.Get() && rx.workbenchMode.Get() == workbenchSessions }
	openPage := func(page int) {
		if page == wsPageBrowser {
			s.openWorkspaceBrowser(t, &pv.browser)
		} else {
			s.openWorkspacePage(page)
		}
	}
	for i, key := range []ui.Key{ui.KeyF, ui.KeyD, ui.KeyP, ui.KeyI, ui.KeyB, ui.KeyR, ui.KeyH, ui.KeyT} {
		page := workspacePanelCatalog[i].page
		launcher.OnShortcut(0, key, func() {
			if s.settings || s.paletteOpen || s.picker.open || s.needsConfirm {
				return
			}
			if page != wsPageTerminal || ui.Untrack(showTerminal) {
				openPage(page)
			}
		})
	}
	tint := func(p palette) style.Color { return p.TextSubtle }
	launcher.Children(func() {
		ui.Column().Style(style.Width(style.Fill), style.Padding(76, 26, 36, 26), style.Align(style.Center)).Children(func() {
			ui.Column().Style(style.Width(style.Fill), style.MaxWidth(440)).Children(func() {
				ui.Column().Style(style.Gap(5), style.Padding(0, 6, 22, 6)).Children(func() {
					ui.Text(s.trSig("Right panel")).Style(style.FontSize(11.5), style.FontWeight(540), style.TextColor(s.palColor(tint)))
					ui.Text(s.trSig("Add panel")).Style(style.FontSize(21), style.FontWeight(650), style.LetterSpacing(-0.35),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })))
					ui.Text(s.trSig("Work alongside your main thread — inspect files, review PRs, track issues, or preview pages.")).
						Style(style.FontSize(12.5), style.LineHeight(1.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })))
				})
				list := ui.Column().Key("ws-launcher-items").Style(style.Width(style.Fill))
				hovered := ui.NewSignal("")
				glide := ui.NewSignal(false)
				items := make(map[string]ui.Element, len(workspacePanelCatalog))
				list.Children(func() {
					showCatalog := func() []wsTabMeta {
						if showTerminal() {
							return workspacePanelCatalog
						}
						return workspacePanelCatalog[:len(workspacePanelCatalog)-1]
					}
					ui.For(showCatalog, func(item wsTabMeta) int { return item.page }, func(item wsTabMeta) {
						key := fmt.Sprintf("page-%d", item.page)
						open := func() bool {
							_ = rx.workbenchRev.Get()
							return slices.Contains(s.wsOpenTabs, item.page)
						}
						row := ui.ButtonBase().Key("ws-launch-"+key).Label(s.trSig(item.labelKey)).Style(style.Width(style.Fill),
							style.MinHeight(54), style.Padding(10, 12), style.Gap(13), style.Radius(11), style.Align(style.Center), style.Cursor(style.CursorPointer),
							s.palStyle(func(p palette) style.Attr {
								if glide.Get() {
									return p.TransitionAttr
								}
								return style.Of(p.TransitionAttr, style.Hover(style.Background(settingsGlassHoverBg(p))))
							}))
						items[key] = row
						ui.OnCleanup(func() {
							if items[key] == row {
								delete(items, key)
							}
						})
						row.OnHover(func(in bool) {
							if in {
								hovered.Set(key)
							} else if hovered.Peek() == key {
								hovered.Set("")
							}
						})
						row.Children(func() {
							ui.Icon(item.icon()).Style(style.Width(22), style.FontSize(16), style.NoShrink(true), style.TextColor(s.palColor(func(p palette) style.Color {
								if hovered.Get() == key {
									return p.Accent
								}
								if open() {
									return p.Text
								}
								return p.IconMuted
							})))
							ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(2)).Children(func() {
								ui.Row().Style(style.Gap(6), style.Align(style.Center)).Children(func() {
									ui.Text(s.trSig(item.labelKey)).Style(style.FontSize(13.5), style.FontWeight(560), style.SingleLine(true),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })))
									ui.Show(open, func() {
										ui.Box().Style(style.Width(5.5), style.Height(5.5), style.Radius(3), style.NoShrink(true),
											style.Background(s.palColor(func(p palette) style.Color { return p.Accent })))
									})
									s.workspaceTabIndicator(item.page, pv, true)
								})
								ui.Text(s.trSig(item.descKey)).Style(style.FontSize(11.5), style.SingleLine(true), style.Ellipsis("…"), style.TextColor(s.palColor(tint)))
							})
							ui.Box().Style(style.MinWidth(22), style.Height(22), style.Padding(0, 6), style.Radius(6), style.Align(style.Center),
								style.Justify(style.Center), style.NoShrink(true), style.BorderWidth(1), s.palStyle(func(p palette) style.Attr {
									return style.Of(style.Background(p.Surface.Alpha(0.55)), style.BorderColor(liquidGlassBorder(p).Alpha(0.75)))
								})).Children(func() {
								ui.Text(item.hotkey).Style(style.FontSize(10.5), style.FontWeight(600), s.palStyle(func(p palette) style.Attr {
									return style.Of(style.Font(p.CodeFont), style.TextColor(p.TextMuted))
								}))
							})
							ui.Icon(kubai.ChevronRight()).Style(style.FontSize(12.5), style.TextColor(s.palColor(tint)))
						}).OnClick(func() { openPage(item.page) })
					})
				})
				attachSlidingMenuHighlightReactive(list, "ws-launcher-highlight", hovered.Get, func() []menuHighlightItem {
					out := make([]menuHighlightItem, 0, len(items))
					for key, row := range items {
						out = append(out, menuHighlightItem{Key: key, El: row})
					}
					return out
				}, func() menuHighlightOpts {
					return menuHighlightOpts{Radius: 11, ReduceMotion: s.reduceMotion(), Instant: s.themeWaveActive() || s.stageAnimActive()}
				}, glide, func(pt *ui.Painter, r ui.Rect, _, _, alpha float32) {
					paintGlassHoverHighlight(pt, s.palPeek(), r, 11, alpha)
				})
				ui.Text(s.trSig("You can also switch or add panels anytime from the top + button.")).
					Style(style.FontSize(11), style.TextColor(s.palColor(tint)), style.Padding(18, 6, 0, 6))
			})
		})
	})
}

func countBadge(n int) string {
	if n <= 0 {
		return ""
	}
	return fmt.Sprint(n)
}

func (s *desktop) cliActiveWorkspaceProject() domain.Project {
	var activeCwd string
	for _, tb := range s.workbench.ternStatus.Tabs {
		if tb.BlockID == s.workbench.activeBlockID && strings.TrimSpace(tb.Cwd) != "" {
			activeCwd = filepath.Clean(strings.TrimSpace(tb.Cwd))
			break
		}
	}
	if activeCwd != "" {
		for _, pr := range s.snapshot.Projects {
			if pr.Path != "" && strings.EqualFold(filepath.Clean(pr.Path), activeCwd) {
				return pr
			}
		}
	}
	return s.projectFor(s.activeBoardProjectID())
}

// workspaceTarget resolves the thread or project inspected by the right Workspace Panel
// across both GUI conversation mode and CLI mode.
func (s *desktop) workspaceTarget(t domain.Thread, found bool) (domain.Thread, bool) {
	if s.composingNew {
		return domain.Thread{}, false
	}
	switch s.workbench.mode {
	case workbenchSessions:
		return t, found
	case workbenchCLI:
		proj := s.cliActiveWorkspaceProject()
		if found && (proj.ID == "" || t.ProjectID == proj.ID) {
			return t, true
		}
		if proj.ID != "" && strings.TrimSpace(proj.Path) != "" {
			return domain.Thread{
				ID:         "cli-proj:" + proj.ID,
				ProjectID:  proj.ID,
				Title:      proj.Name,
				Worktree:   proj.Path,
				Branch:     proj.Branch,
				BaseCommit: proj.BaseCommit,
			}, true
		}
		return t, found
	default:
		return domain.Thread{}, false
	}
}

func workspaceFileParams(id, p string) app.FileParams {
	if strings.HasPrefix(id, "cli-proj:") {
		return app.FileParams{ProjectID: strings.TrimPrefix(id, "cli-proj:"), Path: p}
	}
	return app.FileParams{ThreadID: id, Path: p}
}

func workspaceSaveParams(id, p, digest, text string) app.SaveParams {
	if strings.HasPrefix(id, "cli-proj:") {
		return app.SaveParams{ProjectID: strings.TrimPrefix(id, "cli-proj:"), Path: p, Digest: digest, Text: text}
	}
	return app.SaveParams{ThreadID: id, Path: p, Digest: digest, Text: text}
}

func (s *desktop) refreshPanel() {
	t, found := s.current()
	wsT, wsFound := s.workspaceTarget(t, found)
	targetID := wsT.ID
	if !wsFound {
		targetID = s.selected
	}
	if targetID == "" {
		return
	}
	pv := s.panel(targetID)
	switch s.page {
	case wsPageFiles:
		s.loadFiles(targetID, pv.dir)
	case wsPageChanges:
		s.loadChangesFor(targetID, true)
	case wsPagePR:
		s.loadGitHubPRs(targetID, false)
	case wsPageIssues:
		s.loadGitHubIssues(targetID, false)
	case wsPageTerminal:
		if !strings.HasPrefix(targetID, "cli-proj:") {
			s.tryAttachTerminal(targetID)
		}
	}
}

func (pv *panelView) setFileFilter(filter string) {
	pv.fileFilter = filter
	pv.rxInit().fileFilter.Set(filter)
}

func (pv *panelView) setFileIssue(issue string) {
	pv.issue = issue
	pv.rxInit().issue.Set(issue)
}

func (s *desktop) setFileRequest(pv *panelView, busy bool, request string) {
	changed := request != pv.requestFile
	pv.requestFile, pv.busy = request, busy
	pv.rxInit().busy.Set(busy)
	if changed {
		s.bumpWorkbench()
	}
}

func (pv *panelView) setMarkdownPreview(preview bool, path string) {
	pv.mdPreview, pv.mdPreviewPath = preview, path
	pv.rxInit().mdPreview.Set(preview)
}

func (s *desktop) loadFiles(id, dir string) {
	pv := s.panel(id)
	prx := pv.rxInit()
	if dir != pv.dir {
		pv.dir = dir
		pv.files = nil
		prx.files.Set(nil)
		pv.fileScroll.ScrollTo(0, 0)
		s.bumpWorkbench()
	}
	s.setFileRequest(pv, true, "")
	pv.setFileIssue("")
	if s.ctx == nil {
		s.setFileRequest(pv, false, "")
		return
	}
	go func() {
		var nodes []workspace.FileNode
		err := s.client.Call(s.ctx, "files", "", workspaceFileParams(id, dir), &nodes)
		s.post(func() {
			if s.panels[id] != pv || pv.dir != dir {
				return
			}
			if pv.requestFile == "" {
				s.setFileRequest(pv, false, "")
			}
			if err != nil {
				s.pushErrorToast(err.Error())
				return
			}
			pv.files, pv.loaded = nodes, true
			prx.files.Set(nodes)
			prx.loaded.Set(true)
		})
	}()
}

type (
	wsFileIconMatch    struct{ threadID, path string }
	wsFileTitleMatch   struct{ threadID, path string }
	wsFolderTitleMatch struct{ threadID, path string }
	wsDiffIconMatch    struct{ threadID, path string }
	wsDiffTitleMatch   struct{ threadID, path string }
)

func normWsNavPath(p string) string {
	cleaned := path.Clean(strings.ReplaceAll(strings.TrimSpace(p), `\`, `/`))
	if cleaned == "" || cleaned == "." || cleaned == "/" {
		return "."
	}
	return strings.TrimPrefix(cleaned, "./")
}

func wsNavFolderDepth(normDir string) int {
	if normDir == "" || normDir == "." {
		return 0
	}
	return strings.Count(normDir, "/") + 1
}

func workspaceNavStage(el ui.Element, nav *paneNavController) {
	el.Style(ui.LiveOpacity(func() float32 { return nav.Snap().StageAlpha }))
}

func workspaceNavBack(el ui.Element, nav *paneNavController) {
	el.Style(
		ui.LivePose(func() style.Transform { return style.Transform{X: nav.Snap().BackOffsetX} }),
		ui.LiveOpacity(func() float32 { return nav.Snap().BackAlpha }),
	)
	nav.ConsumeFocusBack(el)
}

func workspaceNavBody(el ui.Element, nav *paneNavController, list bool) {
	el.Style(
		ui.LivePose(func() style.Transform { return style.Transform{X: nav.Snap().BodyOffsetX} }),
		ui.LiveOpacity(func() float32 {
			snap := nav.Snap()
			if list && snap.Direction < 0 {
				return snap.ListAlpha
			}
			return snap.BodyAlpha
		}),
	)
}

type workspaceFilePane struct {
	dir, path string
	state     *editor.State
	binary    bool
	opening   bool
}

func (s *desktop) filePanel(_ palette, t domain.Thread, pv *panelView) {
	prx := pv.rxInit()
	pane := ui.NewMemo(func() workspaceFilePane {
		_ = s.rxInit().workbenchRev.Get()
		file := prx.file.Get()
		state := workspaceFilePane{dir: pv.dir, path: file.Path, state: pv.edit, binary: file.Binary}
		if state.state == nil && !state.binary && prx.busy.Get() && pv.requestFile != "" {
			state.path, state.opening = pv.requestFile, true
		}
		return state
	})
	host := ui.Column().Key("ws-file-host-"+t.ID).Style(style.Grow(1), style.Width(style.Fill), style.MinHeight(0), style.Overflow(style.Clip))
	nav := s.evalPaneNavTransition(host, "ws-file-nav-"+t.ID, func() string {
		v := pane.Get()
		if v.path != "" {
			return "edit:" + normWsNavPath(v.path)
		}
		return "dir:" + normWsNavPath(v.dir)
	}, func() int {
		v := pane.Get()
		depth := wsNavFolderDepth(normWsNavPath(v.dir))
		if v.path != "" {
			depth++
		}
		return depth
	}, s.reduceMotion)
	host.Children(func() {
		stage := ui.Column().Key("ws-file-stage-"+t.ID).Style(style.Grow(1), style.Width(style.Fill), style.MinHeight(0))
		workspaceNavStage(stage, nav)
		stage.Children(func() {
			ui.DynamicOn(pane.Get, func(v workspaceFilePane) {
				if v.path != "" {
					s.fileEditor(t, pv, nav, v)
				} else {
					s.fileListView(t, pv, nav, v.dir)
				}
			})
		})
	})
}

func (s *desktop) fileListView(t domain.Thread, pv *panelView, nav *paneNavController, dir string) {
	prx := pv.rxInit()
	subtle := s.palColor(func(p palette) style.Color { return p.TextSubtle })
	muted := s.palColor(func(p palette) style.Color { return p.TextMuted })
	text := s.palColor(func(p palette) style.Color { return p.Text })
	code := func() string { return s.pal().CodeFont }
	var crumbs []struct{ label, path string }
	crumbs = append(crumbs, struct{ label, path string }{s.tr("Root"), "."})
	normDir := normWsNavPath(dir)
	if normDir != "." {
		acc := ""
		for _, seg := range strings.Split(normDir, "/") {
			acc = path.Join(acc, seg)
			crumbs = append(crumbs, struct{ label, path string }{seg, acc})
		}
	}
	filtered := ui.NewMemoFunc(func() []workspace.FileNode {
		q := strings.ToLower(strings.TrimSpace(prx.fileFilter.Get()))
		files := prx.files.Get()
		if q == "" {
			return files
		}
		out := make([]workspace.FileNode, 0, len(files))
		for _, f := range files {
			if strings.Contains(strings.ToLower(f.Name), q) {
				out = append(out, f)
			}
		}
		return out
	}, slices.Equal)
	rm, instant, kbd := s.reduceMotionPeek(), s.themeWaveActivePeek(), nav.KeyboardFlight()
	openFolder := func(dir string, keyboard bool) {
		nav.MarkBack(keyboard)
		pv.setFileFilter("")
		s.loadFiles(t.ID, dir)
	}
	ui.Column().Style(style.NoShrink(true), style.Padding(0, 0, 8, 0), style.Gap(7)).Children(func() {
		s.workspaceToolbar().Children(func() {
			last := len(crumbs) - 1
			up := sidebarIconBtn(s.pal, "file-up", s.trSig("Parent folder"), "", kubai.ChevronLeft(), false, last == 0)
			up.OnClick(func() { openFolder(path.Dir(dir), up.FocusVisible()) })
			ui.Row().Style(style.Grow(1), style.Basis(0), style.MinWidth(0), style.Gap(3), style.Align(style.Center)).Children(func() {
				start := max(0, last-2)
				if start > 0 {
					ui.Text("…").Style(style.FontSize(11), style.TextColor(subtle), style.SingleLine(true))
				}
				for _, cr := range crumbs[start:last] {
					cb := ui.ButtonBase().Key("crumb-"+cr.path).Label(cr.label).
						Style(style.Height(22), style.Shrink(1), style.MinWidth(0), style.Padding(0, 3), style.Radius(6),
							style.BorderWidth(1), style.BorderColor(style.Transparent), style.Overflow(style.Clip), style.Cursor(style.CursorPointer),
							s.palStyle(func(p palette) style.Attr {
								return style.Of(p.TransitionAttr, style.Hover(style.Background(settingsGlassHoverBg(p)), style.BorderColor(settingsGlassHoverBorder(p))))
							}))
					cb.Children(func() {
						label := ui.Text(cr.label).Key("crumb-txt-"+cr.path).Style(style.FontSize(11.5), style.TextColor(muted), style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0))
						if cr.path != "." {
							applySharedNavText(label, wsFolderTitleMatch{t.ID, cr.path}, rm, instant, kbd)
						}
					}).OnClick(func() { openFolder(cr.path, cb.FocusVisible()) })
					overlay.Tooltip(cb, cr.path, overlay.TooltipProps{})
					ui.Icon(kubai.ChevronRight()).Style(style.FontSize(10), style.TextColor(subtle), style.NoShrink(true))
				}
				current := crumbs[last]
				label := ui.Text(current.label).Key("ws-file-current-folder-"+normDir).Style(style.FontSize(11.5), style.FontWeight(500), style.TextColor(text),
					style.SingleLine(true), style.Ellipsis("…"), style.NoShrink(true), style.MaxWidth(style.Percent(60)), style.Padding(3, 6),
					style.Radius(6), style.BorderWidth(1), s.palStyle(func(p palette) style.Attr {
						return style.Of(style.Background(settingsGlassTrackBg(p)), style.BorderColor(p.BorderSubtle))
					}))
				if normDir != "." {
					applySharedNavText(label, wsFolderTitleMatch{t.ID, normDir}, rm, instant, kbd)
				}
				overlay.Tooltip(label, current.path, overlay.TooltipProps{})
			})
			s.workspaceToolbarActions().Children(func() {
				if t.Worktree != "" {
					sidebarIconBtn(s.pal, "ws-open-finder", s.trSig("Open folder"), "", kubai.FolderOpen(), false, false).
						OnClick(func() { s.openFolderInOS(t.Worktree) })
					cp := action.CopyButton(t.Worktree, action.CopyButtonProps{Size: ltheme.Small}).Key("copy-worktree").
						Style(style.Width(26), style.Height(26), style.Radius(6)).Label(s.trSig("Copy folder path"))
					overlay.Tooltip(cp, s.trSig("Copy folder path"), overlay.TooltipProps{})
				}
				s.ghGhostIconBtn("file-refresh", s.trSig("Refresh"), kubai.RefreshCw(), func() bool { return false }, prx.busy.Get).
					OnClick(func() { s.loadFiles(t.ID, dir) })
			})
		})
		ui.Row().Style(style.Width(style.Fill), style.Padding(0, 10), style.Gap(6), style.Align(style.Center)).Children(func() {
			ui.Column().Style(style.Grow(1), style.MinWidth(0)).Children(func() {
				s.glassSearchInput("ws-file-filter", prx.fileFilter, s.trSig("Filter files…"), 28)
				ui.Watch(prx.fileFilter.Get, func(filter, _ string) { pv.fileFilter = filter })
			})
			ui.Show(func() bool { return len(prx.files.Get()) > 0 }, func() {
				ui.Text(func() string { return fmt.Sprintf("%d %s", len(filtered.Get()), s.trSig("items")()) }).
					Style(style.FontSize(10.5), style.FontFeatures("tnum"), style.TextColor(subtle), style.SingleLine(true), style.NoShrink(true))
			})
			branch := func() string { return shortWorkspaceLabel(t.Branch, s.projectForReactive(t.ProjectID).Name, "") }
			ui.Show(func() bool { return branch() != "" }, func() {
				ui.Row().Key("ws-file-branch-chip").Style(style.Height(26), style.Padding(0, 8), style.Gap(4.5), style.Radius(7.5),
					style.Align(style.Center), style.NoShrink(true), style.BorderWidth(1), s.palStyle(func(p palette) style.Attr {
						return style.Of(style.Background(settingsGlassTrackBg(p)), style.BorderColor(p.BorderSubtle))
					})).Children(func() {
					ui.Icon(kubai.GitBranch()).Style(style.FontSize(11.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })))
					ui.Text(branch).Style(style.Font(code), style.FontSize(10.5), style.TextColor(muted), style.SingleLine(true), style.Ellipsis("…"), style.MaxWidth(135))
				})
			})
		})
	})

	changed := ui.NewMemoFunc(func() map[string]string {
		out := make(map[string]string)
		for _, change := range prx.changes.Get() {
			out[normWsNavPath(change.Path)] = firstNonEmptyUI(strings.TrimSpace(change.Status), "M")
		}
		return out
	}, nil)
	body := ui.Column().Key("ws-file-list-body-"+t.ID).Style(style.Grow(1), style.Width(style.Fill), style.MinHeight(0))
	workspaceNavBody(body, nav, true)
	body.Children(func() {
		ui.DynamicOn(func() string {
			switch {
			case len(prx.files.Get()) == 0:
				if prx.busy.Get() {
					return "loading"
				}
				return "empty"
			case len(filtered.Get()) == 0:
				return "filtered"
			default:
				return "list"
			}
		}, func(view string) {
			p := s.palPeek()
			switch view {
			case "loading":
				s.wsLoadingView(p, "files-loading", s.tr("Loading files…"), 4)
			case "empty":
				s.wsEmptyState(p, "files-empty", kubai.Folder(), s.tr("This folder is empty."), "", s.tr("Refresh"), func() { s.loadFiles(t.ID, dir) })
			case "filtered":
				s.wsEmptyState(p, "files-search-empty", kubai.Search(), s.tr("No matching files"),
					s.tr("Try another keyword or clear the search filter."), s.tr("Clear search"), func() { pv.setFileFilter("") })
			default:
				list := ui.List(filtered, func(f workspace.FileNode) string { return f.Path }, func(f workspace.FileNode, _ ui.ListRow) {
					norm := normWsNavPath(f.Path)
					row := ui.Row().Key("frow-"+f.Path).Style(style.Width(style.Fill), style.Padding(0, 8, 0, 10),
						style.Align(style.Center), style.Radius(7), style.Gap(8), style.Height(func() float32 {
							if s.pal().Nebula {
								return 26
							}
							return 30
						}))
					styleFileListAction(row, s.pal)
					hover := workspaceHover(row)
					row.Children(func() {
						btn := ui.ButtonBase().Key("fopen-"+f.Path).Label(f.Name).Style(style.Grow(1), style.MinWidth(0), style.Height(style.Fill),
							style.Gap(8), style.Align(style.Center), style.Justify(style.Start), style.Cursor(style.CursorPointer))
						nav.ConsumeRestoreRow(norm, btn)
						btn.Children(func() {
							matchedTitle := any(wsFileTitleMatch{t.ID, norm})
							weight := style.Weight(440)
							if f.Directory {
								matchedTitle = wsFolderTitleMatch{t.ID, norm}
								weight = 520
								ui.Show(func() bool { return s.pal().Nebula }, func() {
									ui.Icon(kubai.Folder()).Style(style.FontSize(14), style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })), style.NoShrink(true))
								}, func() { folderIconView(15.5) })
							} else {
								fileIconView(f.Name, 14.5).Style(sharedNavElementTransition(wsFileIconMatch{t.ID, norm}, rm, instant, kbd))
							}
							applySharedNavText(ui.Text(f.Name).Key("frow-name-"+norm).Style(style.FontSize(12.5), style.FontWeight(weight),
								style.TextColor(text), style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0), style.Grow(1)), matchedTitle, rm, instant, kbd)
							if f.Directory {
								ui.Icon(kubai.ChevronRight()).Style(style.FontSize(12), style.TextColor(subtle), style.NoShrink(true))
							} else {
								status := func() string { return changed.Get()[norm] }
								ui.Show(func() bool { return status() != "" }, func() {
									ui.Text(status).Style(style.Font(code), style.FontSize(10.5), style.FontWeight(680), style.SingleLine(true), style.NoShrink(true),
										style.TextColor(s.palColor(func(p palette) style.Color { _, fg := gitStatusPalette(p, status()); return fg })))
								})
							}
						}).OnClick(func() {
							nav.MarkDrill(norm, btn.FocusVisible())
							if f.Directory {
								pv.setFileFilter("")
								s.loadFiles(t.ID, f.Path)
							} else {
								s.openFile(t.ID, f.Path)
							}
						})
						if !f.Directory {
							ui.Show(func() bool { return hover.Get() || row.FocusWithin() }, func() {
								copyBtn := ui.ButtonBase().Key("fcopy-"+f.Path).Label(s.trSig("Copy relative path")).
									Style(style.Width(22), style.Height(22), style.Radius(5), style.Align(style.Center), style.Justify(style.Center),
										style.NoShrink(true), style.Cursor(style.CursorPointer), s.palStyle(func(p palette) style.Attr {
											return style.Hover(style.Background(p.SidebarRowSelected))
										}))
								copyBtn.Children(func() {
									ui.Icon(kubai.Copy()).Style(style.FontSize(11.5), style.TextColor(muted))
								}).OnClick(func() { ui.Current().Clipboard().SetText(f.Path) })
							})
							if isLocalWebDocument(f.Path) {
								liquidContextMenu(row, func() []overlay.MenuItem { return []overlay.MenuItem{{Key: "source", Label: s.trSig("Open source")()}} },
									s.pal, s.stageAnimActive, func(string) {
										nav.MarkDrill(norm, false)
										s.openFileEditor(t.ID, f.Path)
									})
							}
						}
					})
				})
				list.Key("file-list-"+dir).TrackScroll(pv.fileScroll).
					Style(style.Grow(1), style.MinHeight(0), style.Padding(0, scrollbarGutter, 10, 8), style.Gap(1)).
					ScrollbarInsets(style.Pad(4, 0, 6, 0))
			}
		})
	})
}

func (s *desktop) openFile(id, name string) {
	if isLocalWebDocument(name) || isBinaryFileFormat(name) {
		var root string
		if projectID, ok := strings.CutPrefix(id, "cli-proj:"); ok {
			root = s.projectFor(projectID).Path
		} else {
			for _, thread := range s.snapshot.Threads {
				if thread.ID == id {
					root = thread.Worktree
					break
				}
			}
		}
		if root == "" {
			s.pushErrorToast(s.tr("Could not open file"))
			return
		}
		absPath, _, inWorkspace := resolveFilePathForThread(name, root)
		if !inWorkspace {
			s.pushErrorToast(s.tr("Could not open file"))
			return
		}
		if isLocalWebDocument(name) {
			s.openLocalWebDocument(id, absPath, root, "")
		} else {
			s.openFileEditor(id, absPath)
		}
		return
	}
	s.openFileEditor(id, name)
}

func (s *desktop) openFileEditor(id, name string) {
	pv := s.panel(id)
	if pv.busy && pv.requestFile == name {
		return
	}
	pv.setFileIssue("")
	s.setFileRequest(pv, true, name)
	finish := func(result workspace.File, err error) {
		if s.panels[id] != pv || pv.requestFile != name {
			return
		}
		if err == nil {
			s.showFileInEditor(pv, result)
		} else {
			s.pushErrorToast(err.Error())
		}
		s.setFileRequest(pv, false, "")
	}
	if filepath.IsAbs(name) {
		read := func() (workspace.File, error) {
			result, err := readLocalFilePreview(name)
			if err != nil {
				err = fmt.Errorf("%s: %w", s.tr("Could not open file"), err)
			}
			return result, err
		}
		if s.win != nil {
			go func() {
				result, err := readLocalFilePreview(name)
				s.post(func() {
					if err != nil {
						err = fmt.Errorf("%s: %w", s.tr("Could not open file"), err)
					}
					finish(result, err)
				})
			}()
		} else {
			finish(read())
		}
		return
	}
	if isPreviewableImagePath(name) {
		if projectID, ok := strings.CutPrefix(id, "cli-proj:"); ok && s.projectFor(projectID).Path != "" {
			finish(workspace.File{Path: name, Binary: true}, nil)
			return
		}
		for _, t := range s.snapshot.Threads {
			if t.ID == id && t.Worktree != "" {
				finish(workspace.File{Path: name, Binary: true}, nil)
				return
			}
		}
	}
	if s.ctx == nil {
		s.setFileRequest(pv, false, "")
		return
	}
	go func() {
		var result workspace.File
		err := s.client.Call(s.ctx, "file", "", workspaceFileParams(id, name), &result)
		s.post(func() { finish(result, err) })
	}()
}

func readLocalFilePreview(filename string) (workspace.File, error) {
	if isBinaryFileFormat(filename) {
		info, err := os.Stat(filename)
		if err != nil {
			return workspace.File{}, err
		}
		if !info.Mode().IsRegular() {
			return workspace.File{}, fmt.Errorf("%w: only regular files can be opened", domain.ErrInvalid)
		}
		return workspace.File{Path: filename, Binary: true}, nil
	}
	result, err := workspace.ReadFile(filepath.Dir(filename), filepath.Base(filename))
	if err != nil {
		return workspace.File{}, err
	}
	result.Path = filename
	return result, nil
}

func (s *desktop) showFileInEditor(pv *panelView, file workspace.File) {
	pv.file, pv.edit = file, nil
	previewPath := ""
	preview := !file.Binary && isMarkdownPath(file.Path)
	if preview {
		previewPath = file.Path
	}
	if !file.Binary {
		buf := editor.NewBuffer(file.Text)
		buf.SetLanguage(editor.LanguageFor(file.Path))
		pv.edit = &editor.State{
			Buffer:   buf,
			Font:     editor.Font{Family: s.codeFontFamily(), Size: 13},
			SoftWrap: true,
			ReadOnly: filepath.IsAbs(file.Path),
		}
		pv.edit.Refresh()
	}
	pv.setMarkdownPreview(preview, previewPath)
	pv.rxInit().file.Set(file)
}

func (s *desktop) fileEditor(t domain.Thread, pv *panelView, nav *paneNavController, view workspaceFilePane) {
	c := ui.Current()
	prx := pv.rxInit()
	filePath, state := view.path, view.state
	norm := normWsNavPath(filePath)
	readOnly := state == nil || state.ReadOnly
	isImage := view.binary && isPreviewableImagePath(filePath) && t.Worktree != ""
	dirty := func() bool {
		if state == nil {
			return false
		}
		_ = prx.file.Get() // MarkSaved changes the baseline, independently of the buffer version.
		_ = state.Version()
		return state.Buffer.Modified()
	}
	actionWithDirtyCheck := func(run func()) {
		if state != nil && state.Buffer.Modified() {
			s.ask(s.tr("Discard unsaved edits?"), run)
			return
		}
		run()
	}
	rm, instant, kbd := s.reduceMotionPeek(), s.themeWaveActivePeek(), nav.KeyboardFlight()
	originKey := "ws-img-preview-" + filePath
	s.workspaceToolbar().Children(func() {
		back := sidebarIconBtn(s.pal, "file-close", s.trSig("Back to files"), "", kubai.ChevronLeft(), false, false)
		workspaceNavBack(back, nav)
		back.OnClick(func() {
			keyboard := back.FocusVisible()
			actionWithDirtyCheck(func() {
				nav.MarkBack(keyboard)
				pv.file, pv.edit = workspace.File{}, nil
				pv.setFileIssue("")
				pv.setMarkdownPreview(false, "")
				s.setFileRequest(pv, false, "")
				prx.file.Set(pv.file)
			})
		})
		ui.Row().Key("ws-file-identity-slot").Style(style.Grow(1), style.Basis(0), style.MinWidth(0), style.Align(style.Center)).Children(func() {
			identity := ui.Row().Key("ws-file-identity").Style(style.Height(22), style.MaxWidth(240), style.MinWidth(0), style.Padding(0, 6),
				style.Gap(5), style.Radius(6), style.Align(style.Center), style.Overflow(style.Clip), style.BorderWidth(1),
				s.palStyle(func(p palette) style.Attr {
					return style.Of(style.Background(settingsGlassTrackBg(p)), style.BorderColor(p.BorderSubtle))
				}))
			identity.Children(func() {
				fileIconView(filePath, 13).Style(sharedNavElementTransition(wsFileIconMatch{t.ID, norm}, rm, instant, kbd))
				applySharedNavText(ui.Text(filepath.Base(filePath)).Key("fedit-name-"+norm).Style(style.FontSize(11.5), style.FontWeight(560),
					style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0), s.palStyle(func(p palette) style.Attr {
						return style.Of(style.Font(p.CodeFont), style.TextColor(p.Text))
					})), wsFileTitleMatch{t.ID, norm}, rm, instant, kbd)
				ui.Show(dirty, func() {
					ui.Box().Style(style.Width(5), style.Height(5), style.Radius(2.5), style.NoShrink(true),
						style.Background(s.palColor(func(p palette) style.Color { return p.Warning })))
				})
			})
			overlay.Tooltip(identity, filePath, overlay.TooltipProps{})
		})
		if !view.opening {
			actions := s.workspaceToolbarActions()
			workspaceNavBody(actions, nav, false)
			actions.Children(func() {
				switch {
				case isImage:
					open := sidebarIconBtn(s.pal, "open-img-viewer", s.trSig("Open in viewer"), "", kubai.Maximize2(), false, false)
					open.OnClick(func() { s.openWorkspaceImageGalleryFrom(t, pv, filePath, originKey, 10, open.FocusVisible()) })
				case view.binary:
					abs, _, _ := resolveFilePathForThread(filePath, t.Worktree)
					sidebarIconBtn(s.pal, "open-file-system", s.trSig("Open with default app"), "", kubai.ExternalLink(), false, !filepath.IsAbs(abs)).
						OnClick(func() { s.openFileWithDefaultApp(abs) })
				default:
					sidebarIconBtn(s.pal, "reload-file", s.trSig("Reload"), "", kubai.RefreshCw(), false, prx.busy.Get).
						OnClick(func() { actionWithDirtyCheck(func() { s.openFileEditor(t.ID, filePath) }) })
					if !readOnly {
						lobeBtn(s.pal, "save-file", s.trSig("Save"), btnOpts{
							Variant: action.Primary, Size: ltheme.Small,
							DisabledFn: func() bool { return !dirty() || prx.saving.Get() }, LoadingFn: prx.saving.Get,
						}).Style(style.Height(24), style.Radius(6)).OnClick(func() { s.saveFile(t.ID, pv) })
					}
				}
			})
		}
	})
	body := ui.Column().Key("ws-file-body-wrap-"+norm).Style(style.Grow(1), style.Width(style.Fill), style.MinHeight(0))
	workspaceNavBody(body, nav, false)
	body.Children(func() {
		if view.opening {
			s.wsDetailLoadingView(s.palPeek(), "file-open-loading", s.tr("Loading file…"))
			return
		}
		surface := s.palColor(func(p palette) style.Color {
			bg := frostedOpaqueFallback(p.PanelOpaque)
			if !c.Preferences().ReduceTransparency {
				bg = bg.Alpha(1 - 0.16*clampF32(p.GlassLevel, 0, 1))
			}
			return bg
		})
		ui.Column().Key("ws-file-document").Style(style.Grow(1), style.AlignSelf(style.Stretch),
			style.MinWidth(0), style.MinHeight(0), style.Margin(6, 8, 8, 8), style.Radius(9), style.BorderWidth(1),
			style.BorderColor(s.palColor(func(p palette) style.Color { return p.CodeBorder })), style.Background(surface), style.Overflow(style.Clip)).Children(func() {
			switch {
			case isImage:
				s.workspaceImagePreview(t, pv, filePath, originKey)
			case view.binary:
				display.Empty(display.EmptyProps{Icon: kubai.File(), Title: s.tr("This file is binary.")})
			case state == nil:
				return
			case isMarkdownPath(filePath):
				ui.Watch(prx.file.Get, func(file, _ workspace.File) {
					// Restore the default for panel state created before Markdown mode was recorded.
					if file.Path == filePath && pv.mdPreviewPath != filePath {
						pv.setMarkdownPreview(true, filePath)
					}
				})
				ui.Row().Key("ws-file-preview-bar").Style(style.Width(style.Fill), style.Height(36), style.NoShrink(true), style.Padding(0, 9),
					style.Align(style.Center), style.BorderWidth(0, 0, 1, 0), style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle }))).Children(func() {
					s.workspaceFilePreviewMode(pv)
				})
				stage := ui.Column().Key("ws-md-stage-"+filePath).Style(style.Grow(1), style.Width(style.Fill), style.MinHeight(0), style.Overflow(style.Clip))
				modeRank := func() int {
					if prx.mdPreview.Get() {
						return 0
					}
					return 1
				}
				s.applyTabContentReveal(stage, "ws-md-mode-anim", func() string { return fmt.Sprint(modeRank()) }, modeRank, 190*time.Millisecond, 14, true, s.reduceMotion)
				stage.Children(func() {
					ui.Show(prx.mdPreview, func() {
						mdText := func() string { _ = state.Version(); return state.Buffer.String() }
						linkBase := t.Worktree
						if readOnly {
							linkBase = filepath.Dir(filePath)
						}
						ui.ScrollView().Key("ws-md-preview-scroll-"+filePath).Style(style.Grow(1), style.Width(style.Fill), style.MinHeight(0)).Children(func() {
							ui.Column().Style(style.Width(style.Fill), style.Padding(20, 24, 36, 24), style.Gap(8)).Children(func() {
								ui.Show(func() bool { return strings.TrimSpace(mdText()) == "" }, func() {
									ui.Text(s.trSig("Empty Markdown document")).Style(style.FontSize(12.5),
										style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })))
								}, func() {
									s.chatMarkdownCore(t, "ws-md-doc/"+filePath, mdText, func() bool { return true }, false,
										lmarkdown.MarkdownProps{FontSize: 13.5, LineHeight: 1.68}, false, linkBase)
								})
							})
						})
					}, func() { s.workspaceFileSource(state, surface) })
				})
			default:
				s.workspaceFileSource(state, surface)
			}
		})
	})
}

func (s *desktop) workspaceImagePreview(t domain.Thread, pv *panelView, filePath, originKey string) {
	rx := s.rxInit()
	type imagePreview struct {
		source ui.ImageSource
		size   int64
		failed bool
	}
	abs, _, _ := resolveFilePathForThread(filePath, t.Worktree)
	image := ui.NewSignal(imagePreview{})
	ui.Watch(rx.imageViewerRev.Get, func(_, _ uint64) {
		src, size, err := s.loadPreviewImageRender(abs)
		image.Set(imagePreview{src, size, err != nil})
	})
	ui.Column().Style(style.Grow(1), style.Width(style.Fill), style.MinHeight(0), style.Padding(16), style.Gap(10),
		style.Align(style.Center), style.Justify(style.Center)).Children(func() {
		ui.DynamicOn(image.Get, func(state imagePreview) {
			if state.failed {
				display.Empty(display.EmptyProps{Icon: kubai.ImageOff(), Title: s.tr("Unable to load image")})
				return
			}
			if state.source == nil {
				s.wsLoadingPill(originKey+"-loading", s.tr("Loading file…"))
				return
			}
			preview := ui.ButtonBase().Key(originKey).Label(s.trSig("Open in viewer")).Style(style.Grow(1), style.Width(style.Fill),
				style.MinHeight(0), style.Align(style.Center), style.Justify(style.Center), style.Radius(10), style.Padding(12),
				style.BorderWidth(1), style.Cursor(style.CursorZoomIn), style.Overflow(style.Clip), s.palStyle(func(p palette) style.Attr {
					return style.Of(style.Background(p.Surface), style.BorderColor(p.BorderSubtle))
				}))
			s.registerImageOrigin(originKey, preview, 10)
			preview.Children(func() {
				ui.Image(func() ui.ImageSource { return state.source }).Fit(ui.Contain).Style(style.Width(style.Fill), style.Height(style.Fill),
					ui.LiveOpacity(func() float32 {
						_ = rx.imageViewerRev.Get()
						_ = rx.imageViewerOpen.Get()
						if s.isImageOriginHidden(originKey, s.reduceMotion()) {
							return 0
						}
						return 1
					})).Label(filepath.Base(filePath))
			}).OnClick(func() { s.openWorkspaceImageGalleryFrom(t, pv, filePath, originKey, 10, preview.FocusVisible()) })
			var metadata []string
			if w, h := ui.ImageSize(state.source); w > 0 && h > 0 {
				metadata = append(metadata, fmt.Sprintf("%d × %d", int(math.Round(float64(w))), int(math.Round(float64(h)))))
			}
			if size := formatByteSize(state.size); size != "" {
				metadata = append(metadata, size)
			}
			ui.Text(func() string {
				return strings.Join(append(slices.Clone(metadata), s.trSig("Click image to zoom")()), " · ")
			}).
				Style(style.FontSize(11.5), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })), style.SingleLine(true))
		})
	})
}

func (s *desktop) workspaceFilePreviewMode(pv *panelView) {
	current := pv.rxInit().mdPreview
	track := s.workspaceToolbarActions()
	items := make([]elasticPillItem, 0, 2)
	glide := ui.NewSignal(false)
	paint := func(pt *ui.Painter, r ui.Rect, alpha float32) {
		p := s.palPeek()
		radius := min(float32(6), min(r.W, r.H)*0.5)
		pt.Fill(r, scaleColorAlpha(settingsGlassActivePillBg(p), alpha), radius)
		pt.Border(r, scaleColorAlpha(p.BorderSubtle, alpha), 1, radius)
	}
	activeKey := func() string {
		if current.Get() {
			return "ws-md-mode-preview"
		}
		return "ws-md-mode-source"
	}
	track.Children(func() {
		for _, mode := range []struct{ key, label string }{
			{"ws-md-mode-preview", "Preview"}, {"ws-md-mode-source", "Source"},
		} {
			label := s.trSig(mode.label)
			selected := func() bool { return activeKey() == mode.key }
			btn := ui.ButtonBase().Key(mode.key).Label(label).AccessSelected(selected).Style(style.Height(24), style.Padding(0, 5),
				style.Align(style.Center), style.Justify(style.Center), style.Radius(6), style.Cursor(style.CursorPointer), s.palStyle(func(p palette) style.Attr {
					return style.Of(p.TransitionAttr, style.Hover(style.Background(settingsGlassHoverBg(p))))
				}))
			items = append(items, elasticPillItem{Key: mode.key, El: btn})
			paintElasticPillFallbackReactive(btn, selected, glide.Get, 0, paint)
			btn.Children(func() {
				ui.Text(label).Style(style.FontSize(11), style.FontWeight(500), style.SingleLine(true), style.TextColor(s.palColor(func(p palette) style.Color {
					if selected() {
						return p.Accent
					}
					return p.TextMuted
				})))
			}).OnClick(func() { pv.setMarkdownPreview(mode.key == "ws-md-mode-preview", pv.file.Path) })
		}
	})
	attachElasticPillReactive(track, "ws-md-mode", activeKey, items, func() elasticPillOpts {
		return elasticPillOpts{Axis: elasticPillHorizontal, MaxCrossSqueeze: 0.15, ReduceMotion: s.reduceMotion(), Instant: s.themeWaveActive()}
	}, glide, paint)
}

func (s *desktop) workspaceFileSource(state *editor.State, surface func() style.Color) {
	c := ui.Current()
	ui.WatchFunc(func() palette {
		_ = s.rxInit().theme.Get()
		return s.pal()
	}, func(p, _ palette) {
		theme := p.editorTheme(c.Theme())
		theme.Background = ui.Untrack(surface)
		theme.ActiveLine = p.Accent.Alpha(0.06)
		state.Font.Family, state.Theme = p.CodeFont, theme
		state.Refresh()
	}, nil)
	editor.View(state).Style(style.Grow(1), style.Width(style.Fill), style.MinHeight(0))
}

func (s *desktop) saveFile(id string, pv *panelView) {
	if pv.edit == nil || pv.edit.ReadOnly || pv.saving {
		return
	}
	state := pv.edit
	text := state.Buffer.String()
	var f workspace.File
	pv.saving = true
	pv.rxInit().saving.Set(true)
	pv.setFileIssue("")
	s.call("file.save", workspaceSaveParams(id, pv.file.Path, pv.file.Digest, text), &f, func(err error) {
		pv.saving = false
		pv.rxInit().saving.Set(false)
		if s.panels[id] != pv || pv.edit != state {
			return
		}
		if err != nil {
			s.pushErrorToast(err.Error())
			return
		}
		pv.file = f
		pv.rxInit().file.Set(f)
		if state.Buffer.String() == text {
			state.Buffer.MarkSaved()
			state.Refresh()
		}
	})
}

func (s *desktop) loadChanges(force bool) {
	t, found := s.current()
	wsT, wsFound := s.workspaceTarget(t, found)
	id := wsT.ID
	if !wsFound {
		id = s.selected
	}
	if id == "" {
		return
	}
	s.loadChangesFor(id, force)
}

func (s *desktop) loadChangesFor(id string, force bool) {
	pv := s.panel(id)
	if pv.listingChanges && !force {
		return
	}
	pv.listingChanges = true
	pv.rxInit().listingChanges.Set(true)
	pv.setFileIssue("")
	if s.ctx == nil {
		pv.listingChanges = false
		pv.rxInit().listingChanges.Set(false)
		return
	}
	pv.changesRequest++
	request, previewRequest := pv.changesRequest, pv.diffRequest
	go func() {
		var changes []workspace.Change
		err := s.client.Call(s.ctx, "changes", "", workspaceFileParams(id, ""), &changes)
		s.post(func() {
			if s.panels[id] != pv || pv.changesRequest != request {
				return
			}
			pv.listingChanges = false
			pv.rxInit().listingChanges.Set(false)
			if err != nil {
				s.pushErrorToast(err.Error())
				return
			}
			pv.changes, pv.changesDirty = changes, false
			pv.rxInit().changes.Set(changes)
			if pv.diffPath == "" || pv.diffRequest != previewRequest {
				return
			}
			for _, change := range changes {
				if change.Path == pv.diffPath {
					s.openDiff(id, pv.diffPath)
					return
				}
			}
			pv.selectDiff("")
		})
	}()
}

func (pv *panelView) selectDiff(name string) uint64 {
	if pv.cancelDiff != nil {
		pv.cancelDiff()
		pv.cancelDiff = nil
	}
	pv.diffRequest++
	if name == "" || pv.diffPath != name {
		pv.diff, pv.binaryDiff = nil, false
	}
	pv.diffPath, pv.diffErr = name, nil
	pv.bumpDiff()
	return pv.diffRequest
}

func (pv *panelView) finishDiff(request uint64, diff *editor.DiffState, binary bool, err error) {
	if request != pv.diffRequest || pv.diffPath == "" {
		return
	}
	pv.cancelDiff = nil
	pv.diff, pv.binaryDiff, pv.diffErr = diff, binary, err
	if pv.diff != nil {
		pv.diff.Refresh()
	}
	pv.bumpDiff()
}

func (s *desktop) openDiff(id, name string) {
	pv := s.panel(id)
	request := pv.selectDiff(name)
	pv.setFileIssue("")
	if s.ctx == nil || name == "" {
		return
	}
	ctx, cancel := context.WithCancel(s.ctx)
	pv.cancelDiff = cancel
	go func() {
		defer cancel()
		var f workspace.FileDiff
		err := s.client.Call(ctx, "diff", "", workspaceFileParams(id, name), &f)
		if ctx.Err() != nil {
			return
		}
		var diff *editor.DiffState
		if err == nil && !f.Binary {
			old, after := editor.NewBuffer(f.Before), editor.NewBuffer(f.After)
			language := editor.LanguageFor(f.Path)
			old.SetLanguage(language)
			after.SetLanguage(language)
			diff = &editor.DiffState{Old: old, New: after, Font: editor.Font{Size: 13}, Wrap: true}
		}
		s.post(func() {
			if s.panels[id] == pv {
				pv.finishDiff(request, diff, f.Binary, err)
			}
		})
	}()
}

func gitStatusPalette(p palette, status string) (bg, fg style.Color) {
	switch strings.TrimSpace(status) {
	case "A", "?", "??":
		return p.SuccessSurface, p.Success
	case "D":
		return p.DangerSurface, p.Danger
	case "R", "C":
		return p.AccentSurface, p.Accent
	default:
		return p.WarningSurface, p.Warning
	}
}

func (s *desktop) diffPanel(_ palette, t domain.Thread, pv *panelView) {
	prx := pv.rxInit()
	selected := func() string { _ = prx.diffRev.Get(); return pv.diffPath }
	host := ui.Column().Key("ws-diff-host-"+t.ID).Style(style.Grow(1), style.Width(style.Fill), style.MinHeight(0), style.Overflow(style.Clip))
	nav := s.evalPaneNavTransition(host, "ws-diff-nav-"+t.ID, func() string {
		if file := selected(); file != "" {
			return "diff:" + normWsNavPath(file)
		}
		return "changes-list"
	}, func() int {
		if selected() != "" {
			return 1
		}
		return 0
	}, s.reduceMotion)
	host.Children(func() {
		stage := ui.Column().Key("ws-diff-stage-"+t.ID).Style(style.Grow(1), style.Width(style.Fill), style.MinHeight(0))
		workspaceNavStage(stage, nav)
		stage.Children(func() {
			ui.Row().Style(style.Padding(7, 10), style.Gap(6), style.Align(style.Center), style.NoShrink(true), style.BorderWidth(0, 0, 1, 0),
				style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle }))).Children(func() {
				ui.DynamicOn(selected, func(file string) {
					if file != "" {
						s.workspaceDiffHeader(t, pv, nav, file)
						return
					}
					summary := ui.Row().Style(style.Grow(1), style.MinWidth(0), style.Align(style.Center), style.Gap(7))
					workspaceNavBody(summary, nav, true)
					summary.Children(func() {
						ui.Text(func() string { return fmt.Sprintf("%d %s", len(prx.changes.Get()), s.trSig("changed files")()) }).
							Style(style.FontSize(12), style.FontWeight(540), style.SingleLine(true), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })))
						ui.DynamicOn(func() [2]int {
							var totals [2]int
							for _, change := range prx.changes.Get() {
								totals[0] += change.Added
								totals[1] += change.Removed
							}
							return totals
						}, func(totals [2]int) { renderDiffDeltaPair(s.pal, totals[0], totals[1], 11.5, 560) })
					})
				})
				s.ghGhostIconBtn("refresh-changes", s.trSig("Refresh"), kubai.RefreshCw(), func() bool { return false }, prx.listingChanges.Get).
					OnClick(func() { s.loadChangesFor(t.ID, false) })
			})
			ui.Show(func() bool { return prx.listingChanges.Get() && len(prx.changes.Get()) > 0 && selected() == "" }, func() {
				ui.Dynamic(func() { wsShimmerBar(s.pal(), "changes-sync-bar", s.reduceMotion()) })
			})
			ui.DynamicOn(selected, func(file string) {
				if file == "" {
					s.workspaceChangesList(t, pv, nav)
				} else {
					s.workspaceDiffBody(t, pv, nav, file)
				}
			})
		})
	})
}

func (s *desktop) workspaceDiffHeader(t domain.Thread, pv *panelView, nav *paneNavController, file string) {
	back := toolbarIconBtn(s.pal, "changes-back", s.trSig("Back to changes"), "", kubai.ChevronLeft(), false, false)
	workspaceNavBack(back, nav)
	back.OnClick(func() {
		nav.MarkBack(back.FocusVisible())
		pv.selectDiff("")
		if pv.changesDirty || pv.changes == nil {
			s.loadChangesFor(t.ID, false)
		}
	})
	norm := normWsNavPath(file)
	rm, instant, kbd := s.reduceMotionPeek(), s.themeWaveActivePeek(), nav.KeyboardFlight()
	fileIconView(file, 14).Style(sharedNavElementTransition(wsDiffIconMatch{t.ID, norm}, rm, instant, kbd))
	applySharedNavText(ui.Text(file).Key("diff-hdr-title-"+norm).Style(style.FontSize(11.5), style.FontWeight(550), style.Grow(1),
		style.SingleLine(true), style.Ellipsis("…"), style.MinWidth(0), s.palStyle(func(p palette) style.Attr {
			return style.Of(style.Font(p.CodeFont), style.TextColor(p.Text))
		})), wsDiffTitleMatch{t.ID, norm}, rm, instant, kbd)
	split := s.rxInit().diffSplit
	controls := ui.Row().Key("diff-hdr-ctrls-"+t.ID).Style(style.Gap(6), style.Align(style.Center), style.NoShrink(true))
	workspaceNavBody(controls, nav, false)
	controls.Children(func() {
		ui.Show(func() bool { return s.pal().Nebula }, func() {
			index := ui.NewSignal(0)
			ui.Watch(split.Get, func(split, _ bool) {
				if split {
					index.Set(1)
				} else {
					index.Set(0)
				}
			})
			ui.Dynamic(func() {
				_ = s.rxInit().language.Get()
				glassSegmentedChoices(s.pal, "diff-mode-"+t.ID, index, []glassChoice{
					{label: s.tr("Unified"), name: s.tr("Unified diff")},
					{label: s.tr("Side by side"), name: s.tr("Split diff")},
				}).Label(s.trSig("Diff view layout")).OnChange(func() { s.setDiffSplit(index.Peek() == 1) })
			})
		}, func() { s.workspaceDiffToggle("toggle-diff-layout", nil) })
	})
}

func (s *desktop) workspaceDiffToggle(key string, afterChange func()) {
	split := s.rxInit().diffSplit
	icon := func() *ui.SVG {
		if split.Get() {
			return kubai.AlignLeft()
		}
		return kubai.Columns2()
	}
	label := func() string {
		if split.Get() {
			return s.trSig("Unified diff")()
		}
		return s.trSig("Split diff")()
	}
	toolbarIconBtn(s.pal, key, label, "", icon, split.Get, false).OnClick(func() {
		s.setDiffSplit(!split.Peek())
		if afterChange != nil {
			afterChange()
		}
	})
}

func (s *desktop) workspaceDiffBody(t domain.Thread, pv *panelView, nav *paneNavController, file string) {
	body := ui.Column().Key("ws-diff-detail-body-"+normWsNavPath(file)).Style(style.Grow(1), style.Width(style.Fill), style.MinHeight(0))
	workspaceNavBody(body, nav, false)
	body.Children(func() {
		type status struct {
			diff   *editor.DiffState
			err    string
			binary bool
		}
		ui.DynamicOn(func() status {
			_ = pv.rxInit().diffRev.Get()
			var err string
			if pv.diffErr != nil {
				err = pv.diffErr.Error()
			}
			return status{pv.diff, err, pv.binaryDiff}
		}, func(st status) {
			p := s.palPeek()
			switch {
			case st.err != "":
				s.wsEmptyState(p, "diff-error", kubai.FileDiff(), s.tr("Could not load file diff"), st.err, s.tr("Retry"), func() { s.openDiff(t.ID, file) })
			case st.binary:
				display.Empty(display.EmptyProps{Icon: kubai.FileDiff(), Title: s.tr("Binary file changed.")})
			case st.diff == nil:
				s.wsDetailLoadingView(p, "diff-loading", s.tr("Loading file diff…"))
			default:
				diffStage := ui.Column().Key("diff-body-stage-"+file).Style(style.Grow(1), style.Width(style.Fill), style.MinHeight(0), style.Overflow(style.Clip))
				rank := func() int {
					if s.rxInit().diffSplit.Get() {
						return 1
					}
					return 0
				}
				s.applyTabContentReveal(diffStage, "diff-mode-reveal", func() string { return fmt.Sprint(rank()) }, rank, 175*time.Millisecond, 10, true, s.reduceMotion)
				diffStage.Children(func() {
					ui.Show(func() bool { return s.rxInit().diffSplit.Get() && s.pal().Nebula }, func() { s.workspaceDiffColumns(t) })
					s.workspaceDiffView(file, st.diff)
				})
			}
		})
	})
}

func (s *desktop) workspaceDiffView(key string, diff *editor.DiffState) {
	c := ui.Current()
	mount := func(layout editor.DiffLayout) {
		ui.WatchFunc(func() palette {
			_ = s.rxInit().theme.Get()
			return s.pal()
		}, func(p, _ palette) {
			diff.Layout, diff.Font.Family, diff.Theme = layout, p.CodeFont, p.editorTheme(c.Theme())
			diff.Refresh()
		}, nil)
		editor.DiffView(diff).Key(key).Style(style.Grow(1), style.Width(style.Fill), style.MinHeight(0))
	}
	// Each layout mounts its own sides and divider in the editor package.
	ui.Show(s.rxInit().diffSplit, func() { mount(editor.DiffSplit) }, func() { mount(editor.DiffUnified) })
}

func (s *desktop) workspaceDiffColumns(t domain.Thread) {
	ui.Row().Style(style.Width(style.Fill), style.Height(26), style.NoShrink(true), style.BorderWidth(0, 0, 1, 0), s.palStyle(func(p palette) style.Attr {
		return style.Of(style.Background(p.Surface), style.BorderColor(p.BorderSubtle))
	})).Children(func() {
		base := func() string {
			label := s.trSig("Baseline")()
			if t.BaseCommit != "" {
				label += " · " + t.BaseCommit[:min(7, len(t.BaseCommit))]
			}
			return label
		}
		current := func() string {
			if showsWorktreeContext(t, s.projectForReactive(t.ProjectID)) {
				return s.trSig("Worktree")()
			}
			return s.trSig("Current")()
		}
		for i, label := range []func() string{base, current} {
			ui.Row().Style(style.Grow(1), style.Basis(0), style.Padding(0, 12), style.Align(style.Center)).Children(func() {
				ui.Text(label).Style(style.FontSize(11), style.FontWeight(560), style.SingleLine(true), s.palStyle(func(p palette) style.Attr {
					fg := p.TextSubtle
					if i == 1 {
						fg = p.Accent
					}
					return style.Of(style.Font(p.CodeFont), style.TextColor(fg))
				}))
			})
		}
	})
}

func (s *desktop) workspaceChangesList(t domain.Thread, pv *panelView, nav *paneNavController) {
	prx := pv.rxInit()
	body := ui.Column().Key("ws-diff-list-body-"+t.ID).Style(style.Grow(1), style.Width(style.Fill), style.MinHeight(0))
	workspaceNavBody(body, nav, true)
	body.Children(func() {
		if !t.HasGitBaseline() {
			s.wsEmptyState(s.palPeek(), "diff-plain-folder", kubai.Folder(), s.tr("Plain folder mode"),
				s.tr("This directory does not have a Git baseline yet. Files and terminal work directly in the folder."), "", nil)
			return
		}
		ui.Show(func() bool { return len(prx.changes.Get()) > 0 }, func() {
			rm, instant, kbd := s.reduceMotionPeek(), s.themeWaveActivePeek(), nav.KeyboardFlight()
			list := ui.List(prx.changes, func(ch workspace.Change) string { return ch.Path }, func(ch workspace.Change, _ ui.ListRow) {
				norm := normWsNavPath(ch.Path)
				row := ui.ButtonBase().Key(ch.Path).Label(ch.Path).Style(style.Width(style.Fill), style.MinHeight(38), style.Padding(5, 10),
					style.Justify(style.Start), style.Radius(7), style.Gap(8), style.Cursor(style.CursorPointer))
				nav.ConsumeRestoreRow(norm, row)
				styleFileListAction(row, s.pal)
				row.Children(func() {
					badge := ui.Box().Style(style.MinWidth(18), style.Height(18), style.Padding(0, 4), style.Radius(5), style.Align(style.Center),
						style.Justify(style.Center), style.NoShrink(true), style.BorderWidth(1), s.palStyle(func(p palette) style.Attr {
							bg, fg := gitStatusPalette(p, ch.Status)
							return style.Of(style.Background(bg), style.BorderColor(fg.Alpha(0.24)))
						}))
					badge.Children(func() {
						ui.Text(firstNonEmptyUI(strings.TrimSpace(ch.Status), "M")).Style(style.FontSize(10), style.FontWeight(680), style.SingleLine(true),
							s.palStyle(func(p palette) style.Attr {
								_, fg := gitStatusPalette(p, ch.Status)
								return style.Of(style.Font(p.CodeFont), style.TextColor(fg))
							}))
					})
					fileIconView(ch.Path, 15).Style(sharedNavElementTransition(wsDiffIconMatch{t.ID, norm}, rm, instant, kbd))
					ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(1)).Children(func() {
						applySharedNavText(ui.Text(path.Base(ch.Path)).Key("chg-title-"+norm).Style(style.FontSize(12.5), style.FontWeight(540),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })), style.SingleLine(true), style.Ellipsis("…")),
							wsDiffTitleMatch{t.ID, norm}, rm, instant, kbd)
						if dir := path.Dir(ch.Path); dir != "." {
							ui.Text(dir).Style(style.FontSize(10.5), style.SingleLine(true), style.Ellipsis("…"), s.palStyle(func(p palette) style.Attr {
								return style.Of(style.Font(p.CodeFont), style.TextColor(p.TextSubtle))
							}))
						}
					})
					if ch.Binary {
						ui.Text(s.trSig("Binary")).Style(style.FontSize(10.5), style.SingleLine(true), style.NoShrink(true), s.palStyle(func(p palette) style.Attr {
							return style.Of(style.Font(p.CodeFont), style.TextColor(p.TextSubtle))
						}))
					} else {
						renderDiffDeltaPair(s.pal, ch.Added, ch.Removed, 11, 560)
					}
				}).OnClick(func() {
					nav.MarkDrill(norm, row.FocusVisible())
					s.openDiff(t.ID, ch.Path)
				})
			})
			list.Key("changes-list").TrackScroll(pv.changeScroll).Style(style.Grow(1), style.MinHeight(0),
				style.Padding(4, scrollbarGutter, 10, 8), style.Gap(2)).ScrollbarInsets(style.Pad(4, 0, 6, 0))
		}, func() {
			ui.Show(prx.listingChanges, func() {
				s.wsLoadingView(s.palPeek(), "changes-loading", s.tr("Checking working tree changes…"), 4)
			}, func() {
				desc := s.tr("Modified files in this session will appear here.")
				if showsWorktreeContext(t, s.projectFor(t.ProjectID)) {
					desc = s.tr("Modified files in this session's worktree will appear here.")
				}
				s.wsEmptyState(s.palPeek(), "changes-empty", kubai.CircleCheck(), s.tr("Working tree clean"), desc, s.tr("Refresh"),
					func() { s.loadChangesFor(t.ID, false) })
			})
		})
	})
}

func (s *desktop) workspaceRuns(t domain.Thread, kind string) func() []domain.Run {
	return func() []domain.Run {
		var runs []domain.Run
		for _, run := range s.rxInit().runs.Get() {
			if run.ThreadID == t.ID && (kind == "" || run.Kind == kind) {
				runs = append(runs, run)
			}
		}
		return runs
	}
}

func (s *desktop) runPanel(_ palette, t domain.Thread) {
	runs := s.workspaceRuns(t, "")
	ui.ScrollView().Style(style.Grow(1), style.MinHeight(0), style.Padding(10, 12)).Children(func() {
		ui.Column().Style(style.Gap(8), style.Width(style.Fill)).Children(func() {
			ui.For(runs, func(run domain.Run) string { return run.ID }, func(runItem domain.Run) {
				ui.Dynamic(func() {
					p := s.pal()
					_ = s.rxInit().language.Get()
					ui.Column().Key(runItem.ID).Style(style.Gap(6), style.Padding(10, 12), style.Radius(10), style.Background(p.SurfaceRaised), style.BorderWidth(1), style.BorderColor(p.BorderSubtle)).Children(func() {
						name := s.tr("Agent turn")
						switch runItem.Kind {
						case "check":
							name = s.tr("Verification command")
						case "browser":
							name = s.tr("Browser check")
						case "review":
							name = s.tr("Claude review")
						}
						ui.Row().Style(style.Gap(7), style.Align(style.Center)).Children(func() {
							switch runItem.Kind {
							case "check":

								ui.Icon(kubai.Terminal()).Style(style.FontSize(14), style.TextColor(p.IconMuted), style.NoShrink(true))
							case "browser":
								runtimeLogo("chrome", 14)
							case "review":
								runtimeLogo("claude", 14)
							default:
								runtimeLogo(t.Runtime, 14)
							}

							ui.Text(name).Style(style.FontSize(12.5), style.FontWeight(600), style.TextColor(p.Text), style.Grow(1), style.MinWidth(0), style.SingleLine(true))

							ui.Text(runItem.CreatedAt.Local().Format("15:04")).Style(style.Font(p.CodeFont), style.FontFeatures("tnum"), style.FontSize(11), style.TextColor(p.TextSubtle), style.NoShrink(true))
						})
						ui.Row().Style(style.Gap(6), style.Align(style.Center)).Children(func() {
							display.Tag(s.state(runItem.State), display.TagProps{
								Color: s.stateTagColor(runItem.State),
								Size:  ltheme.Small,
								Round: true,
							})
							if runItem.ArtifactID != "" {

								ui.Text(runItem.ArtifactID[:min(12, len(runItem.ArtifactID))]).Style(style.Font(p.CodeFont), style.FontSize(10.5), style.TextColor(p.TextSubtle), style.Padding(2, 6), style.Radius(5), style.Background(p.Surface)).Selectable()
							}
						})
						if runItem.Detail != "" {

							ui.Text(runItem.Detail).Style(style.FontSize(12), style.LineHeight(1.45), style.TextColor(p.TextMuted)).Selectable()
						}
						if runItem.State == domain.Queued {
							lobeBtn(p, "withdraw-"+runItem.ID, s.tr("Withdraw"), btnOpts{
								Variant: action.Text,
								Size:    ltheme.Small,
								Danger:  true,
							}).Style(style.AlignSelf(style.Start)).OnClick(func() { s.changeRun("run.cancel", runItem.ID) })
						}
					})
				})
			})
			ui.Show(func() bool { return len(runs()) == 0 }, func() {
				s.wsEmptyState(s.palPeek(), "runs-empty", kubai.Activity(), s.tr("No runs yet."), "", "", nil)
			})
		})
	})
}

func (s *desktop) checkBar(_ palette, t domain.Thread) {
	pv := s.panel(t.ID)
	command := ui.NewSignal(pv.check)
	checks := s.workspaceRuns(t, "check")
	ui.Column().Key("checks-"+t.ID).Style(style.Gap(10), style.Grow(1), style.MinHeight(0), style.Padding(10, 14)).Children(func() {
		if t.TaskID != "" {
			feedback.Alert(s.tr("This task runs its saved verification command automatically."), feedback.AlertProps{
				Type:    feedback.Info,
				Variant: feedback.Soft,
			})
		} else {
			ui.Row().Style(style.Gap(8), style.Align(style.Center)).Children(func() {
				ui.Column().Style(style.Grow(1), style.MinWidth(0)).Children(func() {

					glassFieldInput(s.pal, command, field.InputProps{
						Placeholder: "go test ./...",
						Prefix:      kubai.Terminal(),
						Variant:     field.InputOutlined,
						Size:        ltheme.Middle,
					}).OnChange(func() { pv.check = command.Peek() }).Label(s.trSig("Verification command")).Style(style.Font(func() string { return s.pal().CodeFont }))
				})
				lobeBtn(s.pal, "run-check", s.trSig("Run check"), btnOpts{
					Variant: action.Primary,
					Size:    ltheme.Middle,
					Icon:    kubai.Play(),
					DisabledFn: func() bool {
						text := command.Get()
						return len(text) > app.MaxInput || strings.TrimSpace(text) == "" || !s.rxInit().connected.Get()
					},
				}).OnClick(func() {
					text := command.Peek()
					s.call("run.check", app.TextParams{ThreadID: t.ID, Text: text}, nil, func(err error) {
						if err == nil && pv.check == text {
							pv.check = ""
							command.Set("")
						}
					})
				})
			})
		}

		// Recent verification checks in this session
		ui.ScrollView().Key("recent-checks").Style(style.Grow(1), style.MinHeight(0), style.Width(style.Fill), style.Padding(0, scrollbarCompactGutter, 0, 0)).ScrollbarInsets(style.Pad(2, 0, 2, 0)).Children(func() {
			ui.Column().Style(style.Gap(6), style.Width(style.Fill)).Children(func() {
				ui.For(checks, func(run domain.Run) string { return run.ID }, func(r domain.Run) {
					ui.Dynamic(func() {
						p := s.pal()
						_ = s.rxInit().language.Get()
						ui.Row().Key("chk-"+r.ID).Style(style.Padding(7, 10), style.Gap(8), style.Radius(8), style.Align(style.Center), style.Background(p.SurfaceRaised), style.BorderWidth(1), style.BorderColor(p.BorderSubtle)).Children(func() {
							display.Tag(s.state(r.State), display.TagProps{
								Color: s.stateTagColor(r.State),
								Size:  ltheme.Small,
								Round: true,
							})
							cmdText := r.Input
							if cmdText == "" {
								cmdText = r.Detail
							}

							ui.Text(cmdText).Style(style.Font(p.CodeFont), style.FontSize(12), style.TextColor(p.Text), style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0))

							ui.Text(r.CreatedAt.Local().Format("15:04")).Style(style.Font(p.CodeFont), style.FontFeatures("tnum"), style.FontSize(11), style.TextColor(p.TextSubtle), style.NoShrink(true))
						})
					})
				})
				ui.Show(func() bool { return len(checks()) == 0 }, func() {
					ui.Text(s.trSig("Run a verification command to record exit code, output, and code snapshot.")).
						Style(style.FontSize(12), style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })))
				})
			})
		})
	})
}
