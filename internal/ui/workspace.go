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
	}
	s.page = tab.page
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
	if s.page != wsPageLauncher {
		if _, ok := workspaceTabMetaFor(s.page); ok {
			found := false
			for _, p := range s.wsOpenTabs {
				if p == s.page {
					found = true
					break
				}
			}
			if !found {
				s.wsOpenTabs = append(s.wsOpenTabs, s.page)
			}
		}
	}
}

// toggleWorkspacePanel toggles the right workspace dock; on first open (no tabs yet)
// it opens directly into the Cindy/T3 frosted-glass "Add Panel" launcher canvas.
func (s *desktop) toggleWorkspacePanel() {
	if s.prefs.ShowWorkspace {
		s.prefs.ShowWorkspace = false
		s.wsExpanded = false
		return
	}
	s.prefs.ShowWorkspace = true
	if len(s.wsOpenTabs) == 0 {
		s.page = wsPageLauncher
		return
	}
	s.refreshPanel()
}

func (s *desktop) openWorkspacePage(page int) {
	s.ensureWorkspaceTabsInit()
	if page == wsPageLauncher {
		if s.page != wsPageLauncher {
			s.wsPrevPage = s.page
		}
		s.page = wsPageLauncher
		return
	}
	found := false
	for _, p := range s.wsOpenTabs {
		if p == page {
			found = true
			break
		}
	}
	if !found {
		s.wsOpenTabs = append(s.wsOpenTabs, page)
		s.wsTabScroll.X = math.MaxFloat32
	}
	s.page = page
	if page == wsPageTerminal {
		if t, ok := s.current(); ok && t.ID != "" && s.connected && s.ctx != nil {
			s.openTerminal(t.ID)
		}
	}
	s.refreshPanel()
}

func (s *desktop) toggleWorkspaceLauncher() {
	s.ensureWorkspaceTabsInit()
	if s.page == wsPageLauncher {
		if len(s.wsOpenTabs) > 0 {
			target := s.wsPrevPage
			valid := false
			for _, p := range s.wsOpenTabs {
				if p == target {
					valid = true
					break
				}
			}
			if !valid {
				target = s.wsOpenTabs[0]
			}
			s.page = target
			s.refreshPanel()
		}
		return
	}
	s.wsPrevPage = s.page
	s.page = wsPageLauncher
}

func (s *desktop) closeWorkspaceTab(threadID string, page int) {
	if page == wsPageTerminal {
		s.closeTerminal(threadID)
	}
	s.removeWorkspaceTab(page)
}

func (s *desktop) removeWorkspaceTab(page int) {
	s.ensureWorkspaceTabsInit()
	idx := -1
	for i, p := range s.wsOpenTabs {
		if p == page {
			idx = i
			break
		}
	}
	if idx < 0 {
		return
	}
	s.wsOpenTabs = append(s.wsOpenTabs[:idx], s.wsOpenTabs[idx+1:]...)
	if s.page == page {
		if len(s.wsOpenTabs) == 0 {
			s.page = wsPageLauncher
		} else {
			nextIdx := idx
			if nextIdx >= len(s.wsOpenTabs) {
				nextIdx = len(s.wsOpenTabs) - 1
			}
			s.page = s.wsOpenTabs[nextIdx]
			s.refreshPanel()
		}
	}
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
	if !reduceMotion {
		el.Transition(p.Transition)
		if iconOnly && el.Pressed() {
			el.Scale(0.92, 0.92)
		}
	}
	return el
}

func workspaceToolbar(c *ui.Context, p palette) ui.Element {
	return ui.Row(c).FillWidth().Height(36).Padding(0, 10).Gap(8).
		AlignItems(ui.Center).Shrink(0).
		Material(translucentGlassMaterial(p, resolveAtelierChrome(p).TopbarBg, 0.44, 0.44)).
		BorderWidth(0, 0, 1, 0).BorderColor(liquidGlassBorder(p).Alpha(0.6))
}

func workspaceToolbarActions(c *ui.Context, p palette) ui.Element {
	return ui.Row(c).Height(28).Padding(0, 2).Gap(1).Radius(8).
		AlignItems(ui.Center).Shrink(0).Background(settingsGlassTrackBg(p)).Border(1, p.BorderSubtle)
}

// wsSpinAngle returns a smooth continuous rotation angle (0..360 deg) for active loading
// spinners, and schedules a frame ONLY while actively invoked (strictly 0 FPS when not loading).
func wsSpinAngle(c *ui.Context, reduceMotion bool) float32 {
	if reduceMotion {
		return 0
	}
	c.AnimationFrame()
	ms := c.Now().UnixMilli() % 850
	return float32(ms) / 850.0 * 360.0
}

// wsSpinnerRing renders a crisp GPU-painted Liquid Glass rotating arc spinner.
// Only repaints while visible and motion is allowed, without rebuilding the view.
func wsSpinnerRing(c *ui.Context, p palette, key string, size float32, col ui.Color, reduceMotion bool) ui.Element {
	strokeW := max(float32(1.6), size*0.13)
	return ui.Box(c.Key(key)).Size(size, size).Shrink(0).Draw(func(pt *ui.Painter, r ui.Rect) {
		cx := r.X + r.W*0.5
		cy := r.Y + r.H*0.5
		rad := min(r.W, r.H)*0.5 - strokeW*0.65
		if rad <= 1 {
			return
		}
		var angle float64
		if !reduceMotion {
			pt.AnimationFrameRate(60)
			angle = float64(pt.Now().UnixMilli()%850) / 850.0 * 2 * math.Pi
		}
		pt.Stroke(ui.Rect{X: cx - rad, Y: cy - rad, W: rad * 2, H: rad * 2}, col.Alpha(0.20), rad, strokeW)
		const segs = 18
		var pts [segs + 1][2]float32
		arcSpan := math.Pi * 0.78
		if reduceMotion {
			arcSpan = math.Pi * 1.1
		}
		startA := angle - math.Pi*0.5
		for i := 0; i <= segs; i++ {
			a := startA + arcSpan*float64(i)/float64(segs)
			pts[i] = [2]float32{cx + float32(math.Cos(a))*rad, cy + float32(math.Sin(a))*rad}
		}
		pt.StrokePolyline(pts[:], strokeW, col)
	})
}

// wsShimmerBar renders a whisper-thin 2px indeterminate accent hairline for in-place
// background refreshes (no layout jump). Strictly 0 FPS when unmounted or under ReduceMotion.
func wsShimmerBar(c *ui.Context, p palette, key string, reduceMotion bool) ui.Element {
	var phase float32 = 0.5
	if !reduceMotion {
		c.AnimationFrame()
		ms := c.Now().UnixMilli() % 1400
		t := float32(ms) / 1400.0
		phase = t * t * (3 - 2*t)
	}
	accent := p.Accent
	trackCol := p.Accent.Alpha(0.08)
	if p.Dark {
		trackCol = p.Accent.Alpha(0.14)
	}
	return ui.Box(c.Key(key)).FillWidth().Height(2).Shrink(0).Draw(func(pt *ui.Painter, r ui.Rect) {
		if r.W <= 2 || r.H <= 0.5 {
			return
		}
		rad := r.H * 0.5
		pt.Fill(r, trackCol, rad)
		if reduceMotion {
			bw := r.W * 0.34
			pt.Fill(ui.Rect{X: r.X + (r.W-bw)*0.5, Y: r.Y, W: bw, H: r.H}, accent.Alpha(0.45), rad)
			return
		}
		bw := max(float32(48), r.W*0.30)
		x := r.X - bw*0.6 + phase*(r.W+bw*1.2)
		x0 := max(r.X, x)
		x1 := min(r.X+r.W, x+bw)
		if x1 <= x0+0.5 {
			return
		}
		pt.FillGradient(ui.Rect{X: x0, Y: r.Y, W: x1 - x0, H: r.H}, ui.LinearGradient{
			Angle: 90,
			Stops: []ui.GradientStop{
				{Color: accent.Alpha(0), At: 0},
				{Color: accent.Alpha(0.55), At: 0.5},
				{Color: accent.Alpha(0), At: 1},
			},
		}, rad)
	})
}

func (s *desktop) wsLoadingPill(c *ui.Context, p palette, key, label string, reduceMotion, bypass bool) {
	ui.Row(c).FillWidth().Justify(ui.Center).Children(func() {
		pillTint := floatingDockGlassTint(p, false)
		ui.Row(c.Key(key+"-pill")).Height(26).Padding(0, 11, 0, 9).Gap(6.5).Radius(999).AlignItems(ui.Center).
			Material(liquidPillMaterial(p, pillTint, p.SurfaceRaised, false, bypass)).
			Border(1, floatingDockGlassBorder(p).Alpha(0.85)).Children(func() {
			wsSpinnerRing(c, p, key+"-ring", 12.5, p.Accent, reduceMotion)
			liveText(c, key+"-lbl", label, true, reduceMotion).
				FontSize(11.5).FontWeight(530).TextColor(p.TextMuted).SingleLine()
		})
	})
}

func wsBreathAlpha(c *ui.Context, reduceMotion bool, offset float64) float32 {
	if reduceMotion {
		return 0.62
	}
	// Pace slow breathing skeleton opacity at 30 FPS instead of pinning 120–500Hz rebuilds.
	c.After(33 * time.Millisecond)
	nowMs := float64(c.Now().UnixMilli()%1500) / 1500.0
	ph := math.Mod(nowMs+offset, 1.0) * 2 * math.Pi
	return float32(0.42 + 0.42*(0.5+0.5*math.Sin(ph)))
}

// wsLoadingView renders a calm, minimal Liquid Glass loading pill paired with soft
// borderless breathing skeleton rows directly on the frosted canvas (0 FPS at idle).
func (s *desktop) wsLoadingView(c *ui.Context, p palette, key, label string, skeletonRows int) {
	reduceMotion := s.reduceMotion(c)
	bypass := s.workbench.stageAnim.active
	if skeletonRows <= 0 {
		skeletonRows = 3
	}
	if skeletonRows > 4 {
		skeletonRows = 4
	}
	barColor := p.TextSubtle
	if p.Dark {
		barColor = ui.Hex("#CBD5E1")
	}

	ui.Column(c.Key(key)).Grow(1).FillWidth().MinHeight(0).Padding(16, 16, 20, 16).Gap(14).Children(func() {
		s.wsLoadingPill(c, p, key, label, reduceMotion, bypass)

		ui.Column(c).FillWidth().Gap(0).Children(func() {
			for i := 0; i < skeletonRows; i++ {
				breath := wsBreathAlpha(c, reduceMotion, float64(i)*0.16)
				titleW := float32(195 - (i%3)*28)
				subW := float32(130 + (i%2)*42)
				ui.Column(c.Key(fmt.Sprintf("%s-sk-%d", key, i))).FillWidth().Padding(13, 8).Gap(8).Children(func() {
					ui.Row(c).FillWidth().Gap(9).AlignItems(ui.Center).Children(func() {
						ui.Box(c).Size(13, 13).Radius(6.5).Background(barColor.Alpha(0.15 * breath)).Shrink(0)
						ui.Box(c).Height(10).Width(titleW).Radius(5).Background(barColor.Alpha(0.17 * breath))
						ui.Spacer(c)
						ui.Box(c).Size(34, 12).Radius(6).Background(barColor.Alpha(0.10 * breath)).Shrink(0)
					})
					ui.Box(c).Height(8).Width(subW).Radius(4).Margin(0, 0, 0, 22).
						Background(barColor.Alpha(0.11 * breath))
				})
				if i < skeletonRows-1 {
					ui.Box(c).FillWidth().Height(1).Margin(0, 8).Background(p.BorderSubtle.Alpha(0.38))
				}
			}
		})
	})
}

