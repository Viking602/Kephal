package ui

import (
	"testing"
	"time"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/field"
	"kephal/internal/domain"
)

func TestRuntimeSettingsChoiceMotion(t *testing.T) {
	s := demoDesktop()
	s.snapshot.Approvals, s.snapshot.Runs = nil, nil
	s.openSettings(1, "codex")
	seen := make(map[string]elasticPillSnapshot)
	prev := testElasticPillObserver
	testElasticPillObserver = func(key string, snap elasticPillSnapshot) { seen[key] = snap }
	t.Cleanup(func() { testElasticPillObserver = prev })
	tt := ui.NewTester(s.view, 1460, 1320)
	tt.SetPreferences(ui.Preferences{TextScale: 1})
	tt.Frame()
	tt.Advance(time.Second)
	tt.Frame()
	for _, row := range []struct{ key, group, target string }{
		{"mode-codex", s.tr("Default permissions"), s.tr("Supervised")},
		{"speed-codex", s.tr("Speed tier"), s.tr("Ultrafast")},
		{"settings-effort-codex", s.tr("Thinking level"), s.effortLabel(domain.EffortUltra)},
	} {
		track, ok := tt.AccessByRole(ui.RoleRadioGroup, row.group)
		if !ok {
			t.Fatalf("missing group %s", row.key)
		}
		option, ok := tt.AccessByRole(ui.RoleRadio, row.target)
		if !ok {
			t.Fatalf("missing option %q", row.target)
		}
		start := seen[row.key]
		wantX := option.Bounds.X - track.Bounds.X
		tt.ClickAt(option.Bounds.X+option.Bounds.W/2, option.Bounds.Y+option.Bounds.H/2)
		moved := false
		for i := 0; i < 32; i++ {
			tt.Advance(16 * time.Millisecond)
			current := seen[row.key]
			if current.InFlight && absF32(current.Rect.X-start.Rect.X) > 0.2 && absF32(current.Rect.X-wantX) > 0.2 {
				moved = true
			}
		}
		stop := seen[row.key]
		if !moved || stop.InFlight || absF32(stop.Rect.X-wantX) > 0.2 || absF32(stop.Rect.W-option.Bounds.W) > 0.2 {
			t.Fatalf("%s selection did not glide to its radio: start=%+v end=%+v wantX=%v", row.key, start, stop, wantX)
		}
	}
	cfg := s.settingsDraft.ConfigFor("codex")
	if cfg.Mode != domain.ModeApprovalRequired || cfg.ServiceTier != domain.TierUltrafast || cfg.Effort != domain.EffortUltra {
		t.Fatal("runtime draft did not retain all three choices")
	}
	tt.Key(0, ui.KeyLeft)
	if s.settingsDraft.ConfigFor("codex").Effort != domain.EffortMax {
		t.Fatal("arrow key did not move to the adjacent thinking level")
	}
	if err := tt.Click("GPT-6.2-Sol"); err != nil {
		t.Fatal(err)
	}
	tt.Advance(300 * time.Millisecond)
	if err := tt.Click("GPT-6.2-Astra"); err != nil {
		t.Fatal(err)
	}
	tt.Advance(300 * time.Millisecond)
	if s.settingsModelPopOpen || s.settingsDraft.ConfigFor("codex").Model != "gpt-6.2-astra" {
		t.Fatal("model picker did not apply the selection and close")
	}
	tt.SetPreferences(ui.Preferences{TextScale: 1, ReduceMotion: true})
	tt.Frame()
	if err := tt.Click(s.tr("Full access")); err != nil {
		t.Fatal(err)
	}
	track, _ := tt.AccessByRole(ui.RoleRadioGroup, s.tr("Default permissions"))
	opt, _ := tt.AccessByRole(ui.RoleRadio, s.tr("Full access"))
	if !opt.Checked || absF32(seen["mode-codex"].Rect.X-(opt.Bounds.X-track.Bounds.X)) > 0.2 {
		t.Fatal("reduced motion should immediately place the indicator on the checked permission")
	}
}

