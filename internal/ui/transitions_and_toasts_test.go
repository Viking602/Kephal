package ui

import (
	"context"
	"errors"
	"testing"
	"time"

	"github.com/egoist/mygo/ui"
	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/ipc"
	agent "kephal/internal/runtime"
)

func TestCompactPageMotionAndReducedMotion(t *testing.T) {
	s := demoDesktop()
	s.narrowPage = 0
	s.snapshot.Runs = nil
	s.snapshot.Approvals = nil
	s.prefs.ShowChecks = false
	tester, c := newTesterWithContext(s.view, 640, 760)
	settleFrames(t, tester, 600*time.Millisecond)

	c.Post(func() { s.setNarrowPage(1) })
	tester.Frame()
	if !tester.FrameRequested() {
		t.Fatal("changing compact pages must schedule a transition")
	}
	settleFrames(t, tester, 600*time.Millisecond)
	if tester.FrameRequested() {
		t.Fatal("compact page kept animating after it settled")
	}

	c.Post(func() {
		s.setReduceMotionPref(true)
		s.setSelected("")
		s.setNarrowPage(2)
	})
	tester.Frame()
	first, ok := tester.Find(s.tr("Choose a session"))
	if !ok {
		t.Fatal("workspace page did not appear on the first reduced-motion frame")
	}
	settleFrames(t, tester, 600*time.Millisecond)
	settled, ok := tester.Find(s.tr("Choose a session"))
	if !ok || first != settled {
		t.Fatalf("workspace page moved with reduced motion: first=%+v settled=%+v", first, settled)
	}
}

func TestSettingsExitAnimatesAndClearsOverlay(t *testing.T) {
	s := demoDesktop()
	s.snapshot.Runs = nil
	s.snapshot.Approvals = nil
	s.prefs.ShowChecks = false
	s.prefs.ShowWorkspace = false
	tester, c := newTesterWithContext(s.view, 1120, 790)
	settleFrames(t, tester, 600*time.Millisecond)
	closed := tester.Image()

	c.Post(func() { s.openSettings(0, "") })
	tester.Frame()
	settleFrames(t, tester, 600*time.Millisecond)
	c.Post(func() { s.setSettingsOpen(false) })
	tester.Frame()
	if !tester.FrameRequested() {
		t.Fatal("Settings disappeared before playing its exit")
	}
	if diff := avgRegionRGBDiff(closed, tester.Image(), 90, 110, 480, 500, 6); diff < 5 {
		t.Fatalf("no Settings sheet visible during exit (RGB difference %.2f)", diff)
	}
	settleFrames(t, tester, 600*time.Millisecond)
	if diff := avgRegionRGBDiff(closed, tester.Image(), 90, 110, 480, 500, 6); diff > 1 {
		t.Fatalf("Settings exit left something visible (RGB difference %.2f)", diff)
	}
	if tester.FrameRequested() {
		t.Fatal("Settings exit continued rendering after it settled")
	}
}

func advanceFrames(tt *ui.Tester, count int) {
	for range count {
		tt.Frame()
	}
}

