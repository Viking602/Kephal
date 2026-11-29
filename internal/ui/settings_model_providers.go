package ui

import (
	"fmt"
	"slices"
	"strconv"
	"strings"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/field"
	"github.com/lobehub/lobe-mygo/pkg/overlay"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"

	"vortex/internal/app"
	"vortex/internal/domain"
	agent "vortex/internal/runtime"
	"vortex/internal/ui/kubai"
)

const builtinCodexProviderID = "__builtin_codex__"

type modelProvidersUIState struct {
	selectedID     string
	presetPicker   bool // legacy alias kept in sync with wizardOpen for tests
	wizardOpen     bool
	wizardStep     int // 1 = Choose provider, 2 = Connect & test, 3 = Choose models
	wizDraft       domain.CustomModelProvider
	wizShowKey     bool
	wizTestResult  *app.TestProviderConnectionResult
	wizFetching    bool
	wizFetchErr    string
	wizModelFilter string
	showAPIKey     bool
	testing        bool
	testResult     *app.TestProviderConnectionResult
	newModelID     string
	newModelName   string
	newModelCtx    string
	newModelReason bool
	newModelVision bool
	newModelAgents []string
	fetching       bool
	fetchErr       string
	fetched        []domain.CustomModelEntry
	fetchFilter    string
	codexHostAuth  *agent.AccountInfo

	agentFilter    string
	providerSearch string
	modelFilter    string
	manualAddOpen  bool

	magpieStatus    *app.MagpieStatus
	magpieDetecting bool
	magpieProbed    bool
}

func (s *desktop) modelProvidersNavBadge() string {
	n := 0
	for _, p := range s.runtimeSettings.ModelProviders {
		if p.Enabled {
			n++
		}
	}
	if n > 0 {
		return strconv.Itoa(n)
	}
	return ""
}

func (s *desktop) modelProvidersTabTitle() string {
	return s.tr("Model Providers")
}

func (s *desktop) resolvedCodexHostAccount() *agent.AccountInfo {
	if s.mp.codexHostAuth != nil && s.mp.codexHostAuth.LoggedIn {
		return s.mp.codexHostAuth
	}
	if s.probes != nil && s.probes["codex"].Account != nil && s.probes["codex"].Account.LoggedIn {
		return s.probes["codex"].Account
	}
	return s.mp.codexHostAuth
}

func (s *desktop) detectedNativeCodexModels() []domain.ModelInfo {
	if s.probes != nil {
		if native := agent.FilterNativeCodexModels(s.probes["codex"].Models); len(native) > 0 {
			return native
		}
	}
	if acc := s.resolvedCodexHostAccount(); acc != nil && acc.LoggedIn {
		return agent.FallbackCodexModelsForPi()
	}
	return nil
}

func codexSyncedRuntimeIDs() []string {
	var ids []string
	for _, desc := range domain.CustomProviderRuntimes() {
		if desc.Capabilities.CustomProviders != nil && desc.Capabilities.CustomProviders.SupportsCodexSync {
			ids = append(ids, desc.ID)
		}
	}
	return ids
}

func (s *desktop) codexSyncedRuntimeNames() []string {
	ids := codexSyncedRuntimeIDs()
	names := make([]string, 0, len(ids))
	for _, id := range ids {
		names = append(names, runtimeName(id))
	}
	return names
}

// Tab 10: Capability-Driven Multi-Agent Model Providers Studio & 3-Step Add Provider Wizard
func (s *desktop) settingsModelProvidersPage(c *ui.Context, p palette, narrow bool) {
	s.ensureSettingsInit()
	if s.connected && s.ctx != nil && !s.mp.magpieProbed && !s.mp.magpieDetecting {
		s.detectLocalMagpieAsync()
	}
	if s.mp.presetPicker && !s.mp.wizardOpen {
		s.openAddProviderWizard()
	}

	s.settingsPageHeader(c, p,
		s.tr("Model Providers"),
		s.tr("Add custom model providers, fetch or configure models, and assign them dynamically across compatible agents."),
		func() {
			if s.mp.wizardOpen {
				settingsGlassButton(c, p, "mp-close-wizard-top", s.tr("Close"), kubai.X(), true, false, false, func() {
					s.closeAddProviderWizard()
				})
				return
			}
			lobeBtn(c, p, "mp-add-provider-btn", s.tr("Add provider"), btnOpts{
				Variant: action.Primary,
				Size:    ltheme.Small,
				Icon:    kubai.Plus(),
			}).OnClick(func() {
				s.openAddProviderWizard()
			})
		},
	)

	if s.mp.wizardOpen {
		s.settingsAddProviderWizard(c, p, narrow)
		return
	}

	providers := s.settingsDraft.ModelProviders
	selectedIdx := s.ensureSelectedModelProvider(providers)

	// Top uniform agent compatibility & filter strip (scales dynamically across all eligible registered runtimes).
	s.settingsAgentCompatStrip(c, p, providers, narrow)

	if narrow {
		ui.Column(c.Key("mp-workbench-narrow")).FillWidth().Gap(12).Children(func() {
			s.settingsProviderRail(c, p, providers, selectedIdx)
			if s.mp.selectedID == builtinCodexProviderID {
				s.settingsBuiltinCodexDetail(c, p, narrow)
			} else if selectedIdx >= 0 && selectedIdx < len(providers) {
				s.settingsProviderDetailEditor(c, p, selectedIdx, true)
			}
		})
		return
	}

	ui.Row(c.Key("mp-workbench")).FillWidth().Gap(14).AlignItems(ui.Start).Children(func() {
		ui.Column(c).Width(268).Shrink(0).Children(func() {
			s.settingsProviderRail(c, p, providers, selectedIdx)
		})
		ui.Column(c).Grow(1).MinWidth(0).Children(func() {
			if s.mp.selectedID == builtinCodexProviderID {
				s.settingsBuiltinCodexDetail(c, p, false)
			} else if selectedIdx >= 0 && selectedIdx < len(providers) {
				s.settingsProviderDetailEditor(c, p, selectedIdx, false)
			}
		})
	})
}

func (s *desktop) countCustomModelsForRuntime(providers []domain.CustomModelProvider, rt string) int {
	n := 0
	for _, prov := range providers {
		n += len(prov.Clone().EnabledModelsForRuntime(rt))
	}
	return n
}

func providerConfigModeLabel(s *desktop, mode domain.ProviderConfigMode) string {
	switch mode {
	case domain.ProviderConfigModelsJSON:
		return s.tr("models.json Isolation")
	case domain.ProviderConfigTOMLProvider:
		return s.tr("TOML · Auto Bridge")
	case domain.ProviderConfigRPCSession:
		return s.tr("RPC Session Direct")
	case domain.ProviderConfigEnvOverride:
		return s.tr("Session Env Override")
	default:
		return s.tr("Custom Config")
	}
}

func (s *desktop) settingsAgentCompatStrip(c *ui.Context, p palette, providers []domain.CustomModelProvider, narrow bool) {
	eligible := domain.CustomProviderRuntimes()
	if len(eligible) == 0 {
		return
	}
	if s.mp.agentFilter != "" && !domain.IsCustomProviderEligibleRuntime(s.mp.agentFilter) {
		s.mp.agentFilter = ""
	}

	cols := min(len(eligible), 4)
	if narrow {
		cols = min(len(eligible), 2)
	}

	ui.Column(c.Key("mp-agent-compat-section")).FillWidth().Gap(7).Children(func() {
		ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Children(func() {
			ui.Text(c, s.tr("Agent compatibility")).FontSize(12).FontWeight(600).TextColor(p.TextSubtle)
			ui.Spacer(c)
			if s.mp.agentFilter != "" {
				clr := ui.ButtonBase(c.Key("mp-agent-filter-clear")).Label(s.tr("Clear filter")).
					Height(22).Padding(0, 8).Gap(4).Radius(999).AlignItems(ui.Center).Cursor(ui.CursorPointer)
				if clr.Hovered() {
					clr.Background(settingsGlassHoverBg(p)).Border(1, p.Border)
				} else {
					clr.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.35))
				}
				clr.Children(func() {
					ui.Icon(c, kubai.X()).FontSize(10.5).TextColor(p.Accent)
					ui.Text(c, s.tr("Clear filter")).FontSize(11).FontWeight(560).TextColor(p.Accent).SingleLine()
				}).OnClick(func() {
					s.mp.agentFilter = ""
				})
			}
		})

		ui.Column(c.Key("mp-agent-compat-grid")).FillWidth().Gap(8).Children(func() {
			for rowStart := 0; rowStart < len(eligible); rowStart += cols {
				rowEnd := min(rowStart+cols, len(eligible))
				ui.Row(c.Key(fmt.Sprintf("mp-agent-compat-row-%d", rowStart/cols))).FillWidth().Gap(8).Children(func() {
					for _, desc := range eligible[rowStart:rowEnd] {
						rtID := desc.ID
						cap := desc.Capabilities.CustomProviders
						selected := strings.EqualFold(s.mp.agentFilter, rtID)
						spec := agentColors(rtID, p.Dark)
						cnt := s.countCustomModelsForRuntime(providers, rtID)

						card := ui.ButtonBase(c.Key("mp-compat-"+rtID)).Label(runtimeName(rtID)).
							Grow(1).Basis(0).MinWidth(0).Height(78).
							Padding(9, 11).Gap(5).Radius(11).Column().
							AlignItems(ui.Stretch).Justify(ui.SpaceBetween).Cursor(ui.CursorPointer).Transition(p.Transition)
						switch {
						case selected:
							card.Background(spec.Acc2.Alpha(0.14)).Border(1.5, spec.Acc2.Alpha(0.75))
						case card.Hovered():
							card.Background(settingsGlassControlBg(p, true)).Border(1, p.BorderStrong)
						default:
							card.Background(settingsGlassTint(p, 0.54, 0.46)).Border(1, p.Border)
						}
						card.Children(func() {
							ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
								agentTileBadge(c, rtID, p.Dark, 20, selected)
								nameCol := p.TextMuted
								fw := 560
								if selected {
									nameCol = p.Text
									fw = 640
								}
								ui.Text(c, runtimeName(rtID)).FontSize(12.5).FontWeight(fw).TextColor(nameCol).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
								if cnt > 0 {
									ui.Row(c).Height(18).Padding(0, 6).Radius(999).AlignItems(ui.Center).Shrink(0).
										Background(spec.Acc2.Alpha(0.16)).Children(func() {
										ui.Text(c, strconv.Itoa(cnt)).Font(p.CodeFont).FontSize(10.5).FontWeight(620).TextColor(spec.Acc).SingleLine()
									})
								}
							})

							ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(4).Clip().Children(func() {
								for _, api := range cap.SupportedAPIs {
									ui.Text(c, providerProtocolShortLabel(api)).FontSize(9.5).FontWeight(540).TextColor(p.TextMuted).
										Padding(1, 5).Radius(4).Background(settingsGlassTrackBg(p)).SingleLine().Shrink(0)
								}
							})

							ui.Text(c, providerConfigModeLabel(s, cap.ConfigMode)).FontSize(10).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
						}).OnClick(func() {
							if strings.EqualFold(s.mp.agentFilter, rtID) {
								s.mp.agentFilter = ""
							} else {
								s.mp.agentFilter = rtID
							}
						})
					}
					for pad := rowEnd - rowStart; pad < cols; pad++ {
						ui.Box(c).Grow(1).Basis(0).MinWidth(0).Height(78)
					}
				})
			}
		})
	})
}

// --- 3-Step Add Provider Wizard ---

func (s *desktop) openAddProviderWizard() {
	s.mp.wizardOpen = true
	s.mp.presetPicker = true
	s.mp.wizardStep = 1
	s.mp.wizTestResult = nil
	s.mp.wizFetching = false
	s.mp.wizFetchErr = ""
	s.mp.wizModelFilter = ""
	s.mp.wizShowKey = true
	if s.connected && s.ctx != nil && !s.mp.magpieDetecting {
		s.detectLocalMagpieAsync()
	}
}

func (s *desktop) defaultMagpieBaseURL() string {
	if s.mp.magpieStatus != nil {
		if root := domain.MagpieBaseRootURL(s.mp.magpieStatus.BaseURL); root != "" {
			return root
		}
	}
	return "http://127.0.0.1:3425"
}

