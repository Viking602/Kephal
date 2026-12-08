package ui

import (
	"fmt"
	"runtime"
	"slices"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/egoist/mygo"
	mygostyle "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/tern"
	"kephal/internal/ui/kubai"
)

func cliLogoID(agentKind string) string {
	switch strings.ToLower(strings.TrimSpace(agentKind)) {
	case "agy", "antigravity":
		return "antigravity"
	default:
		return strings.ToLower(strings.TrimSpace(agentKind))
	}
}

func cliAgentDisplayName(agentKind string, zh bool) string {
	switch strings.ToLower(strings.TrimSpace(agentKind)) {
	case "claude":
		return "Claude Code"
	case "codex":
		return "OpenAI Codex"
	case "agy", "antigravity":
		return "Antigravity (AGY)"
	case "pi":
		return "Pi"
	case "dim":
		return "DimAgent"
	default:
		if zh {
			return "本地终端 (Shell)"
		}
		return "Local Shell"
	}
}

func cliAgentShortName(agentKind string, zh bool) string {
	switch strings.ToLower(strings.TrimSpace(agentKind)) {
	case "claude":
		return "Claude Code"
	case "codex":
		return "Codex"
	case "agy", "antigravity":
		return "Antigravity"
	case "pi":
		return "Pi"
	case "dim":
		return "DimAgent"
	default:
		if zh {
			return "本地 Shell"
		}
		return "Shell"
	}
}

func cliAgentCommandHint(agentKind, shellLabel string) string {
	switch strings.ToLower(strings.TrimSpace(agentKind)) {
	case "claude":
		return "claude"
	case "codex":
		return "codex"
	case "agy", "antigravity":
		return "agy"
	case "pi":
		return "pi"
	case "dim":
		return "dim"
	default:
		sh := strings.TrimSpace(shellLabel)
		for _, pair := range [][2]string{{"(", ")"}, {"（", "）"}} {
			if idx := strings.LastIndex(sh, pair[0]); idx >= 0 {
				rest := sh[idx+len(pair[0]):]
				if end := strings.Index(rest, pair[1]); end > 0 {
					sh = strings.TrimSpace(rest[:end])
					break
				}
			}
		}
		if sh == "" || strings.Contains(sh, " ") {
			return "shell"
		}
		return strings.ToLower(sh)
	}
}

// anyOverlayOverWebView reports whether a native GPU-rendered popover, modal, or drawer is open.
// On Linux GTK/Wayland, native WebKitWebView child widgets render above GPU overlays; stepping aside
// while a menu/drawer is open ensures dropdowns and drawers are never occluded or unclickable.
func (s *desktop) anyOverlayOverWebView() bool {
	return s.settings || s.paletteOpen || s.picker.open || s.narrowSidebarDrawerOpen ||
		s.workbench.wsOverlayOpen ||
		s.workbench.topBranchMenuOpen || s.workbench.dagTplMenuOpen || s.workbench.dagAgentMenuOpen ||
		s.workbench.dag.ctxMenuOpen ||
		s.workbench.cliHostMenuOpen || s.workbench.cliShellMenuOpen || s.workbench.cliProjMenuOpen || s.workbench.cliAgentMenuOpen
}

func (s *desktop) anyOverlayOverWebViewReactive() bool {
	rx := s.rxInit()
	wrx := s.wbRx()
	return rx.settings.Get() || rx.paletteOpen.Get() || rx.pickerOpen.Get() || rx.narrowSidebarDrawerOpen.Get() ||
		wrx.dagTplMenuOpen.Get() || wrx.dagAgentMenuOpen.Get() || wrx.dagCtxMenuOpen.Get() ||
		wrx.cliHostMenuOpen.Get() || wrx.cliShellMenuOpen.Get() || wrx.cliProjMenuOpen.Get() || wrx.cliAgentMenuOpen.Get() ||
		s.workbench.wsOverlayOpen || s.workbench.topBranchMenuOpen
}

// activeStageUsesNativeWebView reports whether the currently displayed workbench stage
// embeds a native OS child WebView (external Tern portal). Avoiding per-frame container
// transforms on native WebView hosts prevents Windows DWM / WebView2 HWND stutter.
func (s *desktop) activeStageUsesNativeWebView() bool {
	if s.win == nil || s.anyOverlayOverWebView() {
		return false
	}
	if s.workbench.mode != workbenchCLI || s.workbench.composingCLI {
		return false
	}
	tabs := s.workbench.ternStatus.Tabs
	if len(tabs) == 0 {
		return false
	}
	var active *app.TernTab
	for i := range tabs {
		if tabs[i].BlockID == s.workbench.activeBlockID {
			active = &tabs[i]
			break
		}
	}
	if active == nil {
		active = &tabs[0]
	}
	if active.HostKind == domain.CLITermHostBuiltin || strings.HasPrefix(active.BlockID, "vpty-") ||
		active.HostKind == "external" || strings.HasPrefix(active.BlockID, "ext-") {
		return false
	}
	return active.PortalURL != ""
}

// workbenchBackButton renders an unmistakable `← 返回对话 / 返回终端` exit button on Board & DAG views.
func (s *desktop) workbenchBackButton(key string) {
	rx := s.rxInit()
	lblFn := func() string {
		_ = rx.language.Get()
		cli := rx.cliMode.Get()
		if !s.isZH() {
			return "Back"
		}
		if cli {
			return "返回终端"
		}
		return "返回对话"
	}
	btn := ui.ButtonBase().Key(key).Label(lblFn).Style(
		mygostyle.Height(28),
		mygostyle.Padding(0, 9),
		mygostyle.Gap(4),
		mygostyle.Radius(radiusControl),
		mygostyle.Align(mygostyle.Center),
		mygostyle.NoShrink(true),
		mygostyle.BorderWidth(1),
		mygostyle.Cursor(mygostyle.CursorPointer),
		mygostyle.Dynamic(func() mygostyle.Attr {
			p := s.pal()
			return mygostyle.Of(
				mygostyle.Background(p.Surface),
				mygostyle.BorderColor(p.Border),
				mygostyle.Hover(mygostyle.Of(
					mygostyle.Background(p.SurfaceHover),
					mygostyle.BorderColor(p.Accent.Alpha(0.55)),
				)),
				p.TransitionAttr,
			)
		}),
	)
	btn.Children(func() {
		ui.Icon(kubai.ArrowLeft()).Style(
			mygostyle.FontSize(12.5),
			mygostyle.NoShrink(true),
			mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.Text })),
		)
		ui.Text(lblFn).Style(
			mygostyle.FontSize(12),
			mygostyle.FontWeight(580),
			mygostyle.SingleLine(true),
			mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.Text })),
		)
	}).OnClick(func() {
		s.setWorkbenchMode(s.activeBaseMode())
	})
}

// renderWorkbenchModeStage mounts the active workbench surface (Task Board, CLI Workbench,
// or DAG Studio) reactively in response to rx.workbenchMode.
func (s *desktop) renderWorkbenchModeStage(nativeReveal func() float32) {
	rx := s.rxInit()
	ui.DynamicOn(rx.workbenchMode.Get, func(mode workbenchMode) {
		switch mode {
		case workbenchBoard:
			s.taskBoardStage()
		case workbenchCLI:
			s.ternCLIStage(nativeReveal)
		case workbenchDAG:
			s.dagWorkflowStage(nativeReveal)
		}
	})
}

func (s *desktop) refreshTernStatus() {
	s.refreshTernStatusForce(true)
}

func (s *desktop) refreshTernStatusForce(force bool) {
	if s.writes == nil || !s.connected {
		return
	}
	if s.workbench.ternLoading {
		// The in-flight answer may predate what asked for this refresh (a PTY
		// exit, a closed tab). Mark it stale so it is refetched on return.
		if force {
			s.workbench.ternStatusGen++
		}
		return
	}
	// Avoid spawning redundant `tern ls --json` subprocesses on rapid GUI <-> CLI switches
	// when the tab snapshot was just fetched within the freshness window.
	if !force && s.workbench.ternLoaded && !s.workbench.ternFetchedAt.IsZero() && time.Since(s.workbench.ternFetchedAt) < 4*time.Second {
		return
	}
	s.workbench.ternLoading = true
	s.wbRx().ternLoading.Set(true)
	gen := s.workbench.ternStatusGen
	var out app.TernStatus
	s.callQuiet("tern.status", struct{}{}, &out, func(err error) {
		s.workbench.ternLoading = false
		s.wbRx().ternLoading.Set(false)
		if s.workbench.ternStatusGen != gen {
			// Local CLI tab mutations (close/spawn) happened while this snapshot
			// was in flight; discard the stale payload and fetch a fresh snapshot.
			s.refreshTernStatusForce(true)
			return
		}
		s.workbench.ternLoaded = true
		s.workbench.ternFetchedAt = time.Now()
		if err != nil {
			s.workbench.ternStatus.Diagnostic = err.Error()
			s.bumpCLI()
			return
		}
		if len(s.workbench.closingBlocks) > 0 && len(out.Tabs) > 0 {
			filtered := make([]app.TernTab, 0, len(out.Tabs))
			for _, tb := range out.Tabs {
				if _, closing := s.workbench.closingBlocks[tb.BlockID]; !closing {
					filtered = append(filtered, tb)
				}
			}
			out.Tabs = filtered
		}
		s.workbench.ternStatus = out
		if len(s.workbench.cliPTYs) > 0 {
			liveSet := make(map[string]struct{}, len(out.Tabs))
			for _, tb := range out.Tabs {
				liveSet[tb.BlockID] = struct{}{}
			}
			for id := range s.workbench.cliPTYs {
				if _, ok := liveSet[id]; !ok {
					s.releaseCLIBuiltinPTY(id)
				}
			}
		}
		if out.Capabilities != nil {
			s.cliTerm.caps = *out.Capabilities
			if !s.settings && !s.cliTerm.saving {
				cfg := domain.NormalizeCLITerminalConfig(out.Capabilities.Config)
				s.cliTerm.draft = cfg
				s.runtimeSettings.CLITerminal = cfg
				s.settingsDraft.CLITerminal = cfg
			}
			s.cliTerm.loaded = true
			s.invalidateCLIPreviewCache()
		}
		if out.LastSpawnedBlockID != "" && out.LastSpawnedBlockID != s.workbench.lastSeenSpawnBlk && !s.isBlockClosing(out.LastSpawnedBlockID) {
			s.workbench.lastSeenSpawnBlk = out.LastSpawnedBlockID
			// On initial hydration, keep a persisted ActiveCLIBlockID if it is still present
			// instead of clobbering it with LastSpawnedBlockID.
			keepRestored := !s.workbench.initialCLIRecovered && s.workbench.activeBlockID != "" && slices.ContainsFunc(out.Tabs, func(tb app.TernTab) bool {
				return tb.BlockID == s.workbench.activeBlockID
			})
			if !keepRestored {
				s.workbench.activeBlockID = out.LastSpawnedBlockID
			}
		}
		if len(out.Tabs) == 0 {
			s.workbench.activeBlockID = ""
		} else {
			hasActive := false
			for _, tb := range out.Tabs {
				if tb.BlockID == s.workbench.activeBlockID {
					hasActive = true
					break
				}
			}
			if !hasActive {
				s.workbench.activeBlockID = out.Tabs[0].BlockID
				for _, tb := range out.Tabs {
					if tb.Shown {
						s.workbench.activeBlockID = tb.BlockID
						break
					}
				}
			}
			if strings.HasPrefix(s.workbench.activeBlockID, "vpty-") {
				s.ensureCLIBuiltinPTYAttached(s.workbench.activeBlockID)
			} else if !strings.HasPrefix(s.workbench.activeBlockID, "ext-") {
				if s.win == nil || out.PortalURL == "" {
					s.refreshActiveTernPreview()
				}
			}
		}
		s.setActiveCLIBlockID(s.workbench.activeBlockID)
		if !s.workbench.initialCLIRecovered {
			s.workbench.initialCLIRecovered = true
			if !s.workbench.cliMode && s.workbench.mode == workbenchSessions && len(s.snapshot.Threads) == 0 && s.selected == "" &&
				slices.ContainsFunc(out.Tabs, func(tb app.TernTab) bool { return tb.Live }) {
				s.setCLIMode(true)
			}
		}
		s.bumpCLI()
	})
}

func (s *desktop) refreshActiveTernPreview() {
	if s.writes == nil || !s.connected || s.workbench.activeBlockID == "" ||
		strings.HasPrefix(s.workbench.activeBlockID, "vpty-") || strings.HasPrefix(s.workbench.activeBlockID, "ext-") {
		return
	}
	var capRes app.TernCaptureResult
	s.callQuiet("tern.capture", app.TernBlockParams{
		BlockID:    s.workbench.activeBlockID,
		Scrollback: false,
	}, &capRes, func(err error) {
		if err == nil {
			s.workbench.activeCaptText = capRes.Text
			s.bumpCLI()
		}
	})
}

func (s *desktop) setActiveCLIBlockID(blockID string) {
	s.workbench.activeBlockID = blockID
	s.wbRx().activeBlockID.Set(blockID)
	s.prefs.ActiveCLIBlockID = blockID
	s.persistLayout()
}

func (s *desktop) selectTernTab(tb app.TernTab) {
	wrx := s.wbRx()
	s.workbench.composingCLI = false
	wrx.composingCLI.Set(false)
	s.setActiveCLIBlockID(tb.BlockID)
	s.bumpCLI()
	if strings.HasPrefix(tb.BlockID, "vpty-") {
		s.ensureCLIBuiltinPTYAttached(tb.BlockID)
		if s.workbench.cliPTYs != nil {
			if pv := s.workbench.cliPTYs[tb.BlockID]; pv != nil && pv.term != nil {
				pv.term.requestFocusActive()
			}
		}
	}
	if s.prefs.ShowWorkspace {
		s.refreshPanel()
	}
	if s.writes != nil && s.connected {
		s.callQuiet("tern.focus", app.TernBlockParams{BlockID: tb.BlockID}, nil, func(error) {
			if !strings.HasPrefix(tb.BlockID, "vpty-") && !strings.HasPrefix(tb.BlockID, "ext-") &&
				(s.win == nil || tb.PortalURL == "") {
				s.refreshActiveTernPreview()
			}
		})
	}
}

func (s *desktop) spawnTernAgentTab(agentKind, name, initialPrompt string) {
	wrx := s.wbRx()
	prompt := strings.TrimSpace(initialPrompt)
	// The launchpad carries an explicit project pick; quick spawns follow the sidebar scope.
	projectID := s.activeBoardProjectID()
	if !s.workbench.composingCLI {
		if only := s.sidebarSingleFilterProjectID(); only != "" {
			projectID = only
		}
	}
	projectPath := s.projectFor(projectID).Path
	if strings.TrimSpace(name) == "" {
		if tern.IsPlainShellKind(agentKind) {
			if prompt != "" {
				short := prompt
				if utf8.RuneCountInString(short) > 14 {
					r := []rune(short)
					short = string(r[:14]) + "…"
				}
				name = fmt.Sprintf("%s · %s", s.trPair("Terminal", "终端"), short)
			} else if loc := tern.FormatTerminalPathName(projectPath); loc != "" {
				name = loc
			}
		} else if prompt != "" {
			short := prompt
			if utf8.RuneCountInString(short) > 14 {
				r := []rune(short)
				short = string(r[:14]) + "…"
			}
			name = fmt.Sprintf("%s · %s", strings.ToUpper(agentKind), short)
		} else {
			name = fmt.Sprintf("%s CLI", strings.ToUpper(agentKind))
		}
	}
	s.workbench.composingCLI = false
	wrx.composingCLI.Set(false)
	s.ensureCLICapsDefaults()
	cfg := domain.NormalizeCLITerminalConfig(s.cliTerm.draft)
	if s.writes == nil {
		id := fmt.Sprintf("mock-%d", len(s.workbench.ternStatus.Tabs)+1)
		hostKind := cfg.Host
		if hostKind != domain.CLITermHostBuiltin && hostKind != domain.CLITermHostTern {
			hostKind = "external"
		}
		mockTitle := name
		if mockTitle == "" && tern.IsPlainShellKind(agentKind) {
			mockTitle = s.trPair("Terminal", "终端")
		}
		tb := app.TernTab{
			BlockID:    id,
			Title:      mockTitle,
			AgentKind:  agentKind,
			HostKind:   hostKind,
			HostID:     cfg.Host,
			HostLabel:  tern.HostDisplayLabel(cfg.Host, s.isZH()),
			ShellLabel: s.activeCLIShellLabel(),
			Live:       true,
			Cwd:        projectPath,
		}
		s.workbench.ternStatus.Tabs = append(s.workbench.ternStatus.Tabs, tb)
		s.prefs.CLIMode = true
		s.setActiveCLIBlockID(id)
		if prompt != "" {
			s.workbench.activeCaptText = fmt.Sprintf("[%s] %s\n> %s", strings.ToUpper(agentKind), name, prompt)
		}
		s.bumpCLI()
		return
	}
	var created app.TernTab
	params := app.TernSpawnParams{
		ProjectID:     projectID,
		Name:          name,
		AgentKind:     agentKind,
		InitialPrompt: prompt,
		HostOverride:  cfg.Host,
		ShellOverride: cfg.Shell,
	}
	if cfg.Host == domain.CLITermHostBuiltin {
		params.Colors = s.prefs.TerminalAppearance.resolve(s.palPeek()).defaultColors()
	}
	s.bumpCLI()
	s.call("tern.spawn", params, &created, func(err error) {
		if err == nil && created.BlockID != "" {
			s.workbench.ternStatusGen++
			s.workbench.composingCLI = false
			s.workbench.lastSeenSpawnBlk = created.BlockID
			wrx.composingCLI.Set(false)
			s.prefs.CLIMode = true
			s.setActiveCLIBlockID(created.BlockID)
			if strings.HasPrefix(created.BlockID, "vpty-") {
				s.ensureCLIBuiltinPTYAttached(created.BlockID)
			}
			s.bumpCLI()
			s.refreshTernStatus()
		}
	})
}

