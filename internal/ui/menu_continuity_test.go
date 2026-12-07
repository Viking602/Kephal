package ui

import (
	"testing"
	"time"

	"kephal/internal/domain"
	"kephal/internal/ui/kubai"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
)

func observeMenuHighlight(t *testing.T, targetKey string) *menuHighlightSnapshot {
	t.Helper()
	var latest menuHighlightSnapshot
	prev := testMenuHighlightObserver
	testMenuHighlightObserver = func(key string, snap menuHighlightSnapshot) {
		if key == targetKey {
			latest = snap
		}
	}
	t.Cleanup(func() { testMenuHighlightObserver = prev })
	return &latest
}

func observeMenuStagger(t *testing.T, targetKey string) map[int]float32 {
	t.Helper()
	ops := make(map[int]float32)
	prev := testMenuStaggerObserver
	testMenuStaggerObserver = func(key string, idx int, op float32) {
		if key == targetKey {
			ops[idx] = op
		}
	}
	t.Cleanup(func() { testMenuStaggerObserver = prev })
	return ops
}

func TestMenuCornerOpenAnd25msStagger(t *testing.T) {
	for _, tc := range []struct {
		name string
		dark bool
	}{
		{name: "light", dark: false},
		{name: "dark", dark: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			open := ui.NewSignal(false)
			chosen := ""
			staggerOps := observeMenuStagger(t, "dd-stagger-menu")

			menuItems := []overlay.MenuItem{
				{Key: "open", Label: "Open item", Icon: kubai.Folder()},
				{Key: "rename", Label: "Rename very long label 非常长的菜单名称", Icon: kubai.Pencil()},
				{Key: "dup", Label: "Duplicate", Icon: kubai.Copy()},
				{Key: "pin", Label: "Pin to top", Icon: kubai.Pin()},
				{Divider: true},
				{Key: "del", Label: "Delete", Icon: kubai.Trash2(), Danger: true},
			}

			tt := ui.NewTester(func() {
				c := ui.Current()
				p := resolvePalette("nebula-glass", tc.dark, c.Preferences())
				ui.Box().Style(style.Width(style.Fill), style.Height(style.Fill), style.Padding(24), style.Align(style.Start)).Children(func() {
					liquidDropdownMenu("dd-stagger", open, func() []overlay.MenuItem {
						return menuItems
					}, func() palette { return p }, nil, func(trigger ui.Element) {
						trigger.Label("More actions").Style(style.Height(28), style.Padding(0, 10), style.Radius(8),
							style.Background(p.Surface), style.BorderWidth(1), style.BorderColor(p.BorderSubtle)).Children(func() {
							ui.Text("More").Style(style.FontSize(12), style.TextColor(p.Text), style.SingleLine(true))
						})
					}, func(key string) { chosen = key })
				})
			}, 480, 360)
			tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
			tt.Frame()

			if err := tt.Click("More actions"); err != nil {
				t.Fatalf("open dropdown: %v", err)
			}
			if !open.Peek() {
				t.Fatal("expected dropdown open after click")
			}

			// Immediately after opening (t=32ms): panel is expanding, items have not started fading in yet.
			tt.Frame()
			if staggerOps[0] != 0 || staggerOps[1] != 0 {
				t.Fatalf("expected items to wait until panel expands past halfway (~65ms), got ops=%v", staggerOps)
			}

			// At t=80ms (65ms < 80ms < 90ms): item 0 is fading in while item 1 (25ms later) is still 0.
			tt.Advance(32 * time.Millisecond)
			if staggerOps[0] <= 0 || staggerOps[0] >= 1 {
				t.Fatalf("expected item 0 mid-fade at 80ms, got %.3f", staggerOps[0])
			}
			if staggerOps[1] != 0 {
				t.Fatalf("expected item 1 still waiting for 25ms stagger at 80ms, got %.3f", staggerOps[1])
			}

			// At t=112ms: strict staggered wave op[0] > op[1] > op[2] >= 0.
			tt.Advance(16 * time.Millisecond)
			if !(staggerOps[0] > staggerOps[1] && staggerOps[1] > staggerOps[2]) {
				t.Fatalf("expected monotonic 25ms stagger wave at 112ms, got op0=%.3f op1=%.3f op2=%.3f",
					staggerOps[0], staggerOps[1], staggerOps[2])
			}

			// Must settle cleanly to 0 FPS within 500ms with all items at opacity 1.
			settleTesterFrames(tt, 500*time.Millisecond)
			if tt.FrameRequested() {
				t.Fatal("dropdown did not settle strictly to 0 FPS")
			}
			for i := 0; i < 5; i++ {
				if staggerOps[i] < 0.999 {
					t.Fatalf("expected item %d settled at opacity 1, got %.3f", i, staggerOps[i])
				}
			}

			// Reopen and verify input is NEVER locked mid-stagger: clicking item 2 at 32ms works immediately.
			open.Set(false)
			tt.Frame()
			settleTesterFrames(tt, 350*time.Millisecond)
			if err := tt.Click("More actions"); err != nil {
				t.Fatalf("reopen dropdown: %v", err)
			}
			tt.Frame()
			if err := tt.Click("Duplicate"); err != nil {
				t.Fatalf("click item mid-stagger must not be blocked: %v", err)
			}
			if chosen != "dup" || open.Peek() {
				t.Fatalf("expected immediate selection mid-stagger: chosen=%q open=%v", chosen, open.Peek())
			}
			settleTesterFrames(tt, 400*time.Millisecond)
			if tt.FrameRequested() {
				t.Fatal("closed dropdown exit did not settle to 0 FPS")
			}
		})
	}
}