func TestSettingsEnvDisclosureTransitionAndZeroFPSSettle(t *testing.T) {
	s := demoDesktop()
	s.prefs.Theme = "spring-missive"
	s.prefs.Appearance = "light"
	s.prefs.Language = "zh-Hans"
	s.snapshot.Runs = nil
	s.snapshot.Approvals = nil
	s.settingsEnvOpen = false
	s.openSettings(1, "codex")
	s.settingsEnvText["codex"] = ""

	tt := ui.NewTester(s.view, 1280, 1200)
	tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	advanceFrames(tt, 35)

	if tt.FrameRequested() {
		t.Fatal("expected Settings Agents page to settle to 0 FPS before env toggle")
	}
	const envHint = "每行填写一项 KEY=VALUE（支持 # 开头注释，可用于自定义代理或 API Base URL）。"
	if tt.HasText(envHint) {
		t.Fatal("expected custom env body to be hidden when collapsed")
	}

	// Click "自定义环境变量" to expand smoothly.
	if err := tt.Click("自定义环境变量"); err != nil {
		t.Fatalf("click custom env toggle: %v", err)
	}
	tt.Frame()
	if !tt.FrameRequested() {
		t.Fatal("expected custom env disclosure animation to be active right after click")
	}

	// Mid-flight (~64ms): body is smoothly gliding & revealing (frames still pending).
	advanceFrames(tt, 4)
	if !tt.FrameRequested() {
		t.Fatal("expected custom env disclosure animation to still be animating mid-flight")
	}
	midHint, okMid := tt.Find(envHint)
	if !okMid {
		t.Fatalf("expected env hint text mounted mid-open, texts=%v", tt.Texts())
	}

	// Settle completely (~400ms total).
	advanceFrames(tt, 25)
	openHint, okOpen := tt.Find(envHint)
	if !okOpen {
		t.Fatalf("expected custom env hint text when open, texts=%v", tt.Texts())
	}
	if !(midHint.Y < openHint.Y) {
		t.Fatalf("expected custom env content to glide smoothly downward into place (midY=%.2f < openY=%.2f)", midHint.Y, openHint.Y)
	}
	if tt.FrameRequested() {
		t.Fatal("expected custom env open animation to settle cleanly to 0 FPS")
	}

	// Click again to collapse smoothly and settle back to 0 FPS.
	if err := tt.Click("自定义环境变量"); err != nil {
		t.Fatalf("click custom env toggle to close: %v", err)
	}
	tt.Frame()
	if !tt.FrameRequested() {
		t.Fatal("expected custom env collapse animation to be active right after click")
	}
	advanceFrames(tt, 4)
	if !tt.FrameRequested() {
		t.Fatal("expected custom env collapse animation to still be animating mid-flight")
	}
	closingHint, okClosing := tt.Find(envHint)
	if !okClosing {
		t.Fatal("expected env hint text still mounted mid-collapse")
	}
	if !(closingHint.Y < openHint.Y) {
		t.Fatalf("expected custom env content to glide upward while collapsing (closingY=%.2f < openY=%.2f)", closingHint.Y, openHint.Y)
	}

	advanceFrames(tt, 20)
	if tt.HasText(envHint) {
		t.Fatal("expected custom env body to unmount after closing settles")
	}
	if tt.FrameRequested() {
		t.Fatal("expected custom env collapse animation to settle cleanly to 0 FPS")
	}
}

