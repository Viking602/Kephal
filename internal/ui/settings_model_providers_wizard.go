package ui

import (
	"fmt"
	"strings"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"

	"kephal/internal/app"
	"kephal/internal/domain"
	"kephal/internal/ui/kubai"
)

// --- 3-Step Add Provider Flow (Arbitrary Custom Providers + Searchable Preset Directory + Model Cards) ---

func (s *desktop) initAddProviderWizardState() {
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

func (s *desktop) openAddProviderWizard() {
	s.initAddProviderWizardState()
	s.bumpMP()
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
	s.bumpMP()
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
	var protoURLs map[domain.ProviderAPI]string
	if len(pre.ProtocolURLs) > 0 {
		protoURLs = make(map[domain.ProviderAPI]string, len(pre.ProtocolURLs))
		for k, v := range pre.ProtocolURLs {
			protoURLs[k] = v
		}
	}
	return domain.CustomModelProvider{
		ID:           s.nextUniqueProviderID(pre.ID),
		Name:         s.tr(pre.Name),
		API:          pre.API,
		BaseURL:      pre.BaseURL,
		ProtocolURLs: protoURLs,
		Enabled:      true,
		Agents:       domain.NormalizeCustomProviderAgents(pre.API, pre.DefaultAgents),
		Models:       models,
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
	if domain.ProviderSupportsOAuth(prov) {
		s.loadProviderOAuthStatus(providerOAuthKey(prov))
	}
	s.bumpMP()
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
	s.mp.wizModelList.reset()
	s.mp.modelAgentPopOpen = false
	s.fetchWizardModels(s.mp.wizDraft)
	s.bumpMP()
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
	s.bumpMP()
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
	s.bumpMP()
	s.bumpSettings()
}

func (s *desktop) settingsAddProviderWizard(_ palette, narrow bool) {
	rx := s.rxInit()
	eligibleCnt := len(domain.CustomProviderRuntimes())

	stepMemo := ui.NewMemo(func() int {
		_ = rx.mpRev.Get()
		st := s.mp.wizardStep
		if st < 1 || st > 3 {
			return 1
		}
		return st
	})

	// Top Stepper Bar Card
	ui.Column().Key("mp-wizard-stepper-wrap").Style(style.Width(style.Fill), style.Gap(8), style.NoShrink(true)).Children(func() {
		ui.Text(s.trSig("Add provider wizard")).Style(
			style.FontSize(12), style.FontWeight(620),
			style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
			style.Padding(0, 4),
		)

		ui.Row().Key("mp-wizard-stepper").Style(
			style.Width(style.Fill), style.Padding(11, 16), style.Gap(8), style.Radius(radiusCard),
			style.Align(style.Center), style.Wrap(true), style.BorderWidth(1),
			s.palStyle(func(p palette) style.Attr {
				return style.Of(
					style.BorderColor(settingsGlassCardBorder(p)),
					style.Shadow(style.BoxShadow{X: 0, Y: 2, Blur: 10, Spread: 0, Color: settingsGlassCardShadow(p)}),
				)
			}),
		).MaterialFunc(func() ui.Material { return settingsGlassCardMaterial(s.pal()) }).Children(func() {
			ui.Dynamic(func() {
				step := stepMemo.Get()
				_ = rx.language.Get()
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
						ui.Icon(kubai.ChevronRight()).Style(
							style.FontSize(12),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle.Alpha(0.55) })),
							style.NoShrink(true),
						)
					}
					stepColors := func(p palette) (bg, bd, fg style.Color) {
						bg, bd, fg = settingsGlassTrackBg(p), p.BorderSubtle, p.TextSubtle
						if active {
							bg, bd, fg = p.AccentSurface, p.Accent.Alpha(0.45), p.Accent
						} else if done {
							bg, bd, fg = p.SuccessSurface, p.Success.Alpha(0.32), p.Success
						}
						return bg, bd, fg
					}
					renderStepContent := func() {
						if done {
							ui.Icon(kubai.Check()).Style(style.FontSize(11), style.NoShrink(true))
						}
						ui.Text(lbl).Style(style.FontSize(12), style.FontWeight(560), style.SingleLine(true))
					}
					if done {
						stepBtn := ui.ButtonBase().Key(fmt.Sprintf("mp-wiz-step-%d", stIdx)).Label(lbl).Style(
							style.Height(26), style.Padding(0, 11), style.Gap(5), style.Radius(999),
							style.Align(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer),
							style.BorderWidth(1),
							s.palStyle(func(p palette) style.Attr {
								bg, bd, fg := stepColors(p)
								return style.Of(
									style.Background(bg),
									style.BorderColor(bd),
									style.TextColor(fg),
									style.Hover(style.BorderColor(p.Success.Alpha(0.55))),
									p.TransitionAttr,
								)
							}),
						)
						stepBtn.Children(renderStepContent).OnClick(func() {
							s.mp.wizardStep = stIdx
							s.bumpMP()
						})
					} else {
						ui.Row().Key(fmt.Sprintf("mp-wiz-step-%d", stIdx)).Style(
							style.Height(26), style.Padding(0, 11), style.Gap(5), style.Radius(999),
							style.Align(style.Center), style.NoShrink(true), style.BorderWidth(1),
							s.palStyle(func(p palette) style.Attr {
								bg, bd, fg := stepColors(p)
								return style.Of(style.Background(bg), style.BorderColor(bd), style.TextColor(fg))
							}),
						).Children(renderStepContent)
					}
				}
				ui.Spacer()
				ui.Text(fmt.Sprintf(s.tr("%d compatible agents"), eligibleCnt)).Style(
					style.FontSize(11.5),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
					style.SingleLine(true),
				)
			})
		})
	})

	ui.Dynamic(func() {
		switch stepMemo.Get() {
		case 1:
			s.renderWizardStep1(s.palPeek(), narrow)
		case 2:
			s.renderWizardStep2(s.palPeek(), narrow)
		case 3:
			s.renderWizardStep3(s.palPeek(), narrow)
		}
	})
}

