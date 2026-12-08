package ui

import (
	"image/color"
	"math"
	"testing"
	"time"

	"kephal/internal/domain"
	agent "kephal/internal/runtime"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
)

func nebulaDemoDesktop(appearance string) *desktop {
	s := demoDesktop()
	s.prefs.Theme = "nebula"
	s.prefs.Appearance = appearance
	s.prefs.SettledCollapsed = true
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	s.snapshot.Runs = nil

	// Configure realistic model catalog including explicit DefaultEffort and a true no-effort model (Haiku).
	claude := s.probes["claude"]
	claude.Available = true
	claude.Models = []domain.ModelInfo{
		{ID: "opus", Name: "Claude Opus 5.5", ResolvedID: "claude-opus-5-5", IsDefault: true, DefaultEffort: domain.EffortHigh, Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortXHigh, domain.EffortMax}},
		{ID: "sonnet", Name: "Claude Sonnet 5.5", ResolvedID: "claude-sonnet-5-5", DefaultEffort: domain.EffortMedium, Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh}},
		{ID: "haiku", Name: "Claude Haiku 5.5", ResolvedID: "claude-haiku-5-5", Efforts: nil},
	}
	s.probes["claude"] = claude

	s.probes["agy"] = agent.Info{
		Name:      "AGY",
		Available: true,
		Version:   "1.5.13",
		Account:   &agent.AccountInfo{LoggedIn: true, AuthMethod: "google", Email: "dev@google.com"},
		Models: []domain.ModelInfo{
			{ID: "gemini-4-neon", Name: "Gemini 4 Neon", IsDefault: true, DefaultEffort: domain.EffortHigh, Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortXHigh}},
			{ID: "gemini-4-carbon", Name: "Gemini 4 Carbon", DefaultEffort: domain.EffortMedium, Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh}},
		},
	}
	return s
}

func TestNewSessionSendsDisplayedServiceTier(t *testing.T) {
	for _, tc := range []struct {
		model                  string
		runtime, project, want domain.ServiceTier
	}{
		{"gpt-6.2-astra", domain.TierUltrafast, domain.TierDefault, domain.TierStandard},
		{"gpt-6.2-astra", domain.TierFast, domain.TierDefault, domain.TierFast},
		{"gpt-6.2-sol", domain.TierUltrafast, domain.TierDefault, domain.TierUltrafast},
		{"gpt-6.2-sol", domain.TierUltrafast, domain.TierStandard, domain.TierStandard},
		{"gpt-6.2-sol", domain.TierDefault, domain.TierDefault, domain.TierUltrafast},
	} {
		t.Run(tc.model+"/"+string(tc.runtime)+"/"+string(tc.project), func(t *testing.T) {
			s := demoDesktop()
			cfg := s.runtimeSettings.ConfigFor("codex")
			cfg.ServiceTier = tc.runtime
			s.runtimeSettings.Runtimes["codex"] = cfg
			s.snapshot.Projects[0].DefaultServiceTier = tc.project
			s.prefs.LastRuntime, s.prefs.LastModel = "codex", tc.model
			s.openNew()
			tt, viewContext := newUITesterWithContext(s.view, 1360, 860)
			tt.Frame()
			label := s.tr("Speed tier") + " · " + s.speedTierLabel(tc.want)
			if _, ok := tt.AccessByRole(ui.RoleButton, label); !ok {
				t.Fatalf("missing speed button %q", label)
			}
			viewContext.Post(func() {
				s.newDraft = "hello"
				s.rxInit().newDraft.Set(s.newDraft)
				s.sendNewSession()
			})
			tt.Frame()
			th, ok := s.current()
			if !ok || th.Model != tc.model || th.ServiceTier != tc.want {
				t.Fatalf("created model %q, tier %q; want %q, %q", th.Model, th.ServiceTier, tc.model, tc.want)
			}
		})
	}
}

func TestModelPickerGeometryAndAttachment(t *testing.T) {
	for _, tc := range []struct{ theme, appearance string }{
		{"nebula", "dark"}, {"nebula", "light"},
		{"spring-missive", "dark"}, {"spring-missive", "light"},
		{"graphite", "dark"}, {"graphite", "light"},
	} {
		t.Run(tc.theme+"/"+tc.appearance, func(t *testing.T) {
			s := nebulaDemoDesktop(tc.appearance)
			s.prefs.Theme = tc.theme
			s.modelPopOpen = true
			s.modelProviderTab = "codex"

			tt, viewContext := newUITesterWithContext(s.view, 1360, 860)
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
			tt.Frame()

			capBtn, okCap := tt.AccessByRole(ui.RoleButton, "GPT-6.2-Sol 高")
			quickBtn, okQuick := tt.AccessByRole(ui.RoleButton, "执行 Agent · 高")
			searchIn, okSearch := tt.AccessByRole(ui.RoleTextField, "搜索模型或供应商")
			allBtn, okAll := tt.AccessByRole(ui.RoleButton, "全部模型")
			recBtn, okRec := tt.AccessByRole(ui.RoleButton, "最近")
			freqBtn, okFreq := tt.AccessByRole(ui.RoleButton, "常用")
			codexBtn, okCodex := tt.AccessByRole(ui.RoleButton, "OpenAI (Codex)")
			plusBtn, okPlus := tt.AccessByRole(ui.RoleButton, "模型与供应商")
			if !okCap || !okQuick || !okSearch || !okAll || !okRec || !okFreq || !okCodex || !okPlus {
				t.Fatalf("missing picker controls: cap=%v quick=%v search=%v all=%v rec=%v freq=%v codex=%v plus=%v",
					okCap, okQuick, okSearch, okAll, okRec, okFreq, okCodex, okPlus)
			}
			model, ok := tt.AccessByRole(ui.RoleButton, "GPT-6.2-Sol")
			if !ok {
				t.Fatal("missing current model button")
			}
			if !model.Selected || !codexBtn.Selected || allBtn.Selected {
				t.Error("expected the current model and its provider tab to be selected")
			}
			// Both sides of the model button's trailing edge are inside the
			// same glass row, before the separate configuration button.
			img := tt.Image()
			x, y := int(model.Bounds.X+model.Bounds.W), int(model.Bounds.Y+model.Bounds.H/2)
			left, right := img.RGBAAt(x-2, y), img.RGBAAt(x+2, y)
			if maxRGBDelta(left, right) > 8 {
				t.Fatalf("selected model has a separate button fill: %v beside %v", left, right)
			}
			other, ok := tt.AccessByRole(ui.RoleButton, "GPT-6.2-Astra")
			if !ok || other.Selected {
				t.Fatal("expected a separate, unselected model row")
			}
			hx, hy := int(other.Bounds.X+38), int(other.Bounds.Y+7)
			back := img.RGBAAt(hx, hy)
			tt.MoveTo(other.Bounds.Center())
			tt.Advance(200 * time.Millisecond)
			hover := tt.Image()
			got := hover.RGBAAt(hx, hy)
			want := settingsGlassHoverBg(s.palPeek()).Over(style.RGB(back.R, back.G, back.B))
			if maxRGBDelta(got, color.RGBA{R: want.R, G: want.G, B: want.B, A: 255}) > 8 || got == back {
				t.Fatalf("hovered model background %v, want glass %v over %v", got, want, back)
			}
			saveShotIfRequested(t, "model-hover-"+tc.theme+"-"+tc.appearance, hover)
			tt.MoveTo(searchIn.Bounds.Center())

			// Picker must attach ABOVE the collapsed capsule (R-39).
			if plusBtn.Bounds.Y+plusBtn.Bounds.H >= capBtn.Bounds.Y {
				t.Fatalf("picker must open upward above capsule: panelBottom=%.1f capTop=%.1f", plusBtn.Bounds.Y+plusBtn.Bounds.H, capBtn.Bounds.Y)
			}
			// Twin-zone composer pill places quick-config zone right beside model picker trigger.
			if quickBtn.Bounds.X < capBtn.Bounds.X+capBtn.Bounds.W-1 || math.Abs(float64(quickBtn.Bounds.Y-capBtn.Bounds.Y)) > 1 {
				t.Fatalf("quick config pill must sit flush to the right of model pill: cap=%+v quick=%+v", capBtn.Bounds, quickBtn.Bounds)
			}
			// Left 44px vertical rail sits strictly to the left of the search/list area (Cindy §1.2).
			if allBtn.Bounds.X+allBtn.Bounds.W > searchIn.Bounds.X {
				t.Fatalf("left vertical rail should sit strictly left of search input: allRight=%.1f searchX=%.1f",
					allBtn.Bounds.X+allBtn.Bounds.W, searchIn.Bounds.X)
			}
			if math.Abs(float64(allBtn.Bounds.X-recBtn.Bounds.X)) > 3 ||
				math.Abs(float64(allBtn.Bounds.X-freqBtn.Bounds.X)) > 3 ||
				math.Abs(float64(allBtn.Bounds.X-codexBtn.Bounds.X)) > 3 ||
				math.Abs(float64(allBtn.Bounds.X-plusBtn.Bounds.X)) > 3 {
				t.Fatalf("vertical rail icons must align in one column: allX=%.1f recX=%.1f freqX=%.1f codexX=%.1f plusX=%.1f",
					allBtn.Bounds.X, recBtn.Bounds.X, freqBtn.Bounds.X, codexBtn.Bounds.X, plusBtn.Bounds.X)
			}
			if !(allBtn.Bounds.Y < recBtn.Bounds.Y && recBtn.Bounds.Y < freqBtn.Bounds.Y && freqBtn.Bounds.Y < codexBtn.Bounds.Y && codexBtn.Bounds.Y < plusBtn.Bounds.Y) {
				t.Fatalf("vertical rail order mismatch: allY=%.1f recY=%.1f freqY=%.1f codexY=%.1f plusY=%.1f",
					allBtn.Bounds.Y, recBtn.Bounds.Y, freqBtn.Bounds.Y, codexBtn.Bounds.Y, plusBtn.Bounds.Y)
			}

			baseSearchY := searchIn.Bounds.Y
			basePlusY := plusBtn.Bounds.Y
			baseSpan := basePlusY - baseSearchY

			// Verify strictly fixed panel geometry across All, Recent, Frequent, OpenAI (Codex), Claude, AGY, and empty search (R-19).
			for _, tab := range []struct{ label, id string }{
				{"全部模型", ""},
				{"最近", "recent"},
				{"常用", "frequent"},
				{"OpenAI (Codex)", "codex"},
				{"Claude Code", "claude"},
				{"AGY", "agy"},
			} {
				if err := tt.Click(tab.label); err != nil {
					t.Fatalf("click %q: %v", tab.label, err)
				}
				if s.modelProviderTab != tab.id {
					t.Fatalf("click %q selected tab %q, want %q", tab.label, s.modelProviderTab, tab.id)
				}
				s2, ok1 := tt.AccessByRole(ui.RoleTextField, "搜索模型或供应商")
				p2, ok2 := tt.AccessByRole(ui.RoleButton, "模型与供应商")
				if !ok1 || !ok2 {
					t.Fatalf("tab %q missing search/plus controls", tab.label)
				}
				if math.Abs(float64(s2.Bounds.Y-baseSearchY)) > 0.5 || math.Abs(float64((p2.Bounds.Y-s2.Bounds.Y)-baseSpan)) > 0.5 {
					t.Fatalf("tab %q changed fixed panel height: searchY=%.1f->%.1f span=%.1f->%.1f",
						tab.label, baseSearchY, s2.Bounds.Y, baseSpan, p2.Bounds.Y-s2.Bounds.Y)
				}
			}

			// Empty search keeps identical vertical span.
			viewContext.Post(func() { s.setModelPickerSearch("zz-no-match-999") })
			tt.Frame()
			s3, ok1 := tt.AccessByRole(ui.RoleTextField, "搜索模型或供应商")
			p3, ok2 := tt.AccessByRole(ui.RoleButton, "模型与供应商")
			if !ok1 || !ok2 || math.Abs(float64((p3.Bounds.Y-s3.Bounds.Y)-baseSpan)) > 0.5 {
				t.Fatalf("empty search changed fixed panel height")
			}

			// Clicking right-zone Quick Config pill switches directly to Quick Agent & Effort Popover above the capsule.
			tt.ClickAt(ui.Point{X: quickBtn.Bounds.X + quickBtn.Bounds.W/2, Y: quickBtn.Bounds.Y + quickBtn.Bounds.H/2})
			tt.Frame()
			slider, okSlider := tt.AccessByRole(ui.RoleSlider, "思考等级")
			if !okSlider || s.modelPopOpen || s.modelEffortPopKey == "" {
				t.Fatalf("right-zone quick pill must open Quick Agent & Effort Popover with slider (okSlider=%v modelPopOpen=%v effortKey=%q)",
					okSlider, s.modelPopOpen, s.modelEffortPopKey)
			}
			if slider.Bounds.Y+slider.Bounds.H >= capBtn.Bounds.Y {
				t.Fatalf("quick config popover must attach upward above capsule: sliderBottom=%.1f capTop=%.1f",
					slider.Bounds.Y+slider.Bounds.H, capBtn.Bounds.Y)
			}
		})
	}
}