func TestQuotaQueryingAndArrivalTransitionInSettingsAndDashboard(t *testing.T) {
	// Part A: Settings -> Agent Providers (AGY querying shimmer/spinner + smooth quota arrival disclosure)
	t.Run("settings_agent_providers_agy_query_and_reveal", func(t *testing.T) {
		s := demoDesktop()
		s.prefs.Theme = "spring-missive"
		s.prefs.Appearance = "light"
		s.prefs.Language = "zh-Hans"
		s.snapshot.Runs = nil
		s.snapshot.Approvals = nil
		s.probes["agy"] = agent.Info{
			Available: true,
			Version:   "0.9.4",
			Path:      "/usr/local/bin/agy",
			Account: &agent.AccountInfo{
				LoggedIn:   true,
				Email:      "pilot@example.com",
				Plan:       "Pro",
				AuthMethod: "google",
			},
		}
		s.probingRT = map[string]bool{}
		s.probing = false
		s.openSettings(1, "agy")

		tt, c := newTesterWithContext(s.view, 1280, 920)
		tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
		tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
		tt.Frame()
		advanceFrames(tt, 35)
		if tt.FrameRequested() {
			t.Fatal("expected settled initial AGY settings state at 0 FPS")
		}

		defBefore, okBefore := tt.Find("默认配置")
		if !okBefore {
			t.Fatalf("missing Default behavior card, texts=%v", tt.Texts())
		}
		closedY := defBefore.Y

		// Transition 1: Start querying AGY quota -> shimmer bar + spinner + querying copy active.
		c.Post(func() {
			s.probingRT["agy"] = true
			s.probing = true
			s.bumpProbes()
		})
		tt.Frame()
		advanceFrames(tt, 3)
		if !tt.HasText("正在查询配额…") {
			t.Fatalf("expected querying quota copy while probing AGY, texts=%v", tt.Texts())
		}
		if !tt.FrameRequested() {
			t.Fatal("expected querying animation (spinner + shimmer) to keep frames active while probing")
		}

		// Transition 2: Quota arrives -> probing stops, buckets disclose smoothly and sweep fluid bars.
		c.Post(func() {
			s.probingRT["agy"] = false
			s.probing = false
			nowUnix := time.Now().Unix()
			s.probes["agy"] = agent.Info{
				Available: true,
				Version:   "0.9.4",
				Path:      "/usr/local/bin/agy",
				Account: &agent.AccountInfo{
					LoggedIn:   true,
					Email:      "pilot@example.com",
					Plan:       "Pro",
					AuthMethod: "google",
				},
				Quota: &agent.QuotaInfo{
					Buckets: []agent.QuotaBucket{
						{ID: "gemini-pro", Group: "Gemini 3 Pro", Label: "5h", UsedPercent: 25, ResetsAt: nowUnix + 3600},
						{ID: "gemini-flash", Group: "Gemini 3 Flash", Label: "5h", UsedPercent: 10, ResetsAt: nowUnix + 3600},
						{ID: "claude-sonnet", Group: "Claude / GPT", Label: "5h", UsedPercent: 40, ResetsAt: nowUnix + 7200},
						{ID: "claude-opus", Group: "Claude / GPT", Label: "7d", UsedPercent: 15, ResetsAt: nowUnix + 86400},
					},
				},
			}
			s.bumpProbes()
		})
		tt.Frame()
		if !tt.FrameRequested() {
			t.Fatal("expected quota arrival disclosure and fuel-bar sweep to animate immediately")
		}
		advanceFrames(tt, 5)
		defMid, okMid := tt.Find("默认配置")
		if !okMid {
			t.Fatal("missing Default behavior card mid-reveal")
		}
		midY := defMid.Y

		advanceFrames(tt, 45)
		defOpen, okOpen := tt.Find("默认配置")
		if !okOpen {
			t.Fatal("missing Default behavior card after reveal")
		}
		openY := defOpen.Y

		if !(closedY < midY && midY < openY) {
			t.Fatalf("expected smooth quota arrival expansion pushing lower cards down (closedY=%.1f < midY=%.1f < openY=%.1f)", closedY, midY, openY)
		}
		if tt.FrameRequested() {
			t.Fatal("expected AGY quota arrival animations to settle strictly to 0 FPS")
		}
	})

	// Part B: Settings -> Usage & Stats Cockpit (AGY querying -> arrival -> 0 FPS settle)
	t.Run("usage_dashboard_query_and_reveal", func(t *testing.T) {
		s := demoDesktop()
		s.prefs.Theme = "spring-missive"
		s.prefs.Appearance = "light"
		s.prefs.Language = "zh-Hans"
		s.snapshot.Runs = nil
		s.snapshot.Approvals = nil
		s.probes["agy"] = agent.Info{
			Available: true,
			Account:   &agent.AccountInfo{LoggedIn: true, Plan: "Pro"},
		}
		s.probingRT = map[string]bool{}
		s.probing = false
		s.openSettings(4, "")

		tt, c := newTesterWithContext(s.view, 1280, 920)
		tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
		tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
		tt.Frame()
		advanceFrames(tt, 45)
		if tt.FrameRequested() {
			t.Fatal("expected Usage & stats dashboard to settle to 0 FPS initially")
		}

		// Querying AGY
		c.Post(func() {
			s.probingRT["agy"] = true
			s.probing = true
			s.bumpProbes()
		})
		tt.Frame()
		advanceFrames(tt, 3)
		if !tt.HasText("正在查询配额…") {
			t.Fatalf("expected Usage dashboard to show querying status for AGY, texts=%v", tt.Texts())
		}
		if !tt.FrameRequested() {
			t.Fatal("expected Usage dashboard querying shimmer/spinner to animate")
		}

		// Quota arrives
		c.Post(func() {
			s.probingRT["agy"] = false
			s.probing = false
			nowUnix := time.Now().Unix()
			s.probes["agy"] = agent.Info{
				Available: true,
				Account:   &agent.AccountInfo{LoggedIn: true, Plan: "Pro"},
				Quota: &agent.QuotaInfo{
					Buckets: []agent.QuotaBucket{
						{ID: "gemini-pro", Group: "Gemini", Label: "5h", UsedPercent: 20, ResetsAt: nowUnix + 5400},
						{ID: "claude-sonnet", Group: "Claude", Label: "5h", UsedPercent: 35, ResetsAt: nowUnix + 5400},
					},
				},
			}
			s.bumpProbes()
		})
		tt.Frame()
		if !tt.FrameRequested() {
			t.Fatal("expected Usage dashboard AGY arrival card & dials to animate")
		}
		advanceFrames(tt, 55)
		if !tt.HasText("80%") || !tt.HasText("65%") {
			t.Fatalf("expected AGY cockpit percentages to render in Usage dashboard, texts=%v", tt.Texts())
		}
		if tt.FrameRequested() {
			t.Fatal("expected Usage dashboard arrival animations to settle strictly to 0 FPS")
		}
	})

	// Part C: Topbar Quota Pill & Popover (pill enter + open sweep + querying shimmer + 0 FPS settle)
	t.Run("header_quota_popover_animations", func(t *testing.T) {
		s := demoDesktop()
		s.prefs.Theme = "spring-missive"
		s.prefs.Appearance = "light"
		s.prefs.Language = "zh-Hans"
		s.snapshot.Runs = nil
		s.snapshot.Approvals = nil
		s.settings = false
		s.quotaPopOpen = false
		s.probing = false
		s.probingRT = map[string]bool{}
		nowUnix := time.Now().Unix()
		s.probes["codex"] = agent.Info{
			Available: true,
			Version:   "0.171.0",
			Account:   &agent.AccountInfo{LoggedIn: true, Plan: "Plus"},
			Quota: &agent.QuotaInfo{
				Buckets: []agent.QuotaBucket{
					{ID: "5h", Label: "5h", WindowMinutes: 300, UsedPercent: 32, ResetsAt: nowUnix + 7200},
				},
			},
		}

		tt, c := newTesterWithContext(s.view, 1280, 900)
		tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
		tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
		tt.Frame()
		advanceFrames(tt, 40)
		if tt.FrameRequested() {
			t.Fatal("expected idle workbench with quota pill to settle to 0 FPS")
		}

		// Open quota popover
		c.Post(func() { s.setQuotaPopOpen(true) })
		tt.Frame()
		if !tt.FrameRequested() {
			t.Fatal("expected quota popover open + fluid bar sweep + chevron rotation to animate")
		}
		advanceFrames(tt, 45)
		if tt.FrameRequested() {
			t.Fatal("expected quota popover open animation to settle to 0 FPS")
		}

		// Querying inside popover
		c.Post(func() {
			s.probing = true
			s.bumpProbes()
		})
		tt.Frame()
		advanceFrames(tt, 3)
		if !tt.HasText("查询中…") {
			t.Fatalf("expected popover refresh button to indicate querying, texts=%v", tt.Texts())
		}
		if !tt.FrameRequested() {
			t.Fatal("expected popover shimmer & spinner to animate while probing")
		}

		// Finish querying -> settles to 0 FPS
		c.Post(func() {
			s.probing = false
			s.bumpProbes()
		})
		tt.Frame()
		advanceFrames(tt, 45)
		if tt.FrameRequested() {
			t.Fatal("expected popover post-query animations to settle strictly to 0 FPS")
		}
	})
}