func (s *desktop) renderWizardStep1(_ palette, narrow bool) {
	rx := s.rxInit()
	presets := domain.BuiltinProviderPresets()

	presetSearchSig := s.mpBoundStringSignal(
		func() string { return s.mp.wizPresetSearch },
		func(v string) { s.mp.wizPresetSearch = v },
	)

	// 1. Primary Hero Card: Add Any Arbitrary Custom Provider
	ui.Column().Key("mp-wiz-custom-hero").Style(
		style.Width(style.Fill), style.Padding(16, 18), style.Gap(12), style.Radius(radiusCard),
		style.BorderWidth(1.5),
		s.palStyle(func(p palette) style.Attr {
			return style.Of(
				style.BorderColor(p.Accent.Alpha(0.42)),
				style.Shadow(style.BoxShadow{X: 0, Y: 4, Blur: 18, Spread: 0, Color: p.Accent.Alpha(0.10)}),
			)
		}),
	).MaterialFunc(func() ui.Material { return settingsGlassCardMaterial(s.pal()) }).Children(func() {
		topAttrs := []style.Attr{
			style.Width(style.Fill), style.Gap(14), style.Align(style.Center),
		}
		if narrow {
			topAttrs = append(topAttrs, style.Direction(style.Vertical), style.Align(style.Stretch))
		}
		ui.Row().Style(topAttrs...).Children(func() {
			ui.Row().Style(style.Grow(1), style.MinWidth(0), style.Gap(12), style.Align(style.Center)).Children(func() {
				ui.Box().Style(
					style.Width(40), style.Height(40), style.Radius(11),
					style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
					style.BorderWidth(1),
					s.palStyle(func(p palette) style.Attr {
						return style.Of(
							style.Background(p.AccentSurface),
							style.BorderColor(p.Accent.Alpha(0.35)),
						)
					}),
				).Children(func() {
					ui.Icon(kubai.Plug()).Style(
						style.FontSize(19),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.Accent })),
					)
				})
				ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(3)).Children(func() {
					ui.Text(s.trSig("Custom provider (any API endpoint)")).Style(
						style.FontSize(15), style.FontWeight(650),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
					)
					ui.Text(s.trSig("Connect any OpenAI-compatible, Responses, Anthropic, Gemini, relay, or self-hosted endpoint with custom headers and models.")).Style(
						style.FontSize(12), style.LineHeight(1.4),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
					)
				})
			})
			lobeBtn(s.pal, "mp-wiz-custom-start", s.trSig("Configure custom"), btnOpts{
				Variant: action.Primary,
				Size:    ltheme.Small,
				Icon:    kubai.Plus(),
			}).OnClick(func() {
				s.startCustomProviderWizard(domain.ProviderAPIOpenAICompletions)
			})
		})

		// Quick protocol starter chips
		ui.Row().Style(style.Width(style.Fill), style.Gap(6), style.Wrap(true), style.Align(style.Center)).Children(func() {
			ui.Text(s.trSig("Quick start by protocol:")).Style(
				style.FontSize(11.5), style.FontWeight(550),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
				style.SingleLine(true),
			)
			quickProtos := []struct {
				api   domain.ProviderAPI
				label func() string
			}{
				{domain.ProviderAPIMulti, s.trSig("Multi-API")},
				{domain.ProviderAPIOpenAICompletions, func() string { return "OpenAI Chat" }},
				{domain.ProviderAPIOpenAIResponses, func() string { return "OpenAI Responses" }},
				{domain.ProviderAPIAnthropic, func() string { return "Anthropic" }},
				{domain.ProviderAPIGoogle, func() string { return "Google Gemini" }},
				{domain.ProviderAPIMagpie, s.trSig("Magpie")},
			}
			for _, qp := range quickProtos {
				item := qp
				btn := ui.ButtonBase().Key("mp-wiz-quick-proto-"+string(item.api)).Label(item.label).Style(
					style.Height(26), style.Padding(0, 10), style.Gap(5), style.Radius(7),
					style.Align(style.Center), style.NoShrink(true), style.Cursor(style.CursorPointer),
					style.BorderWidth(1),
					s.palStyle(func(p palette) style.Attr {
						return style.Of(
							style.Background(settingsGlassTint(p, 0.48, 0.36)),
							style.BorderColor(p.Border),
							style.TextColor(p.Text),
							style.Hover(
								style.Background(p.AccentSurface),
								style.BorderColor(p.Accent.Alpha(0.45)),
								style.TextColor(p.Accent),
							),
							p.TransitionAttr,
						)
					}),
				)
				btn.Children(func() {
					ui.Text(item.label).Style(style.FontSize(11.5), style.FontWeight(550), style.SingleLine(true))
					ui.Icon(kubai.ArrowRight()).Style(style.FontSize(11), style.Opacity(0.75), style.NoShrink(true))
				}).OnClick(func() {
					s.startCustomProviderWizard(item.api)
				})
			}
		})
	})

	// 2. Unified Searchable Provider Presets Grid (all cloud, relay & local presets merged in one view;
	//    multi-protocol vendors automatically route each model and compatible agent without splitting).
	ui.Row().Key("mp-wiz-preset-toolbar").Style(style.Width(style.Fill), style.Gap(10), style.Align(style.Center)).Children(func() {
		ui.Box().Style(style.Grow(1), style.MinWidth(200)).Children(func() {
			s.glassSearchInput("mp-wiz-preset-search", presetSearchSig, s.trSig("Search preset providers (OpenAI, Anthropic, OpenCode Go, DeepSeek, Ollama, Magpie…)"), 30)
		})
	})

	const presetCardH float32 = 68
	cols := 3
	if narrow {
		cols = 2
	}

	ui.Column().Style(style.Width(style.Fill), style.Gap(8)).Children(func() {
		ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(8), style.Padding(0, 4), style.Wrap(true)).Children(func() {
			ui.Text(s.trSig("Preset Providers")).Style(
				style.FontSize(12), style.FontWeight(620),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
			)
			ui.Text(s.trSig("Pick any preset — protocols & compatible agents are matched automatically")).Style(
				style.FontSize(11.5),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle.Alpha(0.82) })),
				style.SingleLine(true), style.Ellipsis("…"),
			)
		})
		ui.Column().Style(
			style.Width(style.Fill), style.Padding(13, 15), style.Gap(10), style.Radius(radiusCard),
			style.Overflow(style.Clip), style.BorderWidth(1),
			s.palStyle(func(p palette) style.Attr {
				return style.Of(
					style.BorderColor(settingsGlassCardBorder(p)),
					style.Shadow(style.BoxShadow{X: 0, Y: 2, Blur: 10, Spread: 0, Color: settingsGlassCardShadow(p)}),
				)
			}),
		).MaterialFunc(func() ui.Material { return settingsGlassCardMaterial(s.pal()) }).Children(func() {
			ui.Dynamic(func() {
				_ = rx.mpRev.Get()
				_ = rx.language.Get()
				magpieSt := s.mp.magpieStatus
				magpieRunning := magpieSt != nil && magpieSt.Running && magpieSt.Error == ""
				pq := strings.ToLower(strings.TrimSpace(s.mp.wizPresetSearch))

				var items []domain.CustomProviderPreset
				for _, pre := range presets {
					// Custom blank presets are covered directly by the top Hero card unless searching "custom".
					if strings.HasPrefix(pre.ID, "custom") && pq == "" {
						continue
					}
					if modelCatalogMatches(pq, pre.Name, s.tr(pre.Name), pre.ID, pre.BaseURL, string(pre.API), providerProtocolShortLabelFor(s, pre.API)) {
						items = append(items, pre)
					}
				}

				if len(items) == 0 {
					ui.Row().Key("mp-wiz-preset-empty").Style(style.Width(style.Fill), style.Padding(14, 8), style.Justify(style.Center)).Children(func() {
						ui.Text(s.tr("No matching providers")).Style(
							style.FontSize(12),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
						)
					})
					return
				}

				for rowStart := 0; rowStart < len(items); rowStart += cols {
					rowEnd := min(rowStart+cols, len(items))
					ui.Row().Style(style.Width(style.Fill), style.Gap(10)).Children(func() {
						for _, pre := range items[rowStart:rowEnd] {
							preset := pre
							isRunningMagpie := preset.ID == "magpie" && magpieRunning
							btn := ui.ButtonBase().Key("mp-preset-"+preset.ID).Label(preset.Name).Style(
								style.Grow(1), style.Basis(0), style.MinWidth(0), style.Height(presetCardH),
								style.Padding(0, 12), style.Gap(10), style.Radius(radiusCard),
								style.Align(style.Center), style.Justify(style.Start),
								style.Cursor(style.CursorPointer), style.BorderWidth(1.5),
								s.palStyle(func(p palette) style.Attr {
									return style.Of(
										style.Background(settingsGlassTint(p, 0.36, 0.28)),
										style.BorderColor(p.BorderSubtle),
										style.Hover(
											style.Background(settingsGlassHoverBg(p)),
											style.BorderColor(p.Accent.Alpha(0.55)),
										),
										p.TransitionAttr,
									)
								}),
							)
							btn.Children(func() {
								tone := ""
								if isRunningMagpie {
									tone = "success"
								}
								s.mpBrandTileNamed(s.palPeek(), preset.ID, s.tr(preset.Name), 34, tone)
								ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(4)).Children(func() {
									ui.Row().Style(style.Width(style.Fill), style.Gap(6), style.Align(style.Center)).Children(func() {
										ui.Text(s.tr(preset.Name)).Style(
											style.FontSize(12.5), style.FontWeight(600),
											style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
											style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0),
										)
										if isRunningMagpie {
											s.mpStatusDotPill(s.palPeek(), "ok", s.tr("Running"))
										}
									})
									ui.Row().Style(style.Gap(6), style.Align(style.Center), style.Overflow(style.Clip)).Children(func() {
										s.mpQuietBadge(s.palPeek(), providerProtocolShortLabelFor(s, preset.API), false, false)
										ui.Row().Style(style.Gap(4), style.Align(style.Center), style.NoShrink(true)).Children(func() {
											for _, rt := range preset.DefaultAgents {
												runtimeLogo(rt, 12)
											}
										})
									})
								})
							}).OnClick(func() {
								s.startWizardStep2FromPreset(preset)
							})
						}
						for pad := rowEnd - rowStart; pad < cols; pad++ {
							ui.Box().Style(style.Grow(1), style.Basis(0), style.MinWidth(0), style.Height(presetCardH), style.Padding(0, 12), style.BorderWidth(1.5), style.BorderColor(style.Transparent))
						}
					})
				}
			})
		})
	})
}