func TestModelDirectoryHoverAndKeyboardGlide(t *testing.T) {
	s := nebulaDemoDesktop("light")
	s.modelPopOpen, s.modelProviderTab = true, "codex"
	hl := observeMenuHighlight(t, "composer-model-"+s.selected+"-models-highlight")
	tt := ui.NewTester(s.view, 1360, 860)
	tt.Advance(450 * time.Millisecond)
	for _, label := range []string{"GPT-6.2-Astra", "GPT-6.1 Terra"} {
		if _, ok := tt.AccessByRole(ui.RoleButton, label); !ok {
			t.Fatalf("missing %s", label)
		}
	}
	if err := tt.Hover("GPT-6.2-Astra"); err != nil {
		t.Fatal(err)
	}
	tt.Advance(menuHighlightGlideDur + menuHighlightFadeDur)
	first := *hl
	if err := tt.Hover("GPT-6.1 Terra"); err != nil {
		t.Fatal(err)
	}
	tt.Advance(40 * time.Millisecond)
	middle := *hl
	tt.Advance(menuHighlightGlideDur)
	if !first.Visible || !middle.InFlight || !(first.Rect.Y < middle.Rect.Y && middle.Rect.Y < hl.Rect.Y) {
		t.Fatalf("hover did not glide between model rows: first=%+v mid=%+v last=%+v", first, middle, *hl)
	}
	tt.Key(0, ui.KeyDown)
	tt.Key(0, ui.KeyDown)
	tt.Advance(menuHighlightKeyDur + menuHighlightFadeDur)
	if hl.ActiveKey != first.ActiveKey || hl.InFlight {
		t.Fatalf("keyboard did not move the preview back to the second model: %+v", *hl)
	}
	if model, _ := tt.AccessByRole(ui.RoleButton, "GPT-6.2-Sol"); !model.Selected {
		t.Fatal("browsing changed the committed model")
	}
}