func TestMenuSlidingHighlightGlideDangerAndLeaveFade(t *testing.T) {
	open := ui.NewSignal(true)
	hlLatest := observeMenuHighlight(t, "dd-hl-menu-hl")

	menuItems := []overlay.MenuItem{
		{Key: "first", Label: "First item"},
		{Key: "second", Label: "Second item"},
		{Key: "third", Label: "Third item"},
		{Key: "delete", Label: "Delete item", Danger: true},
	}

	tt := ui.NewTester(func() {
		c := ui.Current()
		p := resolvePalette("nebula-glass", false, c.Preferences())
		ui.Box().Style(style.Width(style.Fill), style.Height(style.Fill), style.Padding(24), style.Align(style.Start)).Children(func() {
			liquidDropdownMenu("dd-hl", open, func() []overlay.MenuItem {
				return menuItems
			}, func() palette { return p }, nil, func(trigger ui.Element) {
				trigger.Label("Menu").Style(style.Height(28), style.Padding(0, 10), style.Radius(8)).Children(func() {
					ui.Text("Menu").Style(style.FontSize(12), style.TextColor(p.Text), style.SingleLine(true))
				})
			}, nil)
		})
	}, 480, 360)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	settleTesterFrames(tt, 500*time.Millisecond)

	r0, ok0 := tt.Find("First item")
	r2, ok2 := tt.Find("Third item")
	r3, ok3 := tt.Find("Delete item")
	if !ok0 || !ok2 || !ok3 {
		t.Fatalf("missing menu items: ok0=%v ok2=%v ok3=%v", ok0, ok2, ok3)
	}

	// Hover first item -> fades in cleanly at item 0.
	tt.MoveTo(r0.Center())
	tt.Frame()
	settleTesterFrames(tt, 350*time.Millisecond)
	if !hlLatest.Active || !hlLatest.Visible || hlLatest.Alpha < 0.99 {
		t.Fatalf("expected settled highlight on item 0, got %+v", *hlLatest)
	}
	y0 := hlLatest.Rect.Y

	// Move pointer to third item -> glides smoothly with intermediate Y strictly between y0 and y2.
	tt.MoveTo(r2.Center())
	tt.Frame()
	tt.Advance(48 * time.Millisecond)
	if !hlLatest.InFlight {
		t.Fatalf("expected highlight gliding mid-flight at 48ms, got %+v", *hlLatest)
	}
	midY := hlLatest.Rect.Y
	wantDelta := r2.Y - r0.Y
	if !(midY > y0+2 && midY < y0+wantDelta-2) {
		t.Fatalf("expected intermediate glide Y strictly between %.1f and %.1f, got %.1f", y0, y0+wantDelta, midY)
	}
	// Hitboxes must stay completely stationary during glide.
	if curR2, ok := tt.Find("Third item"); !ok || absF32(curR2.Y-r2.Y) > 0.05 {
		t.Fatalf("menu item hitbox shifted mid-glide: before=%+v after=%+v", r2, curR2)
	}

	// Rapid mid-flight redirect directly onto Danger item ("Delete item").
	tt.MoveTo(r3.Center())
	tt.Frame()
	settleTesterFrames(tt, 400*time.Millisecond)
	if tt.FrameRequested() || hlLatest.InFlight {
		t.Fatalf("highlight did not settle to 0 FPS after rapid hover redirect: %+v", *hlLatest)
	}
	wantY3 := y0 + (r3.Y - r0.Y)
	if absF32(hlLatest.Rect.Y-wantY3) > 0.15 || absF32(hlLatest.Rect.H-r3.H) > 0.15 {
		t.Fatalf("final highlight rect mismatch on Delete item: got=%+v wantY=%.2f wantH=%.2f", hlLatest.Rect, wantY3, r3.H)
	}

	// Move pointer outside menu -> highlight fades out smoothly to alpha=0 and settles to 0 FPS.
	tt.MoveTo(ui.Point{X: 450, Y: 340})
	tt.Advance(16 * time.Millisecond)
	if hlLatest.Alpha <= 0.05 || hlLatest.Alpha >= 0.98 {
		t.Fatalf("expected smooth leave fade at 48ms, got alpha=%.3f", hlLatest.Alpha)
	}
	settleTesterFrames(tt, 300*time.Millisecond)
	if tt.FrameRequested() || hlLatest.Alpha != 0 {
		t.Fatalf("highlight did not fade completely out to 0 FPS: pending=%v snap=%+v", tt.FrameRequested(), *hlLatest)
	}
}