func magpieBuiltinPreset() (domain.CustomProviderPreset, bool) {
	for _, pre := range domain.BuiltinProviderPresets() {
		if pre.ID == "magpie" {
			return pre, true
		}
	}
	return domain.CustomProviderPreset{}, false
}

func (s *desktop) openDetectedMagpieWizard() {
	s.ensureSettingsInit()
	targetRoot := s.defaultMagpieBaseURL()
	for _, existing := range s.settingsDraft.ModelProviders {
		if domain.NormalizeProviderAPI(existing.API) == domain.ProviderAPIMagpie &&
			strings.EqualFold(domain.MagpieBaseRootURL(existing.BaseURL), targetRoot) {
			s.closeAddProviderWizard()
			s.selectModelProvider(existing.ID)
			return
		}
	}
	pre, ok := magpieBuiltinPreset()
	if !ok {
		pre = domain.CustomProviderPreset{
			ID:            "magpie",
			Name:          "Magpie (Local Gateway)",
			API:           domain.ProviderAPIMagpie,
			BaseURL:       targetRoot,
			DefaultAgents: domain.RuntimeIDsSupportingProviderAPI(domain.ProviderAPIMagpie),
		}
	}
	pre.BaseURL = targetRoot
	s.startWizardStep2FromPreset(pre)
	if st := s.mp.magpieStatus; st != nil && len(st.Models) > 0 {
		models := make([]domain.CustomModelEntry, len(st.Models))
		for i, m := range st.Models {
			cm := m.Clone(domain.ProviderAPIMagpie)
			cm.Enabled = i < 3
			models[i] = cm
		}
		s.mp.wizDraft.Models = models
	}
}

func (s *desktop) closeAddProviderWizard() {
	s.mp.wizardOpen = false
	s.mp.presetPicker = false
	s.mp.wizardStep = 0
	s.mp.wizTestResult = nil
	s.mp.wizFetching = false
	s.mp.wizFetchErr = ""
}

func (s *desktop) startWizardStep2FromPreset(pre domain.CustomProviderPreset) {
	s.ensureSettingsInit()
	models := make([]domain.CustomModelEntry, len(pre.DefaultModels))
	for i, m := range pre.DefaultModels {
		models[i] = m.Clone(pre.API)
	}
	s.mp.wizDraft = domain.CustomModelProvider{
		ID:      s.nextUniqueProviderID(pre.ID),
		Name:    s.tr(pre.Name),
		API:     pre.API,
		BaseURL: pre.BaseURL,
		Enabled: true,
		Agents:  domain.NormalizeCustomProviderAgents(pre.API, pre.DefaultAgents),
		Models:  models,
	}
	s.mp.wizardStep = 2
	s.mp.wizTestResult = nil
	s.mp.wizFetchErr = ""
	s.mp.wizShowKey = true
}

func (s *desktop) advanceWizardToStep3() {
	api := domain.NormalizeProviderAPI(s.mp.wizDraft.API)
	s.mp.wizDraft.API = api
	s.mp.wizDraft.Agents = domain.NormalizeCustomProviderAgents(api, s.mp.wizDraft.Agents)
	if strings.TrimSpace(s.mp.wizDraft.BaseURL) == "" {
		s.pushWarningToast(s.tr("Base URL is required."))
		return
	}
	s.mp.wizardStep = 3
	s.mp.wizModelFilter = ""
	s.mp.wizFetchErr = ""
	s.fetchWizardModels(s.mp.wizDraft)
}

func (s *desktop) mergeWizardFetchedModels(fetched []domain.CustomModelEntry) {
	if len(fetched) == 0 {
		return
	}
	api := domain.NormalizeProviderAPI(s.mp.wizDraft.API)
	existing := make(map[string]int, len(s.mp.wizDraft.Models))
	for i, m := range s.mp.wizDraft.Models {
		existing[strings.ToLower(m.ID)] = i
	}
	hasPresetDefaults := len(s.mp.wizDraft.Models) > 0
	for i, fm := range fetched {
		key := strings.ToLower(fm.ID)
		if _, exists := existing[key]; exists {
			continue
		}
		entry := fm.Clone(api)
		entry.Enabled = !hasPresetDefaults && i < 3
		existing[key] = len(s.mp.wizDraft.Models)
		s.mp.wizDraft.Models = append(s.mp.wizDraft.Models, entry)
	}
}

func (s *desktop) finishAddProviderWizard() {
	s.ensureSettingsInit()
	prov := s.mp.wizDraft.Clone()
	if prov.ID == "" {
		prov.ID = s.nextUniqueProviderID(prov.Name)
	}
	s.settingsDraft.ModelProviders = append(s.settingsDraft.ModelProviders, prov)
	s.closeAddProviderWizard()
	s.selectModelProvider(prov.ID)
	s.saveModelProvidersDraft()
}

func (s *desktop) settingsAddProviderWizard(c *ui.Context, p palette, narrow bool) {
	step := s.mp.wizardStep
	if step < 1 || step > 3 {
		step = 1
	}
	eligibleCnt := len(domain.CustomProviderRuntimes())

	s.settingsFlatGroup(c, p, s.tr("Add provider wizard"), func() {
		ui.Row(c).FillWidth().Padding(12, 16).Gap(10).AlignItems(ui.Center).Wrap().
			BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
			steps := []string{
				s.tr("1. Choose provider"),
				s.tr("2. Connect & test"),
				s.tr("3. Choose models"),
			}
			for i, lbl := range steps {
				stIdx := i + 1
				active := stIdx == step
				done := stIdx < step
				bg := settingsGlassTrackBg(p)
				bd := p.BorderSubtle
				fg := p.TextSubtle
				fw := 520
				if active {
					bg = p.AccentSurface
					bd = p.Accent.Alpha(0.45)
					fg = p.Accent
					fw = 620
				} else if done {
					bg = p.SuccessSurface
					bd = p.Success.Alpha(0.32)
					fg = p.Success
					fw = 580
				}
				ui.Row(c).Height(24).Padding(0, 10).Gap(5).Radius(999).AlignItems(ui.Center).
					Background(bg).Border(1, bd).Children(func() {
					if done {
						ui.Icon(c, kubai.Check()).FontSize(11).TextColor(fg)
					}
					ui.Text(c, lbl).FontSize(11.5).FontWeight(fw).TextColor(fg).SingleLine()
				})
			}
			ui.Spacer(c)
			ui.Text(c, fmt.Sprintf(s.tr("%d compatible agents"), eligibleCnt)).FontSize(11).TextColor(p.TextSubtle).SingleLine()
		})

		switch step {
		case 1:
			s.renderWizardStep1(c, p, narrow)
		case 2:
			s.renderWizardStep2(c, p, narrow)
		case 3:
			s.renderWizardStep3(c, p, narrow)
		}
	})
}

func (s *desktop) renderWizardStep1(c *ui.Context, p palette, narrow bool) {
	codexAcc := s.resolvedCodexHostAccount()
	codexLoggedIn := codexAcc != nil && codexAcc.LoggedIn
	syncedIDs := codexSyncedRuntimeIDs()
	presets := domain.BuiltinProviderPresets()
	magpieSt := s.mp.magpieStatus
	magpieAgents := domain.RuntimeIDsSupportingProviderAPI(domain.ProviderAPIMagpie)

	type detectedSourceCard struct {
		key      string
		label    string
		onClick  func()
		renderFn func()
	}
	var detectedCards []detectedSourceCard
	if len(syncedIDs) > 0 {
		detectedCards = append(detectedCards, detectedSourceCard{
			key:   "mp-wiz-detected-codex",
			label: "OpenAI (Codex)",
			onClick: func() {
				s.closeAddProviderWizard()
				s.selectModelProvider(builtinCodexProviderID)
			},
			renderFn: func() {
				ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(7).Children(func() {
					runtimeLogoTinted(c, "openai", 18, p.Text)
					ui.Text(c, "OpenAI (Codex)").FontSize(12.5).FontWeight(610).TextColor(p.Text).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
					if codexLoggedIn {
						s.renderConnectedStatusPill(c, p, true, s.tr("Use local account"))
					} else {
						s.renderConnectedStatusPill(c, p, false, s.tr("Codex not signed in"))
					}
				})
				sub := s.tr("Sign in with Codex CLI (`codex login`) to enable automatic bridging.")
				if codexLoggedIn {
					sub = s.tr("Reuses ~/.codex/auth.json dynamically via local loopback proxy for synced runtimes.")
					if codexAcc.Email != "" {
						sub = codexAcc.Email + " · " + sub
					}
				}
				ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
					ui.Text(c, sub).FontSize(11).TextColor(p.TextMuted).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
					agentTileBadge(c, "codex", p.Dark, 14, false)
					for _, sid := range syncedIDs {
						agentTileBadge(c, sid, p.Dark, 14, false)
					}
				})
			},
		})
	}
	detectedCards = append(detectedCards, detectedSourceCard{
		key:     "mp-wiz-detected-magpie",
		label:   s.tr("Magpie (Local Gateway)"),
		onClick: s.openDetectedMagpieWizard,
		renderFn: func() {
			ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(7).Children(func() {
				brandMark(c, "magpie", 18)
				ui.Text(c, s.tr("Magpie (Local Gateway)")).FontSize(12.5).FontWeight(610).TextColor(p.Text).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
				switch {
				case s.mp.magpieDetecting:
					s.renderConnectedStatusPill(c, p, false, s.tr("Probing"))
				case magpieSt != nil && magpieSt.Running:
					s.renderConnectedStatusPill(c, p, true, s.tr("Running"))
				case magpieSt != nil && magpieSt.Installed:
					s.renderConnectedStatusPill(c, p, false, s.tr("Installed"))
				default:
					s.renderConnectedStatusPill(c, p, false, s.tr("Not running"))
				}
			})
			var sub string
			baseAddr := s.defaultMagpieBaseURL()
			switch {
			case magpieSt != nil && magpieSt.Running:
				if magpieSt.GroupCount > 0 {
					sub = fmt.Sprintf(s.tr("%d models (%d groups)"), magpieSt.ModelCount, magpieSt.GroupCount) + " · " + baseAddr
				} else {
					sub = fmt.Sprintf(s.tr("%d models ready on %s"), magpieSt.ModelCount, baseAddr)
				}
			case magpieSt != nil && magpieSt.Installed:
				sub = fmt.Sprintf(s.tr("Gateway configured (%s) — start Magpie to fetch models"), baseAddr)
			default:
				sub = s.tr("Local AI gateway on port 3425 unifying OpenAI Responses, Chat, Anthropic & Gemini.")
			}
			ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
				ui.Text(c, sub).FontSize(11).TextColor(p.TextMuted).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
				for _, rt := range magpieAgents {
					agentTileBadge(c, rt, p.Dark, 14, false)
				}
			})
		},
	})

	ui.Column(c).FillWidth().Padding(14, 16).Gap(14).Children(func() {
		if len(detectedCards) > 0 {
			detCols := min(len(detectedCards), 2)
			if narrow {
				detCols = 1
			}
			ui.Column(c).FillWidth().Gap(7).Children(func() {
				ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Children(func() {
					ui.Text(c, s.tr("Detected on this device")).FontSize(12).FontWeight(620).TextColor(p.TextSubtle)
					ui.Spacer(c)
					if s.connected && s.ctx != nil {
						settingsGlassButton(c, p, "mp-wiz-redetect-magpie", s.tr("Re-detect"), kubai.RefreshCw(), true, s.mp.magpieDetecting, false, func() {
							s.detectLocalMagpieAsync()
						})
					}
				})
				ui.Column(c.Key("mp-wiz-detected-grid")).FillWidth().Gap(8).Children(func() {
					for rowStart := 0; rowStart < len(detectedCards); rowStart += detCols {
						rowEnd := min(rowStart+detCols, len(detectedCards))
						ui.Row(c).FillWidth().Gap(8).Children(func() {
							for _, dc := range detectedCards[rowStart:rowEnd] {
								item := dc
								detBtn := ui.ButtonBase(c.Key(item.key)).Label(item.label).
									Grow(1).Basis(0).MinWidth(0).Height(78).
									Padding(10, 12).Gap(6).Radius(10).Column().
									AlignItems(ui.Stretch).Justify(ui.SpaceBetween).Cursor(ui.CursorPointer).Transition(p.Transition)
								if detBtn.Hovered() {
									detBtn.Background(settingsGlassControlBg(p, true)).Border(1, p.Accent.Alpha(0.45))
								} else {
									detBtn.Background(settingsGlassTint(p, 0.52, 0.44)).Border(1, p.Border)
								}
								detBtn.Children(item.renderFn).OnClick(item.onClick)
							}
							for pad := rowEnd - rowStart; pad < detCols; pad++ {
								ui.Box(c).Grow(1).Basis(0).MinWidth(0).Height(78)
							}
						})
					}
				})
			})
		}

		// Uniform Preset Grid Rows
		renderPresetGroup := func(title string, filter func(domain.CustomProviderPreset) bool) {
			var items []domain.CustomProviderPreset
			for _, pre := range presets {
				if filter(pre) {
					items = append(items, pre)
				}
			}
			if len(items) == 0 {
				return
			}
			cols := 3
			if narrow {
				cols = 2
			}
			ui.Column(c).FillWidth().Gap(7).Children(func() {
				ui.Text(c, title).FontSize(12).FontWeight(620).TextColor(p.TextSubtle)
				ui.Column(c).FillWidth().Gap(8).Children(func() {
					for rowStart := 0; rowStart < len(items); rowStart += cols {
						rowEnd := min(rowStart+cols, len(items))
						ui.Row(c).FillWidth().Gap(8).Children(func() {
							for _, pre := range items[rowStart:rowEnd] {
								preset := pre
								btn := ui.ButtonBase(c.Key("mp-preset-"+preset.ID)).Label(preset.Name).
									Grow(1).Basis(0).MinWidth(0).Height(72).
									Padding(10, 12).Gap(10).Radius(10).
									AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).Transition(p.Transition)
								if btn.Hovered() {
									btn.Background(settingsGlassControlBg(p, true)).Border(1, p.Accent.Alpha(0.45))
								} else {
									btn.Background(settingsGlassTint(p, 0.52, 0.44)).Border(1, p.Border)
								}
								btn.Children(func() {
									brandMark(c, aiBrandSlug(preset.ID), 20)
									ui.Column(c).Grow(1).MinWidth(0).Gap(4).Children(func() {
										ui.Text(c, s.tr(preset.Name)).FontSize(12.5).FontWeight(600).TextColor(p.Text).SingleLine().Ellipsis("…")
										ui.Row(c).Gap(4).AlignItems(ui.Center).Clip().Children(func() {
											ui.Text(c, providerProtocolShortLabelFor(s, preset.API)).FontSize(10).FontWeight(540).TextColor(p.TextMuted).
												Padding(1, 5).Radius(4).Background(settingsGlassTrackBg(p)).SingleLine().Shrink(0)
											for _, rt := range preset.DefaultAgents {
												agentTileBadge(c, rt, p.Dark, 14, false)
											}
										})
									})
								}).OnClick(func() {
									s.startWizardStep2FromPreset(preset)
								})
							}
							for pad := rowEnd - rowStart; pad < cols; pad++ {
								ui.Box(c).Grow(1).Basis(0).MinWidth(0).Height(72)
							}
						})
					}
				})
			})
		}

		renderPresetGroup(s.tr("API Key Providers"), func(pre domain.CustomProviderPreset) bool {
			return pre.ID != "magpie" && pre.ID != "ollama" && pre.ID != "custom"
		})
		renderPresetGroup(s.tr("Local & Custom Endpoints"), func(pre domain.CustomProviderPreset) bool {
			return pre.ID == "magpie" || pre.ID == "ollama" || pre.ID == "custom"
		})
	})
}