func (s *desktop) reopenBuiltinCLITab(blockID string) {
	if !strings.HasPrefix(blockID, "vpty-") || s.isBlockClosing(blockID) || s.writes == nil || !s.connected {
		return
	}
	var updated app.TernTab
	s.call("tern.reopen", app.TernReopenParams{
		BlockID: blockID,
		Colors:  s.prefs.TerminalAppearance.resolve(s.palPeek()).defaultColors(),
	}, &updated, func(err error) {
		if err != nil || s.isBlockClosing(blockID) {
			return
		}
		s.workbench.ternStatusGen++
		if updated.BlockID == blockID {
			for i, tb := range s.workbench.ternStatus.Tabs {
				if tb.BlockID == blockID {
					s.workbench.ternStatus.Tabs[i] = updated
					break
				}
			}
		}
		s.releaseCLIBuiltinPTY(blockID)
		s.ensureCLIBuiltinPTYAttached(blockID)
		s.bumpCLI()
		s.refreshTernStatus()
	})
}

func (s *desktop) relaunchCLITab(blockID, hostOverride string) {
	if blockID == "" || s.writes == nil || !s.connected {
		return
	}
	var updated app.TernTab
	s.call("tern.relaunch", app.TernBlockParams{
		BlockID:      blockID,
		HostOverride: hostOverride,
	}, &updated, func(err error) {
		if err == nil {
			s.refreshTernStatus()
		}
	})
}

func (s *desktop) submitCLICompose() {
	if !s.connected {
		return
	}
	wrx := s.wbRx()
	ag := s.workbench.cliAgent
	if ag == "" {
		ag = "claude"
	}
	prompt := strings.TrimSpace(s.workbench.cliPromptDraft)
	if prompt == "" {
		prompt = strings.TrimSpace(wrx.cliPromptDraft.Peek())
	}
	s.workbench.cliPromptDraft = ""
	wrx.cliPromptDraft.Set("")
	s.spawnTernAgentTab(ag, "", prompt)
}

func (s *desktop) sendTernInputTo(blockID, kind, value string) {
	if blockID == "" {
		return
	}
	if s.writes == nil {
		s.workbench.activeCaptText += "\n> " + value
		s.bumpCLI()
		return
	}
	s.callQuiet("tern.send", app.TernSendParams{
		BlockID: blockID,
		Kind:    kind,
		Value:   value,
	}, nil, func(err error) {
		if err == nil && blockID == s.workbench.activeBlockID {
			s.refreshActiveTernPreview()
		}
	})
}

func (s *desktop) ternTabContextMenu(target ui.Element, tb app.TernTab) {
	extURL := s.workbench.ternStatus.WebGPUURL
	if extURL == "" {
		extURL = tb.PortalURL
	}
	buildItems := func() []overlay.MenuItem {
		openLbl, approveLbl, ctrlcLbl, closeLbl := "Open in Browser", "Approve (y + Enter)", "Interrupt (Ctrl+C)", "Close Tab"
		if s.isZH() {
			openLbl = "在浏览器中打开"
			approveLbl = "同意放行 (y + Enter)"
			ctrlcLbl = "发送中断 (Ctrl+C)"
			closeLbl = "关闭标签"
		}
		items := []overlay.MenuItem{
			{Key: "open-browser", Label: openLbl, Icon: kubai.ExternalLink(), Disabled: extURL == ""},
			{Divider: true},
			{Key: "approve-y", Label: approveLbl, Icon: kubai.Check()},
			{Key: "ctrl-c", Label: ctrlcLbl, Icon: kubai.Square()},
		}
		if pv := s.workbench.cliPTYs[tb.BlockID]; pv != nil && pv.term != nil {
			if d := pv.term.display.Load(); d != nil && len(d.panes) == 1 {
				if pane := d.panes[d.active]; pane != nil && !pane.Ended {
					items = append(items, overlay.MenuItem{Divider: true},
						overlay.MenuItem{Key: "split-right", Label: s.tr("Split right"), Icon: kubai.PanelRight()},
						overlay.MenuItem{Key: "split-below", Label: s.tr("Split below"), Icon: kubai.PanelBottom()},
					)
				}
			}
		}
		items = append(items, overlay.MenuItem{Divider: true}, overlay.MenuItem{Key: "close-tab", Label: closeLbl, Icon: kubai.Trash2()})
		return items
	}
	liquidContextMenu(target, buildItems, s.pal, s.themeWaveActive, func(choice string) {
		switch choice {
		case "open-browser":
			openExternalURL(extURL)
		case "approve-y":
			s.sendTernInputTo(tb.BlockID, "text", "y\n")
		case "ctrl-c":
			s.sendTernInputTo(tb.BlockID, "keys", "ctrl+c")
		case "split-right", "split-below":
			if pv := s.workbench.cliPTYs[tb.BlockID]; pv != nil && pv.term != nil {
				if d := pv.term.display.Load(); d != nil && len(d.panes) == 1 {
					if pane := d.panes[d.active]; pane != nil && !pane.Ended {
						pv.term.zoom = 0
						pv.term.send("split", app.TerminalControl{Pane: d.active, Vertical: choice == "split-below"})
					}
				}
			}
		case "close-tab":
			s.closeTernTab(tb.BlockID)
		}
	})
}

func (s *desktop) isBlockClosing(blockID string) bool {
	if blockID == "" || len(s.workbench.closingBlocks) == 0 {
		return false
	}
	_, ok := s.workbench.closingBlocks[blockID]
	return ok
}

func (s *desktop) closeTernTab(blockID string) {
	if blockID == "" || s.isBlockClosing(blockID) {
		return
	}
	if s.workbench.closingBlocks == nil {
		s.workbench.closingBlocks = make(map[string]struct{})
	}
	s.workbench.closingBlocks[blockID] = struct{}{}
	s.workbench.ternStatusGen++
	s.releaseCLIBuiltinPTY(blockID)

	// Optimistically remove the tab from local UI state immediately so the next
	// frame does not render the closing tab and re-trigger tern.pty.attach against
	// a backend block that is being deleted (which caused a spurious "record not found" toast).
	kept := make([]app.TernTab, 0, len(s.workbench.ternStatus.Tabs))
	closedIdx := -1
	for i, tb := range s.workbench.ternStatus.Tabs {
		if tb.BlockID == blockID {
			closedIdx = i
			continue
		}
		kept = append(kept, tb)
	}
	s.workbench.ternStatus.Tabs = kept
	if s.workbench.activeBlockID == blockID {
		s.workbench.activeBlockID = ""
		if len(kept) > 0 {
			nextIdx := closedIdx
			if nextIdx < 0 || nextIdx >= len(kept) {
				nextIdx = len(kept) - 1
			}
			s.workbench.activeBlockID = kept[nextIdx].BlockID
		}
	}
	s.setActiveCLIBlockID(s.workbench.activeBlockID)
	s.bumpCLI()
	if s.writes == nil {
		delete(s.workbench.closingBlocks, blockID)
		return
	}
	s.callQuiet("tern.close", app.TernBlockParams{BlockID: blockID}, nil, func(err error) {
		delete(s.workbench.closingBlocks, blockID)
		if err != nil && !isIPCNotFound(err) {
			s.pushErrorToast(err.Error())
		}
		s.refreshTernStatus()
	})
}

func (s *desktop) syncTernWebView(targetURL string) *mygo.WebView {
	if s.win == nil || targetURL == "" {
		return nil
	}
	if s.workbench.ternWebView == nil || s.workbench.ternWebView.IsDestroyed() {
		wv, err := s.win.NewWebView(mygo.WebViewOptions{
			URL:             targetURL,
			BackgroundColor: "light-dark(#161925, #0f111a)",
			Page: mygo.PageOptions{
				Untrusted: true,
			},
		})
		if err != nil {
			return nil
		}
		s.workbench.ternWebView = wv
		s.workbench.ternWebViewURL = targetURL
		return wv
	}
	if s.workbench.ternWebViewURL != targetURL {
		s.workbench.ternWebViewURL = targetURL
		_ = s.workbench.ternWebView.Page().LoadURL(targetURL)
	}
	return s.workbench.ternWebView
}

// activeCLIBuiltinTerminal returns the attached native PTY view for the currently displayed
// active CLI tab when not on the Launchpad, or nil otherwise.
func (s *desktop) activeCLIBuiltinTerminal() *nativeTerminalView {
	if !s.workbench.cliMode || s.workbench.mode != workbenchCLI || s.workbench.composingCLI {
		return nil
	}
	tabs := s.workbench.ternStatus.Tabs
	if len(tabs) == 0 {
		return nil
	}
	id := s.workbench.activeBlockID
	var active *app.TernTab
	for i := range tabs {
		if tabs[i].BlockID == id {
			active = &tabs[i]
			break
		}
	}
	if active == nil {
		active = &tabs[0]
	}
	if active.HostKind != domain.CLITermHostBuiltin && !strings.HasPrefix(active.BlockID, "vpty-") {
		return nil
	}
	if s.workbench.cliPTYs == nil {
		return nil
	}
	if pv := s.workbench.cliPTYs[active.BlockID]; pv != nil {
		return pv.term
	}
	return nil
}