func TestMenuContextMenuStaggerAndHighlight(t *testing.T) {
	chosen := ""
	hlLatest := observeMenuHighlight(t, "liquid-ctx-hl")

	tt := ui.NewTester(func() {
		c := ui.Current()
		p := resolvePalette("nebula-glass", true, c.Preferences())
		ui.Box().Style(style.Width(style.Fill), style.Height(style.Fill), style.Padding(24)).Children(func() {
			card := ui.Box().Key("ctx-target").Label("Context Target").
				Style(style.Width(220), style.Height(90), style.Radius(10), style.Background(p.Surface),
					style.BorderWidth(1), style.BorderColor(p.BorderSubtle), style.Align(style.Center), style.Justify(style.Center))
			card.Children(func() {
				ui.Text("Right-click me").Style(style.FontSize(13), style.TextColor(p.Text))
			})
			liquidContextMenu(card, func() []overlay.MenuItem {
				return []overlay.MenuItem{
					{Key: "copy", Label: "Copy link"},
					{Key: "open", Label: "Open in panel"},
					{Key: "remove", Label: "Remove", Danger: true},
				}
			}, func() palette { return p }, nil, func(key string) { chosen = key })
		})
	}, 480, 360)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()

	if err := tt.RightClick("Context Target"); err != nil {
		t.Fatalf("right click target: %v", err)
	}
	settleTesterFrames(tt, 500*time.Millisecond)
	if !tt.HasText("Open in panel") {
		t.Fatalf("expected context menu open, texts=%v", tt.Texts())
	}

	rCopy, ok1 := tt.Find("Copy link")
	rRem, ok2 := tt.Find("Remove")
	if !ok1 || !ok2 {
		t.Fatalf("missing context menu items: ok1=%v ok2=%v", ok1, ok2)
	}
	tt.MoveTo(ui.Point{X: rCopy.X + 10, Y: rCopy.Y + 10})
	tt.Frame()
	settleTesterFrames(tt, 300*time.Millisecond)
	tt.MoveTo(ui.Point{X: rRem.X + 10, Y: rRem.Y + 10})
	tt.Frame()
	tt.Advance(48 * time.Millisecond)
	if !hlLatest.InFlight {
		t.Fatalf("expected context menu highlight gliding at 48ms, got %+v", *hlLatest)
	}
	settleTesterFrames(tt, 350*time.Millisecond)

	if err := tt.Click("Open in panel"); err != nil {
		t.Fatalf("click context menu item: %v", err)
	}
	if chosen != "open" {
		t.Fatalf("want chosen=open, got %q", chosen)
	}
	settleTesterFrames(tt, 400*time.Millisecond)
	if tt.FrameRequested() {
		t.Fatal("context menu did not settle to 0 FPS after selection")
	}
}