func (s *desktop) renderWizardStep2(c *ui.Context, p palette, narrow bool) {
	prov := &s.mp.wizDraft
	api := domain.NormalizeProviderAPI(prov.API)
	prov.API = api
	prov.Agents = domain.NormalizeCustomProviderAgents(api, prov.Agents)

	ui.Column(c).FillWidth().Padding(14, 16).Gap(12).Children(func() {
		ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(10).Children(func() {
			brandMark(c, aiBrandSlug(prov.ID), 22)
			ui.Text(c, prov.Name).FontSize(14).FontWeight(620).TextColor(p.Text).Grow(1).MinWidth(0)
			settingsGlassButton(c, p, "mp-wiz-back-1", s.tr("Back"), kubai.ArrowLeft(), true, false, false, func() {
				s.mp.wizardStep = 1
			})
		})

		s.renderProtocolSegmentedControl(c, p, "mp-wiz-proto", api, func(nextAPI domain.ProviderAPI) {
			prov.API = nextAPI
			prov.Agents = domain.NormalizeCustomProviderAgents(nextAPI, prov.Agents)
			if nextAPI == domain.ProviderAPIMagpie {
				curURL := strings.TrimSpace(prov.BaseURL)
				if curURL == "" || curURL == "https://api.example.com/v1" {
					prov.BaseURL = s.defaultMagpieBaseURL()
				}
			}
		})

		s.renderProviderAgentsSelector(c, p, "mp-wiz-agent", api, prov.Agents, func(nextAgents []string) {
			prov.Agents = domain.NormalizeCustomProviderAgents(api, nextAgents)
		})

		nameCol := func() {
			ui.Column(c).Grow(1).MinWidth(0).Gap(4).Children(func() {
				ui.Text(c, s.tr("Provider name")).FontSize(12).FontWeight(560).TextColor(p.TextMuted)
				field.Input(c.Key("mp-wiz-name"), &prov.Name, field.InputProps{Placeholder: "DeepSeek", Size: ltheme.Middle}).FillWidth()
			})
		}
		urlPh := "https://api.openai.com/v1"
		if api == domain.ProviderAPIMagpie {
			urlPh = "http://127.0.0.1:3425"
		}
		urlCol := func() {
			ui.Column(c).Grow(2).MinWidth(0).Gap(4).Children(func() {
				ui.Text(c, s.tr("Base URL")).FontSize(12).FontWeight(560).TextColor(p.TextMuted)
				field.Input(c.Key("mp-wiz-url"), &prov.BaseURL, field.InputProps{Placeholder: urlPh, Size: ltheme.Middle}).FillWidth()
			})
		}
		if narrow {
			nameCol()
			urlCol()
		} else {
			ui.Row(c).FillWidth().Gap(10).AlignItems(ui.Start).Children(func() {
				nameCol()
				urlCol()
			})
		}

		ui.Column(c).FillWidth().Gap(4).Children(func() {
			ui.Text(c, s.tr("API Key")).FontSize(12).FontWeight(560).TextColor(p.TextMuted)
			field.Input(c.Key("mp-wiz-key"), &prov.APIKey, field.InputProps{
				Placeholder: s.apiKeyPlaceholder(api),
				Size:        ltheme.Middle,
			}).FillWidth()
			if api == domain.ProviderAPIMagpie {
				ui.Text(c, s.tr("Vortex automatically adapts endpoints (/v1, root, /v1beta) and sends magpie-<agent> per-agent attribution on loopback.")).
					FontSize(11).TextColor(p.TextSubtle)
			}
		})

		if res := s.mp.wizTestResult; res != nil {
			s.renderTestConnectionBanner(c, p, res)
		}

		ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
			settingsGlassButton(c, p, "mp-wiz-test", s.tr("Test connection"), kubai.Wifi(), true, s.mp.testing, strings.TrimSpace(prov.BaseURL) == "", func() {
				s.testProviderConnectionRPC(*prov, true)
			})
			ui.Spacer(c)
			lobeBtn(c, p, "mp-wiz-next-3", s.tr("Next: Choose models"), btnOpts{
				Variant:  action.Primary,
				Size:     ltheme.Small,
				Disabled: strings.TrimSpace(prov.BaseURL) == "",
			}).OnClick(func() {
				s.advanceWizardToStep3()
			})
		})
	})
}

func (s *desktop) renderWizardStep3(c *ui.Context, p palette, narrow bool) {
	prov := &s.mp.wizDraft
	api := domain.NormalizeProviderAPI(prov.API)
	parentAgents := domain.NormalizeCustomProviderAgents(api, prov.Agents)
	eligible := domain.CustomProviderRuntimes()
	logoRT := firstLogoRuntimeForProvider(parentAgents)

	ui.Column(c).FillWidth().Padding(14, 16).Gap(11).Children(func() {
		ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Wrap().Children(func() {
			ui.Text(c, fmt.Sprintf("%s · %s", prov.Name, s.tr("Choose models"))).
				FontSize(13.5).FontWeight(620).TextColor(p.Text)
			ui.Spacer(c)
			settingsGlassButton(c, p, "mp-wiz-back-2", s.tr("Back"), kubai.ArrowLeft(), true, false, false, func() {
				s.mp.wizardStep = 2
			})
			settingsGlassButton(c, p, "mp-wiz-refetch", s.tr("Fetch models"), kubai.RefreshCw(), true, s.mp.wizFetching, false, func() {
				s.fetchWizardModels(*prov)
			})
		})

		if s.mp.wizFetchErr != "" {
			ui.Row(c).FillWidth().Padding(8, 11).Gap(8).Radius(9).AlignItems(ui.Center).
				Background(p.WarningSurface).Border(1, p.Warning.Alpha(0.30)).Children(func() {
				ui.Text(c, s.tr("Could not fetch remote model list — using recommended models instead:")+" "+s.mp.wizFetchErr).
					FontSize(11.5).TextColor(p.Warning).Grow(1).MinWidth(0)
			})
		}

		ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
			field.Input(c.Key("mp-wiz-filter"), &s.mp.wizModelFilter, field.InputProps{
				Placeholder: s.tr("Filter fetched models…"),
				Size:        ltheme.Small,
			}).Grow(1).MinWidth(120)
			enabledCnt := 0
			for _, m := range prov.Models {
				if m.Enabled {
					enabledCnt++
				}
			}
			ui.Text(c, fmt.Sprintf(s.tr("%d selected"), enabledCnt)).FontSize(11.5).FontWeight(560).TextColor(p.TextMuted).SingleLine()
		})

		q := strings.ToLower(strings.TrimSpace(s.mp.wizModelFilter))
		ui.Scroll(c.Key("mp-wiz-models-scroll")).FillWidth().MaxHeight(260).Children(func() {
			ui.Column(c).FillWidth().Gap(5).Children(func() {
				shown := 0
				for i := range prov.Models {
					mIdx := i
					m := prov.Models[mIdx]
					if q != "" && !strings.Contains(strings.ToLower(m.ID), q) && !strings.Contains(strings.ToLower(m.Name), q) {
						continue
					}
					if shown >= 80 {
						break
					}
					shown++
					effAgents := m.EffectiveAgents(*prov)
					ui.Row(c.Key(fmt.Sprintf("mp-wiz-m-%d", mIdx))).FillWidth().Padding(7, 10).Gap(8).Radius(9).AlignItems(ui.Center).
						Background(settingsGlassTint(p, 0.44, 0.36)).Border(1, p.BorderSubtle).Children(func() {
						nebulaToggleSwitch(c, p, fmt.Sprintf("mp-wiz-men-%d", mIdx), m.Name, m.Enabled, false, func(next bool) {
							prov.Models[mIdx].Enabled = next
						})
						modelLogo(c, logoRT, prov.ID+"/"+m.ID, 15)
						ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
							ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
								ui.Text(c, m.Name).FontSize(12.5).FontWeight(560).TextColor(p.Text).SingleLine().Ellipsis("…").MinWidth(0)
								if strings.HasPrefix(strings.ToLower(m.ID), "group/") {
									ui.Text(c, s.tr("Group")).FontSize(9.5).FontWeight(580).TextColor(p.Accent).
										Padding(1, 5).Radius(4).Background(p.AccentSurface).SingleLine().Shrink(0)
								}
							})
							ui.Text(c, m.ID).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
						})
						for _, desc := range eligible {
							rtID := desc.ID
							allowed := slices.Contains(parentAgents, rtID) && domain.ProviderAPISupportsRuntime(api, rtID)
							active := allowed && slices.Contains(effAgents, rtID)
							s.renderCompactModelAgentChip(c, p, fmt.Sprintf("mp-wiz-mag-%d-%s", mIdx, rtID), rtID, active, !allowed, func() {
								prov.Models[mIdx].Agents = toggleAgentInOverride(api, effAgents, rtID)
							})
						}
					})
				}
				if shown == 0 {
					ui.Text(c, s.tr("No models match your filter — you can add models manually after finishing.")).
						FontSize(11.5).TextColor(p.TextSubtle).Padding(12, 6)
				}
			})
		})

		ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
			ui.Spacer(c)
			lobeBtn(c, p, "mp-wiz-finish", s.tr("Finish & save"), btnOpts{
				Variant: action.Primary,
				Size:    ltheme.Small,
				Icon:    kubai.Check(),
			}).OnClick(func() {
				s.finishAddProviderWizard()
			})
		})
	})
}

