package ui

import (
	"fmt"
	"math"
	"testing"
	"time"

	"kephal/internal/domain"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
)

func TestNebulaThemeTokensAndLightContrast(t *testing.T) {
	dark := resolvePalette("nebula", true, ui.Preferences{})
	light := resolvePalette("nebula", false, ui.Preferences{})

	if !dark.Nebula || !light.Nebula {
		t.Fatal("nebula preset must set Nebula=true")
	}
	// R-05: Floating panels must be strictly opaque (alpha == 255).
	if dark.PanelOpaque.A != 255 || dark.PanelOpaque != style.RGB(20, 16, 44) {
		t.Fatalf("dark PanelOpaque must be opaque rgba(20,16,44,1), got %+v", dark.PanelOpaque)
	}
	if light.PanelOpaque.A != 255 || light.PanelOpaque != style.Hex("#F3F2F8") {
		t.Fatalf("light PanelOpaque must be opaque #F3F2F8, got %+v", light.PanelOpaque)
	}

	// R-04: Light text contrast against #F3F2F8 must be >= 4.5:1.
	checks := []struct {
		name string
		col  style.Color
		min  float64
	}{
		{"Text", light.Text, 4.5},
		{"TextMuted", light.TextMuted, 4.5},
		{"TextSubtle", light.TextSubtle, 4.5},
		{"MultiplierText", light.MultiplierText, 4.5},
		{"Primary", light.Primary, 4.5},
		{"Accent", light.Accent, 4.5},
		{"Accent2", light.Accent2, 4.5},
		{"Warning", light.Warning, 4.5},
		{"Success", light.Success, 4.5},
		{"Danger", light.Danger, 4.5},
		{"Info", light.Info, 4.5},
	}
	for _, tc := range checks {
		cr := contrastRatio(tc.col, light.PanelOpaque)
		if cr < tc.min {
			t.Errorf("light %s (#%02X%02X%02X) contrast against #F3F2F8 = %.2f:1, want >= %.1f:1",
				tc.name, tc.col.R, tc.col.G, tc.col.B, cr, tc.min)
		}
	}

	// Official 3 agents on Light must also pass >= 4.5:1 against #F3F2F8.
	for _, rt := range []string{"codex", "claude", "agy"} {
		ac := agentColors(rt, false)
		cr := contrastRatio(ac.Acc, light.PanelOpaque)
		if cr < 4.5 {
			t.Errorf("light agent %s acc contrast = %.2f:1, want >= 4.5:1", rt, cr)
		}
	}
}