// ternCLIStage replaces the main UI conversation island with the Multi-Tab Agent CLI Workbench.
// Supports native PTY tabs, Tern daemon tabs, and External Managed Terminal tabs
// with smooth directional transitions between Launchpad and active tabs.
func (s *desktop) ternCLIStage(nativeReveal func() float32) {
	rx := s.rxInit()
	wrx := s.wbRx()
	s.ensureCLICapsDefaults()
	if !s.workbench.ternLoaded && !s.workbench.ternLoading {
		ui.Current().Post(func() { s.refreshTernStatusForce(false) })
	}

	resolveActiveTab := func() (*app.TernTab, int) {
		_ = rx.workbenchRev.Get()
		_ = rx.cliTermRev.Get()
		_ = wrx.cliRev.Get()
		activeID := wrx.activeBlockID.Get()
		tabs := s.workbench.ternStatus.Tabs
		for i := range tabs {
			if tabs[i].BlockID == activeID {
				cp := tabs[i]
				return &cp, i
			}
		}
		if len(tabs) > 0 {
			cp := tabs[0]
			return &cp, 0
		}
		return nil, 0
	}

	subHandle := s.localRevealAnim(
		"cli-sub-view",
		func() string {
			tab, _ := resolveActiveTab()
			if tab != nil && !wrx.composingCLI.Get() {
				return "cli:tab:" + tab.BlockID
			}
			return "cli:compose"
		},
		func() int {
			tab, idx := resolveActiveTab()
			if tab != nil && !wrx.composingCLI.Get() {
				return idx + 1
			}
			return 0
		},
		cliSubViewRevealDur,
		func() bool { return s.reduceMotion() || s.stageAnimActive() },
	)
	ui.Effect(func() {
		_ = subHandle.Progress.Get()
		s.workbench.cliSubViewAnim.active = !subHandle.Progress.Settled()
	})

	ui.Column().Key("wb-tern-cli-stage").Style(
		mygostyle.Width(mygostyle.Fill),
		mygostyle.Height(mygostyle.Fill),
		mygostyle.MinWidth(0),
		mygostyle.MinHeight(0),
		mygostyle.Overflow(mygostyle.Clip),
	).Children(func() {
		ui.DynamicOn(func() string {
			tab, _ := resolveActiveTab()
			if tab == nil || wrx.composingCLI.Get() {
				return "compose"
			}
			return "tab:" + tab.BlockID
		}, func(modeKey string) {
			if modeKey == "compose" {
				wrap := ui.Column().Key("cli-sub-compose-wrap").Style(
					mygostyle.Grow(1),
					mygostyle.Width(mygostyle.Fill),
					mygostyle.Height(mygostyle.Fill),
					mygostyle.MinWidth(0),
					mygostyle.MinHeight(0),
				)
				applyDirectionalRevealReactive(wrap, subHandle.Progress.Get, subHandle.Dir.Get, func() bool { return false }, 12)
				wrap.Children(func() {
					s.cliComposeStage()
				})
				return
			}

			tabID := strings.TrimPrefix(modeKey, "tab:")
			findTab := func() (app.TernTab, bool) {
				_ = rx.workbenchRev.Get()
				_ = rx.cliTermRev.Get()
				_ = wrx.cliRev.Get()
				for _, tb := range s.workbench.ternStatus.Tabs {
					if tb.BlockID == tabID {
						return tb, true
					}
				}
				return app.TernTab{}, false
			}
			type tabLookup struct {
				tab app.TernTab
				ok  bool
			}
			initial := ui.Untrack(func() tabLookup {
				tab, ok := findTab()
				return tabLookup{tab: tab, ok: ok}
			})
			if !initial.ok {
				return
			}
			initialTab := initial.tab

			isBuiltin := initialTab.HostKind == domain.CLITermHostBuiltin || strings.HasPrefix(initialTab.BlockID, "vpty-")
			activeTermFn := func() *nativeTerminalView {
				_ = rx.cliTermRev.Get()
				_ = wrx.cliRev.Get()
				if isBuiltin && s.workbench.cliPTYs != nil {
					if pv := s.workbench.cliPTYs[tabID]; pv != nil {
						return pv.term
					}
				}
				return nil
			}

			// ── Restrained Single-Line Terminal Workbench Header ──
			hdrRow := ui.Row().Key("tern-active-hdr").KeepFocus().Style(
				mygostyle.Width(mygostyle.Fill),
				mygostyle.Height(38),
				mygostyle.Padding(0, 12),
				mygostyle.Gap(8),
				mygostyle.Align(mygostyle.Center),
				mygostyle.NoShrink(true),
				mygostyle.BorderWidth(0, 0, 1, 0),
				mygostyle.Dynamic(func() mygostyle.Attr {
					p := s.pal()
					return mygostyle.Of(
						mygostyle.Background(p.Toolbar),
						mygostyle.BorderColor(p.BorderSubtle),
					)
				}),
			)
			applyDirectionalRevealReactive(hdrRow, nativeReveal, func() float32 { return -1 }, func() bool { return true }, 12)
			hdrRow.Children(func() {
				titleGrp := ui.Row().Style(
					mygostyle.Gap(7),
					mygostyle.Align(mygostyle.Center),
					mygostyle.MinWidth(0),
					mygostyle.Shrink(1),
					ui.LivePose(func() mygostyle.Transform {
						p := subHandle.Progress.Get()
						if p >= 0.999 {
							return mygostyle.Transform{}
						}
						return mygostyle.Transform{Y: (1 - p) * 6 * subHandle.Dir.Get()}
					}),
				)
				titleGrp.Children(func() {
					ui.Dynamic(func() {
						_ = rx.language.Get()
						tb, found := findTab()
						if !found {
							tb = initialTab
						}
						zh := s.isZH()
						tabStatus, tabStatuses := s.cliTabProgramStatus(tb)
						ui.Box().Style(
							mygostyle.Width(6.5),
							mygostyle.Height(6.5),
							mygostyle.Radius(3.5),
							mygostyle.NoShrink(true),
							mygostyle.Background(func() mygostyle.Color {
								p := s.pal()
								if tabStatus != nil {
									return resolveProgramStatusVisual(p, *tabStatus).dot
								}
								if tb.Live {
									return p.Success
								}
								return p.TextSubtle.Alpha(0.55)
							}),
						)
						if tb.AgentKind != "shell" {
							runtimeLogo(cliLogoID(tb.AgentKind), 13.5)
						} else {
							ui.Icon(kubai.Terminal()).Style(
								mygostyle.FontSize(13.5),
								mygostyle.NoShrink(true),
								mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.TextMuted })),
							)
						}
						ui.Text(s.cliTabDisplayTitle(tb)).Style(
							mygostyle.FontSize(12.5),
							mygostyle.FontWeight(600),
							mygostyle.SingleLine(true),
							mygostyle.Ellipsis("…"),
							mygostyle.Shrink(1),
							mygostyle.MinWidth(0),
							mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.Text })),
						)
						if tabStatus != nil {
							s.renderProgramStatusPill(s.palPeek(), "cli-hdr-osc7501", *tabStatus, tabStatuses, 240)
						}

						hostLbl := tb.HostLabel
						if tb.HostKind == domain.CLITermHostBuiltin || tb.HostID == domain.CLITermHostBuiltin {
							hostLbl = tern.HostDisplayLabel(domain.CLITermHostBuiltin, zh)
						} else if hostLbl == "" {
							hostLbl = tern.HostDisplayLabel(tb.HostID, zh)
						}
						if hostLbl != "" || tb.ShellLabel != "" {
							ui.Box().Style(
								mygostyle.Width(1),
								mygostyle.Height(11),
								mygostyle.NoShrink(true),
								mygostyle.Background(s.palColor(func(p palette) mygostyle.Color { return p.BorderSubtle })),
							)
							ui.Row().Style(mygostyle.Gap(5), mygostyle.Align(mygostyle.Center), mygostyle.NoShrink(true)).Children(func() {
								if hostLbl != "" {
									ui.Text(hostLbl).Style(
										mygostyle.FontSize(11),
										mygostyle.FontWeight(500),
										mygostyle.SingleLine(true),
										mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.TextSubtle })),
									)
								}
								if hostLbl != "" && tb.ShellLabel != "" {
									ui.Text("·").Style(
										mygostyle.FontSize(11),
										mygostyle.SingleLine(true),
										mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.TextSubtle.Alpha(0.65) })),
									)
								}
								if tb.ShellLabel != "" {
									ui.Text(tb.ShellLabel).Style(
										mygostyle.FontSize(11),
										mygostyle.FontWeight(520),
										mygostyle.SingleLine(true),
										mygostyle.Dynamic(func() mygostyle.Attr {
											p := s.pal()
											return mygostyle.Of(mygostyle.Font(p.CodeFont), mygostyle.TextColor(p.TextMuted))
										}),
									)
								}
							})
						}

						activeTerm := activeTermFn()
						paneCount := activeTerm.paneCount()
						isZoomed := activeTerm.isZoomed()
						if paneCount > 1 {
							paneLbl := fmt.Sprintf("%d panes", paneCount)
							if zh {
								paneLbl = fmt.Sprintf("%d 窗格", paneCount)
							}
							if isZoomed {
								if zh {
									paneLbl = fmt.Sprintf("已最大化 · %d", paneCount)
								} else {
									paneLbl = fmt.Sprintf("Zoomed · %d", paneCount)
								}
							}
							ui.Row().Key("cli-hdr-pane-badge").Style(
								mygostyle.Height(19),
								mygostyle.Padding(0, 6),
								mygostyle.Radius(5),
								mygostyle.Align(mygostyle.Center),
								mygostyle.NoShrink(true),
								mygostyle.Background(s.palColor(func(p palette) mygostyle.Color { return p.AccentSurface })),
							).Children(func() {
								ui.Text(paneLbl).Style(
									mygostyle.FontSize(10.5),
									mygostyle.FontWeight(580),
									mygostyle.FontFeatures("tnum"),
									mygostyle.SingleLine(true),
									mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.Accent })),
								)
							})
						}
					})
				})

				ui.Spacer()

				ui.Show(func() bool {
					tb, ok := findTab()
					return ok && s.cliTabDisplayAddressHint(tb) != ""
				}, func() {
					ui.Text(func() string {
						tb, _ := findTab()
						return s.cliTabDisplayAddressHint(tb)
					}).Style(
						mygostyle.FontSize(11),
						mygostyle.SingleLine(true),
						mygostyle.Ellipsis("…"),
						mygostyle.MaxWidth(190),
						mygostyle.Dynamic(func() mygostyle.Attr {
							p := s.pal()
							return mygostyle.Of(mygostyle.Font(p.CodeFont), mygostyle.TextColor(p.TextSubtle))
						}),
					)
					ui.Box().Style(
						mygostyle.Width(1),
						mygostyle.Height(11),
						mygostyle.NoShrink(true),
						mygostyle.Background(s.palColor(func(p palette) mygostyle.Color { return p.BorderSubtle })),
					)
				})

				hdrIconBtn := func(key string, tip func() string, hotkey string, icon func() *ui.SVG, active func() bool, danger bool, onClick func()) {
					hov := ui.NewSignal(false)
					isAct := func() bool { return active != nil && active() }
					b := ui.ButtonBase().Key(key).Label(tip).Style(
						mygostyle.Width(26),
						mygostyle.Height(26),
						mygostyle.Radius(7),
						mygostyle.Align(mygostyle.Center),
						mygostyle.Justify(mygostyle.Center),
						mygostyle.NoShrink(true),
						mygostyle.Cursor(mygostyle.CursorPointer),
						mygostyle.Dynamic(func() mygostyle.Attr {
							p := s.pal()
							bg := mygostyle.Transparent
							switch {
							case isAct():
								bg = p.AccentSurface
							case hov.Get():
								if danger {
									bg = p.DangerSurface
								} else {
									bg = p.SurfaceHover
								}
							}
							return mygostyle.Of(mygostyle.Background(bg), p.TransitionAttr)
						}),
					)
					b.OnHover(func(in bool) { hov.Set(in) })
					b.Children(func() {
						ui.Icon(icon).Style(
							mygostyle.FontSize(13),
							mygostyle.TextColor(func() mygostyle.Color {
								p := s.pal()
								switch {
								case isAct():
									return p.Accent
								case hov.Get():
									if danger {
										return p.Danger
									}
									return p.Text
								default:
									return p.IconMuted
								}
							}),
						)
					}).OnClick(onClick)
					overlay.Tooltip(b, tip, overlay.TooltipProps{Hotkey: hotkey})
				}

				// Built-in PTY Split & Zoom controls directly in the single consolidated header bar.
				ui.Show(func() bool { return activeTermFn() != nil }, func() {
					splitRightHotkey := "ctrl+shift+d"
					splitBelowHotkey := "ctrl+shift+e"
					if runtime.GOOS == "darwin" {
						splitRightHotkey = "mod+d"
						splitBelowHotkey = "mod+shift+d"
					}
					hdrIconBtn("cli-hdr-split-right", s.trSig("Split right"), splitRightHotkey, func() *ui.SVG { return kubai.PanelRight() }, nil, false, func() {
						if t := activeTermFn(); t != nil {
							t.splitActive(false)
							t.requestFocusActive()
						}
					})
					hdrIconBtn("cli-hdr-split-below", s.trSig("Split below"), splitBelowHotkey, func() *ui.SVG { return kubai.PanelBottom() }, nil, false, func() {
						if t := activeTermFn(); t != nil {
							t.splitActive(true)
							t.requestFocusActive()
						}
					})
					ui.Show(func() bool { return activeTermFn().paneCount() > 1 }, func() {
						hdrIconBtn(
							"cli-hdr-pane-zoom",
							func() string {
								_ = rx.language.Get()
								if activeTermFn().isZoomed() {
									return s.tr("Restore panes")
								}
								return s.tr("Maximize pane")
							},
							"",
							func() *ui.SVG {
								if activeTermFn().isZoomed() {
									return kubai.Minimize2()
								}
								return kubai.Maximize2()
							},
							func() bool { return activeTermFn().isZoomed() },
							false,
							func() {
								if t := activeTermFn(); t != nil {
									t.toggleZoomActive()
									t.requestFocusActive()
								}
							},
						)
					})
					ui.Box().Style(
						mygostyle.Width(1),
						mygostyle.Height(11),
						mygostyle.NoShrink(true),
						mygostyle.Background(s.palColor(func(p palette) mygostyle.Color { return p.BorderSubtle })),
					)
				})

				if strings.HasPrefix(tabID, "vpty-") {
					ui.Show(func() bool {
						tab, ok := findTab()
						return ok && !tab.Live
					}, func() {
						s.wbLiquidPillBtn("cli-hdr-reopen", s.trPairSig("Reopen / Resume", "重新打开 / 恢复会话"),
							kubai.RotateCcw(), nil, true, false).
							Style(mygostyle.Dynamic(func() mygostyle.Attr { return uiMotionTransition(s.pal(), s.reduceMotion()) })).
							OnClick(func() { s.reopenBuiltinCLITab(tabID) })
					})
				}
				hdrIconBtn("cli-hdr-new", s.trPairSig("New terminal", "新建终端"), "mod+n", func() *ui.SVG { return kubai.Plus() }, nil, false, s.openNewCLISession)
				if strings.HasPrefix(tabID, "vpty-") || strings.HasPrefix(tabID, "ext-") {
					hdrIconBtn("cli-hdr-ext-open", s.trPairSig("Open in external terminal", "在外部托管终端中打开"), "", func() *ui.SVG { return kubai.ExternalLink() }, nil, false, func() {
						s.relaunchCLITab(tabID, "")
					})
				}
				hdrIconBtn("cli-hdr-settings", s.trPairSig("Terminal appearance & settings", "终端外观与 Shell 设置"), "", func() *ui.SVG { return kubai.SlidersHorizontal() }, nil, false, func() {
					if isBuiltin {
						s.openTerminalAppearance()
					} else {
						s.openSettings(9, "")
					}
				})
				hdrIconBtn("cli-hdr-close", s.trPairSig("Close tab", "关闭当前终端标签"), "", func() *ui.SVG { return kubai.X() }, nil, true, func() {
					s.closeTernTab(tabID)
				})
			})
			s.ternTabContextMenu(hdrRow, initialTab)

			// ── Main Viewport (pure GPU slide for native panels; zero HWND move on WebView) ──
			bodyWrap := ui.Column().Key("cli-sub-viewport-wrap").Style(
				mygostyle.Grow(1),
				mygostyle.Width(mygostyle.Fill),
				mygostyle.MinHeight(0),
			)
			isNativeWebView := s.win != nil && !s.anyOverlayOverWebView() &&
				!isBuiltin && initialTab.HostKind != "external" && !strings.HasPrefix(initialTab.BlockID, "ext-") &&
				initialTab.PortalURL != ""
			if !isNativeWebView {
				applyDirectionalRevealReactive(bodyWrap, subHandle.Progress.Get, subHandle.Dir.Get, func() bool { return false }, 10)
			}
			bodyWrap.Children(func() {
				switch {
				case isBuiltin:
					s.cliBuiltinTerminalViewport(initialTab)
				case initialTab.HostKind == "external" || strings.HasPrefix(initialTab.BlockID, "ext-"):
					s.cliExternalTerminalViewport(initialTab)
				default:
					s.cliTernPortalViewport(initialTab)
				}
			})
		})
	})
}

func (s *desktop) cliBuiltinTerminalViewport(tb app.TernTab) {
	c := ui.Current()
	rx := s.rxInit()
	wrx := s.wbRx()
	pv := s.cliPTYView(tb.BlockID)
	if pv.term == nil && !pv.busy && !s.isBlockClosing(tb.BlockID) && s.connected && s.ctx != nil && strings.HasPrefix(tb.BlockID, "vpty-") {
		c.Post(func() { s.ensureCLIBuiltinPTYAttached(tb.BlockID) })
	}

	termPtr := func() *nativeTerminalView {
		_ = rx.cliTermRev.Get()
		_ = wrx.cliRev.Get()
		_ = rx.workbenchRev.Get()
		return s.cliPTYView(tb.BlockID).term
	}

	// Key strictly on the *nativeTerminalView pointer so OSC title/cwd/SSH metadata updates
	// or background tern.status refreshes never tear down and defocus the active terminal.
	ui.DynamicOn(termPtr, func(term *nativeTerminalView) {
		if term != nil {
			term.codexCLI = tb.AgentKind == "codex"
			s.nativeTerminal(term, terminalCLI).Key("cli-term-" + tb.BlockID).Style(
				mygostyle.Grow(1),
				mygostyle.Width(mygostyle.Fill),
				mygostyle.MinHeight(0),
			)
			return
		}

		ui.Dynamic(func() {
			_ = rx.cliTermRev.Get()
			_ = wrx.cliRev.Get()
			_ = rx.workbenchRev.Get()
			pv := s.cliPTYView(tb.BlockID)
			// Connecting / Demo headless preview fallback
			ui.Column().Key("cli-builtin-fallback-"+tb.BlockID).Style(
				mygostyle.Grow(1),
				mygostyle.Width(mygostyle.Fill),
				mygostyle.MinHeight(0),
				mygostyle.Padding(16, 18),
				mygostyle.Gap(10),
				mygostyle.Background(func() mygostyle.Color {
					return s.prefs.TerminalAppearance.resolve(s.pal()).backdrop
				}),
			).Children(func() {
				if pv.busy {
					ui.Row().Style(mygostyle.Gap(8), mygostyle.Align(mygostyle.Center)).Children(func() {
						paintSpinningIcon(
							"cli-pty-spin-"+tb.BlockID,
							kubai.LoaderCircle(),
							14, 14,
							s.palColor(func(p palette) mygostyle.Color { return p.Accent }),
							850*time.Millisecond,
							s.reduceMotion,
						)
						ui.Text(s.trPairSig("Starting built-in terminal…", "正在启动内置终端…")).Style(
							mygostyle.FontSize(12.5),
							mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.TextMuted })),
						)
					})
					return
				}
				if pv.issue != "" {
					issue := pv.issue
					pv.issue = ""
					c.Post(func() { s.pushErrorToast(issue) })
				}
				preview := s.workbench.activeCaptText
				if strings.TrimSpace(preview) == "" {
					dispTitle := s.cliTabDisplayTitle(tb)
					if tern.IsPlainShellKind(tb.AgentKind) {
						preview = fmt.Sprintf("[%s · %s] %s", tb.HostLabel, tb.ShellLabel, dispTitle)
					} else {
						preview = fmt.Sprintf("[%s · %s · %s] %s", strings.ToUpper(tb.AgentKind), tb.HostLabel, tb.ShellLabel, dispTitle)
					}
				}
				ui.Text(preview).Style(
					mygostyle.LineHeight(1.5),
					mygostyle.Dynamic(func() mygostyle.Attr {
						st := s.prefs.TerminalAppearance.resolve(s.pal())
						return mygostyle.Of(
							mygostyle.Font(st.font.Family),
							mygostyle.FontSize(st.font.Size),
							mygostyle.TextColor(st.foreground),
						)
					}),
				).Selectable()
			})
		})
	})
}

func (s *desktop) cliExternalTerminalViewport(tb app.TernTab) {
	rx := s.rxInit()
	ui.ScrollView().Key("cli-ext-scroll-"+tb.BlockID).Style(
		mygostyle.Grow(1),
		mygostyle.Width(mygostyle.Fill),
		mygostyle.MinHeight(0),
	).Children(func() {
		ui.Column().Style(
			mygostyle.Width(mygostyle.Fill),
			mygostyle.MinHeight(420),
			mygostyle.Align(mygostyle.Center),
			mygostyle.Justify(mygostyle.Center),
			mygostyle.Padding(28, 24),
		).Children(func() {
			ui.Column().Style(
				mygostyle.MaxWidth(560),
				mygostyle.Width(mygostyle.Fill),
				mygostyle.Padding(22, 24),
				mygostyle.Gap(14),
				mygostyle.Radius(14),
				mygostyle.BorderWidth(1),
				mygostyle.Dynamic(func() mygostyle.Attr {
					p := s.pal()
					return mygostyle.Of(
						mygostyle.Background(p.Surface),
						mygostyle.BorderColor(p.Border),
						mygostyle.Shadow(mygostyle.BoxShadow{X: 0, Y: 6, Blur: 22, Spread: 0, Color: p.Shadow.Alpha(0.24)}),
					)
				}),
			).Children(func() {
				ui.Row().Style(mygostyle.Width(mygostyle.Fill), mygostyle.Gap(12), mygostyle.Align(mygostyle.Center)).Children(func() {
					ui.Box().Style(
						mygostyle.Width(42),
						mygostyle.Height(42),
						mygostyle.Radius(11),
						mygostyle.Align(mygostyle.Center),
						mygostyle.Justify(mygostyle.Center),
						mygostyle.BorderWidth(1),
						mygostyle.Dynamic(func() mygostyle.Attr {
							p := s.pal()
							return mygostyle.Of(
								mygostyle.Background(p.AccentSurface),
								mygostyle.BorderColor(p.Accent.Alpha(0.35)),
							)
						}),
					).Children(func() {
						ui.Icon(kubai.AppWindow()).Style(
							mygostyle.FontSize(20),
							mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.Accent })),
						)
					})
					ui.Column().Style(mygostyle.Grow(1), mygostyle.MinWidth(0), mygostyle.Gap(3)).Children(func() {
						ui.Text(s.trPairSig(
							fmt.Sprintf("Launched in %s", tb.HostLabel),
							fmt.Sprintf("已在 %s 托管启动", tb.HostLabel),
						)).Style(
							mygostyle.FontSize(15.5),
							mygostyle.FontWeight(650),
							mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.Text })),
						)
						ui.Text(s.trPairSig(
							"This Agent CLI session is running inside your chosen external terminal program.",
							"当前 Agent CLI 会话已由你选择的外部终端程序托管运行，可随时重新拉起或切换终端配置。",
						)).Style(
							mygostyle.FontSize(12),
							mygostyle.LineHeight(1.45),
							mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.TextMuted })),
						)
					})
				})

				metaRow := func(enK, zhK, v string) {
					if strings.TrimSpace(v) == "" {
						return
					}
					ui.Row().Style(mygostyle.Width(mygostyle.Fill), mygostyle.Gap(10), mygostyle.Align(mygostyle.Center)).Children(func() {
						ui.Text(s.trPairSig(enK, zhK)).Style(
							mygostyle.FontSize(11.5),
							mygostyle.FontWeight(560),
							mygostyle.Width(86),
							mygostyle.SingleLine(true),
							mygostyle.NoShrink(true),
							mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.TextSubtle })),
						)
						ui.Text(v).Style(
							mygostyle.FontSize(11.5),
							mygostyle.Grow(1),
							mygostyle.MinWidth(0),
							mygostyle.Dynamic(func() mygostyle.Attr {
								p := s.pal()
								return mygostyle.Of(mygostyle.Font(p.CodeFont), mygostyle.TextColor(p.TextMuted))
							}),
						).Selectable()
					})
				}
				ui.Column().Style(
					mygostyle.Width(mygostyle.Fill),
					mygostyle.Padding(11, 13),
					mygostyle.Gap(6),
					mygostyle.Radius(10),
					mygostyle.BorderWidth(1),
					mygostyle.Dynamic(func() mygostyle.Attr {
						p := s.pal()
						return mygostyle.Of(
							mygostyle.Background(p.SurfaceRaised),
							mygostyle.BorderColor(p.BorderSubtle),
						)
					}),
				).Children(func() {
					metaRow("Host", "托管终端", tb.HostLabel)
					metaRow("Shell", "启动 Shell", tb.ShellLabel)
					metaRow("CWD", "工作目录", tb.Cwd)
					metaRow("Command", "启动命令", tb.Command)
					if tb.PID > 0 {
						metaRow("PID", "进程 PID", fmt.Sprint(tb.PID))
					}
				})

				ui.Row().Style(mygostyle.Width(mygostyle.Fill), mygostyle.Gap(8), mygostyle.Align(mygostyle.Center), mygostyle.Wrap(true)).Children(func() {
					lobeBtn(s.pal, "cli-ext-reopen-"+tb.BlockID, s.trPairSig("Re-open Terminal Window", "重新打开外部终端"), btnOpts{
						Variant:    action.Primary,
						Size:       ltheme.Small,
						Icon:       kubai.ExternalLink(),
						DisabledFn: func() bool { return !rx.connected.Get() },
					}).OnClick(func() {
						s.relaunchCLITab(tb.BlockID, "")
					})
					lobeBtn(s.pal, "cli-ext-settings-"+tb.BlockID, s.trPairSig("Terminal & Shell Settings", "更改托管终端 / Shell"), btnOpts{
						Variant: action.Default,
						Size:    ltheme.Small,
						Icon:    kubai.SlidersHorizontal(),
					}).OnClick(func() {
						s.openSettings(9, "")
					})
				})
			})
		})
	})
}

