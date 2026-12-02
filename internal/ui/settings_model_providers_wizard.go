package ui

import (
	"fmt"
	"strings"

	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"

	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"
)

// --- 3-Step Add Provider Flow (Arbitrary Custom Providers + Searchable Preset Directory + Model Cards) ---

func (s *desktop) openAddProviderWizard() {
	s.mp.wizardOpen = true
	s.mp.presetPicker = true
	s.mp.wizardStep = 1
	s.mp.wizPresetSearch = ""
	s.mp.wizPresetCat = ""
	s.mp.wizTestResult = nil
	s.mp.wizFetching = false
	s.mp.wizFetchID++
	s.mp.wizFetchErr = ""
	s.mp.wizModelFilter = ""
	s.mp.wizModelScope = ""
	s.mp.wizCapFilter = ""
	s.mp.wizHeadersOpen = false
	s.mp.wizNewHdrKey = ""
	s.mp.wizNewHdrVal = ""
	s.mp.wizManualOpen = false
	s.mp.wizNewModelID = ""
	s.mp.wizNewModelName = ""
	s.mp.wizShowKey = true
	s.mp.modelAgentPopOpen = false
	if s.connected && s.ctx != nil && !s.mp.magpieDetecting && !s.mp.magpieProbed {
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

func (s *desktop) startCustomProviderWizard(api domain.ProviderAPI) {
	s.ensureSettingsInit()
	normAPI := domain.NormalizeProviderAPI(api)
	baseURL := ""
	if normAPI == domain.ProviderAPIMagpie {
		baseURL = s.defaultMagpieBaseURL()
	}
	prov := domain.CustomModelProvider{
		ID:      "",
		Name:    "",
		API:     normAPI,
		BaseURL: baseURL,
		Enabled: true,
		Agents:  domain.RuntimeIDsSupportingProviderAPI(normAPI),
	}
	s.startWizardStep2(prov)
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
	s.mp.wizCapFilter = ""
	s.mp.wizHeadersOpen = false
	s.mp.wizManualOpen = false
	s.mp.modelAgentPopOpen = false
}

func (s *desktop) startWizardStep2FromPreset(pre domain.CustomProviderPreset) {
	s.ensureSettingsInit()
	if pre.ID == "magpie" && s.mp.magpieStatus != nil && s.mp.magpieStatus.Running && s.mp.magpieStatus.Error == "" {
		s.startWizardStep2(s.detectedMagpieProvider(s.mp.magpieStatus))
		return
	}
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
	s.mp.modelAgentPopOpen = false
}

func (s *desktop) finalizeWizardDraftIdentity() bool {
	api := domain.NormalizeProviderAPI(s.mp.wizDraft.API)
	s.mp.wizDraft.API = api
	s.mp.wizDraft.Agents = domain.NormalizeCustomProviderAgents(api, s.mp.wizDraft.Agents)
	baseURL := strings.TrimSpace(s.mp.wizDraft.BaseURL)
	if baseURL == "" {
		s.pushWarningToast(s.tr("Base URL is required."))
		return false
	}
	if !strings.HasPrefix(baseURL, "http://") && !strings.HasPrefix(baseURL, "https://") {
		s.pushWarningToast(s.tr("Base URL must start with http:// or https://"))
		return false
	}
	if strings.TrimSpace(s.mp.wizDraft.ID) == "" {
		s.mp.wizDraft.ID = s.nextUniqueProviderID(domain.SuggestProviderSlug(s.mp.wizDraft.Name, baseURL))
	} else {
		cleanSlug := domain.SanitizeProviderSlug(s.mp.wizDraft.ID)
		if cleanSlug == "" {
			cleanSlug = domain.SuggestProviderSlug(s.mp.wizDraft.Name, baseURL)
		}
		s.mp.wizDraft.ID = s.nextUniqueProviderID(cleanSlug)
	}
	if strings.TrimSpace(s.mp.wizDraft.Name) == "" {
		s.mp.wizDraft.Name = s.mp.wizDraft.ID
	}
	return true
}

func (s *desktop) advanceWizardToStep3() {
	if !s.finalizeWizardDraftIdentity() {
		return
	}
	s.mp.wizardStep = 3
	s.mp.wizModelFilter = ""
	s.mp.wizModelScope = ""
	s.mp.wizCapFilter = ""
	s.mp.wizFetchErr = ""
	s.mp.wizManualOpen = false
	s.mp.wizModelList = ui.ListState{}
	s.mp.modelAgentPopOpen = false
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
	if !s.finalizeWizardDraftIdentity() {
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
		prov.ID = s.nextUniqueProviderID(domain.SuggestProviderSlug(prov.Name, prov.BaseURL))
	}
	if prov.Name == "" {
		prov.Name = prov.ID
	}
	isLocalMagpie := domain.NormalizeProviderAPI(prov.API) == domain.ProviderAPIMagpie &&
		strings.EqualFold(domain.MagpieBaseRootURL(prov.BaseURL), s.defaultMagpieBaseURL())
	s.settingsDraft.ModelProviders = append(s.settingsDraft.ModelProviders, prov)
	if isLocalMagpie {
		on := true
		s.settingsDraft.AutoSyncLocalMagpie = &on
	}
	s.selectModelProvider(prov.ID)
	next := s.runtimeSettings.Clone()
	next.ModelProviders = append(next.ModelProviders, prov)
	if isLocalMagpie {
		on := true
		next.AutoSyncLocalMagpie = &on
	}
	s.saveModelProviderSettings(next, false)
}

func (s *desktop) settingsAddProviderWizard(c *ui.Context, p palette, narrow bool) {
	step := s.mp.wizardStep
	if step < 1 || step > 3 {
		step = 1
	}
	eligibleCnt := len(domain.CustomProviderRuntimes())

	// Top Stepper Bar Card
	ui.Column(c.Key("mp-wizard-stepper-wrap")).FillWidth().Gap(8).Children(func() {
		ui.Text(c, s.tr("Add provider wizard")).FontSize(12).FontWeight(620).TextColor(p.TextSubtle).Padding(0, 4)

		ui.Row(c.Key("mp-wizard-stepper")).FillWidth().Padding(11, 16).Gap(8).Radius(14).AlignItems(ui.Center).Wrap().
			Material(settingsGlassCardMaterial(p)).Border(1, settingsGlassCardBorder(p)).
			Shadow(0, 2, 10, 0, settingsGlassCardShadow(p)).Children(func() {
			steps := []string{
				s.tr("1. Choose provider"),
				s.tr("2. Connect & test"),
				s.tr("3. Choose models"),
			}
			for i, lbl := range steps {
				stIdx := i + 1
				active := stIdx == step
				done := stIdx < step
				if i > 0 {
					ui.Icon(c, kubai.ChevronRight()).FontSize(12).TextColor(p.TextSubtle.Alpha(0.55)).Shrink(0)
				}
				bg := settingsGlassTrackBg(p)
				bd := p.BorderSubtle
				fg := p.TextSubtle
				if active {
					bg = p.AccentSurface
					bd = p.Accent.Alpha(0.45)
					fg = p.Accent
				} else if done {
					bg = p.SuccessSurface
					bd = p.Success.Alpha(0.32)
					fg = p.Success
				}
				renderStepContent := func() {
					if done {
						ui.Icon(c, kubai.Check()).FontSize(11).TextColor(fg).Shrink(0)
					}
					ui.Text(c, lbl).FontSize(12).FontWeight(560).TextColor(fg).SingleLine()
				}
				if done {
					stepBtn := ui.ButtonBase(c.Key(fmt.Sprintf("mp-wiz-step-%d", stIdx))).Label(lbl).
						Height(26).Padding(0, 11).Gap(5).Radius(999).AlignItems(ui.Center).Shrink(0).
						Background(bg).Border(1, bd).Cursor(ui.CursorPointer).Transition(p.Transition)
					if stepBtn.Hovered() {
						stepBtn.BorderColor(p.Success.Alpha(0.55))
					}
					stepBtn.Children(renderStepContent).OnClick(func() {
						s.mp.wizardStep = stIdx
					})
				} else {
					ui.Row(c.Key(fmt.Sprintf("mp-wiz-step-%d", stIdx))).
						Height(26).Padding(0, 11).Gap(5).Radius(999).AlignItems(ui.Center).Shrink(0).
						Background(bg).Border(1, bd).Children(renderStepContent)
				}
			}
			ui.Spacer(c)
			ui.Text(c, fmt.Sprintf(s.tr("%d compatible agents"), eligibleCnt)).FontSize(11.5).TextColor(p.TextSubtle).SingleLine()
		})
	})

	switch step {
	case 1:
		s.renderWizardStep1(c, p, narrow)
	case 2:
		s.renderWizardStep2(c, p, narrow)
	case 3:
		s.renderWizardStep3(c, p, narrow)
	}
}

func (s *desktop) renderWizardStep1(c *ui.Context, p palette, narrow bool) {
	presets := domain.BuiltinProviderPresets()
	magpieSt := s.mp.magpieStatus
	magpieRunning := magpieSt != nil && magpieSt.Running && magpieSt.Error == ""

	// 1. Primary Hero Card: Add Any Arbitrary Custom Provider
	ui.Column(c.Key("mp-wiz-custom-hero")).FillWidth().Padding(16, 18).Gap(12).Radius(14).
		Material(settingsGlassCardMaterial(p)).Border(1.5, p.Accent.Alpha(0.42)).
		Shadow(0, 4, 18, 0, p.Accent.Alpha(0.10)).Children(func() {
		topRow := ui.Row(c).FillWidth().Gap(14).AlignItems(ui.Center)
		if narrow {
			topRow.Column().AlignItems(ui.Stretch)
		}
		topRow.Children(func() {
			ui.Row(c).Grow(1).MinWidth(0).Gap(12).AlignItems(ui.Center).Children(func() {
				ui.Box(c).Size(40, 40).Radius(11).Center().Shrink(0).
					Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.35)).Children(func() {
					ui.Icon(c, kubai.Plug()).FontSize(19).TextColor(p.Accent)
				})
				ui.Column(c).Grow(1).MinWidth(0).Gap(3).Children(func() {
					ui.Text(c, s.tr("Custom provider (any API endpoint)")).FontSize(15).FontWeight(650).TextColor(p.Text)
					ui.Text(c, s.tr("Connect any OpenAI-compatible, Responses, Anthropic, Gemini, relay, or self-hosted endpoint with custom headers and models.")).
						FontSize(12).LineHeight(1.4).TextColor(p.TextMuted)
				})
			})
			lobeBtn(c, p, "mp-wiz-custom-start", s.tr("Configure custom"), btnOpts{
				Variant: action.Primary,
				Size:    ltheme.Small,
				Icon:    kubai.Plus(),
			}).OnClick(func() {
				s.startCustomProviderWizard(domain.ProviderAPIOpenAICompletions)
			})
		})

		// Quick protocol starter chips
		ui.Row(c).FillWidth().Gap(6).Wrap().AlignItems(ui.Center).Children(func() {
			ui.Text(c, s.tr("Quick start by protocol:")).FontSize(11.5).FontWeight(550).TextColor(p.TextSubtle).SingleLine()
			quickProtos := []struct {
				api   domain.ProviderAPI
				label string
			}{
				{domain.ProviderAPIOpenAICompletions, "OpenAI Chat"},
				{domain.ProviderAPIOpenAIResponses, "OpenAI Responses"},
				{domain.ProviderAPIAnthropic, "Anthropic"},
				{domain.ProviderAPIGoogle, "Google Gemini"},
				{domain.ProviderAPIMagpie, s.tr("Magpie")},
			}
			for _, qp := range quickProtos {
				item := qp
				btn := ui.ButtonBase(c.Key("mp-wiz-quick-proto-"+string(item.api))).Label(item.label).
					Height(26).Padding(0, 10).Gap(5).Radius(7).AlignItems(ui.Center).Shrink(0).
					Cursor(ui.CursorPointer).Transition(p.Transition)
				if btn.Hovered() {
					btn.Background(p.AccentSurface).Border(1, p.Accent.Alpha(0.45))
				} else {
					btn.Background(settingsGlassTint(p, 0.48, 0.36)).Border(1, p.Border)
				}
				btn.Children(func() {
					fg := p.Text
					if btn.Hovered() {
						fg = p.Accent
					}
					ui.Text(c, item.label).FontSize(11.5).FontWeight(550).TextColor(fg).SingleLine()
					ui.Icon(c, kubai.ArrowRight()).FontSize(11).TextColor(fg.Alpha(0.75)).Shrink(0)
				}).OnClick(func() {
					s.startCustomProviderWizard(item.api)
				})
			}
		})
	})

	// 1b. Official CLI Native OAuth Sign-In (for any official agent not yet logged in)
	s.renderUnloggedOfficialOAuthSection(c, p, "mp-wiz-oauth", narrow)

	// 2. Searchable Provider Presets Directory (Magpie is an equal preset in Gateways & Local)
	catKeys := []string{"", "cloud", "anthropic", "local"}
	catLabels := []string{
		s.tr("All"),
		s.tr("Cloud APIs"),
		s.tr("Anthropic protocol"),
		s.tr("Gateways & local"),
	}
	activeCat := 0
	for i, k := range catKeys {
		if s.mp.wizPresetCat == k {
			activeCat = i
			break
		}
	}

	ui.Row(c.Key("mp-wiz-preset-toolbar")).FillWidth().Gap(10).AlignItems(ui.Center).Wrap().Children(func() {
		ui.Box(c).Grow(1).MinWidth(200).Children(func() {
			s.mpSearchBar(c, p, "mp-wiz-preset-search", &s.mp.wizPresetSearch, s.tr("Search preset providers (OpenAI, DeepSeek, Ollama, Magpie…)"), 30)
		})
		settingsGlassSegmented(c, p, "mp-wiz-preset-cat", catLabels, activeCat, func(idx int) {
			if idx >= 0 && idx < len(catKeys) {
				s.mp.wizPresetCat = catKeys[idx]
			}
		})
	})

	pq := strings.ToLower(strings.TrimSpace(s.mp.wizPresetSearch))
	const presetCardH float32 = 68

	matchesPreset := func(pre domain.CustomProviderPreset) bool {
		// Custom blank presets are covered directly by the top Hero card unless searching "custom".
		if strings.HasPrefix(pre.ID, "custom") && pq == "" {
			return false
		}
		return modelCatalogMatches(pq, pre.Name, s.tr(pre.Name), pre.ID, pre.BaseURL, string(pre.API))
	}

	renderPresetGroup := func(groupKey, title, subtitle string, filter func(domain.CustomProviderPreset) bool) {
		if s.mp.wizPresetCat != "" && s.mp.wizPresetCat != groupKey {
			return
		}
		var items []domain.CustomProviderPreset
		for _, pre := range presets {
			if filter(pre) && matchesPreset(pre) {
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
		ui.Column(c).FillWidth().Gap(8).Children(func() {
			ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Padding(0, 4).Wrap().Children(func() {
				ui.Text(c, title).FontSize(12).FontWeight(620).TextColor(p.TextSubtle)
				if subtitle != "" {
					ui.Text(c, subtitle).FontSize(11.5).TextColor(p.TextSubtle.Alpha(0.82)).SingleLine().Ellipsis("…")
				}
			})
			ui.Column(c).FillWidth().Padding(13, 15).Gap(10).Radius(14).Clip().
				Material(settingsGlassCardMaterial(p)).Border(1, settingsGlassCardBorder(p)).
				Shadow(0, 2, 10, 0, settingsGlassCardShadow(p)).Children(func() {
				for rowStart := 0; rowStart < len(items); rowStart += cols {
					rowEnd := min(rowStart+cols, len(items))
					ui.Row(c).FillWidth().Gap(10).Children(func() {
						for _, pre := range items[rowStart:rowEnd] {
							preset := pre
							isRunningMagpie := preset.ID == "magpie" && magpieRunning
							btn := ui.ButtonBase(c.Key("mp-preset-"+preset.ID)).Label(preset.Name).
								Grow(1).Basis(0).MinWidth(0).Height(presetCardH).
								Padding(0, 12).Gap(10).Radius(11).
								AlignItems(ui.Center).Justify(ui.Start).Cursor(ui.CursorPointer).Transition(p.Transition)
							if btn.Hovered() {
								btn.Background(settingsGlassHoverBg(p)).Border(1.5, p.Accent.Alpha(0.55))
							} else {
								btn.Background(settingsGlassTint(p, 0.36, 0.28)).Border(1.5, p.BorderSubtle)
							}
							btn.Children(func() {
								tone := ""
								if isRunningMagpie {
									tone = "success"
								}
								s.mpBrandTileNamed(c, p, preset.ID, s.tr(preset.Name), 34, tone)
								ui.Column(c).Grow(1).MinWidth(0).Gap(4).Children(func() {
									ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
										ui.Text(c, s.tr(preset.Name)).FontSize(12.5).FontWeight(600).TextColor(p.Text).
											SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
										if isRunningMagpie {
											s.mpStatusDotPill(c, p, "ok", s.tr("Running"))
										}
									})
									ui.Row(c).Gap(6).AlignItems(ui.Center).Clip().Children(func() {
										s.mpQuietBadge(c, p, providerProtocolShortLabelFor(s, preset.API), false, false)
										ui.Row(c).Gap(4).AlignItems(ui.Center).Shrink(0).Children(func() {
											for _, rt := range preset.DefaultAgents {
												runtimeLogo(c, rt, 12)
											}
										})
									})
								})
							}).OnClick(func() {
								s.startWizardStep2FromPreset(preset)
							})
						}
						for pad := rowEnd - rowStart; pad < cols; pad++ {
							ui.Box(c).Grow(1).Basis(0).MinWidth(0).Height(presetCardH).Padding(0, 12).Border(1.5, ui.Transparent)
						}
					})
				}
			})
		})
	}

	renderPresetGroup(
		"cloud",
		s.tr("Cloud API Providers"),
		s.tr("OpenAI, DeepSeek, OpenRouter, Gemini, Qwen, Volcengine, Groq, Mistral & more"),
		func(pre domain.CustomProviderPreset) bool { return pre.Category == "openai" },
	)
	renderPresetGroup(
		"anthropic",
		s.tr("Anthropic Protocol Providers"),
		s.tr("Works with Claude Code, Pi & DimAgent"),
		func(pre domain.CustomProviderPreset) bool { return pre.Category == "anthropic" },
	)
	renderPresetGroup(
		"local",
		s.tr("Gateways & Local Runtimes"),
		s.tr("Ollama, LM Studio, vLLM, New API / One API, Magpie & custom endpoints"),
		func(pre domain.CustomProviderPreset) bool {
			return pre.Category == "gateway" || pre.Category == "local"
		},
	)
}

