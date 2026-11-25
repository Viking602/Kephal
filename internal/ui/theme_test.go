package ui

import (
	"fmt"
	"math"
	"os"
	"testing"
	"time"

	"vortex/internal/domain"
	"vortex/internal/workspace"
	"github.com/egoist/mygo/ui"
)

func TestNebulaThemeTokensAndLightContrast(t *testing.T) {
	dark := resolvePalette("nebula", true, ui.Preferences{})
	light := resolvePalette("nebula", false, ui.Preferences{})

	if !dark.Nebula || !light.Nebula {
		t.Fatal("nebula preset must set Nebula=true")
	}
	// R-05: Floating panels must be strictly opaque (alpha == 255).
	if dark.PanelOpaque.A != 255 || dark.PanelOpaque != ui.RGB(20, 16, 44) {
		t.Fatalf("dark PanelOpaque must be opaque rgba(20,16,44,1), got %+v", dark.PanelOpaque)
	}
	if light.PanelOpaque.A != 255 || light.PanelOpaque != ui.Hex("#F3F2F8") {
		t.Fatalf("light PanelOpaque must be opaque #F3F2F8, got %+v", light.PanelOpaque)
	}

	// R-04: Light text contrast against #F3F2F8 must be >= 4.5:1.
	checks := []struct {
		name string
		col  ui.Color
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
		want := ui.Hex(refHex[i])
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
	if c := agentColors("codex", true); c.Acc != ui.Hex("#2DD4A4") || c.Acc2 != ui.Hex("#10A37F") || c.Tile != ui.Hex("#0E211B") {
		t.Fatalf("codex dark colors mismatch: %+v", c)
	}
	if c := agentColors("claude", false); c.Acc != ui.Hex("#A64824") || c.Tile != ui.Hex("#FBEAE2") {
		t.Fatalf("claude light colors mismatch: %+v", c)
	}
	if c := agentColors("agy", true); c.Acc != ui.Hex("#7C9BFF") || !c.RainbowRim {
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

func TestSpringMissiveThemeAndSnapshots(t *testing.T) {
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
		col  ui.Color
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

	dir := os.Getenv("AKIVLI_SPRING_SNAPSHOT_DIR")
	if dir == "" {
		return
	}
	now := time.Now()
	s := demoDesktop()
	s.prefs.Theme = "spring-missive"
	s.prefs.Appearance = "light"
	s.prefs.Language = "zh-Hans"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	s.probes = seedHUDProbes(now)

	v := s.session(s.selected)
	v.history = []domain.Entry{
		{Seq: 1, ID: "sp-in", RunID: "sp-run", Kind: "input", Title: "User", Text: "帮我修复订单取消状态机的并发竞态，并补齐单元测试与回归验证。"},
		{Seq: 2, ID: "sp-rs", RunID: "sp-run", Kind: "reasoning", Title: "Thinking", Status: "completed", StartedAt: now.Add(-18 * time.Second), EndedAt: now.Add(-15 * time.Second), Text: "定位订单取消与支付回调之间的锁顺序冲突"},
		{Seq: 3, ID: "sp-ed", RunID: "sp-run", Kind: "tool", Title: "Edit · internal/order/order_service.go", Status: "completed (0)", StartedAt: now.Add(-15 * time.Second), EndedAt: now.Add(-10 * time.Second), Text: "+18 -4"},
		{Seq: 4, ID: "sp-asst", RunID: "sp-run", Kind: "assistant", Title: "Codex", Status: "completed", Text: "已完成并发竞态修复并补齐回归验证：\n\n- 在 `CancelOrder` 与回调入口统一使用状态机互斥锁，避免重复扣款。\n- 新增 `TestOrderCancelConcurrent` 并发用例，`-race` 零告警通过。\n\n```go\nfunc (s *Service) CancelOrder(id string) error {\n\ts.mu.Lock()\n\tdefer s.mu.Unlock()\n\tif s.state[id] == \"paid\" {\n\t\treturn ErrAlreadyPaid\n\t}\n\ts.state[id] = \"cancelled\"\n\treturn nil\n}\n```"},
	}
	s.snapshot.Runs = []domain.Run{{
		ID:         "sp-run",
		ThreadID:   s.selected,
		Kind:       "agent",
		State:      domain.Completed,
		CreatedAt:  now.Add(-18 * time.Second),
		StartedAt:  now.Add(-18 * time.Second),
		FinishedAt: now.Add(-4 * time.Second),
	}}

	pv := s.panel(s.selected)
	pv.changes = []workspace.Change{
		{Path: "internal/order/order_service.go", Status: "M", Added: 14, Removed: 4},
		{Path: "internal/order/payment_hook.go", Status: "M", Added: 4, Removed: 0},
	}

	tt := ui.NewTester(s.view, 1280, 820)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	tt.Advance(200 * time.Millisecond)
	saveSnapshot(t, dir, "spring-v2-workbench-light", tt)

	// Open Right Workspace Changes Island + Bottom Terminal Drawer inside the Porcelain Island
	s.prefs.ShowWorkspace = true
	s.page = 1
	s.prefs.ShowChecks = true
	tt.Frame()
	tt.Advance(200 * time.Millisecond)
	saveSnapshot(t, dir, "spring-v2-dock-light", tt)

	// Open Model Studio popover so we verify the precision detent slider & warm porcelain palette
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.modelPopOpen = true
	s.prepareFullModelPicker(true, "codex")
	tt.Frame()
	tt.Advance(200 * time.Millisecond)
	saveSnapshot(t, dir, "spring-v2-model-studio-light", tt)

	// Also snapshot Spring Missive v2 Dark mode
	s.modelPopOpen = false
	s.prefs.Appearance = "dark"
	tt.Frame()
	tt.Advance(200 * time.Millisecond)
	saveSnapshot(t, dir, "spring-v2-workbench-dark", tt)
}