func (s *desktop) cliTernPortalViewport(tb app.TernTab) {
	rx := s.rxInit()
	wrx := s.wbRx()
	ui.Dynamic(func() {
		overlayOpen := s.anyOverlayOverWebViewReactive()
		dark := s.pal().Dark
		if !overlayOpen {
			themeMode := "light"
			if dark {
				themeMode = "dark"
			}
			targetURL := tb.PortalURL
			if targetURL != "" {
				targetURL += "&theme=" + themeMode
			}
			if wv := s.syncTernWebView(targetURL); wv != nil {
				ui.WebView(wv).Key("tern-agent-webview").Style(
					mygostyle.Grow(1),
					mygostyle.Width(mygostyle.Fill),
					mygostyle.MinHeight(0),
				)
				return
			}
		}
		// Native preview fallback (used in headless unit tests, before portal URL resolves, or while native menu is open)
		ui.ScrollView().Key("tern-headless-preview").Style(
			mygostyle.Grow(1),
			mygostyle.Width(mygostyle.Fill),
			mygostyle.MinHeight(0),
			mygostyle.Background(mygostyle.Hex("#0F111A")),
			mygostyle.Padding(14, 16),
		).Children(func() {
			ui.Text(func() string {
				_ = rx.workbenchRev.Get()
				_ = wrx.cliRev.Get()
				preview := s.workbench.activeCaptText
				if strings.TrimSpace(preview) == "" {
					preview = fmt.Sprintf("[%s] %s (%s)\nWaiting for live Tern frame…", strings.ToUpper(tb.AgentKind), tb.Title, tb.BlockID)
				}
				return preview
			}).Style(
				mygostyle.FontSize(12.5),
				mygostyle.LineHeight(1.48),
				mygostyle.TextColor(mygostyle.Hex("#E4E7F2")),
				mygostyle.Font(func() string { return s.pal().CodeFont }),
			).Selectable()
		})
	})
}

func cliAgentOrder(agentKind string) int {
	switch agentKind {
	case "claude":
		return 0
	case "codex":
		return 1
	case "agy", "antigravity":
		return 2
	case "pi":
		return 3
	case "dim":
		return 4
	default:
		return 5
	}
}

type cliAgentLaunchSpec struct {
	key  string
	name string
	desc string
}

func cliAgentLaunchSpecs(zh bool) []cliAgentLaunchSpec {
	if zh {
		return []cliAgentLaunchSpec{
			{"claude", "Claude Code", "主力架构设计与深度代码实现"},
			{"codex", "OpenAI Codex", "沙盒执行验证与自动化测试"},
			{"agy", "Antigravity (AGY)", "多模态协作与全局任务规划"},
			{"pi", "Pi", "多模型可扩展极简编码代理"},
			{"dim", "DimAgent", "Rust 常驻多路复用代理"},
			{"shell", "本地终端 (Shell)", "原生交互式命令行环境"},
		}
	}
	return []cliAgentLaunchSpec{
		{"claude", "Claude Code", "Architecture & deep implementation"},
		{"codex", "OpenAI Codex", "Sandboxed execution & testing"},
		{"agy", "Antigravity (AGY)", "Multimodal & global task planning"},
		{"pi", "Pi", "Minimal extensible multi-model agent"},
		{"dim", "DimAgent", "Resident multiplexed Rust agent"},
		{"shell", "Local Shell", "Native interactive login shell"},
	}
}

// styleCLIComposeBar applies reactive Liquid Glass / Atelier chrome to the CLI launchpad
// command bar without relying on Wave B's chat_composer helpers.
func (s *desktop) styleCLIComposeBar(card ui.Element, focused *ui.Signal[bool], rad float32) {
	card.Style(
		mygostyle.Radius(rad),
		mygostyle.BorderWidth(1),
		mygostyle.Dynamic(func() mygostyle.Attr {
			p := s.pal()
			foc := focused.Get()
			bg := p.SurfaceRaised
			bd := p.Border
			sh := mygostyle.BoxShadow{X: 0, Y: 2, Blur: 10, Spread: 0, Color: mygostyle.RGBA(9, 9, 11, 0.06)}
			if p.Dark {
				bd = p.BorderStrong.Alpha(0.85)
				sh = mygostyle.BoxShadow{X: 0, Y: 3, Blur: 14, Spread: 0, Color: mygostyle.RGBA(0, 0, 0, 0.34)}
			}
			if p.Nebula {
				bg = floatingDockGlassTint(p, foc)
				bd = floatingDockGlassBorder(p)
				sh = mygostyle.BoxShadow{X: 0, Y: 6, Blur: 22, Spread: 0, Color: floatingDockGlassShadow(p)}
			}
			if foc {
				bd = p.Accent.Alpha(0.65)
				sh = mygostyle.BoxShadow{X: 0, Y: 6, Blur: 24, Spread: 0, Color: p.Accent.Alpha(0.16)}
			}
			return mygostyle.Of(
				mygostyle.Background(bg),
				mygostyle.BorderColor(bd),
				mygostyle.Shadow(sh),
				p.TransitionAttr,
			)
		}),
	)
}

