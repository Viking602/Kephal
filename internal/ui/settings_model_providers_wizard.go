package ui

import (
	"fmt"
	"slices"
	"strings"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/field"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"

	"vortex/internal/app"
	"vortex/internal/domain"
	"vortex/internal/ui/kubai"
)

// --- 3-Step Add Provider Wizard ---

func (s *desktop) openAddProviderWizard() {
	s.mp.wizardOpen = true
	s.mp.presetPicker = true
	s.mp.wizardStep = 1
	s.mp.wizTestResult = nil
	s.mp.wizFetching = false
	s.mp.wizFetchID++
	s.mp.wizFetchErr = ""
	s.mp.wizModelFilter = ""
	s.mp.wizModelScope = ""
	s.mp.wizHeadersOpen = false
	s.mp.wizNewHdrKey = ""
	s.mp.wizNewHdrVal = ""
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
	if idx := s.configuredLocalMagpie(s.settingsDraft.ModelProviders); idx >= 0 {
		s.closeAddProviderWizard()
		s.selectModelProvider(s.settingsDraft.ModelProviders[idx].ID)
		return
	}
	s.startWizardStep2(s.detectedMagpieProvider(s.mp.magpieStatus))
}

func (s *desktop) detectedMagpieProvider(st *app.MagpieStatus) domain.CustomModelProvider {
	pre, ok := magpieBuiltinPreset()
	if !ok {
		pre = domain.CustomProviderPreset{
			ID:            "magpie",
			Name:          "Magpie (Local Gateway)",
			API:           domain.ProviderAPIMagpie,
			DefaultAgents: domain.RuntimeIDsSupportingProviderAPI(domain.ProviderAPIMagpie),
		}
	}
	pre.BaseURL = s.defaultMagpieBaseURL()
	if st != nil && st.Running && st.Error == "" && len(st.Models) > 0 {
		pre.DefaultModels = make([]domain.CustomModelEntry, len(st.Models))
		for i, m := range st.Models {
			pre.DefaultModels[i] = m.Clone(pre.API)
			pre.DefaultModels[i].Enabled = true
		}
	}
	return s.modelProviderFromPreset(pre)
}

func (s *desktop) closeAddProviderWizard() {
	s.mp.wizardOpen = false
	s.mp.presetPicker = false
	s.mp.wizardStep = 0
	s.mp.wizTestResult = nil
	s.mp.wizFetching = false
	s.mp.wizFetchID++
	s.mp.wizFetchErr = ""
	s.mp.wizModelScope = ""
	s.mp.wizHeadersOpen = false
}

func (s *desktop) startWizardStep2FromPreset(pre domain.CustomProviderPreset) {
	s.ensureSettingsInit()
	s.startWizardStep2(s.modelProviderFromPreset(pre))
}

func (s *desktop) modelProviderFromPreset(pre domain.CustomProviderPreset) domain.CustomModelProvider {
	models := make([]domain.CustomModelEntry, len(pre.DefaultModels))
	for i, m := range pre.DefaultModels {
		models[i] = m.Clone(pre.API)
	}
	return domain.CustomModelProvider{
		ID:      s.nextUniqueProviderID(pre.ID),
		Name:    s.tr(pre.Name),
		API:     pre.API,
		BaseURL: pre.BaseURL,
		Enabled: true,
		Agents:  domain.NormalizeCustomProviderAgents(pre.API, pre.DefaultAgents),
		Models:  models,
	}
}

func (s *desktop) startWizardStep2(prov domain.CustomModelProvider) {
	s.mp.wizardOpen, s.mp.presetPicker = true, true
	s.mp.wizDraft = prov
	s.mp.wizardStep = 2
	s.mp.wizTestResult = nil
	s.mp.wizFetchErr = ""
	s.mp.wizFetching = false
	s.mp.wizFetchID++
	s.mp.wizHeadersOpen = false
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
	s.mp.wizModelScope = ""
	s.mp.wizFetchErr = ""
	s.mp.wizModelList = ui.ListState{}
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
	for _, fm := range fetched {
		key := strings.ToLower(fm.ID)
		if pos, exists := existing[key]; exists {
			cur := s.mp.wizDraft.Models[pos]
			entry := fm.Clone(api)
			entry.Enabled, entry.Agents = cur.Enabled, cur.Agents
			s.mp.wizDraft.Models[pos] = entry
			continue
		}
		entry := fm.Clone(api)
		entry.Enabled = true
		existing[key] = len(s.mp.wizDraft.Models)
		s.mp.wizDraft.Models = append(s.mp.wizDraft.Models, entry)
	}
}

func (s *desktop) finishAddProviderWizard() {
	if s.mp.wizFetching || s.settingsSaving {
		return
	}
	s.ensureSettingsInit()
	prov := s.mp.wizDraft.Clone()
	s.closeAddProviderWizard()
	s.addAndSaveModelProvider(prov)
}