func TestAgentColorHSL12SlotsAndCollisionShift(t *testing.T) {
	// Section 3.2 reference Light acc hexes for the 12 hue slots (10..340 step 30).
	refHex := [12]string{
		"#BA3A21", "#866118", "#5D6C13", "#357515", "#157525", "#157555",
		"#177082", "#2560D4", "#4426D9", "#9D26D9", "#B6209D", "#C32258",
	}
	for i, h := range agentHueSlots {
		spec := agentColorsFromHue(h, false)
		cr := contrastRatio(spec.Acc, lightPanelOpaqueRef)
		if cr < 5.0 {
			t.Errorf("slot %d° light acc #%02X%02X%02X contrast = %.2f:1, want >= 5.0:1",
				h, spec.Acc.R, spec.Acc.G, spec.Acc.B, cr)
		}
		want := style.Hex(refHex[i])
		dr := math.Abs(float64(spec.Acc.R) - float64(want.R))
		dg := math.Abs(float64(spec.Acc.G) - float64(want.G))
		db := math.Abs(float64(spec.Acc.B) - float64(want.B))
		if dr > 8 || dg > 8 || db > 8 {
			t.Errorf("slot %d° light acc = #%02X%02X%02X, reference %s (delta r=%.0f g=%.0f b=%.0f)",
				h, spec.Acc.R, spec.Acc.G, spec.Acc.B, refHex[i], dr, dg, db)
		}
		// Verify Dark & Light share Acc2.
		darkSpec := agentColorsFromHue(h, true)
		if darkSpec.Acc2 != spec.Acc2 {
			t.Errorf("slot %d° dark/light Acc2 mismatch: %+v vs %+v", h, darkSpec.Acc2, spec.Acc2)
		}
	}

	// Collision avoidance (< 20°): base hue 160° collides with Codex 160° -> shifts to 130° or 190° (30° away).
	bh := 162
	shifted := allocateAgentHue("custom-agent", &bh, []int{160, 18, 228})
	if circularHueDist(shifted, 160) < 20 {
		t.Fatalf("collision shift failed: got %d° which is within 20° of 160°", shifted)
	}
	if shifted != 190 && shifted != 130 {
		t.Fatalf("expected nearest open slot (190 or 130) for colliding hue 162°, got %d°", shifted)
	}

	// Official 3 exact tokens (R-09).
	if c := agentColors("codex", true); c.Acc != style.Hex("#2DD4A4") || c.Acc2 != style.Hex("#10A37F") || c.Tile != style.Hex("#0E211B") {
		t.Fatalf("codex dark colors mismatch: %+v", c)
	}
	if c := agentColors("claude", false); c.Acc != style.Hex("#A64824") || c.Tile != style.Hex("#FBEAE2") {
		t.Fatalf("claude light colors mismatch: %+v", c)
	}
	if c := agentColors("agy", true); c.Acc != style.Hex("#7C9BFF") || !c.RainbowRim {
		t.Fatalf("agy dark colors mismatch: %+v", c)
	}

	// Register a dynamic logo-less agent and verify it gets a valid color & monogram fallback.
	domain.RegisterRuntime(domain.RuntimeDescriptor{ID: "my-custom-cli", Name: "Custom CLI", Short: "Custom"})
	defer domain.UnregisterRuntime("my-custom-cli")
	dyn := agentColors("my-custom-cli", false)
	if contrastRatio(dyn.Acc, lightPanelOpaqueRef) < 5.0 {
		t.Fatalf("dynamic agent light acc failed 5:1 contrast: %s", fmt.Sprintf("#%02X%02X%02X", dyn.Acc.R, dyn.Acc.G, dyn.Acc.B))
	}
	if hasBrandLogo("my-custom-cli") {
		t.Fatal("expected unknown custom agent to fall back to monogram badge")
	}
}

func TestSpringMissiveThemeTokensAndContrast(t *testing.T) {
	light := resolvePalette("spring-missive", false, ui.Preferences{})
	dark := resolvePalette("spring-missive", true, ui.Preferences{})

	if !light.Spring || !light.Nebula || !dark.Spring || !dark.Nebula {
		t.Fatal("spring-missive preset must enable both Spring and Nebula flags")
	}
	if light.PanelOpaque.A != 255 || dark.PanelOpaque.A != 255 {
		t.Fatalf("spring-missive PanelOpaque must be strictly opaque: light=%+v dark=%+v", light.PanelOpaque, dark.PanelOpaque)
	}

	checks := []struct {
		name string
		col  style.Color
		min  float64
	}{
		{"Text", light.Text, 4.5},
		{"TextMuted", light.TextMuted, 4.5},
		{"TextSubtle", light.TextSubtle, 4.5},
		{"Primary", light.Primary, 4.5},
		{"Accent", light.Accent, 4.5},
		{"Accent2", light.Accent2, 4.5},
		{"Warning", light.Warning, 4.5},
		{"Success", light.Success, 4.5},
		{"Danger", light.Danger, 4.5},
		{"Info", light.Info, 4.5},
	}
	for _, tc := range checks {
		cr := contrastRatio(tc.col, light.PanelOpaque)
		if cr < tc.min {
			t.Errorf("spring-missive light %s (#%02X%02X%02X) contrast against PanelOpaque = %.2f:1, want >= %.1f:1",
				tc.name, tc.col.R, tc.col.G, tc.col.B, cr, tc.min)
		}
	}
}