// wsDetailLoadingView renders a quiet, borderless editorial skeleton directly on the
// frosted canvas when opening a PR, Issue, file, or diff (0 FPS once settled).
func (s *desktop) wsDetailLoadingView(c *ui.Context, p palette, key, label string) {
	reduceMotion := s.reduceMotion(c)
	bypass := s.workbench.stageAnim.active
	barColor := p.TextSubtle
	if p.Dark {
		barColor = ui.Hex("#CBD5E1")
	}
	b0 := wsBreathAlpha(c, reduceMotion, 0)
	b1 := wsBreathAlpha(c, reduceMotion, 0.22)
	b2 := wsBreathAlpha(c, reduceMotion, 0.44)

	ui.Column(c.Key(key)).Grow(1).FillWidth().MinHeight(0).Padding(18, 20, 24, 20).Gap(16).Children(func() {
		s.wsLoadingPill(c, p, key, label, reduceMotion, bypass)

		// Borderless title + metadata placeholders
		ui.Column(c.Key(key+"-hdr-sk")).FillWidth().Gap(9).Padding(2, 0).Children(func() {
			ui.Box(c).Height(14).FillWidth().MaxWidth(285).Radius(7).Background(barColor.Alpha(0.19 * b0))
			ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
				ui.Box(c).Size(62, 9).Radius(4.5).Background(barColor.Alpha(0.13 * b0))
				ui.Box(c).Size(116, 9).Radius(4.5).Background(barColor.Alpha(0.10 * b0))
			})
		})

		ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle.Alpha(0.42))

		// Borderless editorial paragraph placeholders
		ui.Column(c.Key(key + "-body-sk")).FillWidth().Gap(10).Children(func() {
			ui.Box(c).Height(10).FillWidth().Radius(5).Background(barColor.Alpha(0.14 * b1))
			ui.Box(c).Height(10).FillWidth().MaxWidth(320).Radius(5).Background(barColor.Alpha(0.13 * b1))
			ui.Box(c).Height(10).FillWidth().MaxWidth(275).Radius(5).Background(barColor.Alpha(0.11 * b2))
			ui.Box(c).Height(10).FillWidth().MaxWidth(195).Radius(5).Background(barColor.Alpha(0.10 * b2))
		})
	})
}

// wsEmptyState renders a centered, calm translucent glass empty state card so empty tabs,
// folders, filters, or details always give clear feedback instead of blank whitespace.
func (s *desktop) wsEmptyState(c *ui.Context, p palette, key string, icon *ui.SVG, title, desc, actionLabel string, onAction func()) {
	reduceMotion := s.reduceMotion(c)
	ui.Column(c.Key(key)).Grow(1).FillWidth().MinHeight(0).Padding(32, 24).Gap(10).Center().Children(func() {
		medBase := p.SurfaceRaised
		if p.Dark {
			medBase = ui.RGB(32, 39, 64)
		}
		ui.Box(c).Size(46, 46).Radius(14).Center().
			Material(translucentGlassMaterial(p, medBase, 0.56, 0.46)).
			Border(1, floatingDockGlassBorder(p)).
			Shadow(0, 4, 16, 0, floatingDockGlassShadow(p)).Children(func() {
			ui.Icon(c, icon).FontSize(20).TextColor(p.IconMuted)
		})
		ui.Text(c, title).FontSize(13.5).FontWeight(600).TextColor(p.Text).TextAlign(ui.Center)
		if strings.TrimSpace(desc) != "" {
			ui.Text(c, desc).FontSize(11.5).LineHeight(1.5).TextColor(p.TextSubtle).TextAlign(ui.Center).MaxWidth(280)
		}
		if actionLabel != "" && onAction != nil {
			btn := ui.ButtonBase(c.Key(key+"-act")).Label(actionLabel).
				Height(28).Padding(0, 12).Gap(5).Radius(8.5).Margin(4, 0, 0, 0).AlignItems(ui.Center).
				Border(1, floatingDockGlassBorder(p)).Cursor(ui.CursorPointer)
			lightA, darkA := float32(0.56), float32(0.46)
			if btn.Hovered() || btn.Pressed() {
				lightA, darkA = 0.76, 0.64
			}
			btn.Material(translucentGlassMaterial(p, medBase, lightA, darkA))
			applyGlassButtonMotion(btn, p, reduceMotion, false)
			btn.Children(func() {
				ui.Text(c, actionLabel).FontSize(11.5).FontWeight(560).TextColor(p.Text).SingleLine()
			}).OnClick(onAction)
		}
	})
}