func TestAdditionalDisclosuresSmoothTransitions(t *testing.T) {
	// 1. Extensions -> Plugins row smooth expand/collapse
	t.Run("extensions_plugin_row_disclosure", func(t *testing.T) {
		s := demoDesktop()
		s.prefs.Theme = "spring-missive"
		s.prefs.Appearance = "light"
		s.prefs.Language = "zh-Hans"
		s.snapshot.Runs = nil
		s.snapshot.Approvals = nil
		st := seedExtensionsDemoState(true)
		st.Plugins = append(st.Plugins, domain.PluginItem{
			Key:         "managed-plugin:second-kit",
			ID:          "second-kit",
			Name:        "second-kit",
			Version:     "1.0.0",
			Description: "Second plugin to measure smooth vertical push.",
			Origin:      domain.OriginKephal,
			Enabled:     true,
		})
		s.openSettings(6, "")
		s.ext = extUIState{
			loaded:         true,
			subTab:         2, // Plugins
			state:          st,
			pluginExpanded: map[string]bool{},
		}

		tt, c := newTesterWithContext(s.view, 1280, 900)
		tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
		tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
		tt.Frame()
		advanceFrames(tt, 35)
		if tt.FrameRequested() {
			t.Fatal("expected Plugins tab to settle to 0 FPS")
		}

		secondClosed, okClosed := tt.Find("second-kit")
		if !okClosed {
			t.Fatalf("missing second-kit row, texts=%v", tt.Texts())
		}

		c.Post(func() {
			s.ext.pluginExpanded["managed-plugin:design-kit"] = true
			s.bumpExt()
		})
		tt.Frame()
		if !tt.FrameRequested() {
			t.Fatal("expected plugin details disclosure to animate open")
		}
		advanceFrames(tt, 5)
		secondMid, _ := tt.Find("second-kit")
		advanceFrames(tt, 25)
		secondOpen, _ := tt.Find("second-kit")
		if !(secondClosed.Y < secondMid.Y && secondMid.Y < secondOpen.Y) {
			t.Fatalf("expected smooth plugin detail expansion (closedY=%.1f < midY=%.1f < openY=%.1f)", secondClosed.Y, secondMid.Y, secondOpen.Y)
		}
		if tt.FrameRequested() {
			t.Fatal("expected plugin detail disclosure to settle cleanly to 0 FPS")
		}
	})

	// 2. Settings -> Remote Access pairing panel smooth disclosure
	t.Run("relay_pairing_panel_disclosure", func(t *testing.T) {
		s := demoDesktop()
		s.prefs.Theme = "spring-missive"
		s.prefs.Appearance = "light"
		s.prefs.Language = "zh-Hans"
		s.snapshot.Runs = nil
		s.snapshot.Approvals = nil
		s.openSettings(8, "")
		s.relay.loaded = true
		s.relay.draftLoaded = true
		s.relay.relayURL = "https://relay.example.com"
		s.relay.state = domain.RelayState{
			Config: domain.RelayConfig{Enabled: true, RelayURL: "https://relay.example.com"},
			Status: "connected",
		}

		tt, c := newTesterWithContext(s.view, 1280, 900)
		tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
		tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
		tt.Frame()
		advanceFrames(tt, 35)

		pairedBefore, okBefore := tt.Find("已配对设备 (0)")
		if !okBefore {
			t.Fatalf("missing Paired Devices section, texts=%v", tt.Texts())
		}
		closedY := pairedBefore.Y

		c.Post(func() {
			s.relay.state.Pairing = domain.RelayPairingView{
				Active:      true,
				Kind:        "spake2",
				PairingCode: "7K4M-9P2X",
				QRURI:       "kephal-relay://pair?v=1&c=7K4M-9P2X",
			}
			s.bumpRelay()
		})
		tt.Frame()
		if !tt.FrameRequested() {
			t.Fatal("expected relay pairing panel disclosure to animate open")
		}
		advanceFrames(tt, 5)
		pairedMid, _ := tt.Find("已配对设备 (0)")
		advanceFrames(tt, 25)
		pairedOpen, _ := tt.Find("已配对设备 (0)")
		if !(closedY < pairedMid.Y && pairedMid.Y < pairedOpen.Y) {
			t.Fatalf("expected smooth pairing panel expansion (closedY=%.1f < midY=%.1f < openY=%.1f)", closedY, pairedMid.Y, pairedOpen.Y)
		}
		if tt.FrameRequested() {
			t.Fatal("expected relay pairing disclosure to settle to 0 FPS")
		}
	})
}

