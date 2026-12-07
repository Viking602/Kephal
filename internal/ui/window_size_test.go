package ui

import (
	"strings"
	"testing"
	"time"

	"kephal/internal/domain"
	agent "kephal/internal/runtime"

	"github.com/egoist/mygo/ui"
)

func TestAdaptiveDefaultWindowSize(t *testing.T) {
	// 2560x1392 work area (2K 16:9 @ 100%): should closely match the ~1858x1190 reference
	w, h := adaptiveDefaultWindowSize(2560, 1392)
	if w < 1820 || w > 1900 || h < 1170 || h > 1210 {
		t.Fatalf("2K 2560x1392 expected ~1856x1190, got %dx%d", w, h)
	}

	// 1920x1032 (1080p @ 100%): roomy desktop proportions
	w, h = adaptiveDefaultWindowSize(1920, 1032)
	if w < 1420 || w > 1600 || h < 860 || h > 920 {
		t.Fatalf("1080p 1920x1032 got unexpected %dx%d", w, h)
	}

	// 1536x824 (1080p @ 125% HiDPI): comfortable width & height within work area
	w, h = adaptiveDefaultWindowSize(1536, 824)
	if w < 1160 || w > 1400 || h < 680 || h > 760 {
		t.Fatalf("1536x824 HiDPI got unexpected %dx%d", w, h)
	}

	// 1512x944 (14" 16:10 MacBook Pro)
	w, h = adaptiveDefaultWindowSize(1512, 944)
	if w < 1200 || w > 1380 || h < 780 || h > 850 {
		t.Fatalf("1512x944 16:10 got unexpected %dx%d", w, h)
	}

	// 3440x1392 (21:9 ultrawide): must stay comfortably bounded instead of stretching full width
	w, h = adaptiveDefaultWindowSize(3440, 1392)
	if w < 1800 || w > 2100 || h < 1160 || h > 1220 {
		t.Fatalf("3440x1392 ultrawide got unexpected %dx%d", w, h)
	}

	// 1080x1872 (portrait): must never exceed work area width
	w, h = adaptiveDefaultWindowSize(1080, 1872)
	if w > 1048 || w < 850 || h < 1000 || h > 1400 {
		t.Fatalf("1080x1872 portrait got unexpected %dx%d", w, h)
	}

	// Zero work area falls back safely
	w, h = adaptiveDefaultWindowSize(0, 0)
	if w != fallbackDefaultW || h != fallbackDefaultH {
		t.Fatalf("fallback size mismatch: got %dx%d", w, h)
	}
}

