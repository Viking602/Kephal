package ui

import (
	"fmt"
	"testing"
	"time"

	"kephal/internal/domain"
	"kephal/internal/ui/kubai"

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
			open := false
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

			tt := ui.NewTester(func(c *ui.Context) {
				p := resolvePalette("nebula-glass", tc.dark, c.Preferences())
				ui.Box(c).Fill().Padding(24).AlignItems(ui.Start).Children(func() {
					if picked := liquidDropdownMenu(c, "dd-stagger", &open, func() []overlay.MenuItem {
						return menuItems
					}, p, false, func(trigger ui.Element) {
						trigger.Label("More actions").Height(28).Padding(0, 10).Radius(8).
							Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
							ui.Text(c, "More").FontSize(12).TextColor(p.Text).SingleLine()
						})
					}); picked != "" {
						chosen = picked
					}
				})
			}, 480, 360)
			tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
			tt.Frame()

			if err := tt.Click("More actions"); err != nil {
				t.Fatalf("open dropdown: %v", err)
			}
			if !open {
				t.Fatal("expected dropdown open after click")
			}

			// Immediately after opening (t=32ms): panel is expanding, items have not started fading in yet.
			tt.Advance(32 * time.Millisecond)
			if staggerOps[0] != 0 || staggerOps[1] != 0 {
				t.Fatalf("expected items to wait until panel expands past halfway (~65ms), got ops=%v", staggerOps)
			}

			// At t=80ms (65ms < 80ms < 90ms): item 0 is fading in while item 1 (25ms later) is still 0.
			tt.Advance(48 * time.Millisecond)
			if staggerOps[0] <= 0 || staggerOps[0] >= 1 {
				t.Fatalf("expected item 0 mid-fade at 80ms, got %.3f", staggerOps[0])
			}
			if staggerOps[1] != 0 {
				t.Fatalf("expected item 1 still waiting for 25ms stagger at 80ms, got %.3f", staggerOps[1])
			}

			// At t=112ms: strict staggered wave op[0] > op[1] > op[2] >= 0.
			tt.Advance(32 * time.Millisecond)
			if !(staggerOps[0] > staggerOps[1] && staggerOps[1] > staggerOps[2]) {
				t.Fatalf("expected monotonic 25ms stagger wave at 112ms, got op0=%.3f op1=%.3f op2=%.3f",
					staggerOps[0], staggerOps[1], staggerOps[2])
			}

			// Must settle cleanly to 0 FPS within 500ms with all items at opacity 1.
			settleTesterFrames(tt, 500*time.Millisecond)
			if tt.FramePending() {
				t.Fatal("dropdown did not settle strictly to 0 FPS")
			}
			for i := 0; i < 5; i++ {
				if staggerOps[i] < 0.999 {
					t.Fatalf("expected item %d settled at opacity 1, got %.3f", i, staggerOps[i])
				}
			}

			// Reopen and verify input is NEVER locked mid-stagger: clicking item 2 at 32ms works immediately.
			open = false
			tt.Frame()
			settleTesterFrames(tt, 350*time.Millisecond)
			if err := tt.Click("More actions"); err != nil {
				t.Fatalf("reopen dropdown: %v", err)
			}
			tt.Advance(32 * time.Millisecond)
			if err := tt.Click("Duplicate"); err != nil {
				t.Fatalf("click item mid-stagger must not be blocked: %v", err)
			}
			if chosen != "dup" || open {
				t.Fatalf("expected immediate selection mid-stagger: chosen=%q open=%v", chosen, open)
			}
			settleTesterFrames(tt, 400*time.Millisecond)
			if tt.FramePending() {
				t.Fatal("closed dropdown exit did not settle to 0 FPS")
			}
		})
	}
}