// --- Built-in OpenAI (Codex) Source Detail Panel ---

func (s *desktop) settingsBuiltinCodexDetail(c *ui.Context, p palette, narrow bool) {
	codexAcc := s.resolvedCodexHostAccount()
	loggedIn := codexAcc != nil && codexAcc.LoggedIn
	bridgeOn := s.settingsDraft.IsCodexPiBridgeEnabled()
	nativeModels := s.detectedNativeCodexModels()
	syncedIDs := codexSyncedRuntimeIDs()
	syncedNames := strings.Join(s.codexSyncedRuntimeNames(), " / ")
	if syncedNames == "" {
		syncedNames = runtimeName("pi")
	}

	s.settingsFlatGroup(c, p, "", func() {
		ui.Row(c).FillWidth().Padding(14, 16).Gap(12).AlignItems(ui.Center).Wrap().
			BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
			tileBg, tileBd, tileFg := p.SuccessSurface, p.Success.Alpha(0.28), p.Success
			if !loggedIn {
				tileBg, tileBd, tileFg = p.Surface, p.BorderSubtle, p.TextMuted
			}
			ui.Box(c).Size(36, 36).Radius(9).Center().Shrink(0).
				Background(tileBg).Border(1, tileBd).Children(func() {
				runtimeLogoTinted(c, "openai", 19, tileFg)
			})
			ui.Column(c).Grow(1).MinWidth(0).Gap(3).Children(func() {
				ui.Row(c).Gap(7).AlignItems(ui.Center).Wrap().Children(func() {
					ui.Text(c, "OpenAI (Codex)").FontSize(14.5).FontWeight(650).TextColor(p.Text).SingleLine()
					if loggedIn && codexAcc.Plan != "" {
						ui.Row(c).Height(19).Padding(0, 7).Radius(999).AlignItems(ui.Center).
							Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.28)).Children(func() {
							ui.Text(c, codexAcc.Plan).FontSize(11).FontWeight(620).TextColor(p.Accent).SingleLine()
						})
					}
					if loggedIn {
						s.renderConnectedStatusPill(c, p, true, s.tr("Connected"))
					} else {
						s.renderConnectedStatusPill(c, p, false, s.tr("Codex not signed in"))
					}
				})
				sub := s.tr("Sign in with Codex CLI (`codex login`) to enable automatic bridging.")
				if loggedIn {
					switch {
					case codexAcc.Email != "" && codexAcc.Plan != "":
						sub = fmt.Sprintf("%s · %s", codexAcc.Email, codexAcc.Plan)
					case codexAcc.Email != "":
						sub = codexAcc.Email
					case strings.EqualFold(codexAcc.AuthMethod, "api_key"):
						sub = s.tr("Codex API Key detected")
					default:
						sub = s.tr("Codex ChatGPT OAuth detected")
					}
				}
				ui.Text(c, sub).FontSize(12).TextColor(p.TextMuted).SingleLine().Ellipsis("…")
			})
		})

		toggleLabel := fmt.Sprintf(s.tr("Reuse Codex authentication & models in %s"), syncedNames)
		s.settingsFlatRow(c, p,
			toggleLabel,
			s.tr("Reads ~/.codex/auth.json strictly read-only and bridges your Codex login and native Codex models into isolated sessions without mutating host files."),
			true,
			func() {
				nebulaToggleSwitch(c, p, "mp-bridge-codex-pi", toggleLabel, bridgeOn, false, func(next bool) {
					v := next
					s.settingsDraft.BridgeCodexToPi = &v
				})
			},
		)

		ui.Column(c).FillWidth().Padding(13, 16).Gap(8).Children(func() {
			ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Wrap().Children(func() {
				ui.Text(c, fmt.Sprintf("%s (%d)", s.tr("Codex Bridge Source"), len(nativeModels))).
					FontSize(13).FontWeight(600).TextColor(p.Text)
				if loggedIn && bridgeOn && len(syncedIDs) > 0 {
					ui.Text(c, fmt.Sprintf(s.tr("%d Codex models synced"), len(nativeModels))).
						FontSize(11.5).FontWeight(540).TextColor(p.Success).SingleLine()
				}
			})
			if len(nativeModels) == 0 {
				ui.Text(c, s.tr("Sign in with Codex CLI (`codex login`) to view and share native Codex models.")).
					FontSize(12).TextColor(p.TextSubtle).Padding(8, 0)
			} else {
				ui.Column(c).FillWidth().Gap(5).Children(func() {
					for _, m := range nativeModels {
						ui.Row(c.Key("mp-codex-m-"+m.ID)).FillWidth().Padding(7, 10).Gap(8).Radius(9).AlignItems(ui.Center).
							Background(settingsGlassTint(p, 0.44, 0.36)).Border(1, p.BorderSubtle).Children(func() {
							modelLogo(c, "codex", m.ID, 15)
							ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
								ui.Text(c, m.Name).FontSize(12.5).FontWeight(560).TextColor(p.Text).SingleLine().Ellipsis("…")
								subID := m.ID
								if bridgeOn && loggedIn && len(syncedIDs) > 0 {
									subID = m.ID + "  ·  openai-codex/" + m.ID
								}
								ui.Text(c, subID).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
							})
							s.miniAgentBadge(c, p, "codex")
							if bridgeOn && loggedIn {
								for _, sid := range syncedIDs {
									s.miniAgentBadge(c, p, sid)
								}
							}
						})
					}
				})
			}
		})
	})
}

// --- Left Master Rail ---

func (s *desktop) settingsProviderRail(c *ui.Context, p palette, providers []domain.CustomModelProvider, selectedIdx int) {
	codexAcc := s.resolvedCodexHostAccount()
	codexLoggedIn := codexAcc != nil && codexAcc.LoggedIn
	bridgeOn := s.settingsDraft.IsCodexPiBridgeEnabled()
	nativeCodexCount := len(s.detectedNativeCodexModels())
	syncedIDs := codexSyncedRuntimeIDs()

	agentFilter := strings.ToLower(strings.TrimSpace(s.mp.agentFilter))
	searchQ := strings.ToLower(strings.TrimSpace(s.mp.providerSearch))

	s.settingsFlatGroup(c, p, fmt.Sprintf("%s (%d)", s.tr("Providers"), len(providers)+1), func() {
		ui.Column(c).FillWidth().Padding(8, 8).Gap(6).Children(func() {
			if len(providers) >= 3 || searchQ != "" {
				field.Input(c.Key("mp-rail-search"), &s.mp.providerSearch, field.InputProps{
					Placeholder: s.tr("Search providers…"),
					Size:        ltheme.Small,
				}).FillWidth()
			}

			// Local bridge source entry (always crisp, shows active agent icon badges)
			if agentFilter == "" || agentFilter == "codex" || slices.Contains(syncedIDs, agentFilter) {
				codexActive := s.mp.selectedID == builtinCodexProviderID
				cBtn := ui.ButtonBase(c.Key("mp-rail-builtin-codex")).Label("OpenAI (Codex)").
					FillWidth().Padding(9, 10).Gap(9).Radius(9).
					AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).Transition(p.Transition)
				switch {
				case codexActive && p.Nebula:
					cBtn.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.45))
				case codexActive:
					cBtn.Background(p.SidebarRowSelected).Border(1, p.Accent.Alpha(0.45))
				case cBtn.Hovered():
					cBtn.Background(settingsGlassHoverBg(p)).Border(1, settingsGlassHoverBorder(p))
				default:
					cBtn.Background(ui.Transparent).Border(1, ui.Transparent)
				}
				cBtn.Children(func() {
					runtimeLogoTinted(c, "openai", 18, p.Text)
					ui.Column(c).Grow(1).MinWidth(0).Gap(4).Children(func() {
						ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
							fw, col := 550, p.TextMuted
							if codexActive {
								fw, col = 630, p.Text
							}
							ui.Text(c, "OpenAI (Codex)").FontSize(12.5).FontWeight(fw).TextColor(col).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
							dotCol := p.TextSubtle.Alpha(0.45)
							if codexLoggedIn {
								dotCol = p.Success
							}
							ui.Box(c).Size(6, 6).Radius(3).Background(dotCol).Shrink(0)
						})
						ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(4).Children(func() {
							agentTileBadge(c, "codex", p.Dark, 14, false)
							if bridgeOn && codexLoggedIn {
								for _, sid := range syncedIDs {
									agentTileBadge(c, sid, p.Dark, 14, false)
								}
							}
							ui.Spacer(c)
							ui.Text(c, fmt.Sprintf(s.tr("%d models"), nativeCodexCount)).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
						})
					})
				}).OnClick(func() {
					s.selectModelProvider(builtinCodexProviderID)
				})
			}

			if len(providers) > 0 {
				ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle).Margin(2, 2)
			}

			shownCustom := 0
			for i := range providers {
				idx := i
				prov := providers[idx]
				norm := prov.Clone()
				if agentFilter != "" && !norm.SupportsRuntime(agentFilter) && !slices.Contains(norm.Agents, agentFilter) {
					continue
				}
				if searchQ != "" &&
					!strings.Contains(strings.ToLower(prov.Name), searchQ) &&
					!strings.Contains(strings.ToLower(prov.ID), searchQ) &&
					!strings.Contains(strings.ToLower(prov.BaseURL), searchQ) {
					continue
				}
				shownCustom++
				active := idx == selectedIdx && s.mp.selectedID != builtinCodexProviderID
				btn := ui.ButtonBase(c.Key("mp-rail-"+prov.ID)).Label(prov.Name).
					FillWidth().Padding(9, 10).Gap(9).Radius(9).
					AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).Transition(p.Transition)
				switch {
				case active && p.Nebula:
					btn.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.45))
				case active:
					btn.Background(p.SidebarRowSelected).Border(1, p.Accent.Alpha(0.45))
				case btn.Hovered():
					btn.Background(settingsGlassHoverBg(p)).Border(1, settingsGlassHoverBorder(p))
				default:
					btn.Background(ui.Transparent).Border(1, ui.Transparent)
				}
				reordered := false
				btn.Children(func() {
					brandMark(c, aiBrandSlug(prov.ID), 18)
					ui.Column(c).Grow(1).MinWidth(0).Gap(4).Children(func() {
						ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(5).Children(func() {
							fw, col := 540, p.TextMuted
							if active {
								fw, col = 620, p.Text
							}
							ui.Text(c, prov.Name).FontSize(12.5).FontWeight(fw).TextColor(col).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
							if (active || btn.Hovered()) && len(providers) > 1 {
								if idx > 0 {
									up := ui.ButtonBase(c.Key("mp-up-"+prov.ID)).Label("↑").Size(16, 16).Radius(4).Center().Cursor(ui.CursorPointer)
									up.Children(func() { ui.Text(c, "↑").FontSize(9.5).TextColor(p.TextSubtle).SingleLine() })
									if up.Clicked() {
										reordered = true
										s.moveModelProvider(idx, -1)
									}
								}
								if idx < len(providers)-1 {
									dn := ui.ButtonBase(c.Key("mp-dn-"+prov.ID)).Label("↓").Size(16, 16).Radius(4).Center().Cursor(ui.CursorPointer)
									dn.Children(func() { ui.Text(c, "↓").FontSize(9.5).TextColor(p.TextSubtle).SingleLine() })
									if dn.Clicked() {
										reordered = true
										s.moveModelProvider(idx, 1)
									}
								}
							}
							dotCol := p.TextSubtle.Alpha(0.45)
							if prov.Enabled {
								dotCol = p.Success
							}
							ui.Box(c).Size(6, 6).Radius(3).Background(dotCol).Shrink(0)
						})
						ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(4).Children(func() {
							ui.Text(c, providerProtocolShortLabelFor(s, prov.API)).FontSize(9.5).FontWeight(540).TextColor(p.TextSubtle).
								Padding(1, 4).Radius(4).Background(settingsGlassTrackBg(p)).SingleLine().Shrink(0)
							for _, rt := range domain.NormalizeCustomProviderAgents(prov.API, prov.Agents) {
								agentTileBadge(c, rt, p.Dark, 14, false)
							}
							ui.Spacer(c)
							enabledCnt := 0
							for _, m := range prov.Models {
								if m.Enabled {
									enabledCnt++
								}
							}
							ui.Text(c, strconv.Itoa(enabledCnt)).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).SingleLine()
						})
					})
				}).OnClick(func() {
					if !reordered {
						s.selectModelProvider(prov.ID)
					}
				})
			}

			if len(providers) > 0 && shownCustom == 0 {
				ui.Text(c, s.tr("No matching providers")).FontSize(11.5).TextColor(p.TextSubtle).Padding(8, 6)
			}

			ui.Box(c).FillWidth().Height(1).Background(p.BorderSubtle).Margin(2, 2)
			addBtn := ui.ButtonBase(c.Key("mp-rail-add")).Label(s.tr("Add provider")).
				FillWidth().Height(30).Padding(0, 10).Gap(6).Radius(8).
				AlignItems(ui.Center).Justify(ui.Center).Cursor(ui.CursorPointer).Transition(p.Transition)
			if addBtn.Hovered() {
				addBtn.Background(settingsGlassHoverBg(p)).Border(1, p.Accent.Alpha(0.35))
			} else {
				addBtn.Border(1, p.BorderSubtle)
			}
			addBtn.Children(func() {
				ui.Icon(c, kubai.Plus()).FontSize(12.5).TextColor(p.Accent)
				ui.Text(c, s.tr("Add provider")).FontSize(12).FontWeight(560).TextColor(p.Accent).SingleLine()
			}).OnClick(func() {
				s.openAddProviderWizard()
			})
		})
	})
}