func TestResolveInitialWindowSizeAndUserCustomization(t *testing.T) {
	// 1. First launch (WindowCustomSize=false): adapts to current display
	p := prefs{}
	w1, h1, max1 := resolveInitialWindowSize(p, 2560, 1392)
	if max1 || w1 < 1820 || h1 < 1170 {
		t.Fatalf("first launch on 2K got %dx%d max=%v", w1, h1, max1)
	}

	// 2. Small OS frame jitter (+4px) during/after launch must NOT flip WindowCustomSize
	if changed := applyWindowResizeState(&p, w1, h1, false, w1+4, h1-4, false, false, false, true); changed || p.WindowCustomSize {
		t.Fatalf("small OS frame jitter should not mark custom size: changed=%v prefs=%+v", changed, p)
	}

	// 3. Switching to another monitor while still uncustomized continues adapting to default
	w2, h2, _ := resolveInitialWindowSize(p, 1920, 1032)
	if w2 >= w1 || h2 >= h1 {
		t.Fatalf("uncustomized window should adapt down to 1080p, got %dx%d vs 2K %dx%d", w2, h2, w1, h1)
	}

	// 4. User manually resizes window -> persisted and restored on next launch
	if changed := applyWindowResizeState(&p, w1, h1, false, 1520, 960, false, false, false, true); !changed || !p.WindowCustomSize {
		t.Fatalf("expected user resize to persist: changed=%v prefs=%+v", changed, p)
	}
	rw, rh, rmax := resolveInitialWindowSize(p, 2560, 1392)
	if rw != 1520 || rh != 960 || rmax {
		t.Fatalf("expected restored custom size 1520x960, got %dx%d max=%v", rw, rh, rmax)
	}

	// 5. Saved custom size is clamped safely if later launched on a smaller display
	cw, ch, _ := resolveInitialWindowSize(p, 1366, 728)
	if cw != 1366 || ch != 728 {
		t.Fatalf("expected saved size clamped to 1366x728, got %dx%d", cw, ch)
	}

	// 6. Minimizing never overwrites saved custom size
	if changed := applyWindowResizeState(&p, 1520, 960, false, 0, 0, false, true, false, true); changed {
		t.Fatal("minimized state must not overwrite prefs")
	}
	if p.WindowWidth != 1520 || p.WindowHeight != 960 {
		t.Fatalf("minimized state corrupted saved size: %+v", p)
	}

	// 7. Maximizing marks WindowMaximized while preserving normal restore size
	if changed := applyWindowResizeState(&p, 1520, 960, false, 2560, 1392, true, false, false, true); !changed || !p.WindowMaximized {
		t.Fatalf("expected maximize to persist: changed=%v prefs=%+v", changed, p)
	}
	if p.WindowWidth != 1520 || p.WindowHeight != 960 {
		t.Fatalf("maximizing should preserve restore dimensions 1520x960, got %dx%d", p.WindowWidth, p.WindowHeight)
	}
	rw, rh, rmax = resolveInitialWindowSize(p, 2560, 1392)
	if rw != 1520 || rh != 960 || !rmax {
		t.Fatalf("expected maximized restore with 1520x960 normal bounds, got %dx%d max=%v", rw, rh, rmax)
	}
}