func TestNebulaModelPickerBrowseVsCommitAndEffortRules(t *testing.T) {
	s := nebulaDemoDesktop("dark")
	// Start on Codex GPT-6.2-Sol at Ultra (with Fast speed tier).
	s.snapshot.Threads[0].Runtime = "codex"
	s.snapshot.Threads[0].Model = "gpt-6.2-sol"
	s.snapshot.Threads[0].Effort = domain.EffortUltra
	s.snapshot.Threads[0].ServiceTier = domain.TierFast
	s.snapshot.Threads[0].ModelEfforts = map[string]domain.EffortLevel{
		domain.ModelEffortKey("codex", "gpt-6.2-sol"): domain.EffortUltra,
	}
	s.modelPopOpen = true
	s.modelProviderTab = "codex"

	tt, viewContext := newUITesterWithContext(s.view, 1360, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	// 1. Clicking Claude in left rail ONLY browses the list — committed model & capsule stay on Codex Ultra (R-29)!
	if err := tt.Click("Claude Code"); err != nil {
		t.Fatalf("click Claude Code rail icon: %v", err)
	}
	cur, _ := s.current()
	if cur.Runtime != "codex" || cur.Model != "gpt-6.2-sol" || cur.Effort != domain.EffortUltra {
		t.Fatalf("browsing rail must NOT commit agent/model change: got %+v", cur)
	}
	if !tt.HasText("Claude Opus 5.5") || !tt.HasText("Ultra") {
		t.Fatalf("expected Claude models in list while capsule stays on Codex Ultra")
	}

	// 2. Clicking Claude Opus 5.5 commits cross-agent switch, applies Opus DefaultEffort (High) via Rule ③ (R-30/R-31),
	//    clears Codex-only ServiceTier (R-36), AND immediately closes the picker (Cindy 1-click select).
	if err := tt.Click("Claude Opus 5.5"); err != nil {
		t.Fatalf("select Claude Opus 5.5: %v", err)
	}
	cur, _ = s.current()
	if cur.Runtime != "claude" || cur.Model != "opus" || cur.Effort != domain.EffortHigh {
		t.Fatalf("expected claude/opus at DefaultEffort=high, got rt=%q model=%q effort=%q", cur.Runtime, cur.Model, cur.Effort)
	}
	if cur.ServiceTier != "" {
		t.Fatalf("expected Codex ServiceTier cleared when switching to Claude (R-36), got %q", cur.ServiceTier)
	}
	if s.modelPopOpen {
		t.Fatal("selecting a model row must immediately close the picker (Cindy 1-click select)")
	}

	// 3. Re-open and click Claude Haiku 5.5 (no-effort model, R-22/R-31): auto-closes, capsule shows "默认",
	//    and Quick Config Popover omits interactive slider.
	viewContext.Post(func() {
		s.modelProviderTab = "claude"
		s.rxInit().modelProviderTab.Set(s.modelProviderTab)
		s.setModelPopOpen(true)
	})
	tt.Frame()
	if err := tt.Click("Claude Haiku 5.5"); err != nil {
		t.Fatalf("select Claude Haiku 5.5: %v", err)
	}
	cur, _ = s.current()
	if cur.Runtime != "claude" || cur.Model != "haiku" || cur.Effort != domain.EffortDefault {
		t.Fatalf("expected claude/haiku at EffortDefault, got rt=%q model=%q effort=%q", cur.Runtime, cur.Model, cur.Effort)
	}
	if _, hasCap := tt.AccessByRole(ui.RoleButton, "Claude Haiku 5.5 默认"); !hasCap {
		t.Fatal("collapsed capsule must show '默认' for no-effort model (R-22)")
	}
	if err := tt.Click("执行 Agent · 默认"); err != nil {
		t.Fatalf("open quick config popover for no-effort Haiku: %v", err)
	}
	if _, hasSlider := tt.AccessByRole(ui.RoleSlider, "思考等级"); hasSlider {
		t.Fatal("no-effort model must NOT render interactive slider (R-22)")
	}
	// 4. Switching back to Codex GPT-6.2-Sol restores saved Ultra from Thread.ModelEfforts (Rule ①, R-31)!
	viewContext.Post(func() {
		s.setModelPickerEffortPopup("")
		s.modelProviderTab = "claude"
		s.rxInit().modelProviderTab.Set(s.modelProviderTab)
		s.setModelPopOpen(true)
	})
	tt.Frame()
	codexBtn, okCodex := tt.AccessByRole(ui.RoleButton, "OpenAI (Codex)")
	if !okCodex {
		t.Fatal("missing OpenAI (Codex) rail button")
	}
	tt.ClickAt(ui.Point{X: codexBtn.Bounds.X + codexBtn.Bounds.W/2, Y: codexBtn.Bounds.Y + codexBtn.Bounds.H/2})
	tt.Frame()
	if err := tt.Click("GPT-6.2-Sol"); err != nil {
		t.Fatalf("re-select GPT-6.2-Sol: %v", err)
	}
	cur, _ = s.current()
	if cur.Runtime != "codex" || cur.Model != "gpt-6.2-sol" || cur.Effort != domain.EffortUltra {
		t.Fatalf("returning to Codex GPT-6.2-Sol must restore saved EffortUltra from ModelEfforts (R-31), got rt=%q model=%q effort=%q map=%v",
			cur.Runtime, cur.Model, cur.Effort, cur.ModelEfforts)
	}

	// 5. Same-agent switch to GPT-6.2-Astra (not yet in ModelEfforts, supports Ultra) inherits current Ultra (Rule ②, R-32)!
	viewContext.Post(func() {
		s.modelProviderTab = "codex"
		s.rxInit().modelProviderTab.Set(s.modelProviderTab)
		s.setModelPopOpen(true)
	})
	tt.Frame()
	if err := tt.Click("GPT-6.2-Astra"); err != nil {
		t.Fatalf("select same-agent GPT-6.2-Astra: %v", err)
	}
	cur, _ = s.current()
	if cur.Model != "gpt-6.2-astra" || cur.Effort != domain.EffortUltra {
		t.Fatalf("same-agent switch to model supporting Ultra should inherit Ultra (Rule ②), got model=%q effort=%q", cur.Model, cur.Effort)
	}

	// 6. Recent ("最近") tab records recent picks in MRU order and allows 1-click jump back.
	viewContext.Post(func() { s.setModelPopOpen(true) })
	tt.Frame()
	if err := tt.Click("最近"); err != nil {
		t.Fatalf("click Recent rail icon: %v", err)
	}
	for _, want := range []string{"最近使用", "GPT-6.2-Astra", "GPT-6.2-Sol", "Claude Opus 5.5"} {
		if !tt.HasText(want) {
			t.Fatalf("Recent tab missing expected model %q; texts=%v", want, tt.Texts())
		}
	}
}

func TestCindyModelFirstPickerAuthGateAndAgentSwitch(t *testing.T) {
	for _, appearance := range []string{"dark", "light"} {
		t.Run(appearance, func(t *testing.T) {
			s := nebulaDemoDesktop(appearance)
			// Simulate the exact user scenario: Claude Code CLI is installed, returns static aliases,
			// but is NOT logged in (Account.LoggedIn == false). It must NEVER show up in the picker!
			claude := s.probes["claude"]
			claude.Available = true
			claude.Account = &agent.AccountInfo{LoggedIn: false, AuthMethod: "none"}
			s.probes["claude"] = claude

			// Add Pi (with bridged Codex model + shared DeepSeek) and DimAgent (shared DeepSeek).
			ds := domain.CustomModelProvider{
				ID:      "deepseek",
				Name:    "DeepSeek",
				API:     domain.ProviderAPIOpenAICompletions,
				BaseURL: "https://api.deepseek.com/v1",
				APIKey:  "sk-test",
				Enabled: true,
				Agents:  []string{"codex", "pi", "dim"},
				Models: []domain.CustomModelEntry{
					{ID: "deepseek-chat", Name: "DeepSeek V3", Enabled: true, ContextWindow: 128_000},
				},
			}
			s.runtimeSettings.ModelProviders = []domain.CustomModelProvider{ds}
			codexInfo := s.probes["codex"]
			codexInfo.Models = append(codexInfo.Models, domain.ModelInfo{
				ID: "deepseek/deepseek-chat", Name: "DeepSeek V3", CustomProviderID: "deepseek", ResolvedID: "deepseek-chat",
			})
			s.probes["codex"] = codexInfo
			s.probes["pi"] = agent.Info{
				Name:      "Pi",
				Available: true,
				Models: []domain.ModelInfo{
					{ID: "openai-codex/gpt-6.2-sol", Name: "GPT-6.2-Sol (openai-codex)", Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortXHigh, domain.EffortMax, domain.EffortUltra}},
					{ID: "deepseek/deepseek-chat", Name: "DeepSeek V3", CustomProviderID: "deepseek", ResolvedID: "deepseek-chat"},
				},
			}
			s.probes["dim"] = agent.Info{
				Name:      "DimAgent",
				Available: true,
				Account:   &agent.AccountInfo{LoggedIn: false},
				Models: []domain.ModelInfo{
					{ID: "openai-codex/gpt-6.2-sol", Name: "GPT-6.2-Sol (openai-codex)", Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortXHigh, domain.EffortMax, domain.EffortUltra}},
					{ID: "deepseek/deepseek-chat", Name: "DeepSeek V3", CustomProviderID: "deepseek", ResolvedID: "deepseek-chat"},
				},
			}

			s.modelPopOpen = true
			s.modelProviderTab = "" // Cindy-style All Models view (deduplicated by real provider)

			tt, viewContext := newUITesterWithContext(s.view, 1360, 860)
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
			tt.Frame()

			// 1. Unlogged-in Claude Code & unlogged-in DimAgent OAuth MUST NOT appear on rail!
			if _, ok := tt.AccessByRole(ui.RoleButton, "Claude Code"); ok {
				t.Fatal("unlogged-in Claude Code must NOT appear on picker left rail")
			}
			if _, ok := tt.AccessByRole(ui.RoleButton, "DimAgent"); ok {
				t.Fatal("unlogged-in DimAgent OAuth must NOT appear on picker left rail")
			}
			if tt.HasText("Claude Opus 5.5") || tt.HasText("Claude Sonnet 5.5") || tt.HasText("Claude Haiku 5.5") {
				t.Fatalf("unlogged-in Claude Code static models must NOT appear in picker; texts=%v", tt.Texts())
			}

			// 2. Deduplicated models grouped by real provider: OpenAI (Codex), AGY, DeepSeek.
			for _, want := range []string{"OpenAI (Codex)", "GPT-6.2-Sol", "AGY", "Gemini 4 Neon", "DeepSeek", "DeepSeek V3"} {
				if !tt.HasText(want) {
					t.Fatalf("missing expected Cindy picker item %q; texts=%v", want, tt.Texts())
				}
			}

			// 3. Clicking row-end Quick Config pill opens the side-floating Cindy Config Card (picker stays open!)
			//    allowing instant Execution Agent switching: Codex <-> Pi <-> DimAgent!
			cfgBtn, okCfg := tt.AccessByRole(ui.RoleButton, "配置模型: GPT-6.2-Sol")
			if !okCfg {
				t.Fatalf("expected row-end Quick Config button for GPT-6.2-Sol; texts=%v", tt.Texts())
			}
			tt.ClickAt(ui.Point{X: cfgBtn.Bounds.X + cfgBtn.Bounds.W/2, Y: cfgBtn.Bounds.Y + cfgBtn.Bounds.H/2})
			tt.Frame()

			piSwitchBtn, okPi := tt.AccessByRole(ui.RoleButton, "执行 Agent · Pi")
			if !okPi {
				t.Fatalf("expected side Cindy Config Card for GPT-6.2-Sol to offer Pi agent switch; texts=%v", tt.Texts())
			}
			dimCodexBtn, okDimCodex := tt.AccessByRole(ui.RoleButton, "执行 Agent · DimAgent")
			if !okDimCodex {
				t.Fatalf("expected side Cindy Config Card for GPT-6.2-Sol to offer DimAgent switch; texts=%v", tt.Texts())
			}
			saveShotIfRequested(t, "picker-cindy-codex-all-agents-"+appearance, tt.Image())

			tt.ClickAt(ui.Point{X: piSwitchBtn.Bounds.X + piSwitchBtn.Bounds.W/2, Y: piSwitchBtn.Bounds.Y + piSwitchBtn.Bounds.H/2})
			tt.Frame()
			cur, _ := s.current()
			if cur.Runtime != "pi" || cur.Model != "openai-codex/gpt-6.2-sol" {
				t.Fatalf("clicking Pi agent pill should switch to pi/openai-codex/gpt-6.2-sol, got rt=%q model=%q", cur.Runtime, cur.Model)
			}

			dimCodexBtn, okDimCodex = tt.AccessByRole(ui.RoleButton, "执行 Agent · DimAgent")
			if !okDimCodex {
				t.Fatal("expected DimAgent switch pill after switching GPT-6.2-Sol to Pi")
			}
			tt.ClickAt(ui.Point{X: dimCodexBtn.Bounds.X + dimCodexBtn.Bounds.W/2, Y: dimCodexBtn.Bounds.Y + dimCodexBtn.Bounds.H/2})
			tt.Frame()
			cur, _ = s.current()
			if cur.Runtime != "dim" || cur.Model != "openai-codex/gpt-6.2-sol" {
				t.Fatalf("clicking DimAgent pill should switch to dim/openai-codex/gpt-6.2-sol, got rt=%q model=%q", cur.Runtime, cur.Model)
			}

			codexSwitchBtn, okCodex := tt.AccessByRole(ui.RoleButton, "执行 Agent · Codex")
			if !okCodex {
				t.Fatal("expected Codex agent switch pill after switching to DimAgent")
			}
			tt.ClickAt(ui.Point{X: codexSwitchBtn.Bounds.X + codexSwitchBtn.Bounds.W/2, Y: codexSwitchBtn.Bounds.Y + codexSwitchBtn.Bounds.H/2})
			tt.Frame()
			cur, _ = s.current()
			if cur.Runtime != "codex" || cur.Model != "gpt-6.2-sol" {
				t.Fatalf("clicking Codex agent pill should switch back to codex/gpt-6.2-sol, got rt=%q model=%q", cur.Runtime, cur.Model)
			}

			// 4. Custom provider model (DeepSeek V3) is switchable across Codex / Pi / DimAgent (NEVER AGY!).
			if err := tt.Click("DeepSeek"); err != nil {
				t.Fatalf("click DeepSeek provider rail button: %v", err)
			}
			if err := tt.Click("DeepSeek V3"); err != nil {
				t.Fatalf("select DeepSeek V3: %v", err)
			}
			cur, _ = s.current()
			if cur.Runtime != "codex" || cur.Model != "deepseek/deepseek-chat" {
				t.Fatalf("selecting DeepSeek V3 from Codex should keep Codex, got rt=%q model=%q", cur.Runtime, cur.Model)
			}
			if s.modelPopOpen {
				t.Fatal("selecting DeepSeek V3 should auto-close model picker")
			}
			// Open right-zone Quick Agent & Effort Popover to switch DeepSeek V3 to DimAgent.
			if err := tt.Click("执行 Agent · 默认"); err != nil {
				t.Fatalf("open quick config popover for DeepSeek V3: %v", err)
			}
			if _, hasAGY := tt.AccessByRole(ui.RoleButton, "执行 Agent · AGY"); hasAGY {
				t.Fatal("custom provider model must NEVER offer AGY as execution agent")
			}
			dimSwitchBtn, okDim := tt.AccessByRole(ui.RoleButton, "执行 Agent · DimAgent")
			if !okDim {
				t.Fatalf("expected DeepSeek V3 quick config popover to offer DimAgent switch; texts=%v", tt.Texts())
			}
			tt.ClickAt(ui.Point{X: dimSwitchBtn.Bounds.X + dimSwitchBtn.Bounds.W/2, Y: dimSwitchBtn.Bounds.Y + dimSwitchBtn.Bounds.H/2})
			tt.Frame()
			cur, _ = s.current()
			if cur.Runtime != "dim" || cur.Model != "deepseek/deepseek-chat" {
				t.Fatalf("clicking DimAgent pill should switch to dim/deepseek/deepseek-chat, got rt=%q model=%q", cur.Runtime, cur.Model)
			}

			// 5. AGY model (Gemini 4 Neon) auto-switches to AGY and strictly locks to AGY client ONLY!
			if err := tt.Click("换模型"); err != nil {
				t.Fatalf("click 换模型 from quick config popover: %v", err)
			}
			if err := tt.Click("AGY"); err != nil {
				t.Fatalf("click AGY provider rail button: %v", err)
			}
			if err := tt.Click("Gemini 4 Neon"); err != nil {
				t.Fatalf("select Gemini 4 Neon: %v", err)
			}
			cur, _ = s.current()
			if cur.Runtime != "agy" || cur.Model != "gemini-4-neon" {
				t.Fatalf("selecting AGY model should switch to agy/gemini-4-neon, got rt=%q model=%q", cur.Runtime, cur.Model)
			}
			if err := tt.Click("执行 Agent · 高"); err != nil {
				t.Fatalf("open quick config popover for Gemini 4 Neon: %v", err)
			}
			if !tt.HasText("仅限 AGY 客户端") {
				t.Fatalf("AGY model must show client-only restriction; texts=%v", tt.Texts())
			}
			if _, hasCodex := tt.AccessByRole(ui.RoleButton, "执行 Agent · Codex"); hasCodex {
				t.Fatal("AGY model must NOT offer Codex in Execution Agent switcher")
			}
			if _, hasPi := tt.AccessByRole(ui.RoleButton, "执行 Agent · Pi"); hasPi {
				t.Fatal("AGY model must NOT offer Pi in Execution Agent switcher")
			}
			if appearance == "dark" {
				saveShotIfRequested(t, "picker-cindy-agy-locked-dark", tt.Image())
			}

			// 6. Once Claude Code logs in, its OAuth models appear and strictly lock to Claude Code client ONLY!
			claude.Account = &agent.AccountInfo{LoggedIn: true, AuthMethod: "oauth", Plan: "Max"}
			viewContext.Post(func() {
				s.probes["claude"] = claude
				s.bumpProbes()
			})
			tt.Frame()
			if err := tt.Click("换模型"); err != nil {
				t.Fatalf("click 换模型 to open picker for Claude Code: %v", err)
			}
			if err := tt.Click("Claude Code"); err != nil {
				t.Fatalf("logged-in Claude Code should appear on left rail: %v", err)
			}
			if err := tt.Click("Claude Opus 5.5"); err != nil {
				t.Fatalf("select Claude Opus 5.5: %v", err)
			}
			cur, _ = s.current()
			if cur.Runtime != "claude" || cur.Model != "opus" {
				t.Fatalf("selecting Claude OAuth model should switch to claude/opus, got rt=%q model=%q", cur.Runtime, cur.Model)
			}
			if err := tt.Click("执行 Agent · 高"); err != nil {
				t.Fatalf("open quick config popover for Claude Opus 5.5: %v", err)
			}
			if !tt.HasText("仅限 Claude Code 客户端") {
				t.Fatalf("Claude OAuth model must show client-only restriction; texts=%v", tt.Texts())
			}
			if _, hasCodex := tt.AccessByRole(ui.RoleButton, "执行 Agent · Codex"); hasCodex {
				t.Fatal("Claude OAuth model must NOT offer Codex in Execution Agent switcher")
			}
			if appearance == "light" {
				saveShotIfRequested(t, "picker-cindy-claude-locked-light", tt.Image())
			}

			// 6b. Once DimAgent OAuth logs in, its own Dim native OAuth models appear under DimAgent
			//     and strictly lock to DimAgent ONLY (never offering Codex/Pi/Claude/AGY, and never
			//     duplicating bridged openai-codex/* models inside DimAgent's OAuth group).
			dimInfo := s.probes["dim"]
			dimInfo.Account = &agent.AccountInfo{LoggedIn: true, AuthMethod: "oauth", Email: "dim@example.com", Plan: "Pro"}
			dimInfo.Models = append([]domain.ModelInfo{
				{ID: "dim/dim-pro-1", Name: "Dim Pro 1", Efforts: []domain.EffortLevel{domain.EffortMedium, domain.EffortHigh}},
			}, dimInfo.Models...)
			viewContext.Post(func() {
				s.probes["dim"] = dimInfo
				s.bumpProbes()
			})
			tt.Frame()
			if err := tt.Click("换模型"); err != nil {
				t.Fatalf("click 换模型 to open picker for DimAgent: %v", err)
			}
			if err := tt.Click("DimAgent"); err != nil {
				t.Fatalf("logged-in DimAgent OAuth should appear on left rail: %v", err)
			}
			if tt.HasText("GPT-6.2-Sol") {
				t.Fatalf("DimAgent OAuth group must NOT duplicate bridged OpenAI (Codex) models; texts=%v", tt.Texts())
			}
			if err := tt.Click("Dim Pro 1"); err != nil {
				t.Fatalf("select Dim Pro 1: %v", err)
			}
			cur, _ = s.current()
			if cur.Runtime != "dim" || cur.Model != "dim/dim-pro-1" {
				t.Fatalf("selecting Dim OAuth model should switch to dim/dim/dim-pro-1, got rt=%q model=%q", cur.Runtime, cur.Model)
			}
			if err := tt.Click("执行 Agent · 高"); err != nil {
				t.Fatalf("open quick config popover for Dim Pro 1: %v", err)
			}
			if !tt.HasText("仅限 DimAgent 客户端") {
				t.Fatalf("DimAgent OAuth model must show client-only restriction; texts=%v", tt.Texts())
			}
			if _, hasCodex := tt.AccessByRole(ui.RoleButton, "执行 Agent · Codex"); hasCodex {
				t.Fatal("DimAgent OAuth model must NOT offer Codex in Execution Agent switcher")
			}
			if _, hasPi := tt.AccessByRole(ui.RoleButton, "执行 Agent · Pi"); hasPi {
				t.Fatal("DimAgent OAuth model must NOT offer Pi in Execution Agent switcher")
			}
			saveShotIfRequested(t, "picker-cindy-dim-locked-"+appearance, tt.Image())

			// 7. Search matches provider & deduplicated models; ＋ opens Settings > Model Providers.
			if err := tt.Click("换模型"); err != nil {
				t.Fatalf("re-open model picker via 换模型: %v", err)
			}
			viewContext.Post(func() { s.setModelPickerSearch("deepseek") })
			tt.Frame()
			if !tt.HasText("DeepSeek") || !tt.HasText("DeepSeek V3") {
				t.Fatalf("search for 'deepseek' should show matching provider + model; texts=%v", tt.Texts())
			}
			viewContext.Post(func() { s.setModelPickerSearch("") })
			tt.Frame()
			if err := tt.Click("模型与供应商"); err != nil {
				t.Fatalf("click ＋ Model Providers button: %v", err)
			}
			if !s.settings || s.settingsTab != 10 {
				t.Fatalf("clicking ＋ in picker rail should open Settings > Model Providers (tab 10), open=%v tab=%d", s.settings, s.settingsTab)
			}
		})
	}
}