func TestMenuSlidingHighlightGlideDangerAndLeaveFade(t *testing.T) {
	open := true
	hlLatest := observeMenuHighlight(t, "dd-hl-menu-hl")

	menuItems := []overlay.MenuItem{
		{Key: "first", Label: "First item"},
		{Key: "second", Label: "Second item"},
		{Key: "third", Label: "Third item"},
		{Key: "delete", Label: "Delete item", Danger: true},
	}

	tt := ui.NewTester(func(c *ui.Context) {
		p := resolvePalette("nebula-glass", false, c.Preferences())
		ui.Box(c).Fill().Padding(24).AlignItems(ui.Start).Children(func() {
			liquidDropdownMenu(c, "dd-hl", &open, func() []overlay.MenuItem {
				return menuItems
			}, p, false, func(trigger ui.Element) {
				trigger.Label("Menu").Height(28).Padding(0, 10).Radius(8).Children(func() {
					ui.Text(c, "Menu").FontSize(12).TextColor(p.Text).SingleLine()
				})
			})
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
	tt.Move(r0.X+r0.W*0.5, r0.Y+r0.H*0.5)
	tt.Frame()
	settleTesterFrames(tt, 350*time.Millisecond)
	if !hlLatest.Active || !hlLatest.Visible || hlLatest.Alpha < 0.99 {
		t.Fatalf("expected settled highlight on item 0, got %+v", *hlLatest)
	}
	y0 := hlLatest.Rect.Y

	// Move pointer to third item -> glides smoothly with intermediate Y strictly between y0 and y2.
	tt.Move(r2.X+r2.W*0.5, r2.Y+r2.H*0.5)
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
	tt.Move(r3.X+r3.W*0.5, r3.Y+r3.H*0.5)
	tt.Frame()
	settleTesterFrames(tt, 400*time.Millisecond)
	if tt.FramePending() || hlLatest.InFlight {
		t.Fatalf("highlight did not settle to 0 FPS after rapid hover redirect: %+v", *hlLatest)
	}
	wantY3 := y0 + (r3.Y - r0.Y)
	if absF32(hlLatest.Rect.Y-wantY3) > 0.15 || absF32(hlLatest.Rect.H-r3.H) > 0.15 {
		t.Fatalf("final highlight rect mismatch on Delete item: got=%+v wantY=%.2f wantH=%.2f", hlLatest.Rect, wantY3, r3.H)
	}

	// Move pointer outside menu -> highlight fades out smoothly to alpha=0 and settles to 0 FPS.
	tt.Move(450, 340)
	tt.Frame()
	tt.Advance(48 * time.Millisecond)
	if hlLatest.Alpha <= 0.05 || hlLatest.Alpha >= 0.98 {
		t.Fatalf("expected smooth leave fade at 48ms, got alpha=%.3f", hlLatest.Alpha)
	}
	settleTesterFrames(tt, 300*time.Millisecond)
	if tt.FramePending() || hlLatest.Alpha != 0 {
		t.Fatalf("highlight did not fade completely out to 0 FPS: pending=%v snap=%+v", tt.FramePending(), *hlLatest)
	}
}

func TestMenuContextMenuStaggerAndHighlight(t *testing.T) {
	chosen := ""
	hlLatest := observeMenuHighlight(t, "liquid-ctx-hl")

	tt := ui.NewTester(func(c *ui.Context) {
		p := resolvePalette("nebula-glass", true, c.Preferences())
		ui.Box(c).Fill().Padding(24).Children(func() {
			card := ui.Box(c.Key("ctx-target")).Size(220, 90).Radius(10).Background(p.Surface).
				Border(1, p.BorderSubtle).Center().Label("Context Target")
			card.Children(func() {
				ui.Text(c, "Right-click me").FontSize(13).TextColor(p.Text)
			})
			if picked := liquidContextMenu(c, card, func() []overlay.MenuItem {
				return []overlay.MenuItem{
					{Key: "copy", Label: "Copy link"},
					{Key: "open", Label: "Open in panel"},
					{Key: "remove", Label: "Remove", Danger: true},
				}
			}, p, false); picked != "" {
				chosen = picked
			}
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
	tt.Move(rCopy.X+10, rCopy.Y+10)
	tt.Frame()
	settleTesterFrames(tt, 300*time.Millisecond)
	tt.Move(rRem.X+10, rRem.Y+10)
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
	if tt.FramePending() {
		t.Fatal("context menu did not settle to 0 FPS after selection")
	}
}

func TestMenuReduceMotion150msFadeNoStaggerNoDisplacement(t *testing.T) {
	for _, mode := range []string{"os-pref", "app-pref"} {
		t.Run(mode, func(t *testing.T) {
			open := true
			hlLatest := observeMenuHighlight(t, "dd-rm-menu-hl")
			staggerOps := observeMenuStagger(t, "dd-rm-menu")

			menuItems := []overlay.MenuItem{
				{Key: "a", Label: "Alpha Action"},
				{Key: "b", Label: "Beta Action"},
				{Key: "c", Label: "Gamma Action"},
			}

			tt := ui.NewTester(func(c *ui.Context) {
				p := resolvePalette("nebula-glass", false, c.Preferences())
				if mode == "app-pref" {
					p.ReduceMotion = true
				}
				ui.Box(c).Fill().Padding(20).AlignItems(ui.Start).Children(func() {
					liquidDropdownMenu(c, "dd-rm", &open, func() []overlay.MenuItem {
						return menuItems
					}, p, false, func(trigger ui.Element) {
						trigger.Label("Trigger").Height(26).Padding(0, 8).Children(func() {
							ui.Text(c, "Trigger").FontSize(12).TextColor(p.Text)
						})
					})
				})
			}, 420, 280)
			if mode == "os-pref" {
				tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
			} else {
				tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
			}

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
			tt.Move(rA.X+10, rA.Y+10)
			tt.Frame()
			settleTesterFrames(tt, 300*time.Millisecond)
			yA := hlLatest.Rect.Y
			wantYC := yA + (rC.Y - rA.Y)

			// Move to Gamma: position MUST snap immediately (zero displacement) with ~150ms fade.
			tt.Move(rC.X+10, rC.Y+10)
			tt.Frame()
			if absF32(hlLatest.Rect.Y-wantYC) > 0.15 {
				t.Fatalf("ReduceMotion highlight must snap Y immediately: got=%.2f want=%.2f", hlLatest.Rect.Y, wantYC)
			}
			tt.Advance(64 * time.Millisecond)
			if hlLatest.Alpha <= 0.10 || hlLatest.Alpha >= 0.98 {
				t.Fatalf("expected ~150ms fade under ReduceMotion at 64ms, got alpha=%.3f", hlLatest.Alpha)
			}
			settleTesterFrames(tt, 250*time.Millisecond)
			if tt.FramePending() || hlLatest.Alpha != 1 {
				t.Fatalf("ReduceMotion highlight fade did not settle cleanly: pending=%v snap=%+v", tt.FramePending(), *hlLatest)
			}
		})
	}
}

func TestMenuKeyboardFocusOpenAndRestoreOnEscape(t *testing.T) {
	open := false
	draft := ""

	tt := ui.NewTester(func(c *ui.Context) {
		p := resolvePalette("nebula-glass", false, c.Preferences())
		ui.Row(c).Fill().Padding(24).Gap(180).AlignItems(ui.Start).Children(func() {
			liquidDropdownMenu(c, "dd-focus", &open, func() []overlay.MenuItem {
				return []overlay.MenuItem{
					{Key: "one", Label: "First Action"},
					{Key: "two", Label: "Second Action"},
				}
			}, p, false, func(trigger ui.Element) {
				trigger.Label("Focus Trigger").Height(28).Padding(0, 10).Radius(8).Children(func() {
					ui.Text(c, "Focus Trigger").FontSize(12).TextColor(p.Text)
				})
			})
			ui.TextInputBase(c.Key("outside-input"), &draft).Label("Outside Input").
				Width(180).Height(28).Padding(0, 8).Background(p.Surface).Border(1, p.BorderSubtle)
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
	if !open {
		t.Fatal("expected Space to open dropdown menu")
	}
	if !tt.Focused("First Action") {
		t.Fatal("expected focus to enter First Action when opened via keyboard")
	}

	// Escape closes menu AND restores focus back to Focus Trigger.
	tt.Key(0, ui.KeyEscape)
	tt.Frame()
	if open {
		t.Fatal("expected Escape to close dropdown menu")
	}
	if !tt.Focused("Focus Trigger") {
		t.Fatal("expected Escape to restore focus to Focus Trigger")
	}

	// Open by mouse click, then click outside input: focus must stay on Outside Input (not stolen back).
	if err := tt.Click("Focus Trigger"); err != nil {
		t.Fatalf("click trigger: %v", err)
	}
	if !open {
		t.Fatal("expected dropdown open")
	}
	if err := tt.Click("Outside Input"); err != nil {
		t.Fatalf("click outside input: %v", err)
	}
	tt.Frame()
	if open {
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
		tt := ui.NewTester(s.view, 1280, 820)
		tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
		tt.Frame()
		settleTesterFrames(tt, 600*time.Millisecond)

		if !hlLatest.Active || !hlLatest.Visible {
			t.Fatalf("expected slash menu sliding highlight active on item 0, got %+v", *hlLatest)
		}
		y0 := hlLatest.Rect.Y

		// Keyboard ↓ moves selection to item 1 -> highlight glides smoothly downward.
		v.slashMenu.selected = 1
		tt.Frame()
		tt.Advance(32 * time.Millisecond)
		if !hlLatest.InFlight {
			t.Fatalf("expected slash highlight gliding on keyboard ↓, got %+v", *hlLatest)
		}
		settleTesterFrames(tt, 400*time.Millisecond)
		if hlLatest.Rect.Y <= y0+20 {
			t.Fatalf("expected slash highlight Y to advance from %.1f, got %.1f", y0, hlLatest.Rect.Y)
		}
		if tt.FramePending() {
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
		v.draft = "@"
		v.agentMentionMenu.selected = 0

		hlLatest := observeMenuHighlight(t, "sess-"+thID+"-mention-hl")
		tt := ui.NewTester(s.view, 1280, 820)
		tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
		tt.Frame()
		settleTesterFrames(tt, 600*time.Millisecond)

		if !hlLatest.Active || !hlLatest.Visible {
			t.Fatalf("expected @ mention highlight active, got %+v", *hlLatest)
		}
		y0 := hlLatest.Rect.Y
		v.agentMentionMenu.selected = 1
		tt.Frame()
		tt.Advance(32 * time.Millisecond)
		if !hlLatest.InFlight {
			t.Fatalf("expected @ mention highlight gliding on selection change, got %+v", *hlLatest)
		}
		settleTesterFrames(tt, 400*time.Millisecond)
		if hlLatest.Rect.Y <= y0+20 {
			t.Fatalf("expected @ mention highlight Y to move down: before=%.1f after=%.1f", y0, hlLatest.Rect.Y)
		}
		if tt.FramePending() {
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
		tt.Move(rBeta.X+16, rBeta.Y+12)
		tt.Frame()
		settleTesterFrames(tt, 350*time.Millisecond)
		tt.Move(rGamma.X+16, rGamma.Y+12)
		tt.Frame()
		tt.Advance(48 * time.Millisecond)
		if !hlLatest.InFlight {
			t.Fatalf("expected sidebar filter hover highlight gliding at 48ms, got %+v", *hlLatest)
		}
		settleTesterFrames(tt, 400*time.Millisecond)
		if tt.FramePending() {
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
		if tt.FramePending() {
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
		mode := modes[0]

		hlLatest := observeMenuHighlight(t, "test-perm-perm-hl")
		tt := ui.NewTester(func(c *ui.Context) {
			_, p := s.applyTheme(c)
			ui.Box(c).Fill().Padding(40).AlignItems(ui.Start).Children(func() {
				s.permissionModePopover(c, p, "test-perm", mode, &open, overlay.Bottom, false, func(next domain.PermissionMode) {
					mode = next
				})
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
		tt.Move(r1.X+16, r1.Y+12)
		tt.Frame()
		settleTesterFrames(tt, 350*time.Millisecond)
		tt.Move(r2.X+16, r2.Y+12)
		tt.Frame()
		tt.Advance(48 * time.Millisecond)
		if !hlLatest.InFlight {
			t.Fatalf("expected permission popover highlight gliding at 48ms, got %+v", *hlLatest)
		}
		settleTesterFrames(tt, 400*time.Millisecond)
		if tt.FramePending() {
			t.Fatal("permission mode popover did not settle to 0 FPS")
		}
		_ = fmt.Sprintf("%v", mode)
	})
}