func TestAtelierLayoutMinimumBudgets(t *testing.T) {
	// 1. At windowMinW (740), 48px rail + 30px chrome leaves 662px >= minConversationPaneWidth.
	if float32(windowMinW)-atelierRailWidth-atelierBodyChromeWidth < minConversationPaneWidth {
		t.Fatalf("windowMinW=%d leaves %.0fpx < minConversationPaneWidth=%.0fpx",
			windowMinW, float32(windowMinW)-atelierRailWidth-atelierBodyChromeWidth, minConversationPaneWidth)
	}

	// 2. Sidebar budget folds to rail below sidebarMinWidth + chrome + minConversationPaneWidth (902px),
	//    and caps maxSideW so main stage always retains >= minConversationPaneWidth.
	expandedFloor := sidebarMinWidth + atelierBodyChromeWidth + minConversationPaneWidth
	if maxW, canDock := atelierSidebarBudget(float32(windowMinW)); canDock || maxW != atelierRailWidth {
		t.Fatalf("winW=%d expected auto-rail, got canDock=%v maxW=%.1f", windowMinW, canDock, maxW)
	}
	if maxW, canDock := atelierSidebarBudget(expandedFloor - 1); canDock || maxW != atelierRailWidth {
		t.Fatalf("winW=%.0f expected auto-rail, got canDock=%v maxW=%.1f", expandedFloor-1, canDock, maxW)
	}
	for _, winW := range []float32{expandedFloor, expandedFloor + 20, 960, 1040, 1280, 1600} {
		maxW, canDock := atelierSidebarBudget(winW)
		if !canDock {
			t.Fatalf("winW=%.0f expected canDock=true", winW)
		}
		if rem := winW - maxW - atelierBodyChromeWidth; rem < minConversationPaneWidth-0.5 {
			t.Fatalf("winW=%.0f maxSideW=%.1f leaves only %.1fpx < %.0fpx", winW, maxW, rem, minConversationPaneWidth)
		}
	}

	// 3. Workspace split bounds keep Conversation >= minConversationPaneWidth and Workspace >= minWorkspacePaneWidth,
	//    and on wide/2K/ultrawide stages allow dragging all the way to those pixel floors (no stale 42%/86% snap-back).
	if canDock, _, _ := atelierWorkspaceSplitBounds(900); canDock {
		t.Fatal("stageW=900 should use floating workspace overlay instead of crushing conversation")
	}
	for _, stageW := range []float32{950, 1000, 1200, 1500, 2000, 2482, 3360} {
		canDock, minPct, maxPct := atelierWorkspaceSplitBounds(stageW)
		if !canDock {
			t.Fatalf("stageW=%.0f expected docked workspace split", stageW)
		}
		usable := stageW - atelierStageGapWidth
		if leftW := usable * minPct / 100; leftW < minConversationPaneWidth-0.5 {
			t.Fatalf("stageW=%.0f minPct=%.2f gives leftW=%.1f < %.0f", stageW, minPct, leftW, minConversationPaneWidth)
		}
		if rightW := usable * (100 - maxPct) / 100; rightW < minWorkspacePaneWidth-0.5 {
			t.Fatalf("stageW=%.0f maxPct=%.2f gives rightW=%.1f < %.0f", stageW, maxPct, rightW, minWorkspacePaneWidth)
		}
		// Wide stage must allow shrinking Conversation down to minConversationPaneWidth (not blocked at 42%).
		if stageW >= 2000 {
			if leftW := usable * minPct / 100; leftW > minConversationPaneWidth+1.5 {
				t.Fatalf("stageW=%.0f minPct=%.2f artificially blocks Conversation at %.1fpx instead of %.0fpx", stageW, minPct, leftW, minConversationPaneWidth)
			}
			if rightW := usable * (100 - maxPct) / 100; rightW > minWorkspacePaneWidth+1.5 {
				t.Fatalf("stageW=%.0f maxPct=%.2f artificially blocks Workspace at %.1fpx instead of %.0fpx", stageW, maxPct, rightW, minWorkspacePaneWidth)
			}
		}
	}

	// 4. Subagent panel docks right only when stage keeps Conversation >= minConversationPaneWidth.
	if dock, _ := atelierSubagentDockWidth(940, false); dock {
		t.Fatal("stageW=940 should fall back to bottom subagent drawer")
	}
	if dock, w := atelierSubagentDockWidth(1040, false); !dock || w < minSubagentPaneWidth || 1040-w-atelierStageGapWidth < minConversationPaneWidth-0.5 {
		t.Fatalf("stageW=1040 unexpected subagent dock=%v w=%.1f", dock, w)
	}
	if dock, _ := atelierSubagentDockWidth(1160, true); dock {
		t.Fatal("stageW=1160 with docked workspace should move subagent to bottom drawer")
	}
}