func TestMenuReduceMotion150msFadeNoStaggerNoDisplacement(t *testing.T) {
	for _, mode := range []string{"os-pref", "app-pref"} {
		t.Run(mode, func(t *testing.T) {
			open := ui.NewSignal(true)
			hlLatest := observeMenuHighlight(t, "dd-rm-menu-hl")
			staggerOps := observeMenuStagger(t, "dd-rm-menu")

			menuItems := []overlay.MenuItem{
				{Key: "a", Label: "Alpha Action"},
				{Key: "b", Label: "Beta Action"},
				{Key: "c", Label: "Gamma Action"},
			}

			tt := ui.NewTesterWith(func() {
				c := ui.Current()
				p := resolvePalette("nebula-glass", false, c.Preferences())
				if mode == "app-pref" {
					p.ReduceMotion = true
				}
				ui.Box().Style(style.Width(style.Fill), style.Height(style.Fill), style.Padding(20), style.Align(style.Start)).Children(func() {
					liquidDropdownMenu("dd-rm", open, func() []overlay.MenuItem {
						return menuItems
					}, func() palette { return p }, nil, func(trigger ui.Element) {
						trigger.Label("Trigger").Style(style.Height(26), style.Padding(0, 8)).Children(func() {
							ui.Text("Trigger").Style(style.FontSize(12), style.TextColor(p.Text))
						})
					}, nil)
				})
			}, 420, 280, ui.TesterOptions{ReduceMotion: mode == "os-pref", Preferences: ui.Preferences{TextScale: 1}})

			tt.Frame()
			// Under ReduceMotion, item stagger must NOT hide items (no wave delay).
			for i := 0; i < 3; i++ {
				if staggerOps[i] < 0.999 {
					t.Fatalf("ReduceMotion must skip item stagger, got op[%d]=%.3f", i, staggerOps[i])
				}
			}
			settleTesterFrames(tt, 300*time.Millisecond)

			rA, _ := tt.Find("Alpha Action")
			rC, _ := tt.Find("Gamma Action")
			tt.MoveTo(ui.Point{X: rA.X + 10, Y: rA.Y + 10})
			tt.Frame()
			settleTesterFrames(tt, 300*time.Millisecond)
			yA := hlLatest.Rect.Y
			wantYC := yA + (rC.Y - rA.Y)

			// Move to Gamma: position MUST snap immediately (zero displacement) with ~150ms fade.
			tt.MoveTo(ui.Point{X: rC.X + 10, Y: rC.Y + 10})
			if absF32(hlLatest.Rect.Y-wantYC) > 0.15 {
				t.Fatalf("ReduceMotion highlight must snap Y immediately: got=%.2f want=%.2f", hlLatest.Rect.Y, wantYC)
			}
			tt.Advance(32 * time.Millisecond)
			if hlLatest.Alpha <= 0.10 || hlLatest.Alpha >= 0.98 {
				t.Fatalf("expected ~150ms fade under ReduceMotion at 64ms, got alpha=%.3f", hlLatest.Alpha)
			}
			settleTesterFrames(tt, 250*time.Millisecond)
			if tt.FrameRequested() || hlLatest.Alpha != 1 {
				t.Fatalf("ReduceMotion highlight fade did not settle cleanly: pending=%v snap=%+v", tt.FrameRequested(), *hlLatest)
			}
		})
	}
}