// cliComposeStage renders the redesigned Terminal-First Studio Launchpad:
// a compact workspace context bar (project path + Host/Shell pills), a Spotlight/Warp-style
// single-line command & initial-prompt bar, and a spacious responsive 2×3 1-click launch grid.
func (s *desktop) cliComposeStage() {
	rx := s.rxInit()
	wrx := s.wbRx()
	s.ensureCLICapsDefaults()
	if !s.cliTerm.loaded && !s.cliTerm.loading && s.connected {
		ui.Current().Post(func() { s.loadCLITerminalConfig(false) })
	}
	if s.workbench.cliAgent == "" {
		s.workbench.cliAgent = "claude"
	}

	ui.Watch(wrx.cliProjMenuOpen.Get, func(cur, _ bool) { s.workbench.cliProjMenuOpen = cur })
	ui.Watch(wrx.cliAgentMenuOpen.Get, func(cur, _ bool) { s.workbench.cliAgentMenuOpen = cur })
	ui.Watch(wrx.cliHostMenuOpen.Get, func(cur, _ bool) { s.workbench.cliHostMenuOpen = cur })
	ui.Watch(wrx.cliShellMenuOpen.Get, func(cur, _ bool) { s.workbench.cliShellMenuOpen = cur })

	ui.Show(func() bool { return len(rx.projects.Get()) == 0 }, func() {
		s.empty(
			s.trSig("Open a local project"),
			s.trSig("Choose a local folder or Git repository to start working."),
			s.trSig("Open project"),
			s.pickProject,
		)
	}, func() {
		// Clean 3-band deterministic stagger entrance (pure Translate via ui.LivePose, strictly 0-FPS settling).
		stagAnim := s.workbench.cliComposeAnim.newAnim(
			func() string { return fmt.Sprintf("compose:%d", wrx.cliComposeGen.Get()) },
			cliComposeStagDur,
			s.reduceMotion,
			s.themeWaveActive,
		)

		// Target agent switch micro-glide inside the command bar pill.
		curAgentFn := func() string {
			_ = wrx.cliRev.Get()
			ag := wrx.cliAgent.Get()
			if s.workbench.cliAgent != "" && s.workbench.cliAgent != ag {
				ag = s.workbench.cliAgent
			}
			if ag == "" {
				return "claude"
			}
			return ag
		}
		agHandle := s.localRevealAnim(
			"cli-agent-pop",
			func() string { return "ag:" + curAgentFn() },
			func() int { return cliAgentOrder(curAgentFn()) },
			cliAgentPopDur,
			s.reduceMotion,
		)
		ui.Effect(func() {
			_ = agHandle.Progress.Get()
			s.workbench.cliAgentAnim.active = !agHandle.Progress.Settled()
		})

		scroll := ui.ScrollView().Key("cli-compose-scroll").Style(
			mygostyle.Grow(1),
			mygostyle.Width(mygostyle.Fill),
			mygostyle.MinHeight(0),
		)
		scrollSize := scroll.Size()

		scroll.Children(func() {
			ui.Column().Style(
				mygostyle.Width(mygostyle.Fill),
				mygostyle.MinHeight(func() float32 { return max(scrollSize.Get().Height, 460) }),
				mygostyle.Align(mygostyle.Center),
				mygostyle.Justify(mygostyle.Center),
				mygostyle.Padding(24, 28, 68, 28),
			).Children(func() {
				content := ui.Column().Key("cli-compose-studio").Style(
					mygostyle.MaxWidth(760),
					mygostyle.Width(mygostyle.Fill),
					mygostyle.Gap(18),
				)
				contentSize := content.Size()
				content.Children(func() {
					// ── Band 1: Optional Back Chip + Consolidated Workspace Context Header ──
					headCol := ui.Column().Style(
						mygostyle.Width(mygostyle.Fill),
						mygostyle.Gap(10),
						ui.LivePose(func() mygostyle.Transform {
							b := staggerBandProgress(stagAnim.Get(), 0.00, 0.54)
							if b >= 0.999 {
								return mygostyle.Transform{}
							}
							return mygostyle.Transform{Y: (1 - b) * 8}
						}),
					)
					headCol.Children(func() {
						ui.Show(func() bool {
							_ = rx.workbenchRev.Get()
							_ = wrx.cliRev.Get()
							return len(s.workbench.ternStatus.Tabs) > 0
						}, func() {
							backLblFn := func() string {
								_ = rx.workbenchRev.Get()
								_ = rx.cliTermRev.Get()
								_ = wrx.cliRev.Get()
								_ = rx.language.Get()
								tabs := s.workbench.ternStatus.Tabs
								if len(tabs) == 0 {
									return ""
								}
								active := tabs[0]
								for _, tb := range tabs {
									if tb.BlockID == s.workbench.activeBlockID {
										active = tb
										break
									}
								}
								title := s.cliTabDisplayTitle(active)
								if s.isZH() {
									return fmt.Sprintf("返回 %s", title)
								}
								return fmt.Sprintf("Back to %s", title)
							}
							ui.Row().Style(mygostyle.Width(mygostyle.Fill), mygostyle.Align(mygostyle.Center)).Children(func() {
								backBtn := ui.ButtonBase().Key("cli-compose-back").Label(backLblFn).Style(
									mygostyle.Height(26),
									mygostyle.Padding(0, 9),
									mygostyle.Gap(5),
									mygostyle.Radius(radiusControl),
									mygostyle.Align(mygostyle.Center),
									mygostyle.BorderWidth(1),
									mygostyle.Cursor(mygostyle.CursorPointer),
									mygostyle.Dynamic(func() mygostyle.Attr {
										p := s.pal()
										base := mygostyle.Of(
											mygostyle.Background(p.Surface),
											mygostyle.BorderColor(p.BorderSubtle),
											mygostyle.Hover(mygostyle.Of(
												mygostyle.Background(p.SurfaceHover),
												mygostyle.BorderColor(p.Border),
											)),
										)
										if s.reduceMotion() {
											return base
										}
										return mygostyle.Of(base, p.TransitionAttr)
									}),
								)
								backBtn.Children(func() {
									ui.Icon(kubai.ArrowLeft()).Style(
										mygostyle.FontSize(12),
										mygostyle.NoShrink(true),
										mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.TextMuted })),
									)
									ui.Text(backLblFn).Style(
										mygostyle.FontSize(11.5),
										mygostyle.FontWeight(540),
										mygostyle.SingleLine(true),
										mygostyle.Ellipsis("…"),
										mygostyle.MaxWidth(260),
										mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.TextMuted })),
									)
									// Inline Esc keycap badge
									ui.Row().Style(
										mygostyle.Height(16),
										mygostyle.Padding(0, 4.5),
										mygostyle.Radius(4),
										mygostyle.Align(mygostyle.Center),
										mygostyle.Justify(mygostyle.Center),
										mygostyle.BorderWidth(1),
										mygostyle.BorderColor(s.palColor(func(p palette) mygostyle.Color { return p.BorderSubtle })),
									).Children(func() {
										ui.Text("Esc").Style(
											mygostyle.FontSize(9.5),
											mygostyle.FontWeight(560),
											mygostyle.SingleLine(true),
											mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.TextSubtle })),
										)
									})
								}).OnClick(func() {
									s.workbench.composingCLI = false
									wrx.composingCLI.Set(false)
									s.bumpCLI()
								})
							})
						})

						ui.Row().Style(
							mygostyle.Width(mygostyle.Fill),
							mygostyle.Gap(12),
							mygostyle.Align(mygostyle.Center),
							mygostyle.Wrap(true),
						).Children(func() {
							// Left: Project badge + crisp workspace title + inline project path switcher
							ui.Row().Style(mygostyle.Gap(11), mygostyle.Align(mygostyle.Center), mygostyle.MinWidth(0), mygostyle.Grow(1)).Children(func() {
								ui.Dynamic(func() {
									_ = rx.project.Get()
									_ = rx.projects.Get()
									_ = rx.filterProject.Get()
									projID := s.activeBoardProjectID()
									proj := s.projectForReactive(projID)
									if proj.Name != "" {
										projectBadge(proj, func() bool { return s.pal().Dark }, 32)
									} else {
										kephalBrandMarkReactive(s.pal, 32)
									}
									ui.Column().Style(mygostyle.Gap(2), mygostyle.MinWidth(0), mygostyle.Grow(1), mygostyle.Align(mygostyle.Start)).Children(func() {
										ui.Text(func() string {
											_ = rx.language.Get()
											if s.isZH() {
												if proj.Name != "" {
													return fmt.Sprintf("在 %s 启动终端", proj.Name)
												}
												return "新建终端"
											}
											if proj.Name != "" {
												return fmt.Sprintf("New Terminal in %s", proj.Name)
											}
											return "New Terminal"
										}).Style(
											mygostyle.FontSize(18.5),
											mygostyle.FontWeight(650),
											mygostyle.SingleLine(true),
											mygostyle.Ellipsis("…"),
											mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.Text })),
										)

										pathLblFn := func() string {
											_ = rx.language.Get()
											if pl := compactPathTail(proj.Path); pl != "" {
												return pl
											}
											return s.tr("Switch project")
										}
										swHov := ui.NewSignal(false)
										swBtn := ui.ButtonBase().Key("cli-proj-switch").Label(s.trSig("Switch project")).Style(
											mygostyle.Height(20),
											mygostyle.Gap(4),
											mygostyle.Radius(5),
											mygostyle.Align(mygostyle.Center),
											mygostyle.Justify(mygostyle.Start),
											mygostyle.Cursor(mygostyle.CursorPointer),
											mygostyle.Dynamic(func() mygostyle.Attr {
												p := s.pal()
												var a mygostyle.Attr
												if swHov.Get() || wrx.cliProjMenuOpen.Get() {
													a = mygostyle.Of(mygostyle.Background(p.SurfaceHover), mygostyle.Padding(0, 6))
												} else {
													a = mygostyle.Of(mygostyle.Background(mygostyle.Transparent), mygostyle.Padding(0, 5, 0, 0))
												}
												if s.reduceMotion() {
													return a
												}
												return mygostyle.Of(a, p.TransitionAttr)
											}),
										)
										swBtn.OnHover(func(in bool) { swHov.Set(in) })
										swBtn.Children(func() {
											ui.Icon(kubai.Folder()).Style(
												mygostyle.FontSize(11),
												mygostyle.NoShrink(true),
												mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.TextSubtle })),
											)
											ui.Text(pathLblFn).Style(
												mygostyle.FontSize(11.5),
												mygostyle.SingleLine(true),
												mygostyle.Ellipsis("…"),
												mygostyle.MaxWidth(280),
												mygostyle.Dynamic(func() mygostyle.Attr {
													p := s.pal()
													return mygostyle.Of(mygostyle.Font(p.CodeFont), mygostyle.TextColor(p.TextMuted))
												}),
											)
											ui.Icon(kubai.ChevronDown()).Style(
												mygostyle.FontSize(11),
												mygostyle.NoShrink(true),
												mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.TextSubtle })),
											)
										})
										liquidPopover("cli-proj-switch-pop", swBtn, wrx.cliProjMenuOpen, overlay.Bottom, s.pal, s.themeWaveActive, func() {
											ui.Column().Style(mygostyle.Width(312), mygostyle.Gap(3)).Children(func() {
												ui.Row().Style(mygostyle.Width(mygostyle.Fill), mygostyle.Padding(2, 6, 4, 8), mygostyle.Align(mygostyle.Center)).Children(func() {
													ui.Text(s.trSig("Projects")).Style(
														mygostyle.FontSize(11.5),
														mygostyle.FontWeight(600),
														mygostyle.Grow(1),
														mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.TextSubtle })),
													)
													addRow := ui.ButtonBase().Key("cli-proj-pop-add").Label(s.trSig("Add project")).Style(
														mygostyle.Height(22),
														mygostyle.Padding(0, 7),
														mygostyle.Gap(4),
														mygostyle.Radius(6),
														mygostyle.Align(mygostyle.Center),
														mygostyle.Cursor(mygostyle.CursorPointer),
														mygostyle.Dynamic(func() mygostyle.Attr {
															p := s.pal()
															return mygostyle.Of(mygostyle.Hover(mygostyle.Background(p.SurfaceHover)), p.TransitionAttr)
														}),
													)
													addRow.Children(func() {
														ui.Icon(kubai.FolderPlus()).Style(
															mygostyle.FontSize(12),
															mygostyle.NoShrink(true),
															mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.Accent })),
														)
														ui.Text(s.trSig("Add project")).Style(
															mygostyle.FontSize(11.5),
															mygostyle.FontWeight(550),
															mygostyle.SingleLine(true),
															mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.Accent })),
														)
													}).OnClick(func() {
														s.workbench.cliProjMenuOpen = false
														wrx.cliProjMenuOpen.Set(false)
														s.pickProject()
													})
												})
												ui.ScrollView().Key("cli-proj-pop-scroll").Style(
													mygostyle.MaxHeight(240),
													mygostyle.Width(mygostyle.Fill),
													mygostyle.Padding(0, scrollbarCompactGutter, 0, 0),
												).ScrollbarInsets(mygostyle.Pad(2, 0, 2, 0)).Children(func() {
													ui.Column().Style(mygostyle.Width(mygostyle.Fill), mygostyle.Gap(2)).Children(func() {
														ui.Dynamic(func() {
															_ = rx.projects.Get()
															curID := s.activeBoardProjectID()
															for _, pr := range s.sortedVisibleProjects() {
																item := pr
																sel := item.ID == curID
																rHov := ui.NewSignal(false)
																row := ui.ButtonBase().Key("cli-proj-opt-"+item.ID).Label(item.Name).Style(
																	mygostyle.Width(mygostyle.Fill),
																	mygostyle.Padding(7, 8),
																	mygostyle.Gap(9),
																	mygostyle.Radius(8),
																	mygostyle.Align(mygostyle.Center),
																	mygostyle.Justify(mygostyle.Start),
																	mygostyle.Cursor(mygostyle.CursorPointer),
																	mygostyle.Dynamic(func() mygostyle.Attr {
																		p := s.pal()
																		bg := mygostyle.Transparent
																		if sel {
																			bg = p.SidebarRowSelected
																		} else if rHov.Get() {
																			bg = p.SurfaceHover
																		}
																		return mygostyle.Of(mygostyle.Background(bg), p.TransitionAttr)
																	}),
																)
																row.OnHover(func(in bool) { rHov.Set(in) })
																row.Children(func() {
																	projectBadge(item, func() bool { return s.pal().Dark }, 18)
																	ui.Column().Style(mygostyle.Grow(1), mygostyle.MinWidth(0), mygostyle.Gap(1)).Children(func() {
																		ui.Text(item.Name).Style(
																			mygostyle.FontSize(12.5),
																			mygostyle.FontWeight(500),
																			mygostyle.SingleLine(true),
																			mygostyle.Ellipsis("…"),
																			mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.Text })),
																		)
																		if item.Path != "" {
																			ui.Text(item.Path).Style(
																				mygostyle.FontSize(10.5),
																				mygostyle.SingleLine(true),
																				mygostyle.Ellipsis("…"),
																				mygostyle.Dynamic(func() mygostyle.Attr {
																					p := s.pal()
																					return mygostyle.Of(mygostyle.Font(p.CodeFont), mygostyle.TextColor(p.TextSubtle))
																				}),
																			)
																		}
																	})
																	if sel {
																		ui.Icon(kubai.Check()).Style(
																			mygostyle.FontSize(13.5),
																			mygostyle.NoShrink(true),
																			mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.Accent })),
																		)
																	}
																}).OnClick(func() {
																	s.selectWorkbenchProject(item.ID)
																	s.workbench.cliProjMenuOpen = false
																	wrx.cliProjMenuOpen.Set(false)
																})
															}
														})
													})
												})
											})
										})
									})
								})
							})

							// Right: Low-chrome Host · Shell · Customize environment bar
							ui.Row().Key("cli-host-shell-strip").Style(
								mygostyle.Gap(6),
								mygostyle.Align(mygostyle.Center),
								mygostyle.NoShrink(true),
								mygostyle.Wrap(true),
							).Children(func() {
								s.cliLaunchpadHostShellPills()
							})
						})
					})

					// ── Band 2: Compact Single-Line Spotlight / Warp Command & Initial-Prompt Bar ──
					barRad := float32(12)
					barFocused := ui.NewSignal(false)
					cmdBar := ui.Row().Key("cli-compose-card").Style(
						mygostyle.Width(mygostyle.Fill),
						mygostyle.Height(48),
						mygostyle.Padding(0, 7, 0, 8),
						mygostyle.Gap(8),
						mygostyle.Align(mygostyle.Center),
						ui.LivePose(func() mygostyle.Transform {
							b := staggerBandProgress(stagAnim.Get(), 0.16, 0.78)
							if b >= 0.999 {
								return mygostyle.Transform{}
							}
							return mygostyle.Transform{Y: (1 - b) * 10}
						}),
					)
					s.styleCLIComposeBar(cmdBar, barFocused, barRad)
					cmdBar.Children(func() {
						// Compact Agent Target selector pill
						agentBtnLblFn := func() string {
							_ = rx.language.Get()
							zh := s.isZH()
							name := cliAgentDisplayName(curAgentFn(), zh)
							if zh {
								return "目标 Agent：" + name
							}
							return "Target Agent: " + name
						}
						agHov := ui.NewSignal(false)
						agentBtn := ui.ButtonBase().Key("cli-agent-target-btn").Label(agentBtnLblFn).Style(
							mygostyle.Height(32),
							mygostyle.Padding(0, 9),
							mygostyle.Gap(6),
							mygostyle.Radius(8),
							mygostyle.Align(mygostyle.Center),
							mygostyle.NoShrink(true),
							mygostyle.BorderWidth(1),
							mygostyle.Cursor(mygostyle.CursorPointer),
							mygostyle.Dynamic(func() mygostyle.Attr {
								p := s.pal()
								bg, bd := p.SurfaceRaised, p.BorderSubtle
								if agHov.Get() || wrx.cliAgentMenuOpen.Get() {
									bg, bd = p.SurfaceHover, p.BorderStrong
								}
								if s.reduceMotion() {
									return mygostyle.Of(mygostyle.Background(bg), mygostyle.BorderColor(bd))
								}
								return mygostyle.Of(mygostyle.Background(bg), mygostyle.BorderColor(bd), p.TransitionAttr)
							}),
						)
						agentBtn.OnHover(func(in bool) { agHov.Set(in) })
						agentBtn.Children(func() {
							inner := ui.Row().Style(
								mygostyle.Gap(6),
								mygostyle.Align(mygostyle.Center),
								ui.LivePose(func() mygostyle.Transform {
									p := agHandle.Progress.Get()
									if p >= 0.999 {
										return mygostyle.Transform{}
									}
									return mygostyle.Transform{X: (1 - p) * 5 * agHandle.Dir.Get()}
								}),
							)
							inner.Children(func() {
								ui.Dynamic(func() {
									ag := curAgentFn()
									if ag != "shell" {
										runtimeLogo(cliLogoID(ag), 14.5)
									} else {
										ui.Icon(kubai.Terminal()).Style(
											mygostyle.FontSize(14),
											mygostyle.NoShrink(true),
											mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.Accent })),
										)
									}
								})
								ui.Text(func() string {
									_ = rx.language.Get()
									return cliAgentShortName(curAgentFn(), s.isZH())
								}).Key("cli-agent-target-name").Style(
									mygostyle.FontSize(12),
									mygostyle.FontWeight(600),
									mygostyle.SingleLine(true),
									mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.Text })),
								)
							})
							ui.Icon(kubai.ChevronDown()).Style(
								mygostyle.FontSize(11.5),
								mygostyle.NoShrink(true),
								mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.TextSubtle })),
							)
						})
						liquidPopover("cli-agent-target-pop", agentBtn, wrx.cliAgentMenuOpen, overlay.Bottom, s.pal, s.themeWaveActive, func() {
							ui.Column().Style(mygostyle.Width(268), mygostyle.Gap(2)).Children(func() {
								ui.Text(s.trPairSig("Target CLI Agent", "选择命令行目标")).Style(
									mygostyle.FontSize(11),
									mygostyle.FontWeight(600),
									mygostyle.Padding(2, 8, 4, 8),
									mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.TextSubtle })),
								)
								ui.Dynamic(func() {
									_ = rx.language.Get()
									curAg := curAgentFn()
									for _, sp := range cliAgentLaunchSpecs(s.isZH()) {
										spec := sp
										sel := curAg == spec.key
										rHov := ui.NewSignal(false)
										row := ui.ButtonBase().Key("cli-target-opt-"+spec.key).Label(spec.name).Style(
											mygostyle.Width(mygostyle.Fill),
											mygostyle.Padding(7, 8),
											mygostyle.Gap(9),
											mygostyle.Radius(8),
											mygostyle.Align(mygostyle.Center),
											mygostyle.Justify(mygostyle.Start),
											mygostyle.Cursor(mygostyle.CursorPointer),
											mygostyle.Dynamic(func() mygostyle.Attr {
												p := s.pal()
												bg := mygostyle.Transparent
												if sel {
													bg = p.SidebarRowSelected
												} else if rHov.Get() {
													bg = p.SurfaceHover
												}
												if s.reduceMotion() {
													return mygostyle.Background(bg)
												}
												return mygostyle.Of(mygostyle.Background(bg), p.TransitionAttr)
											}),
										)
										row.OnHover(func(in bool) { rHov.Set(in) })
										row.Children(func() {
											if spec.key != "shell" {
												runtimeLogo(cliLogoID(spec.key), 15)
											} else {
												ui.Icon(kubai.Terminal()).Style(
													mygostyle.FontSize(14.5),
													mygostyle.NoShrink(true),
													mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.TextMuted })),
												)
											}
											ui.Column().Style(mygostyle.Grow(1), mygostyle.MinWidth(0), mygostyle.Gap(1)).Children(func() {
												ui.Text(spec.name).Style(
													mygostyle.FontSize(12.5),
													mygostyle.FontWeight(550),
													mygostyle.SingleLine(true),
													mygostyle.Ellipsis("…"),
													mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.Text })),
												)
												ui.Text(spec.desc).Style(
													mygostyle.FontSize(10.5),
													mygostyle.SingleLine(true),
													mygostyle.Ellipsis("…"),
													mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.TextSubtle })),
												)
											})
											if sel {
												ui.Icon(kubai.Check()).Style(
													mygostyle.FontSize(13),
													mygostyle.NoShrink(true),
													mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.Accent })),
												)
											}
										}).OnClick(func() {
											s.workbench.cliAgent = spec.key
											s.workbench.cliAgentMenuOpen = false
											s.workbench.cliPromptFocus = true
											wrx.cliAgent.Set(spec.key)
											wrx.cliAgentMenuOpen.Set(false)
											bumpU64(wrx.cliPromptFocusRev)
											s.bumpCLI()
										})
									}
								})
							})
						})

						ui.Box().Style(
							mygostyle.Width(1),
							mygostyle.Height(18),
							mygostyle.NoShrink(true),
							mygostyle.Background(s.palColor(func(p palette) mygostyle.Color { return p.BorderSubtle })),
						)
						ui.Text("›").Style(
							mygostyle.FontSize(15),
							mygostyle.FontWeight(700),
							mygostyle.NoShrink(true),
							mygostyle.Dynamic(func() mygostyle.Attr {
								p := s.pal()
								return mygostyle.Of(mygostyle.Font(p.CodeFont), mygostyle.TextColor(p.Accent))
							}),
						)

						phFn := func() string {
							_ = rx.language.Get()
							zh := s.isZH()
							targetName := cliAgentShortName(curAgentFn(), zh)
							if zh {
								return fmt.Sprintf("输入给 %s 的首条指令回车启动，或留空直接按 Enter 打开终端…", targetName)
							}
							return fmt.Sprintf("Initial prompt for %s (Enter to launch, or leave empty)…", targetName)
						}
						in := glassTextInput(s.pal, wrx.cliPromptDraft)
						in.Placeholder(phFn).OnChange(func() {
							s.workbench.cliPromptDraft = wrx.cliPromptDraft.Peek()
						}).OnSubmit(s.submitCLICompose)
						in.Key("cli-compose-prompt").Label("CLI Initial Prompt").FocusRing(false).OnFocus(func(f bool) {
							barFocused.Set(f)
						}).Style(
							mygostyle.Grow(1),
							mygostyle.MinWidth(0),
							mygostyle.FontSize(13),
							mygostyle.Dynamic(func() mygostyle.Attr {
								p := s.pal()
								return mygostyle.Of(mygostyle.PlaceholderColor(p.TextSubtle), mygostyle.TextColor(p.Text))
							}),
						)
						if s.workbench.cliPromptFocus {
							s.workbench.cliPromptFocus = false
							in.AutoFocus()
						}
						ui.Watch(wrx.cliPromptFocusRev.Get, func(cur, prev uint64) {
							if cur > prev {
								s.workbench.cliPromptFocus = false
								in.Focus()
							}
						})

						hasDraftFn := func() bool {
							return strings.TrimSpace(wrx.cliPromptDraft.Get()) != "" || strings.TrimSpace(s.workbench.cliPromptDraft) != ""
						}
						ui.Show(hasDraftFn, func() {
							clr := ui.ButtonBase().Key("cli-compose-clear").Label(s.trPairSig("Clear", "清空")).Style(
								mygostyle.Width(22),
								mygostyle.Height(22),
								mygostyle.Radius(6),
								mygostyle.Align(mygostyle.Center),
								mygostyle.Justify(mygostyle.Center),
								mygostyle.NoShrink(true),
								mygostyle.Cursor(mygostyle.CursorPointer),
								mygostyle.Dynamic(func() mygostyle.Attr {
									return mygostyle.Hover(mygostyle.Background(s.pal().SurfaceHover))
								}),
							)
							clr.Children(func() {
								ui.Icon(kubai.X()).Style(
									mygostyle.FontSize(11.5),
									mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.TextMuted })),
								)
							}).OnClick(func() {
								s.workbench.cliPromptDraft = ""
								wrx.cliPromptDraft.Set("")
								bumpU64(wrx.cliPromptFocusRev)
							})
						})

						startLblFn := func() string {
							_ = rx.language.Get()
							hasDraft := hasDraftFn()
							if s.isZH() {
								if hasDraft {
									return "发送启动 ↵"
								}
								return "打开终端 ↵"
							}
							if hasDraft {
								return "Send ↵"
							}
							return "Open ↵"
						}
						lobeBtn(s.pal, "cli-compose-launch", startLblFn, btnOpts{
							Variant:    action.Primary,
							Size:       ltheme.Small,
							Icon:       kubai.Play(),
							DisabledFn: func() bool { return !rx.connected.Get() },
						}).OnClick(s.submitCLICompose)
					})

					// ── Band 3: Spacious Responsive 2×3 1-Click Quick-Launch Grid ──
					gridWrap := ui.Column().Key("cli-agent-cards-grid").Style(
						mygostyle.Width(mygostyle.Fill),
						mygostyle.Gap(10),
						ui.LivePose(func() mygostyle.Transform {
							b := staggerBandProgress(stagAnim.Get(), 0.30, 1.00)
							if b >= 0.999 {
								return mygostyle.Transform{}
							}
							return mygostyle.Transform{Y: (1 - b) * 12}
						}),
					)
					gridWrap.Children(func() {
						ui.Row().Style(mygostyle.Width(mygostyle.Fill), mygostyle.Padding(0, 2), mygostyle.Align(mygostyle.Center)).Children(func() {
							ui.Text(s.trPairSig("Quick Launch · Click any card to open terminal", "快速启动 · 点击即开终端")).Style(
								mygostyle.FontSize(11.5),
								mygostyle.FontWeight(600),
								mygostyle.SingleLine(true),
								mygostyle.Grow(1),
								mygostyle.MinWidth(0),
								mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.TextSubtle })),
							)
							ui.Text(func() string {
								_ = rx.language.Get()
								if s.isZH() {
									if runtime.GOOS == "darwin" {
										return "⌘N 新建 · ⌘D 分屏"
									}
									return "Ctrl+N 新建 · Ctrl+Shift+D 分屏"
								}
								if runtime.GOOS == "darwin" {
									return "⌘N New · ⌘D Split"
								}
								return "Ctrl+N New · Ctrl+Shift+D Split"
							}).Style(
								mygostyle.FontSize(10.5),
								mygostyle.SingleLine(true),
								mygostyle.NoShrink(true),
								mygostyle.Dynamic(func() mygostyle.Attr {
									p := s.pal()
									return mygostyle.Of(mygostyle.Font(p.CodeFont), mygostyle.TextColor(p.TextSubtle.Alpha(0.85)))
								}),
							)
						})

						ui.Dynamic(func() {
							_ = rx.language.Get()
							_ = rx.cliTermRev.Get()
							zh := s.isZH()
							specs := cliAgentLaunchSpecs(zh)
							shellLbl := s.activeCLIShellLabel()
							cols := 3
							if w := contentSize.Get().Width; w > 0 && w < 660 {
								cols = 2
							}
							for start := 0; start < len(specs); start += cols {
								end := min(start+cols, len(specs))
								ui.Row().Key(fmt.Sprintf("cli-agent-row-%d", start)).Style(mygostyle.Width(mygostyle.Fill), mygostyle.Gap(10)).Children(func() {
									for _, sp := range specs[start:end] {
										spec := sp
										isTargetFn := func() bool { return curAgentFn() == spec.key }
										cmdHint := cliAgentCommandHint(spec.key, shellLbl)
										cardHov := ui.NewSignal(false)
										disFn := func() bool { return !rx.connected.Get() }
										hovActFn := func() bool { return cardHov.Get() && !disFn() }

										card := ui.ButtonBase().Key("cli-pick-agent-"+spec.key).Label(spec.name).Disabled(disFn).Style(
											mygostyle.Grow(1),
											mygostyle.Basis(0),
											mygostyle.MinWidth(0),
											mygostyle.Padding(13, 14),
											mygostyle.Gap(8),
											mygostyle.Radius(11),
											mygostyle.Direction(mygostyle.Vertical),
											mygostyle.Align(mygostyle.Start),
											mygostyle.BorderWidth(1),
											mygostyle.Dynamic(func() mygostyle.Attr {
												p := s.pal()
												var bg, bd mygostyle.Color
												switch {
												case hovActFn():
													bg, bd = p.SurfaceRaised, p.Accent.Alpha(0.55)
												case isTargetFn():
													bg, bd = p.SurfaceRaised.Alpha(0.88), p.Accent.Alpha(0.32)
												default:
													bg, bd = p.Surface, p.BorderSubtle
												}
												cur := mygostyle.CursorPointer
												op := float32(1)
												if disFn() {
													cur = mygostyle.CursorNotAllowed
													op = 0.55
												}
												a := mygostyle.Of(
													mygostyle.Background(bg),
													mygostyle.BorderColor(bd),
													mygostyle.Cursor(cur),
													mygostyle.Opacity(op),
												)
												if s.reduceMotion() {
													return a
												}
												return mygostyle.Of(a, p.TransitionAttr)
											}),
										)
										card.OnHover(func(in bool) { cardHov.Set(in) })
										card.Children(func() {
											ui.Row().Style(mygostyle.Width(mygostyle.Fill), mygostyle.Gap(9), mygostyle.Align(mygostyle.Center)).Children(func() {
												if spec.key != "shell" {
													ui.Dynamic(func() {
														agentTileBadge(cliLogoID(spec.key), s.pal().Dark, 28, isTargetFn() || hovActFn())
													})
												} else {
													ui.Box().Style(
														mygostyle.Width(28),
														mygostyle.Height(28),
														mygostyle.Radius(8),
														mygostyle.Align(mygostyle.Center),
														mygostyle.Justify(mygostyle.Center),
														mygostyle.NoShrink(true),
														mygostyle.BorderWidth(1),
														mygostyle.Dynamic(func() mygostyle.Attr {
															p := s.pal()
															bg := p.SurfaceRaised
															if hovActFn() || isTargetFn() {
																bg = p.AccentSurface
															}
															return mygostyle.Of(mygostyle.Background(bg), mygostyle.BorderColor(p.BorderSubtle))
														}),
													).Children(func() {
														ui.Icon(kubai.Terminal()).Style(
															mygostyle.FontSize(14),
															mygostyle.TextColor(func() mygostyle.Color {
																p := s.pal()
																if hovActFn() || isTargetFn() {
																	return p.Accent
																}
																return p.TextMuted
															}),
														)
													})
												}
												ui.Row().Style(mygostyle.Grow(1), mygostyle.MinWidth(0), mygostyle.Gap(5), mygostyle.Align(mygostyle.Center)).Children(func() {
													ui.Text(spec.name).Style(
														mygostyle.FontSize(13),
														mygostyle.FontWeight(620),
														mygostyle.SingleLine(true),
														mygostyle.Ellipsis("…"),
														mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.Text })),
													)
													ui.Show(isTargetFn, func() {
														ui.Box().Style(
															mygostyle.Width(5.5),
															mygostyle.Height(5.5),
															mygostyle.Radius(3),
															mygostyle.NoShrink(true),
															mygostyle.Background(s.palColor(func(p palette) mygostyle.Color { return p.Accent })),
														)
													})
												})
												ui.Show(hovActFn, func() {
													ui.Text(s.trPairSig("Open ↵", "打开 ↵")).Style(
														mygostyle.FontSize(10.5),
														mygostyle.FontWeight(600),
														mygostyle.SingleLine(true),
														mygostyle.NoShrink(true),
														mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.Accent })),
													)
												}, func() {
													ui.Row().Style(
														mygostyle.Height(19),
														mygostyle.Padding(0, 6),
														mygostyle.Radius(5),
														mygostyle.Align(mygostyle.Center),
														mygostyle.NoShrink(true),
														mygostyle.BorderWidth(1),
														mygostyle.Dynamic(func() mygostyle.Attr {
															p := s.pal()
															return mygostyle.Of(mygostyle.Background(p.SurfaceRaised), mygostyle.BorderColor(p.BorderSubtle))
														}),
													).Children(func() {
														ui.Text(cmdHint).Style(
															mygostyle.FontSize(10),
															mygostyle.SingleLine(true),
															mygostyle.Dynamic(func() mygostyle.Attr {
																p := s.pal()
																return mygostyle.Of(mygostyle.Font(p.CodeFont), mygostyle.TextColor(p.TextSubtle))
															}),
														)
													})
												})
											})
											ui.Text(spec.desc).Style(
												mygostyle.FontSize(11.5),
												mygostyle.LineHeight(1.4),
												mygostyle.SingleLine(true),
												mygostyle.Ellipsis("…"),
												mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.TextMuted })),
											)
										}).OnClick(func() {
											s.workbench.cliAgent = spec.key
											wrx.cliAgent.Set(spec.key)
											s.submitCLICompose()
										})
									}
								})
							}
						})
					})
				})
			})
		})
	})
}