func (s *desktop) workspace(c *ui.Context, p palette, t domain.Thread, moving bool) {
	s.ensureWorkspaceTabsInit()
	pv := s.panel(t.ID)
	chrome := resolveAtelierChrome(p)
	bypassGlass := s.workbench.stageAnim.active || s.page == wsPageBrowser
	// Only wsPageLauncher scrolls underneath the 42px workspace dock bar; all other
	// pages begin below y=42 via stage.Padding(42, 0, 0, 0). Skipping live backdrop blur
	// on non-scrolling chrome avoids a 56px blur halo crossing the 10px split gutter
	// into atelier-main-island and breaking GPU partial redraw during chat scrolling.
	var dockMaterial frostedMaterial
	if s.page == wsPageLauncher && !moving {
		dockMaterial = shellGlassMaterial(p, chrome.TopbarBg, 0.44, 0.44, 18, bypassGlass)
	} else {
		dockMaterial = translucentGlassMaterial(p, chrome.TopbarBg, 0.44, 0.44)
	}

	// Stack layout: content fills the full island and glides smoothly underneath the
	// 42px Floating Frosted Glass top bar so live GPU blur & Liquid Glass refraction shine.
	ui.Box(c.Key(t.ID + "/workspace")).Fill().Grow(1).MinWidth(0).MinHeight(0).
		Background(ui.Transparent).Children(func() {
		if pv.issue != "" {
			s.pushErrorToast(pv.issue)
			pv.issue = ""
		}

		reduceMotion := s.reduceMotion(c)
		tabs := s.workspaceTabKeys(&pv.browser)
		paneHost := ui.Column(c.Key("workspace-pane-host")).Fill().MinWidth(0).MinHeight(0).Clip()
		pageKey := workspaceTabKey{page: s.page}
		if s.page == wsPageBrowser {
			pageKey.browserID = pv.browser.activeTabID
		}
		revealKey := "ws:" + pageKey.visualSuffix(pv.browser.placeholderTabID)
		paneProg, paneDir := s.localRevealAnim(c, paneHost, "ws-page-anim", revealKey, s.page, 210*time.Millisecond, reduceMotion)
		paneHost.Children(func() {
			stage := ui.Column(c.Key(fmt.Sprintf("workspace-pane-%d", s.page))).Fill().MinWidth(0).MinHeight(0)
			applyDirectionalReveal(stage, paneProg, paneDir, true, 16, 0)
			// Non-full-bleed panes start cleanly below the 42px frosted top dock bar;
			// Launcher and Markdown Preview scroll directly behind the 42px frosted glass bar.
			if s.page != wsPageLauncher {
				stage.Padding(42, 0, 0, 0)
			}
			stage.Children(func() {
				switch s.page {
				case wsPageFiles:
					s.filePanel(c, p, t, pv)
				case wsPageChanges:
					s.diffPanel(c, p, t, pv)
				case wsPageRuns:
					s.runPanel(c, p, t)
				case wsPageHandoffs:
					s.tasks(c, p, t)
				case wsPageBrowser:
					s.browser(c, p, t, &pv.browser)
				case wsPagePR:
					s.prPanel(c, p, t, pv)
				case wsPageIssues:
					s.issuePanel(c, p, t, pv)
				case wsPageTerminal:
					s.terminalPanel(c, p, t, pv)
				case wsPageLauncher:
					s.workspaceLauncher(c, p, t, pv)
				default:
					s.workspaceLauncher(c, p, t, pv)
				}
			})
		})

		ui.Row(c.Key("workspace-dock-bar")).Absolute().Top(0).Left(0).Right(0).Height(42).Padding(0, 10).Gap(6).
			AlignItems(ui.Center).
			Material(dockMaterial).
			BorderWidth(0, 0, 1, 0).BorderColor(liquidGlassBorder(p).Alpha(0.6)).Children(func() {
			animateTabStrip := !reduceMotion && !moving && p.Transition.Duration >= 0
			tabStripAnim := ui.Animation{Duration: 220 * time.Millisecond, Ease: ui.CubicBezier(0.22, 1.0, 0.36, 1.0)}
			// One strip for browser pages and workspace panels.
			tabsScroll := ui.ScrollHorizontal(c.Key("workspace-tabs-scroll")).TrackScroll(&s.wsTabScroll).Scrollbars(false).Shrink(1).MinWidth(0).Height(32)
			if animateTabStrip {
				tabsScroll.Transition(ui.ElementTransition{Animation: &tabStripAnim, Width: true})
			}
			tabsScroll.Children(func() {
				ui.Row(c.Key("workspace-tabs")).Role(ui.RoleTabList).Height(32).Gap(4).AlignItems(ui.Center).Shrink(0).Children(func() {
					for _, tabKey := range tabs {
						meta, ok := workspaceTabMetaFor(tabKey.page)
						if !ok {
							continue
						}
						idx := tabKey.page
						active := s.page == idx && (idx != wsPageBrowser || tabKey.browserID == pv.browser.activeTabID)
						label := s.tr(meta.shortKey)
						var browserTab browser.TabRecord
						if idx == wsPageBrowser {
							browserTab, _ = pv.browser.tab(tabKey.browserID)
							label = s.browserTabTitle(browserTab)
						}
						var countTxt string
						var dotColor ui.Color
						hasDot := false
						switch idx {
						case wsPageChanges:
							countTxt = countBadge(len(pv.changes))
						case wsPageHandoffs:
							countTxt = countBadge(len(s.snapshot.Tasks))
						case wsPagePR:
							if pv.gh.prDetail != nil {
								switch pv.gh.prDetail.CheckSummary {
								case "fail":
									dotColor, hasDot = p.Danger, true
								case "pending":
									dotColor, hasDot = p.Warning, true
								case "pass":
									dotColor, hasDot = p.Success, true
								}
							} else {
								for _, pr := range pv.gh.prList {
									if pr.IsCurrentBranch {
										switch pr.CheckSummary {
										case "fail":
											dotColor, hasDot = p.Danger, true
										case "pending":
											dotColor, hasDot = p.Warning, true
										case "pass":
											dotColor, hasDot = p.Success, true
										}
										break
									}
								}
							}
							if !hasDot && pv.gh.prWatchEnabled {
								dotColor, hasDot = p.Accent, true
							}
						case wsPageIssues:
							if pv.gh.issueLoaded {
								countTxt = countBadge(len(pv.gh.issueList))
							}
						case wsPageTerminal:
							if pv.terminal != nil && !pv.terminal.allExited() {
								dotColor, hasDot = p.Success, true
							}
						}

						key := tabKey.visualSuffix(pv.browser.placeholderTabID)
						pill := ui.Row(c.Key("ws-tab-item-"+key)).Height(28).Padding(0, 4, 0, 7).Gap(3).
							Radius(7).AlignItems(ui.Center).Shrink(0).Clip()
						if tabKey.browserID != 0 && tabKey.browserID == pv.browser.revealTabID {
							pill.ScrollIntoView()
							pv.browser.revealTabID = 0
						}
						fg, iconColor := p.TextMuted, p.IconMuted
						if active {
							pill.Background(p.SidebarRowSelected).BorderWidth(0, 0, 1, 0).BorderColor(p.Accent.Alpha(0.65))
							fg, iconColor = p.Text, p.Accent
						} else if pill.Hovered() {
							pill.Background(p.SurfaceHover)
							fg = p.Text
						}
						if p.Transition.Duration < 0 {
							pill.Transition(p.Transition)
						} else if animateTabStrip {
							pill.Transition(ui.ElementTransition{
								Animation:    &tabStripAnim,
								ExitDuration: 150 * time.Millisecond,
								ExitEase:     ui.EaseOut,
								Position:     true,
								Width:        true,
								Colors:       true,
								Enter:        &ui.Motion{Opacity: 0, Collapse: true},
								Exit:         &ui.Motion{Opacity: 0, Collapse: true},
							})
						} else if !reduceMotion {
							pill.Transition(ui.ElementTransition{Duration: 130 * time.Millisecond, Ease: ui.EaseOut, Colors: true})
						}
						pill.Children(func() {
							selectTab := ui.ButtonBase(c.Key("ws-tab-" + key)).Role(ui.RoleTab).Label(label).AccessSelected(active).
								Grow(1).MinWidth(0).Height(26).Gap(6).AlignItems(ui.Center).Justify(ui.Start).Clip().Cursor(ui.CursorPointer)
							selectTab.Children(func() {
								if idx == wsPageBrowser {
									renderBrowserTabIcon(c, p, browserTab, iconColor, reduceMotion)
									if browserTab.Pinned {
										ui.Icon(c, kubai.Pin()).FontSize(10).TextColor(iconColor).Shrink(0)
									}
								} else {
									ui.Icon(c, meta.icon()).FontSize(12.5).TextColor(iconColor).Shrink(0)
								}
								title := ui.Text(c.Key("ws-tab-title-"+key), label).FontSize(12).FontWeight(500).TextColor(fg).
									SingleLine().MinWidth(0).Shrink(1).Ellipsis("…")
								if idx == wsPageBrowser {
									title.MaxWidth(128)
								}
								if animateTabStrip {
									title.ContentTransition(ui.ContentTransition{
										Animation: &ui.Animation{Duration: 180 * time.Millisecond, Ease: ui.EaseOut},
									})
								}
								if hasDot {
									ui.Box(c).Size(5, 5).Radius(2.5).Background(dotColor).Shrink(0)
								} else if countTxt != "" {
									ui.Text(c, countTxt).FontSize(10.5).TextColor(p.TextSubtle).SingleLine().Shrink(0)
								}
							}).OnClick(func() { s.selectWorkspaceTab(t, &pv.browser, tabKey) })
							if idx == wsPageBrowser && len([]rune(label)) > 20 {
								overlay.Tooltip(c, selectTab, label, overlay.TooltipProps{})
							}
							closeTab := ui.ButtonBase(c.Key("ws-tab-close-"+key)).Label(s.tr("Close tab")).
								Size(20, 20).Radius(5).Center().Shrink(0).Cursor(ui.CursorPointer)
							if closeTab.Hovered() {
								closeTab.Background(p.SurfaceHover)
							}
							if p.Transition.Duration < 0 {
								closeTab.Transition(p.Transition)
							} else if !reduceMotion {
								closeTab.Transition(ui.ElementTransition{Duration: 120 * time.Millisecond, Ease: ui.EaseOut, Colors: true})
							}
							closeTab.Children(func() {
								if active || pill.Hovered() || pill.FocusWithin() {
									ui.Icon(c, kubai.X()).FontSize(10).TextColor(p.TextMuted)
								}
							}).OnClick(func() {
								if tabKey.browserID != 0 {
									s.closeBrowserTab(t.ID, &pv.browser, tabKey.browserID)
									return
								}
								if idx == wsPageBrowser {
									for _, preview := range pv.browser.previewQueue {
										preview.close()
									}
									pv.browser.previewQueue = nil
								}
								s.closeWorkspaceTab(t.ID, idx)
							})
						})
					}
				})
			})
			addBtn := ui.ButtonBase(c.Key("ws-open-launcher")).Label(s.tr("Open panel")).
				Size(26, 26).Radius(7.5).Center().Shrink(0).Cursor(ui.CursorPointer)
			applyGlassButtonMotion(addBtn, p, reduceMotion, true)
			if p.Transition.Duration < 0 {
				addBtn.Transition(p.Transition)
			} else if animateTabStrip {
				addBtn.Transition(ui.ElementTransition{
					Animation: &tabStripAnim,
					Position:  true,
					Colors:    true,
				})
			}
			addIconCol := p.IconMuted
			switch {
			case s.page == wsPageLauncher:
				addBtn.Material(liquidPillMaterial(p, floatingDockGlassTint(p, true), p.SurfaceRaised, true, bypassGlass)).
					Border(1, floatingDockGlassBorder(p))
				addIconCol = p.Accent
			case addBtn.Hovered():
				addBtn.Material(liquidPillMaterial(p, floatingDockGlassTint(p, false), p.SurfaceHover, true, bypassGlass)).
					Border(1, floatingDockGlassBorder(p).Alpha(0.65))
				addIconCol = p.Text
			default:
				addBtn.Border(1, ui.Transparent)
			}
			addBtn.Children(func() {
				ui.Icon(c, kubai.Plus()).FontSize(14).TextColor(addIconCol)
			}).OnClick(func() { s.toggleWorkspaceLauncher() })
			overlay.Tooltip(c, addBtn, s.tr("Open panel"), overlay.TooltipProps{})
			ui.Box(c).Grow(1).Shrink(0)

			// Right quiet borderless window controls: Expand/Restore + Hide
			expIcon := kubai.Maximize2()
			expTip := s.tr("Expand panel")
			if s.wsExpanded {
				expIcon = kubai.Minimize2()
				expTip = s.tr("Restore split")
			}
			expBtn := ui.ButtonBase(c.Key("ws-toggle-expand")).Label(expTip).
				Size(26, 26).Radius(7.5).Center().Shrink(0).Cursor(ui.CursorPointer)
			applyGlassButtonMotion(expBtn, p, reduceMotion, true)
			expCol := p.IconMuted
			if s.wsExpanded {
				expBtn.Material(liquidPillMaterial(p, floatingDockGlassTint(p, true), p.SurfaceRaised, true, bypassGlass)).
					Border(1, floatingDockGlassBorder(p))
				expCol = p.Accent
			} else if expBtn.Hovered() {
				expBtn.Material(liquidPillMaterial(p, floatingDockGlassTint(p, false), p.SurfaceHover, true, bypassGlass)).
					Border(1, floatingDockGlassBorder(p).Alpha(0.6))
				expCol = p.Text
			} else {
				expBtn.Border(1, ui.Transparent)
			}
			expBtn.Children(func() {
				ui.Icon(c, expIcon).FontSize(13).TextColor(expCol)
			}).OnClick(func() {
				s.wsExpanded = !s.wsExpanded
				if !s.wsExpanded && len(s.wsOpenTabs) > 1 && s.page == s.wsOpenTabs[len(s.wsOpenTabs)-1] {
					s.wsTabScroll.X = math.MaxFloat32
				}
			})
			if !expBtn.Focused() {
				overlay.Tooltip(c, expBtn, expTip, overlay.TooltipProps{})
			}

			closeTip, closeHotkey := s.tr("Hide workspace"), "mod+\\"
			terminalActive := s.page == wsPageTerminal
			if terminalActive {
				closeTip, closeHotkey = s.trPair("Close terminal and workspace", "关闭终端和工作区"), ""
			}
			closeBtn := ui.ButtonBase(c.Key("close-workspace")).Label(closeTip).
				Size(26, 26).Radius(7.5).Center().Shrink(0).Cursor(ui.CursorPointer)
			applyGlassButtonMotion(closeBtn, p, reduceMotion, true)
			closeCol := p.IconMuted
			if closeBtn.Hovered() {
				closeBtn.Material(liquidPillMaterial(p, floatingDockGlassTint(p, false), p.SurfaceHover, true, bypassGlass)).
					Border(1, floatingDockGlassBorder(p).Alpha(0.6))
				closeCol = p.Text
			} else {
				closeBtn.Border(1, ui.Transparent)
			}
			closeBtn.Children(func() {
				ui.Icon(c, kubai.X()).FontSize(13.5).TextColor(closeCol)
			}).OnClick(func() {
				if terminalActive {
					s.closeWorkspaceTab(t.ID, wsPageTerminal)
				}
				s.prefs.ShowWorkspace = false
				s.wsExpanded = false
			})
			overlay.Tooltip(c, closeBtn, closeTip, overlay.TooltipProps{Hotkey: closeHotkey})
		})
	})
}

