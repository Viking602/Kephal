package ui

import (
	"os"
	"testing"
	"time"

	"github.com/egoist/mygo/ui"
)

func TestLiquidContextMenuRendersAndExecutesActions(t *testing.T) {
	snapDir := os.Getenv("AKIVLI_MENU_SNAP_DIR")

	for _, tc := range []struct {
		name string
		dark bool
	}{
		{"light", false},
		{"dark", true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s := demoDesktop()
			s.prefs.Language = "zh-Hans"
			s.prefs.Theme = "spring-missive"
			s.prefs.Appearance = tc.name
			s.snapshot.Approvals = nil
			if len(s.snapshot.Threads) > 0 {
				if s.titleGenInFlight == nil {
					s.titleGenInFlight = map[string]bool{}
				}
				s.titleGenInFlight[s.snapshot.Threads[0].ID] = true
			}

			tt := ui.NewTester(s.view, 1280, 860)
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
			tt.Frame()

			// Right-click the first sidebar thread row to trigger liquidContextMenu.
			if len(s.snapshot.Threads) == 0 {
				t.Fatal("demoDesktop returned no threads")
			}
			firstTitle := s.snapshot.Threads[0].Title
			if err := tt.RightClick(firstTitle); err != nil {
				t.Fatalf("right-click sidebar thread %q: %v", firstTitle, err)
			}
			tt.Advance(220 * time.Millisecond)
			if r, ok := tt.Find("仅看此项目"); ok {
				tt.Move(r.X+r.W/2, r.Y+r.H/2)
				tt.Advance(80 * time.Millisecond)
			}

			for _, want := range []string{"标记为已收尾", "正在生成标题…", "项目设置"} {
				if !tt.HasText(want) {
					t.Fatalf("theme=%s liquidContextMenu missing item %q, texts=%v", tc.name, want, tt.Texts())
				}
			}
			if snapDir != "" {
				saveSnapshot(t, snapDir, "ctx-menu-"+tc.name, tt)
			}

			// Clicking "项目设置" closes the menu and opens Settings -> Projects tab (5).
			if err := tt.Click("项目设置"); err != nil {
				t.Fatalf("click 项目设置 in liquidContextMenu: %v", err)
			}
			if !s.settings || s.settingsTab != 5 {
				t.Fatalf("expected Settings -> Projects tab after clicking 项目设置, got open=%v tab=%d", s.settings, s.settingsTab)
			}
		})
	}
}

func TestHUDPopoversUseUnifiedGlassTiles(t *testing.T) {
	snapDir := os.Getenv("AKIVLI_MENU_SNAP_DIR")

	for _, tc := range []struct {
		name string
		dark bool
	}{
		{"light", false},
		{"dark", true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s := demoDesktop()
			s.prefs.Language = "zh-Hans"
			s.prefs.Theme = "spring-missive"
			s.prefs.Appearance = tc.name
			s.snapshot.Approvals = nil
			s.statsPopOpen = true

			tt := ui.NewTester(s.view, 1280, 860)
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
			tt.Frame()
			tt.Advance(220 * time.Millisecond)

			for _, want := range []string{"会话遥测", "累计令牌", "平均速率", "工具调用"} {
				if !tt.HasText(want) {
					t.Fatalf("theme=%s telemetry popover missing %q, texts=%v", tc.name, want, tt.Texts())
				}
			}
			if snapDir != "" {
				saveSnapshot(t, snapDir, "telemetry-pop-"+tc.name, tt)
			}
		})
	}
}
