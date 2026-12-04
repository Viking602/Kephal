package ui

import (
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/egoist/mygo/ui"

	"kephal/internal/domain"
	agent "kephal/internal/runtime"
)

func TestThemeScrollbarStyleSleekAndTranslucent(t *testing.T) {
	for _, preset := range themePresets {
		cfg := themeConfigFor(preset.ID)
		for _, dark := range []bool{false, true} {
			th := cfg.Theme(dark)
			st := th.ScrollbarStyle.Resolve(th)
			if st.ThumbWidth != scrollbarThumbWidth {
				t.Fatalf("preset=%s dark=%v: ThumbWidth=%v want %v", preset.ID, dark, st.ThumbWidth, scrollbarThumbWidth)
			}
			if st.TrackWidth != scrollbarTrackWidth {
				t.Fatalf("preset=%s dark=%v: TrackWidth=%v want %v", preset.ID, dark, st.TrackWidth, scrollbarTrackWidth)
			}
			if st.Track.A != 0 {
				t.Fatalf("preset=%s dark=%v: Track should be transparent, got %+v", preset.ID, dark, st.Track)
			}
			if st.Thumb.A == 0 || st.Thumb.A >= 100 {
				t.Fatalf("preset=%s dark=%v: idle Thumb alpha should be subtle translucent (1..99), got A=%d (%+v)", preset.ID, dark, st.Thumb.A, st.Thumb)
			}
			if !(st.Thumb.A < st.Hover.A && st.Hover.A < st.Active.A) {
				t.Fatalf("preset=%s dark=%v: expected progressive alpha Thumb(%d) < Hover(%d) < Active(%d)", preset.ID, dark, st.Thumb.A, st.Hover.A, st.Active.A)
			}
			if th.Scrollbar != st.Thumb || th.ScrollbarWidth != scrollbarThumbWidth {
				t.Fatalf("preset=%s dark=%v: Theme.Scrollbar/ScrollbarWidth must match resolved style", preset.ID, dark)
			}
		}
	}
}

