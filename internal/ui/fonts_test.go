package ui

import (
	"os"
	"testing"

	"github.com/egoist/mygo/ui"
)

func TestOpenSIMonoDefaultFontRegistrationAndTheme(t *testing.T) {
	ensureAppFontsRegistered()

	found := false
	for _, fam := range ui.FontFamilies() {
		if fam.Name == defaultAppFont {
			found = true
			if !fam.Registered {
				t.Fatalf("expected %q to be registered by app", defaultAppFont)
			}
			if !fam.Monospaced {
				t.Fatalf("expected %q to report Monospaced=true", defaultAppFont)
			}
			break
		}
	}
	if !found {
		t.Fatalf("expected %q in ui.FontFamilies()", defaultAppFont)
	}

	initThemeConfigs()
	for _, preset := range themePresets {
		cfg := themeConfigFor(preset.ID)
		if got := cfg.Theme(false).Font; got != defaultUIFont {
			t.Fatalf("preset %q light theme Font = %q, want %q", preset.ID, got, defaultUIFont)
		}
		if got := cfg.Theme(true).Font; got != defaultUIFont {
			t.Fatalf("preset %q dark theme Font = %q, want %q", preset.ID, got, defaultUIFont)
		}
	}

	lp := resolvePalette("nebula", false, ui.Preferences{})
	tk := lobeTokensFrom(lp)
	mdTh := chatMarkdownTheme(&tk, 14, 1.6)
	if mdTh.Font != defaultUIFont || mdTh.CodeFont != defaultAppFont {
		t.Fatalf("chatMarkdownTheme fonts = (%q, %q), want prose %q and code %q", mdTh.Font, mdTh.CodeFont, defaultUIFont, defaultAppFont)
	}

	// Render Model Studio picker & full workbench to visually verify OpenSI Mono typography
	// and removal of the selected-model checkmark.
	for _, appearance := range []string{"light", "dark"} {
		s := nebulaDemoDesktop(appearance)
		s.modelPopOpen = true
		s.modelProviderTab = "codex"
		tt := ui.NewTester(s.view, 1360, 860)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		if !tt.HasText("GPT-6.2-Sol") {
			t.Fatalf("%s: expected selected model GPT-6.2-Sol in picker", appearance)
		}
		if dir := os.Getenv("AKIVLI_CAPTURE_DIR"); dir != "" {
			saveSnapshot(t, dir, "opensi-model-picker-"+appearance, tt)
		}
	}
}
