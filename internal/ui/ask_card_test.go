package ui

import (
	"image"
	"reflect"
	"testing"
	"time"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"kephal/internal/domain"
)

func TestAskCardKeyboardAndCustomAnswers(t *testing.T) {
	s := demoDesktop()
	s.prefs.Language = "en"
	questions := []userInputQuestion{
		{ID: "scope", Header: "Scope", Question: "Which scope?", IsOther: true, Options: []userInputOption{{Label: "Current file"}, {Label: "Project"}}},
		{ID: "checks", Header: "Checks", Question: "What should be checked?", MultiSelect: true, IsOther: true, Options: []userInputOption{{Label: "Build"}, {Label: "Tests"}}},
		{ID: "note", Header: "Note", Question: "Private note", IsSecret: true},
	}
	var answers map[string][]string
	tt := ui.NewTester(func() {
		_, p := s.applyTheme()
		ui.Column().Style(style.Width(style.Fill), style.Padding(8)).Children(func() {
			s.renderUserInputCard(p, "ask", questions, "", time.Time{}, false, nil, func(a map[string][]string) { answers = a })
		})
	}, 340, 540)
	tt.Frame()
	click := func(label string) {
		t.Helper()
		if err := tt.Click(label); err != nil {
			t.Fatal(err)
		}
		tt.Advance(300 * time.Millisecond)
	}
	option := func(role ui.AccessRole, label string, checked bool) {
		t.Helper()
		info, ok := tt.AccessByRole(role, label)
		if !ok || info.Checked != checked {
			t.Fatalf("%s checked=%v, want %v", label, info.Checked, checked)
		}
	}
	option(ui.RoleRadio, "Current file", false)
	option(ui.RoleRadio, "Project", false)
	click("Current file")
	tt.Key(0, ui.KeyDown)
	option(ui.RoleRadio, "Project", true)
	option(ui.RoleRadio, "Current file", false)
	click("Or type a custom answer…")
	tt.Type("Open files")
	option(ui.RoleRadio, "Project", false)
	click("Next")
	click("Build")
	tt.Key(0, ui.KeySpace)
	option(ui.RoleCheckBox, "Build", false)
	click("Tests")
	click("Or type a custom answer…")
	tt.Type("Lint")
	click("Previous")
	if in, ok := tt.AccessByRole(ui.RoleTextField, "Or type a custom answer…"); !ok || in.Value != "Open files" {
		t.Fatal("returning to the question lost its custom answer")
	}
	click("Current file")
	if in, _ := tt.AccessByRole(ui.RoleTextField, "Or type a custom answer…"); in.Value != "" {
		t.Fatal("a new single choice must clear the custom answer")
	}
	click("Question 3")
	click("Type your answer…")
	tt.Type("private answer")
	if in, ok := tt.AccessByRole(ui.RoleTextField, "Type your answer…"); !ok || !in.Password || in.Value != "" {
		t.Fatal("the secret answer should be masked")
	}
	click("Submit answer")
	want := map[string][]string{"scope": {"Current file"}, "checks": {"Tests", "Lint"}, "note": {"private answer"}}
	if !reflect.DeepEqual(answers, want) {
		t.Fatalf("submitted answers %v, want %v", answers, want)
	}
}

func TestAskCardInConversation(t *testing.T) {
	const prompt = `{"questions":[{"id":"scope","header":"修改范围","question":"这次修改要应用到哪些文件？","isOther":true,"options":[{"label":"当前打开的文件","description":"先确认当前文件中的修改效果。"},{"label":"整个项目","description":"将相同的修改应用到项目中的其他文件。"}]},{"id":"checks","header":"验证方式","question":"修改完成后需要运行哪些检查？","multiSelect":true,"options":[{"label":"运行单元测试","description":"验证此次修改涉及的模块。"},{"label":"构建应用","description":"检查应用是否可以正常打包。"}]}]}`
	for _, tc := range []struct {
		name, theme, appearance string
		async                   bool
	}{
		{"light", "spring-missive", "light", false},
		{"dark", "spring-missive", "dark", true},
		{"nebula", "nebula", "dark", false},
		{"graphite-solid", "graphite", "light", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s := demoDesktop()
			s.prefs.Theme, s.prefs.Appearance, s.prefs.Language = tc.theme, tc.appearance, "zh-Hans"
			s.prefs.ShowWorkspace, s.prefs.ShowChecks = false, false
			if tc.theme == "graphite" {
				s.prefs.setGlassTransparency(0)
			}
			title := s.tr("Input requested")
			if tc.async {
				title = s.tr("Async question")
				s.snapshot.Approvals = nil
				v := s.session(s.selected)
				v.merge([]domain.Entry{{ID: "ask-review", Seq: 100, Kind: "event", Title: "async_user_input", Text: prompt}}, false)
			} else {
				s.snapshot.Approvals = []domain.Approval{{
					ID: "ask-review", ThreadID: s.selected, RunID: "review", State: "pending", Method: "item/tool/requestUserInput", Summary: prompt,
				}}
			}
			tt := ui.NewTester(s.view, 1180, 880)
			tt.SetPreferences(ui.Preferences{ReduceMotion: tc.async, TextScale: 1})
			tt.Frame()
			if err := tt.Click("当前打开的文件"); err != nil {
				t.Fatal(err)
			}
			if tc.async {
				if err := tt.Click("下一题"); err != nil {
					t.Fatal(err)
				}
				tt.Advance(350 * time.Millisecond)
				if err := tt.Click("运行单元测试"); err != nil {
					t.Fatal(err)
				}
			}
			tt.MoveTo(ui.Point{X: 8, Y: 8})
			tt.Advance(400 * time.Millisecond)
			card, ok := tt.AccessByRole(ui.RoleGroup, title)
			if !ok || card.Bounds.W < 200 {
				t.Fatal("missing inline question panel")
			}
			action := s.tr("Next")
			if tc.async {
				action = s.tr("Submit answer")
			}
			btn, ok := tt.AccessByRole(ui.RoleButton, action)
			b := card.Bounds
			if !ok || btn.Disabled || btn.Bounds.X < b.X || btn.Bounds.X+btn.Bounds.W > b.X+b.W+1 ||
				btn.Bounds.Y < b.Y || btn.Bounds.Y+btn.Bounds.H > b.Y+b.H+1 {
				t.Fatal("the active question action must fit inside the panel")
			}
			img := tt.Image()
			crop := image.Rect(int(b.X)-10, int(b.Y)-9, int(b.X+b.W)+11, int(b.Y+b.H)+10).Intersect(img.Bounds())
			saveShotIfRequested(t, "ask-"+tc.name, img.SubImage(crop).(*image.RGBA))
		})
	}
}