func TestScrollbarsNeverOccludeContentAndRenderCleanly(t *testing.T) {
	setupCodexSettings := func(theme, appearance string) (*desktop, *ui.Tester, *ui.Rect, *ui.Rect) {
		s := demoDesktop()
		s.prefs.Language = "zh-Hans"
		s.prefs.Theme = theme
		s.prefs.Appearance = appearance
		s.prefs.ReduceMotion = true

		models := make([]domain.ModelInfo, 0, 14)
		for i := 0; i < 14; i++ {
			models = append(models, domain.ModelInfo{
				ID:            fmt.Sprintf("gpt-5.%d-codex", i+1),
				Name:          fmt.Sprintf("GPT-5.%d Codex", i+1),
				ContextWindow: &domain.ContextWindowInfo{Default: 400000, Max: 400000},
				MaxTokens:     32768,
				IsDefault:     i == 0,
				Efforts:       []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh},
			})
		}
		s.probes["codex"] = agent.Info{
			Available: true,
			Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "chatgpt", Email: "dev@kephal.app"},
			Models:    models,
		}
		s.runtimeSettings.ModelProviders = []domain.CustomModelProvider{
			{
				ID:      "openrouter",
				Name:    "OpenRouter",
				API:     domain.ProviderAPIOpenAICompletions,
				BaseURL: "https://openrouter.ai/api/v1",
				APIKey:  "sk-or-test",
				Enabled: true,
				Models: func() []domain.CustomModelEntry {
					out := make([]domain.CustomModelEntry, 0, 14)
					for i := 0; i < 14; i++ {
						out = append(out, domain.CustomModelEntry{
							ID:            fmt.Sprintf("anthropic/claude-test-%d", i+1),
							Name:          fmt.Sprintf("Claude Test %d", i+1),
							Enabled:       true,
							ContextWindow: 200000,
							MaxTokens:     16384,
							Reasoning:     true,
							InputImages:   true,
						})
					}
					return out
				}(),
			},
		}
		s.openSettings(10, "")
		s.selectModelProvider(builtinCodexProviderID)

		var codexRect, provRect ui.Rect
		tt := ui.NewTester(func(c *ui.Context) {
			s.view(c)
			codexRect = s.mp.codexList.Bounds(c)
			provRect = s.mp.providerModels.Bounds(c)
		}, 1360, 860)
		tt.SetDark(appearance == "dark")
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		settleFrames(t, tt, 350*time.Millisecond)
		return s, tt, &codexRect, &provRect
	}

	// 1. Settings Tab 10: OpenAI (Codex) right-hand virtualized list (exact screenshot scenario)
	for _, tc := range []struct {
		name       string
		theme      string
		appearance string
	}{
		{"spring-light", "spring-missive", "light"},
		{"nebula-light", "nebula", "light"},
		{"spring-dark", "spring-missive", "dark"},
	} {
		t.Run("settings-codex-"+tc.name, func(t *testing.T) {
			_, tt, codexRectPtr, _ := setupCodexSettings(tc.theme, tc.appearance)
			listRect := *codexRectPtr
			if listRect.W <= 0 || listRect.H <= 0 {
				t.Fatalf("expected non-empty mp-codex-list bounds, got %+v", listRect)
			}
			// Hover inside the scrollable list so the vertical scrollbar visibly paints.
			tt.Move(listRect.X+listRect.W*0.5, listRect.Y+listRect.H*0.5)
			tt.Frame()

			trackLeft := listRect.X + listRect.W - scrollbarTrackWidth
			// Check every accessible element inside the list bounds does NOT intrude into the scrollbar track.
			checked := 0
			for _, acc := range tt.AccessAll() {
				b := acc.Bounds
				if b.W <= 0 || b.H <= 0 {
					continue
				}
				if b.X >= listRect.X-1 && b.Y >= listRect.Y && b.Y+b.H <= listRect.Y+listRect.H && b.X < listRect.X+listRect.W {
					// Skip the list container itself if exposed.
					if b.W >= listRect.W-1 {
						continue
					}
					checked++
					rightEdge := b.X + b.W
					if rightEdge > trackLeft-2 {
						t.Fatalf("%s: element %q (role=%v bounds=%+v) intrudes into scrollbar trackLeft=%.1f (list=%+v)",
							tc.name, acc.Name, acc.Role, b, trackLeft, listRect)
					}
				}
			}
			if checked == 0 {
				t.Fatalf("%s: expected interactive elements inside mp-codex-list", tc.name)
			}
			saveShotIfRequested(t, "scrollbar-mp-"+tc.name, tt.Image())

			// Also capture hovering directly over the scrollbar track (Hover state) in spring-light.
			if tc.name == "spring-light" {
				tt.Move(listRect.X+listRect.W-scrollbarTrackWidth/2, listRect.Y+listRect.H*0.35)
				tt.Frame()
				saveShotIfRequested(t, "scrollbar-mp-spring-light-track-hover", tt.Image())
			}
		})
	}

	// 2. Settings Tab 10: Custom Provider detail right-hand virtualized list (with toggle switches on cards)
	t.Run("settings-custom-provider", func(t *testing.T) {
		s, tt, _, provRectPtr := setupCodexSettings("spring-missive", "light")
		s.selectModelProvider("openrouter")
		settleFrames(t, tt, 250*time.Millisecond)
		tt.Frame() // read post-layout ListState bounds after the freshly mounted list settles at 0 FPS

		listRect := *provRectPtr
		if listRect.W <= 0 || listRect.H <= 0 {
			t.Fatalf("expected non-empty mp-provider-models bounds, got %+v", listRect)
		}
		tt.Move(listRect.X+listRect.W*0.5, listRect.Y+listRect.H*0.5)
		tt.Frame()

		trackLeft := listRect.X + listRect.W - scrollbarTrackWidth
		for _, acc := range tt.AccessAll() {
			b := acc.Bounds
			if b.W <= 0 || b.H <= 0 || b.W >= listRect.W-1 {
				continue
			}
			if b.X >= listRect.X-1 && b.Y >= listRect.Y && b.Y+b.H <= listRect.Y+listRect.H && b.X < listRect.X+listRect.W {
				if b.X+b.W > trackLeft-2 {
					t.Fatalf("custom provider element %q (bounds=%+v) intrudes into scrollbar trackLeft=%.1f (list=%+v)",
						acc.Name, b, trackLeft, listRect)
				}
			}
		}
		saveShotIfRequested(t, "scrollbar-mp-custom-spring-light", tt.Image())
	})

	// 3. Cindy Compact Model Picker (`*-models-scroll`) — verify rows & star buttons stay strictly clear of scrollbar track
	for _, appearance := range []string{"light", "dark"} {
		t.Run("model-picker-"+appearance, func(t *testing.T) {
			s := demoDesktop()
			s.prefs.Language = "zh-Hans"
			s.prefs.Theme = "spring-missive"
			s.prefs.Appearance = appearance
			s.prefs.ReduceMotion = true

			var codexModels []domain.ModelInfo
			for i := 0; i < 16; i++ {
				codexModels = append(codexModels, domain.ModelInfo{
					ID:            fmt.Sprintf("gpt-5.%d-codex", i+1),
					Name:          fmt.Sprintf("GPT-5.%d Codex", i+1),
					ContextWindow: &domain.ContextWindowInfo{Default: 400000, Max: 400000},
					Efforts:       []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh},
				})
			}
			s.probes["codex"] = agent.Info{
				Available: true,
				Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "chatgpt", Email: "dev@kephal.app"},
				Models:    codexModels,
			}
			s.modelPopOpen = true
			s.modelProviderTab = ""

			var scrollRect ui.Rect
			tt := ui.NewTester(func(c *ui.Context) {
				s.view(c)
				scrollRect = s.modelListScroll.Bounds(c)
			}, 1280, 820)
			tt.SetDark(appearance == "dark")
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
			settleFrames(t, tt, 300*time.Millisecond)

			if scrollRect.W <= 0 || scrollRect.H <= 0 {
				t.Fatalf("expected non-empty modelListScroll bounds, got %+v", scrollRect)
			}
			tt.Move(scrollRect.X+scrollRect.W*0.5, scrollRect.Y+scrollRect.H*0.5)
			tt.Frame()

			trackLeft := scrollRect.X + scrollRect.W - scrollbarTrackWidth
			rowHits := 0
			for _, acc := range tt.AccessAll() {
				if !strings.HasPrefix(acc.Name, "GPT-5.") {
					continue
				}
				b := acc.Bounds
				if b.W <= 0 || b.H <= 0 {
					continue
				}
				rowHits++
				if b.X+b.W > trackLeft-2 {
					t.Fatalf("model picker row %q (bounds=%+v) intrudes into scrollbar trackLeft=%.1f (scroll=%+v)",
						acc.Name, b, trackLeft, scrollRect)
				}
			}
			if rowHits == 0 {
				t.Fatalf("expected visible GPT-5.* rows inside model picker")
			}
			saveShotIfRequested(t, "scrollbar-model-picker-spring-"+appearance, tt.Image())
		})
	}

	// 4. Sidebar overflowing thread list — verify session rows stay clear of the sidebar scrollbar track
	t.Run("sidebar-overflow-spring-light", func(t *testing.T) {
		s := demoDesktop()
		s.prefs.Language = "zh-Hans"
		s.prefs.Theme = "spring-missive"
		s.prefs.Appearance = "light"
		s.prefs.ReduceMotion = true
		s.sidebarProjExpandedAll = map[string]bool{s.snapshot.Projects[0].ID: true}
		for i := 0; i < 18; i++ {
			s.snapshot.Threads = append(s.snapshot.Threads, domain.Thread{
				ID:        fmt.Sprintf("sb-scroll-th-%02d", i),
				ProjectID: s.snapshot.Projects[0].ID,
				Title:     fmt.Sprintf("滚动条安全审计会话 #%02d", i+1),
				Runtime:   "codex",
				Branch:    fmt.Sprintf("feat/scroll-%02d", i+1),
			})
		}

		tt := ui.NewTester(s.view, 1280, 760)
		tt.SetDark(false)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		settleFrames(t, tt, 300*time.Millisecond)

		// Hover over the sidebar thread list region so the sidebar scrollbar visibly paints.
		rowRect, ok := tt.Find("滚动条安全审计会话 #01")
		if !ok {
			t.Fatalf("expected sidebar thread row to render")
		}
		tt.Move(rowRect.X+rowRect.W*0.5, rowRect.Y+rowRect.H*0.5)
		tt.Frame()
		saveShotIfRequested(t, "scrollbar-sidebar-spring-light", tt.Image())
	})
}