func TestMinimumResizePreservesComposerLayout(t *testing.T) {
	setup := func(lang, modelID string) *desktop {
		s := demoDesktop()
		s.prefs.Theme = "spring-missive"
		s.prefs.Appearance = "light"
		s.prefs.Language = lang
		s.prefs.Sidebar = sidebarMaxWidth // worst-case wide saved sidebar
		s.prefs.SidebarHidden = false
		s.prefs.ShowWorkspace = false
		s.prefs.ShowChecks = false
		s.prefs.Main = 42 // worst-case narrow saved split
		s.snapshot.Approvals = nil
		s.snapshot.Runs = nil
		s.probes["agy"] = agent.Info{
			Name:      "AGY",
			Available: true,
			Version:   "1.5.13",
			Models: []domain.ModelInfo{
				{ID: "gemini-4-neon", Name: "Gemini 4 Neon", IsDefault: true, DefaultEffort: domain.EffortHigh, Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortXHigh}},
				{ID: "claude-sonnet-4-6", Name: "Claude Sonnet 4.6", DefaultEffort: domain.EffortHigh, Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortXHigh}},
			},
		}
		// Configure thread with the exact long model + high effort + context usage from screenshot.
		for i := range s.snapshot.Threads {
			if s.snapshot.Threads[i].ID == s.selected {
				s.snapshot.Threads[i].Runtime = "agy"
				s.snapshot.Threads[i].Model = modelID
				s.snapshot.Threads[i].Effort = domain.EffortXHigh
				s.snapshot.Threads[i].PermissionMode = domain.ModeFullAccess
				s.snapshot.Threads[i].ServiceTier = domain.TierStandard
			}
		}
		v := s.session(s.selected)
		v.history = append(v.history, domain.Entry{
			Seq:   99,
			ID:    "e-ctx-min-test",
			RunID: "r-ctx-min",
			Kind:  "usage",
			Text:  `{"input_tokens":120000,"cache_read_tokens":340000,"output_tokens":3200,"total_tokens":34000000,"cache_known":true,"context_tokens":460000,"context_window":1000000,"tok_per_sec":18.4,"duration_ms":37800}`,
		})
		return s
	}

	assertComposerUncrushed := func(t *testing.T, label string, tt *ui.Tester, wantModel, wantPerm, wantEffort string, wideModelW float32) {
		t.Helper()
		permBtn, okPerm := tt.AccessByRole(ui.RoleButton, wantPerm)
		if !okPerm {
			t.Fatalf("%s: missing permission button %q", label, wantPerm)
		}
		ctxBtn, okCtx := tt.AccessByRole(ui.RoleButton, "上下文窗口")
		if !okCtx {
			ctxBtn, okCtx = tt.AccessByRole(ui.RoleButton, "Context window")
		}
		if !okCtx {
			t.Fatalf("%s: missing context window pill", label)
		}
		modelBtn, okModel := tt.AccessByRole(ui.RoleButton, wantModel+" "+wantEffort)
		if !okModel {
			t.Fatalf("%s: missing model capsule %q", label, wantModel+" "+wantEffort)
		}
		sendBtn, okSend := tt.AccessByRole(ui.RoleButton, "发送")
		if !okSend {
			sendBtn, okSend = tt.AccessByRole(ui.RoleButton, "Send")
		}
		if !okSend {
			t.Fatalf("%s: missing send button", label)
		}
		// 1. Model capsule must retain full natural width (within 2px of wide viewport) -> zero "Gemini 4 N..." truncation!
		if wideModelW > 0 && modelBtn.Bounds.W < wideModelW-2.0 {
			t.Fatalf("%s: model capsule shrunk from %.1fpx to %.1fpx (truncating %q)", label, wideModelW, modelBtn.Bounds.W, wantModel)
		}
		// 2. Left controls and right controls must not collide or crowd; send button must stay strictly inside viewport.
		leftRightEdge := permBtn.Bounds.X + permBtn.Bounds.W
		if gap := ctxBtn.Bounds.X - leftRightEdge; gap < 8 {
			t.Fatalf("%s: toolbar spacer collapsed (gap=%.1fpx between perm right=%.1f and ctx left=%.1f)", label, gap, leftRightEdge, ctxBtn.Bounds.X)
		}
		if modelBtn.Bounds.X < ctxBtn.Bounds.X+ctxBtn.Bounds.W+2 {
			t.Fatalf("%s: context pill overlaps model capsule (ctx right=%.1f, model left=%.1f)", label, ctxBtn.Bounds.X+ctxBtn.Bounds.W, modelBtn.Bounds.X)
		}
		if sendBtn.Bounds.X < modelBtn.Bounds.X+modelBtn.Bounds.W+2 {
			t.Fatalf("%s: model capsule overlaps send button (model right=%.1f, send left=%.1f)", label, modelBtn.Bounds.X+modelBtn.Bounds.W, sendBtn.Bounds.X)
		}
		// 3. Full untruncated model text must be rendered (never ellipsized like "Gemini 4 N…").
		if !tt.HasText(wantModel) {
			t.Fatalf("%s: expected full model text %q in rendered texts", label, wantModel)
		}
		for _, txt := range tt.Texts() {
			if strings.HasPrefix(txt, wantModel[:min(6, len(wantModel))]) && (strings.Contains(txt, "…") || strings.Contains(txt, "...")) {
				t.Fatalf("%s: model text ellipsized: %q", label, txt)
			}
		}
	}

	// Measure wide reference model capsule width for Gemini 4 Neon (ZH) and Claude Sonnet 4.6 (EN).
	sWideZH := setup("zh-Hans", "gemini-4-neon")
	ttWideZH := ui.NewTester(sWideZH.view, 1440, 900)
	ttWideZH.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	ttWideZH.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	ttWideZH.Frame()
	wideModelZH, ok := ttWideZH.AccessByRole(ui.RoleButton, "Gemini 4 Neon 极高")
	if !ok {
		t.Fatal("wide ZH reference missing Gemini 4 Neon 极高 capsule")
	}

	cases := []struct {
		name      string
		w, h      int
		showWS    bool
		showSub   bool
		showTerm  bool
		dragWS    bool
		dragSide  bool
		openSBDrw bool
	}{
		{name: "min-window-740x560", w: windowMinW, h: windowMinH},
		{name: "min-window-740-sb-drawer", w: windowMinW, h: windowMinH, openSBDrw: true},
		{name: "min-window-740-ws-overlay", w: windowMinW, h: windowMinH, showWS: true},
		{name: "boundary-880-auto-rail", w: 880, h: 760},
		{name: "boundary-898-expanded-sidebar", w: 898, h: 760},
		{name: "boundary-940-drag-sidebar-max", w: 940, h: 760, dragSide: true},
		{name: "desktop-1160-dock-3-columns", w: 1160, h: 640, showWS: true},
		{name: "desktop-1280-drag-ws-left-max", w: 1280, h: 820, showWS: true, dragWS: true},
		{name: "desktop-1024-subagent-fallback", w: 1024, h: 760, showSub: true},
		{name: "desktop-1280-terminal-min-top", w: 1280, h: windowMinH, showTerm: true},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			s := setup("zh-Hans", "gemini-4-neon")
			s.prefs.ShowWorkspace = tc.showWS
			s.subagentPanelOpen = tc.showSub
			s.prefs.ShowChecks = tc.showTerm
			s.prefs.TerminalSplit = 18 // extreme low saved terminal split
			tt, viewContext := newUITesterWithContext(s.view, float32(tc.w), float32(tc.h))
			tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
			tt.Frame()

			if tc.openSBDrw {
				if err := tt.Click("展开侧边栏"); err != nil {
					t.Fatalf("click expand sidebar in rail mode: %v", err)
				}
				tt.Frame()
				if !s.narrowSidebarDrawerOpen {
					t.Fatal("expected narrowSidebarDrawerOpen=true when clicking rail expand at 700px")
				}
			}
			if tc.dragSide {
				if div, okDiv := tt.AccessByRole(ui.RoleSplitter, s.tr("Resize sidebar")); okDiv {
					cx := div.Bounds.X + div.Bounds.W/2
					cy := div.Bounds.Y + div.Bounds.H/2
					tt.Press(ui.Point{X: cx, Y: cy}, 0)
					tt.MoveTo(ui.Point{X: cx + 260, Y: cy})
					tt.Release(ui.Point{X: cx + 260, Y: cy})
					tt.Frame()
				} else {
					t.Fatal("expected sidebar splitter for dragSide test")
				}
			}
			if tc.dragWS {
				// Use default sidebar width so 1280px docks Workspace side by side,
				// then hover & drag the Workspace gutter hard leftward to verify:
				// 1) it renders a short centered pill (never a full-height vertical bar), and
				// 2) dragging left stops cleanly at minConversationPaneWidth.
				viewContext.Post(func() { s.setSidebarWidth(sidebarDefaultWidth) })
				tt.Frame()
				wsDiv, foundDiv := tt.AccessByRole(ui.RoleSplitter, s.tr("Resize workspace"))
				if !foundDiv {
					t.Fatal("expected docked workspace resize gutter splitter")
				}
				cx := wsDiv.Bounds.X + wsDiv.Bounds.W/2
				cy := wsDiv.Bounds.Y + wsDiv.Bounds.H/2
				tt.MoveTo(ui.Point{X: cx, Y: cy})
				tt.Frame()
				// Verify no full-height vertical bar: top of gutter stays pure backdrop, while center shows hover pill.
				imgHover := tt.Image()
				topPx := imgHover.RGBAAt(int(cx), int(wsDiv.Bounds.Y+18))
				midPx := imgHover.RGBAAt(int(cx), int(cy))
				if topPx == midPx {
					t.Fatalf("expected centered hover pill in workspace gutter (top=%+v mid=%+v)", topPx, midPx)
				}
				botPx := imgHover.RGBAAt(int(cx), int(wsDiv.Bounds.Y+wsDiv.Bounds.H-18))
				if absInt(int(topPx.R)-int(botPx.R)) > 12 || absInt(int(topPx.G)-int(botPx.G)) > 12 || absInt(int(topPx.B)-int(botPx.B)) > 12 {
					t.Fatalf("expected clean top/bottom workspace gutter without full-height bar (top=%+v bot=%+v)", topPx, botPx)
				}
				tt.Press(ui.Point{X: cx, Y: cy}, 0)
				tt.MoveTo(ui.Point{X: cx - 380, Y: cy})
				tt.Release(ui.Point{X: cx - 380, Y: cy})
				tt.Frame()
				tt.Advance(50 * time.Millisecond)
				if s.prefs.SidebarHidden {
					t.Fatal("dragging workspace splitter must not collapse sidebar")
				}
			}

			if !tc.openSBDrw && !(tc.showWS && tc.w < 960) {
				assertComposerUncrushed(t, tc.name, tt, "Gemini 4 Neon", "完全访问", "极高", wideModelZH.Bounds.W)
			}
			// Even at min vertical height with terminal split forced to 18%, send button must stay inside window.
			if tc.showTerm {
				sendBtn, okSend := tt.AccessByRole(ui.RoleButton, "发送")
				if !okSend || sendBtn.Bounds.Y+sendBtn.Bounds.H > float32(tc.h) {
					t.Fatalf("%s: send button clipped vertically: ok=%v bounds=%+v h=%d", tc.name, okSend, sendBtn.Bounds, tc.h)
				}
			}
		})
	}

	// Verify English UI with longer labels ("Standard" + "Full access" + "Gemini 4 Neon" + "Effort high") at windowMinW!
	t.Run("min-window-740-en", func(t *testing.T) {
		sWideEN := setup("en", "gemini-4-neon")
		for i := range sWideEN.snapshot.Threads {
			if sWideEN.snapshot.Threads[i].ID == sWideEN.selected {
				sWideEN.snapshot.Threads[i].Effort = domain.EffortHigh
			}
		}
		wantEffEN := sWideEN.effortLabel(domain.EffortHigh)
		ttWide := ui.NewTester(sWideEN.view, 1440, 900)
		ttWide.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
		ttWide.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		ttWide.Frame()
		wideModelEN, ok := ttWide.AccessByRole(ui.RoleButton, "Gemini 4 Neon "+wantEffEN)
		if !ok {
			t.Fatalf("wide EN reference missing %q capsule", "Gemini 4 Neon "+wantEffEN)
		}

		sMinEN := setup("en", "gemini-4-neon")
		for i := range sMinEN.snapshot.Threads {
			if sMinEN.snapshot.Threads[i].ID == sMinEN.selected {
				sMinEN.snapshot.Threads[i].Effort = domain.EffortHigh
			}
		}
		ttMin := ui.NewTester(sMinEN.view, windowMinW, windowMinH)
		ttMin.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
		ttMin.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		ttMin.Frame()
		assertComposerUncrushed(t, "min-window-740-en", ttMin, "Gemini 4 Neon", "Full access", wantEffEN, wideModelEN.Bounds.W)
	})
}