func TestNebulaWorkbenchLocksToolbarBannerSettledAndShortcuts(t *testing.T) {
	s := nebulaDemoDesktop("dark")
	tt, viewContext := newUITesterWithContext(s.view, 1360, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	// 1. Connected state shows ZERO "后台已连接" badge/banner (R-40).
	if tt.HasText("后台已连接") || tt.HasText("后台连接已断开") {
		t.Fatal("connected state must not display any connection status text (R-40)")
	}

	// 2. Archived sessions are hidden from the home sidebar (moved to Settings -> 已归档会话).
	if tt.HasText("已收尾") || tt.HasText("初始化仓库脚手架") {
		t.Fatal("archived thread and legacy 已收尾 section must not be shown on the home sidebar")
	}

	// 3. Toolbar order: Attachment < Speed < Permission < Model Capsule < Send (R-38).
	attBtn, ok1 := tt.AccessByRole(ui.RoleButton, "添加附件")
	spdBtn, ok2 := tt.AccessByRole(ui.RoleButton, "响应速度 · Fast")
	permBtn, ok3 := tt.AccessByRole(ui.RoleButton, "完全访问")
	capBtn, ok4 := tt.AccessByRole(ui.RoleButton, "GPT-6.2-Sol 高")
	sendBtn, ok5 := tt.AccessByRole(ui.RoleButton, "发送")
	if !ok1 || !ok2 || !ok3 || !ok4 || !ok5 {
		t.Fatalf("missing toolbar controls: att=%v spd=%v perm=%v cap=%v send=%v", ok1, ok2, ok3, ok4, ok5)
	}
	if !(attBtn.Bounds.X < spdBtn.Bounds.X && spdBtn.Bounds.X < permBtn.Bounds.X && permBtn.Bounds.X < capBtn.Bounds.X && capBtn.Bounds.X < sendBtn.Bounds.X) {
		t.Fatalf("toolbar order mismatch (R-38): att=%.0f spd=%.0f perm=%.0f cap=%.0f send=%.0f",
			attBtn.Bounds.X, spdBtn.Bounds.X, permBtn.Bounds.X, capBtn.Bounds.X, sendBtn.Bounds.X)
	}

	// 4. Speed button disabled on non-Codex runtime (Claude, R-38).
	viewContext.Post(func() { s.setSelected("thr-2") }) // Claude thread
	tt.Frame()
	if spdCl, ok := tt.AccessByRole(ui.RoleButton, "响应速度 · 标准"); !ok || !spdCl.Disabled {
		t.Fatalf("speed toolbar button must be disabled on non-Codex thread (R-38), ok=%v disabled=%v", ok, spdCl.Disabled)
	}

	// 5. Reviewer session displays static model tag, no interactive picker button (R-35).
	viewContext.Post(func() { s.setSelected("thr-3") }) // Reviewer thread
	tt.Frame()
	if !tt.HasText("Claude Opus 5.5") || tt.HasText("思考等级") {
		t.Fatal("reviewer thread must display static model pill without interactive picker (R-35)")
	}
	if _, hasBtn := tt.AccessByRole(ui.RoleButton, "Claude Opus 5.5 高"); hasBtn {
		t.Fatal("reviewer thread must NOT render interactive model picker button (R-35)")
	}

	// 6. Task session (non-reviewer) locks picker read-only with amber lock bar (R-34).
	viewContext.Post(func() {
		s.snapshot.Threads[0].TaskID = "task-99"
		s.snapshot.Threads[0].Role = "implementer"
		s.syncThreadsSignals()
		s.setSelected("thr-1")
		s.setModelPopOpen(true)
	})
	tt.Frame()
	if !tt.HasText("任务会话固定用 Codex · 只读") || !tt.HasText("🔒 只读") {
		t.Fatalf("task session picker must display amber lock bar and '🔒 只读' badge (R-34)")
	}
	// 7. Running disables model capsule (R-33).
	viewContext.Post(func() {
		s.snapshot.Threads[0].TaskID = ""
		s.snapshot.Threads[0].Role = ""
		s.syncThreadsSignals()
		s.setModelPopOpen(false)
		s.snapshot.Runs = []domain.Run{{ID: "run-1", ThreadID: "thr-1", State: domain.Running}}
		s.runsChanged()
		s.syncRunsSignals()
	})
	tt.Frame()
	if capRun, ok := tt.AccessByRole(ui.RoleButton, "GPT-6.2-Sol 高"); !ok || !capRun.Disabled {
		t.Fatalf("running thread must disable model capsule (R-33), ok=%v disabled=%v", ok, capRun.Disabled)
	}
	// 8. Disconnected shows amber banner and disables model capsule; reconnect shows transient green banner (R-33, R-41).
	viewContext.Post(func() {
		s.snapshot.Runs = nil
		s.runsChanged()
		s.syncRunsSignals()
		s.setConnected(false)
	})
	tt.Frame()
	if !tt.HasText("后台连接已断开 · 正在重连…") || !tt.HasText("重试") {
		t.Fatal("disconnected state must show amber connection banner with Retry button (R-41)")
	}
	if capDisc, ok := tt.AccessByRole(ui.RoleButton, "GPT-6.2-Sol 高"); !ok || !capDisc.Disabled {
		t.Fatalf("disconnected state must disable model capsule (R-33), ok=%v disabled=%v", ok, capDisc.Disabled)
	}
	viewContext.Post(func() { s.setConnected(true) })
	tt.Frame()
	if !tt.HasText("已重新连接") {
		t.Fatal("reconnecting must briefly show green '已重新连接' banner (R-41)")
	}
	tt.Advance(2500 * time.Millisecond)
	if tt.HasText("已重新连接") {
		t.Fatal("green reconnected banner must auto-dismiss after 2.4s (Spec 3.5 / R-41)")
	}

	// 9. New Session with 0 available agents disables model capsule (R-37).
	viewContext.Post(func() {
		s.openNew()
		for id, info := range s.probes {
			info.Available = false
			s.probes[id] = info
		}
		s.bumpProbes()
		s.setNewModelPopOpen(false)
	})
	tt.Frame()
	if capNew, ok := tt.AccessByRole(ui.RoleButton, "GPT-6.2-Sol 高"); !ok || !capNew.Disabled {
		t.Fatalf("new session with 0 available agents must disable model capsule (R-37), ok=%v disabled=%v", ok, capNew.Disabled)
	}

	// 10. Global Ctrl+M toggles model picker on active thread.
	viewContext.Post(func() {
		s.setComposingNew(false)
		s.setSelected("thr-1")
		codexInfo := s.probes["codex"]
		codexInfo.Available = true
		s.probes["codex"] = codexInfo
		s.bumpProbes()
		s.setModelPopOpen(false)
	})
	tt.Frame()
	tt.Key(ui.Cmd, ui.KeyM)
	if !s.modelPopOpen {
		t.Fatal("Ctrl+M shortcut should open model picker")
	}
	tt.Key(ui.Cmd, ui.KeyM)
	if s.modelPopOpen {
		t.Fatal("second Ctrl+M shortcut should close model picker")
	}
}

func TestAGYOrchestratorDualRoleDeckAndSettings(t *testing.T) {
	s := demoDesktop()
	s.prefs.Language = "zh-CN"
	s.prefs.Appearance = "light"
	s.snapshot.Approvals = nil

	agyInfo := s.probes["agy"]
	agyInfo.Available = true
	agyInfo.Models = []domain.ModelInfo{
		{ID: "gemini-4-neon", Name: "Gemini 4 Neon", IsDefault: true, Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortXHigh}, DefaultEffort: domain.EffortHigh},
		{ID: "gemini-4-carbon", Name: "Gemini 4 Carbon", Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh}, DefaultEffort: domain.EffortHigh},
		{ID: "gemini-4-argon", Name: "Gemini 4 Argon", Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh}, DefaultEffort: domain.EffortHigh},
		{ID: "gemini-4-hydrogen", Name: "Gemini 4 Hydrogen", Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortXHigh}, DefaultEffort: domain.EffortHigh},
		{
			ID:      "gemini-pro-orchestrator-neon",
			Name:    "Orchestrator",
			Aliases: []string{"gemini-pro-orchestrator", "gemini-pro-orchestrator-argon"},
			Orchestrator: &domain.OrchestratorRoleOptions{
				Planners:        []string{"gemini-4-neon", "gemini-4-carbon", "gemini-4-argon", "claude-opus-5-5"},
				Executors:       []string{"gemini-4-hydrogen", "claude-sonnet-5-5"},
				DefaultPlanner:  "gemini-4-neon",
				DefaultExecutor: "gemini-4-hydrogen",
			},
		},
		{ID: "claude-opus-5-5", Name: "Claude Opus 5.5", Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh}, DefaultEffort: domain.EffortHigh},
		{ID: "claude-sonnet-5-5", Name: "Claude Sonnet 5.5", Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh}, DefaultEffort: domain.EffortHigh},
	}
	s.probes["agy"] = agyInfo

	// Switch active thread to AGY Orchestrator and open right-zone Quick Config Popover.
	s.snapshot.Threads[0].Runtime = "agy"
	s.snapshot.Threads[0].Model = "gemini-pro-orchestrator-neon"
	s.selected = s.snapshot.Threads[0].ID
	s.modelPopOpen = false
	s.modelEffortPopKey = ""

	tt, viewContext := newUITesterWithContext(s.view, 1280, 820)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	if err := tt.Click("执行 Agent · Neon / Hydrogen"); err != nil {
		t.Fatalf("click right-zone Orchestrator quick config pill: %v", err)
	}

	for _, want := range []string{"Orchestrator", "Neon / Hydrogen", "计划", "执行", "Gemini 4 Neon", "Gemini 4 Hydrogen", "1/4", "1/2"} {
		if !tt.HasText(want) {
			t.Fatalf("expected Orchestrator dual-role deck text %q, got texts=%v", want, tt.Texts())
		}
	}
	if tt.HasText("Think...") || tt.HasText("Thinking") {
		t.Fatalf("expected no truncated 'Thinking' label in Orchestrator deck, texts=%v", tt.Texts())
	}
	// Both Planner and Executor must expose native draggable Slider controls
	// and sit comfortably inside the popover bounds without clipping.
	var plannerSlider, executorSlider ui.AccessInfo
	for _, slLabel := range []string{"计划 思考等级", "执行 思考等级"} {
		n, ok := tt.AccessByRole(ui.RoleSlider, slLabel)
		if !ok {
			t.Fatalf("expected draggable slider %q in Orchestrator deck", slLabel)
		}
		if n.Bounds.W < 240 {
			t.Fatalf("expected full-width draggable slider %q (>=240px), got bounds=%+v", slLabel, n.Bounds)
		}
		if slLabel == "计划 思考等级" {
			plannerSlider = n
		} else {
			executorSlider = n
		}
	}
	if executorSlider.Bounds.Y <= plannerSlider.Bounds.Y {
		t.Fatalf("expected Executor slider below Planner slider: planner=%+v executor=%+v", plannerSlider.Bounds, executorSlider.Bounds)
	}

	// Verify actual pointer dragging on the Planner Flow Capsule slider updates PlannerEffort (from high -> low).
	startX := plannerSlider.Bounds.X + plannerSlider.Bounds.W*0.75
	endX := plannerSlider.Bounds.X + 10
	midY := plannerSlider.Bounds.Y + plannerSlider.Bounds.H*0.55
	tt.Press(ui.Point{X: startX, Y: midY}, 0)
	tt.Frame()
	tt.MoveTo(ui.Point{X: endX, Y: midY})
	tt.Frame()
	tt.Release(ui.Point{X: endX, Y: midY})
	tt.Frame()
	if s.snapshot.Threads[0].Orchestrator == nil || s.snapshot.Threads[0].Orchestrator.PlannerEffort != domain.EffortLow {
		t.Fatalf("expected dragging Planner slider to set PlannerEffort=low, got %+v", s.snapshot.Threads[0].Orchestrator)
	}

	clickBtn := func(label string) {
		t.Helper()
		b, ok := tt.AccessByRole(ui.RoleButton, label)
		if !ok {
			t.Fatalf("missing button %q, texts=%v", label, tt.Texts())
		}
		tt.ClickAt(ui.Point{X: b.Bounds.X + b.Bounds.W/2, Y: b.Bounds.Y + b.Bounds.H/2})
		tt.Frame()
	}

	// Cycle Planner to Gemini 4 Carbon and change Executor to Claude Sonnet 5.5 + Medium effort.
	clickBtn("计划 next")
	clickBtn("执行 next")
	clickBtn("执行 中")

	orch := s.snapshot.Threads[0].Orchestrator
	if orch == nil || orch.PlannerModel != "gemini-4-carbon" || orch.ExecutorModel != "claude-sonnet-5-5" || orch.ExecutorEffort != domain.EffortMedium {
		t.Fatalf("unexpected updated thread orchestrator config: %+v", orch)
	}
	if !tt.HasText("Carbon / Sonnet 5.5") {
		t.Fatalf("expected collapsed capsule updated to 'Carbon / Sonnet 5.5', texts=%v", tt.Texts())
	}

	// Settings -> Agents -> AGY with default model = Orchestrator shows Planner & Executor rows + draggable sliders.
	cfg := s.settingsDraft.ConfigFor("agy")
	cfg.Model = "gemini-pro-orchestrator-neon"
	viewContext.Post(func() {
		s.setModelPickerEffortPopup("")
		s.setModelPopOpen(false)
		s.runtimeSettings.Runtimes["agy"] = cfg
		s.settingsDraft.Runtimes["agy"] = cfg
		s.openSettings(1, "agy")
	})
	tt.Frame()
	for _, want := range []string{"计划模型", "执行模型"} {
		if !tt.HasText(want) {
			t.Fatalf("expected AGY settings orchestrator row %q, texts=%v", want, tt.Texts())
		}
	}
	for _, slLabel := range []string{"计划模型 思考等级", "执行模型 思考等级"} {
		if _, ok := tt.AccessByRole(ui.RoleSlider, slLabel); !ok {
			t.Fatalf("expected draggable slider %q in AGY Settings orchestrator rows", slLabel)
		}
	}
	cfg.Orchestrator = &domain.OrchestratorConfig{PlannerModel: "gemini-4-carbon", PlannerEffort: domain.EffortLow}
	viewContext.Post(func() {
		s.settingsDraft.Runtimes["agy"] = cfg
		s.bumpSettings()
	})
	tt.Frame()
	if !s.settingsDirty() {
		t.Fatal("editing only an AGY role must enable settings save")
	}
	viewContext.Post(s.saveRuntimeSettings)
	tt.Frame()
	saved := s.runtimeSettings.ConfigFor("agy").Orchestrator
	if saved == nil || *saved != *cfg.Orchestrator || s.settingsDirty() {
		t.Fatalf("role-only edit did not persist: %+v", saved)
	}
}