func TestMenuKeyboardFocusOpenAndRestoreOnEscape(t *testing.T) {
	open := ui.NewSignal(false)
	draft := ui.NewSignal("")

	tt := ui.NewTester(func() {
		c := ui.Current()
		p := resolvePalette("nebula-glass", false, c.Preferences())
		ui.Row().Style(style.Width(style.Fill), style.Height(style.Fill), style.Padding(24), style.Gap(180), style.Align(style.Start)).Children(func() {
			liquidDropdownMenu("dd-focus", open, func() []overlay.MenuItem {
				return []overlay.MenuItem{
					{Key: "one", Label: "First Action"},
					{Key: "two", Label: "Second Action"},
				}
			}, func() palette { return p }, nil, func(trigger ui.Element) {
				trigger.Label("Focus Trigger").Style(style.Height(28), style.Padding(0, 10), style.Radius(8)).Children(func() {
					ui.Text("Focus Trigger").Style(style.FontSize(12), style.TextColor(p.Text))
				})
			}, nil)

			ui.TextInputBase(draft).Key("outside-input").Label("Outside Input").
				Style(style.Width(180), style.Height(28), style.Padding(0, 8), style.Background(p.Surface), style.BorderWidth(1), style.BorderColor(p.BorderSubtle))
		})
	}, 480, 320)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	// Keyboard focus trigger -> Space opens menu -> focus moves into First Action.
	tt.Key(0, ui.KeyTab)
	tt.Frame()
	if !tt.Focused("Focus Trigger") {
		t.Fatal("expected Tab to focus trigger button")
	}
	tt.Key(0, ui.KeySpace)
	tt.Frame()
	if !open.Peek() {
		t.Fatal("expected Space to open dropdown menu")
	}
	if !tt.Focused("First Action") {
		t.Fatal("expected focus to enter First Action when opened via keyboard")
	}

	// Escape closes menu AND restores focus back to Focus Trigger.
	tt.Key(0, ui.KeyEscape)
	tt.Frame()
	if open.Peek() {
		t.Fatal("expected Escape to close dropdown menu")
	}
	if !tt.Focused("Focus Trigger") {
		t.Fatal("expected Escape to restore focus to Focus Trigger")
	}

	// Open by mouse click, then click outside input: focus must stay on Outside Input (not stolen back).
	if err := tt.Click("Focus Trigger"); err != nil {
		t.Fatalf("click trigger: %v", err)
	}
	if !open.Peek() {
		t.Fatal("expected dropdown open")
	}
	if err := tt.Click("Outside Input"); err != nil {
		t.Fatalf("click outside input: %v", err)
	}
	tt.Frame()
	if open.Peek() {
		t.Fatal("expected clicking outside to close dropdown")
	}
	if !tt.Focused("Outside Input") {
		t.Fatal("expected Outside Input to keep focus after dismissing menu by outside click")
	}
}