func TestSettingsUnifiedTopToastForErrorsWarningsAndPrefs(t *testing.T) {
	s := demoDesktop()
	s.prefs.Theme = "spring-missive"
	s.prefs.Appearance = "light"
	s.prefs.Language = "zh-Hans"
	s.snapshot.Runs = nil
	s.snapshot.Approvals = nil
	s.openSettings(0, "")

	tt, c := newTesterWithContext(s.view, 1280, 900)
	tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	advanceFrames(tt, 35)

	// 1. Clicking an Appearance option emits a top drop-down save toast.
	if err := tt.Click("深色"); err != nil {
		t.Fatalf("click dark appearance: %v", err)
	}
	tt.Frame()
	const wantDark = "已更新外观：深色"
	if !tt.HasText(wantDark) {
		t.Fatalf("expected top toast %q for appearance update, texts=%v", wantDark, tt.Texts())
	}
	if s.topToast.phase != topToastEntering {
		t.Fatalf("expected top toast entering phase, got %d", s.topToast.phase)
	}

	// Verify drop-down animation settles and auto-retracts cleanly to 0 FPS.
	tt.Advance(40 * time.Millisecond)
	rEarly, okEarly := tt.Find(wantDark)
	if !okEarly {
		t.Fatalf("missing top toast text mid-enter")
	}
	tt.Advance(320 * time.Millisecond)
	rHold, okHold := tt.Find(wantDark)
	if !okHold {
		t.Fatalf("missing top toast text during hold")
	}
	if rHold.Y <= rEarly.Y {
		t.Fatalf("expected top toast to slide down from top edge (earlyY=%.1f -> holdY=%.1f)", rEarly.Y, rHold.Y)
	}
	tt.Advance(2500 * time.Millisecond)
	tt.Advance(300 * time.Millisecond)
	if s.topToast.phase != topToastIdle || tt.HasText(wantDark) {
		t.Fatalf("expected top toast to retract after hold duration, phase=%d", s.topToast.phase)
	}
	if tt.FrameRequested() {
		t.Fatal("expected 0 FPS after top toast retracts")
	}

	// 2. All Settings tab errors/notices route exclusively to the top drop-down toast (never inline).
	cases := []struct {
		name  string
		tab   int
		setup func()
		want  string
	}{
		{
			name: "automation_error",
			tab:  7,
			setup: func() {
				s.computer.loaded = true
				s.computer.err = "自动化驱动启动失败"
				s.bumpComputer()
			},
			want: "自动化驱动启动失败",
		},
		{
			name: "relay_error",
			tab:  8,
			setup: func() {
				s.relay.loaded = true
				s.relay.err = "中继服务器连接超时"
				s.bumpRelay()
			},
			want: "中继服务器连接超时",
		},
		{
			name: "extensions_error",
			tab:  6,
			setup: func() {
				s.ext.loaded = true
				s.ext.err = "MCP JSON 格式无效"
				s.bumpExt()
			},
			want: "MCP JSON 格式无效",
		},
		{
			name: "cli_terminal_error",
			tab:  9,
			setup: func() {
				s.cliTerm.loaded = true
				s.cliTerm.err = "终端配置保存失败"
				s.bumpCLITerm()
			},
			want: "终端配置保存失败",
		},
		{
			name: "runtime_settings_error",
			tab:  1,
			setup: func() {
				s.settingsErr = "环境变量格式错误"
				s.bumpSettings()
			},
			want: "环境变量格式错误",
		},
		{
			name:  "settings_generic_notice",
			tab:   5,
			setup: func() { s.setNotice("项目仍有运行中的会话") },
			want:  "项目仍有运行中的会话",
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			c.Post(func() {
				s.setSettingsTab(tc.tab)
				tc.setup()
			})
			tt.Frame()
			tt.Frame() // renderTopToast consumes pendingPush cleanly

			rToast, ok := tt.Find(tc.want)
			if !ok {
				t.Fatalf("expected top toast text %q for %s, texts=%v", tc.want, tc.name, tt.Texts())
			}
			if s.topToast.phase == topToastIdle {
				t.Fatalf("expected active top toast for %s, got idle", tc.name)
			}
			// Advance into settled holding state so top-edge Y coordinate is verified cleanly.
			tt.Advance(350 * time.Millisecond)
			rHold, okHold := tt.Find(tc.want)
			if !okHold {
				t.Fatalf("expected held top toast text %q for %s", tc.want, tc.name)
			}
			if rHold.Y > 90 || rToast.Y > 90 {
				t.Fatalf("expected error/notice toast near top edge (got y=%.1f), not inline in settings body", rHold.Y)
			}
			// Must NOT leave an inline notice or legacy error fields hanging.
			if s.notice != "" || s.settingsErr != "" || s.computer.err != "" || s.relay.err != "" || s.ext.err != "" || s.cliTerm.err != "" {
				t.Fatalf("expected inline error/notice fields to be drained into top toast")
			}

			// Let alert toast complete full hold (3800ms) -> retract (220ms) lifecycle to 0 FPS.
			tt.Advance(4000 * time.Millisecond)
			tt.Advance(350 * time.Millisecond)
			if s.topToast.phase != topToastIdle || tt.HasText(tc.want) {
				t.Fatalf("expected alert toast for %s to auto-retract, phase=%d", tc.name, s.topToast.phase)
			}
			if tt.FrameRequested() {
				t.Fatalf("expected 0 FPS after alert toast for %s retracts", tc.name)
			}
		})
	}
}