// --- Right Detail Editor for Custom Providers ---

func (s *desktop) settingsProviderDetailEditor(c *ui.Context, p palette, idx int, narrow bool) {
	prov := &s.settingsDraft.ModelProviders[idx]
	provID := prov.ID
	api := domain.NormalizeProviderAPI(prov.API)
	prov.API = api
	prov.Agents = domain.NormalizeCustomProviderAgents(api, prov.Agents)

	s.settingsFlatGroup(c, p, "", func() {
		// 1. Hero Header
		ui.Row(c).FillWidth().Padding(14, 16).Gap(11).AlignItems(ui.Center).Wrap().
			BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
			ui.Box(c).Size(38, 38).Radius(10).Center().Shrink(0).
				Background(settingsGlassTint(p, 0.56, 0.44)).Border(1, p.Border).Children(func() {
				brandMark(c, aiBrandSlug(prov.ID), 22)
			})
			ui.Column(c).Grow(1).MinWidth(0).Gap(3).Children(func() {
				ui.Row(c).Gap(7).AlignItems(ui.Center).Wrap().Children(func() {
					ui.Text(c, prov.Name).FontSize(15).FontWeight(650).TextColor(p.Text).SingleLine().Ellipsis("…")
					if prov.Enabled {
						s.renderConnectedStatusPill(c, p, true, s.tr("Connected"))
					} else {
						s.renderConnectedStatusPill(c, p, false, s.tr("Disabled"))
					}
					ui.Text(c, prov.ID).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).
						Padding(1, 6).Radius(5).Background(settingsGlassTrackBg(p)).SingleLine().Shrink(0)
				})
				sub := prov.BaseURL
				if sub == "" {
					sub = providerProtocolFullLabel(api)
				}
				ui.Text(c, sub).FontSize(11.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…")
			})
			settingsGlassButton(c, p, "mp-test-conn-"+provID, s.tr("Test connection"), kubai.Wifi(), true, s.mp.testing, strings.TrimSpace(prov.BaseURL) == "", func() {
				s.testProviderConnectionRPC(s.settingsDraft.ModelProviders[idx], false)
			})
			nebulaToggleSwitch(c, p, "mp-prov-enabled-"+provID, s.tr("Enable provider"), prov.Enabled, false, func(next bool) {
				s.settingsDraft.ModelProviders[idx].Enabled = next
			})
			delBtn := ui.ButtonBase(c.Key("mp-prov-del-"+provID)).Label(s.tr("Delete provider")).
				Size(28, 28).Radius(7).Center().Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
			if delBtn.Hovered() {
				delBtn.Background(p.DangerSurface).Border(1, p.Danger.Alpha(0.32))
			} else {
				delBtn.Border(1, ui.Transparent)
			}
			delBtn.Children(func() {
				ui.Icon(c, kubai.Trash2()).FontSize(13.5).TextColor(p.Danger)
			}).OnClick(func() {
				s.removeModelProviderAt(idx)
			})
			overlay.Tooltip(c, delBtn, s.tr("Delete provider"), overlay.TooltipProps{})
		})

		if res := s.mp.testResult; res != nil {
			ui.Box(c).FillWidth().Padding(10, 16, 0, 16).Children(func() {
				s.renderTestConnectionBanner(c, p, res)
			})
		}

		// 2. Execution Agents & Protocol Capabilities
		ui.Column(c).FillWidth().Padding(13, 16).Gap(10).
			BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
			s.renderProtocolSegmentedControl(c, p, "mp-proto-"+provID, api, func(nextAPI domain.ProviderAPI) {
				s.settingsDraft.ModelProviders[idx].API = nextAPI
				s.settingsDraft.ModelProviders[idx].Agents = domain.NormalizeCustomProviderAgents(nextAPI, s.settingsDraft.ModelProviders[idx].Agents)
				for mi := range s.settingsDraft.ModelProviders[idx].Models {
					s.settingsDraft.ModelProviders[idx].Models[mi].Agents = domain.NormalizeCustomModelAgents(nextAPI, s.settingsDraft.ModelProviders[idx].Models[mi].Agents)
				}
				s.mp.newModelAgents = domain.NormalizeCustomModelAgents(nextAPI, s.mp.newModelAgents)
				if nextAPI == domain.ProviderAPIMagpie {
					curURL := strings.TrimSpace(s.settingsDraft.ModelProviders[idx].BaseURL)
					if curURL == "" || curURL == "https://api.example.com/v1" {
						s.settingsDraft.ModelProviders[idx].BaseURL = s.defaultMagpieBaseURL()
					}
				}
			})

			s.renderProviderAgentsSelector(c, p, "mp-prov-agent-"+provID, api, prov.Agents, func(nextAgents []string) {
				s.settingsDraft.ModelProviders[idx].Agents = domain.NormalizeCustomProviderAgents(api, nextAgents)
			})
		})

		// 3. Connection Details
		ui.Column(c).FillWidth().Padding(13, 16).Gap(11).
			BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
			nameInput := func() {
				ui.Column(c).Grow(1).MinWidth(0).Gap(4).Children(func() {
					ui.Text(c, s.tr("Provider name")).FontSize(12).FontWeight(560).TextColor(p.TextMuted)
					field.Input(c.Key("mp-name-"+provID), &s.settingsDraft.ModelProviders[idx].Name, field.InputProps{
						Placeholder: "e.g. DeepSeek",
						Size:        ltheme.Middle,
					}).FillWidth()
				})
			}
			urlPh := "https://api.openai.com/v1"
			if api == domain.ProviderAPIMagpie {
				urlPh = "http://127.0.0.1:3425"
			}
			urlInput := func() {
				ui.Column(c).Grow(2).MinWidth(0).Gap(4).Children(func() {
					ui.Text(c, s.tr("Base URL")).FontSize(12).FontWeight(560).TextColor(p.TextMuted)
					field.Input(c.Key("mp-url-"+provID), &s.settingsDraft.ModelProviders[idx].BaseURL, field.InputProps{
						Placeholder: urlPh,
						Size:        ltheme.Middle,
					}).FillWidth()
				})
			}
			if narrow {
				nameInput()
				urlInput()
			} else {
				ui.Row(c).FillWidth().Gap(10).AlignItems(ui.Start).Children(func() {
					nameInput()
					urlInput()
				})
			}

			ui.Column(c).FillWidth().Gap(4).Children(func() {
				ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
					ui.Text(c, s.tr("API Key")).FontSize(12).FontWeight(560).TextColor(p.TextMuted)
					ui.Text(c, s.tr("Supports literal key, $ENV_VAR, or leave blank for local anonymous endpoints.")).
						FontSize(11).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
				})
				ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
					keyVal := strings.TrimSpace(s.settingsDraft.ModelProviders[idx].APIKey)
					if !s.mp.showAPIKey && keyVal != "" && !strings.HasPrefix(keyVal, "$") {
						masked := maskSecretKey(keyVal)
						maskBtn := ui.ButtonBase(c.Key("mp-key-mask-"+provID)).Label(s.tr("Click to edit API key")).
							Grow(1).MinWidth(0).Height(32).Padding(0, 11).Radius(8).
							AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).
							Background(settingsGlassControlBg(p, false)).Border(1, p.Border)
						maskBtn.Children(func() {
							ui.Text(c, masked).Font(p.CodeFont).FontSize(12).TextColor(p.TextMuted).SingleLine()
						}).OnClick(func() {
							s.mp.showAPIKey = true
						})
					} else {
						field.Input(c.Key("mp-key-"+provID), &s.settingsDraft.ModelProviders[idx].APIKey, field.InputProps{
							Placeholder: s.apiKeyPlaceholder(api),
							Size:        ltheme.Middle,
						}).Grow(1).MinWidth(0)
					}
					eyeLbl := s.tr("Show key")
					if s.mp.showAPIKey {
						eyeLbl = s.tr("Hide key")
					}
					settingsGlassButton(c, p, "mp-key-eye-"+provID, eyeLbl, kubai.Eye(), false, false, false, func() {
						s.mp.showAPIKey = !s.mp.showAPIKey
					})
				})
				if api == domain.ProviderAPIMagpie {
					ui.Text(c, s.tr("Vortex automatically adapts endpoints (/v1, root, /v1beta) and sends magpie-<agent> per-agent attribution on loopback.")).
						FontSize(11).TextColor(p.TextSubtle)
				}
			})
		})

		// 4. Models Catalog
		s.settingsProviderModelsSection(c, p, idx, narrow)
	})
}

func (s *desktop) renderProtocolSegmentedControl(c *ui.Context, p palette, keyPrefix string, api domain.ProviderAPI, onChange func(domain.ProviderAPI)) {
	protoOrder := []domain.ProviderAPI{
		domain.ProviderAPIOpenAIResponses,
		domain.ProviderAPIOpenAICompletions,
		domain.ProviderAPIGoogle,
		domain.ProviderAPIAnthropic,
		domain.ProviderAPIMagpie,
	}
	protoLabels := []string{"OpenAI Responses", "OpenAI Chat", "Gemini", "Anthropic", s.tr("Magpie")}
	protoIdx := 1
	for i, pa := range protoOrder {
		if pa == api {
			protoIdx = i
			break
		}
	}
	ui.Column(c).FillWidth().Gap(5).Children(func() {
		ui.Text(c, s.tr("API protocol")).FontSize(12).FontWeight(560).TextColor(p.TextMuted)
		ui.Row(c).FillWidth().Padding(3).Gap(3).Radius(11).Wrap().
			Background(settingsGlassTrackBg(p)).Border(1, p.BorderSubtle).Children(func() {
			for i, lbl := range protoLabels {
				mIdx := i
				active := protoIdx == mIdx
				btn := ui.ButtonBase(c.Key(fmt.Sprintf("%s-%d", keyPrefix, mIdx))).Label(lbl).
					Height(24).Padding(0, 10).Radius(8).AlignItems(ui.Center).Cursor(ui.CursorPointer).Transition(p.Transition)
				if active {
					btn.Background(settingsGlassActivePillBg(p)).Border(1, p.Accent.Alpha(0.32))
					if !p.Dark {
						btn.Shadow(0, 1, 4, 0, p.PrimaryFill.Alpha(0.08))
					}
				} else if btn.Hovered() {
					btn.Background(settingsGlassHoverBg(p)).Border(1, ui.Transparent)
				} else {
					btn.Border(1, ui.Transparent)
				}
				btn.Children(func() {
					col, fw := p.TextMuted, 500
					if active {
						col, fw = p.Accent, 620
						if !p.Nebula {
							col = p.Text
						}
					}
					ui.Text(c, lbl).FontSize(11).FontWeight(fw).TextColor(col).SingleLine()
				}).OnClick(func() {
					if onChange != nil && mIdx >= 0 && mIdx < len(protoOrder) {
						onChange(protoOrder[mIdx])
					}
				})
			}
		})
	})
}