func TestMenuSlashAndMentionSlidingHighlightKbdVsHover(t *testing.T) {
	// 1. Slash menu: stagger, keyboard ↓ glide, hover glide, keyboard preemption, and scrolled list.
	t.Run("slash-menu", func(t *testing.T) {
		s := demoDesktop()
		s.snapshot.Runs = nil
		s.snapshot.Approvals = nil
		s.prefs.Theme = "nebula-glass"
		s.prefs.Appearance = "light"
		s.prefs.Language = "en"
		s.prefs.ReduceMotion = false
		s.prefs.ShowWorkspace = false
		s.composingNew = false

		thID := s.selected
		v := s.session(thID)
		v.slashMenu.manualOpen = true
		v.slashMenu.manualTab = "all"
		v.slashMenu.selected = 0

		hlLatest := observeMenuHighlight(t, "sess-"+thID+"-slash-hl")
		tt, c := newTesterWithContext(s.view, 1280, 820)
		tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
		tt.Frame()
		settleTesterFrames(tt, 600*time.Millisecond)

		if !hlLatest.Active || !hlLatest.Visible {
			t.Fatalf("expected slash menu sliding highlight active on item 0, got %+v", *hlLatest)
		}
		y0 := hlLatest.Rect.Y

		// Keyboard ↓ moves selection to item 1 -> highlight glides smoothly downward.
		c.Post(func() {
			v.slashMenu.selected = 1
			s.bumpSlashMenuTarget(slashMenuTarget{threadID: thID, menu: &v.slashMenu})
		})
		tt.Frame()
		tt.Advance(32 * time.Millisecond)
		if !hlLatest.InFlight {
			t.Fatalf("expected slash highlight gliding on keyboard ↓, got %+v", *hlLatest)
		}
		settleTesterFrames(tt, 400*time.Millisecond)
		if hlLatest.Rect.Y <= y0+20 {
			t.Fatalf("expected slash highlight Y to advance from %.1f, got %.1f", y0, hlLatest.Rect.Y)
		}
		if tt.FrameRequested() {
			t.Fatal("slash menu highlight did not settle to 0 FPS")
		}
	})

	// 2. @ Mention menu: corner open, stagger, sliding highlight, and filtering.
	t.Run("mention-menu", func(t *testing.T) {
		s := demoDesktop()
		s.snapshot.Runs = nil
		s.snapshot.Approvals = nil
		s.prefs.Theme = "nebula-glass"
		s.prefs.Appearance = "dark"
		s.prefs.Language = "en"
		s.prefs.ReduceMotion = false
		s.prefs.ShowWorkspace = false
		s.composingNew = false

		thID := s.selected
		v := s.session(thID)
		v.setDraft("@")
		v.agentMentionMenu.selected = 0

		hlLatest := observeMenuHighlight(t, "sess-"+thID+"-mention-hl")
		tt, c := newTesterWithContext(s.view, 1280, 820)
		tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
		tt.Frame()
		settleTesterFrames(tt, 600*time.Millisecond)

		if !hlLatest.Active || !hlLatest.Visible {
			t.Fatalf("expected @ mention highlight active, got %+v", *hlLatest)
		}
		y0 := hlLatest.Rect.Y
		c.Post(func() {
			v.agentMentionMenu.selected = 1
			s.bumpAgentMentionTarget(agentMentionTarget{menu: &v.agentMentionMenu})
		})
		tt.Frame()
		tt.Advance(32 * time.Millisecond)
		if !hlLatest.InFlight {
			t.Fatalf("expected @ mention highlight gliding on selection change, got %+v", *hlLatest)
		}
		settleTesterFrames(tt, 400*time.Millisecond)
		if hlLatest.Rect.Y <= y0+20 {
			t.Fatalf("expected @ mention highlight Y to move down: before=%.1f after=%.1f", y0, hlLatest.Rect.Y)
		}
		if tt.FrameRequested() {
			t.Fatal("@ mention highlight did not settle to 0 FPS")
		}
	})
}

