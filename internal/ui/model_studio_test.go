package ui

import (
	"math"
	"os"
	"testing"
	"time"

	"akivli/internal/domain"
	agent "akivli/internal/runtime"
	"akivli/internal/workspace"
	"github.com/egoist/mygo/ui"
	"github.com/egoist/mygo/ui/editor"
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
			for _, tab := range []string{"", "frequent", "claude", "agy"} {
				s.modelProviderTab = tab
				s.modelSearch = ""
				tt.Frame()
				s2, ok1 := tt.AccessByRole(ui.RoleTextField, "搜索 agent 或模型")
				sl2, ok2 := tt.AccessByRole(ui.RoleSlider, "思考等级")
				if !ok1 || !ok2 {
					t.Fatalf("tab %q missing search/slider", tab)
				}
				if math.Abs(float64(s2.Bounds.Y-baseSearchY)) > 0.5 || math.Abs(float64((sl2.Bounds.Y-s2.Bounds.Y)-baseSpan)) > 0.5 {
					t.Fatalf("tab %q changed fixed panel height: searchY=%.1f->%.1f span=%.1f->%.1f",
						tab, baseSearchY, s2.Bounds.Y, baseSpan, sl2.Bounds.Y-s2.Bounds.Y)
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

func TestNebulaGlassVisualSnapshots(t *testing.T) {
	dir := os.Getenv("AKIVLI_SNAPSHOT_DIR")
	if dir == "" {
		t.Skip("AKIVLI_SNAPSHOT_DIR not set; skipping visual snapshot generation")
	}

	for _, appearance := range []string{"dark", "light"} {
		// 1. Main Workbench (settled collapsed, picker open above composer right-aligned to capsule)
		s := nebulaDemoDesktop(appearance)
		s.modelPopOpen = true
		s.modelProviderTab = "codex"
		tt := ui.NewTester(s.view, 1420, 880)
		tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
		tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		tt.Frame()
		tt.Advance(350 * time.Millisecond)
		saveSnapshot(t, dir, "01-workbench-"+appearance, tt)

		// 2. Workbench with settled expanded & Ultra Flow Capsule active
		s.prefs.SettledCollapsed = false
		s.snapshot.Threads[0].Effort = domain.EffortUltra
		tt.Frame()
		tt.Advance(350 * time.Millisecond)
		saveSnapshot(t, dir, "02-workbench-settled-ultra-"+appearance, tt)

		// 3. Picker state: Browse Claude while committed stays Codex Ultra (R-29)
		s.modelProviderTab = "claude"
		tt.Frame()
		tt.Advance(350 * time.Millisecond)
		saveSnapshot(t, dir, "03-picker-browse-other-"+appearance, tt)

		// 4. Picker state: No-effort model (Claude Haiku 5.5 -> full-width "默认" pill, R-22)
		s.snapshot.Threads[0].Runtime = "claude"
		s.snapshot.Threads[0].Model = "haiku"
		s.snapshot.Threads[0].Effort = domain.EffortDefault
		tt.Frame()
		tt.Advance(350 * time.Millisecond)
		saveSnapshot(t, dir, "04-picker-no-effort-"+appearance, tt)

		// 5. Picker state: Unified search ("gem", R-25)
		s.snapshot.Threads[0].Runtime = "codex"
		s.snapshot.Threads[0].Model = "gpt-6.2-sol"
		s.snapshot.Threads[0].Effort = domain.EffortHigh
		s.modelProviderTab = ""
		s.modelSearch = "gem"
		tt.Frame()
		tt.Advance(300 * time.Millisecond)
		saveSnapshot(t, dir, "05-picker-search-"+appearance, tt)

		// 6. Picker state: Uninstalled agent install card (R-26)
		s.modelSearch = ""
		s.probes["agy"] = agent.Info{Name: "AGY", Available: false, Diagnostic: "Not installed"}
		s.modelProviderTab = "agy"
		tt.Frame()
		tt.Advance(300 * time.Millisecond)
		saveSnapshot(t, dir, "06-picker-uninstalled-"+appearance, tt)

		// 7. Picker state: ⋯ agent menu overlay (R-27)
		s.modelProviderTab = "claude"
		s.modelAgentMenuRT = "claude"
		tt.Frame()
		tt.Advance(300 * time.Millisecond)
		saveSnapshot(t, dir, "07-picker-agent-menu-"+appearance, tt)
		s.modelAgentMenuRT = ""

		// 8. Picker state: ＋ Manage Agents overlay (R-27)
		s.modelManageOpen = true
		tt.Frame()
		tt.Advance(300 * time.Millisecond)
		saveSnapshot(t, dir, "08-picker-manage-agents-"+appearance, tt)
		s.modelManageOpen = false

		// 9. Picker state: Task read-only amber lock bar (R-34)
		s.snapshot.Threads[0].TaskID = "task-99"
		s.snapshot.Threads[0].Role = "implementer"
		s.modelProviderTab = "codex"
		tt.Frame()
		tt.Advance(300 * time.Millisecond)
		saveSnapshot(t, dir, "09-picker-task-readonly-"+appearance, tt)
		s.snapshot.Threads[0].TaskID = ""
		s.snapshot.Threads[0].Role = ""

		// 10. Disconnected amber top banner + disabled capsule (R-33, R-41)
		s.modelPopOpen = false
		s.connected = false
		tt.Frame()
		tt.Advance(300 * time.Millisecond)
		saveSnapshot(t, dir, "10-disconnected-banner-"+appearance, tt)

		// 11. Reconnected green top banner (R-41)
		s.connected = true
		tt.Frame()
		tt.Advance(300 * time.Millisecond)
		saveSnapshot(t, dir, "11-reconnected-banner-"+appearance, tt)
		s.reconnectedUntil = time.Time{}

		// 12. New Session canvas with picker open (R-38)
		sNew := nebulaDemoDesktop(appearance)
		sNew.openNew()
		sNew.newModelPopOpen = true
		sNew.modelProviderTab = "codex"
		ttNew := ui.NewTester(sNew.view, 1420, 880)
		ttNew.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
		ttNew.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		ttNew.Frame()
		ttNew.Advance(300 * time.Millisecond)
		saveSnapshot(t, dir, "12-new-session-"+appearance, ttNew)

		// 13. Settings Appearance & Agents pages (Stage 6)
		sSet := nebulaDemoDesktop(appearance)
		sSet.openSettings(0, "")
		ttSet := ui.NewTester(sSet.view, 1420, 880)
		ttSet.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
		ttSet.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		ttSet.Frame()
		saveSnapshot(t, dir, "13-settings-appearance-"+appearance, ttSet)

		sSet.openSettings(1, "codex")
		ttSet.Frame()
		saveSnapshot(t, dir, "14-settings-agents-"+appearance, ttSet)

		// 14. Narrow window layout (960×700)
		sNar := nebulaDemoDesktop(appearance)
		sNar.modelPopOpen = true
		sNar.modelProviderTab = "codex"
		ttNar := ui.NewTester(sNar.view, 960, 700)
		ttNar.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		ttNar.Frame()
		ttNar.Advance(300 * time.Millisecond)
		saveSnapshot(t, dir, "15-narrow-layout-"+appearance, ttNar)

		// --- D-full-spec Remaining Screens Coverage (Spec Section 10) ---
		now := time.Now()

		// 16. Workbench Running + Execution Track + Soft Danger Stop Button
		sRun := nebulaDemoDesktop(appearance)
		sRun.snapshot.Runs = []domain.Run{{ID: "run-live", ThreadID: "thr-1", State: domain.Running, CreatedAt: now.Add(-42 * time.Second)}}
		svRun := sRun.session("thr-1")
		svRun.history = append(svRun.history,
			domain.Entry{ID: "e-plan", RunID: "run-live", Kind: "plan", Title: "Plan", Text: "[completed] 检查主题 token 对比度\n[in_progress] 升级工作区与终端抽屉\n[pending] 运行全量测试并导出截图"},
			domain.Entry{ID: "e-tool-live", RunID: "run-live", Kind: "tool", Title: "Shell", Status: "running", Text: `{"command":"go test ./internal/ui/..."}`},
		)
		svRun.planCapsuleOpen = true
		ttRun := ui.NewTester(sRun.view, 1420, 880)
		ttRun.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
		ttRun.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		ttRun.Frame()
		saveSnapshot(t, dir, "16-workbench-running-track-"+appearance, ttRun)

		// 17. Workbench Command Approval + Extra Permission Card
		sApp := nebulaDemoDesktop(appearance)
		sApp.snapshot.Approvals = []domain.Approval{
			{ID: "app-cmd", ThreadID: "thr-1", RunID: "run-1", Method: "item/commandExecution/requestApproval", Summary: "git push --force-with-lease origin feat/nebula-full", State: "pending"},
			{ID: "app-perm", ThreadID: "thr-1", RunID: "run-1", Method: "item/permissions/requestApproval", Summary: "Allow outbound HTTPS network access to api.github.com", State: "pending"},
		}
		ttApp := ui.NewTester(sApp.view, 1420, 880)
		ttApp.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
		ttApp.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		ttApp.Frame()
		saveSnapshot(t, dir, "17-workbench-approval-"+appearance, ttApp)

		// 18. Workbench Needs-Confirm (NeedsReconcile) + Ask-User Question + Failed Card
		sRec := nebulaDemoDesktop(appearance)
		sRec.snapshot.Runs = []domain.Run{{ID: "run-rec", ThreadID: "thr-1", State: domain.NeedsReconcile, Detail: "主程序已退出，当前回合已终止"}}
		svRec := sRec.session("thr-1")
		svRec.history = append(svRec.history,
			domain.Entry{ID: "e-fail-1", RunID: "run-old", Kind: "result", Status: string(domain.Failed), Text: "exit status 1: internal/ui/theme.go:42: undefined: ui.InvalidColor\nFAIL akivli/internal/ui [build failed]"},
		)
		sRec.snapshot.Approvals = []domain.Approval{
			{
				ID: "app-q", ThreadID: "thr-1", RunID: "run-rec", Method: "item/tool/requestUserInput", State: "pending",
				Summary: `{"questions":[{"id":"q1","header":"部署策略","question":"是否保留工作区右侧并排差异默认展开？","options":[{"label":"仅在查看文件变更时展开","description":"保持主对话区 760px 居中视野"},{"label":"始终固定展开","description":"宽屏下随时预览代码变更"}]}]}`,
			},
		}
		ttRec := ui.NewTester(sRec.view, 1420, 880)
		ttRec.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
		ttRec.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		ttRec.Frame()
		saveSnapshot(t, dir, "18-workbench-reconcile-failed-question-"+appearance, ttRec)

		// 19. Sidebar Multi-Select Project Filter + Empty No-Project State
		sFilt := nebulaDemoDesktop(appearance)
		sFilt.filterMenuOpen = true
		ttFilt := ui.NewTester(sFilt.view, 1420, 880)
		ttFilt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
		ttFilt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		ttFilt.Frame()
		saveSnapshot(t, dir, "19-sidebar-project-filter-"+appearance, ttFilt)

		sEmpty := nebulaDemoDesktop(appearance)
		sEmpty.snapshot.Projects = nil
		sEmpty.snapshot.Threads = nil
		sEmpty.selected = ""
		ttEmpty := ui.NewTester(sEmpty.view, 1420, 880)
		ttEmpty.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
		ttEmpty.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		ttEmpty.Frame()
		saveSnapshot(t, dir, "20-sidebar-empty-noproject-"+appearance, ttEmpty)

		// 20. Popovers: Header Quota Snapshot, Context Window, Session Telemetry
		sPop := nebulaDemoDesktop(appearance)
		codexP := sPop.probes["codex"]
		codexP.Account = &agent.AccountInfo{Plan: "ChatGPT Pro", Email: "dev@akivili.app"}
		codexP.Quota = &agent.QuotaInfo{
			Buckets: []agent.QuotaBucket{
				{Label: "5h window", UsedPercent: 38, WindowMinutes: 300, ResetsAt: now.Add(2*time.Hour + 15*time.Minute).Unix()},
				{Label: "Weekly", UsedPercent: 24, WindowMinutes: 10080, ResetsAt: now.Add(72 * time.Hour).Unix()},
			},
		}
		sPop.probes["codex"] = codexP
		claudeP := sPop.probes["claude"]
		claudeP.Account = &agent.AccountInfo{Plan: "Claude Max"}
		claudeP.Quota = &agent.QuotaInfo{
			Buckets: []agent.QuotaBucket{
				{Label: "5h window", UsedPercent: 68, WindowMinutes: 300, ResetsAt: now.Add(95 * time.Minute).Unix()},
				{Label: "Weekly", UsedPercent: 82, WindowMinutes: 10080, ResetsAt: now.Add(30 * time.Hour).Unix()},
			},
		}
		sPop.probes["claude"] = claudeP
		sPop.quotaPopOpen = true
		ttPop := ui.NewTester(sPop.view, 1420, 880)
		ttPop.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
		ttPop.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		ttPop.Frame()
		saveSnapshot(t, dir, "21-popover-quota-"+appearance, ttPop)

		sPop2 := nebulaDemoDesktop(appearance)
		sPop2.statsPopOpen = true
		ttPop2 := ui.NewTester(sPop2.view, 1420, 880)
		ttPop2.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
		ttPop2.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		ttPop2.Frame()
		saveSnapshot(t, dir, "22-popover-telemetry-"+appearance, ttPop2)

		// 21. Workspace Split Diff + Terminal Drawer + Collaboration Tasks (5-stage pipeline) + Browser Panel
		sWs := nebulaDemoDesktop(appearance)
		sWs.prefs.ShowWorkspace = true
		sWs.prefs.ShowChecks = true
		sWs.prefs.BottomTab = 1 // Terminal drawer
		sWs.page = 1            // Changes tab
		sWs.prefs.DiffSplit = true
		pvWs := sWs.panel("thr-1")
		pvWs.changes = []workspace.Change{
			{Path: "internal/ui/theme.go", Status: "M", Added: 24, Removed: 6},
			{Path: "internal/ui/nebula_components.go", Status: "A", Added: 317, Removed: 0},
		}
		pvWs.diffPath = "internal/ui/theme.go"
		oldBuf := editor.NewBuffer("func resolvePalette() {\n\treturn darkTheme\n}\n")
		newBuf := editor.NewBuffer("func resolvePalette() {\n\t// Nebula Glass tokens\n\treturn nebulaTheme\n}\n")
		pvWs.diff = &editor.DiffState{Old: oldBuf, New: newBuf, Layout: editor.DiffSplit, Wrap: true}
		ttWs := ui.NewTester(sWs.view, 1420, 880)
		ttWs.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
		ttWs.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		ttWs.Frame()
		saveSnapshot(t, dir, "23-workspace-split-diff-terminal-"+appearance, ttWs)

		sWs.page = 3 // Handoffs / Collaboration Tasks
		sWs.prefs.ShowChecks = false
		sWs.snapshot.Tasks = []domain.Task{
			{
				ID: "task-1", Title: "重构 Nebula 主题设置与配额看板", State: domain.TaskReady,
				SourceThreadID: "thr-1", WorkerThreadID: "thr-2", ReviewerThreadID: "thr-3",
				Attempt: 1, ContractDigest: "a83f91c2e104", EvidenceID: "ev-browser-001",
				Detail: "所有 53 个画面已按 Nebula Glass 规范完成对齐，全部单测通过。",
			},
			{
				ID: "task-2", Title: "验证暗亮模式无障碍对比度", State: domain.TaskVerifying,
				SourceThreadID: "thr-1", WorkerThreadID: "thr-2",
				Detail: "正在运行 WCAG 对比度与快照回归检查。",
			},
		}
		ttWs.Frame()
		saveSnapshot(t, dir, "24-collaboration-tasks-"+appearance, ttWs)

		sWs.page = 4 // Browser Verification
		ttWs.Frame()
		saveSnapshot(t, dir, "25-browser-panel-"+appearance, ttWs)

		// 22. Modals: Command Palette, Add Project, Confirm Remove Project
		sMod := nebulaDemoDesktop(appearance)
		sMod.paletteOpen = true
		ttMod := ui.NewTester(sMod.view, 1420, 880)
		ttMod.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
		ttMod.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		ttMod.Frame()
		saveSnapshot(t, dir, "26-command-palette-"+appearance, ttMod)

		sMod.paletteOpen = false
		sMod.openProjectPicker()
		ttMod.Frame()
		saveSnapshot(t, dir, "27-add-project-modal-"+appearance, ttMod)

		sMod.closeProjectPicker()
		sMod.confirmRemoveProject(sMod.snapshot.Projects[1])
		ttMod.Frame()
		saveSnapshot(t, dir, "28-confirm-remove-modal-"+appearance, ttMod)

		// 23. Settings: Usage Cockpit (270° dials + reset schedule) & Projects & Narrow Settings (<840)
		sSet2 := nebulaDemoDesktop(appearance)
		sSet2.probes["codex"] = codexP
		sSet2.probes["claude"] = claudeP
		sSet2.usageStatsLoaded = true
		sSet2.usageStats = domain.UsageStats{
			Projects:      2,
			Threads:       14,
			CompletedRuns: 86,
			TotalTokens:   1240000,
			InputTokens:   820000,
			OutputTokens:  420000,
			AvgTokPerSec:  102,
			ByProject: []domain.ProjectUsageStat{
				{ProjectID: "proj-1", Threads: 10, Turns: 64, TotalTokens: 980000},
				{ProjectID: "proj-2", Threads: 4, Turns: 22, TotalTokens: 260000},
			},
			ByModel: []domain.ModelUsageStat{
				{Runtime: "codex", Model: "gpt-6.2-sol", Turns: 52, TotalTokens: 820000, AvgTokPerSec: 118},
				{Runtime: "claude", Model: "opus", Turns: 34, TotalTokens: 420000, AvgTokPerSec: 84},
			},
		}
		sSet2.openSettings(4, "")
		ttSet2 := ui.NewTester(sSet2.view, 1420, 880)
		ttSet2.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
		ttSet2.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		ttSet2.Frame()
		ttSet2.Advance(500 * time.Millisecond)
		saveSnapshot(t, dir, "29-settings-usage-cockpit-"+appearance, ttSet2)

		sSet2.openProjectSettings("proj-1")
		ttSet2.Frame()
		saveSnapshot(t, dir, "30-settings-projects-"+appearance, ttSet2)

		// Narrow (<840) Settings + Narrow Sidebar + Narrow Conversation
		sNar2 := nebulaDemoDesktop(appearance)
		sNar2.openSettings(0, "")
		ttNar2 := ui.NewTester(sNar2.view, 760, 740)
		ttNar2.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
		ttNar2.Frame()
		saveSnapshot(t, dir, "31-narrow-settings-"+appearance, ttNar2)

		sNar2.settings = false
		sNar2.narrowPage = 0
		ttNar2.Frame()
		saveSnapshot(t, dir, "32-narrow-sidebar-"+appearance, ttNar2)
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
