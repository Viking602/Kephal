package ui

import (
	"image"
	"reflect"
	"testing"
	"time"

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
	tt := ui.NewTester(func(c *ui.Context) {
		_, p := s.applyTheme(c)
		ui.Column(c).FillWidth().Padding(8).Children(func() {
			s.renderUserInputCard(c, p, "ask", questions, "", time.Time{}, false, nil, func(a map[string][]string) { answers = a })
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
	option := func(role ui.Role, label string, checked bool) {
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
			tt.Move(8, 8)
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