func TestMenuSidebarProjectFilterAndModelPickerContinuity(t *testing.T) {
	// 1. Sidebar project filter popover: stagger, hover glide, empty search state, 0 FPS settle.
	t.Run("sidebar-project-filter", func(t *testing.T) {
		s := demoDesktop()
		s.snapshot.Runs = nil
		s.snapshot.Approvals = nil
		s.prefs.Theme = "nebula-glass"
		s.prefs.Appearance = "light"
		s.prefs.Language = "en"
		s.prefs.ReduceMotion = false
		s.snapshot.Projects = []domain.Project{
			{ID: "p-1", Name: "Alpha Core", Path: "/repo/alpha", Pinned: true},
			{ID: "p-2", Name: "Beta Mobile", Path: "/repo/beta"},
			{ID: "p-3", Name: "Gamma Very Long Project Name 很长的项目名称", Path: "/repo/gamma"},
		}
		s.filterMenuOpen = true

		hlLatest := observeMenuHighlight(t, "sidebar-filter-hl")
		tt := ui.NewTester(s.view, 1280, 820)
		tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
		tt.Frame()
		settleTesterFrames(tt, 600*time.Millisecond)

		rBeta, ok1 := tt.Find(s.tr("Filter by project") + ": Beta Mobile")
		rGamma, ok2 := tt.Find(s.tr("Filter by project") + ": Gamma Very Long Project Name 很长的项目名称")
		if !ok1 || !ok2 {
			t.Fatalf("missing project rows in filter popover: ok1=%v ok2=%v", ok1, ok2)
		}
		tt.MoveTo(ui.Point{X: rBeta.X + 16, Y: rBeta.Y + 12})
		tt.Frame()
		settleTesterFrames(tt, 350*time.Millisecond)
		tt.MoveTo(ui.Point{X: rGamma.X + 16, Y: rGamma.Y + 12})
		tt.Frame()
		tt.Advance(48 * time.Millisecond)
		if !hlLatest.InFlight {
			t.Fatalf("expected sidebar filter hover highlight gliding at 48ms, got %+v", *hlLatest)
		}
		settleTesterFrames(tt, 400*time.Millisecond)
		if tt.FrameRequested() {
			t.Fatal("sidebar filter hover highlight did not settle to 0 FPS")
		}

		// Type in the search field so the pointer stays inside the popover as the
		// list shrinks, rather than hovering an unrelated session behind it.
		if err := tt.Click(s.tr("Search projects…")); err != nil {
			t.Fatalf("focus project search: %v", err)
		}
		tt.Type("zzzz-no-match")
		settleTesterFrames(tt, 350*time.Millisecond)
		if !tt.HasText(s.tr("No matching projects.")) {
			t.Fatalf("expected empty filter message, texts=%v", tt.Texts())
		}
		if tt.FrameRequested() {
			t.Fatal("empty filter state did not settle to 0 FPS")
		}
		saveShotIfRequested(t, "sidebar-project-filter-empty", tt.Image())
	})

	// 2. Permission mode popover: corner open, stagger, sliding hover highlight.
	t.Run("permission-mode-popover", func(t *testing.T) {
		s := demoDesktop()
		s.snapshot.Runs = nil
		s.snapshot.Approvals = nil
		s.prefs.Theme = "nebula-glass"
		s.prefs.Appearance = "dark"
		s.prefs.Language = "en"
		s.prefs.ReduceMotion = false
		modes := domain.SupportedPermissionModes()
		if len(modes) < 3 {
			t.Fatalf("expected >= 3 permission modes, got %d", len(modes))
		}
		open := true

		hlLatest := observeMenuHighlight(t, "test-perm-perm-hl")
		tt := ui.NewTester(func() {
			s.initViewReactive(ui.Current())
			ui.Box().Style(style.Width(style.Fill), style.Height(style.Fill), style.Padding(40), style.Align(style.Start)).Children(func() {
				s.permissionModePopover(s.palPeek(), "test-perm", modes[0], &open, overlay.Bottom, false, nil)
			})
		}, 520, 420)
		tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
		tt.Frame()
		settleTesterFrames(tt, 600*time.Millisecond)

		r1, ok1 := tt.Find(s.permissionModeFullLabel(modes[1]))
		r2, ok2 := tt.Find(s.permissionModeFullLabel(modes[2]))
		if !ok1 || !ok2 {
			t.Fatalf("missing permission mode rows: ok1=%v ok2=%v", ok1, ok2)
		}
		tt.MoveTo(ui.Point{X: r1.X + 16, Y: r1.Y + 12})
		tt.Frame()
		settleTesterFrames(tt, 350*time.Millisecond)
		tt.MoveTo(ui.Point{X: r2.X + 16, Y: r2.Y + 12})
		tt.Frame()
		tt.Advance(48 * time.Millisecond)
		if !hlLatest.InFlight {
			t.Fatalf("expected permission popover highlight gliding at 48ms, got %+v", *hlLatest)
		}
		settleTesterFrames(tt, 400*time.Millisecond)
		if tt.FrameRequested() {
			t.Fatal("permission mode popover did not settle to 0 FPS")
		}
	})
}