func (s *desktop) renderWizardStep2(c *ui.Context, p palette, narrow bool) {
	prov := &s.mp.wizDraft
	api := domain.NormalizeProviderAPI(prov.API)
	prov.API = api
	prov.Agents = domain.NormalizeCustomProviderAgents(api, prov.Agents)

	headerTitle := strings.TrimSpace(prov.Name)
	if headerTitle == "" {
		headerTitle = s.tr("Custom provider")
	}

	s.settingsFlatGroup(c, p, "", func() {
		// Header Row
		ui.Row(c).FillWidth().Padding(14, 18).Gap(12).AlignItems(ui.Center).
			BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
			s.mpBrandTileNamed(c, p, prov.ID, headerTitle, 38, "")
			ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
				ui.Text(c, headerTitle).FontSize(15).FontWeight(650).TextColor(p.Text).SingleLine().Ellipsis("…")
				ui.Text(c, providerProtocolFullLabel(api)).FontSize(11.5).TextColor(p.TextMuted).SingleLine().Ellipsis("…")
			})
			settingsGlassButton(c, p, "mp-wiz-back-1", s.tr("Back"), kubai.ArrowLeft(), true, false, false, func() {
				s.mp.wizardStep = 1
			})
		})

		// Row A: API Protocol
		protoRow := ui.Row(c).FillWidth().Padding(14, 18).Gap(16).AlignItems(ui.Center).
			BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle)
		if narrow {
			protoRow.Column().AlignItems(ui.Stretch)
		}
		protoRow.Children(func() {
			ui.Column(c).Grow(1).MinWidth(0).Gap(3).Children(func() {
				ui.Text(c, s.tr("API protocol")).FontSize(13.5).FontWeight(580).TextColor(p.Text)
				preview := computeProviderEndpointPreview(api, prov.BaseURL)
				if preview == "" {
					preview = providerProtocolFullLabel(api)
				}
				ui.Text(c, preview).Font(p.CodeFont).FontSize(11).TextColor(p.TextSubtle).SingleLine().Ellipsis("…")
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
		})

		// Row B: Execution Agents
		s.renderProviderAgentsRow(c, p, "mp-wiz-agent", api, prov.Agents, narrow, func(nextAgents []string) {
			prov.Agents = domain.NormalizeCustomProviderAgents(api, nextAgents)
		})

		// Row C: Name, Provider ID Slug, Base URL, API Key
		ui.Column(c).FillWidth().Padding(14, 18).Gap(12).
			BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
			nameCol := func() {
				ui.Column(c).Grow(2).MinWidth(0).Gap(5).Children(func() {
					ui.Text(c, s.tr("Provider name")).FontSize(12).FontWeight(560).TextColor(p.TextMuted)
					s.mpGlassTextField(c, p, "mp-wiz-name", &prov.Name, s.tr("e.g. My Relay / DeepSeek"), false, 34)
				})
			}
			idPlaceholder := domain.SuggestProviderSlug(prov.Name, prov.BaseURL)
			idCol := func() {
				ui.Column(c).Grow(1).MinWidth(130).Gap(5).Children(func() {
					ui.Text(c, s.tr("Provider ID (optional)")).FontSize(12).FontWeight(560).TextColor(p.TextMuted)
					s.mpGlassTextField(c, p, "mp-wiz-id", &prov.ID, idPlaceholder, true, 34)
				})
			}
			if narrow {
				nameCol()
				idCol()
			} else {
				ui.Row(c).FillWidth().Gap(12).AlignItems(ui.Start).Children(func() {
					nameCol()
					idCol()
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
			ui.Column(c).FillWidth().Gap(5).Children(func() {
				ui.Text(c, s.tr("Base URL")).FontSize(12).FontWeight(560).TextColor(p.TextMuted)
				s.mpGlassTextField(c, p, "mp-wiz-url", &prov.BaseURL, urlPh, true, 34)
			})

			ui.Column(c).FillWidth().Gap(5).Children(func() {
				ui.Row(c).FillWidth().AlignItems(ui.Center).Gap(8).Children(func() {
					ui.Text(c, s.tr("API Key")).FontSize(12).FontWeight(560).TextColor(p.TextMuted).SingleLine()
					ui.Text(c, s.tr("Supports literal key, $ENV_VAR, or leave blank for local anonymous endpoints.")).
						FontSize(11).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
				})
				s.mpGlassTextField(c, p, "mp-wiz-key", &prov.APIKey, s.apiKeyPlaceholder(api), true, 34)
				if api == domain.ProviderAPIMagpie {
					ui.Text(c, s.tr("Kephal automatically adapts endpoints (/v1, root, /v1beta) and sends magpie-<agent> per-agent attribution on loopback.")).
						FontSize(11.5).TextColor(p.TextSubtle)
				}
			})
		})

		// Row D: Collapsible Custom HTTP Headers
		s.renderCustomHeadersRow(c, p, "mp-wiz-hdr", &prov.Headers, &s.mp.wizHeadersOpen, &s.mp.wizNewHdrKey, &s.mp.wizNewHdrVal)

		if res := s.mp.wizTestResult; res != nil {
			ui.Box(c).FillWidth().Padding(0, 18, 12, 18).Children(func() {
				s.renderTestConnectionBanner(c, p, res, func() {
					s.mp.wizTestResult = nil
				})
			})
		}

		// Action Footer
		ui.Row(c).FillWidth().Padding(12, 18).Gap(8).AlignItems(ui.Center).Wrap().
			BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle).Children(func() {
			settingsGlassButton(c, p, "mp-wiz-test", s.tr("Test connection"), kubai.Wifi(), true, s.mp.testing, strings.TrimSpace(prov.BaseURL) == "", func() {
				s.testProviderConnectionRPC(*prov, true)
			})
			ui.Spacer(c)
			settingsGlassButton(c, p, "mp-wiz-save-direct", s.tr("Save directly"), kubai.Save(), true, false, strings.TrimSpace(prov.BaseURL) == "" || s.settingsSaving, func() {
				s.finishAddProviderWizard()
			})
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
	logoRT := firstLogoRuntimeForProvider(parentAgents)

	enabledCnt := 0
	groupCnt := 0
	hasSpeed := false
	for _, m := range prov.Models {
		if m.Enabled {
			enabledCnt++
		}
		if m.IsRoutingGroup() {
			groupCnt++
		}
		caps := m.ResolveCapabilities(api)
		if caps.HasFastTier || caps.HasUltrafast {
			hasSpeed = true
		}
	}

	s.settingsFlatGroup(c, p, "", func() {
		// Header Row
		ui.Row(c).FillWidth().Padding(14, 18).Gap(10).AlignItems(ui.Center).Wrap().
			BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
			s.mpBrandTileNamed(c, p, prov.ID, prov.Name, 34, "")
			ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
				ui.Text(c, fmt.Sprintf("%s · %s", prov.Name, s.tr("Choose models"))).
					FontSize(14.5).FontWeight(640).TextColor(p.Text).SingleLine().Ellipsis("…")
				ui.Text(c, fmt.Sprintf(s.tr("%d selected"), enabledCnt)).FontSize(11.5).TextColor(p.TextMuted).SingleLine()
			})
			settingsGlassButton(c, p, "mp-wiz-back-2", s.tr("Back"), kubai.ArrowLeft(), true, false, false, func() {
				s.mp.wizardStep = 2
			})
			settingsGlassButton(c, p, "mp-wiz-toggle-manual", s.tr("Add manually"), kubai.Plus(), true, false, false, func() {
				s.mp.wizManualOpen = !s.mp.wizManualOpen
			})
			settingsGlassButton(c, p, "mp-wiz-refetch", s.tr("Fetch models"), kubai.RefreshCw(), true, s.mp.wizFetching, false, func() {
				s.fetchWizardModels(*prov)
			})
		})

		if s.mp.wizFetchErr != "" {
			ui.Box(c).FillWidth().Padding(10, 18).BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
				ui.Row(c).FillWidth().Padding(8, 11).Gap(8).Radius(9).AlignItems(ui.Center).
					Background(p.WarningSurface).Border(1, p.Warning.Alpha(0.30)).Children(func() {
					ui.Text(c, s.tr("Could not fetch remote model list — you can still add models manually below:")+" "+s.mp.wizFetchErr).
						FontSize(11.5).TextColor(p.Warning).Grow(1).MinWidth(0)
				})
			})
		}

		// Quick inline manual add right inside Step 3 (great for custom endpoints without /models)
		if s.mp.wizManualOpen || (len(prov.Models) == 0 && !s.mp.wizFetching) {
			ui.Row(c.Key("mp-wiz-manual-row")).FillWidth().Padding(11, 18).Gap(8).AlignItems(ui.Center).Wrap().
				Background(settingsGlassTint(p, 0.28, 0.22)).
				BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
				ui.Box(c).Grow(2).MinWidth(160).Children(func() {
					s.mpGlassTextField(c, p, "mp-wiz-new-mid", &s.mp.wizNewModelID, s.tr("Model ID (e.g. deepseek-chat)"), true, 30)
				})
				ui.Box(c).Grow(2).MinWidth(140).Children(func() {
					s.mpGlassTextField(c, p, "mp-wiz-new-mname", &s.mp.wizNewModelName, s.tr("Display name (optional)"), false, 30)
				})
				lobeBtn(c, p, "mp-wiz-add-model-btn", s.tr("Add model"), btnOpts{
					Variant:  action.Primary,
					Size:     ltheme.Small,
					Icon:     kubai.Plus(),
					Disabled: strings.TrimSpace(s.mp.wizNewModelID) == "",
				}).OnClick(func() {
					mid := strings.TrimSpace(s.mp.wizNewModelID)
					if mid == "" {
						return
					}
					for _, ex := range prov.Models {
						if strings.EqualFold(ex.ID, mid) {
							s.pushWarningToast(s.tr("Model ID already exists in this provider"))
							return
						}
					}
					name := strings.TrimSpace(s.mp.wizNewModelName)
					if name == "" {
						name = mid
					}
					tools := domain.InferModelToolCalling(mid)
					entry := domain.CustomModelEntry{
						ID:            mid,
						Name:          name,
						Enabled:       true,
						Reasoning:     domain.InferModelReasoning(mid),
						InputImages:   domain.InferModelVision(mid),
						ToolCalling:   &tools,
						ContextWindow: domain.InferModelContextWindow("pi", mid),
						MaxTokens:     domain.InferModelMaxOutput(mid),
					}.Clone(api)
					prov.Models = append(prov.Models, entry)
					s.mp.wizNewModelID = ""
					s.mp.wizNewModelName = ""
				})
			})
		}

		// Search, Scope & Capability Filter Toolbar
		ui.Column(c).FillWidth().Padding(12, 18).Gap(8).
			BorderWidth(0, 0, 1, 0).BorderColor(p.BorderSubtle).Children(func() {
			ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Wrap().Children(func() {
				ui.Box(c).Grow(1).MinWidth(180).Children(func() {
					s.mpSearchBar(c, p, "mp-wiz-filter", &s.mp.wizModelFilter, s.tr("Filter fetched models…"), 30)
				})
				if groupCnt > 0 {
					activeScope := 0
					if s.mp.wizModelScope == "groups" {
						activeScope = 1
					}
					settingsGlassSegmented(c, p, "mp-wiz-scope", []string{
						s.tr("All"),
						fmt.Sprintf("%s (%d)", s.tr("Groups"), groupCnt),
					}, activeScope, func(idx int) {
						if idx == 1 {
							s.mp.wizModelScope = "groups"
						} else {
							s.mp.wizModelScope = ""
						}
					})
				}
				if len(prov.Models) > 0 {
					allOn := enabledCnt == len(prov.Models)
					lbl := s.tr("Select all")
					if allOn {
						lbl = s.tr("Deselect all")
					}
					settingsGlassButton(c, p, "mp-wiz-sel-all", lbl, nil, false, false, false, func() {
						next := !allOn
						for i := range prov.Models {
							prov.Models[i].Enabled = next
						}
					})
				}
			})
			if len(prov.Models) > 0 {
				s.mpCapabilityFilterBar(c, p, "mp-wiz", &s.mp.wizCapFilter, hasSpeed)
			}
		})

		q := strings.ToLower(strings.TrimSpace(s.mp.wizModelFilter))
		var visible []int
		for i, m := range prov.Models {
			if s.mp.wizModelScope == "groups" && !m.IsRoutingGroup() {
				continue
			}
			caps := m.ResolveCapabilities(api)
			if !mpCapabilityMatchesFilter(caps, s.mp.wizCapFilter) {
				continue
			}
			if modelCatalogMatches(q, m.Name, m.ID, m.OwnedBy) {
				visible = append(visible, i)
			}
		}

		if len(visible) == 0 {
			label := s.tr("No models match your filter — you can add models manually above or after finishing.")
			if s.mp.wizFetching {
				label = s.tr("Loading…")
			}
			nebulaEmptyState(c, p, kubai.Layers(), label, "", "", nil)
		} else {
			cols := 2
			if narrow {
				cols = 1
			}
			rowCount := (len(visible) + cols - 1) / cols
			_, winH := c.Size()
			listMaxH := max(float32(360), winH-360)

			renderWizCard := func(mIdx int) {
				m := prov.Models[mIdx]
				effAgents := m.EffectiveAgents(*prov)
				caps := m.ResolveCapabilities(api)
				s.mpModelCard(c, p, mpModelCardOpts{
					Key:         fmt.Sprintf("mp-wiz-m-%d", mIdx),
					LogoRuntime: logoRT,
					LogoModelID: prov.ID + "/" + m.ID,
					Name:        m.Name,
					ModelID:     m.ID,
					Caps:        caps,
					Disabled:    !m.Enabled,
					TopRight: func() {
						nebulaToggleSwitch(c, p, fmt.Sprintf("mp-wiz-men-%d", mIdx), m.Name, m.Enabled, false, func(next bool) {
							prov.Models[mIdx].Enabled = next
						})
					},
					FooterLeft: func() {
						s.mpModelAgentScopePill(
							c, p,
							fmt.Sprintf("wiz-%d", mIdx),
							api,
							parentAgents,
							effAgents,
							len(m.Agents) > 0,
							func(rtID string) {
								prov.Models[mIdx].Agents = toggleAgentInOverride(api, effAgents, rtID)
							},
							func() {
								prov.Models[mIdx].Agents = nil
							},
						)
					},
				})
			}

			ui.Box(c).FillWidth().Padding(12, 14).Children(func() {
				if len(visible) <= 16 {
					ui.Column(c).FillWidth().Gap(10).Children(func() {
						for rowIdx := 0; rowIdx < rowCount; rowIdx++ {
							start := rowIdx * cols
							end := min(start+cols, len(visible))
							ui.Row(c.Key(fmt.Sprintf("mp-wiz-r-%d", rowIdx))).FillWidth().Gap(10).AlignItems(ui.Stretch).Children(func() {
								for vi := start; vi < end; vi++ {
									renderWizCard(visible[vi])
								}
								for pad := end - start; pad < cols; pad++ {
									mpModelCardGridPlaceholder(c)
								}
							})
						}
					})
					return
				}

				const approxRowH float32 = 124
				s.mp.wizModelList.Key = func(i int) any {
					start := i * cols
					if start < len(visible) {
						return prov.Models[visible[start]].ID
					}
					return i
				}
				ui.List(c.Key("mp-wiz-models-scroll"), &s.mp.wizModelList, rowCount, func(rowIdx int) {
					start := rowIdx * cols
					end := min(start+cols, len(visible))
					ui.Box(c.Key(fmt.Sprintf("mp-wiz-lr-%d", rowIdx))).FillWidth().Padding(0, 0, 10, 0).Children(func() {
						ui.Row(c).FillWidth().Gap(10).AlignItems(ui.Stretch).Children(func() {
							for vi := start; vi < end; vi++ {
								renderWizCard(visible[vi])
							}
							for pad := end - start; pad < cols; pad++ {
								mpModelCardGridPlaceholder(c)
							}
						})
					})
				}).FillWidth().Height(min(listMaxH, float32(rowCount)*approxRowH))
			})
		}

		// Finish Footer
		ui.Row(c).FillWidth().Padding(12, 18).Gap(8).AlignItems(ui.Center).
			BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle).Children(func() {
			ui.Text(c, fmt.Sprintf("%s · %s", s.tr("Custom models appear immediately in the model picker for enabled agents after saving."), fmt.Sprintf(s.tr("%d selected"), enabledCnt))).
				FontSize(11.5).TextColor(p.TextSubtle).SingleLine().Ellipsis("…").Grow(1).MinWidth(0)
			lobeBtn(c, p, "mp-wiz-finish", s.tr("Finish & save"), btnOpts{
				Variant:  action.Primary,
				Size:     ltheme.Small,
				Icon:     kubai.Check(),
				Disabled: s.mp.wizFetching || s.settingsSaving,
			}).OnClick(s.finishAddProviderWizard)
		})
	})
}