func (s *desktop) renderWizardStep2(_ palette, narrow bool) {
	rx := s.rxInit()
	s.mp.wizDraft.API = domain.NormalizeProviderAPI(s.mp.wizDraft.API)
	s.mp.wizDraft.Agents = domain.NormalizeCustomProviderAgents(s.mp.wizDraft.API, s.mp.wizDraft.Agents)

	getAPI := func() domain.ProviderAPI {
		_ = rx.mpRev.Get()
		return domain.NormalizeProviderAPI(s.mp.wizDraft.API)
	}
	getAgents := func() []string {
		_ = rx.mpRev.Get()
		api := domain.NormalizeProviderAPI(s.mp.wizDraft.API)
		return domain.NormalizeCustomProviderAgents(api, s.mp.wizDraft.Agents)
	}

	s.settingsFlatGroup(s.palPeek(), "", func() {
		// Header Row
		ui.Row().Style(
			style.Width(style.Fill), style.Padding(14, 18), style.Gap(12), style.Align(style.Center),
			style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
			style.BorderWidth(0, 0, 1, 0),
		).Children(func() {
			ui.Row().Style(style.Grow(1), style.MinWidth(0), style.Gap(12), style.Align(style.Center)).Children(func() {
				ui.Dynamic(func() {
					_ = rx.mpRev.Get()
					_ = rx.language.Get()
					prov := &s.mp.wizDraft
					api := domain.NormalizeProviderAPI(prov.API)
					headerTitle := strings.TrimSpace(prov.Name)
					if headerTitle == "" {
						headerTitle = s.tr("Custom provider")
					}
					s.mpBrandTileNamed(s.palPeek(), prov.ID, headerTitle, 38, "")
					ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(2)).Children(func() {
						ui.Text(headerTitle).Style(
							style.FontSize(15), style.FontWeight(650),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
							style.SingleLine(true), style.Ellipsis("…"),
						)
						ui.Text(providerProtocolFullLabel(api)).Style(
							style.FontSize(11.5),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
							style.SingleLine(true), style.Ellipsis("…"),
						)
					})
				})
			})
			ui.Dynamic(func() {
				_ = rx.language.Get()
				settingsGlassButton(s.pal(), "mp-wiz-back-1", s.tr("Back"), kubai.ArrowLeft(), true, false, false, func() {
					s.mp.wizardStep = 1
					s.bumpMP()
				})
			})
		})

		// Row A: API Protocol
		protoAttrs := []style.Attr{
			style.Width(style.Fill), style.Padding(14, 18), style.Gap(16), style.Align(style.Center),
			style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
			style.BorderWidth(0, 0, 1, 0),
		}
		if narrow {
			protoAttrs = append(protoAttrs, style.Direction(style.Vertical), style.Align(style.Stretch))
		}
		ui.Row().Style(protoAttrs...).Children(func() {
			ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(3)).Children(func() {
				ui.Text(s.trSig("API protocol")).Style(
					style.FontSize(13.5), style.FontWeight(580),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
				)
				ui.Text(func() string {
					_ = rx.mpRev.Get()
					api := domain.NormalizeProviderAPI(s.mp.wizDraft.API)
					preview := computeProviderEndpointPreview(api, s.mp.wizDraft.BaseURL)
					if preview == "" {
						return providerProtocolFullLabel(api)
					}
					return preview
				}).Style(
					style.Font(func() string { return s.pal().CodeFont }),
					style.FontSize(11),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
					style.SingleLine(true), style.Ellipsis("…"),
				)
			})
			s.renderProtocolSegmentedControl("mp-wiz-proto", getAPI, func(nextAPI domain.ProviderAPI) {
				prov := &s.mp.wizDraft
				prevAPI := domain.NormalizeProviderAPI(prov.API)
				prov.API = nextAPI
				if prevAPI != nextAPI && domain.IsMultiProtocolProviderAPI(nextAPI) {
					prov.Agents = domain.RuntimeIDsSupportingProviderAPI(nextAPI)
				} else {
					prov.Agents = domain.NormalizeCustomProviderAgents(nextAPI, prov.Agents)
				}
				curURL := strings.TrimSpace(prov.BaseURL)
				if nextAPI == domain.ProviderAPIMagpie {
					if curURL == "" || curURL == "https://api.example.com/v1" || curURL == "https://api.example.com" {
						prov.BaseURL = s.defaultMagpieBaseURL()
					}
				} else if adapted := domain.MultiProtocolBaseURLForSwitch(curURL, prov.ProtocolURLs, nextAPI); adapted != "" {
					prov.BaseURL = adapted
				}
				s.bumpMP()
			})
		})

		// Row B: Execution Agents
		s.renderProviderAgentsRow("mp-wiz-agent", getAPI, getAgents, narrow, func(nextAgents []string) {
			api := domain.NormalizeProviderAPI(s.mp.wizDraft.API)
			s.mp.wizDraft.Agents = domain.NormalizeCustomProviderAgents(api, nextAgents)
			s.bumpMP()
		})

		// Row C: Name, Provider ID Slug, Base URL, API Key
		ui.Column().Style(
			style.Width(style.Fill), style.Padding(14, 18), style.Gap(12),
			style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
			style.BorderWidth(0, 0, 1, 0),
		).Children(func() {
			nameCol := func() {
				ui.Column().Style(style.Grow(2), style.MinWidth(0), style.Gap(5)).Children(func() {
					ui.Text(s.trSig("Provider name")).Style(
						style.FontSize(12), style.FontWeight(560),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
					)
					s.mpBoundTextField("mp-wiz-name",
						func() string { return s.mp.wizDraft.Name },
						func(v string) { s.mp.wizDraft.Name = v },
						false, s.trSig("e.g. My Relay / DeepSeek"), false, 34)
				})
			}
			idCol := func() {
				ui.Column().Style(style.Grow(1), style.MinWidth(130), style.Gap(5)).Children(func() {
					ui.Text(s.trSig("Provider ID (optional)")).Style(
						style.FontSize(12), style.FontWeight(560),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
					)
					s.mpBoundTextField("mp-wiz-id",
						func() string { return s.mp.wizDraft.ID },
						func(v string) { s.mp.wizDraft.ID = v },
						false, func() string {
							_ = rx.mpRev.Get()
							return domain.SuggestProviderSlug(s.mp.wizDraft.Name, s.mp.wizDraft.BaseURL)
						}, true, 34)
				})
			}
			if narrow {
				nameCol()
				idCol()
			} else {
				ui.Row().Style(style.Width(style.Fill), style.Gap(12), style.Align(style.Start)).Children(func() {
					nameCol()
					idCol()
				})
			}

			urlPlaceholder := func() string {
				switch getAPI() {
				case domain.ProviderAPIMagpie:
					return "http://127.0.0.1:3425"
				case domain.ProviderAPIMulti:
					return "https://api.example.com/v1"
				case domain.ProviderAPIAnthropic:
					return "https://api.anthropic.com"
				case domain.ProviderAPIGoogle:
					return "https://generativelanguage.googleapis.com/v1beta"
				default:
					return "https://api.openai.com/v1"
				}
			}
			ui.Column().Style(style.Width(style.Fill), style.Gap(5)).Children(func() {
				ui.Text(s.trSig("Base URL")).Style(
					style.FontSize(12), style.FontWeight(560),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
				)
				s.mpBoundTextField("mp-wiz-url",
					func() string { return s.mp.wizDraft.BaseURL },
					func(v string) { s.mp.wizDraft.BaseURL = v },
					false, urlPlaceholder, true, 34)
			})

			supportsOAuthFn := func() bool {
				_ = rx.mpRev.Get()
				return domain.ProviderSupportsOAuth(s.mp.wizDraft)
			}
			getAuthModeFn := func() domain.ProviderAuthMode {
				_ = rx.mpRev.Get()
				return domain.NormalizeProviderAuthMode(s.mp.wizDraft.AuthMode)
			}
			usesOAuthFn := func() bool {
				return supportsOAuthFn() && getAuthModeFn() == domain.ProviderAuthOAuth
			}

			ui.Show(supportsOAuthFn, func() {
				s.renderProviderAuthMethodRow("mp-wiz", getAuthModeFn, func(next domain.ProviderAuthMode) {
					s.mp.wizDraft.AuthMode = next
					if next == domain.ProviderAuthOAuth {
						s.loadProviderOAuthStatus(providerOAuthKey(s.mp.wizDraft))
					}
					s.bumpMP()
				}, narrow)
			})

			ui.Show(usesOAuthFn, func() {
				s.renderOpenCodeOAuthPanel("mp-wiz", func() (domain.CustomModelProvider, bool) {
					return s.mp.wizDraft, true
				}, narrow)
			}, func() {
				ui.Column().Style(style.Width(style.Fill), style.Gap(5)).Children(func() {
					ui.Row().Style(style.Width(style.Fill), style.Align(style.Center), style.Gap(8)).Children(func() {
						ui.Text(s.trSig("API Key")).Style(
							style.FontSize(12), style.FontWeight(560),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
							style.SingleLine(true),
						)
						ui.Text(s.trSig("Supports literal key, $ENV_VAR, or leave blank for local anonymous endpoints.")).Style(
							style.FontSize(11),
							style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
							style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0),
						)
					})
					s.mpBoundTextField("mp-wiz-key",
						func() string { return s.mp.wizDraft.APIKey },
						func(v string) { s.mp.wizDraft.APIKey = v },
						false, func() string {
							_ = rx.mpRev.Get()
							_ = rx.language.Get()
							return s.apiKeyPlaceholderFor(s.mp.wizDraft)
						}, true, 34)
				})
			})

			ui.Dynamic(func() {
				_ = rx.language.Get()
				api := getAPI()
				oauth := usesOAuthFn()
				if api == domain.ProviderAPIMagpie {
					ui.Text(s.tr("Kephal automatically adapts endpoints (/v1, root, /v1beta) and sends magpie-<agent> per-agent attribution on loopback.")).Style(
						style.FontSize(11.5),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
					)
				} else if api == domain.ProviderAPIMulti {
					hint := s.tr("Kephal automatically routes each agent and model to its matching protocol endpoint (OpenAI / Anthropic / Gemini) using a single API key.")
					if oauth {
						hint = s.tr("Kephal automatically routes each agent and model to its matching protocol endpoint (OpenAI / Anthropic / Gemini) through a local OAuth proxy.")
					}
					ui.Text(hint).Style(
						style.FontSize(11.5),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
					)
				}
			})
		})

		// Row D: Collapsible Custom HTTP Headers
		s.renderCustomHeadersRow("mp-wiz-hdr",
			func() map[string]string { return s.mp.wizDraft.Headers },
			func(m map[string]string) { s.mp.wizDraft.Headers = m },
			false, &s.mp.wizHeadersOpen, &s.mp.wizNewHdrKey, &s.mp.wizNewHdrVal)

		ui.Dynamic(func() {
			_ = rx.mpRev.Get()
			_ = rx.language.Get()
			if res := s.mp.wizTestResult; res != nil {
				ui.Box().Style(style.Width(style.Fill), style.Padding(0, 18, 12, 18)).Children(func() {
					s.renderTestConnectionBanner(s.palPeek(), res, func() {
						s.mp.wizTestResult = nil
						s.bumpMP()
					})
				})
			}
		})

		// Action Footer
		ui.Row().Style(
			style.Width(style.Fill), style.Padding(12, 18), style.Gap(8), style.Align(style.Center), style.Wrap(true),
			style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
			style.BorderWidth(1, 0, 0, 0),
		).Children(func() {
			ui.Dynamic(func() {
				_ = rx.mpRev.Get()
				_ = rx.language.Get()
				settingsGlassButton(s.pal(), "mp-wiz-test", s.tr("Test connection"), kubai.Wifi(), true, s.mp.testing, strings.TrimSpace(s.mp.wizDraft.BaseURL) == "", func() {
					s.testProviderConnectionRPC(s.mp.wizDraft, true)
					s.bumpMP()
				})
			})
			ui.Spacer()
			ui.Dynamic(func() {
				_ = rx.mpRev.Get()
				_ = rx.settingsRev.Get()
				_ = rx.language.Get()
				settingsGlassButton(s.pal(), "mp-wiz-save-direct", s.tr("Save directly"), kubai.Save(), true, false, strings.TrimSpace(s.mp.wizDraft.BaseURL) == "" || s.settingsSaving, func() {
					s.finishAddProviderWizard()
				})
			})
			lobeBtn(s.pal, "mp-wiz-next-3", s.trSig("Next: Choose models"), btnOpts{
				Variant: action.Primary,
				Size:    ltheme.Small,
				DisabledFn: func() bool {
					_ = rx.mpRev.Get()
					return strings.TrimSpace(s.mp.wizDraft.BaseURL) == ""
				},
			}).OnClick(func() {
				s.advanceWizardToStep3()
			})
		})
	})
}