func TestAskCardFrostedReadabilityOverText(t *testing.T) {
	// 1. Verify material optical properties across GlassLevel=0%, 60%, 100% in Light & Dark modes.
	for _, tc := range []struct {
		name       string
		appearance string
		glassPct   int
		wantBlur   bool
		minAlpha   uint8
	}{
		{"light-solid", "light", 0, false, 255},
		{"light-default", "light", 60, true, 220},
		{"light-max-glass", "light", 100, true, 195},
		{"dark-solid", "dark", 0, false, 255},
		{"dark-default", "dark", 60, true, 215},
		{"dark-max-glass", "dark", 100, true, 190},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s := demoDesktop()
			s.prefs.Theme = "spring-missive"
			s.prefs.Appearance = tc.appearance
			s.prefs.setGlassTransparency(tc.glassPct)
			var mat frostedMaterial
			tt := ui.NewTester(func() {
				_, p := s.applyTheme()
				mat = floatingApprovalGlassMaterial(p)
			}, 320, 200)
			tt.Frame()
			if tc.wantBlur && mat.Radius < 15 {
				t.Fatalf("expected strong backdrop blur radius >= 15 for readability, got %.1f", mat.Radius)
			}
			if !tc.wantBlur && (mat.Radius != 0 || !mat.BypassBlur) {
				t.Fatalf("expected solid fallback without blur at 0%% glass, got radius=%.1f bypass=%v", mat.Radius, mat.BypassBlur)
			}
			if mat.Tint.A < tc.minAlpha {
				t.Fatalf("floatingApprovalGlassMaterial tint alpha too transparent: got %d (< %d)", mat.Tint.A, tc.minAlpha)
			}
		})
	}

	// 2. Render ask card directly over high-contrast black stripes at 100% Glass Transparency (worst case)
	//    and verify the frosted glass veil suppresses background contrast cleanly.
	questions := []userInputQuestion{
		{ID: "q1", Header: "趋势卡片布局优化", Question: "你希望在空白区域补充哪些模块？", MultiSelect: true, IsOther: true, Options: []userInputOption{
			{Label: "14 天摘要指标条 + 日均参考线", Description: "底部补充 4 格紧凑汇总指标与均值线。"},
			{Label: "Token 构成与缓存命中拆解", Description: "悬停任意柱条实时联动当日 Token 构成。"},
		}},
	}
	renderScene := func(drawHighContrastBehind bool) *image.RGBA {
		s := demoDesktop()
		s.prefs.Theme = "spring-missive"
		s.prefs.Appearance = "light"
		s.prefs.Language = "zh-CN"
		s.prefs.setGlassTransparency(100) // worst-case max glass transparency
		tt := ui.NewTester(func() {
			_, p := s.applyTheme()
			bg := ui.Box().Style(style.Width(style.Fill), style.Height(style.Fill), style.Background(style.Hex("#FAFBF9")))
			if drawHighContrastBehind {
				// Dense high-contrast black bars simulating heavy timeline text directly behind card.
				bg.Draw(func(pt *ui.Painter, r ui.Rect) {
					for y := r.Y + 8; y < r.Y+r.H-8; y += 16 {
						pt.Fill(ui.Rect{X: r.X + 12, Y: y, W: r.W - 24, H: 6}, style.Hex("#111111"), 0)
					}
				})
			}
			bg.Children(func() {
				ui.Column().Style(style.Width(style.Fill), style.Height(style.Fill), style.Padding(24), style.Justify(style.Center)).Children(func() {
					s.renderUserInputCard(p, "readability", questions, "", time.Time{}, false, nil, nil)
				})
			})
		}, 620, 380)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		return tt.Image()
	}

	imgClean := renderScene(false)
	imgBusy := renderScene(true)
	saveShotIfRequested(t, "ask-readability-busy", imgBusy)
	// Measure mean per-channel RGB difference across the interior of the floating card.
	// With >=78% veil + 18px+ blur, heavy black stripes behind the card must shift interior luminance very little.
	var diffSum float64
	var samples int
	for y := 80; y < 300; y += 2 {
		for x := 50; x < 570; x += 2 {
			c1 := imgClean.RGBAAt(x, y)
			c2 := imgBusy.RGBAAt(x, y)
			dr := absInt(int(c1.R) - int(c2.R))
			dg := absInt(int(c1.G) - int(c2.G))
			db := absInt(int(c1.B) - int(c2.B))
			diffSum += float64(dr+dg+db) / 3.0
			samples++
		}
	}
	meanDiff := diffSum / float64(max(samples, 1))
	if meanDiff > 32 {
		t.Fatalf("background high-contrast pattern bleeds too strongly through ask card: meanRGBDiff=%.2f (> 32)", meanDiff)
	}
}