func (s *desktop) renderProviderAgentsSelector(c *ui.Context, p palette, keyPrefix string, api domain.ProviderAPI, selectedAgents []string, onUpdate func([]string)) {
	eligible := domain.CustomProviderRuntimes()
	supportingCount := len(domain.RuntimesSupportingProviderAPI(api))

	ui.Column(c).FillWidth().Gap(7).Children(func() {
		ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Wrap().Children(func() {
			ui.Text(c, s.tr("Execution agents")).FontSize(12.5).FontWeight(580).TextColor(p.Text)
			ui.Text(c, fmt.Sprintf(s.tr("%d compatible agents"), supportingCount)).FontSize(10.5).TextColor(p.TextSubtle).
				Padding(2, 7).Radius(999).Background(settingsGlassTrackBg(p)).SingleLine()
		})
		ui.Row(c).FillWidth().Gap(7).Wrap().AlignItems(ui.Center).Children(func() {
			for _, desc := range eligible {
				rtID := desc.ID
				supported := domain.ProviderAPISupportsRuntime(api, rtID)
				selected := supported && slices.Contains(selectedAgents, rtID)
				s.renderAgentSelectChip(c, p, keyPrefix+"-"+rtID, rtID, desc.Capabilities.CustomProviders, selected, !supported, func() {
					cur := slices.Clone(selectedAgents)
					if slices.Contains(cur, rtID) {
						if len(cur) > 1 {
							cur = slices.DeleteFunc(cur, func(v string) bool { return v == rtID })
						}
					} else {
						cur = append(cur, rtID)
					}
					onUpdate(cur)
				})
			}
		})

		// Capability-driven delivery notices for active agents (zero hardcoded names)
		var notices []struct {
			text  string
			green bool
		}
		for _, rtID := range selectedAgents {
			if !domain.ProviderAPISupportsRuntime(api, rtID) {
				continue
			}
			rtCap, ok := domain.RuntimeCustomProviderCap(rtID)
			if !ok {
				continue
			}
			rtTitle := runtimeName(rtID)
			switch {
			case api == domain.ProviderAPIMagpie:
				if effAPI, ok := domain.ResolveProviderAPIForRuntime(api, rtID); ok {
					notices = append(notices, struct {
						text  string
						green bool
					}{fmt.Sprintf(s.tr("%s auto-routes via Magpie (%s)"), rtTitle, providerProtocolShortLabelFor(s, effAPI)), true})
				}
			case domain.RuntimeNeedsProviderBridge(rtID, api):
				notices = append(notices, struct {
					text  string
					green bool
				}{fmt.Sprintf(s.tr("%s uses Vortex's local Responses↔Chat bridge automatically"), rtTitle), true})
			case rtCap.ConfigMode == domain.ProviderConfigEnvOverride:
				notices = append(notices, struct {
					text  string
					green bool
				}{fmt.Sprintf(s.tr("%s injects isolated per-session environment overrides without altering global config"), rtTitle), false})
			case rtCap.ConfigMode == domain.ProviderConfigRPCSession:
				notices = append(notices, struct {
					text  string
					green bool
				}{fmt.Sprintf(s.tr("%s applies connection parameters dynamically via native RPC sessions"), rtTitle), false})
			}
		}
		if len(notices) > 0 {
			ui.Row(c).FillWidth().Gap(6).Wrap().AlignItems(ui.Center).Children(func() {
				for _, n := range notices {
					bg, fg := settingsGlassTrackBg(p), p.TextMuted
					if n.green {
						bg, fg = p.SuccessSurface, p.Success
					}
					ui.Text(c, n.text).FontSize(10.5).TextColor(fg).
						Padding(2, 8).Radius(999).Background(bg).SingleLine()
				}
			})
		}
	})
}

func (s *desktop) renderTestConnectionBanner(c *ui.Context, p palette, res *app.TestProviderConnectionResult) {
	if res == nil {
		return
	}
	if res.OK {
		msg := fmt.Sprintf(s.tr("Connection verified · %dms · %d models found"), res.LatencyMs, res.ModelCount)
		ui.Row(c).FillWidth().Padding(8, 11).Gap(8).Radius(9).AlignItems(ui.Center).
			Background(p.SuccessSurface).Border(1, p.Success.Alpha(0.32)).Children(func() {
			ui.Icon(c, kubai.Check()).FontSize(12.5).TextColor(p.Success).Shrink(0)
			ui.Text(c, msg).FontSize(11.5).FontWeight(560).TextColor(p.Success).Grow(1).MinWidth(0)
		})
		return
	}
	ui.Row(c).FillWidth().Padding(8, 11).Gap(8).Radius(9).AlignItems(ui.Center).
		Background(p.DangerSurface).Border(1, p.Danger.Alpha(0.30)).Children(func() {
		ui.Text(c, res.Error).FontSize(11.5).TextColor(p.Danger).Grow(1).MinWidth(0)
	})
}

func (s *desktop) renderConnectedStatusPill(c *ui.Context, p palette, ok bool, label string) {
	bg, bd, fg := p.Surface, p.BorderSubtle, p.TextMuted
	if ok {
		bg, bd, fg = p.SuccessSurface, p.Success.Alpha(0.28), p.Success
	}
	ui.Row(c).Height(19).Padding(0, 7).Gap(4).Radius(999).AlignItems(ui.Center).Shrink(0).
		Background(bg).Border(1, bd).Children(func() {
		if ok {
			ui.Icon(c, kubai.Check()).FontSize(10).TextColor(fg).Shrink(0)
		}
		ui.Text(c, label).FontSize(10.5).FontWeight(580).TextColor(fg).SingleLine()
	})
}

func (s *desktop) settingsProviderModelsSection(c *ui.Context, p palette, idx int, narrow bool) {
	prov := &s.settingsDraft.ModelProviders[idx]
	provID := prov.ID
	api := domain.NormalizeProviderAPI(prov.API)
	parentAgents := domain.NormalizeCustomProviderAgents(api, prov.Agents)
	eligible := domain.CustomProviderRuntimes()
	logoRT := firstLogoRuntimeForProvider(parentAgents)

	enabledModels := 0
	for _, m := range prov.Models {
		if m.Enabled {
			enabledModels++
		}
	}

	ui.Column(c).FillWidth().Padding(13, 16).Gap(11).Children(func() {
		// Section Header + Model Search + Fetch + Manual Toggle
		ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Wrap().Children(func() {
			ui.Text(c, fmt.Sprintf("%s (%d/%d)", s.tr("Models"), enabledModels, len(prov.Models))).
				FontSize(13.5).FontWeight(600).TextColor(p.Text)
			if len(prov.Models) >= 4 || strings.TrimSpace(s.mp.modelFilter) != "" {
				field.Input(c.Key("mp-model-filter-"+provID), &s.mp.modelFilter, field.InputProps{
					Placeholder: s.tr("Search models…"),
					Size:        ltheme.Small,
				}).Width(190)
			}
			ui.Spacer(c)
			manLbl := s.tr("Add manually")
			if s.mp.manualAddOpen {
				manLbl = s.tr("Hide manual form")
			}
			settingsGlassButton(c, p, "mp-toggle-manual-"+provID, manLbl, kubai.Plus(), true, false, false, func() {
				s.mp.manualAddOpen = !s.mp.manualAddOpen
			})
			settingsGlassButton(c, p, "mp-fetch-models-"+provID, s.tr("Fetch models"), kubai.Download(), true, s.mp.fetching, strings.TrimSpace(prov.BaseURL) == "", func() {
				s.fetchRemoteProviderModels(s.settingsDraft.ModelProviders[idx])
			})
		})

		if s.mp.fetchErr != "" {
			ui.Row(c).FillWidth().Padding(8, 11).Gap(8).Radius(9).AlignItems(ui.Center).
				Background(p.DangerSurface).Border(1, p.Danger.Alpha(0.30)).Children(func() {
				ui.Text(c, s.mp.fetchErr).FontSize(11.5).TextColor(p.Danger).Grow(1).MinWidth(0)
				dismiss := ui.ButtonBase(c.Key("mp-fetch-err-x")).Label(s.tr("Close")).
					Size(20, 20).Radius(5).Center().Cursor(ui.CursorPointer)
				dismiss.Children(func() { ui.Icon(c, kubai.X()).FontSize(11).TextColor(p.Danger) }).
					OnClick(func() { s.mp.fetchErr = "" })
			})
		}
		if len(s.mp.fetched) > 0 {
			s.renderFetchedModelsDrawer(c, p, idx)
		}

		// Manual Add Model Form (expanded when toggled OR when provider has no models yet)
		if s.mp.manualAddOpen || len(prov.Models) == 0 {
			ui.Column(c.Key("mp-add-model-box-"+provID)).FillWidth().Padding(10, 12).Gap(8).Radius(10).
				Background(settingsGlassTrackBg(p)).Border(1, p.BorderSubtle).Children(func() {
				ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(6).Children(func() {
					ui.Icon(c, kubai.Plus()).FontSize(12).TextColor(p.Accent).Shrink(0)
					ui.Text(c, s.tr("Add model manually")).FontSize(12).FontWeight(580).TextColor(p.Text)
				})
				idField := func() {
					field.Input(c.Key("mp-new-mid-"+provID), &s.mp.newModelID, field.InputProps{
						Placeholder: s.tr("Model ID (e.g. deepseek-chat)"),
						Size:        ltheme.Small,
					}).Grow(2).MinWidth(140)
				}
				nameField := func() {
					field.Input(c.Key("mp-new-mname-"+provID), &s.mp.newModelName, field.InputProps{
						Placeholder: s.tr("Display name (optional)"),
						Size:        ltheme.Small,
					}).Grow(2).MinWidth(120)
				}
				ctxField := func() {
					field.Input(c.Key("mp-new-mctx-"+provID), &s.mp.newModelCtx, field.InputProps{
						Placeholder: s.tr("Context (e.g. 128000)"),
						Size:        ltheme.Small,
					}).Width(130)
				}
				if narrow {
					idField()
					nameField()
					ctxField()
				} else {
					ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
						idField()
						nameField()
						ctxField()
					})
				}

				ui.Row(c).FillWidth().Gap(8).Wrap().AlignItems(ui.Center).Children(func() {
					s.renderSmallTogglePill(c, p, "mp-new-reason-"+provID, s.tr("Reasoning"), s.mp.newModelReason, func() {
						s.mp.newModelReason = !s.mp.newModelReason
					})
					s.renderSmallTogglePill(c, p, "mp-new-vision-"+provID, s.tr("Vision"), s.mp.newModelVision, func() {
						s.mp.newModelVision = !s.mp.newModelVision
					})
					ui.Text(c, s.tr("Agents:")).FontSize(11).TextColor(p.TextSubtle).SingleLine()
					effNewAgents := s.mp.newModelAgents
					if len(effNewAgents) == 0 {
						effNewAgents = parentAgents
					}
					for _, desc := range eligible {
						rtID := desc.ID
						allowed := slices.Contains(parentAgents, rtID) && domain.ProviderAPISupportsRuntime(api, rtID)
						sel := allowed && slices.Contains(effNewAgents, rtID)
						s.renderCompactModelAgentChip(c, p, "mp-new-agent-"+provID+"-"+rtID, rtID, sel, !allowed, func() {
							s.mp.newModelAgents = toggleAgentInOverride(api, effNewAgents, rtID)
						})
					}
					ui.Spacer(c)
					lobeBtn(c, p, "mp-add-model-submit-"+provID, s.tr("Add model"), btnOpts{
						Variant:  action.Primary,
						Size:     ltheme.Small,
						Icon:     kubai.Plus(),
						Disabled: strings.TrimSpace(s.mp.newModelID) == "",
					}).OnClick(func() {
						s.commitManualModelAdd(idx)
					})
				})
			})
		}

		if len(prov.Models) == 0 {
			ui.Row(c).FillWidth().Padding(10, 10).Justify(ui.Center).Children(func() {
				ui.Text(c, s.tr("No models configured for this provider yet. Fetch models or add one above.")).
					FontSize(12).TextColor(p.TextSubtle)
			})
			return
		}

		mq := strings.ToLower(strings.TrimSpace(s.mp.modelFilter))
		ui.Column(c).FillWidth().Gap(6).Children(func() {
			shownModels := 0
			for mi := range prov.Models {
				mIdx := mi
				m := prov.Models[mIdx]
				if mq != "" && !strings.Contains(strings.ToLower(m.ID), mq) && !strings.Contains(strings.ToLower(m.Name), mq) {
					continue
				}
				shownModels++
				effAgents := m.EffectiveAgents(*prov)
				row := ui.Row(c.Key(fmt.Sprintf("mp-model-%s-%d", provID, mIdx))).FillWidth().
					Padding(8, 10).Gap(8).Radius(9).AlignItems(ui.Center).
					Background(settingsGlassTint(p, 0.44, 0.36)).Border(1, p.BorderSubtle)
				row.Children(func() {
					nebulaToggleSwitch(c, p, fmt.Sprintf("mp-m-en-%s-%d", provID, mIdx), m.Name, m.Enabled, false, func(next bool) {
						s.settingsDraft.ModelProviders[idx].Models[mIdx].Enabled = next
					})
					modelLogo(c, logoRT, provID+"/"+m.ID, 16)
					ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
						ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
							nameCol := p.Text
							if !m.Enabled {
								nameCol = p.TextSubtle
							}
							ui.Text(c, m.Name).FontSize(12.5).FontWeight(570).TextColor(nameCol).SingleLine().Ellipsis("…").MinWidth(0)
							if strings.HasPrefix(strings.ToLower(m.ID), "group/") {
								ui.Text(c, s.tr("Group")).FontSize(9.5).FontWeight(580).TextColor(p.Accent).
									Padding(1, 5).Radius(4).Background(p.AccentSurface).SingleLine().Shrink(0)
							}
							if m.ContextWindow > 0 {
								ui.Text(c, formatModelContextBadge(logoRT, domain.ModelInfo{
									ID:            m.ID,
									ContextWindow: &domain.ContextWindowInfo{Default: m.ContextWindow},
								})).Font(p.CodeFont).FontSize(10).TextColor(p.TextSubtle).
									Padding(1, 5).Radius(4).Background(settingsGlassTrackBg(p)).SingleLine().Shrink(0)
							}
						})
						ui.Text(c, provID+"/"+m.ID).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
					})

					s.renderSmallTogglePill(c, p, fmt.Sprintf("mp-m-rs-%s-%d", provID, mIdx), s.tr("Reasoning"), m.Reasoning, func() {
						s.settingsDraft.ModelProviders[idx].Models[mIdx].Reasoning = !s.settingsDraft.ModelProviders[idx].Models[mIdx].Reasoning
					})

					ui.Row(c).Gap(4).AlignItems(ui.Center).Shrink(0).Children(func() {
						for _, desc := range eligible {
							rtID := desc.ID
							allowed := slices.Contains(parentAgents, rtID) && domain.ProviderAPISupportsRuntime(api, rtID)
							active := allowed && slices.Contains(effAgents, rtID)
							s.renderCompactModelAgentChip(c, p, fmt.Sprintf("mp-m-ag-%s-%d-%s", provID, mIdx, rtID), rtID, active, !allowed, func() {
								s.settingsDraft.ModelProviders[idx].Models[mIdx].Agents = toggleAgentInOverride(api, effAgents, rtID)
							})
						}
					})

					rmBtn := ui.ButtonBase(c.Key(fmt.Sprintf("mp-m-rm-%s-%d", provID, mIdx))).Label(s.tr("Remove model")).
						Size(24, 24).Radius(6).Center().Shrink(0).Cursor(ui.CursorPointer)
					if rmBtn.Hovered() {
						rmBtn.Background(p.DangerSurface)
					}
					rmBtn.Children(func() {
						ui.Icon(c, kubai.X()).FontSize(12).TextColor(p.TextMuted)
					}).OnClick(func() {
						list := s.settingsDraft.ModelProviders[idx].Models
						s.settingsDraft.ModelProviders[idx].Models = append(list[:mIdx], list[mIdx+1:]...)
					})
				})
			}
			if shownModels == 0 {
				ui.Text(c, s.tr("No matching models")).FontSize(12).TextColor(p.TextSubtle).Padding(10, 4)
			}
		})
	})
}