func TestGlassSettingsControls(t *testing.T) {
	for _, appearance := range []string{"light", "dark"} {
		t.Run(appearance, func(t *testing.T) {
			s := demoDesktop()
			s.prefs.Theme, s.prefs.Appearance, s.prefs.Language = "spring-missive", appearance, "zh-Hans"
			s.snapshot.Approvals, s.snapshot.Runs = nil, nil
			s.openSettings(0, "")
			tt := ui.NewTester(s.view, 1360, 1240)
			tt.SetLocale("zh-Hans")
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
			tt.Frame()
			tt.Scroll(1040, 830, 0, 1500)

			split := s.tr("Split diff")
			if err := tt.Click(split); err != nil {
				t.Fatal(err)
			}
			if !s.prefs.DiffSplit {
				t.Fatal("the diff layout did not change on click")
			}
			tt.Key(0, ui.KeyLeft)
			if s.prefs.DiffSplit {
				t.Fatal("the arrow key did not select the adjacent diff layout")
			}
			if err := tt.Click(s.tr("Collapsed")); err != nil {
				t.Fatal(err)
			}
			if !s.prefs.SettledCollapsed {
				t.Fatal("collapsed state was not saved")
			}
			tt.Move(980, 900)
			tt.Advance(500 * time.Millisecond)
			saveShotIfRequested(t, "glass-settings-choices-"+appearance, tt.Image())

			s.openSettings(1, "codex")
			tt.Frame()
			for _, field := range []struct{ label, value string }{
				{s.tr("Executable path"), `C:\Tools\Codex\codex.exe`},
				{s.tr("Extra CLI arguments"), "--help"},
			} {
				input, ok := tt.AccessByRole(ui.RoleTextField, field.label)
				if !ok {
					t.Fatalf("missing runtime field %q", field.label)
				}
				tt.ClickAt(input.Bounds.X+input.Bounds.W/2, input.Bounds.Y+input.Bounds.H/2)
				tt.Command("selectAll")
				tt.Type(field.value)
			}
			cfg := s.settingsDraft.ConfigFor("codex")
			if cfg.Executable != `C:\Tools\Codex\codex.exe` || cfg.ExtraArgs != "--help" {
				t.Fatal("runtime field edits did not reach the settings draft")
			}
			browse, ok := tt.AccessByRole(ui.RoleButton, s.tr("Browse…"))
			if !ok || browse.Bounds.H < 27.9 || browse.Bounds.H > 28.1 {
				t.Fatal("expected a 28px glass browse button alongside the path field")
			}
			saveShotIfRequested(t, "glass-settings-runtime-"+appearance, tt.Image())
			if err := tt.Click("Claude Code"); err != nil {
				t.Fatal(err)
			}
			if s.settingsRuntime != "claude" {
				t.Fatal("the runtime tab did not switch to Claude Code")
			}
		})
	}
}

func TestGlassSwitchAndPasswordField(t *testing.T) {
	s := demoDesktop()
	s.prefs.Language = "en"
	p := resolvePalette("spring-missive", false, ui.Preferences{})
	enabled := false
	const sample = "sample input"
	value := sample
	tt := ui.NewTester(func(c *ui.Context) {
		ui.Column(c).Padding(12).Gap(10).Children(func() {
			nebulaToggleSwitch(c, p, "toggle", "Enable option", enabled, false, func(next bool) { enabled = next })
			s.glassPasswordField(c, p, "password", &value, field.InputProps{}).Label("Password")
		})
	}, 320, 180)
	tt.Frame()
	if err := tt.Click("Enable option"); err != nil {
		t.Fatal(err)
	}
	if !enabled {
		t.Fatal("the switch stayed off after clicking it")
	}
	tt.Key(0, ui.KeySpace)
	if enabled {
		t.Fatal("the switch stayed on after pressing Space")
	}
	input, ok := tt.AccessByRole(ui.RoleTextField, "Password")
	if !ok || !input.Password || input.Value != "" {
		t.Fatal("the password should start masked")
	}
	if err := tt.Click("Show password"); err != nil {
		t.Fatal(err)
	}
	input, ok = tt.AccessByRole(ui.RoleTextField, "Password")
	if !ok || input.Password || input.Value != sample {
		t.Fatal("the password did not become visible")
	}
	if err := tt.Click("Hide password"); err != nil {
		t.Fatal(err)
	}
	input, ok = tt.AccessByRole(ui.RoleTextField, "Password")
	if !ok || !input.Password || input.Value != "" || value != sample {
		t.Fatal("hiding the password should mask the original value")
	}
}