func TestUninstalledCLITerminalAndShellCannotBeSwitched(t *testing.T) {
	s := demoDesktop()
	s.prefs.Theme = "spring-missive"
	s.prefs.Appearance = "light"
	s.prefs.Language = "zh-Hans"
	s.snapshot.Runs = nil
	s.snapshot.Approvals = nil
	s.cliTerm.loaded = true
	s.cliTerm.draft = domain.DefaultCLITerminalConfig()
	s.runtimeSettings.CLITerminal = s.cliTerm.draft
	s.cliTerm.caps = domain.CLITerminalCapabilities{
		Config: s.cliTerm.draft,
		Hosts: []domain.CLITerminalHostOption{
			{ID: domain.CLITermHostBuiltin, Name: "Built-in terminal", NameZH: "内置终端", Kind: "builtin", Available: true, Path: "embedded"},
			{ID: domain.CLITermHostGhostty, Name: "Ghostty", NameZH: "Ghostty", Kind: "external", Available: false},
			{ID: domain.CLITermHostAppleTerm, Name: "Terminal.app", NameZH: "macOS 终端 (Terminal)", Kind: "external", Available: true, Path: "/System/Applications/Utilities/Terminal.app"},
			{ID: domain.CLITermHostCustom, Name: "Custom Terminal Program", NameZH: "自定义托管终端程序", Kind: "external", Available: false},
		},
		Shells: []domain.CLIShellOption{
			{ID: domain.CLIShellAuto, Name: "System Default", NameZH: "系统默认", Available: true, Path: "/bin/zsh"},
			{ID: domain.CLIShellFish, Name: "Fish", NameZH: "Fish", Available: false},
			{ID: domain.CLIShellZsh, Name: "Zsh", NameZH: "Zsh", Available: true, Path: "/bin/zsh"},
			{ID: domain.CLIShellCustom, Name: "Custom Shell", NameZH: "自定义 Shell", Available: false},
		},
	}
	s.openSettings(9, "")

	tt := ui.NewTester(s.view, 1280, 920)
	tt.SetTitleBar(ui.TitleBar{Height: 44, Left: 70})
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	// 1. Clicking uninstalled terminal host ("Ghostty") must NOT switch host or trigger save toast.
	_ = tt.Click("Ghostty")
	tt.Frame()
	if s.cliTerm.draft.Host != domain.CLITermHostBuiltin {
		t.Fatalf("uninstalled terminal Ghostty must not be switchable, got host=%q", s.cliTerm.draft.Host)
	}
	if s.topToast.phase != topToastIdle || s.topToast.pendingPush {
		t.Fatalf("clicking uninstalled terminal must not emit a save toast, phase=%d", s.topToast.phase)
	}

	// 2. Clicking uninstalled shell ("Fish") must NOT switch shell.
	_ = tt.Click("Fish")
	tt.Frame()
	if s.cliTerm.draft.Shell != domain.CLIShellAuto {
		t.Fatalf("uninstalled shell Fish must not be switchable, got shell=%q", s.cliTerm.draft.Shell)
	}

	// 3. Clicking an installed terminal ("macOS 终端 (Terminal)") and installed shell ("Zsh") DOES switch.
	if err := tt.Click("macOS 终端 (Terminal)"); err != nil {
		t.Fatalf("click installed Terminal.app: %v", err)
	}
	tt.Frame()
	if s.cliTerm.draft.Host != domain.CLITermHostAppleTerm {
		t.Fatalf("expected installed Terminal.app to switch, got host=%q", s.cliTerm.draft.Host)
	}
	if err := tt.Click("Zsh"); err != nil {
		t.Fatalf("click installed Zsh: %v", err)
	}
	tt.Frame()
	if s.cliTerm.draft.Shell != domain.CLIShellZsh {
		t.Fatalf("expected installed Zsh to switch, got shell=%q", s.cliTerm.draft.Shell)
	}

	// 4. Custom terminal remains clickable even when CustomHostPath is empty (Available == false).
	if err := tt.Click("自定义托管终端程序"); err != nil {
		t.Fatalf("click custom terminal host: %v", err)
	}
	tt.Frame()
	if s.cliTerm.draft.Host != domain.CLITermHostCustom {
		t.Fatalf("expected Custom terminal host to remain selectable, got host=%q", s.cliTerm.draft.Host)
	}
}

