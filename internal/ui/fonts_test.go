package ui

import (
	"os"
	"strings"
	"testing"
	"time"

	"github.com/egoist/mygo/ui"
)

func TestSystemDefaultFontStackAndBundledRegistration(t *testing.T) {
	ensureAppFontsRegistered()

	// Bundled OpenSI Mono stays registered as an optional code font.
	found := false
	for _, fam := range ui.FontFamilies() {
		if fam.Name == bundledMonoFont {
			found = true
			if !fam.Registered {
				t.Fatalf("expected %q to be registered by app", bundledMonoFont)
			}
			if !fam.Monospaced {
				t.Fatalf("expected %q to report Monospaced=true", bundledMonoFont)
			}
			break
		}
	}
	if !found {
		t.Fatalf("expected %q in ui.FontFamilies()", bundledMonoFont)
	}

	// Default fonts follow native OS system fonts (ChatGPT desktop client parity).
	if !strings.HasPrefix(defaultUIFont, "system-ui") {
		t.Fatalf("defaultUIFont = %q, want system-ui first", defaultUIFont)
	}
	if !strings.HasPrefix(defaultCodeFont, "ui-monospace") {
		t.Fatalf("defaultCodeFont = %q, want ui-monospace first", defaultCodeFont)
	}
	if strings.Contains(defaultCodeFont, bundledMonoFont) {
		t.Fatalf("defaultCodeFont = %q should default to system monospace, not bundled %q", defaultCodeFont, bundledMonoFont)
	}

	// Font preference normalization and fallback stacking.
	for _, alias := range []string{"", " ", "system", "System", "default", "auto", "system-ui", "ui-monospace", "monospace"} {
		if got := normalizeFontPref(alias); got != "" {
			t.Fatalf("normalizeFontPref(%q) = %q, want empty", alias, got)
		}
	}
	if got := resolveUIFontStack(""); got != defaultUIFont {
		t.Fatalf("resolveUIFontStack(\"\") = %q, want %q", got, defaultUIFont)
	}
	if got := resolveUIFontStack("Inter"); got != "Inter, "+defaultUIFont {
		t.Fatalf("resolveUIFontStack(\"Inter\") = %q, want fallback stack", got)
	}
	if got := resolveCodeFontStack(""); got != defaultCodeFont {
		t.Fatalf("resolveCodeFontStack(\"\") = %q, want %q", got, defaultCodeFont)
	}
	if got := resolveCodeFontStack("JetBrains Mono"); got != "JetBrains Mono, "+defaultCodeFont {
		t.Fatalf("resolveCodeFontStack(\"JetBrains Mono\") = %q, want fallback stack", got)
	}
	if got := normalizeChatFontSize(0); got != defaultChatFontSize {
		t.Fatalf("normalizeChatFontSize(0) = %d, want %d", got, defaultChatFontSize)
	}
	if got := normalizeChatFontSize(8); got != minChatFontSize {
		t.Fatalf("normalizeChatFontSize(8) = %d, want %d", got, minChatFontSize)
	}
	if got := normalizeChatFontSize(30); got != maxChatFontSize {
		t.Fatalf("normalizeChatFontSize(30) = %d, want %d", got, maxChatFontSize)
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

	// Custom font theme config does not mutate the default preset config and preserves brand tokens.
	customUI := resolveUIFontStack("Inter")
	customCfg := themeConfigForFont("spring-missive", customUI)
	if customCfg.Theme(false).Font != customUI || customCfg.Theme(true).Font != customUI {
		t.Fatalf("customCfg fonts = (%q, %q), want %q", customCfg.Theme(false).Font, customCfg.Theme(true).Font, customUI)
	}
	if themeConfigFor("spring-missive").Theme(false).Font != defaultUIFont {
		t.Fatalf("default spring-missive theme font was mutated to %q", themeConfigFor("spring-missive").Theme(false).Font)
	}

	lp := resolvePalette("nebula", false, ui.Preferences{})
	tk := lobeTokensFrom(lp)
	mdTh := chatMarkdownTheme(&tk, 14, 1.64)
	if mdTh.Font != defaultUIFont || mdTh.CodeFont != defaultCodeFont {
		t.Fatalf("chatMarkdownTheme fonts = (%q, %q), want prose %q and code %q", mdTh.Font, mdTh.CodeFont, defaultUIFont, defaultCodeFont)
	}
	customMdTh := chatMarkdownThemeFor(&tk, false, false, 15, 1.64, customUI, resolveCodeFontStack(bundledMonoFont))
	if customMdTh.Font != customUI || customMdTh.CodeFont != resolveCodeFontStack(bundledMonoFont) || customMdTh.FontSize != 15 {
		t.Fatalf("custom chatMarkdownThemeFor = (%q, %q, %v)", customMdTh.Font, customMdTh.CodeFont, customMdTh.FontSize)
	}
}

func TestClientFontConfigurationSettingsAndLiveApply(t *testing.T) {
	// prefsEqual must detect changes to UIFont, CodeFont, and ChatFontSize.
	base := prefs{Theme: "spring-missive"}
	diffUI := base
	diffUI.UIFont = "Inter"
	if prefsEqual(base, diffUI) {
		t.Fatal("prefsEqual failed to detect UIFont change")
	}
	diffCode := base
	diffCode.CodeFont = bundledMonoFont
	if prefsEqual(base, diffCode) {
		t.Fatal("prefsEqual failed to detect CodeFont change")
	}
	diffSize := base
	diffSize.ChatFontSize = 16
	if prefsEqual(base, diffSize) {
		t.Fatal("prefsEqual failed to detect ChatFontSize change")
	}

	// buildFontPickerOptions includes bundled OpenSI Mono in code font recommendations.
	rec, _ := buildFontPickerOptions(installedFontFamilies(), true, "")
	foundOpenSI := false
	for _, opt := range rec {
		if opt.Name == bundledMonoFont && opt.Bundled {
			foundOpenSI = true
			break
		}
	}
	if !foundOpenSI {
		t.Fatalf("expected bundled %q in recommended code fonts", bundledMonoFont)
	}

	// Verify live applyTheme preserves custom brand TokensOf while applying configured UI font.
	s := nebulaDemoDesktop("light")
	s.prefs.Theme = "spring-missive"
	s.prefs.UIFont = "Inter"
	s.prefs.CodeFont = bundledMonoFont
	s.prefs.ChatFontSize = 15
	var observedThemeFont string
	var observedPrimary ui.Color
	ttTheme := ui.NewTester(func(c *ui.Context) {
		tk, p := s.applyTheme(c)
		observedThemeFont = c.Theme().Font
		observedPrimary = tk.Primary
		if p.UIFont != resolveUIFontStack("Inter") || p.CodeFont != resolveCodeFontStack(bundledMonoFont) || p.ChatFontSize != 15 {
			t.Errorf("unexpected palette fonts: UI=%q Code=%q Size=%v", p.UIFont, p.CodeFont, p.ChatFontSize)
		}
	}, 800, 600)
	ttTheme.Frame()
	if observedThemeFont != resolveUIFontStack("Inter") {
		t.Fatalf("c.Theme().Font = %q, want %q", observedThemeFont, resolveUIFontStack("Inter"))
	}
	expectedSpringPrimary := lobeTokensFrom(resolvePalette("spring-missive", false, ui.Preferences{})).Primary
	if observedPrimary != expectedSpringPrimary {
		t.Fatalf("TokensOf(c).Primary = %v, want spring-missive brand primary %v", observedPrimary, expectedSpringPrimary)
	}

	// Verify Settings -> General & Appearance Typography section + popovers + reset + snapshots.
	for _, appearance := range []string{"light", "dark"} {
		d := nebulaDemoDesktop(appearance)
		d.prefs.Theme = "spring-missive"
		tt := ui.NewTester(d.view, 1360, 860)
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		if dir := os.Getenv("AKIVLI_CAPTURE_DIR"); dir != "" {
			saveSnapshot(t, dir, "fonts-chat-"+appearance, tt)
		}

		// Open Settings -> General & Appearance and scroll down so the full Typography card (including live preview) is visible.
		d.settings = true
		d.settingsTab = 0
		tt.Frame()
		tt.Wheel(800, 480, 0, 340)
		tt.Frame()
		if !tt.HasText("字体与排版") || !tt.HasText("界面字体") || !tt.HasText("代码字体") || !tt.HasText("正文字号") {
			t.Fatalf("%s: expected Typography section labels in Settings", appearance)
		}

		// Open Code font picker popover and let popup transition finish.
		d.settingsCodeFontPopOpen = true
		if !d.hasSettingsChildOverlay() {
			t.Fatalf("%s: expected hasSettingsChildOverlay() == true when code font picker is open", appearance)
		}
		tt.Frame()
		tt.Advance(250 * time.Millisecond)
		tt.Frame()
		if !tt.HasText(bundledMonoFont) {
			t.Fatalf("%s: expected %q option in code font picker popover", appearance, bundledMonoFont)
		}
		if dir := os.Getenv("AKIVLI_CAPTURE_DIR"); dir != "" {
			saveSnapshot(t, dir, "fonts-picker-open-"+appearance, tt)
		}

		// Select bundled OpenSI Mono + 15px size, close popover, verify live preview + reset button.
		d.prefs.CodeFont = bundledMonoFont
		d.prefs.ChatFontSize = 15
		d.settingsCodeFontPopOpen = false
		tt.Frame()
		tt.Advance(200 * time.Millisecond)
		tt.Frame()
		if !tt.HasText("恢复系统默认") {
			t.Fatalf("%s: expected Reset to system defaults button when custom font is active", appearance)
		}
		if dir := os.Getenv("AKIVLI_CAPTURE_DIR"); dir != "" {
			saveSnapshot(t, dir, "fonts-settings-"+appearance, tt)
		}

		// Clicking reset restores system defaults cleanly.
		d.prefs.UIFont = ""
		d.prefs.CodeFont = ""
		d.prefs.ChatFontSize = 0
		tt.Frame()
		if d.uiFontFamily() != defaultUIFont || d.codeFontFamily() != defaultCodeFont || d.chatFontSize() != defaultChatFontSize {
			t.Fatalf("%s: expected defaults after reset", appearance)
		}
	}
}
