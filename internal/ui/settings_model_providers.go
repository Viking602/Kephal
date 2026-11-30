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

const (
	builtinCodexProviderID = "__builtin_codex__"
	modelCatalogID         = "__model_catalog__"
	localMagpieCatalogID   = "__local_magpie__"
)

type modelProvidersUIState struct {
	selectedID     string
	presetPicker   bool // legacy alias kept in sync with wizardOpen for tests
	wizardOpen     bool
	wizardStep     int // 1 = Choose provider, 2 = Connect & test, 3 = Choose models
	wizDraft       domain.CustomModelProvider
	wizShowKey     bool
	wizTestResult  *app.TestProviderConnectionResult
	wizFetching    bool
	wizFetchID     uint64
	wizFetchErr    string
	wizModelFilter string
	wizModelScope  string // "" | "groups"
	wizModelList   ui.ListState
	wizHeadersOpen bool
	wizNewHdrKey   string
	wizNewHdrVal   string

	showAPIKey     bool
	headersOpen    bool
	newHeaderKey   string
	newHeaderVal   string
	testing        bool
	testResult     *app.TestProviderConnectionResult
	newModelID     string
	newModelName   string
	newModelCtx    string
	newModelMaxTok string
	newModelReason bool
	newModelVision bool
	newModelAgents []string
	fetching       bool
	fetchErr       string
	fetched        []domain.CustomModelEntry
	fetchFilter    string
	fetchedList    ui.ListState
	providerModels ui.ListState
	codexHostAuth  *agent.AccountInfo

	agentFilter     string
	providerSearch  string
	modelFilter     string
	modelScope      string // "" | "enabled" | "groups"
	manualAddOpen   bool
	editingModelIdx int // 1-based index of inline-expanded model editor; 0 = none
	editModelCtx    string
	editModelMaxTok string
	catalogAgent    string
	catalogQuery    string
	catalogList     ui.ListState

	magpieStatus         *app.MagpieStatus
	magpieProviderStatus map[string]app.MagpieStatus
	magpieDetecting      bool
	magpieProbed         bool
	magpieSyncing        bool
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

func (s *desktop) configuredLocalMagpie(providers []domain.CustomModelProvider) int {
	root := s.defaultMagpieBaseURL()
	return slices.IndexFunc(providers, func(p domain.CustomModelProvider) bool {
		return domain.NormalizeProviderAPI(p.API) == domain.ProviderAPIMagpie &&
			strings.EqualFold(domain.MagpieBaseRootURL(p.BaseURL), root)
	})
}

// Tab 10: Refactored Multi-Protocol Model Providers Studio & 3-Step Add Provider Wizard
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
		s.tr("Connect Anthropic, Codex Responses, OpenAI Chat, Gemini, and Magpie gateways across Claude Code, Codex, Pi, and DimAgent."),
		func() {
			if s.mp.wizardOpen {
				settingsGlassButton(c, p, "mp-close-wizard-top", s.tr("Close"), kubai.X(), true, false, false, func() {
					s.closeAddProviderWizard()
				})
				return
			}
			ui.Row(c).Gap(7).AlignItems(ui.Center).Wrap().Children(func() {
				settingsGlassButton(c, p, "mp-refresh-catalog", s.tr("Refresh models"), kubai.RefreshCw(), true, s.probing || s.mp.magpieDetecting, !s.connected, func() {
					s.probeWith(true)
					s.detectLocalMagpieAsync()
				})
				lobeBtn(c, p, "mp-add-provider-btn", s.tr("Add provider"), btnOpts{
					Variant: action.Primary,
					Size:    ltheme.Small,
					Icon:    kubai.Plus(),
				}).OnClick(s.openAddProviderWizard)
			})
		},
	)

	if s.mp.wizardOpen {
		s.settingsAddProviderWizard(c, p, narrow)
		return
	}

	providers := s.settingsDraft.ModelProviders
	selectedIdx := s.ensureSelectedModelProvider(providers)
	renderDetail := func() {
		switch s.mp.selectedID {
		case builtinCodexProviderID:
			s.settingsBuiltinCodexDetail(c, p, narrow)
		case modelCatalogID:
			s.settingsAgentModelCatalog(c, p)
		case localMagpieCatalogID:
			s.settingsLocalMagpieCatalog(c, p)
		default:
			if selectedIdx >= 0 && selectedIdx < len(providers) {
				s.settingsProviderDetailEditor(c, p, selectedIdx, narrow)
			}
		}
	}

	// Top capability & agent filter matrix
	s.settingsAgentCompatStrip(c, p, providers, narrow)

	if narrow {
		ui.Column(c.Key("mp-workbench-narrow")).FillWidth().Gap(12).Children(func() {
			s.settingsProviderRail(c, p, providers, selectedIdx)
			renderDetail()
		})
		return
	}

	ui.Row(c.Key("mp-workbench")).FillWidth().Gap(14).AlignItems(ui.Start).Children(func() {
		ui.Column(c).Width(272).Shrink(0).Children(func() {
			s.settingsProviderRail(c, p, providers, selectedIdx)
		})
		ui.Column(c).Grow(1).MinWidth(0).Children(renderDetail)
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
			ui.Text(c, s.tr("Click an agent to filter providers")).FontSize(11).TextColor(p.TextSubtle.Alpha(0.75)).SingleLine().Ellipsis("…")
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
							Grow(1).Basis(0).MinWidth(0).Height(82).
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
								fw := 570
								if selected {
									nameCol = p.Text
									fw = 650
								}
								ui.Text(c, runtimeName(rtID)).FontSize(12.5).FontWeight(fw).TextColor(nameCol).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
								if cnt > 0 {
									ui.Row(c).Height(18).Padding(0, 6).Radius(999).AlignItems(ui.Center).Shrink(0).
										Background(spec.Acc2.Alpha(0.16)).Children(func() {
										ui.Text(c, strconv.Itoa(cnt)).Font(p.CodeFont).FontSize(10.5).FontWeight(640).TextColor(spec.Acc).SingleLine()
									})
								}
							})

							// Show protocol pills (compact wrap-safe strip)
							ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(3).Clip().Children(func() {
								for _, api := range cap.SupportedAPIs {
									ui.Text(c, providerProtocolCompactLabel(api)).FontSize(9.5).FontWeight(550).TextColor(p.TextMuted).
										Padding(1, 5).Radius(4).Background(settingsGlassTrackBg(p)).SingleLine().Shrink(0)
								}
							})

							ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(5).Children(func() {
								ui.Text(c, providerConfigModeLabel(s, cap.ConfigMode)).FontSize(10).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
								ui.Text(c, "+ Magpie").FontSize(9.5).FontWeight(560).TextColor(p.Accent.Alpha(0.85)).SingleLine().Shrink(0)
							})
						}).OnClick(func() {
							if strings.EqualFold(s.mp.agentFilter, rtID) {
								s.mp.agentFilter = ""
							} else {
								s.mp.agentFilter = rtID
							}
						})
					}
					for pad := rowEnd - rowStart; pad < cols; pad++ {
						ui.Box(c).Grow(1).Basis(0).MinWidth(0).Height(82)
					}
				})
			}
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
			ui.Box(c).Size(38, 38).Radius(10).Center().Shrink(0).
				Background(tileBg).Border(1, tileBd).Children(func() {
				runtimeLogoTinted(c, "openai", 20, tileFg)
			})
			ui.Column(c).Grow(1).MinWidth(0).Gap(3).Children(func() {
				ui.Row(c).Gap(7).AlignItems(ui.Center).Wrap().Children(func() {
					ui.Text(c, "OpenAI (Codex)").FontSize(15).FontWeight(650).TextColor(p.Text).SingleLine()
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
						FontSize(11.5).FontWeight(560).TextColor(p.Success).SingleLine()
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
	hasLocalMagpie := s.configuredLocalMagpie(providers) >= 0
	magpieSt := s.mp.magpieStatus

	agentFilter := strings.ToLower(strings.TrimSpace(s.mp.agentFilter))
	searchQ := strings.ToLower(strings.TrimSpace(s.mp.providerSearch))

	s.settingsFlatGroup(c, p, fmt.Sprintf("%s (%d)", s.tr("Providers"), len(providers)+1), func() {
		ui.Column(c).FillWidth().Padding(8, 8).Gap(6).Children(func() {
			s.settingsModelCatalogButton(c, p)
			if len(providers) >= 2 || searchQ != "" {
				field.Input(c.Key("mp-rail-search"), &s.mp.providerSearch, field.InputProps{
					Placeholder: s.tr("Search providers…"),
					Size:        ltheme.Small,
				}).FillWidth()
			}

			// Built-in OpenAI (Codex) local bridge source
			if (agentFilter == "" || agentFilter == "codex" || (bridgeOn && slices.Contains(syncedIDs, agentFilter))) &&
				(searchQ == "" || strings.Contains("openai codex", searchQ)) {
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
							fw, col := 560, p.TextMuted
							if codexActive {
								fw, col = 640, p.Text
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

			// Quick Magpie Gateway discovery card when not yet added as a provider
			if !hasLocalMagpie && (searchQ == "" || strings.Contains("magpie", searchQ)) {
				mRunning := magpieSt != nil && magpieSt.Running
				mInstalled := magpieSt != nil && magpieSt.Installed
				mBtn := ui.ButtonBase(c.Key("mp-rail-quick-magpie")).Label(s.tr("Magpie (Local Gateway)")).
					FillWidth().Padding(8, 10).Gap(9).Radius(9).
					AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).Transition(p.Transition)
				if s.mp.selectedID == localMagpieCatalogID {
					mBtn.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.45))
				} else if mBtn.Hovered() {
					mBtn.Background(p.AccentSurface.Alpha(0.65)).Border(1, p.Accent.Alpha(0.42))
				} else if mRunning {
					mBtn.Background(p.SuccessSurface.Alpha(0.45)).Border(1, p.Success.Alpha(0.30))
				} else {
					mBtn.Background(settingsGlassTint(p, 0.42, 0.34)).Border(1, p.BorderSubtle)
				}
				mBtn.Children(func() {
					runtimeLogoTinted(c, "magpie", 18, p.Text)
					ui.Column(c).Grow(1).MinWidth(0).Gap(3).Children(func() {
						ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(5).Children(func() {
							ui.Text(c, s.tr("Magpie")).FontSize(12).FontWeight(600).TextColor(p.Text).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
							switch {
							case mRunning:
								lbl := s.tr("Running")
								if magpieSt.Version != "" {
									lbl = "v" + magpieSt.Version
								}
								ui.Text(c, lbl).Font(p.CodeFont).FontSize(9.5).FontWeight(600).TextColor(p.Success).
									Padding(1, 5).Radius(999).Background(p.SuccessSurface).SingleLine().Shrink(0)
							case mInstalled:
								ui.Text(c, s.tr("Not running")).FontSize(9.5).FontWeight(580).TextColor(p.TextMuted).
									Padding(1, 5).Radius(999).Background(p.AccentSurface).SingleLine().Shrink(0)
							default:
								ui.Text(c, s.tr("Connect")).FontSize(9.5).FontWeight(580).TextColor(p.Accent).
									Padding(1, 5).Radius(999).Background(p.AccentSurface).SingleLine().Shrink(0)
							}
						})
						sub := s.tr("Multi-protocol local gateway")
						if mRunning {
							if magpieSt.GroupCount > 0 {
								sub = fmt.Sprintf(s.tr("%d models (%d groups)"), magpieSt.ModelCount, magpieSt.GroupCount)
							} else {
								sub = fmt.Sprintf(s.tr("%d models"), magpieSt.ModelCount)
							}
						}
						ui.Text(c, sub).FontSize(10.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
					})
				}).OnClick(func() {
					s.selectModelProvider(localMagpieCatalogID)
					s.detectLocalMagpieAsync()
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
					runtimeLogoTinted(c, prov.ID, 18, p.Text)
					ui.Column(c).Grow(1).MinWidth(0).Gap(4).Children(func() {
						ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(5).Children(func() {
							fw, col := 540, p.TextMuted
							if active {
								fw, col = 630, p.Text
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
							ui.Text(c, providerProtocolShortLabelFor(s, prov.API)).FontSize(9.5).FontWeight(550).TextColor(p.TextSubtle).
								Padding(1, 5).Radius(4).Background(settingsGlassTrackBg(p)).SingleLine().Shrink(0)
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
				ui.Text(c, s.tr("Add provider")).FontSize(12).FontWeight(580).TextColor(p.Accent).SingleLine()
			}).OnClick(func() {
				s.openAddProviderWizard()
			})
		})
	})
}

// --- Footer & Shared Helpers ---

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
				ui.Text(c, s.tr("Unsaved changes")).FontSize(12).FontWeight(550).TextColor(p.Warning).Grow(1)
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
		btn.Opacity(0.40).Cursor(ui.CursorNotAllowed).Background(settingsGlassTrackBg(p)).Border(1, p.BorderSubtle)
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
	switch s.mp.selectedID {
	case builtinCodexProviderID, modelCatalogID:
		return -1
	case localMagpieCatalogID:
		if idx := s.configuredLocalMagpie(providers); idx >= 0 {
			s.selectModelProvider(providers[idx].ID)
			return idx
		}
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
	s.mp.selectedID = modelCatalogID
	return -1
}

func (s *desktop) selectModelProvider(id string) {
	if s.mp.selectedID == id {
		return
	}
	s.mp.selectedID = id
	s.mp.showAPIKey = false
	s.mp.headersOpen = false
	s.mp.newHeaderKey = ""
	s.mp.newHeaderVal = ""
	s.mp.testResult = nil
	s.mp.fetched = nil
	s.mp.fetchErr = ""
	s.mp.fetchFilter = ""
	s.mp.modelFilter = ""
	s.mp.modelScope = ""
	s.mp.providerModels = ui.ListState{}
	s.mp.catalogList = ui.ListState{}
	s.mp.manualAddOpen = false
	s.mp.editingModelIdx = 0
	s.mp.newModelID = ""
	s.mp.newModelName = ""
	s.mp.newModelCtx = ""
	s.mp.newModelMaxTok = ""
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
	for _, existing := range s.runtimeSettings.ModelProviders {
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

func (s *desktop) duplicateModelProviderAt(idx int) {
	list := s.settingsDraft.ModelProviders
	if idx < 0 || idx >= len(list) {
		return
	}
	cp := list[idx].Clone()
	cp.ID = s.nextUniqueProviderID(cp.ID + "-copy")
	cp.Name = cp.Name + " (" + s.tr("Copy") + ")"
	s.settingsDraft.ModelProviders = append(list, cp)
	s.selectModelProvider(cp.ID)
}

func (s *desktop) removeModelProviderAt(idx int) {
	list := s.settingsDraft.ModelProviders
	if idx < 0 || idx >= len(list) {
		return
	}
	s.settingsDraft.ModelProviders = append(list[:idx], list[idx+1:]...)
	if len(s.settingsDraft.ModelProviders) == 0 {
		s.selectModelProvider(modelCatalogID)
	} else {
		nextIdx := min(idx, len(s.settingsDraft.ModelProviders)-1)
		s.selectModelProvider(s.settingsDraft.ModelProviders[nextIdx].ID)
	}
}

func (s *desktop) mergeMagpieCatalogIntoProvider(idx int, discovered []domain.CustomModelEntry) (added, updated int) {
	if idx < 0 || idx >= len(s.settingsDraft.ModelProviders) || len(discovered) == 0 {
		return 0, 0
	}
	prov := &s.settingsDraft.ModelProviders[idx]
	existingIdx := make(map[string]int, len(prov.Models))
	for i, m := range prov.Models {
		existingIdx[strings.ToLower(strings.TrimSpace(m.ID))] = i
	}
	for _, dm := range discovered {
		key := strings.ToLower(strings.TrimSpace(dm.ID))
		if key == "" {
			continue
		}
		if pos, ok := existingIdx[key]; ok {
			cur := prov.Models[pos]
			next := dm.Clone(prov.API)
			next.Enabled = cur.Enabled
			next.Agents = cur.Agents
			prov.Models[pos] = next
			updated++
			continue
		}
		entry := dm.Clone(prov.API)
		entry.Enabled = true
		existingIdx[key] = len(prov.Models)
		prov.Models = append(prov.Models, entry)
		added++
	}
	return added, updated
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
	var ctxWin, maxTok int64
	if rawCtx := strings.TrimSpace(s.mp.newModelCtx); rawCtx != "" {
		if parsed, err := strconv.ParseInt(strings.ReplaceAll(rawCtx, "_", ""), 10, 64); err == nil && parsed > 0 {
			ctxWin = parsed
		}
	}
	if rawMax := strings.TrimSpace(s.mp.newModelMaxTok); rawMax != "" {
		if parsed, err := strconv.ParseInt(strings.ReplaceAll(rawMax, "_", ""), 10, 64); err == nil && parsed > 0 {
			maxTok = parsed
		}
	}
	entry := domain.CustomModelEntry{
		ID:            mid,
		Name:          name,
		Enabled:       true,
		Reasoning:     s.mp.newModelReason,
		ContextWindow: ctxWin,
		MaxTokens:     maxTok,
		InputImages:   s.mp.newModelVision,
		Agents:        domain.NormalizeCustomModelAgents(prov.API, s.mp.newModelAgents),
	}
	prov.Models = append(prov.Models, entry.Clone(prov.API))
	s.mp.newModelID = ""
	s.mp.newModelName = ""
	s.mp.newModelCtx = ""
	s.mp.newModelMaxTok = ""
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

func providerProtocolCompactLabel(api domain.ProviderAPI) string {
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
		return "Chat"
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

func computeProviderEndpointPreview(api domain.ProviderAPI, rawURL string) string {
	u := strings.TrimRight(strings.TrimSpace(rawURL), "/")
	if u == "" {
		return ""
	}
	switch domain.NormalizeProviderAPI(api) {
	case domain.ProviderAPIAnthropic:
		root := domain.NormalizeAnthropicSDKBaseURL(u)
		if root == "" {
			root = u
		}
		return "POST " + root + "/v1/messages"
	case domain.ProviderAPIOpenAIResponses:
		return "POST " + u + "/responses"
	case domain.ProviderAPIGoogle:
		return "POST " + u + "/models/{model}:streamGenerateContent"
	case domain.ProviderAPIMagpie:
		root := domain.MagpieBaseRootURL(u)
		if root == "" {
			root = u
		}
		return root + "  (/v1/messages · /v1/responses · /v1/chat/completions)"
	default:
		return "POST " + u + "/chat/completions"
	}
}

func maskSecretKey(raw string) string {
	s := strings.TrimSpace(raw)
	if len(s) <= 8 {
		return "••••••••"
	}
	return s[:4] + "••••••••" + s[len(s)-4:]
}