func (s *desktop) renderFetchedModelsDrawer(c *ui.Context, p palette, idx int) {
	prov := &s.settingsDraft.ModelProviders[idx]
	logoRT := firstLogoRuntimeForProvider(domain.NormalizeCustomProviderAgents(prov.API, prov.Agents))
	existing := make(map[string]bool, len(prov.Models))
	for _, m := range prov.Models {
		existing[strings.ToLower(m.ID)] = true
	}
	q := strings.ToLower(strings.TrimSpace(s.mp.fetchFilter))
	var visible []domain.CustomModelEntry
	for _, fm := range s.mp.fetched {
		if q == "" || strings.Contains(strings.ToLower(fm.ID), q) || strings.Contains(strings.ToLower(fm.Name), q) {
			visible = append(visible, fm)
		}
	}

	ui.Column(c.Key("mp-fetched-drawer")).FillWidth().Padding(10, 12).Gap(8).Radius(10).
		Background(p.AccentSurface.Alpha(0.45)).Border(1, p.Accent.Alpha(0.30)).Children(func() {
		ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
			ui.Text(c, fmt.Sprintf(s.tr("Fetched %d models"), len(s.mp.fetched))).
				FontSize(12).FontWeight(620).TextColor(p.Text).SingleLine()
			field.Input(c.Key("mp-fetch-filter"), &s.mp.fetchFilter, field.InputProps{
				Placeholder: s.tr("Filter fetched models…"),
				Size:        ltheme.Small,
			}).Grow(1).MinWidth(100)
			settingsGlassButton(c, p, "mp-fetch-close", s.tr("Done"), kubai.Check(), true, false, false, func() {
				s.mp.fetched = nil
				s.mp.fetchFilter = ""
			})
		})

		ui.Scroll(c.Key("mp-fetched-scroll")).FillWidth().MaxHeight(196).Children(func() {
			ui.Column(c).FillWidth().Gap(3).Children(func() {
				maxShow := min(len(visible), 80)
				for i := 0; i < maxShow; i++ {
					fm := visible[i]
					added := existing[strings.ToLower(fm.ID)]
					ui.Row(c.Key("mp-fm-"+fm.ID)).FillWidth().Padding(5, 8).Gap(8).Radius(7).AlignItems(ui.Center).
						Background(settingsGlassTint(p, 0.55, 0.45)).Border(1, p.BorderSubtle).Children(func() {
						modelLogo(c, logoRT, prov.ID+"/"+fm.ID, 14)
						ui.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
							ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
								ui.Text(c, fm.Name).FontSize(12).FontWeight(550).TextColor(p.Text).SingleLine().Ellipsis("…").MinWidth(0)
								if strings.HasPrefix(strings.ToLower(fm.ID), "group/") {
									ui.Text(c, s.tr("Group")).FontSize(9.5).FontWeight(580).TextColor(p.Accent).
										Padding(1, 5).Radius(4).Background(p.AccentSurface).SingleLine().Shrink(0)
								}
							})
							ui.Text(c, fm.ID).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
						})
						if fm.Reasoning {
							ui.Text(c, s.tr("Reasoning")).FontSize(10).TextColor(p.Accent).
								Padding(1, 5).Radius(999).Background(p.AccentSurface).SingleLine().Shrink(0)
						}
						lbl := "+ " + s.tr("Add")
						if added {
							lbl = "✓ " + s.tr("Added")
						}
						btn := ui.ButtonBase(c.Key("mp-fm-add-"+fm.ID)).Label(lbl).
							Height(22).Padding(0, 8).Radius(6).AlignItems(ui.Center).Cursor(ui.CursorPointer)
						if added {
							btn.Background(p.SuccessSurface).Border(1, p.Success.Alpha(0.32))
						} else if btn.Hovered() {
							btn.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.45))
						} else {
							btn.Background(settingsGlassControlBg(p, false)).Border(1, p.Border)
						}
						btn.Children(func() {
							col := p.Text
							if added {
								col = p.Success
							}
							ui.Text(c, lbl).FontSize(11).FontWeight(560).TextColor(col).SingleLine()
						}).OnClick(func() {
							if added {
								s.settingsDraft.ModelProviders[idx].Models = slices.DeleteFunc(
									s.settingsDraft.ModelProviders[idx].Models,
									func(e domain.CustomModelEntry) bool { return strings.EqualFold(e.ID, fm.ID) },
								)
							} else {
								entry := fm.Clone(s.settingsDraft.ModelProviders[idx].API)
								entry.Enabled = true
								s.settingsDraft.ModelProviders[idx].Models = append(s.settingsDraft.ModelProviders[idx].Models, entry)
							}
						})
					})
				}
				if len(visible) > maxShow {
					ui.Text(c, fmt.Sprintf(s.tr("Showing first %d of %d matching models — refine search to narrow."), maxShow, len(visible))).
						FontSize(11).TextColor(p.TextSubtle).Padding(4, 6)
				}
			})
		})
	})
}

func (s *desktop) settingsModelProvidersFooter(c *ui.Context, p palette, padX, maxW float32) {
	if s.mp.wizardOpen {
		return
	}
	dirty := s.modelProvidersDirty()
	ui.Row(c.Key("settings-mp-footer")).FillWidth().Shrink(0).Justify(ui.Center).
		Padding(12, padX).Material(translucentGlassMaterial(p, settingsRailBase(p), 0.56, 0.50)).
		BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle).Children(func() {
		ui.Row(c).FillWidth().MaxWidth(maxW).MinWidth(0).Gap(10).AlignItems(ui.Center).Children(func() {
			if dirty {
				ui.Box(c).Size(7, 7).Radius(4).Background(p.Warning).Shrink(0)
				ui.Text(c, s.tr("Unsaved changes")).FontSize(12).FontWeight(540).TextColor(p.Warning).Grow(1)
			} else {
				ui.Text(c, s.tr("Custom models appear immediately in the model picker for enabled agents after saving.")).
					FontSize(12).TextColor(p.TextSubtle).Grow(1)
			}

			if p.Nebula {
				nebulaSecondaryButton(c, p, "mp-reset-btn", s.tr("Revert"), kubai.RotateCcw(), 28, !dirty || s.settingsSaving, s.resetModelProvidersDraft)
				nebulaGradientButton(c, p, "mp-save-btn", s.tr("Save & apply"), kubai.Save(), 28, !dirty || s.settingsSaving, s.saveModelProvidersDraft)
			} else {
				lobeBtn(c, p, "mp-reset-btn", s.tr("Revert"), btnOpts{
					Variant:  action.Default,
					Size:     ltheme.Small,
					Icon:     kubai.RotateCcw(),
					Disabled: !dirty || s.settingsSaving,
				}).OnClick(s.resetModelProvidersDraft)

				lobeBtn(c, p, "mp-save-btn", s.tr("Save & apply"), btnOpts{
					Variant:  action.Primary,
					Size:     ltheme.Small,
					Icon:     kubai.Save(),
					Loading:  s.settingsSaving,
					Disabled: !dirty,
				}).OnClick(s.saveModelProvidersDraft)
			}
		})
	})
}

