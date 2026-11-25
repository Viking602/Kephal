package ui

import (
	"os"
	"testing"
	"time"

	"vortex/internal/domain"
	agent "vortex/internal/runtime"
	"github.com/egoist/mygo/ui"
)

func probeWithModels(info agent.Info, models []domain.ModelInfo) agent.Info {
	info.Models = models
	return info
}

func TestPixlPinThinkingOrbsAndDotIconSystem(t *testing.T) {
	snapDir := os.Getenv("AKIVLI_SNAP_DIR")

	// 1. Thinking Logos 4-Brand × 7-State Showcase + Cursor Gravity physics + 0 FPS idle + Cross-State Morph
	t.Run("orbs-morphology-and-gravity", func(t *testing.T) {
		for _, tc := range []struct {
			name string
			dark bool
		}{
			{"09-thinking-logos-gallery-light", false},
			{"10-thinking-logos-gallery-dark", true},
		} {
			p := resolvePalette("spring-missive", tc.dark, ui.Preferences{})
			tt := ui.NewTester(func(c *ui.Context) {
				ui.Column(c).Fill().Padding(24).Gap(18).AlignItems(ui.Center).Justify(ui.Center).
					Background(p.Canvas).Children(func() {
					ui.Text(c, "Akivili Thinking Logos · 4 Brands × 7 States").FontSize(16).FontWeight(650).TextColor(p.Text)

					// Row 1: Live Status Bar Brand Pills (40px height, 34x34 morphing Brand Thinking Logos)
					ui.Row(c).Wrap().Gap(10).Justify(ui.Center).Children(func() {
						pills := []struct {
							key    string
							label  string
							brand  string
							mode   orbMode
							effort domain.EffortLevel
						}{
							{"codex-think", "Codex · 思考中…", "openai", orbThinking, domain.EffortHigh},
							{"claude-gen", "Claude · 生成中…", "claude", orbGenerating, domain.EffortMax},
							{"gemini-scan", "Gemini · 搜索中…", "gemini", orbSearching, domain.EffortXHigh},
							{"agy-solve", "AGY · 求解中…", "antigravity", orbSolving, domain.EffortMedium},
						}
						for _, it := range pills {
							pill := ui.Row(c.Key("demo-"+it.key)).Height(40).Padding(0, 14, 0, 6).Gap(9).
								Radius(10).AlignItems(ui.Center).Background(p.SurfaceRaised).Border(1, p.Border)
							pill.Children(func() {
								thinkingLogoOrb(c, "demo-orb-"+it.key, it.mode, 34, true, thinkingLogoSpec{
									Brand:     it.brand,
									Effort:    it.effort,
									Dark:      p.Dark,
									StartMark: true,
								}, p.Text, pill, 23, 20)
								ui.Text(c, it.label).FontSize(12.5).FontWeight(560).TextColor(p.Text).SingleLine()
							})
						}
					})

					// Row 2: All 7 Thinking Logos 3D State Shapes (captured mid-state at 64x64)
					ui.Row(c).Wrap().Gap(10).Justify(ui.Center).Children(func() {
						states := []struct {
							key   string
							zh    string
							en    string
							brand string
							mode  orbMode
						}{
							{"thinking", "思考中", "orb", "openai", orbThinking},
							{"searching", "搜索中", "scan", "gemini", orbSearching},
							{"working", "工作中", "knot", "openai", orbWorking},
							{"solving", "求解中", "cube", "antigravity", orbSolving},
							{"generating", "生成中", "crystal", "claude", orbGenerating},
							{"listening", "聆听中", "wave", "gemini", orbListening},
							{"waiting", "等待中", "rings", "claude", orbWaiting},
						}
						for _, st := range states {
							card := ui.Column(c.Key("state-"+st.key)).Width(104).Padding(10, 8, 9, 8).Gap(5).
								Radius(10).AlignItems(ui.Center).Background(p.SurfaceRaised).Border(1, p.Border)
							card.Children(func() {
								thinkingLogoOrb(c, "state-orb-"+st.key, st.mode, 64, true, thinkingLogoSpec{
									Brand:     st.brand,
									Effort:    domain.EffortHigh,
									Dark:      p.Dark,
									StartMark: false, // show full active 3D state shape!
								}, p.Text, card, 52, 42)
								ui.Text(c, st.zh).FontSize(12).FontWeight(600).TextColor(p.Text).SingleLine()
								ui.Text(c, st.en).FontSize(10).TextColor(p.TextSubtle).SingleLine()
							})
						}
					})

					// Row 3: All 4 Idle 3D Brand Logo Hero Squircles (strictly 0 FPS at rest!)
					ui.Row(c).Gap(14).AlignItems(ui.Center).Children(func() {
						for _, b := range []struct {
							brand string
							label string
						}{
							{"openai", "Codex"},
							{"claude", "Claude"},
							{"gemini", "Gemini"},
							{"antigravity", "AGY"},
						} {
							ui.Column(c).Gap(5).AlignItems(ui.Center).Children(func() {
								heroOrbSquircle(c, p, "demo-hero-"+b.brand, 56, b.brand)
								ui.Text(c, b.label).FontSize(11).FontWeight(540).TextColor(p.TextMuted).SingleLine()
							})
						}
					})
				})
			}, 860, 420)
			// Advance 450ms so Row 1 live pills hold their crisp 3D Brand Logos (Codex/Claude/Gemini/AGY)
			// while Row 2 state cards display all 7 active 3D shapes mid-motion!
			tt.Advance(450 * time.Millisecond)
			saveSnapshot(t, snapDir, tc.name, tt)
		}

		// Verify evalLogoCycle holds cleanly on the Brand Logo (m==1) during Stage 1 and morphs to state (m==0) in Stage 3
		cMark := evalLogoCycle(0.6, 1.8, 2.45, 0.95, 1.0, 0.1, 0.3)
		if cMark.m != 1.0 {
			t.Fatalf("expected crisp Brand Logo hold (m=1.0) at t=0.6s, got m=%v", cMark.m)
		}
		cState := evalLogoCycle(1.8+0.95+0.8, 1.8, 2.45, 0.95, 1.0, 0.1, 0.3)
		if cState.m != 0.0 {
			t.Fatalf("expected full 3D state phase (m=0.0) inside stateDwell, got m=%v", cState.m)
		}
		cReturn := evalLogoCycle(1.8+2.45+0.95*2+0.2, 1.8, 2.45, 0.95, 1.0, 0.1, 0.3)
		if cReturn.m != 1.0 {
			t.Fatalf("expected cycle to return cleanly to Brand Logo hold (m=1.0), got m=%v", cReturn.m)
		}

		// Verify strict 0 FPS on Idle Hero Brand Logo at rest -> active on hover -> 0 FPS after pointer leaves
		p := resolvePalette("spring-missive", false, ui.Preferences{})
		tt := ui.NewTester(func(c *ui.Context) {
			ui.Column(c).Fill().Center().Background(p.Canvas).Children(func() {
				heroOrbSquircle(c, p, "idle-gravity-test", 64, "openai")
			})
		}, 240, 200)
		tt.Advance(400 * time.Millisecond)
		if tt.FramePending() {
			t.Fatal("heroOrbSquircle must settle strictly to 0 FPS when pointer is outside")
		}
		// Hover over top-right corner of the centered 64x64 logo squircle (window center is 120, 100)
		tt.Move(138, 84)
		tt.Advance(64 * time.Millisecond)
		if !tt.FramePending() {
			t.Fatal("heroOrbSquircle must awaken cursor gravity animation while hovered")
		}
		// Move pointer away and verify it springs smoothly back to 0 FPS
		tt.Move(10, 10)
		settled := false
		for i := 0; i < 40; i++ {
			tt.Advance(40 * time.Millisecond)
			if !tt.FramePending() {
				settled = true
				break
			}
		}
		if !settled {
			t.Fatal("heroOrbSquircle did not settle back to 0 FPS after pointer left")
		}

		// Verify smooth 520ms 3D cross-state morphing when transitioning Thinking -> Solving (Rubik's Cube)
		curMode := orbThinking
		tm := ui.NewTester(func(c *ui.Context) {
			ui.Column(c).Fill().Center().Gap(8).Background(p.Canvas).Children(func() {
				thinkingLogoOrb(c, "morph-test", curMode, 36, false, thinkingLogoSpec{
					Brand: "claude",
					Dark:  false,
				}, p.Text, ui.Element{}, 0, 0)
				ui.ButtonBase(c.Key("morph-switch")).Label("Switch Mode").Size(90, 24).
					OnClick(func() { curMode = orbSolving })
			})
		}, 140, 140)
		tm.Advance(40 * time.Millisecond)
		if tm.FramePending() {
			t.Fatal("static thinkingLogoOrb without mode switch must stay at 0 FPS")
		}
		if err := tm.Click("Switch Mode"); err != nil {
			t.Fatalf("click switch mode: %v", err)
		}
		// Mid-morph (~180ms into 520ms morph) must actively schedule smooth 60fps transition frames!
		tm.Advance(180 * time.Millisecond)
		if !tm.FramePending() {
			t.Fatal("thinkingLogoOrb mode switch Thinking -> Solving must animate smoothly during 520ms 3D morph")
		}
		// Move pointer off the button and verify static orb settles cleanly back to 0 FPS after morph finishes!
		tm.Move(4, 4)
		morphSettled := false
		for i := 0; i < 30; i++ {
			tm.Advance(40 * time.Millisecond)
			if !tm.FramePending() {
				morphSettled = true
				break
			}
		}
		if !morphSettled {
			t.Fatal("static thinkingLogoOrb did not settle back to 0 FPS after 520ms morph completed")
		}

		// Verify all 7 state classifications from real agent entries
		cases := []struct {
			name    string
			history []domain.Entry
			state   domain.State
			want    orbMode
		}{
			{"dispatching", nil, domain.Dispatching, orbWaiting},
			{"queued", nil, domain.Queued, orbWaiting},
			{"reasoning", []domain.Entry{{RunID: "r1", Kind: "reasoning", Status: "inProgress", Text: "thinking"}}, domain.Running, orbThinking},
			{"grep", []domain.Entry{{RunID: "r1", Kind: "tool", Title: "grep", Status: "inProgress"}}, domain.Running, orbSearching},
			{"test", []domain.Entry{{RunID: "r1", Kind: "tool", Title: "shell", Status: "inProgress", Text: "go test ./..."}}, domain.Running, orbSolving},
			{"edit", []domain.Entry{{RunID: "r1", Kind: "tool", Title: "edit_file", Status: "inProgress"}}, domain.Running, orbGenerating},
			{"assistant", []domain.Entry{{RunID: "r1", Kind: "assistant", Status: "inProgress", Text: "hello"}}, domain.Running, orbGenerating},
			{"mcp-search", []domain.Entry{{RunID: "r1", Kind: "tool", Title: "mcp_search", Status: "inProgress"}}, domain.Running, orbSearching},
			{"mcp-call", []domain.Entry{{RunID: "r1", Kind: "tool", Title: "mcp_call", Status: "inProgress"}}, domain.Running, orbListening},
			{"shell", []domain.Entry{{RunID: "r1", Kind: "tool", Title: "shell", Status: "inProgress", Text: "npm run dev"}}, domain.Running, orbWorking},
		}
		for _, tc := range cases {
			got := inferActiveOrbMode(tc.history, "r1", tc.state)
			if got != tc.want {
				t.Errorf("inferActiveOrbMode(%s) = %v, want %v", tc.name, got, tc.want)
			}
		}
	})

	// 2. Full Workbench Visual Audit (Light + Dark: Active Live Thinking Logos, Welcome Hero, New Session, Model Studio)
	t.Run("full-workbench-pixlpin-visuals", func(t *testing.T) {
		now := time.Now().UTC()
		setupDesktop := func(dark bool) (*desktop, *ui.Tester) {
			s := demoDesktop()
			s.prefs.Theme = "spring-missive"
			s.prefs.Appearance = "light"
			if dark {
				s.prefs.Appearance = "dark"
			}
			s.prefs.Language = "zh"
			s.prefs.ShowWorkspace = false
			s.prefs.ShowChecks = false
			s.snapshot.Approvals = nil
			s.probes = seedHUDProbes(now)
			s.probes["codex"] = probeWithModels(s.probes["codex"], []domain.ModelInfo{
				{ID: "gpt-6.2-sol", Name: "GPT-6.2-Sol", Description: "Fast, go-to model for coding and everyday tasks", IsDefault: true, Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortXHigh}, ContextWindow: &domain.ContextWindowInfo{Default: 500_000}},
				{ID: "gpt-6.2-astra", Name: "GPT-6.2-Astra", Description: "Our most capable model for complex coding", Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortXHigh, domain.EffortMax, domain.EffortUltra}, ContextWindow: &domain.ContextWindowInfo{Default: 272_000}},
			})
			s.probes["claude"] = probeWithModels(s.probes["claude"], []domain.ModelInfo{
				{ID: "claude-opus-4-6", Name: "Claude Opus 4.6", Description: "Deep reasoning and architecture partner", IsDefault: true, Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortMax}, ContextWindow: &domain.ContextWindowInfo{Default: 1_000_000}},
			})
			s.probes["agy"] = probeWithModels(s.probes["agy"], []domain.ModelInfo{
				{ID: "gemini-4-neon", Name: "Gemini 4 Neon", Description: "Frontier multimodal reasoning model", IsDefault: true, Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortXHigh}, ContextWindow: &domain.ContextWindowInfo{Default: 1_000_000}},
			})

			s.snapshot.Projects = []domain.Project{
				{ID: "proj-1", Name: "Akivili", Path: `D:\code\Akivili`, Branch: "main", Pinned: true, Icon: &domain.ProjectIcon{Kind: "lucide", Name: "cpu", Color: "blue"}},
				{ID: "proj-2", Name: "LobeUI", Path: `D:\code\lobe-mygo`, Branch: "feat/logos", Icon: &domain.ProjectIcon{Kind: "lucide", Name: "layers", Color: "violet"}},
			}
			s.project = "proj-1"
			s.selected = "thr-1"
			s.snapshot.Threads = []domain.Thread{
				{ID: "thr-1", ProjectID: "proj-1", Title: "为每个 Agent 融入 3D 品牌点云 Thinking Logos 动效", Runtime: "codex", Model: "gpt-6.2-astra", Effort: domain.EffortXHigh, Branch: "main"},
				{ID: "thr-2", ProjectID: "proj-1", Title: "Claude 架构审查与推理状态流式重构", Runtime: "claude", Model: "claude-opus-4-6", Effort: domain.EffortMax, Branch: "perf/stream"},
				{ID: "thr-3", ProjectID: "proj-2", Title: "Gemini 多模态检索与经线雷达扫描验证", Runtime: "agy", Model: "gemini-4-neon", Effort: domain.EffortHigh, Branch: "feat/logos"},
				{ID: "thr-welcome", ProjectID: "proj-1", Title: "新对话工作区", Runtime: "codex", Model: "gpt-6.2-sol", Branch: "main"},
			}
			s.snapshot.Runs = []domain.Run{
				{ID: "run-settled", ThreadID: "thr-1", Kind: "agent", State: domain.Completed, CreatedAt: now.Add(-4 * time.Minute), StartedAt: now.Add(-4 * time.Minute), FinishedAt: now.Add(-3*time.Minute - 32*time.Second)},
				{ID: "run-live-1", ThreadID: "thr-1", Kind: "agent", State: domain.Running, CreatedAt: now.Add(-19 * time.Second), StartedAt: now.Add(-19 * time.Second)},
				{ID: "run-live-2", ThreadID: "thr-2", Kind: "agent", State: domain.Running, CreatedAt: now.Add(-11 * time.Second), StartedAt: now.Add(-11 * time.Second)},
				{ID: "run-live-3", ThreadID: "thr-3", Kind: "agent", State: domain.Running, CreatedAt: now.Add(-7 * time.Second), StartedAt: now.Add(-7 * time.Second)},
			}
			s.sessions = map[string]*sessionView{
				"thr-1": {
					history: []domain.Entry{
						{Seq: 1, ID: "e1", RunID: "run-settled", Kind: "input", Title: "User", Text: "把 Thinking Logos 品牌 3D 点云动效融入每个 Agent 的思考、搜索、运行与求解状态。"},
						{Seq: 2, ID: "e2", RunID: "run-settled", Kind: "assistant", Title: "Codex", Status: "completed", Text: "已完成 **OpenAI / Claude / Gemini / AGY** 四套 3D 穹顶品牌点云烘焙与 7 种状态引擎迁移，并保持纯白 MonoCode 架构风格。"},
						{Seq: 3, ID: "e3", RunID: "run-settled", Kind: "changes", Text: `{"added":486,"removed":128,"files":[{"path":"internal/ui/thinking_logos_data.go","status":"A","added":260,"removed":0},{"path":"internal/ui/thinking_orb.go","status":"M","added":192,"removed":110},{"path":"internal/ui/chat.go","status":"M","added":34,"removed":18}]}`},
						{Seq: 4, ID: "e4", RunID: "run-live-1", Kind: "input", Title: "User", Text: "展示 Codex、Claude、Gemini 在实时状态栏与侧边栏的 3D 品牌点云动效。"},
						{Seq: 5, ID: "e5", RunID: "run-live-1", Kind: "assistant", Title: "Codex", Status: "completed", Text: "正在验证 Codex 标志与 3D 思考球、经线雷达、环面结和魔方之间的丝滑点云形变。"},
						{Seq: 6, ID: "e6", RunID: "run-live-1", Kind: "tool", Title: "shell", Status: "completed", Text: `{"command":"git status"}`},
						{Seq: 7, ID: "e7", RunID: "run-live-1", Kind: "reasoning", Title: "Thinking", Status: "inProgress", Text: "正在校验 OpenAI 六瓣标志点云在纯白状态栏中的景深着色、思考强度密度映射与 520ms 跨状态无缝过渡。"},
						{Seq: 8, ID: "e8", RunID: "run-live-1", Kind: "usage", Text: `{"output_tokens":3820,"tokens_per_sec":645.2,"total_tokens":18420,"service_tier":"ultrafast"}`},
					},
				},
				"thr-2": {
					history: []domain.Entry{
						{Seq: 1, ID: "c1", RunID: "run-live-2", Kind: "tool", Title: "edit_file", Status: "inProgress", Text: "internal/ui/chat.go"},
					},
				},
				"thr-3": {
					history: []domain.Entry{
						{Seq: 1, ID: "g1", RunID: "run-live-3", Kind: "tool", Title: "grep", Status: "inProgress", Text: "thinkingLogoOrb"},
					},
				},
				"thr-welcome": {},
			}
			tt := ui.NewTester(s.view, 1340, 840)
			tt.Advance(240 * time.Millisecond)
			return s, tt
		}

		// 1. Active Main Workbench (Light & Dark)
		_, ttLight := setupDesktop(false)
		saveSnapshot(t, snapDir, "01-main-active-light", ttLight)

		_, ttDark := setupDesktop(true)
		saveSnapshot(t, snapDir, "02-main-active-dark", ttDark)

		// 2. Empty Welcome Canvas (Light & Dark) + 0 FPS Check!
		sWelLight, ttWelLight := setupDesktop(false)
		for i := range sWelLight.snapshot.Runs {
			sWelLight.snapshot.Runs[i].State = domain.Completed
		}
		sWelLight.selected = "thr-welcome"
		ttWelLight.Advance(450 * time.Millisecond)
		if ttWelLight.FramePending() {
			t.Fatal("welcomeCanvas with idle Hero Brand Logo must settle strictly to 0 FPS")
		}
		saveSnapshot(t, snapDir, "03-welcome-hero-light", ttWelLight)

		sWelDark, ttWelDark := setupDesktop(true)
		for i := range sWelDark.snapshot.Runs {
			sWelDark.snapshot.Runs[i].State = domain.Completed
		}
		sWelDark.selected = "thr-welcome"
		ttWelDark.Advance(450 * time.Millisecond)
		if ttWelDark.FramePending() {
			t.Fatal("dark welcomeCanvas with idle Hero Brand Logo must settle strictly to 0 FPS")
		}
		saveSnapshot(t, snapDir, "04-welcome-hero-dark", ttWelDark)

		// 3. New Session Canvas (Light & Dark — Codex & Claude 3D Brand Logos)
		sNewLight, ttNewLight := setupDesktop(false)
		for i := range sNewLight.snapshot.Runs {
			sNewLight.snapshot.Runs[i].State = domain.Completed
		}
		sNewLight.composingNew = true
		sNewLight.newRuntime = "codex"
		sNewLight.newModel = "gpt-6.2-astra"
		ttNewLight.Advance(450 * time.Millisecond)
		saveSnapshot(t, snapDir, "05-new-session-light", ttNewLight)

		sNewDark, ttNewDark := setupDesktop(true)
		for i := range sNewDark.snapshot.Runs {
			sNewDark.snapshot.Runs[i].State = domain.Completed
		}
		sNewDark.composingNew = true
		sNewDark.newRuntime = "claude"
		sNewDark.newModel = "claude-opus-4-6"
		ttNewDark.Advance(450 * time.Millisecond)
		saveSnapshot(t, snapDir, "06-new-session-dark", ttNewDark)

		// 4. Model Studio Popover Open (Light & Dark)
		sPopLight, ttPopLight := setupDesktop(false)
		for i := range sPopLight.snapshot.Runs {
			sPopLight.snapshot.Runs[i].State = domain.Completed
		}
		sPopLight.selected = "thr-welcome"
		sPopLight.modelPopOpen = true
		ttPopLight.Advance(250 * time.Millisecond)
		saveSnapshot(t, snapDir, "07-model-studio-light", ttPopLight)

		sPopDark, ttPopDark := setupDesktop(true)
		for i := range sPopDark.snapshot.Runs {
			sPopDark.snapshot.Runs[i].State = domain.Completed
		}
		sPopDark.selected = "thr-welcome"
		sPopDark.modelPopOpen = true
		ttPopDark.Advance(250 * time.Millisecond)
		saveSnapshot(t, snapDir, "08-model-studio-dark", ttPopDark)
	})
}