func TestGraphiteMonoThemeTokensContrastAndVisuals(t *testing.T) {
	if !isValidThemePreset("graphite") {
		t.Fatal("graphite must be registered as a valid theme preset")
	}
	light := resolvePalette("graphite", false, ui.Preferences{})
	dark := resolvePalette("graphite", true, ui.Preferences{})

	if !light.Mono || !light.Nebula || light.Spring || !dark.Mono || !dark.Nebula || dark.Spring {
		t.Fatalf("graphite preset flags mismatch: light=(Mono:%v Nebula:%v Spring:%v) dark=(Mono:%v Nebula:%v Spring:%v)",
			light.Mono, light.Nebula, light.Spring, dark.Mono, dark.Nebula, dark.Spring)
	}
	if light.PanelOpaque.A != 255 || dark.PanelOpaque.A != 255 {
		t.Fatalf("graphite PanelOpaque must be strictly opaque: light=%+v dark=%+v", light.PanelOpaque, dark.PanelOpaque)
	}

	checkContrast := func(mode string, pal palette, bgName string, bg style.Color) {
		t.Helper()
		for _, tc := range []struct {
			name string
			col  style.Color
			min  float64
		}{
			{"Text", pal.Text, 4.5},
			{"TextMuted", pal.TextMuted, 4.5},
			{"TextSubtle", pal.TextSubtle, 4.5},
			{"Primary", pal.Primary, 4.5},
			{"Accent", pal.Accent, 4.5},
			{"Accent2", pal.Accent2, 4.5},
			{"Warning", pal.Warning, 4.5},
			{"Success", pal.Success, 4.5},
			{"Danger", pal.Danger, 4.5},
			{"Info", pal.Info, 4.5},
		} {
			cr := contrastRatio(tc.col, bg)
			if cr < tc.min {
				t.Errorf("graphite %s %s (#%02X%02X%02X) contrast against %s (#%02X%02X%02X) = %.2f:1, want >= %.1f:1",
					mode, tc.name, tc.col.R, tc.col.G, tc.col.B, bgName, bg.R, bg.G, bg.B, cr, tc.min)
			}
		}
	}
	checkContrast("light", light, "PanelOpaque", light.PanelOpaque)
	checkContrast("light", light, "Canvas", light.Canvas)
	checkContrast("dark", dark, "PanelOpaque", dark.PanelOpaque)
	checkContrast("dark", dark, "Canvas", dark.Canvas)

	// Render full workbench, collapsed obsidian rail, Model Picker Liquid Glass popover,
	// and Settings > Appearance in both Light & Dark.
	for _, appearance := range []string{"light", "dark"} {
		t.Run(appearance, func(t *testing.T) {
			s := demoDesktop()
			s.prefs.Theme = "graphite"
			s.prefs.Appearance = appearance
			s.prefs.ShowWorkspace = true
			s.prefs.ShowChecks = false
			s.snapshot.Approvals = nil
			s.snapshot.Runs = nil
			s.snapshot.Threads[0].Branch = "main"

			tt := ui.NewTester(s.view, 1440, 900)
			tt.SetTitleBar(ui.TitleBar{Height: 60, Left: 78})
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
			tt.Frame()
			tt.Frame()
			tt.Advance(320 * time.Millisecond)
			saveShotIfRequested(t, "theme-graphite-workbench-"+appearance, tt.Image())

			// Collapsed 48px Minimal Rail (anodized obsidian monolith in Light mode).
			s.prefs.SidebarHidden = true
			tt.Frame()
			tt.Advance(320 * time.Millisecond)
			saveShotIfRequested(t, "theme-graphite-rail-"+appearance, tt.Image())
			s.prefs.SidebarHidden = false
			tt.Frame()
			tt.Advance(320 * time.Millisecond)

			// Open Cindy Model Picker Liquid Glass popover over the workbench via real trigger click.
			tt.Click("GPT-6.2-Sol")
			tt.Frame()
			tt.Advance(260 * time.Millisecond)
			if !tt.HasText("Claude Opus 5.5") {
				t.Fatalf("Graphite %s model picker did not open on click; texts=%v", appearance, tt.Texts())
			}
			saveShotIfRequested(t, "theme-graphite-picker-"+appearance, tt.Image())
			s.modelPopOpen = false
			tt.Frame()

			// Also verify Settings -> Appearance displays the Graphite theme chip and switches cleanly.
			s.openSettings(0, "")
			tt.Frame()
			tt.Advance(260 * time.Millisecond)
			if !tt.HasText("Graphite") {
				t.Fatalf("Settings -> Appearance missing Graphite theme swatch; texts=%v", tt.Texts())
			}
			saveShotIfRequested(t, "theme-graphite-settings-"+appearance, tt.Image())

			// Also capture Settings -> Model Providers in Graphite so brightness & concentric radii are verified.
			s.openSettings(10, "")
			tt.Frame()
			tt.Advance(260 * time.Millisecond)
			saveShotIfRequested(t, "theme-graphite-models-"+appearance, tt.Image())
		})
	}
}

