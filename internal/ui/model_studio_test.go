package ui

import (
	"math"
	"os"
	"testing"
	"time"

	"vortex/internal/domain"
	agent "vortex/internal/runtime"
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
		Models: []domain.ModelInfo{
			{ID: "gemini-4-neon", Name: "Gemini 4 Neon", IsDefault: true, DefaultEffort: domain.EffortHigh, Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh, domain.EffortXHigh}},
			{ID: "gemini-4-carbon", Name: "Gemini 4 Carbon", DefaultEffort: domain.EffortMedium, Efforts: []domain.EffortLevel{domain.EffortLow, domain.EffortMedium, domain.EffortHigh}},
		},
	}
	return s
}

func TestNebulaModelPickerGeometryAndAttachment(t *testing.T) {
	for _, appearance := range []string{"dark", "light"} {
		t.Run(appearance, func(t *testing.T) {
			s := nebulaDemoDesktop(appearance)
			s.modelPopOpen = true
			s.modelProviderTab = "codex"

			tt := ui.NewTester(s.view, 1360, 860)
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
			tt.Frame()

			capBtn, okCap := tt.AccessByRole(ui.RoleButton, "GPT-6.2-Sol 高")
			searchIn, okSearch := tt.AccessByRole(ui.RoleTextField, "搜索 agent 或模型")
			slider, okSlider := tt.AccessByRole(ui.RoleSlider, "思考等级")
			allBtn, okAll := tt.AccessByRole(ui.RoleButton, "全部模型")
			if !okCap || !okSearch || !okSlider || !okAll {
				t.Fatalf("missing picker controls: cap=%v search=%v slider=%v all=%v", okCap, okSearch, okSlider, okAll)
			}

			// Picker must attach ABOVE the collapsed capsule (R-39).
			if slider.Bounds.Y+slider.Bounds.H >= capBtn.Bounds.Y {
				t.Fatalf("picker must open upward above capsule: sliderBottom=%.1f capTop=%.1f", slider.Bounds.Y+slider.Bounds.H, capBtn.Bounds.Y)
			}
			// Left rail sits strictly to the left of the search/list area (48px narrow rail, R-17).
			if allBtn.Bounds.X >= searchIn.Bounds.X+12 {
				t.Fatalf("left rail button should align near left edge of panel: allX=%.1f searchX=%.1f", allBtn.Bounds.X, searchIn.Bounds.X)
			}

			baseSearchY := searchIn.Bounds.Y
			baseSliderY := slider.Bounds.Y
			baseSpan := baseSliderY - baseSearchY

			// Verify strictly fixed panel geometry across All, Frequent, Claude, AGY, and empty search (R-19).
			for _, tab := range []struct{ label, id string }{
				{"全部模型", ""},
				{"常用", "frequent"},
				{"Claude Code", "claude"},
				{"AGY", "agy"},
			} {
				if err := tt.Click(tab.label); err != nil {
					t.Fatalf("click %q: %v", tab.label, err)
				}
				if s.modelProviderTab != tab.id {
					t.Fatalf("click %q selected tab %q, want %q", tab.label, s.modelProviderTab, tab.id)
				}
				s2, ok1 := tt.AccessByRole(ui.RoleTextField, "搜索 agent 或模型")
				sl2, ok2 := tt.AccessByRole(ui.RoleSlider, "思考等级")
				if !ok1 || !ok2 {
					t.Fatalf("tab %q missing search/slider", tab.label)
				}
				if math.Abs(float64(s2.Bounds.Y-baseSearchY)) > 0.5 || math.Abs(float64((sl2.Bounds.Y-s2.Bounds.Y)-baseSpan)) > 0.5 {
					t.Fatalf("tab %q changed fixed panel height: searchY=%.1f->%.1f span=%.1f->%.1f",
						tab.label, baseSearchY, s2.Bounds.Y, baseSpan, sl2.Bounds.Y-s2.Bounds.Y)
				}
			}

			// Empty search keeps identical vertical span.
			s.modelSearch = "zz-no-match-999"
			tt.Frame()
			s3, ok1 := tt.AccessByRole(ui.RoleTextField, "搜索 agent 或模型")
			sl3, ok2 := tt.AccessByRole(ui.RoleSlider, "思考等级")
			if !ok1 || !ok2 || math.Abs(float64((sl3.Bounds.Y-s3.Bounds.Y)-baseSpan)) > 0.5 {
				t.Fatalf("empty search changed fixed panel height")
			}
		})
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

	tt := ui.NewTester(s.view, 1360, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	// 1. Clicking Claude in left rail ONLY browses the middle list — committed model & deck stay on Codex Ultra (R-29)!
	if err := tt.Click("Claude Code"); err != nil {
		t.Fatalf("click Claude Code rail icon: %v", err)
	}
	cur, _ := s.current()
	if cur.Runtime != "codex" || cur.Model != "gpt-6.2-sol" || cur.Effort != domain.EffortUltra {
		t.Fatalf("browsing rail must NOT commit agent/model change: got %+v", cur)
	}
	if !tt.HasText("Claude Opus 5.5") || !tt.HasText("Ultra") {
		t.Fatalf("expected Claude models in middle list while bottom deck stays on Codex Ultra")
	}

	// 2. Clicking Claude Opus 5.5 commits cross-agent switch, applies Opus DefaultEffort (High) via Rule ③ (R-30/R-31),
	//    and clears Codex-only ServiceTier (R-36).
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

	// 3. Clicking Claude Haiku 5.5 (no-effort model, R-22/R-31) renders non-draggable "默认" pill and capsule "默认".
	if err := tt.Click("Claude Haiku 5.5"); err != nil {
		t.Fatalf("select Claude Haiku 5.5: %v", err)
	}
	cur, _ = s.current()
	if cur.Runtime != "claude" || cur.Model != "haiku" || cur.Effort != domain.EffortDefault {
		t.Fatalf("expected claude/haiku at EffortDefault, got rt=%q model=%q effort=%q", cur.Runtime, cur.Model, cur.Effort)
	}
	if _, hasSlider := tt.AccessByRole(ui.RoleSlider, "思考等级"); hasSlider {
		t.Fatal("no-effort model must NOT render interactive slider (R-22)")
	}
	if _, hasCap := tt.AccessByRole(ui.RoleButton, "Claude Haiku 5.5 默认"); !hasCap {
		t.Fatal("collapsed capsule must show '默认' for no-effort model (R-22)")
	}

	// 4. Switching back to Codex GPT-6.2-Sol restores saved Ultra from Thread.ModelEfforts (Rule ①, R-31)!
	codexBtn, okCodex := tt.AccessByRole(ui.RoleButton, "Codex")
	if !okCodex {
		t.Fatal("missing Codex rail button")
	}
	tt.ClickAt(codexBtn.Bounds.X+codexBtn.Bounds.W/2, codexBtn.Bounds.Y+codexBtn.Bounds.H/2)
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
	if err := tt.Click("GPT-6.2-Astra"); err != nil {
		t.Fatalf("select same-agent GPT-6.2-Astra: %v", err)
	}
	cur, _ = s.current()
	if cur.Model != "gpt-6.2-astra" || cur.Effort != domain.EffortUltra {
		t.Fatalf("same-agent switch to model supporting Ultra should inherit Ultra (Rule ②), got model=%q effort=%q", cur.Model, cur.Effort)
	}
}

func TestNebulaModelPickerSearchUninstalledAndManagement(t *testing.T) {
	s := nebulaDemoDesktop("light")
	// Mark AGY uninstalled to verify install card (R-26).
	s.probes["agy"] = agent.Info{Name: "AGY", Available: false, Diagnostic: "AGY not found"}
	s.modelPopOpen = true
	s.modelProviderTab = "codex"

	tt := ui.NewTester(s.view, 1360, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	// 1. Unified search matches agent AND models simultaneously while keeping bottom deck on committed Codex model (R-25).
	s.modelSearch = "claude"
	tt.Frame()
	if !tt.HasText("Claude Code") || !tt.HasText("Claude Opus 5.5") || !tt.HasText("GPT-6.2-Sol") {
		t.Fatalf("unified search for 'claude' should show matching agent + models while keeping committed Codex deck")
	}
	s.modelSearch = ""
	tt.Frame()

	// 2. Uninstalled agent shows install card on the right (R-26).
	if err := tt.Click("AGY"); err != nil {
		t.Fatalf("click uninstalled AGY rail button: %v", err)
	}
	if !tt.HasText("安装 AGY") {
		t.Fatalf("uninstalled agent should show '安装 AGY' install card (R-26), texts=%v", tt.Texts())
	}

	// 3. ⋯ agent menu opens inside panel and supports Pin / Hide (R-27).
	if err := tt.Click("Claude Code"); err != nil {
		t.Fatalf("click Claude Code rail: %v", err)
	}
	if err := tt.Click("更多操作"); err != nil {
		t.Fatalf("click ⋯ more actions button: %v", err)
	}
	if s.modelAgentMenuRT != "claude" || !tt.HasText("置顶到常用") || !tt.HasText("在竖栏隐藏") {
		t.Fatalf("⋯ agent menu did not open with Pin/Hide/Settings items, menuRT=%q", s.modelAgentMenuRT)
	}
	if err := tt.Click("★ 置顶到常用"); err != nil {
		t.Fatalf("click Pin to favorites: %v", err)
	}
	if !s.isAgentPinned("claude") {
		t.Fatal("expected claude to be pinned in prefs.PinnedAgents (R-27)")
	}

	// 4. ＋ opens Manage Agents overlay inside panel (R-27).
	if err := tt.Click("管理 agent"); err != nil {
		t.Fatalf("click ＋ manage agents button: %v", err)
	}
	if !s.modelManageOpen || !tt.HasText("管理 agent") {
		t.Fatalf("Manage Agents overlay did not open (open=%v)", s.modelManageOpen)
	}
}

func TestNebulaWorkbenchLocksToolbarBannerSettledAndShortcuts(t *testing.T) {
	s := nebulaDemoDesktop("dark")
	tt := ui.NewTester(s.view, 1360, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	// 1. Connected state shows ZERO "后台已连接" badge/banner (R-40).
	if tt.HasText("后台已连接") || tt.HasText("后台连接已断开") {
		t.Fatal("connected state must not display any connection status text (R-40)")
	}

	// 2. Settled section ("已收尾 · 1") defaults collapsed and expands on click (R-42).
	if !tt.HasText("已收尾 · 1") {
		t.Fatal("expected '已收尾 · 1' settled section header (R-42)")
	}
	if tt.HasText("初始化仓库脚手架") {
		t.Fatal("settled thread should be hidden by default when SettledCollapsed=true (R-42)")
	}
	if err := tt.Click("已收尾 · 1"); err != nil {
		t.Fatalf("click settled section header: %v", err)
	}
	if s.prefs.SettledCollapsed || !tt.HasText("初始化仓库脚手架") {
		t.Fatal("clicking settled header should expand settled threads (R-42)")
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
	s.selected = "thr-2" // Claude thread
	tt.Frame()
	if spdCl, ok := tt.AccessByRole(ui.RoleButton, "响应速度 · 标准"); !ok || !spdCl.Disabled {
		t.Fatalf("speed toolbar button must be disabled on non-Codex thread (R-38), ok=%v disabled=%v", ok, spdCl.Disabled)
	}

	// 5. Reviewer session displays static model tag, no interactive picker button (R-35).
	s.selected = "thr-3" // Reviewer thread
	tt.Frame()
	if !tt.HasText("Claude Opus 5.5") || tt.HasText("思考等级") {
		t.Fatal("reviewer thread must display static model pill without interactive picker (R-35)")
	}
	if _, hasBtn := tt.AccessByRole(ui.RoleButton, "Claude Opus 5.5 高"); hasBtn {
		t.Fatal("reviewer thread must NOT render interactive model picker button (R-35)")
	}

	// 6. Task session (non-reviewer) locks picker read-only with amber lock bar (R-34).
	s.snapshot.Threads[0].TaskID = "task-99"
	s.snapshot.Threads[0].Role = "implementer"
	s.selected = "thr-1"
	s.modelPopOpen = true
	tt.Frame()
	if !tt.HasText("任务会话固定用 Codex · 只读") || !tt.HasText("🔒 只读") {
		t.Fatalf("task session picker must display amber lock bar and '🔒 只读' badge (R-34)")
	}
	s.snapshot.Threads[0].TaskID = ""
	s.snapshot.Threads[0].Role = ""
	s.modelPopOpen = false

	// 7. Running disables model capsule (R-33).
	s.snapshot.Runs = []domain.Run{{ID: "run-1", ThreadID: "thr-1", State: domain.Running}}
	tt.Frame()
	if capRun, ok := tt.AccessByRole(ui.RoleButton, "GPT-6.2-Sol 高"); !ok || !capRun.Disabled {
		t.Fatalf("running thread must disable model capsule (R-33), ok=%v disabled=%v", ok, capRun.Disabled)
	}
	s.snapshot.Runs = nil

	// 8. Disconnected shows amber banner and disables model capsule; reconnect shows transient green banner (R-33, R-41).
	s.connected = false
	tt.Frame()
	if !tt.HasText("后台连接已断开 · 正在重连…") || !tt.HasText("重试") {
		t.Fatal("disconnected state must show amber connection banner with Retry button (R-41)")
	}
	if capDisc, ok := tt.AccessByRole(ui.RoleButton, "GPT-6.2-Sol 高"); !ok || !capDisc.Disabled {
		t.Fatalf("disconnected state must disable model capsule (R-33), ok=%v disabled=%v", ok, capDisc.Disabled)
	}
	s.connected = true
	tt.Frame()
	if !tt.HasText("已重新连接") {
		t.Fatal("reconnecting must briefly show green '已重新连接' banner (R-41)")
	}
	tt.Advance(2500 * time.Millisecond)
	if tt.HasText("已重新连接") {
		t.Fatal("green reconnected banner must auto-dismiss after 2.4s (Spec 3.5 / R-41)")
	}

	// 9. New Session with 0 available agents disables model capsule (R-37).
	s.openNew()
	for id, info := range s.probes {
		info.Available = false
		s.probes[id] = info
	}
	s.newModelPopOpen = false
	tt.Frame()
	if capNew, ok := tt.AccessByRole(ui.RoleButton, "GPT-6.2-Sol 高"); !ok || !capNew.Disabled {
		t.Fatalf("new session with 0 available agents must disable model capsule (R-37), ok=%v disabled=%v", ok, capNew.Disabled)
	}

	// 10. Global Ctrl+M toggles model picker on active thread.
	s.composingNew = false
	s.selected = "thr-1"
	codexInfo := s.probes["codex"]
	codexInfo.Available = true
	s.probes["codex"] = codexInfo
	s.modelPopOpen = false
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

	// Switch active thread to AGY Orchestrator and open Model Studio popover.
	s.snapshot.Threads[0].Runtime = "agy"
	s.snapshot.Threads[0].Model = "gemini-pro-orchestrator-neon"
	s.selected = s.snapshot.Threads[0].ID
	s.modelPopOpen = true
	s.modelProviderTab = "agy"

	tt := ui.NewTester(s.view, 1280, 820)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()
	if snapDir := os.Getenv("NEBULA_SNAP_DIR"); snapDir != "" {
		saveSnapshot(t, snapDir, "orchestrator-popover-light", tt)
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
	tt.Press(startX, midY)
	tt.Frame()
	tt.Move(endX, midY)
	tt.Frame()
	tt.Release(endX, midY)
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
		tt.ClickAt(b.Bounds.X+b.Bounds.W/2, b.Bounds.Y+b.Bounds.H/2)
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
	s.modelPopOpen = false
	cfg := s.settingsDraft.ConfigFor("agy")
	cfg.Model = "gemini-pro-orchestrator-neon"
	s.runtimeSettings.Runtimes["agy"] = cfg
	s.settingsDraft.Runtimes["agy"] = cfg
	s.openSettings(1, "agy")
	tt.Frame()
	if snapDir := os.Getenv("NEBULA_SNAP_DIR"); snapDir != "" {
		saveSnapshot(t, snapDir, "orchestrator-settings-light", tt)
	}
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
	s.settingsDraft.Runtimes["agy"] = cfg
	if !s.settingsDirty() {
		t.Fatal("editing only an AGY role must enable settings save")
	}
	s.saveRuntimeSettings()
	saved := s.runtimeSettings.ConfigFor("agy").Orchestrator
	if saved == nil || *saved != *cfg.Orchestrator || s.settingsDirty() {
		t.Fatalf("role-only edit did not persist: %+v", saved)
	}
}