func TestSplitterClickKeepsWallpaperPanelsStable(t *testing.T) {
	for _, label := range []string{"Resize workspace", "Resize sidebar"} {
		t.Run(label, func(t *testing.T) {
			s := demoDesktop()
			s.page = wsPageLauncher
			s.prefs.Appearance = "light"
			s.prefs.Wallpaper = wallpaperPresetRef("celestial-bloom")
			s.prefs.setWallpaperBlur(0)
			s.prefs.ShowChecks = false
			s.snapshot.Approvals = nil
			s.snapshot.Runs = nil
			tt := ui.NewTester(s.view, 1600, 900)
			settleFrames(t, tt, 600*time.Millisecond)

			div, ok := tt.AccessByRole(ui.RoleSplitter, s.tr(label))
			if !ok {
				t.Fatal("splitter missing")
			}
			x, y := div.Bounds.X+div.Bounds.W/2, div.Bounds.Y+div.Bounds.H/2
			tt.MoveTo(ui.Point{X: x, Y: y})
			before := tt.Image()
			main, sidebar := s.prefs.Main, s.prefs.Sidebar
			assertStable := func(phase string) {
				t.Helper()
				if diff := avgRegionRGBDiff(before, tt.Image(), int(x)+28, 100, int(x)+260, 780, 4); diff > 0.5 {
					t.Errorf("%s changed panel appearance by %.2f RGB", phase, diff)
				}
				if s.wsDragActive || s.sidebarDragActive || main != s.prefs.Main || sidebar != s.prefs.Sidebar {
					t.Errorf("%s entered resize mode or changed split widths", phase)
				}
			}

			tt.Press(ui.Point{X: x, Y: y}, 0)
			tt.Advance(16 * time.Millisecond)
			assertStable("press")
			tt.MoveTo(ui.Point{X: x, Y: y + 8})
			tt.Advance(16 * time.Millisecond)
			assertStable("vertical motion")
			tt.Release(ui.Point{X: x, Y: y + 8})
			tt.Advance(16 * time.Millisecond)
			assertStable("release")
		})
	}
}