func (s *desktop) cliLaunchpadHostShellPills() {
	rx := s.rxInit()
	wrx := s.wbRx()

	// Pill 1: Managed Terminal Host Picker (compact low-chrome)
	hostLblFn := func() string {
		_ = rx.cliTermRev.Get()
		_ = rx.language.Get()
		return s.activeCLIHostLabel()
	}
	hostAriaFn := func() string {
		_ = rx.language.Get()
		if s.isZH() {
			return "托管终端: " + hostLblFn()
		}
		return "Managed terminal: " + hostLblFn()
	}
	hostHov := ui.NewSignal(false)
	hostBtn := ui.ButtonBase().Key("cli-host-picker-btn").Label(hostAriaFn).Style(
		mygostyle.Height(26),
		mygostyle.Padding(0, 8),
		mygostyle.Gap(5),
		mygostyle.Radius(radiusControl),
		mygostyle.Align(mygostyle.Center),
		mygostyle.BorderWidth(1),
		mygostyle.Cursor(mygostyle.CursorPointer),
		mygostyle.Dynamic(func() mygostyle.Attr {
			p := s.pal()
			bg, bd := p.Surface, p.BorderSubtle
			if hostHov.Get() || wrx.cliHostMenuOpen.Get() {
				bg, bd = p.SurfaceHover, p.BorderStrong
			}
			if s.reduceMotion() {
				return mygostyle.Of(mygostyle.Background(bg), mygostyle.BorderColor(bd))
			}
			return mygostyle.Of(mygostyle.Background(bg), mygostyle.BorderColor(bd), p.TransitionAttr)
		}),
	)
	hostBtn.OnHover(func(in bool) { hostHov.Set(in) })
	hostBtn.Children(func() {
		ui.Icon(kubai.AppWindow()).Style(
			mygostyle.FontSize(11.5),
			mygostyle.NoShrink(true),
			mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.IconMuted })),
		)
		ui.Text(hostLblFn).Key("cli-host-pill-val").Style(
			mygostyle.FontSize(11.5),
			mygostyle.FontWeight(550),
			mygostyle.SingleLine(true),
			mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.TextMuted })),
		)
		ui.Icon(kubai.ChevronDown()).Style(
			mygostyle.FontSize(11),
			mygostyle.NoShrink(true),
			mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.TextSubtle })),
		)
	})
	liquidPopover("cli-host-picker-pop", hostBtn, wrx.cliHostMenuOpen, overlay.Bottom, s.pal, s.themeWaveActive, func() {
		ui.Column().Style(mygostyle.Width(292), mygostyle.Gap(3)).Children(func() {
			ui.Text(s.trPairSig("Select managed terminal program", "选择托管启动终端程序")).Style(
				mygostyle.FontSize(11.5),
				mygostyle.FontWeight(600),
				mygostyle.Padding(2, 8, 4, 8),
				mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.TextSubtle })),
			)
			ui.ScrollView().Key("cli-host-pop-scroll").Style(
				mygostyle.MaxHeight(250),
				mygostyle.Width(mygostyle.Fill),
				mygostyle.Padding(0, scrollbarCompactGutter, 0, 0),
			).ScrollbarInsets(mygostyle.Pad(2, 0, 2, 0)).Children(func() {
				ui.Column().Style(mygostyle.Width(mygostyle.Fill), mygostyle.Gap(2)).Children(func() {
					ui.Dynamic(func() {
						_ = rx.cliTermRev.Get()
						_ = rx.language.Get()
						zh := s.isZH()
						cfg := domain.NormalizeCLITerminalConfig(s.cliTerm.draft)
						for _, hOpt := range s.cliTerm.caps.Hosts {
							h := hOpt
							sel := cfg.Host == h.ID
							unavailable := !cliHostSelectable(h)
							dimmed := unavailable && !sel
							name := h.Name
							if zh && h.NameZH != "" {
								name = h.NameZH
							}
							rHov := ui.NewSignal(false)
							row := ui.ButtonBase().Key("cli-pop-host-"+h.ID).Label(name).Disabled(dimmed).Style(
								mygostyle.Width(mygostyle.Fill),
								mygostyle.Padding(7, 8),
								mygostyle.Gap(8),
								mygostyle.Radius(8),
								mygostyle.Align(mygostyle.Center),
								mygostyle.Justify(mygostyle.Start),
								mygostyle.Dynamic(func() mygostyle.Attr {
									p := s.pal()
									bg := mygostyle.Transparent
									if sel {
										bg = p.SidebarRowSelected
									} else if !dimmed && rHov.Get() {
										bg = p.SurfaceHover
									}
									if dimmed {
										return mygostyle.Of(mygostyle.Background(bg), mygostyle.Opacity(0.56), mygostyle.Cursor(mygostyle.CursorNotAllowed))
									}
									return mygostyle.Of(mygostyle.Background(bg), mygostyle.Cursor(mygostyle.CursorPointer))
								}),
							)
							row.OnHover(func(in bool) { rHov.Set(in) })
							row.Children(func() {
								ui.Box().Style(
									mygostyle.Width(6),
									mygostyle.Height(6),
									mygostyle.Radius(3),
									mygostyle.NoShrink(true),
									mygostyle.Background(func() mygostyle.Color {
										p := s.pal()
										if h.ID == domain.CLITermHostBuiltin {
											return p.Accent
										}
										if dimmed {
											return p.TextSubtle
										}
										return p.Success
									}),
								)
								ui.Column().Style(mygostyle.Grow(1), mygostyle.MinWidth(0), mygostyle.Gap(1)).Children(func() {
									ui.Text(name).Style(
										mygostyle.FontSize(12),
										mygostyle.FontWeight(520),
										mygostyle.SingleLine(true),
										mygostyle.Ellipsis("…"),
										mygostyle.TextColor(func() mygostyle.Color {
											p := s.pal()
											if dimmed {
												return p.TextSubtle
											}
											return p.Text
										}),
									)
									if h.Path != "" && h.Path != "embedded" {
										ui.Text(h.Path).Style(
											mygostyle.FontSize(10),
											mygostyle.SingleLine(true),
											mygostyle.Ellipsis("…"),
											mygostyle.Dynamic(func() mygostyle.Attr {
												p := s.pal()
												return mygostyle.Of(mygostyle.Font(p.CodeFont), mygostyle.TextColor(p.TextSubtle))
											}),
										)
									}
								})
								if sel {
									ui.Icon(kubai.Check()).Style(
										mygostyle.FontSize(13),
										mygostyle.NoShrink(true),
										mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.Accent })),
									)
								} else if unavailable {
									ui.Text(s.trPairSig("Not found", "未安装")).Style(
										mygostyle.FontSize(10),
										mygostyle.SingleLine(true),
										mygostyle.NoShrink(true),
										mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.TextSubtle })),
									)
								}
							}).OnClick(func() {
								if unavailable {
									return
								}
								s.workbench.cliHostMenuOpen = false
								wrx.cliHostMenuOpen.Set(false)
								if h.ID == domain.CLITermHostCustom {
									next := s.cliTerm.draft
									next.Host = domain.CLITermHostCustom
									s.cliTerm.draft = domain.NormalizeCLITerminalConfig(next)
									s.bumpCLITerm()
									s.openSettings(9, "")
									return
								}
								next := s.cliTerm.draft
								next.Host = h.ID
								s.saveCLITerminalConfig(next)
							})
						}
					})
				})
			})
		})
	})

	// Pill 2: Shell Picker (compact low-chrome)
	shellLblFn := func() string {
		_ = rx.cliTermRev.Get()
		_ = rx.language.Get()
		return s.activeCLIShellLabel()
	}
	shellAriaFn := func() string {
		_ = rx.language.Get()
		if s.isZH() {
			return "启动 Shell: " + shellLblFn()
		}
		return "Launch shell: " + shellLblFn()
	}
	shellHov := ui.NewSignal(false)
	shellBtn := ui.ButtonBase().Key("cli-shell-picker-btn").Label(shellAriaFn).Style(
		mygostyle.Height(26),
		mygostyle.Padding(0, 8),
		mygostyle.Gap(5),
		mygostyle.Radius(radiusControl),
		mygostyle.Align(mygostyle.Center),
		mygostyle.BorderWidth(1),
		mygostyle.Cursor(mygostyle.CursorPointer),
		mygostyle.Dynamic(func() mygostyle.Attr {
			p := s.pal()
			bg, bd := p.Surface, p.BorderSubtle
			if shellHov.Get() || wrx.cliShellMenuOpen.Get() {
				bg, bd = p.SurfaceHover, p.BorderStrong
			}
			if s.reduceMotion() {
				return mygostyle.Of(mygostyle.Background(bg), mygostyle.BorderColor(bd))
			}
			return mygostyle.Of(mygostyle.Background(bg), mygostyle.BorderColor(bd), p.TransitionAttr)
		}),
	)
	shellBtn.OnHover(func(in bool) { shellHov.Set(in) })
	shellBtn.Children(func() {
		ui.Icon(kubai.Terminal()).Style(
			mygostyle.FontSize(11.5),
			mygostyle.NoShrink(true),
			mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.IconMuted })),
		)
		ui.Text(shellLblFn).Key("cli-shell-pill-val").Style(
			mygostyle.FontSize(11),
			mygostyle.FontWeight(550),
			mygostyle.SingleLine(true),
			mygostyle.Dynamic(func() mygostyle.Attr {
				p := s.pal()
				return mygostyle.Of(mygostyle.Font(p.CodeFont), mygostyle.TextColor(p.TextMuted))
			}),
		)
		ui.Icon(kubai.ChevronDown()).Style(
			mygostyle.FontSize(11),
			mygostyle.NoShrink(true),
			mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.TextSubtle })),
		)
	})
	liquidPopover("cli-shell-picker-pop", shellBtn, wrx.cliShellMenuOpen, overlay.Bottom, s.pal, s.themeWaveActive, func() {
		ui.Column().Style(mygostyle.Width(272), mygostyle.Gap(3)).Children(func() {
			ui.Text(s.trPairSig("Select launch shell", "选择终端启动 Shell")).Style(
				mygostyle.FontSize(11.5),
				mygostyle.FontWeight(600),
				mygostyle.Padding(2, 8, 4, 8),
				mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.TextSubtle })),
			)
			ui.ScrollView().Key("cli-shell-pop-scroll").Style(
				mygostyle.MaxHeight(250),
				mygostyle.Width(mygostyle.Fill),
				mygostyle.Padding(0, scrollbarCompactGutter, 0, 0),
			).ScrollbarInsets(mygostyle.Pad(2, 0, 2, 0)).Children(func() {
				ui.Column().Style(mygostyle.Width(mygostyle.Fill), mygostyle.Gap(2)).Children(func() {
					ui.Dynamic(func() {
						_ = rx.cliTermRev.Get()
						_ = rx.language.Get()
						zh := s.isZH()
						cfg := domain.NormalizeCLITerminalConfig(s.cliTerm.draft)
						for _, shOpt := range s.cliTerm.caps.Shells {
							sh := shOpt
							sel := cfg.Shell == sh.ID
							unavailable := !cliShellSelectable(sh)
							dimmed := unavailable && !sel
							name := sh.Name
							if zh && sh.NameZH != "" {
								name = sh.NameZH
							}
							rHov := ui.NewSignal(false)
							row := ui.ButtonBase().Key("cli-pop-shell-"+sh.ID).Label(name).Disabled(dimmed).Style(
								mygostyle.Width(mygostyle.Fill),
								mygostyle.Padding(7, 8),
								mygostyle.Gap(8),
								mygostyle.Radius(8),
								mygostyle.Align(mygostyle.Center),
								mygostyle.Justify(mygostyle.Start),
								mygostyle.Dynamic(func() mygostyle.Attr {
									p := s.pal()
									bg := mygostyle.Transparent
									if sel {
										bg = p.SidebarRowSelected
									} else if !dimmed && rHov.Get() {
										bg = p.SurfaceHover
									}
									if dimmed {
										return mygostyle.Of(mygostyle.Background(bg), mygostyle.Opacity(0.56), mygostyle.Cursor(mygostyle.CursorNotAllowed))
									}
									return mygostyle.Of(mygostyle.Background(bg), mygostyle.Cursor(mygostyle.CursorPointer))
								}),
							)
							row.OnHover(func(in bool) { rHov.Set(in) })
							row.Children(func() {
								ui.Box().Style(
									mygostyle.Width(6),
									mygostyle.Height(6),
									mygostyle.Radius(3),
									mygostyle.NoShrink(true),
									mygostyle.Background(func() mygostyle.Color {
										p := s.pal()
										if dimmed {
											return p.TextSubtle
										}
										if sel {
											return p.Accent
										}
										return p.Success
									}),
								)
								ui.Column().Style(mygostyle.Grow(1), mygostyle.MinWidth(0), mygostyle.Gap(1)).Children(func() {
									ui.Text(name).Style(
										mygostyle.FontSize(12),
										mygostyle.FontWeight(520),
										mygostyle.SingleLine(true),
										mygostyle.Ellipsis("…"),
										mygostyle.TextColor(func() mygostyle.Color {
											p := s.pal()
											if dimmed {
												return p.TextSubtle
											}
											return p.Text
										}),
									)
									if sh.Path != "" {
										ui.Text(sh.Path).Style(
											mygostyle.FontSize(10),
											mygostyle.SingleLine(true),
											mygostyle.Ellipsis("…"),
											mygostyle.Dynamic(func() mygostyle.Attr {
												p := s.pal()
												return mygostyle.Of(mygostyle.Font(p.CodeFont), mygostyle.TextColor(p.TextSubtle))
											}),
										)
									}
								})
								if sel {
									ui.Icon(kubai.Check()).Style(
										mygostyle.FontSize(13),
										mygostyle.NoShrink(true),
										mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.Accent })),
									)
								} else if unavailable {
									ui.Text(s.trPairSig("Not found", "未安装")).Style(
										mygostyle.FontSize(10),
										mygostyle.SingleLine(true),
										mygostyle.NoShrink(true),
										mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.TextSubtle })),
									)
								}
							}).OnClick(func() {
								if unavailable {
									return
								}
								s.workbench.cliShellMenuOpen = false
								wrx.cliShellMenuOpen.Set(false)
								if sh.ID == domain.CLIShellCustom {
									next := s.cliTerm.draft
									next.Shell = domain.CLIShellCustom
									s.cliTerm.draft = domain.NormalizeCLITerminalConfig(next)
									s.bumpCLITerm()
									s.openSettings(9, "")
									return
								}
								next := s.cliTerm.draft
								next.Shell = sh.ID
								s.saveCLITerminalConfig(next)
							})
						}
					})
				})
			})
		})
	})

	// Compact icon trigger for full CLI Terminal Settings (Tab 9)
	cfgLbl := s.trPairSig("CLI terminal settings", "终端与 Shell 设置")
	cfgHov := ui.NewSignal(false)
	cfgBtn := ui.ButtonBase().Key("cli-open-term-settings").Label(cfgLbl).Style(
		mygostyle.Width(26),
		mygostyle.Height(26),
		mygostyle.Radius(7),
		mygostyle.Align(mygostyle.Center),
		mygostyle.Justify(mygostyle.Center),
		mygostyle.NoShrink(true),
		mygostyle.BorderWidth(1),
		mygostyle.Cursor(mygostyle.CursorPointer),
		mygostyle.Dynamic(func() mygostyle.Attr {
			p := s.pal()
			bg, bd := mygostyle.Transparent, p.BorderSubtle
			if cfgHov.Get() {
				bg, bd = p.SurfaceHover, p.Border
			}
			if s.reduceMotion() {
				return mygostyle.Of(mygostyle.Background(bg), mygostyle.BorderColor(bd))
			}
			return mygostyle.Of(mygostyle.Background(bg), mygostyle.BorderColor(bd), p.TransitionAttr)
		}),
	)
	cfgBtn.OnHover(func(in bool) { cfgHov.Set(in) })
	cfgBtn.Children(func() {
		ui.Icon(kubai.SlidersHorizontal()).Style(
			mygostyle.FontSize(12),
			mygostyle.TextColor(func() mygostyle.Color {
				p := s.pal()
				if cfgHov.Get() {
					return p.Text
				}
				return p.IconMuted
			}),
		)
	}).OnClick(func() {
		s.openSettings(9, "")
	})
	overlay.Tooltip(cfgBtn, cfgLbl, overlay.TooltipProps{})
}