func TestAllWorkbenchNotificationsUseUnifiedTopToast(t *testing.T) {
	s := demoDesktop()
	s.prefs.Theme = "spring-missive"
	s.prefs.Appearance = "light"
	s.prefs.Language = "zh-Hans"
	s.snapshot.Runs = nil
	s.snapshot.Approvals = nil
	s.settings = false

	tt, c := newTesterWithContext(s.view, 1280, 860)
	tt.Frame()

	assertTopToast := func(t *testing.T, name, want string) {
		t.Helper()
		tt.Frame()
		tt.Frame()
		r, ok := tt.Find(want)
		if !ok {
			t.Fatalf("%s: expected unified top toast %q, texts=%v", name, want, tt.Texts())
		}
		if s.topToast.phase == topToastIdle {
			t.Fatalf("%s: expected active top toast phase, got idle", name)
		}
		tt.Advance(350 * time.Millisecond)
		rHold, okHold := tt.Find(want)
		if !okHold {
			t.Fatalf("%s: expected held top toast %q", name, want)
		}
		if r.Y > 90 || rHold.Y > 90 {
			t.Fatalf("%s: expected toast near top edge (y<=90), got initial=%.1f held=%.1f", name, r.Y, rHold.Y)
		}
		// Let alert toast auto-retract back to idle / 0 FPS.
		tt.Advance(4000 * time.Millisecond)
		tt.Advance(350 * time.Millisecond)
		if s.topToast.phase != topToastIdle || tt.HasText(want) {
			t.Fatalf("%s: expected toast to retract cleanly to idle, phase=%d", name, s.topToast.phase)
		}
	}

	// 1. CLI launchpad / generic notice outside Settings (the exact failure shown in CLI mode).
	c.Post(func() {
		s.openNewCLISession()
		s.setNotice("start built-in CLI terminal (zsh): sample error")
	})
	assertTopToast(t, "cli_mode_legacy_notice", "start built-in CLI terminal (zsh): sample error")
	if s.notice != "" {
		t.Fatalf("expected s.notice to be drained, got %q", s.notice)
	}

	const boardError = "GitHub 同步失败：速率受限"
	const dagLaunchError = "DAG 编排启动失败"
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	dir := t.TempDir()
	ln, err := ipc.Listen(dir)
	if err != nil {
		t.Fatalf("listen for workbench RPCs: %v", err)
	}
	go func() {
		_ = ipc.Serve(ctx, ln, func(_ context.Context, req ipc.Request) (any, error) {
			switch req.Method {
			case "board.sync_github":
				return app.BoardState{SyncError: boardError}, nil
			case "board.launch_dag":
				return nil, errors.New(dagLaunchError)
			default:
				return nil, domain.ErrInvalid
			}
		})
	}()
	runRPC := func(action func()) {
		t.Helper()
		s.ctx = ctx
		s.client = ipc.Client{DataDir: dir}
		s.writes = make(chan func(context.Context), 1)
		s.postOverride = c.Post
		defer func() {
			s.ctx, s.writes, s.postOverride = nil, nil, nil
		}()
		action()
		select {
		case run := <-s.writes:
			callCtx, cancel := context.WithTimeout(ctx, 3*time.Second)
			defer cancel()
			run(callCtx)
		default:
			t.Fatal("workbench action did not queue an RPC")
		}
	}

	// 2. Task Board GitHub SyncError routes to the top toast and deduplicates.
	c.Post(func() { s.setWorkbenchMode(workbenchBoard) })
	tt.Frame()
	runRPC(func() {
		c.Post(s.syncBoardGitHubIssues)
		tt.Frame()
	})
	assertTopToast(t, "board_sync_error", boardError)
	// A second sync returning the same error must leave the toast idle.
	runRPC(func() {
		c.Post(s.syncBoardGitHubIssues)
		tt.Frame()
	})
	tt.Frame()
	if s.topToast.phase != topToastIdle || s.topToast.pendingPush {
		t.Fatalf("expected repeated SyncError to be deduplicated, phase=%d", s.topToast.phase)
	}

	// 3. A failed DAG launch RPC also routes to the unified top toast.
	c.Post(func() {
		s.workbench.dagTemplate = "feature"
		s.wbRx().dagTemplate.Set("feature")
		s.setWorkbenchMode(workbenchDAG)
	})
	tt.Frame()
	settleTesterFrames(tt, 600*time.Millisecond)
	runRPC(func() {
		if err := tt.Click(s.trPair("Run Flow", "启动编排")); err != nil {
			t.Fatalf("click Run Flow: %v", err)
		}
	})
	assertTopToast(t, "dag_launch_error", dagLaunchError)
	if s.workbench.dagLaunching {
		t.Fatal("expected the DAG launch action to stop running after the RPC failed")
	}

	// 4. Workspace & Session Terminal & Browser issues route to top toast outside Settings.
	c.Post(func() {
		s.setWorkbenchMode(workbenchSessions)
		s.setShowWorkspace(true)
		s.setShowChecks(true)
		s.setBottomTab(1)
	})
	thrID := s.snapshot.Threads[0].ID
	c.Post(func() { s.setSelected(thrID) })
	tt.Frame()
	tt.Advance(300 * time.Millisecond) // let Workspace & Terminal drawers finish sliding open
	pv := s.panel(thrID)

	c.Post(func() { pv.setFileIssue("工作区文件读取失败") })
	assertTopToast(t, "workspace_issue", "工作区文件读取失败")
	if pv.issue != "" {
		t.Fatalf("expected pv.issue drained, got %q", pv.issue)
	}

	c.Post(func() {
		pv.terminalIssue = "会话终端附着失败"
		s.setPage(wsPageTerminal)
		pv.bumpTerminal()
	})
	assertTopToast(t, "session_terminal_issue", "会话终端附着失败")
	if pv.terminalIssue != "" {
		t.Fatalf("expected pv.terminalIssue drained, got %q", pv.terminalIssue)
	}

	c.Post(func() {
		s.setPage(wsPageBrowser)
		pv.browser.issue = "浏览器截图证据读取失败"
		s.bumpBrowserView(thrID, &pv.browser)
	})
	assertTopToast(t, "browser_issue", "浏览器截图证据读取失败")
	if pv.browser.issue != "" {
		t.Fatalf("expected browser.issue drained, got %q", pv.browser.issue)
	}

	// 5. Disconnected & reconnected notices render in the exact same top overlay strip (y<=90).
	c.Post(func() { s.setConnected(false) })
	tt.Frame()
	tt.Advance(320 * time.Millisecond)
	rDisc, okDisc := tt.Find("后台连接已断开 · 正在重连…")
	if !okDisc || !tt.HasText("重试") {
		t.Fatalf("expected disconnected top pill with Retry, texts=%v", tt.Texts())
	}
	if rDisc.Y > 90 {
		t.Fatalf("expected disconnected pill near top edge (y<=90), got y=%.1f", rDisc.Y)
	}
	c.Post(func() { s.setConnected(true) })
	tt.Frame()
	tt.Advance(320 * time.Millisecond)
	rReconn, okReconn := tt.Find("已重新连接")
	if !okReconn || rReconn.Y > 90 {
		t.Fatalf("expected reconnected pill near top edge, ok=%v y=%.1f", okReconn, rReconn.Y)
	}
	tt.Advance(2500 * time.Millisecond)
	if tt.HasText("已重新连接") || s.topToast.phase != topToastIdle {
		t.Fatalf("expected reconnected top toast to auto-dismiss cleanly, phase=%d", s.topToast.phase)
	}
}