// workspaceLauncher renders the Cindy & T3 inspired serene frosted-glass "Add Panel" view
// shown on first open or when clicking '+' in the right dock.
func (s *desktop) workspaceLauncher(c *ui.Context, p palette, t domain.Thread, pv *panelView) {
	bypassGlass := s.workbench.stageAnim.active
	isOpen := func(pg int) bool {
		for _, openP := range s.wsOpenTabs {
			if openP == pg {
				return true
			}
		}
		return false
	}

	launcher := ui.Scroll(c.Key("ws-launcher-scroll")).Focusable().Grow(1).FillWidth().MinHeight(0)
	if !s.settings && !s.paletteOpen && !s.picker.open && !s.needsConfirm {
		switch {
		case launcher.Shortcut(0, ui.KeyF):
			s.openWorkspacePage(wsPageFiles)
		case launcher.Shortcut(0, ui.KeyD):
			s.openWorkspacePage(wsPageChanges)
		case launcher.Shortcut(0, ui.KeyP):
			s.openWorkspacePage(wsPagePR)
		case launcher.Shortcut(0, ui.KeyI):
			s.openWorkspacePage(wsPageIssues)
		case launcher.Shortcut(0, ui.KeyB):
			s.openWorkspaceBrowser(t, &pv.browser)
		case launcher.Shortcut(0, ui.KeyR):
			s.openWorkspacePage(wsPageRuns)
		case launcher.Shortcut(0, ui.KeyH):
			s.openWorkspacePage(wsPageHandoffs)
		case launcher.Shortcut(0, ui.KeyT):
			if !s.workbench.cliMode && s.workbench.mode == workbenchSessions {
				s.openWorkspacePage(wsPageTerminal)
			}
		}
	}
	launcher.Children(func() {
		ui.Column(c).FillWidth().Padding(76, 26, 36, 26).AlignItems(ui.Center).Children(func() {
			ui.Column(c).FillWidth().MaxWidth(440).Gap(0).Children(func() {
				// Editorial Cindy-style header floating directly on the frosted glass canvas
				ui.Column(c).Gap(5).Padding(0, 6, 22, 6).Children(func() {
					ui.Text(c, s.tr("Right panel")).FontSize(11.5).FontWeight(540).TextColor(p.TextSubtle)
					ui.Text(c, s.tr("Add panel")).FontSize(21).FontWeight(650).LetterSpacing(-0.35).TextColor(p.Text)
					ui.Text(c, s.tr("Work alongside your main thread — inspect files, review PRs, track issues, or preview pages.")).
						FontSize(12.5).LineHeight(1.5).TextColor(p.TextMuted)
				})

				reduceMotion := s.reduceMotion(c)
				renderRow := func(key, title, desc, hotkey string, icon *ui.SVG, open bool, badge string, last bool, onClick func()) {
					row := ui.ButtonBase(c.Key("ws-launch-"+key)).Label(title).
						FillWidth().MinHeight(54).Padding(10, 12).Gap(13).Radius(11).AlignItems(ui.Center).
						Cursor(ui.CursorPointer)
					applyGlassButtonMotion(row, p, reduceMotion, false)
					hovered := row.Hovered()
					if hovered {
						row.Material(liquidPillMaterial(p, floatingDockGlassTint(p, true), p.SurfaceHover, true, bypassGlass)).
							Border(1, floatingDockGlassBorder(p)).
							Shadow(0, 3, 12, 0, floatingDockGlassShadow(p))
					} else {
						row.Border(1, ui.Transparent)
					}
					icCol := p.IconMuted
					if hovered {
						icCol = p.Accent
					} else if open {
						icCol = p.Text
					}
					row.Children(func() {
						ui.Box(c).Size(22, 22).Center().Shrink(0).Children(func() {
							ui.Icon(c, icon).FontSize(16).TextColor(icCol)
						})
						ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
							ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
								ui.Text(c, title).FontSize(13.5).FontWeight(560).TextColor(p.Text).SingleLine()
								if open {
									ui.Box(c).Size(5.5, 5.5).Radius(3).Background(p.Accent).Shrink(0)
								}
								if badge != "" {
									ui.Text(c, badge).FontSize(10.5).FontWeight(600).FontFeatures("tnum").
										TextColor(p.Accent).Padding(0.5, 5.5).Radius(999).Background(p.AccentSurface.Alpha(0.85)).SingleLine()
								}
							})
							ui.Text(c, desc).FontSize(11.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
						})
						// T3-style mini frosted glass keycap + Cindy subtle chevron
						ui.Row(c).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
							ui.Box(c).MinWidth(22).Height(22).Padding(0, 6).Radius(6).Center().
								Background(p.Surface.Alpha(0.55)).Border(1, liquidGlassBorder(p).Alpha(0.75)).Children(func() {
								ui.Text(c, hotkey).Font(p.CodeFont).FontSize(10.5).FontWeight(600).TextColor(p.TextMuted).SingleLine()
							})
							ui.Icon(c, kubai.ChevronRight()).FontSize(12.5).TextColor(p.TextSubtle.Alpha(0.55))
						})
					}).OnClick(onClick)
					if !last {
						divCol := p.BorderSubtle.Alpha(0.55)
						if hovered {
							divCol = ui.Transparent
						}
						ui.Box(c).FillWidth().Height(1).Margin(0, 10).Background(divCol)
					}
				}

				showTerm := !s.workbench.cliMode && s.workbench.mode == workbenchSessions
				visibleCatalog := make([]wsTabMeta, 0, len(workspacePanelCatalog))
				for _, item := range workspacePanelCatalog {
					if item.page == wsPageTerminal && !showTerm {
						continue
					}
					visibleCatalog = append(visibleCatalog, item)
				}
				for i, item := range visibleCatalog {
					it := item
					var badge string
					switch it.page {
					case wsPageChanges:
						badge = countBadge(len(pv.changes))
					case wsPagePR:
						if pv.gh.prLoaded {
							badge = countBadge(len(pv.gh.prList))
						}
					case wsPageIssues:
						if pv.gh.issueLoaded {
							badge = countBadge(len(pv.gh.issueList))
						}
					case wsPageHandoffs:
						badge = countBadge(len(s.snapshot.Tasks))
					}
					isLast := i == len(visibleCatalog)-1
					renderRow(
						fmt.Sprintf("page-%d", it.page),
						s.tr(it.labelKey),
						s.tr(it.descKey),
						it.hotkey,
						it.icon(),
						isOpen(it.page),
						badge,
						isLast,
						func() {
							if it.page == wsPageBrowser {
								s.openWorkspaceBrowser(t, &pv.browser)
							} else {
								s.openWorkspacePage(it.page)
							}
						},
					)
				}

				ui.Text(c, s.tr("You can also switch or add panels anytime from the top + button.")).
					FontSize(11).TextColor(p.TextSubtle).Padding(18, 6, 0, 6)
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

func (s *desktop) loadFiles(id, dir string) {
	pv := s.panel(id)
	pv.dir, pv.busy, pv.issue, pv.requestFile = dir, true, "", ""
	if s.ctx == nil {
		pv.busy = false
		return
	}
	go func() {
		var nodes []workspace.FileNode
		err := s.client.Call(s.ctx, "files", "", workspaceFileParams(id, dir), &nodes)
		s.post(func() {
			if pv.dir != dir {
				return
			}
			if pv.requestFile == "" {
				pv.busy = false
			}
			if err != nil {
				s.pushErrorToast(err.Error())
				return
			}
			pv.files, pv.loaded = nodes, true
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

func (s *desktop) filePanel(c *ui.Context, p palette, t domain.Thread, pv *panelView) {
	isEditor := pv.edit != nil || pv.file.Binary
	isOpening := !isEditor && pv.busy && pv.requestFile != ""
	reduceMotion := s.reduceMotion(c)
	normDir := normWsNavPath(pv.dir)
	depth := wsNavFolderDepth(normDir)
	viewKey := "dir:" + normDir
	if isEditor {
		depth++
		viewKey = "edit:" + normWsNavPath(pv.file.Path)
	} else if isOpening {
		depth++
		viewKey = "edit:" + normWsNavPath(pv.requestFile)
	}
	navKey := "ws-file-nav-" + t.ID
	host := ui.Column(c.Key("ws-file-host-" + t.ID)).Grow(1).FillWidth().MinHeight(0).Clip()
	nav := s.evalPaneNavTransition(c, host, navKey, viewKey, depth, reduceMotion)
	host.Children(func() {
		stage := ui.Column(c.Key("ws-file-stage-" + t.ID)).Grow(1).FillWidth().MinHeight(0)
		if nav.ReduceMotion && nav.InFlight {
			stage.Opacity(nav.StageAlpha)
		}
		stage.Children(func() {
			if isEditor || isOpening {
				s.fileEditor(c, p, t, pv, host, navKey, nav, isOpening)
				return
			}
			s.fileListView(c, p, t, pv, host, navKey, nav)
		})
	})
}

func (s *desktop) fileListView(c *ui.Context, p palette, t domain.Thread, pv *panelView, navHost ui.Element, navKey string, nav paneNavSnapshot) {
	// Build clickable breadcrumb segments
	cleanDir := strings.Trim(strings.ReplaceAll(pv.dir, `\`, `/`), "/")
	var crumbs []struct{ label, path string }
	crumbs = append(crumbs, struct{ label, path string }{s.tr("Root"), "."})
	if cleanDir != "" && cleanDir != "." {
		acc := ""
		for _, seg := range strings.Split(cleanDir, "/") {
			if seg == "" || seg == "." {
				continue
			}
			if acc == "" {
				acc = seg
			} else {
				acc += "/" + seg
			}
			crumbs = append(crumbs, struct{ label, path string }{seg, acc})
		}
	}

	// Filter files in the active directory
	q := strings.ToLower(strings.TrimSpace(pv.fileFilter))
	filtered := pv.files
	if q != "" {
		filtered = make([]workspace.FileNode, 0, len(pv.files))
		for _, f := range pv.files {
			if strings.Contains(strings.ToLower(f.Name), q) {
				filtered = append(filtered, f)
			}
		}
	}

	reduceMotion := s.reduceMotion(c)
	instant := s.themeWave.active
	kbdFlight := paneNavKeyboardFlight(navHost, navKey)
	ui.Column(c).Shrink(0).Padding(0, 0, 8, 0).Gap(7).Children(func() {
		workspaceToolbar(c.Key("ws-file-list-header"), p).Children(func() {
			upBtn := sidebarIconBtn(c, p, "file-up", s.tr("Parent folder"), "", kubai.ChevronLeft(), false, len(crumbs) == 1)
			upBtn.OnClick(func() {
				markPaneNavBack(navHost, navKey, upBtn.FocusVisible())
				pv.fileFilter = ""
				s.loadFiles(t.ID, path.Dir(pv.dir))
			})

			// Keep the current folder visible as the ancestor trail contracts.
			last := len(crumbs) - 1
			start := max(0, last-2)
			ui.Row(c).Grow(1).Basis(0).MinWidth(0).Gap(3).AlignItems(ui.Center).Children(func() {
				if last > 0 {
					ui.Row(c).MinWidth(0).ClipX().Gap(1).AlignItems(ui.Center).Children(func() {
						if start > 0 {
							ui.Text(c, "…").FontSize(11).TextColor(p.TextSubtle).SingleLine()
						}
						for i, cr := range crumbs[start:last] {
							if i > 0 {
								ui.Icon(c, kubai.ChevronRight()).FontSize(10).TextColor(p.TextSubtle).Shrink(0)
							}
							crPath := cr.path
							crNorm := normWsNavPath(crPath)
							cb := ui.ButtonBase(c.Key("crumb-"+crPath)).Label(cr.label).
								Height(22).Shrink(1).MinWidth(0).Padding(0, 3).Radius(6).
								Border(1, ui.Transparent).Clip().Cursor(ui.CursorPointer).Transition(p.Transition)
							fg := p.TextMuted
							if cb.Hovered() {
								cb.Background(settingsGlassHoverBg(p)).BorderColor(settingsGlassHoverBorder(p))
								fg = p.Text
							}
							cb.Children(func() {
								crumbTxt := ui.Text(c.Key("crumb-txt-"+crPath), cr.label).FontSize(11.5).FontWeight(460).TextColor(fg).SingleLine().Ellipsis("…").MinWidth(0)
								if crNorm != "." {
									applySharedNavText(crumbTxt, wsFolderTitleMatch{t.ID, crNorm}, reduceMotion, instant, kbdFlight)
								}
							}).OnClick(func() {
								markPaneNavBack(navHost, navKey, cb.FocusVisible())
								pv.fileFilter = ""
								s.loadFiles(t.ID, crPath)
							})
							overlay.Tooltip(c, cb, crPath, overlay.TooltipProps{})
						}
					})
					ui.Icon(c, kubai.ChevronRight()).FontSize(10).TextColor(p.TextSubtle).Shrink(0)
				}
				current := crumbs[last]
				curNorm := normWsNavPath(current.path)
				label := ui.Text(c.Key("ws-file-current-folder-"+curNorm), current.label).FontSize(11.5).FontWeight(500).
					TextColor(p.Text).SingleLine().Ellipsis("…").Shrink(0).MaxWidthPercent(60).
					Padding(3, 6).Radius(6).Background(settingsGlassTrackBg(p)).Border(1, p.BorderSubtle).Clip()
				if curNorm != "." {
					applySharedNavText(label, wsFolderTitleMatch{t.ID, curNorm}, reduceMotion, instant, kbdFlight)
				}
				overlay.Tooltip(c, label, current.path, overlay.TooltipProps{})
			})

			workspaceToolbarActions(c.Key("ws-file-list-actions"), p).Children(func() {
				if t.Worktree != "" {
					sidebarIconBtn(c, p, "ws-open-finder", s.tr("Open folder"), "", kubai.FolderOpen(), false, false).
						OnClick(func() { s.openFolderInOS(t.Worktree) })
					cp := action.CopyButton(c.Key("copy-worktree"), t.Worktree, action.CopyButtonProps{Size: ltheme.Small}).
						Size(26, 26).Radius(6).Label(s.tr("Copy folder path"))
					overlay.Tooltip(c, cp, s.tr("Copy folder path"), overlay.TooltipProps{})
				}

				if !pv.busy {
					sidebarIconBtn(c, p, "file-refresh", s.tr("Refresh"), "", kubai.RefreshCw(), false, false).
						OnClick(func() { s.loadFiles(t.ID, pv.dir) })
				} else {
					btn := ui.ButtonBase(c.Key("file-refresh")).Label(s.tr("Refresh")).Disabled(true).Size(26, 26).Center().Shrink(0)
					btn.Children(func() {
						ui.Icon(c, kubai.RefreshCw()).FontSize(14.5).TextColor(p.IconMuted).Rotate(wsSpinAngle(c, reduceMotion))
					})
					overlay.Tooltip(c, btn, s.tr("Refresh"), overlay.TooltipProps{})
				}
			})
		})

		// Sleek inline filter box + compact worktree branch chip (matches PR/Issues repo chip)
		proj := s.projectFor(t.ProjectID)
		branchChipLbl := shortWorkspaceLabel(t.Branch, proj.Name, "")
		ui.Row(c).FillWidth().Padding(0, 10).Gap(6).AlignItems(ui.Center).Children(func() {
			searchBox := ui.Row(c.Key("ws-file-filter-box")).Grow(1).MinWidth(0).Height(28).Padding(0, 8).Gap(6).
				Radius(8).AlignItems(ui.Center).Background(settingsGlassControlBg(p, false)).Border(1, p.BorderSubtle).Transition(p.Transition)
			if searchBox.FocusWithin() {
				searchBox.Background(settingsGlassControlBg(p, true)).BorderColor(p.Accent.Alpha(0.55))
			}
			searchBox.Children(func() {
				ui.Icon(c, kubai.Search()).FontSize(12.5).TextColor(p.TextSubtle).Shrink(0)
				glassTextInput(c.Key("ws-file-filter"), p, &pv.fileFilter).
					Placeholder(s.tr("Filter files…")).PlaceholderColor(p.TextSubtle).
					Label(s.tr("Filter files…")).Grow(1).MinWidth(0).
					FontSize(12).TextColor(p.Text).FocusRing(false)
				if pv.fileFilter != "" {
					clr := ui.ButtonBase(c.Key("ws-file-filter-clear")).Label(s.tr("Clear search")).
						Size(18, 18).Radius(9).Center().Cursor(ui.CursorPointer)
					if clr.Hovered() {
						clr.Background(p.SurfaceHover)
					}
					clr.Children(func() {
						ui.Icon(c, kubai.X()).FontSize(11).TextColor(p.TextMuted)
					}).OnClick(func() { pv.fileFilter = "" })
				}
			})
			if len(pv.files) > 0 {
				ui.Text(c, fmt.Sprintf("%d %s", len(filtered), s.tr("items"))).
					FontSize(10.5).FontFeatures("tnum").TextColor(p.TextSubtle).SingleLine().Shrink(0)
			}
			if branchChipLbl != "" {
				ui.Row(c.Key("ws-file-branch-chip")).Height(26).Padding(0, 8).Gap(4.5).Radius(7.5).
					AlignItems(ui.Center).Shrink(0).
					Background(settingsGlassTrackBg(p)).Border(1, p.BorderSubtle).Children(func() {
					ui.Icon(c, kubai.GitBranch()).FontSize(11.5).TextColor(p.Accent).Shrink(0)
					ui.Text(c, branchChipLbl).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextMuted).
						SingleLine().Ellipsis("…").MaxWidth(135)
				})
			}
		})
	})

	listBody := ui.Column(c.Key("ws-file-list-body-" + t.ID)).Grow(1).FillWidth().MinHeight(0)
	if nav.InFlight && !nav.ReduceMotion {
		if nav.Direction < 0 {
			listBody.Opacity(nav.ListAlpha)
		} else if nav.Direction > 0 {
			listBody.Opacity(nav.BodyAlpha).Translate(nav.BodyOffsetX, 0)
		}
	}
	listBody.Children(func() {
		if pv.busy && len(pv.files) == 0 {
			s.wsLoadingView(c, p, "files-loading", s.tr("Loading files…"), 5)
			clearPaneNavPendingRestore(navHost, navKey)
			return
		}
		if len(pv.files) == 0 && !pv.busy {
			s.wsEmptyState(c, p, "files-empty", kubai.Folder(), s.tr("This folder is empty."), "", s.tr("Refresh"), func() {
				s.loadFiles(t.ID, pv.dir)
			})
			clearPaneNavPendingRestore(navHost, navKey)
			return
		}
		if len(filtered) == 0 && q != "" {
			s.wsEmptyState(c, p, "files-search-empty", kubai.Search(), s.tr("No matching files"),
				s.tr("Try another keyword or clear the search filter."), s.tr("Clear search"), func() {
					pv.fileFilter = ""
				})
			clearPaneNavPendingRestore(navHost, navKey)
			return
		}

		// Map modified file paths for Nebula status badges (M/A/D) on workspace file tree rows (Spec 5.7).
		changedMap := make(map[string]string, len(pv.changes))
		for _, ch := range pv.changes {
			st := strings.TrimSpace(ch.Status)
			if st == "" {
				st = "M"
			}
			changedMap[strings.ReplaceAll(ch.Path, `\`, `/`)] = st
		}

		ui.List(c.Key("file-list-"+pv.dir), &pv.fileList, len(filtered), func(i int) {
			f := filtered[i]
			normP := normWsNavPath(f.Path)
			rowH := float32(30)
			if p.Nebula {
				rowH = 26
			}
			row := ui.Row(c.Key("frow-"+f.Path)).Focusable().Label(f.Name).FillWidth().Height(rowH).Padding(0, 8, 0, 10).
				AlignItems(ui.Center).Radius(7).Gap(8).Cursor(ui.CursorPointer).Border(1, ui.Transparent).Transition(p.Transition)
			consumePaneNavRestoreRow(navHost, navKey, normP, row)
			hovered := row.Hovered() || row.FocusVisible()
			if hovered {
				row.Background(settingsGlassHoverBg(p)).BorderColor(settingsGlassHoverBorder(p))
			}
			actionClicked := false
			row.Children(func() {
				if f.Directory {
					if p.Nebula {
						ui.Icon(c, kubai.Folder()).FontSize(14).TextColor(p.Accent).Shrink(0)
					} else {
						folderIconView(c, 15.5)
					}
				} else {
					fileIconView(c.Key("frow-ic-"+normP), f.Name, 14.5).
						Transition(sharedNavElementTransition(wsFileIconMatch{t.ID, normP}, reduceMotion, instant, kbdFlight))
				}
				fw := 440
				if f.Directory {
					fw = 520
				}
				nameEl := ui.Text(c.Key("frow-name-"+normP), f.Name).FontSize(12.5).FontWeight(fw).TextColor(p.Text).SingleLine().Ellipsis("…").MinWidth(0).Grow(1)
				if f.Directory {
					applySharedNavText(nameEl, wsFolderTitleMatch{t.ID, normP}, reduceMotion, instant, kbdFlight)
				} else {
					applySharedNavText(nameEl, wsFileTitleMatch{t.ID, normP}, reduceMotion, instant, kbdFlight)
				}
				if !f.Directory {
					if st, ok := changedMap[strings.ReplaceAll(f.Path, `\`, `/`)]; ok {
						_, stFg := gitStatusPalette(p, st)
						ui.Text(c, st).Font(p.CodeFont).FontSize(10.5).FontWeight(680).TextColor(stFg).SingleLine().Shrink(0)
					}
				}
				if f.Directory {
					chevCol := p.TextSubtle.Alpha(0.65)
					if hovered {
						chevCol = p.TextMuted
					}
					ui.Icon(c, kubai.ChevronRight()).FontSize(12).TextColor(chevCol).Shrink(0)
				} else if hovered {
					cpBtn := ui.ButtonBase(c.Key("fcopy-"+f.Path)).Label(s.tr("Copy relative path")).
						Size(22, 22).Radius(5).Center().Shrink(0).Cursor(ui.CursorPointer)
					if cpBtn.Hovered() {
						cpBtn.Background(p.SidebarRowSelected)
					}
					cpBtn.Children(func() {
						ui.Icon(c, kubai.Copy()).FontSize(11.5).TextColor(p.IconMuted)
					})
					overlay.Tooltip(c, cpBtn, s.tr("Copy relative path"), overlay.TooltipProps{})
					if cpBtn.Clicked() {
						actionClicked = true
						c.WriteClipboard(f.Path)
					}
				}
			})
			if !f.Directory && isLocalWebDocument(f.Path) {
				items := func() []overlay.MenuItem {
					return []overlay.MenuItem{{Key: "source", Label: s.tr("Open source")}}
				}
				if liquidContextMenu(c, row, items, p, s.themeWave.active) == "source" {
					markPaneNavDrill(navHost, navKey, normP, false)
					s.openFileEditor(t.ID, f.Path)
				}
			}
			activateRow := func(byKbd bool) {
				markPaneNavDrill(navHost, navKey, normP, byKbd)
				if f.Directory {
					pv.fileFilter = ""
					s.loadFiles(t.ID, f.Path)
				} else {
					s.openFile(t.ID, f.Path)
				}
			}
			if row.Clicked() && !actionClicked {
				activateRow(row.FocusVisible())
			} else if row.Focused() && (row.Shortcut(0, ui.KeyEnter) || row.Shortcut(0, ui.KeySpace)) {
				activateRow(true)
			}
		}).Grow(1).MinHeight(0).Padding(0, scrollbarGutter, 10, 8).ScrollbarInsets(4, 0, 6, 0).Gap(1)
		clearPaneNavPendingRestore(navHost, navKey)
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
	pv.issue, pv.busy, pv.requestFile = "", true, name
	if filepath.IsAbs(name) {
		result, err := readLocalFilePreview(name)
		pv.busy, pv.requestFile = false, ""
		if err != nil {
			s.pushErrorToast(fmt.Sprintf("%s: %v", s.tr("Could not open file"), err))
			return
		}
		s.showFileInEditor(pv, result)
		return
	}
	if isPreviewableImagePath(name) {
		if strings.HasPrefix(id, "cli-proj:") {
			if pr := s.projectFor(strings.TrimPrefix(id, "cli-proj:")); pr.Path != "" {
				pv.file = workspace.File{Path: name, Binary: true}
				pv.edit = nil
				pv.busy = false
				pv.requestFile = ""
				return
			}
		}
		for _, th := range s.snapshot.Threads {
			if th.ID == id && th.Worktree != "" {
				pv.file = workspace.File{Path: name, Binary: true}
				pv.edit = nil
				pv.busy = false
				pv.requestFile = ""
				return
			}
		}
	}
	if s.ctx == nil {
		pv.busy = false
		pv.requestFile = ""
		return
	}
	go func() {
		var result workspace.File
		err := s.client.Call(s.ctx, "file", "", workspaceFileParams(id, name), &result)
		s.post(func() {
			if pv.requestFile != name {
				return
			}
			pv.busy = false
			pv.requestFile = ""
			if err != nil {
				s.pushErrorToast(err.Error())
				return
			}
			s.showFileInEditor(pv, result)
		})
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
	pv.mdPreview, pv.mdPreviewPath = !file.Binary && isMarkdownPath(file.Path), ""
	if file.Binary {
		return
	}
	if pv.mdPreview {
		pv.mdPreviewPath = file.Path
	}
	buf := editor.NewBuffer(file.Text)
	buf.SetLanguage(editor.LanguageFor(file.Path))
	pv.edit = &editor.State{
		Buffer:   buf,
		Font:     ui.Font{Family: s.codeFontFamily(), Size: 13},
		SoftWrap: true,
		ReadOnly: filepath.IsAbs(file.Path),
	}
}

func (s *desktop) fileEditor(c *ui.Context, p palette, t domain.Thread, pv *panelView, navHost ui.Element, navKey string, nav paneNavSnapshot, isOpening bool) {
	filePath := pv.file.Path
	if isOpening {
		filePath = pv.requestFile
	}
	normFile := normWsNavPath(filePath)
	reduceMotion := s.reduceMotion(c)
	instant := s.themeWave.active
	kbdFlight := paneNavKeyboardFlight(navHost, navKey)

	dirty := !isOpening && pv.edit != nil && pv.edit.Buffer.Modified()
	readOnly := filepath.IsAbs(filePath)
	isImgFile := !isOpening && pv.file.Binary && isPreviewableImagePath(filePath) && t.Worktree != ""
	isMDFile := !isOpening && !pv.file.Binary && isMarkdownPath(filePath)
	if isMDFile && pv.mdPreviewPath != filePath {
		pv.mdPreview = true
		pv.mdPreviewPath = filePath
	}
	var imgAbsPath string
	var imgSrc ui.ImageSource
	var imgSize int64
	if isImgFile {
		imgAbsPath = filepath.Join(t.Worktree, filepath.FromSlash(filePath))
		imgSrc, imgSize, _ = loadPreviewImageSource(imgAbsPath)
	}
	workspaceToolbar(c.Key("ws-file-editor-header"), p).Children(func() {
		backBtn := sidebarIconBtn(c, p, "file-close", s.tr("Back to files"), "", kubai.ChevronLeft(), false, false)
		if nav.InFlight && nav.Direction > 0 && !nav.ReduceMotion {
			backBtn.Translate(nav.BackOffsetX, 0).Opacity(nav.BackAlpha)
		}
		consumePaneNavFocusBack(navHost, navKey, backBtn)
		backBtn.OnClick(func() {
			byKbd := backBtn.FocusVisible()
			closeFile := func() {
				markPaneNavBack(navHost, navKey, byKbd)
				pv.file, pv.edit, pv.issue, pv.requestFile, pv.busy = workspace.File{}, nil, "", "", false
				pv.mdPreview, pv.mdPreviewPath = false, ""
			}
			if dirty {
				s.ask(s.tr("Discard unsaved edits?"), closeFile)
			} else {
				closeFile()
			}
		})
		ui.Row(c.Key("ws-file-identity-slot")).Grow(1).Basis(0).MinWidth(0).AlignItems(ui.Center).Children(func() {
			identity := ui.Row(c.Key("ws-file-identity")).Height(22).MaxWidth(240).MinWidth(0).
				Padding(0, 6).Gap(5).Radius(6).AlignItems(ui.Center).Clip().
				Background(settingsGlassTrackBg(p)).Border(1, p.BorderSubtle)
			identity.Children(func() {
				fileIconView(c.Key("fedit-ic-"+normFile), filePath, 13).
					Transition(sharedNavElementTransition(wsFileIconMatch{t.ID, normFile}, reduceMotion, instant, kbdFlight))
				applySharedNavText(
					ui.Text(c.Key("fedit-name-"+normFile), filepath.Base(filePath)).Font(p.CodeFont).FontSize(11.5).FontWeight(560).
						TextColor(p.Text).SingleLine().Ellipsis("…").MinWidth(0).ClipX(),
					wsFileTitleMatch{t.ID, normFile}, reduceMotion, instant, kbdFlight,
				)
				if dirty {
					ui.Box(c).Size(5, 5).Radius(2.5).Background(p.Warning).Shrink(0)
				}
			})
			overlay.Tooltip(c, identity, filePath, overlay.TooltipProps{})
		})
		if !isOpening {
			actions := workspaceToolbarActions(c.Key("ws-file-editor-actions"), p)
			if nav.InFlight && nav.Direction > 0 && !nav.ReduceMotion {
				actions.Opacity(nav.BodyAlpha)
			}
			actions.Children(func() {
				switch {
				case isImgFile:
					wsImgOriginKey := "ws-img-preview-" + pv.file.Path
					openBtn := sidebarIconBtn(c, p, "open-img-viewer", s.tr("Open in viewer"), "", kubai.Maximize2(), false, false)
					openBtn.OnClick(func() {
						s.openWorkspaceImageGalleryFrom(t, pv, pv.file.Path, wsImgOriginKey, 10, openBtn.FocusVisible())
					})
				case pv.file.Binary:
					absPath, _, _ := resolveFilePathForThread(pv.file.Path, t.Worktree)
					sidebarIconBtn(c, p, "open-file-system", s.tr("Open with default app"), "", kubai.ExternalLink(), false, !filepath.IsAbs(absPath)).
						OnClick(func() { s.openFileWithDefaultApp(absPath) })
				default:
					sidebarIconBtn(c, p, "reload-file", s.tr("Reload"), "", kubai.RefreshCw(), false, pv.busy).OnClick(func() {
						reload := func() { s.openFileEditor(t.ID, pv.file.Path) }
						if dirty {
							s.ask(s.tr("Discard unsaved edits?"), reload)
						} else {
							reload()
						}
					})
					if !readOnly {
						disabled := !dirty || pv.saving
						variant := action.Text
						if !disabled {
							variant = action.Primary
						}
						save := lobeBtn(c, p, "save-file", s.tr("Save"), btnOpts{
							Variant: variant, Size: ltheme.Small, Disabled: disabled, Loading: pv.saving,
						}).Height(24).Radius(6).OnClick(func() { s.saveFile(t.ID, pv) })
						if disabled {
							save.Opacity(1).TextColor(p.TextSubtle)
						}
					}
				}
			})
		}
	})
	bodyWrap := ui.Column(c.Key("ws-file-body-wrap-" + normFile)).Grow(1).FillWidth().MinHeight(0)
	if nav.InFlight && nav.Direction > 0 && !nav.ReduceMotion {
		bodyWrap.Opacity(nav.BodyAlpha).Translate(nav.BodyOffsetX, 0)
	}
	bodyWrap.Children(func() {
		if isOpening {
			s.wsDetailLoadingView(c, p, "file-open-loading", s.tr("Loading file…"))
			return
		}
		surface := frostedOpaqueFallback(p.PanelOpaque)
		if !c.Preferences().ReduceTransparency {
			surface = surface.Alpha(1 - 0.16*clampF32(p.GlassLevel, 0, 1))
		}
		document := ui.Column(c.Key("ws-file-document")).Grow(1).AlignSelf(ui.Stretch).MinWidth(0).MinHeight(0).
			Margin(6, 8, 8, 8).Radius(9).Border(1, p.CodeBorder).Clip()
		document.Children(func() {
			if isImgFile {
				ui.Column(c).Grow(1).FillWidth().MinHeight(0).Padding(16).Gap(10).Center().Background(surface).Children(func() {
					if imgSrc == nil {
						display.Empty(c, display.EmptyProps{
							Icon:  kubai.ImageOff(),
							Title: s.tr("Unable to load image"),
						})
						return
					}
					wsImgOriginKey := "ws-img-preview-" + pv.file.Path
					previewBtn := ui.ButtonBase(c.Key(wsImgOriginKey)).Label(s.tr("Open in viewer")).
						Grow(1).FillWidth().MinHeight(0).Center().Radius(10).Padding(12).
						Background(p.Surface).Border(1, p.BorderSubtle).Cursor(ui.CursorZoomIn).Clip()
					s.registerImageOrigin(wsImgOriginKey, previewBtn, 10)
					hideOrigin := s.isImageOriginHidden(wsImgOriginKey, s.reduceMotion(c))
					previewBtn.Children(func() {
						imgEl := ui.Image(c, imgSrc).Fill().Fit(ui.Contain).Label(filepath.Base(pv.file.Path))
						if hideOrigin {
							imgEl.Opacity(0)
						}
					}).OnClick(func() {
						s.openWorkspaceImageGalleryFrom(t, pv, pv.file.Path, wsImgOriginKey, 10, previewBtn.FocusVisible())
					})
					var metaParts []string
					if iw, ih := ui.ImageSize(imgSrc); iw > 0 && ih > 0 {
						metaParts = append(metaParts, fmt.Sprintf("%d × %d", int(math.Round(float64(iw))), int(math.Round(float64(ih)))))
					}
					if sz := formatByteSize(imgSize); sz != "" {
						metaParts = append(metaParts, sz)
					}
					metaParts = append(metaParts, s.tr("Click image to zoom"))
					ui.Text(c, strings.Join(metaParts, " · ")).FontSize(11.5).TextColor(p.TextSubtle).SingleLine()
				})
				return
			}
			if pv.file.Binary {
				document.Background(surface)
				display.Empty(c, display.EmptyProps{
					Icon:  kubai.File(),
					Title: s.tr("This file is binary."),
				})
				return
			}
			if isMDFile {
				ui.Row(c.Key("ws-file-preview-bar")).FillWidth().Height(36).Shrink(0).Padding(0, 9).AlignItems(ui.Center).
					Background(surface).BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
					s.workspaceFilePreviewMode(c, p, pv)
				})
				modeRank := 0
				modeKey := "preview"
				if !pv.mdPreview {
					modeRank = 1
					modeKey = "source"
				}
				mdHost := ui.Column(c.Key("ws-md-stage-" + pv.file.Path)).Grow(1).FillWidth().MinHeight(0).Clip()
				mdHost.Children(func() {
					body := ui.Column(c.Key("ws-md-pane-" + modeKey)).Grow(1).FillWidth().MinHeight(0)
					s.applyTabContentReveal(c, mdHost, body, "ws-md-mode-anim", pv.file.Path+":"+modeKey, modeRank, 190*time.Millisecond, 14, true, reduceMotion)
					body.Children(func() {
						if pv.mdPreview {
							mdText := pv.file.Text
							if pv.edit != nil {
								mdText = pv.edit.Buffer.String()
							}
							ui.Scroll(c.Key("ws-md-preview-scroll-" + pv.file.Path)).Grow(1).FillWidth().MinHeight(0).Background(surface).Children(func() {
								ui.Column(c).FillWidth().Padding(20, 24, 36, 24).Gap(8).Children(func() {
									if strings.TrimSpace(mdText) == "" {
										ui.Text(c, s.tr("Empty Markdown document")).FontSize(12.5).TextColor(p.TextSubtle)
										return
									}
									linkBase := t.Worktree
									if readOnly {
										linkBase = filepath.Dir(pv.file.Path)
									}
									s.chatMarkdownWith(c, t, "ws-md-doc/"+pv.file.Path, mdText, lmarkdown.MarkdownProps{
										Variant:    lmarkdown.Default,
										FontSize:   13.5,
										LineHeight: 1.68,
									}, false, linkBase)
								})
							})
							return
						}
						workspaceFileSource(c.Key(pv.file.Path), p, pv.edit, surface)
					})
				})
				return
			}
			workspaceFileSource(c.Key(pv.file.Path), p, pv.edit, surface)
		})
	})
}

func (s *desktop) workspaceFilePreviewMode(c *ui.Context, p palette, pv *panelView) {
	reduceMotion := s.reduceMotion(c)
	track := workspaceToolbarActions(c.Key("ws-md-mode-seg"), p)
	var items []elasticPillItem
	var glideActive bool
	paintPill := func(pt *ui.Painter, pr ui.Rect, alpha float32) {
		if pr.W <= 0.5 || pr.H <= 0.5 || alpha <= 0.01 {
			return
		}
		rad := min(float32(6), min(pr.W, pr.H)*0.5)
		pt.Fill(pr, scaleColorAlpha(settingsGlassActivePillBg(p), alpha), rad)
		pt.Stroke(pr, scaleColorAlpha(p.BorderSubtle, alpha), rad, 1)
	}
	track.Children(func() {
		for _, mode := range []struct {
			key, label string
			preview    bool
		}{
			{"ws-md-mode-preview", s.tr("Preview"), true},
			{"ws-md-mode-source", s.tr("Source"), false},
		} {
			m := mode
			selected := m.preview == pv.mdPreview
			btn := ui.ButtonBase(c.Key(m.key)).Label(m.label).AccessSelected(selected).
				Height(24).Padding(0, 5).Center().Radius(6).
				Border(1, ui.Transparent).Cursor(ui.CursorPointer)
			applyGlassButtonMotion(btn, p, reduceMotion, false)
			items = append(items, elasticPillItem{Key: m.key, El: btn})
			fg := p.TextMuted
			if selected {
				paintElasticPillFallback(btn, &glideActive, 0, paintPill)
				fg = p.Accent
			} else if btn.Hovered() {
				btn.Background(settingsGlassHoverBg(p))
				fg = p.Text
			}
			btn.Children(func() {
				ui.Text(c, m.label).FontSize(11).FontWeight(500).TextColor(fg).SingleLine()
			}).OnClick(func() { pv.mdPreview = m.preview })
		}
	})
	activeKey := "ws-md-mode-source"
	if pv.mdPreview {
		activeKey = "ws-md-mode-preview"
	}
	snap := attachElasticPill(track, "ws-md-mode", activeKey, items, elasticPillOpts{
		Axis:            elasticPillHorizontal,
		MaxCrossSqueeze: 0.15,
		ReduceMotion:    reduceMotion,
		Instant:         p.Transition.Duration < 0 || s.themeWave.active,
	}, paintPill)
	glideActive = snap.Active
}

func workspaceFileSource(c *ui.Context, p palette, state *editor.State, surface ui.Color) {
	state.Font.Family = p.CodeFont
	theme := p.editorTheme(c.Theme())
	theme.Background = surface
	theme.ActiveLine = p.Accent.Alpha(0.06)
	state.Theme = theme
	editor.View(c, state).Grow(1).FillWidth().MinHeight(0)
}

func (s *desktop) saveFile(id string, pv *panelView) {
	if pv.edit == nil || pv.edit.ReadOnly || pv.saving {
		return
	}
	state := pv.edit
	text := state.Buffer.String()
	var f workspace.File
	pv.saving, pv.issue = true, ""
	s.call("file.save", workspaceSaveParams(id, pv.file.Path, pv.file.Digest, text), &f, func(err error) {
		pv.saving = false
		if pv.edit != state {
			return
		}
		if err != nil {
			s.pushErrorToast(err.Error())
			return
		}
		pv.file = f
		if state.Buffer.String() == text {
			state.Buffer.MarkSaved()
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
	pv.listingChanges, pv.issue = true, ""
	if s.ctx == nil {
		pv.listingChanges = false
		return
	}
	pv.changesRequest++
	request, previewRequest := pv.changesRequest, pv.diffRequest
	go func() {
		var changes []workspace.Change
		err := s.client.Call(s.ctx, "changes", "", workspaceFileParams(id, ""), &changes)
		s.post(func() {
			if pv.changesRequest != request {
				return
			}
			pv.listingChanges = false
			if err != nil {
				s.pushErrorToast(err.Error())
				return
			}
			pv.changes, pv.changesDirty = changes, false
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
	return pv.diffRequest
}

func (pv *panelView) finishDiff(request uint64, diff *editor.DiffState, binary bool, err error) {
	if request != pv.diffRequest || pv.diffPath == "" {
		return
	}
	pv.cancelDiff = nil
	pv.diff, pv.binaryDiff, pv.diffErr = diff, binary, err
}

func (s *desktop) openDiff(id, name string) {
	pv := s.panel(id)
	request := pv.selectDiff(name)
	pv.issue = ""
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
			diff = &editor.DiffState{Old: old, New: after, Font: ui.Font{Size: 13}, Wrap: true}
		}
		s.post(func() { pv.finishDiff(request, diff, f.Binary, err) })
	}()
}

func gitStatusPalette(p palette, status string) (bg, fg ui.Color) {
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

func (s *desktop) diffPanel(c *ui.Context, p palette, t domain.Thread, pv *panelView) {
	reduceMotion := s.reduceMotion(c)
	instant := s.themeWave.active
	normDiff := ""
	navDepth := 0
	navViewKey := "changes-list"
	if pv.diffPath != "" {
		normDiff = normWsNavPath(pv.diffPath)
		navDepth = 1
		navViewKey = "diff:" + normDiff
	}
	navKey := "ws-diff-nav-" + t.ID
	navHost := ui.Column(c.Key("ws-diff-host-" + t.ID)).Grow(1).FillWidth().MinHeight(0).Clip()
	nav := s.evalPaneNavTransition(c, navHost, navKey, navViewKey, navDepth, reduceMotion)
	kbdFlight := paneNavKeyboardFlight(navHost, navKey)

	navHost.Children(func() {
		stage := ui.Column(c.Key("ws-diff-stage-" + t.ID)).Grow(1).FillWidth().MinHeight(0)
		if nav.ReduceMotion && nav.InFlight {
			stage.Opacity(nav.StageAlpha)
		}
		stage.Children(func() {
			ui.Row(c).Padding(7, 10).Gap(6).AlignItems(ui.Center).Shrink(0).
				BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
				if pv.diffPath != "" {
					backBtn := toolbarIconBtn(c, p, "changes-back", s.tr("Back to changes"), "", kubai.ChevronLeft(), false, false)
					if nav.InFlight && nav.Direction > 0 && !nav.ReduceMotion {
						backBtn.Translate(nav.BackOffsetX, 0).Opacity(nav.BackAlpha)
					}
					consumePaneNavFocusBack(navHost, navKey, backBtn)
					backBtn.OnClick(func() {
						markPaneNavBack(navHost, navKey, backBtn.FocusVisible())
						pv.selectDiff("")
						if pv.changesDirty || pv.changes == nil {
							s.loadChangesFor(t.ID, false)
						}
					})
					fileIconView(c.Key("diff-hdr-ic-"+normDiff), pv.diffPath, 14).
						Transition(sharedNavElementTransition(wsDiffIconMatch{t.ID, normDiff}, reduceMotion, instant, kbdFlight))
					applySharedNavText(
						ui.Text(c.Key("diff-hdr-title-"+normDiff), pv.diffPath).Font(p.CodeFont).FontSize(11.5).FontWeight(550).TextColor(p.Text).
							Grow(1).SingleLine().Ellipsis("…").MinWidth(0),
						wsDiffTitleMatch{t.ID, normDiff}, reduceMotion, instant, kbdFlight,
					)
					diffCtrls := ui.Row(c.Key("diff-hdr-ctrls-"+t.ID)).Gap(6).AlignItems(ui.Center).Shrink(0)
					if nav.InFlight && nav.Direction > 0 && !nav.ReduceMotion {
						diffCtrls.Opacity(nav.BodyAlpha)
					}
					diffCtrls.Children(func() {
						if p.Nebula {
							// Spec 5.7, 22-turn-changes-diff / 23-side-by-side-diff: inline Unified / Split segmented control
							diffTrack := ui.Row(c.Key("diff-mode-track-"+t.ID)).Padding(2).Gap(2).Radius(8).
								Background(p.Surface).Border(1, p.BorderSubtle).Shrink(0)
							var diffItems []elasticPillItem
							var diffGlide bool
							paintDiffPill := func(pt *ui.Painter, pr ui.Rect, alpha float32) {
								if pr.W <= 0.5 || pr.H <= 0.5 || alpha <= 0.01 {
									return
								}
								rad := min(float32(6), min(pr.W, pr.H)*0.5)
								pt.Fill(pr, scaleColorAlpha(p.SurfaceRaised, alpha), rad)
								pt.Stroke(pr, scaleColorAlpha(p.BorderStrong, alpha), rad, 1)
							}
							diffTrack.Children(func() {
								uBtn := ui.ButtonBase(c.Key("diff-mode-unified")).Label(s.tr("Unified diff")).
									Height(22).Padding(0, 7).Radius(6).Center().Border(1, ui.Transparent).
									Cursor(ui.CursorPointer).Transition(p.Transition)
								diffItems = append(diffItems, elasticPillItem{Key: "unified", El: uBtn})
								if !s.prefs.DiffSplit {
									paintElasticPillFallback(uBtn, &diffGlide, 0, paintDiffPill)
								} else if uBtn.Hovered() {
									uBtn.Background(p.SurfaceHover)
								}
								uCol := p.TextMuted
								if !s.prefs.DiffSplit {
									uCol = p.Text
								}
								uBtn.Children(func() {
									ui.Text(c, s.tr("Unified")).FontSize(11).FontWeight(500).TextColor(uCol).SingleLine()
								}).OnClick(func() { s.prefs.DiffSplit = false })

								sBtn := ui.ButtonBase(c.Key("diff-mode-split")).Label(s.tr("Split diff")).
									Height(22).Padding(0, 7).Radius(6).Center().Border(1, ui.Transparent).
									Cursor(ui.CursorPointer).Transition(p.Transition)
								diffItems = append(diffItems, elasticPillItem{Key: "split", El: sBtn})
								if s.prefs.DiffSplit {
									paintElasticPillFallback(sBtn, &diffGlide, 0, paintDiffPill)
								} else if sBtn.Hovered() {
									sBtn.Background(p.SurfaceHover)
								}
								sCol := p.TextMuted
								if s.prefs.DiffSplit {
									sCol = p.Text
								}
								sBtn.Children(func() {
									ui.Text(c, s.tr("Side by side")).FontSize(11).FontWeight(500).TextColor(sCol).SingleLine()
								}).OnClick(func() { s.prefs.DiffSplit = true })
							})
							diffActiveKey := "unified"
							if s.prefs.DiffSplit {
								diffActiveKey = "split"
							}
							diffSnap := attachElasticPill(diffTrack, "diff-mode-"+t.ID, diffActiveKey, diffItems, elasticPillOpts{
								Axis:            elasticPillHorizontal,
								MaxCrossSqueeze: 0.15,
								ReduceMotion:    reduceMotion,
								Instant:         p.Transition.Duration < 0 || s.themeWave.active,
							}, paintDiffPill)
							diffGlide = diffSnap.Active
						} else {
							diffIcon := kubai.Columns2()
							diffTip := s.tr("Split diff")
							if s.prefs.DiffSplit {
								diffIcon = kubai.AlignLeft()
								diffTip = s.tr("Unified diff")
							}
							toolbarIconBtn(c, p, "toggle-diff-layout", diffTip, "", diffIcon, s.prefs.DiffSplit, false).OnClick(func() {
								s.prefs.DiffSplit = !s.prefs.DiffSplit
							})
						}
					})
				} else {
					var totalAdded, totalRemoved int
					for _, ch := range pv.changes {
						totalAdded += ch.Added
						totalRemoved += ch.Removed
					}
					summaryRow := ui.Row(c).Grow(1).MinWidth(0).AlignItems(ui.Center).Gap(7)
					if nav.InFlight && nav.Direction < 0 && !nav.ReduceMotion {
						summaryRow.Opacity(nav.ListAlpha)
					}
					summaryRow.Children(func() {
						ui.Text(c, fmt.Sprintf("%d %s", len(pv.changes), s.tr("changed files"))).FontSize(12).FontWeight(540).TextColor(p.TextMuted).SingleLine()
						renderDiffDeltaPair(c, p, totalAdded, totalRemoved, 11.5, 560)
					})
				}
				s.ghGhostIconBtn(c, p, "refresh-changes", s.tr("Refresh"), kubai.RefreshCw(), false, pv.listingChanges).
					OnClick(func() { s.loadChangesFor(t.ID, false) })
			})

			if pv.listingChanges && len(pv.changes) > 0 && pv.diffPath == "" {
				wsShimmerBar(c, p, "changes-sync-bar", reduceMotion)
			}

			if pv.diffPath != "" {
				detailBody := ui.Column(c.Key("ws-diff-detail-body-" + normDiff)).Grow(1).FillWidth().MinHeight(0)
				if nav.InFlight && nav.Direction > 0 && !nav.ReduceMotion {
					detailBody.Opacity(nav.BodyAlpha).Translate(nav.BodyOffsetX, 0)
				}
				detailBody.Children(func() {
					if pv.diffErr != nil {
						s.wsEmptyState(c, p, "diff-error", kubai.FileDiff(), s.tr("Could not load file diff"),
							pv.diffErr.Error(), s.tr("Retry"), func() { s.openDiff(t.ID, pv.diffPath) })
						return
					}
					if pv.binaryDiff {
						display.Empty(c, display.EmptyProps{
							Icon:  kubai.FileDiff(),
							Title: s.tr("Binary file changed."),
						})
						return
					}
					if pv.diff != nil {
						diffModeKey := "unified"
						diffModeRank := 0
						if s.prefs.DiffSplit {
							diffModeKey = "split"
							diffModeRank = 1
						}
						diffHost := ui.Column(c.Key("diff-body-host-" + pv.diffPath)).Grow(1).FillWidth().MinHeight(0).Clip()
						diffHost.Children(func() {
							diffStage := ui.Column(c.Key("diff-body-stage-" + pv.diffPath)).Grow(1).FillWidth().MinHeight(0)
							s.applyTabContentReveal(c, diffHost, diffStage, "diff-mode-reveal", pv.diffPath+":"+diffModeKey, diffModeRank, 175*time.Millisecond, 10, true, reduceMotion)
							diffStage.Children(func() {
								if s.prefs.DiffSplit {
									pv.diff.Layout = editor.DiffSplit
									if p.Nebula {
										// Spec 5.7, 23-side-by-side-diff: Baseline vs Worktree header bar
										ui.Row(c).FillWidth().Height(26).Background(p.Surface).BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Shrink(0).Children(func() {
											baseLbl := s.tr("Baseline")
											if t.BaseCommit != "" {
												baseLbl += " · " + t.BaseCommit[:min(7, len(t.BaseCommit))]
											}
											ui.Row(c).Grow(1).Basis(0).Padding(0, 12).AlignItems(ui.Center).
												BorderWidth(0, 1, 0, 0).BorderColor(p.BorderSubtle).Children(func() {
												ui.Text(c, baseLbl).Font(p.CodeFont).FontSize(11).FontWeight(560).TextColor(p.TextSubtle).SingleLine()
											})
											rightDiffLbl := s.tr("Current")
											if showsWorktreeContext(t, s.projectFor(t.ProjectID)) {
												rightDiffLbl = s.tr("Worktree")
											}
											ui.Row(c).Grow(1).Basis(0).Padding(0, 12).AlignItems(ui.Center).Children(func() {
												ui.Text(c, rightDiffLbl).Font(p.CodeFont).FontSize(11).FontWeight(560).TextColor(p.Accent).SingleLine()
											})
										})
									}
								} else {
									pv.diff.Layout = editor.DiffUnified
								}
								pv.diff.Font.Family = p.CodeFont
								pv.diff.Theme = p.editorTheme(c.Theme())
								editor.DiffView(c.Key(pv.diffPath), pv.diff).Grow(1).FillWidth().MinHeight(0)
							})
						})
						return
					}
					s.wsDetailLoadingView(c, p, "diff-loading", s.tr("Loading file diff…"))
				})
				return
			}

			listBody := ui.Column(c.Key("ws-diff-list-body-" + t.ID)).Grow(1).FillWidth().MinHeight(0)
			if nav.InFlight && nav.Direction < 0 && !nav.ReduceMotion {
				listBody.Opacity(nav.ListAlpha)
			}
			listBody.Children(func() {
				if !t.HasGitBaseline() {
					s.wsEmptyState(c, p, "diff-plain-folder", kubai.Folder(), s.tr("Plain folder mode"),
						s.tr("This directory does not have a Git baseline yet. Files and terminal work directly in the folder."), "", nil)
					clearPaneNavPendingRestore(navHost, navKey)
					return
				}
				if pv.listingChanges && len(pv.changes) == 0 {
					s.wsLoadingView(c, p, "changes-loading", s.tr("Checking working tree changes…"), 4)
					clearPaneNavPendingRestore(navHost, navKey)
					return
				}
				if len(pv.changes) == 0 && !pv.listingChanges {
					cleanDesc := s.tr("Modified files in this session will appear here.")
					if showsWorktreeContext(t, s.projectFor(t.ProjectID)) {
						cleanDesc = s.tr("Modified files in this session's worktree will appear here.")
					}
					s.wsEmptyState(c, p, "changes-empty", kubai.CircleCheck(), s.tr("Working tree clean"), cleanDesc, s.tr("Refresh"), func() {
						s.loadChanges(false)
					})
					clearPaneNavPendingRestore(navHost, navKey)
					return
				}
				ui.List(c.Key("changes-list"), &pv.changeList, len(pv.changes), func(i int) {
					change := pv.changes[i]
					normP := normWsNavPath(change.Path)
					base := path.Base(change.Path)
					dir := path.Dir(change.Path)
					row := ui.ButtonBase(c.Key(change.Path)).Label(change.Path).FillWidth().MinHeight(38).Padding(5, 10).
						Justify(ui.Start).Radius(7).Gap(8).Cursor(ui.CursorPointer).Transition(p.Transition)
					consumePaneNavRestoreRow(navHost, navKey, normP, row)
					if row.Hovered() {
						row.Background(p.SidebarRowHover)
					}
					row.Children(func() {
						stBg, stFg := gitStatusPalette(p, change.Status)
						stTxt := strings.TrimSpace(change.Status)
						if stTxt == "" {
							stTxt = "M"
						}
						ui.Box(c).MinWidth(18).Height(18).Padding(0, 4).Radius(5).Center().Shrink(0).
							Background(stBg).Border(1, stFg.Alpha(0.24)).Children(func() {
							ui.Text(c, stTxt).Font(p.CodeFont).FontSize(10).FontWeight(680).TextColor(stFg).SingleLine()
						})
						fileIconView(c.Key("chg-ic-"+normP), change.Path, 15).
							Transition(sharedNavElementTransition(wsDiffIconMatch{t.ID, normP}, reduceMotion, instant, kbdFlight))
						ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
							applySharedNavText(
								ui.Text(c.Key("chg-title-"+normP), base).FontSize(12.5).FontWeight(540).TextColor(p.Text).SingleLine().Ellipsis("…"),
								wsDiffTitleMatch{t.ID, normP}, reduceMotion, instant, kbdFlight,
							)
							if dir != "." && dir != "" {
								ui.Text(c, dir).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
							}
						})
						if change.Binary {
							ui.Text(c, s.tr("Binary")).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).SingleLine().Shrink(0)
						} else {
							renderDiffDeltaPair(c, p, change.Added, change.Removed, 11, 560)
						}
					}).OnClick(func() {
						markPaneNavDrill(navHost, navKey, normP, row.FocusVisible())
						s.openDiff(t.ID, change.Path)
					})
				}).Grow(1).MinHeight(0).Padding(4, scrollbarGutter, 10, 8).ScrollbarInsets(4, 0, 6, 0).Gap(2)
				clearPaneNavPendingRestore(navHost, navKey)
			})
		})
	})
}

func (s *desktop) runPanel(c *ui.Context, p palette, t domain.Thread) {
	ui.Scroll(c).Grow(1).MinHeight(0).Padding(10, 12).Children(func() {
		ui.Column(c).Gap(8).FillWidth().Children(func() {
			count := 0
			for _, r := range s.snapshot.Runs {
				if r.ThreadID != t.ID {
					continue
				}
				runItem := r
				count++
				ui.Column(c.Key(runItem.ID)).Gap(6).Padding(10, 12).Radius(10).
					Background(p.SurfaceRaised).Border(1, p.BorderSubtle).Children(func() {
					name := s.tr("Agent turn")
					switch runItem.Kind {
					case "check":
						name = s.tr("Verification command")
					case "browser":
						name = s.tr("Browser check")
					case "review":
						name = s.tr("Claude review")
					}
					ui.Row(c).Gap(7).AlignItems(ui.Center).Children(func() {
						switch runItem.Kind {
						case "check":
							ui.Icon(c, kubai.Terminal()).FontSize(14).TextColor(p.IconMuted).Shrink(0)
						case "browser":
							runtimeLogo(c, "chrome", 14)
						case "review":
							runtimeLogo(c, "claude", 14)
						default:
							runtimeLogo(c, t.Runtime, 14)
						}
						ui.Text(c, name).FontSize(12.5).FontWeight(600).TextColor(p.Text).Grow(1).MinWidth(0).SingleLine()
						ui.Text(c, runItem.CreatedAt.Local().Format("15:04")).Font(p.CodeFont).FontFeatures("tnum").
							FontSize(11).TextColor(p.TextSubtle).Shrink(0)
					})
					ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
						display.Tag(c, s.state(runItem.State), display.TagProps{
							Color: s.stateTagColor(runItem.State),
							Size:  ltheme.Small,
							Round: true,
						})
						if runItem.ArtifactID != "" {
							ui.Text(c, runItem.ArtifactID[:min(12, len(runItem.ArtifactID))]).Font(p.CodeFont).
								FontSize(10.5).TextColor(p.TextSubtle).Padding(2, 6).Radius(5).Background(p.Surface).Selectable()
						}
					})
					if runItem.Detail != "" {
						ui.Text(c, runItem.Detail).FontSize(12).LineHeight(1.45).Selectable().TextColor(p.TextMuted)
					}
					if runItem.State == domain.Queued {
						lobeBtn(c, p, "withdraw-"+runItem.ID, s.tr("Withdraw"), btnOpts{
							Variant: action.Text,
							Size:    ltheme.Small,
							Danger:  true,
						}).AlignSelf(ui.Start).OnClick(func() { s.changeRun("run.cancel", runItem.ID) })
					}
				})
			}
			if count == 0 {
				s.wsEmptyState(c, p, "runs-empty", kubai.Activity(), s.tr("No runs yet."), "", "", nil)
			}
		})
	})
}

func (s *desktop) checkBar(c *ui.Context, p palette, t domain.Thread) {
	pv := s.panel(t.ID)
	ui.Column(c.Key("checks-"+t.ID)).Gap(10).Grow(1).MinHeight(0).Padding(10, 14).Children(func() {
		if t.TaskID != "" {
			feedback.Alert(c, s.tr("This task runs its saved verification command automatically."), feedback.AlertProps{
				Type:    feedback.Info,
				Variant: feedback.Soft,
			})
		} else {
			ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
				ui.Column(c).Grow(1).MinWidth(0).Children(func() {
					glassFieldInput(c.Key("check-input"), p, &pv.check, field.InputProps{
						Placeholder: "go test ./...",
						Prefix:      kubai.Terminal(),
						Variant:     field.InputOutlined,
						Size:        ltheme.Middle,
					}).Label(s.tr("Verification command")).Font(p.CodeFont)
				})
				lobeBtn(c, p, "run-check", s.tr("Run check"), btnOpts{
					Variant:  action.Primary,
					Size:     ltheme.Middle,
					Icon:     kubai.Play(),
					Disabled: len(pv.check) > app.MaxInput || strings.TrimSpace(pv.check) == "" || !s.connected,
				}).OnClick(func() {
					command := pv.check
					s.call("run.check", app.TextParams{ThreadID: t.ID, Text: command}, nil, func(err error) {
						if err == nil && pv.check == command {
							pv.check = ""
						}
					})
				})
			})
		}

		// Recent verification checks in this session
		ui.Scroll(c.Key("recent-checks")).Grow(1).MinHeight(0).FillWidth().Padding(0, scrollbarCompactGutter, 0, 0).ScrollbarInsets(2, 0, 2, 0).Children(func() {
			ui.Column(c).Gap(6).FillWidth().Children(func() {
				shown := 0
				for _, r := range s.snapshot.Runs {
					if r.ThreadID != t.ID || r.Kind != "check" {
						continue
					}
					shown++
					ui.Row(c.Key("chk-"+r.ID)).Padding(7, 10).Gap(8).Radius(8).AlignItems(ui.Center).
						Background(p.SurfaceRaised).Border(1, p.BorderSubtle).Children(func() {
						display.Tag(c, s.state(r.State), display.TagProps{
							Color: s.stateTagColor(r.State),
							Size:  ltheme.Small,
							Round: true,
						})
						cmdText := r.Input
						if cmdText == "" {
							cmdText = r.Detail
						}
						ui.Text(c, cmdText).Font(p.CodeFont).FontSize(12).TextColor(p.Text).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
						ui.Text(c, r.CreatedAt.Local().Format("15:04")).Font(p.CodeFont).FontFeatures("tnum").FontSize(11).TextColor(p.TextSubtle).Shrink(0)
					})
				}
				if shown == 0 {
					ui.Text(c, s.tr("Run a verification command to record exit code, output, and code snapshot.")).
						FontSize(12).TextColor(p.TextSubtle)
				}
			})
		})
	})
}