func (s *desktop) ensureDAGLoaded() {
	s.ensureDAGStudioDefaults()
	if !s.workbench.dag.loaded && !s.workbench.dag.loading {
		s.loadDAGStudioTemplate(s.workbench.dagTemplate)
	}
}

func (s *desktop) launchDAGWithLeadAgent() {
	if !s.connected || s.workbench.dagLaunching {
		return
	}
	wrx := s.wbRx()
	tpl := strings.TrimSpace(s.workbench.dagTemplate)
	if tpl == "" {
		tpl = strings.TrimSpace(s.workbench.dag.workflow.ID)
	}
	if tpl == "" && len(s.workbench.dag.workflow.Nodes) == 0 {
		if s.isZH() {
			s.pushErrorToast("请先新建或选择一个 DAG 工作流")
		} else {
			s.pushErrorToast("Create or select a DAG workflow first")
		}
		return
	}
	rt := s.workbench.dagLeadAgent
	if rt == "" {
		rt = "claude"
	}
	goal := strings.TrimSpace(s.workbench.dagGoalDraft)
	if goal == "" {
		goal = strings.TrimSpace(wrx.dagGoalDraft.Peek())
	}
	projID := s.activeBoardProjectID()

	if s.writes == nil {
		s.workbench.dagGoalDraft = ""
		wrx.dagGoalDraft.Set("")
		tabTitle := fmt.Sprintf("DAG主管 · %s", strings.ToUpper(rt))
		s.spawnTernAgentTab(rt, tabTitle, goal)
		s.workbench.boardState.Items = append([]app.BoardItem{{
			ID:            fmt.Sprintf("dag-local-%d", time.Now().UnixNano()),
			ProjectID:     projID,
			Title:         fmt.Sprintf("[%s] %s", tpl, goal),
			Column:        "in_progress",
			AssignedAgent: rt,
			Workflow:      tpl,
			TernBlockID:   s.workbench.activeBlockID,
		}}, s.workbench.boardState.Items...)
		s.bumpBoard()
		s.setWorkbenchMode(workbenchCLI)
		return
	}

	s.workbench.dagLaunching = true
	wrx.dagLaunching.Set(true)
	s.bumpDAG()
	var res app.BoardLaunchResult
	s.call("board.launch_dag", app.BoardLaunchDAGParams{
		Colors:    s.prefs.TerminalAppearance.resolve(s.palPeek()).defaultColors(),
		ProjectID: projID,
		Template:  tpl,
		Runtime:   rt,
		Goal:      goal,
	}, &res, func(err error) {
		s.workbench.dagLaunching = false
		wrx.dagLaunching.Set(false)
		if err == nil {
			s.workbench.dagGoalDraft = ""
			wrx.dagGoalDraft.Set("")
			s.workbench.boardState.Items = append([]app.BoardItem{res.Item}, s.workbench.boardState.Items...)
			s.workbench.composingCLI = false
			s.workbench.lastSeenSpawnBlk = res.Tab.BlockID
			wrx.composingCLI.Set(false)
			s.setActiveCLIBlockID(res.Tab.BlockID)
			s.bumpBoard()
			s.setWorkbenchMode(workbenchCLI)
		}
		s.bumpDAG()
	})
}

func dagTemplateDisplayLabel(key string, zh bool) string {
	switch key {
	case "":
		if zh {
			return "未选择工作流"
		}
		return "No Workflow"
	case "bug_fix":
		if zh {
			return "Bug 复现与修复流"
		}
		return "Bug Repro & Fix"
	case "feature":
		if zh {
			return "新功能双轨契约流"
		}
		return "Dual-Track Feature"
	case "pr_merge":
		if zh {
			return "PR Merge 双盲验收流"
		}
		return "PR Merge Gate"
	default:
		return key
	}
}

func dagLeadShortName(key string) string {
	switch key {
	case "codex":
		return "Codex"
	case "agy":
		return "AGY"
	case "pi":
		return "Pi"
	case "dim":
		return "Dim"
	default:
		return "Claude"
	}
}

func (s *desktop) dagStageWidth() float32 {
	if size := s.workbench.dagStageSize; size != nil {
		if w := size.Get().Width; w > 0 {
			return w
		}
	}
	c := s.currentViewCtx()
	if c == nil {
		return 960
	}
	winW := c.Size().Get().Width
	if winW <= 0 {
		return 960
	}
	rx := s.rxInit()
	maxSideW, canDock := atelierSidebarBudget(winW)
	sideW := atelierRailWidth
	if canDock && !rx.sidebarHidden.Get() {
		sideW = min(clampSidebarWidth(rx.sidebarW.Get()), maxSideW)
	}
	return max(float32(360), winW-sideW-atelierBodyChromeWidth)
}

// dagWorkflowStage renders the native template and node editors.
func (s *desktop) dagWorkflowStage(nativeReveal func() float32) {
	c := ui.Current()
	wrx := s.wbRx()
	d := &s.workbench.dag
	s.ensureDAGStudioDefaults()
	if !d.loaded && !d.loading {
		c.Post(s.ensureDAGLoaded)
	}
	ui.Watch(wrx.dagTplMenuOpen.Get, func(open, _ bool) { s.workbench.dagTplMenuOpen = open })
	ui.Watch(wrx.dagAgentMenuOpen.Get, func(open, _ bool) { s.workbench.dagAgentMenuOpen = open })
	ui.Watch(func() string {
		_ = wrx.dagRev.Get()
		return s.workbench.judgeErr
	}, func(msg, _ string) {
		if msg != "" {
			s.workbench.judgeErr = ""
			s.pushErrorToast(msg)
		}
	})

	stage := ui.Column().Key("wb-dag-workflow-stage").Style(
		mygostyle.Width(mygostyle.Fill), mygostyle.Height(mygostyle.Fill),
		mygostyle.MinWidth(0), mygostyle.MinHeight(0), mygostyle.Overflow(mygostyle.Clip),
	)
	stageSize := stage.Size()
	s.workbench.dagStageSize = stageSize
	ui.OnCleanup(func() {
		if s.workbench.dagStageSize == stageSize {
			s.workbench.dagStageSize = nil
		}
	})

	nodes := func() bool { return wrx.dagSubTab.Get() == 1 }
	compact := func() bool { return s.dagStageWidth() < 940 }
	sub := s.localRevealAnim("dag-subtab", func() string {
		if nodes() {
			return "nodes"
		}
		return "template"
	}, wrx.dagSubTab.Get, uiMotionDur, func() bool {
		return s.reduceMotionIn(c) || s.pal().InstantTransition
	})
	ui.Watch(sub.Progress.Settled, func(settled, _ bool) { d.subTabAnim.active = !settled })
	d.lastSubTabThumbPos = float32(wrx.dagSubTab.Peek())

	stage.Children(func() {
		toolbar := ui.Column().Key("dag-single-topbar").Style(
			mygostyle.Width(mygostyle.Fill), mygostyle.MinWidth(0), mygostyle.NoShrink(true),
			mygostyle.Overflow(mygostyle.Clip), mygostyle.BorderWidth(0, 0, 1, 0),
			s.palStyle(func(p palette) mygostyle.Attr {
				return mygostyle.Of(mygostyle.Background(p.Toolbar), mygostyle.BorderColor(p.BorderSubtle))
			}),
		)
		applyDirectionalRevealReactive(toolbar, nativeReveal, func() float32 { return -1 }, func() bool { return true }, 12)
		toolbar.Children(func() {
			ui.Row().Key("dag-topbar-primary-row").Style(
				mygostyle.Width(mygostyle.Fill), mygostyle.Height(46), mygostyle.Padding(0, 12),
				mygostyle.Gap(8), mygostyle.Align(mygostyle.Center), mygostyle.MinWidth(0),
			).Children(func() {
				s.workbenchBackButton("dag-exit-back")
				ui.Box().Style(mygostyle.Width(1), mygostyle.Height(16), mygostyle.NoShrink(true),
					mygostyle.Background(s.palColor(func(p palette) mygostyle.Color { return p.BorderSubtle })))
				s.renderDAGStudioSubTabSwitch()

				mode := ui.Row().Key("dag-topbar-mode-zone").Style(
					mygostyle.Grow(1), mygostyle.Basis(0), mygostyle.MinWidth(0), mygostyle.Gap(8), mygostyle.Align(mygostyle.Center),
					ui.LiveOpacity(func() float32 { return 0.35 + 0.65*sub.Progress.Get() }),
				)
				applyDirectionalRevealReactive(mode, sub.Progress.Get, sub.Dir.Get, func() bool { return true }, 14)
				mode.Children(func() {
					ui.Show(nodes, func() {
						ui.Show(func() bool { return s.dagStageWidth() >= 720 }, func() {
							ui.Text(s.trPairSig("Declarative Node Plugin Studio · nodes/<id>/node.json", "声明式节点插件工作台 · nodes/<id>/node.json")).
								Style(mygostyle.FontSize(11.5), mygostyle.SingleLine(true), mygostyle.Ellipsis("…"), mygostyle.MinWidth(0),
									mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.TextSubtle })))
						})
					}, func() {
						s.renderDAGWorkflowPicker(compact)
						s.renderDAGRunsDropdown()
						s.renderDAGUntrustedPill()
						ui.Show(func() bool { return !compact() }, func() { s.renderDAGLaunchCapsule(false) })
					})
				})
			})
			ui.Show(func() bool { return !nodes() && compact() }, func() {
				ui.Row().Key("dag-topbar-launch-row").Style(
					mygostyle.Width(mygostyle.Fill), mygostyle.MinWidth(0), mygostyle.Padding(0, 12, 8, 12),
				).Children(func() { s.renderDAGLaunchCapsule(true) })
			})
		})

		body := ui.Column().Key("dag-subtab-body").Style(
			mygostyle.Grow(1), mygostyle.Width(mygostyle.Fill),
			mygostyle.MinWidth(0), mygostyle.MinHeight(0), mygostyle.Overflow(mygostyle.Clip),
		)
		applyDirectionalRevealReactive(body, sub.Progress.Get, sub.Dir.Get, func() bool { return true }, 20)
		body.Children(func() {
			ui.Show(nodes, s.renderNativeDAGNodeStudio, s.renderNativeDAGTemplateStudio)
		})
	})
}