func TestWideScreenCollapsedSidebarWorkspaceSplitDrag(t *testing.T) {
	s := demoDesktop()
	s.prefs.Theme = "spring-missive"
	s.prefs.Appearance = "light"
	s.prefs.Language = "zh-Hans"
	s.prefs.Sidebar = sidebarDefaultWidth
	s.prefs.SidebarHidden = true // Left sidebar collapsed to 48px rail (exact user scenario)
	s.prefs.ShowWorkspace = true
	s.prefs.ShowChecks = false
	s.prefs.Main = 42
	s.snapshot.Approvals = nil
	s.snapshot.Runs = nil

	// 2560x1380 logical DIPs (matches 5K/2x Retina display where 652px is ~26.4%, well below legacy 42%).
	tt := ui.NewTester(s.view, 2560, 1380)
	tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	wsDiv, ok := tt.AccessByRole(ui.RoleSplitter, s.tr("Resize workspace"))
	if !ok {
		t.Fatal("expected docked workspace resize splitter on 2560px display")
	}
	startX := wsDiv.Bounds.X

	// 1. Drag workspace splitter far leftward to minConversationPaneWidth (~652px) and release:
	//    it MUST stay pinned at the drop position instead of snapping back to 42% (~1038px)!
	cx := wsDiv.Bounds.X + wsDiv.Bounds.W/2
	cy := wsDiv.Bounds.Y + wsDiv.Bounds.H/2
	tt.Press(ui.Point{X: cx, Y: cy}, 0)
	tt.MoveTo(ui.Point{X: cx - 460, Y: cy})
	tt.Frame()
	wsMidDrag, _ := tt.AccessByRole(ui.RoleSplitter, s.tr("Resize workspace"))
	tt.Release(ui.Point{X: cx - 460, Y: cy})
	tt.Frame()
	tt.Advance(100 * time.Millisecond)

	wsAfterLeft, ok := tt.AccessByRole(ui.RoleSplitter, s.tr("Resize workspace"))
	if !ok {
		t.Fatal("workspace splitter missing after leftward drag")
	}
	// Expected splitter X when Conversation == minConversationPaneWidth (652):
	// 10 (left pad) + 48 (rail) + 10 (sidebar gutter) + 652 (conversation) = 720.
	wantMinX := float32(10) + atelierRailWidth + atelierStageGapWidth + minConversationPaneWidth
	if wsAfterLeft.Bounds.X < wantMinX-2 || wsAfterLeft.Bounds.X > wantMinX+2 {
		t.Fatalf("expected splitter to stay at %.1fpx after release (midDrag=%.1fpx, start=%.1fpx), got %.1fpx (prefs.Main=%.2f)",
			wantMinX, wsMidDrag.Bounds.X, startX, wsAfterLeft.Bounds.X, s.prefs.Main)
	}
	if s.prefs.Main >= 35 {
		t.Fatalf("expected prefs.Main to persist wide-screen ratio (~26.4%%), got %.2f%%", s.prefs.Main)
	}

	// 2. From that minimum position, dragging rightward MUST immediately move the splitter right and stay there.
	cx = wsAfterLeft.Bounds.X + wsAfterLeft.Bounds.W/2
	cy = wsAfterLeft.Bounds.Y + wsAfterLeft.Bounds.H/2
	tt.Press(ui.Point{X: cx, Y: cy}, 0)
	tt.MoveTo(ui.Point{X: cx + 320, Y: cy})
	tt.Release(ui.Point{X: cx + 320, Y: cy})
	tt.Frame()
	tt.Advance(100 * time.Millisecond)

	wsAfterRight, _ := tt.AccessByRole(ui.RoleSplitter, s.tr("Resize workspace"))
	if delta := wsAfterRight.Bounds.X - wsAfterLeft.Bounds.X; delta < 300 || delta > 340 {
		t.Fatalf("expected rightward drag from min floor to move ~320px, moved %.1fpx (from %.1f to %.1f)",
			delta, wsAfterLeft.Bounds.X, wsAfterRight.Bounds.X)
	}

	// 3. Dragging all the way right stops at minWorkspacePaneWidth (252px) and stays there (no snap back to 86%).
	cx = wsAfterRight.Bounds.X + wsAfterRight.Bounds.W/2
	cy = wsAfterRight.Bounds.Y + wsAfterRight.Bounds.H/2
	tt.Press(ui.Point{X: cx, Y: cy}, 0)
	tt.MoveTo(ui.Point{X: cx + 1600, Y: cy})
	tt.Release(ui.Point{X: cx + 1600, Y: cy})
	tt.Frame()
	tt.Advance(100 * time.Millisecond)

	wsAfterMaxRight, _ := tt.AccessByRole(ui.RoleSplitter, s.tr("Resize workspace"))
	// 2560 - 10 (right pad) - 252 (minWorkspace) - 10 (gutter) = 2288.
	wantMaxX := float32(2560) - 10 - minWorkspacePaneWidth - atelierStageGapWidth
	if wsAfterMaxRight.Bounds.X < wantMaxX-2 || wsAfterMaxRight.Bounds.X > wantMaxX+2 {
		t.Fatalf("expected rightward drag to stay at %.1fpx (workspace=252px), got %.1fpx (prefs.Main=%.2f)",
			wantMaxX, wsAfterMaxRight.Bounds.X, s.prefs.Main)
	}

	// 4. Dragging the collapsed left sidebar splitter rightward while Workspace is open expands smoothly.
	sbDiv, okSB := tt.AccessByRole(ui.RoleSplitter, s.tr("Resize sidebar"))
	if !okSB {
		t.Fatal("expected left sidebar splitter while collapsed on 2560px display")
	}
	scx := sbDiv.Bounds.X + sbDiv.Bounds.W/2
	scy := sbDiv.Bounds.Y + sbDiv.Bounds.H/2
	tt.Press(ui.Point{X: scx, Y: scy}, 0)
	tt.MoveTo(ui.Point{X: scx + 160, Y: scy})
	tt.Release(ui.Point{X: scx + 160, Y: scy})
	tt.Frame()
	tt.Advance(100 * time.Millisecond)
	if s.prefs.SidebarHidden {
		t.Fatal("expected dragging collapsed left sidebar splitter right to expand sidebar")
	}
}