type mpWizCardRow struct {
	key    string
	rowIdx int
	cols   int
	count  int
	mIdx0  int
	mIdx1  int
	mID0   string
	mID1   string
}

type mpWizScopeKey struct {
	groups int
	lang   string
}

func (s *desktop) renderWizardStep3(_ palette, narrow bool) {
	rx := s.rxInit()

	wizFilterSig := s.mpBoundStringSignal(
		func() string { return s.mp.wizModelFilter },
		func(v string) { s.mp.wizModelFilter = v },
	)

	computeWizStats := func() (total, enabledCnt, groupCnt int, hasSpeed bool, visible []int) {
		_ = rx.mpRev.Get()
		prov := &s.mp.wizDraft
		api := domain.NormalizeProviderAPI(prov.API)
		total = len(prov.Models)
		q := strings.ToLower(strings.TrimSpace(s.mp.wizModelFilter))
		for i, m := range prov.Models {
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
			if s.mp.wizModelScope == "groups" && !m.IsRoutingGroup() {
				continue
			}
			if !mpCapabilityMatchesFilter(caps, s.mp.wizCapFilter) {
				continue
			}
			if modelCatalogMatches(q, m.Name, m.ID, m.OwnedBy) {
				visible = append(visible, i)
			}
		}
		return total, enabledCnt, groupCnt, hasSpeed, visible
	}

	wizScopeMemo := ui.NewMemo(func() mpWizScopeKey {
		_, _, groupCnt, _, _ := computeWizStats()
		return mpWizScopeKey{groups: groupCnt, lang: rx.language.Get()}
	})

	renderStep3CardBody := func() {
		// Header Row
		ui.Row().Style(
			style.Width(style.Fill), style.Padding(14, 18), style.Gap(10), style.Align(style.Center), style.Wrap(true),
			style.NoShrink(true),
			style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
			style.BorderWidth(0, 0, 1, 0),
		).Children(func() {
			s.mpBrandTileNamed(s.palPeek(), s.mp.wizDraft.ID, s.mp.wizDraft.Name, 34, "")
			ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(2)).Children(func() {
				ui.Text(func() string {
					_ = rx.mpRev.Get()
					_ = rx.language.Get()
					return fmt.Sprintf("%s · %s", s.mp.wizDraft.Name, s.tr("Choose models"))
				}).Style(
					style.FontSize(14.5), style.FontWeight(640),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.Text })),
					style.SingleLine(true), style.Ellipsis("…"),
				)
				ui.Text(func() string {
					_ = rx.language.Get()
					_, enabledCnt, _, _, _ := computeWizStats()
					return fmt.Sprintf(s.tr("%d selected"), enabledCnt)
				}).Style(
					style.FontSize(11.5),
					style.TextColor(s.palColor(func(p palette) style.Color { return p.TextMuted })),
					style.SingleLine(true),
				)
			})
			ui.Dynamic(func() {
				_ = rx.mpRev.Get()
				_ = rx.language.Get()
				p := s.pal()
				settingsGlassButton(p, "mp-wiz-back-2", s.tr("Back"), kubai.ArrowLeft(), true, false, false, func() {
					s.mp.wizardStep = 2
					s.bumpMP()
				})
				settingsGlassButton(p, "mp-wiz-toggle-manual", s.tr("Add manually"), kubai.Plus(), true, false, false, func() {
					s.mp.wizManualOpen = !s.mp.wizManualOpen
					s.bumpMP()
				})
				settingsGlassButton(p, "mp-wiz-refetch", s.tr("Fetch models"), kubai.RefreshCw(), true, s.mp.wizFetching, false, func() {
					s.fetchWizardModels(s.mp.wizDraft)
					s.bumpMP()
				})
			})
		})

		ui.Show(func() bool {
			_ = rx.mpRev.Get()
			return s.mp.wizFetchErr != ""
		}, func() {
			ui.Box().Style(
				style.Width(style.Fill), style.Padding(10, 18), style.NoShrink(true),
				style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
				style.BorderWidth(0, 0, 1, 0),
			).Children(func() {
				ui.Row().Style(
					style.Width(style.Fill), style.Padding(8, 11), style.Gap(8), style.Radius(radiusControl),
					style.Align(style.Center), style.BorderWidth(1),
					s.palStyle(func(p palette) style.Attr {
						return style.Of(
							style.Background(p.WarningSurface),
							style.BorderColor(p.Warning.Alpha(0.30)),
						)
					}),
				).Children(func() {
					ui.Text(func() string {
						_ = rx.mpRev.Get()
						_ = rx.language.Get()
						return s.tr("Could not fetch remote model list — you can still add models manually below:") + " " + s.mp.wizFetchErr
					}).Style(
						style.FontSize(11.5),
						style.TextColor(s.palColor(func(p palette) style.Color { return p.Warning })),
						style.Grow(1), style.MinWidth(0),
					)
				})
			})
		})

		// Quick inline manual add right inside Step 3 (great for custom endpoints without /models)
		ui.Show(func() bool {
			_ = rx.mpRev.Get()
			return s.mp.wizManualOpen || (len(s.mp.wizDraft.Models) == 0 && !s.mp.wizFetching)
		}, func() {
			ui.Row().Key("mp-wiz-manual-row").Style(
				style.Width(style.Fill), style.Padding(11, 18), style.Gap(8), style.Align(style.Center), style.Wrap(true),
				style.NoShrink(true),
				style.BorderWidth(0, 0, 1, 0),
				s.palStyle(func(p palette) style.Attr {
					return style.Of(
						style.Background(settingsGlassTint(p, 0.28, 0.22)),
						style.BorderColor(p.BorderSubtle),
					)
				}),
			).Children(func() {
				ui.Box().Style(style.Grow(2), style.MinWidth(160)).Children(func() {
					s.mpBoundTextField("mp-wiz-new-mid",
						func() string { return s.mp.wizNewModelID },
						func(v string) { s.mp.wizNewModelID = v },
						false, s.trSig("Model ID (e.g. deepseek-chat)"), true, 30)
				})
				ui.Box().Style(style.Grow(2), style.MinWidth(140)).Children(func() {
					s.mpBoundTextField("mp-wiz-new-mname",
						func() string { return s.mp.wizNewModelName },
						func(v string) { s.mp.wizNewModelName = v },
						false, s.trSig("Display name (optional)"), false, 30)
				})
				lobeBtn(s.pal, "mp-wiz-add-model-btn", s.trSig("Add model"), btnOpts{
					Variant: action.Primary,
					Size:    ltheme.Small,
					Icon:    kubai.Plus(),
					DisabledFn: func() bool {
						_ = rx.mpRev.Get()
						return strings.TrimSpace(s.mp.wizNewModelID) == ""
					},
				}).OnClick(func() {
					prov := &s.mp.wizDraft
					api := domain.NormalizeProviderAPI(prov.API)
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
					s.bumpMP()
				})
			})
		})

		// Search, Scope & Capability Filter Toolbar
		ui.Column().Style(
			style.Width(style.Fill), style.Padding(12, 18), style.Gap(8), style.NoShrink(true),
			style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
			style.BorderWidth(0, 0, 1, 0),
		).Children(func() {
			ui.Row().Style(style.Width(style.Fill), style.Gap(8), style.Align(style.Center), style.Wrap(true)).Children(func() {
				ui.Box().Style(style.Grow(1), style.MinWidth(180)).Children(func() {
					s.glassSearchInput("mp-wiz-filter", wizFilterSig, s.trSig("Filter fetched models…"), 30)
				})
				ui.Dynamic(func() {
					sk := wizScopeMemo.Get()
					if sk.groups <= 0 {
						return
					}
					settingsGlassSegmented(s.pal, "mp-wiz-scope", []string{
						s.tr("All"),
						fmt.Sprintf("%s (%d)", s.tr("Groups"), sk.groups),
					}, func() int {
						_ = rx.mpRev.Get()
						if s.mp.wizModelScope == "groups" {
							return 1
						}
						return 0
					}, func(idx int) {
						if idx == 1 {
							s.mp.wizModelScope = "groups"
						} else {
							s.mp.wizModelScope = ""
						}
						s.bumpMP()
					})
				})
				ui.Dynamic(func() {
					_ = rx.language.Get()
					total, enabledCnt, _, _, _ := computeWizStats()
					if total <= 0 {
						return
					}
					allOn := enabledCnt == total
					lbl := s.tr("Select all")
					if allOn {
						lbl = s.tr("Deselect all")
					}
					settingsGlassButton(s.pal(), "mp-wiz-sel-all", lbl, nil, false, false, false, func() {
						next := !allOn
						for i := range s.mp.wizDraft.Models {
							s.mp.wizDraft.Models[i].Enabled = next
						}
						s.bumpMP()
					})
				})
			})
			ui.Show(func() bool {
				total, _, _, _, _ := computeWizStats()
				return total > 0
			}, func() {
				s.mpCapabilityFilterBarReactive("mp-wiz", &s.mp.wizCapFilter, func() bool {
					_, _, _, hasSpeed, _ := computeWizStats()
					return hasSpeed
				})
			})
		})

		cols := 2
		if narrow {
			cols = 1
		}

		renderWizCard := func(mIdx int, expectedModelID string) {
			resolveWizModel := func() (*domain.CustomModelEntry, int, bool) {
				prov := &s.mp.wizDraft
				if mIdx >= 0 && mIdx < len(prov.Models) && prov.Models[mIdx].ID == expectedModelID {
					return &prov.Models[mIdx], mIdx, true
				}
				for i := range prov.Models {
					if prov.Models[i].ID == expectedModelID {
						return &prov.Models[i], i, true
					}
				}
				return nil, -1, false
			}
			m0, _, ok0 := resolveWizModel()
			if !ok0 {
				return
			}
			prov0 := &s.mp.wizDraft
			api0 := domain.NormalizeProviderAPI(prov0.API)
			parentAgents0 := domain.NormalizeCustomProviderAgents(api0, prov0.Agents)
			logoRT := firstLogoRuntimeForProvider(parentAgents0)

			s.mpModelCard(s.palPeek(), mpModelCardOpts{
				Key:         fmt.Sprintf("mp-wiz-m-%d-%s", mIdx, expectedModelID),
				LogoRuntime: logoRT,
				LogoModelID: prov0.ID + "/" + m0.ID,
				Name:        m0.Name,
				ModelID:     m0.ID,
				Caps:        m0.ResolveCapabilities(api0),
				DisabledFn: func() bool {
					_ = rx.mpRev.Get()
					if m, _, ok := resolveWizModel(); ok {
						return !m.Enabled
					}
					return false
				},
				TopRight: func() {
					nebulaToggleSwitch(s.pal, fmt.Sprintf("mp-wiz-men-%d", mIdx), m0.Name, func() bool {
						_ = rx.mpRev.Get()
						if m, _, ok := resolveWizModel(); ok {
							return m.Enabled
						}
						return false
					}, false, func(next bool) {
						if m, _, ok := resolveWizModel(); ok {
							m.Enabled = next
							s.bumpMP()
						}
					})
				},
				FooterLeft: func() {
					s.mpModelAgentScopePill(
						fmt.Sprintf("wiz-%d", mIdx),
						func() mpAgentScopeState {
							_ = rx.mpRev.Get()
							m, _, ok := resolveWizModel()
							if !ok {
								return mpAgentScopeState{}
							}
							api := domain.NormalizeProviderAPI(s.mp.wizDraft.API)
							pa := domain.NormalizeCustomProviderAgents(api, s.mp.wizDraft.Agents)
							return mpAgentScopeState{
								api:          api,
								parentAgents: pa,
								effAgents:    m.EffectiveAgents(s.mp.wizDraft),
								hasOverride:  len(m.Agents) > 0,
							}
						},
						func(rtID string) {
							if m, _, ok := resolveWizModel(); ok {
								api := domain.NormalizeProviderAPI(s.mp.wizDraft.API)
								m.Agents = toggleAgentInOverride(api, m.EffectiveAgents(s.mp.wizDraft), rtID)
								s.bumpMP()
							}
						},
						func() {
							if m, _, ok := resolveWizModel(); ok {
								m.Agents = nil
								s.bumpMP()
							}
						},
					)
				},
			})
		}

		buildWizRows := func() []mpWizCardRow {
			_, _, _, _, visible := computeWizStats()
			prov := &s.mp.wizDraft
			rowCount := (len(visible) + cols - 1) / cols
			out := make([]mpWizCardRow, 0, rowCount)
			for rowIdx := 0; rowIdx < rowCount; rowIdx++ {
				start := rowIdx * cols
				end := min(start+cols, len(visible))
				m0 := visible[start]
				item := mpWizCardRow{
					rowIdx: rowIdx,
					cols:   cols,
					count:  end - start,
					mIdx0:  m0,
					mID0:   prov.Models[m0].ID,
				}
				if end-start > 1 {
					m1 := visible[start+1]
					item.mIdx1 = m1
					item.mID1 = prov.Models[m1].ID
				}
				item.key = fmt.Sprintf("w:%d:%s|%d:%s", item.mIdx0, item.mID0, item.mIdx1, item.mID1)
				out = append(out, item)
			}
			return out
		}

		hasModelsMemo := ui.NewMemo(func() bool {
			_, _, _, _, visible := computeWizStats()
			return len(visible) > 0
		})

		renderEmpty := func() {
			nebulaEmptyState(s.pal, kubai.Layers(), func() string {
				_ = rx.mpRev.Get()
				_ = rx.language.Get()
				if s.mp.wizFetching {
					return s.tr("Loading…")
				}
				return s.tr("No models match your filter — you can add models manually above or after finishing.")
			}, "", "", nil)
		}

		if narrow {
			// Narrow mode uses outer settings-scroll; render cards inline to avoid nested scrollbars.
			ui.Show(hasModelsMemo.Get, func() {
				ui.Box().Style(style.Width(style.Fill), style.Padding(12, 14)).Children(func() {
					ui.Column().Style(style.Width(style.Fill), style.Gap(10)).Children(func() {
						ui.For(buildWizRows, func(r mpWizCardRow) string { return r.key }, func(r mpWizCardRow) {
							ui.Row().Key(fmt.Sprintf("mp-wiz-r-%d", r.rowIdx)).Style(style.Width(style.Fill), style.Gap(10), style.Align(style.Stretch)).Children(func() {
								renderWizCard(r.mIdx0, r.mID0)
								if r.count > 1 {
									renderWizCard(r.mIdx1, r.mID1)
								}
								for pad := r.count; pad < r.cols; pad++ {
									mpModelCardGridPlaceholder()
								}
							})
						})
					})
				})
			}, renderEmpty)
		} else {
			// Desktop bounded full-height stage (no outer settings-scroll): single virtualized list fills remaining card height.
			const approxRowH float32 = 124
			ui.Column().Style(style.Width(style.Fill), style.Grow(1), style.MinHeight(0)).Children(func() {
				ui.Show(hasModelsMemo.Get, func() {
					ui.Column().Style(style.Width(style.Fill), style.Grow(1), style.MinHeight(0), style.Padding(0, 14, 0, 14)).Children(func() {
						listEl := ui.List(buildWizRows, func(r mpWizCardRow) string { return r.key }, func(r mpWizCardRow, _ ui.ListRow) {
							topPad := float32(0)
							if r.rowIdx == 0 {
								topPad = 12
							}
							ui.Box().Key(fmt.Sprintf("mp-wiz-lr-%d", r.rowIdx)).Style(style.Width(style.Fill), style.Padding(topPad, 0, 10, 0)).Children(func() {
								ui.Row().Style(style.Width(style.Fill), style.Gap(10), style.Align(style.Stretch)).Children(func() {
									renderWizCard(r.mIdx0, r.mID0)
									if r.count > 1 {
										renderWizCard(r.mIdx1, r.mID1)
									}
									for pad := r.count; pad < r.cols; pad++ {
										mpModelCardGridPlaceholder()
									}
								})
							})
						})
						listEl.EstimatedRowHeight(approxRowH)
						listEl.TrackScroll(s.mp.wizModelList.ensureScroll())
						s.mp.wizModelList.boundsFn = listEl.Bounds
						s.mp.wizModelList.scrollTo = listEl.ScrollTo
						listEl.Key("mp-wiz-models-scroll").
							Style(
								style.Width(style.Fill),
								style.Grow(1),
								style.Height(style.Fill),
								style.MinHeight(0),
								style.Padding(0, scrollbarGutter, 2, 0),
							).
							ScrollbarInsets(style.Pad(2, 0, 8, 0))
					})
				}, func() {
					ui.Column().Style(style.Width(style.Fill), style.Grow(1), style.Align(style.Center), style.Justify(style.Center)).Children(renderEmpty)
				})
			})
		}

		// Finish Footer
		ui.Row().Style(
			style.Width(style.Fill), style.Padding(12, 18), style.Gap(8), style.Align(style.Center),
			style.NoShrink(true),
			style.BorderColor(s.palColor(func(p palette) style.Color { return p.BorderSubtle })),
			style.BorderWidth(1, 0, 0, 0),
		).Children(func() {
			ui.Text(func() string {
				_ = rx.language.Get()
				_, enabledCnt, _, _, _ := computeWizStats()
				return fmt.Sprintf("%s · %s",
					s.tr("Custom models appear immediately in the model picker for enabled agents after saving."),
					fmt.Sprintf(s.tr("%d selected"), enabledCnt),
				)
			}).Style(
				style.FontSize(11.5),
				style.TextColor(s.palColor(func(p palette) style.Color { return p.TextSubtle })),
				style.SingleLine(true), style.Ellipsis("…"), style.Grow(1), style.MinWidth(0),
			)
			lobeBtn(s.pal, "mp-wiz-finish", s.trSig("Finish & save"), btnOpts{
				Variant: action.Primary,
				Size:    ltheme.Small,
				Icon:    kubai.Check(),
				DisabledFn: func() bool {
					_ = rx.mpRev.Get()
					_ = rx.settingsRev.Get()
					return s.mp.wizFetching || s.settingsSaving
				},
			}).OnClick(s.finishAddProviderWizard)
		})
	}

	if narrow {
		s.settingsFlatGroup(s.palPeek(), "", renderStep3CardBody)
		return
	}
	ui.Column().Key("mp-wiz-step3-card").Style(
		style.Width(style.Fill), style.Grow(1), style.Height(style.Fill), style.MinHeight(0),
		style.Radius(radiusCard), style.Overflow(style.Clip),
		style.BorderWidth(1),
		style.BorderColor(s.palColor(settingsGlassCardBorder)),
		style.Shadow(func() style.BoxShadow {
			return style.BoxShadow{X: 0, Y: 2, Blur: 10, Spread: 0, Color: settingsGlassCardShadow(s.pal())}
		}),
	).MaterialFunc(func() ui.Material {
		return settingsGlassCardMaterial(s.pal())
	}).Children(renderStep3CardBody)
}
