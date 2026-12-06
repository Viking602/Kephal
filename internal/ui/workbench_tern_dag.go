package ui

import (
	"fmt"
	"runtime"
	"slices"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/egoist/mygo"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/display"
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
func (s *desktop) workbenchBackButton(c *ui.Context, p palette, key string) {
	lbl := "Back"
	if s.isZH() {
		if s.workbench.cliMode {
			lbl = "返回终端"
		} else {
			lbl = "返回对话"
		}
	}
	btn := ui.ButtonBase(c.Key(key)).Label(lbl).
		Height(28).Padding(0, 9).Gap(4).Radius(radiusControl).AlignItems(ui.Center).Shrink(0).
		Background(p.Surface).Border(1, p.Border).Cursor(ui.CursorPointer).Transition(p.Transition)
	if btn.Hovered() {
		btn.Background(p.SurfaceHover).BorderColor(p.Accent.Alpha(0.55))
	}
	btn.Children(func() {
		ui.Icon(c, kubai.ArrowLeft()).FontSize(12.5).TextColor(p.Text).Shrink(0)
		ui.Text(c, lbl).FontSize(12).FontWeight(580).TextColor(p.Text).SingleLine()
	}).OnClick(func() {
		s.setWorkbenchMode(s.activeBaseMode())
	})
}

func (s *desktop) renderWorkbenchModeStage(c *ui.Context, p palette, nativeReveal float32) {
	switch s.workbench.mode {
	case workbenchBoard:
		s.taskBoardStage(c, p)
	case workbenchCLI:
		s.ternCLIStage(c, p, nativeReveal)
	case workbenchDAG:
		s.dagWorkflowStage(c, p, nativeReveal)
	}
}

func (s *desktop) refreshTernStatus() {
	s.refreshTernStatusForce(true)
}

func (s *desktop) refreshTernStatusForce(force bool) {
	if s.writes == nil || !s.connected || s.workbench.ternLoading {
		return
	}
	// Avoid spawning redundant `tern ls --json` subprocesses on rapid GUI <-> CLI switches
	// when the tab snapshot was just fetched within the freshness window.
	if !force && s.workbench.ternLoaded && !s.workbench.ternFetchedAt.IsZero() && time.Since(s.workbench.ternFetchedAt) < 4*time.Second {
		return
	}
	s.workbench.ternLoading = true
	wasLoaded := s.workbench.ternLoaded
	gen := s.workbench.ternStatusGen
	var out app.TernStatus
	s.callQuiet("tern.status", struct{}{}, &out, func(err error) {
		s.workbench.ternLoading = false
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
			keepRestored := !wasLoaded && s.workbench.activeBlockID != "" && slices.ContainsFunc(out.Tabs, func(tb app.TernTab) bool {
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
		s.prefs.ActiveCLIBlockID = s.workbench.activeBlockID
		s.persistLayout()
		if !s.workbench.initialCLIRecovered {
			s.workbench.initialCLIRecovered = true
			if !s.workbench.cliMode && s.workbench.mode == workbenchSessions && len(s.snapshot.Threads) == 0 && s.selected == "" {
				if slices.ContainsFunc(out.Tabs, func(tb app.TernTab) bool { return tb.Live }) {
					s.setCLIMode(true)
				}
			}
		}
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
		}
	})
}

func (s *desktop) selectTernTab(tb app.TernTab) {
	s.workbench.composingCLI = false
	s.workbench.activeBlockID = tb.BlockID
	s.prefs.ActiveCLIBlockID = tb.BlockID
	s.persistLayout()
	if strings.HasPrefix(tb.BlockID, "vpty-") {
		s.ensureCLIBuiltinPTYAttached(tb.BlockID)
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
	prompt := strings.TrimSpace(initialPrompt)
	if strings.TrimSpace(name) == "" {
		if prompt != "" {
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
	s.ensureCLICapsDefaults()
	cfg := domain.NormalizeCLITerminalConfig(s.cliTerm.draft)
	if s.writes == nil {
		id := fmt.Sprintf("mock-%d", len(s.workbench.ternStatus.Tabs)+1)
		hostKind := cfg.Host
		if hostKind != domain.CLITermHostBuiltin && hostKind != domain.CLITermHostTern {
			hostKind = "external"
		}
		tb := app.TernTab{
			BlockID:    id,
			Title:      name,
			AgentKind:  agentKind,
			HostKind:   hostKind,
			HostID:     cfg.Host,
			HostLabel:  tern.HostDisplayLabel(cfg.Host, s.isZH()),
			ShellLabel: s.activeCLIShellLabel(),
			Live:       true,
		}
		s.workbench.ternStatus.Tabs = append(s.workbench.ternStatus.Tabs, tb)
		s.workbench.activeBlockID = id
		s.prefs.CLIMode = true
		s.prefs.ActiveCLIBlockID = id
		s.persistLayout()
		if prompt != "" {
			s.workbench.activeCaptText = fmt.Sprintf("[%s] %s\n> %s", strings.ToUpper(agentKind), name, prompt)
		}
		return
	}
	var created app.TernTab
	params := app.TernSpawnParams{
		ProjectID:     s.activeBoardProjectID(),
		Name:          name,
		AgentKind:     agentKind,
		InitialPrompt: prompt,
		HostOverride:  cfg.Host,
		ShellOverride: cfg.Shell,
	}
	if cfg.Host == domain.CLITermHostBuiltin {
		params.Colors = s.prefs.TerminalAppearance.resolve(s.framePalette).defaultColors()
	}
	s.call("tern.spawn", params, &created, func(err error) {
		if err == nil && created.BlockID != "" {
			s.workbench.ternStatusGen++
			s.workbench.composingCLI = false
			s.workbench.lastSeenSpawnBlk = created.BlockID
			s.workbench.activeBlockID = created.BlockID
			s.prefs.CLIMode = true
			s.prefs.ActiveCLIBlockID = created.BlockID
			s.persistLayout()
			if strings.HasPrefix(created.BlockID, "vpty-") {
				s.ensureCLIBuiltinPTYAttached(created.BlockID)
			}
			s.refreshTernStatus()
		}
	})
}

func (s *desktop) reopenBuiltinCLITab(blockID string) {
	if blockID == "" || !strings.HasPrefix(blockID, "vpty-") || s.writes == nil || !s.connected {
		return
	}
	var updated app.TernTab
	s.call("tern.reopen", app.TernReopenParams{
		BlockID: blockID,
		Colors:  s.prefs.TerminalAppearance.resolve(s.framePalette).defaultColors(),
	}, &updated, func(err error) {
		if err == nil {
			s.workbench.ternStatusGen++
			s.releaseCLIBuiltinPTY(blockID)
			s.ensureCLIBuiltinPTYAttached(blockID)
			s.refreshTernStatus()
		}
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
	ag := s.workbench.cliAgent
	if ag == "" {
		ag = "claude"
	}
	prompt := strings.TrimSpace(s.workbench.cliPromptDraft)
	s.workbench.cliPromptDraft = ""
	s.spawnTernAgentTab(ag, "", prompt)
}

func (s *desktop) sendTernInputTo(blockID, kind, value string) {
	if blockID == "" {
		return
	}
	if s.writes == nil {
		s.workbench.activeCaptText += "\n> " + value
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

func (s *desktop) ternTabContextMenu(c *ui.Context, p palette, target ui.Element, tb app.TernTab) {
	openLbl, approveLbl, ctrlcLbl, closeLbl := "Open in Browser", "Approve (y + Enter)", "Interrupt (Ctrl+C)", "Close Tab"
	if s.isZH() {
		openLbl = "在浏览器中打开"
		approveLbl = "同意放行 (y + Enter)"
		ctrlcLbl = "发送中断 (Ctrl+C)"
		closeLbl = "关闭标签"
	}
	extURL := s.workbench.ternStatus.WebGPUURL
	if extURL == "" {
		extURL = tb.PortalURL
	}
	items := []overlay.MenuItem{
		{Key: "open-browser", Label: openLbl, Icon: kubai.ExternalLink(), Disabled: extURL == ""},
		{Divider: true},
		{Key: "approve-y", Label: approveLbl, Icon: kubai.Check()},
		{Key: "ctrl-c", Label: ctrlcLbl, Icon: kubai.Square()},
	}
	var term *nativeTerminalView
	var paneID int
	if pv := s.workbench.cliPTYs[tb.BlockID]; pv != nil && pv.term != nil {
		if d := pv.term.display.Load(); d != nil && len(d.panes) == 1 {
			if pane := d.panes[d.active]; pane != nil && !pane.Ended {
				term, paneID = pv.term, d.active
				items = append(items, overlay.MenuItem{Divider: true},
					overlay.MenuItem{Key: "split-right", Label: s.tr("Split right"), Icon: kubai.PanelRight()},
					overlay.MenuItem{Key: "split-below", Label: s.tr("Split below"), Icon: kubai.PanelBottom()},
				)
			}
		}
	}
	items = append(items, overlay.MenuItem{Divider: true}, overlay.MenuItem{Key: "close-tab", Label: closeLbl, Icon: kubai.Trash2()})
	choice := liquidContextMenu(c, target, func() []overlay.MenuItem { return items }, p, s.themeWave.active)
	switch choice {
	case "open-browser":
		openExternalURL(extURL)
	case "approve-y":
		s.sendTernInputTo(tb.BlockID, "text", "y\n")
	case "ctrl-c":
		s.sendTernInputTo(tb.BlockID, "keys", "ctrl+c")
	case "split-right", "split-below":
		if term != nil {
			term.zoom = 0
			term.send("split", app.TerminalControl{Pane: paneID, Vertical: choice == "split-below"})
		}
	case "close-tab":
		s.closeTernTab(tb.BlockID)
	}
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
	s.prefs.ActiveCLIBlockID = s.workbench.activeBlockID
	s.persistLayout()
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
func (s *desktop) ternCLIStage(c *ui.Context, p palette, nativeReveal float32) {
	s.ensureCLICapsDefaults()
	if !s.workbench.ternLoaded && !s.workbench.ternLoading {
		s.refreshTernStatusForce(false)
	}
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	zh := s.isZH()
	st := s.workbench.ternStatus
	var activeTab *app.TernTab
	activeIdx := 0
	for i := range st.Tabs {
		if st.Tabs[i].BlockID == s.workbench.activeBlockID {
			activeTab = &st.Tabs[i]
			activeIdx = i
			break
		}
	}
	if activeTab == nil && len(st.Tabs) > 0 {
		activeTab = &st.Tabs[0]
		activeIdx = 0
		s.workbench.activeBlockID = activeTab.BlockID
	}

	subKey := "cli:compose"
	subOrder := 0
	if activeTab != nil && !s.workbench.composingCLI {
		subKey = "cli:tab:" + activeTab.BlockID
		subOrder = activeIdx + 1
	}
	// Bypass inner subview reveal while the outer GUI <-> CLI stage glide is running so we
	// never stack two simultaneous container animations on the same frame.
	subProg, subDir, _ := s.workbench.cliSubViewAnim.eval(c, subKey, subOrder, cliSubViewRevealDur, reduceMotion, s.themeWave.active || s.workbench.stageAnim.active)

	ui.Column(c.Key("wb-tern-cli-stage")).Fill().MinWidth(0).MinHeight(0).Clip().Children(func() {
		if activeTab == nil || s.workbench.composingCLI {
			wrap := ui.Column(c.Key("cli-sub-compose-wrap")).Grow(1).Fill().MinWidth(0).MinHeight(0)
			applyDirectionalReveal(wrap, subProg, subDir, false, 12, 0)
			wrap.Children(func() {
				s.cliComposeStage(c, p, activeTab)
			})
			return
		}

		isBuiltin := activeTab.HostKind == domain.CLITermHostBuiltin || strings.HasPrefix(activeTab.BlockID, "vpty-")
		var activeTerm *nativeTerminalView
		if isBuiltin && s.workbench.cliPTYs != nil {
			if pv := s.workbench.cliPTYs[activeTab.BlockID]; pv != nil {
				activeTerm = pv.term
			}
		}
		paneCount := activeTerm.paneCount()
		isZoomed := activeTerm.isZoomed()

		// ── Restrained Single-Line Terminal Workbench Header ──
		hdrRow := ui.Row(c.Key("tern-active-hdr")).FillWidth().Height(38).Padding(0, 12).Gap(8).
			AlignItems(ui.Center).Shrink(0).
			Background(p.Toolbar).BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle)
		applyDirectionalReveal(hdrRow, nativeReveal, -1, true, 12, 0)
		hdrRow.Children(func() {
			titleGrp := ui.Row(c).Gap(7).AlignItems(ui.Center).MinWidth(0).Shrink(1)
			if subProg < 0.999 {
				titleGrp.Translate(0, (1-subProg)*6*subDir)
			}
			titleGrp.Children(func() {
				tabStatus, tabStatuses := s.cliTabProgramStatus(*activeTab)
				dot := p.TextSubtle.Alpha(0.55)
				if tabStatus != nil {
					dot = resolveProgramStatusVisual(p, *tabStatus).dot
				} else if activeTab.Live {
					dot = p.Success
				}
				ui.Box(c).Size(6.5, 6.5).Radius(3.5).Background(dot).Shrink(0)
				if activeTab.AgentKind != "shell" {
					runtimeLogo(c, cliLogoID(activeTab.AgentKind), 13.5)
				} else {
					ui.Icon(c, kubai.Terminal()).FontSize(13.5).TextColor(p.TextMuted).Shrink(0)
				}
				ui.Text(c, s.cliTabDisplayTitle(*activeTab)).FontSize(12.5).FontWeight(600).TextColor(p.Text).SingleLine().Ellipsis("…").Shrink(1).MinWidth(0)
				if tabStatus != nil {
					s.renderProgramStatusPill(c, p, "cli-hdr-osc7501", *tabStatus, tabStatuses, 240)
				}

				hostLbl := activeTab.HostLabel
				if hostLbl == "" {
					hostLbl = tern.HostDisplayLabel(activeTab.HostID, zh)
				}
				if hostLbl != "" || activeTab.ShellLabel != "" {
					ui.Box(c).Width(1).Height(11).Background(p.BorderSubtle).Shrink(0)
					ui.Row(c).Gap(5).AlignItems(ui.Center).Shrink(0).Children(func() {
						if hostLbl != "" {
							ui.Text(c, hostLbl).FontSize(11).FontWeight(500).TextColor(p.TextSubtle).SingleLine()
						}
						if hostLbl != "" && activeTab.ShellLabel != "" {
							ui.Text(c, "·").FontSize(11).TextColor(p.TextSubtle.Alpha(0.65)).SingleLine()
						}
						if activeTab.ShellLabel != "" {
							ui.Text(c, activeTab.ShellLabel).Font(p.CodeFont).FontSize(11).FontWeight(520).TextColor(p.TextMuted).SingleLine()
						}
					})
				}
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
					ui.Row(c.Key("cli-hdr-pane-badge")).Height(19).Padding(0, 6).Radius(5).AlignItems(ui.Center).Shrink(0).
						Background(p.AccentSurface).Children(func() {
						ui.Text(c, paneLbl).FontSize(10.5).FontWeight(580).FontFeatures("tnum").TextColor(p.Accent).SingleLine()
					})
				}
			})

			ui.Spacer(c)

			if shortCwd := compactPathTail(activeTab.Cwd); shortCwd != "" {
				ui.Text(c, shortCwd).Font(p.CodeFont).FontSize(11).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").MaxWidth(190)
				ui.Box(c).Width(1).Height(11).Background(p.BorderSubtle).Shrink(0)
			}

			hdrIconBtn := func(key, tip, hotkey string, icon *ui.SVG, active, danger bool, onClick func()) {
				b := ui.ButtonBase(c.Key(key)).Label(tip).Size(26, 26).Radius(7).Center().Shrink(0).
					Cursor(ui.CursorPointer).Transition(p.Transition)
				fg := p.IconMuted
				switch {
				case active:
					b.Background(p.AccentSurface)
					fg = p.Accent
				case b.Hovered():
					if danger {
						b.Background(p.DangerSurface)
						fg = p.Danger
					} else {
						b.Background(p.SurfaceHover)
						fg = p.Text
					}
				}
				b.Children(func() {
					ui.Icon(c, icon).FontSize(13).TextColor(fg)
				}).OnClick(onClick)
				if !b.Focused() {
					overlay.Tooltip(c, b, tip, overlay.TooltipProps{Hotkey: hotkey})
				}
			}

			// Built-in PTY Split & Zoom controls directly in the single consolidated header bar.
			if activeTerm != nil {
				splitRightHotkey := "ctrl+shift+d"
				splitBelowHotkey := "ctrl+shift+e"
				if runtime.GOOS == "darwin" {
					splitRightHotkey = "mod+d"
					splitBelowHotkey = "mod+shift+d"
				}
				hdrIconBtn("cli-hdr-split-right", s.tr("Split right"), splitRightHotkey, kubai.PanelRight(), false, false, func() {
					activeTerm.splitActive(false)
				})
				hdrIconBtn("cli-hdr-split-below", s.tr("Split below"), splitBelowHotkey, kubai.PanelBottom(), false, false, func() {
					activeTerm.splitActive(true)
				})
				if paneCount > 1 {
					zoomIcon, zoomTip := kubai.Maximize2(), s.tr("Maximize pane")
					if isZoomed {
						zoomIcon, zoomTip = kubai.Minimize2(), s.tr("Restore panes")
					}
					hdrIconBtn("cli-hdr-pane-zoom", zoomTip, "", zoomIcon, isZoomed, false, func() {
						activeTerm.toggleZoomActive()
					})
				}
				ui.Box(c).Width(1).Height(11).Background(p.BorderSubtle).Shrink(0)
			}

			if !activeTab.Live && strings.HasPrefix(activeTab.BlockID, "vpty-") {
				reopenLbl := "Reopen / Resume"
				if zh {
					reopenLbl = "重新打开 / 恢复会话"
				}
				reopenBtn := ui.ButtonBase(c.Key("cli-hdr-reopen")).Label(reopenLbl).
					Height(26).Padding(0, 9).Gap(5).Radius(7).AlignItems(ui.Center).Shrink(0).
					Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.45)).
					Cursor(ui.CursorPointer).Transition(pr3ElementTransition(p, reduceMotion))
				if reopenBtn.Hovered() {
					reopenBtn.Background(p.Accent.Alpha(0.22)).BorderColor(p.Accent.Alpha(0.70))
				}
				reopenBtn.Children(func() {
					ui.Icon(c, kubai.RotateCcw()).FontSize(12).TextColor(p.Accent).Shrink(0)
					ui.Text(c, reopenLbl).FontSize(11).FontWeight(600).TextColor(p.Accent).SingleLine()
				}).OnClick(func() {
					s.reopenBuiltinCLITab(activeTab.BlockID)
				})
			}

			newTip := "New terminal"
			extTip := "Open in external terminal"
			cfgTip := "Terminal appearance & settings"
			clsTip := "Close tab"
			if zh {
				newTip = "新建终端"
				extTip = "在外部托管终端中打开"
				cfgTip = "终端外观与 Shell 设置"
				clsTip = "关闭当前终端标签"
			}
			hdrIconBtn("cli-hdr-new", newTip, "mod+n", kubai.Plus(), false, false, s.openNewCLISession)
			if strings.HasPrefix(activeTab.BlockID, "vpty-") || strings.HasPrefix(activeTab.BlockID, "ext-") {
				hdrIconBtn("cli-hdr-ext-open", extTip, "", kubai.ExternalLink(), false, false, func() {
					s.relaunchCLITab(activeTab.BlockID, "")
				})
			}
			hdrIconBtn("cli-hdr-settings", cfgTip, "", kubai.SlidersHorizontal(), false, false, func() {
				if isBuiltin {
					s.openTerminalAppearance()
				} else {
					s.openSettings(9, "")
				}
			})
			hdrIconBtn("cli-hdr-close", clsTip, "", kubai.X(), false, true, func() {
				s.closeTernTab(activeTab.BlockID)
			})
		})
		s.ternTabContextMenu(c, p, hdrRow, *activeTab)

		// ── Main Viewport (pure GPU slide for native panels; zero HWND move on WebView) ──
		bodyWrap := ui.Column(c.Key("cli-sub-viewport-wrap")).Grow(1).FillWidth().MinHeight(0)
		isNativeWebView := s.win != nil && !s.anyOverlayOverWebView() &&
			activeTab.HostKind != domain.CLITermHostBuiltin && !strings.HasPrefix(activeTab.BlockID, "vpty-") &&
			activeTab.HostKind != "external" && !strings.HasPrefix(activeTab.BlockID, "ext-") &&
			activeTab.PortalURL != ""
		if !isNativeWebView {
			applyDirectionalReveal(bodyWrap, subProg, subDir, false, 10, 0)
		}
		bodyWrap.Children(func() {
			switch {
			case activeTab.HostKind == domain.CLITermHostBuiltin || strings.HasPrefix(activeTab.BlockID, "vpty-"):
				s.cliBuiltinTerminalViewport(c, p, *activeTab)
			case activeTab.HostKind == "external" || strings.HasPrefix(activeTab.BlockID, "ext-"):
				s.cliExternalTerminalViewport(c, p, *activeTab)
			default:
				s.cliTernPortalViewport(c, p, *activeTab)
			}
		})
	})
}

func (s *desktop) cliBuiltinTerminalViewport(c *ui.Context, p palette, tb app.TernTab) {
	zh := s.isZH()
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	pv := s.cliPTYView(tb.BlockID)
	if pv.term == nil && !pv.busy && !s.isBlockClosing(tb.BlockID) && s.connected && s.ctx != nil && strings.HasPrefix(tb.BlockID, "vpty-") {
		s.ensureCLIBuiltinPTYAttached(tb.BlockID)
	}
	if pv.term != nil {
		pv.term.codexCLI = tb.AgentKind == "codex"
		s.nativeTerminal(c.Key("cli-builtin-pty-"+tb.BlockID), p, pv.term, terminalCLI).Grow(1).FillWidth().MinHeight(0)
		return
	}

	// Connecting / Demo headless preview fallback
	style := s.prefs.TerminalAppearance.resolve(p)
	ui.Column(c.Key("cli-builtin-fallback-"+tb.BlockID)).Grow(1).FillWidth().MinHeight(0).
		Background(style.backdrop).Padding(16, 18).Gap(10).Children(func() {
		if pv.busy {
			ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
				paintSpinningIcon(c, "cli-pty-spin-"+tb.BlockID, kubai.LoaderCircle(), 14, 14, p.Accent, 850*time.Millisecond, reduceMotion)
				msg := "Starting built-in terminal…"
				if zh {
					msg = "正在启动内置终端…"
				}
				ui.Text(c, msg).FontSize(12.5).TextColor(p.TextMuted)
			})
			return
		}
		if pv.issue != "" {
			s.pushErrorToast(pv.issue)
			pv.issue = ""
		}
		preview := s.workbench.activeCaptText
		if strings.TrimSpace(preview) == "" {
			preview = fmt.Sprintf("[%s · %s · %s] %s", strings.ToUpper(tb.AgentKind), tb.HostLabel, tb.ShellLabel, tb.Title)
		}
		ui.Text(c, preview).Font(style.font.Family).FontSize(style.font.Size).LineHeight(1.5).TextColor(style.foreground).Selectable()
	})
}

func (s *desktop) cliExternalTerminalViewport(c *ui.Context, p palette, tb app.TernTab) {
	zh := s.isZH()
	ui.Scroll(c.Key("cli-ext-scroll-"+tb.BlockID)).Grow(1).FillWidth().MinHeight(0).Children(func() {
		ui.Column(c).FillWidth().MinHeight(420).Center().Padding(28, 24).Children(func() {
			ui.Column(c).MaxWidth(560).FillWidth().Padding(22, 24).Gap(14).Radius(14).
				Background(p.Surface).Border(1, p.Border).Shadow(0, 6, 22, 0, p.Shadow.Alpha(0.24)).Children(func() {
				ui.Row(c).FillWidth().Gap(12).AlignItems(ui.Center).Children(func() {
					ui.Box(c).Size(42, 42).Radius(11).Center().Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.35)).Children(func() {
						ui.Icon(c, kubai.AppWindow()).FontSize(20).TextColor(p.Accent)
					})
					ui.Column(c).Grow(1).MinWidth(0).Gap(3).Children(func() {
						hdr := fmt.Sprintf("Launched in %s", tb.HostLabel)
						sub := "This Agent CLI session is running inside your chosen external terminal program."
						if zh {
							hdr = fmt.Sprintf("已在 %s 托管启动", tb.HostLabel)
							sub = "当前 Agent CLI 会话已由你选择的外部终端程序托管运行，可随时重新拉起或切换终端配置。"
						}
						ui.Text(c, hdr).FontSize(15.5).FontWeight(650).TextColor(p.Text)
						ui.Text(c, sub).FontSize(12).LineHeight(1.45).TextColor(p.TextMuted)
					})
				})

				metaRow := func(k, v string) {
					if strings.TrimSpace(v) == "" {
						return
					}
					ui.Row(c).FillWidth().Gap(10).AlignItems(ui.Center).Children(func() {
						ui.Text(c, k).FontSize(11.5).FontWeight(560).TextColor(p.TextSubtle).Width(86).SingleLine().Shrink(0)
						ui.Text(c, v).Font(p.CodeFont).FontSize(11.5).TextColor(p.TextMuted).Grow(1).MinWidth(0).Selectable()
					})
				}
				ui.Column(c).FillWidth().Padding(11, 13).Gap(6).Radius(10).
					Background(p.SurfaceRaised).Border(1, p.BorderSubtle).Children(func() {
					if zh {
						metaRow("托管终端", tb.HostLabel)
						metaRow("启动 Shell", tb.ShellLabel)
						metaRow("工作目录", tb.Cwd)
						metaRow("启动命令", tb.Command)
						if tb.PID > 0 {
							metaRow("进程 PID", fmt.Sprint(tb.PID))
						}
					} else {
						metaRow("Host", tb.HostLabel)
						metaRow("Shell", tb.ShellLabel)
						metaRow("CWD", tb.Cwd)
						metaRow("Command", tb.Command)
						if tb.PID > 0 {
							metaRow("PID", fmt.Sprint(tb.PID))
						}
					}
				})

				ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Wrap().Children(func() {
					reopenLbl, settingsLbl := "Re-open Terminal Window", "Terminal & Shell Settings"
					if zh {
						reopenLbl = "重新打开外部终端"
						settingsLbl = "更改托管终端 / Shell"
					}
					lobeBtn(c, p, "cli-ext-reopen-"+tb.BlockID, reopenLbl, btnOpts{
						Variant:  action.Primary,
						Size:     ltheme.Small,
						Icon:     kubai.ExternalLink(),
						Disabled: !s.connected,
					}).OnClick(func() {
						s.relaunchCLITab(tb.BlockID, "")
					})
					lobeBtn(c, p, "cli-ext-settings-"+tb.BlockID, settingsLbl, btnOpts{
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

func (s *desktop) cliTernPortalViewport(c *ui.Context, p palette, tb app.TernTab) {
	themeMode := "light"
	if p.Dark {
		themeMode = "dark"
	}
	targetURL := tb.PortalURL
	if targetURL != "" {
		targetURL += "&theme=" + themeMode
	}
	if !s.anyOverlayOverWebView() {
		if wv := s.syncTernWebView(targetURL); wv != nil {
			ui.WebView(c.Key("tern-agent-webview"), wv).Grow(1).FillWidth().MinHeight(0)
			return
		}
	}
	// Native preview fallback (used in headless unit tests, before portal URL resolves, or while native menu is open)
	ui.Scroll(c.Key("tern-headless-preview")).Grow(1).FillWidth().MinHeight(0).
		Background(ui.Hex("#0F111A")).Padding(14, 16).Children(func() {
		preview := s.workbench.activeCaptText
		if strings.TrimSpace(preview) == "" {
			preview = fmt.Sprintf("[%s] %s (%s)\nWaiting for live Tern frame…", strings.ToUpper(tb.AgentKind), tb.Title, tb.BlockID)
		}
		ui.Text(c, preview).Font(p.CodeFont).FontSize(12.5).LineHeight(1.48).TextColor(ui.Hex("#E4E7F2")).Selectable()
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

// cliComposeStage renders the redesigned Terminal-First Studio Launchpad:
// a compact workspace context bar (project path + Host/Shell pills), a Spotlight/Warp-style
// single-line command & initial-prompt bar, and a spacious responsive 2×3 1-click launch grid.
func (s *desktop) cliComposeStage(c *ui.Context, p palette, existingTab *app.TernTab) {
	s.ensureCLICapsDefaults()
	if !s.cliTerm.loaded && !s.cliTerm.loading && s.connected {
		s.loadCLITerminalConfig(false)
	}
	if len(s.snapshot.Projects) == 0 {
		s.empty(c, p, s.tr("Open a local project"),
			s.tr("Choose a local folder or Git repository to start working."),
			s.tr("Open project"), s.pickProject)
		return
	}
	if s.workbench.cliAgent == "" {
		s.workbench.cliAgent = "claude"
	}
	reduceMotion := c.Preferences().ReduceMotion || s.prefs.ReduceMotion
	projID := s.activeBoardProjectID()
	proj := s.projectFor(projID)
	zh := s.isZH()
	specs := cliAgentLaunchSpecs(zh)
	shellLbl := s.activeCLIShellLabel()

	// Clean 3-band deterministic stagger entrance (pure Translate, strictly 0-FPS settling).
	stagKey := fmt.Sprintf("compose:%d", s.workbench.cliComposeGen)
	rawStag := s.workbench.cliComposeAnim.evalRaw(c, stagKey, cliComposeStagDur, reduceMotion, s.themeWave.active)
	bHead := staggerBandProgress(rawStag, 0.00, 0.54)
	bBar := staggerBandProgress(rawStag, 0.16, 0.78)
	bGrid := staggerBandProgress(rawStag, 0.30, 1.00)

	// Target agent switch micro-glide inside the command bar pill.
	agProg, agDir, _ := s.workbench.cliAgentAnim.eval(c, "ag:"+s.workbench.cliAgent, cliAgentOrder(s.workbench.cliAgent), cliAgentPopDur, reduceMotion, s.themeWave.active)

	scroll := ui.Scroll(c.Key("cli-compose-scroll")).Grow(1).FillWidth().MinHeight(0)
	centerH := max(scroll.Bounds().H, 460)
	scroll.Children(func() {
		ui.Column(c).FillWidth().MinHeight(centerH).Center().Padding(24, 28, 68, 28).Children(func() {
			content := ui.Column(c.Key("cli-compose-studio")).MaxWidth(760).FillWidth().Gap(18)
			content.Children(func() {
				// ── Band 1: Optional Back Chip + Consolidated Workspace Context Header ──
				headCol := ui.Column(c).FillWidth().Gap(10)
				if bHead < 0.999 {
					headCol.Translate(0, (1-bHead)*8)
				}
				headCol.Children(func() {
					if existingTab != nil {
						activeTitle := s.cliTabDisplayTitle(*existingTab)
						backLbl := fmt.Sprintf("Back to %s", activeTitle)
						if zh {
							backLbl = fmt.Sprintf("返回 %s", activeTitle)
						}
						ui.Row(c).FillWidth().AlignItems(ui.Center).Children(func() {
							backBtn := ui.ButtonBase(c.Key("cli-compose-back")).Label(backLbl).
					Height(26).Padding(0, 9).Gap(5).Radius(radiusControl).AlignItems(ui.Center).
								Background(p.Surface).Border(1, p.BorderSubtle).Cursor(ui.CursorPointer)
							if !reduceMotion {
								backBtn.Transition(p.Transition)
							}
							if backBtn.Hovered() {
								backBtn.Background(p.SurfaceHover).BorderColor(p.Border)
							}
							backBtn.Children(func() {
								ui.Icon(c, kubai.ArrowLeft()).FontSize(12).TextColor(p.TextMuted).Shrink(0)
								ui.Text(c, backLbl).FontSize(11.5).FontWeight(540).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MaxWidth(260)
								nebulaKbd(c, "Esc", p.TextSubtle, p.BorderSubtle)
							}).OnClick(func() {
								s.workbench.composingCLI = false
							})
						})
					}

					ui.Row(c).FillWidth().Gap(12).AlignItems(ui.Center).Wrap().Children(func() {
						// Left: Project badge + crisp workspace title + inline project path switcher
						ui.Row(c).Gap(11).AlignItems(ui.Center).MinWidth(0).Grow(1).Children(func() {
							if proj.Name != "" {
								projectBadge(c, proj, p.Dark, 32)
							} else {
								kephalBrandMark(c, p, 32)
							}
							ui.Column(c).Gap(2).MinWidth(0).Grow(1).AlignItems(ui.Start).Children(func() {
								headline := "New Terminal"
								if zh {
									if proj.Name != "" {
										headline = fmt.Sprintf("在 %s 启动终端", proj.Name)
									} else {
										headline = "新建终端"
									}
								} else if proj.Name != "" {
									headline = fmt.Sprintf("New Terminal in %s", proj.Name)
								}
								ui.Text(c, headline).FontSize(18.5).FontWeight(650).TextColor(p.Text).SingleLine().Ellipsis("…")

								pathLbl := compactPathTail(proj.Path)
								if pathLbl == "" {
									pathLbl = s.tr("Switch project")
								}
								swBtn := ui.ButtonBase(c.Key("cli-proj-switch")).Label(s.tr("Switch project")).
									Height(20).Padding(0, 5, 0, 0).Gap(4).Radius(5).AlignItems(ui.Center).Justify(ui.Start).
									Cursor(ui.CursorPointer)
								if !reduceMotion {
									swBtn.Transition(p.Transition)
								}
								if swBtn.Hovered() || s.workbench.cliProjMenuOpen {
									swBtn.Background(p.SurfaceHover).Padding(0, 6)
								}
								swBtn.Children(func() {
									ui.Icon(c, kubai.Folder()).FontSize(11).TextColor(p.TextSubtle).Shrink(0)
									ui.Text(c, pathLbl).Font(p.CodeFont).FontSize(11.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…").MaxWidth(280)
									ui.Icon(c, kubai.ChevronDown()).FontSize(11).TextColor(p.TextSubtle).Shrink(0)
								})
								liquidPopover(c, "cli-proj-switch-pop", swBtn, &s.workbench.cliProjMenuOpen, overlay.Bottom, p, s.themeWave.active, func() {
									ui.Column(c).Width(312).Gap(3).Children(func() {
										ui.Row(c).FillWidth().Padding(2, 6, 4, 8).AlignItems(ui.Center).Children(func() {
											ui.Text(c, s.tr("Projects")).FontSize(11.5).FontWeight(600).TextColor(p.TextSubtle).Grow(1)
											addRow := ui.ButtonBase(c.Key("cli-proj-pop-add")).Label(s.tr("Add project")).
												Height(22).Padding(0, 7).Gap(4).Radius(6).AlignItems(ui.Center).
												Cursor(ui.CursorPointer).Transition(p.Transition)
											if addRow.Hovered() {
												addRow.Background(p.SurfaceHover)
											}
											addRow.Children(func() {
												ui.Icon(c, kubai.FolderPlus()).FontSize(12).TextColor(p.Accent).Shrink(0)
												ui.Text(c, s.tr("Add project")).FontSize(11.5).FontWeight(550).TextColor(p.Accent).SingleLine()
											}).OnClick(func() {
												s.workbench.cliProjMenuOpen = false
												s.pickProject()
											})
										})
										ui.Scroll(c.Key("cli-proj-pop-scroll")).MaxHeight(240).FillWidth().Padding(0, scrollbarCompactGutter, 0, 0).ScrollbarInsets(2, 0, 2, 0).Children(func() {
											ui.Column(c).FillWidth().Gap(2).Children(func() {
												for _, pr := range s.sortedVisibleProjects() {
													item := pr
													sel := item.ID == projID
													row := ui.ButtonBase(c.Key("cli-proj-opt-" + item.ID)).Label(item.Name).
														FillWidth().Padding(7, 8).Gap(9).Radius(8).AlignItems(ui.Center).Justify(ui.Start).
														Cursor(ui.CursorPointer).Transition(p.Transition)
													if sel {
														row.Background(p.SidebarRowSelected)
													} else if row.Hovered() {
														row.Background(p.SurfaceHover)
													}
													row.Children(func() {
														projectBadge(c, item, p.Dark, 18)
														ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
															ui.Text(c, item.Name).FontSize(12.5).FontWeight(500).TextColor(p.Text).SingleLine().Ellipsis("…")
															if item.Path != "" {
																ui.Text(c, item.Path).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
															}
														})
														if sel {
															ui.Icon(c, kubai.Check()).FontSize(13.5).TextColor(p.Accent).Shrink(0)
														}
													}).OnClick(func() {
														s.selectWorkbenchProject(item.ID)
														s.workbench.cliProjMenuOpen = false
													})
												}
											})
										})
									})
								})
							})
						})

						// Right: Low-chrome Host · Shell · Customize environment bar
						ui.Row(c.Key("cli-host-shell-strip")).Gap(6).AlignItems(ui.Center).Shrink(0).Wrap().Children(func() {
							s.cliLaunchpadHostShellPills(c, p, zh, reduceMotion)
						})
					})
				})

				// ── Band 2: Compact Single-Line Spotlight / Warp Command & Initial-Prompt Bar ──
				barRad := float32(12)
				cmdBar := ui.Row(c.Key("cli-compose-card")).FillWidth().Height(48).Padding(0, 7, 0, 8).Gap(8).
					Radius(barRad).AlignItems(ui.Center)
				if bBar < 0.999 {
					cmdBar.Translate(0, (1-bBar)*10)
				}
				paintComposerChrome(cmdBar, p, cmdBar.FocusWithin(), false, barRad, false)
				cmdBar.Children(func() {
					// Compact Agent Target selector pill
					targetName := cliAgentShortName(s.workbench.cliAgent, zh)
					agentBtnLbl := "Target Agent: " + cliAgentDisplayName(s.workbench.cliAgent, zh)
					if zh {
						agentBtnLbl = "目标 Agent：" + cliAgentDisplayName(s.workbench.cliAgent, zh)
					}
					agentBtn := ui.ButtonBase(c.Key("cli-agent-target-btn")).Label(agentBtnLbl).
						Height(32).Padding(0, 9).Gap(6).Radius(8).AlignItems(ui.Center).Shrink(0).
						Background(p.SurfaceRaised).Border(1, p.BorderSubtle).Cursor(ui.CursorPointer)
					if !reduceMotion {
						agentBtn.Transition(p.Transition)
					}
					if agentBtn.Hovered() || s.workbench.cliAgentMenuOpen {
						agentBtn.Background(p.SurfaceHover).BorderColor(p.BorderStrong)
					}
					agentBtn.Children(func() {
						inner := ui.Row(c).Gap(6).AlignItems(ui.Center)
						if agProg < 0.999 {
							inner.Translate((1-agProg)*5*agDir, 0)
						}
						inner.Children(func() {
							if s.workbench.cliAgent != "shell" {
								runtimeLogo(c, cliLogoID(s.workbench.cliAgent), 14.5)
							} else {
								ui.Icon(c, kubai.Terminal()).FontSize(14).TextColor(p.Accent).Shrink(0)
							}
							ui.Text(c.Key("cli-agent-target-name"), targetName).FontSize(12).FontWeight(600).TextColor(p.Text).SingleLine()
						})
						ui.Icon(c, kubai.ChevronDown()).FontSize(11.5).TextColor(p.TextSubtle).Shrink(0)
					})
					liquidPopover(c, "cli-agent-target-pop", agentBtn, &s.workbench.cliAgentMenuOpen, overlay.Bottom, p, s.themeWave.active, func() {
						ui.Column(c).Width(268).Gap(2).Children(func() {
							hdr := "Target CLI Agent"
							if zh {
								hdr = "选择命令行目标"
							}
							ui.Text(c, hdr).FontSize(11).FontWeight(600).TextColor(p.TextSubtle).Padding(2, 8, 4, 8)
							for _, sp := range specs {
								spec := sp
								sel := s.workbench.cliAgent == spec.key
								row := ui.ButtonBase(c.Key("cli-target-opt-"+spec.key)).Label(spec.name).
									FillWidth().Padding(7, 8).Gap(9).Radius(8).AlignItems(ui.Center).Justify(ui.Start).
									Cursor(ui.CursorPointer)
								if !reduceMotion {
									row.Transition(p.Transition)
								}
								if sel {
									row.Background(p.SidebarRowSelected)
								} else if row.Hovered() {
									row.Background(p.SurfaceHover)
								}
								row.Children(func() {
									if spec.key != "shell" {
										runtimeLogo(c, cliLogoID(spec.key), 15)
									} else {
										ui.Icon(c, kubai.Terminal()).FontSize(14.5).TextColor(p.TextMuted).Shrink(0)
									}
									ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
										ui.Text(c, spec.name).FontSize(12.5).FontWeight(550).TextColor(p.Text).SingleLine().Ellipsis("…")
										ui.Text(c, spec.desc).FontSize(10.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
									})
									if sel {
										ui.Icon(c, kubai.Check()).FontSize(13).TextColor(p.Accent).Shrink(0)
									}
								}).OnClick(func() {
									s.workbench.cliAgent = spec.key
									s.workbench.cliAgentMenuOpen = false
									s.workbench.cliPromptFocus = true
								})
							}
						})
					})

					ui.Box(c).Width(1).Height(18).Background(p.BorderSubtle).Shrink(0)
					ui.Text(c, "›").Font(p.CodeFont).FontSize(15).FontWeight(700).TextColor(p.Accent).Shrink(0)

					ph := fmt.Sprintf("Initial prompt for %s (Enter to launch, or leave empty)…", targetName)
					if zh {
						ph = fmt.Sprintf("输入给 %s 的首条指令回车启动，或留空直接按 Enter 打开终端…", targetName)
					}
					in := glassTextInput(c.Key("cli-compose-input"), p, &s.workbench.cliPromptDraft).
						Placeholder(ph).PlaceholderColor(p.TextSubtle).
						Label("CLI Initial Prompt").Grow(1).MinWidth(0).
						FontSize(13).TextColor(p.Text).FocusRing(false)
					in.OnSubmit(s.submitCLICompose)
					if s.workbench.cliPromptFocus {
						s.workbench.cliPromptFocus = false
						in.Focus()
					}

					if strings.TrimSpace(s.workbench.cliPromptDraft) != "" {
						clrTip := "Clear"
						if zh {
							clrTip = "清空"
						}
						clr := ui.ButtonBase(c.Key("cli-compose-clear")).Label(clrTip).
							Size(22, 22).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer)
						if clr.Hovered() {
							clr.Background(p.SurfaceHover)
						}
						clr.Children(func() {
							ui.Icon(c, kubai.X()).FontSize(11.5).TextColor(p.TextMuted)
						}).OnClick(func() {
							s.workbench.cliPromptDraft = ""
							s.workbench.cliPromptFocus = true
						})
					}

					hasDraft := strings.TrimSpace(s.workbench.cliPromptDraft) != ""
					startLbl := "Open ↵"
					if hasDraft {
						startLbl = "Send ↵"
					}
					if zh {
						if hasDraft {
							startLbl = "发送启动 ↵"
						} else {
							startLbl = "打开终端 ↵"
						}
					}
					lobeBtn(c, p, "cli-compose-launch", startLbl, btnOpts{
						Variant:  action.Primary,
						Size:     ltheme.Small,
						Icon:     kubai.Play(),
						Disabled: !s.connected,
					}).OnClick(s.submitCLICompose)
				})

				// ── Band 3: Spacious Responsive 2×3 1-Click Quick-Launch Grid ──
				gridWrap := ui.Column(c.Key("cli-agent-cards-grid")).FillWidth().Gap(10)
				if bGrid < 0.999 {
					gridWrap.Translate(0, (1-bGrid)*12)
				}
				cols := 3
				if w := content.Bounds().W; w > 0 && w < 660 {
					cols = 2
				}
				gridWrap.Children(func() {
					ui.Row(c).FillWidth().Padding(0, 2).AlignItems(ui.Center).Children(func() {
						secLbl := "Quick Launch · Click any card to open terminal"
						hintLbl := "Ctrl+N New · Ctrl+Shift+D Split"
						if runtime.GOOS == "darwin" {
							hintLbl = "⌘N New · ⌘D Split"
						}
						if zh {
							secLbl = "快速启动 · 点击即开终端"
							if runtime.GOOS == "darwin" {
								hintLbl = "⌘N 新建 · ⌘D 分屏"
							} else {
								hintLbl = "Ctrl+N 新建 · Ctrl+Shift+D 分屏"
							}
						}
						ui.Text(c, secLbl).FontSize(11.5).FontWeight(600).TextColor(p.TextSubtle).SingleLine().Grow(1).MinWidth(0)
						ui.Text(c, hintLbl).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle.Alpha(0.85)).SingleLine().Shrink(0)
					})

					for start := 0; start < len(specs); start += cols {
						end := start + cols
						if end > len(specs) {
							end = len(specs)
						}
						ui.Row(c.Key(fmt.Sprintf("cli-agent-row-%d", start))).FillWidth().Gap(10).Children(func() {
							for _, sp := range specs[start:end] {
								spec := sp
								isTarget := s.workbench.cliAgent == spec.key
								cmdHint := cliAgentCommandHint(spec.key, shellLbl)
								card := ui.ButtonBase(c.Key("cli-pick-agent-" + spec.key)).Label(spec.name).
									Grow(1).Basis(0).MinWidth(0).Padding(13, 14).Gap(8).Radius(11).
									Column().AlignItems(ui.Start).Disabled(!s.connected)
								if !reduceMotion {
									card.Transition(p.Transition)
								}
								if !s.connected {
									card.Opacity(0.55).Cursor(ui.CursorNotAllowed)
								} else {
									card.Cursor(ui.CursorPointer)
								}
								hov := card.Hovered() && s.connected
								switch {
								case hov:
									card.Background(p.SurfaceRaised).Border(1, p.Accent.Alpha(0.55))
								case isTarget:
									card.Background(p.SurfaceRaised.Alpha(0.88)).Border(1, p.Accent.Alpha(0.32))
								default:
									card.Background(p.Surface).Border(1, p.BorderSubtle)
								}
								card.Children(func() {
									ui.Row(c).FillWidth().Gap(9).AlignItems(ui.Center).Children(func() {
										if spec.key != "shell" {
											agentTileBadge(c, cliLogoID(spec.key), p.Dark, 28, isTarget || hov)
										} else {
											icBg := p.SurfaceRaised
											icCol := p.TextMuted
											if hov || isTarget {
												icBg = p.AccentSurface
												icCol = p.Accent
											}
											ui.Box(c).Size(28, 28).Radius(8).Center().Background(icBg).Border(1, p.BorderSubtle).Shrink(0).Children(func() {
												ui.Icon(c, kubai.Terminal()).FontSize(14).TextColor(icCol)
											})
										}
										ui.Row(c).Grow(1).MinWidth(0).Gap(5).AlignItems(ui.Center).Children(func() {
											ui.Text(c, spec.name).FontSize(13).FontWeight(620).TextColor(p.Text).SingleLine().Ellipsis("…")
											if isTarget {
												ui.Box(c).Size(5.5, 5.5).Radius(3).Background(p.Accent).Shrink(0)
											}
										})
										if hov {
											launchCue := "Open ↵"
											if zh {
												launchCue = "打开 ↵"
											}
											ui.Text(c, launchCue).FontSize(10.5).FontWeight(600).TextColor(p.Accent).SingleLine().Shrink(0)
										} else {
											ui.Row(c).Height(19).Padding(0, 6).Radius(5).AlignItems(ui.Center).Shrink(0).
												Background(p.SurfaceRaised).Border(1, p.BorderSubtle).Children(func() {
												ui.Text(c, cmdHint).Font(p.CodeFont).FontSize(10).TextColor(p.TextSubtle).SingleLine()
											})
										}
									})
									ui.Text(c, spec.desc).FontSize(11.5).LineHeight(1.4).TextColor(p.TextMuted).SingleLine().Ellipsis("…")
								}).OnClick(func() {
									s.workbench.cliAgent = spec.key
									s.submitCLICompose()
								})
							}
						})
					}
				})
			})
		})
	})
}

func (s *desktop) cliLaunchpadHostShellPills(c *ui.Context, p palette, zh, reduceMotion bool) {
	cfg := domain.NormalizeCLITerminalConfig(s.cliTerm.draft)

	// Pill 1: Managed Terminal Host Picker (compact low-chrome)
	hostTip := "Managed terminal"
	if zh {
		hostTip = "托管终端"
	}
	hostLbl := s.activeCLIHostLabel()
	hostBtn := ui.ButtonBase(c.Key("cli-host-picker-btn")).Label(hostTip + ": " + hostLbl).
		Height(26).Padding(0, 8).Gap(5).Radius(radiusControl).AlignItems(ui.Center).
		Background(p.Surface).Border(1, p.BorderSubtle).Cursor(ui.CursorPointer)
	if !reduceMotion {
		hostBtn.Transition(p.Transition)
	}
	if hostBtn.Hovered() || s.workbench.cliHostMenuOpen {
		hostBtn.Background(p.SurfaceHover).BorderColor(p.BorderStrong)
	}
	hostBtn.Children(func() {
		ui.Icon(c, kubai.AppWindow()).FontSize(11.5).TextColor(p.IconMuted).Shrink(0)
		ui.Text(c.Key("cli-host-pill-val"), hostLbl).FontSize(11.5).FontWeight(550).TextColor(p.TextMuted).SingleLine()
		ui.Icon(c, kubai.ChevronDown()).FontSize(11).TextColor(p.TextSubtle).Shrink(0)
	})
	liquidPopover(c, "cli-host-picker-pop", hostBtn, &s.workbench.cliHostMenuOpen, overlay.Bottom, p, s.themeWave.active, func() {
		ui.Column(c).Width(292).Gap(3).Children(func() {
			hdr := "Select managed terminal program"
			if zh {
				hdr = "选择托管启动终端程序"
			}
			ui.Text(c, hdr).FontSize(11.5).FontWeight(600).TextColor(p.TextSubtle).Padding(2, 8, 4, 8)
			ui.Scroll(c.Key("cli-host-pop-scroll")).MaxHeight(250).FillWidth().Padding(0, scrollbarCompactGutter, 0, 0).ScrollbarInsets(2, 0, 2, 0).Children(func() {
				ui.Column(c).FillWidth().Gap(2).Children(func() {
					for _, hOpt := range s.cliTerm.caps.Hosts {
						h := hOpt
						sel := cfg.Host == h.ID
						unavailable := !cliHostSelectable(h)
						dimmed := unavailable && !sel
						name := h.Name
						if zh && h.NameZH != "" {
							name = h.NameZH
						}
						row := ui.ButtonBase(c.Key("cli-pop-host-"+h.ID)).Label(name).
							FillWidth().Padding(7, 8).Gap(8).Radius(8).AlignItems(ui.Center).Justify(ui.Start).
							Disabled(dimmed)
						if dimmed {
							row.Cursor(ui.CursorNotAllowed).Opacity(0.56)
						} else {
							row.Cursor(ui.CursorPointer)
						}
						if sel {
							row.Background(p.SidebarRowSelected)
						} else if !dimmed && row.Hovered() {
							row.Background(p.SurfaceHover)
						}
						row.Children(func() {
							dotCol := p.Success
							txtCol := p.Text
							if h.ID == domain.CLITermHostBuiltin {
								dotCol = p.Accent
							} else if dimmed {
								dotCol = p.TextSubtle
								txtCol = p.TextSubtle
							}
							ui.Box(c).Size(6, 6).Radius(3).Background(dotCol).Shrink(0)
							ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
								ui.Text(c, name).FontSize(12).FontWeight(520).TextColor(txtCol).SingleLine().Ellipsis("…")
								if h.Path != "" && h.Path != "embedded" {
									ui.Text(c, h.Path).Font(p.CodeFont).FontSize(10).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
								}
							})
							if sel {
								ui.Icon(c, kubai.Check()).FontSize(13).TextColor(p.Accent).Shrink(0)
							} else if unavailable {
								lbl := "Not found"
								if zh {
									lbl = "未安装"
								}
								ui.Text(c, lbl).FontSize(10).TextColor(p.TextSubtle).SingleLine().Shrink(0)
							}
						}).OnClick(func() {
							if unavailable {
								return
							}
							s.workbench.cliHostMenuOpen = false
							if h.ID == domain.CLITermHostCustom {
								next := s.cliTerm.draft
								next.Host = domain.CLITermHostCustom
								s.cliTerm.draft = domain.NormalizeCLITerminalConfig(next)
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

	// Pill 2: Shell Picker (compact low-chrome)
	shellTip := "Launch shell"
	if zh {
		shellTip = "启动 Shell"
	}
	shellLbl := s.activeCLIShellLabel()
	shellBtn := ui.ButtonBase(c.Key("cli-shell-picker-btn")).Label(shellTip + ": " + shellLbl).
		Height(26).Padding(0, 8).Gap(5).Radius(radiusControl).AlignItems(ui.Center).
		Background(p.Surface).Border(1, p.BorderSubtle).Cursor(ui.CursorPointer)
	if !reduceMotion {
		shellBtn.Transition(p.Transition)
	}
	if shellBtn.Hovered() || s.workbench.cliShellMenuOpen {
		shellBtn.Background(p.SurfaceHover).BorderColor(p.BorderStrong)
	}
	shellBtn.Children(func() {
		ui.Icon(c, kubai.Terminal()).FontSize(11.5).TextColor(p.IconMuted).Shrink(0)
		ui.Text(c.Key("cli-shell-pill-val"), shellLbl).Font(p.CodeFont).FontSize(11).FontWeight(550).TextColor(p.TextMuted).SingleLine()
		ui.Icon(c, kubai.ChevronDown()).FontSize(11).TextColor(p.TextSubtle).Shrink(0)
	})
	liquidPopover(c, "cli-shell-picker-pop", shellBtn, &s.workbench.cliShellMenuOpen, overlay.Bottom, p, s.themeWave.active, func() {
		ui.Column(c).Width(272).Gap(3).Children(func() {
			hdr := "Select launch shell"
			if zh {
				hdr = "选择终端启动 Shell"
			}
			ui.Text(c, hdr).FontSize(11.5).FontWeight(600).TextColor(p.TextSubtle).Padding(2, 8, 4, 8)
			ui.Scroll(c.Key("cli-shell-pop-scroll")).MaxHeight(250).FillWidth().Padding(0, scrollbarCompactGutter, 0, 0).ScrollbarInsets(2, 0, 2, 0).Children(func() {
				ui.Column(c).FillWidth().Gap(2).Children(func() {
					for _, shOpt := range s.cliTerm.caps.Shells {
						sh := shOpt
						sel := cfg.Shell == sh.ID
						unavailable := !cliShellSelectable(sh)
						dimmed := unavailable && !sel
						name := sh.Name
						if zh && sh.NameZH != "" {
							name = sh.NameZH
						}
						row := ui.ButtonBase(c.Key("cli-pop-shell-"+sh.ID)).Label(name).
							FillWidth().Padding(7, 8).Gap(8).Radius(8).AlignItems(ui.Center).Justify(ui.Start).
							Disabled(dimmed)
						if dimmed {
							row.Cursor(ui.CursorNotAllowed).Opacity(0.56)
						} else {
							row.Cursor(ui.CursorPointer)
						}
						if sel {
							row.Background(p.SidebarRowSelected)
						} else if !dimmed && row.Hovered() {
							row.Background(p.SurfaceHover)
						}
						row.Children(func() {
							dotCol := p.Success
							txtCol := p.Text
							if dimmed {
								dotCol = p.TextSubtle
								txtCol = p.TextSubtle
							} else if sel {
								dotCol = p.Accent
							}
							ui.Box(c).Size(6, 6).Radius(3).Background(dotCol).Shrink(0)
							ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
								ui.Text(c, name).FontSize(12).FontWeight(520).TextColor(txtCol).SingleLine().Ellipsis("…")
								if sh.Path != "" {
									ui.Text(c, sh.Path).Font(p.CodeFont).FontSize(10).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
								}
							})
							if sel {
								ui.Icon(c, kubai.Check()).FontSize(13).TextColor(p.Accent).Shrink(0)
							} else if unavailable {
								lbl := "Not found"
								if zh {
									lbl = "未安装"
								}
								ui.Text(c, lbl).FontSize(10).TextColor(p.TextSubtle).SingleLine().Shrink(0)
							}
						}).OnClick(func() {
							if unavailable {
								return
							}
							s.workbench.cliShellMenuOpen = false
							if sh.ID == domain.CLIShellCustom {
								next := s.cliTerm.draft
								next.Shell = domain.CLIShellCustom
								s.cliTerm.draft = domain.NormalizeCLITerminalConfig(next)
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

	// Compact icon trigger for full CLI Terminal Settings (Tab 9)
	cfgLbl := "CLI terminal settings"
	if zh {
		cfgLbl = "终端与 Shell 设置"
	}
	cfgBtn := ui.ButtonBase(c.Key("cli-open-term-settings")).Label(cfgLbl).
		Size(26, 26).Radius(7).Center().Shrink(0).
		Background(ui.Transparent).Border(1, p.BorderSubtle).Cursor(ui.CursorPointer)
	if !reduceMotion {
		cfgBtn.Transition(p.Transition)
	}
	cfgFg := p.IconMuted
	if cfgBtn.Hovered() {
		cfgBtn.Background(p.SurfaceHover).BorderColor(p.Border)
		cfgFg = p.Text
	}
	cfgBtn.Children(func() {
		ui.Icon(c, kubai.SlidersHorizontal()).FontSize(12).TextColor(cfgFg)
	}).OnClick(func() {
		s.openSettings(9, "")
	})
	if !cfgBtn.Focused() {
		overlay.Tooltip(c, cfgBtn, cfgLbl, overlay.TooltipProps{})
	}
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
	projID := s.activeBoardProjectID()

	if s.writes == nil {
		s.workbench.dagGoalDraft = ""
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
		s.setWorkbenchMode(workbenchCLI)
		return
	}

	s.workbench.dagLaunching = true
	var res app.BoardLaunchResult
	s.call("board.launch_dag", app.BoardLaunchDAGParams{
		Colors:    s.prefs.TerminalAppearance.resolve(s.framePalette).defaultColors(),
		ProjectID: projID,
		Template:  tpl,
		Runtime:   rt,
		Goal:      goal,
	}, &res, func(err error) {
		s.workbench.dagLaunching = false
		if err == nil {
			s.workbench.dagGoalDraft = ""
			s.workbench.boardState.Items = append([]app.BoardItem{res.Item}, s.workbench.boardState.Items...)
			s.workbench.composingCLI = false
			s.workbench.lastSeenSpawnBlk = res.Tab.BlockID
			s.workbench.activeBlockID = res.Tab.BlockID
			s.setWorkbenchMode(workbenchCLI)
		}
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

// dagWorkflowStage renders the 100% native GPU-drawn DAG Workflow Orchestrator & Node Plugin Studio
// with zero WebView dependencies and a single consolidated Atelier top bar.
func (s *desktop) dagWorkflowStage(c *ui.Context, p palette, nativeReveal float32) {
	s.ensureDAGLoaded()
	if s.workbench.dagLeadAgent == "" {
		s.workbench.dagLeadAgent = "claude"
	}
	zh := s.isZH()
	reduceMotion := s.reduceMotion(c)
	pr3Tr := pr3ElementTransition(p, reduceMotion)
	d := &s.workbench.dag

	ui.Column(c.Key("wb-dag-workflow-stage")).Fill().MinWidth(0).MinHeight(0).Children(func() {
		toolbar := ui.Row(c.Key("dag-single-topbar")).FillWidth().Height(48).Padding(0, 14).Gap(8).AlignItems(ui.Center).Shrink(0).
			Background(p.Toolbar).BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle)
		applyDirectionalReveal(toolbar, nativeReveal, -1, true, 12, 0)
		toolbar.Children(func() {
			s.workbenchBackButton(c, p, "dag-exit-back")
			ui.Box(c).Width(1).Height(16).Background(p.BorderSubtle).Shrink(0)

			ui.Box(c).Size(24, 24).Radius(7).Center().Shrink(0).
				Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.28)).Children(func() {
				ui.Icon(c, kubai.GitFork()).FontSize(13.5).TextColor(p.Accent)
			})

			// Liquid Glass Elastic Studio Mode Switch: [模板编辑器 | 节点编辑器]
			s.renderDAGStudioSubTabSwitch(c, p, zh, reduceMotion)

			if s.workbench.dagSubTab == 1 {
				subHint := "Declarative Node Plugin Studio · nodes/<id>/node.json"
				backTpl := "Back to Canvas →"
				if zh {
					subHint = "声明式节点插件工作台 · 定义端口、沙盒规则、配置表单与脚本/Prompt"
					backTpl = "去模板画布组装 →"
				}
				ui.Text(c, subHint).FontSize(11.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
				s.ghLiquidPillBtn(c, p, "dag-node-to-tpl", backTpl, kubai.GitFork(), false, true, false).
					OnClick(func() { s.workbench.dagSubTab = 0 })
				return
			}

			// 1. Workflow Template / Custom Workflow Dropdown Button
			curTplLbl := strings.TrimSpace(d.workflow.Name)
			if curTplLbl == "" {
				curTplLbl = dagTemplateDisplayLabel(s.workbench.dagTemplate, zh)
			}
			tplBtn := ui.ButtonBase(c.Key("dag-tpl-dropdown")).Label(curTplLbl).
				Height(28).Padding(0, 9).Gap(5).Radius(radiusControl).AlignItems(ui.Center).Shrink(0).
				Background(p.Surface).Border(1, p.Border).Cursor(ui.CursorPointer).Transition(pr3Tr)
			if tplBtn.Hovered() || s.workbench.dagTplMenuOpen {
				tplBtn.Background(p.SurfaceHover).BorderColor(p.Accent.Alpha(0.55))
			}
			tplBtn.Children(func() {
				ui.Icon(c, kubai.Layers()).FontSize(12).TextColor(p.Accent).Shrink(0)
				ui.Text(c, curTplLbl).FontSize(12).FontWeight(590).TextColor(p.Text).SingleLine().Ellipsis("…").MaxWidth(176)
				ui.Icon(c, kubai.ChevronDown()).FontSize(11.5).TextColor(p.TextSubtle).Shrink(0)
			}).OnClick(func() {
				s.workbench.dagTplMenuOpen = !s.workbench.dagTplMenuOpen
			})
			ui.PopoverBase(c.Key("dag-tpl-dropdown-pop"), tplBtn, &s.workbench.dagTplMenuOpen, func(panel ui.Element) {
				panel.AttachTo(tplBtn, ui.AnchorBottomStart, ui.AnchorTopStart).Margin(6, 0, 0, 0).AttachedOrigin()
				styleLiquidMenuPanel(panel, p, s.themeWave.active)
				panel.Children(func() {
					ui.Column(c).MinWidth(248).Gap(2).Children(func() {
						if len(d.workflows) == 0 {
							emptyHint := "No saved workflows yet"
							if zh {
								emptyHint = "暂无已保存工作流"
							}
							ui.Text(c, emptyHint).FontSize(11).TextColor(p.TextSubtle).Padding(4, 10)
						} else {
							for _, wf := range d.workflows {
								w := wf
								delClicked := false
								ic := kubai.GitFork()
								if s.workbench.dagTemplate == w.ID {
									ic = kubai.Check()
								}
								row := ui.ButtonBase(c.Key("dag-tpl-opt-" + w.ID)).Label(w.Name).
									FillWidth().Height(30).Padding(0, 6, 0, 10).Gap(8).Radius(radiusMenuRow).
									AlignItems(ui.Center).Cursor(ui.CursorPointer).Transition(pr3Tr)
								if row.Hovered() {
									row.Background(p.SurfaceHover)
								}
								row.Children(func() {
									ui.Icon(c, ic).FontSize(13).TextColor(p.IconMuted).Shrink(0)
									ui.Text(c, w.Name).FontSize(12).FontWeight(540).TextColor(p.Text).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
									delTip := "Delete workflow"
									if zh {
										delTip = "删除工作流"
									}
									delBtn := ui.ButtonBase(c.Key("dag-tpl-del-" + w.ID)).Label(delTip).
										Size(20, 20).Radius(5).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(pr3Tr)
									delFg := p.TextSubtle.Alpha(0.55)
									if delBtn.Hovered() {
										delBtn.Background(p.DangerSurface)
										delFg = p.Danger
									}
									delBtn.Children(func() {
										ui.Icon(c, kubai.X()).FontSize(11).TextColor(delFg)
									})
									if delBtn.Clicked() {
										delClicked = true
										s.deleteDAGWorkflowByID(w.ID)
									}
								})
								if row.Clicked() && !delClicked {
									s.workbench.dagTplMenuOpen = false
									s.loadDAGStudioTemplate(w.ID)
								}
							}
						}
						ui.Box(c).FillWidth().Height(1).Margin(4, 6).Background(p.BorderSubtle)
						newCustomLbl := "+ New Blank Workflow"
						if zh {
							newCustomLbl = "+ 新建空白自定义工作流"
						}
						newRow := ui.ButtonBase(c.Key("dag-tpl-new-custom"))
						renderLiquidMenuItem(c, newRow, overlay.MenuItem{Key: "new", Label: newCustomLbl, Icon: kubai.Plus()}, p)
						newRow.OnClick(func() {
							s.workbench.dagTplMenuOpen = false
							s.createBlankDAGWorkflow()
						})
						ui.Box(c).FillWidth().Height(1).Margin(4, 6).Background(p.BorderSubtle)
						presetHdr := "Starter Presets"
						if zh {
							presetHdr = "从预设模板开始"
						}
						ui.Text(c, presetHdr).FontSize(10.5).FontWeight(600).TextColor(p.TextSubtle).Padding(2, 10, 2, 10)
						for _, key := range []string{"pr_merge", "bug_fix", "feature"} {
							k := key
							lbl := dagTemplateDisplayLabel(k, zh)
							it := overlay.MenuItem{Key: "preset-" + k, Label: lbl, Icon: kubai.Layers()}
							if s.workbench.dagTemplate == k {
								it.Icon = kubai.Check()
							}
							row := ui.ButtonBase(c.Key("dag-tpl-preset-" + k))
							renderLiquidMenuItem(c, row, it, p)
							row.OnClick(func() {
								s.workbench.dagTplMenuOpen = false
								s.loadDAGStudioTemplate(k)
							})
						}
					})
				})
			})

			// 1.5 Live / Recent DAG Runs Dropdown (T9.1) + Untrusted Packages Trigger (T9.3)
			s.renderDAGRunsDropdown(c, p, zh)
			s.renderDAGUntrustedPill(c, p, zh)

			// 2. Lead Agent Dropdown Button
			leadName := dagLeadShortName(s.workbench.dagLeadAgent)
			agBtn := ui.ButtonBase(c.Key("dag-agent-dropdown")).Label(leadName).
				Height(28).Padding(0, 9).Gap(5).Radius(radiusControl).AlignItems(ui.Center).Shrink(0).
				Background(p.Surface).Border(1, p.Border).Cursor(ui.CursorPointer).Transition(pr3Tr)
			if agBtn.Hovered() || s.workbench.dagAgentMenuOpen {
				agBtn.Background(p.SurfaceHover).BorderColor(p.Accent.Alpha(0.55))
			}
			agBtn.Children(func() {
				runtimeLogo(c, cliLogoID(s.workbench.dagLeadAgent), 12.5)
				ui.Text(c, leadName).FontSize(12).FontWeight(580).TextColor(p.Text).SingleLine()
				ui.Icon(c, kubai.ChevronDown()).FontSize(11.5).TextColor(p.TextSubtle).Shrink(0)
			}).OnClick(func() {
				s.workbench.dagAgentMenuOpen = !s.workbench.dagAgentMenuOpen
			})
			ui.PopoverBase(c.Key("dag-agent-dropdown-pop"), agBtn, &s.workbench.dagAgentMenuOpen, func(panel ui.Element) {
				panel.AttachTo(agBtn, ui.AnchorBottomStart, ui.AnchorTopStart).Margin(6, 0, 0, 0).AttachedOrigin()
				styleLiquidMenuPanel(panel, p, s.themeWave.active)
				panel.Children(func() {
					ui.Column(c).MinWidth(196).Gap(2).Children(func() {
						for _, opt := range []struct{ key, name string }{
							{"claude", "Claude Code"},
							{"codex", "OpenAI Codex"},
							{"agy", "Antigravity (AGY)"},
							{"pi", "Pi"},
							{"dim", "DimAgent"},
						} {
							o := opt
							ic := kubai.Bot()
							if s.workbench.dagLeadAgent == o.key {
								ic = kubai.Check()
							}
							row := ui.ButtonBase(c.Key("dag-agent-opt-" + o.key))
							renderLiquidMenuItem(c, row, overlay.MenuItem{Key: o.key, Label: o.name, Icon: ic}, p)
							row.OnClick(func() {
								s.workbench.dagLeadAgent = o.key
								s.workbench.dagAgentMenuOpen = false
							})
						}
					})
				})
			})

			// 3. Inline Workflow Goal Input
			goalPH := "Enter goal to run workflow (leave empty for template default)…"
			startLbl := "Run Flow"
			runJudgeLbl := "Test Gate"
			if zh {
				goalPH = "输入任务目标回车启动主管执行（留空使用模板默认目标）…"
				startLbl = "启动编排"
				runJudgeLbl = "试跑门禁"
			}
			inBox := ui.Row(c).Grow(1).MinWidth(110).Height(29).Padding(0, 10).Gap(6).AlignItems(ui.Center)
			styleGlassField(inBox, p, false)
			inBox.Children(func() {
				ui.Icon(c, kubai.Terminal()).FontSize(12).TextColor(p.TextSubtle).Shrink(0)
				glassTextInput(c.Key("dag-goal-input"), p, &s.workbench.dagGoalDraft).
					Placeholder(goalPH).PlaceholderColor(p.TextSubtle).
					Label("DAG Workflow Goal").Grow(1).MinWidth(0).FontSize(12).TextColor(p.Text).FocusRing(false).
					OnSubmit(s.launchDAGWithLeadAgent)
			})

			// 4. Direct Headless DAG Engine CTA + Legacy Lead Agent Launch + mude-1.0 Gate Test
			runDAGLbl := "Run DAG"
			if zh {
				runDAGLbl = "运行 DAG"
			}
			s.ghLiquidPillBtn(c, p, "dag-run-headless-btn", runDAGLbl, kubai.Play(), d.startingDAGRun, true, false).
				Disabled(!s.connected || d.startingDAGRun).
				OnClick(s.startHeadlessDAGRun)

			runBtn := ui.ButtonBase(c.Key("dag-launch-lead-btn")).Label(startLbl).
				Height(28).Padding(0, 11).Gap(5).Radius(8).AlignItems(ui.Center).Shrink(0).
				Disabled(!s.connected || s.workbench.dagLaunching).Transition(p.Transition)
			if !s.connected || s.workbench.dagLaunching {
				runBtn.Opacity(0.48).Cursor(ui.CursorNotAllowed)
			} else {
				runBtn.Cursor(ui.CursorPointer)
			}
			runHov := runBtn.Hovered()
			runBtn.Draw(func(pt *ui.Painter, r ui.Rect) {
				drawAtelierPrimaryCTA(pt, r, p, 8, runHov)
			})
			ctaFg := ui.Hex("#FFFFFF")
			if p.Dark {
				ctaFg = p.Text
			}
			runBtn.Children(func() {
				ui.Icon(c, kubai.Play()).FontSize(12).TextColor(ctaFg).Shrink(0)
				ui.Text(c, startLbl).FontSize(12).FontWeight(600).TextColor(ctaFg).SingleLine()
			}).OnClick(s.launchDAGWithLeadAgent)

			s.ghLiquidPillBtn(c, p, "dag-run-judge", runJudgeLbl, kubai.Sparkles(), s.workbench.judgeRunning, false, false).
				Disabled(!s.connected || s.workbench.judgeRunning).
				OnClick(func() {
					if s.writes == nil {
						return
					}
					s.workbench.judgeRunning = true
					s.workbench.judgeErr = ""
					var out app.JudgeWorkflowResult
					s.call("judge.run_demo", struct{}{}, &out, func(err error) {
						s.workbench.judgeRunning = false
						if err != nil {
							return
						}
						s.workbench.judgeResult = &out
					})
				})
		})

		if s.workbench.judgeErr != "" {
			s.pushErrorToast(s.workbench.judgeErr)
			s.workbench.judgeErr = ""
		}
		if res := s.workbench.judgeResult; res != nil {
			ui.Column(c.Key("dag-judge-trace-banner")).FillWidth().Padding(10, 16).Gap(6).Shrink(0).
				Background(p.SurfaceRaised).BorderWidth(0, 0, 1, 0).BorderColor(p.Border).Children(func() {
				ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
					display.Tag(c, fmt.Sprintf("%s · %dms", res.Model, res.TotalMs), display.TagProps{Color: display.TagSuccess, Size: ltheme.Small})
					ui.Text(c, fmt.Sprintf("最终路由结论: %s", res.FinalOutcome)).FontSize(12).FontWeight(620).TextColor(p.Text)
					ui.Spacer(c)
					cls := ui.ButtonBase(c.Key("dag-judge-close")).Label("Dismiss").Size(20, 20).Radius(5).Center().Cursor(ui.CursorPointer)
					cls.Children(func() { ui.Icon(c, kubai.X()).FontSize(11).TextColor(p.TextSubtle) }).
						OnClick(func() { s.workbench.judgeResult = nil })
				})
				for _, st := range res.Steps {
					step := st
					ui.Row(c.Key("judge-step-" + step.StepID)).FillWidth().Padding(5, 10).Gap(10).Radius(7).
						AlignItems(ui.Center).Background(p.Surface).Border(1, p.BorderSubtle).Children(func() {
						ui.Text(c, step.Title).FontSize(12).FontWeight(600).TextColor(p.Text).Shrink(0)
						ui.Text(c, step.Scenario).FontSize(11.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
						ui.Text(c, fmt.Sprintf("→ %s · %dms", step.RouteReason, step.LatencyMs)).
							Font(p.CodeFont).FontSize(11).FontWeight(600).TextColor(p.Accent).SingleLine().Shrink(0)
					})
				}
			})
		}

		// ── 100% Native GPU Body (Zero WebView) ──
		if s.workbench.dagSubTab == 1 {
			s.renderNativeDAGNodeStudio(c, p)
			return
		}
		s.renderNativeDAGTemplateStudio(c, p)
	})
}

func (s *desktop) renderDAGStudioSubTabSwitch(c *ui.Context, p palette, zh, reduceMotion bool) {
	tabs := []struct {
		idx   int
		key   string
		label string
		icon  *ui.SVG
	}{
		{0, "tpl", "Template Editor", kubai.GitFork()},
		{1, "nodes", "Node Editor", kubai.Blocks()},
	}
	if zh {
		tabs[0].label = "模板编辑器"
		tabs[1].label = "节点编辑器"
	}
	bg, border := glassChoiceTrackColors(p)
	track := ui.Row(c.Key("dag-studio-tabs")).Role(ui.RoleTabList).FocusGroup(ui.Horizontal).Padding(2.5).Gap(2).Radius(radiusPill).Shrink(0).
		Background(bg).Border(1, border)
	var pillItems []elasticPillItem
	var glide bool
	paintPill := func(pt *ui.Painter, pr ui.Rect, alpha float32) {
		paintLiquidActivePill(pt, pr, pr.H/2, p, alpha)
	}
	track.Children(func() {
		for _, tb := range tabs {
			opt := tb
			active := s.workbench.dagSubTab == opt.idx
			btn := ui.ButtonBase(c.Key("dag-subtab-"+opt.key)).Role(ui.RoleTab).Label(opt.label).AccessSelected(active).
				Height(24).Padding(0, 9).Gap(5).Radius(radiusPill).AlignItems(ui.Center).
				Border(1, ui.Transparent).Cursor(ui.CursorPointer)
			applyGlassButtonMotion(btn, p, reduceMotion, false)
			pillItems = append(pillItems, elasticPillItem{Key: opt.key, El: btn})
			fg := p.TextMuted
			fw := 510
			if active {
				paintElasticPillFallback(btn, &glide, 0, paintPill)
				fg = p.Text
				fw = 600
			} else if btn.Hovered() {
				btn.Background(settingsGlassHoverBg(p))
				fg = p.Text
			}
			btn.Children(func() {
				icCol := p.IconMuted
				if active {
					icCol = p.Accent
				}
				ui.Icon(c, opt.icon).FontSize(12).TextColor(icCol).Shrink(0)
				ui.Text(c, opt.label).FontSize(11.5).FontWeight(fw).TextColor(fg).SingleLine()
			}).OnClick(func() {
				s.workbench.dagSubTab = opt.idx
			})
		}
	})
	activeKey := "tpl"
	if s.workbench.dagSubTab == 1 {
		activeKey = "nodes"
	}
	snap := attachElasticPill(track, "dag-studio-tabs-pill", activeKey, pillItems, elasticPillOpts{
		Axis:            elasticPillHorizontal,
		MaxCrossSqueeze: 0.14,
		ReduceMotion:    reduceMotion,
		Instant:         p.Transition.Duration < 0 || s.themeWave.active,
	}, paintPill)
	glide = snap.Active
}