func (s *desktop) renderAgentSelectChip(c *ui.Context, p palette, key, rt string, cap *domain.CustomProviderCapability, selected, disabled bool, onClick func()) {
	spec := agentColors(rt, p.Dark)
	btn := ui.ButtonBase(c.Key(key)).Label(runtimeName(rt)).
		Height(28).Padding(0, 10, 0, 6).Gap(6).Radius(999).
		AlignItems(ui.Center).Shrink(0).Disabled(disabled).Transition(p.Transition)
	switch {
	case disabled:
		btn.Opacity(0.42).Cursor(ui.CursorNotAllowed).Background(settingsGlassTrackBg(p)).Border(1, p.BorderSubtle)
	case selected:
		btn.Cursor(ui.CursorPointer).Background(spec.Acc2.Alpha(0.16)).Border(1, spec.Acc2.Alpha(0.55))
	case btn.Hovered():
		btn.Cursor(ui.CursorPointer).Background(settingsGlassHoverBg(p)).Border(1, p.BorderStrong)
	default:
		btn.Cursor(ui.CursorPointer).Background(settingsGlassTint(p, 0.45, 0.36)).Border(1, p.Border)
	}
	btn.Children(func() {
		agentTileBadge(c, rt, p.Dark, 16, selected)
		col := p.TextMuted
		fw := 520
		if selected {
			col = p.Text
			fw = 620
		}
		ui.Text(c, runtimeName(rt)).FontSize(12).FontWeight(fw).TextColor(col).SingleLine()
		if selected {
			ui.Icon(c, kubai.Check()).FontSize(11).TextColor(spec.Acc).Shrink(0)
		}
	})
	if !disabled && onClick != nil {
		btn.OnClick(onClick)
	}
	if disabled && cap != nil && len(cap.SupportedAPIs) > 0 {
		overlay.Tooltip(c, btn, fmt.Sprintf(s.tr("Supported protocols: %s"), formatSupportedProtocolList(cap)), overlay.TooltipProps{})
	}
}

func (s *desktop) renderCompactModelAgentChip(c *ui.Context, p palette, key, rt string, active, disabled bool, onClick func()) {
	spec := agentColors(rt, p.Dark)
	btn := ui.ButtonBase(c.Key(key)).Label(runtimeName(rt)).
		Height(22).Padding(0, 7, 0, 4).Gap(4).Radius(999).
		AlignItems(ui.Center).Shrink(0).Disabled(disabled).Transition(p.Transition)
	switch {
	case disabled:
		btn.Opacity(0.32).Cursor(ui.CursorNotAllowed).Background(settingsGlassTrackBg(p)).Border(1, p.BorderSubtle)
	case active:
		btn.Cursor(ui.CursorPointer).Background(spec.Acc2.Alpha(0.18)).Border(1, spec.Acc2.Alpha(0.52))
	case btn.Hovered():
		btn.Cursor(ui.CursorPointer).Background(settingsGlassHoverBg(p)).Border(1, p.Border)
	default:
		btn.Cursor(ui.CursorPointer).Background(ui.Transparent).Border(1, p.BorderSubtle)
	}
	btn.Children(func() {
		agentTileBadge(c, rt, p.Dark, 13, false)
		col := p.TextSubtle
		fw := 500
		if active {
			col = p.Text
			fw = 600
		}
		ui.Text(c, runtimeName(rt)).FontSize(10.5).FontWeight(fw).TextColor(col).SingleLine()
	})
	if !disabled && onClick != nil {
		btn.OnClick(onClick)
	}
}

func (s *desktop) renderSmallTogglePill(c *ui.Context, p palette, key, label string, active bool, onClick func()) {
	btn := ui.ButtonBase(c.Key(key)).Label(label).
		Height(22).Padding(0, 8).Gap(4).Radius(999).AlignItems(ui.Center).Shrink(0).Cursor(ui.CursorPointer).Transition(p.Transition)
	if active {
		btn.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.45))
	} else if btn.Hovered() {
		btn.Background(settingsGlassHoverBg(p)).Border(1, p.Border)
	} else {
		btn.Background(ui.Transparent).Border(1, p.BorderSubtle)
	}
	btn.Children(func() {
		col := p.TextSubtle
		fw := 500
		if active {
			col = p.Accent
			fw = 600
		}
		ui.Text(c, label).FontSize(10.5).FontWeight(fw).TextColor(col).SingleLine()
	}).OnClick(onClick)
}

func (s *desktop) miniAgentBadge(c *ui.Context, p palette, rt string) {
	spec := agentColors(rt, p.Dark)
	ui.Row(c).Height(16).Padding(0, 5).Radius(999).AlignItems(ui.Center).Shrink(0).
		Background(spec.Acc2.Alpha(0.14)).Border(1, spec.Acc2.Alpha(0.32)).Children(func() {
		ui.Text(c, runtimeName(rt)).FontSize(9.5).FontWeight(600).TextColor(spec.Acc).SingleLine()
	})
}

func toggleAgentInOverride(api domain.ProviderAPI, current []string, rtID string) []string {
	cur := slices.Clone(current)
	if slices.Contains(cur, rtID) {
		if len(cur) > 1 {
			cur = slices.DeleteFunc(cur, func(v string) bool { return v == rtID })
		}
	} else {
		cur = append(cur, rtID)
	}
	return domain.NormalizeCustomModelAgents(api, cur)
}

func firstLogoRuntimeForProvider(agents []string) string {
	for _, a := range agents {
		if strings.TrimSpace(a) != "" {
			return a
		}
	}
	ids := domain.CustomProviderRuntimeIDs()
	if len(ids) > 0 {
		return ids[0]
	}
	return ""
}

func formatSupportedProtocolList(cap *domain.CustomProviderCapability) string {
	if cap == nil {
		return ""
	}
	labels := make([]string, 0, len(cap.SupportedAPIs))
	for _, api := range cap.SupportedAPIs {
		labels = append(labels, providerProtocolShortLabel(api))
	}
	return strings.Join(labels, " / ")
}

func (s *desktop) apiKeyPlaceholder(api domain.ProviderAPI) string {
	switch domain.NormalizeProviderAPI(api) {
	case domain.ProviderAPIMagpie:
		return s.tr("magpie (local) or sk-magpie-...")
	case domain.ProviderAPIAnthropic:
		return s.tr("Anthropic x-api-key or $ANTHROPIC_AUTH_TOKEN")
	case domain.ProviderAPIGoogle:
		return "AIza... or $GEMINI_API_KEY"
	default:
		return "sk-... or $OPENAI_API_KEY"
	}
}

func (s *desktop) ensureSelectedModelProvider(providers []domain.CustomModelProvider) int {
	if s.mp.selectedID == builtinCodexProviderID {
		return -1
	}
	for i, p := range providers {
		if p.ID == s.mp.selectedID {
			return i
		}
	}
	if len(providers) > 0 && s.mp.selectedID != "" {
		s.mp.selectedID = providers[0].ID
		return 0
	}
	s.mp.selectedID = builtinCodexProviderID
	return -1
}

func (s *desktop) selectModelProvider(id string) {
	if s.mp.selectedID == id {
		return
	}
	s.mp.selectedID = id
	s.mp.showAPIKey = false
	s.mp.testResult = nil
	s.mp.fetched = nil
	s.mp.fetchErr = ""
	s.mp.fetchFilter = ""
	s.mp.modelFilter = ""
	s.mp.manualAddOpen = false
	s.mp.newModelID = ""
	s.mp.newModelName = ""
	s.mp.newModelCtx = ""
	s.mp.newModelAgents = nil
}

func (s *desktop) moveModelProvider(idx, delta int) {
	list := s.settingsDraft.ModelProviders
	next := idx + delta
	if idx < 0 || idx >= len(list) || next < 0 || next >= len(list) {
		return
	}
	list[idx], list[next] = list[next], list[idx]
}

func (s *desktop) nextUniqueProviderID(raw string) string {
	used := make(map[string]bool, len(s.settingsDraft.ModelProviders))
	for _, existing := range s.settingsDraft.ModelProviders {
		used[strings.ToLower(existing.ID)] = true
	}
	baseID := domain.SanitizeProviderSlug(raw)
	if baseID == "" {
		baseID = "custom"
	}
	id := baseID
	for n := 2; used[strings.ToLower(id)]; n++ {
		id = fmt.Sprintf("%s-%d", baseID, n)
	}
	return id
}

func (s *desktop) addProviderFromPreset(pre domain.CustomProviderPreset) {
	s.ensureSettingsInit()
	id := s.nextUniqueProviderID(pre.ID)
	baseName := s.tr(pre.Name)
	name := baseName
	if id != domain.SanitizeProviderSlug(pre.ID) {
		name = fmt.Sprintf("%s (%s)", baseName, id)
	}
	models := make([]domain.CustomModelEntry, len(pre.DefaultModels))
	for i, m := range pre.DefaultModels {
		models[i] = m.Clone(pre.API)
	}
	prov := domain.CustomModelProvider{
		ID:      id,
		Name:    name,
		API:     pre.API,
		BaseURL: pre.BaseURL,
		Enabled: true,
		Agents:  domain.NormalizeCustomProviderAgents(pre.API, pre.DefaultAgents),
		Models:  models,
	}
	s.settingsDraft.ModelProviders = append(s.settingsDraft.ModelProviders, prov)
	s.closeAddProviderWizard()
	s.selectModelProvider(prov.ID)
	s.mp.showAPIKey = true
}

func (s *desktop) removeModelProviderAt(idx int) {
	list := s.settingsDraft.ModelProviders
	if idx < 0 || idx >= len(list) {
		return
	}
	s.settingsDraft.ModelProviders = append(list[:idx], list[idx+1:]...)
	if len(s.settingsDraft.ModelProviders) == 0 {
		s.selectModelProvider(builtinCodexProviderID)
	} else {
		nextIdx := min(idx, len(s.settingsDraft.ModelProviders)-1)
		s.selectModelProvider(s.settingsDraft.ModelProviders[nextIdx].ID)
	}
}

func (s *desktop) commitManualModelAdd(idx int) {
	if idx < 0 || idx >= len(s.settingsDraft.ModelProviders) {
		return
	}
	mid := strings.TrimSpace(s.mp.newModelID)
	if mid == "" {
		return
	}
	prov := &s.settingsDraft.ModelProviders[idx]
	for _, existing := range prov.Models {
		if strings.EqualFold(existing.ID, mid) {
			s.pushWarningToast(s.tr("Model ID already exists in this provider"))
			return
		}
	}
	name := strings.TrimSpace(s.mp.newModelName)
	if name == "" {
		name = mid
	}
	var ctxWin int64
	if rawCtx := strings.TrimSpace(s.mp.newModelCtx); rawCtx != "" {
		if parsed, err := strconv.ParseInt(strings.ReplaceAll(rawCtx, "_", ""), 10, 64); err == nil && parsed > 0 {
			ctxWin = parsed
		}
	}
	entry := domain.CustomModelEntry{
		ID:            mid,
		Name:          name,
		Enabled:       true,
		Reasoning:     s.mp.newModelReason,
		ContextWindow: ctxWin,
		InputImages:   s.mp.newModelVision,
		Agents:        domain.NormalizeCustomModelAgents(prov.API, s.mp.newModelAgents),
	}
	prov.Models = append(prov.Models, entry.Clone(prov.API))
	s.mp.newModelID = ""
	s.mp.newModelName = ""
	s.mp.newModelCtx = ""
	s.mp.newModelReason = false
	s.mp.newModelVision = false
	s.mp.newModelAgents = nil
}

func providerProtocolShortLabelFor(s *desktop, api domain.ProviderAPI) string {
	if domain.NormalizeProviderAPI(api) == domain.ProviderAPIMagpie {
		return s.tr("Magpie")
	}
	return providerProtocolShortLabel(api)
}

func providerProtocolShortLabel(api domain.ProviderAPI) string {
	switch domain.NormalizeProviderAPI(api) {
	case domain.ProviderAPIOpenAIResponses:
		return "Responses"
	case domain.ProviderAPIGoogle:
		return "Gemini"
	case domain.ProviderAPIAnthropic:
		return "Anthropic"
	case domain.ProviderAPIMagpie:
		return "Magpie"
	default:
		return "OpenAI Chat"
	}
}

func providerProtocolFullLabel(api domain.ProviderAPI) string {
	var base string
	switch domain.NormalizeProviderAPI(api) {
	case domain.ProviderAPIOpenAIResponses:
		base = "OpenAI Responses API"
	case domain.ProviderAPIGoogle:
		base = "Google Gemini API"
	case domain.ProviderAPIAnthropic:
		base = "Anthropic Messages API"
	case domain.ProviderAPIMagpie:
		base = "Magpie Multi-Protocol Gateway"
	default:
		base = "OpenAI Chat Completions API"
	}
	var names []string
	for _, desc := range domain.RuntimesSupportingProviderAPI(api) {
		names = append(names, desc.Short)
	}
	if len(names) == 0 {
		return base
	}
	return base + " · " + strings.Join(names, " · ")
}

func maskSecretKey(raw string) string {
	s := strings.TrimSpace(raw)
	if len(s) <= 8 {
		return "••••••••"
	}
	return s[:4] + "••••••••" + s[len(s)-4:]
}