func (s *desktop) renderDAGWorkflowPicker(compact func() bool) {
	rx := s.rxInit()
	wrx := s.wbRx()
	d := &s.workbench.dag
	label := func() string {
		_ = wrx.dagRev.Get()
		_ = rx.language.Get()
		if name := strings.TrimSpace(d.workflow.Name); name != "" {
			return name
		}
		return dagTemplateDisplayLabel(wrx.dagTemplate.Get(), s.isZH())
	}
	button := ui.ButtonBase().Key("dag-tpl-dropdown").Label(label).Style(
		mygostyle.Height(28), mygostyle.Padding(0, 9), mygostyle.Gap(5), mygostyle.Radius(radiusControl),
		mygostyle.Align(mygostyle.Center), mygostyle.Cursor(mygostyle.CursorPointer), mygostyle.MinWidth(0),
		mygostyle.BorderWidth(1), mygostyle.Dynamic(func() mygostyle.Attr {
			p := s.pal()
			cue := mygostyle.Of(mygostyle.Background(p.SurfaceHover), mygostyle.BorderColor(p.Accent.Alpha(0.55)))
			tr := uiMotionTransition(p, s.reduceMotion())
			if wrx.dagTplMenuOpen.Get() {
				return mygostyle.Of(tr, cue)
			}
			return mygostyle.Of(tr, mygostyle.Background(p.Surface), mygostyle.BorderColor(p.Border), mygostyle.Hover(cue))
		}),
	)
	button.Children(func() {
		ui.Icon(kubai.Layers()).Style(mygostyle.FontSize(12), mygostyle.NoShrink(true),
			mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.Accent })))
		ui.Text(label).Style(mygostyle.FontSize(12), mygostyle.FontWeight(590), mygostyle.SingleLine(true), mygostyle.Ellipsis("…"),
			mygostyle.MinWidth(0), mygostyle.MaxWidth(func() float32 {
				if compact() {
					return 112
				}
				return 156
			}), mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.Text })))
		ui.Icon(kubai.ChevronDown()).Style(mygostyle.FontSize(11.5), mygostyle.NoShrink(true),
			mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.TextSubtle })))
	}).OnClick(func() { wrx.dagTplMenuOpen.Set(!wrx.dagTplMenuOpen.Peek()) })

	liquidPopover("dag-tpl-dropdown-pop", button, wrx.dagTplMenuOpen, overlay.Bottom, s.pal, s.themeWaveActive, func() {
		workflows := func() []app.DAGWorkflowMeta {
			_ = wrx.dagRev.Get()
			return d.workflows
		}
		ui.Column().Style(mygostyle.MinWidth(248), mygostyle.Gap(2)).Children(func() {
			ui.Show(func() bool { return len(workflows()) == 0 }, func() {
				ui.Text(s.trPairSig("No saved workflows yet", "暂无已保存工作流")).Style(
					mygostyle.FontSize(11), mygostyle.Padding(4, 10),
					mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.TextSubtle })),
				)
			})
			ui.For(workflows, func(w app.DAGWorkflowMeta) string { return w.ID }, func(w app.DAGWorkflowMeta) {
				ui.Row().Style(
					mygostyle.Width(mygostyle.Fill), mygostyle.MinWidth(0), mygostyle.Height(30),
					mygostyle.Gap(4), mygostyle.Padding(0, 6, 0, 0), mygostyle.Align(mygostyle.Center),
				).Children(func() {
					pick := ui.ButtonBase().Key("dag-tpl-opt-"+w.ID).Label(w.Name).Style(
						mygostyle.Grow(1), mygostyle.MinWidth(0), mygostyle.Height(30), mygostyle.Padding(0, 8, 0, 10),
						mygostyle.Align(mygostyle.Center), mygostyle.Gap(8), mygostyle.Radius(radiusMenuRow),
						mygostyle.Cursor(mygostyle.CursorPointer), s.palStyle(func(p palette) mygostyle.Attr {
							return mygostyle.Of(mygostyle.Hover(mygostyle.Background(p.SurfaceHover)), uiMotionTransition(p, s.reduceMotion()))
						}),
					)
					pick.Children(func() {
						ui.Dynamic(func() {
							icon := kubai.GitFork()
							if wrx.dagTemplate.Get() == w.ID {
								icon = kubai.Check()
							}
							ui.Icon(icon).Style(mygostyle.FontSize(13), mygostyle.NoShrink(true),
								mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.IconMuted })))
						})
						ui.Text(w.Name).Style(mygostyle.FontSize(12), mygostyle.FontWeight(540), mygostyle.SingleLine(true),
							mygostyle.Ellipsis("…"), mygostyle.MinWidth(0),
							mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.Text })))
					}).OnClick(func() {
						wrx.dagTplMenuOpen.Set(false)
						s.loadDAGStudioTemplate(w.ID)
					})
					del := ui.ButtonBase().Key("dag-tpl-del-"+w.ID).Label(s.trPairSig("Delete workflow", "删除工作流")).Style(
						mygostyle.Width(20), mygostyle.Height(20), mygostyle.Radius(5), mygostyle.NoShrink(true),
						mygostyle.Align(mygostyle.Center), mygostyle.Justify(mygostyle.Center), mygostyle.Cursor(mygostyle.CursorPointer),
						s.palStyle(func(p palette) mygostyle.Attr {
							return mygostyle.Of(uiMotionTransition(p, s.reduceMotion()), mygostyle.TextColor(p.TextSubtle.Alpha(0.55)),
								mygostyle.Hover(mygostyle.Background(p.DangerSurface), mygostyle.TextColor(p.Danger)))
						}),
					)
					del.Children(func() { ui.Icon(kubai.X()).Style(mygostyle.FontSize(11)) }).
						OnClick(func() { s.deleteDAGWorkflowByID(w.ID) })
				})
			})
			ui.Box().Style(mygostyle.Width(mygostyle.Fill), mygostyle.Height(1), mygostyle.Margin(4, 6),
				mygostyle.Background(s.palColor(func(p palette) mygostyle.Color { return p.BorderSubtle })))
			ui.Dynamic(func() {
				_ = rx.language.Get()
				row := ui.ButtonBase().Key("dag-tpl-new-custom")
				renderLiquidMenuItem(row, overlay.MenuItem{Key: "new", Label: s.trPair("+ New Blank Workflow", "+ 新建空白自定义工作流"), Icon: kubai.Plus()}, s.pal)
				row.OnClick(func() {
					wrx.dagTplMenuOpen.Set(false)
					s.createBlankDAGWorkflow()
				})
			})
		})
	})
}

func (s *desktop) renderDAGLaunchCapsule(fullWidth bool) {
	rx := s.rxInit()
	wrx := s.wbRx()
	row := ui.Row().Key("dag-launch-capsule").Style(
		mygostyle.Height(30), mygostyle.Padding(0, 3, 0, 6), mygostyle.Gap(6), mygostyle.Radius(9),
		mygostyle.Align(mygostyle.Center), mygostyle.BorderWidth(1),
		s.palStyle(func(p palette) mygostyle.Attr {
			return mygostyle.Of(mygostyle.Background(p.Surface), mygostyle.BorderColor(p.Border))
		}),
	)
	if fullWidth {
		row.Style(mygostyle.Width(mygostyle.Fill), mygostyle.MinWidth(0))
	} else {
		row.Style(mygostyle.Grow(1), mygostyle.Basis(0), mygostyle.MinWidth(220), mygostyle.MaxWidth(420))
	}
	row.Children(func() {
		leadName := func() string { return dagLeadShortName(wrx.dagLeadAgent.Get()) }
		lead := ui.ButtonBase().Key("dag-agent-dropdown").Label(leadName).Style(
			mygostyle.Height(24), mygostyle.Padding(0, 6), mygostyle.Gap(4), mygostyle.Radius(6),
			mygostyle.Align(mygostyle.Center), mygostyle.NoShrink(true), mygostyle.Cursor(mygostyle.CursorPointer),
			s.palStyle(func(p palette) mygostyle.Attr {
				rm := s.reduceMotion()
				attr := mygostyle.Of(uiMotionTransition(p, rm), mygostyle.Hover(mygostyle.Background(p.SurfaceHover)))
				if wrx.dagAgentMenuOpen.Get() {
					attr = mygostyle.Of(attr, mygostyle.Background(p.SurfaceHover))
				}
				if !rm {
					attr = mygostyle.Of(attr, mygostyle.Pressed(mygostyle.Scale(0.96)))
				}
				return attr
			}),
		)
		lead.Children(func() {
			ui.Dynamic(func() { runtimeLogo(cliLogoID(wrx.dagLeadAgent.Get()), 12) })
			ui.Text(leadName).Style(mygostyle.FontSize(11.5), mygostyle.FontWeight(580), mygostyle.SingleLine(true),
				mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.Text })))
			ui.Icon(kubai.ChevronDown()).Style(mygostyle.FontSize(10.5), mygostyle.NoShrink(true),
				mygostyle.TextColor(s.palColor(func(p palette) mygostyle.Color { return p.TextSubtle })))
		}).OnClick(func() { wrx.dagAgentMenuOpen.Set(!wrx.dagAgentMenuOpen.Peek()) })
		liquidPopover("dag-agent-dropdown-pop", lead, wrx.dagAgentMenuOpen, overlay.Bottom, s.pal, s.themeWaveActive, func() {
			ui.Column().Style(mygostyle.MinWidth(196), mygostyle.Gap(2)).Children(func() {
				ui.Dynamic(func() {
					selected := wrx.dagLeadAgent.Get()
					for _, opt := range []struct{ id, name string }{
						{"claude", "Claude Code"}, {"codex", "OpenAI Codex"},
						{"agy", "Antigravity (AGY)"}, {"pi", "Pi"}, {"dim", "DimAgent"},
					} {
						icon := kubai.Bot()
						if selected == opt.id {
							icon = kubai.Check()
						}
						option := ui.ButtonBase().Key("dag-agent-opt-" + opt.id)
						renderLiquidMenuItem(option, overlay.MenuItem{Key: opt.id, Label: opt.name, Icon: icon}, s.pal)
						option.OnClick(func() {
							s.workbench.dagLeadAgent = opt.id
							wrx.dagLeadAgent.Set(opt.id)
							wrx.dagAgentMenuOpen.Set(false)
						})
					}
				})
			})
		})

		ui.Box().Style(mygostyle.Width(1), mygostyle.Height(14), mygostyle.NoShrink(true),
			mygostyle.Background(s.palColor(func(p palette) mygostyle.Color { return p.BorderSubtle })))
		in := glassTextInput(s.pal, wrx.dagGoalDraft)
		in.Placeholder(s.trPairSig("Optional goal…", "输入任务目标（可选）…")).OnChange(func() {
			s.workbench.dagGoalDraft = wrx.dagGoalDraft.Peek()
		}).OnSubmit(s.launchDAGWithLeadAgent)
		in.Key("dag-goal-input").Label("DAG Workflow Goal").FocusRing(false).Style(
			mygostyle.Grow(1), mygostyle.MinWidth(0), mygostyle.FontSize(12),
			s.palStyle(func(p palette) mygostyle.Attr {
				return mygostyle.Of(mygostyle.PlaceholderColor(p.TextSubtle), mygostyle.TextColor(p.Text))
			}),
		)

		runLabel := s.trPairSig("Run Flow", "启动编排")
		disabled := func() bool { return !rx.connected.Get() || wrx.dagLaunching.Get() }
		hovered := ui.NewSignal(false)
		run := ui.ButtonBase().Key("dag-launch-lead-btn").Label(runLabel).Disabled(disabled).Style(
			mygostyle.Height(24), mygostyle.Padding(0, 10), mygostyle.Gap(4), mygostyle.Radius(6.5),
			mygostyle.Align(mygostyle.Center), mygostyle.NoShrink(true),
			s.palStyle(func(p palette) mygostyle.Attr {
				rm := s.reduceMotion()
				tr := uiMotionTransition(p, rm)
				if disabled() {
					return mygostyle.Of(tr, mygostyle.Opacity(0.48), mygostyle.Cursor(mygostyle.CursorNotAllowed))
				}
				attr := mygostyle.Of(tr, mygostyle.Cursor(mygostyle.CursorPointer))
				if !rm {
					attr = mygostyle.Of(attr, mygostyle.Pressed(mygostyle.Scale(0.96)))
				}
				return attr
			}),
		).OnHover(hovered.Set)
		ui.Effect(func() {
			_ = hovered.Get()
			_ = s.pal()
			run.Repaint()
		})
		run.Draw(func(pt *ui.Painter, r ui.Rect) {
			drawAtelierPrimaryCTA(pt, r, s.palPeek(), 6.5, hovered.Peek())
		})
		ink := s.palColor(func(p palette) mygostyle.Color {
			if p.Dark {
				return p.Text
			}
			return mygostyle.Hex("#FFFFFF")
		})
		run.Children(func() {
			ui.Icon(kubai.Play()).Style(mygostyle.FontSize(11), mygostyle.TextColor(ink), mygostyle.NoShrink(true))
			ui.Text(runLabel).Style(mygostyle.FontSize(11.5), mygostyle.FontWeight(600), mygostyle.TextColor(ink), mygostyle.SingleLine(true))
		}).OnClick(s.launchDAGWithLeadAgent)
	})
}

func (s *desktop) renderDAGStudioSubTabSwitch() {
	rx := s.rxInit()
	wrx := s.wbRx()
	const segH, gap, pad float32 = 24, 2, 2.5
	ui.DynamicOn(func() float32 {
		_ = rx.language.Get()
		if s.dagStageWidth() < 620 {
			if s.isZH() {
				return 88
			}
			return 104
		}
		if s.isZH() {
			return 98
		}
		return 118
	}, func(segW float32) {
		track := ui.Row().Key("dag-studio-tabs").Role(ui.RoleTabList).FocusGroup(ui.Horizontal).Style(
			mygostyle.Height(segH+5), mygostyle.Padding(2.5, pad), mygostyle.Gap(gap), mygostyle.Radius(radiusPill),
			mygostyle.Align(mygostyle.Center), mygostyle.NoShrink(true), mygostyle.BorderWidth(1),
			s.palStyle(func(p palette) mygostyle.Attr {
				bg, bd := glassChoiceTrackColors(p)
				return mygostyle.Of(mygostyle.Background(bg), mygostyle.BorderColor(bd))
			}),
		)
		animateLiquidSegmentThumb(track, s.pal, func() float32 { return float32(wrx.dagSubTab.Get()) },
			liquidSegmentGeom{SegW: segW, SegH: segH, Gap: gap, PadX: pad, Stretch: 0.14, Squeeze: 0.06},
			func() bool { return s.reduceMotion() || s.pal().InstantTransition || s.themeWaveActive() },
			&s.workbench.dag.lastSubTabThumbPos,
		)
		track.Children(func() {
			for _, opt := range []struct {
				idx  int
				key  string
				en   string
				zh   string
				icon *ui.SVG
			}{
				{0, "tpl", "Template Editor", "模板编辑器", kubai.GitFork()},
				{1, "nodes", "Node Editor", "节点编辑器", kubai.Blocks()},
			} {
				label := s.trPairSig(opt.en, opt.zh)
				active := func() bool { return wrx.dagSubTab.Get() == opt.idx }
				button := ui.ButtonBase().Key("dag-subtab-"+opt.key).Role(ui.RoleTab).Label(label).AccessSelected(active).Group().Style(
					mygostyle.Width(segW), mygostyle.Height(segH), mygostyle.Gap(4), mygostyle.Radius(radiusPill),
					mygostyle.Align(mygostyle.Center), mygostyle.Justify(mygostyle.Center), mygostyle.NoShrink(true),
					mygostyle.Cursor(mygostyle.CursorPointer), s.palStyle(func(p palette) mygostyle.Attr {
						rm := s.reduceMotion()
						attr := uiMotionTransition(p, rm)
						if !active() {
							attr = mygostyle.Of(attr, mygostyle.Hover(mygostyle.Background(settingsGlassHoverBg(p))))
						}
						if !rm {
							attr = mygostyle.Of(attr, mygostyle.Pressed(mygostyle.Scale(0.95)))
						}
						return attr
					}),
				)
				button.Children(func() {
					ui.Icon(opt.icon).Style(mygostyle.FontSize(12), mygostyle.NoShrink(true), mygostyle.TextColor(func() mygostyle.Color {
						p := s.pal()
						if active() {
							return p.Accent
						}
						return p.IconMuted
					}))
					ui.Text(label).Style(mygostyle.FontSize(11.5), mygostyle.SingleLine(true), s.palStyle(func(p palette) mygostyle.Attr {
						if active() {
							return mygostyle.Of(mygostyle.FontWeight(600), mygostyle.TextColor(p.Text))
						}
						return mygostyle.Of(mygostyle.FontWeight(520), mygostyle.TextColor(p.TextMuted), mygostyle.GroupHover(mygostyle.TextColor(p.Text)))
					}))
				}).OnClick(func() {
					s.workbench.dagSubTab = opt.idx
					wrx.dagSubTab.Set(opt.idx)
					s.bumpDAG()
				})
			}
		})
	})
}