func TestAllThemesSculptedLiquidGlassVisualParity(t *testing.T) {
	cases := []struct {
		id     string
		prefix string
		name   string
	}{
		{id: "spring-missive", prefix: "spring", name: "FireFly"},
		{id: "nebula", prefix: "nebula", name: "Nebula Glass"},
	}
	for _, tc := range cases {
		for _, appearance := range []string{"light", "dark"} {
			t.Run(tc.prefix+"-"+appearance, func(t *testing.T) {
				s := demoDesktop()
				s.prefs.Theme = tc.id
				s.prefs.Appearance = appearance
				s.prefs.ShowWorkspace = true
				s.prefs.ShowChecks = false
				s.snapshot.Approvals = nil
				s.snapshot.Runs = nil
				s.snapshot.Threads[0].Branch = "main"

				tt := ui.NewTester(s.view, 1440, 900)
				tt.SetTitleBar(ui.TitleBar{Height: 60, Left: 78})
				tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
				tt.Frame()
				tt.Frame()
				tt.Advance(320 * time.Millisecond)
				saveShotIfRequested(t, "theme-"+tc.prefix+"-workbench-"+appearance, tt.Image())

				// Collapsed 48px Minimal Rail (themed deep monolith inner pill in Light mode).
				s.prefs.SidebarHidden = true
				tt.Frame()
				tt.Advance(320 * time.Millisecond)
				saveShotIfRequested(t, "theme-"+tc.prefix+"-rail-"+appearance, tt.Image())
				s.prefs.SidebarHidden = false
				tt.Frame()
				tt.Advance(320 * time.Millisecond)

				// Open Cindy Model Picker Liquid Glass popover via real trigger click.
				tt.Click("GPT-6.2-Sol")
				tt.Frame()
				tt.Advance(260 * time.Millisecond)
				if !tt.HasText("Claude Opus 5.5") {
					t.Fatalf("%s %s model picker did not open on click; texts=%v", tc.name, appearance, tt.Texts())
				}
				saveShotIfRequested(t, "theme-"+tc.prefix+"-picker-"+appearance, tt.Image())
				s.modelPopOpen = false
				tt.Frame()

				// Open Settings -> Appearance and verify all themes render cleanly.
				s.openSettings(0, "")
				tt.Frame()
				tt.Advance(260 * time.Millisecond)
				if !tt.HasText(tc.name) {
					t.Fatalf("%s %s Settings -> Appearance missing theme swatch; texts=%v", tc.name, appearance, tt.Texts())
				}
				saveShotIfRequested(t, "theme-"+tc.prefix+"-settings-"+appearance, tt.Image())
			})
		}
	}
}