func (s *desktop) addAndSaveModelProvider(prov domain.CustomModelProvider) {
	s.ensureSettingsInit()
	prov = prov.Clone()
	if prov.ID == "" {
		prov.ID = s.nextUniqueProviderID(prov.Name)
	}
	s.settingsDraft.ModelProviders = append(s.settingsDraft.ModelProviders, prov)
	s.selectModelProvider(prov.ID)
	next := s.runtimeSettings.Clone()
	next.ModelProviders = append(next.ModelProviders, prov)
	s.saveModelProviderSettings(next, false)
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
					ui.Text(c, "OpenAI (Codex)").FontSize(12.5).FontWeight(620).TextColor(p.Text).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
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
				runtimeLogoTinted(c, "magpie", 18, p.Text)
				ui.Text(c, s.tr("Magpie (Local Gateway)")).FontSize(12.5).FontWeight(620).TextColor(p.Text).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
				switch {
				case s.mp.magpieDetecting:
					s.renderConnectedStatusPill(c, p, false, s.tr("Probing"))
				case magpieSt != nil && magpieSt.Running:
					lbl := s.tr("Running")
					if magpieSt.Version != "" {
						lbl = fmt.Sprintf("%s · v%s", lbl, magpieSt.Version)
					}
					s.renderConnectedStatusPill(c, p, true, lbl)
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

		// Categorized Preset Grids
		renderPresetGroup := func(title, subtitle string, filter func(domain.CustomProviderPreset) bool) {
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
				ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Children(func() {
					ui.Text(c, title).FontSize(12).FontWeight(620).TextColor(p.TextSubtle)
					if subtitle != "" {
						ui.Text(c, subtitle).FontSize(11).TextColor(p.TextSubtle.Alpha(0.75)).SingleLine().Ellipsis("…")
					}
				})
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
									runtimeLogoTinted(c, preset.ID, 20, p.Text)
									ui.Column(c).Grow(1).MinWidth(0).Gap(4).Children(func() {
										ui.Text(c, s.tr(preset.Name)).FontSize(12.5).FontWeight(600).TextColor(p.Text).SingleLine().Ellipsis("…")
										ui.Row(c).Gap(4).AlignItems(ui.Center).Clip().Children(func() {
											ui.Text(c, providerProtocolShortLabelFor(s, preset.API)).FontSize(10).FontWeight(550).TextColor(p.TextMuted).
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

		renderPresetGroup(
			s.tr("Anthropic Protocol Providers"),
			s.tr("Works with Claude Code, Pi & DimAgent"),
			func(pre domain.CustomProviderPreset) bool { return pre.Category == "anthropic" },
		)
		renderPresetGroup(
			s.tr("API Key Providers"),
			s.tr("OpenAI Responses, Chat Completions & Gemini"),
			func(pre domain.CustomProviderPreset) bool { return pre.Category == "openai" },
		)
		renderPresetGroup(
			s.tr("Local & Custom Endpoints"),
			s.tr("Magpie gateway, Ollama & custom compatible URLs"),
			func(pre domain.CustomProviderPreset) bool {
				return pre.Category == "gateway" || pre.Category == "local"
			},
		)
	})
}

func (s *desktop) renderWizardStep2(c *ui.Context, p palette, narrow bool) {
	prov := &s.mp.wizDraft
	api := domain.NormalizeProviderAPI(prov.API)
	prov.API = api
	prov.Agents = domain.NormalizeCustomProviderAgents(api, prov.Agents)

	ui.Column(c).FillWidth().Padding(14, 16).Gap(12).Children(func() {
		ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(10).Children(func() {
			runtimeLogoTinted(c, prov.ID, 22, p.Text)
			ui.Text(c, prov.Name).FontSize(14).FontWeight(630).TextColor(p.Text).Grow(1).MinWidth(0)
			settingsGlassButton(c, p, "mp-wiz-back-1", s.tr("Back"), kubai.ArrowLeft(), true, false, false, func() {
				s.mp.wizardStep = 1
			})
		})

		s.renderProtocolSegmentedControl(c, p, "mp-wiz-proto", api, func(nextAPI domain.ProviderAPI) {
			prov.API = nextAPI
			prov.Agents = domain.NormalizeCustomProviderAgents(nextAPI, prov.Agents)
			if nextAPI == domain.ProviderAPIMagpie {
				curURL := strings.TrimSpace(prov.BaseURL)
				if curURL == "" || curURL == "https://api.example.com/v1" || curURL == "https://api.example.com" {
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
		switch api {
		case domain.ProviderAPIMagpie:
			urlPh = "http://127.0.0.1:3425"
		case domain.ProviderAPIAnthropic:
			urlPh = "https://api.anthropic.com"
		case domain.ProviderAPIGoogle:
			urlPh = "https://generativelanguage.googleapis.com/v1beta"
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

		if preview := computeProviderEndpointPreview(api, prov.BaseURL); preview != "" {
			ui.Row(c).FillWidth().Padding(5, 9).Gap(6).Radius(7).AlignItems(ui.Center).
				Background(settingsGlassTrackBg(p)).Border(1, p.BorderSubtle).Children(func() {
				ui.Icon(c, kubai.Globe()).FontSize(11).TextColor(p.TextSubtle).Shrink(0)
				ui.Text(c, preview).Font(p.CodeFont).FontSize(10.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
			})
		}

		ui.Column(c).FillWidth().Gap(4).Children(func() {
			ui.Text(c, s.tr("API Key")).FontSize(12).FontWeight(560).TextColor(p.TextMuted)
			field.Input(c.Key("mp-wiz-key"), &prov.APIKey, field.InputProps{
				Placeholder: s.apiKeyPlaceholder(api),
				Size:        ltheme.Middle,
			}).FillWidth()
			if api == domain.ProviderAPIMagpie {
				ui.Text(c, s.tr("Kephal automatically adapts endpoints (/v1, root, /v1beta) and sends magpie-<agent> per-agent attribution on loopback.")).
					FontSize(11).TextColor(p.TextSubtle)
			}
		})

		s.renderCustomHeadersEditor(c, p, "mp-wiz-hdr", &prov.Headers, &s.mp.wizHeadersOpen, &s.mp.wizNewHdrKey, &s.mp.wizNewHdrVal)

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

	enabledCnt := 0
	groupCnt := 0
	for _, m := range prov.Models {
		if m.Enabled {
			enabledCnt++
		}
		if m.IsRoutingGroup() {
			groupCnt++
		}
	}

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

		ui.Row(c).FillWidth().Gap(7).AlignItems(ui.Center).Wrap().Children(func() {
			field.Input(c.Key("mp-wiz-filter"), &s.mp.wizModelFilter, field.InputProps{
				Placeholder: s.tr("Filter fetched models…"),
				Size:        ltheme.Small,
			}).Grow(1).MinWidth(120)
			if groupCnt > 0 {
				s.renderSmallTogglePill(c, p, "mp-wiz-scope-all", s.tr("All"), s.mp.wizModelScope == "", func() {
					s.mp.wizModelScope = ""
				})
				s.renderSmallTogglePill(c, p, "mp-wiz-scope-grp", fmt.Sprintf("%s (%d)", s.tr("Groups"), groupCnt), s.mp.wizModelScope == "groups", func() {
					if s.mp.wizModelScope == "groups" {
						s.mp.wizModelScope = ""
					} else {
						s.mp.wizModelScope = "groups"
					}
				})
			}
			if len(prov.Models) > 0 {
				allOn := enabledCnt == len(prov.Models)
				lbl := s.tr("Select all")
				if allOn {
					lbl = s.tr("Deselect all")
				}
				settingsGlassButton(c, p, "mp-wiz-sel-all", lbl, nil, true, false, false, func() {
					next := !allOn
					for i := range prov.Models {
						prov.Models[i].Enabled = next
					}
				})
			}
			ui.Text(c, fmt.Sprintf(s.tr("%d selected"), enabledCnt)).FontSize(11.5).FontWeight(580).TextColor(p.TextMuted).SingleLine()
		})

		q := strings.ToLower(strings.TrimSpace(s.mp.wizModelFilter))
		var visible []int
		for i, m := range prov.Models {
			if (s.mp.wizModelScope != "groups" || m.IsRoutingGroup()) && modelCatalogMatches(q, m.Name, m.ID, m.OwnedBy) {
				visible = append(visible, i)
			}
		}
		if len(visible) == 0 {
			label := s.tr("No models match your filter — you can add models manually after finishing.")
			if s.mp.wizFetching {
				label = s.tr("Loading…")
			}
			ui.Text(c, label).FontSize(11.5).TextColor(p.TextSubtle).Padding(12, 6)
		} else {
			s.mp.wizModelList.Key = func(i int) any { return prov.Models[visible[i]].ID }
			ui.List(c.Key("mp-wiz-models-scroll"), &s.mp.wizModelList, len(visible), func(i int) {
				mIdx := visible[i]
				m := prov.Models[mIdx]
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
							if m.IsRoutingGroup() {
								ui.Text(c, s.tr("Group")).FontSize(9.5).FontWeight(580).TextColor(p.Accent).
									Padding(1, 5).Radius(4).Background(p.AccentSurface).SingleLine().Shrink(0)
							}
							if m.ContextWindow > 0 {
								ui.Text(c, formatModelContextBadge(logoRT, domain.ModelInfo{
									ID:            m.ID,
									ContextWindow: &domain.ContextWindowInfo{Default: m.ContextWindow},
								})).Font(p.CodeFont).FontSize(9.5).TextColor(p.TextSubtle).
									Padding(1, 4).Radius(4).Background(settingsGlassTrackBg(p)).SingleLine().Shrink(0)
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
				ui.Box(c).Height(5)
			}).FillWidth().Height(min(268, float32(len(visible)*51)))
		}

		ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
			ui.Spacer(c)
			lobeBtn(c, p, "mp-wiz-finish", s.tr("Finish & save"), btnOpts{
				Variant:  action.Primary,
				Size:     ltheme.Small,
				Icon:     kubai.Check(),
				Disabled: s.mp.wizFetching || s.settingsSaving,
			}).OnClick(func() {
				s.finishAddProviderWizard()
			})
		})
	})
}