func TestCindyCompactStudioLayoutAndSettle(t *testing.T) {
	for _, appearance := range []string{"light", "dark"} {
		t.Run(appearance, func(t *testing.T) {
			s := nebulaDemoDesktop(appearance)
			magpie := domain.CustomModelProvider{
				ID:      "magpie",
				Name:    "Magpie (本地网关)",
				API:     domain.ProviderAPIOpenAICompletions,
				BaseURL: "https://magpie.local/v1",
				APIKey:  "sk-test",
				Enabled: true,
				Agents:  []string{"codex", "claude", "pi", "dim"},
				Models: []domain.CustomModelEntry{
					{ID: "group/routing-auto", Name: "Claude Opus 5.5 · routing group", Enabled: true, ContextWindow: 1_000_000},
				},
			}
			ds := domain.CustomModelProvider{
				ID:      "deepseek",
				Name:    "DeepSeek",
				API:     domain.ProviderAPIOpenAICompletions,
				BaseURL: "https://api.deepseek.com/v1",
				APIKey:  "sk-test",
				Enabled: true,
				Agents:  []string{"codex", "pi", "dim"},
				Models: []domain.CustomModelEntry{
					{ID: "deepseek-chat", Name: "DeepSeek V3", Enabled: true, ContextWindow: 128_000},
				},
			}
			s.runtimeSettings.ModelProviders = []domain.CustomModelProvider{magpie, ds}
			codexInfo := s.probes["codex"]
			codexInfo.Models = append(codexInfo.Models,
				domain.ModelInfo{ID: "magpie/group/routing-auto", Name: "Claude Opus 5.5 · routing group", CustomProviderID: "magpie", ResolvedID: "group/routing-auto"},
				domain.ModelInfo{ID: "deepseek/deepseek-chat", Name: "DeepSeek V3", CustomProviderID: "deepseek", ResolvedID: "deepseek-chat"},
			)
			s.probes["codex"] = codexInfo
			claudeInfo := s.probes["claude"]
			claudeInfo.Models = append(claudeInfo.Models, domain.ModelInfo{
				ID: "magpie/group/routing-auto", Name: "Claude Opus 5.5 · routing group", CustomProviderID: "magpie", ResolvedID: "group/routing-auto",
			})
			s.probes["claude"] = claudeInfo
			s.probes["pi"] = agent.Info{
				Name:      "Pi",
				Available: true,
				Models: []domain.ModelInfo{
					{ID: "openai-codex/gpt-6.2-sol", Name: "GPT-6.2-Sol (openai-codex)", Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortXHigh, domain.EffortMax, domain.EffortUltra}},
					{ID: "magpie/group/routing-auto", Name: "Claude Opus 5.5 · routing group", CustomProviderID: "magpie", ResolvedID: "group/routing-auto"},
					{ID: "deepseek/deepseek-chat", Name: "DeepSeek V3", CustomProviderID: "deepseek", ResolvedID: "deepseek-chat"},
				},
			}
			s.probes["dim"] = agent.Info{
				Name:      "DimAgent",
				Available: true,
				Models: []domain.ModelInfo{
					{ID: "openai-codex/gpt-6.2-sol", Name: "GPT-6.2-Sol (openai-codex)", Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortXHigh, domain.EffortMax, domain.EffortUltra}},
					{ID: "magpie/group/routing-auto", Name: "Claude Opus 5.5 · routing group", CustomProviderID: "magpie", ResolvedID: "group/routing-auto"},
					{ID: "deepseek/deepseek-chat", Name: "DeepSeek V3", CustomProviderID: "deepseek", ResolvedID: "deepseek-chat"},
				},
			}

			s.modelPopOpen = true
			s.modelProviderTab = ""

			tt, viewContext := newUITesterWithContext(s.view, 1360, 860)
			tt.Frame()
			tt.Advance(400 * time.Millisecond)

			// 1. Cindy v2 Full-Height Layout: Left 44px vertical icon rail + Right full-height directory (408px wide).
			//    All 5 providers (Codex, Claude, AGY, Magpie, DeepSeek) sit cleanly without ANY horizontal clipping!
			searchIn, okSearch := tt.AccessByRole(ui.RoleTextField, "搜索模型或供应商")
			allBtn, okAll := tt.AccessByRole(ui.RoleButton, "全部模型")
			recBtn, okRec := tt.AccessByRole(ui.RoleButton, "最近")
			freqBtn, okFreq := tt.AccessByRole(ui.RoleButton, "常用")
			codexRail, okCodexR := tt.AccessByRole(ui.RoleButton, "OpenAI (Codex)")
			magpieRail, okMagpieR := tt.AccessByRole(ui.RoleButton, "Magpie (本地网关)")
			dsRail, okDsR := tt.AccessByRole(ui.RoleButton, "DeepSeek")
			plusBtn, okPlus := tt.AccessByRole(ui.RoleButton, "模型与供应商")
			modelRow, okModel := tt.AccessByRole(ui.RoleButton, "GPT-6.2-Sol")
			if !okSearch || !okAll || !okRec || !okFreq || !okCodexR || !okMagpieR || !okDsR || !okPlus || !okModel {
				t.Fatalf("missing vertical rail or model row: search=%v all=%v rec=%v freq=%v codex=%v magpie=%v ds=%v plus=%v model=%v",
					okSearch, okAll, okRec, okFreq, okCodexR, okMagpieR, okDsR, okPlus, okModel)
			}
			panelSpanW := (searchIn.Bounds.X + searchIn.Bounds.W) - allBtn.Bounds.X + 20
			if panelSpanW > 428 {
				t.Fatalf("Cindy v2 picker width should stay compact (~408px), got %.1f", panelSpanW)
			}
			if math.Abs(float64(allBtn.Bounds.X-recBtn.Bounds.X)) > 3 ||
				math.Abs(float64(allBtn.Bounds.X-freqBtn.Bounds.X)) > 3 ||
				math.Abs(float64(allBtn.Bounds.X-codexRail.Bounds.X)) > 3 ||
				math.Abs(float64(allBtn.Bounds.X-magpieRail.Bounds.X)) > 3 ||
				math.Abs(float64(allBtn.Bounds.X-dsRail.Bounds.X)) > 3 ||
				math.Abs(float64(allBtn.Bounds.X-plusBtn.Bounds.X)) > 3 {
				t.Fatalf("all left vertical rail icons must align in a single vertical column: allX=%.1f recX=%.1f freqX=%.1f codexX=%.1f magpieX=%.1f dsX=%.1f plusX=%.1f",
					allBtn.Bounds.X, recBtn.Bounds.X, freqBtn.Bounds.X, codexRail.Bounds.X, magpieRail.Bounds.X, dsRail.Bounds.X, plusBtn.Bounds.X)
			}
			if allBtn.Bounds.X+allBtn.Bounds.W > searchIn.Bounds.X {
				t.Fatalf("vertical rail must stay strictly left of search/list: railRight=%.1f searchX=%.1f",
					allBtn.Bounds.X+allBtn.Bounds.W, searchIn.Bounds.X)
			}
			if searchIn.Bounds.Y+searchIn.Bounds.H > modelRow.Bounds.Y {
				t.Fatalf("search bar must sit above model list: searchBottom=%.1f modelTop=%.1f",
					searchIn.Bounds.Y+searchIn.Bounds.H, modelRow.Bounds.Y)
			}
			saveShotIfRequested(t, "picker-cindy-v2-full-"+appearance, tt.Image())

			// 2. Clicking row-end Quick Config pill opens the 262px side-floating Cindy Config Card to the LEFT of the picker!
			cfgBtn, okCfg := tt.AccessByRole(ui.RoleButton, "配置模型: GPT-6.2-Sol")
			if !okCfg {
				t.Fatal("missing row-end Configure model pill for GPT-6.2-Sol")
			}
			tt.ClickAt(ui.Point{X: cfgBtn.Bounds.X + cfgBtn.Bounds.W/2, Y: cfgBtn.Bounds.Y + cfgBtn.Bounds.H/2})
			tt.Advance(300 * time.Millisecond)

			codexPill, okCC := tt.AccessByRole(ui.RoleButton, "执行 Agent · Codex")
			piPill, okPC := tt.AccessByRole(ui.RoleButton, "执行 Agent · Pi")
			dimPill, okDC := tt.AccessByRole(ui.RoleButton, "执行 Agent · DimAgent")
			slider, okSl := tt.AccessByRole(ui.RoleSlider, "思考等级")
			ultraBtn, okUltra := tt.AccessByRole(ui.RoleButton, "Ultra")
			if !okCC || !okPC || !okDC || !okSl || !okUltra {
				t.Fatalf("missing side Config Card controls: codex=%v pi=%v dim=%v slider=%v ultra=%v", okCC, okPC, okDC, okSl, okUltra)
			}
			if slider.Bounds.X+slider.Bounds.W >= allBtn.Bounds.X {
				t.Fatalf("side Config Card must float cleanly to the LEFT of the picker rail: cardRight=%.1f railX=%.1f",
					slider.Bounds.X+slider.Bounds.W, allBtn.Bounds.X)
			}
			if slider.Bounds.Y <= codexPill.Bounds.Y {
				t.Fatalf("thinking slider must sit below execution agent row: agentY=%.1f sliderY=%.1f",
					codexPill.Bounds.Y, slider.Bounds.Y)
			}
			if math.Abs(float64(codexPill.Bounds.Y-piPill.Bounds.Y)) > 2 || math.Abs(float64(codexPill.Bounds.Y-dimPill.Bounds.Y)) > 2 {
				t.Fatalf("execution agent pills should align on one row: codexY=%.1f piY=%.1f dimY=%.1f",
					codexPill.Bounds.Y, piPill.Bounds.Y, dimPill.Bounds.Y)
			}
			// 3. 6-level slider edge pill ("Ultra") must stay flush inside slider bounds.
			if ultraBtn.Bounds.X+ultraBtn.Bounds.W > slider.Bounds.X+slider.Bounds.W+2 {
				t.Fatalf("6-level 'Ultra' effort pill overflowed right edge: ultraRight=%.1f sliderRight=%.1f",
					ultraBtn.Bounds.X+ultraBtn.Bounds.W, slider.Bounds.X+slider.Bounds.W)
			}

			// 4. Switching Execution Agent pill commits engine switch, strips "(openai-codex)" bloat on capsule, and settles strictly to 0 FPS.
			tt.ClickAt(ui.Point{X: piPill.Bounds.X + piPill.Bounds.W/2, Y: piPill.Bounds.Y + piPill.Bounds.H/2})
			tt.Advance(500 * time.Millisecond)
			cur, _ := s.current()
			if cur.Runtime != "pi" || cur.Model != "openai-codex/gpt-6.2-sol" {
				t.Fatalf("expected Pi agent switch to commit pi/openai-codex/gpt-6.2-sol, got rt=%q model=%q", cur.Runtime, cur.Model)
			}
			if tt.HasText("GPT-6.2-Sol (openai-codex)") {
				t.Fatalf("collapsed trigger capsule must strip redundant '(openai-codex)' suffix; texts=%v", tt.Texts())
			}
			if appearance == "light" {
				viewContext.Post(func() { s.setThemePref("spring") })
				tt.Frame()
				saveShotIfRequested(t, "picker-cindy-v2-side-card-spring-light", tt.Image())
				viewContext.Post(func() { s.setThemePref("nebula") })
				tt.Frame()
			} else {
				saveShotIfRequested(t, "picker-cindy-v2-side-card-dark", tt.Image())
			}

			// 5. Four-agent custom provider model (Codex · Claude · Pi · Dim) Config Card shows all 4 agents cleanly.
			viewContext.Post(func() {
				s.modelProviderTab = "prov:magpie"
				s.rxInit().modelProviderTab.Set(s.modelProviderTab)
			})
			tt.Frame()
			magpieCfgBtn, okMagCfg := tt.AccessByRole(ui.RoleButton, "配置模型: Claude Opus 5.5 · routing group")
			if !okMagCfg {
				t.Fatalf("missing row-end Configure model pill for 4-agent Magpie model; texts=%v", tt.Texts())
			}
			tt.ClickAt(ui.Point{X: magpieCfgBtn.Bounds.X + magpieCfgBtn.Bounds.W/2, Y: magpieCfgBtn.Bounds.Y + magpieCfgBtn.Bounds.H/2})
			tt.Advance(300 * time.Millisecond)
			if appearance == "light" {
				saveShotIfRequested(t, "picker-cindy-v2-4agents-light", tt.Image())
			}
			for _, lbl := range []string{"执行 Agent · Codex", "执行 Agent · Claude Code", "执行 Agent · Pi", "执行 Agent · DimAgent"} {
				if _, ok := tt.AccessByRole(ui.RoleButton, lbl); !ok {
					t.Fatalf("missing 4-agent Config Card pill %q", lbl)
				}
			}
			// Clicking "应用此配置" commits the model & closes the picker!
			if err := tt.Click("应用此配置"); err != nil {
				t.Fatalf("click 应用此配置 on side Config Card: %v", err)
			}
			if s.modelPopOpen {
				t.Fatal("clicking 应用此配置 must close the model picker")
			}

			// 6. Clicking right-zone Quick Config pill opens the dedicated Quick Agent & Effort Popover directly!
			if err := tt.Click("执行 Agent · 默认"); err != nil {
				t.Fatalf("click right-zone quick config pill: %v", err)
			}
			tt.Advance(300 * time.Millisecond)
			if appearance == "light" {
				viewContext.Post(func() { s.setThemePref("spring") })
				tt.Frame()
				saveShotIfRequested(t, "picker-cindy-v2-quick-pop-spring-light", tt.Image())
				viewContext.Post(func() { s.setThemePref("nebula") })
				tt.Frame()
			}
			if !tt.HasText("换模型") {
				t.Fatal("Quick Config Popover should offer '换模型' quick-switch action")
			}

			for elapsed := time.Duration(0); tt.FrameRequested() && elapsed < composerMarqueeSweepDuration+500*time.Millisecond; elapsed += 16 * time.Millisecond {
				tt.Advance(16 * time.Millisecond)
			}
			if tt.FrameRequested() {
				t.Fatal("model picker should settle strictly to 0 FPS after animations complete")
			}
		})
	}

	// 7. Narrow responsive viewport (760px) falls back smoothly to inline Config Card cleanly within [0..760].
	sNarrow := nebulaDemoDesktop("light")
	sNarrow.prefs.Theme = "spring"
	sNarrow.modelPopOpen = true
	sNarrow.modelProviderTab = ""
	ttNarrow := ui.NewTester(sNarrow.view, 760, 820)
	ttNarrow.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	ttNarrow.Frame()
	cfgNarrow, okCfgN := ttNarrow.AccessByRole(ui.RoleButton, "配置模型: GPT-6.2-Sol")
	if !okCfgN {
		t.Fatal("narrow viewport missing row-end Configure model pill")
	}
	ttNarrow.ClickAt(ui.Point{X: cfgNarrow.Bounds.X + cfgNarrow.Bounds.W/2, Y: cfgNarrow.Bounds.Y + cfgNarrow.Bounds.H/2})
	ttNarrow.Frame()
	searchIn, okS := ttNarrow.AccessByRole(ui.RoleTextField, "搜索模型或供应商")
	sliderN, okSlN := ttNarrow.AccessByRole(ui.RoleSlider, "思考等级")
	if !okS || !okSlN {
		t.Fatalf("narrow viewport missing inline config card controls: search=%v slider=%v", okS, okSlN)
	}
	if searchIn.Bounds.X < 0 || sliderN.Bounds.X < 0 || sliderN.Bounds.X+sliderN.Bounds.W > 760 {
		t.Fatalf("narrow viewport popover/inline card clipped outside window [0..760]: searchX=%.1f slider=[%.1f..%.1f]",
			searchIn.Bounds.X, sliderN.Bounds.X, sliderN.Bounds.X+sliderN.Bounds.W)
	}
	saveShotIfRequested(t, "picker-cindy-v2-narrow-inline-light", ttNarrow.Image())
}

func TestModelPickerRejectsCustomEndpointAndTokenAuthShowsOnlyOAuth(t *testing.T) {
	s := nebulaDemoDesktop("light")
	s.prefs.Language = "zh-CN"
	s.connected = true

	// Simulate exact user setup:
	// - Codex: genuine ChatGPT OAuth -> MUST show
	// - AGY: genuine Google OAuth -> MUST show
	// - Claude Code: Auth Token + custom endpoint http://127.0.0.1:3425 -> MUST NOT show in Model Picker or Subscriptions
	// - DimAgent: custom endpoint override -> MUST NOT show in Model Picker or Subscriptions
	claudeInfo := s.probes["claude"]
	claudeInfo.Available = true
	claudeInfo.Account = &agent.AccountInfo{
		LoggedIn:   true,
		AuthMethod: "auth_token",
		Endpoint:   "http://127.0.0.1:3425",
	}
	claudeInfo.Models = []domain.ModelInfo{
		{ID: "claude-opus-5-5", Name: "Claude Opus 5.5"},
		{ID: "claude-sonnet-5-5", Name: "Claude Sonnet 5.5"},
	}
	s.probes["claude"] = claudeInfo

	s.probes["dim"] = agent.Info{
		Name:      "DimAgent",
		Available: true,
		Account: &agent.AccountInfo{
			LoggedIn:   true,
			AuthMethod: "oauth",
			Endpoint:   "http://127.0.0.1:9000",
		},
		Models: []domain.ModelInfo{
			{ID: "dim/dim-pro-1", Name: "Dim Pro 1"},
		},
	}

	// Verify helper strictly rejects every custom endpoint / token / API key variant.
	for _, tc := range []struct {
		name string
		acc  *agent.AccountInfo
	}{
		{"claude_auth_token_endpoint", &agent.AccountInfo{LoggedIn: true, AuthMethod: "auth_token", Endpoint: "http://127.0.0.1:3425"}},
		{"claude_oauth_with_endpoint", &agent.AccountInfo{LoggedIn: true, AuthMethod: "oauth_token", Endpoint: "http://127.0.0.1:3425"}},
		{"claude_api_key", &agent.AccountInfo{LoggedIn: true, AuthMethod: "api_key"}},
		{"codex_api_key", &agent.AccountInfo{LoggedIn: true, AuthMethod: "api_key"}},
		{"agy_gemini_api_key", &agent.AccountInfo{LoggedIn: true, AuthMethod: "gemini-api-key"}},
		{"agy_custom_endpoint", &agent.AccountInfo{LoggedIn: true, AuthMethod: "google", Endpoint: "https://proxy.example.com"}},
	} {
		if tc.acc.IsOfficialOAuth() {
			t.Fatalf("%s: expected IsOfficialOAuth=false, got true", tc.name)
		}
	}
	if got := s.selectableRuntimeModels("claude"); len(got) != 0 {
		t.Fatalf("expected 0 selectable native models for custom-endpoint Claude, got %+v", got)
	}

	// 1. Model Picker shows OAuth Codex & AGY, and completely excludes custom-endpoint Claude & DimAgent.
	s.modelPopOpen = true
	s.modelProviderTab = ""
	tt, viewContext := newUITesterWithContext(s.view, 1360, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	if _, ok := tt.AccessByRole(ui.RoleButton, "Claude Code"); ok {
		t.Fatal("custom-endpoint Claude Code must NOT appear on Model Picker left rail")
	}
	if _, ok := tt.AccessByRole(ui.RoleButton, "DimAgent"); ok {
		t.Fatal("custom-endpoint DimAgent must NOT appear on Model Picker left rail")
	}
	for _, forbidden := range []string{"Claude Opus 5.5", "Claude Sonnet 5.5", "Dim Pro 1"} {
		if tt.HasText(forbidden) {
			t.Fatalf("custom-endpoint model %q must NOT appear in Model Picker; texts=%v", forbidden, tt.Texts())
		}
	}
	for _, want := range []string{"OpenAI (Codex)", "GPT-6.2-Sol", "AGY", "Gemini 4 Neon"} {
		if !tt.HasText(want) {
			t.Fatalf("OAuth model/provider %q missing from Model Picker; texts=%v", want, tt.Texts())
		}
	}

	// 2. Settings -> Agent Providers -> Claude Code shows Auth Token info + "OAuth 登录" (NOT Switch/Logout).
	viewContext.Post(func() {
		s.setModelPopOpen(false)
		s.openSettings(1, "claude")
	})
	tt.Frame()
	if !tt.HasText("Auth Token 认证") || !tt.HasText("http://127.0.0.1:3425") {
		t.Fatalf("expected Claude Agent Provider card to still display local auth/endpoint info; texts=%v", tt.Texts())
	}
	if !tt.HasText("OAuth 登录") {
		t.Fatalf("expected OAuth 登录 button when Claude only uses custom endpoint / Auth Token; texts=%v", tt.Texts())
	}
	if _, hasLogout := tt.AccessByRole(ui.RoleButton, "退出登录"); hasLogout {
		t.Fatal("custom-endpoint Auth Token Claude should NOT show OAuth Logout button")
	}

	// 3. Settings -> Model Providers -> Subscriptions & logins excludes custom-endpoint Claude & API-key Codex.
	viewContext.Post(func() {
		s.mp.codexHostAuth = &agent.AccountInfo{LoggedIn: true, AuthMethod: "api_key"}
		codexAPI := s.probes["codex"]
		codexAPI.Account = &agent.AccountInfo{LoggedIn: true, AuthMethod: "api_key"}
		s.probes["codex"] = codexAPI
		s.bumpProbes()
		s.openSettings(10, "")
	})
	tt.Frame()
	if _, ok := tt.AccessByRole(ui.RoleButton, "Claude Code"); ok {
		t.Fatal("custom-endpoint Claude Code must NOT appear in Settings -> Model Providers")
	}
	if _, ok := tt.AccessByRole(ui.RoleButton, "OpenAI (Codex)"); ok {
		t.Fatal("API-key-only Codex must NOT appear in Settings -> Model Providers Subscriptions & logins")
	}
	if _, ok := tt.AccessByRole(ui.RoleButton, "AGY"); !ok {
		t.Fatal("Google OAuth AGY should remain visible in Settings -> Model Providers")
	}
}

func TestModelPickerCloseNoClippedFocusBarAndPlaysExit(t *testing.T) {
	s := nebulaDemoDesktop("light")
	s.prefs.Theme = "spring-missive"
	s.prefs.ShowWorkspace = false

	tt := ui.NewTester(s.view, 1360, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Advance(500 * time.Millisecond)

	capBtn, ok := tt.AccessByRole(ui.RoleButton, "GPT-6.2-Sol 高")
	if !ok {
		t.Fatal("missing model pill trigger")
	}
	assertNoClippedDividerBar := func(stage string, b ui.Rect) {
		t.Helper()
		img := tt.Image()
		divX := int(b.X + b.W)
		// Sample above and below the 13px centered gray divider across the divider seam
		// where a clipped child button FocusRing previously painted a 2px dark-teal bar.
		for _, sy := range []int{int(b.Y + 4), int(b.Y + b.H - 4)} {
			for dx := -1; dx <= 4; dx++ {
				px := img.RGBAAt(divX+dx, sy)
				if px.R < 190 || px.G < 190 || px.B < 190 {
					t.Fatalf("%s: unexpected dark clipped focus-ring pixel %v at (%d,%d) beside twin pill divider", stage, px, divX+dx, sy)
				}
			}
		}
	}

	// 1. Mouse open -> mouse re-click trigger to collapse: plays 175ms exit and leaves no teal bar.
	tt.ClickAt(capBtn.Bounds.Center())
	tt.Advance(350 * time.Millisecond)
	tt.ClickAt(capBtn.Bounds.Center())
	tt.Advance(64 * time.Millisecond)
	midTrigger := tt.Image()
	tt.Advance(400 * time.Millisecond)
	settledTrigger := tt.Image()
	if diff := avgRegionRGBDiff(midTrigger, settledTrigger, 780, 440, 1140, 770, 3); diff < 2.0 {
		t.Fatalf("model picker vanished without exit animation on trigger close (RGB diff %.2f)", diff)
	}
	assertNoClippedDividerBar("trigger-close", capBtn.Bounds)

	// 2. Mouse open -> Escape close: plays exit and never paints a clipped vertical divider bar.
	tt.ClickAt(capBtn.Bounds.Center())
	tt.Advance(350 * time.Millisecond)
	tt.Key(0, ui.KeyEscape)
	tt.Advance(64 * time.Millisecond)
	midEsc := tt.Image()
	tt.Advance(400 * time.Millisecond)
	settledEsc := tt.Image()
	if diff := avgRegionRGBDiff(midEsc, settledEsc, 780, 440, 1140, 770, 3); diff < 2.0 {
		t.Fatalf("model picker vanished without exit animation on Escape close (RGB diff %.2f)", diff)
	}
	assertNoClippedDividerBar("escape-close", capBtn.Bounds)

	// 3. Mouse open -> click model row to commit & close: updates model, plays exit, no teal bar.
	tt.ClickAt(capBtn.Bounds.Center())
	tt.Advance(350 * time.Millisecond)
	astra, ok := tt.AccessByRole(ui.RoleButton, "GPT-6.2-Astra")
	if !ok {
		t.Fatal("missing GPT-6.2-Astra row")
	}
	tt.ClickAt(astra.Bounds.Center())
	tt.Advance(64 * time.Millisecond)
	midSelect := tt.Image()
	tt.Advance(400 * time.Millisecond)
	settledSelect := tt.Image()
	if cur, ok := s.current(); !ok || cur.Model != "gpt-6.2-astra" {
		t.Fatalf("expected committed model gpt-6.2-astra, got %+v", cur)
	}
	if diff := avgRegionRGBDiff(midSelect, settledSelect, 780, 440, 1140, 770, 3); diff < 2.0 {
		t.Fatalf("model picker vanished without exit animation on model select (RGB diff %.2f)", diff)
	}
	newCap, ok := tt.AccessByRole(ui.RoleButton, "GPT-6.2-Astra 高")
	if !ok {
		t.Fatal("missing updated GPT-6.2-Astra pill trigger")
	}
	assertNoClippedDividerBar("select-close", newCap.Bounds)
}

func TestModelDirectoryScrollAndGaplessHoverTracking(t *testing.T) {
	s := nebulaDemoDesktop("light")
	s.prefs.Theme = "spring-missive"
	s.prefs.ShowWorkspace = false
	hl := observeMenuHighlight(t, "composer-model-"+s.selected+"-models-highlight")

	tt := ui.NewTester(s.view, 1360, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Advance(500 * time.Millisecond)

	capBtn, ok := tt.AccessByRole(ui.RoleButton, "GPT-6.2-Sol 高")
	if !ok {
		t.Fatal("missing model pill trigger")
	}
	tt.ClickAt(capBtn.Bounds.Center())
	tt.Advance(350 * time.Millisecond)

	// 1. Rapid 32ms/row sweep keeps highlight tightly glued instead of lagging multiple rows behind.
	astra, ok := tt.AccessByRole(ui.RoleButton, "GPT-6.2-Astra")
	if !ok {
		t.Fatal("missing GPT-6.2-Astra")
	}
	tt.MoveTo(astra.Bounds.Center())
	tt.Advance(200 * time.Millisecond)
	baseScreenY, baseRelY := astra.Bounds.Y, hl.Rect.Y

	for _, lbl := range []string{"GPT-6.1 Terra", "GPT-6-Luna", "Claude Opus 5.5"} {
		btn, ok := tt.AccessByRole(ui.RoleButton, lbl)
		if !ok {
			t.Fatalf("missing row %q", lbl)
		}
		tt.MoveTo(btn.Bounds.Center())
		tt.Advance(32 * time.Millisecond)
	}
	opus, _ := tt.AccessByRole(ui.RoleButton, "Claude Opus 5.5")
	wantOpusRelY := baseRelY + (opus.Bounds.Y - baseScreenY)
	if lag := absF32(wantOpusRelY - hl.Rect.Y); lag > 30 {
		t.Fatalf("highlight lagged too far behind rapid sweep: hlY=%.1f wantY=%.1f lag=%.1fpx", hl.Rect.Y, wantOpusRelY, lag)
	}

	// 2. Inter-row 2px spacing keeps hover active (no dead-zone drop-out).
	terra, _ := tt.AccessByRole(ui.RoleButton, "GPT-6.1 Terra")
	tt.MoveTo(astra.Bounds.Center())
	tt.Advance(180 * time.Millisecond)
	gapPt := ui.Point{X: astra.Bounds.Center().X, Y: (astra.Bounds.Y + astra.Bounds.H + terra.Bounds.Y) / 2}
	tt.MoveTo(gapPt)
	tt.Frame()
	if !hl.Visible || hl.ActiveKey == "" {
		t.Fatalf("inter-row 2px gap dropped hover highlight: %+v", *hl)
	}

	// 3. Scrolling down 80px keeps the highlight pixel-aligned with hovered rows (no scrollY desync).
	tt.Scroll(astra.Bounds.Center(), 0, 80)
	tt.Advance(180 * time.Millisecond)
	if s.modelListScroll.Y() < 40 {
		t.Fatalf("expected list to scroll down, got scrollY=%.1f", s.modelListScroll.Y())
	}
	gemini, ok := tt.AccessByRole(ui.RoleButton, "Gemini 4 Neon")
	if !ok {
		t.Fatal("missing Gemini 4 Neon after scroll")
	}
	tt.MoveTo(gemini.Bounds.Center())
	tt.Advance(220 * time.Millisecond)
	wantGeminiRelY := baseRelY + (gemini.Bounds.Y - baseScreenY)
	if !hl.Visible || hl.Alpha < 0.99 || absF32(hl.Rect.Y-wantGeminiRelY) > 1.5 {
		t.Fatalf("scrolled hover highlight misaligned: gotY=%.1f wantY=%.1f scrollY=%.1f snap=%+v",
			hl.Rect.Y, wantGeminiRelY, s.modelListScroll.Y(), *hl)
	}
}

func TestQuickConfigSliderDragDoesNotRemountPopover(t *testing.T) {
	s := nebulaDemoDesktop("light")
	s.prefs.Theme = "spring-missive"
	s.prefs.ShowWorkspace = false

	tt := ui.NewTester(s.view, 1360, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Advance(500 * time.Millisecond)

	quickBtn, ok := tt.AccessByRole(ui.RoleButton, "执行 Agent · 高")
	if !ok {
		t.Fatal("missing quick config pill trigger")
	}
	tt.ClickAt(quickBtn.Bounds.Center())
	tt.Advance(300 * time.Millisecond)

	slider, ok := tt.AccessByRole(ui.RoleSlider, "思考等级")
	if !ok {
		t.Fatal("missing thinking level slider in quick config popover")
	}
	// Continuous pointer drag across multiple steps must keep Quick Config Popover & slider mounted.
	y := slider.Bounds.Center().Y
	startX := slider.Bounds.X + slider.Bounds.W*0.55
	endX := slider.Bounds.X + 10
	tt.PressButton(ui.Point{X: startX, Y: y}, 0, 1)
	for step := 1; step <= 4; step++ {
		frac := float32(step) / 4
		tt.MoveTo(ui.Point{X: startX + (endX-startX)*frac, Y: y})
	}
	tt.ReleaseButton(ui.Point{X: endX, Y: y}, 0)
	tt.Advance(120 * time.Millisecond)

	if s.modelEffortPopKey == "" {
		t.Fatal("dragging effort slider unexpectedly closed quick config popover")
	}
	if cur, ok := s.current(); !ok || cur.Effort != domain.EffortLow {
		t.Fatalf("expected continuous drag to update effort to low, got %+v", cur)
	}

	// Dismissing quick config popover plays its exit transition cleanly.
	tt.Key(0, ui.KeyEscape)
	tt.Advance(64 * time.Millisecond)
	midExit := tt.Image()
	tt.Advance(400 * time.Millisecond)
	settled := tt.Image()
	if diff := avgRegionRGBDiff(midExit, settled, 850, 520, 1180, 770, 3); diff < 1.5 {
		t.Fatalf("quick config popover vanished without exit animation (RGB diff %.2f)", diff)
	}
}
